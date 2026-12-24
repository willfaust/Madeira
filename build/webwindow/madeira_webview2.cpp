// SPDX-License-Identifier: GPL-3.0-or-later
//
// webview2loader.dll for Madeira ([web-window]): programs that show web pages with Microsoft Edge WebView2 get
// this in place of the loader they ship, and the page is shown by iOS's own WebKit (app/Madeira/WebWindow.swift).
//
// Why: Microsoft's runtime reserves six 32 GB blocks of address space, each on a 32 GB boundary, and a session
// here has room for two, so the real runtime cannot start (measured 2026-12-23, build/webwindow/README.md).
//
// How: the app listens on 127.0.0.1 for this session only and puts the port and a random key in the environment
// (MADEIRA_WEB_WINDOW_PORT / _KEY). This DLL connects, sends what the program asks for as small frames
// (wire format: README.md) and turns the answers into the WebView2 callbacks, always on the thread that made the
// view, from its message loop, as Microsoft's does.
//
// PRIVACY: page addresses, page messages, script text, cookies and typed text pass through here. None of it is
// ever logged: the only log line is the program connecting. Keep it so (tests/host/check-web-window.py).
#include <initguid.h>
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <objbase.h>
#include <stdio.h>
#include <stdint.h>
#include <algorithm>
#include <map>
#include <string>
#include <utility>
#include <vector>
#include "include/WebView2.h"
#include "webview2_stubs.h"

static const wchar_t kVersion[] = L"131.0.2903.86";   // the API level answered for, not a browser that is installed
static HINSTANCE g_module;

// ---------------------------------------------------------------- text

static std::string utf8(LPCWSTR s)
{
    if (!s || !*s) return {};
    int n = WideCharToMultiByte(CP_UTF8, 0, s, -1, nullptr, 0, nullptr, nullptr);
    std::string r(n, 0);
    WideCharToMultiByte(CP_UTF8, 0, s, -1, &r[0], n, nullptr, nullptr);
    r.resize(n - 1);
    return r;
}
static std::wstring wide(const std::string &s)
{
    if (s.empty()) return {};
    int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
    std::wstring r(n, 0);
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), &r[0], n);
    return r;
}
static HRESULT give(const std::wstring &s, LPWSTR *out)
{
    if (!out) return E_POINTER;
    size_t n = (s.size() + 1) * sizeof(wchar_t);
    *out = (LPWSTR)CoTaskMemAlloc(n);
    if (!*out) return E_OUTOFMEMORY;
    memcpy(*out, s.c_str(), n);
    return S_OK;
}
template <class T, class V> static HRESULT give(T *out, V v)
{
    if (!out) return E_POINTER;
    *out = (T)v;
    return S_OK;
}

// ---------------------------------------------------------------- wire (README.md)

enum Op : uint8_t {
    // program to app
    OP_HELLO = 1, OP_CREATE, OP_CLOSE, OP_BOUNDS, OP_NAVIGATE, OP_HTML, OP_SCRIPT, OP_ADD_SCRIPT, OP_REMOVE_SCRIPT,
    OP_POST, OP_GO, OP_SETTING, OP_ANSWER, OP_COOKIES, OP_FOCUS,
    // app to program
    OP_RESULT = 65, OP_NAV_START, OP_NAV_DONE, OP_STATE, OP_MESSAGE, OP_NEW_WINDOW, OP_DOM_LOADED, OP_CLOSE_ASKED,
    OP_FAILED, OP_COMMIT,
};
struct Frame {
    uint8_t op = 0;
    uint32_t view = 0, id = 0;
    std::vector<std::string> f;
    const std::string &at(size_t i) const { static const std::string none; return i < f.size() ? f[i] : none; }
    bool on(size_t i) const { return at(i) == "1"; }
};
static const uint32_t kMaxBody = 64u << 20;

static void put32(std::string &s, uint32_t v) { s.append((const char *)&v, 4); }
static std::string pack(uint8_t op, uint32_t view, uint32_t id, const std::vector<std::string> &fields)
{
    std::string b;
    b.push_back((char)op);
    put32(b, view);
    put32(b, id);
    for (auto &x : fields) { put32(b, (uint32_t)x.size()); b += x; }
    std::string s;
    put32(s, (uint32_t)b.size());
    return s + b;
}
static bool unpack(const std::string &b, Frame &out)
{
    if (b.size() < 9) return false;
    out.op = (uint8_t)b[0];
    memcpy(&out.view, b.data() + 1, 4);
    memcpy(&out.id, b.data() + 5, 4);
    for (size_t p = 9; p < b.size();) {
        uint32_t n;
        if (b.size() - p < 4) return false;
        memcpy(&n, b.data() + p, 4);
        p += 4;
        if (n > b.size() - p) return false;
        out.f.emplace_back(b, p, n);
        p += n;
    }
    return true;
}

// ---------------------------------------------------------------- the connection (one per process)

static CRITICAL_SECTION g_lock;                 // g_sock, g_routes, g_waiting
static CRITICAL_SECTION g_send;                 // whole frames, in order
static SOCKET g_sock = INVALID_SOCKET;
static std::map<uint32_t, HWND> g_routes;       // view -> the message window of the thread that made it
static LONG g_next = 0;
#define WM_WEB_FRAME (WM_APP + 0x3a1)

static uint32_t next_id() { return (uint32_t)InterlockedIncrement(&g_next); }

static void route(uint32_t view, HWND wnd)
{
    EnterCriticalSection(&g_lock);
    if (wnd) g_routes[view] = wnd; else g_routes.erase(view);
    LeaveCriticalSection(&g_lock);
}
static void deliver(Frame *fr)
{
    EnterCriticalSection(&g_lock);
    auto it = g_routes.find(fr->view);
    HWND to = it == g_routes.end() ? nullptr : it->second;
    LeaveCriticalSection(&g_lock);
    if (!to || !PostMessageW(to, WM_WEB_FRAME, 0, (LPARAM)fr)) delete fr;
}
static bool send_all(SOCKET s, const std::string &d)
{
    size_t done = 0;
    while (done < d.size()) {
        int n = send(s, d.data() + done, (int)std::min<size_t>(d.size() - done, 1 << 20), 0);
        if (n <= 0) return false;
        done += n;
    }
    return true;
}
static bool recv_all(SOCKET s, char *p, size_t n)
{
    while (n) {
        int got = recv(s, p, (int)std::min<size_t>(n, 1 << 20), 0);
        if (got <= 0) return false;
        p += got;
        n -= got;
    }
    return true;
}
static bool say(uint8_t op, uint32_t view, uint32_t id, const std::vector<std::string> &fields = {})
{
    std::string d = pack(op, view, id, fields);
    if (d.size() - 4 > kMaxBody) return false;
    EnterCriticalSection(&g_send);
    bool ok = g_sock != INVALID_SOCKET && send_all(g_sock, d);
    LeaveCriticalSection(&g_send);
    return ok;
}
static DWORD WINAPI reader(void *arg)
{
    SOCKET s = (SOCKET)(UINT_PTR)arg;
    for (;;) {
        uint32_t n;
        if (!recv_all(s, (char *)&n, 4) || n > kMaxBody) break;
        std::string b(n, 0);
        if (n && !recv_all(s, &b[0], n)) break;
        Frame *fr = new Frame;
        if (!unpack(b, *fr)) { delete fr; break; }
        deliver(fr);
    }
    // The app ended the connection (iOS suspended it, or the session is over): every view has lost its page.
    EnterCriticalSection(&g_send);
    closesocket(s);
    if (g_sock == s) g_sock = INVALID_SOCKET;
    LeaveCriticalSection(&g_send);
    EnterCriticalSection(&g_lock);
    std::vector<uint32_t> views;
    for (auto &r : g_routes) views.push_back(r.first);
    LeaveCriticalSection(&g_lock);
    for (uint32_t v : views) {
        Frame *fr = new Frame;
        fr->op = OP_FAILED;
        fr->view = v;
        fr->f = { "app" };
        deliver(fr);
    }
    return 0;
}
static bool env_text(const wchar_t *name, std::wstring &out)
{
    wchar_t b[256];
    DWORD n = GetEnvironmentVariableW(name, b, 256);
    if (!n || n >= 256) return false;
    out.assign(b, n);
    return true;
}
static bool offered()
{
    std::wstring port, key;
    return env_text(L"MADEIRA_WEB_WINDOW_PORT", port) && env_text(L"MADEIRA_WEB_WINDOW_KEY", key);
}
static bool connect_app()
{
    EnterCriticalSection(&g_send);
    bool have = g_sock != INVALID_SOCKET;
    std::wstring port, key;
    if (!have && env_text(L"MADEIRA_WEB_WINDOW_PORT", port) && env_text(L"MADEIRA_WEB_WINDOW_KEY", key)) {
        WSADATA w;
        WSAStartup(MAKEWORD(2, 2), &w);
        SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        sockaddr_in a = {};
        a.sin_family = AF_INET;
        a.sin_port = htons((u_short)_wtoi(port.c_str()));
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (s != INVALID_SOCKET && !connect(s, (sockaddr *)&a, sizeof(a))) {
            BOOL on = TRUE;
            setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&on, sizeof(on));
            wchar_t exe[MAX_PATH * 2] = {};
            GetModuleFileNameW(nullptr, exe, MAX_PATH * 2 - 1);
            wchar_t *slash = wcsrchr(exe, L'\\');
            std::string name = utf8(slash ? slash + 1 : exe);
            if (slash) *slash = 0;
            if (send_all(s, pack(OP_HELLO, 0, 1, { utf8(key.c_str()), name, utf8(exe) }))) {
                g_sock = s;
                have = true;
                CloseHandle(CreateThread(nullptr, 0, reader, (void *)(UINT_PTR)s, 0, nullptr));
                fprintf(stderr, "[web-window] %s: asks the app to show its web pages\n", name.c_str());
                fflush(stderr);
            }
        }
        if (!have && s != INVALID_SOCKET) closesocket(s);
    }
    LeaveCriticalSection(&g_send);
    return have;
}

// ---------------------------------------------------------------- COM helpers

template <class Stub> struct Obj : Stub {
    LONG refs = 1;
    virtual ~Obj() {}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID i, void **p) override
    {
        if (!p) return E_POINTER;
        if (i == IID_IUnknown || Stub::Is(i)) { *p = static_cast<Stub *>(this); this->AddRef(); return S_OK; }
        *p = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&refs); }
    ULONG STDMETHODCALLTYPE Release() override
    {
        LONG n = InterlockedDecrement(&refs);
        if (!n) { refs = 0x40000000; this->last(); delete this; }   // last() may hand this object out once more
        return n;
    }
    virtual void last() {}
};
template <class T> struct Ref {
    T *p = nullptr;
    Ref() {}
    Ref(T *q) : p(q) { if (p) p->AddRef(); }
    Ref(const Ref &o) : Ref(o.p) {}
    Ref(Ref &&o) : p(o.p) { o.p = nullptr; }
    Ref &operator=(Ref o) { std::swap(p, o.p); return *this; }
    ~Ref() { if (p) p->Release(); }
    T *operator->() const { return p; }
    explicit operator bool() const { return p != nullptr; }
};
template <class H> struct Event {
    std::vector<std::pair<INT64, Ref<H>>> list;
    INT64 last = 0;
    HRESULT add(H *h, EventRegistrationToken *t)
    {
        if (!h) return E_POINTER;
        list.push_back({ ++last, Ref<H>(h) });
        if (t) t->value = last;
        return S_OK;
    }
    HRESULT remove(EventRegistrationToken t)
    {
        for (size_t i = 0; i < list.size(); i++)
            if (list[i].first == t.value) { list.erase(list.begin() + i); break; }
        return S_OK;
    }
    template <class S, class A> void fire(S *sender, A *args)
    {
        auto copy = list;   // a handler may remove itself or add another
        for (auto &h : copy) h.second->Invoke(sender, args);
    }
};
#define EVENT(Name, member) \
    HRESULT STDMETHODCALLTYPE add_##Name(ICoreWebView2##member *h, EventRegistrationToken *t) override { return on##Name.add(h, t); } \
    HRESULT STDMETHODCALLTYPE remove_##Name(EventRegistrationToken t) override { return on##Name.remove(t); } \
    Event<ICoreWebView2##member> on##Name;

struct Deferral : Obj<Stub_ICoreWebView2Deferral> {
    IUnknown *owner;
    void (*done)(IUnknown *);
    Deferral(IUnknown *o, void (*d)(IUnknown *)) : owner(o), done(d) { owner->AddRef(); }
    HRESULT STDMETHODCALLTYPE Complete() override
    {
        IUnknown *o = owner;
        owner = nullptr;
        if (o) { done(o); o->Release(); }
        return S_OK;
    }
    void last() override { Complete(); }   // released without Complete(): the page must not hang
};

// ---------------------------------------------------------------- event arguments

struct NoHeaders : Obj<Stub_ICoreWebView2HttpRequestHeaders> {
    HRESULT STDMETHODCALLTYPE Contains(LPCWSTR, BOOL *v) override { return give(v, FALSE); }
};
struct NavStartArgs : Obj<Stub_ICoreWebView2NavigationStartingEventArgs2> {
    std::wstring uri;
    BOOL user = FALSE, redirect = FALSE, cancel = FALSE;
    UINT64 nav = 0;
    HRESULT STDMETHODCALLTYPE get_Uri(LPWSTR *v) override { return give(uri, v); }
    HRESULT STDMETHODCALLTYPE get_IsUserInitiated(BOOL *v) override { return give(v, user); }
    HRESULT STDMETHODCALLTYPE get_IsRedirected(BOOL *v) override { return give(v, redirect); }
    HRESULT STDMETHODCALLTYPE get_RequestHeaders(ICoreWebView2HttpRequestHeaders **v) override
    {
        if (!v) return E_POINTER;
        *v = new NoHeaders;   // WebKit does not say which headers it will send
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE get_Cancel(BOOL *v) override { return give(v, cancel); }
    HRESULT STDMETHODCALLTYPE put_Cancel(BOOL v) override { cancel = v; return S_OK; }
    HRESULT STDMETHODCALLTYPE get_NavigationId(UINT64 *v) override { return give(v, nav); }
};
struct NavDoneArgs : Obj<Stub_ICoreWebView2NavigationCompletedEventArgs2> {
    BOOL ok = FALSE;
    int status = 0, http = 0;
    UINT64 nav = 0;
    HRESULT STDMETHODCALLTYPE get_IsSuccess(BOOL *v) override { return give(v, ok); }
    HRESULT STDMETHODCALLTYPE get_WebErrorStatus(COREWEBVIEW2_WEB_ERROR_STATUS *v) override { return give(v, status); }
    HRESULT STDMETHODCALLTYPE get_NavigationId(UINT64 *v) override { return give(v, nav); }
    HRESULT STDMETHODCALLTYPE get_HttpStatusCode(int *v) override { return give(v, http); }
};
struct SourceArgs : Obj<Stub_ICoreWebView2SourceChangedEventArgs> {
    BOOL fresh = FALSE;
    HRESULT STDMETHODCALLTYPE get_IsNewDocument(BOOL *v) override { return give(v, fresh); }
};
struct LoadingArgs : Obj<Stub_ICoreWebView2ContentLoadingEventArgs> {
    UINT64 nav = 0;
    HRESULT STDMETHODCALLTYPE get_IsErrorPage(BOOL *v) override { return give(v, FALSE); }
    HRESULT STDMETHODCALLTYPE get_NavigationId(UINT64 *v) override { return give(v, nav); }
};
struct DomArgs : Obj<Stub_ICoreWebView2DOMContentLoadedEventArgs> {
    UINT64 nav = 0;
    HRESULT STDMETHODCALLTYPE get_NavigationId(UINT64 *v) override { return give(v, nav); }
};
struct MessageArgs : Obj<Stub_ICoreWebView2WebMessageReceivedEventArgs> {
    std::wstring source, json, text;
    bool isText = false;
    HRESULT STDMETHODCALLTYPE get_Source(LPWSTR *v) override { return give(source, v); }
    HRESULT STDMETHODCALLTYPE get_WebMessageAsJson(LPWSTR *v) override { return give(json, v); }
    HRESULT STDMETHODCALLTYPE TryGetWebMessageAsString(LPWSTR *v) override
    {
        if (isText) return give(text, v);
        if (v) *v = nullptr;
        return E_INVALIDARG;   // as documented: the message is not a string
    }
};
struct FailedArgs : Obj<Stub_ICoreWebView2ProcessFailedEventArgs2> {
    COREWEBVIEW2_PROCESS_FAILED_KIND kind = COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED;
    HRESULT STDMETHODCALLTYPE get_ProcessFailedKind(COREWEBVIEW2_PROCESS_FAILED_KIND *v) override { return give(v, kind); }
    HRESULT STDMETHODCALLTYPE get_Reason(COREWEBVIEW2_PROCESS_FAILED_REASON *v) override { return give(v, COREWEBVIEW2_PROCESS_FAILED_REASON_UNEXPECTED); }
    HRESULT STDMETHODCALLTYPE get_ExitCode(int *v) override { return give(v, 1); }
    HRESULT STDMETHODCALLTYPE get_ProcessDescription(LPWSTR *v) override { return give(std::wstring(), v); }
};
struct Features : Obj<Stub_ICoreWebView2WindowFeatures> {
    HRESULT STDMETHODCALLTYPE get_HasPosition(BOOL *v) override { return give(v, FALSE); }
    HRESULT STDMETHODCALLTYPE get_HasSize(BOOL *v) override { return give(v, FALSE); }
    HRESULT STDMETHODCALLTYPE get_Left(UINT32 *v) override { return give(v, 0); }
    HRESULT STDMETHODCALLTYPE get_Top(UINT32 *v) override { return give(v, 0); }
    HRESULT STDMETHODCALLTYPE get_Height(UINT32 *v) override { return give(v, 0); }
    HRESULT STDMETHODCALLTYPE get_Width(UINT32 *v) override { return give(v, 0); }
    HRESULT STDMETHODCALLTYPE get_ShouldDisplayMenuBar(BOOL *v) override { return give(v, TRUE); }
    HRESULT STDMETHODCALLTYPE get_ShouldDisplayStatus(BOOL *v) override { return give(v, TRUE); }
    HRESULT STDMETHODCALLTYPE get_ShouldDisplayToolbar(BOOL *v) override { return give(v, TRUE); }
    HRESULT STDMETHODCALLTYPE get_ShouldDisplayScrollBars(BOOL *v) override { return give(v, TRUE); }
};
struct WebView;
struct NewWindowArgs : Obj<Stub_ICoreWebView2NewWindowRequestedEventArgs2> {
    std::wstring uri, name;
    uint32_t view = 0, id = 0;
    BOOL user = FALSE, handled = FALSE;
    Ref<ICoreWebView2> target;
    bool deferred = false, answered = false;
    HRESULT STDMETHODCALLTYPE get_Uri(LPWSTR *v) override { return give(uri, v); }
    HRESULT STDMETHODCALLTYPE get_Name(LPWSTR *v) override { return give(name, v); }
    HRESULT STDMETHODCALLTYPE get_IsUserInitiated(BOOL *v) override { return give(v, user); }
    HRESULT STDMETHODCALLTYPE get_Handled(BOOL *v) override { return give(v, handled); }
    HRESULT STDMETHODCALLTYPE put_Handled(BOOL v) override { handled = v; return S_OK; }
    HRESULT STDMETHODCALLTYPE put_NewWindow(ICoreWebView2 *v) override { target = Ref<ICoreWebView2>(v); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_NewWindow(ICoreWebView2 **v) override
    {
        if (!v) return E_POINTER;
        *v = target.p;
        if (*v) (*v)->AddRef();
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE get_WindowFeatures(ICoreWebView2WindowFeatures **v) override
    {
        if (!v) return E_POINTER;
        *v = new Features;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetDeferral(ICoreWebView2Deferral **v) override
    {
        if (!v) return E_POINTER;
        deferred = true;
        *v = new Deferral(this, [](IUnknown *me) { static_cast<NewWindowArgs *>(static_cast<Stub_ICoreWebView2NewWindowRequestedEventArgs2 *>(me))->answer(); });
        return S_OK;
    }
    void answer();
};

// ---------------------------------------------------------------- settings, profile, cookies

struct Settings : Obj<Stub_ICoreWebView2Settings9> {
    uint32_t view = 0;
    std::wstring agent;
#define FLAG(Name, start, send) \
    BOOL v##Name = start; \
    HRESULT STDMETHODCALLTYPE get_##Name(BOOL *v) override { return give(v, v##Name); } \
    HRESULT STDMETHODCALLTYPE put_##Name(BOOL v) override \
    { v##Name = v; if (send) say(OP_SETTING, view, 0, { send, v ? "1" : "0" }); return S_OK; }
#define NONE ((const char *)nullptr)
    FLAG(IsScriptEnabled, TRUE, "script")
    FLAG(IsWebMessageEnabled, TRUE, "messages")
    FLAG(AreDefaultScriptDialogsEnabled, TRUE, "dialogs")
    FLAG(IsStatusBarEnabled, TRUE, NONE)
    FLAG(AreDevToolsEnabled, TRUE, NONE)
    FLAG(AreDefaultContextMenusEnabled, TRUE, NONE)
    FLAG(AreHostObjectsAllowed, TRUE, NONE)
    FLAG(IsZoomControlEnabled, TRUE, NONE)
    FLAG(IsBuiltInErrorPageEnabled, TRUE, NONE)
    FLAG(AreBrowserAcceleratorKeysEnabled, TRUE, NONE)
    FLAG(IsPasswordAutosaveEnabled, FALSE, NONE)
    FLAG(IsGeneralAutofillEnabled, TRUE, NONE)
    FLAG(IsPinchZoomEnabled, TRUE, NONE)
    FLAG(IsSwipeNavigationEnabled, TRUE, NONE)
    FLAG(IsReputationCheckingRequired, TRUE, NONE)
    FLAG(IsNonClientRegionSupportEnabled, FALSE, NONE)
    HRESULT STDMETHODCALLTYPE get_HiddenPdfToolbarItems(COREWEBVIEW2_PDF_TOOLBAR_ITEMS *v) override { return give(v, 0); }
    HRESULT STDMETHODCALLTYPE get_UserAgent(LPWSTR *v) override { return give(agent, v); }
    HRESULT STDMETHODCALLTYPE put_UserAgent(LPCWSTR v) override
    {
        agent = v ? v : L"";
        say(OP_SETTING, view, 0, { "agent", utf8(v) });
        return S_OK;
    }
};
struct Profile : Obj<Stub_ICoreWebView2Profile> {
    uint32_t view = 0;
    BOOL priv = FALSE;
    std::wstring folder;
    int scheme = 0;
    HRESULT STDMETHODCALLTYPE get_ProfileName(LPWSTR *v) override { return give(std::wstring(L"Default"), v); }
    HRESULT STDMETHODCALLTYPE get_IsInPrivateModeEnabled(BOOL *v) override { return give(v, priv); }
    HRESULT STDMETHODCALLTYPE get_ProfilePath(LPWSTR *v) override { return give(folder, v); }
    HRESULT STDMETHODCALLTYPE get_DefaultDownloadFolderPath(LPWSTR *v) override { return give(std::wstring(), v); }
    HRESULT STDMETHODCALLTYPE get_PreferredColorScheme(COREWEBVIEW2_PREFERRED_COLOR_SCHEME *v) override { return give(v, scheme); }
    HRESULT STDMETHODCALLTYPE put_PreferredColorScheme(COREWEBVIEW2_PREFERRED_COLOR_SCHEME v) override
    {
        scheme = v;
        say(OP_SETTING, view, 0, { "scheme", v == COREWEBVIEW2_PREFERRED_COLOR_SCHEME_DARK ? "dark" : v == COREWEBVIEW2_PREFERRED_COLOR_SCHEME_LIGHT ? "light" : "auto" });
        return S_OK;
    }
};
struct Cookie : Obj<Stub_ICoreWebView2Cookie> {
    std::wstring name, value, domain, path;
    double expires = -1;   // -1: a session cookie, as documented
    BOOL http = FALSE, secure = FALSE;
    int site = COREWEBVIEW2_COOKIE_SAME_SITE_KIND_LAX;
    HRESULT STDMETHODCALLTYPE get_Name(LPWSTR *v) override { return give(name, v); }
    HRESULT STDMETHODCALLTYPE get_Value(LPWSTR *v) override { return give(value, v); }
    HRESULT STDMETHODCALLTYPE put_Value(LPCWSTR v) override { value = v ? v : L""; return S_OK; }
    HRESULT STDMETHODCALLTYPE get_Domain(LPWSTR *v) override { return give(domain, v); }
    HRESULT STDMETHODCALLTYPE get_Path(LPWSTR *v) override { return give(path, v); }
    HRESULT STDMETHODCALLTYPE get_Expires(double *v) override { return give(v, expires); }
    HRESULT STDMETHODCALLTYPE put_Expires(double v) override { expires = v; return S_OK; }
    HRESULT STDMETHODCALLTYPE get_IsHttpOnly(BOOL *v) override { return give(v, http); }
    HRESULT STDMETHODCALLTYPE put_IsHttpOnly(BOOL v) override { http = v; return S_OK; }
    HRESULT STDMETHODCALLTYPE get_SameSite(COREWEBVIEW2_COOKIE_SAME_SITE_KIND *v) override { return give(v, site); }
    HRESULT STDMETHODCALLTYPE put_SameSite(COREWEBVIEW2_COOKIE_SAME_SITE_KIND v) override { site = v; return S_OK; }
    HRESULT STDMETHODCALLTYPE get_IsSecure(BOOL *v) override { return give(v, secure); }
    HRESULT STDMETHODCALLTYPE put_IsSecure(BOOL v) override { secure = v; return S_OK; }
    HRESULT STDMETHODCALLTYPE get_IsSession(BOOL *v) override { return give(v, expires < 0); }
};
struct CookieList : Obj<Stub_ICoreWebView2CookieList> {
    std::vector<Ref<ICoreWebView2Cookie>> list;
    HRESULT STDMETHODCALLTYPE get_Count(UINT32 *v) override { return give(v, list.size()); }
    HRESULT STDMETHODCALLTYPE GetValueAtIndex(UINT32 i, ICoreWebView2Cookie **v) override
    {
        if (!v) return E_POINTER;
        *v = nullptr;
        if (i >= list.size()) return E_INVALIDARG;
        *v = list[i].p;
        (*v)->AddRef();
        return S_OK;
    }
};
struct Cookies : Obj<Stub_ICoreWebView2CookieManager> {
    Ref<WebView> web;
    Cookies(WebView *w);
    HRESULT STDMETHODCALLTYPE CreateCookie(LPCWSTR n, LPCWSTR v, LPCWSTR d, LPCWSTR p, ICoreWebView2Cookie **out) override
    {
        if (!out || !n || !*n) return E_INVALIDARG;
        Cookie *c = new Cookie;
        c->name = n; c->value = v ? v : L""; c->domain = d ? d : L""; c->path = p && *p ? p : L"/";
        *out = c;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE CopyCookie(ICoreWebView2Cookie *from, ICoreWebView2Cookie **out) override;
    HRESULT STDMETHODCALLTYPE GetCookies(LPCWSTR uri, ICoreWebView2GetCookiesCompletedHandler *h) override;
    HRESULT STDMETHODCALLTYPE AddOrUpdateCookie(ICoreWebView2Cookie *c) override;
    HRESULT STDMETHODCALLTYPE DeleteCookie(ICoreWebView2Cookie *c) override;
    HRESULT STDMETHODCALLTYPE DeleteCookies(LPCWSTR name, LPCWSTR uri) override;
    HRESULT STDMETHODCALLTYPE DeleteCookiesWithDomainAndPath(LPCWSTR name, LPCWSTR domain, LPCWSTR path) override;
    HRESULT STDMETHODCALLTYPE DeleteAllCookies() override;
};

// ---------------------------------------------------------------- environment and options

struct Options : Obj<Stub_ICoreWebView2ControllerOptions> {
    BOOL priv = FALSE;
    std::wstring name;
    HRESULT STDMETHODCALLTYPE get_ProfileName(LPWSTR *v) override { return give(name, v); }
    HRESULT STDMETHODCALLTYPE put_ProfileName(LPCWSTR v) override { name = v ? v : L""; return S_OK; }
    HRESULT STDMETHODCALLTYPE get_IsInPrivateModeEnabled(BOOL *v) override { return give(v, priv); }
    HRESULT STDMETHODCALLTYPE put_IsInPrivateModeEnabled(BOOL v) override { priv = v; return S_OK; }
};
struct Environment : Obj<Stub_ICoreWebView2Environment10> {
    std::wstring folder, arguments;
    HRESULT open(HWND parent, BOOL priv, ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *h);
    HRESULT STDMETHODCALLTYPE CreateCoreWebView2Controller(HWND w, ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *h) override { return open(w, FALSE, h); }
    HRESULT STDMETHODCALLTYPE CreateCoreWebView2ControllerWithOptions(HWND w, ICoreWebView2ControllerOptions *o, ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *h) override
    {
        BOOL priv = FALSE;
        if (o) o->get_IsInPrivateModeEnabled(&priv);
        return open(w, priv, h);
    }
    HRESULT STDMETHODCALLTYPE CreateCoreWebView2ControllerOptions(ICoreWebView2ControllerOptions **v) override
    {
        if (!v) return E_POINTER;
        *v = new Options;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE get_BrowserVersionString(LPWSTR *v) override { return give(std::wstring(kVersion), v); }
    HRESULT STDMETHODCALLTYPE get_UserDataFolder(LPWSTR *v) override { return give(folder, v); }
};

// ---------------------------------------------------------------- the view

struct Controller;
struct Waiting {   // one answer that has not come back yet
    Ref<ICoreWebView2ExecuteScriptCompletedHandler> script;
    Ref<ICoreWebView2GetCookiesCompletedHandler> cookies;
};
struct WebView : Obj<Stub_ICoreWebView2_13> {
    uint32_t id = 0;
    Ref<Environment> env;
    Ref<Settings> settings;
    Ref<Profile> profile;
    bool open = true;
    std::wstring source = L"about:blank", title;
    BOOL back = FALSE, forward = FALSE;
    UINT64 nav = 0;
    std::map<uint32_t, Waiting> waiting;

    EVENT(NavigationStarting, NavigationStartingEventHandler)
    EVENT(FrameNavigationStarting, NavigationStartingEventHandler)
    EVENT(NavigationCompleted, NavigationCompletedEventHandler)
    EVENT(ContentLoading, ContentLoadingEventHandler)
    EVENT(SourceChanged, SourceChangedEventHandler)
    EVENT(HistoryChanged, HistoryChangedEventHandler)
    EVENT(DocumentTitleChanged, DocumentTitleChangedEventHandler)
    EVENT(DOMContentLoaded, DOMContentLoadedEventHandler)
    EVENT(WebMessageReceived, WebMessageReceivedEventHandler)
    EVENT(NewWindowRequested, NewWindowRequestedEventHandler)
    EVENT(WindowCloseRequested, WindowCloseRequestedEventHandler)
    EVENT(ProcessFailed, ProcessFailedEventHandler)

    HRESULT tell(uint8_t op, uint32_t n, const std::vector<std::string> &f = {})
    {
        if (!open) return HRESULT_FROM_WIN32(ERROR_INVALID_STATE);
        return say(op, id, n, f) ? S_OK : HRESULT_FROM_WIN32(ERROR_CONNECTION_ABORTED);
    }
    HRESULT STDMETHODCALLTYPE get_Settings(ICoreWebView2Settings **v) override { if (!v) return E_POINTER; *v = settings.p; (*v)->AddRef(); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_Profile(ICoreWebView2Profile **v) override { if (!v) return E_POINTER; *v = profile.p; (*v)->AddRef(); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_Environment(ICoreWebView2Environment **v) override { if (!v) return E_POINTER; *v = env.p; (*v)->AddRef(); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_CookieManager(ICoreWebView2CookieManager **v) override { if (!v) return E_POINTER; *v = new Cookies(this); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_Source(LPWSTR *v) override { return give(source, v); }
    HRESULT STDMETHODCALLTYPE get_DocumentTitle(LPWSTR *v) override { return give(title, v); }
    HRESULT STDMETHODCALLTYPE get_CanGoBack(BOOL *v) override { return give(v, back); }
    HRESULT STDMETHODCALLTYPE get_CanGoForward(BOOL *v) override { return give(v, forward); }
    HRESULT STDMETHODCALLTYPE get_ContainsFullScreenElement(BOOL *v) override { return give(v, FALSE); }
    HRESULT STDMETHODCALLTYPE get_BrowserProcessId(UINT32 *v) override { return give(v, GetCurrentProcessId()); }
    HRESULT STDMETHODCALLTYPE get_IsSuspended(BOOL *v) override { return give(v, FALSE); }
    HRESULT STDMETHODCALLTYPE get_IsMuted(BOOL *v) override { return give(v, FALSE); }
    HRESULT STDMETHODCALLTYPE get_IsDocumentPlayingAudio(BOOL *v) override { return give(v, FALSE); }
    HRESULT STDMETHODCALLTYPE Resume() override { return S_OK; }
    // Accepted, never raised: WebKit does not let an app answer https requests itself (README.md, "Not done").
    HRESULT STDMETHODCALLTYPE AddWebResourceRequestedFilter(const LPCWSTR, const COREWEBVIEW2_WEB_RESOURCE_CONTEXT) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE RemoveWebResourceRequestedFilter(const LPCWSTR, const COREWEBVIEW2_WEB_RESOURCE_CONTEXT) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE OpenDevToolsWindow() override { return S_OK; }

    HRESULT STDMETHODCALLTYPE Navigate(LPCWSTR u) override
    {
        // As Microsoft's: a full address with a scheme, else E_INVALIDARG (programs rely on it and add http:// themselves).
        if (!u || !wcschr(u, L':')) return E_INVALIDARG;
        return tell(OP_NAVIGATE, 0, { utf8(u) });
    }
    HRESULT STDMETHODCALLTYPE NavigateToString(LPCWSTR h) override { return h ? tell(OP_HTML, 0, { utf8(h) }) : E_INVALIDARG; }
    HRESULT STDMETHODCALLTYPE Reload() override { return tell(OP_GO, 0, { "reload" }); }
    HRESULT STDMETHODCALLTYPE GoBack() override { return tell(OP_GO, 0, { "back" }); }
    HRESULT STDMETHODCALLTYPE GoForward() override { return tell(OP_GO, 0, { "forward" }); }
    HRESULT STDMETHODCALLTYPE Stop() override { return tell(OP_GO, 0, { "stop" }); }
    HRESULT STDMETHODCALLTYPE PostWebMessageAsJson(LPCWSTR j) override { return j ? tell(OP_POST, 0, { "json", utf8(j) }) : E_INVALIDARG; }
    HRESULT STDMETHODCALLTYPE PostWebMessageAsString(LPCWSTR t) override { return t ? tell(OP_POST, 0, { "text", utf8(t) }) : E_INVALIDARG; }
    HRESULT STDMETHODCALLTYPE ExecuteScript(LPCWSTR js, ICoreWebView2ExecuteScriptCompletedHandler *h) override
    {
        if (!js) return E_INVALIDARG;
        uint32_t n = next_id();
        if (h) waiting[n].script = Ref<ICoreWebView2ExecuteScriptCompletedHandler>(h);
        HRESULT hr = tell(OP_SCRIPT, n, { utf8(js) });
        if (FAILED(hr)) waiting.erase(n);
        return hr;
    }
    HRESULT STDMETHODCALLTYPE AddScriptToExecuteOnDocumentCreated(LPCWSTR js, ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler *h) override;
    HRESULT STDMETHODCALLTYPE RemoveScriptToExecuteOnDocumentCreated(LPCWSTR s) override
    {
        return s ? tell(OP_REMOVE_SCRIPT, (uint32_t)_wtoi(s)) : E_INVALIDARG;
    }
    void frame(const Frame &fr);
    void failed(bool whole);
    void shut();
};

void NewWindowArgs::answer()
{
    if (answered) return;
    answered = true;
    std::string how = handled ? "handled" : "popup";
    if (target) {   // this DLL is the only maker of views, so the pointer is one of ours
        WebView *w = static_cast<WebView *>(static_cast<Stub_ICoreWebView2_13 *>(static_cast<ICoreWebView2_13 *>(target.p)));
        if (w->id != view) how = "view:" + std::to_string(w->id);
    }
    say(OP_ANSWER, view, id, { how });
}

// Runs a callback later on this thread's message loop, never from inside the call that asked for it.
#define WM_WEB_LATER (WM_APP + 0x3a2)
struct Later { virtual ~Later() {} virtual void run() = 0; };
template <class F> struct LaterF : Later { F f; LaterF(F g) : f(std::move(g)) {} void run() override { f(); } };
static HWND thread_window();
template <class F> static void later(F f)
{
    Later *l = new LaterF<F>(std::move(f));
    if (!PostMessageW(thread_window(), WM_WEB_LATER, 0, (LPARAM)l)) delete l;
}
HRESULT WebView::AddScriptToExecuteOnDocumentCreated(LPCWSTR js, ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler *h)
{
    if (!js) return E_INVALIDARG;
    uint32_t n = next_id();
    HRESULT hr = tell(OP_ADD_SCRIPT, n, { utf8(js) });
    if (SUCCEEDED(hr) && h) {
        Ref<ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler> keep(h);
        later([keep, n] { keep->Invoke(S_OK, std::to_wstring(n).c_str()); });
    }
    return hr;
}

// The controller owns a child window in the program's window. The page itself is drawn above it by the app; the
// window gives the page its place (watched, since the program may move any window around it), takes the focus and
// shows white until the page is there.
struct Controller : Obj<Stub_ICoreWebView2Controller4> {
    Ref<WebView> web;
    HWND parent = nullptr, wnd = nullptr;
    RECT bounds = {};
    BOOL visible = TRUE, drop = TRUE;
    double zoom = 1, raster = 1;
    COREWEBVIEW2_COLOR back = { 255, 255, 255, 255 };
    std::string sent;
    EVENT(GotFocus, FocusChangedEventHandler)
    EVENT(LostFocus, FocusChangedEventHandler)
    EVENT(ZoomFactorChanged, ZoomFactorChangedEventHandler)

    void place()
    {
        if (!wnd) return;
        SetWindowPos(wnd, nullptr, bounds.left, bounds.top, std::max<int>(0, bounds.right - bounds.left), std::max<int>(0, bounds.bottom - bounds.top),
                     SWP_NOZORDER | SWP_NOACTIVATE | (visible ? SWP_SHOWWINDOW : SWP_HIDEWINDOW));
        watch();
    }
    void watch();
    HRESULT STDMETHODCALLTYPE get_CoreWebView2(ICoreWebView2 **v) override { if (!v) return E_POINTER; *v = web.p; (*v)->AddRef(); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_IsVisible(BOOL *v) override { return give(v, visible); }
    HRESULT STDMETHODCALLTYPE put_IsVisible(BOOL v) override { visible = v; place(); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_Bounds(RECT *v) override { return give(v, bounds); }
    HRESULT STDMETHODCALLTYPE put_Bounds(RECT v) override { bounds = v; place(); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_ZoomFactor(double *v) override { return give(v, zoom); }
    HRESULT STDMETHODCALLTYPE put_ZoomFactor(double v) override
    {
        if (!(v > 0)) return E_INVALIDARG;
        bool changed = v != zoom;
        zoom = v;
        watch();
        if (changed) onZoomFactorChanged.fire<ICoreWebView2Controller, IUnknown>(this, nullptr);
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE SetBoundsAndZoomFactor(RECT r, double z) override { bounds = r; zoom = z > 0 ? z : zoom; place(); return S_OK; }
    HRESULT STDMETHODCALLTYPE MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON) override
    {
        if (wnd) SetFocus(wnd);
        return web->tell(OP_FOCUS, 0);
    }
    HRESULT STDMETHODCALLTYPE get_ParentWindow(HWND *v) override { return give(v, parent); }
    HRESULT STDMETHODCALLTYPE put_ParentWindow(HWND v) override { parent = v; if (wnd) SetParent(wnd, v); place(); return S_OK; }
    HRESULT STDMETHODCALLTYPE NotifyParentWindowPositionChanged() override { watch(); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_DefaultBackgroundColor(COREWEBVIEW2_COLOR *v) override { return give(v, back); }
    HRESULT STDMETHODCALLTYPE put_DefaultBackgroundColor(COREWEBVIEW2_COLOR v) override { back = v; if (wnd) InvalidateRect(wnd, nullptr, TRUE); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_RasterizationScale(double *v) override { return give(v, raster); }
    HRESULT STDMETHODCALLTYPE put_RasterizationScale(double v) override { raster = v > 0 ? v : raster; watch(); return S_OK; }
    HRESULT STDMETHODCALLTYPE get_ShouldDetectMonitorScaleChanges(BOOL *v) override { return give(v, FALSE); }
    HRESULT STDMETHODCALLTYPE get_BoundsMode(COREWEBVIEW2_BOUNDS_MODE *v) override { return give(v, COREWEBVIEW2_BOUNDS_MODE_USE_RAW_PIXELS); }
    HRESULT STDMETHODCALLTYPE get_AllowExternalDrop(BOOL *v) override { return give(v, drop); }
    HRESULT STDMETHODCALLTYPE put_AllowExternalDrop(BOOL v) override { drop = v; return S_OK; }
    HRESULT STDMETHODCALLTYPE Close() override;
    void last() override { Close(); }
};

static std::string rect_text(const RECT &r)
{
    char b[96];
    snprintf(b, sizeof(b), "%ld,%ld,%ld,%ld", r.left, r.top, r.right - r.left, r.bottom - r.top);
    return b;
}
/* Fields: "x,y,w,h" on the guest's screen, the part of it the parents leave visible, "1"/"0" shown, the zoom, then one
 * "x,y,w,h" for each window that lies over it (a message box, a menu): the app cuts those out of the page. */
void Controller::watch()
{
    if (!wnd || !web->open) return;
    RECT all, seen;
    GetWindowRect(wnd, &all);
    seen = all;
    bool shown = visible && IsWindowVisible(wnd) && !IsRectEmpty(&all);
    HWND root = wnd;
    for (HWND p = GetAncestor(wnd, GA_PARENT); p && p != GetDesktopWindow(); p = GetAncestor(p, GA_PARENT)) {
        RECT c;
        GetClientRect(p, &c);
        MapWindowPoints(p, nullptr, (POINT *)&c, 2);
        if (!IntersectRect(&seen, &seen, &c)) shown = false;
        root = p;
    }
    if (IsIconic(root)) shown = false;
    char z[32];
    snprintf(z, sizeof(z), "%d", (int)(zoom * raster * 1000 + 0.5));
    std::vector<std::string> f = { rect_text(all), rect_text(seen), shown ? "1" : "0", z };
    int count = 0;
    for (HWND w = GetWindow(root, GW_HWNDPREV); shown && w && count < 32; w = GetWindow(w, GW_HWNDPREV)) {
        RECT r, cut;
        LONG ex = GetWindowLongW(w, GWL_EXSTYLE);
        if (!IsWindowVisible(w) || IsIconic(w) || (ex & WS_EX_TRANSPARENT) || !GetWindowRect(w, &r)) continue;
        if (IntersectRect(&cut, &r, &seen)) { f.push_back(rect_text(cut)); count++; }
    }
    std::string now;
    for (auto &x : f) now += x + "|";
    if (now == sent) return;
    if (SUCCEEDED(web->tell(OP_BOUNDS, 0, f))) sent = now;
}
HRESULT Controller::Close()
{
    if (wnd) {
        KillTimer(wnd, 1);
        SetWindowLongPtrW(wnd, GWLP_USERDATA, 0);
        DestroyWindow(wnd);
        wnd = nullptr;
    }
    web->shut();
    return S_OK;
}
static LRESULT CALLBACK page_proc(HWND w, UINT m, WPARAM a, LPARAM b)
{
    Ref<Controller> c((Controller *)GetWindowLongPtrW(w, GWLP_USERDATA));   // a handler may drop the last reference
    if (c) switch (m) {
    case WM_TIMER: c->watch(); return 0;
    case WM_SETFOCUS: c->onGotFocus.fire<ICoreWebView2Controller, IUnknown>(c.p, nullptr); return 0;
    case WM_KILLFOCUS: c->onLostFocus.fire<ICoreWebView2Controller, IUnknown>(c.p, nullptr); return 0;
    case WM_ERASEBKGND: {
        RECT r;
        GetClientRect(w, &r);
        HBRUSH h = CreateSolidBrush(RGB(c->back.R, c->back.G, c->back.B));
        FillRect((HDC)a, &r, h);
        DeleteObject(h);
        return 1;
    }
    case WM_NCDESTROY:   // the program destroyed the parent without Close()
        SetWindowLongPtrW(w, GWLP_USERDATA, 0);
        c->wnd = nullptr;
        c->web->shut();
        break;
    }
    return DefWindowProcW(w, m, a, b);
}

// ---------------------------------------------------------------- frames, on the view's own thread

static std::map<uint32_t, WebView *> &thread_views()
{
    static thread_local std::map<uint32_t, WebView *> *v;
    if (!v) v = new std::map<uint32_t, WebView *>;
    return *v;
}
struct Opening { Ref<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler> h; Ref<Controller> c; };
static std::map<uint32_t, Opening> &thread_opening()
{
    static thread_local std::map<uint32_t, Opening> *v;
    if (!v) v = new std::map<uint32_t, Opening>;
    return *v;
}
static void take_frame(const Frame &fr)
{
    auto &opening = thread_opening();
    auto o = opening.find(fr.view);
    if (o != opening.end() && (fr.op == OP_RESULT || fr.op == OP_FAILED)) {   // the answer to OP_CREATE, or none will come
        Opening keep = o->second;
        opening.erase(o);
        if (fr.op == OP_RESULT && fr.on(0)) keep.h->Invoke(S_OK, keep.c.p);
        else { keep.c->Close(); keep.h->Invoke(HRESULT_FROM_WIN32(ERROR_CONNECTION_ABORTED), nullptr); }
        return;
    }
    auto &views = thread_views();
    auto v = views.find(fr.view);
    if (v == views.end()) return;
    Ref<WebView> keep(v->second);
    keep->frame(fr);
}
static LRESULT CALLBACK thread_proc(HWND w, UINT m, WPARAM a, LPARAM b)
{
    if (m == WM_WEB_FRAME) {
        Frame *fr = (Frame *)b;
        take_frame(*fr);
        delete fr;
        return 0;
    }
    if (m == WM_WEB_LATER) {
        Later *l = (Later *)b;
        l->run();
        delete l;
        return 0;
    }
    return DefWindowProcW(w, m, a, b);
}
static HWND thread_window()
{
    static thread_local HWND w;
    if (!w) {
        WNDCLASSW c = {};
        c.hInstance = g_module;
        c.lpfnWndProc = thread_proc;
        c.lpszClassName = L"MadeiraWebWindowThread";
        RegisterClassW(&c);
        c.lpfnWndProc = page_proc;
        c.lpszClassName = L"MadeiraWebWindow";
        c.hCursor = LoadCursorW(nullptr, (LPCWSTR)IDC_ARROW);
        RegisterClassW(&c);
        w = CreateWindowExW(0, L"MadeiraWebWindowThread", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, g_module, nullptr);
    }
    return w;
}
HRESULT Environment::open(HWND parent, BOOL priv, ICoreWebView2CreateCoreWebView2ControllerCompletedHandler *h)
{
    if (!h) return E_POINTER;
    if (!IsWindow(parent)) return E_INVALIDARG;
    if (!connect_app()) return HRESULT_FROM_WIN32(ERROR_CONNECTION_REFUSED);
    thread_window();
    WebView *w = new WebView;
    w->id = next_id();
    w->env = Ref<Environment>(this);
    Settings *s = new Settings;
    s->view = w->id;
    w->settings.p = s;
    Profile *p = new Profile;
    p->view = w->id;
    p->priv = priv;
    p->folder = folder;
    w->profile.p = p;
    Controller *c = new Controller;
    c->web.p = w;
    c->parent = parent;
    c->wnd = CreateWindowExW(0, L"MadeiraWebWindow", L"", WS_CHILD | WS_CLIPSIBLINGS, 0, 0, 0, 0, parent, nullptr, g_module, nullptr);
    if (!c->wnd) { HRESULT hr = HRESULT_FROM_WIN32(GetLastError()); c->Release(); return hr; }
    SetWindowLongPtrW(c->wnd, GWLP_USERDATA, (LONG_PTR)c);
    SetTimer(c->wnd, 1, 100, nullptr);
    thread_views()[w->id] = w;
    route(w->id, thread_window());
    thread_opening()[w->id] = { Ref<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(h), Ref<Controller>(c) };
    bool ok = say(OP_CREATE, w->id, next_id(), { utf8(folder.c_str()), priv ? "1" : "0", utf8(arguments.c_str()) });
    if (!ok) thread_opening().erase(w->id);
    c->Release();
    return ok ? S_OK : HRESULT_FROM_WIN32(ERROR_CONNECTION_ABORTED);
}
void WebView::shut()
{
    if (!open) return;
    say(OP_CLOSE, id, 0);
    open = false;
    route(id, nullptr);
    thread_views().erase(id);
    auto left = std::move(waiting);
    waiting.clear();
    for (auto &w : left) {
        if (w.second.script) w.second.script->Invoke(E_ABORT, L"null");
        if (w.second.cookies) w.second.cookies->Invoke(E_ABORT, nullptr);
    }
}
void WebView::failed(bool whole)
{
    auto left = std::move(waiting);
    waiting.clear();
    for (auto &w : left) {
        if (w.second.script) w.second.script->Invoke(E_ABORT, L"null");
        if (w.second.cookies) w.second.cookies->Invoke(E_ABORT, nullptr);
    }
    FailedArgs *a = new FailedArgs;
    if (whole) a->kind = COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED;
    onProcessFailed.fire<ICoreWebView2, ICoreWebView2ProcessFailedEventArgs>(this, a);
    a->Release();
}
void WebView::frame(const Frame &fr)
{
    switch (fr.op) {
    case OP_NAV_START: {   // address, "1" user, "1" redirect, "1" main frame, number of the navigation
        NavStartArgs *a = new NavStartArgs;
        a->uri = wide(fr.at(0));
        a->user = fr.on(1);
        a->redirect = fr.on(2);
        a->nav = strtoull(fr.at(4).c_str(), nullptr, 10);
        if (fr.on(3)) { nav = a->nav; onNavigationStarting.fire<ICoreWebView2, ICoreWebView2NavigationStartingEventArgs>(this, a); }
        else onFrameNavigationStarting.fire<ICoreWebView2, ICoreWebView2NavigationStartingEventArgs>(this, a);
        say(OP_ANSWER, id, fr.id, { a->cancel ? "stop" : "go" });
        a->Release();
        break;
    }
    case OP_COMMIT: {
        LoadingArgs *a = new LoadingArgs;
        a->nav = nav;
        onContentLoading.fire<ICoreWebView2, ICoreWebView2ContentLoadingEventArgs>(this, a);
        a->Release();
        break;
    }
    case OP_DOM_LOADED: {
        DomArgs *a = new DomArgs;
        a->nav = nav;
        onDOMContentLoaded.fire<ICoreWebView2, ICoreWebView2DOMContentLoadedEventArgs>(this, a);
        a->Release();
        break;
    }
    case OP_NAV_DONE: {   // "1" ok, COREWEBVIEW2_WEB_ERROR_STATUS, HTTP status
        NavDoneArgs *a = new NavDoneArgs;
        a->ok = fr.on(0);
        a->status = atoi(fr.at(1).c_str());
        a->http = atoi(fr.at(2).c_str());
        a->nav = nav;
        onNavigationCompleted.fire<ICoreWebView2, ICoreWebView2NavigationCompletedEventArgs>(this, a);
        a->Release();
        break;
    }
    case OP_STATE: {   // address, title, "1" can go back, "1" can go forward, "1" new document
        std::wstring s = wide(fr.at(0)), t = wide(fr.at(1));
        bool ds = s != source || fr.on(4), dt = t != title, dh = back != (BOOL)fr.on(2) || forward != (BOOL)fr.on(3);
        source = s;
        title = t;
        back = fr.on(2);
        forward = fr.on(3);
        if (ds) {
            SourceArgs *a = new SourceArgs;
            a->fresh = fr.on(4);
            onSourceChanged.fire<ICoreWebView2, ICoreWebView2SourceChangedEventArgs>(this, a);
            a->Release();
        }
        if (dh || ds) onHistoryChanged.fire<ICoreWebView2, IUnknown>(this, nullptr);
        if (dt) onDocumentTitleChanged.fire<ICoreWebView2, IUnknown>(this, nullptr);
        break;
    }
    case OP_MESSAGE: {   // JSON, "1" it is a string, that string, address of the page
        if (!settings->vIsWebMessageEnabled) break;
        MessageArgs *a = new MessageArgs;
        a->json = wide(fr.at(0));
        a->isText = fr.on(1);
        a->text = wide(fr.at(2));
        a->source = wide(fr.at(3));
        onWebMessageReceived.fire<ICoreWebView2, ICoreWebView2WebMessageReceivedEventArgs>(this, a);
        a->Release();
        break;
    }
    case OP_NEW_WINDOW: {   // address, name, "1" user
        NewWindowArgs *a = new NewWindowArgs;
        a->uri = wide(fr.at(0));
        a->name = wide(fr.at(1));
        a->user = fr.on(2);
        a->view = id;
        a->id = fr.id;
        onNewWindowRequested.fire<ICoreWebView2, ICoreWebView2NewWindowRequestedEventArgs>(this, a);
        if (!a->deferred) a->answer();
        a->Release();
        break;
    }
    case OP_CLOSE_ASKED: onWindowCloseRequested.fire<ICoreWebView2, IUnknown>(this, nullptr); break;
    case OP_FAILED: failed(fr.at(0) == "app"); break;
    case OP_RESULT: {
        auto it = waiting.find(fr.id);
        if (it == waiting.end()) break;
        Waiting w = it->second;
        waiting.erase(it);
        if (w.script) w.script->Invoke(S_OK, fr.f.empty() ? L"null" : wide(fr.at(0)).c_str());
        if (w.cookies) {   // eight fields for each cookie
            CookieList *l = new CookieList;
            for (size_t i = 0; i + 8 <= fr.f.size(); i += 8) {
                Cookie *c = new Cookie;
                c->name = wide(fr.at(i));
                c->value = wide(fr.at(i + 1));
                c->domain = wide(fr.at(i + 2));
                c->path = wide(fr.at(i + 3));
                c->expires = strtod(fr.at(i + 4).c_str(), nullptr);
                c->http = fr.on(i + 5);
                c->secure = fr.on(i + 6);
                c->site = atoi(fr.at(i + 7).c_str());
                Ref<ICoreWebView2Cookie> r;
                r.p = c;
                l->list.push_back(r);
            }
            w.cookies->Invoke(S_OK, l);
            l->Release();
        }
        break;
    }
    }
}

// ---------------------------------------------------------------- cookies, continued

Cookies::Cookies(WebView *w) : web(w) {}
static std::vector<std::string> cookie_fields(ICoreWebView2Cookie *c)
{
    LPWSTR n = nullptr, v = nullptr, d = nullptr, p = nullptr;
    double e = -1;
    BOOL http = FALSE, secure = FALSE;
    COREWEBVIEW2_COOKIE_SAME_SITE_KIND site = COREWEBVIEW2_COOKIE_SAME_SITE_KIND_LAX;
    c->get_Name(&n); c->get_Value(&v); c->get_Domain(&d); c->get_Path(&p);
    c->get_Expires(&e); c->get_IsHttpOnly(&http); c->get_IsSecure(&secure); c->get_SameSite(&site);
    char num[64];
    snprintf(num, sizeof(num), "%.3f", e);
    std::vector<std::string> f = { utf8(n), utf8(v), utf8(d), utf8(p), num, http ? "1" : "0", secure ? "1" : "0", std::to_string((int)site) };
    CoTaskMemFree(n); CoTaskMemFree(v); CoTaskMemFree(d); CoTaskMemFree(p);
    return f;
}
HRESULT Cookies::CopyCookie(ICoreWebView2Cookie *from, ICoreWebView2Cookie **out)
{
    if (!from || !out) return E_POINTER;
    auto f = cookie_fields(from);
    Cookie *c = new Cookie;
    c->name = wide(f[0]); c->value = wide(f[1]); c->domain = wide(f[2]); c->path = wide(f[3]);
    from->get_Expires(&c->expires); from->get_IsHttpOnly(&c->http); from->get_IsSecure(&c->secure);
    c->site = atoi(f[7].c_str());
    *out = c;
    return S_OK;
}
HRESULT Cookies::GetCookies(LPCWSTR uri, ICoreWebView2GetCookiesCompletedHandler *h)
{
    if (!h) return E_POINTER;
    uint32_t n = next_id();
    web->waiting[n].cookies = Ref<ICoreWebView2GetCookiesCompletedHandler>(h);
    HRESULT hr = web->tell(OP_COOKIES, n, { "get", utf8(uri) });
    if (FAILED(hr)) web->waiting.erase(n);
    return hr;
}
HRESULT Cookies::AddOrUpdateCookie(ICoreWebView2Cookie *c)
{
    if (!c) return E_POINTER;
    auto f = cookie_fields(c);
    f.insert(f.begin(), "set");
    return web->tell(OP_COOKIES, 0, f);
}
HRESULT Cookies::DeleteCookie(ICoreWebView2Cookie *c)
{
    if (!c) return E_POINTER;
    auto f = cookie_fields(c);
    return web->tell(OP_COOKIES, 0, { "delete", f[0], f[2], f[3] });
}
HRESULT Cookies::DeleteCookies(LPCWSTR name, LPCWSTR uri) { return web->tell(OP_COOKIES, 0, { "delete-for", utf8(name), utf8(uri) }); }
HRESULT Cookies::DeleteCookiesWithDomainAndPath(LPCWSTR name, LPCWSTR d, LPCWSTR p) { return web->tell(OP_COOKIES, 0, { "delete", utf8(name), utf8(d), utf8(p) }); }
HRESULT Cookies::DeleteAllCookies() { return web->tell(OP_COOKIES, 0, { "clear" }); }

// ---------------------------------------------------------------- exports

extern "C" HRESULT WINAPI CreateCoreWebView2EnvironmentWithOptions(PCWSTR, PCWSTR userData, ICoreWebView2EnvironmentOptions *options,
                                                                  ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *h)
{
    if (!h) return E_POINTER;
    if (!offered() || !connect_app()) return HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND);   // the loader's "no runtime installed"
    Environment *e = new Environment;
    e->folder = userData ? userData : L"";
    LPWSTR args = nullptr;
    if (options && SUCCEEDED(options->get_AdditionalBrowserArguments(&args)) && args) { e->arguments = args; CoTaskMemFree(args); }
    Ref<Environment> env;
    env.p = e;
    Ref<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler> keep(h);
    later([env, keep] { keep->Invoke(S_OK, env.p); });
    return S_OK;
}
extern "C" HRESULT WINAPI CreateCoreWebView2Environment(ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *h)
{
    return CreateCoreWebView2EnvironmentWithOptions(nullptr, nullptr, nullptr, h);
}
extern "C" HRESULT WINAPI GetAvailableCoreWebView2BrowserVersionString(PCWSTR, LPWSTR *v)
{
    if (!v) return E_POINTER;
    *v = nullptr;
    return offered() ? give(std::wstring(kVersion), v) : HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND);
}
extern "C" HRESULT WINAPI GetAvailableCoreWebView2BrowserVersionStringWithOptions(PCWSTR f, ICoreWebView2EnvironmentOptions *, LPWSTR *v)
{
    return GetAvailableCoreWebView2BrowserVersionString(f, v);
}
extern "C" HRESULT WINAPI CompareBrowserVersions(PCWSTR a, PCWSTR b, int *out)
{
    if (!a || !b || !out) return E_INVALIDARG;
    *out = 0;
    for (int i = 0; i < 4 && !*out; i++) {
        wchar_t *ea, *eb;
        unsigned long x = wcstoul(a, &ea, 10), y = wcstoul(b, &eb, 10);
        *out = x < y ? -1 : x > y ? 1 : 0;
        a = *ea == L'.' ? ea + 1 : ea;
        b = *eb == L'.' ? eb + 1 : eb;
    }
    return S_OK;
}
BOOL WINAPI DllMain(HINSTANCE h, DWORD why, void *)
{
    if (why == DLL_PROCESS_ATTACH) {
        g_module = h;
        InitializeCriticalSection(&g_lock);
        InitializeCriticalSection(&g_send);
        HMODULE pin;   // a reader thread runs in here: never unloaded (wxWidgets frees the loader at exit)
        GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS, (LPCWSTR)h, &pin);
    }
    return TRUE;
}
