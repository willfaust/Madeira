#!/usr/bin/env python3
"""ow2-self-write: Overwatch may write into its own memory (WriteProcessMemory on itself), as on Windows, for that game only;
a refused own write names its switch in the log; the lines that explain its exit stay in Get Help's report; a failed start
sends its logs once (off: env.MADEIRA_LAUNCH_ERROR_LOGS = 0)."""
import re, sys
from pathlib import Path

root = Path(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parents[2])
read = lambda p: (root / p).read_text(encoding="utf-8")
bad = 0

def check(name, ok):
    global bad
    bad += not ok
    print(("ok    " if ok else "FAIL  ") + name)

def rec(rid):
    s = read("app/Madeira/GameRecommendations.swift")
    m = re.search(r'id: "%s", title: "[^"]*", version: (\d+),\s*config: """(.*?)"""' % rid, s, re.S)
    return int(m[1]), [l.strip() for l in m[2].splitlines()]

ver, lines = rec("overwatch-2")
check("Overwatch's list is version 4 or later and allows its own writes", ver >= 4 and "env.MADEIRA_SELF_WRITE = 1" in lines)
check("Battle.net's list is unchanged by this", not any("SELF_WRITE" in l for l in rec("battle-net")[1]))
c = read("build/ntdll-unix/virtual_ios.c")
w = c[c.index("NTSTATUS WINAPI NtWriteVirtualMemory("):]
w = w[:w.index("\n}\n")]
check("the switch is still off unless it is exactly 1", "return s && s[0] == '1' && !s[1];" in c)
i, j = w.find("SERVER_END_REQ"), w.find("[self-write] pid %04x: %p refused")
check("a refused own write is logged after the server's answer, 16 lines at most", 0 < i < j and "&said ) <= 16" in w[i:j]
      and "status && process == NtCurrentProcess() && !ios_self_write_enabled()" in w[i:j])
h = read("app/Madeira/HelpReport.swift")
check("the report keeps [self-write] and [ow2-quit-trace]", '("[self-write]", ' in h and '("[ow2-quit-trace]", ' in h)
g, o = read("app/Madeira/GetHelpView.swift"), read("app/Madeira/LogOutbox.swift")
f = g[g.index("static func launchError("):]
f = f[:f.index("\n    }\n")]
check("a failed start sends its logs, with the player's setting and the off line asked first, and not twice",
      0 < f.find("if launchErrorLogs, LogOutbox.autoSend") < f.find("!LogOutbox.autoSent(title") < f.find('kind: "auto-logs"')
      and 'MadeiraConfig.flag("MADEIRA_LAUNCH_ERROR_LOGS")' in g and 'if kind == "auto-logs" { autoSentLock.lock()' in o)
sys.exit(bad > 0)
