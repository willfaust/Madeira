#!/usr/bin/env python3
"""dxmt-vis-merge: occlusion query results when DXMT joins two render passes into one. Uses the real
VisibilityResultOffsetBumpState and VisibilityResultQuery (dxmt_occlusion_query.hpp) and the real
bumpVisibilityResultOffset() (dxmt_context.cpp); the passes, the join and Metal's counting are played here."""
import os, pathlib, re, shutil, subprocess, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dxmt_patched
src = dxmt_patched.root() / 'dxmt/src/dxmt'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


header = (src / 'dxmt_occlusion_query.hpp').read_text(encoding='utf-8')
context = (src / 'dxmt_context.cpp').read_text(encoding='utf-8')
classes = header[header.index('class VisibilityResultOffsetBumpState'):header.index('class VisibilityResultReadback')]
queries = context[context.index('void\nArgumentEncodingContext::beginVisibilityResultQuery('):context.index('FrameStatistics&\nArgumentEncodingContext::currentFrameStatistics')]
end_call = re.search(r'vro_state_\.endEncoder\(.*?\);', context).group(0)
switch = context[context.index('static bool\nvisMergeOn() {'):] if 'visMergeOn() {' in context else ''
switch = switch[:switch.index('\n}\n') + 3] if switch else ''

CODE = r'''
#include <atomic>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <string>
#include <vector>
namespace env { std::string getEnvVar(const char *n) { auto v = getenv(n); return v ? v : ""; } }
''' + classes + switch + r'''
template <typename T> using Rc = T *;
enum { WMTRenderCommandSetVisibilityMode = 1, WMTVisibilityResultModeDisabled = 0, WMTVisibilityResultModeCounting = 2 };
struct wmtcmd_render_setvisibilitymode { int type = 0; int mode = 0; uint64_t offset = 0; unsigned samples = 0; };
struct Pass { bool use_visibility_result = false, madeira_vis_off_first = false; std::vector<wmtcmd_render_setvisibilitymode> cmds; };
struct ArgumentEncodingContext {
  uint64_t seq_id_ = 1; unsigned active_visibility_query_count_ = 0;
  VisibilityResultOffsetBumpState vro_state_; std::vector<Rc<VisibilityResultQuery>> pending_queries_;
  std::vector<Pass> passes;
  Pass *currentRenderEncoder() { return &passes.back(); }
  template <typename T> T &encodeRenderCommand() { passes.back().cmds.emplace_back(); return passes.back().cmds.back(); }
  void beginVisibilityResultQuery(Rc<VisibilityResultQuery> &&query);
  void endVisibilityResultQuery(Rc<VisibilityResultQuery> &&query);
  void bumpVisibilityResultOffset();
  void startPass() { passes.emplace_back(); vro_state_.beginEncoder(); }
  void endPass() { ''' + end_call + r''' }
  void draw(unsigned samples) { bumpVisibilityResultOffset(); encodeRenderCommand<wmtcmd_render_setvisibilitymode>().samples = samples; }
};
''' + queries + r'''
/* Metal: counting is off when an encoder starts, a mode stays until the next one is set */
static std::vector<uint64_t> play(ArgumentEncodingContext &c, uint64_t slots, const std::vector<bool> &joined) {
  std::vector<uint64_t> heap(slots); bool counting = false; uint64_t at = 0;
  for (size_t p = 0; p < c.passes.size(); p++) {
    if (!p || !joined[p]) counting = false;
    for (auto &x : c.passes[p].cmds) {
      if (x.type) { counting = x.mode == WMTVisibilityResultModeCounting; at = x.offset >> 3; }
      else if (counting) heap.at(at) += x.samples;
    }
  }
  return heap;
}
static bool simple(bool join) {
  ArgumentEncodingContext c; VisibilityResultQuery q; uint64_t v = 0;
  c.startPass(); c.beginVisibilityResultQuery(&q); c.draw(5); c.endPass();
  c.endVisibilityResultQuery(&q);
  c.startPass(); c.draw(1000); c.endPass();
  uint64_t n = c.vro_state_.reset(); auto heap = play(c, n, {false, join});
  q.issue(1, heap.data(), n);
  if (!q.getValue(&v)) return false;
  printf("%s: %llu of 5\n", join ? "joined" : "apart", (unsigned long long)v);
  return v == 5;
}
int main() {
  bool apart = simple(false), joined = simple(true);
  std::mt19937 r(7); int wrong = 0, runs = 4000;
  for (int i = 0; i < runs; i++) {
    ArgumentEncodingContext c; VisibilityResultQuery q[3]; bool open[3] = {}, done[3] = {}; uint64_t want[3] = {};
    std::vector<bool> join;
    auto toggle = [&] {
      if (r() % 3) return;
      int k = r() % 3;
      if (open[k]) { c.endVisibilityResultQuery(&q[k]); open[k] = false; done[k] = true; }
      else if (!done[k]) { c.beginVisibilityResultQuery(&q[k]); open[k] = true; }
    };
    for (int p = 2 + r() % 6; p; p--) {
      toggle(); join.push_back(r() % 2); c.startPass();
      for (int d = r() % 4; d; d--) { toggle(); unsigned s = 1 + r() % 100; c.draw(s); for (int k = 0; k < 3; k++) want[k] += open[k] ? s : 0; }
      toggle(); c.endPass();
    }
    for (int k = 0; k < 3; k++) if (open[k]) { c.endVisibilityResultQuery(&q[k]); done[k] = true; }
    uint64_t n = c.vro_state_.reset(); auto heap = play(c, n, join); bool ok = true;
    for (int k = 0; k < 3; k++) if (done[k]) { uint64_t v = 0; q[k].issue(1, heap.data(), n); ok &= q[k].getValue(&v) && v == want[k]; }
    wrong += !ok;
  }
  printf("random runs with a wrong count: %d of %d\n", wrong, runs);
  return (apart ? 0 : 1) | (joined ? 0 : 2) | (wrong ? 4 : 0);
}
'''
cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not cxx:
    sys.exit('SKIP: no C++ compiler')
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 'm.cpp').write_text(CODE)
    b = subprocess.run([cxx, '-std=c++20', '-w', '-O1', str(d / 'm.cpp'), '-o', str(d / 'm')], capture_output=True, text=True)
    if b.returncode:
        print(b.stderr[-3000:])
        sys.exit('FAIL: the cut-out source builds on the host')
    env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXMT_VIS_MERGE'}
    on = subprocess.run([str(d / 'm')], env=env, capture_output=True, text=True, timeout=60)
    print(on.stdout + on.stderr[-500:], end='')
    check(on.returncode == 0, 'a query counts only its own draws, whether passes are joined or not')
    off = subprocess.run([str(d / 'm')], env={**env, 'MADEIRA_DXMT_VIS_MERGE': '0'}, capture_output=True, text=True, timeout=60)
    check(off.returncode == 6, 'env.MADEIRA_DXMT_VIS_MERGE = 0 gives the old counting back (wrong only when passes are joined)')
sys.exit(1 if failures else 0)
