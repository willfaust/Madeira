#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_UNITY_REGION_FIT: a Unity heap region takes 256 MB of addresses instead of 511 MB on a short address map.

Compiles the shipped block of virtual_ios.c against a small model of the address space (first fit at an alignment, as
map_view places a request without an address) and lets a model of Unity's region code reserve regions until one is refused.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
fails = 0


def check(name, ok):
    global fails
    print(('ok   ' if ok else 'FAIL ') + name)
    fails += not ok


marks = ('/* ---- unity-region-fit (', '/* ---- end unity-region-fit ---- */')
if any(m not in src for m in marks):
    print('FAIL virtual_ios.c has no unity-region-fit block')
    sys.exit(1)
block = src[src.index(marks[0]):src.index(marks[1])]
inner = src[src.index('static NTSTATUS ios_allocate_vm( HANDLE process'):]
inner = inner[:inner.index('\n}\n')]
call = inner.find('if (ios_unity_region_fit( ret, size_ptr, type, protect, zero_bits )) return STATUS_SUCCESS;')
check('NtAllocateVirtualMemory tries it before the normal way, for its own process only',
      0 < inner.find('if (process != NtCurrentProcess())') < call < inner.find('ios_jumbo_fit( size_ptr'))
check('called once', src.count('ios_unity_region_fit( ret,') == 1)

harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
typedef unsigned long ULONG_PTR, SIZE_T; typedef unsigned int ULONG, NTSTATUS;
#define MEM_COMMIT 0x1000
#define MEM_RESERVE 0x2000
#define PAGE_NOACCESS 1
#define PAGE_READWRITE 4
static void *user_space_limit;
static struct { ULONG_PTR a, b; } used[256]; static int nused;
static ULONG_PTR lo, hi;
static NTSTATUS allocate_virtual_memory( void **ret, SIZE_T *size, ULONG type, ULONG prot, ULONG_PTR l, ULONG_PTR h, ULONG_PTR align, ULONG attr )
{
    ULONG_PTR m = (align ? align : 0x10000) - 1, at = (lo + m) & ~m, sz = (*size + 0xffff) & ~0xfffful;
    int i, again = 1;
    while (again)
    {
        again = 0;
        for (i = 0; i < nused; i++) if (at < used[i].b && used[i].a < at + sz) { at = (used[i].b + m) & ~m; again = 1; }
    }
    if (at + sz > hi) return 0xc0000017;
    used[nused].a = at; used[nused++].b = at + sz;
    *ret = (void *)at; return 0;
}
''' + block + r'''
static ULONG_PTR guest_alloc( SIZE_T size, ULONG type, ULONG prot, ULONG_PTR zb )
{
    void *p = NULL;
    if (ios_unity_region_fit( &p, &size, type, prot, zb )) return (ULONG_PTR)p;
    return allocate_virtual_memory( &p, &size, type, prot, 0, 0, 0, 0 ) ? 0 : (ULONG_PTR)p;
}
int main( int c, char **v )
{
    int n = 0, i, bad = 0, inside = 1, want = atoi( v[4] );
    ULONG_PTR reg[128];
    user_space_limit = (void *)strtoul( v[1], 0, 0 ); lo = strtoul( v[2], 0, 0 ); hi = strtoul( v[3], 0, 0 );
    while (n < want)
    {
        ULONG_PTR p = guest_alloc( 0x1ffff000, MEM_RESERVE, PAGE_NOACCESS, 0 ), al;
        if (!p) break;
        al = (p + 0xfffffff) & ~0xffffffful;          /* what Unity does with it */
        for (i = 0; i < n; i++) if (al < reg[i] + 0x10000000 && reg[i] < al + 0x10000000) bad = 1;
        for (i = 0; i < nused; i++) if (al >= used[i].a && al + 0x10000000 <= used[i].b) break;
        if (i == nused) inside = 0;
        reg[n++] = al;
    }
    {   /* requests of any other kind keep their size */
        int before = nused; SIZE_T s = 0; int same = 1;
        struct { SIZE_T size; ULONG type, prot; ULONG_PTR zb; } o[] = {
            { 0x20000000, MEM_RESERVE, PAGE_NOACCESS, 0 }, { 0x1ffff000, MEM_RESERVE | MEM_COMMIT, PAGE_NOACCESS, 0 },
            { 0x1ffff000, MEM_RESERVE, PAGE_READWRITE, 0 }, { 0x1ffff000, MEM_RESERVE, PAGE_NOACCESS, 0x7fffffff } };
        for (i = 0; i < 4; i++) { void *p = NULL; s = o[i].size; if (ios_unity_region_fit( &p, &s, o[i].type, o[i].prot, o[i].zb ) || p || s != o[i].size) same = 0; }
        { void *p = (void *)0x7100000000; s = 0x1ffff000; if (ios_unity_region_fit( &p, &s, MEM_RESERVE, PAGE_NOACCESS, 0 )) same = 0; }
        if (nused != before) same = 0;
        printf( "%d %d %d %d\n", n, !bad, inside, same );
    }
    return 0;
}
'''
cc = shutil.which('clang') or shutil.which('gcc') or shutil.which('cc')
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 't.c').write_text(harness)
    r = subprocess.run([cc, '-O1', '-Wall', '-Werror', '-Wno-unused-function', '-o', d + '/t', d + '/t.c'], capture_output=True, text=True)
    check('compiles without a warning', r.returncode == 0)
    if r.returncode:
        print(r.stderr[:3000]); sys.exit(1)

    def run(end, lo, hi, want=40, **env):
        e = {k: v for k, v in os.environ.items() if k != 'MADEIRA_UNITY_REGION_FIT'}
        e.update(env)
        r = subprocess.run([d + '/t', hex(end), hex(lo), hex(hi), str(want)], capture_output=True, text=True, env=e)
        n, apart, inside, same = map(int, r.stdout.split())
        return n, bool(apart and inside), bool(same), r.stderr

    # Kindergarten 2 (iPhone17,5): what is left above the FEX arena is 0x70f8000000..0x717f890000
    end, a, b = 0x7180000000, 0x70f8000000, 0x717f890000
    off = run(end, a, b, MADEIRA_UNITY_REGION_FIT='0')
    on = run(end, a, b)
    print('     regions that fit: %d without, %d with' % (off[0], on[0]))
    check('without it no more than 4 fit (the logs show 3 or 4 before the refusal)', off[0] <= 4)
    check('with it at least 7 fit', on[0] >= 7)
    check('regions never overlap and lie inside what was reserved', on[1] and off[1])
    check('other requests are left alone', on[2])
    check('the log line names the off switch', '[unity-region-fit] 256 MB region placed at' in on[3] and 'MADEIRA_UNITY_REGION_FIT = 0' in on[3])
    # a hole that takes no aligned 256 MB but a full 511 MB elsewhere can't exist (511 MB always holds one), so a refusal is final
    check('no room: the old way is asked, and refuses as well', 'NO ROOM' in on[3])
    small = run(0x458000000, 0x3f0000000, 0x450000000)
    check('the 17 GB map gets it (%d regions)' % small[0], small[0] == 6 and '[unity-region-fit]' in small[3])
    for name, e in (('63 GB', 0xfc0000000), ('512 GB', 0x8000000000), ('128 TB', 0x7fffffff0000)):
        r = run(e, 0x130000000, 0xf00000000, 20)
        check('the %s map stays as it was' % name, r[0] == 20 and not r[3])
    r = run(0xfc0000000, 0x130000000, 0xf00000000, 20, MADEIRA_UNITY_REGION_FIT='1')
    check('= 1 turns it on for any map', '[unity-region-fit]' in r[3] and r[1])

lib = (root / 'app/Madeira/Library.swift').read_text()
names = re.search(r'guard \["cozygrove\.exe".*?\]\.contains\(exe\)', lib, re.S)
check('the seven games found with it are in the -systemallocator list',
      bool(names) and all('"%s"' % n in names.group(0) for n in ('kindergarten2.exe', 'citizen sleeper 2.exe', 'bread&fred.exe',
                          'death note killer within.exe', 'final fantasy vi.exe', 'fnaf online multiplayer.exe', 'thief.exe')))
print('RESULT: ' + ('FAIL' if fails else 'PASS'))
sys.exit(bool(fails))
