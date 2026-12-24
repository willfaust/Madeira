// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 thebcd69 (BCD)
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
// Modified for Madeira on 2026-12-23 (see midi_out_ios.c).
//
// MIDI output: midi_out_ios.c answers winmm's MIDI messages and makes the sound, audio_null_ios.c mixes it into
// Madeira's one output endpoint. Off: env.MADEIRA_MIDI = 0.
#ifndef MADEIRA_MIDI_OUT_IOS_H
#define MADEIRA_MIDI_OUT_IOS_H

#include <stdint.h>

/* midi_out_ios.c, for audio_null_ios.c. `args` is mmdevapi's argument block in the caller's width. */
int  madeira_midi_available(void);                 /* MIDI is on and a sound bank exists. Loads nothing. */
void madeira_midi_out_message(void *args, int wide);
void madeira_midi_none_message(void *args, int wide, int has_notify);   /* MIDI in and aux: zero devices */
void madeira_midi_process_ended(void *peb);        /* the program closed winmm, exited or was ended */
void madeira_midi_render(float *out, uint32_t frames, uint32_t channels);   /* real-time thread: adds to `out` */

/* audio_null_ios.c, for midi_out_ios.c. */
uint32_t madeira_audio_midi_begin(void);           /* the endpoint counts MIDI as a client; its rate, 0 = no endpoint */
int      madeira_audio_midi_end(void);             /* 1: the render thread is out of madeira_midi_render for good */

#endif
