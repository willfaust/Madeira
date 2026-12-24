/* LGPL-2.1-or-later: part of the Wine unix side (see docs/LICENSING.md). */
/* [vk-bc-emul] C entry for DXMT's BCn decoders (dxmt/src/dxmt/dxmt_bcn.hpp and
 * dxmt_bcn.cpp, compiled next to this file by build/win32u-unix/build.sh). The
 * kind tags are DXMT's: 1=BC1 2=BC2 3=BC3 4=BC4u 5=BC5u 7=BC7 14=BC4s 15=BC5s.
 * dst_pitch 0 = tightly packed. */
#include <cstddef>
#include <cstdint>
#include "dxmt_bcn.hpp"

extern "C" void madeira_vkbc_decode(const uint8_t *src, size_t src_pitch, uint8_t *dst, size_t dst_pitch,
                                    uint32_t width, uint32_t height, int kind) {
  dxmt::bcn_decode_image(src, src_pitch, dst, dst_pitch, width, height, kind);
}
