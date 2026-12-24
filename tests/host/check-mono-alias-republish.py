#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_MONO_ALIAS_REPUBLISH and env.MADEIRA_POOL_ANON_RETURN: the Mono alias table.

Runs ios_mono_alias_publish / _retire (build/ntdll-unix/virtual_ios.c) against the reader FEX uses
(IosMonoResolveRW, FEX/Source/Windows/ARM64EC/IosJitAlias.cpp), both cut out of the source:
  * publish, retire, publish at the same address: FEX finds the new target (off: it finds nothing);
  * a live entry published again resolves to the new target either way.
With MADEIRA_POOL_ANON_RETURN = 1 (when that fix is in): 20000 buffers at new addresses, one alive
at a time, all resolve.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text().replace('\r\n', '\n')
fex = (root / 'FEX/Source/Windows/ARM64EC/IosJitAlias.cpp').read_text()
def function(s, head):
    a = s.index(head); return s[a:s.index('\n}\n', a) + 3]
ret = 'static int ios_pool_anon_return_on(void)'
prog = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ios_mono_bridge.h"
static struct ios_mono_bridge g_ios_mono_bridge;
static struct ios_mono_bridge *g_MonoBridge = &g_ios_mono_bridge;
''' + (function(src, ret) if ret in src else '') + function(src, 'static int ios_mono_alias_republish_on(void)') \
    + function(src, 'void ios_mono_alias_publish( uint64_t guest_rx, uint64_t host_rw, uint64_t size )\n{') \
    + function(src, 'void ios_mono_alias_retire( uint64_t guest_rx )\n{') \
    + function(fex, 'uint64_t IosMonoResolveRW(uint64_t GuestAddr').replace('auto*', 'struct ios_mono_bridge *') + r'''
int main( int argc, char **argv )
{
    uint64_t i;
    if (!strcmp( argv[1], "again" ))
    {
        ios_mono_alias_publish( 0x10000, 0xa0000, 0x1000 ); ios_mono_alias_retire( 0x10000 );
        if (IosMonoResolveRW( 0x10010, 4 )) return 9;
        ios_mono_alias_publish( 0x10000, 0xb0000, 0x1000 );
        return IosMonoResolveRW( 0x10010, 4 ) == 0xb0010 ? 0 : 1;
    }
    if (!strcmp( argv[1], "live" ))
    {
        ios_mono_alias_publish( 0x10000, 0xa0000, 0x1000 ); ios_mono_alias_publish( 0x10000, 0xb0000, 0x1000 );
        return IosMonoResolveRW( 0x10010, 4 ) == 0xb0010 ? 0 : 1;
    }
    for (i = 1; i <= 20000; i++)
    {
        ios_mono_alias_publish( i << 16, i << 32, 0x1000 );
        if (IosMonoResolveRW( (i << 16) + 8, 4 ) != (i << 32) + 8) return 1;
        ios_mono_alias_retire( i << 16 );
    }
    return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-I', str(root / 'build/ntdll-unix'), '-o', f'{t}/t', f'{t}/t.c'], check=True)
    cases = [({}, 'again', 0, 'on: a buffer at a freed address is found'),
             ({'MADEIRA_MONO_ALIAS_REPUBLISH': '0'}, 'again', 1, 'off: it is not, as before'),
             ({}, 'live', 0, 'on: a live entry gets its new target'),
             ({'MADEIRA_MONO_ALIAS_REPUBLISH': '0'}, 'live', 0, 'off: a live entry gets its new target')]
    if ret in src:
        cases += [({'MADEIRA_POOL_ANON_RETURN': '1'}, 'many', 0, 'pool-anon-return on: 20000 buffers in turn all resolve'),
                  ({}, 'many', 1, 'pool-anon-return off (default): the table fills, as before')]
    for env, case, want, what in cases:
        got = subprocess.run([f'{t}/t', case], env={**os.environ, **env}).returncode
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL ({got}): ') + what)
sys.exit(bool(bad))
