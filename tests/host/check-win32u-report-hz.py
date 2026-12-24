#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""report-hz: the modes the virtual monitor lists, with the real functions from sysparams_ios.c."""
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


def func(sig):
    i = src.rindex(sig)
    return src[i:src.index("\n}\n", i) + 3]


cut = part(src, "static const struct { short w, h; } ios_standard_modes[] =", "};") + "};\n" + "".join(func(s) for s in (
    "static int ios_vmode_session_size_enabled(void)", "static BOOL ios_mode_at_index( UINT index", "static int ios_vmode_depths_enabled(void)", "static int ios_report_hz(void)",
    "static BOOL ios_virtual_enum_display_settings( DWORD index"))
code = '''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define dprintf(...) ((void)0)
typedef unsigned UINT, DWORD; typedef int BOOL; typedef long long INT64; enum { FALSE, TRUE };
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define ENUM_CURRENT_SETTINGS (~0u)
#define ENUM_REGISTRY_SETTINGS (~1u)
#define WINE_ENUM_PHYSICAL_SETTINGS (~2u)
enum { DM_POSITION = 1, DM_DISPLAYORIENTATION = 2, DM_BITSPERPEL = 4, DM_PELSWIDTH = 8, DM_PELSHEIGHT = 16, DM_DISPLAYFLAGS = 32, DM_DISPLAYFREQUENCY = 64, DMDO_DEFAULT = 0, ERROR_NO_MORE_FILES = 18 };
typedef struct { DWORD dmFields, dmDisplayOrientation, dmBitsPerPel, dmDisplayFrequency, dmDisplayFlags, dmPelsWidth, dmPelsHeight; struct { int x, y; } dmPosition; } DEVMODEW;
static int ios_screen_def_w = 1408, ios_screen_def_h = 648; static void ios_screen_size( int *w, int *h ) { *w = 1408; *h = 648; } static void RtlSetLastWin32Error( int e ) {} static int ios_session_modes_on(void) { return 0; } static void ios_saved_mode_size( int *w, int *h ) {}
''' + cut + '''
int main( void )
{
    DEVMODEW d; DWORD i; memset( &d, 0, sizeof d );
    for (i = 0; ios_virtual_enum_display_settings( i, &d, 0 ); i++) printf( "%ux%u/%u@%u\\n", d.dmPelsWidth, d.dmPelsHeight, d.dmBitsPerPel, d.dmDisplayFrequency );
    ios_virtual_enum_display_settings( ENUM_CURRENT_SETTINGS, &d, 0 ); printf( "now@%u\\n", d.dmDisplayFrequency );
    return 0;
}'''


def modes(**e):
    rc, out = run(code, {"MADEIRA_" + k: v for k, v in e.items()})
    check(f"runs with {e}", rc == 0, out)
    l = out.split()
    return l[:-1], l[-1:]


base, now = modes()
check("unset: 60 Hz only", base and all(m.endswith("@60") for m in base) and now == ["now@60"], base)
for e in ({"SESSION_HZ": "120"}, {"REPORT_HZ": "0", "SESSION_HZ": "120"}, {"REPORT_HZ": "1"}, {"REPORT_HZ": "1", "SESSION_HZ": "60"}, {"REPORT_HZ": "1", "SESSION_HZ": "999"}):
    check(f"{e}: the same list", modes(**e) == (base, now))
both = [x for m in base for x in (m, m.replace("@60", "@120"))]
check("on at 120: every size at 60 and 120, the screen at 120", modes(REPORT_HZ="1", SESSION_HZ="120") == (both, ["now@120"]))
deep, _ = modes(VMODE_DEPTHS="1")
check("also with the 16-bit and 8-bit lists", modes(REPORT_HZ="1", SESSION_HZ="120", VMODE_DEPTHS="1")[0] == [x for m in deep for x in (m, m.replace("@60", "@120"))])
lib = (root / "app/Madeira/Library.swift").read_text()
check("the app gives the rate at launch and takes it back at the end", lib.count('setenv("MADEIRA_SESSION_HZ"') == 1 and 'unsetenv("MADEIRA_SESSION_HZ")' in (root / "app/Madeira/WineProcessBridge.m").read_text())

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
