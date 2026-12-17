#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify DXMT ResourceInitializer UAF/retry/zero-buffer fixes and WMT::Reference
self-assignment guards (build/dxmt-patches/0002-resource-initializer-uaf-and-ref-guard.patch).

Checks:
1. The patch file exists, is documented in build/dxmt-patches/README.md, touches
   only dxmt_resource_initializer.{hpp,cpp} and Metal.hpp, and all dxmt patches
   apply cleanly in order on the pinned dxmt checkout.
2. Compiles the real patched WMT::Reference<T> and ResourceInitializer core
   methods against strict mock Metal/heap harnesses and proves:
   - Stale cpu_command_heap bytes are zero-initialized on allocateBlit() and
     never encoded when ALLOC_GPU fails in initWithData().
   - Retry loops across initWithData, initWithZero (buffer/texture),
     initDepthStencilWithZero, and initRenderTargetWithZero actually retry
     after flushInternal() instead of exiting early via do { continue; } while (0).
   - allocateZeroBuffer() grows monotonically without resetting zero_buffer_size_
     to 0, without empty double-flushes, and without linking an uninitialized
     fill command on OOM.
   - kResourceInitializerChunks >= 4 for safe upload-queue headroom.
   - WMT::Reference copy, raw-handle, and move self-assignment preserve exact
     refcounts without premature release or use-after-free.
"""
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches_dir = root / 'build/dxmt-patches'
patch_path = patches_dir / '0002-resource-initializer-uaf-and-ref-guard.patch'
readme_path = patches_dir / 'README.md'
dxmt_dir = root / 'dxmt'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


def extract_brace_block(src, start_marker):
    idx = src.index(start_marker)
    open_brace = src.index('{', idx)
    depth = 0
    for i in range(open_brace, len(src)):
        ch = src[i]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return src[idx:i + 1]
    raise RuntimeError(f'unclosed brace block for {start_marker}')


def extract_function(src, signature_substr):
    return extract_brace_block(src, signature_substr)


check(patch_path.is_file(), '0002-resource-initializer-uaf-and-ref-guard.patch exists')
check(
    readme_path.is_file() and patch_path.name in readme_path.read_text(encoding='utf-8'),
    'build/dxmt-patches/README.md documents 0002-resource-initializer-uaf-and-ref-guard.patch',
)

if not patch_path.is_file():
    print(f'FAIL ({failures})')
    sys.exit(1)

patch_text = patch_path.read_text(encoding='utf-8')
touched = sorted(
    line.split(' b/')[-1]
    for line in patch_text.splitlines()
    if line.startswith('diff --git ')
)
check(
    touched == [
        'src/dxmt/dxmt_resource_initializer.cpp',
        'src/dxmt/dxmt_resource_initializer.hpp',
        'src/winemetal/Metal.hpp',
    ],
    f'patch touches only dxmt_resource_initializer.{{hpp,cpp}} and Metal.hpp (got {touched})',
)

with tempfile.TemporaryDirectory(prefix='madeira-dxmt-init-') as tmp:
    tmp_path = Path(tmp)
    dxmt_copy = tmp_path / 'dxmt'
    subprocess.run(
        ['git', '-C', str(dxmt_dir), 'worktree', 'add', '--detach', '-q', str(dxmt_copy), 'HEAD'],
        check=True,
    )
    try:
        all_patches = sorted(patches_dir.glob('*.patch'))
        apply_ok = True
        for p in all_patches:
            if subprocess.run(
                ['git', '-C', str(dxmt_copy), 'apply', '--reverse', '--check', str(p)],
                capture_output=True,
            ).returncode == 0:
                continue
            res = subprocess.run(
                ['git', '-C', str(dxmt_copy), 'apply', '--check', str(p)],
                capture_output=True,
                text=True,
            )
            if res.returncode != 0:
                print(f'  patch apply --check failed for {p.name}: {res.stderr.strip()}')
                apply_ok = False
                break
            subprocess.run(['git', '-C', str(dxmt_copy), 'apply', str(p)], check=True)
        check(apply_ok, f'all {len(all_patches)} dxmt patches apply cleanly in order on pinned dxmt')

        if not apply_ok:
            print(f'FAIL ({failures})')
            sys.exit(1)

        init_hpp = (dxmt_copy / 'src/dxmt/dxmt_resource_initializer.hpp').read_text(encoding='utf-8')
        init_cpp = (dxmt_copy / 'src/dxmt/dxmt_resource_initializer.cpp').read_text(encoding='utf-8')
        metal_hpp = (dxmt_copy / 'src/winemetal/Metal.hpp').read_text(encoding='utf-8')
    finally:
        subprocess.run(
            ['git', '-C', str(dxmt_dir), 'worktree', 'remove', '--force', str(dxmt_copy)],
            capture_output=True,
        )

    m_chunks = re.search(r'constexpr\s+size_t\s+kResourceInitializerChunks\s*=\s*(\d+)\s*;', init_hpp)
    chunks_val = int(m_chunks.group(1)) if m_chunks else 0
    check(chunks_val >= 4, f'kResourceInitializerChunks >= 4 (got {chunks_val})')

    # Extract real WMT::Reference template from patched Metal.hpp
    ref_class = extract_brace_block(metal_hpp, 'template <typename Class> class Reference : public Class') + ';'
    # GCC -Wextra -Werror flags base class initialization in upstream Metal.hpp's
    # copy constructor; explicitly default-initializing Class() is semantically identical.
    ref_class = ref_class.replace(
        'Reference(const Reference &copy) {',
        'Reference(const Reference &copy) : Class() {',
        1,
    )

    # Extract real allocateBlit + allocateClear from patched dxmt_resource_initializer.hpp
    alloc_blit = extract_brace_block(init_hpp, 'template <typename T>\n  bool\n  allocateBlit(T **p)')
    alloc_clear = extract_brace_block(init_hpp, 'bool\n  allocateClear(WMTRenderPassInfo **p)')

    # Extract real macros + methods from patched dxmt_resource_initializer.cpp
    macros_start = init_cpp.index('#define ALLOC_BLIT')
    macros_end = init_cpp.index('ResourceInitializer::ResourceInitializer(')
    macros_block = init_cpp[macros_start:macros_end]

    fn_init_buf_zero = extract_function(init_cpp, 'uint64_t\nResourceInitializer::initWithZero(BufferAllocation *buffer')
    fn_init_dsv_zero = extract_function(init_cpp, 'uint64_t\nResourceInitializer::initDepthStencilWithZero(')
    fn_init_rt_zero = extract_function(init_cpp, 'uint64_t\nResourceInitializer::initRenderTargetWithZero(')
    fn_init_tex_zero = extract_function(init_cpp, 'uint64_t\nResourceInitializer::initWithZero(\n    const Texture *texture')
    fn_init_data = extract_function(init_cpp, 'uint64_t\nResourceInitializer::initWithData(')
    fn_alloc_zero = extract_function(init_cpp, 'WMT::Buffer\nResourceInitializer::allocateZeroBuffer(size_t size)')

    harness = r'''
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#define likely(x)   __builtin_expect(!!(x), 1)
#define unlikely(x) __builtin_expect(!!(x), 0)
template <typename... Args> static inline void err_sink(const Args &...) {}
#define ERR(...) err_sink(__VA_ARGS__)

using obj_handle_t = uint64_t;
constexpr obj_handle_t NULL_OBJECT_HANDLE = 0;

struct MockObjTracker {
  std::unordered_map<obj_handle_t, int> rc;
  obj_handle_t next_handle = 0x1000;
  int retain_uaf = 0;
  int release_uaf = 0;

  obj_handle_t create() {
    obj_handle_t h = next_handle++;
    rc[h] = 1;
    return h;
  }
  void retain(obj_handle_t h) {
    if (h == NULL_OBJECT_HANDLE) return;
    auto it = rc.find(h);
    if (it == rc.end() || it->second <= 0) {
      ++retain_uaf;
      std::fprintf(stderr, "FATAL: retain on freed/invalid handle 0x%llx\n", (unsigned long long)h);
      std::abort();
    }
    it->second++;
  }
  void release(obj_handle_t h) {
    if (h == NULL_OBJECT_HANDLE) return;
    auto it = rc.find(h);
    if (it == rc.end() || it->second <= 0) {
      ++release_uaf;
      std::fprintf(stderr, "FATAL: release on freed/invalid handle 0x%llx\n", (unsigned long long)h);
      std::abort();
    }
    it->second--;
  }
  bool alive(obj_handle_t h) const {
    auto it = rc.find(h);
    return it != rc.end() && it->second > 0;
  }
  int count(obj_handle_t h) const {
    auto it = rc.find(h);
    return it == rc.end() ? 0 : it->second;
  }
};

static MockObjTracker g_objs;

namespace WMT {
class Object {
public:
  obj_handle_t handle = NULL_OBJECT_HANDLE;
  operator bool() const { return handle != NULL_OBJECT_HANDLE; }
  bool operator==(const Object &o) const { return handle == o.handle; }
  void retain() { g_objs.retain(handle); }
  void release() { g_objs.release(handle); }
};
''' + ref_class + r'''

class Buffer : public Object {
public:
  Buffer() = default;
  Buffer(obj_handle_t h) { handle = h; }
  void updateContents(size_t offset, const void *src, size_t len) {
    assert(g_objs.alive(handle));
    (void)offset; (void)src; (void)len;
  }
};

class Texture : public Object {
public:
  Texture() = default;
  Texture(obj_handle_t h) { handle = h; }
};

struct RenderPassColor {
  Texture texture;
  int load_action = 0;
  struct { double r, g, b, a; } clear_color = {0, 0, 0, 0};
  int store_action = 0;
  uint32_t slice = 0, level = 0;
};
struct RenderPassDepth {
  Texture texture;
  double clear_depth = 0;
  int load_action = 0, store_action = 0;
  uint32_t slice = 0, level = 0;
};
struct RenderPassStencil {
  Texture texture;
  uint32_t clear_stencil = 0;
  int load_action = 0, store_action = 0;
  uint32_t slice = 0, level = 0;
};
struct RenderPassInfo {
  uint32_t render_target_array_length = 0;
  uint32_t render_target_width = 0;
  uint32_t render_target_height = 0;
  RenderPassColor colors[1];
  RenderPassDepth depth;
  RenderPassStencil stencil;
};
static void InitializeRenderPassInfo(RenderPassInfo &info) { info = {}; }

struct BufferInfo {
  uint64_t gpu_address = 0;
  size_t length = 0;
  struct { void *ptr = nullptr; void set(void *p) { ptr = p; } } memory;
  uint32_t options = 0;
};

struct Device {
  bool bc_support = true;
  int fail_new_buffer_count = 0;
  int new_buffer_calls = 0;
  size_t last_new_buffer_len = 0;

  bool supportsBCTextureCompression() const { return bc_support; }
  Reference<Buffer> newBuffer(const BufferInfo &info) {
    ++new_buffer_calls;
    last_new_buffer_len = info.length;
    if (fail_new_buffer_count > 0) {
      --fail_new_buffer_count;
      return Reference<Buffer>();
    }
    return Reference<Buffer>(g_objs.create());
  }
};
} // namespace WMT

using WMTRenderPassInfo = WMT::RenderPassInfo;
using WMTBufferInfo = WMT::BufferInfo;

enum WMTPixelFormat {
  WMTPixelFormatRGBA8Unorm = 70,
  WMTPixelFormatBC1_RGBA = 130,
  WMTPixelFormatBC1_RGBA_sRGB = 131,
  WMTPixelFormatBC2_RGBA = 132,
  WMTPixelFormatBC2_RGBA_sRGB = 133,
  WMTPixelFormatBC3_RGBA = 134,
  WMTPixelFormatBC3_RGBA_sRGB = 135,
  WMTPixelFormatBC4_RUnorm = 140,
  WMTPixelFormatBC4_RSnorm = 141,
  WMTPixelFormatBC5_RGUnorm = 142,
  WMTPixelFormatBC5_RGSnorm = 143,
  WMTPixelFormatBC6H_RGBFloat = 150,
  WMTPixelFormatBC6H_RGBUfloat = 151,
  WMTPixelFormatBC7_RGBAUnorm = 152,
  WMTPixelFormatBC7_RGBAUnorm_sRGB = 153,
};
enum WMTTextureType { WMTTextureType1D = 0, WMTTextureType1DArray = 1, WMTTextureType2D = 2, WMTTextureType3D = 7 };
enum { WMTTextureUsageRenderTarget = 4 };
enum { WMTLoadActionClear = 2, WMTStoreActionStore = 1 };
enum { WMTResourceStorageModePrivate = 32, WMTResourceHazardTrackingModeUntracked = 256 };
enum { MEMOWN_INIT_UPLOAD = 1 };

enum WMTBlitCommandType {
  WMTBlitCommandNop = 0,
  WMTBlitCommandCopyFromBufferToBuffer = 1,
  WMTBlitCommandCopyFromBufferToTexture = 2,
  WMTBlitCommandFillBuffer = 7,
};

struct wmtcmd_base {
  uint32_t type;
  struct { wmtcmd_base *ptr; void set(wmtcmd_base *p) { ptr = p; } } next;
};
struct wmtcmd_blit_nop : wmtcmd_base {};
struct wmtcmd_blit_fillbuffer : wmtcmd_base {
  WMT::Buffer buffer;
  uint64_t offset;
  uint64_t length;
  uint8_t value;
};
struct WMTSize { uint32_t width, height, depth; };
struct WMTOrigin { uint32_t x, y, z; };
struct wmtcmd_blit_copy_from_buffer_to_texture : wmtcmd_base {
  WMT::Buffer src;
  uint64_t src_offset;
  uint64_t bytes_per_row;
  uint64_t bytes_per_image;
  WMTSize size;
  WMT::Texture dst;
  uint32_t slice;
  uint32_t level;
  WMTOrigin origin;
};

static uint64_t g_census_bytes = 0;
static void mem_census_add(int, uint64_t n) { g_census_bytes += n; }
static void mem_census_sub(int, uint64_t n) { assert(g_census_bytes >= n); g_census_bytes -= n; }
static bool g_pow2_switch = false;
static bool madeiraSwitch(const char *) { return g_pow2_switch; }
struct Logger { static void info(const char *) {} };

static inline size_t align(size_t v, size_t a) { return (v + a - 1) & ~(a - 1); }
static inline size_t align_forward_adjustment(void *p, size_t a) {
  uintptr_t addr = (uintptr_t)p;
  size_t mod = addr & (a - 1);
  return mod ? (a - mod) : 0;
}
static inline void *ptr_add(void *p, size_t n) { return (uint8_t *)p + n; }
static inline const void *ptr_add(const void *p, size_t n) { return (const uint8_t *)p + n; }
static inline size_t MTLGetTexelSize(WMTPixelFormat) { return 4; }
static inline uint32_t DepthStencilPlanarFlags(WMTPixelFormat) { return 0; }
static inline int bc_decode_kind(WMTPixelFormat) { return 0; }
static inline uint32_t bc_decode_texel_size(int) { return 4; }
static inline uint32_t bc_fill_texel_size(WMTPixelFormat) { return 4; }
static inline bool bc_is_unsupported_src(WMTPixelFormat) { return false; }
static inline void bc_fill_pattern(WMTPixelFormat, uint8_t *, uint32_t, uint32_t, uint32_t) {}
static inline void bc_decode_image(const uint8_t *, size_t, uint8_t *, uint32_t, uint32_t, int) {}

namespace dxmt {
using mutex = std::mutex;
constexpr size_t kResourceInitializerCpuCommandHeapSize = 4096;
constexpr size_t kResourceInitializerFlushThreshold = 0x4000000;

struct Allocation {};
struct BufferAllocation : Allocation {
  WMT::Buffer buf;
  WMT::Buffer buffer() const { return buf; }
};
struct TextureAllocation : Allocation {
  WMT::Texture tex;
  WMT::Texture texture() const { return tex; }
};
struct Texture {
  uint32_t w = 64, h = 64, d = 1;
  WMTPixelFormat fmt = WMTPixelFormatRGBA8Unorm;
  WMTTextureType ttype = WMTTextureType2D;
  uint32_t use = 0;
  uint32_t width() const { return w; }
  uint32_t height() const { return h; }
  uint32_t depth() const { return d; }
  WMTPixelFormat pixelFormat() const { return fmt; }
  WMTTextureType textureType() const { return ttype; }
  uint32_t usage() const { return use; }
};

struct EncodedRecord {
  uint32_t type;
  obj_handle_t src_or_buf;
  obj_handle_t dst;
  uint64_t length;
};

class ResourceInitializer {
public:
  WMT::Device device_;
  WMT::Reference<WMT::Buffer> zero_buffer_;
  size_t zero_buffer_size_ = 0;
  uint64_t zero_buffer_census_ = 0;
  uint64_t current_seq_id_ = 1;
  size_t upload_bytes_since_flush_ = 0;
  dxmt::mutex mutex_;

  void *cpu_command_heap = nullptr;
  size_t cpu_command_heap_size = kResourceInitializerCpuCommandHeapSize;
  size_t cpu_command_heap_offset = 0;

  struct ClearRenderPassInfo {
    WMTRenderPassInfo info;
    ClearRenderPassInfo *next;
  };
  wmtcmd_blit_nop blit_cmd_head{};
  wmtcmd_base *blit_cmd_tail = nullptr;
  ClearRenderPassInfo clear_render_pass_head{};
  ClearRenderPassInfo *clear_render_pass_tail = nullptr;

  // Test instrumentation
  int flush_count = 0;
  int empty_flush_count = 0;
  int encoded_clear_count = 0;
  int fail_gpu_heap_times = 0;
  int fail_retain_times = 0;
  int fail_cpu_heap_times = 0;
  WMT::Reference<WMT::Buffer> fake_upload_buf;
  std::vector<EncodedRecord> encoded_blits;

  ResourceInitializer() {
    cpu_command_heap = std::malloc(cpu_command_heap_size);
    fake_upload_buf = WMT::Reference<WMT::Buffer>(g_objs.create());
    reset();
  }
  ~ResourceInitializer() { std::free(cpu_command_heap); }

  bool idle() const {
    return blit_cmd_head.next.ptr == nullptr && clear_render_pass_head.next == nullptr;
  }

  void poisonCpuHeap(uint8_t byte, obj_handle_t stale_src) {
    std::memset(cpu_command_heap, byte, cpu_command_heap_size);
    // Lay down a poisoned WMTBlitCommandCopyFromBufferToTexture at offset 0.
    auto *p = reinterpret_cast<wmtcmd_blit_copy_from_buffer_to_texture *>(cpu_command_heap);
    p->type = WMTBlitCommandCopyFromBufferToTexture;
    p->src = WMT::Buffer(stale_src);
    p->dst = WMT::Texture(stale_src);
  }

  void reset() {
    cpu_command_heap_offset = 0;
    upload_bytes_since_flush_ = 0;
    clear_render_pass_head.next = nullptr;
    clear_render_pass_tail = &clear_render_pass_head;
    blit_cmd_head.type = WMTBlitCommandNop;
    blit_cmd_head.next.set(nullptr);
    blit_cmd_tail = (wmtcmd_base *)&blit_cmd_head;
  }

  template <typename T>
  T *allocateCpuHeap() {
    if (fail_cpu_heap_times > 0) {
      --fail_cpu_heap_times;
      return nullptr;
    }
    constexpr size_t size = sizeof(T);
    constexpr size_t alignment = alignof(T);
    size_t adjustment = align_forward_adjustment((void *)cpu_command_heap_offset, alignment);
    auto aligned = cpu_command_heap_offset + adjustment;
    if (aligned + size > kResourceInitializerCpuCommandHeapSize)
      return nullptr;
    cpu_command_heap_offset = aligned + size;
    return reinterpret_cast<T *>(ptr_add(cpu_command_heap, aligned));
  }

  ''' + alloc_blit + r'''

  ''' + alloc_clear + r'''

  WMT::Buffer allocateGpuHeap(size_t size, size_t &offset) {
    if (fail_gpu_heap_times > 0) {
      --fail_gpu_heap_times;
      return {};
    }
    offset = 0;
    upload_bytes_since_flush_ += size;
    return fake_upload_buf;
  }

  bool retainAllocation(Allocation *) {
    if (fail_retain_times > 0) {
      --fail_retain_times;
      return false;
    }
    return true;
  }

  uint64_t flushInternal() {
    ++flush_count;
    if (idle()) ++empty_flush_count;
    // Validate and record every linked command as Metal would!
    for (auto *c = clear_render_pass_head.next; c; c = c->next) {
      ++encoded_clear_count;
    }
    for (auto *b = blit_cmd_head.next.ptr; b; b = b->next.ptr) {
      if (b->type == WMTBlitCommandCopyFromBufferToTexture) {
        auto *cp = (wmtcmd_blit_copy_from_buffer_to_texture *)b;
        assert(cp->src.handle != NULL_OBJECT_HANDLE);
        assert(g_objs.alive(cp->src.handle)); // UAF / stale handle fails immediately!
        assert(cp->dst.handle != NULL_OBJECT_HANDLE);
        assert(g_objs.alive(cp->dst.handle));
        encoded_blits.push_back({b->type, cp->src.handle, cp->dst.handle, 0});
      } else if (b->type == WMTBlitCommandFillBuffer) {
        auto *fl = (wmtcmd_blit_fillbuffer *)b;
        assert(fl->buffer.handle != NULL_OBJECT_HANDLE);
        assert(g_objs.alive(fl->buffer.handle));
        encoded_blits.push_back({b->type, fl->buffer.handle, 0, fl->length});
      } else {
        std::fprintf(stderr, "FATAL: unexpected uninitialized/corrupt blit command type %u\n", b->type);
        std::abort();
      }
    }
    uint64_t seq = current_seq_id_++;
    reset();
    return seq;
  }

  uint64_t initWithZero(BufferAllocation *buffer, uint64_t offset, uint64_t length);
  uint64_t initDepthStencilWithZero(const Texture *texture, TextureAllocation *allocation, uint32_t slice, uint32_t level, uint32_t dsv_planar);
  uint64_t initRenderTargetWithZero(const Texture *texture, TextureAllocation *allocation, uint32_t slice, uint32_t level);
  uint64_t initWithZero(const Texture *texture, TextureAllocation *allocation, uint32_t slice, uint32_t level);
  uint64_t initWithData(const Texture *texture, TextureAllocation *allocation, uint32_t slice, uint32_t level, const void *data, size_t row_pitch, size_t depth_pitch);
  WMT::Buffer allocateZeroBuffer(size_t size);
};

''' + macros_block + '\n' + fn_init_buf_zero + '\n' + fn_init_dsv_zero + '\n' + fn_init_rt_zero + '\n' + fn_init_tex_zero + '\n' + fn_init_data + '\n' + fn_alloc_zero + r'''

} // namespace dxmt

int main() {
  // ---- Test 1: WMT::Reference self-assignment & same-handle guards ----
  {
    obj_handle_t h1 = g_objs.create();
    obj_handle_t h2 = g_objs.create();
    {
      WMT::Reference<WMT::Buffer> r1(h1);
      WMT::Reference<WMT::Buffer> r2(h2);
      assert(g_objs.count(h1) == 1 && g_objs.count(h2) == 1);

      // Copy self-assignment must NOT release-then-retain a freed handle
      auto &alias = r1;
      r1 = alias;
      assert(g_objs.alive(h1) && g_objs.count(h1) == 1);

      // Non-retained raw handle assignment with same handle must NOT UAF
      WMT::Buffer raw_same(h1);
      r1 = raw_same;
      assert(g_objs.alive(h1) && g_objs.count(h1) == 1);

      // Move self-assignment must NOT free or null handle
      r1 = std::move(alias);
      assert(r1.handle == h1 && g_objs.alive(h1) && g_objs.count(h1) == 1);

      // Move-assigning a distinct Reference holding the same handle drops rc 2 -> 1
      WMT::Reference<WMT::Buffer> r1_copy(r1);
      assert(g_objs.count(h1) == 2);
      r1 = std::move(r1_copy);
      assert(r1.handle == h1 && r1_copy.handle == NULL_OBJECT_HANDLE && g_objs.count(h1) == 1);

      // Distinct reassignment releases old and retains new
      r1 = r2;
      assert(g_objs.count(h1) == 0 && g_objs.count(h2) == 2);
    }
    assert(g_objs.count(h1) == 0 && g_objs.count(h2) == 0);
  }

  // ---- Test 2: allocateBlit zero-initializes carved structs ----
  {
    dxmt::ResourceInitializer init;
    init.poisonCpuHeap(0xA5, 0xDEAD0001ULL);
    wmtcmd_blit_copy_from_buffer_to_texture *cmd = nullptr;
    assert(init.allocateBlit(&cmd));
    assert(cmd->type == WMTBlitCommandNop);
    assert(cmd->src.handle == NULL_OBJECT_HANDLE);
    assert(cmd->dst.handle == NULL_OBJECT_HANDLE);
    assert(cmd->next.ptr == nullptr);
    init.reset();
  }

  // ---- Test 3: initWithData with poisoned heap + ALLOC_GPU failure ----
  {
    dxmt::ResourceInitializer init;
    WMT::Reference<WMT::Texture> tex_ref(g_objs.create());
    dxmt::Texture tex;
    tex.w = 16; tex.h = 16; tex.d = 1;
    dxmt::TextureAllocation alloc;
    alloc.tex = tex_ref;
    std::vector<uint8_t> pixels(16 * 16 * 4, 0x7F);

    // Poison cpu_command_heap with stale freed buffer handle 0xDEAD0001
    init.poisonCpuHeap(0xDE, 0xDEAD0001ULL);
    init.fail_gpu_heap_times = 1;
    init.initWithData(&tex, &alloc, 0, 0, pixels.data(), 16 * 4, 16 * 16 * 4);
    // Flush the retry's enqueued copy
    init.flushInternal();

    // Must have retried and actually encoded 1 valid copy (zero stale handles!)
    assert(init.encoded_blits.size() == 1);
    assert(init.encoded_blits[0].type == WMTBlitCommandCopyFromBufferToTexture);
    assert(init.encoded_blits[0].src_or_buf == init.fake_upload_buf.handle);
    assert(init.encoded_blits[0].dst == tex_ref.handle);
  }

  // ---- Test 4: retry after flush in initWithZero(buffer), DSV, RT ----
  {
    dxmt::ResourceInitializer init;
    WMT::Reference<WMT::Buffer> buf_ref(g_objs.create());
    dxmt::BufferAllocation balloc; balloc.buf = buf_ref;
    init.fail_retain_times = 1;
    init.initWithZero(&balloc, 0, 256);
    init.flushInternal();
    assert(init.encoded_blits.size() == 1 && init.encoded_blits[0].type == WMTBlitCommandFillBuffer);

    WMT::Reference<WMT::Texture> tex_ref(g_objs.create());
    dxmt::Texture tex; tex.w = 32; tex.h = 32;
    dxmt::TextureAllocation talloc; talloc.tex = tex_ref;

    init.fail_retain_times = 1;
    init.initDepthStencilWithZero(&tex, &talloc, 0, 0, 3);
    init.flushInternal();
    assert(init.encoded_clear_count == 1);

    init.fail_retain_times = 1;
    init.initRenderTargetWithZero(&tex, &talloc, 0, 0);
    init.flushInternal();
    assert(init.encoded_clear_count == 2);
  }

  // ---- Test 5: monotonic zero_buffer_ growth, no double flush, safe OOM ----
  {
    g_pow2_switch = false;
    dxmt::ResourceInitializer init;
    WMT::Reference<WMT::Texture> tex_ref(g_objs.create());
    dxmt::TextureAllocation talloc; talloc.tex = tex_ref;

    const uint32_t dims[] = {32, 64, 32, 128, 16}; // bytes: 4096, 16384, 4096, 65536, 1024
    size_t prev_zero_size = 0;
    for (uint32_t d : dims) {
      dxmt::Texture tex; tex.w = d; tex.h = d; tex.d = 1;
      init.initWithZero(&tex, &talloc, 0, 0);
      assert(init.zero_buffer_size_ >= prev_zero_size);
      assert(init.zero_buffer_size_ >= (size_t)d * d * 4);
      prev_zero_size = init.zero_buffer_size_;
    }
    init.flushInternal();

    // Only 3 growths occurred (4096 -> 16384 -> 65536); zero empty flushes!
    assert(init.device_.new_buffer_calls == 3);
    assert(init.empty_flush_count == 0);
    // Every one of the 5 textures got a CopyFromBufferToTexture!
    int copy_count = 0, fill_count = 0;
    for (const auto &r : init.encoded_blits) {
      if (r.type == WMTBlitCommandCopyFromBufferToTexture) ++copy_count;
      if (r.type == WMTBlitCommandFillBuffer) ++fill_count;
    }
    assert(copy_count == 5);
    assert(fill_count == 3);

    // Transient 1-shot OOM on growth must not leave an uninitialized fill command linked
    init.poisonCpuHeap(0xCC, 0xDEAD0002ULL);
    init.device_.fail_new_buffer_count = 1;
    dxmt::Texture huge; huge.w = 512; huge.h = 512; huge.d = 1;
    init.initWithZero(&huge, &talloc, 0, 0);
    init.flushInternal(); // must not crash on any uninitialized fill command
    assert(g_census_bytes == init.zero_buffer_census_);

    // Persistent 4-attempt OOM must terminate cleanly, zero census/size, and link nothing
    size_t blits_before_oom = init.encoded_blits.size();
    init.poisonCpuHeap(0xDD, 0xDEAD0003ULL);
    init.device_.fail_new_buffer_count = 4;
    dxmt::Texture giant; giant.w = 1024; giant.h = 1024; giant.d = 1;
    init.initWithZero(&giant, &talloc, 0, 0);
    assert(init.device_.fail_new_buffer_count == 0);
    assert(init.zero_buffer_size_ == 0);
    assert(init.zero_buffer_census_ == 0);
    assert(g_census_bytes == 0);
    init.flushInternal();
    assert(init.encoded_blits.size() == blits_before_oom);

    // If allocateBlit(&fill) fails even after retry, zero_buffer_size_ must stay 0 while
    // census still accurately tracks the live Metal buffer allocation.
    init.fail_cpu_heap_times = 2;
    auto unzeroed = init.allocateZeroBuffer(4096);
    assert(!unzeroed);
    assert(init.zero_buffer_size_ == 0);
    assert(init.zero_buffer_census_ >= 4096);
    assert(g_census_bytes == init.zero_buffer_census_);

    // Recovery after OOM / failed fill must grow cleanly and reconcile census.
    dxmt::Texture recover; recover.w = 64; recover.h = 64; recover.d = 1;
    init.initWithZero(&recover, &talloc, 0, 0);
    init.flushInternal();
    assert(init.zero_buffer_size_ >= 64 * 64 * 4);
    assert(g_census_bytes == init.zero_buffer_census_);
    assert(init.encoded_blits.size() == blits_before_oom + 2);
  }

  assert(g_objs.retain_uaf == 0 && g_objs.release_uaf == 0);
  std::puts("PASS: ResourceInitializer zero-init, retry loops, monotonic zero_buffer_, OOM safety, and WMT::Reference self-assignment");
  return 0;
}
'''

    cpp_path = tmp_path / 'test_init.cpp'
    exe_path = tmp_path / 'test_init'
    cpp_path.write_text(harness, encoding='utf-8')
    flags = ['-std=c++20', '-O1', '-g', '-Wall', '-Wextra', '-Werror']
    if sys.platform != 'win32':
        flags += ['-fsanitize=address,undefined', '-fno-sanitize-recover=all']
    comp = subprocess.run(
        [os.environ.get('CXX', 'c++'), *flags, str(cpp_path), '-o', str(exe_path)],
        capture_output=True,
        text=True,
    )
    if comp.returncode != 0:
        print('FAIL: harness compile failed:\n' + comp.stderr)
        failures += 1
    else:
        run = subprocess.run([str(exe_path)], capture_output=True, text=True)
        print(run.stdout.strip())
        if run.returncode != 0:
            print('FAIL: harness execution failed:\n' + run.stderr)
            failures += 1
        else:
            check(True, 'compiled ResourceInitializer & WMT::Reference behavioral harness passed')

print('PASS' if failures == 0 else f'FAIL ({failures})')
sys.exit(1 if failures else 0)
