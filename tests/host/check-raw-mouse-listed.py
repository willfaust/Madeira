#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_RAW_MOUSE_LISTED: a program that asks for the raw input devices finds a mouse.

Runs NtUserGetRawInputDeviceList and NtUserGetRawInputDeviceInfo of wine/dlls/win32u/rawinput.c, cut out of the source,
with a registry that leads to no device (iOS) or to a mouse a driver made (desktop Wine). The caller counts mice the way
Unreal Engine does: list, then the name of every device of the mouse type, leaving out Remote Desktop's.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
s = (root / 'wine/dlls/win32u/rawinput.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(head):
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(a, b):
    i = s.index(a); return s[i:s.index(b, i)]
code = r'''
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "wine/list.h"
#define WINAPI
#define TRUE 1
#define FALSE 0
#define FIELD_OFFSET(t, f) offsetof(t, f)
#define MAX_PATH 260
#define ERR(...) printf( __VA_ARGS__ )
#define FIXME(...) ((void)0)
#define TRACE(...) ((void)0)
typedef int BOOL; typedef unsigned UINT, DWORD; typedef unsigned short WCHAR; typedef void *HANDLE, *HKEY;
typedef struct { int usage; } RAWINPUTDEVICE;
typedef struct { DWORD dwId, dwNumberOfButtons, dwSampleRate; BOOL fHasHorizontalWheel; } RID_DEVICE_INFO_MOUSE;
typedef struct { DWORD cbSize, dwType; union { RID_DEVICE_INFO_MOUSE mouse; DWORD pad[6]; }; } RID_DEVICE_INFO;
typedef struct { HANDLE hDevice; DWORD dwType; } RAWINPUTDEVICELIST;
struct hid_collection_node { int x; };
struct hid_preparsed_data { unsigned caps_size, number_link_collection_nodes; int value_caps[1]; };
enum { RIM_TYPEMOUSE, RIM_TYPEKEYBOARD, RIM_TYPEHID };
enum { RIDI_PREPARSEDDATA = 0x20000005, RIDI_DEVICENAME = 0x20000007, RIDI_DEVICEINFO = 0x2000000b };
enum { ERROR_INVALID_HANDLE = 6, ERROR_INVALID_PARAMETER = 87, ERROR_INSUFFICIENT_BUFFER = 122, ERROR_NOACCESS = 998 };
#define WINE_MOUSE_HANDLE ((HANDLE)1)
static void RtlSetLastWin32Error( DWORD e ) {}
static void NtClose( HANDLE h ) { if (!h) printf( "closed 0 " ); }
static size_t wcslen16( const WCHAR *p ) { size_t n = 0; while (p[n]) n++; return n; }
#define wcslen wcslen16
struct peb { int x; }; static struct { struct peb *Peb; } teb; static struct peb p1, p2; static DWORD cur;
#define NtCurrentTeb() (&teb)
#define GetCurrentProcessId() cur
static pthread_mutex_t rawinput_mutex = PTHREAD_MUTEX_INITIALIZER;
''' + between('struct device\n{', '\n};') + '\n};\n' + between('struct rawinput_state\n{', '\n};') + '\n};\nstatic struct rawinput_state *rawinput_states;\n' \
  + func('static int rawinput_own_on(void)') + func('static struct rawinput_state *rawinput_state(void)') + r'''
static int driver_mouse, reads;
/* stands in for the registry: iOS finds no device behind the keys; a second read starts the list again */
static void rawinput_read_device_classes(void)
{
    struct device *device;
    if (reads++ || !driver_mouse) return;
    device = calloc( 1, sizeof(*device) );
    device->file = (HANDLE)9; device->handle = (HANDLE)1; device->path[0] = 'R'; device->info.dwType = RIM_TYPEMOUSE;
    list_add_tail( &rawinput_state()->devices, &device->entry );
}
''' + func('static void rawinput_list_mouse(void)') + func('static void rawinput_update_device_list(void)') \
  + func('static struct device *find_device_from_handle(') + func('UINT WINAPI NtUserGetRawInputDeviceList(') + func('UINT WINAPI NtUserGetRawInputDeviceInfo(') + r'''
static void unreal_counts_mice(void)
{
    RAWINPUTDEVICELIST list[8]; RID_DEVICE_INFO info; WCHAR name[MAX_PATH]; char a[MAX_PATH] = "";
    UINT count = 0, len, i, j, mice = 0;
    NtUserGetRawInputDeviceList( NULL, &count, sizeof(*list) );
    if (count) NtUserGetRawInputDeviceList( list, &count, sizeof(*list) );
    for (i = 0; i < count; i++)
    {
        if (list[i].dwType != RIM_TYPEMOUSE) continue;
        len = 0;
        if (NtUserGetRawInputDeviceInfo( list[i].hDevice, RIDI_DEVICENAME, NULL, &len ) == ~0u) continue;
        if (NtUserGetRawInputDeviceInfo( list[i].hDevice, RIDI_DEVICENAME, name, &len ) == ~0u) continue;
        for (j = 0; j < len; j++) a[j] = name[j];
        if (!strncmp( a, "\\\\?\\ROOT#RDP_MOU#", 17 )) continue;
        len = sizeof(info);
        if (NtUserGetRawInputDeviceInfo( list[i].hDevice, RIDI_DEVICEINFO, &info, &len ) != sizeof(info) || info.dwType != RIM_TYPEMOUSE) continue;
        printf( "handle %d %s ", (int)(intptr_t)list[i].hDevice, a );
        mice++;
    }
    printf( "mice %u\n", mice );
}
int main( int c, char **v )
{
    driver_mouse = v[1][0] == 'd';
    teb.Peb = &p1; cur = 8; unreal_counts_mice(); unreal_counts_mice();
    if (v[1][0] == 'p') { teb.Peb = &p2; cur = 12; unreal_counts_mice(); }
    return 0;
}
'''
NAME = 'handle 1 \\\\?\\HID#VID_845E&PID_0001#0&0000&0&0&0#{378DE44C-56EF-11D1-BC8C-00A0C91405DD} mice 1'
ASKED = '[raw-mouse] this program asked for the raw input devices and Wine has no mouse in the list: %s (env.MADEIRA_RAW_MOUSE_LISTED = %d)'
OFF, ON = ASKED % ('it is told there is none', 0), ASKED % ("Madeira's is listed", 1)
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', '-I', str(root / 'wine/include'), '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, arg, want, what in (
            (None, 'ios', [OFF, 'mice 0', 'mice 0'], 'unset: no mouse, as before, and one log line'),
            ('0', 'ios', [OFF, 'mice 0', 'mice 0'], '0: the same'),
            ('1', 'ios', [ON, NAME, NAME], "1: one mouse, with the wineserver's handle and a name, once however often it is asked"),
            ('1', 'program', [ON, NAME, NAME, ON, NAME], '1: a second program gets it too'),
            ('1', 'driver', ['handle 1 R mice 1'] * 2, "1: a mouse a driver made is left alone")):
        env = {k: v for k, v in os.environ.items() if not k.startswith('MADEIRA_')}
        if value is not None: env['MADEIRA_RAW_MOUSE_LISTED'] = value
        r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60)
        got = r.stdout.splitlines() if r.returncode == 0 else [f'exit {r.returncode}']
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
ok = 'if (device->file) NtClose( device->file );' in func('static void rawinput_read_device_classes(void)')
bad += not ok
print(('PASS: ' if ok else 'FAIL: ') + 'the listed mouse has no file to close when the list is read again')
server = (root / 'build/wineserver/queue_ios.c').read_text(errors='surrogateescape')
ok = re.search(r'#define WINE_MOUSE_HANDLE 1\b', server) and 'header->device = WINE_MOUSE_HANDLE;' in server
bad += not ok
print(('PASS: ' if ok else 'FAIL: ') + "the wineserver's raw mouse packets come from that handle")
sys.exit(bool(bad))
