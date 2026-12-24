#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_D3D9_CLEAR_SRGB (source text only): a whole-target Direct3D 9 Clear keeps the sRGB-write state it was called
with, instead of reading the state again when the clear is encoded, after the game may have changed it."""
import re, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import dxmt_patched
src = dxmt_patched.root() / 'dxmt/src/d3d9'
dev, hpp = (src / 'd3d9_device.cpp').read_text(encoding='utf-8'), (src / 'd3d9_device.hpp').read_text(encoding='utf-8')
bad = 0
def check(what, ok):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what); bad += not ok
def func(name):
    at = dev.index('\n' + name); return re.sub(r'//.*', '', dev[at:dev.index('\n}\n', at)])
clear, drain = func('MTLD3D9Device::Clear('), func('MTLD3D9Device::drainPendingClear(')
check('Clear stores the state with the colour', 'm_pendingClear.srgb_write = m_renderStates[D3DRS_SRGBWRITEENABLE] != 0;' in clear)
check('the encoder uses the stored state, the live one only with =0', 'clear_srgb ? pc.srgb_write : m_renderStates[D3DRS_SRGBWRITEENABLE] != 0' in drain)
check('the stored clear starts without it', 'bool srgb_write = false;' in hpp)
sys.exit(bad != 0)
