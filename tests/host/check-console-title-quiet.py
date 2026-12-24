#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_CONSOLE_TITLE_QUIET: a console program without a console may set its title and text colours.

SMAPI (Stardew Valley) stopped with "System.IO.IOException: Invalid access." at its first line. console_ioctl and its
rule are cut out of wine/dlls/kernelbase/console.c and compiled on the host with small stand-ins.
"""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

R = Path(__file__).resolve().parents[2]
src = (R / "wine/dlls/kernelbase/console.c").read_text()
ok = True


def check(what, cond):
    global ok
    print(("ok   " if cond else "FAIL ") + what)
    ok = ok and bool(cond)


start = src.index("static BOOL console_no_window_ok(")
body = src[start:src.index("BOOL is_console_handle(", start)]
cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
if not cc:
    print("SKIP host compile: no C compiler")
else:
    harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>
typedef int BOOL; typedef unsigned int DWORD, NTSTATUS; typedef void *HANDLE; typedef wchar_t WCHAR;
typedef struct { unsigned long Information; } IO_STATUS_BLOCK;
#define TRUE 1
#define FALSE 0
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define WARN(...) (void)0
#define CONSOLE_HANDLE_SHELL_NO_WINDOW ((HANDLE)3)
#define IOCTL_CONDRV_SET_TITLE 18
#define IOCTL_CONDRV_GET_TITLE 17
#define IOCTL_CONDRV_SET_OUTPUT_INFO 35
#define ERROR_INVALID_ACCESS 12
#define STATUS_SUCCESS 0
#define STATUS_INVALID_PARAMETER 0xc000000d
#define STATUS_INVALID_HANDLE 0xc0000008
static DWORD last_error, device_calls;
static void SetLastError( DWORD e ) { last_error = e; }
static BOOL set_ntstatus( NTSTATUS st ) { last_error = 6; return !st; }
static DWORD GetEnvironmentVariableW( const WCHAR *name, WCHAR *out, DWORD size )
{ const char *e = getenv( "MADEIRA_CONSOLE_TITLE_QUIET" ); if (!e) return 0; out[0] = e[0]; out[1] = 0; return 1; }
static NTSTATUS NtDeviceIoControlFile( HANDLE h, void *a, void *b, void *c, IO_STATUS_BLOCK *io, DWORD code, void *in, DWORD ic, void *out, DWORD oc )
{ device_calls++; io->Information = 0; return 0; }
''' + body + r'''
int main(void)
{
    DWORD read = 7;
    int t = console_ioctl( CONSOLE_HANDLE_SHELL_NO_WINDOW, IOCTL_CONDRV_SET_TITLE, 0, 0, 0, 0, &read );
    int c = console_ioctl( CONSOLE_HANDLE_SHELL_NO_WINDOW, IOCTL_CONDRV_SET_OUTPUT_INFO, 0, 0, 0, 0, NULL );
    int g = console_ioctl( CONSOLE_HANDLE_SHELL_NO_WINDOW, IOCTL_CONDRV_GET_TITLE, 0, 0, 0, 0, NULL );
    printf( "%d%d%d %u %u ", t, c, g, last_error, device_calls );
    console_ioctl( (HANDLE)8, IOCTL_CONDRV_SET_TITLE, 0, 0, 0, 0, NULL );
    printf( "%u", device_calls );
    return 0;
}
'''
    with tempfile.TemporaryDirectory() as d:
        c = Path(d) / "t.c"
        c.write_text(harness)
        r = subprocess.run([cc, "-Wall", "-o", d + "/t", str(c)], capture_output=True, text=True)
        check("the code compiles on the host", r.returncode == 0)
        if r.returncode:
            print(r.stderr[:1500])
        else:
            def run(value):
                env = {} if value is None else {"MADEIRA_CONSOLE_TITLE_QUIET": value}
                return subprocess.run([d + "/t"], env=env, capture_output=True, text=True).stdout
            check("on: title and colours answer yes, reading the title still fails, a real console is asked", run("1") == "110 12 0 1")
            check("unset: all three fail as before", run(None) == "000 12 0 1")
            check("0: all three fail as before", run("0") == "000 12 0 1")

cat = (R / "build/tools/gen-config-catalog.py").read_text()
check("the settings catalog documents the switch, on for SMAPI", '"env.MADEIRA_CONSOLE_TITLE_QUIET": {' in cat
      and 'exe:StardewModdingAPI.exe")' in cat)
sys.exit(0 if ok else 1)
