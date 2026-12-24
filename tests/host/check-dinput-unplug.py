#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DINPUT_UNPLUG: a DirectInput controller that disconnects leaves the list of acquired devices.

Runs the unplugged path of ios_joystick_sample and ios_joystick_acquire of wine/dlls/dinput/joystick_ios.c, cut out
of the source, with a stand-in for the list of dinput_main.c.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function (or block) that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def run(code, cases):
    """cases: (switch, value or None, argument, wanted output, what it shows)"""
    global bad
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', '-I', str(root / 'wine/include'), '-o', f'{t}/t', f'{t}/t.c'], check=True)
        for name, value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
            got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
            bad += got != want
            print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
PRE = r'''
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#define WINE_IOS 1
#define WINAPI
#define TRUE 1
#define FALSE 0
#define ARRAY_SIZE(x) (sizeof(x) / sizeof((x)[0]))
#define ERR(...) ((void)0)
#define WARN(...) ((void)0)
#define TRACE(...) ((void)0)
typedef int BOOL, LONG, NTSTATUS; typedef unsigned UINT, DWORD, ULONG, UINT32; typedef unsigned char BYTE; typedef unsigned short WORD, WCHAR;
typedef long long INT64, LONGLONG; typedef unsigned long long ULONGLONG, ULONG64; typedef uintptr_t UINT_PTR, ULONG_PTR, SIZE_T; typedef void *HANDLE, *HKEY, *HINSTANCE;
static DWORD GetEnvironmentVariableA( const char *n, char *v, DWORD s ) { const char *e = getenv( n ); if (!e) return 0; strncpy( v, e, s ); return strlen( e ); }
'''
s = read('wine/dlls/dinput/joystick_ios.c')
smp = func(s, 'static BOOL ios_joystick_sample(')
smp = smp[:smp.index('    ios_logical_state(')] + '    return TRUE;\n}\n'
code = PRE + r"""
typedef int HRESULT; enum { DI_OK, DIERR_INPUTLOST, DIERR_UNPLUGGED }; enum { STATUS_UNACQUIRED, STATUS_ACQUIRED, STATUS_UNPLUGGED };
#define IOS_VALUE_COUNT 6
typedef struct { int x; } XINPUT_STATE, IDirectInputDevice8W;
struct ios_joystick { struct { IDirectInputDevice8W IDirectInputDevice8W_iface; int crit, status; } base; int user_index; };
#define impl_from_IDirectInputDevice8W( i ) ((struct ios_joystick *)(i))
#define EnterCriticalSection( x ) ((void)0)
#define LeaveCriticalSection( x ) ((void)0)
static int plugged = 1, listed;
static BOOL host_pad_state( int i, XINPUT_STATE *st ) { return plugged; }
static void dinput_hooks_unacquire_device( IDirectInputDevice8W *i ) { listed--; }
""" + func(s, 'static int ios_dinput_unplug_on(void)') + smp + func(s, 'static HRESULT ios_joystick_acquire(') + r"""
static HRESULT acquire( struct ios_joystick *j )   /* dinput's Acquire: into the list when the device agrees */
{
    HRESULT hr;
    if (j->base.status == STATUS_ACQUIRED) return DI_OK;
    if ((hr = ios_joystick_acquire( &j->base.IDirectInputDevice8W_iface )) == DI_OK) { j->base.status = STATUS_ACQUIRED; listed++; }
    return hr;
}
int main( int c, char **v )
{
    struct ios_joystick j = {{{0}}}; HRESULT hr;
    acquire( &j ); plugged = 0; ios_joystick_sample( &j, TRUE ); ios_joystick_sample( &j, TRUE );
    printf( "%d ", listed ); hr = acquire( &j ); plugged = 1; acquire( &j );
    printf( "%d %d\n", hr, listed );
    return 0;
}
"""
N = 'MADEIRA_DINPUT_UNPLUG'
run(code, ((N, None, '', '0 2 1', 'unset: off the list when it disconnects, "unplugged" while it is away, on the list once afterwards'),
           (N, '1', '', '0 2 1', '1: the same'), (N, '0', '', '1 1 2', '0: on the list twice, as before')))
sys.exit(bool(bad))
