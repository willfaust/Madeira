/*
 * SPDX-License-Identifier: LGPL-2.1-or-later
 * Portions copyright 2026 TimmyTurner51: taken from https://github.com/willfaust/Madeira (pull request #655) under LGPL-2.1-or-later.
 * Taken for Madeira on Dec 11 2026 via BCD 0.1.1009 by thebcd69 (https://github.com/thebcd69/bcd-games, commit 438afa4),
 * file unchanged except this line and the next. madeira fix-marker: bcd-audio-clock-guard-1
 *
 * The arithmetic that keeps the audio clock and the ring honest.
 *
 * Kept here, apart from the AudioUnit plumbing, so a host test can assert the
 * invariants directly instead of restating them (tests/host/test-audio-clock-guard.c).
 *
 * Why these exist. play_pos is the frame the real-time callback is about to
 * consume; write_pos is the frame the game has produced. Both are uint64_t and
 * the difference is taken unsigned, so the one ordering that must not happen --
 * play past write -- wraps to ~2^64 instead of going negative. Every place that
 * subtracted them used to inherit that:
 *
 *   the mixer   avail = wr - play  -> never looked short, so it read
 *               (play + n) % cap = frames the writer had not produced yet, which
 *               modulo the ring is OLD audio: the segment plays again.
 *   padding     pad = wr - play    -> reported the ring as FULL, so the client
 *               stopped submitting and never restarted.
 *   position    answered from two clocks that are not continuous, so an audio
 *               session event could step the number backwards, which an engine
 *               reads as its timeline rewinding and re-render/re-submit.
 *
 * Each helper collapses the impossible ordering to the safe reading.
 */
#ifndef MADEIRA_AUDIO_CLOCK_GUARD_H
#define MADEIRA_AUDIO_CLOCK_GUARD_H

#include <stdint.h>

/* Frames the writer is ahead of the reader; the impossible ordering is empty,
 * never ~2^64. */
static inline uint64_t ios_frames_ahead(uint64_t wr, uint64_t play)
{
    return wr > play ? wr - play : 0;
}

/* Frames to report as queued. Never more than the ring can hold. */
static inline uint64_t ios_padding_frames(uint64_t wr, uint64_t play, uint64_t cap)
{
    uint64_t pad = ios_frames_ahead(wr, play);
    return pad > cap ? cap : pad;
}

/* The value to answer IAudioClock with. It may not decrease: a stall is
 * something an audio engine tolerates, a rewind is not. When it is held, *back
 * receives the size of the step that was absorbed (saturated to 32 bits) so the
 * caller can count and size the rewind it prevented. */
static inline uint64_t ios_clock_hold(uint64_t cand, uint64_t prev, uint32_t *back)
{
    if (cand < prev) {
        uint64_t d = prev - cand;
        if (back) *back = d > 0xffffffffull ? 0xffffffffu : (uint32_t)d;
        return prev;
    }
    if (back) *back = 0;
    return cand;
}

#endif /* MADEIRA_AUDIO_CLOCK_GUARD_H */
