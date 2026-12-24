#!/usr/bin/env python3
"""dxmt-cb-full-range: the real SetConstantBuffer (d3d11_context_impl.cpp). A plain *SetConstantBuffers after
*SetConstantBuffers1 with the same buffer binds the whole buffer."""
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
fn = cut(text, 'template <PipelineStage Stage>\n  void\n  SetConstantBuffer(', '{')
entry = cut((src / 'd3d11/d3d11_context_state.hpp').read_text(encoding='utf-8'), 'struct CONSTANT_BUFFER_B {') + ';'
MAIN = ENV + '''
#include <array>
#include <cstdio>
#include <mutex>
typedef unsigned UINT;
#define D3D11_REQ_CONSTANT_BUFFER_ELEMENT_COUNT 4096
struct D3D11_BUFFER_DESC { UINT ByteWidth; };
struct IUnknown {};
struct D3D11ResourceCommon { int buffer() { return 1; } };
struct ID3D11Buffer : IUnknown, D3D11ResourceCommon { UINT size; void GetDesc(D3D11_BUFFER_DESC *d) { d->ByteWidth = size; } };
template <typename T, bool B> struct Com { T *p = nullptr; Com &operator=(T *o) { p = o; return *this; } T *operator->() { return p; } };
enum class PipelineStage { Vertex, Pixel };
namespace env = dxmt::env;
inline bool mullionFix(const char *) { return true; }
inline int forward_rc(int x) { return x; }
''' + entry + '''
struct Set {
  std::array<CONSTANT_BUFFER_B, 14> s; bool bound[14] = {}, dirty[14] = {};
  CONSTANT_BUFFER_B &bind(size_t i, CONSTANT_BUFFER_B &&e, bool &r) {
    if (bound[i] && s[i].RawPointer == e.RawPointer) return s[i];
    s[i] = std::move(e); bound[i] = dirty[i] = true; r = true; return s[i];
  }
  bool unbind(size_t i) { bool b = bound[i]; bound[i] = false; return b; }
  void set_dirty(size_t i) { dirty[i] = true; }
};
struct ArgumentEncodingContext {
  unsigned offset[14] = {};
  template <PipelineStage> void bindConstantBufferOffset(unsigned s, unsigned o) { offset[s] = o; }
  template <PipelineStage> void bindConstantBuffer(unsigned s, unsigned o, int) { offset[s] = o; }
  template <PipelineStage> void bindConstantBuffer(unsigned s, unsigned o, std::nullptr_t) { offset[s] = o; }
};
struct Ctx {
  using mutex_t = std::mutex; std::mutex mutex;
  struct Stage_ { Set ConstantBuffers; };
  struct Stages { Stage_ s[2]; Stage_ &operator[](PipelineStage i) { return s[(int)i]; } };
  struct { Stages ShaderStages; } state_;
  ArgumentEncodingContext enc;
  template <typename F> void EmitST(F &&f) { f(enc); }
  D3D11ResourceCommon *GetResourceCommon(ID3D11Buffer *b) { return b; }
  ''' + fn.replace('enc.bindConstantBuffer<Stage>(slot, 0, {})', 'enc.template bindConstantBuffer<Stage>(slot, 0, nullptr)') + '''
};
int main() {
  Ctx c; ID3D11Buffer a; a.size = 65536; ID3D11Buffer *p = &a;
  UINT first = 256, num = 256;
  auto show = [&] { auto &e = c.state_.ShaderStages[PipelineStage::Vertex].ConstantBuffers.s[0];
                    printf("%u/%u/%u ", c.enc.offset[0], e.FirstConstant, e.NumConstants); };
  c.SetConstantBuffer<PipelineStage::Vertex>(0, 1, &p, &first, &num); show();
  c.state_.ShaderStages[PipelineStage::Vertex].ConstantBuffers.dirty[0] = false;
  c.SetConstantBuffer<PipelineStage::Vertex>(0, 1, &p, nullptr, nullptr); show();
  printf("dirty %d ", c.state_.ShaderStages[PipelineStage::Vertex].ConstantBuffers.dirty[0]);
  c.state_.ShaderStages[PipelineStage::Vertex].ConstantBuffers.dirty[0] = false;
  c.SetConstantBuffer<PipelineStage::Vertex>(0, 1, &p, nullptr, nullptr);
  printf("again %d ", c.state_.ShaderStages[PipelineStage::Vertex].ConstantBuffers.dirty[0]);
  c.SetConstantBuffer<PipelineStage::Vertex>(0, 1, &p, &first, &num); show();
  c.SetConstantBuffer<PipelineStage::Vertex>(0, 1, &p, nullptr, nullptr); show();
}
'''
r, out = run(MAIN)
want = '4096/256/256 0/0/4096 dirty 1 again 0 4096/256/256 0/0/4096'
check(out == want, f'offset/first/count after range, plain, plain again, range, plain: {out}')
r, out = run(MAIN, {'MADEIRA_DXMT_CB_FULL_RANGE': '0'})
check(out.startswith('4096/256/256 4096/256/256'), 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
