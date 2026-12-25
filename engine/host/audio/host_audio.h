// The guest's sound, played by the app. GPL-3.0-or-later WITH the Madeira
// Converter Exception, version 1; see LICENSE-EXCEPTION.md.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// What a program wrote to its sound device (kernel/linux/oss.js): `stream`
// names the open device, fmt is OSS's (AFMT_*), interleaved. n 0: it's closed.
void madeira_audio_write(int stream, int fmt, int channels, int rate, const uint8_t *bytes, uint32_t n);
// A session is over: nothing plays any more.
void madeira_audio_reset(void);

// Madeira in the background (BackgroundRun.swift): keep the output running
// with nothing to play (keepalive), silent (mute), or stop it so that iOS can
// suspend the app (halt). 1 when it runs.
int madeira_audio_background(int keepalive, int mute, int halt);
// Start again after an interruption (a call) ended.
void madeira_audio_resume_after_interruption(void);
// Restart an output that should run and played nothing since the last call (1: it was restarted).
int madeira_audio_check(void);

#ifdef __cplusplus
}
#endif
