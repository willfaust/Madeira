#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_DXMT_INT_TARGET: a pixel shader that declares float outputs draws into an integer render target. The Direct3D 11
path tells the shader translator which targets hold integers. IntegerTargetClasses is cut out of the source and run on every
format; the rest is checked in the source."""
import os, re, shutil, subprocess, sys, tempfile
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import dxmt_patched
src = dxmt_patched.root() / 'dxmt/src'
bad = 0
def check(what, ok, got=''):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what + (f' ({got})' if got and not ok else '')); bad += not ok
cpp, hpp = (src / 'd3d11/d3d11_shader.cpp').read_text(), (src / 'd3d11/d3d11_shader.hpp').read_text()
fn = re.search(r'uint32_t\nIntegerTargetClasses\(.*?\n\}\n', cpp, re.S)
check('the Direct3D 11 path sorts out integer targets', fn)
if not fn: sys.exit(1)
wm = (src / 'winemetal/winemetal.h').read_text()
enum = re.search(r'enum WMTPixelFormat[^{]*\{.*?\n\};', wm, re.S).group(0)
names = re.findall(r'\b(WMTPixelFormat\w*?[a-z0-9](Uint|Sint))\b *=', enum)
# combined depth/stencil and stencil views can't be colour attachments
names = [n for n in dict.fromkeys(names)]
code = '#include <cstdint>\n#include <cstdio>\n#include <cstdlib>\n#include <string>\n' + enum + r'''
#define ORIGINAL_FORMAT(f) (WMTPixelFormat)((f) & ~WMTPixelFormatCustomSwizzle)
namespace env { std::string getEnvVar(const char *n) { auto v = getenv(n); return v ? v : ""; } }
''' + fn.group(0) + 'int main() { WMTPixelFormat f[8] = {}; int wrong = 0;\n' + ''.join(
    f'  f[2] = {n}; wrong += IntegerTargetClasses(f, 3) != {(1 if t == "Uint" else 2) << 4}u;\n' for n, t in names) + r'''
  f[2] = WMTPixelFormatRGBA8Unorm; wrong += IntegerTargetClasses(f, 3) != 0;
  f[2] = WMTPixelFormatRGBA16Float; wrong += IntegerTargetClasses(f, 3) != 0;
  f[7] = WMTPixelFormatR8Uint; wrong += IntegerTargetClasses(f, 8) != 1u << 14; wrong += IntegerTargetClasses(f, 3) != 0;
  printf("%d", wrong); }
'''
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.cpp').write_text(code)
    r = subprocess.run([os.environ.get('CXX') or shutil.which('c++') or 'c++', '-std=c++20', '-w', '-o', f'{t}/t', f'{t}/t.cpp'], capture_output=True, text=True)
    check('it compiles', r.returncode == 0, r.stderr[:800])
    if not r.returncode:
        run = lambda **e: subprocess.run([f'{t}/t'], env={**os.environ, **e}, capture_output=True, text=True).stdout
        check(f'every one of the {len(names)} integer colour formats is found, and no other', len(names) >= 18 and run() == '0', run())
        check('0 turns it off', run(MADEIRA_DXMT_INT_TARGET='0') not in ('', '0'))
check('the variant is told apart by it', 'integer_targets == rhs.integer_targets' in hpp)
check('other shaders keep their place in the cache', re.search(r'if \(variant\.integer_targets\)[^\n]*\n\s*h\.update\(variant\.integer_targets\)', cpp))
check('the translator gets the type', re.search(r'data\.pixel_formats\[i\] = type == 1 \? WMTPixelFormatRGBA32Uint : WMTPixelFormatRGBA32Sint', cpp))
for f in ('d3d11_pipeline.cpp', 'd3d11_pipeline_gs.cpp', 'd3d11_pipeline_ts.cpp'):
    check(f'{f} hands its targets over', 'IntegerTargetClasses(rtv_formats, num_rtvs)' in (src / 'd3d11' / f).read_text())
sig = (src / 'airconv/dxbc_signature.cpp').read_text()
check("the translator declares the output with the target's type", 'component_type_from_pixel_format(ctx.pixel_formats[reg])' in sig)
sys.exit(bad != 0)
