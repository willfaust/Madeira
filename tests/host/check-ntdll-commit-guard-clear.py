#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""commit-guard-clear: which 4 KB pages lose a leftover guard mark, run on the host."""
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
cut = part(src, "static int ios_commit_guard_clear_on(void)", "/***********************************************************************\n *           set_page_vprot_exec_write_protect")
code = '''#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
typedef unsigned ULONG; typedef unsigned char BYTE; typedef uintptr_t UINT_PTR;
#define PAGE_GUARD 0x100
#define VPROT_COMMITTED 0x20
#define VPROT_GUARD 0x10
#define ROUND_ADDR(a,m) ((void *)((UINT_PTR)(a) & ~(UINT_PTR)(m)))
static const size_t page_size = 0x1000, host_page_size = 0x4000, host_page_mask = 0x3fff;
static BYTE v[12];
static BYTE get_page_vprot( const void *p ) { return v[(UINT_PTR)p / 0x1000 - 16]; }
static void set_page_vprot_bits( const void *p, size_t s, BYTE set, BYTE clear ) { BYTE *b = &v[(UINT_PTR)p / 0x1000 - 16]; *b = (*b & ~clear) | set; }
#define dprintf(...) ((void)0)
''' + cut + '''
int main( int argc, char **argv )
{
    int i; ULONG prot = argc > 1 ? PAGE_GUARD : 0;
    for (i = 0; i < 12; i++) v[i] = VPROT_GUARD; v[6] |= VPROT_COMMITTED;
    ios_commit_guard_clear( (void *)0x15000, 0x1000, prot | 4 );
    for (i = 0; i < 12; i++) putchar( v[i] & VPROT_GUARD ? 'g' : '.' );
    return 0;
}'''
# the commit is page 5 (its own mark is set_protection's work); its host page is 4 to 7; page 6 is in use
code = code.replace("v[i] = VPROT_GUARD; v[6]", "{ v[i] = VPROT_GUARD; }\n    v[6]")
for env, args, want in (({}, (), "g" * 12), ({"MADEIRA_COMMIT_GUARD_CLEAR": "1"}, (), "gggg.gg.gggg"), ({"MADEIRA_COMMIT_GUARD_CLEAR": "1"}, ("guard",), "g" * 12)):
    rc, out = run(code, env, args)
    check(f"{env or 'unset'} {'(a guarded commit)' if args else ''}: {want}", rc == 0 and out == want, (rc, out))

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
