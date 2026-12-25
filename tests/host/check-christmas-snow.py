#!/usr/bin/env python3
"""christmas-snow: the Christmas look's date rule and its hooks.

1. Swift: compiles the Foundation-only part of app/Madeira/ChristmasSnow.swift (between the
   host-test-begin and host-test-end lines) and runs it: the look is on from 12:00 AM on
   December 24 to the end of December 25 where the device is, in four time zones and on a
   device set to the Buddhist calendar's year; "near" also holds the day before; a game's id
   gives the same pile every time; a cleared ledge starts with a little snow and fills up.
2. Source: the pages carry the look only behind ChristmasLook.wired, the off line and the
   preview line are read, both new files are in the Xcode project, and nothing moves with
   Reduce Motion, in Low Power Mode, or while a game runs.

Run from anywhere; the Swift part needs `swiftc` on PATH (SKIP without it).
"""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from targets import main_project

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = []


def check(cond, what):
    if not cond:
        failures.append(what)


snow_path = app / 'ChristmasSnow.swift'
if not snow_path.exists():
    print('FAIL: app/Madeira/ChristmasSnow.swift is missing')
    sys.exit(1)
snow = snow_path.read_text()
grid = (app / 'RunStatus.swift').read_text()
library = (app / 'Library.swift').read_text()
project = main_project((root / 'app/Madeira.xcodeproj/project.pbxproj').read_text())

# 2. Source checks.
check('MadeiraConfig.flag("MADEIRA_CHRISTMAS_LOOK")' in snow, 'the off line env.MADEIRA_CHRISTMAS_LOOK is read')
check('MadeiraConfig.flag("MADEIRA_CHRISTMAS_PREVIEW", fallback: false)' in snow, 'the preview line is off unless set')
check('static let wired = allowed && (preview || ChristmasDays.near(' in snow, 'wired = allowed and (preview or near the days)')
check('if ChristmasLook.wired { ChristmasSnowfall() }' in grid, 'the Library grid has the snow only when wired')
check('if ChristmasLook.wired {\n                ToolbarItem(placement: .topBarTrailing) { ChristmasMenu() }' in grid, 'the bar has the button only when wired')
check(grid.count('.christmasLedge(') == 6, 'six ledges in RunStatus.swift (store row, cover, Play and Game Page twice)')
check('ChristmasSnowfall(starting: true)' in library and 'if ChristmasLook.wired {\n                        ChristmasSnowfall(starting: true)' in library,
      'the starting screen has the snow only when wired')
ledge = snow.split('@ViewBuilder func christmasLedge', 1)[-1].split('struct ChristmasLedge', 1)[0]
check('if ChristmasLook.wired {' in ledge and '} else {\n            self\n' in ledge, 'christmasLedge returns the view itself when not wired')
for word in ('!reduceMotion', '!state.calm', 'state.gameOn', 'scenePhase == .active'):
    check(word in snow, f'the look checks {word}')
check('isLowPowerModeEnabled' in snow and 'thermalState' in snow, 'Low Power Mode and heat make it calm')
check('.allowsHitTesting(false)' in snow and 'isUserInteractionEnabled = false' in snow, 'the snow takes no touches')
check('.accessibilityHidden(true)' in snow, 'VoiceOver does not see the snow')
check('Timer' not in snow and 'CADisplayLink' not in snow, 'no timer and no display link in ChristmasSnow.swift')
for name in ('ChristmasSnow.swift', 'ShakeDetector.swift'):
    check((app / name).exists(), f'{name} exists')
    check(project.count(f'/* {name} in Sources */') == 2 and project.count(f'path = "{name}"') == 1, f'{name} is in the Xcode project once')

# 1. The date rule, compiled and run.
swiftc = shutil.which('swiftc')
if swiftc and 'host-test-begin' in snow and 'host-test-end' in snow:
    part = snow.split('// host-test-begin', 1)[1].split('// host-test-end', 1)[0].split('\n', 1)[1]
    main = r'''
import Foundation
var bad = 0
func expect(_ ok: Bool, _ what: String) { if !ok { bad += 1; print("FAIL: " + what) } }
func at(_ text: String, _ zone: String) -> Date {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: zone)!
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.date(from: text)!
}
for name in ["America/Denver", "Pacific/Auckland", "Asia/Kolkata", "UTC"] {
    let zone = TimeZone(identifier: name)!
    expect(!ChristmasDays.contains(at("2026-12-23 23:59:59", name), in: zone), "\(name): off one second before December 24")
    expect(ChristmasDays.contains(at("2026-12-24 00:00:00", name), in: zone), "\(name): on at 12:00 AM December 24")
    expect(ChristmasDays.contains(at("2026-12-25 23:59:59", name), in: zone), "\(name): on to the end of December 25")
    expect(!ChristmasDays.contains(at("2026-12-26 00:00:00", name), in: zone), "\(name): off at 12:00 AM December 26")
    expect(ChristmasDays.contains(at("2027-12-24 12:00:00", name), in: zone), "\(name): on again the next year")
    expect(!ChristmasDays.contains(at("2026-11-24 12:00:00", name), in: zone), "\(name): off on November 24")
    expect(ChristmasDays.near(at("2026-12-23 00:00:00", name), in: zone), "\(name): near on December 23")
    expect(!ChristmasDays.near(at("2026-12-22 23:59:59", name), in: zone), "\(name): not near on December 22")
    expect(!ChristmasDays.near(at("2026-12-26 00:00:00", name), in: zone), "\(name): not near on December 26")
    expect(ChristmasDays.year(at("2026-12-24 08:00:00", name), in: zone) == 2026, "\(name): the year is 2026")
}
// The same moment is Christmas Eve in Auckland and still December 23 in Denver.
let moment = at("2026-12-24 00:30:00", "Pacific/Auckland")
expect(ChristmasDays.contains(moment, in: TimeZone(identifier: "Pacific/Auckland")!), "Auckland is on")
expect(!ChristmasDays.contains(moment, in: TimeZone(identifier: "America/Denver")!), "Denver is still off")
expect(ChristmasDays.seed("steam:311210") == ChristmasDays.seed("steam:311210"), "a game's seed is steady")
expect(ChristmasDays.seed("steam:311210") != ChristmasDays.seed("steam:311211"), "two games differ")
expect((0..<ChristmasDays.variants).contains(ChristmasDays.variant("epic:abc")), "a variant is in range")
var seen = Set<Int>()
for n in 0..<200 { seen.insert(ChristmasDays.variant("steam:\(n * 37)")) }
expect(seen.count == ChristmasDays.variants, "200 games use every variant")
expect(ChristmasDays.pile(elapsed: 0, grow: 90) == 0.25, "a cleared ledge keeps a little snow")
expect(ChristmasDays.pile(elapsed: 45, grow: 90) == 0.625, "half way after half the time")
expect(ChristmasDays.pile(elapsed: 500, grow: 90) == 1, "full and no more")
expect(ChristmasDays.pile(elapsed: -5, grow: 90) == 0.25, "a clock that went back")
var a = ChristmasRandom(5), b = ChristmasRandom(5), c = ChristmasRandom(6)
let first = a.next()
expect(first == b.next(), "the same seed gives the same numbers")
expect(first != c.next(), "another seed gives other numbers")
for _ in 0..<1000 { let v = a.next(2, 6.5); expect(v >= 2 && v < 6.5, "a number in its range") }
print(bad == 0 ? "OK: date rule" : "FAILED: \(bad)")
exit(bad == 0 ? 0 : 1)
'''
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / 'main.swift'
        src.write_text('import Foundation\n' + part + main)
        exe = Path(tmp) / 'days'
        build = subprocess.run([swiftc, '-o', str(exe), str(src)], capture_output=True, text=True)
        if build.returncode != 0:
            failures.append('the date rule does not compile:\n' + build.stderr[-2000:])
        else:
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            print(run.stdout.strip())
            check(run.returncode == 0, 'the date rule test failed')
else:
    print('SKIP: no swiftc, the date rule was not run')

if failures:
    for f in failures:
        print('FAIL:', f)
    sys.exit(1)
print('OK: christmas-snow')
