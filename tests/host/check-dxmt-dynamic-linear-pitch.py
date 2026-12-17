#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify DXMT DynamicLinearTexture pitch clamping and Unmap release fence
(build/dxmt-patches/0004-dynamic-linear-texture-pitch-and-sync.patch).

Checks:
1. The patch file exists, is documented in build/dxmt-patches/README.md, touches
   only src/d3d11/d3d11_context_imm.cpp and src/d3d11/d3d11_texture_linear.cpp,
   and all dxmt patches apply cleanly in order and reverse-apply back to HEAD
   in a temp checkout built from `git -C dxmt show HEAD:<file>` (idempotent
   even if the dxmt working tree is dirty).
2. Source invariants:
   - TDynamicLinearTexture initial-data row copy clamps byte count to
     std::min<size_t>(pInitialData->SysMemPitch, bytes_per_row_).
   - MTLD3D11ImmediateContext::Unmap emits
     std::atomic_thread_fence(std::memory_order_release) for DynamicLinearTexture.
3. Compiles and runs the real patched TDynamicLinearTexture initial-data copy
   loop and MTLD3D11ImmediateContext::Unmap under -Wall -Wextra -Werror
   (and ASan+UBSan when available) to prove:
   - SysMemPitch > bytes_per_row_ (512 vs 256) performs zero OOB writes and
     copies exact row payloads without padding bleed.
   - SysMemPitch < bytes_per_row_ (128 vs 256) performs zero OOB reads and
     leaves destination row tails untouched.
   - SysMemPitch == bytes_per_row_ (256 vs 256) and pInitialData == nullptr
     behave identically.
   - Unmap dispatches DynamicLinearTexture through the release-fence path.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches_dir = root / 'build/dxmt-patches'
patch_path = patches_dir / '0004-dynamic-linear-texture-pitch-and-sync.patch'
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


def compile_with_sanitizer_fallback(cxx, cpp_path, exe_path):
    base_flags = ['-std=c++20', '-O1', '-g', '-Wall', '-Wextra', '-Werror']
    san_flags = ['-fsanitize=address,undefined', '-fno-sanitize-recover=all']
    if sys.platform != 'win32':
        comp = subprocess.run(
            [cxx, *base_flags, *san_flags, str(cpp_path), '-o', str(exe_path)],
            capture_output=True,
            text=True,
        )
        if comp.returncode == 0:
            return comp, True
        if any(tok in comp.stderr for tok in ('libasan', 'libubsan', 'fsanitize', 'sanitizer')):
            comp_fallback = subprocess.run(
                [cxx, *base_flags, str(cpp_path), '-o', str(exe_path)],
                capture_output=True,
                text=True,
            )
            return comp_fallback, False
        return comp, True
    comp = subprocess.run(
        [cxx, *base_flags, str(cpp_path), '-o', str(exe_path)],
        capture_output=True,
        text=True,
    )
    return comp, False


check(patch_path.is_file(), '0004-dynamic-linear-texture-pitch-and-sync.patch exists')
check(
    readme_path.is_file() and patch_path.name in readme_path.read_text(encoding='utf-8'),
    'build/dxmt-patches/README.md documents 0004-dynamic-linear-texture-pitch-and-sync.patch',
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
        'src/d3d11/d3d11_context_imm.cpp',
        'src/d3d11/d3d11_texture_linear.cpp',
    ],
    f'patch touches only d3d11_context_imm.cpp and d3d11_texture_linear.cpp (got {touched})',
)

all_patches = sorted(patches_dir.glob('*.patch'))
all_touched_files = sorted({
    line.split(' b/')[-1]
    for p in all_patches
    for line in p.read_text(encoding='utf-8').splitlines()
    if line.startswith('diff --git ')
})

with tempfile.TemporaryDirectory(prefix='madeira-dyn-linear-') as tmp:
    tmp_path = Path(tmp)
    stage = tmp_path / 'dxmt_stage'
    stage.mkdir()

    originals = {}
    for rel in all_touched_files:
        blob = subprocess.run(
            ['git', '-C', str(dxmt_dir), 'show', f'HEAD:{rel}'],
            capture_output=True,
            check=True,
        ).stdout
        dst = stage / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(blob)
        originals[rel] = blob

    subprocess.run(['git', '-C', str(stage), 'init', '-q'], check=True)

    apply_ok = True
    for p in all_patches:
        res = subprocess.run(
            ['git', '-C', str(stage), 'apply', '--check', str(p)],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            print(f'  apply --check failed for {p.name}: {res.stderr.strip()}')
            apply_ok = False
            break
        subprocess.run(['git', '-C', str(stage), 'apply', str(p)], check=True)
    check(apply_ok, f'all {len(all_patches)} dxmt patches apply cleanly in order from HEAD')

    if not apply_ok:
        print(f'FAIL ({failures})')
        sys.exit(1)

    lin_cpp = (stage / 'src/d3d11/d3d11_texture_linear.cpp').read_text(encoding='utf-8')
    imm_cpp = (stage / 'src/d3d11/d3d11_context_imm.cpp').read_text(encoding='utf-8')

    revert_ok = True
    for p in reversed(all_patches):
        res = subprocess.run(
            ['git', '-C', str(stage), 'apply', '--reverse', '--check', str(p)],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            print(f'  apply --reverse --check failed for {p.name}: {res.stderr.strip()}')
            revert_ok = False
            break
        subprocess.run(['git', '-C', str(stage), 'apply', '--reverse', str(p)], check=True)

    restored_ok = revert_ok and all(
        (stage / rel).read_bytes() == orig for rel, orig in originals.items()
    )
    check(restored_ok, f'all {len(all_patches)} dxmt patches reverse-apply cleanly back to HEAD')

    # Extract real patched initial-data copy block and Unmap method
    ctor_block = extract_brace_block(lin_cpp, 'TDynamicLinearTexture(')
    init_copy_block = extract_brace_block(ctor_block, 'if (pInitialData)')
    fn_unmap = extract_brace_block(imm_cpp, '  void\n  STDMETHODCALLTYPE\n  Unmap(ID3D11Resource *pResource, UINT Subresource) override')

    check(
        'std::min<size_t>(pInitialData->SysMemPitch, bytes_per_row_)' in init_copy_block,
        'TDynamicLinearTexture row-copy clamps length with std::min<size_t>(SysMemPitch, bytes_per_row_)',
    )
    check(
        'GetDynamicLinearTexture(pResource, &row_pitch, &depth_pitch)' in fn_unmap
        and 'std::atomic_thread_fence(std::memory_order_release);' in fn_unmap,
        'Unmap emits std::atomic_thread_fence(std::memory_order_release) for DynamicLinearTexture',
    )

    harness = r'''
#include <algorithm>
#include <atomic>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>

#define STDMETHODCALLTYPE
#define unlikely(x) __builtin_expect(!!(x), 0)

using UINT = uint32_t;

struct D3D11_SUBRESOURCE_DATA {
  const void *pSysMem;
  UINT SysMemPitch;
  UINT SysMemSlicePitch;
};

static inline void *ptr_add(void *p, size_t n) { return static_cast<uint8_t *>(p) + n; }
static inline const void *ptr_add(const void *p, size_t n) { return static_cast<const uint8_t *>(p) + n; }

struct MockAllocation {
  void *mappedMemory = nullptr;
};

struct MockTexture {
  unsigned h = 0;
  unsigned height() const { return h; }
};

struct DynamicLinearCopyRunner {
  size_t bytes_per_image_;
  size_t bytes_per_row_;
  std::unique_ptr<MockTexture> texture_;
  std::unique_ptr<MockAllocation> allocation;

  void runInitialCopy(const D3D11_SUBRESOURCE_DATA *pInitialData, UINT bytes_per_image) {
''' + init_copy_block + r'''
  }
};

// Mock types to compile and execute the real patched MTLD3D11ImmediateContext::Unmap
enum class ResourceKind { Other, Staging, DynamicTexture, DynamicLinearTexture };

struct ID3D11Resource {
  ResourceKind kind = ResourceKind::Other;
  UINT row_pitch = 256;
  UINT depth_pitch = 2048;
  bool unmapped = false;
  bool updated = false;
  int linear_unmap_hits = 0;
};

struct StagingHandle {
  ID3D11Resource *r = nullptr;
  explicit operator bool() const { return r != nullptr; }
  StagingHandle *operator->() { return this; }
  void unmap() { r->unmapped = true; }
};

struct DynamicTextureHandle {
  ID3D11Resource *r = nullptr;
  int buffer = 0;
  explicit operator bool() const { return r != nullptr; }
  DynamicTextureHandle *operator->() { return this; }
};

struct DynamicLinearHandle {
  ID3D11Resource *r = nullptr;
  explicit operator bool() const { return r != nullptr; }
};

static StagingHandle GetStagingResource(ID3D11Resource *r, UINT) {
  return r && r->kind == ResourceKind::Staging ? StagingHandle{r} : StagingHandle{nullptr};
}

static DynamicTextureHandle GetDynamicTexture(ID3D11Resource *r, UINT, UINT *rp, UINT *dp) {
  if (r && r->kind == ResourceKind::DynamicTexture) {
    *rp = r->row_pitch;
    *dp = r->depth_pitch;
    return DynamicTextureHandle{r, 1};
  }
  return DynamicTextureHandle{nullptr, 0};
}

static DynamicLinearHandle GetDynamicLinearTexture(ID3D11Resource *r, UINT *rp, UINT *dp) {
  if (r && r->kind == ResourceKind::DynamicLinearTexture) {
    *rp = r->row_pitch;
    *dp = r->depth_pitch;
    r->linear_unmap_hits++;
    return DynamicLinearHandle{r};
  }
  return DynamicLinearHandle{nullptr};
}

struct BlitObject {
  ID3D11Resource *res = nullptr;
  BlitObject(void *, ID3D11Resource *r) : res(r) {}
};

struct TextureUpdateCommand {
  BlitObject tex;
  TextureUpdateCommand(BlitObject t, UINT, void *) : tex(t) {}
};

using d3d11_device_mutex = std::mutex;

struct MockUnmapBase {
  virtual ~MockUnmapBase() = default;
  virtual void STDMETHODCALLTYPE Unmap(ID3D11Resource *pResource, UINT Subresource) = 0;
};

struct MockUnmapContext : public MockUnmapBase {
  d3d11_device_mutex mutex;
  void *device = nullptr;

  void UpdateTexture(TextureUpdateCommand cmd, int, UINT, UINT) {
    cmd.tex.res->updated = true;
  }

''' + fn_unmap + r'''
};

static uint8_t pattern(unsigned row, size_t col) {
  return static_cast<uint8_t>(((row * 37u) + col * 3u + 11u) & 0xFFu);
}

int main() {
  // Case 1: SysMemPitch (512) > bytes_per_row_ (256), height = 8
  // Exact-size heap destination (2048 B) guarantees ASan catches any OOB write.
  {
    constexpr unsigned H = 8;
    constexpr size_t BPR = 256;
    constexpr UINT SRC_PITCH = 512;
    constexpr size_t BPI = H * BPR;

    auto src = std::make_unique<uint8_t[]>(H * SRC_PITCH);
    auto dst = std::make_unique<uint8_t[]>(BPI);
    std::memset(dst.get(), 0xCC, BPI);

    for (unsigned r = 0; r < H; ++r) {
      for (size_t c = 0; c < BPR; ++c) {
        src[r * SRC_PITCH + c] = pattern(r, c);
      }
      // Sentinel padding beyond bytes_per_row_ must never be copied into dst
      std::memset(src.get() + r * SRC_PITCH + BPR, 0xEE, SRC_PITCH - BPR);
    }

    DynamicLinearCopyRunner runner{
        BPI, BPR,
        std::make_unique<MockTexture>(MockTexture{H}),
        std::make_unique<MockAllocation>(MockAllocation{dst.get()}),
    };
    D3D11_SUBRESOURCE_DATA init{src.get(), SRC_PITCH, H * SRC_PITCH};
    runner.runInitialCopy(&init, BPI);

    for (unsigned r = 0; r < H; ++r) {
      for (size_t c = 0; c < BPR; ++c) {
        assert(dst[r * BPR + c] == pattern(r, c));
      }
    }
  }

  // Case 2: SysMemPitch (128) < bytes_per_row_ (256), height = 8
  // Exact-size heap source (1024 B) guarantees ASan catches any OOB read.
  {
    constexpr unsigned H = 8;
    constexpr size_t BPR = 256;
    constexpr UINT SRC_PITCH = 128;
    constexpr size_t BPI = H * BPR;

    auto src = std::make_unique<uint8_t[]>(H * SRC_PITCH);
    auto dst = std::make_unique<uint8_t[]>(BPI);
    std::memset(dst.get(), 0xAA, BPI);

    for (unsigned r = 0; r < H; ++r) {
      for (size_t c = 0; c < SRC_PITCH; ++c) {
        src[r * SRC_PITCH + c] = pattern(r, c);
      }
    }

    DynamicLinearCopyRunner runner{
        BPI, BPR,
        std::make_unique<MockTexture>(MockTexture{H}),
        std::make_unique<MockAllocation>(MockAllocation{dst.get()}),
    };
    D3D11_SUBRESOURCE_DATA init{src.get(), SRC_PITCH, H * SRC_PITCH};
    runner.runInitialCopy(&init, BPI);

    for (unsigned r = 0; r < H; ++r) {
      for (size_t c = 0; c < SRC_PITCH; ++c) {
        assert(dst[r * BPR + c] == pattern(r, c));
      }
      for (size_t c = SRC_PITCH; c < BPR; ++c) {
        assert(dst[r * BPR + c] == 0xAA);
      }
    }
  }

  // Case 3: SysMemPitch == bytes_per_row_ (256 == 256)
  {
    constexpr unsigned H = 8;
    constexpr size_t BPR = 256;
    constexpr size_t BPI = H * BPR;

    auto src = std::make_unique<uint8_t[]>(BPI);
    auto dst = std::make_unique<uint8_t[]>(BPI);
    for (size_t i = 0; i < BPI; ++i) src[i] = static_cast<uint8_t>(i & 0xFFu);

    DynamicLinearCopyRunner runner{
        BPI, BPR,
        std::make_unique<MockTexture>(MockTexture{H}),
        std::make_unique<MockAllocation>(MockAllocation{dst.get()}),
    };
    D3D11_SUBRESOURCE_DATA init{src.get(), BPR, BPI};
    runner.runInitialCopy(&init, BPI);
    assert(std::memcmp(dst.get(), src.get(), BPI) == 0);
  }

  // Case 4: pInitialData == nullptr
  {
    constexpr unsigned H = 4;
    constexpr size_t BPR = 64;
    constexpr size_t BPI = H * BPR;
    auto dst = std::make_unique<uint8_t[]>(BPI);
    std::memset(dst.get(), 0x55, BPI);
    DynamicLinearCopyRunner runner{
        BPI, BPR,
        std::make_unique<MockTexture>(MockTexture{H}),
        std::make_unique<MockAllocation>(MockAllocation{dst.get()}),
    };
    runner.runInitialCopy(nullptr, BPI);
    assert(dst[0] == 0x55 && dst[BPI - 1] == 0x55);
  }

  // Case 5: Unmap dispatches DynamicLinearTexture through release fence path
  {
    MockUnmapContext ctx;
    ID3D11Resource linear{ResourceKind::DynamicLinearTexture};
    ID3D11Resource staging{ResourceKind::Staging};
    ID3D11Resource dyn_tex{ResourceKind::DynamicTexture};
    ID3D11Resource other{ResourceKind::Other};

    ctx.Unmap(&linear, 0);
    assert(linear.linear_unmap_hits == 1 && !linear.unmapped && !linear.updated);

    ctx.Unmap(&staging, 0);
    assert(staging.unmapped && staging.linear_unmap_hits == 0);

    ctx.Unmap(&dyn_tex, 0);
    assert(dyn_tex.updated && dyn_tex.linear_unmap_hits == 0);

    ctx.Unmap(&other, 0);
    assert(other.linear_unmap_hits == 0);

    ctx.Unmap(nullptr, 0);
  }

  std::puts("PASS: DynamicLinearTexture pitch clamping (512>256, 128<256, 256==256, null) and Unmap release fence");
  return 0;
}
'''

    cpp_path = tmp_path / 'test_dynamic_linear_pitch.cpp'
    exe_path = tmp_path / 'test_dynamic_linear_pitch'
    cpp_path.write_text(harness, encoding='utf-8')

    cxx = os.environ.get('CXX', 'c++')
    comp, used_san = compile_with_sanitizer_fallback(cxx, cpp_path, exe_path)
    if comp.returncode != 0:
        print('FAIL: harness compile failed:\n' + comp.stderr)
        failures += 1
    else:
        check(True, f'harness compiled cleanly with -Wall -Wextra -Werror (ASan+UBSan={used_san})')
        run = subprocess.run([str(exe_path)], capture_output=True, text=True)
        print('  ' + run.stdout.strip())
        if run.returncode != 0:
            print('FAIL: harness execution failed:\n' + run.stderr)
            failures += 1
        else:
            check(True, 'compiled DynamicLinearTexture pitch & Unmap release-fence harness passed')

print('PASS' if failures == 0 else f'FAIL ({failures})')
sys.exit(1 if failures else 0)
