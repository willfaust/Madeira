#!/usr/bin/env python3
"""Surprises on certain days (app/Madeira/Surprises.swift): the date rule itself, run on Linux, and
that every place that shows the app's spinner has its off switch and leaves progress bars alone.

  --require-swift   fail, instead of skipping the date rule, when there is no Swift compiler
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile
from targets import main_project

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


source = (app / 'Surprises.swift').read_text(encoding='utf-8')
project = main_project((app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text(encoding='utf-8'))
check(project.count('A1005B01 /* Surprises.swift in Sources */') == 2 and
      project.count('A2005B01 /* Surprises.swift */') == 3, 'Surprises.swift is in the app target')
check('MadeiraConfig.flag("MADEIRA_NEW_YEAR_SPINNER")' in source, 'env.MADEIRA_NEW_YEAR_SPINNER = 0 keeps the normal spinner')
check('configuration.fractionCompleted == nil' in source, 'bars and rings that show how far something is stay as they are')
check('isReduceMotionEnabled' in source and '!reduceMotion' in source, 'Reduce Motion keeps the normal spinner')
check(not re.search(r'URLSession|URLRequest|https?://', source), 'no network')
check('.surpriseSpinner()' in (app / 'MadeiraApp.swift').read_text(encoding='utf-8'), 'the app has it')
overlay = (app / 'ContentView.swift').read_text(encoding='utf-8').split('struct TouchControlsOverlay: View', 1)[1].split('\n}\n', 1)[0]
check('.surpriseSpinner()' in overlay, 'the starting screen has it')
library = (app / 'Library.swift').read_text(encoding='utf-8')
check('Surprises.launchSpinner(on: root.bounds.size)' in library, 'the launch curtain has it')
check('MadeiraConfig.flag("MADEIRA_NEW_YEAR_SKY")' in source and 'isLowPowerModeEnabled' in source and 'thermalState' in source,
      'the soft fireworks have their own off line and stay away in Low Power Mode and on a hot device')
starting = library.split('if model.startingScreen, let entry = model.startingEntry {', 1)[1].split('if !model.startingScreen', 1)[0]
check('if Surprises.skyNow, dockStart.failure == nil, model.poolRestartNote == nil {' in starting and library.count('NewYearSky()') == 1,
      'the soft fireworks are only on the starting screen, and not over a start that stopped')
check('ChristmasLook.wired && ChristmasState.shared.today' in source and 'forKey: ChristmasLook.offYearKey) != ChristmasState.shared.year' in source,
      'at Christmas they follow the Christmas look and its off switch')

start = source.index('enum SurpriseDay')
rule = source[start:source.index('\n}\n', start) + 3]
swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no Swift compiler: the date rule did not run')
    failures += '--require-swift' in sys.argv
else:
    main = 'import Foundation\n' + rule + r'''
func at(_ text: String, _ zone: TimeZone) -> Date {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian)
    f.timeZone = zone; f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.date(from: text)!
}
func day(_ text: String, _ zone: TimeZone) -> String { SurpriseDay.on(at(text, zone), in: zone)?.rawValue ?? "-" }
func near(_ text: String, _ zone: TimeZone) -> String { SurpriseDay.nearNewYear(at(text, zone), in: zone) ? "near" : "-" }
for name in ["America/Denver", "Asia/Tokyo", "Pacific/Kiritimati", "Pacific/Pago_Pago"] {
    let z = TimeZone(identifier: name)!
    print(name, day("2026-12-31 23:59:59", z), day("2027-01-01 00:00:00", z), day("2027-01-01 23:59:59", z), day("2027-01-02 00:00:00", z),
          near("2026-12-24 23:59:59", z), near("2026-12-25 00:00:00", z), near("2027-01-01 23:59:59", z), near("2027-01-02 00:00:00", z), near("2027-07-01 12:00:00", z))
}
let denver = TimeZone(identifier: "America/Denver")!, tokyo = TimeZone(identifier: "Asia/Tokyo")!
print("elsewhere", SurpriseDay.on(at("2026-12-31 20:00:00", denver), in: denver)?.rawValue ?? "-", SurpriseDay.on(at("2026-12-31 20:00:00", denver), in: tokyo)?.rawValue ?? "-")
'''
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / 'main.swift'
        src.write_text(main, encoding='utf-8')
        built = subprocess.run([swiftc, '-o', str(Path(tmp) / 'days'), str(src)], capture_output=True, text=True)
        print(built.stderr if built.returncode else '', end='')
        out = subprocess.run([str(Path(tmp) / 'days')], capture_output=True, text=True).stdout.splitlines() if built.returncode == 0 else []
    for name in ['America/Denver', 'Asia/Tokyo', 'Pacific/Kiritimati', 'Pacific/Pago_Pago']:
        check(f'{name} - new-year new-year - - near near - -' in out, f'January 1 from midnight to midnight, and the week before it: {name}')
    check('elsewhere - new-year' in out, 'it is the date where the device is')

print(f'{failures} failure(s)')
sys.exit(failures != 0)
