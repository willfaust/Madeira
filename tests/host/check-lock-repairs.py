#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""lock-repairs (signal_arm64_ios.c): locked and unaligned accesses the exception thread carries out for a game.

Compiles the production functions against small stand-ins and runs them:
1. RtlEnterCriticalSection's loop on a misaligned lock in memory that has to be written through its alias:
   the store-exclusive must succeed (it failed for ever, so the loop never ended).
2. STUR/LDUR Q at an odd address: carried out (refused by the first line of the function that has the code for it).
3. ST1 of three or four vector registers into aliased memory: 48 and 64 bytes land.
4. With an aarch64 compiler and qemu: a misaligned LDADD/CAS/... that stays inside 16 bytes.
The Mach calls themselves need a device.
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


import shutil

sig = (root / 'build/ntdll-unix/signal_arm64_ios.c').read_text()
base = '''#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <unistd.h>
#define WINE_IOS
typedef uint64_t mach_vm_size_t, mach_vm_address_t, vm_offset_t; typedef unsigned mach_port_t;
#define KERN_SUCCESS 0
#define mach_task_self() 0
static int ios_host_has_lse2(void) { return 1; }
#define G 0x7000000000ull
static unsigned char back[0x8000] __attribute__((aligned(0x4000)));
static int trapped;
static uintptr_t ios_write_alias( uintptr_t a ) { return a - G < sizeof back ? (uintptr_t)back + (a - G) : 0; }
static int ios_alias_write_is_trapped( uintptr_t a ) { return trapped; }
'''
switch = fn(sig, 'ios_lock_repairs') if 'static int ios_lock_repairs(void)' in sig else 'static int ios_lock_repairs(void) { return 1; }\n'
alias = fn(sig, 'ios_alias_write')

# 1: the STLXR branch of the Mach handler, cut whole
at = sig.index('else if ((insn & 0x3FE0FC00u) == 0x0800FC00u ||  /* STLXR* */')
branch = block(sig, 'else if ((insn & 0x3FE0FC00u) == 0x0800FC00u ||  /* STLXR* */').strip()[len('else '):]
excl = base + switch + alias + '''
static struct { uint64_t __x[29], __sp, pc; } state;
#define __darwin_arm_thread_state64_get_sp(s) (s).__sp
#define __darwin_arm_thread_state64_set_pc_fptr(s,p) ((s).pc = (uint64_t)(p))
static int host_w;
static int mach_vm_read_overwrite( int t, uint64_t a, uint64_t n, uint64_t d, mach_vm_size_t *g )
{ if (a - G >= sizeof back) return 1; memcpy( (void *)d, back + (a - G), n ); *g = n; return 0; }
static int mach_vm_write( int t, uint64_t a, vm_offset_t s, unsigned n )
{ if (!host_w) return 2; memcpy( back + (a - G), (void *)s, n ); return 0; }
static int ios_jit_pool_pc_is_fex( uintptr_t p ) { return 0; }
enum { IOS_EXCL_MON_SLOTS = 64 };
static struct { mach_port_t thr; uint64_t addr, val; uint8_t size, valid; } ios_excl_mon[IOS_EXCL_MON_SLOTS];
static int ios_force_write_av;
/* 1 handled, 2 left to the later handlers, 3 sent to the guest as a write fault */
static int stlxr( uint32_t insn, int fault_kr )
{
    uint64_t fault_pc = state.pc, fault_addr = 0; mach_port_t thread = 7; int handled = 0;
    ''' + branch + '''
    return handled ? 1 : 0;
skip_unaligned_backpatch: return 2;
dispatch_guest_fault: return 3;
}
/* ldaxr w9,[x8]; add w10,w9,#1; stlxr w11,w10,[x8]; cbnz w11 */
static void loop( const char *what, unsigned off, int writable, int trap )
{
    int32_t m = -1; int crosses = (off & 15) + 4 > 16, r; long n = 0; const char *end = "never ended";
    memcpy( back + off, &m, 4 ); host_w = writable; trapped = trap;
    memset( ios_excl_mon, 0, sizeof ios_excl_mon ); memset( &state, 0, sizeof state );
    state.__x[8] = G + off;
    while (n++ < 10000)
    {
        memcpy( &m, back + off, 4 ); state.__x[9] = (uint32_t)m;
        if (crosses) { ios_excl_mon[0].thr = 7; ios_excl_mon[0].addr = G + off; ios_excl_mon[0].val = (uint32_t)m; ios_excl_mon[0].size = 2; ios_excl_mon[0].valid = 1; }
        state.__x[10] = (uint32_t)(state.__x[9] + 1);
        while ((r = stlxr( 0x880bfd0a, crosses ? 0x101 : 2 )) == 3) trapped = 0;
        if (r == 2) { end = "left to the alias store"; break; }
        if (!state.__x[11]) { end = "taken"; break; }
    }
    memcpy( &m, back + off, 4 ); printf( "%s: %s %d\\n", what, end, m );
}
int main(void)
{
    loop( "plain", 0x1e, 1, 0 ); loop( "alias", 0x1e, 0, 0 ); loop( "alias-trapped", 0x1e, 0, 1 ); loop( "inside16", 0x12, 0, 0 );
    return 0;
}
'''
out = run('excl', excl)
check('plain: taken 0' in out, '[1] a lock across 16 bytes in ordinary memory is taken')
check('alias: taken 0' in out, '[1] the same lock in executable (aliased) memory is taken')
check('alias-trapped: taken 0' in out, '[1] the same with the page write-protected by the translator')
check('inside16: left to the alias store' in out, '[1] a misaligned lock inside 16 bytes goes on to the alias store')
if switch.startswith('static int ios_lock_repairs(void)\n'):
    check('alias: never ended' in run('excl', excl, env={'MADEIRA_LOCK_REPAIRS': '0'}), '[1] env.MADEIRA_LOCK_REPAIRS = 0 brings the old way back')

# 2
ctx = base + '''
typedef struct { uint64_t __x[29], __fp, __lr, __sp, __pc; uint32_t __cpsr, pad; } SS;
typedef struct { __uint128_t __v[32]; uint32_t fpsr, fpcr; } NS;
typedef struct { SS __ss; NS __ns; } MC;
typedef struct { MC *uc_mcontext; } ucontext_t;
#define REGn_sig(n,c) (((uint64_t *)&(c)->uc_mcontext->__ss)[n])
#define SP_sig(c) ((c)->uc_mcontext->__ss.__sp)
#define PP_FIX_ON(x) 1
static __thread int ios_neon_valid = 1;
''' + switch + ''.join(fn(sig, n) for n in ('ios_get_reg', 'ios_ld_setvec', 'ios_emulate_unaligned_guest_access'))
out = run('simd', ctx + '''
int main(void)
{
    static uint8_t m[64] __attribute__((aligned(16))); static MC mc; ucontext_t uc = { &mc }; int a, b, i, ok = 1;
    memset( &mc, 0x5a, sizeof mc );
    a = ios_emulate_unaligned_guest_access( &uc, 0x3c9f00c0, (uintptr_t)m + 6 );   /* stur q0,[x6,#-16] */
    for (i = 0; i < 64; i++) if (m[i] != (i >= 6 && i < 22 ? 0x5a : 0)) ok = 0;
    memset( m, 7, sizeof m );
    b = ios_emulate_unaligned_guest_access( &uc, 0x3cdf00c0, (uintptr_t)m + 6 );   /* ldur q0,[x6,#-16] */
    for (i = 0; i < 16; i++) if (((uint8_t *)&mc.__ns.__v[0])[i] != 7) ok = 0;
    printf( "stur %d ldur %d right %d other-simd %d\\n", a, b, ok, ios_emulate_unaligned_guest_access( &uc, 0x3d800000, (uintptr_t)m + 6 ) );
    return 0;
}
''')
check('stur 1 ldur 1 right 1 other-simd 0' in out, '[2] an unaligned 16-byte vector store and load are carried out: ' + out.strip()[:200])

# 3
out = run('st1', base + switch + '#include "' + str(root / 'build/ntdll-unix/ios_store_decode.h') + '"\n' + alias + '''
int main(void)
{
    static const uint32_t op[] = { 0x4c00a020, 0x4c006020, 0x4c002020 };   /* st1 of 2, 3, 4 registers */
    uint64_t x[32] = { 0 }; unsigned char v[32][16], s[64]; int i, n = 0; uintptr_t b;
    for (i = 0; i < 512; i++) ((unsigned char *)v)[i] = i * 7 + 1;
    x[1] = G + 0x100;
    for (i = 0; i < 3; i++)
    {
        struct ios_gen_store g;
        memset( back, 0, sizeof back );
        if (ios_gen_store_decode( op[i], x, (const unsigned char (*)[16])v, &g ) && ios_alias_write( g.ea, g.data, g.size, &b, 1 ) &&
            !memcmp( back + 0x100, v, g.size )) n++;
    }
    memset( s, 9, 64 );
    printf( "st1 %d of 3, over a page edge %d\\n", n, ios_alias_write( G + 0x3fe0, s, 64, &b, 1 ) && !memcmp( back + 0x3fe0, s, 64 ) );
    return 0;
}
''')
check('st1 3 of 3, over a page edge 1' in out, '[3] ST1 of 2, 3 and 4 registers lands in aliased memory: ' + out.strip()[:200])

# 4
gcc, qemu = shutil.which('aarch64-linux-gnu-gcc'), shutil.which('qemu-aarch64') or shutil.which('qemu-aarch64-static')
if not (gcc and qemu):
    print('skip [4] needs aarch64-linux-gnu-gcc and qemu-aarch64')
    check('return ios_mach_rmw_lse2( insn, rw_addr, gpr );' in sig, '[4] a misaligned LD<OP>/CAS goes to ios_mach_rmw_lse2 (source only)')
else:
    lse2 = fn(sig, 'ios_mach_casal_lse2') + fn(sig, 'ios_mach_rmw_lse2') if 'ios_mach_rmw_lse2(' in sig else ''
    a = sig.index('#define IOS_MACH_RMW(type)')
    out = run('mach', base + switch + lse2 + sig[a:sig.index('static int ios_mach_emulate_rmw(')] + fn(sig, 'ios_mach_emulate_rmw') + '''
static unsigned char m[64] __attribute__((aligned(64)));
static void *add( void *a ) { uint64_t g[32] = { 0 }; int i; g[1] = 1; for (i = 0; i < 5000; i++) ios_mach_emulate_rmw( 0xb8e10002, (uintptr_t)m + 2, g ); return 0; }
int main(void)
{
    static const uint32_t op[5] = { 0x38e10002, 0x38e11002, 0x38e12002, 0x38e13002, 0x08e1fc02 };   /* ldadd ldclr ldeor ldset cas */
    int o, off, hit, i, done = 0, refused = 0, bad = 0; unsigned sz; pthread_t t[3]; uint32_t v;
    for (o = 0; o < 5; o++) for (sz = 1; sz < 4; sz++) for (off = 1; off < 16; off++) for (hit = 0; hit < 2; hit++)
    {
        unsigned n = 1u << sz; unsigned char e[64];
        uint64_t g[32] = { 0 }, old = 0, k = sz == 3 ? ~0ull : (1ull << (8 * n)) - 1, want, s, x;
        if (!(off % n)) continue;
        for (i = 0; i < 64; i++) m[i] = i * 37 + 11;
        memcpy( e, m, 64 ); memcpy( &old, m + off, n );
        g[1] = o == 4 && hit ? old : 0x8123456789abcdefull; g[2] = 0xfedcba9876543210ull; s = g[1] & k; x = g[2] & k;
        want = (o == 0 ? old + s : o == 1 ? old & ~s : o == 2 ? old ^ s : o == 3 ? old | s : old == s ? x : old) & k;
        i = ios_mach_emulate_rmw( op[o] | sz << 30, (uintptr_t)m + off, g );
        if (off + n > 16) { bad += i; continue; }          /* across 16 bytes: must stay refused */
        if (!i) { refused++; continue; }
        memcpy( e + off, &want, n );
        if (memcmp( e, m, 64 ) || g[o == 4 ? 1 : 2] != old) bad++; else done++;
    }
    memset( m, 0, 64 );
    for (i = 0; i < 4; i++) pthread_create( t + i, 0, add, 0 );
    for (i = 0; i < 4; i++) pthread_join( t[i], 0 );
    memcpy( &v, m + 2, 4 );
    printf( "refused %d wrong %d sum %u done %d\\n", refused, bad, v, done );
    return 0;
}
''', cc=(gcc, '-static', '-march=armv8.4-a'), under=(qemu, '-cpu', 'max'))
    check('refused 0 wrong 0 sum 20000' in out, '[4] misaligned locked operations inside 16 bytes are done: ' + out.strip()[:200])
check('ios_neon_valid = have_neon, ios_emulate_unaligned_guest_access' in sig and '*neon = mc.__ns;' in sig, '[2] the Mach path hands a loaded vector register back')

print('PASS' if not failures else f'{len(failures)} FAILED')
sys.exit(bool(failures))
