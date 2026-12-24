#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_PAUSE_SCAN: the Pause key has its own scan code, not the one of right Ctrl."""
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

s = read('build/win32u-unix/driver_ios.c')
f = func(s, 'void winios_drv_post_key(unsigned short vk, unsigned int flags)')
code = r"""
#include <stdio.h>
#include <stdlib.h>
typedef unsigned UINT;
enum { VK_PAUSE = 0x13, VK_RETURN = 0x0d, VK_RCONTROL = 0xa3, VK_PRIOR = 0x21, VK_NEXT, VK_END, VK_HOME, VK_LEFT, VK_UP, VK_RIGHT, VK_DOWN, VK_INSERT = 0x2d, VK_DELETE };
#define KEYEVENTF_EXTENDEDKEY 1
#define MAPVK_VK_TO_VSC_EX 4
static void *NtUserGetKeyboardLayout( int t ) { return 0; }
/* the US table (kbd.h: Pause is Y1D in the E1 list) */
static UINT NtUserMapVirtualKeyEx( UINT vk, UINT type, void *l ) { return vk == VK_PAUSE ? 0xe11d : vk == VK_RCONTROL ? 0xe01d : vk == VK_RETURN ? 0x1c : vk == VK_UP ? 0x48 : 0; }
""" + func(s, 'static UINT winios_key_extended_flag( UINT vk, UINT scan, int nav_e0 )') + r"""
static void post( unsigned short vk )
{
    UINT scan, flags = 0; static int nav_e0 = -1;
""" + between(f, '    scan = NtUserMapVirtualKeyEx(', '    input.type ') + r"""
    printf( "%02x%s ", scan & 0xff, flags & 1 ? "e" : "" );
}
int main(void) { post( VK_PAUSE ); post( VK_RCONTROL ); post( VK_UP ); post( VK_RETURN ); puts( "" ); return 0; }
"""
run(code, ((None, '', '45 1de 48e 1c', 'unset: Pause is 0x45, right Ctrl, Up and Enter are as before'),
           ('0', '', '1de 1de 48e 1c', '0: Pause is right Ctrl, as before')), 'MADEIRA_PAUSE_SCAN')
sys.exit(bool(bad))
