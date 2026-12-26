#!/usr/bin/env python3
"""Host check for last-run-end (Dec 25 2026): the next start keeps how a cut run ended and the next Get Help report says it.
Usage: python3 tests/host/check-last-run-end.py [rules.json]   (no Swift compile here: the build compiles it)"""
import json, os, re, sys
root = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
fails = 0
def ok(c, m):
    global fails
    print(("PASS " if c else "FAIL ") + m); fails += (not c)
src = lambda f: open(os.path.join(root, "app/Madeira", f)).read()
lt, cr, hr, gh = src("LogTrail.swift"), src("CrashReports.swift"), src("HelpReport.swift"), src("GetHelpView.swift")
cat = src("ConfigCatalog.generated.swift")
ok("enum LastRunEnd" in lt and 'flag("MADEIRA_LAST_END", fallback: true)' in lt, "LastRunEnd with its off line env.MADEIRA_LAST_END = 0, on by default")
ok('"env.MADEIRA_LAST_END"' in cat, "switch is in the config catalog")
ok(lt.count("LastRunEnd.record(fields: fields, how:") == 5, "reportLastRun records all five ends (player, pool stall, detach stall, background, foreground)")
ok("LastRunEnd.forget(game: entry.title)" in lt, "a new run of the game forgets its older end")
ok('lines.append("started-at=' in lt and 'lines.append("memory-warnings=' in lt and 'lines.append("build=' in lt, "open-run marker carries start time, build and memory warnings")
# no cost while a game runs: the marker gets written on a memory warning only, throttled to 5 s, never by a timer
obs = lt[lt.index("didReceiveMemoryWarningNotification"):lt.index("GCControllerDidConnect")]
ok("LastRunEnd.on" in obs and ">= 5" in obs and "Timer" not in obs, "memory-warning save is throttled to 5 s and on no timer")
ok("LastRunEnd.iosCrash(from: payload.timeStampBegin, to: payload.timeStampEnd" in cr, "an iOS crash report covering the run upgrades the verdict")
ok("endLine: String? = nil" in hr and "PrivacyScrub.text(endLine)" in hr, "HelpReport adds the line, scrubbed")
ok("endLine: LastRunEnd.reportLine(title: title)" in gh, "Get Help's report asks for the line")
ok(lt.count("{") == lt.count("}"), "LogTrail.swift braces balance")
# The line's words, as Swift writes them, must match the server rules' patterns.
m = re.search(r'var line = "How the last run ended \(Madeira wrote this at its next start\): \\\(v\.words\) \[last-run-end how=\\\(v\.how\)\]"', lt)
ok(m is not None, "report line format")
# model of LastRunEnd.verdict
def verdict(f, now):
    how = f.get("how", "?")
    if how != "crash-or-ios" or f.get("ios") != "no crash report yet": return how
    return "ios-memory-likely" if int(f.get("memory-warnings") or 0) > 0 else "crash-or-ios"
ok(verdict({"how": "crash-or-ios", "ios": "no crash report yet", "memory-warnings": "3"}, 0) == "ios-memory-likely", "memory warnings, no crash report -> ios-memory-likely")
ok(verdict({"how": "crash-or-ios", "ios": "no crash report yet", "memory-warnings": "0"}, 0) == "crash-or-ios", "no warnings, no crash report -> says iOS did not say")
ok(verdict({"how": "crashed", "ios": "termination x"}, 0) == "crashed", "crash report wins")
ok('contains("8badf00d")' in lt and 'exceptionType == 11 ? "ios-resource-limit"' in lt, "watchdog and EXC_RESOURCE told apart from a crash")
rules = sys.argv[1] if len(sys.argv) > 1 else os.path.join(root, "..", "last-run-end-rules.json")
if os.path.exists(rules):
    rs = json.load(open(rules)); rs = rs["rules"] if isinstance(rs, dict) else rs
    for how in ("ios-memory-likely", "ios-background", "ios-watchdog", "crashed", "player"):
        line = f"How the last run ended (Madeira wrote this at its next start): words [last-run-end how={how}]; run started 10:00:00"
        hit = [r["id"] for r in rs if r["id"].startswith("last-run-end") and re.search(r["all"][0], line, re.M)]
        ok(len(hit) >= 1, f"a rule reads how={how}: {hit}")
print("ALL PASS" if fails == 0 else f"{fails} FAIL"); sys.exit(1 if fails else 0)
