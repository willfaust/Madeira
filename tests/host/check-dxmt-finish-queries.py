#!/usr/bin/env python3
"""dxmt-finish-queries: the real part of FinishCommandList (d3d11_context_def.cpp) that ends the occlusion queries the game
left open, with a checked std::unordered_map."""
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

text = (src / 'd3d11/d3d11_context_def.cpp').read_text(encoding='utf-8')
fn = text[text.index('  FinishCommandList(BOOL RestoreDeferredContextState'):]
part = fn[fn.index('    promote_flush = false;') + len('    promote_flush = false;'):fn.index('    ctx_state.building_visibility_queries.clear();')]
end = text[text.index('  End(ID3D11Asynchronous *pAsync) override {'):]
check('ctx_state.building_visibility_queries.erase(building_query);' in end[:end.index('GetData(')], 'End() takes the query out of the map')
MAIN = ENV + '''
#include <cstdio>
#include <memory>
#include <unordered_map>
namespace env = dxmt::env;
struct MTLD3D11OcclusionQuery {};
template <typename T> struct Com { std::shared_ptr<T> p; T *ptr() const { return p.get(); } };
struct S {
  struct { std::unordered_map<void *, std::pair<Com<MTLD3D11OcclusionQuery>, uint32_t>> building_visibility_queries; } ctx_state;
  int ended = 0;
  void End(MTLD3D11OcclusionQuery *q) {
    auto i = ctx_state.building_visibility_queries.find(q);
    if (i == ctx_state.building_visibility_queries.end()) return;
    ended++; ctx_state.building_visibility_queries.erase(i);
  }
  void finish() {
''' + part + '''
  }
};
int main(int, char **) {
  for (int n : {0, 1, 5}) {
    S s;
    for (int i = 0; i < n; i++) { Com<MTLD3D11OcclusionQuery> q{std::make_shared<MTLD3D11OcclusionQuery>()}; s.ctx_state.building_visibility_queries[q.ptr()] = {q, 0}; }
    s.finish(); printf("%d ", s.ended); fflush(stdout);
  }
}
'''
r, out = run(MAIN, flags=('-D_GLIBCXX_DEBUG',))
check((r, out) == (0, '0 1 5'), f'0, 1 and 5 open queries: all ended, no use of a removed entry (exit {r}, {out})')
r, out = run(MAIN, {'MADEIRA_DXMT_FINISH_QUERIES': '0'}, flags=('-D_GLIBCXX_DEBUG',))
check(r != 0, 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
