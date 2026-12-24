#!/usr/bin/env python3
"""env.MADEIRA_SC2_PA32_SECOND (Minecraft Dungeons II): the second 16 GB pool of an older Chromium's 32 GB block gets
the held slot 16 GB above the block, and goes back when the block is released; no Wine runs. Compiles the real layout 2
request, grant, release and commit code over a small address map and replays the 0.2.235 log. Needs python3 and a C
compiler."""
from pathlib import Path
import os
import subprocess
import tempfile

native = (Path(__file__).resolve().parents[2] / 'build/ntdll-unix/virtual_ios.c').read_text()


def function(sig):
    start = native.index(sig)
    return native[start:native.index('\n}\n', start) + 3]


def span(first, last):
    start = native.index(first)
    return native[start:native.index(last, start) + len(last)] + '\n'


defines = ''.join(l + '\n' for l in native.splitlines()
                  if l.startswith('#define IOS_SC2_') and not l.startswith('#define IOS_SC2_RDR2') or
                  l.startswith('#define IOS_SC_GRANT_MAX'))
table = span('static struct { uint64_t view, report, real, asked;', '\n')
harness = r'''
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef size_t SIZE_T; typedef unsigned int ULONG; typedef uintptr_t ULONG_PTR; typedef int NTSTATUS;
#define STATUS_NO_MEMORY ((NTSTATUS)0xc0000017)
#define STATUS_CONFLICTING_ADDRESSES ((NTSTATUS)0xc0000018)
#define MEM_RELEASE 0x8000
#define NtCurrentProcess() ((void *)-1)
''' + defines + span('enum { IOS_SC2_NONE,', ';') + span('enum { IOS_SC_K_V1', ';') \
    + span('static struct { uint64_t base, size; const char *what; } ios_sc2_slots[] =', '\n};') + r'''
static unsigned ios_sc2_held;
static uint64_t ios_sc2_floor = 0x7100000000ull, ios_sc2_arena_lo = 0x7d00000000ull;
static int ios_sc_layout_mode = 2;
static void *cur_peb = (void *)0x1000;
static void *ios_jit_current_peb(void) { return cur_peb; }
static int ios_sc2_trusted_ask( uint64_t s, uint64_t h, unsigned held ) { (void)s; (void)h; (void)held; return 0; }
static const char *ios_sc_host_name( char *b, size_t n ) { snprintf( b, n, "game" ); return b; }
/* the address map: Wine views; a held slot refuses a view until it is let go */
static struct { uint64_t base, size; } views[64];
static int nviews, refuse_at_second;
static int ios_sc2_hold( int k )
{
    int i;
    for (i = 0; i < nviews; i++) if (views[i].base == ios_sc2_slots[k].base) return 0;
    ios_sc2_held |= 1u << k;
    return 1;
}
static void ios_sc2_unhold( int k ) { ios_sc2_held &= ~(1u << k); }
static NTSTATUS allocate_virtual_memory( void **p, SIZE_T *s, ULONG t, ULONG pr, int a, int b, int c, int d )
{
    uint64_t base = (uint64_t)(ULONG_PTR)*p;
    int i;
    (void)t; (void)pr; (void)a; (void)b; (void)c; (void)d;
    if (refuse_at_second && base == 0x7c00000000ull) return STATUS_CONFLICTING_ADDRESSES;
    for (i = IOS_SC2_E; i <= IOS_SC2_OILPAN; i++)
        if ((ios_sc2_held & (1u << i)) && base < ios_sc2_slots[i].base + ios_sc2_slots[i].size && base + *s > ios_sc2_slots[i].base)
            return STATUS_CONFLICTING_ADDRESSES;
    for (i = 0; i < nviews; i++)
        if (base < views[i].base + views[i].size && base + *s > views[i].base) return STATUS_CONFLICTING_ADDRESSES;
    views[nviews].base = base; views[nviews++].size = *s;
    return 0;
}
static NTSTATUS NtFreeVirtualMemory( void *proc, void **p, SIZE_T *s, ULONG t )
{
    int i;
    (void)proc; (void)s; (void)t;
    for (i = 0; i < nviews; i++) if (views[i].base == (uint64_t)(ULONG_PTR)*p) { views[i] = views[--nviews]; return 0; }
    return STATUS_CONFLICTING_ADDRESSES;
}
static int mapped( uint64_t a, uint64_t s )
{
    int i;
    for (i = 0; i < nviews; i++) if (a >= views[i].base && a + s <= views[i].base + views[i].size) return 1;
    return 0;
}
static void ios_sc_rehold( int kind ) { if (kind >= IOS_SC2_E && kind <= IOS_SC2_OILPAN) ios_sc2_hold( kind ); }
''' + table + r'''
static unsigned ios_sc_grant_full;
static int ios_sc_grant_n, ios_sc_grant_dead_n;
static pthread_mutex_t ios_sc_grant_lock = PTHREAD_MUTEX_INITIALIZER;
#define dprintf(fd, ...) ((void)snprintf( last_line, sizeof(last_line), __VA_ARGS__ ))
static char last_line[512];
''' + function('static void ios_sc_grant_add_ex(') + function('static void ios_sc_grant_add( uint64_t view') \
    + function('static int ios_sc_grant_has(') + function('static int ios_sc2_classify(') \
    + function('static int ios_sc_grant_release(') + function('static int ios_sc2_pa16_on(void)') \
    + function('static int ios_sc2_pa16_is_guard(') + function('static int ios_sc2_classify16(') \
    + function('static int ios_sc2_pa32_align16_on(void)') + function('static uint64_t ios_sc2_pa32_hint(') \
    + function('static int ios_sc2_pa32_second_on(void)') + function('static int ios_sc2_pa32_second_slot(') \
    + function('static void ios_sc2_pa32_second_pool(') + function('static int ios_sc2_route(') \
    + span('enum { IOS_SC2_C_OK,', ';') + span('struct ios_sc2_gv {', ';\n') + function('static int ios_sc2_commit_class(') + r'''
#define CHECK(x) do { if (!(x)) { printf( "FAIL line %d: %s\n", __LINE__, #x ); return 1; } } while (0)
#define ALL (1u << IOS_SC2_E | 1u << IOS_SC2_L | 1u << IOS_SC2_J2 | 1u << IOS_SC2_J2L | 1u << IOS_SC2_OILPAN)
static uint64_t ask( uint64_t size, uint64_t hint )
{
    void *pick = NULL; SIZE_T sz = 0; NTSTATUS st = 0;
    if (!ios_sc2_route( (void *)(ULONG_PTR)hint, size, 0x2000, 1, &pick, &sz, &st )) return 1;
    return st ? 0 : (uint64_t)(ULONG_PTR)pick;
}
/* what NtFreeVirtualMemory( base, 0, MEM_RELEASE ) does around ios_sc_grant_release */
static int release( uint64_t base )
{
    SIZE_T served = 0; int again = 0; void *real = NULL, *p = (void *)(ULONG_PTR)base;
    if (ios_sc_grant_release( p, &served, &again, &real )) return 1;
    if (real) p = real;
    if (NtFreeVirtualMemory( NtCurrentProcess(), &p, &served, MEM_RELEASE )) return 0;
    if (again) ios_sc_rehold( again );
    return 1;
}
static int classify( uint64_t a, uint64_t size )
{
    struct ios_sc2_gv g[IOS_SC_GRANT_MAX]; int i, gi = -1; uint64_t off;
    for (i = 0; i < ios_sc_grant_n; i++)
    {
        g[i].view = ios_sc_grants[i].view; g[i].real = ios_sc_grants[i].real; g[i].report = ios_sc_grants[i].report;
        g[i].asked = ios_sc_grants[i].asked; g[i].kind = ios_sc_grants[i].kind;
    }
    return ios_sc2_commit_class( a, size, g, ios_sc_grant_n, &gi, &off );
}
int main( int argc, char **argv )
{
    const char *mode = argc > 1 ? argv[1] : "";
    const uint64_t G32 = 0x800000000ull;
    ios_sc2_held = ALL;
    /* the log: size=0x800000000 hint=0x6bf400000000 -> 0x7800000000, then commit 0x7c00000000+0x200000 */
    if (!strcmp( mode, "off" ))      /* neither the block nor its second pool changes without the switches */
    {
        CHECK( ask( G32, 0x6bf000000000ull ) == 0x7800000000ull );
        CHECK( !mapped( 0x7c00000000ull, 0x200000 ) && classify( 0x7c00000000ull, 0x200000 ) == IOS_SC2_C_BEYOND );
        CHECK( ios_sc2_held == (ALL & ~(1u << IOS_SC2_E)) && nviews == 1 );
        /* Chromium 128+: libcef's release must not take chrome_elf.dll's metadata, 16 GB above it */
        CHECK( ask( IOS_SC2_MD_ASK, 0x123450000ull ) == 0x7400000000ull );
        CHECK( ask( G32, 0x6bf000000000ull ) == 0x7000000000ull && release( 0x7000000000ull ) );
        CHECK( mapped( 0x7400000000ull, 0x1000 ) && classify( 0x7400003000ull, 0x1000 ) == IOS_SC2_C_BRP );
        return 0;
    }
    if (!strcmp( mode, "refused" ))  /* the slot can't be reserved: exactly as before, and held again */
    {
        refuse_at_second = 1;
        CHECK( ask( G32, 0x6bf400000000ull ) == 0x7800000000ull && nviews == 1 && ios_sc_grant_n == 1 );
        CHECK( ios_sc2_held == (ALL & ~(1u << IOS_SC2_E)) && strstr( last_line, "could not be reserved" ) );
        return 0;
    }
    CHECK( ask( G32, 0x6bf400000000ull ) == 0x7800000000ull );
    CHECK( mapped( 0x7800000000ull, 0x200000 ) && mapped( 0x7c00000000ull, 0x200000 ) );
    CHECK( classify( 0x7c00000000ull, 0x200000 ) == IOS_SC2_C_OK );
    CHECK( ask( G32, 0x27a800000000ull ) == 0x7000000000ull );          /* libcef.dll's */
    CHECK( mapped( 0x7000000000ull, 0x200000 ) && mapped( 0x7400000000ull, 0x200000 ) );
    CHECK( classify( 0x7400003000ull, 0x1000 ) == IOS_SC2_C_OK );
    CHECK( ios_sc2_held == 1u << IOS_SC2_J2L && ios_sc_grant_n == 4 );
    CHECK( ask( G32, 0x647c00000000ull ) == 1 );                         /* a third block: the generic path */
    cur_peb = (void *)0x2000;                                            /* another process's pool is never touched */
    CHECK( !release( 0x7c00000001ull ) && ios_sc_grant_n == 4 );
    cur_peb = (void *)0x1000;
    CHECK( release( 0x7800000000ull ) && nviews == 2 && ios_sc_grant_n == 2 );
    CHECK( ios_sc2_held == (1u << IOS_SC2_J2L | 1u << IOS_SC2_E | 1u << IOS_SC2_OILPAN) );
    CHECK( release( 0x7000000000ull ) && nviews == 0 && ios_sc_grant_n == 0 && ios_sc2_held == ALL );
    CHECK( ask( G32, 0x1cc800000000ull ) == 0x7800000000ull && nviews == 2 );   /* and again */
    return 0;
}
'''
with tempfile.TemporaryDirectory() as tmp:
    c, exe = os.path.join(tmp, 't.c'), os.path.join(tmp, 't')
    Path(c).write_text(harness)
    subprocess.run([os.environ.get('CC', 'cc'), '-Wall', '-Wextra', '-Wno-unused', '-Werror', '-fsanitize=address,undefined',
                    '-o', exe, c], check=True)
    on = {'MADEIRA_SC2_PA32_ALIGN16': '1'}
    for mode, env in (('on', on), ('refused', on), ('off', {}), ('off', {**on, 'MADEIRA_SC2_PA32_SECOND': '0'}),
                      ('off', {'MADEIRA_SC2_PA32_SECOND': '1'})):
        r = subprocess.run([exe, mode], env={**os.environ, **env}, capture_output=True, text=True)
        assert r.returncode == 0, (mode, env, r.stdout, r.stderr)
print("PASS: both 16 GB pools of an older Chromium's 32 GB blocks start on real address space, and are held again after "
      'a release; off, or a refused slot = as before')
