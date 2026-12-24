#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_D3D9_VARYINGS: what a Direct3D 9 (shader model 3) vertex shader hands to the pixel shader.
1. The rule for "this pixel shader input is made by nothing", compiled from the source and run on pairs.
2. The places that carry its answer: the variant key, the disk cache's key, the draw.
3. With DXSO_TOOL=<dxmt-d3d9-varyings/dxso_tool.cpp linked with DXMT's translator>: hand-made shaders through the whole
   translator, the optimised result read back."""
import os, re, shutil, struct, subprocess, sys, tempfile
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import dxmt_patched
src = dxmt_patched.root() / 'dxmt/src'
bad = 0
def check(what, ok, got=''):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what + (f' ({got})' if got and not ok else '')); bad += not ok
V, O, C, OUT, OC, CI, LOOP, S = 1, 6, 2, 6, 8, 7, 15, 10
POS, WEIGHT, NORMAL, PSIZE, TEX, TANGENT, COLOR, FOG, DEPTH = 0, 1, 3, 4, 5, 6, 10, 11, 12
def reg(t, n, bits): return 0x80000000 | n | (t & 7) << 28 | (t & 0x18) << 8 | bits
def dst(t, n, m=15, rel=0): return reg(t, n, m << 16 | rel << 13)
def srcr(t, n, sw=0xE4): return reg(t, n, sw << 16)
def dcl(usage, i, t, n, m=15): return [0x0200001F, 0x80000000 | usage | i << 16, dst(t, n, m)]
def deff(n, *v): return [0x05000051, dst(C, n)] + [struct.unpack('<I', struct.pack('<f', x))[0] for x in v]
def mov(d, s): return [0x02000001, d, s]
def shader(kind, *parts): return struct.pack('<%dI' % (sum(map(len, parts)) + 2), {'vs': 0xFFFE0300, 'ps': 0xFFFF0300}[kind], *[x for p in parts for x in p], 0x0000FFFF)
head = src / 'airconv/madeira_d3d9_varyings.hpp'
with tempfile.TemporaryDirectory() as t:
    if head.exists():
        Path(t, 't.cpp').write_text('#include "dxso_header.hpp"\n#include "madeira_d3d9_varyings.hpp"\n#include <cstdio>\n' r'''
using namespace dxmt;
static DxsoBoundDcl d(DxsoUsage u, uint32_t i, DxsoRegisterType t, uint32_t n) { DxsoBoundDcl r{}; r.dcl.usage = u; r.dcl.usage_index = i; r.bound_to.type = t; r.bound_to.num = n; return r; }
int main() {
  auto in = DxsoRegisterType::Input; auto out = DxsoRegisterType::Output;
  DxsoShaderMetadata ps, vs, vs2; ps.major = vs.major = 3; vs2.major = 2;
  ps.dcls = {d(DxsoUsage::Texcoord, 7, in, 0), d(DxsoUsage::Texcoord, 8, in, 1), d(DxsoUsage::Texcoord, 9, in, 2), d(DxsoUsage::Normal, 0, in, 3), d(DxsoUsage::Position, 0, in, 4), d(DxsoUsage::Fog, 0, in, 5)};
  vs.dcls = {d(DxsoUsage::Texcoord, 9, out, 0), d(DxsoUsage::Normal, 0, in, 3)};
  auto old = ps; old.major = 2;
  printf("%u %u %u %u %u", dxso_missing_ps_inputs(ps, &vs, false), dxso_missing_ps_inputs(ps, &vs2, false), dxso_missing_ps_inputs(ps, nullptr, false), dxso_missing_ps_inputs(ps, nullptr, true), dxso_missing_ps_inputs(old, &vs, false));
}''')
        cc = os.environ.get('CXX') or shutil.which('c++') or 'c++'
        inc = [f'-I{src / "airconv"}', f'-I{src}', f'-I{src.parent / "include"}', f'-I{src / "util"}', f'-I{src.parent / "include/native/windows"}', f'-I{src.parent / "include/native/directx"}']
        r = subprocess.run([cc, '-std=c++20', '-w', '-include', 'optional', *inc, '-o', f'{t}/t', f'{t}/t.cpp'], capture_output=True, text=True)
        if r.returncode: print(r.stderr[:1500])
        run = lambda **e: subprocess.run([f'{t}/t'], env={**os.environ, **e}, capture_output=True, text=True).stdout
        got = run(); check('which inputs nothing makes', got == '10 14 14 6 0', got)
        got = run(MADEIRA_D3D9_VARYINGS='0'); check('=0: none, as before', got == '0 0 0 0 0', got)
    else: check('which inputs nothing makes', False, 'the rule is not there')
    key, sh, dev = (src / 'd3d9' / n for n in ('d3d9_ps_variant_key.hpp', 'd3d9_shader.cpp', 'd3d9_device.cpp'))
    sht = sh.read_text()
    check('a pair with a missing input has a shader of its own', 'if (missing_input_mask)' in key.read_text() and 'v->missing_input_mask == missing_input_mask' in sht)
    check('the shader cache on disk tells them apart, and =0 too', 'h.update(uint64_t(d->missing_input_mask)' in sht and 'if (!madeira_d3d9_varyings())' in sht)
    check('the draw asks for its own pair', 'dxso_missing_ps_inputs(' in dev.read_text())
    check('a 32-bit game\'s request carries it to the translator', (src / 'winemetal/unix/winemetal_unix.c').read_text().count('missing_input_mask') == 3)
    tool = os.environ.get('DXSO_TOOL')
    if tool:
        def ir(blob, pair=None, **e):
            Path(t, 'a').write_bytes(blob); Path(t, 'b').write_bytes(pair or b'')
            r = subprocess.run([tool, f'{t}/a'] + ([f'{t}/b'] if pair else []), env={**os.environ, **e}, capture_output=True, text=True)
            return r.stdout if r.returncode == 0 else 'failed ' + r.stderr[:300]
        names = lambda s: set(re.findall(r'user\((\w+)\)', s))
        # Every constant four-float vector the vertex function returns, by the field it goes to.
        def fields(s):
            order = re.findall(r'!"air\.(position|clip_distance|vertex_output|point_size)"(?:, !"user\((\w+)\)")?', s)
            body = {}
            ty = re.search(r'define (?:<?\{(.*?)\}>?|%\w+) @shader_main', s)
            for v, i in re.findall(r'insertvalue .*?, <4 x float> (<[^>]*>|zeroinitializer|undef), (\d+)', s): body[int(i)] = v
            lit = re.search(r'ret .*', s)
            return order, body, s
        num = lambda v: [0.0] * 4 if v == 'zeroinitializer' else [float.fromhex(x) if x.startswith('0x') and '.' in x else float(x) for x in re.findall(r'float ([-+.\de]+)', v)]
        def value(s, name):
            order, body, _ = fields(s)
            ix = [n for _, n in order].index(name) if name in [n for _, n in order] else None
            return num(body[ix]) if ix in body else None
        c4 = deff(0, 1, 2, 3, 4)
        vs = shader('vs', dcl(POS, 0, O, 0), dcl(NORMAL, 0, O, 1), dcl(TEX, 9, O, 2), dcl(POS, 1, O, 3), dcl(DEPTH, 0, O, 4), c4,
                    *[mov(dst(O, n), srcr(C, 0)) for n in range(5)])
        s = ir(vs); check('vertex shader hands over every semantic it declares', {'NORMAL0', 'TEXCOORD9', 'POSITION1', 'DEPTH0'} <= names(s), str(names(s)))
        s0 = ir(vs, MADEIRA_D3D9_VARYINGS='0'); check('=0: only colour, texcoord and fog, as before', 'NORMAL0' not in names(s0) and 'TEXCOORD9' in names(s0))
        ps = shader('ps', dcl(NORMAL, 0, V, 0), dcl(TEX, 8, V, 1), [0x03000002, dst(OC, 0), srcr(V, 0), srcr(V, 1)])
        s = ir(ps, vs); check('pixel shader uses no input the vertex shader does not make (Serious Sam HD)', 'missing=2\n' in s and 'TEXCOORD8' not in names(s) and 'NORMAL0' in names(s), str(names(s)))
        s = ir(shader('vs', dcl(POS, 0, O, 0), dcl(TEX, 0, O, 1, 3), dcl(TEX, 1, O, 1, 12), c4, mov(dst(O, 0), srcr(C, 0)), mov(dst(O, 1), srcr(C, 0))))
        got = (value(s, 'TEXCOORD0'), value(s, 'TEXCOORD1')); check('two semantics in one output register', got == ([1, 2, 0, 0], [0, 0, 3, 4]), str(got))
        s = ir(shader('ps', dcl(TEX, 0, V, 0, 3), dcl(TEX, 1, V, 0, 12), mov(dst(OC, 0), srcr(V, 0))))
        m = re.search(r'shufflevector <4 x float> %(\d+), <4 x float> %(\d+), <4 x i32> <([^>]*)>', s)
        check('two semantics in one input register', bool(m) and re.findall(r'\d+', re.sub('i32', '', m[3])) in (['0', '1', '6', '7'], ['4', '5', '2', '3']), s[s.find('define'):][:900])
        loop = shader('vs', dcl(POS, 0, O, 0), dcl(TEX, 0, O, 1), dcl(TEX, 1, O, 2), dcl(TEX, 2, O, 3), c4, [0x05000030, dst(CI, 0), 2, 0, 1, 0],
                      mov(dst(O, 0), srcr(C, 0)), [0x0200001B, srcr(LOOP, 0), srcr(CI, 0)], [0x03000001, dst(O, 1, 15, 1), srcr(LOOP, 0), srcr(C, 0)], [0x0000001D])
        s = ir(loop); got = [value(s, f'TEXCOORD{i}') for i in range(3)]
        check('a loop writes o1 and o2, not o1 twice', got == [[1, 2, 3, 4], [1, 2, 3, 4], [0] * 4], str(got))
        plain = shader('vs', dcl(POS, 0, O, 0), dcl(TEX, 0, O, 1, 3), dcl(COLOR, 0, O, 2), c4, *[mov(dst(O, n), srcr(C, 0)) for n in range(3)])
        check('an ordinary shader is the same with it on and off', ir(plain) == ir(plain, MADEIRA_D3D9_VARYINGS='0') != '')
    else: print('NOTE DXSO_TOOL is not set: the whole translator was not run')
sys.exit(bad != 0)
