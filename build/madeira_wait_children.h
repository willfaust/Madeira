/* SPDX-License-Identifier: GPL-3.0-only */
/* Copyright 2026 thebcd69 (BCD); modified for Madeira 2026-12-23 (camhawk). From BCD, build/bcd_wait_children.h.
 * Additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md. */
/* launcher-wait-system: MADEIRA_WAIT_CHILDREN=1 keeps the session open while a process the program started still
 * runs. Wine's own services.exe is one of those and runs until the wineserver stops, so after the game was gone
 * the wait never ended. With MADEIRA_WAIT_SYSTEM_END=1 the wait also ends after 10 s in a row in which only Wine's background services are left.
 * The Windows desktop (explorer.exe) and the Dock host still count as running: a person, or a game about to
 * start, may be behind them. Pure, compiled on the host by tests/host/check-launcher-wait-system.py. */
#ifndef MADEIRA_WAIT_CHILDREN_H
#define MADEIRA_WAIT_CHILDREN_H
#include <string.h>

#define MADEIRA_WAIT_STEP_MS 200
#define MADEIRA_WAIT_SYSTEM_TICKS 50   /* 10 s */

/* user_processes: madeira_live_user_processes(); names: madeira_live_game_children()'s list.
 * Returns 1 once that many steps in a row had neither. */
static inline int madeira_wait_system_tick( unsigned *ticks, int user_processes, const char *names )
{
    if (user_processes > 0 || strstr( names, "explorer.exe" ) || strstr( names, "dockhost.exe" ))
    {
        *ticks = 0;
        return 0;
    }
    return ++*ticks >= MADEIRA_WAIT_SYSTEM_TICKS;
}

#endif
