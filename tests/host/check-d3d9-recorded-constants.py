#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""A recorded Direct3D 9 state block gives back only the shader constants that were recorded.

Compiles SetVertexShaderConstantF / SetPixelShaderConstantF and the constant part of
MTLD3D9StateBlock::Apply, cut out of the real source, with the real change mask header.
Records c0 and c100 (bool: b0; int: i0), lets the game set other registers after EndStateBlock,
applies the block, and looks at what the game's own registers hold.
Root of the tree: argv[1], or two folders above this file."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
sys.path.insert(0, str(Path(__file__).parent))
import dxmt_patched

root = Path(sys.argv[1]) if len(sys.argv) > 1 else dxmt_patched.root()
d = root / 'dxmt/src/d3d9'
dev = (d / 'd3d9_device.cpp').read_text(encoding='utf-8')
blk = (d / 'd3d9_state_block.cpp').read_text(encoding='utf-8')


def func(text, name):
    at = text.index(name)
    return text[at:text.index('\n}\n', at) + 3]


setters = []
for stage in ('Vertex', 'Pixel'):
    for kind in 'FIB':
        setters.append('HRESULT ' + func(dev, f'MTLD3D9Device::Set{stage}ShaderConstant{kind}('))
apply = func(blk, 'MTLD3D9StateBlock::Apply(')
a = apply.index('if (m_changes.vs_const_f_hi') if 'if (m_changes.vs_const_f_hi' in apply else apply.index('// constants')
b = apply.index('for (uint32_t i = 0; i < D3D9_MAX_TEXTURE_UNITS; ++i)')
body = apply[a:b]

prog = r'''
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <limits>
#include <memory>
typedef unsigned UINT; typedef unsigned DWORD; typedef int BOOL; typedef long HRESULT;
#define D3D_OK 0L
#define D3DERR_INVALIDCALL (-1L)
#include "changes.hpp"
#define D3D9_CENSUS(x) ((void)0)
namespace census { inline void shaderConstF(unsigned) {} }
namespace dxmt { enum { D9ES_DIRTY_VS_CONST_F=1, D9ES_DIRTY_VS_CONST_F_MAX=2, D9ES_DIRTY_VS_CONST_I=4, D9ES_DIRTY_VS_CONST_B=8,
  D9ES_DIRTY_PS_CONST_F=16, D9ES_DIRTY_PS_CONST_F_MAX=32, D9ES_DIRTY_PS_CONST_I=64, D9ES_DIRTY_PS_CONST_B=128 }; }
using namespace dxmt;
constexpr UINT D3D9_MAX_VS_CONST_F=256, D3D9_MAX_PS_CONST_F=224, D3D9_MAX_VS_CONST_I=16, D3D9_MAX_VS_CONST_B=16,
  D3D9_MAX_PS_CONST_I=16, D3D9_MAX_PS_CONST_B=16;
struct D9DeviceLock {};
struct MTLD3D9Device;
struct MTLD3D9StateBlock {
  MTLD3D9Device *m_device; D3D9StateBlockChanges m_changes;
  float m_snapVsConstantsF[256][4]={}, m_snapPsConstantsF[224][4]={}; int m_snapVsConstantsI[16][4]={}, m_snapPsConstantsI[16][4]={};
  BOOL m_snapVsConstantsB[16]={}, m_snapPsConstantsB[16]={}; uint16_t m_snapVsConstFMax=0, m_snapPsConstFMax=0;
  void apply();
};
struct MTLD3D9Device {
  D9DeviceLock LockDevice() { return {}; }
  bool m_inStateBlockRecord=false; MTLD3D9StateBlock *m_recordingBlock=nullptr; UINT m_vsConstFCount=256;
  float m_vsConstantsF[256][4]={}, m_psConstantsF[224][4]={}; int m_vsConstantsI[16][4]={}, m_psConstantsI[16][4]={};
  BOOL m_vsConstantsB[16]={}, m_psConstantsB[16]={}; uint16_t m_vsConstFMax=0, m_psConstFMax=0; uint32_t m_encShadowDirty=0;
  std::unique_ptr<float[]> m_vsConstantsFOverflow, m_vsConstantsIOverflow; bool m_swvpDrawRejected=false;
  HRESULT SetVertexShaderConstantF(UINT,const float*,UINT); HRESULT SetPixelShaderConstantF(UINT,const float*,UINT);
  HRESULT SetVertexShaderConstantI(UINT,const int*,UINT); HRESULT SetPixelShaderConstantI(UINT,const int*,UINT);
  HRESULT SetVertexShaderConstantB(UINT,const BOOL*,UINT); HRESULT SetPixelShaderConstantB(UINT,const BOOL*,UINT);
};
@SETTERS@
void MTLD3D9StateBlock::apply() { uint32_t pod_dirty = 0; @APPLY@ (void)pod_dirty; }
static int bad;
static void check(bool ok, const char *what) { printf("%s: %s\n", ok ? "PASS" : "FAIL", what); bad += !ok; }
int main() {
  static MTLD3D9Device d; static MTLD3D9StateBlock b; b.m_device = &d; d.m_recordingBlock = &b;
  const float rec[4]={7,7,7,7}, own[4]={5,5,5,5}; const int reci[4]={7,7,7,7}, owni[4]={5,5,5,5}; const BOOL yes=1;
  d.m_inStateBlockRecord = true;
  d.SetVertexShaderConstantF(0,rec,1); d.SetVertexShaderConstantF(100,rec,1);
  d.SetPixelShaderConstantF(0,rec,1); d.SetPixelShaderConstantF(100,rec,1);
  d.SetVertexShaderConstantI(0,reci,1); d.SetPixelShaderConstantI(0,reci,1);
  d.m_inStateBlockRecord = false;
  d.SetVertexShaderConstantF(50,own,1); d.SetPixelShaderConstantF(50,own,1);
  d.SetVertexShaderConstantF(150,own,1);
  d.SetVertexShaderConstantI(3,owni,1); d.SetPixelShaderConstantI(3,owni,1);
  d.SetVertexShaderConstantB(3,&yes,1); d.SetPixelShaderConstantB(3,&yes,1);
  b.apply();
  check(d.m_vsConstantsF[0][0]==7 && d.m_vsConstantsF[100][0]==7 && d.m_psConstantsF[0][0]==7 && d.m_psConstantsF[100][0]==7
        && d.m_vsConstantsI[0][0]==7 && d.m_psConstantsI[0][0]==7, "control: the recorded registers are given back");
  check(d.m_vsConstantsF[150][0]==5, "control: a register past the recorded ones keeps the game's value");
  check(d.m_vsConstantsF[50][0]==5, "vertex c50, never recorded, keeps the game's value");
  check(d.m_psConstantsF[50][0]==5, "pixel c50, never recorded, keeps the game's value");
  check(d.m_vsConstantsI[3][0]==5 && d.m_psConstantsI[3][0]==5, "i3, never recorded, keeps the game's value");
  check(d.m_vsConstantsB[3]==1 && d.m_psConstantsB[3]==1, "b3, never recorded (only i0 was), keeps the game's value");
  return bad ? 1 : 0;
}
'''.replace('@SETTERS@', '\n'.join(setters)).replace('@APPLY@', body)
# d3d9.h is only needed for the enumerators the mask tables name.
hdr = (d / 'd3d9_state_block_changes.hpp').read_text(encoding='utf-8').replace('#include "d3d9.h"', '')
names = sorted(set(re.findall(r'\bD3D(?:RS|SAMP|TSS)_\w+', re.sub(r'//.*', '', hdr))))
real = {'D3DSAMP_DMAPOFFSET': 13, 'D3DTSS_CONSTANT': 32}
hdr = ('typedef int D3DRENDERSTATETYPE, D3DTEXTURESTAGESTATETYPE, D3DSAMPLERSTATETYPE;\n#define TRUE 1\n#define FALSE 0\n'
       'enum {') + ','.join(f'{n}={real.get(n, 1)}' for n in names) + '};\n' + hdr
cxx = shutil.which('clang++') or shutil.which('g++')
with tempfile.TemporaryDirectory() as t:
    Path(t, 'changes.hpp').write_text(hdr); Path(t, 'main.cpp').write_text(prog)
    r = subprocess.run([cxx, '-std=c++20', '-w', '-I', t, t + '/main.cpp', '-o', t + '/a'], capture_output=True, text=True)
    if r.returncode:
        print(r.stderr[:4000]); sys.exit(2)
    rc = subprocess.run([t + '/a']).returncode
    if 'MADEIRA_D3D9_BLOCK_CONSTANTS' in hdr:
        off = subprocess.run([t + '/a'], env={**os.environ, 'MADEIRA_D3D9_BLOCK_CONSTANTS': '0'}, capture_output=True, text=True).stdout
        ok = off.count('FAIL') == 4 and off.count('PASS: control') == 2; rc |= not ok
        print(('PASS' if ok else 'FAIL') + ': MADEIRA_D3D9_BLOCK_CONSTANTS=0 is the old way')
    sys.exit(rc)
