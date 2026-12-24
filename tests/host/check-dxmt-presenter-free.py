#!/usr/bin/env python3
"""dxmt-presenter-free: DXMT's real Presenter class (dxmt/src/dxmt/dxmt_presenter.hpp) with its real reference counter.
Metal is replaced by counters. A swapchain that goes away must free its Presenter, but not while a present still
waits. Run from anywhere."""
import os, pathlib, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
root = dxmt_patched.root()
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


STUB = {
    'winemetal.h': '''#pragma once
#include <cstdint>
enum WMTPixelFormat { WMTPixelFormatInvalid };
enum WMTColorSpace { WMTColorSpaceSRGB };
struct WMTLayerProps { int x; };
struct WMTHDRMetadata { int x; };
struct WMTEDRValue { float a, b; };
''',
    'Metal.hpp': '''#pragma once
#include <array>
#include <functional>
namespace WMT {
struct Device {}; struct MetalLayer {}; struct MetalDrawable {}; struct CommandBuffer {}; struct RenderCommandEncoder {};
struct Texture {}; struct RenderPipelineState {};
inline int released = 0;
template <typename T> struct Reference { ~Reference() { released++; } };
}
''',
    'dxmt_command.hpp': '#pragma once\nnamespace dxmt { struct InternalCommandLibrary {}; }\n',
    'util_cpu_fence.hpp': '''#pragma once
#include <cstdint>
namespace dxmt {
inline uint64_t signalled = 0;
inline int fences = 0;
struct CpuFence { CpuFence(uint64_t) { fences++; } ~CpuFence() { fences--; } void signal(uint64_t v) { signalled = v; } };
}
''',
    'util_env.hpp': '''#pragma once
#include <cstdlib>
#include <string>
namespace dxmt::env { inline std::string getEnvVar(const char *n) { auto v = getenv(n); return v ? v : ""; } }
''',
}
MAIN = r'''
#include "Metal.hpp"
#include "rc/util_rc_ptr.hpp"
#include "dxmt_presenter.hpp"
#include <cstdio>
#include <optional>
namespace dxmt {
Presenter::Presenter(WMT::Device d, WMT::MetalLayer l, InternalCommandLibrary &lib, float, uint8_t) : device_(d), layer_(l), lib_(lib) {}
Presenter::PresentState Presenter::synchronizeLayerProperties() { return {{}, ++frame_requested_, this}; }
}
int main() {
  using namespace dxmt;
  InternalCommandLibrary lib;
  auto chain = Rc<Presenter>(new Presenter({}, {}, lib, 1.0f, 1));
  std::optional<Presenter::PresentState> waiting(chain->synchronizeLayerProperties());
  chain = nullptr;                      /* the swapchain goes away while a present waits */
  printf("%d ", fences);
  waiting.reset();                      /* that present is done */
  printf("%d %d %d\n", (int)signalled, fences, WMT::released);
}
'''

cxx = shutil.which('g++') or shutil.which('clang++')
if not cxx:
    print('SKIP: no C++ compiler')
    sys.exit(0)
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    shutil.copy(root / 'dxmt/src/dxmt/dxmt_presenter.hpp', d)
    for n, t in STUB.items():
        (d / n).write_text(t)
    (d / 'main.cpp').write_text(MAIN)
    for extra in (['-fsanitize=address'], []):   # without the ASan library: the plain test
        r = subprocess.run([cxx, '-std=c++20', '-g', *extra, '-I', str(d), '-I', str(root / 'dxmt/src/util'),
                            str(d / 'main.cpp'), '-o', str(d / 't')], capture_output=True, text=True)
        if r.returncode == 0:
            break
    if r.returncode:
        print(r.stderr[-3000:])
        sys.exit('FAIL: does not compile')

    def run(value=None):
        e = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXMT_PRESENTER_FREE'}
        e['ASAN_OPTIONS'] = 'detect_leaks=0'
        if value is not None:
            e['MADEIRA_DXMT_PRESENTER_FREE'] = value
        p = subprocess.run([str(d / 't')], capture_output=True, text=True, env=e)
        print('  ', repr(value), p.stdout.strip(), p.stderr[:600])
        return p.returncode, p.stdout.split()

    code, out = run('1')
    check(code == 0 and out[:2] == ['1', '1'], 'the Presenter lives until the waiting present has signalled it')
    check(out[2:] == ['0', '3'], 'then it is freed, with its texture and both present pipelines')
    source = (root / 'dxmt/src/dxmt/dxmt_presenter.hpp').read_text()
    code, out = run()
    check('MADEIRA_DXMT_PRESENTER_FREE' in source and code == 0 and out == ['1', '1', '1', '0'],
          'MADEIRA_DXMT_PRESENTER_FREE not set: as before')
print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
