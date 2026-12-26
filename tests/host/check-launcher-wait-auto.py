#!/usr/bin/env python3
"""launcher-wait-auto: a launcher that starts the game and ends must not end the session. The name lists are from player logs."""
import pathlib, subprocess, sys, tempfile
root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2])
src = (root / "app/Madeira/WineProcessBridge.m").read_text(encoding="utf-8")
lib = (root / "app/Madeira/Library.swift").read_text(encoding="utf-8")
if "madeira_wait_auto(wc, getenv(\"MADEIRA_WAIT_AUTO\")" not in src: sys.exit("FAIL: the session still ends with the launcher")
body = lib[lib.index("private func closeBehind("):]
assert body.index("wine_session_end_asked()") < body.index("let asked = Date()")          # Quit and Stop, at once
assert "__atomic_store_n(&g_madeira_end_asked, 0" in src                                  # cleared per launch
block = src[src.index("const int autoWait ="):src.index("the last child process exited after")]
assert "if (n > 0 && !autoWait && !(wc && wc[0] == '1'))" in block
loop = block[block.index("while ((n = madeira_live_game_children"):]
step = loop[loop.index("if (autoWait) {"):loop.index("/* quit-ends-children")]
prog = r'''
#define _GNU_SOURCE
#include <assert.h>
#include <stdio.h>
#include "madeira_wait_children.h"
static int g_madeira_end_asked, n = 1;
static int ended_after( const char *names, int asked )   /* the loop's own lines: how many steps until the session ends, -1 = goes on */
{
    const int autoWait = 1; unsigned autoTicks = 0, endTicks = 0; int i;
    g_madeira_end_asked = asked;
    for (i = 1; i < 5000; i++) { ''' + step.replace("dprintf(STDERR_FILENO,", "(void)snprintf(0, 0,").replace("break;", "return i;") + r''' }
    return -1;
}
int main(void)
{
    static const char *const go[] = { "battlefrontii.exe", "falloutnv.exe", "services.exe fallout76.exe", "rdr.exe", "ts4_x64.exe",
        "services.exe rpcss.exe p5r.exe", "graveyard keeper.exe", "services.exe eadesktop.exe", "_iu14d2n.tmp", "services.exe _unins.tmp",
        "poppy_playtime.exe poppy_playtime-win64-shipping.exe", "conhost.exe services.exe rpcss.exe services.exe assetripper.gui.free.exe",
        "launcher.exe" };
    static const char *const end[] = { "services.exe", "services.exe rpcss.exe", "services.exe rpcss.exe steamservice.exe", "services.exe services.exe rpcss.exe",
        "rpcss.exe denuvo-anti-cheat-update-service.exe", "uplaywebcore.exe uplaywebcore.exe", "microsoftedgeupdate.exe", "steam.exe", "services.exe steam.exe game.exe",
        "dockhost.exe services.exe conhost.exe rpcss.exe pukey_goddess_shot_trick.exe" };
    unsigned i;
    for (i = 0; i < sizeof(go) / sizeof(*go); i++)
    {
        assert( madeira_wait_auto( NULL, NULL, 0, 0, go[i] ) && madeira_wait_auto( "", "1", 1, 0, go[i] ) );
        assert( !madeira_wait_auto( "0", NULL, 0, 0, go[i] ) && !madeira_wait_auto( "1", NULL, 0, 0, go[i] ) );   /* the game's own line decides */
        assert( !madeira_wait_auto( NULL, "0", 0, 0, go[i] ) );                                                 /* off */
        assert( !madeira_wait_auto( NULL, NULL, (int)0xc0000005, 0, go[i] ) );                                   /* crash */
        assert( !madeira_wait_auto( NULL, NULL, 0, 1, go[i] ) );                                                 /* Quit, Stop */
        assert( ended_after( go[i], 0 ) == -1 && ended_after( go[i], 1 ) == MADEIRA_WAIT_AUTO_QUIT_TICKS );
    }
    for (i = 0; i < sizeof(end) / sizeof(*end); i++) assert( !madeira_wait_auto( NULL, NULL, 0, 0, end[i] ) );
    for (i = 0; i < 7; i++) assert( ended_after( end[i], 0 ) == MADEIRA_WAIT_SYSTEM_TICKS );
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    c = pathlib.Path(d, "t.c"); c.write_text(prog)
    subprocess.run(["cc", "-Wall", "-Wno-format-truncation", "-I", str(root / "build"), "-o", d + "/t", str(c)], check=True)
    subprocess.run([d + "/t"], check=True)
print("PASS: launcher-wait-auto")
