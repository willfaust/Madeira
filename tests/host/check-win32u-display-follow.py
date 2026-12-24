#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""display-follow-borderless: which windows the virtual monitor follows, run on the host."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
ok = True


def check(what, cond, detail=""):
    global ok
    print(("ok   " if cond else "FAIL ") + what + (("\n     " + str(detail)[:1500]) if detail and not cond else ""))
    ok = ok and bool(cond)


def part(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


def run(code, env=None, args=()):
    """Compile with warnings as errors, run, return (exit code, output)."""
    cc = shutil.which("cc") or shutil.which("clang")
    if not cc:
        sys.exit("no C compiler")
    with tempfile.TemporaryDirectory() as tmp:
        c, exe = Path(tmp) / "t.c", Path(tmp) / "t"
        c.write_text(code)
        r = subprocess.run([cc, "-std=gnu11", "-O1", "-Wall", "-Werror", "-Wno-unused-function", "-Wno-unused-variable", "-o", str(exe), str(c)], capture_output=True, text=True)
        if r.returncode:
            return 99, r.stderr
        r = subprocess.run([str(exe), *args], capture_output=True, text=True, env={**{k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}, **(env or {})})
        return r.returncode, r.stdout + r.stderr


src = (root / "build/win32u-unix/sysparams_ios.c").read_text()
cut = part(src, "static HWND ios_follow_hwnd;", "/* MADEIRA_VIRTUAL_MODE_SET=0")
code = '''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STDERR_FILENO 2
#define dprintf(...) ((void)0)
typedef long HWND; typedef unsigned UINT, DWORD; typedef int BOOL; typedef struct { int left, top, right, bottom; } RECT;
enum { FALSE, GA_PARENT = 1, GWL_STYLE = -16, GWL_EXSTYLE = -20, SWP_HIDEWINDOW = 0x80, WS_EX_TOOLWINDOW = 0x80, WS_EX_NOACTIVATE = 0x8000000 };
#define WS_VISIBLE 0x10000000u
#define WS_CHILD 0x40000000u
#define WS_MINIMIZE 0x20000000u
#define WS_CAPTION 0xc00000u
static int ios_screen_def_w = 1408, ios_screen_def_h = 648, ios_screen_cur_w = 1408, ios_screen_cur_h = 648; static DWORD style;
static HWND NtUserGetAncestor( HWND h, int t ) { return 1; } static HWND get_desktop_window( void ) { return 1; }
static DWORD get_window_thread( HWND h, void *p ) { return 5; } static DWORD GetCurrentThreadId( void ) { return 5; }
static DWORD get_window_long( HWND h, int i ) { return i == GWL_STYLE ? style : 0; }
static void ios_screen_size( int *w, int *h ) { *w = ios_screen_cur_w; *h = ios_screen_cur_h; } static void ios_publish_screen_size( BOOL b ) {}
''' + cut + '''
static void go( HWND h, DWORD s, int x, int w, int hh, UINT f ) { RECT r = { x, 0, x + w, hh }; style = s; ios_display_follow_window( h, f, &r ); printf( "%d ", ios_screen_cur_w ); }
int main( void )
{
    DWORD v = 0x14000000;
    printf( "%d ", ios_display_follow_enabled() );
    go( 9, v, 0, 800, 600, 0 ); go( 8, v | WS_CAPTION, 0, 640, 480, 0 ); go( 9, v, 5, 800, 600, 0 ); go( 9, v, 0, 200, 100, 0 );
    go( 9, v, 0, 800, 600, 0 ); go( 9, v, 0, 1408, 648, 0 ); go( 9, v, 0, 800, 600, 0 ); go( 9, v, 0, 800, 600, SWP_HIDEWINDOW );
    go( 9, v, 0, 800, 600, 0 ); ios_display_follow_window_gone( 8 ); printf( "%d ", ios_screen_cur_w ); ios_display_follow_window_gone( 9 ); printf( "%d", ios_screen_cur_w );
    return 0;
}'''
for env, on in (({}, 0), ({"MADEIRA_DISPLAY_FOLLOW_BORDERLESS": "1"}, 1)):
    rc, out = run(code, env)
    check(f"follow, ignore a framed window, give back on move, growth, hide and destroy; switch {on}", rc == 0 and out == f"{on} 800 800 1408 1408 800 1408 800 1408 800 800 1408", (rc, out))
d = (root / "build/win32u-unix/driver_ios.c").read_text()
check("both driver hooks ask the switch first", "if (ios_display_follow_enabled()) ios_display_follow_window(" in d and "ios_display_follow_enabled() ? winios_drv_destroy_window" in d)

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
