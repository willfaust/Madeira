#!/usr/bin/env python3
"""dxmt-so-components: the real ExtractMTLStreamOutputElements (d3d11_input_layout.cpp): which output component each
stream-output entry writes, and where."""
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

text = (src / 'd3d11/d3d11_input_layout.cpp').read_text(encoding='utf-8')
elem = cut((src / 'd3d11/d3d11_input_layout.hpp').read_text(encoding='utf-8'), 'struct MTL_SHADER_STREAM_OUTPUT_ELEMENT_DESC {') + ';'
MAIN = ENV + '''
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <strings.h>
namespace env = dxmt::env;
#define ERR(...) ((void)0)
#define FAILED(x) ((x) < 0)
typedef int HRESULT; typedef unsigned UINT; typedef unsigned char BYTE;
enum { S_OK = 0, E_INVALIDARG = -2 };
struct D3D11_SO_DECLARATION_ENTRY { UINT Stream; const char *SemanticName; UINT SemanticIndex; BYTE StartComponent, ComponentCount, OutputSlot; };
struct D3D11_SIGNATURE_PARAMETER { const char *SemanticName; UINT SemanticIndex, Register; BYTE Mask; };
static const D3D11_SIGNATURE_PARAMETER sig[] = {{"SV_Position", 0, 0, 15}, {"TEXCOORD", 0, 1, 3}, {"TEXCOORD", 1, 1, 12}, {"NORMAL", 0, 2, 7}, {"FOG", 0, 2, 8}};
namespace microsoft { struct CSignatureParser { unsigned GetParameters(const D3D11_SIGNATURE_PARAMETER **p) { *p = sig; return 5; } }; }
static HRESULT DXBCGetOutputSignature(const void *, microsoft::CSignatureParser *) { return 0; }
struct MTLD3D11Device;
''' + elem + '\n' + cut(text, 'HRESULT ExtractMTLStreamOutputElements(') + '''
template <size_t N> void t(const D3D11_SO_DECLARATION_ENTRY (&e)[N]) {
  MTL_SHADER_STREAM_OUTPUT_ELEMENT_DESC o[64]; uint32_t n = 0;
  if (ExtractMTLStreamOutputElements(nullptr, nullptr, N, e, o, &n) < 0) { printf("refused\\n"); return; }
  for (unsigned i = 0; i < n; i++) if (o[i].Register == ~0u) printf("- "); else printf("o%u.%c@%u ", o[i].Register, "xyzw"[o[i].Component], o[i].Offset);
  printf("\\n");
}
int main() {
  t({{0, "SV_Position", 0, 0, 3, 0}, {0, "NORMAL", 0, 0, 3, 0}});
  t({{0, "TEXCOORD", 0, 0, 2, 0}, {0, "TEXCOORD", 1, 0, 2, 0}});
  t({{0, "SV_Position", 0, 1, 1, 0}, {0, "SV_Position", 0, 2, 2, 0}});
  t({{0, "SV_Position", 0, 3, 1, 0}, {0, "FOG", 0, 0, 1, 0}});
  t({{0, nullptr, 0, 0, 2, 0}, {0, "TEXCOORD", 1, 1, 1, 0}});
  t({{0, "SV_Position", 0, 2, 3, 0}});
  t({{0, "TEXCOORD", 1, 0, 4, 0}});
}
'''
r, out = run(MAIN)
want = ['o0.x@0 o0.y@4 o0.z@8 o2.x@12 o2.y@16 o2.z@20', 'o1.x@0 o1.y@4 o1.z@8 o1.w@12', 'o0.y@0 o0.z@4 o0.w@8', 'o0.w@0 o2.w@4', '- - o1.w@8', 'refused', 'o1.z@0 o1.w@4 - -']
labels = ['ordinary declaration', 'two float2 outputs in one register', 'start 1 count 1, start 2 count 2', 'start 3 count 1 and a scalar in .w', 'a gap, then the second half', 'past the end', 'more than the output has']
got = [g.strip() for g in out.split('\n')]
for g, x, l in zip(got, want, labels):
    check(g == x, f'{l}: {g} (wanted {x})')
check(len(got) == len(want), 'every case ran')
r, out = run(MAIN, {'MADEIRA_DXMT_SO_COMPONENTS': '0'})
check('o1.x@0 o1.y@4 o1.x@8 o1.y@12' in out, 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
