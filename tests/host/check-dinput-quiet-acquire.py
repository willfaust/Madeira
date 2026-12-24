#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DINPUT_QUIET_ACQUIRE: a game does not get messages in the middle of a DirectInput Acquire call."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, (head, s.count(head))
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
def run(code, cases, name=None, defs=()):
    """cases: (value of the switch or None, argument, wanted output, what it shows)"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        if subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', *defs, '-o', f'{t}/t', f'{t}/t.c', '-lm']).returncode:
            return ok(False, 'the code cut from the source compiles')
        for value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            try:
                r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
                got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode} {r.stdout.strip()}'
            except subprocess.TimeoutExpired: got = 'no end in 60 s'
            ok(got == want, what if got == want else f'{what} (got {got})')

s = read('wine/dlls/dinput/dinput_main.c')
code = r"""
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
typedef wchar_t WCHAR; typedef unsigned DWORD, UINT; typedef uintptr_t WPARAM, LPARAM, LRESULT, DWORD_PTR; typedef void *HWND, *HANDLE; typedef int IDirectInputDevice8W;
#define INFINITE 0xffffffff
#define SMTO_BLOCK 1
#define INPUT_THREAD_NOTIFY 1
#define NOTIFY_THREAD_STOP 0
#define NOTIFY_REFRESH_DEVICES 1
#define FALSE 0
#define TRACE(...) ((void)0)
#define ERR(...) ((void)0)
#define ARRAY_SIZE(a) (sizeof(a) / sizeof(*(a)))
struct dinput_device { int entry; } dev; static int dinput_hook_crit, acquired_device_list, input_thread_user_count = 1; static HWND di_em_win; static HANDLE dinput_thread = &dev, stop_event;
static int game_got, sent;
#define impl_from_IDirectInputDevice8W(i) (&dev)
static void EnterCriticalSection( void *c ) {} static void LeaveCriticalSection( void *c ) {} static void input_thread_start(void) {}
static void list_add_tail( void *a, void *b ) {} static void list_remove( void *a ) {}
static HANDLE CreateEventW( void *a, int b, int c, void *d ) { return &dev; } static int GetLastError(void) { return 0; }
static void WaitForSingleObject( HANDLE h, DWORD t ) {} static void CloseHandle( HANDLE h ) {}
static DWORD GetEnvironmentVariableW( const WCHAR *n, WCHAR *v, DWORD c )
{ char a[64]; const char *e; wcstombs( a, n, sizeof(a) ); if (!(e = getenv( a ))) return 0; return mbstowcs( v, e, c ); }
/* as in Wine: a waiting sender runs messages sent to its own windows, unless SMTO_BLOCK is set */
static LRESULT SendMessageW( HWND h, UINT m, WPARAM w, LPARAM l ) { sent++; game_got++; return 0; }
static LRESULT SendMessageTimeoutW( HWND h, UINT m, WPARAM w, LPARAM l, UINT f, UINT t, DWORD_PTR *r ) { sent++; if (!(f & SMTO_BLOCK)) game_got++; return 1; }
""" + (func(s, 'static void notify_input_thread( WPARAM notify )\n{') if 'notify_input_thread( WPARAM' in s else '') + \
 func(s, 'void dinput_hooks_acquire_device( IDirectInputDevice8W *iface )\n{') + func(s, 'void dinput_hooks_unacquire_device( IDirectInputDevice8W *iface )\n{') + func(s, 'void input_thread_remove_user(void)\n{') + r"""
int main(void) { dinput_hooks_acquire_device( 0 ); dinput_hooks_unacquire_device( 0 ); input_thread_remove_user(); printf( "%d %d\n", sent, game_got ); return 0; }
"""
run(code, ((None, '', '3 0', 'unset: Acquire, Unacquire and the last Release send their message and let none into the game'),
           ('0', '', '3 3', '0: each lets messages into the game, as before')), 'MADEIRA_DINPUT_QUIET_ACQUIRE')
sys.exit(bool(bad))
