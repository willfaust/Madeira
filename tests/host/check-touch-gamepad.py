#!/usr/bin/env python3
"""Exercise the production touch ownership/arbitration logic without an iOS SDK."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/TouchGamepad.swift').read_text()
pure = source.split('// MARK: - Pure touch state', 1)[1].split('// MARK: - UIKit touch lifetime', 1)[0]
pure = pure[pure.index('struct GamepadSample'):]
tests = r'''
let a = UUID(), b = UUID(), owner1 = UUID(), owner2 = UUID()
var state = TouchGamepadState()
assert(!state.connected)
state.configure([a, b])
assert(state.connected && state.sample == GamepadSample())
state.update(owner: owner1, control: a, value: TouchPadAction.sample("A"))
state.update(owner: owner2, control: b, value: TouchPadAction.sample("A"))
state.update(owner: owner1, control: a, value: nil)
assert(state.sample.buttons == 0x1000) // one release cannot cancel another finger
state.update(owner: owner2, control: b, value: nil)
assert(state.sample.buttons == 0)
state.update(owner: owner1, control: UUID(), value: TouchPadAction.sample("B"))
assert(state.sample.buttons == 0) // stale/removed control cannot create a hold
state.update(owner: owner1, control: a, value: TouchPadAction.sample("LT"))
state.update(owner: owner2, control: b, value: TouchPadAction.sample("RT"))
assert(state.sample.lt == 255 && state.sample.rt == 255)
state.clear() // background/cancel: neutral but virtual pad stays connected
assert(state.connected && state.sample == GamepadSample())
state.update(owner: owner1, control: a, value: TouchPadAction.sample("X"))
state.configure([]) // hidden/editing/portrait/disappeared
assert(!state.connected && state.sample == GamepadSample())
state.update(owner: owner1, control: a, value: TouchPadAction.sample("X"))
assert(state.sample == GamepadSample())
state.configure([a])
state.update(owner: owner1, control: a, value: TouchPadAction.sample("B"))
state.configure([a]) // remap preserving the same ID must release old action
assert(state.sample == GamepadSample())
let left = TouchPadAction.sample("LS", x: -1, y: 0)
let up = TouchPadAction.sample("RS", x: 0, y: 1)
assert(left.lx == -32768 && left.ly == 0)
assert(up.ry == 32767 && up.rx == 0)
let diagonal = TouchPadAction.sample("LS", x: 1, y: 1)
assert(diagonal.lx == 23170 && diagonal.ly == 23170)
assert(TouchPadAction.sample("LS", x: .nan, y: 1) == GamepadSample())
// touch-pad-min-hold: a 10 ms tap stays down 50 ms more, a long press and sticks not at all
assert(TouchPadAction.minimumHold(nil) == 0.06 && TouchPadAction.minimumHold("0") == 0 && TouchPadAction.minimumHold(" 100 ") == 0.1)
assert(TouchPadAction.minimumHold("-5") == 0.06 && TouchPadAction.minimumHold("9999") == 0.06 && TouchPadAction.minimumHold("x") == 0.06)
assert(abs(TouchPadAction.remainingHold("A", held: 0.01, minimum: 0.06) - 0.05) < 1e-9)
assert(TouchPadAction.remainingHold("A", held: 0.2, minimum: 0.06) == 0 && TouchPadAction.remainingHold("A", held: 0.01, minimum: 0) == 0)
assert(TouchPadAction.remainingHold("LS", held: 0.01, minimum: 0.06) == 0 && TouchPadAction.remainingHold("RT", held: 0, minimum: 0.06) == 0.06)
state.configure([a])                                  // a held-back release of tap 1 leaves tap 2 down
state.update(owner: owner1, control: a, value: TouchPadAction.sample("A"))
state.update(owner: owner2, control: a, value: TouchPadAction.sample("A"))
state.update(owner: owner1, control: a, value: nil)
assert(state.sample.buttons == 0x1000)
state.configure([a])                                  // layout change let go already; the late release does nothing
state.update(owner: owner2, control: a, value: nil)
assert(state.sample == GamepadSample())
// touch-dpad8: eight sectors, diagonals hold two D-pad bits, dead zone is neutral
assert(TouchPadAction.supported("D8"))
assert(TouchPadAction.sample("D8", x: 0, y: 1).buttons == 1)
assert(TouchPadAction.sample("D8", x: 1, y: 1).buttons == 1 | 8)
assert(TouchPadAction.sample("D8", x: 1, y: 0).buttons == 8)
assert(TouchPadAction.sample("D8", x: 1, y: -1).buttons == 2 | 8)
assert(TouchPadAction.sample("D8", x: 0, y: -1).buttons == 2)
assert(TouchPadAction.sample("D8", x: -1, y: -1).buttons == 2 | 4)
assert(TouchPadAction.sample("D8", x: -1, y: 0).buttons == 4)
assert(TouchPadAction.sample("D8", x: -1, y: 1).buttons == 1 | 4)
assert(TouchPadAction.sample("D8", x: 0.9, y: 0.3).buttons == 8)        // 71.6 deg: right, not diagonal
assert(TouchPadAction.sample("D8", x: 0.1, y: 0.1).buttons == 0)        // inside the dead zone
assert(TouchPadAction.sample("D8", x: .nan, y: 1) == GamepadSample())
let d8 = TouchPadAction.sample("D8", x: 1, y: 1)
assert(d8.lx == 0 && d8.ly == 0 && d8.lt == 0)                          // buttons only, no stick
assert(GamepadSample.axis(-2) == -32768 && GamepadSample.axis(2) == 32767)
var physical = GamepadSample(buttons: 0x1000, lt: 37, lx: 1000, ly: 2000)
assert(GamepadSample.merge(physical: physical, touch: GamepadSample()) == physical)
var touch = TouchPadAction.sample("B")
touch.lt = 255; touch.rx = 10000
var combined = GamepadSample.merge(physical: physical, touch: touch)
assert(combined.buttons == 0x3000 && combined.lt == 255 && combined.rx == 10000)
assert(combined.lx == 1000 && combined.ly == 2000)
physical.lx = 20000
combined = GamepadSample.merge(physical: physical, touch: left)
assert(combined.lx == 20000) // deflected physical stick wins arbitration
physical.lx = 0; physical.ly = 0
assert(GamepadSample.merge(physical: physical, touch: left).lx == -32768)
assert(GamepadSample.merge(physical: physical, touch: GamepadSample()).buttons == 0x1000)
for (name, mask) in TouchPadAction.buttons {
    assert(TouchPadAction.supported(name) && TouchPadAction.sample(name).buttons == mask)
}
assert(!TouchPadAction.supported("unknown"))
// Multiple touches on analogue controls aggregate deterministically.
state.configure([a, b])
state.update(owner: owner1, control: a, value: left)
state.update(owner: owner2, control: b, value: TouchPadAction.sample("LS", x: 0.5))
assert(state.sample.lx == -32768)
state.update(owner: owner1, control: a, value: nil)
assert(state.sample.lx == 16384)
// ml1990: a session reservation keeps player 1 connected at rest.
var session = TouchGamepadState()
session.reserved = true
assert(session.connected && session.sample == GamepadSample())
session.configure([a])
session.update(owner: owner1, control: a, value: TouchPadAction.sample("A"))
assert(session.sample.buttons == 0x1000)
session.configure([]) // hidden/editing/portrait: holds released, slot kept
assert(session.connected && session.sample == GamepadSample())
session.update(owner: owner1, control: a, value: TouchPadAction.sample("A"))
assert(session.sample == GamepadSample())
session.clear()
assert(session.connected)
// Opening the session menu to show the keyboard must not hot-unplug the pad.
var keyboardMenu = TouchGamepadState()
keyboardMenu.configure([a], acceptingInput: false) // game still launching
assert(!keyboardMenu.connected) // do not change the opt-in early-slot policy
keyboardMenu.configure([a])
keyboardMenu.update(owner: owner1, control: a, value: TouchPadAction.sample("A"))
assert(keyboardMenu.connected && keyboardMenu.sample.buttons == 0x1000)
for _ in 0..<3 {
    keyboardMenu.configure([a], acceptingInput: false) // menu / control editor
    assert(keyboardMenu.connected && keyboardMenu.sample == GamepadSample())
    keyboardMenu.update(owner: owner2, control: a, value: TouchPadAction.sample("B"))
    assert(keyboardMenu.sample == GamepadSample()) // delayed touches stay blocked
    keyboardMenu.clear() // lifecycle interruption retains the suspended identity
    assert(keyboardMenu.connected)
    keyboardMenu.configure([a]) // menu closed, keyboard shown then dismissed
    assert(keyboardMenu.connected && keyboardMenu.sample == GamepadSample())
    keyboardMenu.update(owner: owner1, control: a, value: TouchPadAction.sample("LS", x: 1))
    assert(keyboardMenu.sample.lx == 32767) // fresh input reaches the same pad
}
keyboardMenu.configure([], acceptingInput: false) // user actually hides/removes controls
assert(!keyboardMenu.connected && keyboardMenu.sample == GamepadSample())
keyboardMenu.configure([a], acceptingInput: false)
assert(!keyboardMenu.connected) // hidden source cannot resurrect during a menu
print("PASS: touch mappings, independent holds, lifecycle clearing, analogue ranges, physical merge and session slot")
'''
with tempfile.TemporaryDirectory(prefix='madeira-touch-pad-') as tmp:
    src, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    src.write_text('import Foundation\n' + pure + tests)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(src), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
