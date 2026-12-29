#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""(rocket-league-epic-list) Rocket League from Epic gets its own recommended list.

Epic's library entry is ...\\Binaries\\Win64\\Launcher.exe, so the list, matched by RocketLeague.exe, never reached it
(0.2.235 and 0.2.236 reports: "a game without a list of its own", "swap file 0 MB"). Runs the real GameRecommendations.swift,
GameRecommendationsApply.swift and RecommendedMerge.swift over the configs of those reports. Without swiftc only the
source anchors are checked.
"""
import os, shutil, subprocess, sys, tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1] / 'app/Madeira'
apply_src = (APP / 'GameRecommendationsApply.swift').read_text(encoding='utf-8')
assert 'if entry.epicAppName == rocketLeagueEpicAppName, rocketLeagueEnabled { return rocketLeagueEpic }' in apply_src
print('PASS: the Epic copy is looked up by its Epic app name, behind env.MADEIRA_REC_ROCKET_LEAGUE')

# The stand-ins of check-game-recommendations.py, with the real RecommendedMerge.swift in place of its empty one.
text = (HERE / 'check-game-recommendations.py').read_text(encoding='utf-8')
space = {'__file__': str(HERE / 'check-game-recommendations.py'), '__name__': 'stand-ins'}
argv, sys.argv = sys.argv, sys.argv[:1]
exec(compile(text.split("\nmain = r'''")[0], 'check-game-recommendations.py', 'exec'), space)
sys.argv = argv
stubs = space['stubs']
start = stubs.index('enum RecommendedMerge {')
stubs = stubs[:start] + stubs[stubs.index('enum SharedConfigs {'):]

MAIN = r'''import Foundation
typealias R = GameRecommendations
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { exit(1) } }
for k in ["madeira.recommended.applied", "madeira.recommended.merged", "madeira.recommended.mergeDeclined", "madeira.recommended.mergePending"] {
    UserDefaults.standard.removeObject(forKey: k)
}
let win64 = #"\Epic Games\rocketleague\Binaries\Win64\Launcher.exe"#
func epic(_ drive: String) -> LibraryEntry { LibraryEntry(epicAppName: "Sugar", title: "Rocket League", windowsPath: drive + win64) }
let swap = ["swap-mb": "8192", "swap-mode": "2", "swap-min-mb": "4", "swap-images": "1", "env.MADEIRA_SWAP_LATE": "1"]
func values(_ e: LibraryEntry) -> [String: String] { GameProfile.parse(GameProfile(windowsPath: e.windowsPath).text) }
func has(_ e: LibraryEntry, _ want: [String: String]) -> Bool { let v = values(e); return want.allSatisfy { v[$0.key] == $0.value } }

let sixGB: UInt64 = 5_914 << 20, eightGB: UInt64 = 7_500 << 20, twelveGB: UInt64 = 11_695 << 20
R.deviceRAMBytes = sixGB
check(R.recommendation(for: epic("C:"))?.id == "rocket-league", "Epic's Launcher.exe gets Rocket League's list")
check(R.recommendation(for: LibraryEntry(title: "Another game", windowsPath: #"C:\Games\Another\Launcher.exe"#))?.id == "standard",
      "another game's Launcher.exe does not")
check(R.recommendation(windowsPath: #"C:\x\RocketLeague.exe"#, steamAppID: nil)?.launchMode == "desktop", "Steam's copy keeps its start")

// A game added now.
var fresh = epic("C:")
_ = R.prepare(&fresh, new: true)
check(has(fresh, swap), "6 GB, new game: all five lines")
check(fresh.launchMode == nil && fresh.startServices == nil, "its start stays the normal one")

// The player of the 235 and 236 iPad reports: the standard list, then lines from the game page, then Get Help's.
let base = R.standard.config + "\n"
let page = "\n# New fix turned on from the game page: linux-noeac\nenv.MADEIRA_LINUX_NOEAC = 1\n\n# New fix turned on from the game page: linux-ram-budget\nenv.MADEIRA_LINUX_RAM_BUDGET = auto\nram-reserve-mb = 2304\nvram-trim-mb = 2048\n"
let comments = "\n# Get Help added these on Dec 22, 2026 at 9:51 AM. Undo: Game details > Advanced > Undo Get Help\n# Lets Madeira move up to 8 GB of the game's memory into a file on the device's storage, so iOS doesn't close it.\n\n# Puts the game's whole memory blocks into that file, not only the large ones.\n"
func old(_ drive: String, _ text: String) -> LibraryEntry {
    let e = epic(drive)
    // What 235 did: the standard list, written and marked as Madeira's.
    var asStandard = LibraryEntry(title: e.title, windowsPath: e.windowsPath)
    _ = R.prepare(&asStandard, new: true)
    GameProfile(windowsPath: e.windowsPath).text = text
    return e
}
var ipad = old("D:", base + page + comments)
check(values(ipad)["swap-mb"] == nil, "before: no swap line, as in the report")
_ = R.prepare(&ipad)
check(has(ipad, swap), "6 GB, the reported config: the five lines are added")
check(has(ipad, ["env.MADEIRA_LINUX_NOEAC": "1", "env.MADEIRA_LINUX_RAM_BUDGET": "auto", "ram-reserve-mb": "2304", "vram-trim-mb": "2048"]), "the player's own lines stay")
let once = GameProfile(windowsPath: ipad.windowsPath).text
_ = R.prepare(&ipad)
check(GameProfile(windowsPath: ipad.windowsPath).text == once, "a second pass changes nothing")

// A config the player wrote by hand: the lines go in at the end, and Undo takes them out for good.
var own = old("I:", "pool = 640\n")
_ = R.prepare(&own)
check(has(own, swap) && values(own)["pool"] == "640", "6 GB, a config of the player's own: the five lines are added at its end")
RecommendedMerge.answered(RecommendedMerge.pending, undo: true)
_ = R.prepare(&own)
check(GameProfile(windowsPath: own.windowsPath).text == "pool = 640\n", "Undo takes them out and they stay out")

// The same player two minutes later: Get Help's own swap lines, without the loading fix.
var helped = old("E:", base + page + comments + "\n# Get Help added these on Dec 23, 2026 at 11:51 PM. Undo: Game details > Advanced > Undo Get Help\nswap-mb = 4096\nswap-mode = 2\n")
_ = R.prepare(&helped)
check(has(helped, ["swap-mb": "4096", "swap-mode": "2", "env.MADEIRA_SWAP_LATE": "1"]), "Get Help's swap lines keep their values and the loading fix is added")

// (rocket-league-swap-floor) The 0.3.23 iPad: version 4's lines, or Get Help's, with swap-min-mb = 8 in a config with lines of its own.
var floor8 = old("J:", base + page + "\nswap-mb = 8192\nswap-mode = 2\nswap-min-mb = 8\nswap-images = 1\nenv.MADEIRA_SWAP_LATE = 1\n")
_ = R.prepare(&floor8)
check(has(floor8, swap) && has(floor8, ["env.MADEIRA_LINUX_NOEAC": "1"]), "swap-min-mb = 8 from us becomes 4, the other lines stay")
var floor2 = old("K:", base + page + "\nswap-mb = 8192\nswap-mode = 2\nswap-min-mb = 2\n")
_ = R.prepare(&floor2)
check(has(floor2, ["swap-min-mb": "2"]), "another value is the player's own and stays")

// Nothing changed since the standard list was written: the game's own list replaces it.
var untouched = old("F:", base)
_ = R.prepare(&untouched)
check(has(untouched, swap) && GameProfile(windowsPath: untouched.windowsPath).text.contains("settings for Rocket League"), "an untouched config becomes the list")
check(untouched.launchMode == nil, "a game already there keeps its start")

R.deviceRAMBytes = eightGB
var phone = old("G:", base + page)
_ = R.prepare(&phone)
check(has(phone, swap), "8 GB iPhone: the five lines")
R.deviceRAMBytes = twelveGB
var big = old("H:", base + page)
_ = R.prepare(&big)
check(!GameProfile(windowsPath: big.windowsPath).text.lowercased().contains("swap"), "12 GB: no swap line, as in the runs that played")
'''

compiler = shutil.which('swiftc')
if not compiler:
    print('SKIP: no swiftc here; the fixture was not run')
    sys.exit(0)
with tempfile.TemporaryDirectory(prefix='madeira-rl-epic-') as directory:
    tmp = Path(directory)
    (tmp / 'Stubs.swift').write_text(stubs, encoding='utf-8')
    (tmp / 'main.swift').write_text(MAIN, encoding='utf-8')
    for name in ('drive', 'configs', 'home'):
        (tmp / name).mkdir()
    subprocess.run([compiler, str(APP / 'GameRecommendations.swift'), str(APP / 'GameRecommendationsApply.swift'),
                    str(APP / 'RecommendedMerge.swift'), str(tmp / 'Stubs.swift'), str(tmp / 'main.swift'), '-o', str(tmp / 'run')], check=True)
    env = dict(os.environ, HOME=str(tmp / 'home'), MADEIRA_TEST_DRIVE=str(tmp / 'drive'), MADEIRA_TEST_CONFIGS=str(tmp / 'configs'))
    sys.exit(subprocess.run([str(tmp / 'run')], env=env).returncode)
