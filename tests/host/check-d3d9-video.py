#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise DXMT's D3D9 video layout, conversion and local handle lifetime without a GPU."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile

import dxmt_patched

src = dxmt_patched.root() / 'dxmt/src'
device = (src / 'd3d9/d3d9_device.cpp').read_text()
surface = (src / 'd3d9/d3d9_surface.cpp').read_text()
formats = (src / 'd3d9/d3d9_format.hpp').read_text()
video = (src / 'dxmt/dxmt_nv12.hpp').read_text()
d11 = (src / 'd3d11/d3d11_texture_device.cpp').read_text()


def section(text, start, stop):
    begin = text.index(start)
    return text[begin:text.index(stop, begin)]


# Use the production helpers, the allocation branch up to guest_alloc and
# the registry with a counting stand-in for the retained Metal object.
source = r'''
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <cstdlib>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#define __arm64ec__ 1
#define __declspec(x)
#define WINAPI
using UINT = unsigned;
using HANDLE = void *;
using obj_handle_t = uint64_t;
struct RECT { int left, top, right, bottom; };
namespace env {
std::string getEnvVar(const char *key) { auto v = std::getenv(key); return v ? v : ""; }
}
''' + section(video, 'inline bool\nD3D9VideoEnabled()', '#endif') + section(
    formats, 'inline bool\nIsFullVideoRect(', '\n}\n') + '\n}\n' + section(
    device, 'static void\nconvertVideoFrame(', '#endif') + r'''
enum { D3DFMT_NV12, D3DFMT_YUY2, D3DPOOL_DEFAULT, D3DPOOL_SCRATCH, D3DERR_INVALIDCALL = -1 };
bool IsDepthStencilFormat(int) { return false; }
unsigned D3DFormatLockPitch(int fmt, unsigned w) { assert(fmt == D3DFMT_YUY2); return w * 2; }
unsigned D3DFormatRowCount(int, unsigned h) { return h; }
int64_t allocation(int Format, unsigned Width, unsigned Height, int Pool = D3DPOOL_DEFAULT) {
''' + section(device, '  bool video = false;', '    void *backing = user_memory;') + r'''
    return mirror_bytes;
  }
  return 0;
}
struct WMTTextureInfo { uint64_t gpu_resource_id; unsigned mach_port; };
unsigned retains = 0;
namespace WMT {
struct Texture {
  obj_handle_t handle;
  void retain() { ++retains; }
};
}
struct Backing {
  uint64_t gpuResourceID = 42;
  Backing *current() { return this; }
};
struct MTLD3D9Surface {
  uint32_t m_videoHandle = 0;
  Backing storage;
  Backing *m_dxmtTexture = &storage;
  WMT::Texture m_texture{77};
  HANDLE shareVideoTarget(WMTTextureInfo);
  ~MTLD3D9Surface();
};
''' + section(surface, 'namespace {\nstruct VideoTarget', '#endif') + section(
    surface, 'MTLD3D9Surface::~MTLD3D9Surface() {', '#ifdef _WIN32') + r'''
}

int main(int argc, char **) {
  if (argc == 1) {
    assert(!D3D9VideoEnabled());
    assert(!allocation(D3DFMT_NV12, 1280, 720) && !allocation(D3DFMT_YUY2, 1280, 720));
    return 0;
  }
  assert(D3D9VideoEnabled());
  assert(allocation(D3DFMT_NV12, 1280, 720) == 1382400);
  assert(allocation(D3DFMT_YUY2, 1280, 720) == 1843200);
  assert(allocation(D3DFMT_NV12, 960, 544) == 783360);
  assert(allocation(D3DFMT_NV12, 2, 2) == 12);
  assert(allocation(D3DFMT_NV12, 3, 2) < 0 && allocation(D3DFMT_NV12, 2, 3) < 0);
  assert(allocation(D3DFMT_YUY2, 3, 2) < 0);
  assert(!allocation(D3DFMT_YUY2, 1280, 720, D3DPOOL_SCRATCH));
  RECT full{0,0,2,2}, crop{0,0,1,2}, offset{1,0,2,2};
  assert(IsFullVideoRect(nullptr, 2, 2) && IsFullVideoRect(&full, 2, 2));
  assert(!IsFullVideoRect(&crop, 2, 2) && !IsFullVideoRect(&offset, 2, 2));

  // Padded luma and chroma rows, with a different chroma pair below row 2.
  uint8_t planar[] = {16,235,0,0, 235,16,0,0, 63,63,0,0, 63,63,0,0, 128,128,0,0, 102,240,0,0};
  uint8_t packed[] = {16,128,235,128, 235,128,16,128, 63,102,63,240, 63,102,63,240};
  std::vector<uint8_t> a(32), b(32);
  convertVideoFrame(planar, 4, a.data(), 2, 4, false);
  convertVideoFrame(packed, 4, b.data(), 2, 4, true);
  assert(a == b);
  assert(a[0] == 0 && a[1] == 0 && a[2] == 0 && a[3] == 255);
  assert(a[4] == 255 && a[5] == 255 && a[6] == 255 && a[7] == 255);
  assert(a[16] <= 1 && a[17] <= 1 && a[18] >= 254 && a[19] == 255);

  WMTTextureInfo info{};
  uintptr_t id;
  assert(!IsD3D9VideoHandle(0) && !IsD3D9VideoHandle(0x40000001u) && !IsD3D9VideoHandle(0xc0000001u));
  assert(!IsD3D9VideoHandle(0x120000001ull));
  {
    MTLD3D9Surface target;
    id = uintptr_t(target.shareVideoTarget({0, 123}));
    assert(IsD3D9VideoHandle(id));
    assert(!DXMTOpenD3D9VideoTarget(id, nullptr) && !DXMTOpenD3D9VideoTarget(id + 1, &info));
    assert(DXMTOpenD3D9VideoTarget(id, &info) == 77 && info.gpu_resource_id == 42 && !info.mach_port);
    assert(DXMTOpenD3D9VideoTarget(id, &info) == 77 && retains == 2);
  }
  assert(!DXMTOpenD3D9VideoTarget(id, &info) && retains == 2 && videoTargets.empty());
  MTLD3D9Surface next;
  assert(uintptr_t(next.shareVideoTarget({})) != id && !DXMTOpenD3D9VideoTarget(id, &info));
  nextVideoTarget = 0x40000000u;
  MTLD3D9Surface exhausted;
  assert(!exhausted.shareVideoTarget({}));
}
'''

assert 'GetProcAddress(module, "DXMTOpenD3D9VideoTarget")' in d11
assert 'IsD3D9VideoHandle(id) && D3D9VideoEnabled()' in d11
assert 'Format == D3DFMT_X8R8G8B8 && sampleCount == 1 && D3D9VideoEnabled() && !*pSharedHandle' in device
assert 'dst->isVideoTarget()' in device and 'return finishVideoFrame()' in device
with tempfile.TemporaryDirectory() as tmp:
    cpp = Path(tmp) / 'video.cpp'
    binary = Path(tmp) / 'video'
    cpp.write_text(source)
    subprocess.run([*shlex.split(os.environ.get('CXX', 'c++')), '-std=c++17', '-O2', '-pthread',
                    str(cpp), '-o', str(binary)], check=True)
    env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_D3D9_NV12'}
    subprocess.run([binary], env={**env, 'MADEIRA_NV12': '1'}, check=True)
    subprocess.run([binary, 'on'], env={**env, 'MADEIRA_D3D9_NV12': '1'}, check=True)
print('PASS: D3D9 video opt-in, surface layout, chroma, full frames and shared handle lifetime')
