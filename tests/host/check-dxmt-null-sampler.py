#!/usr/bin/env python3
"""dxmt-null-sampler: the sampler a shader reads when the game bound none (the real lines of the ArgumentEncodingContext
constructor, dxmt_context.cpp) is the default sampler of Direct3D."""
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

text = (src / 'dxmt/dxmt_context.cpp').read_text(encoding='utf-8')
begin = text.index('  dummy_sampler_info_.support_argument_buffers = true;')
part = text[begin:text.index('  dummy_sampler_ = device.newSamplerState(dummy_sampler_info_);')]
check('encoded_buffer[arg.StructurePtrOffset] = dummy_sampler_info_.gpu_resource_id;' in text, 'a slot without a sampler gets it')
MAIN = ENV + '''
#include <cfloat>
#include <cstdio>
namespace env = dxmt::env;
enum { WMTSamplerBorderColorTransparentBlack, WMTCompareFunctionNever, WMTSamplerAddressModeClampToEdge, WMTSamplerMinMagFilterNearest = 0, WMTSamplerMinMagFilterLinear = 1,
       WMTSamplerMipFilterNotMipmapped = 0, WMTSamplerMipFilterNearest = 1, WMTSamplerMipFilterLinear = 2 };
struct { bool support_argument_buffers; int border_color, compare_function; bool normalized_coords; int r_address_mode, s_address_mode, t_address_mode, min_filter, mag_filter, mip_filter;
  float lod_min_clamp, lod_max_clamp; int max_anisotroy; bool lod_average; } dummy_sampler_info_;
int main() {
''' + part + '''
  auto &i = dummy_sampler_info_;
  printf("min %d mag %d mip %d clamp %d lod %d..%s", i.min_filter, i.mag_filter, i.mip_filter, i.r_address_mode == 2 && i.s_address_mode == 2 && i.t_address_mode == 2, (int)i.lod_min_clamp, i.lod_max_clamp > 1000 ? "all" : "few");
}
'''
r, out = run(MAIN)
check(out == 'min 1 mag 1 mip 2 clamp 1 lod 0..all', f'linear, linear, linear, clamp, every level: {out}')
r, out = run(MAIN, {'MADEIRA_DXMT_NULL_SAMPLER': '0'})
check(out == 'min 0 mag 0 mip 0 clamp 1 lod 0..all', 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
