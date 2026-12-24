#!/usr/bin/env python3
"""dxmt-null-view-clear: the real Clear*View methods (d3d11_context_impl.cpp) called with a null view."""
import os, pathlib, re, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
root = dxmt_patched.root()
src = root / 'dxmt/src'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


def cut(text, start, opening='{', closing='}'):
    """The source from `start` to the brace that closes the first one after it."""
    begin = text.index(start)
    i = text.index(opening, begin)
    depth = 0
    while True:
        depth += (text[i] == opening) - (text[i] == closing)
        i += 1
        if not depth:
            return text[begin:i]


def run(code, env=None, files=(), flags=()):
    """Builds and runs `code`; gives (exit code or 'hang', output)."""
    cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
    if not cxx:
        print('SKIP: no C++ compiler')
        sys.exit(1 if failures else 0)
    with tempfile.TemporaryDirectory() as d:
        d = pathlib.Path(d)
        for name, body in files:
            (d / name).write_text(body)
        (d / 'm.cpp').write_text(code)
        r = subprocess.run([cxx, '-std=c++20', '-w', '-O1', *flags, f'-I{d}', str(d / 'm.cpp'), '-o', str(d / 'm'), '-pthread'],
                           capture_output=True, text=True)
        if r.returncode:
            print(r.stderr[-3000:])
            check(False, 'the cut-out source builds on the host')
            sys.exit(1)
        try:
            r = subprocess.run([str(d / 'm')], env={**os.environ, **(env or {})}, capture_output=True, text=True, timeout=20)
        except subprocess.TimeoutExpired:
            return 'hang', ''
        return r.returncode, r.stdout.strip()


ENV = '''
#include <cstdlib>
#include <string>
namespace dxmt::env { inline std::string getEnvVar(const char *n) { auto *v = getenv(n); return v ? v : ""; } }
'''

text = (src / 'd3d11/d3d11_context_impl.cpp').read_text(encoding='utf-8')
fns = [cut(text, 'ClearUnorderedAccessViewUint(ID3D11UnorderedAccessView *'), cut(text, 'ClearUnorderedAccessViewFloat(ID3D11UnorderedAccessView *'),
       cut(text, 'ClearDepthStencilView(ID3D11DepthStencilView *')]
if 'NullViewClearSkip() {' in text:
    fns.append(cut(text, 'NullViewClearSkip() {').replace('NullView', 'static bool NullView', 1))
MAIN = ENV + '''
#include <cstdio>
#include <mutex>
namespace env = dxmt::env;
typedef unsigned UINT; typedef float FLOAT; typedef unsigned char UINT8;
struct ID3D11UnorderedAccessView {}; struct ID3D11DepthStencilView {};
struct D3D11UnorderedAccessView : ID3D11UnorderedAccessView {}; struct D3D11DepthStencilView : ID3D11DepthStencilView {};
struct Ctx {
  using mutex_t = std::mutex; std::mutex mutex; int through_null = 0, done = 0;
  void hit(void *p) { p ? done++ : through_null++; }
  void ClearUnorderedAccessViewUint(D3D11UnorderedAccessView *v, const UINT *) { hit(v); }
  void ClearUnorderedAccessViewFloat(D3D11UnorderedAccessView *v, const FLOAT *) { hit(v); }
  void ClearDepthStencilView(D3D11DepthStencilView *v, UINT, FLOAT, UINT8) { hit(v); }
''' + '\n'.join(('  void ' if not f.startswith('static') else '  ') + f.replace('override', '') for f in fns) + '''
};
int main() {
  Ctx c; UINT u[4]{}; FLOAT f[4]{}; D3D11UnorderedAccessView a; D3D11DepthStencilView d;
  c.ClearUnorderedAccessViewUint((ID3D11UnorderedAccessView *)nullptr, u); c.ClearUnorderedAccessViewFloat((ID3D11UnorderedAccessView *)nullptr, f);
  c.ClearDepthStencilView((ID3D11DepthStencilView *)nullptr, 1, 1.0f, 0);
  c.ClearUnorderedAccessViewUint((ID3D11UnorderedAccessView *)&a, u); c.ClearUnorderedAccessViewFloat((ID3D11UnorderedAccessView *)&a, f);
  c.ClearDepthStencilView((ID3D11DepthStencilView *)&d, 1, 1.0f, 0);
  printf("null %d done %d", c.through_null, c.done);
}
'''
r, out = run(MAIN)
check(out == 'null 0 done 3', f'three clears of a null view and three real ones: {out} (wanted null 0 done 3)')
r, out = run(MAIN, {'MADEIRA_DXMT_NULL_VIEW_CLEAR': '0'})
check(out == 'null 3 done 3', 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
