// SPDX-License-Identifier: GPL-3.0-only
// Portions copyright 2026 thebcd69 (BCD), https://github.com/thebcd69/bcd-games (GPL-3.0-only), modified for Madeira on 2026-12-23.
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
//
// Video frames: iOS 26's own video frame interpolation (VideoToolbox) makes one or three pictures between
// every two frames of a Direct3D game. Library.swift starts and ends it; the present path in
// dxmt/src/winemetal/unix/winemetal_unix.c calls the three hooks.

#ifndef MADEIRA_VIDEO_FRAMES_H
#define MADEIRA_VIDEO_FRAMES_H

#ifdef __cplusplus
extern "C" {
#endif

/* The app's side. */
/* 1 when this device and iOS can do it. The first call loads VideoToolbox. */
int madeira_vframes_supported(void);
/* pictures between two frames: 1 or 3; 0 = none, and the memory goes back. At any time, also while a game draws. */
void madeira_vframes_set(int pictures);
/* 0 not in use, 1 the model is loading, 2 ready but no picture in the last second, 3 making
 * pictures, 4 not possible (why). Any pointer may be NULL. */
int madeira_vframes_status(double *game_fps, double *made_fps, double *pair_ms, char *why, int why_size);

/* The present path's side (weak there). */
/* nextDrawable: 0 = not followed, take the layer's own drawable; 1 = *out is a stand-in for it (autoreleased);
 * -1 = no picture free, this frame is dropped. panel_hz: the rate the screen is held at,
 * 0 = not known, -1 = no pictures for now. */
int madeira_vframes_next(void *layer, int panel_hz, void **out);
/* presentDrawable: 1 = `drawable` is a stand-in and will be presented once cb is committed. min_duration: the
 * present call's own, 0 = none. */
int madeira_vframes_present(void *cb, void *drawable, double min_duration);
/* Right after any commit. */
void madeira_vframes_committed(void *cb);

#ifdef __cplusplus
}
#endif

#endif
