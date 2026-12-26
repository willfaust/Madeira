#!/usr/bin/env python3
"""Host check for end-before-stop: the wiring in LogTrail.finished, then the real Swift functions on report texts
(end-before-stop-test.swift). Needs swiftc for the second part (SWIFTC, or on the PATH). Run from the repo root."""
import os, pathlib, shutil, subprocess, sys, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
src = (root / "app/Madeira/LogTrail.swift").read_text()
ok = True
def need(cond, what):
    global ok
    print(("ok   " if cond else "FAIL ") + what); ok &= bool(cond)
end = src[src.index("private static func finished("):src.index("static let childExitEnabled")] if "static let childExitEnabled" in src else ""
need("verdict(reason: byPlayer," in end and "ending: stoppedByItself ? .crashed : .played" in end, "auto run and Get Help get the new verdict")
need('MadeiraConfig.flag("MADEIRA_END_BEFORE_STOP", fallback: true)' in src, "on by default, off switch env.MADEIRA_END_BEFORE_STOP")
need('reason == "Quit game" || reason == "Stop on the starting screen"' in end, "only for the player's own Quit game and Stop")
swiftc = os.environ.get("SWIFTC") or shutil.which("swiftc")
if ok and swiftc:
    def fn(sig):
        start = src.index(sig)
        return src[start:src.index("\n    }\n", start) + 7]
    body = fn("    static func gameChildEnd(report: String") + fn("    static func childEndedFirst(report: String")
    with tempfile.TemporaryDirectory() as tmp:
        t = pathlib.Path(tmp)
        (t / "T.swift").write_text("import Foundation\nenum T {\n" + body + "}\n")
        (t / "main.swift").write_text((root / "tests/host/end-before-stop-test.swift").read_text())
        subprocess.run([swiftc, "-o", str(t / "t"), str(t / "T.swift"), str(t / "main.swift")], check=True)
        ok &= subprocess.run([str(t / "t")]).returncode == 0
elif not swiftc: print("(no swiftc: the Swift functions were not run)")
print("PASS" if ok else "FAILED"); sys.exit(0 if ok else 1)
