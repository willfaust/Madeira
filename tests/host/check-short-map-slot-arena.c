/* SPDX-License-Identifier: LGPL-2.1-or-later
 * short-map-slot-arena host check: the size rule, cut out of virtual_ios.c by check-short-map-slot-arena.py. */
#include <assert.h>
#include <stdio.h>
#include "slot_arena_size.inc"

int main(void)
{
    const unsigned long long mb = 1ull << 20;
    assert(ios_short_map_arena_size(1236 * mb) == 768 * mb);      /* Isaac, 225: 468 MB stay free */
    assert(ios_short_map_arena_size(959 * mb) == 0);
    assert(ios_short_map_arena_size(960 * mb) == 512 * mb);
    assert(ios_short_map_arena_size(1536 * mb) == 1088 * mb);     /* pool = 512 */
    assert(ios_short_map_arena_size(8192 * mb) == 1536 * mb);
    for (unsigned long long h = 0; h < 4096; h++) {
        unsigned long long s = ios_short_map_arena_size(h * mb);
        assert(!(s & (64 * mb - 1)) && (!s || h * mb - s >= 448 * mb));
    }
    puts("PASS short-map-slot-arena sizes");
    return 0;
}
