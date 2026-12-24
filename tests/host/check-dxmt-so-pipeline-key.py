#!/usr/bin/env python3
"""dxmt-so-pipeline-key: the real key of the pipeline map (d3d11_pipeline.hpp)."""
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

text = (src / 'd3d11/d3d11_pipeline.hpp').read_text(encoding='utf-8')
helper = cut(text, 'inline bool\nMadeiraSOPipelineKey() {') if 'MadeiraSOPipelineKey() {' in text else ''
MAIN = ENV + '''
#include <cstdint>
#include <cstdio>
#include <functional>
#include <unordered_map>
typedef unsigned UINT; typedef void *ManagedShader; typedef void *ManagedInputLayout;
struct RT { int RenderTargetWriteMask, BlendEnable, LogicOpEnable, BlendOp, BlendOpAlpha, SrcBlend, SrcBlendAlpha, DestBlend, DestBlendAlpha, LogicOp; };
struct D3D11_BLEND_DESC1 { int AlphaToCoverageEnable, IndependentBlendEnable; RT RenderTarget[8]; };
struct IMTLD3D11BlendState { void GetDesc1(D3D11_BLEND_DESC1 *d) { *d = {}; } };
struct IMTLD3D11StreamOutputLayout {};
enum WMTPixelFormat {}; enum WMTPrimitiveTopologyClass {}; enum SM50_INDEX_BUFFER_FORMAT {};
namespace dxmt { struct HashState { size_t h = 0; void add(size_t v) { h = h * 31 + v; } operator size_t() const { return h; } }; }
''' + cut(text, 'struct MTL_GRAPHICS_PIPELINE_DESC {') + ';\n' + helper + '\nnamespace std {\n' + cut(text, 'template <> struct hash<MTL_GRAPHICS_PIPELINE_DESC> {') + ';\n' + cut(text, 'template <> struct equal_to<MTL_GRAPHICS_PIPELINE_DESC> {') + ''';\n}
int main() {
  std::unordered_map<MTL_GRAPHICS_PIPELINE_DESC, int> m; IMTLD3D11BlendState b; IMTLD3D11StreamOutputLayout l[2]; int vs;
  auto get = [&](IMTLD3D11StreamOutputLayout *so) { MTL_GRAPHICS_PIPELINE_DESC d{}; d.VertexShader = &vs; d.BlendState = &b; d.SOLayout = so; return m.insert({d, (int)m.size()}).first->second; };
  int p[] = {get(nullptr), get(&l[0]), get(&l[1]), get(&l[0]), get(nullptr)};
  for (int i : p) printf("%d", i);
}
'''
r, out = run(MAIN)
check(out == '01210', f'no stream output, layout A, layout B, layout A, none: pipelines {out} (wanted 01210)')
r, out = run(MAIN, {'MADEIRA_DXMT_SO_PIPELINE_KEY': '0'})
check(out == '00000', 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
