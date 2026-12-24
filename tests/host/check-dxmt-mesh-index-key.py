#!/usr/bin/env python3
"""dxmt-mesh-index-key: the real FinalizeGeometryRenderPipeline and FinalizeTessellationRenderPipeline
(d3d11_context_impl.cpp): the pipeline that reads the index buffer must be the one for this draw."""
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
        code = code.replace(cut(code[s:], 'EmitST(', '(', ')') + ';', '(void)0;', 1)
    return code


T = 'template <bool IndexedDraw>\n  '
body = cut(text, 'void\n  InvalidateRenderPipeline() {') + '\n'
if 'CheckMeshIndexFormat() {' in text:
    body += '  SM50_INDEX_BUFFER_FORMAT mesh_index_format_ = SM50_INDEX_BUFFER_FORMAT_NONE;\n  ' + cut(text, T + 'void\n  CheckMeshIndexFormat() {') + '\n'
for k in ('Tessellation', 'Geometry'):
    body += without_emits(cut(text, T + f'DrawCallStatus\n  Finalize{k}RenderPipeline() {{')) + '\n'
MAIN = ENV + '''
#include <cstdio>
#include <utility>
namespace env = dxmt::env;
#define FAILED(x) ((x) < 0)
enum SM50_INDEX_BUFFER_FORMAT { SM50_INDEX_BUFFER_FORMAT_NONE, SM50_INDEX_BUFFER_FORMAT_UINT16, SM50_INDEX_BUFFER_FORMAT_UINT32 };
enum { DXGI_FORMAT_R32_UINT = 42, DXGI_FORMAT_R16_UINT = 57, MTL_TESSELLATOR_OUTPUT_LINE = 1, MTL_TESSELLATOR_OUTPUT_POINT, MTL_TESSELLATOR_OUTPUT_TRIANGLE_CW };
enum class CommandBufferState { Idle, RenderEncoderActive, RenderPipelineReady, TessellationRenderPipelineReady, GeometryRenderPipelineReady };
enum class DrawCallStatus { Invalid, Ordinary, Tessellation, Geometry };
enum PipelineStage { Vertex, Pixel, Geometry, Hull, Domain };
struct Refl { struct { int OutputPrimitive = MTL_TESSELLATOR_OUTPUT_TRIANGLE_CW; } Tessellator; struct { unsigned GSPassThrough = 0; } GeometryShader; };
struct Sh { Refl r; Refl &reflection() { return r; } };
struct Dirty { void set_dirty() {} };
struct StageS { bool Shader = true; Dirty ConstantBuffers, SRVs, Samplers; };
struct MTL_GRAPHICS_PIPELINE_DESC { SM50_INDEX_BUFFER_FORMAT IndexBufferFormat; };
struct MTLCompiledTessellationMeshPipeline {}; struct MTLCompiledGeometryPipeline {};
static bool dxmt_no_mesh_draws() { return false; }
static SM50_INDEX_BUFFER_FORMAT bound; static int made;
struct Dev { int CreateTessellationMeshPipeline(MTL_GRAPHICS_PIPELINE_DESC *d, void *) { bound = d->IndexBufferFormat; made++; return 0; }
             int CreateGeometryPipeline(MTL_GRAPHICS_PIPELINE_DESC *d, void *) { bound = d->IndexBufferFormat; made++; return 0; } };
struct Ctx {
  using CommandBufferState = ::CommandBufferState;
  CommandBufferState cmdbuf_state = CommandBufferState::Idle, previous_render_pipeline_state = CommandBufferState::Idle;
  Dev d, *device = &d; Sh sh;
  struct { StageS ShaderStages[5]; struct { int IndexBufferFormat = DXGI_FORMAT_R16_UINT; Dirty VertexBuffers; } InputAssembler; } state_;
  template <PipelineStage> Sh *GetManagedShader() { return &sh; }
  bool SwitchToRenderEncoder() { if (cmdbuf_state == CommandBufferState::Idle) cmdbuf_state = CommandBufferState::RenderEncoderActive; return true; }
  template <bool I> void InitializeGraphicsPipelineDesc(MTL_GRAPHICS_PIPELINE_DESC &D) {
    D.IndexBufferFormat = !I ? SM50_INDEX_BUFFER_FORMAT_NONE : state_.InputAssembler.IndexBufferFormat == DXGI_FORMAT_R32_UINT ? SM50_INDEX_BUFFER_FORMAT_UINT32 : SM50_INDEX_BUFFER_FORMAT_UINT16; }
  ''' + body + '''
};
template <bool T> void go() {
  Ctx c; made = 0;
  auto draw = [&](bool indexed, int fmt) {
    c.state_.InputAssembler.IndexBufferFormat = fmt;
    if constexpr (T) indexed ? c.FinalizeTessellationRenderPipeline<true>() : c.FinalizeTessellationRenderPipeline<false>();
    else indexed ? c.FinalizeGeometryRenderPipeline<true>() : c.FinalizeGeometryRenderPipeline<false>();
    printf("%d", bound);
  };
  draw(true, DXGI_FORMAT_R16_UINT); draw(true, DXGI_FORMAT_R16_UINT); draw(true, DXGI_FORMAT_R32_UINT); draw(false, DXGI_FORMAT_R32_UINT);
  draw(true, DXGI_FORMAT_R32_UINT); draw(true, DXGI_FORMAT_R16_UINT);
  printf(" made %d\\n", made);
}
int main() { go<false>(); go<true>(); }
'''
r, out = run(MAIN)
got = out.split('\n')
for k, g in zip(('geometry', 'tessellation'), got):
    check(g == '112021 made 5', f'{k}: 16-bit, 16-bit, 32-bit, not indexed, 32-bit, 16-bit draws use the pipelines {g} (wanted 112021 made 5)')
check(len(got) == 2, 'both ran')
r, out = run(MAIN, {'MADEIRA_DXMT_MESH_INDEX_KEY': '0'})
check(out == '111111 made 1\n111111 made 1', 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
