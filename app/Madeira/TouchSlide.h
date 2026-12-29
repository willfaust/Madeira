// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <math.h>

// The Touch 14 slide router, independent of UIKit. Index -1 means the finger
// is still on the overlay but between buttons. The window owns the layout.
typedef struct {
    double x, y, halfWidth, halfHeight, corner;
    bool enabled;
    int users, next;
    bool lifted;
} MDSlideButton;

typedef struct {
    uintptr_t id;
    int at;
} MDSlideFinger;

typedef struct {
    MDSlideFinger fingers[16];
} MDSlideContacts;

static inline MDSlideButton md_slide_button(double x, double y, double w, double h,
                                            double corner, bool enabled) {
    MDSlideButton b = { x, y, w / 2, h / 2, corner, enabled, 0, 0, false };
    return b;
}

// Last drawn wins. A stick or another special control blocks buttons below it.
static inline int md_slide_hit(const MDSlideButton *buttons, size_t count, double x, double y) {
    while (count) {
        const MDSlideButton *b = &buttons[--count];
        double dx = fabs(x - b->x), dy = fabs(y - b->y);
        if (!(dx <= b->halfWidth && dy <= b->halfHeight)) continue;
        dx -= b->halfWidth - b->corner;
        dy -= b->halfHeight - b->corner;
        if (dx <= 0 || dy <= 0 || dx * dx + dy * dy <= b->corner * b->corner)
            return b->enabled ? (int)count : -1;
    }
    return -1;
}

// Stage all fingers in a UIEvent before emitting changes. A swap should not
// produce a transient release or a second press on either button.
static inline bool md_slide_stage(MDSlideContacts *contacts, MDSlideButton *buttons,
                                  size_t count, uintptr_t id, int target,
                                  bool began, bool ended, bool lifted) {
    if (!id) return false;
    MDSlideFinger *finger = NULL, *empty = NULL;
    for (size_t i = 0; i < sizeof contacts->fingers / sizeof contacts->fingers[0]; ++i) {
        MDSlideFinger *f = &contacts->fingers[i];
        if (f->id == id) { finger = f; break; }
        if (!f->id) empty = f;
    }
    if (ended || target < 0 || (size_t)target >= count || !buttons[target].enabled) target = -1;
    if (!finger) {
        if (!began || target < 0 || !empty) return false;
        finger = empty;
        finger->id = id;
        finger->at = -1;
    }
    if (ended) finger->id = 0;
    int old = finger->at;
    if (old == target) return false;
    if (old >= 0 && (size_t)old < count) {
        MDSlideButton *b = &buttons[old];
        // Never delay an up caused by sliding out or cancellation.
        b->lifted = b->lifted && ended && lifted;
        --b->next;
    }
    if (target >= 0) ++buttons[target].next;
    finger->at = target;
    return true;
}

// 1 = down, -1 = immediate up, -2 = physical lift (apply minimum tap time).
static inline int md_slide_commit(MDSlideButton *button) {
    int edge = 0;
    if (!button->users && button->next) edge = 1;
    if (button->users && !button->next) edge = button->lifted ? -2 : -1;
    button->users = button->next;
    button->lifted = true;
    return edge;
}
