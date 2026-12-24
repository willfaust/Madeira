#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_DXMT_SHADER_FIXES: repairs in DXMT's Direct3D 10/11 shader translator (dxmt/src/airconv).
1. ExtractFromCombinedMask, cut out of the source and run on a model of the vector instructions: every mask of every combined mask.
2. The other repairs, by their place in the source.
3. With AIRCONV=<a built airconv command line tool> and LLVM's lli-free text output: hand-made shaders (dxmt-shader-fixes/gen.py)
   go through the whole translator: a division with a one-component quotient and remainder, a conditional call, two clip
   distances in one register."""
import os, re, shutil, subprocess, sys, tempfile
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import dxmt_patched
air = dxmt_patched.root() / 'dxmt/src/airconv'
read = lambda p: (air / p).read_text(encoding='utf-8') if (air / p).exists() else ''
bad = 0
def check(what, ok, got=''):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what + (f' ({got})' if got and not ok else '')); bad += not ok
base, hdr = read('nt/dxbc_converter_base.cpp'), read('nt/dxbc_converter_base.hpp')
fn = re.search(r'  llvm::Value \*\n  ExtractFromCombinedMask\(.*?\n  \}\n', hdr, re.S).group(0)
code = r'''
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <initializer_list>
using mask_t = unsigned;
namespace llvm { struct Value { std::vector<int> v; }; template <class T, int N> struct SmallVector : std::vector<T> {}; }
struct IR {
  llvm::Value *CreateExtractElement(llvm::Value *v, unsigned i) { return new llvm::Value{{i < v->v.size() ? v->v[i] : -1}}; }
  llvm::Value *CreateShuffleVector(llvm::Value *v, const std::vector<int> &x) { auto r = new llvm::Value; for (int i : x) r->v.push_back(v->v.at(i)); return r; }
} ir;
''' + (read('madeira_shader_fixes.hpp').replace('#pragma once', '') + '\nnamespace dxmt {}\nusing namespace dxmt;\n') + fn + r'''
int main() {
  int wrong = 0, all = 0;
  for (mask_t c = 1; c < 16; c++) for (mask_t m = 1; m < 16; m++) if ((c & m) == m) {
    llvm::Value v, *r; std::vector<int> want;
    for (int i = 0; i < 4; i++) { if (c >> i & 1) v.v.push_back(i); if (m >> i & 1) want.push_back(i); }
    r = ExtractFromCombinedMask(&v, c, m); all++; wrong += r->v != want;
  }
  printf("%d of %d wrong", wrong, all); return 0;
}
'''
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.cpp').write_text(code)
    subprocess.run([os.environ.get('CXX') or shutil.which('c++') or 'c++', '-std=c++20', '-w', '-o', f'{t}/t', f'{t}/t.cpp'], check=True)
    run = lambda **e: subprocess.run([f'{t}/t'], env={**os.environ, **e}, capture_output=True, text=True).stdout
    got = run(); check('the component a single-component result takes', got == '0 of 65 wrong', got)
    if 'madeira_shader_fixes' in fn:
        got = run(MADEIRA_DXMT_SHADER_FIXES='0'); check('=0 gives the old choice', got != '0 of 65 wrong', got)
    at = lambda s, a: s[s.find(a):][:3000] if a in s else ''
    check('x / 0: the division itself never sees 0', 'DivideOrOnes(Src0Hi, Src1Hi, false)' in base and 'DivideOrOnes(Src0Lo, Src1Lo, true)' in base)
    check('typed buffer store past the view is dropped', 'OOB = ir.CreateICmpUGE' in at(base, 'operator()(const InstStoreUAVTyped &store)')[:1200])
    check('typed buffer compare-exchange past the view does nothing', 'OOB = ir.CreateICmpUGE' in at(base, 'operator()(const InstAtomicImmCmpExchange &atomic)'))
    check('raw and structured atomics are checked', base.count('AtomicInBounds(Buf.getValue()') == 2)
    check('hull shader output with a computed register: control point, then register', '{ir.getInt32(0), res.thread_id_in_patch, RegId}' in base)
    cache = (air.parent / 'dxmt/dxmt_shader_cache.cpp').read_text()
    check('Direct3D 11 keeps the shaders in a cache file of their own', 'MADEIRA_DXMT_SHADER_FIXES' in cache)
    mm = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/unix/madeira_ir_unix.mm').read_text(encoding='utf-8')
    check('Direct3D 12 keeps them apart too', 'MADEIRA_DXMT_SHADER_FIXES' in mm)
    check('two threads never write one cache file', '.tmp%u' not in mm)
    tool = os.environ.get('AIRCONV')
    if tool:
        subprocess.run([sys.executable, str(Path(__file__).parent / 'dxmt-shader-fixes/gen.py')], cwd=t, check=True)
        def ll(n):
            r = subprocess.run([tool, '-S', '-o', f'{t}/{n}.ll', f'{t}/{n}.dxbc'], capture_output=True)
            return Path(t, n + '.ll').read_text() if r.returncode == 0 else ''
        s = ll('udiv'); check('translated: quotient and remainder both there, divisor made safe', 'udiv' in s and 'urem' in s and re.search(r'select i1 %\d+, i32 1,', s))
        check('translated: a conditional call', 'define' in ll('callc'))
        s = re.findall(r'user\((\w+)\)', ll('clip')); check('translated: two clip distances, two names', len(s) == len(set(s)) == 2, str(s))
    else: print('NOTE AIRCONV is not set: the whole translator was not run')
sys.exit(bad != 0)
