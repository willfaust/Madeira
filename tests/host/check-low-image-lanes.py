#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_LOW_IMAGE_FULL: one-lane vector loads and stores and XCHG / LOCK ADD work on a served low address."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, (head, s.count(head))
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
def run(code, cases, name=None, defs=()):
    """cases: (value of the switch or None, argument, wanted output, what it shows)"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        if subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', *defs, '-o', f'{t}/t', f'{t}/t.c', '-lm']).returncode:
            return ok(False, 'the code cut from the source compiles')
        for value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            try:
                r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
                got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode} {r.stdout.strip()}'
            except subprocess.TimeoutExpired: got = 'no end in 60 s'
            ok(got == want, what if got == want else f'{what} (got {got})')

s = read('build/ntdll-unix/signal_arm64_ios.c')
def opt(head): return func(s, head) if head in s else ''
pre = r"""
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#define WINE_IOS 1
struct ss { uint64_t __x[29], __fp, __lr, __sp, __pc; };
struct ns { __uint128_t __v[32]; };
struct mc { struct ss __ss; struct ns __ns; };
typedef struct { struct mc *uc_mcontext; } ucontext_t;
#define REGn_sig(n, c) (*(&(c)->uc_mcontext->__ss.__x[0] + (n)))
#define ERR(...) do {} while (0)
#define dprintf(...) do {} while (0)
#define PP_FIX_ON(n) 1
static int ios_neon_valid = 1;
"""
code = pre + ''.join(func(s, re.search(r'^static .*' + n + r'\([^;]*?$', s, re.M).group(0)) for n in ('ios_get_reg', 'ios_rcpc2_unscaled', 'ios_ld_setvec')) + opt('static int ios_lowmem_full(void)') + func(s, 'static int ios_emulate_store_rel(') + \
    opt('static int ios_lane_decode(') + (opt('static int ios_emulate_lane(') or 'static int ios_emulate_lane( ucontext_t *c, uint32_t i, uintptr_t r ) { return 0; }\n') + r"""
static int lanes(void)
{
    static const struct { uint32_t insn; unsigned idx, sz; int load, rep; const char *what; } t[] = {
        { 0x4d408460, 1, 8, 1, 0, "movhps xmm0,[m]: ld1 {v0.d}[1],[x3]" }, { 0x4d008460, 1, 8, 0, 0, "movhps [m],xmm0: st1 {v0.d}[1],[x3]" },
        { 0x0d408460, 0, 8, 1, 0, "movlps xmm0,[m]: ld1 {v0.d}[0],[x3]" }, { 0x4d409060, 3, 4, 1, 0, "pinsrd 3: ld1 {v0.s}[3],[x3]" },
        { 0x4d405060, 6, 2, 1, 0, "pinsrw 6: ld1 {v0.h}[6],[x3]" }, { 0x4d401c60, 15, 1, 1, 0, "pinsrb 15: ld1 {v0.b}[15],[x3]" },
        { 0x4d40c860, 0, 4, 1, 16, "vbroadcastss: ld1r {v0.4s},[x3]" }, { 0x0d40cc60, 0, 8, 1, 8, "ld1r {v0.1d},[x3]" } };
    unsigned i, j, n = 0;
    for (i = 0; i < sizeof t / sizeof *t; i++)
    {
        struct mc m; ucontext_t u = { &m }; unsigned char mem[24], want[16], wm[24], *v = (unsigned char *)&m.__ns.__v[0];
        for (j = 0; j < 16; j++) v[j] = 0x40 + j;
        for (j = 0; j < 24; j++) mem[j] = 0xa0 + j;
        memcpy( want, v, 16 ); memcpy( wm, mem, 24 );
        if (t[i].rep) { memset( want, 0, 16 ); for (j = 0; j < t[i].rep; j++) want[j] = 0xa8 + j % t[i].sz; }
        else if (t[i].load) memcpy( want + t[i].idx * t[i].sz, mem + 8, t[i].sz );
        else memcpy( wm + 8, v + t[i].idx * t[i].sz, t[i].sz );
        if (ios_emulate_lane( &u, t[i].insn, (uintptr_t)mem + 8 ) && !memcmp( v, want, 16 ) && !memcmp( mem, wm, 24 )) n++;
    }
    printf( "%u of %u\n", n, i ); return 0;
}
static uint32_t rmw( uint32_t insn, uint32_t *p, uint32_t src )
{
    struct mc m = { 0 }; ucontext_t u = { &m }; m.__ss.__x[1] = src;
    if (!ios_emulate_store_rel( &u, insn, (uintptr_t)p )) abort();
    return m.__ss.__x[2];
}
/* the one exception thread serialises the emulated XCHG; the unlock ("mov [lock],0") is a direct store */
static pthread_mutex_t mach = PTHREAD_MUTEX_INITIALIZER;
static uint32_t lock_; static volatile long done[2]; static volatile int stop;
static void *worker( void *a )
{
    long i = (long)a; uint32_t old;
    for (;;)
    {
        do { if (stop) return 0; pthread_mutex_lock( &mach ); old = rmw( 0xb8e18062, &lock_, 1 ); pthread_mutex_unlock( &mach ); } while (old);
        done[i]++; __atomic_store_n( &lock_, 0, __ATOMIC_RELEASE );
    }
}
static int locks(void)
{
    static const uint32_t op[] = { 0xb8e10062, 0xb8e11062, 0xb8e12062, 0xb8e13062, 0xb8e18062 };  /* ldadd ldclr ldeor ldset swp w1,w2,[x3] */
    static const uint32_t want[] = { 0xf5, 0xf0 & ~5u, 0xf0 ^ 5, 0xf5, 5 };
    pthread_t a, b; long p = -1, n; int i, good = 0;
    for (i = 0; i < 5; i++) { uint32_t w = 0xf0, old = rmw( op[i], &w, 5 ); good += old == 0xf0 && w == want[i]; }
    pthread_create( &a, 0, worker, 0 ); pthread_create( &b, 0, worker, (void *)1 );
    for (i = 0; i < 20; i++) { usleep( 100000 ); n = done[0] + done[1]; if (n == p) break; p = n; }
    stop = 1; pthread_join( a, 0 ); pthread_join( b, 0 );
    printf( "%d %s\n", good, i == 20 ? "goes on" : "stuck" ); return 0;
}
int main( int c, char **v ) { return v[1][0] == 'v' ? lanes() : locks(); }
"""
N = 'MADEIRA_LOW_IMAGE_FULL'
run(code, ((None, 'v', '8 of 8', 'unset: MOVHPS, MOVLPS, PINSR, VBROADCAST on a low address give what the processor gives'),
           ('0', 'v', '0 of 8', '0: none is served, as before'),
           (None, 'l', '5 goes on', 'unset: XCHG and LOCK ADD/AND/XOR/OR are right, and a lock taken with XCHG and freed with MOV never sticks')), N)
c = func(s, 'static int ios_subfloor_classify(')
ok('ios_lane_decode( insn, &esz, &idx, &load, &rep )' in c, 'the size and direction of a one-lane access are known to the range check')
ok(s.count('ok = ios_emulate_lane( ctx, insn, real );') == 1, 'the service path tries it')
sys.exit(bool(bad))
