#!/usr/bin/env python3
"""Hearts on the Credits page (app/Madeira/CreditsHearts.swift): only on that page, with an off line,
no touches taken, Reduce Motion respected, and the shake rule itself, run on Linux.

  --require-swift   fail, instead of skipping the shake rule, when there is no Swift compiler
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


path = app / 'CreditsHearts.swift'
source = path.read_text(encoding='utf-8') if path.exists() else ''
project = (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text(encoding='utf-8')
settings = (app / 'SettingsPages.swift').read_text(encoding='utf-8')
check(project.count('A1005B02 /* CreditsHearts.swift in Sources */') == 2 and
      project.count('A2005B02 /* CreditsHearts.swift */') == 3, 'CreditsHearts.swift is in the app target')
check('MadeiraConfig.flag("MADEIRA_CREDITS_HEARTS")' in source and
      '"env.MADEIRA_CREDITS_HEARTS"' in (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8'),
      'env.MADEIRA_CREDITS_HEARTS = 0 turns it off, and All settings lists it')
check('if page == .credits, CreditsHearts.enabled { CreditsHearts() }' in settings and
      sum(p.read_text(encoding='utf-8', errors='replace').count('CreditsHearts()') for p in app.rglob('*.swift')) == 1,
      'it is on the Credits page and nowhere else')
check('.allowsHitTesting(false)' in source and 'isUserInteractionEnabled = false' in source, 'it never takes a touch')
check('showers: reduceMotion ? 0 : shakes' in source, 'Reduce Motion: nothing falls')
check('.onDisappear { shown = false }' in source and 'shown && scenePhase == .active' in source and 'else { watch.stop() }' in source,
      'the accelerometer is read only while the page is in front')
check(source and not re.search(r'URLSession|URLRequest|https?://', source), 'no network')

swiftc = shutil.which('swiftc')
if not swiftc or 'struct ShakeRule' not in source:
    print('SKIP: no Swift compiler: the shake rule did not run')
    failures += '--require-swift' in sys.argv
else:
    start = source.index('struct ShakeRule')
    main = 'import Foundation\n' + source[start:source.index('\n}\n', start) + 3] + r"""
/// Shakes counted over `seconds` of readings at 50 a second; gravity is on y.
func count(_ seconds: Double, _ side: (Double) -> Double) -> Int {
    var rule = ShakeRule(), n = 0
    for i in 0..<Int(seconds * 50) {
        let t = Double(i) / 50
        if rule.add(x: side(t), y: -1, z: 0, time: 1000 + t) { n += 1 }
    }
    return n
}
func wave(_ g: Double, _ perSecond: Double) -> (Double) -> Double { { g * sin(2 * .pi * perSecond * $0) } }
print("shake", count(0.8, wave(2.5, 4)))
print("long", count(3, wave(2.5, 4)))
print("still", count(5, { _ in 0 }))
print("walk", count(10, wave(0.6, 2)))
print("knock", count(3, { $0 >= 1 && $0 < 1.04 ? 4 : 0 }))
print("push", count(3, { $0 >= 1 && $0 < 1.4 ? 2.5 : 0 }))
print("slow", count(10, wave(2, 0.5)))
"""
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / 'main.swift'
        src.write_text(main, encoding='utf-8')
        built = subprocess.run([swiftc, '-o', str(Path(tmp) / 'shake'), str(src)], capture_output=True, text=True)
        print(built.stderr if built.returncode else '', end='')
        out = dict(l.split() for l in subprocess.run([str(Path(tmp) / 'shake')], capture_output=True, text=True).stdout.splitlines()) if built.returncode == 0 else {}
    check(out.get('shake') == '1', 'a short shake counts once')
    check(out.get('long') in ('2', '3'), 'shaking on for three seconds counts again about once a second')
    for name in ['still', 'walk', 'knock', 'push', 'slow']:
        check(out.get(name) == '0', f'not a shake: {name}')

print(f'{failures} failure(s)')
sys.exit(failures != 0)
