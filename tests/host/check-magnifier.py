#!/usr/bin/env python3
"""The magnifier's rectangle (app/Madeira/Magnifier.swift), compiled with swiftc."""
from pathlib import Path
import os, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'app/Madeira/Magnifier.swift').read_text()
pure = src.split('// MARK: - Pure magnifier', 1)[1].split('// MARK: - The magnifier on the running game', 1)[0]
tests = r'''

let base = CGRect(x: 100, y: 0, width: 640, height: 402)
var s = MagnifierState()
assert(!s.isOn && s.rect(base: base) == base && s.panned(1, 1).rect(base: base) == base, "at 1x nothing changes")
for zoom in MagnifierState.zooms.dropFirst() {
    s = MagnifierState().zoomed(to: zoom)
    for (dx, dy) in [(0.0, 0.0), (1, 0), (9, 9), (-9, -9), (-1, 1)] {
        let r = s.panned(dx, dy).rect(base: base)
        assert(abs(r.width - base.width * zoom) < 0.01 && r.insetBy(dx: -0.01, dy: -0.01).contains(base), "the enlarged picture covers its own place")
    }
    // The touch mapping GameSurfaceLayout.map(.stretch) uses: a finger on a corner that was panned to is that corner of the game.
    let r = s.panned(9, 9).rect(base: base)
    assert(abs((base.maxX - r.minX) / r.width - 1) < 1e-9 && abs((base.maxY - r.minY) / r.height - 1) < 1e-9)
}
assert(MagnifierState().stepped(-1).zoom == 1 && MagnifierState().stepped(1).zoom == 1.5 && s.stepped(1).zoom == 3 && s.stepped(-1).zoom == 2)
assert(MagnifierState(zoom: .nan, u: .infinity, v: -4).clamped() == MagnifierState(zoom: 1, u: 0.5, v: 0.5))
print("PASS: magnifier geometry")
'''
with tempfile.TemporaryDirectory(prefix='madeira-touch-') as tmp:
    main, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    main.write_text('import Foundation\n' + pure + tests)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(main), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
content = (root / 'app/Madeira/ContentView.swift').read_text()
assert 'Magnifier.shared.state.rect(base: base)' in content and 'bounds: gameRect(), mode: .stretch' in content, 'picture and touches share one rectangle'
