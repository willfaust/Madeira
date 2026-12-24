#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_DXMT_HOOK_ONCE (source text only): in DXMT's swap chain and factory, a method that an overlay or a mod can hook
does not call another one through its public entry, so the hook runs once per call (from DXMT ca4f7fb)."""
import re, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import dxmt_patched
src = dxmt_patched.root() / 'dxmt/src'
bad = 0
for name, methods in (('d3d11/d3d11_swapchain.cpp', 'Present Present1 ResizeBuffers ResizeBuffers1'), ('dxgi/dxgi_factory.cpp', 'CreateSwapChain CreateSwapChainForHwnd CreateSwapChainForComposition')):
    s = re.sub(r'//.*', '', (src / name).read_text(encoding='utf-8'))
    # From its first line to the next method: every public method that can be hooked.
    for part in re.split(r'DXMT_HOTPATCHABLE', s)[1:]:
        m = re.match(r'\s*HRESULT\s+STDMETHODCALLTYPE\s+(\w+)\s*\(', part)
        if not m or m[1] not in methods.split(): continue
        body = part[m.end():re.search(r'\n  \};?\n', part).start()]
        body = re.sub(r'HookOnce\(\) \?\s*(\w+)\([^;]*;', r'\1(', body)   # with =0 the old call is there on purpose
        calls = set(re.findall(r'\b(Present1?|ResizeBuffers1?|CreateSwapChain|CreateSwapChainForHwnd)\(', body))
        print(('FAIL ' if calls else 'PASS ') + f'{name}: {m[1]} calls no other public method' + (f' (it calls {", ".join(calls)})' if calls else '')); bad += bool(calls)
sys.exit(bad != 0)
