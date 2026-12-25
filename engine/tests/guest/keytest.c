/* keytest.exe: a window that says (on stderr) the keyboard, focus and
 * activation messages it gets, and every second which window is the
 * foreground: does input reach a program started after the desktop? */
#include <windows.h>
#include <stdio.h>

static HWND main_hwnd;

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    switch (msg)
    {
    case WM_KEYDOWN: case WM_KEYUP: case WM_SYSKEYDOWN: case WM_SYSKEYUP:
        fprintf(stderr, "keytest: %s vk %#x lparam %#lx\n", msg == WM_KEYDOWN ? "WM_KEYDOWN" : msg == WM_KEYUP ? "WM_KEYUP" : msg == WM_SYSKEYDOWN ? "WM_SYSKEYDOWN" : "WM_SYSKEYUP", (unsigned)wp, (long)lp);
        break;
    case WM_CHAR: fprintf(stderr, "keytest: WM_CHAR %#x\n", (unsigned)wp); break;
    case WM_ACTIVATE: fprintf(stderr, "keytest: WM_ACTIVATE %u\n", (unsigned)LOWORD(wp)); break;
    case WM_ACTIVATEAPP: fprintf(stderr, "keytest: WM_ACTIVATEAPP %u\n", (unsigned)wp); break;
    case WM_SETFOCUS: fprintf(stderr, "keytest: WM_SETFOCUS\n"); break;
    case WM_KILLFOCUS: fprintf(stderr, "keytest: WM_KILLFOCUS\n"); break;
    case WM_TIMER:
        fprintf(stderr, "keytest: foreground %p (mine %p), focus %p, active %p\n", GetForegroundWindow(), main_hwnd, GetFocus(), GetActiveWindow());
        break;
    case WM_DESTROY: PostQuitMessage(0); break;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

int main(void)
{
    WNDCLASSA wc = {0};
    MSG msg;
    wc.lpfnWndProc = proc;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.lpszClassName = "keytest";
    wc.hbrBackground = (HBRUSH)GetStockObject(GRAY_BRUSH);
    RegisterClassA(&wc);
    main_hwnd = CreateWindowA("keytest", "keytest", WS_OVERLAPPEDWINDOW | WS_VISIBLE, 100, 100, 640, 400, NULL, NULL, wc.hInstance, NULL);
    fprintf(stderr, "keytest: window %p, foreground %p\n", main_hwnd, GetForegroundWindow());
    SetTimer(main_hwnd, 1, 2000, NULL);
    while (GetMessageA(&msg, NULL, 0, 0) > 0)
    {
        TranslateMessage(&msg);
        DispatchMessageA(&msg);
    }
    return 0;
}
