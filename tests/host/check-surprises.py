#!/usr/bin/env python3
"""The firework spinner (app/Madeira/Surprises.swift): on all year with its off switch, progress bars
left alone, and nothing left of the Christmas and New Year look (the maintainer, Dec 25 2026)."""
from pathlib import Path
import re, sys

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


source = (app / 'Surprises.swift').read_text(encoding='utf-8')
project = (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text(encoding='utf-8')
check(project.count('A1005B01 /* Surprises.swift in Sources */') == 2 and
      project.count('A2005B01 /* Surprises.swift */') == 3, 'Surprises.swift is in the app target')
check('MadeiraConfig.flag("MADEIRA_FIREWORK_SPINNER")' in source, 'env.MADEIRA_FIREWORK_SPINNER = 0 keeps the normal spinner')
check('configuration.fractionCompleted == nil' in source, 'bars and rings that show how far something is stay as they are')
check('isReduceMotionEnabled' in source and '!reduceMotion' in source, 'Reduce Motion keeps the normal spinner')
check(not re.search(r'\bDate\(|Calendar|TimeZone', source), 'the firework does not depend on the date')
check('.surpriseSpinner()' in (app / 'MadeiraApp.swift').read_text(encoding='utf-8'), 'the app has it')
overlay = (app / 'ContentView.swift').read_text(encoding='utf-8').split('struct TouchControlsOverlay: View', 1)[1].split('\n}\n', 1)[0]
check('.surpriseSpinner()' in overlay, 'the starting screen has it')
check('Surprises.launchSpinner()' in (app / 'Library.swift').read_text(encoding='utf-8'), 'the launch curtain has it')

gone = re.compile(r'christmas(?:Ledge|Snow|Look|State)|ShakeDetector|NewYear|NEW_YEAR|MADEIRA_CHRISTMAS|surprise-preview|skyNow', re.I)
left = [p.name for p in [*app.rglob('*.swift'), root / 'build/tools/gen-config-catalog.py'] if gone.search(p.read_text(encoding='utf-8', errors='replace'))]
check(not left and not gone.search(project), 'nothing is left of the holiday look ' + ' '.join(left))

print(f'{failures} failure(s)')
sys.exit(failures != 0)
