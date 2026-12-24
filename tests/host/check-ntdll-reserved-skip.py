#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""reserved-skip: the search past the kernel's fixed regions, cut from virtual_ios.c and run against a made-up address map."""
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
cut = part(src, "#define IOS_RESERVED_SKIP_MAX 64", "/* skip-test:end */")
code = '''#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef void *(*ios_reserved_once_fn)( void *low, void *high, void *ctx, void **refused, int *err );
''' + cut + '''
static struct reg { uintptr_t lo, hi; unsigned cur, max; } map[8]; static int nmap; static size_t want; static int down, calls, other;
static int info( uintptr_t a, uintptr_t *lo, uintptr_t *hi, unsigned *cur, unsigned *max )
{ int i; for (i = 0; i < nmap; i++) if (map[i].hi > a) { *lo = map[i].lo; *hi = map[i].hi; *cur = map[i].cur; *max = map[i].max; return 1; } return 0; }
static int next( uintptr_t a, uintptr_t *lo, uintptr_t *hi, unsigned *max ) { unsigned c; return info( a, lo, hi, &c, max ); }
static int ios_va_blocker( const void *a, size_t s, uintptr_t *lo, uintptr_t *hi ) { return ios_va_blocker_scan( (uintptr_t)a, s, next, lo, hi ); }
/* Wine's table calls everything free; the kernel refuses a range that holds a fixed region */
static void *once( void *low, void *high, void *ctx, void **refused, int *err )
{
    uintptr_t a = down ? (uintptr_t)high - want : (uintptr_t)low, l, h;
    calls++;
    if ((uintptr_t)high - (uintptr_t)low < want) return NULL;
    if (other || ios_va_blocker( (void *)a, want, &l, &h )) { *refused = (void *)a; *err = other ? EINVAL : ENOMEM; return NULL; }
    return (void *)a;
}
#define T(c) do { if (!(c)) { printf( "line %d: %s\\n", __LINE__, #c ); bad = 1; } } while (0)
#define SET(...) do { struct reg r_[] = { __VA_ARGS__ }; memcpy( map, r_, sizeof r_ ); nmap = sizeof r_ / sizeof *r_; } while (0)
static void *skip( uintptr_t lo, uintptr_t hi, unsigned *j )
{ uintptr_t a = 0, b = 0; unsigned n = 0; *j = 0; calls = 0;
  return ios_reserved_skip( (void *)lo, (void *)hi, want, down, 0xffff, once, NULL, (void *)(down ? hi - want : lo), &n, j, &a, &b ); }
int main( int argc, char **argv )
{
    int bad = 0; unsigned j, n = 0, tried; want = 0x100000;
    T( ios_reserved_skip_enabled() == (argc == 1) );
    SET( { 0x1010000, 0x1014000, 0, 0 }, { 0x1014000, 0x1020000, 0, 0 }, { 0x1090000, 0x1094000, 0, 0 }, { 0x2000000, 0x2010000, 3, 7 } );
    T( skip( 0x1000000, 0x1800000, &j ) == (void *)0x10a0000 && j == 2 );      /* past two blocks, 64 KB aligned */
    down = 1; T( skip( 0x0f00000, 0x1100000, &j ) == (void *)0xf10000 && j == 1 );   /* top-down: just below the first block */
    T( !skip( 0x1000000, 0x1100000, &j ) );                                     /* no room below: the request fails as before */
    down = 0; other = 1; T( !skip( 0x1000000, 0x1800000, &j ) && calls == 1 ); other = 0;   /* another error is not walked past */
    nmap = 0; T( !skip( 0x1000000, 0x1800000, &j ) && !j && !calls );            /* no kernel region explains it */
    SET( { 0x1000000, 0x1010000, 0, 0 }, { 0x1100000, 0x1200000, 3, 7 }, { 0x1200000, 0x1300000, 0, 7 } );
    T( ios_reserved_kernel_hole( (void *)0x1000000, (void *)0x1400000, want, 0, once, NULL, info, &n, &tried ) == (void *)0x1200000 && tried == 1 );
    down = 1; T( ios_reserved_kernel_hole( (void *)0x1000000, (void *)0x1400000, want, 1, once, NULL, info, &n, &tried ) == (void *)0x1300000 );
    T( !ios_reserved_kernel_hole( (void *)0x1000000, (void *)0x1180000, want, 1, once, NULL, info, &n, &tried ) && !tried );
    return bad;
}'''
rc, out = run(code)
check("skips past fixed regions both ways, uses only free stretches, stops at other errors", rc == 0, out)
rc, out = run(code, {"MADEIRA_RESERVED_SKIP": "0"}, ("off",))
check("env.MADEIRA_RESERVED_SKIP = 0 turns it off", rc == 0, out)
check("only the last attempt asks for it", src.count("ios_reserved_skip_now = 1;") == 1 and src.count("ios_reserved_skip_now = 0;") == 1)

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
