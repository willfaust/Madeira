// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// pad-rumble-auto: controllers that cannot rumble on an iPhone or iPad, by the name iOS gives them.
// iOS tells an app a controller's name and kind, never its vendor and product numbers (SDL's Apple code says the
// same), and it can report haptics for a pad that has no motors. So the name is all there is to go by. A pad that
// passes itself off as a PlayStation pad (a review says GameSir X5 Lite does) is not found here: Settings has the choice.
// Only pads with a source are listed; the sources are in fix pad-rumble-auto/controllers-rumble.csv.
#ifndef WINIOS_PAD_RUMBLE_H
#define WINIOS_PAD_RUMBLE_H
#include <ctype.h>
#include <stddef.h>
#include <string.h>

/* 1 when `name` (GCController.vendorName) is a controller known not to rumble on iOS; NULL and unknown names are 0. */
static inline int winios_pad_name_without_rumble(const char *name)
{
    static const char *const none[] = {
        "backbone",                                             // One, Neo, Pro: no motors
        "nimbus+", "nimbus plus",                               // SteelSeries: no motors
        "mcon",                                                 // Ohsnap: no motors
        "gamesir x5 lite", "gamesir x2 pro", "gamesir g8 galileo",  // no motors
    };
    char low[128];
    size_t i;

    if (!name) return 0;
    for (i = 0; name[i] && i < sizeof(low) - 1; i++) low[i] = (char)tolower((unsigned char)name[i]);
    low[i] = 0;
    for (i = 0; i < sizeof(none) / sizeof(none[0]); i++)
        if (strstr(low, none[i])) return 1;
    // Razer Kishi: the first one, V2 and V3 have no motors; Ultra and V3 Pro XL have, but iOS cannot run them.
    // V2 Pro and V3 Pro (not XL) have motors and nothing says what an iPhone does with them: left alone.
    if (strstr(low, "kishi"))
        return !strstr(low, "v2 pro") && (!strstr(low, "v3 pro") || strstr(low, "xl"));
    return 0;
}

#endif
