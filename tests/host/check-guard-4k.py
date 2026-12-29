#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_GUARD_4K: a guard page guards its own 4 KB, not its neighbours in the same 16 KB iOS page.

Microsoft Flight Simulator 2024 guards one 4 KB page and reads its own data in the next one; both lie in one iOS page,
so Madeira answered STATUS_GUARD_PAGE_VIOLATION (0x80000001) and the game stopped. Unset, the
rule is on for 32-bit programs only (Chromium up to 2013: Wizard101's launcher, Half-Life 2: Update). The guard part of both fault handlers in
build/ntdll-unix/virtual_ios.c is cut out and compiled on the host over a model of the page table.
"""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

R = Path(__file__).resolve().parents[2]
src = (R / "build/ntdll-unix/virtual_ios.c").read_text()
ok = True


def check(what, cond):
    global ok
    print(("ok   " if cond else "FAIL ") + what)
    ok = ok and bool(cond)


start = src.index("static int ios_guard_is_neighbour(")
helper = src[start:src.index("\n}\n", start) + 3]
blocks = re.findall(r"        \{\n            const int neighbour = ios_guard_is_neighbour\( addr \);.*?\n        \}\n", src, re.S)
check("both fault handlers use the rule", len(blocks) == 2)
check("both do the same", len(set(blocks)) == 1)

cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
if not cc or not blocks:
    print("SKIP host compile")
else:
    harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
typedef unsigned char BYTE;
typedef unsigned int NTSTATUS;
#define VPROT_GUARD 0x10
#define STATUS_SUCCESS 0
#define STATUS_GUARD_PAGE_VIOLATION 0x80000001
static BYTE table[8] = { 3, 3, 3 | VPROT_GUARD, 3, 3, 3, 3, 3 };   /* two 16 KB pages; only the third 4 KB page is guarded */
static const size_t host_page_size = 0x4000;
static BYTE get_page_vprot( const void *addr ) { return table[((size_t)addr >> 12) & 7]; }
static void set_page_vprot_bits( void *p, size_t size, BYTE set, BYTE clear )
{ size_t i = ((size_t)p >> 12) & 7, n; for (n = 0; n < size >> 12; n++) table[i + n] = (table[i + n] & ~clear) | set; }
static int opened;
static int ios_wow_in_any_window( const void *addr ) { return getenv( "WOW" ) != NULL; }
static void mprotect_range( void *p, size_t size, BYTE a, BYTE b ) { opened++; }
''' + helper + r'''
static NTSTATUS hit( char *addr )
{
    NTSTATUS ret = 1;
    char *page = (char *)((size_t)addr & ~(size_t)0x3fff);
''' + blocks[0] + r'''
    return ret;
}
int main(int argc, char **argv)
{
    NTSTATUS st = hit( (char *)strtoul( argv[1], NULL, 0 ));
    printf( "%x %d %d", st, opened, table[2] & VPROT_GUARD );
    return 0;
}
'''
    with tempfile.TemporaryDirectory() as d:
        c = Path(d) / "t.c"
        c.write_text(harness)
        r = subprocess.run([cc, "-Wall", "-Wno-unused-parameter", "-o", d + "/t", str(c)], capture_output=True, text=True)
        check("the rule compiles on the host", r.returncode == 0)
        if r.returncode:
            print(r.stderr[:1500])
        else:
            def run(value, addr, wow=False):
                env = {} if value is None else {"MADEIRA_GUARD_4K": value}
                if wow:
                    env["WOW"] = "1"
                return subprocess.run([d + "/t", addr], env=env, capture_output=True, text=True).stdout
            check("on, the neighbour's data: the page opens and the access runs again", run("1", "0x3f98") == "0 1 0")
            check("on, the guarded page itself: still a guard page exception", run("1", "0x2010") == "80000001 1 0")
            check("unset, 32-bit: the neighbour's data opens, the guarded page still raises",
                  run(None, "0x3f98", True) == "0 1 0" and run(None, "0x2010", True) == "80000001 1 0")
            check("0, 32-bit: as before", run("0", "0x3f98", True) == "80000001 1 0")
            check("unset, 64-bit: as before, a guard page exception for both",
                  run(None, "0x3f98") == run(None, "0x2010") == "80000001 1 0")
            check("0: as before", run("0", "0x3f98") == "80000001 1 0")

cat = (R / "build/tools/gen-config-catalog.py").read_text()
check("the settings catalog documents the switch, on for Microsoft Flight Simulator 2024 only",
      '"env.MADEIRA_GUARD_4K": {' in cat and '"steam:2537590 exe:FlightSimulator2024.exe")' in cat)
sys.exit(0 if ok else 1)
