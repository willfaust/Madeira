#!/usr/bin/env python3
"""dxmt-uav-only-size: the real RSSetViewports and SwitchToRenderEncoder (d3d11_context_impl.cpp): the size of a pass
that has only UAVs."""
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


def without_emits(code):
    while 'EmitST(' in code:
        s = code.index('EmitST(')
        whole = cut(code[s:], 'EmitST(', '(', ')') + ';'
        code = code.replace(whole, 'pass_w = render_target_width; pass_h = render_target_height;' if 'render_target_width' in whole else '(void)0;', 1)
    return code


body = ''
if 'GetUAVOnlySize(uint32_t &width' in text:
    body += '  uint32_t uav_only_width_ = 0, uav_only_height_ = 0;\n  ' + cut(text, 'static bool\n  UAVOnlySizeFix() {') + '\n  ' + cut(text, 'void\n  GetUAVOnlySize(') + '\n'
body += '  ' + cut(text, 'RSSetViewports(UINT NumViewports, const D3D11_VIEWPORT *pViewports) override {').replace(' override', '').replace('RSSet', 'void RSSet') + '\n'
body += '  ' + without_emits(cut(text, 'bool\n  SwitchToRenderEncoder() {')) + '\n'
sc = text[text.index('      auto render_target_width = state_.OutputMerger.RenderTargetWidth == 0'):]
body += '  void scissor() {\n' + sc[:sc.index('      auto scissors =')] + '    sc_w = render_target_width; sc_h = render_target_height;\n  }\n'
MAIN = ENV + '''
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <vector>
namespace env = dxmt::env;
#define ERR(...) ((void)0)
#define DEBUG(...) ((void)0)
#define D3D11_ASSERT(x) ((void)0)
#define unlikely(x) (x)
#define D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION 16384
typedef unsigned UINT;
struct D3D11_VIEWPORT { float TopLeftX, TopLeftY, Width, Height, MinDepth, MaxDepth; };
enum WMTPixelFormat { WMTPixelFormatInvalid };
enum class CommandBufferState { Idle, RenderEncoderActive, RenderPipelineReady, TessellationRenderPipelineReady, GeometryRenderPipelineReady };
enum class DirtyState { Viewport, Scissors, BlendFactorAndStencilRef, RasterizerState, DepthStencilState };
enum PipelineStage { Vertex, Pixel, Geometry, Hull, Domain };
struct Texture {}; template <typename T> struct Rc { Rc() {} Rc(int) {} };
struct Desc { unsigned DepthPlane; };
struct View { int texture() { return 0; } uint64_t viewId() { return 0; } Desc description() { return {}; } WMTPixelFormat pixelFormat() { return WMTPixelFormatInvalid; } unsigned readonlyFlags() { return 0; } };
struct Set { bool b = false; void set_dirty() {} bool any_bound() { return b; } };
struct StageS { Set ConstantBuffers, SRVs, Samplers; };
struct IMTLD3D11RasterizerState { bool IsScissorEnabled() { return false; } unsigned UAVOnlySampleCount() { return 1; } };
struct Dirty { template <typename... T> void set(T...) {} };
struct Ctx {
  using mutex_t = std::mutex; std::mutex mutex; Dirty dirty_state; uint64_t *allocated_encoder_argbuf_size_;
  uint32_t pass_w = 0, pass_h = 0, sc_w = 0, sc_h = 0; int ended = 0;
  IMTLD3D11RasterizerState rs, *default_rasterizer_state = &rs;
  CommandBufferState cmdbuf_state = CommandBufferState::Idle, previous_render_pipeline_state = CommandBufferState::Idle;
  struct { StageS ShaderStages[5]; struct { Set VertexBuffers; } InputAssembler; struct { Set Targets; } StreamOutput;
    struct { Set UAVs; unsigned ArrayLength = 0, NumRTVs = 0, RenderTargetWidth = 0, RenderTargetHeight = 0, SampleCount = 1; View *RTVs[8] = {}, *DSV = nullptr; } OutputMerger;
    struct { unsigned NumViewports = 0; D3D11_VIEWPORT viewports[16]; IMTLD3D11RasterizerState *RasterizerState = nullptr; } Rasterizer; } state_;
  template <typename T> std::vector<T> AllocateCommandData(size_t n) { return std::vector<T>(n); }
  bool InvalidateCurrentPass(bool = false) { if (cmdbuf_state != CommandBufferState::Idle) ended++; cmdbuf_state = CommandBufferState::Idle; return false; }
''' + body + '''
  bool draw(std::initializer_list<D3D11_VIEWPORT> v) {
    RSSetViewports(v.size(), v.begin());
    bool r = SwitchToRenderEncoder(); if (r) { cmdbuf_state = CommandBufferState::RenderPipelineReady; scissor(); }
    printf("%d %ux%u scissor %ux%u ended %d\\n", r, pass_w, pass_h, sc_w, sc_h, ended); return r;
  }
};
int main() {
  Ctx c; c.state_.OutputMerger.UAVs.b = true;
  c.draw({{0, 0, 64, 64, 0, 1}});
  c.draw({{0, 0, 256, 256, 0, 1}});               // larger: another pass
  c.draw({{0, 0, 128, 32, 0, 1}});                // smaller: the same pass
  c.InvalidateCurrentPass(); c.ended = 0;
  c.draw({{100, 50, 64, 64, 0, 1}});              // not at 0,0
  c.InvalidateCurrentPass(); c.ended = 0;
  c.draw({{0, 0, 32, 32, 0, 1}, {0, 0, 512, 16, 0, 1}});
  c.InvalidateCurrentPass(); c.ended = 0;
  c.draw({{0, 0, 0, 0, 0, 1}});
  c.state_.OutputMerger.UAVs.b = false; View rt; c.state_.OutputMerger.RTVs[0] = &rt; c.state_.OutputMerger.NumRTVs = 1;
  c.state_.OutputMerger.RenderTargetWidth = c.state_.OutputMerger.RenderTargetHeight = 800;
  c.draw({{0, 0, 80, 80, 0, 1}}); c.draw({{0, 0, 9000, 9000, 0, 1}});   // with a render target nothing changes
}
'''
r, out = run(MAIN)
want = ['1 64x64 scissor 64x64 ended 0', '1 256x256 scissor 256x256 ended 1', '1 256x256 scissor 256x256 ended 1', '1 164x114 scissor 164x114 ended 0',
        '1 512x32 scissor 512x32 ended 0', '0 512x32 scissor 512x32 ended 0', '1 800x800 scissor 800x800 ended 0', '1 800x800 scissor 800x800 ended 0']
labels = ['first viewport', 'a larger one starts another pass', 'a smaller one does not', 'a viewport away from the corner', 'two viewports', 'an empty one draws nothing', 'with a render target', 'with a render target, larger']
got = out.split('\n')
for g, x, l in zip(got, want, labels):
    check(g == x, f'{l}: {g} (wanted {x})')
check(len(got) == len(want), 'every case ran')
r, out = run(MAIN, {'MADEIRA_DXMT_UAV_ONLY_SIZE': '0'})
check(out.split('\n')[1].startswith('1 64x64 ') and '1 64x64' in out.split('\n')[3], 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
