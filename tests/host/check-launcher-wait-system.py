#!/usr/bin/env python3
"""launcher-wait-system: the wait ends after 10 s with only Wine's background services, never while a program, the desktop or the Dock host runs."""
import pathlib, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
src = (root / "app/Madeira/WineProcessBridge.m").read_text(encoding="utf-8")
loop = src[src.index("const int systemEnd ="):src.index("the last child process exited after")]
assert "const int systemEnd = !(se && se[0] == '0');" in loop   # wait-system-on: on without a line, 0 turns it off
assert "systemEnd && madeira_wait_system_tick(" in loop and "quit-ends-children" in loop
prog = r'''
#include <assert.h>
#include "madeira_wait_children.h"
int main(void)
{
    unsigned t = 0; int i;
    for (i = 0; i < 100000; i++) assert(!madeira_wait_system_tick(&t, 1, "services.exe game.exe"));
    for (i = 0; i < 100000; i++) assert(!madeira_wait_system_tick(&t, 0, "services.exe explorer.exe"));
    for (i = 0; i < 100000; i++) assert(!madeira_wait_system_tick(&t, 0, "dockhost.exe"));
    for (i = 1; i < 50; i++) assert(!madeira_wait_system_tick(&t, 0, "services.exe"));
    assert(!madeira_wait_system_tick(&t, 2, "services.exe game.exe"));      /* a program appears: counts again */
    for (i = 1; i < 50; i++) assert(!madeira_wait_system_tick(&t, 0, "services.exe"));
    assert(madeira_wait_system_tick(&t, 0, "services.exe"));
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    c = pathlib.Path(d, "t.c"); c.write_text(prog)
    subprocess.run(["cc", "-Wall", "-Werror", "-I", str(root / "build"), "-o", d + "/t", str(c)], check=True)
    subprocess.run([d + "/t"], check=True)
print("PASS: launcher-wait-system")
