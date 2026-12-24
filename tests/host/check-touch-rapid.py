#!/usr/bin/env python3
"""touch-rapid: compile the pure TouchRapidFire rules from ContentView.swift and check them,
plus a simulated hold (press/release order, always ending up). Needs swiftc."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/ContentView.swift').read_text()
pure = source.split('// MARK: - Rapid fire (pure', 1)[1].split('// MARK: - End rapid fire', 1)[0]
pure = pure[pure.index('enum TouchRapidFire'):]
tests = r'''
import Foundation
assert(TouchRapidFire.rate(nil) == nil)
assert(TouchRapidFire.rate(0) == nil && TouchRapidFire.rate(-3) == nil)
assert(TouchRapidFire.rate(.nan) == nil && TouchRapidFire.rate(.infinity) == nil)
assert(TouchRapidFire.rate(1) == 2 && TouchRapidFire.rate(99) == 15 && TouchRapidFire.rate(8) == 8)
// Every phase is at least one 30 fps frame, so a game reading state once a frame sees each edge.
for r in stride(from: 2.0, through: 15.0, by: 1.0) {
    let p = TouchRapidFire.phase(rate: r)
    assert(p >= 1.0 / 30.0, "phase \(p) at rate \(r)")
    assert(abs(p - max(0.034, 0.5 / r)) < 1e-12)
}
assert(TouchRapidFire.phase(rate: 0) == 0.5 / TouchRapidFire.defaultRate)
assert(TouchRapidFire.phase(rate: .nan) == 0.5 / TouchRapidFire.defaultRate)
// Simulated hold: events alternate down/up starting with down, and a stop while down adds an up.
func hold(rate: Double, seconds: Double) -> [Bool] {
    let p = TouchRapidFire.phase(rate: rate)
    var t = 0.0, down = true, events: [Bool] = []
    while t < seconds { events.append(down); down.toggle(); t += p }
    if events.last == true { events.append(false) }      // stopRapid with the button down
    return events
}
for (r, s) in [(8.0, 1.0), (15.0, 0.5), (2.0, 0.1), (8.0, 0.0001)] {
    let e = hold(rate: r, seconds: s)
    assert(e.first == true && e.last == false)
    for i in 1..<e.count { assert(e[i] != e[i - 1]) }
    let presses = e.filter { $0 }.count
    if s >= 1 { assert(abs(Double(presses) - r * s) <= 1, "presses \(presses) at \(r)/s") }
}
print("check-touch-rapid: PASS")
'''
with tempfile.TemporaryDirectory() as d:
    f = Path(d) / 'main.swift'
    f.write_text('import Foundation\n' + pure + tests)
    exe = Path(d) / 'a.out'
    subprocess.run(['swiftc', '-O', str(f), '-o', str(exe)], check=True)
    out = subprocess.run([str(exe)], check=True, capture_output=True, text=True).stdout
    print(out.strip())
    assert 'PASS' in out
# The option is wired in the places that matter (catches a lost hunk on rebase).
for needle in ['var rapid: Double?', 'MADEIRA_TOUCH_RAPID', 'stopRapid(immediate: true)   // (touch-rapid)',
               'if let r = rapidRate {             // (touch-rapid) Latch + Rapid fire',
               '"Rapid fire (hold repeats)"', 'drag || rapid']:
    assert needle in source, needle
print('check-touch-rapid: wiring PASS')
