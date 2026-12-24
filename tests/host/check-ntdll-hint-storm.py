#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""hint-storm: the parser and the counter of env.MADEIRA_HINT_STORM_N, cut from virtual_ios.c and run on the host."""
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
cut = part(src, "struct ios_hint_storm {", "static unsigned int ios_hint_storm_limit( void )")
rc, out = run('''#include <stdio.h>
#include <stdlib.h>
#define T(c) do { if (!(c)) { printf( "line %d: %s\\n", __LINE__, #c ); bad = 1; } } while (0)
''' + cut + '''
int main( void )
{
    struct ios_hint_storm hs = { 0, 0 }; int bad = 0; unsigned i;
    const char *off[] = { "", "0", "255", "65537", "12x", "-1" };
    T( !ios_hint_storm_parse( NULL ) );
    for (i = 0; i < 6; i++) T( !ios_hint_storm_parse( off[i] ) );
    T( ios_hint_storm_parse( "256" ) == 256 && ios_hint_storm_parse( "65536" ) == 65536 );
    for (i = 1; i < 300; i++) T( !ios_hint_storm_note( &hs, 1, 0, 32, 300 ) );
    T( ios_hint_storm_note( &hs, 1, 0, 32, 300 ) && ios_hint_storm_note( &hs, 1, 0, 32, 300 ) );
    T( !ios_hint_storm_note( &hs, 0, 0, 32, 300 ) && hs.n == 301 );   /* another failure */
    T( !ios_hint_storm_note( &hs, 1, 0, 64, 300 ) && hs.n == 1 );     /* another size */
    T( !ios_hint_storm_note( &hs, 0, 1, 64, 300 ) && !hs.n );         /* a success */
    return bad;
}''')
check("off outside 256..65536; served from the N-th refusal; size change and success reset", rc == 0, out)
w = part(src, "NTSTATUS WINAPI NtAllocateVirtualMemory( HANDLE process, PVOID *ret", "\n}\n")
check("only this process's reservations above the end of the map are counted", "process == NtCurrentProcess() && ret && size_ptr" in w and "(ULONG_PTR)hint >= (ULONG_PTR)host_addr_space_limit" in w)

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
