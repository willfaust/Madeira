#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""yuv-blue: turning video into RGB must not overwrite a colour sum before it is used.

Reads the compute_rgb macro of wine/libs/ffmpeg/libswscale/arm64ec/yuv2rgb_neon.S, walks its narrowing instructions
for every output layout, and checks that each output register gets its own sum. Then checks the off switch.
"""
from pathlib import Path
import re, sys
root = Path(__file__).resolve().parents[2]
sws = root / 'wine/libs/ffmpeg/libswscale'
text = (sws / 'arm64ec/yuv2rgb_neon.S').read_text()
macro = re.search(r'\.macro compute_rgb r1 g1 b1 r2 g2 b2\n(.*?)\.endm', text, re.S).group(1)
steps = re.findall(r'^\s*sqrshrun\s+\\(\w\d), v(\d+)\.8h', macro, re.M)
assert len(steps) == 6, steps
sums = {'r1': 12, 'r2': 13, 'g1': 14, 'g2': 15, 'b1': 10, 'b2': 11}
layouts = re.findall(r'^\s*compute_rgb\s+(v[\dv.b, ]+?)\s*$', text, re.M)
assert len(layouts) >= 7, layouts
bad = []
for layout in layouts:
    out = dict(zip(('r1', 'g1', 'b1', 'r2', 'g2', 'b2'), (int(x) for x in re.findall(r'v(\d+)\.8b', layout))))
    regs = {v: k for k, v in sums.items()}
    for name, source in steps:
        regs[out[name]] = regs.get(int(source))
    bad += [(layout, n) for n, r in out.items() if regs[r] != n]
assert not bad, f'colours that end up wrong: {bad}'
code = (sws / 'aarch64/swscale_unscaled.c').read_text()
assert 'getenv("MADEIRA_YUV_RGB_NEON")' in code and code.count('madeira_yuv_rgb_c()') == 3
print(f'PASS: {len(layouts)} output layouts, every colour from its own sum; off switch in both places')
