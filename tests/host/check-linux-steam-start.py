#!/usr/bin/env python3
"""linux-steam-start: a Steam game on Wine Linux (Helldivers 2, Back 4 Blood).

1. LinuxRuntimeInstaller keeps Valve's client files from the archive and nothing else new (needs swiftc).
2. The launch script, run with stand-ins for Wine and the Steam program: the game starts only after "ready",
   through steam.exe, with its arguments; a refusal starts nothing; the sign-in file never stays behind;
   a game without the Steam marker starts exactly as before.
3. Only the two games are handled.
"""
import os, re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
engine = (ROOT / "app/Madeira/ObeliskLinux.swift").read_text()
installer = (ROOT / "app/Madeira/LinuxRuntimeInstaller.swift").read_text()
bad = 0

def check(name, ok, extra=""):
    global bad
    print("ok  " if ok else "FAIL", name, "" if ok else extra)
    bad += not ok

games = re.search(r"static let games: \[Int: \[String\]\] = \[(.*?)\n    \]", engine, re.S)[1]
check("only Helldivers 2 and Back 4 Blood", re.findall(r"^\s*(\d+):", games, re.M) == ["553850", "924970"])

swiftc = shutil.which("swiftc")
if swiftc:
    function = re.search(r"    static func relativePath\(_ entry: String\).*?\n    }\n", installer, re.S)[0]
    cases = {
        "voile-v1/linux/steam/linux64/steamclient.so": "steam/linux64/steamclient.so",
        "voile-v1/steam/steamclient.dll": "steam/steamclient.dll",
        "voile-v1/steam/steamclient64.dll": "steam/steamclient64.dll",
        "voile-v1/linux/steam/steamclient64.dll": "nil", "voile-v1/steam/other.dll": "nil",
        "voile-v1/linux/guest/steam-hostpid.so": "nil", 
        "voile-v1/linux/steam/linux64/../../x": "nil", "voile-v1/linux/root/usr/bin/sh": "root/usr/bin/sh",
        "voile-v1/linux/windows/d3d11.dll": "windows/d3d11.dll", "voile-v1/runtime.json": "runtime.json",
    }
    with tempfile.TemporaryDirectory() as tmp:
        main = Path(tmp, "main.swift")
        main.write_text("import Foundation\nenum T {\n" + function + "}\n"
                        "for a in CommandLine.arguments.dropFirst() { print(T.relativePath(a) ?? \"nil\") }\n")
        subprocess.run([swiftc, "-o", f"{tmp}/t", str(main)], check=True)
        got = subprocess.run([f"{tmp}/t", *cases], capture_output=True, text=True, check=True).stdout.split()
    for (entry, want), have in zip(cases.items(), got):
        check(f"archive {entry} -> {want}", have == want, have)
else:
    print("skip archive paths: no swiftc")

body = engine.split('launchScript = """\n', 1)[1].split('\n    """', 1)[0]
body = "\n".join(l[4:] if l.startswith("    ") else l for l in body.split("\n")).replace("\\\\", "\\")

WINE = """#!/bin/sh
{ printf '%s\\n' "cwd=$(pwd)" "app=${SteamAppId:-none} client=${SteamClientService:-none}"; for a in "$@"; do printf '%s\\n' "$a"; done; } >> %R/ran
touch %R/home/user/.obelisk-stop
"""

def run(state, folder=None):
    """state: None = not a Steam game, else what the stand-in Steam program writes ("" = it dies without a word)."""
    with tempfile.TemporaryDirectory() as tmp:
        root, home = Path(tmp).resolve(), Path(tmp).resolve() / "home/user"
        for d in ("opt/wine/bin", "opt/steam/linux64", "opt/game/bin", "opt/game/data", "home/user/prefix"):
            (root / d).mkdir(parents=True)
        def script(path, text):
            path.write_text(text.replace("%R", str(root))); path.chmod(0o755)
        script(root / "opt/wine/bin/wine", WINE)
        script(root / "opt/wine/bin/wineserver", "#!/bin/sh\n")
        for f in ("steamclient.dll", "steamclient64.dll", "linux64/steamclient.so"): (root / "opt/steam" / f).write_text("x")
        (home / "prefix/system.reg").write_text("x")
        (home / ".obelisk-args").write_text("--bundle-dir\ndata dir\n")
        if state is not None:
            (home / ".obelisk-steam").write_text(f"553850\n{'' if folder is None else str(root) + folder}\n")
            (home / ".obelisk-steam-auth").write_text("secret")
            script(home / ".obelisk-steam-guest", f'#!/bin/sh\n[ -n "{state}" ] && echo "{state}" > "$4"\n'
                   + ('while [ ! -e "$5" ]; do sleep 0.1; done\n' if state == "ready" else "exit 34\n"))
        text = re.sub(r"(?<![\w.])/(home/user|opt/(?:wine|steam|game))", lambda m: f"{root}/{m[1]}", body).replace("sleep 15", "sleep 0.2")
        script(root / "launch", text)
        done = subprocess.run(["sh", str(root / "launch"), f"{root}/opt/game/bin/game.exe"], capture_output=True, text=True, timeout=30)
        ran = (root / "ran").read_text().replace(str(root), "").splitlines() if (root / "ran").exists() else []
        return done.returncode, ran, [f for f in (".obelisk-steam-auth", ".obelisk-args", ".obelisk-steam") if (home / f).exists()]

STEAM = r"C:\windows\system32\steam.exe"
code, ran, left = run("ready")
check("ready: starts through steam.exe with every argument",
      ran == ["cwd=/opt/game/bin", "app=553850 client=127.0.0.1:41002", STEAM, "/opt/game/bin/game.exe", "--bundle-dir", "data dir"], ran)
check("ready: no sign-in or argument file left", not left, left)
check("ready: the entry's working folder is used", run("ready", "/opt/game")[1][0] == "cwd=/opt/game")
for state in ("stopped 34", "stopped 38", ""):
    code, ran, left = run(state)
    check(f"{state or 'no answer'}: the game is not started", code == 4 and not ran and not left, (code, ran, left))
code, ran, left = run(None)
check("not a Steam game: starts as before", ran == ["cwd=/opt/game/bin", "app=none client=none", "/opt/game/bin/game.exe", "--bundle-dir", "data dir"], ran)

print("PASS" if not bad else f"FAIL {bad}")
sys.exit(bool(bad))
