#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_ICON_HANDLES: the bitmaps made to show a window icon are deleted again."""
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

w = read('wine/dlls/win32u/window.c'); d = read('build/win32u-unix/defwnd_ios.c')
shown = between(w, '        if (need_icons && (icon = get_window_icon_info(', '        owner_hint = NtUserGetWindowRelative(')
kept = '    if (!is_child && (icon = get_window_icon_info('; a = d.index(kept); set_icon = d[a:d.index('\n    }\n', a) + 7]
code = r"""
#include <stdio.h>
#include <stdlib.h>
typedef void *HICON, *HBITMAP, *HWND; typedef unsigned UINT; typedef int BOOL;
#define ICON_SMALL 0
#define ICON_BIG 1
typedef struct { BOOL fIcon; HBITMAP hbmMask, hbmColor; } ICONINFO;
static int live, bad_delete; static char bits[1000]; static unsigned next;
static void NtGdiDeleteObjectApp( void *h ) { if ((char *)h < bits || (char *)h >= bits + sizeof(bits)) bad_delete++; else live--; }
static HICON get_window_icon_info( HWND hwnd, UINT type, HICON icon, ICONINFO *ret )
{
    if (!icon) return NULL;                   /* *ret stays as it was */
    ret->hbmMask = bits + next++ % 999; ret->hbmColor = bits + next++ % 999; live += 2;
    return icon;
}
static void nulldrv_icons( HWND h, HICON a, const ICONINFO *b, HICON c, const ICONINFO *d ) {}
static struct { void (*pSetWindowIcons)( HWND, HICON, const ICONINFO *, HICON, const ICONINFO * ); } drv = { nulldrv_icons }, *user_driver = &drv;
""" + (func(w, 'void delete_window_icon_info( HICON icon, const ICONINFO *info )\n{') if 'void delete_window_icon_info' in w else '') + r"""
static void show( HWND hwnd, HICON icon, HICON icon_small )
{
    ICONINFO ii = { 1, (void *)1, (void *)1 }, ii_small = { 1, (void *)1, (void *)1 }; BOOL need_icons = 1;
""" + shown + r"""
}
static void set( HWND hwnd, HICON icon, HICON icon_small )
{
    ICONINFO ii = { 1, (void *)1, (void *)1 }, ii_small = { 1, (void *)1, (void *)1 }; BOOL is_child = 0;
""" + set_icon + r"""
}
int main(void)
{
    int i; static char a, b;
    for (i = 0; i < 100; i++) show( 0, &a, &b );
    printf( "%d ", live ); live = 0;
    for (i = 0; i < 100; i++) { set( 0, &a, &b ); set( 0, &a, 0 ); set( 0, 0, 0 ); }
    printf( "%d %d\n", live, bad_delete ); return 0;
}
"""
run(code, ((None, '', '0 0 0', 'unset: showing windows and setting icons leaves no bitmap behind'),
           ('0', '', '400 600 0', '0: four handles stay each time, as before')), 'MADEIRA_ICON_HANDLES')
sys.exit(bool(bad))
