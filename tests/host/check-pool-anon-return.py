#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_POOL_ANON_RETURN: freed executable memory gives its JIT pool range back.

Runs ios_jit_anon_alias_release and ios_pool_put_anon_locked, cut out of
build/ntdll-unix/virtual_ios.c, over stand-in ledger, freelist and alias tables:
  * off (default): the ledger keeps every range, as before;
  * on: one released block's whole range moves from the ledger to the freelist, its EC bits cleared;
  * a block released in part keeps its range until the last part goes;
  * image copies (tagged ranges) and the big-image slot are left alone.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text().replace('\r\n', '\n')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
prog = r'''
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define PP_FIX_ON(n) 1
#define dprintf(...) 0
#define IOS_JIT_MAX_ANON_ALIASES 64
#define IOS_POOL_FREE_MAX 64
struct ios_jit_anon_alias { uintptr_t user_va, user_va_end, jit_rw_alias, jit_rx_alias; };
static struct ios_jit_anon_alias ios_jit_anon_aliases[64]; static int ios_jit_anon_alias_count;
struct ios_pool_alloc { size_t off, size; void *peb; uint64_t tag; };
static struct ios_pool_alloc ios_pool_ledger[64]; static int ios_pool_ledger_count;
struct ios_pool_free { size_t off, size; time_t freed_at; int advised; uint64_t tag; };
static struct ios_pool_free ios_pool_freelist[64]; static int ios_pool_free_count;
static size_t ios_pool_big_off = 0x800000, ios_pool_big_size = 0x100000, ios_jit_pool_size_global = 0x1000000;
static void *ios_jit_rw_base_global = (void *)0x200000000, *ios_jit_rx_base_global = (void *)0x100000000, *arm64ec_view = (void *)1;
static pthread_mutex_t ios_pool_lock = PTHREAD_MUTEX_INITIALIZER;
static uintptr_t ec_at; static size_t ec_size;
static void clear_arm64ec_range( const void *a, size_t s ) { ec_at = (uintptr_t)a; ec_size = s; }
static void ios_mono_alias_publish( uint64_t a, uint64_t b, uint64_t c ) {}
static void ios_mono_alias_retire( uint64_t a ) {}
''' + ''.join(function(h) for h in ('static int ios_pool_anon_return_on(void)',
                                    'static int ios_jit_anon_alias_free_slot_locked(',
                                    'static void ios_pool_put_anon_locked( uintptr_t rw )\n{',
                                    'static void ios_jit_anon_alias_release( const void *base, size_t size )\n{')) + r'''
static void block( size_t off, size_t size, uint64_t tag )
{
    struct ios_jit_anon_alias *a = &ios_jit_anon_aliases[ios_jit_anon_alias_count++];
    a->user_va = 0x7000000000 + off; a->user_va_end = a->user_va + size;
    a->jit_rw_alias = 0x200000000 + off; a->jit_rx_alias = 0x100000000 + off;
    ios_pool_ledger[ios_pool_ledger_count].off = off; ios_pool_ledger[ios_pool_ledger_count].tag = tag;
    ios_pool_ledger[ios_pool_ledger_count++].size = size;
}
#define FREE(o,s) ios_jit_anon_alias_release( (void *)(0x7000000000 + (o)), s )
#define IS(l,f) (ios_pool_ledger_count == (l) && ios_pool_free_count == (f))
int main( int argc, char **argv )
{
    int on = !!atoi( argv[1] );
    block( 0x10000, 0x10000, 0 ); block( 0x40000, 0x20000, 0 ); block( 0x100000, 0x10000, 7 ); block( 0x800000, 0x10000, 0 );
    FREE( 0x10000, 0x10000 );
    if (!on) { FREE( 0x40000, 0x20000 ); return IS( 4, 0 ) ? 0 : 1; }
    if (!IS( 3, 1 ) || ios_pool_freelist[0].off != 0x10000 || ios_pool_freelist[0].size != 0x10000) return 2;
    if (ec_at != 0x100010000 || ec_size != 0x10000) return 3;
    FREE( 0x40000, 0x8000 ); if (!IS( 3, 1 )) return 4;     /* 0x48000.. still in use */
    FREE( 0x50000, 0x4000 ); if (!IS( 3, 1 )) return 5;     /* a hole in the middle: two remainders */
    FREE( 0x40000, 0x20000 ); if (!IS( 2, 2 )) return 6;
    if (ios_pool_freelist[1].off != 0x40000 || ios_pool_freelist[1].size != 0x20000) return 7;
    FREE( 0x100000, 0x10000 ); FREE( 0x800000, 0x10000 );
    return IS( 2, 2 ) ? 0 : 8;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-fsanitize=undefined', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for v, what in (('0', 'off: every range stays in the ledger, as before'),
                    ('1', 'on: whole, part by part, EC bits, image copy and big slot')):
        got = subprocess.run([f'{t}/t', v], env={**os.environ, 'MADEIRA_POOL_ANON_RETURN': v}).returncode
        bad += got != 0
        print(('PASS: ' if not got else f'FAIL ({got}): ') + what)
sys.exit(bool(bad))
