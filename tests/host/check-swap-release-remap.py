#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""swap-release-remap (virtual_ios.c): a block that leaves the swap file keeps its contents visible all the time.

Runs the production ios_swap_release_range on a 16 MB file-backed block that always holds 0x5a while another thread
reads it. Before: fresh zero pages went to the live address first and the data came back afterwards. vm_remap is
stood in for by mremap here, so the iOS call itself needs a device.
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
code = '''#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <pthread.h>
#include <unistd.h>
#include <sys/mman.h>
typedef uintptr_t vm_address_t; typedef int vm_prot_t, kern_return_t;
#define KERN_SUCCESS 0
#define FALSE 0
#define mach_task_self() 0
#define VM_FLAGS_FIXED 0
#define VM_FLAGS_OVERWRITE 0x4000
#define VM_INHERIT_COPY 1
#define MS_KILLPAGES 0
#define IOS_SWAP_CHURN_NS 1
static int refuse;
static int vm_remap( int t, vm_address_t *to, size_t n, int mask, int flags, int from, vm_address_t src, int copy, int *c, int *m, int inh )
{
    if (refuse || flags != VM_FLAGS_OVERWRITE || copy) return 3;
    return mremap( (void *)src, n, n, MREMAP_MAYMOVE | MREMAP_FIXED, (void *)*to ) == MAP_FAILED;
}
static size_t host_page_mask = 16383; static int ios_swap_fd, ios_swap_broad; static unsigned ios_swap_n;
static unsigned long long ios_swap_releases, ios_swap_unbacks, ios_swap_bytes, ios_swap_img_bytes;
static struct { char *va; size_t len; uint64_t off, born; size_t key; int resv, img; unsigned holes; } ios_swap_ext[16384];
static void ios_swap_late_touch( const void *a, size_t s ) {} static void ios_swap_late_drop( const void *a, size_t s, int k ) {}
static uint64_t ios_swap_now_ns( void ) { return 0; } static void ios_swap_churn_note( size_t a, uint64_t b ) {} static void ios_swap_give( uint64_t o, size_t l ) {}
static int get_host_page_vprot( void *p ) { return 0; } static int get_unix_prot( int v ) { return 3; }
static int mprotect_range( void *a, size_t s, int x, int y ) { return mprotect( a, s, 3 ); }
static void *anon_mmap_fixed( void *a, size_t s, int p, int f ) { return mmap( a, s, p, MAP_PRIVATE | MAP_ANON | MAP_FIXED | f, -1, 0 ); }
''' + (fn(virt, 'ios_swap_copy_back_remap') if 'static int ios_swap_copy_back_remap( char' in virt else '') + fn(virt, 'ios_swap_release_range') + '''
static volatile int stop; static char *g; static size_t N = 16 << 20; static unsigned long bad, reads;
static void *reader( void *x )
{ size_t i; while (!stop) for (i = 0; i < N; i += 16384) { reads++; if (((volatile char *)g)[i + 64] != 0x5a) bad++; } return 0; }
int main( int c, char **v )
{
    int fd = memfd_create( "s", 0 ), r, kept = 1, left; size_t i; pthread_t t;
    refuse = getenv( "REFUSE" ) != 0;
    ftruncate( fd, N ); ios_swap_fd = fd;
    g = mmap( 0, N, 3, MAP_SHARED, fd, 0 ); memset( g, 0x5a, N );
    pthread_create( &t, 0, reader, 0 );
    for (r = 0; r < 20; r++) { ios_swap_ext[0].va = g; ios_swap_ext[0].len = N; ios_swap_n = 1; ios_swap_release_range( g, N, 1 ); }
    stop = 1; pthread_join( t, 0 );
    left = ios_swap_n; for (i = 0; i < N; i++) if (g[i] != 0x5a) kept = 0;
    printf( "kept %d extents %d wrong reads %s (%lu of %lu)\\n", kept, left, bad ? "yes" : "no", bad, reads );
    return 0;
}
'''
out = run('swap', code)
check('kept 1 extents 0 wrong reads no' in out, 'another thread never reads zeros: ' + out.strip()[-200:])
out = run('swap', code, env={'REFUSE': '1'})
check('kept 1 extents 0' in out, 'when the kernel refuses the move the old way still keeps the data: ' + out.strip()[-120:])

print('PASS' if not failures else f'{len(failures)} FAILED')
sys.exit(bool(failures))
