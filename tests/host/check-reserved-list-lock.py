#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""reserved-list-lock (virtual_ios.c): the list of reserved memory is only changed under its lock, and stays in order.

A new 4 GB window of a 32-bit program was added to reserved_areas without virtual_mutex. When it touches two areas the
addition frees one of them, while another thread may be walking the list for an allocation. Runs the production list
functions in two threads under ThreadSanitizer.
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


src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
owner, bare = None, []
for line in src.split('\n'):
    m = re.match(r'^[a-z][^=;"]*?(\w+)\s*\(', line)
    if m and not line.rstrip().endswith(';'):
        owner = m.group(1)
    if owner and owner.startswith('ios_wow_') and owner != 'ios_wow_add_reserved' and re.match(r'\s+mmap_add_reserved_area\(', line):
        bare.append(owner)
check(not bare, 'the windows of 32-bit programs are added under the lock: ' + (', '.join(sorted(set(bare))) or 'all'))

lock = fn(src, 'ios_wow_add_reserved') if 'static void ios_wow_add_reserved(' in src else \
    'static void ios_wow_add_reserved( void *addr, SIZE_T size ) { mmap_add_reserved_area( addr, size ); }\n'
struct = src[src.index('struct reserved_area\n{'):]
code = r'''
#include <assert.h>
#include <pthread.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "wine/list.h"
typedef size_t SIZE_T; typedef uintptr_t UINT_PTR;
static const UINT_PTR host_page_mask = 0x3fff;
static int ios_mem_small_repairs(void) { return !getenv( "OFF" ); }
static struct list reserved_areas = LIST_INIT( reserved_areas );
static pthread_mutex_t virtual_mutex = PTHREAD_RECURSIVE_MUTEX_INITIALIZER_NP;
static void server_enter_uninterrupted_section( pthread_mutex_t *m, sigset_t *s ) { (void)s; pthread_mutex_lock( m ); }
static void server_leave_uninterrupted_section( pthread_mutex_t *m, sigset_t *s ) { (void)s; pthread_mutex_unlock( m ); }
''' + struct[:struct.index('\n};') + 4] + fn(src, 'mmap_add_reserved_area') + fn(src, 'mmap_is_in_reserved_area') + lock + r'''
#define GB(n) ((void *)((uintptr_t)(n) << 30))
static void *walk( void *arg )
{
    int i, hits = 0;
    for (i = 0; i < 20000; i++)
    {
        pthread_mutex_lock( &virtual_mutex );
        hits += mmap_is_in_reserved_area( GB(400), 0x10000 );
        pthread_mutex_unlock( &virtual_mutex );
    }
    return (void *)(intptr_t)hits;
}
int main( int argc, char **argv )
{
    pthread_t t; int i;
    if (argc > 1)   /* a window that ends where the translator's own area begins */
    {
        struct reserved_area *fex = calloc( 1, sizeof(*fex) );
        fex->base = GB(456); fex->size = (size_t)GB(1); fex->fex_only = 1;
        list_add_tail( &reserved_areas, &fex->entry );
        mmap_add_reserved_area( GB(452), (size_t)GB(4) );
        printf( "seen %d\n", mmap_is_in_reserved_area( GB(453), 0x10000 ) );
        return 0;
    }
    for (i = 0; i < 40; i++) mmap_add_reserved_area( GB(8 + i * 8), (size_t)GB(4) );   /* gaps of 4 GB */
    pthread_create( &t, 0, walk, 0 );
    for (i = 0; i < 39; i++) ios_wow_add_reserved( GB(12 + i * 8), (size_t)GB(4) );     /* each fills one: a merge */
    pthread_join( t, 0 );
    printf( "areas %d\n", list_count( &reserved_areas ) );
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    c, exe = Path(d, 't.c'), str(Path(d, 't'))
    c.write_text('#define _GNU_SOURCE\n' + code)
    r = subprocess.run(['cc', '-O1', '-g', '-fsanitize=thread', '-I', str(root / 'wine/include'), '-o', exe, str(c), '-lpthread'],
                       capture_output=True, text=True)
    if r.returncode:
        check(False, 'builds: ' + r.stderr[-1500:])
    else:
        r = subprocess.run([exe], capture_output=True, text=True, timeout=60)
        races = r.stderr.count('WARNING: ThreadSanitizer')
        check(not races and 'areas 1' in r.stdout, f'a window added while another thread walks the list: {races} races, {r.stdout.strip()}')
        r = subprocess.run([exe], capture_output=True, text=True, timeout=60, env={**os.environ, 'OFF': '1'})
        check('WARNING: ThreadSanitizer' in r.stderr, 'env.MADEIRA_MEM_SMALL_REPAIRS = 0: without the lock, as before')
        r = subprocess.run([exe, 'order'], capture_output=True, text=True, timeout=60)
        check('seen 1' in r.stdout, 'a window that ends where a special area begins is found: ' + r.stdout.strip())

sys.exit(bool(failures))
