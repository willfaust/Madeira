#!/usr/bin/env python3
"""An off value turns a switch off, and a game's own line wins in the app too.

1. No native source reads a MADEIRA_ switch only by asking whether it exists, unless
   WineProcessBridge.m's madeira_presence_switches has it (or it is named below, with why).
2. madeira_env_drop_off_values(), compiled from the bridge: 0/off/no/false/empty unset a listed
   switch, any other value stays, MADEIRA_OFF_VALUES=0 changes nothing.
3. MadeiraConfig.flag, compiled from the app: the running game's line, then madeira.cfg, then the
   environment; nothing of the game's is left after endGame(). Skipped without swiftc.

No Wine, SDK or device is needed. Run with python3.
"""
import os, re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CC = os.environ.get("CC") or shutil.which("cc") or shutil.which("clang")
SWIFTC = os.environ.get("SWIFTC") or shutil.which("swiftc")
failed = 0


def read(rel):
    return (ROOT / rel).read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n")


def check(ok, what, detail=""):
    global failed
    print(("PASS: " if ok else "FAIL: ") + what + (f" {detail}" if not ok and detail else ""))
    failed += not ok


bridge = read("app/Madeira/WineProcessBridge.m")
table = bridge[bridge.index("static const char *const madeira_presence_switches[]"):]
table = table[:table.index("};") + 2]
listed = set(re.findall(r'"(MADEIRA_\w+)"', table))

ALLOWED = {
    "MADEIRA_WIN32U": "the bridge sets it to 1 for every start; not a setting",
    "MADEIRA_HIDPAD": "a pad name; an unknown one makes no pad",
}
FOLDERS = ["app/Madeira", "build/ntdll-unix", "build/win32u-unix", "build/wineserver", "build/madsync", "dxmt/src",
           "madeira-d3d12/src", "madeira-dock/src", "FEX/Source/Windows", "FEX/FEXCore/Source", "wine/dlls/ntdll", "wine/server"]
G = r'getenv *\( *"(MADEIRA_\w+)" *\)'
PRESENCE = re.compile(r'(?:! *' + G + r'(?! *\[)|' + G + r' *(?:!=|==) *(?:NULL|0|nil|nullptr)\b|\bif *\( *' + G + r' *\)|\( *' + G + r' *(?:&&|\|\|)|(?:&&|\|\|) *'
                      + G + r' *(?:\)|&&|\|\|)|' + G + r' *\?)')
found = {}
for folder in FOLDERS:
    for path in sorted((ROOT / folder).rglob("*")):
        if path.suffix not in (".c", ".m", ".mm", ".cpp", ".h", ".hpp") or not path.is_file():
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        if 'getenv' not in text:
            continue
        lines = text.split("\n")
        for i, line in enumerate(lines):
            for m in PRESENCE.finditer(line):
                name = next(g for g in m.groups() if g)
                near = "\n".join(lines[i:i + 3])
                # the value is read as well, or an unset variable gets its default here
                value = re.search(r'(?:ato[il]|str\w+|\w*off_word|\w+_from_env) *\( *getenv *\( *"' + name + r'"|getenv *\( *"' + name + r'" *\) *(?:\[|:)|setenv *\( *"' + name + '"', near)
                if not value:
                    found.setdefault(name, []).append(f"{path.relative_to(ROOT)}:{i + 1}")
check(len(found) >= 10, "the scan finds the old switches", str(found))
for name in sorted(set(found) - listed - set(ALLOWED)):
    check(False, f"{name} is on for any value, 0 included: test its value, or add it to madeira_presence_switches", " ".join(found[name]))
check(not (set(found) - listed - set(ALLOWED)), "every switch read by presence is in madeira_presence_switches")
check(not (listed & set(ALLOWED)), "no plumbing in madeira_presence_switches")
i_game = bridge.index('fprintf(stderr, "[madeira-env] game %s=%s\\n"')
i_drop = bridge.rindex("madeira_env_drop_off_values();")
check(i_game < i_drop < bridge.index("madeira_mem_breakdown_start();   /* mem-breakdown"), "off values are dropped after the game's lines are exported")


def func(text, head):
    start = text.index(head)
    return text[start:text.index("\n}\n", start) + 3]


with tempfile.TemporaryDirectory(prefix="madeira-off-values-") as tmp:
    tmp = Path(tmp)
    names = sorted(listed)
    (tmp / "a.c").write_text("#pragma GCC diagnostic ignored \"-Wunused-function\"\n#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include <strings.h>\n"
                             + func(bridge, "static int madeira_cfg_off_word(") + table + "\n"
                             + func(bridge, "static void madeira_env_drop_off_values(void)")
                             + "int main(void){ madeira_env_drop_off_values(); for (size_t i = 0; i < sizeof(madeira_presence_switches)/sizeof(*madeira_presence_switches); i++)"
                               " { const char *v = getenv(madeira_presence_switches[i]); printf(\"%s\\n\", v ? v : \"<unset>\"); } return 0; }\n")
    subprocess.run([CC, "-std=gnu11", "-Wall", "-Wextra", "-Werror", str(tmp / "a.c"), "-o", str(tmp / "a")], check=True)

    def run(value, **more):
        env = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}
        if value is not None:
            env.update({n: value for n in names})
        env["MADEIRA_OFF_VALUES"] = "1"
        env.update(more)
        return set(subprocess.run([str(tmp / "a")], env=env, check=True, capture_output=True, text=True).stdout.split("\n")[:len(names)])

    for v in ("0", "off", "OFF", "no", "false", "False", ""):
        check(run(v) == {"<unset>"}, f"value {v!r} turns every listed switch off", str(run(v)))
    for v in ("1", "on", "yes", "2", "js"):
        check(run(v) == {v}, f"value {v!r} stays", str(run(v)))
    check(run(None) == {"<unset>"}, "unset stays unset")
    check(run("0", MADEIRA_OFF_VALUES="0") == {"0"}, "MADEIRA_OFF_VALUES=0: as before")
    env0 = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}
    env0.update({n: "0" for n in names})
    check(set(subprocess.run([str(tmp / "a")], env=env0, check=True, capture_output=True, text=True).stdout.split("\n")[:len(names)]) == {"0"}, "MADEIRA_OFF_VALUES unset: as before (off by default)")

    if not SWIFTC:
        print("SKIP: no swiftc, MadeiraConfig.flag not run")
    else:
        (tmp / "main.swift").write_text(r'''
import Foundation
setvbuf(stdout, nil, _IONBF, 0)
var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
let fm = FileManager.default
for d in [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory] {
    try fm.createDirectory(at: fm.urls(for: d, in: .userDomainMask).first!, withIntermediateDirectories: true)
}
func cfg(_ pairs: [String: String?]) { for (k, v) in pairs { MadeiraConfig.set(k, v) } }
func flag(_ fallback: Bool = true) -> Bool { MadeiraConfig.flag("MADEIRA_T", fallback: fallback) }
cfg(["env.MADEIRA_GAME_LINE_FIRST": "1"])
cfg(["env.MADEIRA_T": "1"])
try MadeiraConfig.applyGame("env.MADEIRA_T = 0")
check(!flag(), "game 0 wins over madeira.cfg 1")
MadeiraConfig.endGame()
check(flag(), "after the game madeira.cfg counts again")
cfg(["env.MADEIRA_T": "0"])
check(!flag(), "a setting changed in the library counts at once")
try MadeiraConfig.applyGame("env.MADEIRA_T = 0\nenv.MADEIRA_T = on")
check(flag(), "game's last line wins over madeira.cfg 0")
try MadeiraConfig.applyGame("env.MADEIRA_T =")
check(!flag(), "an empty game line sets nothing")
try MadeiraConfig.applyGame("swap-mb = 1")
check(!flag(), "a game without the line: madeira.cfg")
try MadeiraConfig.applyGame("env.MADEIRA_T = 1")
try MadeiraConfig.applyGame(nil)
check(!flag(), "a start without lines drops the last game's")
cfg(["env.MADEIRA_T": nil, "x": "1"])
setenv("MADEIRA_T", "0", 1); check(!flag(), "neither: the environment")
unsetenv("MADEIRA_T"); check(flag() && !flag(false), "nothing set: the fallback")
cfg(["env.MADEIRA_T": "1", "env.MADEIRA_GAME_LINE_FIRST": "0"])
try MadeiraConfig.applyGame("env.MADEIRA_T = 0")
check(flag(), "MADEIRA_GAME_LINE_FIRST = 0: madeira.cfg first, as before")
exit(bad == 0 ? 0 : 1)
''')
        subprocess.run([SWIFTC, "-swift-version", "5", "-o", str(tmp / "s"), str(tmp / "main.swift"), str(ROOT / "app/Madeira/MadeiraConfig.swift")], check=True)
        home = tmp / "home"
        home.mkdir()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("MADEIRA_", "XDG_"))}
        env.update(HOME=str(home), CFFIXED_USER_HOME=str(home))
        r = subprocess.run([str(tmp / "s")], env=env, capture_output=True, text=True)
        print(r.stdout, end="")
        check(r.returncode == 0, "MadeiraConfig.flag order", r.stderr[-400:])

lib = read("app/Madeira/Library.swift")
fin = lib[lib.index("    private func finish() {"):]
check("MadeiraConfig.endGame()" in fin[:fin.index("current = nil; activeEntry = nil")], "the session's end drops the game's lines")
for name in ("EPIC_LAUNCHER_PARENT", "DELPHI_X87", "UNITY_VDCFG", "STORE_STEAM_IDENTITY", "STEAM_FIXED_IDENTITY"):
    check(f'startSwitch("MADEIRA_{name}")' in lib, f"env.MADEIRA_{name} is read from the game's own lines too")
sys.exit(1 if failed else 0)
