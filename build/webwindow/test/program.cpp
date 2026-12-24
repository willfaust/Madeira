// SPDX-License-Identifier: GPL-3.0-or-later
// [web-window] A small program that uses WebView2 the way programs do (it loads WebView2Loader.dll by name). run.sh
// starts it under a computer's Wine with Madeira's loader in place and browser.swift on the other end.
#include <initguid.h>
#include <windows.h>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <string>
#include "../include/WebView2.h"
static HWND W;
static ICoreWebView2Controller *C;
static ICoreWebView2 *V;
static ICoreWebView2CookieManager *J;
static int step, bad;
#define SAY(...) do { printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define CHECK(x) do { bool ok_ = (x); if (!ok_) bad++; SAY("%s %s", ok_ ? "ok  " : "FAIL", #x); } while (0)
template <class I, class... A> struct H : I {
    LONG r = 0;
    std::function<void(A...)> f;
    H(std::function<void(A...)> g) : f(g) {}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, void **p) override { *p = this; AddRef(); return S_OK; }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++r; }
    ULONG STDMETHODCALLTYPE Release() override { ULONG n = --r; if (!n) delete this; return n; }
    HRESULT STDMETHODCALLTYPE Invoke(A... a) override { f(a...); return S_OK; }
};
typedef HRESULT(WINAPI *Make)(PCWSTR, PCWSTR, ICoreWebView2EnvironmentOptions *, ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *);
typedef HRESULT(WINAPI *Version)(PCWSTR, LPWSTR *);
static std::wstring take(LPWSTR s) { std::wstring r = s ? s : L""; CoTaskMemFree(s); return r; }
static std::wstring source() { LPWSTR s = nullptr; V->get_Source(&s); return take(s); }
static void script(PCWSTR js, std::function<void(HRESULT, std::wstring)> then)
{
    V->ExecuteScript(js, new H<ICoreWebView2ExecuteScriptCompletedHandler, HRESULT, LPCWSTR>([then](HRESULT h, LPCWSTR j) { then(h, j ? j : L"?"); }));
}
static void finish() { SAY(bad ? "FAILED %d" : "PASSED", bad); ExitProcess(bad ? 1 : 0); }
static bool cancel, popup_deferred;

static void next()
{
    switch (++step) {
    case 1: CHECK(V->Navigate(L"no scheme") == E_INVALIDARG); V->Navigate(L"https://example.test/start?q=1"); break;
    case 2:
        CHECK(source() == L"https://example.test/start?q=1");
        { LPWSTR t = nullptr; V->get_DocumentTitle(&t); CHECK(take(t) == L"T\x00edtle \x2713"); BOOL b = 0; V->get_CanGoBack(&b); CHECK(b); }
        script(L"1+1", [](HRESULT h, std::wstring j) { CHECK(h == S_OK && j == L"{\"got\":\"1+1\"}"); next(); });
        break;
    case 3: script(L"big", [](HRESULT h, std::wstring j) { CHECK(h == S_OK && j.size() == 3000002 && j[5] == 0xe9); next(); }); break;
    case 4: V->PostWebMessageAsString(L"text \"quoted\" \x2713"); break;
    case 5: V->PostWebMessageAsJson(L"{\"a\":[1,2]}"); break;
    case 6:
        V->AddScriptToExecuteOnDocumentCreated(L"window.x=1", new H<ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler, HRESULT, LPCWSTR>([](HRESULT h, LPCWSTR id) {
            CHECK(h == S_OK && id && *id);
            CHECK(V->RemoveScriptToExecuteOnDocumentCreated(id) == S_OK);
            next();
        }));
        break;
    case 7: {
        ICoreWebView2_2 *v2 = nullptr;
        CHECK(V->QueryInterface(IID_ICoreWebView2_2, (void **)&v2) == S_OK);
        v2->get_CookieManager(&J);
        v2->Release();
        ICoreWebView2Cookie *c = nullptr;
        J->CreateCookie(L"session", L"abc", L"example.test", L"/", &c);
        c->put_IsSecure(TRUE);
        J->AddOrUpdateCookie(c);
        c->Release();
        J->GetCookies(L"https://example.test/", new H<ICoreWebView2GetCookiesCompletedHandler, HRESULT, ICoreWebView2CookieList *>([](HRESULT h, ICoreWebView2CookieList *l) {
            UINT32 n = 0;
            ICoreWebView2Cookie *k = nullptr;
            if (l) { l->get_Count(&n); l->GetValueAtIndex(0, &k); }
            CHECK(h == S_OK && n == 1 && k);
            if (k) { LPWSTR s = nullptr; BOOL sec = 0, ses = 0; k->get_Value(&s); k->get_IsSecure(&sec); k->get_IsSession(&ses); CHECK(take(s) == L"abc" && sec && ses); k->Release(); }
            next();
        }));
        break;
    }
    case 8: script(L"popup", [](HRESULT, std::wstring) {}); break;                 // NewWindowRequested, answered later
    case 9: script(L"close", [](HRESULT, std::wstring) {}); break;                 // WindowCloseRequested
    case 10: cancel = true; V->Navigate(L"bambustudio://open?file=x"); break;      // the program takes the address itself
    case 11: CHECK(source() == L"https://example.test/start?q=1"); V->NavigateToString(L"<h1>hi</h1>"); break;
    case 12: script(L"die", [](HRESULT h, std::wstring) { CHECK(h == E_ABORT); }); break;
    case 13: {                                                                     // place: a window over the page, then hidden
        HWND over = CreateWindowExW(WS_EX_TOPMOST, L"h", L"over", WS_POPUP | WS_VISIBLE, 100, 100, 50, 40, nullptr, nullptr, nullptr, nullptr);
        SetTimer(W, 2, 600, nullptr);
        (void)over;
        break;
    }
    case 14: C->put_ZoomFactor(1.5); C->put_IsVisible(FALSE); SetTimer(W, 2, 300, nullptr); break;
    case 15:
        script(L"never", [](HRESULT h, std::wstring) { CHECK(h == E_ABORT); });
        C->Close();
        CHECK(FAILED(V->Navigate(L"https://example.test/after")));
        J->Release(); V->Release(); C->Release();
        finish();
    }
}

static void ready(ICoreWebView2Controller *k)
{
    C = k; C->AddRef();
    C->get_CoreWebView2(&V);
    RECT r;
    GetClientRect(W, &r);
    C->put_Bounds(r);
    EventRegistrationToken t;
    V->add_NavigationStarting(new H<ICoreWebView2NavigationStartingEventHandler, ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *>([](ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *a) {
        if (cancel) { LPWSTR u = nullptr; a->get_Uri(&u); CHECK(take(u) == L"bambustudio://open?file=x"); a->put_Cancel(TRUE); }
    }), &t);
    V->add_NavigationCompleted(new H<ICoreWebView2NavigationCompletedEventHandler, ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *>([](ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *a) {
        BOOL ok = 0;
        COREWEBVIEW2_WEB_ERROR_STATUS s;
        a->get_IsSuccess(&ok); a->get_WebErrorStatus(&s);
        if (cancel) { CHECK(!ok && s == COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED); cancel = false; } else CHECK(ok);
        next();
    }), &t);
    V->add_WebMessageReceived(new H<ICoreWebView2WebMessageReceivedEventHandler, ICoreWebView2 *, ICoreWebView2WebMessageReceivedEventArgs *>([](ICoreWebView2 *, ICoreWebView2WebMessageReceivedEventArgs *a) {
        LPWSTR j = nullptr, s = nullptr;
        a->get_WebMessageAsJson(&j);
        HRESULT h = a->TryGetWebMessageAsString(&s);
        if (step == 4) CHECK(h == S_OK && take(s) == L"text \"quoted\" \x2713");
        else CHECK(h == E_INVALIDARG && take(j) == L"{\"a\":[1,2]}");
        next();
    }), &t);
    V->add_NewWindowRequested(new H<ICoreWebView2NewWindowRequestedEventHandler, ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *>([](ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *a) {
        LPWSTR u = nullptr;
        a->get_Uri(&u);
        CHECK(take(u) == L"https://example.test/popup");
        ICoreWebView2Deferral *d = nullptr;
        a->GetDeferral(&d);
        a->put_Handled(TRUE);
        d->Complete(); d->Release();
        next();
    }), &t);
    V->add_WindowCloseRequested(new H<ICoreWebView2WindowCloseRequestedEventHandler, ICoreWebView2 *, IUnknown *>([](ICoreWebView2 *, IUnknown *) { SAY("ok   close asked"); next(); }), &t);
    V->add_ProcessFailed(new H<ICoreWebView2ProcessFailedEventHandler, ICoreWebView2 *, ICoreWebView2ProcessFailedEventArgs *>([](ICoreWebView2 *, ICoreWebView2ProcessFailedEventArgs *a) {
        COREWEBVIEW2_PROCESS_FAILED_KIND k;
        a->get_ProcessFailedKind(&k);
        if (step == 12) { CHECK(k == COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED); next(); }
        else SAY("process failed kind %d", (int)k);
        if (getenv("PROGRAM_WAITS")) ExitProcess(k == COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED ? 0 : 1);
    }), &t);
    if (getenv("PROGRAM_WAITS")) { SAY("waiting"); return; }
    next();
}

int main()
{
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    WNDCLASSW c = {};
    c.lpfnWndProc = DefWindowProcW;
    c.lpszClassName = L"h";
    RegisterClassW(&c);
    W = CreateWindowW(L"h", L"h", WS_POPUP | WS_VISIBLE, 50, 60, 600, 400, nullptr, nullptr, nullptr, nullptr);
    HMODULE m = LoadLibraryA("WebView2Loader.dll");
    Make make = (Make)(void *)GetProcAddress(m, "CreateCoreWebView2EnvironmentWithOptions");
    Version version = (Version)(void *)GetProcAddress(m, "GetAvailableCoreWebView2BrowserVersionString");
    if (!make || !version) { SAY("no loader"); return 2; }
    LPWSTR v = nullptr;
    HRESULT hv = version(nullptr, &v);
    SAY("version %lx %ls", hv, v ? v : L"-");
    HRESULT hr = make(nullptr, L"C:\\data", nullptr, new H<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler, HRESULT, ICoreWebView2Environment *>([](HRESULT h, ICoreWebView2Environment *e) {
        SAY("environment %lx", h);
        if (!e) ExitProcess(3);
        HRESULT h2 = e->CreateCoreWebView2Controller(W, new H<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler, HRESULT, ICoreWebView2Controller *>([](HRESULT h, ICoreWebView2Controller *k) {
            SAY("controller %lx", h);
            if (!k) ExitProcess(4);
            ready(k);
        }));
        if (FAILED(h2)) { SAY("controller refused %lx", h2); ExitProcess(4); }
    }));
    if (FAILED(hr)) { SAY("environment refused %lx", hr); return 3; }
    SetTimer(W, 1, 20000, nullptr);
    MSG g;
    while (GetMessageW(&g, nullptr, 0, 0)) {
        if (g.message == WM_TIMER && g.hwnd == W) {
            KillTimer(W, g.wParam);
            if (g.wParam == 1) { SAY("FAIL stuck at step %d", step); ExitProcess(5); }
            next();
            continue;
        }
        TranslateMessage(&g);
        DispatchMessageW(&g);
    }
}
