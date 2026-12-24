#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_VA_HINT_PAST_END: a reservation wanted above the end of the iOS address map is placed elsewhere.

Spelunky 2 asked for 32 MB at 0x7ef7f800000 (iOS maps end at 512 GB or less), was refused and asked again without
end (134,217,728 refusals in one player report). The rule functions are cut out of build/ntdll-unix/virtual_ios.c
and compiled on the host; the call in NtAllocateVirtualMemory is checked in the source.
"""
from pathlib import Path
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


start = src.index("static int ios_va_hint_past_end(")
end = src.index("/* ---- end va-hint-past-end ---- */", start)
body = src[start:end]
alloc = src[src.index("static NTSTATUS ios_allocate_vm( HANDLE process"):]   # hint-storm: the body behind NtAllocateVirtualMemory
call = alloc.find("ios_va_hint_past_end( st, (ULONG_PTR)ios_req_hint")
check("NtAllocateVirtualMemory asks the rule with the address the program wanted", call > 0)
check("it does so once, before the failure is logged",
      src.count("ios_va_hint_past_end( st,") == 1 and call < alloc.index("ios_oversize_commit_failed( jumbo_hint"))
piece = alloc[call:call + 1700]
check("the program's address and size change only when the new place was granted",
      piece.index("if (!pst)") < piece.index("*ret = place;") < piece.index("st = STATUS_SUCCESS;"))

cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
if not cc:
    print("SKIP host compile: no C compiler")
else:
    harness = r'''
#include <stdio.h>
#include <stdlib.h>
typedef unsigned long SIZE_T, ULONG_PTR;
typedef unsigned int ULONG;
#define MEM_COMMIT 0x1000
#define MEM_RESERVE 0x2000
#define MEM_REPLACE_PLACEHOLDER 0x4000
#define MEM_RESERVE_PLACEHOLDER 0x40000
#define STATUS_CONFLICTING_ADDRESSES 0xc0000018
''' + body + r'''
int main(int argc, char **argv)
{
    const ULONG_PTR END = 0x8000000000ull;
    const ULONG both = MEM_RESERVE | MEM_COMMIT;
    printf( "%d%d%d%d%d%d%d%d%d%d ",
        ios_va_hint_past_end( 0xc0000018, 0x7ef7f800000ull, 0x2000000, both, END ),
        ios_va_hint_past_end( 0xc0000018, END, 0x2000000, MEM_RESERVE, END ),
        ios_va_hint_past_end( 0xc0000018, 0x7318000000ull, 0x2000000, both, END ),
        ios_va_hint_past_end( 0xc0000017, 0x7ef7f800000ull, 0x2000000, both, END ),
        ios_va_hint_past_end( 0, 0x7ef7f800000ull, 0x2000000, both, END ),
        ios_va_hint_past_end( 0xc0000018, 0x7ef7f800000ull, 0x2000000, MEM_COMMIT, END ),
        ios_va_hint_past_end( 0xc0000018, 0x7ef7f800000ull, 0x2000000, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER, END ),
        ios_va_hint_past_end( 0xc0000018, 0x7fffffff0000ull, 0x2000000, both, END ),
        ios_va_hint_past_end( 0xc0000018, 0x7ffffff00000ull, 0x2000000, both, END ),
        ios_va_hint_past_end( 0xc0000018, 0x7ef7f800000ull, 0x2000000, both, 0 ));
    printf( "%lx %lx %lx %lx\n", ios_va_hint_align( 0x2000000 ), ios_va_hint_align( 0x2010000 ),
            ios_va_hint_align( 0x10000 ), ios_va_hint_align( 0x8000000 ));
    return 0;
}
'''
    with tempfile.TemporaryDirectory() as d:
        c = Path(d) / "t.c"
        c.write_text(harness)
        r = subprocess.run([cc, "-Wall", "-Werror", "-Wno-unused-function", "-o", d + "/t", str(c)], capture_output=True, text=True)
        check("the rule compiles on the host", r.returncode == 0)
        if r.returncode:
            print(r.stderr[:1500])
        else:
            for value, want in (("1", "1100000000"), (None, "0000000000"), ("0", "0000000000")):
                env = {} if value is None else {"MADEIRA_VA_HINT_PAST_END": value}
                out = subprocess.run([d + "/t"], env=env, capture_output=True, text=True).stdout.split()
                check(f"switch {value}: only a refused reservation above the map's end is moved", out[0] == want)
            check("alignment: 32 MB keeps its own, odd, small and very large sizes take none", out[1:] == ["2000000", "0", "0", "0"])

cat = (R / "build/tools/gen-config-catalog.py").read_text()
check("the settings catalog documents the switch, on for Spelunky 2 only",
      '"env.MADEIRA_VA_HINT_PAST_END": {' in cat and '"steam:418530 exe:Spel2.exe")' in cat)
sys.exit(0 if ok else 1)
