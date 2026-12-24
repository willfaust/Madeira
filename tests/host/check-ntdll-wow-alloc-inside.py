#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""wow-alloc-inside: the helpers of env.MADEIRA_WOW_ALLOC_INSIDE, cut from virtual_ios.c and run against a fake allocator."""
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


src = (root / "build/ntdll-unix/virtual_ios.c").read_text()
cut = part(src, "static int ios_wow_alloc_inside_on( void )", "#endif")
code = '''#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
typedef uintptr_t ULONG_PTR; typedef size_t SIZE_T; typedef unsigned ULONG; typedef int NTSTATUS; typedef void *HANDLE;
typedef struct { int Type; } MEM_EXTENDED_PARAMETER; enum { MemExtendedParameterAddressRequirements = 1 };
#define STATUS_SUCCESS 0
#define STATUS_NO_MEMORY ((int)0xc0000017)
#define MEM_RELEASE 0x8000
#define IOS_WOW_WINDOW_SIZE 0x100000000ull
#define BASE 0x4000000000ull
static ULONG_PTR wow = BASE, give; static int freed, fail;
static ULONG_PTR ios_wow_base( void ) { return wow; }
static HANDLE NtCurrentProcess( void ) { return (HANDLE)-1; }
static int NtFreeVirtualMemory( HANDLE p, void **a, SIZE_T *s, ULONG t ) { freed++; return 0; }
static NTSTATUS allocate_virtual_memory( void **r, SIZE_T *s, ULONG t, ULONG p, ULONG_PTR lo, ULONG_PTR hi, ULONG_PTR al, ULONG at )
{ if (fail || hi != IOS_WOW_WINDOW_SIZE - 1) return STATUS_NO_MEMORY; *r = (void *)give; return 0; }
#define T(c) do { if (!(c)) { printf( "line %d: %s\\n", __LINE__, #c ); bad = 1; } } while (0)
''' + cut + '''
int main( int argc, char **argv )
{
    MEM_EXTENDED_PARAMETER p = { 1 }, q = { 2 }; int on = argc > 1, bad = 0; void *r = (void *)0x7000000000; SIZE_T s = 0x1000;
    T( ios_wow_alloc_inside_on() == on );
    T( ios_wow_ex_noceiling( &p, 1, NULL, 0, 0 ) == on );
    T( !ios_wow_ex_noceiling( &q, 1, NULL, 0, 0 ) && !ios_wow_ex_noceiling( &p, 1, NULL, 0, 5 ) && !ios_wow_ex_noceiling( &p, 1, &p, 0, 0 ) );
    T( !ios_wow_outside( BASE, BASE, IOS_WOW_WINDOW_SIZE ) && ios_wow_outside( BASE, BASE + 1, IOS_WOW_WINDOW_SIZE ) && ios_wow_outside( BASE, BASE - 1, 1 ) );
    give = BASE + 0x10000;
    T( !ios_wow_alloc_inside( &r, &s, s, 0, 0 ) && (ULONG_PTR)r == give && freed == 1 );
    give = 0x100; r = (void *)0x7000000000; freed = 0;
    T( ios_wow_alloc_inside( &r, &s, s, 0, 0 ) == STATUS_NO_MEMORY && !r && freed == 2 );   /* both blocks given back */
    fail = 1; r = (void *)0x7000000000; freed = 0;
    T( ios_wow_alloc_inside( &r, &s, s, 0, 0 ) == STATUS_NO_MEMORY && !r && freed == 1 );
    wow = 0; T( !ios_wow_ex_noceiling( &p, 1, NULL, 0, 0 ) );
    return bad;
}'''
for env, args in (({}, ()), ({"MADEIRA_WOW_ALLOC_INSIDE": "0"}, ()), ({"MADEIRA_WOW_ALLOC_INSIDE": "1"}, ("on",))):
    rc, out = run(code, env, args)
    check(f"helpers with {env or 'the line unset'}", rc == 0, out)

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
