#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_D3D12_BGRA4 (madeira-d3d12/src/pe/madeira_d3d12.c): a DXGI B4G4R4A4 texel read through Metal's ABGR4Unorm
with mad_bgra4_swizzle gives the shader the same R, G, B, A as Direct3D, for every view mapping. No GPU, no Wine."""
from pathlib import Path
import itertools, shutil, subprocess, sys, tempfile
src = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(encoding='utf-8')
bad = 0
def check(what, ok):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what); bad += not ok
check('off unless exactly 1', src.count('GetEnvironmentVariableA("MADEIRA_D3D12_BGRA4"') == 1 and "on = (n == 1 && v[0] == '1') ? 1 : 0;" in src)
m = src[src.index('    case DXGI_FORMAT_B4G4R4A4_UNORM:'):]
check('switch off or a render target / UAV flag: the refusing default case', m[:m.index('default: {')].rstrip().endswith('/* fall through */') and
      'if (mad_bgra4_on() && !(flags & ~D3D12_RESOURCE_FLAG_ALLOW_SIMULTANEOUS_ACCESS))' in m[:400])
i = src.index('static UINT mad_bgra4_swizzle(UINT swz) {'); fn = src[i:src.index('\n}\n', i) + 3]
cc = shutil.which('clang') or shutil.which('gcc')
with tempfile.TemporaryDirectory() as tmp:
    c = Path(tmp) / 't.c'
    c.write_text('#include <stdio.h>\n#include <stdlib.h>\ntypedef unsigned UINT;\n' + fn + 'int main(int n, char **v) { char b[32]; while (fgets(b, 32, stdin)) printf("%u\\n", mad_bgra4_swizzle(strtoul(b, 0, 10))); return 0; }\n')
    ok = subprocess.run([cc, '-O1', '-o', tmp + '/t', str(c)]).returncode == 0
    check('compiles', ok)
    maps = list(itertools.product(range(6), repeat=4))   # 0 zero, 1 one, 2..5 Metal r g b a
    out = subprocess.run([tmp + '/t'], input='\n'.join(str(sum(x << 8 * k for k, x in enumerate(t))) for t in maps) + '\n', capture_output=True, text=True).stdout.split()
    good = len(out) == len(maps)
    for texel in (0x1234, 0xF0A5, 0x8001):
        # DXGI B4G4R4A4: B is bits 0-3, G 4-7, R 8-11, A 12-15. Metal ABGR4Unorm: A is bits 0-3, B 4-7, G 8-11, R 12-15.
        nib = [(texel >> 4 * k) & 15 for k in range(4)]
        dx = [0, 'one', nib[2], nib[1], nib[0], nib[3]]; mtl = [0, 'one', nib[3], nib[2], nib[1], nib[0]]
        for t, o in zip(maps, out):
            o = int(o); good &= [dx[x] for x in t] == [mtl[(o >> 8 * k) & 255] for k in range(4)]
    check('all 1296 view mappings read the right channel', good)
sys.exit(1 if bad else 0)
