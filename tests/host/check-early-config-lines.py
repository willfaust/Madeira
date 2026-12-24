#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""early-config-lines: MadeiraConfig.early() cut from the source and run: a game's own line beats madeira.cfg, which
beats the environment; with the switch off the old value is used. And every early reader goes through it."""
from pathlib import Path
import shutil, subprocess, sys, tempfile
app = Path(__file__).resolve().parents[2] / "app/Madeira"
c = (app / "MadeiraConfig.swift").read_text(); s = (app / "StikJITHelper.swift").read_text(); v = (app / "ContentView.swift").read_text()
w = (app / "WineProcessBridge.m").read_text()
for n in ("EXE_WINDOW_SHORT", "EXE_WINDOW_CARVE", "POOL_STRAY_KEEP", "POOL_TOPUP"):
    assert s.count(f'environment["MADEIRA_{n}"]') == s.count(f'MadeiraConfig.early("MADEIRA_{n}", old: ') == 1, n
for n in ("DRAG_PREMOVE_MS", "POOL_FIT"): assert f'MadeiraConfig.early("MADEIRA_{n}", old: ' in v, n
assert w.index('madeira_cfg_get("env.MADEIRA_AUDIO_IO_MS"') < w.index("setPreferredIOBufferDuration:ms")
print("PASS all seven early readers ask the config lines")
swiftc = shutil.which("swiftc")
if not swiftc: print("SKIP no swiftc"); sys.exit(0)
i = c.index("    static func early("); f = c[i:c.index("\n    }\n", i) + 7]
d = Path(tempfile.mkdtemp()); (d / "main.swift").write_text("""import Foundation
enum C {
    nonisolated(unsafe) static var game: [String: String] = [:], cfg: [String: String] = [:], on = true
    static func flag(_ n: String) -> Bool { on }
    static func gameValue(_ k: String) -> String? { game[k] }
    static func get(_ k: String) -> String? { cfg[k] }
""" + f + """}
func check(_ w: String, _ ok: Bool) { print((ok ? "PASS " : "FAIL ") + w); if !ok { exit(1) } }
check("nothing set", C.early("X_T", old: nil) == nil)
setenv("X_T", "1", 1); check("the environment", C.early("X_T", old: nil) == "1")
C.cfg["env.X_T"] = "2"; check("madeira.cfg wins over it", C.early("X_T", old: nil) == "2")
C.game["env.X_T"] = "0"; check("the game's own 0 wins over both", C.early("X_T", old: nil) == "0")
C.on = false; check("switch off: the old value", C.early("X_T", old: "9") == "9")
""")
r = subprocess.run([swiftc, "-o", str(d / "t"), str(d / "main.swift")], capture_output=True, text=True)
if r.returncode: print(r.stderr); sys.exit(1)
sys.exit(subprocess.run([str(d / "t")]).returncode)
