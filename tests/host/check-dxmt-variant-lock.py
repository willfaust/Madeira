#!/usr/bin/env python3
"""dxmt-variant-lock: the real CachedSM50Shader::get_shader called from two pipeline maps (two locks) at once."""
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

text = (src / 'd3d11/d3d11_pipeline_cache.cpp').read_text(encoding='utf-8')
fn = cut(text, 'virtual CompiledShader *get_shader(ShaderVariant variant) {')
MAIN = ENV + '''
#include <atomic>
#include <chrono>
#include <cstdio>
#include <map>
#include <memory>
#include <mutex>
#include <thread>
#include <variant>
namespace dxmt { using mutex = std::mutex; }
using namespace dxmt;
struct V { int x; bool operator<(const V &o) const { return x < o.x; } };
using ShaderVariant = std::variant<V>;
struct CompiledShader { int x; };
static std::atomic<int> inside{0}, overlap{0}, submitted{0};
struct Map : std::map<ShaderVariant, std::unique_ptr<CompiledShader>> {
  auto insert(std::pair<ShaderVariant, std::unique_ptr<CompiledShader>> v) {
    if (++inside > 1) overlap = 1;
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    static std::mutex m; std::lock_guard<std::mutex> l(m);   // keeps the stand-in itself alive
    auto r = std::map<ShaderVariant, std::unique_ptr<CompiledShader>>::insert(std::move(v));
    --inside;
    return r;
  }
};
struct Sched { void submit(CompiledShader *) { submitted++; } };
struct Cache { void *device = nullptr; Sched scheduler_; };
struct S {
  Cache *cache; Map variants; dxmt::mutex variants_mutex_;
  std::unique_ptr<CompiledShader> CreateVariantShader(void *, S *, V v) const { return std::make_unique<CompiledShader>(CompiledShader{v.x}); }
  virtual ~S() {}
''' + fn.replace('[=, this]', '[=, this]') + '''
};
int main() {
  Cache c; S s; s.cache = &c;
  std::mutex map_a, map_b;     // the lock of the ordinary and of the geometry pipelines
  auto w = [&](std::mutex &m) { for (int i = 0; i < 40; i++) { std::lock_guard<std::mutex> l(m); s.get_shader(V{i}); } };
  std::thread a([&] { w(map_a); }), b([&] { w(map_b); });
  a.join(); b.join();
  printf("overlap %d submitted %d", overlap.load(), submitted.load());
}
'''
r, out = run(MAIN)
check(r == 0 and out == 'overlap 0 submitted 40', f'two pipeline locks, one shader: one thread at a time in its map ({out})')
r, out = run(MAIN, {'MADEIRA_DXMT_VARIANT_LOCK': '0'})
check(out.startswith('overlap 1'), 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
