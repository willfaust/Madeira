#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""alias-keep-exec (virtual_ios.c, env.MADEIRA_ALIAS_KEEP_EXEC = 1, off by default): JIT-pool memory a program makes PAGE_READWRITE
stays connected to the pool.

A model of one 16 KB page: a memfd stands for the pool, a private mapping for what VM_PROT_COPY does on iOS. The start of the
production mprotect_exec decides. A program makes its code block writable, stores a byte, and reads a file into the block; the
kernel side writes that through the pool, so the program must see it there. That iOS makes the page private is taken from a
player's log, not from this test.
"""
from pathlib import Path
import os, re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
failures = []


def check(cond, what):
    print(('ok   ' if cond else 'FAIL ') + what)
    if not cond:
        failures.append(what)


def fn(src, name):
    """The definition of `name` at the left margin, without its forward declarations."""
    for m in re.finditer(r'^[A-Za-z_][^\n;{}]*\b' + name + r'\s*\(', src, re.M):
        end = src.find('\n{', m.start())
        if end >= 0 and ';' not in re.sub(r'/\*.*?\*/', '', src[m.start():end], flags=re.S):
            return src[m.start():src.index('\n}', end) + 2] + '\n'
    raise SystemExit('FAIL ' + name + ' not found')


def block(src, start):
    """The brace-balanced statement that begins with the line holding `start`."""
    i = src.rindex('\n', 0, src.index(start)) + 1
    depth, j = 0, src.index('{', i)
    while True:
        depth += {'{': 1, '}': -1}.get(src[j], 0)
        j += 1
        if not depth:
            return src[i:j] + '\n'


def run(name, code, cc=('cc',), under=(), env=None, libs=()):
    with tempfile.TemporaryDirectory() as d:
        c, exe = Path(d, name + '.c'), str(Path(d, name))
        c.write_text(code)
        r = subprocess.run([*cc, '-w', '-O1', '-o', exe, str(c), '-lpthread', *libs], capture_output=True, text=True)
        if r.returncode:
            return 'BUILD ' + r.stderr[-1500:]
        try:
            r = subprocess.run([*under, exe], capture_output=True, text=True, timeout=60, env={**os.environ, **(env or {})})
        except subprocess.TimeoutExpired:
            return 'TIMEOUT'
        return r.stdout + ('' if r.returncode in (0, 1) else f'\nexit {r.returncode}')


virt = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
i = virt.index('    if ((unix_prot & PROT_WRITE) && !(unix_prot & PROT_EXEC))\n    {\n        /* ml391 (task #60)')
top = virt.rindex("(unix_prot & PROT_EXEC)  ? 'x' : '-');\n", 0, i)
part = virt[virt.index('\n', top) + 1:virt.index('    if (unix_prot & PROT_EXEC)\n', i)]
code = r'''#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>
#define SZ 0x4000
typedef int kern_return_t; typedef uintptr_t vm_address_t;
#define KERN_SUCCESS 0
#define FALSE 0
#define mach_task_self() 0
#define VM_PROT_READ 1
#define VM_PROT_WRITE 2
#define VM_PROT_COPY 16
#define ERR(...) ((void)0)
static int ios_in_mach_exc, fd, can_exec = 1, can_write, aliased = 1;
static char *g, *rw;
int ios_jit_anon_alias_find_cover( void *p, size_t n, void **a, void **b ) { return aliased; }
static int vm_protect( int t, vm_address_t a, size_t n, int max, int prot )
{
    if (can_write) return mprotect( g, SZ, PROT_READ | PROT_WRITE );
    if (!(prot & VM_PROT_COPY)) return 2;
    mmap( g, SZ, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE, fd, 0 ); can_write = 1; can_exec = 0;   /* private, no more execute */
    return 0;
}
static int model_mprotect( void *a, size_t n, int prot ) { return can_exec ? mprotect( a, n, PROT_READ ) : -1; }
#define mprotect model_mprotect
static int decide( void *base, size_t size, int unix_prot )
{
''' + part + r'''
    return -2;
}
#undef mprotect
int main(void)
{
    int p[2], rc, writable;
    fd = memfd_create( "pool", 0 ); ftruncate( fd, SZ );
    rw = mmap( 0, SZ, 3, MAP_SHARED, fd, 0 ); g = mmap( 0, SZ, PROT_READ, MAP_SHARED, fd, 0 );
    if (getenv( "PLAIN" )) aliased = 0;
    rc = decide( g, SZ, PROT_READ | PROT_WRITE );
    pipe( p ); write( p[1], "x", 1 ); writable = read( p[0], g, 1 ) == 1;   /* EFAULT when the page is not writable */
    if (!writable) rw[0] = 'x';                                             /* the store emulator */
    memcpy( rw + 0x100, "NEWCODE", 8 );                                     /* ReadFile into the block, through the pool */
    printf( "rc %d writable %d store %c file %s", rc, writable, g[0], g[0x100] ? g + 0x100 : "LOST" );
    return 0;
}
'''
on = {'MADEIRA_ALIAS_KEEP_EXEC': '1'}
out = run('keep', code, env=on)
check(out == 'rc 0 writable 0 store x file NEWCODE', 'with the switch the program reads what the file put there: ' + out[-200:])
check(run('keep', code) == 'rc 0 writable 1 store x file LOST', 'without it nothing changed')
check(run('keep', code, env={**on, 'PLAIN': '1'}).startswith('rc 0 writable 1'), 'memory outside the pool goes the usual way with the switch, too')

print('PASS' if not failures else f'{len(failures)} FAILED')
sys.exit(bool(failures))
