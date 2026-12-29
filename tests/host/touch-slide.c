// SPDX-License-Identifier: GPL-3.0-or-later
// cc -std=c11 -Wall -Wextra tests/host/touch-slide.c -o /tmp/touch-slide && /tmp/touch-slide
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "../../app/Madeira/TouchSlide.h"

static void geometry(void) {
    MDSlideButton b[] = {
        md_slide_button(0, 0, 100, 100, 50, true),
        md_slide_button(0, 0, 60, 20, 10, true),
        md_slide_button(0, 0, 10, 10, 5, false)
    };
    assert(md_slide_hit(b, 3, 0, 0) == -1);  // Special control obscures both.
    assert(md_slide_hit(b, 3, 26, 8) == 1);  // On the capsule's curved edge.
    assert(md_slide_hit(b, 3, -26, -9) == 0);
    assert(md_slide_hit(b, 3, 30, 0) == 1);
    assert(md_slide_hit(b, 3, 30, 10) == 0);
    assert(md_slide_hit(b, 3, 40, 40) == -1);
}

static void gestures(void) {
    MDSlideContacts c = {0};
    MDSlideButton b[] = {
        md_slide_button(0, 0, 20, 20, 10, true),
        md_slide_button(40, 0, 20, 20, 10, true)
    };
    int gap = md_slide_hit(b, 2, 20, 0);
    assert(gap == -1);
    assert(!md_slide_stage(&c, b, 2, 1, gap, true, false, false));
    assert(!md_slide_stage(&c, b, 2, 1, 0, false, false, false));
    assert(md_slide_stage(&c, b, 2, 2, 0, true, false, false));
    assert(md_slide_commit(&b[0]) == 1);
    assert(md_slide_stage(&c, b, 2, 2, gap, false, false, false));
    assert(md_slide_commit(&b[0]) == -1);
    assert(md_slide_stage(&c, b, 2, 2, 1, false, false, false));
    assert(md_slide_stage(&c, b, 2, 3, 0, true, false, false));
    assert(md_slide_commit(&b[0]) == 1 && md_slide_commit(&b[1]) == 1);

    // Swapping fingers in the same event leaves both buttons held.
    assert(md_slide_stage(&c, b, 2, 2, 0, false, false, false));
    assert(md_slide_stage(&c, b, 2, 3, 1, false, false, false));
    assert(md_slide_commit(&b[0]) == 0 && md_slide_commit(&b[1]) == 0);
    assert(md_slide_stage(&c, b, 2, 4, 0, true, false, false));
    assert(md_slide_commit(&b[0]) == 0 && b[0].users == 2);
    assert(md_slide_stage(&c, b, 2, 2, -1, false, true, true));
    assert(md_slide_commit(&b[0]) == 0 && b[0].users == 1);
    assert(md_slide_stage(&c, b, 2, 4, -1, false, true, false));
    assert(md_slide_stage(&c, b, 2, 3, -1, false, true, true));
    assert(md_slide_commit(&b[0]) == -1 && md_slide_commit(&b[1]) == -2);
}

static void batches(void) {
    enum { fingers = 16, buttons = 8, idle = -2 };
    srand(754);
    for (int round = 0; round < 500; ++round) {
        // A layout reset discards the contacts and replaces all button state.
        MDSlideContacts c = {0};
        MDSlideButton b[buttons];
        int at[fingers];
        for (int i = 0; i < buttons; ++i) b[i] = md_slide_button(i*30, 0, 20, 20, 10, true);
        for (int f = 0; f < fingers; ++f) {
            at[f] = idle;
            assert(!md_slide_stage(&c, b, buttons, f+1, 0, false, false, false));
        }
        for (int n = 0; n < 200; ++n) {
            int before[buttons] = {0}, after[buttons] = {0};
            bool immediate[buttons] = {false};
            for (int f = 0; f < fingers; ++f) {
                int old = at[f];
                if (old >= 0) ++before[old];
                if (rand() % 3) {
                    bool began = old == idle;
                    bool ended = !began && rand() % 4 == 0;
                    bool lifted = ended && rand() % 2;
                    int target = rand() % (buttons + 1) - 1;
                    md_slide_stage(&c, b, buttons, f+1, target, began, ended, lifted);
                    at[f] = ended || (began && target < 0) ? idle : target;
                    if (old >= 0 && old != at[f] && !lifted) immediate[old] = true;
                }
                if (at[f] >= 0) ++after[at[f]];
            }
            for (int i = 0; i < buttons; ++i) {
                int edge = 0;
                if (!before[i] && after[i]) edge = 1;
                if (before[i] && !after[i]) edge = immediate[i] ? -1 : -2;
                assert(b[i].users == before[i] && b[i].next == after[i]);
                assert(md_slide_commit(&b[i]) == edge);
                assert(b[i].users == after[i]);
            }
        }
    }
}

int main(void) {
    geometry();
    gestures();
    batches();
    puts("PASS touch slide: geometry, gesture edges, 100000 multitouch batches, 500 layouts");
}
