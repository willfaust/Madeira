#!/usr/bin/env python3
"""env.MADEIRA_SC2_PA32_ALIGN16 (Minecraft Dungeons II): an older Chromium's 32 GB PartitionAlloc block, asked on a
16 GB boundary, gets a CEF layout slot; no Wine runs. Compiles ios_sc2_pa32_hint and ios_sc2_classify and replays the
hints of the 0.2.221 log. Needs python3 and a C compiler."""
from pathlib import Path
import os
import subprocess
import tempfile

native = (Path(__file__).resolve().parents[2] / 'build/ntdll-unix/virtual_ios.c').read_text()


def function(sig):
    start = native.index(sig)
    return native[start:native.index('\n}\n', start) + 3]


assert native.count('ios_sc2_pa32_hint(') == 2, 'the function and layout 2; layout 1 (the fallback) is unchanged'
assert "cached = e && e[0] == '1' && !e[1];" in function('static int ios_sc2_pa32_align16_on(void)'), 'off unless 1'
defines = ''.join(l + '\n' for l in native.splitlines() if l.startswith('#define IOS_SC2_MD_ASK'))
enum = native[native.index('enum { IOS_SC2_NONE,'):]
enum = enum[:enum.index(';') + 1] + '\n'
harness = r'''
#include <stdint.h>
#include <stdio.h>
#define GB 0x40000000ull
''' + defines + enum + function('static uint64_t ios_sc2_pa32_hint(') + function('static int ios_sc2_classify(') + r'''
static unsigned held;
static int e_mine, l_mine;
static int ask( uint64_t size, uint64_t hint, int on )
{
    return ios_sc2_classify( size, ios_sc2_pa32_hint( size, hint, on, e_mine && l_mine ), held, e_mine, l_mine, 0 );
}
#define CHECK(x) do { if (!(x)) { printf( "FAIL line %d: %s\n", __LINE__, #x ); return 1; } } while (0)
int main(void)
{
    const unsigned all = 1u << IOS_SC2_E | 1u << IOS_SC2_L | 1u << IOS_SC2_J2 | 1u << IOS_SC2_J2L | 1u << IOS_SC2_OILPAN;
    /* jumbo#1-#3 of the log; the third is on a 16 GB boundary only */
    const uint64_t log[3] = { 0x1cc800000000ull, 0x27a800000000ull, 0x647c00000000ull };
    int i;

    held = all;
    for (i = 0; i < 3; i++) CHECK( ask( 32 * GB, log[i], 1 ) == IOS_SC2_E );
    CHECK( ask( 32 * GB, log[0], 0 ) == IOS_SC2_E && ask( 32 * GB, log[2], 0 ) == IOS_SC2_NONE );   /* off: as before */
    held &= ~(1u << IOS_SC2_E); e_mine = 1;
    for (i = 0; i < 3; i++) CHECK( ask( 32 * GB, log[i], 1 ) == IOS_SC2_L );
    held &= ~(1u << IOS_SC2_L); l_mine = 1;
    CHECK( ask( 32 * GB, log[2], 1 ) == IOS_SC2_OILPAN );                                            /* 393 jumbo#5 */
    held &= ~(1u << IOS_SC2_OILPAN);
    CHECK( ask( 32 * GB, log[2], 1 ) == ask( 32 * GB, log[2], 0 ) );
    held = all; e_mine = l_mine = 0;
    /* the unhinted 48 GB ask, other sizes, no hint and odd hints are left alone */
    CHECK( ios_sc2_pa32_hint( 0xbffff0000ull, 0, 1, 0 ) == 0 && ios_sc2_pa32_hint( 32 * GB, 0, 1, 0 ) == 0 );
    CHECK( ios_sc2_pa32_hint( 16 * GB, log[2], 1, 0 ) == log[2] );
    CHECK( ios_sc2_pa32_hint( 32 * GB, log[2] - 0x10000, 1, 0 ) == log[2] - 0x10000 );
    CHECK( ios_sc2_pa32_hint( 32 * GB, 0x400000000ull, 1, 0 ) == 32 * GB );
    printf( "PASS: an older Chromium's 32 GB blocks on 16 GB boundaries get chrome_elf.dll's and libcef.dll's slots; off = as before\n" );
    return 0;
}
'''
with tempfile.TemporaryDirectory() as tmp:
    c, exe = os.path.join(tmp, 't.c'), os.path.join(tmp, 't')
    Path(c).write_text(harness)
    subprocess.run([os.environ.get('CC', 'cc'), '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined', '-o', exe, c],
                   check=True)
    raise SystemExit(subprocess.run([exe]).returncode)
