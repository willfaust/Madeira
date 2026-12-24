// SPDX-License-Identifier: GPL-3.0-only
// Portions copyright 2026 thebcd69 (BCD), https://github.com/thebcd69/bcd-games (GPL-3.0-only), modified for Madeira on 2026-12-23.
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
//
// Screen effects: one Metal pass over the finished picture, just before it is shown.
// ScreenEffects.swift sets the values; dxmt/src/winemetal/unix/winemetal_unix.c calls the two hooks.

#ifndef MADEIRA_SCREEN_EFFECTS_ENGINE_H
#define MADEIRA_SCREEN_EFFECTS_ENGINE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MadeiraScreenEffectsParams {
    float sharpen;      /* 0 ... 1 */
    float vibrance;     /* -1 ... 1 */
    float contrast;     /* -0.5 ... 0.5 */
    float brightness;   /* -0.5 ... 0.5 */
    float gamma;        /* 0.5 ... 2.5, 1 = unchanged */
    float vignette;     /* 0 ... 1 */
    float bloom;        /* 0 ... 1 */
    float crt;          /* 0 ... 1 */
    float lut_strength; /* 0 ... 1 */
    int fxaa;
} MadeiraScreenEffectsParams;

/* The app's side. NULL params = no effects. */
void madeira_sfx_set_params(const MadeiraScreenEffectsParams *params);
/* size x size x size RGBA8 entries, red fastest; size 0 = no colour table. */
void madeira_sfx_set_lut(int size, const uint8_t *rgba, const float domain_min[3], const float domain_max[3]);
/* No effects, no colour table; the copy of the picture is given back. */
void madeira_sfx_reset(void);

/* The present path's side (weak there: a winemetal linked without the app has no effects). */
int madeira_sfx_wanted(void);
/* The effects on the drawable's picture, encoded on cb (id<MTLCommandBuffer>) before the drawable is
 * presented. 1 = encoded, 0 = the picture stays as it is. */
int madeira_sfx_apply(void *cb, void *drawable);

#ifdef __cplusplus
}
#endif

#endif
