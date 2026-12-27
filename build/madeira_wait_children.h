/* SPDX-License-Identifier: GPL-3.0-only */
/* Copyright 2026 thebcd69 (BCD); modified for Madeira 2026-12-23 (camhawk). From BCD, build/bcd_wait_children.h.
 * Additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md. */
/* launcher-wait-system: MADEIRA_WAIT_CHILDREN=1 keeps the session open while a process the program started still
 * runs. Wine's own services.exe is one of those and runs until the wineserver stops, so after the game was gone
 * the wait never ended. Unless MADEIRA_WAIT_SYSTEM_END=0 the wait also ends after 10 s in a row in which only Wine's background services are left.
 * The Windows desktop (explorer.exe) and the Dock host still count as running: a person, or a game about to
 * start, may be behind them. Pure, compiled on the host by tests/host/check-launcher-wait-system.py. */
#ifndef MADEIRA_WAIT_CHILDREN_H
#define MADEIRA_WAIT_CHILDREN_H
#include <string.h>
#include <strings.h>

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

/* launcher-wait-auto: with no MADEIRA_WAIT_CHILDREN line, may the session go on for the programs in `names` (space-separated file names of
 * children started in the last 60 s; a name may hold spaces)? Yes when the main program ended by itself without an error, the player
 * hasn't asked to end, this isn't a Dock or Steam session, and something besides background services is left. */
#define MADEIRA_WAIT_AUTO_QUIT_TICKS 40   /* 8 s after Quit */

static inline int madeira_wait_auto_service( const char *name, size_t len )
{
    static const char *const services[] = { "explorer.exe", "services.exe", "winedevice.exe", "conhost.exe", "plugplay.exe",
        "rpcss.exe", "svchost.exe", "start.exe", "cmd.exe", "rundll32.exe", "steamservice.exe", "microsoftedgeupdate.exe",
        "uplayservice.exe", "uplaywebcore.exe", "eabackgroundservice.exe", "agent.exe", "pnkbstra.exe", "pnkbstrb.exe",
        "battleserver.exe", "mscorsvw.exe", "dllhost.exe", "wmiprvse.exe", "denuvo-anti-cheat-update-service.exe" };
    unsigned i;

    for (i = 0; i < sizeof(services) / sizeof(services[0]); i++)
        if (strlen( services[i] ) == len && !strncasecmp( name, services[i], len )) return 1;
    return 0;
}

static inline int madeira_wait_auto_programs( const char *names )
{
    const char *p = names, *q, *end;
    int count = 0;

    while (*p == ' ') p++;
    while (*p)
    {
        for (q = p; ; q = end)   /* a name ends at ".exe " or at the end; anything else is part of a name with spaces */
        {
            end = strchr( q, ' ' );
            if (!end) { end = p + strlen( p ); break; }
            if (end - p >= 4 && !strncasecmp( end - 4, ".exe", 4 )) break;
            while (*end == ' ') end++;
        }
        if (!madeira_wait_auto_service( p, (size_t)(end - p) )) count++;
        for (p = end; *p == ' '; p++) ;
    }
    return count;
}

static inline int madeira_wait_auto( const char *wait_line, const char *auto_line, int exit_code, int end_asked, const char *names )
{
    if (wait_line && *wait_line) return 0;                      /* a line of either value decides */
    if (auto_line && *auto_line == '0') return 0;
    if (exit_code < 0 || end_asked) return 0;                   /* a crash (0xc....), or Quit / Stop */
    if (strcasestr( names, "dockhost.exe" )) return 0;
    if (!strncasecmp( names, "steam.exe", 9 ) || strcasestr( names, " steam.exe" )) return 0;   /* [steam-needed] says how to start it */
    return madeira_wait_auto_programs( names ) > 0;
}

#endif
