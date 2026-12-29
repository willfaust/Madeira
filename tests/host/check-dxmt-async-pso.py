#!/usr/bin/env python3
"""dxmt-async-pso (env.MADEIRA_DXMT_ASYNC_PSO = 1): a Direct3D 11 frame does not stand still for a pipeline that is
still being built.

Runs the shipped code of d3d11_context_impl.cpp (the three helpers and the encode step of an ordinary draw) against a
pipeline that takes 400 ms to build. Off: the step waits, as always. On: a plain scene draw goes on at once with an
empty pipeline and gets the real one once it is ready; everything else still waits. Then winemetal's side in text.
"""
from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
impl = (root / 'dxmt/src/d3d11/d3d11_context_impl.cpp').read_text().replace('\r\n', '\n')
unix = (root / 'dxmt/src/winemetal/unix/winemetal_unix.c').read_text().replace('\r\n', '\n')
ok = True


def check(what, cond):
    global ok
    print(('ok   ' if cond else 'FAIL ') + what)
    ok &= bool(cond)


if 'MADEIRA_DXMT_ASYNC_PSO' not in impl:
    sys.exit('FAIL the fix is not in d3d11_context_impl.cpp')

helpers = impl[impl.index('static bool\nMadeiraNilPsoSkip()'):]
helpers = helpers[:re.search(r'  sum = longest = 0;\n  count = 0;\n\}\n', helpers).end()]
start = impl.index('EmitST([pso = std::move(pipeline), plain_scene_draw, wait_kind]')
step = impl[impl.index('[pso = ', start):impl.index('\n    });', start) + len('\n    }')]

HARNESS = r'''
#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#define WARN(...) say(__VA_ARGS__)
template <class... A> void say(A... a) { std::ostringstream s; (s << ... << a); puts(s.str().c_str()); }
namespace dxmt { using mutex = std::mutex; }
namespace str { template <class... A> std::string format(A... a) { std::ostringstream s; (s << ... << a); return s.str(); } }
namespace env { std::string getEnvVar(const char *n) { const char *e = getenv(n); return e ? e : ""; } }
struct State { int id = 0; explicit operator bool() const { return id; } bool operator!() const { return !id; } };
struct MTL_COMPILED_GRAPHICS_PIPELINE { State PipelineState; };
struct wmtcmd_render_setpso { int type; State pso{-1}; };
enum { WMTRenderCommandSetPSO };
struct Pipe {
  std::atomic_bool ready{false};
  bool GetIsDone() { return ready; }
  void SetIsDone() { ready = true; ready.notify_all(); }
  void GetPipeline(MTL_COMPILED_GRAPHICS_PIPELINE *p) { ready.wait(false); p->PipelineState.id = 7; }
};
struct Encoder { uint32_t render_target_width; State last_pso; bool last_pso_nil = false; };
struct ArgumentEncodingContext {
  Encoder e; wmtcmd_render_setpso cmd; int sent = 0;
  Encoder *currentRenderEncoder() { return &e; }
  template <class T> T &encodeRenderCommand() { sent++; return cmd; }
};
@HELPERS@
template <class P> auto step(P pipeline, bool plain_scene_draw) {
  const unsigned wait_kind = plain_scene_draw ? kPsoScene : kPsoNoDepth;
  return @STEP@; }
int main(int argc, char **argv) {
  bool plain = atoi(argv[1]); unsigned width = atoi(argv[2]);
  Pipe p; ArgumentEncodingContext enc{{width}};
  auto draw = step(&p, plain);
  std::thread worker([&] { std::this_thread::sleep_for(std::chrono::milliseconds(400)); p.SetIsDone(); });
  auto t0 = std::chrono::steady_clock::now();
  draw(enc);
  long ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
  printf("first ms=%s pso=%d nil=%d sent=%d\n", ms >= 300 ? "waited" : ms < 100 ? "at-once" : "?", enc.cmd.pso.id, enc.e.last_pso_nil, enc.sent);
  worker.join();
  draw(enc);
  printf("second pso=%d nil=%d last=%d\n", enc.cmd.pso.id, enc.e.last_pso_nil, enc.e.last_pso.id);
}
'''
with tempfile.TemporaryDirectory() as d:
    src = Path(d) / 'a.cpp'
    src.write_text(HARNESS.replace('@HELPERS@', helpers).replace('@STEP@', step))
    subprocess.run([os.environ.get('HOST_CXX', 'c++'), '-std=c++20', '-O1', '-pthread', src, '-o', Path(d) / 'a'], check=True)

    def run(plain, width, switch=None):
        e = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DXMT_ASYNC_PSO'}
        if switch is not None:
            e['MADEIRA_DXMT_ASYNC_PSO'] = switch
        return subprocess.run([Path(d) / 'a', plain, width], env=e, capture_output=True, text=True, check=True).stdout

    waits = 'first ms=waited pso=7 nil=0 sent=1'
    later = 'second pso=7 nil=0 last=7'
    for name, switch in (('unset', None), ('0', '0')):
        o = run('1', '1408', switch)
        check(f'switch {name}: the frame waits and draws with the real pipeline, as before', waits in o and later in o)
        check(f'switch {name}: the wait is named in the log', '[pso-wait] frames stood still ' in o and 'ASYNC_PSO = 0)' in o)
    o = run('1', '1408', '1')
    check('switch 1: the frame goes on at once with an empty pipeline', 'first ms=at-once pso=0 nil=1 sent=1' in o)
    check('switch 1: the next use gets the real pipeline', later in o)
    check('switch 1: the log counts it', '[async-pso] left out 1 pipeline use(s)' in o and '[pso-wait]' not in o)
    o = run('0', '1408', '1')
    check('switch 1: a draw that is not a plain scene draw still waits', waits in o)
    check('its wait is named by kind', re.search(r'ASYNC_PSO = 1\): no-depth 1x \d+ ms$', o, re.M))
    o = run('1', '256', '1')
    check('switch 1: a small target still waits', waits in o)
    check('a small target is named', re.search(r'ASYNC_PSO = 1\): small-target 1x \d+ ms$', o, re.M))
    check('switch 0: a scene draw is named', re.search(r'ASYNC_PSO = 0\): scene 1x \d+ ms$', run('1', '1408', '0'), re.M))

plain = impl[impl.index('const bool plain_scene_draw ='):start]
for what, text in (('a colour target', 'NumColorAttachments'), ('a pixel shader', 'pipelineDesc.PixelShader &&'),
                   ('no stream output', '!pipelineDesc.SOLayout'), ('a depth target', 'DepthStencilFormat != WMTPixelFormatInvalid'),
                   ('no UAV write in the vertex shader', '!writes_uav(pipelineDesc.VertexShader)'),
                   ('no UAV write in the pixel shader', '!writes_uav(pipelineDesc.PixelShader)')):
    check('a plain scene draw needs ' + what, text in plain)
check('only the ordinary draw can be left out; the other three kinds wait', impl.count('MadeiraAsyncPsoSkip(pso') == 1
      and impl.count('MadeiraWaitPipeline(pso, &') == 4)
check('each other kind names itself', all(impl.count(k + ')') == 1 for k in ('Pipeline, kPsoTessellation', 'Pipeline, kPsoGeometry', 'Pipeline, kPsoCompute')))

check('winemetal leaves out the draws after the empty render pipeline',
      re.search(r'wmt_nil_pso_note\(0\);\s+if \(wmt_nil_pso_skip_on\(\) \|\| wmt_async_pso_on\(\)\) \{\s+nil_pso = YES;', unix))
check('winemetal: compute is not touched', re.search(r'wmt_nil_pso_note\(1\);\s+if \(wmt_nil_pso_skip_on\(\)\) \{', unix))
check('winemetal: on only at exactly 1', '''getenv("MADEIRA_DXMT_ASYNC_PSO");
    int v = e && e[0] == '1' && e[1] == '\\0';''' in unix)
sys.exit(0 if ok else 1)
