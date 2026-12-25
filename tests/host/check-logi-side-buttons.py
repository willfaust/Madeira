#!/usr/bin/env python3
"""Side buttons of Logitech mice (app/Madeira/LogiSideButtons.swift).

Compiles the production HID++ conversation with swiftc and runs it against a simulated mouse:
set up, hold, both buttons, refusal, silence, reconnect, hand back. Then source checks for the wiring.
Needs python3 and swiftc (SWIFTC to override). No iOS SDK, device or mouse.
"""
from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile
from targets import main_project

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
source = (app / 'LogiSideButtons.swift').read_text()
pure = source.split('// MARK: - HID++ messages', 1)[1].split('// MARK: - Bluetooth', 1)[0].split('\n', 1)[1]

tests = r'''
/// A mouse with feature 0x1D4B at 4 and 0x1B04 at 9; controls: left, right, middle, back, forward.
final class Mouse {
    var divert: [UInt16: Bool] = [:], silent = false, refuse = false, hasFeature = true
    var divertable: Set<UInt16> = [0x52, 0x53, 0x56]
    var sent: [[UInt8]] = [], held: [Set<UInt16>] = [], timers: [() -> Void] = [], out: [[UInt8]] = []
    let cids: [UInt16] = [0x50, 0x51, 0x52, 0x53, 0x56]
    lazy var talk = HIDPPSideButtons(send: { [unowned self] in self.answer($0) }, log: { _ in },
                                     after: { [unowned self] _, w in self.timers.append(w) },
                                     held: { [unowned self] in self.held.append($0) })
    func answer(_ f: [UInt8]) {
        precondition(f.count == 18, "a message is 18 bytes")
        precondition(f[1] & 0x0F != 0, "a request carries a software id")
        sent.append(f)
        if silent { return }
        func reply(_ p: [UInt8]) { out.append([f[0], f[1]] + p + [UInt8](repeating: 0, count: 16 - p.count)) }
        switch (f[0], f[1] >> 4) {
        case (0, 0):
            let id = UInt16(f[2]) << 8 | UInt16(f[3])
            reply([id == 0x1D4B ? 4 : id == 0x1B04 && hasFeature ? 9 : 0])
        case (9, 0): reply([UInt8(cids.count)])
        case (9, 1):
            let c = cids[Int(f[2])]
            reply([UInt8(c >> 8), UInt8(c & 0xFF), 0, 0, divertable.contains(c) ? 0x31 : 0x01, 0, 0, 0, 0])
        case (9, 3):
            if refuse { out.append([0xFF, f[0], f[1], 5]); return }
            let c = UInt16(f[2]) << 8 | UInt16(f[3])
            precondition(f[4] & 0x02 != 0, "the divert bit is marked valid")
            precondition(f[4] & ~0x03 == 0 && f[5] == 0 && f[6] == 0, "nothing else is changed")
            divert[c] = f[4] & 1 != 0
            reply(Array(f[2...6]))
        default: preconditionFailure("unexpected request \(f)")
        }
    }
    func run() { while !out.isEmpty { talk.received(out.removeFirst()) } }
    func buttons(_ c: [UInt16]) {
        var p = [UInt8](repeating: 0, count: 16)
        for (i, v) in c.enumerated() { p[i * 2] = UInt8(v >> 8); p[i * 2 + 1] = UInt8(v & 0xFF) }
        talk.received([9, 0x00] + p)
    }
}
// Only the side buttons are diverted; a hold is a hold.
var m = Mouse(); m.talk.begin(); m.run()
precondition(m.divert == [0x53: true, 0x56: true] && m.talk.diverted == [0x53, 0x56])
m.held = []
m.buttons([0x53]); precondition(m.held == [[0x53]], "down arrives at the press")
for t in m.timers { t() }; m.run()
precondition(m.held == [[0x53]], "nothing ends the hold, old timers included")
m.buttons([0x53, 0x56]); m.buttons([0x56]); m.buttons([])
precondition(m.held == [[0x53], [0x53, 0x56], [0x56], []])
m.buttons([0x52]); precondition(m.held.last == [], "another control is not a side button")
m.talk.received([9, 0x03] + [UInt8](repeating: 0x53, count: 16)); precondition(m.held.count == 5, "an answer to someone else")
m.talk.received([]); m.talk.received([9]); m.talk.received([9, 0]); m.talk.received([9, 0, 0])   // short messages
// Handed back: released, undiverted, later events ignored; begin works again.
m.buttons([0x56]); m.talk.stop()
precondition(m.held.last == [] && m.divert == [0x53: false, 0x56: false] && m.talk.diverted.isEmpty)
let n = m.held.count; m.buttons([0x53]); precondition(m.held.count == n)
m.out = []; m.talk.begin(); m.run(); precondition(m.divert == [0x53: true, 0x56: true])
// The mouse reconnected while a button was held: released, asked again.
m.buttons([0x53]); m.divert = [:]
m.talk.received([4, 0x00, 1, 1, 0] + [UInt8](repeating: 0, count: 13)); precondition(m.held.last == [])
m.run(); precondition(m.divert == [0x53: true, 0x56: true])
// No such feature, a refusal, one button only.
m = Mouse(); m.hasFeature = false; m.talk.begin(); m.run(); precondition(m.divert.isEmpty && m.sent.count == 2)
m = Mouse(); m.refuse = true; m.talk.begin(); m.run(); m.buttons([0x53])
precondition(m.talk.diverted.isEmpty && !m.held.contains([0x53]))
m = Mouse(); m.divertable = [0x53]; m.talk.begin(); m.run(); precondition(m.divert == [0x53: true])
// Silence: every request is sent twice, then it gives up.
m = Mouse(); m.silent = true; m.talk.begin()
while !m.timers.isEmpty { m.timers.removeFirst()() }
precondition(m.sent.count == 4 && m.talk.diverted.isEmpty)
print("ok")
'''

swiftc = os.environ.get('SWIFTC', 'swiftc')
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 'main.swift').write_text('import Foundation\n' + pure + tests)
    subprocess.run([swiftc, '-swift-version', '5', '-o', f'{d}/t', f'{d}/main.swift'], check=True)
    assert subprocess.run([f'{d}/t'], check=True, capture_output=True, text=True).stdout == 'ok\n'
print('PASS: HID++ conversation with a simulated mouse')

failures = []
def check(ok, what):
    if not ok:
        failures.append(what)
hw = (app / 'HardwareInput.swift').read_text()
check('flag("MADEIRA_LOGI_SIDE_BUTTONS", defaultOn: true)' in hw, 'the off switch')
check(re.search(r'if Self\.logiSideButtonsEnabled, LogiSideButtons\.isLogitech\(mouse\.vendorName\)', hw),
      'Bluetooth is used only for a Logitech mouse with the switch on')
check('<key>NSBluetoothAlwaysUsageDescription</key>' in (app / 'Info.plist').read_text(),
      'Info.plist has the Bluetooth usage text (iOS ends the app without it)')
check('forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription"' in source, 'the code checks for that text first')
check(main_project((root / 'app/Madeira.xcodeproj/project.pbxproj').read_text()).count('LogiSideButtons.swift') == 6,
      'the Xcode project compiles LogiSideButtons.swift')
check('MADEIRA_LOGI_SIDE_BUTTONS' in (root / 'docs/KEYBOARD_MOUSE.md').read_text(), 'docs')
for f in failures:
    print('FAIL:', f)
if failures:
    sys.exit(1)
print('PASS: wiring')
