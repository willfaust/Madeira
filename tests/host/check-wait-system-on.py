#!/usr/bin/env python3
"""wait-system-on: with MADEIRA_WAIT_CHILDREN = 1 and no other line the session ends 10 s after the game, when only
services.exe is left (Minecraft Dungeons II, 0.3.13: "still running: 1 child process(es) (services.exe), 720 s").
Runs the bridge's own switch line; env.MADEIRA_WAIT_SYSTEM_END = 0 keeps waiting."""
import pathlib, re, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
src = (root / "app/Madeira/WineProcessBridge.m").read_text(encoding="utf-8")
switch = re.search(r"const int systemEnd = .*?;", src).group(0)
prog = r'''
#include <stdio.h>
#include "madeira_wait_children.h"
static unsigned ended_after(const char *se, int user, const char *names)   /* steps of 200 ms, 0: never in 12 minutes */
{
    %s
    unsigned ticks = 0, i;
    for (i = 1; i <= 3600; i++) if (systemEnd && madeira_wait_system_tick(&ticks, user, names)) return i;
    return 0;
}
int main(void)
{
    int bad = 0;
#define WANT(what, got, want) do { unsigned g = (got); printf("%%s: %%u\n", what, g); bad |= g != (want); } while (0)
    WANT("game gone, no line", ended_after(0, 0, "services.exe"), 50);
    WANT("game gone, = 1", ended_after("1", 0, "services.exe"), 50);
    WANT("game gone, = 0", ended_after("0", 0, "services.exe"), 0);
    WANT("game runs", ended_after(0, 1, "services.exe dungeons-wingdk-shipping.exe"), 0);
    WANT("desktop", ended_after(0, 0, "services.exe explorer.exe"), 0);
    WANT("Madeira Dock", ended_after(0, 0, "services.exe dockhost.exe"), 0);
    return bad;
}
''' % switch
with tempfile.TemporaryDirectory() as d:
    c = pathlib.Path(d, "t.c"); c.write_text(prog)
    subprocess.run(["cc", "-Wall", "-I", str(root / "build"), "-o", d + "/t", str(c)], check=True)
    r = subprocess.run([d + "/t"])
print("FAIL" if r.returncode else "PASS: wait-system-on")
raise SystemExit(r.returncode)
