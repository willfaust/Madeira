#!/usr/bin/env python3
"""touch-cursor: when a finger in Relative mode gets a drawn cursor and a tap that clicks (production PointerPolicy.touchPoints)."""
from pathlib import Path
import os, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'app/Madeira/HardwareInput.swift').read_text()
view = (root / 'app/Madeira/ContentView.swift').read_text()
start = src.index('    static func touchPoints(')
fn = src[start:src.index('\n    }', start) + 6]
program = 'enum P {\n' + fn + r'''
}
func t(_ on: Bool = true, desk: Bool = false, rel: Bool = true, rep: UInt32 = 3, shown: Bool = true, reader: UInt32 = 0) -> Bool {
    P.touchPoints(enabled: on, desktop: desk, relative: rel, reports: rep, shown: shown, reader: reader)
}
precondition(t(), "a shown cursor and no raw reader: pointing")
precondition(!t(false), "off switch"); precondition(!t(desk: true), "Dock has its own cursor")
precondition(!t(rel: false), "Absolute and Touch unchanged"); precondition(!t(rep: 0), "nothing reported yet")
precondition(!t(shown: false), "hidden cursor: camera")
for r: UInt32 in [1, 2, 4, 5] { precondition(!t(reader: r), "raw or hook reader: camera") }
print("ok")
'''
with tempfile.TemporaryDirectory() as d:
    f = Path(d) / 'main.swift'; f.write_text(program)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(f), '-o', d + '/t'], check=True)
    subprocess.run([d + '/t'], check=True)
# The wiring: only the direct Relative path turns it on, and the tap asks again at the lift.
assert view.count('setTouchCursor(true)') == 1
tap = view[view.index('func directRelativeTap'):]; tap = tap[:tap.index('\n    }')]
assert 'HardwareInput.shared.touchPoints' in tap and 'directRelSlop' in tap
ended = view[view.index('override func touchesEnded'):view.index('override func touchesCancelled')]
assert 'directRelativeTap(d)' in ended
assert 'directRelativeTap' not in view[view.index('override func touchesCancelled'):].split('\n    }\n')[0]
print('PASS: touch-cursor')
