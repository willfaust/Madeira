/* A controller of the host as programs see it: XInput, DirectInput (with
 * MADEIRA_DINPUT_PAD=1) and Windows.Gaming.Input (with MADEIRA_WGI_HOST_PADS=1).
 * On a Mac tools/linuxrun.js has one with
 *   FEXWASM_PAD="buttons lt rt lx ly rx ry", as XInput has them (4096: A).
 *   pads.exe [seconds to wait for one] */
#define COBJMACROS
#define DIRECTINPUT_VERSION 0x0800
#include <windows.h>
#include <initguid.h>
#include <dinput.h>
#include <xinput.h>
#include <roapi.h>
#include <winstring.h>
#include <windows.gaming.input.h>
#include <stdio.h>
#include <stdlib.h>

#define HELD 80 /* tenths of a second to wait for a button (A) */

static BOOL CALLBACK found(const DIDEVICEINSTANCEA *d, void *p) {
    printf("dinput: '%s'\n", d->tszProductName);
    *(GUID *)p = d->guidInstance;
    return DIENUM_STOP;
}

static void xinput(int wait) {
    DWORD (WINAPI *get)(DWORD, XINPUT_STATE *) = (void *)GetProcAddress(LoadLibraryA("xinput1_4.dll"), "XInputGetState");
    XINPUT_STATE s = { 0 };
    DWORD r = 1;
    for (int i = 0; i <= wait * 10 && (r = get(0, &s)); i++) Sleep(100);
    if (r) { printf("xinput: none (%lu)\n", r); return; }
    for (int i = 0; i < HELD && !s.Gamepad.wButtons; i++) { Sleep(100); get(0, &s); }
    printf("xinput: buttons %04x triggers %d %d left %d %d right %d %d\n", s.Gamepad.wButtons, s.Gamepad.bLeftTrigger, s.Gamepad.bRightTrigger,
           s.Gamepad.sThumbLX, s.Gamepad.sThumbLY, s.Gamepad.sThumbRX, s.Gamepad.sThumbRY);
}
static void dinput(void) {
    IDirectInput8A *di;
    IDirectInputDevice8A *dev;
    DIJOYSTATE s = { 0 };
    GUID id = { 0 };
    HRESULT hr = DirectInput8Create(GetModuleHandleA(NULL), DIRECTINPUT_VERSION, &IID_IDirectInput8A, (void **)&di, NULL);
    if (FAILED(hr)) { printf("dinput: %08lx\n", hr); return; }
    IDirectInput8_EnumDevices(di, DI8DEVCLASS_GAMECTRL, found, &id, DIEDFL_ATTACHEDONLY);
    if (!id.Data1) { printf("dinput: none\n"); return; }
    if (FAILED(hr = IDirectInput8_CreateDevice(di, &id, &dev, NULL)) || FAILED(hr = IDirectInputDevice8_SetDataFormat(dev, &c_dfDIJoystick))
        || FAILED(hr = IDirectInputDevice8_Acquire(dev))) { printf("dinput: device %08lx\n", hr); return; }
    for (int i = 0; i < HELD && !s.rgbButtons[0]; i++) {
        Sleep(100);
        IDirectInputDevice8_Poll(dev);
        hr = IDirectInputDevice8_GetDeviceState(dev, sizeof s, &s);
    }
    printf("dinput: %08lx x %ld y %ld z %ld rx %ld ry %ld pov %ld buttons", hr, s.lX, s.lY, s.lZ, s.lRx, s.lRy, (long)s.rgdwPOV[0]);
    for (int i = 0; i < 10; i++) printf("%d", s.rgbButtons[i] >> 7);
    printf("\n");
}
static void wgi(void) {
    static const WCHAR name[] = L"Windows.Gaming.Input.Gamepad";
    __x_ABI_CWindows_CGaming_CInput_CIGamepadStatics *statics;
    __FIVectorView_1_Windows__CGaming__CInput__CGamepad *pads;
    __x_ABI_CWindows_CGaming_CInput_CIGamepad *pad;
    struct __x_ABI_CWindows_CGaming_CInput_CGamepadReading r;
    HSTRING s;
    UINT32 n = 0;
    HRESULT hr;
    RoInitialize(RO_INIT_MULTITHREADED);
    WindowsCreateString(name, ARRAYSIZE(name) - 1, &s);
    if (FAILED(hr = RoGetActivationFactory(s, &IID___x_ABI_CWindows_CGaming_CInput_CIGamepadStatics, (void **)&statics))) { printf("wgi: %08lx\n", hr); return; }
    for (int i = 0; i < 30 && !n; i++) {
        if (FAILED(statics->lpVtbl->get_Gamepads(statics, &pads))) break;
        pads->lpVtbl->get_Size(pads, &n);
        if (!n) Sleep(100);
    }
    if (!n) { printf("wgi: none\n"); return; }
    pads->lpVtbl->GetAt(pads, 0, &pad);
    for (int i = 0; i < HELD; i++) {
        hr = pad->lpVtbl->GetCurrentReading(pad, &r);
        if (r.Buttons) break;
        Sleep(100);
    }
    printf("wgi: %08lx buttons %x triggers %.2f %.2f left %.2f %.2f right %.2f %.2f\n", hr, r.Buttons, r.LeftTrigger, r.RightTrigger,
           r.LeftThumbstickX, r.LeftThumbstickY, r.RightThumbstickX, r.RightThumbstickY);
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    xinput(argc > 1 ? atoi(argv[1]) : 0);
    dinput();
    wgi();
    return 0;
}
