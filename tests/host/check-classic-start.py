#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""classic-start: the starting screen over the game's own artwork. Checks that it keeps every button of the step
list's screen, that its artwork goes with it, and that the off switch leads back; then compiles the real choice of
the picture and the cover's size (Library.swift) with stand-ins and runs them. The run part needs swiftc."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

text = (Path(__file__).resolve().parents[2] / 'app/Madeira/Library.swift').read_text()
failures = 0


def check(ok, what):
    global failures
    print(('PASS ' if ok else 'FAIL ') + what)
    failures += not ok


def member(start, source=text):
    """One brace-matched member; empty when it is not there."""
    if start not in source:
        return ''
    i = source.index(start)
    depth = 0
    for k in range(source.index('{', i), len(source)):
        depth += {'{': 1, '}': -1}.get(source[k], 0)
        if depth == 0:
            return source[i:k + 1] + '\n'
    raise AssertionError(start)


controls = member('var classicControls: some View')
old = member('var lookControls: some View')
ids = set(re.findall(r'"(ln-[a-z]+)"', old))
check(len(ids) == 5 and ids == set(re.findall(r'"(ln-[a-z]+)"', controls)), 'buttons: the same ones as on the step list')
for call in ('model.stopStartToLibrary()', 'model.closeForInstallsRestart()', 'model.toggleLaunchLogs()',
             'dockStart.showDesktop(model)', 'model.showGameView(reason: "button")'):
    check(call in old and call in controls, 'buttons: ' + call)
words = member('func classicWords(')
for part in ('lookFailure(entry)', 'dockStatus', 'launchIdleStatus', 'DockInstallers.note', 'model.startingSince', 'LibraryLiveLogs()'):
    check(part in words, 'words: ' + part)
check(all('StartScreenPad(failed: failed)' in member(f) for f in ('func classicLaunch(', 'func newLookLaunch(')), 'controller: one layer for both looks')
# (start-glass) Only the stopped start's card on this screen is glass; Reduce Transparency and the off line keep it solid.
card = member('struct StockStartCard: ViewModifier')
look = (Path(__file__).resolve().parents[2] / 'app/Madeira/NewLook.swift').read_text()
check('lookFailure(entry).environment(\\.startGlass, ClassicStart.glass)' in words and text.count('.environment(\\.startGlass') == 1,
      'glass: the card of a stopped start, nothing else')
check('MadeiraConfig.flag("MADEIRA_START_GLASS")' in text and 'static let defaultValue = false' in member('struct StartGlassKey', look), 'glass: off line')
check('if glass, !reduceTransparency {' in card and 'glassEffect(.regular, in: shape)' in card and '.ultraThinMaterial, in: shape' in card
      and 'secondarySystemGroupedBackground' in card, 'glass: iOS 26, before it, and solid with Reduce Transparency')
check('else if glass { button.buttonStyle(GlassCardButtonStyle()) } else { button.buttonStyle(.bordered) }' in member('struct NewLookSheetButton: View', look),
      'glass: its grey buttons, and no others')
hud = member('struct LibraryHUD: View')
check('if ClassicStart.on { classicLaunch(entry, geometry: geo) } else { newLookLaunch(entry, geometry: geo) }' in hud
      and 'else { StockStartBackground() }' in hud, 'off: the step list and its background')
check('if ClassicStart.on, !starting { LaunchCurtain.shared.dropArt() }' in hud, 'memory: the artwork goes when the starting screen does')
drop = member('func dropArt()')
check('coverImage = nil' in drop and 'heroImage = nil' in drop, 'memory: both pictures')

swiftc = shutil.which('swiftc') or str(Path.home() / 'sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc')
if not os.path.exists(swiftc):
    print('SKIP: the run part, no swiftc')
elif member('enum ClassicStart'):
    program = r'''
import Foundation
typealias CGFloat = Double
struct UIImage: Sendable { let name: String }
nonisolated(unsafe) var online: Set<String> = []
nonisolated(unsafe) var asked: [String] = []
func fetch(_ url: URL) async -> Data? { asked.append(url.lastPathComponent); return online.contains(url.lastPathComponent) ? Data(url.lastPathComponent.utf8) : nil }
func blurred(_ image: UIImage) -> UIImage? { UIImage(name: "soft " + image.name) }
enum LibraryCoverCache {
    static func downsample(data: Data, pixelWidth: Int) -> UIImage? { UIImage(name: String(decoding: data, as: UTF8.self)) }
    static func downsample(url: URL, pixelWidth: Int) -> UIImage? { online.contains(url.lastPathComponent) ? UIImage(name: url.lastPathComponent) : nil }
}
''' + member('static func coverHeight(').replace('static ', '') + member('nonisolated static func picture(').replace('nonisolated static ', '') + r'''
nonisolated(unsafe) var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { bad += 1 } }
let hero = URL(string: "https://x/hero")!, a = URL(string: "https://x/a")!, b = URL(string: "https://x/b")!, file = URL(fileURLWithPath: "/x/file")
online = ["hero", "a"]
check(await picture(hero: hero, resident: UIImage(name: "r"), file: file, covers: [a])?.name == "hero", "picture: the wide artwork, not blurred")
check(asked == ["hero"], "picture: and nothing else is downloaded")
online = ["a"]
check(await picture(hero: hero, resident: UIImage(name: "r"), file: file, covers: [a])?.name == "soft r", "picture: no wide artwork, the cover on screen already, blurred")
online = ["file", "a"]
check(await picture(hero: nil, resident: nil, file: file, covers: [a])?.name == "soft file", "picture: a game that is not from Steam, its own cover")
online = ["b"]
check(await picture(hero: hero, resident: nil, file: file, covers: [a, b])?.name == "soft b", "picture: the first cover there is")
online = []
check(await picture(hero: hero, resident: nil, file: file, covers: [a, b]) == nil, "picture: none, the plain background")
check(await picture(hero: nil, resident: nil, file: nil, covers: []) == nil, "picture: a game with no artwork at all")
for (name, w, h) in [("iPhone SE", 375.0, 647.0), ("iPhone 15 Pro", 393, 759), ("iPad 13", 1024, 1322)] {
    for busy in [false, true] {
        let up = coverHeight(available: h, wide: false, busy: busy), side = coverHeight(available: w - 21, wide: true, busy: busy)
        check(up * 2 / 3 < w - 40 && up < h * 0.5, "size: \(name) upright \(Int(up))")
        check(side < w - 60 && side * 2 / 3 < h * 0.4, "size: \(name) on its side \(Int(side))")
    }
}
exit(bad == 0 ? 0 : 1)
'''
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / 'main.swift').write_text(program)
        built = subprocess.run([swiftc, '-swift-version', '5', '-o', d + '/t', d + '/main.swift'], capture_output=True, text=True)
        if built.returncode:
            print(built.stderr); failures += 1
        else:
            failures += subprocess.run([d + '/t']).returncode
print('check-classic-start: ' + ('PASS' if not failures else 'FAIL'))
sys.exit(1 if failures else 0)
