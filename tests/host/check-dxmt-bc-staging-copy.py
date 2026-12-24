#!/usr/bin/env python3
"""dxmt-bc-staging-copy: the real copies into a STAGING texture (CopyTextureBitcast, d3d11_context_impl.cpp): where the blocks
of a block-compressed texture land."""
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
fn = cut(text, 'CopyTextureBitcast(TextureCopyCommand &&cmd) {')
a = fn.index('auto [src, src_sub_offset] = enc.access')
two = cut(fn[fn.rindex('(ArgumentEncodingContext &enc)', 0, a):], '(ArgumentEncodingContext &enc) {')
b = fn.index('auto src = enc.access(src_, cmd.Src.MipLevel')
back = cut(fn[fn.rindex('(ArgumentEncodingContext &enc)', 0, b):], '(ArgumentEncodingContext &enc) {')
helper = cut(text, 'static uint32_t\n  BCStagingBlock(') if 'BCStagingBlock(const' in text else ''
MAIN = ENV + '''
#include <cstdint>
#include <cstdio>
#include <deque>
#include <utility>
namespace env = dxmt::env;
#define ERR(...) ((void)0)
enum { MTL_DXGI_FORMAT_BC = 2, WMTBlitCommandCopyFromBufferToBuffer, WMTBlitCommandCopyFromTextureToBuffer };
enum class ResourceAccess { Read, Write };
struct MTL_DXGI_FORMAT_DESC { uint32_t BytesPerTexel, Flag; };
struct O { uint64_t x, y, z; }; struct Z { uint64_t width, height, depth; };
struct Cmd { MTL_DXGI_FORMAT_DESC SrcFormat, DstFormat; O SrcOrigin, DstOrigin; Z SrcSize; struct { uint32_t MipLevel, ArraySlice; } Src; };
struct Buf { int buffer() { return 0; } };
struct Res { uint64_t length; uint32_t bytesPerRow, bytesPerImage; int buffer() { return 0; } };
struct wmtcmd_blit_copy_from_buffer_to_buffer { int type, src, dst; uint64_t copy_length, src_offset, dst_offset; };
struct wmtcmd_blit_copy_from_texture_to_buffer { int type, src, dst; uint32_t slice, level, bytes_per_row, bytes_per_image; O origin; Z size; uint64_t offset; };
static std::deque<wmtcmd_blit_copy_from_buffer_to_buffer> bb; static std::deque<wmtcmd_blit_copy_from_texture_to_buffer> tb;
struct ArgumentEncodingContext {
  std::pair<Buf *, uint64_t> access(int, int, uint64_t, ResourceAccess) { static Buf b; return {&b, 0}; }
  int access(Res *, uint32_t, uint32_t, ResourceAccess) { return 0; }
  template <typename T> T &encodeBlitCommand() { if constexpr (requires(T t) { t.origin; }) { tb.push_back({}); return tb.back(); } else { bb.push_back({}); return bb.back(); } }
};
''' + helper + '''
static void two(Cmd cmd, Res *src_, Res *dst_) { auto f = [&]''' + two + '''; ArgumentEncodingContext e; f(e); }
static void back(Cmd cmd, Res *src_, Res *dst_) { auto f = [&]''' + back + '''; ArgumentEncodingContext e; f(e); }
static void show(uint64_t len) {
  for (auto &c : bb) printf("%d>%d+%d ", (int)c.src_offset, (int)c.dst_offset, (int)c.copy_length);
  for (auto &c : tb) printf("@%d%s", (int)c.offset, c.offset >= len ? " outside" : "");
  printf("\\n"); bb.clear(); tb.clear();
}
int main() {
  Res bc{64 / 4 * 16 * 16, 64 / 4 * 16, 64 / 4 * 16 * 16};      // 64x64 BC3: 16 rows of 16 blocks of 16 bytes
  Res px{64 * 4 * 64, 64 * 4, 64 * 4 * 64};                     // 64x64 RGBA8
  MTL_DXGI_FORMAT_DESC b{16, MTL_DXGI_FORMAT_BC}, p{4, 0};
  back({b, b, {0, 0, 0}, {32, 32, 0}, {8, 8, 1}, {}}, &bc, &bc); show(bc.length);
  back({b, b, {0, 0, 0}, {0, 0, 0}, {64, 64, 1}, {}}, &bc, &bc); show(bc.length);
  back({p, p, {0, 0, 0}, {32, 32, 0}, {8, 8, 1}, {}}, &px, &px); show(px.length);
  two({b, b, {4, 8, 0}, {32, 32, 0}, {8, 6, 1}, {}}, &bc, &bc); show(bc.length);
  two({p, p, {4, 8, 0}, {32, 32, 0}, {8, 2, 1}, {}}, &px, &px); show(px.length);
}
'''
r, out = run(MAIN)
got = [g.strip() for g in out.split('\n')]
want = ['@2176', '@0', '@8320', '528>2176+32 784>2432+32', '2064>8320+32 2320>8576+32']
labels = ['read a BC texture back to 32,32', 'read a whole BC texture back', 'read an RGBA8 texture back to 32,32', 'BC staging to staging: two rows of two blocks', 'RGBA8 staging to staging']
for g, x, l in zip(got + [''] * 5, want, labels):
    check(g == x, f'{l}: {g or "nothing"} (wanted {x})')
r, out = run(MAIN, {'MADEIRA_DXMT_BC_STAGING_COPY': '0'})
check(out.startswith('@8704 outside'), 'switch off: the old behaviour')

print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
