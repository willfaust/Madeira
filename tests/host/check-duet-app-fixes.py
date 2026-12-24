#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Three small app fixes, each on by default with its own switch:

  - env.MADEIRA_CFG_SEMICOLON: "pool-split = 1;" in a game's own lines counts as 1 (it was read as "1;", which is off);
  - env.MADEIRA_DOCK_KEEP_LAUNCHER: "Steam starts" never takes the place of PlayGTAV.exe (ERR_NO_LAUNCHER);
  - env.MADEIRA_INSTALL_SKIP_MESSAGE: Capcom's InstallerMessage.exe, a message window, is no one-time install.

The three functions are cut out of the app's sources and run with swiftc; where they are called is read from the sources.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

R = Path(__file__).resolve().parents[2]
app = R / "app/Madeira"
cfg = (app / "MadeiraConfig.swift").read_text(encoding="utf-8")
start_program = (app / "DockStartProgram.swift").read_text(encoding="utf-8")
installers = (app / "DockInstallers.swift").read_text(encoding="utf-8")
content = (app / "ContentView.swift").read_text(encoding="utf-8")
ok = True


def check(what, cond):
    global ok
    print(("ok   " if cond else "FAIL ") + what)
    ok = ok and bool(cond)


def cut(src, head):
    i = src.index(head)
    return src[i:src.index("\n    }\n", i) + 7]


write = cut(cfg, "    private static func writeGame(")
check("the game's lines and its own file are both cleaned, before they are parsed",
      'let clean = flag("MADEIRA_CFG_SEMICOLON")' in write
      and write.index("raw.map(withoutSemicolons)") < write.index("let pairs = parse(text")
      and "clean ? withoutSemicolons(ownText) : ownText" in write)
check("the game's own file is used as it is only when nothing was taken out of it", "&& profileText == ownText {" in write)
check("a Dock start asks which program is usable, with the switch",
      'keepLauncher: MadeiraConfig.flag("MADEIRA_DOCK_KEEP_LAUNCHER")' in content
      and content.index("DockStartProgram.usable(picked") < content.index("DockStartProgram.apply(launcher: launcher, program: program"))
check("the installer plan passes its switch and the screens leave the reason out",
      'let skipMessage = flag("MADEIRA_INSTALL_SKIP_MESSAGE")' in installers and "skipMessage: skipMessage)" in installers
      and "\"Wine's own DirectX is used\", codecMessage]" in installers)

swiftc = shutil.which("swiftc") or next((p for p in (os.path.expanduser("~/.local/share/swiftly/bin/swiftc"),) if os.path.exists(p)), None)
if not swiftc:
    print("SKIP Swift part: no swiftc")
else:
    needed = start_program[start_program.index("    static let neededLaunchers"):]
    needed = needed[:needed.index("\n    }\n") + 7]
    code = ("import Foundation\nstruct SteamInstallProcess { let executable: String }\nenum T {\n"
            + cut(cfg, "    static func withoutSemicolons(") + needed
            + cut(installers, "    nonisolated static func isCodecMessage(") + r'''
}
print(T.withoutSemicolons("pool-split = 1;\nenv.A=12 ; \r\nenv.SPAWN = a.exe;b.exe;\n# note 1;\nx = 1;2;\nenv.B = -5;\nplain = 3"), terminator: "|")
for (p, l, k) in [("GTA5_Enhanced.exe", "PlayGTAV.exe", true), ("GTA5_Enhanced.exe", "PlayGTAV.exe", false),
                  ("FalloutNV.exe", "FalloutNVLauncher.exe", true), ("GTA5.exe", "sub\\playgtav.EXE", true)] {
    print(T.usable(p, launcher: l, keepLauncher: k) ?? "nil", terminator: ",")
}
print(T.usable(nil, launcher: "", keepLauncher: true) ?? "nil", terminator: "|")
print(T.isCodecMessage(SteamInstallProcess(executable: "C:\\game\\InstallerMessage.exe")),
      T.isCodecMessage(SteamInstallProcess(executable: "C:\\game\\vcredist_x64.exe")), T.isCodecMessage(SteamInstallProcess(executable: "")), terminator: "")
''')
    with tempfile.TemporaryDirectory() as d:
        f = Path(d) / "main.swift"
        f.write_text(code, encoding="utf-8")
        r = subprocess.run([swiftc, "-swift-version", "6", "-o", d + "/t", str(f)], capture_output=True, text=True)
        check("the three functions compile", r.returncode == 0)
        if r.returncode:
            print(r.stderr[:2000])
        else:
            out = subprocess.run([d + "/t"], capture_output=True).stdout.decode().split("|")
            check("one ; goes from the end of a number; lists, comments and other text stay",
                  out[0] == "pool-split = 1\nenv.A=12\r\nenv.SPAWN = a.exe;b.exe;\n# note 1;\nx = 1;2;\nenv.B = -5\nplain = 3")
            check("PlayGTAV.exe keeps its place, the switch and other launchers as before", out[1] == "nil,GTA5_Enhanced.exe,FalloutNV.exe,nil,nil")
            check("only InstallerMessage.exe is left out", out[2] == "true false false")
sys.exit(0 if ok else 1)
