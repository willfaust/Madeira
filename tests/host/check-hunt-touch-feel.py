#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-touch-feel: the "Haptic feedback" choice and the latch of a controller button. Compiles the real code (cut from
ContentView.swift, GestureZones.swift, TouchRing.swift and TouchGamepad.swift) with stand-ins for UIKit. Needs swiftc."""
from pathlib import Path
import os, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
pad, content, zones, ring = [(app / f).read_text() for f in
                             ('TouchGamepad.swift', 'ContentView.swift', 'GestureZones.swift', 'TouchRing.swift')]


def member(text, start):
    """One brace-matched member."""
    i = text.index(start)
    j = text.index('{', i)
    depth = 0
    for k in range(j, len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1] + '\n'
    raise AssertionError(start)


def line(text, start):
    i = text.index(start)
    return text[i:text.index('\n', i)]


# The code before the fix has no switch: nothing to cut then.
switch = member(zones, 'enum HuntTouchFeel {') if 'enum HuntTouchFeel {' in zones else ''

stubs = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
nonisolated(unsafe) var switches: [String: Bool] = [:]
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
class LogStore { nonisolated(unsafe) static let shared = LogStore(); func log(_ s: String) {} }
nonisolated(unsafe) var buzzes = 0
enum FeedbackStyle { case light }
class UIImpactFeedbackGenerator { init(style: FeedbackStyle) {}; func impactOccurred() { buzzes += 1 } }
class UISelectionFeedbackGenerator { func selectionChanged() { buzzes += 1 } }
'''

# ---- the latch: TouchPadSurface, TouchPadView and TouchGamepadState, called as TouchControlButton calls them
pure = pad.split('// MARK: - Pure touch state', 1)[1].split('// MARK: - UIKit touch lifetime', 1)[0]
pure = pure[pure.index('struct GamepadSample'):]
surface = member(pad, 'struct TouchPadSurface: UIViewRepresentable {')
view = member(pad, 'final class TouchPadView: UIView {')
view = view.replace('''        NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
            name: UIApplication.willResignActiveNotification, object: nil)
''', '').replace('    deinit { NotificationCenter.default.removeObserver(self) }\n', '').replace('@objc private func interrupted', 'func interrupted')
i = content.index('TouchPadSurface(control: control.id')
call = content[i:content.index(') { vector, down in', i) + 1]
latch = stubs + 'class TouchControlsModel { nonisolated(unsafe) static let shared = TouchControlsModel(); var hapticsEnabled = true }\n' + r'''
func CACurrentMediaTime() -> Double { ProcessInfo.processInfo.systemUptime }
enum AppState { case active, background }
class UIApplication { nonisolated(unsafe) static let shared = UIApplication(); var applicationState = AppState.active }
class UIEvent {}
class UIColor { nonisolated(unsafe) static let clear = UIColor() }
class UITouch: Hashable {
    func location(in v: UIView) -> CGPoint { .zero }
    static func == (a: UITouch, b: UITouch) -> Bool { a === b }
    func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }
}
class UIView {
    var bounds = CGRect(x: 0, y: 0, width: 64, height: 64); var isMultipleTouchEnabled = false
    var backgroundColor: UIColor?; var window: Int? = 1
    init(frame: CGRect) {}
    required init?(coder: NSCoder) { nil }
    func layoutSubviews() {}; func didMoveToWindow() {}
    func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) {}; func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) {}
    func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) {}; func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) {}
}
struct Context {}
protocol UIViewRepresentable {}
class GamepadInput {
    nonisolated(unsafe) static let shared = GamepadInput()
    nonisolated(unsafe) static var touchMinimumHold = 0.06
    var state = TouchGamepadState()
    var aDown: Bool { state.sample.buttons == 0x1000 }
    func touch(owner: UUID, control: UUID, value: GamepadSample?, after: Double = 0) { state.update(owner: owner, control: control, value: value) }
}
struct Control { let id = UUID(); var latch: Bool? = true }
''' + switch + pure + surface + view + r'''
let input = GamepadInput.shared, control = Control(), touch = UITouch(), action = "A"
/// The button as SwiftUI draws it on a screen of this size; `longDelay` as its option is set.
struct Self_ { static let padLatchEnabled = true }
func draw(_ v: TouchPadView, _ screen: CGSize, _ longDelay: Double?) {
    let s = ''' + call.replace('Self.', 'Self_.') + r''' { _, _ in }
    s.updateUIView(v, context: Context())
}
func tap(_ v: TouchPadView, _ s: Double) { v.touchesBegan([touch], with: nil); RunLoop.main.run(until: Date().addingTimeInterval(s)); v.touchesEnded([touch], with: nil) }
let wide = CGSize(width: 874, height: 402), tall = CGSize(width: 402, height: 874)
for delay in [nil, 0.1] as [Double?] {
    let v = TouchPadView(), name = delay == nil ? "" : " (long press)", press = delay == nil ? 0.01 : 0.2
    v.layoutSubviews(); draw(v, wide, delay)
    input.state.configure([control.id])
    tap(v, press); check(input.aDown, "latch: a tap holds the button" + name)
    draw(v, wide, delay); check(input.aDown, "latch: drawing it again keeps the hold" + name)
    // The screen turns: SwiftUI draws the button for the new size and the overlay configures the pad (configureGamepad).
    draw(v, tall, delay); input.state.configure([control.id])
    check(!input.aDown, "latch: a turned screen lets go" + name)
    tap(v, press); check(input.aDown, "D3 latch: the first tap after that presses again" + name)
    tap(v, press); check(!input.aDown, "latch: the next one lets go" + name)
}
// The other order: the pad first, then the drawing.
let w = TouchPadView(); w.layoutSubviews(); draw(w, wide, nil); tap(w, 0.01)
input.state.configure([control.id]); draw(w, tall, nil); tap(w, 0.01)
check(input.aDown, "D3 latch: also when the pad is configured before the button is drawn")
exit(failures == 0 ? 0 : 1)
'''

# ---- the haptics choice: TouchControlsModel's file, the zones' and the ring's vibration
m = member(content, 'final class TouchControlsModel: ObservableObject {')
stored = '\n'.join(line(m, s) for s in ['static var holdsGameLayout', '@Published var controls:', '@Published var visible ',
                                        '@Published var hapticsEnabled', '@Published var layoutID:', '@Published var offlineEdit'])
i = m.index('    private var loading = false')
file = m[i:m.index('\n    }\n', m.index('private func save()', i)) + 7]
if 'private func saveHaptics()' in m:
    file += member(m, 'private func saveHaptics()') + '\n'
u = member(file, 'private static var url: URL {')
file = file.replace(u, 'static var url = URL(fileURLWithPath: CommandLine.arguments[1])\n')
file = file.replace('        needsDefaultLayout =', '        _ =').replace('private init()', 'init()')
rules = ring.split('// MARK: - Pure ring rules', 1)[1].split('// MARK: - The ring on the screen', 1)[0]
model = member(ring, 'final class TouchRingModel: ObservableObject {')
feel = (stubs + r'''
protocol ObservableObject {}
struct TouchControl: Codable, Equatable { var id = 0 }
enum TouchPadRelease { static let on = true }
enum ControlAction: Codable, Equatable {
    case none, key(Int32), mouseLeft, mouseRight, mouseMiddle, scrollUp, scrollDown, keyboardToggle, joystickWASD, joystickArrows, pad(String)
    var wheelDelta: UInt32 { 0 }
}
struct RingSlot { var action = ControlAction.none; var with: ControlAction?; var name = "" }
struct GestureZone { var id = UUID(); var ring: [RingSlot]?; func rect(in s: CGSize) -> CGRect { CGRect(x: 100, y: 100, width: 60, height: 60) } }
struct Insets { var left = CGFloat(0), right = CGFloat(0), top = CGFloat(0), bottom = CGFloat(0) }
class UIWindow { var bounds = CGRect(x: 0, y: 0, width: 874, height: 402), safeAreaInsets = Insets() }
enum TouchPadAction { static func sample(_ n: String) -> Int { 0 } }
class GamepadInput { nonisolated(unsafe) static let shared = GamepadInput(); func touch(owner: UUID, control: UUID, value: Int?) {} }
nonisolated(unsafe) var sent = 0
/// (hunt2-shared-holds) one control at a time here
enum SharedHolds {
    static func key(_ vk: Int32, _ down: Bool, by owner: String) { SessionInput.key(vk, down ? 1 : 0) }
    static func button(_ flag: UInt32, _ down: Bool, by owner: String) { SessionInput.pointer(0, 0, flag, 0) }
}
enum SessionInput { static func key(_ vk: Int32, _ d: Int32) { sent += 1 }; static func pointer(_ x: Int32, _ y: Int32, _ f: UInt32, _ d: UInt32) { sent += 1 } }
struct MouseTuning { nonisolated(unsafe) static var current = MouseTuning(); func swapped(_ f: UInt32) -> UInt32 { f } }
enum MetalBackedView { static func toggleKeyboard() {} }
final class TouchControlsModel {
    nonisolated(unsafe) static let shared = TouchControlsModel()
''' + stored + '\n' + file + '}\n' + switch + rules + model + r'''
final class GestureZoneView {
    struct Finger { var began: TimeInterval; var side: ControlAction?; var sidePending = false; var sidePressed = false }
    var fingers: [ObjectIdentifier: Finger] = [:]
    func holdThreshold(_ a: ControlAction, _ f: Finger, down: Bool) { sent += 1 }
''' + member(zones, 'private func sideHoldFired(').replace('private ', '') + '\n' + member(zones, 'static func pulse(') + r'''
}
// D2: what a zone and a radial menu do, with the vibrations it makes.
func count(_ f: () -> Void) -> (buzz: Int, sent: Int) { let b = buzzes, s = sent; f(); return (buzzes - b, sent - s) }
let key = NSObject()
func swipe() { GestureZoneView.pulse(.key(65), control: UUID()) }
func side() { let v = GestureZoneView(), k = ObjectIdentifier(key); v.fingers[k] = .init(began: 1, side: .mouseLeft, sidePending: true); v.sideHoldFired(k, 1) }
func openRing() {
    let r = TouchRingModel.shared; r.cancel()
    r.began(CGPoint(x: 130, y: 130), zone: GestureZone(ring: (0..<8).map { _ in RingSlot(action: .key(65)) }), in: UIWindow())
}
func pick() { let r = TouchRingModel.shared; r.moved(TouchRingGeometry.slotCenter(2, ring: r.center, radius: r.radius)) }
let model = TouchControlsModel.shared
model.hapticsEnabled = true
check(count(swipe) == (1, 1) && count(side) == (1, 1) && count(openRing).buzz == 1 && count(pick).buzz == 1, "zones: they vibrate with haptic feedback on")
model.hapticsEnabled = false
check(count(swipe) == (0, 1), "D2 zones: a swipe or tap presses its key without a vibration")
check(count(side) == (0, 1), "D2 zones: a click side presses its button without a vibration")
check(count(openRing).buzz == 0 && TouchRingModel.shared.touch.isOpen, "D2 radial menu: it opens without a vibration")
check(count(pick).buzz == 0 && TouchRingModel.shared.touch.highlighted == 2, "D2 radial menu: a slot is chosen without a vibration")
switches["MADEIRA_HUNT_TOUCH_FEEL"] = false
check(count(swipe).buzz == 1, "switched off: as before")
switches = [:]

// D1: the choice made while a game runs, and Madeira then closed: what the next start reads.
func restart() -> TouchControlsModel { TouchControlsModel() }
let mine = [TouchControl(id: 1), TouchControl(id: 2)]
for (name, enter) in [("in a game", { TouchControlsModel.holdsGameLayout = true }), ("in the layout editor", { model.offlineEdit = true })] {
    TouchControlsModel.holdsGameLayout = false; model.offlineEdit = false
    model.controls = mine; model.visible = false; model.layoutID = "own"; model.hapticsEnabled = true
    enter()
    model.controls = [TouchControl(id: 9)]; model.visible = true; model.layoutID = "game"
    model.hapticsEnabled = false
    let next = restart()
    check(!next.hapticsEnabled, "D1 haptics: turned off \(name), still off at the next start")
    check(next.controls == mine && !next.visible && next.layoutID == "own", "haptics: the player's own layout is kept (\(name))")
    model.hapticsEnabled = true; check(restart().hapticsEnabled, "haptics: turned on again (\(name))")
}
TouchControlsModel.holdsGameLayout = true; model.offlineEdit = false
try? FileManager.default.removeItem(at: TouchControlsModel.url)
model.hapticsEnabled = false
check(!restart().hapticsEnabled && restart().controls.isEmpty && restart().visible, "D1 haptics: also when no layout was ever saved")
exit(failures == 0 ? 0 : 1)
''').replace('@Published ', '').replace('private(set) ', '')

bad = 0
with tempfile.TemporaryDirectory(prefix='madeira-touch-feel-') as tmp:
    for name, text in [('latch', latch), ('feel', feel)]:
        d = Path(tmp) / name
        d.mkdir()
        (d / 'main.swift').write_text(text)
        subprocess.run([os.environ.get('SWIFTC', 'swiftc'), '-swift-version', '5', '-suppress-warnings',
                        str(d / 'main.swift'), '-o', str(d / 'check')], check=True)
        bad += subprocess.run([str(d / 'check'), str(d / 'controls.json')], timeout=60).returncode != 0
sys.exit(1 if bad else 0)
