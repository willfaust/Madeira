#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""BC textures decode to the same texels in NEON as in scalar code
(build/dxmt-patches/0106-bcn-neon-decode.patch).

A GPU without BC sampling gets every BC1-BC5 and BC7 texture decoded on the
CPU by the thread that uploads it. The patch does that a block at a time in
NEON on ARM64 and ARM64EC; i386 and x64 builds keep the scalar decoder.

Checks that the D3D11 and the shared path both reach the new decoder, that the
64-bit runtime build applies the patches before anything compiles the decoder,
and then compiles the decoder without and with the patch and compares their
output, guard bytes included, under ASan and UBSan, with env.MADEIRA_BC_NEON
unset and at 0. On an x86-64 Linux host with aarch64-linux-gnu-g++ and
qemu-aarch64 the NEON code itself runs there (no sanitizers then):
- all kinds, sizes from 1x1 to 130x130, padded source and destination pitches,
  an exact-size source buffer and random blocks;
- all eight BC7 modes with every partition, rotation and index selector, and
  the reserved mode;
- every pair of BC4 endpoints, signed and unsigned, and every BC1 colour
  against others above, below and equal;
- a kind with no decoder.
"""
from pathlib import Path
import os, platform, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
patch = (root / 'build/dxmt-patches/0106-bcn-neon-decode.patch').read_text(encoding='utf-8')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


files = [l.split(' b/')[-1] for l in patch.splitlines() if l.startswith('diff --git')]
check(files == ['src/dxmt/dxmt_bcn.cpp', 'src/dxmt/dxmt_bcn.hpp', 'src/dxmt/dxmt_resource_initializer.cpp'],
      'touches the decoder and its D3D11 caller only')
runtime = (root / 'build/windows-runtime/build.sh').read_text(encoding='utf-8')
check(0 < runtime.index('build/dxmt-patches/apply.sh"') < runtime.index('meson compile') <
      runtime.index('build/madeira-d3d12/build-pe.sh"'),
      'the 64-bit runtime build applies the patches before it builds DXMT and the D3D12 runtime')

# One decoder per object: the pinned and the patched header define the same names.
WRAP = r'''
#include "dxmt_bcn.hpp"
#ifndef DXMT_BCN_NEON
#define DXMT_BCN_NEON 0
#endif
extern "C" int NAME(neon)() { return DXMT_BCN_NEON; }
extern "C" void NAME(decode)(const uint8_t *src, size_t src_pitch, uint8_t *dst, size_t dst_pitch, uint32_t w,
                             uint32_t h, int kind) {
  dxmt::bcn_decode_image(src, src_pitch, dst, dst_pitch, w, h, kind);
}
'''

MAIN = r'''
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#define DECODER(name) \
  extern "C" int name##_neon(); \
  extern "C" void name##_decode(const uint8_t *, size_t, uint8_t *, size_t, uint32_t, uint32_t, int);
DECODER(pinned) DECODER(patched)

static uint64_t g_state = 88172645463325252ull;
static uint32_t rnd() {
  g_state ^= g_state << 13; g_state ^= g_state >> 7; g_state ^= g_state << 17;
  return (uint32_t)(g_state >> 11);
}
static long g_blocks;

// Both decoders over one image. dst_pad < 0 passes pitch 0, "tightly packed".
static void compare(const std::vector<uint8_t> &src, size_t src_pitch, uint32_t w, uint32_t h, int kind, int dst_pad) {
  const uint32_t texel = kind == 4 || kind == 14 ? 1 : kind == 5 || kind == 15 ? 2 : 4;
  const size_t pitch = (size_t)w * texel + (dst_pad > 0 ? dst_pad : 0);
  std::vector<uint8_t> want(pitch * h, 0xA5), got(pitch * h, 0xA5);
  pinned_decode(src.data(), src_pitch, want.data(), dst_pad < 0 ? 0 : pitch, w, h, kind);
  patched_decode(src.data(), src_pitch, got.data(), dst_pad < 0 ? 0 : pitch, w, h, kind);
  if (want != got) {
    size_t at = 0;
    while (want[at] == got[at]) ++at;
    std::printf("kind %d %ux%u src pitch %zu dst pitch %zu: byte %zu is %u, want %u; first block", kind, w, h,
                src_pitch, pitch, at, got[at], want[at]);
    for (size_t i = 0; i < 16 && i < src.size(); ++i) std::printf(" %02x", src[i]);
    std::puts("");
    std::exit(1);
  }
  g_blocks += (long)((w + 3) / 4) * ((h + 3) / 4);
}

// The unary mode prefix, then `header` in the bits after it. Mode 8 is reserved.
static void bc7_mode(uint8_t *blk, int mode, uint32_t header) {
  uint32_t low;
  std::memcpy(&low, blk, 4);
  const int bits = mode < 8 ? 8 : 0;   // partition + rotation + index selector: 6 at most
  low &= mode < 8 ? ~((1u << (mode + 1 + bits)) - 1) : ~0xffu;
  if (mode < 8) low |= (1u << mode) | (header & 0xff) << (mode + 1);
  std::memcpy(blk, &low, 4);
}

static void image(uint32_t w, uint32_t h, int kind, size_t src_pad, int dst_pad) {
  const size_t blk = kind == 1 || kind == 4 || kind == 14 ? 8 : 16, across = (w + 3) / 4, down = (h + 3) / 4;
  const size_t pitch = across * blk + src_pad;
  std::vector<uint8_t> src(pitch * down - src_pad);   // the last row ends with its last block
  for (auto &b : src) b = (uint8_t)rnd();
  if (kind == 7)
    for (size_t y = 0; y < down; ++y)
      for (size_t x = 0; x < across; ++x) bc7_mode(&src[y * pitch + x * blk], rnd() % 9, rnd());
  compare(src, pitch, w, h, kind, dst_pad);
}

int main() {
  if (pinned_neon() || patched_neon() != EXPECT_NEON) { std::puts("wrong decoder selected"); return 1; }
  const int kinds[] = {1, 2, 3, 4, 14, 5, 15, 7};
  for (int kind : kinds) {
    for (uint32_t w = 1; w <= 9; ++w)
      for (uint32_t h = 1; h <= 9; ++h)
        for (int pad = -1; pad < 14; pad += 7) image(w, h, kind, (w + h) % 3 * 5, pad);
    for (int i = 0; i < 300; ++i) image(1 + rnd() % 130, 1 + rnd() % 130, kind, rnd() % 40, (int)(rnd() % 40) - 1);
  }

  // Every BC7 mode with every value of the partition/rotation/selector field.
  for (int mode = 0; mode <= 8; ++mode)
    for (uint32_t header = 0; header < 256; ++header) {
      std::vector<uint8_t> src(16 * 64);
      for (auto &b : src) b = (uint8_t)rnd();
      for (int i = 0; i < 64; ++i) bc7_mode(&src[i * 16], mode, header);
      std::memset(&src[mode < 8 ? 4 : 1], 0xff, mode < 8 ? 12 : 15);
      if (mode < 8) std::memset(&src[16 + 4], 0, 12);
      compare(src, 16 * 64, 256, 4, 7, -1);
    }

  // Every endpoint pair, every index.
  for (int a = 0; a < 256; ++a) {
    std::vector<uint8_t> src(256 * 8);
    for (int b = 0; b < 256; ++b) {
      const uint8_t blk[8] = {(uint8_t)a, (uint8_t)b, 0x88, 0xC6, 0xFA, 0x77, 0x39, 0x05};
      std::memcpy(&src[b * 8], blk, 8);
    }
    compare(src, 256 * 8, 1024, 4, 4, -1);
    compare(src, 256 * 8, 1024, 4, 14, -1);
  }
  for (uint32_t c0 = 0; c0 < 65536; c0 += 256) {
    std::vector<uint8_t> src(256 * 16 * 8);
    for (uint32_t i = 0; i < 256 * 16; ++i) {
      const uint32_t a = c0 + i / 16, b = i % 16 == 0 ? a : rnd() & 0xffff;
      const uint8_t blk[8] = {(uint8_t)a, (uint8_t)(a >> 8), (uint8_t)b, (uint8_t)(b >> 8), 0xE4, 0x1B, 0xB1, 0x4E};
      std::memcpy(&src[i * 8], blk, 8);
    }
    compare(src, 256 * 8, 1024, 64, 1, -1);
  }

  image(16, 16, 6, 0, -1);   // BC6H has no decoder: zeroes, as before
  std::fprintf(stderr, "%ld blocks\n", g_blocks);
  std::puts("ok");
}
'''


def run(*command, cwd=None, env=None):
    r = subprocess.run([str(c) for c in command], cwd=cwd, env=env, capture_output=True, text=True)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-4000:])
    return r


def compare_decoders(folder, pinned, patched):
    neon = platform.machine() in ('arm64', 'aarch64')
    runner = []
    cross, qemu = shutil.which('aarch64-linux-gnu-g++'), shutil.which('qemu-aarch64')
    cxx = shutil.which('c++') or shutil.which('clang++') or shutil.which('g++')
    flags = ['-std=c++17', '-O1', '-g', '-Wall', '-Wextra']   # C++17: build-pe.sh's level
    if not neon and cross and qemu:
        neon, cxx, runner = True, cross, [qemu]
        flags += ['-static', '-O2']
    elif sys.platform != 'win32':
        flags += ['-fsanitize=address,undefined', '-fno-sanitize-recover=all']
    (folder / 'wrap.cpp').write_text(WRAP)
    (folder / 'main.cpp').write_text(MAIN)
    objects = []
    for name, source in [('pinned', pinned), ('patched', patched)]:
        # A namespace each, so neither object can end up with the other's functions.
        define = ['-Ddxmt=dxmt_' + name, '-DNAME(x)=' + name + '_##x', '-I', source / 'src/dxmt']
        for unit in [folder / 'wrap.cpp', source / 'src/dxmt/dxmt_bcn.cpp']:
            objects.append(folder / (name + '-' + unit.stem + '.o'))
            if run(cxx, *flags, *define, '-c', unit, '-o', objects[-1]).returncode != 0:
                return False
    if run(cxx, *flags, '-DEXPECT_NEON=%d' % neon, folder / 'main.cpp', *objects, '-o', folder / 'compare').returncode != 0:
        return False
    if not neon:
        print('note: not an ARM64 host, so the patched decoder is the scalar one here')
    for off in (False, True):
        env = dict(os.environ)
        env.pop('MADEIRA_BC_NEON', None)
        if off:
            env['MADEIRA_BC_NEON'] = '0'
        r = run(*runner, folder / 'compare', env=env)
        print(r.stderr.strip()[-2000:] + (' with MADEIRA_BC_NEON=0' if off else ''))
        if r.returncode != 0 or r.stdout.strip() != 'ok':
            return False
    return True


with tempfile.TemporaryDirectory() as tmp:
    folder = Path(tmp)
    # The tree may hold the patch already (a source zip does) or not (a fresh checkout).
    trees = {name: folder / name for name in ('pinned', 'patched')}
    for tree in trees.values():
        shutil.copytree(root / 'dxmt/src/dxmt', tree / 'src/dxmt')
    path = root / 'build/dxmt-patches/0106-bcn-neon-decode.patch'
    if 'bcn_decode_image_neon' in (root / 'dxmt/src/dxmt/dxmt_bcn.cpp').read_text(encoding='utf-8'):
        done = run('patch', '-p1', '-R', '-s', '-i', path, cwd=trees['pinned'])
    else:
        done = run('patch', '-p1', '-s', '-i', path, cwd=trees['patched'])
    check(done.returncode == 0, 'the patch fits this dxmt')
    source = (trees['patched'] / 'src/dxmt/dxmt_resource_initializer.cpp').read_text(encoding='utf-8')
    body = source[source.index('void bc_decode_image('):source.index('void bc_decode_image_half(')]
    check('bcn_decode_image(src, src_pitch, dst, 0, width, height, kind);' in body and 'for (' not in body,
          'the D3D11 path uses the shared decoder')
    check(compare_decoders(folder, trees['pinned'], trees['patched']),
          'the patched decoder writes the same bytes as the scalar one')

print('PASS' if failures == 0 else 'FAILED (%d)' % failures)
sys.exit(1 if failures else 0)
