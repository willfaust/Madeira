/*
 * Invariants of the audio clock and ring arithmetic (Upstream Madeira #655, TimmyTurner51).
 * Build/run: tests/host/test-audio-clock-guard.sh
 */
#include <assert.h>
#include <stdio.h>

#include "../../build/ntdll-unix/audio_clock_guard.h"

static void test_frames_ahead(void)
{
    assert(ios_frames_ahead(120, 100) == 20);
    assert(ios_frames_ahead(100, 100) == 0);
    assert(ios_frames_ahead(100, 120) == 0);
    assert(ios_frames_ahead(0, 1) == 0);
    assert(ios_frames_ahead(4800, 0) == 4800);
    printf("ok    ios_frames_ahead\n");
}

static void test_padding_frames(void)
{
    const uint64_t cap = 4800;

    assert(ios_padding_frames(100, 0, cap) == 100);
    assert(ios_padding_frames(999999, 0, cap) == cap);
    assert(ios_padding_frames(0, 100, cap) == 0);
    assert(ios_padding_frames(50, 5000, cap) == 0);
    assert(ios_padding_frames(10, 0, 0) == 0);
    printf("ok    ios_padding_frames\n");
}

static void test_clock_hold(void)
{
    uint32_t back = 12345;

    assert(ios_clock_hold(150, 100, &back) == 150);
    assert(back == 0);
    assert(ios_clock_hold(100, 100, &back) == 100);
    assert(back == 0);
    assert(ios_clock_hold(60, 100, &back) == 100);
    assert(back == 40);
    assert(ios_clock_hold(0, 5000000000ull, &back) == 5000000000ull);
    assert(back == 0xffffffffu);
    assert(ios_clock_hold(0, 10, NULL) == 10);
    printf("ok    ios_clock_hold\n");
}

static void test_monotonic_across_flips(void)
{
    uint32_t backs = 0, back_max = 0;
    uint64_t reported = 0;
    uint64_t play = 0;
    uint64_t fallback = 0;
    int i;

    for (i = 0; i < 1000; i++) {
        uint64_t cand;
        uint32_t back = 0;

        play += 480;
        fallback += 700;
        cand = (i % 3 == 0) ? fallback : play;

        {
            uint64_t next = ios_clock_hold(cand, reported, &back);
            assert(next >= reported);
            reported = next;
        }
        if (back) {
            backs++;
            if (back > back_max) back_max = back;
        }
    }

    assert(backs > 0);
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
