/* SPDX-License-Identifier: GPL-3.0-only
 * Copyright 2026 thebcd69 (BCD); BCD Material: additional terms under GPL-3.0 section 7 apply, see LICENSE-BCD.md.
 * Modified for Madeira in December 2026. The frame-rate limit while frames are added, cut out of winemetal_unix.c. */
#include <stdio.h>
#include "pacing.inc"
static int fails;
static void expect(int c, const char *m) { printf("%s %s\n", c ? "ok  " : "FAIL", m); if (!c) fails++; }
int main(void) {
  int m, s, ok = 1;
  for (m = 0; m <= 4; m++) for (s = -1; s <= 1; s++) ok &= madeira_lsfg_present_mode(m, s, 120) == m && madeira_lsfg_present_mode(m, s, 0) == m;
  expect(ok, "no frames added (1 or less): every mode is the game's own");
  expect(madeira_lsfg_present_mode(3, 2, 120) == 1, "30 with one frame added runs as the 60 limit");
  expect(madeira_lsfg_present_mode(1, 2, 120) == 0, "60 with one added on a 120 Hz screen: the screen's top rate");
  expect(madeira_lsfg_present_mode(3, 4, 120) == 0, "30 with three added on a 120 Hz screen: the screen's top rate");
  expect(madeira_lsfg_present_mode(4, 2, 120) == 0 && madeira_lsfg_present_mode(3, 3, 120) == 0, "80 and 90 have no limit of their own: the screen's top rate");
  expect(madeira_lsfg_present_mode(3, 2, 60) == 0, "30 with one added on a 60 Hz screen: the screen's top rate (60)");
  expect(madeira_lsfg_present_mode(3, 2, 0) == 1 && madeira_lsfg_present_mode(1, 2, 0) == 0, "screen rate not known: 60 as a limit, anything above as the top rate");
  expect(madeira_lsfg_present_mode(0, 3, 120) == 0 && madeira_lsfg_present_mode(2, 3, 120) == 2, "the screen's top rate and no limit stay what they are");
  return fails ? 1 : 0;
}
