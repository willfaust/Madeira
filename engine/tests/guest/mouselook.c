/* Mouse-look, as games do it: raw input, the cursor hidden, clipped to the
 * window and put back in its middle after each move. Prints what the moves add
 * up to, once none came for two seconds. On a Mac tools/linuxrun.js moves with
 *   FEXWASM_MOVES="dx dy ms n": n relative moves, 16 ms apart, from ms on.
 *   mouselook.exe [file for what it prints] */
#include <windows.h>
#include <stdio.h>

static int rawn, rawx, rawy, absolute, moves, lookx, looky, clicks;
static POINT mid;
static DWORD last;

static LRESULT CALLBACK proc(HWND w, UINT m, WPARAM wp, LPARAM lp) {
    if (m == WM_INPUT) {
        RAWINPUT r;
        UINT n = sizeof r;
        if (GetRawInputData((HRAWINPUT)lp, RID_INPUT, &r, &n, sizeof(RAWINPUTHEADER)) != (UINT)-1 && r.header.dwType == RIM_TYPEMOUSE) {
            if (r.data.mouse.usFlags & MOUSE_MOVE_ABSOLUTE) absolute++;
            else if (r.data.mouse.lLastX || r.data.mouse.lLastY) { rawn++; rawx += r.data.mouse.lLastX; rawy += r.data.mouse.lLastY; last = GetTickCount(); }
        }
    } else if (m == WM_MOUSEMOVE) {
        POINT p = { (short)LOWORD(lp), (short)HIWORD(lp) };
        ClientToScreen(w, &p);
        if (p.x != mid.x || p.y != mid.y) { moves++; lookx += p.x - mid.x; looky += p.y - mid.y; SetCursorPos(mid.x, mid.y); }
    } else if (m == WM_LBUTTONDOWN) clicks++;
    return DefWindowProcA(w, m, wp, lp);
}

int main(int argc, char **argv) {
    if (argc > 1) freopen(argv[1], "w", stdout);
    WNDCLASSA c = { .lpfnWndProc = proc, .lpszClassName = "mouselook", .hInstance = GetModuleHandleA(NULL) };
    RegisterClassA(&c);
    HWND w = CreateWindowA("mouselook", "mouselook", WS_POPUP | WS_VISIBLE, 0, 0, 800, 600, NULL, NULL, c.hInstance, NULL);
    RAWINPUTDEVICE d = { 1, 2, 0, w };
    RECT r;
    MSG m;
    SetForegroundWindow(w);
    GetWindowRect(w, &r);
    mid.x = (r.left + r.right) / 2; mid.y = (r.top + r.bottom) / 2;
    ShowCursor(FALSE);
    ClipCursor(&r);
    SetCursorPos(mid.x, mid.y);
    if (!RegisterRawInputDevices(&d, 1, sizeof d)) { printf("no raw input: %lu\n", GetLastError()); return 1; }
    printf("mouselook: ready\n"); fflush(stdout);
    for (DWORD t0 = GetTickCount(); GetTickCount() - t0 < 30000 && (!last || GetTickCount() - last < 2000);) {
        while (PeekMessageA(&m, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&m);
        Sleep(2);
    }
    printf("mouselook: raw %d moves %d,%d (%d absolute); messages %d moves %d,%d; %d clicks\n", rawn, rawx, rawy, absolute, moves, lookx, looky, clicks);
    return 0;
}
