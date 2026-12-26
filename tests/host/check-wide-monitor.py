#!/usr/bin/env python3
"""(re9-wide-monitor) env.MADEIRA_WIDE_MONITOR: a game that must not see a screen narrower than 16:9 starts at a 16:9 size.

Runs ResolutionChoices.atLeastWidescreen (GuestDisplay.swift) as compiled Swift, and checks that every place a library game
takes its size from uses LibraryEntry.launchResolution."""
import pathlib, re, shutil, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
app = ROOT / 'app/Madeira'
display = (app / 'GuestDisplay.swift').read_text(encoding='utf-8')
library = (app / 'Library.swift').read_text(encoding='utf-8')
content = (app / 'ContentView.swift').read_text(encoding='utf-8')

wide = re.search(r'    static let widescreen = .*', display).group(0)
body = re.search(r'    static func atLeastWidescreen\(.*?\n    }\n', display, re.S).group(0)
assert library.count('ResolutionChoices.effective(resolution)') == 1, 'a launch reads the Resolution without launchResolution'
assert library.count('knob: launchResolution') == 2 and content.count('$0.launchResolution') == 1
getter = re.search(r'    var launchResolution: String \{.*?\n    }\n', library, re.S).group(0)
assert 'desktop != true' in getter and 'wide == "1" || wide == "720" else { return size }' in getter, 'off unless the line is 1 or 720; never the Desktop entry'
assert 'minLines: wide == "720" ? 720 : 0' in getter and '.filter { $0.1 >= minLines }' in body, '720 keeps at least 720 lines'
print('PASS: every library start takes launchResolution; off by default; the Desktop entry is left alone')

swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no swiftc for the size table')
    sys.exit(0)
cases = {'1152x800': '1280x720', '1160x800': '1280x720', '1112x832': '1280x720', '1024x768': '1280x720', '944x656': '960x540',
         '1280x800': '1280x720', '1920x1200': '1920x1080', '1280x720': '1280x720', '1366x768': '1366x768', '1408x648': '1408x648',
         '1168x536': '1168x536', '2560x1440': '2560x1440', '': '', 'junk': 'junk', '0x0': '0x0'}
main = 'import Foundation\nenum ResolutionChoices {\n' + wide + '\n' + body + '}\n'
main += ''.join(f'print(ResolutionChoices.atLeastWidescreen("{k}"))\n' for k in cases)
with tempfile.TemporaryDirectory() as d:
    src = pathlib.Path(d, 'main.swift'); src.write_text(main, encoding='utf-8')
    subprocess.run([swiftc, str(src), '-o', d + '/t'], check=True)
    out = subprocess.run([d + '/t'], check=True, capture_output=True, text=True).stdout.split('\n')[:len(cases)]
wrong = [(k, v, o) for (k, v), o in zip(cases.items(), out) if v != o]
assert not wrong, wrong
print(f'PASS: {len(cases)} sizes: narrower than 16:9 becomes the nearest 16:9 size, everything else is unchanged')
