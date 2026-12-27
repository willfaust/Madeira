#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-shared-holds: two controls on one key or mouse button. Compiles the real SessionInput.swift and
PadKeyboardMouse.swift, and the code that presses keys cut from TouchControlButton, GestureZoneView and TouchRingModel,
over a stand-in game that keeps what is down. Needs swiftc."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
content, zones, ring, pad, session = ((app / n).read_text() for n in
    ['ContentView.swift', 'GestureZones.swift', 'TouchRing.swift', 'PadKeyboardMouse.swift', 'SessionInput.swift'])
swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / 'sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc')


def member(text, start):
    """One brace-matched member."""
    i = text.index(start)
    depth = 0
    for k in range(text.index('{', i), len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1] + '\n'
    raise AssertionError(start)


button = member(content, 'struct TouchControlButton: View {')
button = ''.join(member(button, s) for s in ['private func send(', 'static func send(', 'private func stickKeys(', 'private func applyStick(']).replace('private ', '')
view = member(zones, 'final class GestureZoneView: UIView {')
view = ''.join(member(view, s) for s in ['private func holdThreshold(', 'static func pulse(', 'private func release(']).replace('private ', '')
code = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0, switches: [String: Bool] = [:]
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
/// What the game has down: keys by their code, mouse buttons by their down flag + 0x10000.
nonisolated(unsafe) var down = Set<Int32>(), ups = 0
func winios_post_key(_ vk: Int32, _ d: Int32) { if d == 1 { down.insert(vk) } else { down.remove(vk); ups += 1 } }
func winios_pointer(_ x: Int32, _ y: Int32, _ flags: UInt32, _ data: UInt32) {
    for f in [2, 8, 32] as [UInt32] { if flags & f != 0 { down.insert(0x10000 + Int32(f)) }; if flags & (f * 2) != 0 { down.remove(0x10000 + Int32(f)); ups += 1 } }
}
func winios_post_touch_down(_ x: Int32, _ y: Int32) {}
func winios_post_touch_move(_ x: Int32, _ y: Int32) {}
func winios_post_touch_up(_ x: Int32, _ y: Int32) {}
func winios_try_post_text(_ scalar: UInt32, _ vk: Int32, _ shift: Int32, _ interval: Int32) -> Int32 { 1 }
func winios_cancel_text() {}
struct mach_timebase_info_data_t { var numer: UInt32 = 1, denom: UInt32 = 1 }
func mach_timebase_info(_ i: inout mach_timebase_info_data_t) {}
func mach_absolute_time() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
enum ControlAction: Equatable, Hashable {
    case none, mouseLeft, mouseRight, mouseMiddle, scrollUp, scrollDown, keyboardToggle, joystickWASD, joystickArrows, key(Int32), pad(String)
    var stickKeys: [Int32]? { self == .joystickWASD ? [0x57, 0x44, 0x53, 0x41] : self == .joystickArrows ? [0x26, 0x27, 0x28, 0x25] : nil }
    var isPad: Bool { if case .pad = self { return true }; return false }
    var wheelDelta: UInt32 { 120 }
}
struct TouchControl { var id = UUID(), action = ControlAction.none, padBinding: String? }
struct MouseTuning {
    static var current = MouseTuning(); var swap = false, stickSpeed = 1.0, yFactor = 1.0
    func swapped(_ f: UInt32) -> UInt32 { !swap ? f : [2: 8, 4: 16, 8: 2, 16: 4][f] ?? f }
}
struct MotionCarry { mutating func add(_ x: Double, _ y: Double, gain: Double) -> (dx: Int32, dy: Int32) { (0, 0) }; mutating func reset() {} }
enum StickVelocity { static let fullRate = 360.0; static func deflect(_ x: Double, _ y: Double) -> (x: Double, y: Double) { (0, 0) } }
class InputSettings { nonisolated(unsafe) static let shared = InputSettings(); var sensRel = 1.0 }
class HardwareInput { nonisolated(unsafe) static let shared = HardwareInput(); func stickMoved() {}; func postRelative(_ x: Int32, _ y: Int32) {} }
enum MetalBackedView { static func toggleKeyboard() {} }
class GamepadInput { nonisolated(unsafe) static let shared = GamepadInput(); func touch(owner: UUID, control: UUID, value: Int?) {} }
enum TouchPadAction { static func sample(_ n: String) -> Int { 0 } }
class TouchControlsModel { nonisolated(unsafe) static let shared = TouchControlsModel(); let hapticsEnabled = false }
enum HuntTouchFeel { static let haptics = false }
struct UIImpactFeedbackGenerator { enum S { case light }; init(style: S) {}; func impactOccurred() {} }
class LogStore { nonisolated(unsafe) static let shared = LogStore(); func log(_ s: String) {} }
/// The on-screen button's presses.
final class Button {
    let control: TouchControl; var stickDir = -1
    init(_ a: ControlAction) { control = TouchControl(action: a) }
''' + button + r'''
    func press() { send(control.action, down: true) }
    func lift() { send(control.action, down: false) }
}
/// A zone's held presses and its short ones.
struct GestureZone { var id = UUID(), kind = Kind.stick, mouseStick: Bool?, stick = ControlAction.joystickWASD, thresholdAction: ControlAction?; enum Kind { case stick, swipe, look } }
final class GestureZoneView {
    struct Finger { var owner = UUID(), stickDir = -1, thresholdOn = false, thresholdOwner = UUID(), side: ControlAction?, sidePressed = false }
    var zone = GestureZone()
    func pulse(_ a: ControlAction) { Self.pulse(a, control: zone.id) }
''' + view + r'''
}
let shift: Int32 = 0x10, left: Int32 = 0x10002, w: Int32 = 0x57, up: Int32 = 0x26, space: Int32 = 0x20
func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.12)) }

func fireButtons() -> Bool {      // a duplicated L click: one for each thumb
    let a = Button(.mouseLeft), b = Button(.mouseLeft); down = []
    a.press(); b.press(); b.lift(); let held = down == [left]; a.lift(); return held && down.isEmpty
}
check(fireButtons(), "K3 the fire button under the left thumb goes on when the right one is let go")
do {
    let a = Button(.key(shift)), b = Button(.key(shift)); a.press(); b.press(); a.lift()
    check(down == [shift], "K3 nor does the order matter"); b.lift(); check(down.isEmpty, "the last lift lets the key go")
    b.lift(); check(down.isEmpty, "a second lift changes nothing")
}
do {
    let stick = Button(.joystickWASD), key = Button(.key(w)); stick.applyStick(0, [w, 0x44, 0x53, 0x41]); key.press(); key.lift()
    check(down == [w], "K3 walking on the stick goes on after a tap of W")
    stick.applyStick(1, [w, 0x44, 0x53, 0x41]); check(down == [w, 0x44], "the stick adds D"); stick.applyStick(-1, [w, 0x44, 0x53, 0x41]); check(down.isEmpty, "and lets both go")
}
do {
    let hold = Button(.key(space)); hold.press(); GestureZoneView().pulse(.key(space)); settle()
    check(down == [space], "K3 a swipe zone's Space leaves a held Space down"); hold.lift(); check(down.isEmpty, "and it goes up")
    GestureZoneView().pulse(.mouseLeft); check(down == [left], "a zone's tap clicks"); settle(); check(down.isEmpty, "and lets go")
}
do {
    let v = GestureZoneView(), latched = Button(.key(shift)); v.zone.thresholdAction = .key(shift)
    let f = GestureZoneView.Finger(); latched.press(); v.holdThreshold(.key(shift), f, down: true); v.holdThreshold(.key(shift), f, down: false)
    check(down == [shift], "K3 a stick zone's auto-sprint leaves a latched Shift down"); latched.lift(); check(down.isEmpty, "until it is let go")
}
MouseTuning.current.swap = true
do { let a = Button(.mouseLeft), b = Button(.mouseRight); a.press(); b.press(); b.lift(); check(down == [0x10008], "swapped buttons are two buttons"); a.lift(); check(down.isEmpty, "each with its own lift") }
MouseTuning.current.swap = false

// ---- the controller as keyboard and mouse
let kbm = PadKeyboardMouse()
func feed(_ b: PadBindings, _ buttons: UInt16 = 0, lt: UInt8 = 0, rt: UInt8 = 0, ly: Int16 = 0, ry: Int16 = 0) {
    kbm.feed(buttons: buttons, lt: lt, rt: rt, lx: 0, ly: ly, rx: 0, ry: ry, bindings: b, focused: true)
}
func dpadOverStick() -> Bool {
    let arrows = PadBindings.build(controls: [], binds: ["LS": .joystickArrows]); down = []
    feed(arrows, ly: 32767); feed(arrows, 1, ly: 32767); feed(arrows, ly: 32767)
    let held = down == [up]; feed(arrows); return held && down.isEmpty
}
check(dpadOverStick(), "K4 left stick on the arrows: a tap of the D-pad does not stop the walk")
do {
    let two = PadBindings.build(controls: [], binds: ["LB": .mouseLeft])
    feed(two, 0x100, rt: 255); feed(two, 0x100); check(down == [left], "K4 LB and RT both fire: letting RT go leaves LB's down")
    kbm.releaseAll("menu"); check(down.isEmpty, "opening the menu lets everything go")
}
do {
    let touch = Button(.key(shift)); touch.press(); feed(.template, 0x40); feed(.template)
    check(down == [shift], "K4 an on-screen Shift stays down through a press of L3"); touch.lift(); check(down.isEmpty, "and goes up with the finger")
}
do {
    feed(PadBindings.build(controls: [TouchControl(action: .joystickArrows, padBinding: "RS")]), ry: 32767); check(down == [up], "the right stick on the arrows")
    feed(.template, ry: 32767); check(down.isEmpty, "K4 its control deleted in the editor while it is pushed: the key goes up")
    feed(.template); down = []
}
feed(.template, 0x1000); check(down == [space], "A is Space"); ups = 0; feed(.template); check(down.isEmpty && ups == 1, "one press, one release")
switches["MADEIRA_HUNT2_SHARED_HOLDS"] = false
check(!fireButtons() && !dpadOverStick(), "switched off: as before")
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory(prefix='madeira-hunt2-') as tmp:
    main, exe, other, kbm = (Path(tmp) / n for n in ['main.swift', 'check', 'SessionInput.swift', 'PadKeyboardMouse.swift'])
    main.write_text(code)
    other.write_text(session)
    kbm.write_text(pad.replace('import UIKit\n', ''))
    subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', str(main), str(other), str(kbm), '-o', str(exe)], check=True)
    sys.exit(subprocess.run([str(exe)], timeout=30).returncode)
