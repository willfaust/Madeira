#!/usr/bin/env python3
"""exe-window-fit: a listed exe-window-mb smaller than the measured program gets the measured size.
Compiles exeWindowMB from StikJITHelper.swift. SWIFTC=<path> names the compiler."""
import os, shutil, subprocess, sys, tempfile
R = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
s = open(os.path.join(R, "app/Madeira/StikJITHelper.swift"), encoding="utf-8").read()
def fail(w): print("FAIL " + w); sys.exit(1)
i = s.find("    static func exeWindowMB(listed:")
if i < 0: fail("exeWindowMB is missing")
fn = s[i:s.index("\n    }\n", i) + 7]
if "exeWindowMB(listed: text, measured: autoMB, fit: fit)" not in s or '"MADEIRA_EXE_WINDOW_FIT"' not in s: fail("the pool request does not use it")
sc = os.environ.get("SWIFTC") or shutil.which("swiftc")
if not sc: print("SKIP no swiftc"); sys.exit(0)
cases = [("448", 464, 1, 464), ("448", 464, 0, 448), ("576", 464, 1, 576), ("", 464, 1, 464), ("", 0, 1, 0),
         ("128", 464, 1, 128), ("0", 464, 1, 0), ("x", 464, 1, 0), ("448", 0, 1, 448)]
src = "enum T {\n" + fn + "}\n" + "".join(
    f'if T.exeWindowMB(listed: "{l}", measured: {m}, fit: {"true" if f else "false"}) != {w} {{ print("FAIL {l}/{m}/{f}") }}\n' for l, m, f, w in cases) + 'print("done")\n'
with tempfile.TemporaryDirectory() as d:
    open(d + "/main.swift", "w").write(src)
    subprocess.run([sc, d + "/main.swift", "-o", d + "/t"], check=True)
    o = subprocess.run([d + "/t"], capture_output=True, text=True).stdout
if o != "done\n": fail(o)
print("PASS %d cases" % len(cases))
