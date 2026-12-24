#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_D3D12_TYPED_BUF_CLEAR (madeira-d3d12/src/pe/madeira_d3d12.c): the element pattern of a typed buffer clear,
cut out of the source with the clear packer and run on this host under ASan/UBSan. No GPU, no Wine."""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile
src = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(encoding='utf-8')
bad = 0
def check(what, ok):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what); bad += not ok
def func(name):
    m = re.findall(r'^static [^\n;]*\b%s\([^;{]*\) \{\n.*?^\}\n' % name, src, re.S | re.M)
    assert len(m) == 1, name
    return m[0]
a, b = '/* uav-buf-clear-test:start */', '/* uav-buf-clear-test:end */'
assert src.count(a) == 1 and src.count(b) == 1
pure = src[src.index(a):src.index(b)]
check('off unless exactly 1', src.count('GetEnvironmentVariableA("MADEIRA_D3D12_TYPED_BUF_CLEAR"') == 1 and
      "(n == 1 && v[0] == '1') ? 1 : 0;" in func('mad_typed_buf_clear_on'))
check('off: the plain path is taken first thing', 'if (!v || !mad_typed_buf_clear_on()) return 0;' in func('mad_record_typed_buf_clear'))
check('the buffer clear asks it', src.count('if (mad_record_typed_buf_clear(l, c, r, e, v, is_float, what)) return;') == 1)
code = '#include <stdint.h>\n#include <stdio.h>\n#include <string.h>\n#include <math.h>\n#include <assert.h>\n' \
    'typedef unsigned UINT; typedef uint32_t UINT32; typedef int32_t INT32; typedef uint16_t USHORT; typedef unsigned long long UINT64;\n' \
    'typedef enum { DXGI_FORMAT_UNKNOWN = 0,\n'
helpers = func('mad_f32_to_f16') + func('mad_clear_chan') + func('mad_pack_clear')
names = sorted(set(re.findall(r'\bDXGI_FORMAT_\w+', helpers + pure)) - {'DXGI_FORMAT_UNKNOWN'})
code += ', '.join(names) + ' } DXGI_FORMAT;\n' + helpers + pure + r"""
int main(void) {
    UINT32 per[4]; UINT bpp = 0;
    const UINT32 rec[4] = { 0, 1, 1, 0 }, same[4] = { 7, 7, 7, 7 }, zero[4] = { 0, 0, 0, 0 };
    const float f[4] = { 1.0f, 0.0f, 0.5f, 1.0f }; UINT32 fv[4]; memcpy(fv, f, 16);
    assert(mad_buf_clear_typed(DXGI_FORMAT_R32G32B32A32_UINT, rec, 0, 1, per, &bpp) && bpp == 16 && !memcmp(per, rec, 16));
    assert(!mad_buf_clear_uniform(per));
    assert(!mad_buf_clear_typed(DXGI_FORMAT_R32G32B32A32_UINT, same, 0, 1, per, &bpp));   /* the plain path writes the same */
    assert(!mad_buf_clear_typed(DXGI_FORMAT_R32G32B32A32_UINT, zero, 0, 1, per, &bpp));
    assert(!mad_buf_clear_typed(DXGI_FORMAT_R32_UINT, rec, 0, 1, per, &bpp));
    assert(!mad_buf_clear_typed(DXGI_FORMAT_UNKNOWN, rec, 0, 0, per, &bpp));
    assert(!mad_buf_clear_typed(DXGI_FORMAT_R32G32_UINT, fv, 1, 1, per, &bpp));   /* a float clear of an integer view */
    assert(mad_buf_clear_typed(DXGI_FORMAT_R32G32_UINT, rec, 0, 1, per, &bpp) && bpp == 8 && per[0] == 0 && per[1] == 1 && per[2] == 0 && per[3] == 1);
    assert(mad_buf_clear_typed(DXGI_FORMAT_R16_UINT, (const UINT32[4]){ 5, 0, 0, 0 }, 0, 1, per, &bpp) && bpp == 2 && per[0] == 0x00050005 && per[3] == 0x00050005);
    assert(mad_buf_clear_typed(DXGI_FORMAT_R8_UINT, (const UINT32[4]){ 9, 0, 0, 0 }, 0, 1, per, &bpp) && bpp == 1 && per[2] == 0x09090909 && mad_buf_clear_uniform(per));
    assert(mad_buf_clear_typed(DXGI_FORMAT_R8G8B8A8_UNORM, fv, 1, 0, per, &bpp) && bpp == 4 && (per[0] & 0xff) == 255 && ((per[0] >> 8) & 0xff) == 0 && (per[0] >> 24) == 255 && per[1] == per[0]);
    assert(mad_buf_clear_typed(DXGI_FORMAT_R32G32B32A32_FLOAT, fv, 1, 0, per, &bpp) && !memcmp(per, fv, 16));
    puts("typed buffer clear patterns ok");
    return 0;
}
"""
cc = shutil.which('clang') or shutil.which('cc')
with tempfile.TemporaryDirectory() as d:
    c = Path(d) / 't.c'; c.write_text(code)
    r = subprocess.run([cc, '-std=c11', '-O1', '-g', '-fsanitize=address,undefined', '-fno-sanitize-recover=all', '-o', d + '/t', str(c), '-lm'], capture_output=True, text=True)
    check('compiles', r.returncode == 0)
    if r.returncode: print(r.stderr[-3000:])
    else:
        r = subprocess.run([d + '/t'], capture_output=True, text=True); print(r.stdout + r.stderr[-3000:], end='')
        check('element patterns', r.returncode == 0)
sys.exit(1 if bad else 0)
