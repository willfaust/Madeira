#!/usr/bin/env python3
"""steam-numbers: a Steam game's library entry has an install folder and no program name, so TestDefaults.matches() can
only find it by its Steam number. Every per-game row that names the program of a game sold on Steam needs steam:<number>."""
import pathlib, re, sys

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2])
STEAM = {  # program (lower case) -> Steam number, each read from the store on Dec 25-29 2026 (F1 2013: from the rows, no longer sold)
    "rottr.exe": 391220, "ninja.exe": 35000, "titanfall2.exe": 1237970, "dyinglightgame.exe": 239140, "bf3.exe": 1238820,
    "legobatmanlotdk-win64-shipping.exe": 2215200, "sonic_x_shadow_generations.exe": 2513280,
    "sonicracingcrossworldssteam.exe": 2486820, "fifa23.exe": 1811260, "wizardgraphicalclient.exe": 799960, "tesv.exe": 72850,
    "p5r.exe": 1687950, "jwe.exe": 648350, "jwe2.exe": 1244460, "hoi4.exe": 394360, "hollow_knight.exe": 367520,
    "left4dead2.exe": 550, "mudrunner.exe": 675010, "nierautomata.exe": 524220, "peak.exe": 3527290, "slimerancher2.exe": 1657630,
    "dredge.exe": 1562430, "f1_2013.exe": 223670, "blender.exe": 365670, "thewolfamongusremastered.exe": 3884860,
    "breachline.exe": 5393860, "totally reliable delivery service.exe": 1011670, "blue prince.exe": 1569580,
    "citystate metropolis.exe": 2828020, "splintercell3.exe": 13570,
    "planet crafter.exe": 1284190, "theforest.exe": 242760, "schedule i.exe": 3164500, "hollow knight silksong.exe": 1030300,
    "drift legends 2.exe": 3664010, "the park keeper.exe": 5484380, "dworigins.exe": 2384580,
}
NOT_ON_STEAM = {  # rows made of only these need no number
    "hades.exe",  # the Game Pass copy's own crash; the Steam copy runs without it
    "game_f_x64_eos.exe",  # Alan Wake Remastered, on Epic only
    "nfsw.exe", "need for speed the run.exe", "war3.exe", "fifa.exe", "fut12go.exe", "bambu-studio.exe", "minecraft.windows.exe",
    "starsector.exe", "microsoft bubble.exe", "eosbootstrapper.exe", "robloxstudiobeta.exe", "robloxstudioinstaller.exe", "robloxplayerbeta.exe",
    "plutonium.exe", "plutonium-launcher-win32.exe", "plutonium-bootstrapper-win32.exe",
}
bad, rows = [], 0
for name in ("app/Madeira/TestDefaults.swift", "build/tools/gen-config-catalog.py"):
    text = (root / name).read_text(encoding="utf-8")
    for m in re.finditer(r'(["\'])((?:(?:exe|steam|dir):[^\s"\']+ ?)+)\1', text):
        tokens = m[2].split()
        exes = [t[4:].replace("%20", " ").lower() for t in tokens if t.startswith("exe:")]
        if not exes: continue
        rows += 1
        where = f"{name}:{text.count(chr(10), 0, m.start()) + 1}"
        for e in exes:
            if e in STEAM and f"steam:{STEAM[e]}" not in tokens: bad.append(f"{where}: {e} without steam:{STEAM[e]}")
        if not any(t.startswith("steam:") for t in tokens):
            bad += [f"{where}: {e} has no Steam number (add it, or list it in NOT_ON_STEAM)" for e in exes if e not in NOT_ON_STEAM]
print("\n".join(bad))
if bad or rows < 50: sys.exit(f"FAIL: {len(bad)} of {rows} rows")
print(f"PASS: steam-numbers ({rows} rows)")
