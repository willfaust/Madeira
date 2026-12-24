/* SPDX-License-Identifier: GPL-3.0-or-later
 * Part of tests/host/check-video-frames.py: the plain C rules of VideoFrames.m (pure.inc). */
#include <math.h>
#include <stdio.h>
#include "pure.inc"
static int failed;
static void expect(int ok, const char *what) { printf("%s: %s\n", ok ? "PASS" : "FAIL", what); failed += !ok; }
int main(void) {
  unsigned both[2] = { VF_420V, VF_420F }, all[3] = { VF_420V, VF_BGRA, VF_420F }, odd[1] = { 1 };
  int linear, stall;
  expect(vf_count(1, 1.0 / 30, 60, 0) == 1 && vf_count(1, 1.0 / 60, 120, 0) == 1, "30 on a 60 Hz screen and 60 on a 120 Hz screen get one picture");
  expect(vf_count(3, 1.0 / 30, 120, 0) == 3 && vf_count(3, 1.0 / 30, 60, 0) == 1 && vf_count(3, 1.0 / 60, 120, 0) == 1, "three only where the screen can show them, else one");
  expect(vf_count(3, 1.0 / 60, 60, 0) == 0 && vf_count(1, 1.0 / 45, 60, 0) == 0, "none where the screen has no room");
  expect(vf_count(1, 1.0 / 30, 60, 1) == 0 && vf_count(0, 1.0 / 30, 120, 0) == 0 && vf_count(1, 0.0, 120, 0) == 0, "none while the worker is behind, off, or before the rate is known");
  expect(vf_count(1, 1.0 / 30, 0, 0) == 1, "a screen of unknown rate counts as 60 Hz");
  expect(vf_offset(1, 1, 0.04) == 0.0 && fabs(vf_offset(2, 1, 0.04) - 0.02) < 1e-9, "one picture: the game's frame half a frame later");
  expect(fabs(vf_offset(4, 3, 0.04) - 0.03) < 1e-9 && fabs(vf_offset(9, 3, 0.04) - 0.03) < 1e-9 && vf_offset(3, 0, 0.04) == 0.0, "three pictures: even steps");
  expect(vf_pick(all, 3) == VF_BGRA && vf_pick(both, 2) == VF_420F && vf_pick(odd, 1) == 0 && vf_pick(odd, 0) == 0, "the pixel format");
  expect(vf_layer_format(80, &linear) && !linear && vf_layer_format(81, &linear) && linear && vf_layer_format(71, &linear) && linear && !vf_layer_format(94, &linear) && !vf_layer_format(115, &linear), "8-bit pictures only");
  expect(vf_frame_time(0.0, 5000.0, 1, &stall) == 0.0 && stall, "the first frame has no frame before it");
  expect(vf_frame_time(0.03, 0.5, 0, &stall) <= 0.08 && stall && fabs(vf_frame_time(0.0, 0.033, 0, &stall) - 0.033) < 1e-9 && !stall, "a pause is no neighbour; the second frame sets the time");
  return failed != 0;
}
