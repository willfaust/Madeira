/*
 * Invariants of the audio clock and ring arithmetic.
 *
 * Build/run: tests/host/test-audio-clock-guard.sh
 *
 * Each case below is an ordering that must not occur but does when a Reset lands
 * between two cursor stores or when the suspend drain advances play_pos while the
 * AudioUnit is still delivering. Before the guard each of these produced a
 * wrapped uint64 and a wrong-but-plausible answer, which is why the failures were
 * audible (replayed audio, a client that stopped refilling) rather than logged.
 */
#include <assert.h>
#include <stdio.h>

#include "../../build/ntdll-unix/audio_clock_guard.h"

static void test_frames_ahead(void)
{
    /* ordinary */
    assert(ios_frames_ahead(120, 100) == 20);
    assert(ios_frames_ahead(100, 100) == 0);

    /* the impossible ordering: play past write. Must be EMPTY, not ~2^64.
     * The old expression returned UINT64_MAX - 19 here. */
    assert(ios_frames_ahead(100, 120) == 0);
    assert(ios_frames_ahead(0, 1) == 0);

    /* a full ring is not special-cased: it is just a difference */
    assert(ios_frames_ahead(4800, 0) == 4800);
    printf("ok    ios_frames_ahead\n");
}

static void test_padding_frames(void)
{
    const uint64_t cap = 4800;

    /* ordinary padding, and a full ring clamped to capacity */
    assert(ios_padding_frames(100, 0, cap) == 100);
    assert(ios_padding_frames(999999, 0, cap) == cap);

    /* the wrap case. The old clamp reported cap ("FULL"), so the client stopped
     * submitting for good. Empty makes it refill and recover. */
    assert(ios_padding_frames(0, 100, cap) == 0);
    assert(ios_padding_frames(50, 5000, cap) == 0);

    /* a zero-capacity stream (not yet initialised) must not divide or report */
    assert(ios_padding_frames(10, 0, 0) == 0);
    printf("ok    ios_padding_frames\n");
}

static void test_clock_hold(void)
{
    uint32_t back = 12345;

    /* forward motion passes through untouched */
    assert(ios_clock_hold(150, 100, &back) == 150);
    assert(back == 0);

    /* no motion passes through */
    assert(ios_clock_hold(100, 100, &back) == 100);
    assert(back == 0);

    /* a rewind is held at the previous value and its size is reported */
    assert(ios_clock_hold(60, 100, &back) == 100);
    assert(back == 40);

    /* a huge step (the ~2^64 signature) saturates instead of overflowing */
    assert(ios_clock_hold(0, 5000000000ull, &back) == 5000000000ull);
    assert(back == 0xffffffffu);

    /* a null out-param must not crash: callers that only want the value */
    assert(ios_clock_hold(0, 10, NULL) == 10);

    printf("ok    ios_clock_hold\n");
}

/* The property that matters: over any sequence of source flips, the number the
 * game sees never decreases. This is the whole point -- an engine re-renders when
 * it does. Simulates live (hardware count) alternating with a fallback that is
 * ahead of it, which is what the two independent clocks produced. */
static void test_monotonic_across_flips(void)
{
    uint32_t backs = 0, back_max = 0;
    uint64_t reported = 0;
    uint64_t play = 0;      /* hardware clock */
    uint64_t fallback = 0;  /* wall-clock synthesis, free to run ahead */
    int i;

    for (i = 0; i < 1000; i++) {
        uint64_t cand;
        uint32_t back = 0;

        /* both clocks advance, the fallback faster (it counts through underruns) */
        play += 480;
        fallback += 700;

        /* alternate which one answers, as an AudioUnit being rebuilt does */
        cand = (i % 3 == 0) ? fallback : play;

        {
            uint64_t next = ios_clock_hold(cand, reported, &back);
            assert(next >= reported);         /* never decreases: the property */
            reported = next;
        }
        if (back) {
            backs++;
            if (back > back_max) back_max = back;
        }
    }

    assert(backs > 0);        /* the scenario really does rewind; else the test is vacuous */
    assert(back_max > 0);
    printf("ok    monotonic across 1000 source flips (%u absorbed, worst %u frames)\n",
           backs, back_max);
}

int main(void)
{
    test_frames_ahead();
    test_padding_frames();
    test_clock_hold();
    test_monotonic_across_flips();
    printf("all checks passed\n");
    return 0;
}
