#!/usr/bin/env python3
"""dxmt-astc-clamp: how many top levels an ASTC-stored texture loses (d3d11_mip_clamp_policy.hpp), and the source rules
around it. Builds the policy header with the host C++ compiler. Run from anywhere."""
import os, pathlib, shutil, subprocess, sys, tempfile

root = pathlib.Path(__file__).resolve().parents[2]
src = root / 'dxmt/src/d3d11'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


dev = (src / 'd3d11_texture_device.cpp').read_text(encoding='utf-8')
ctx = (src / 'd3d11_context_impl.cpp').read_text(encoding='utf-8')
check('getEnvVar("MADEIRA_DXMT_ASTC_CLAMP")' in dev, 'the switch is read')
check('const uint32_t astc_clamp = pInitialData ? AstcClampLevels() : 0;' in dev, 'only textures made with their data')
check('astc_storage = (!cached_clamp || astc_clamp) && bc_astc_requested()' in dev, 'switch off: an explicit clamp keeps RGBA8 as before')
check('if (eligible && astc_clamp)' in dev, 'only textures the explicit clamp would take')
check('if (!dst->astcStorage() && cmd.Dst.MipLevel + 1 == mip_bias' in ctx, 'the dropped-level refill leaves ASTC textures alone')
check('refill_full_level && !refill_dst->astcStorage()' in ctx, 'the lost-level refill leaves ASTC textures alone')

cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not cxx:
    print('SKIP: no C++ compiler')
    sys.exit(1 if failures else 0)
cases = [  # requested, width, height, levels, expected
    (0, 4096, 4096, 13, 0), (2, 4096, 4096, 13, 2), (4, 4096, 4096, 13, 4), (2, 1024, 1024, 11, 2), (2, 512, 512, 10, 1),
    (2, 256, 256, 9, 0), (2, 128, 128, 8, 0), (2, 2048, 8, 12, 1), (2, 2048, 2048, 1, 0), (2, 2048, 2048, 2, 1),
    (2, 2040, 2040, 11, 1), (2, 2044, 2044, 11, 0), (1, 1000, 600, 10, 1)]
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d)
    (p / 'h.cpp').write_text('#include "d3d11_mip_clamp_policy.hpp"\n#include <cstdio>\nint main() {\n' + ''.join(
        f'  printf("%u\\n", dxmt::mip_clamp::AstcClampBias({r}, {w}, {h}, {l}));\n' for r, w, h, l, _ in cases) + '}\n')
    r = subprocess.run([cxx, '-std=c++20', '-I', str(src), '-o', str(p / 'h'), str(p / 'h.cpp')], capture_output=True, text=True)
    check(r.returncode == 0, 'the policy header builds on the host')
    got = subprocess.run([str(p / 'h')], capture_output=True, text=True).stdout.split() if r.returncode == 0 else []
for (r, w, h, l, want), g in zip(cases, got):
    check(int(g) == want, f'{w}x{h} with {l} levels, {r} asked: {g} dropped')
check(len(got) == len(cases), 'every case ran')
print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
