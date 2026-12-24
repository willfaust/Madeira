#!/usr/bin/env python3
"""dbgcore-dock-link: madeira_link_dbgcore: its two conditions, read from the source and evaluated, link the stub into
sysx64 in a native ARM64 (Dock) session and into system32 + sysx64 in an ARM64EC one, and nowhere without the setting."""
import pathlib, re, sys
ROOT = pathlib.Path(__file__).resolve().parents[2]
src = (ROOT / "app/Madeira/WineProcessBridge.m").read_text()
body = src[src.index("static void madeira_link_dbgcore("):]; body = body[:body.index("\n}\n")]
dirs = re.search(r"dirs\[2\] = \{ @\"(\w+)\", @\"(\w+)\" \};", body).groups()
want = re.search(r"BOOL want = (.*?);", body).group(1)
cond = re.search(r"if \(want && (.*?) && access\(", body)
bad = 0
def links(ec, setting):
    env = {"use_arm64ec": ec, "wanted": setting}
    py = lambda e: e.replace("madeira_dbgcore_wanted()", "wanted").replace("&&", " and ").replace("||", " or ")
    if not eval(py(want), {}, env): return []
    return [d for i, d in enumerate(dirs) if not cond or eval(py(cond.group(1)), {}, dict(env, i=i))]
for ec, s, exp in ((False, True, ["sysx64"]), (True, True, ["system32", "sysx64"]), (False, False, []), (True, False, [])):
    got = links(ec, s); ok = got == exp; bad += not ok
    print("PASS" if ok else "FAIL", "ARM64EC" if ec else "native ARM64", "stub" if s else "unset", got)
ok = "removeItemAtPath:dst" in body and 'isEqualToString:@"dbgcore-optin.dll"' in body; bad += not ok
print("PASS" if ok else "FAIL", "only our own link is removed")
sys.exit(1 if bad else 0)
