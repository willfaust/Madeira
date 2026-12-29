#!/usr/bin/env python3
"""touch-long-press: runs the real button code against stubs and checks what the game would see.
Part 1 is TouchLongPress and TouchPadView (controller buttons) from TouchGamepad.swift, part 2 the
key and mouse press code of TouchControlButton from ContentView.swift. Needs swiftc."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
pad = (root / 'app/Madeira/TouchGamepad.swift').read_text()
content = (root / 'app/Madeira/ContentView.swift').read_text()

pure = pad.split('// MARK: - Pure touch state', 1)[1].split('// MARK: - UIKit touch lifetime', 1)[0]
pure = pure[pure.index('struct GamepadSample'):]
view = pad[pad.index('final class TouchPadView: UIView {'):]
# Linux has no Objective-C runtime: the notification hook is called by the test instead.
view = view.replace('''        NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
            name: UIApplication.willResignActiveNotification, object: nil)
''', '').replace('    deinit { NotificationCenter.default.removeObserver(self) }\n', '').replace('@objc private func interrupted', 'func interrupted')
assert '#selector' not in view and '@objc' not in view


def member(text, start):
    """One brace-matched member of the button."""
    i = text.index(start)
    j = text.index('{', i)
    depth = 0
    for k in range(j, len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1]
    raise AssertionError(start)


rapid = content[content.index('enum TouchRapidFire {'):content.index('// MARK: - End rapid fire')]
button = member(content, 'struct TouchControlButton: View {')
names = ['private var extraAction: ControlAction? {', 'static func extraAction(for control: TouchControl) -> ControlAction? {', 'private var canLatch: Bool {', 'private func sendAll(down: Bool) {',
         'private var rapidRate: Double? {', 'private func startRapid(', 'private func rapidStep(', 'private func stopRapid(',
         'static func canLongPress(', 'private var longDelay: Double? {', 'private func longPress(', 'private func startLongHold()',
         'private func pressNow()', 'private func cancelLong(', 'private func press(_ down: Bool) {', 'private func scrollRepeat(',
         'private func releaseAfterMinimumHold(', 'private func releaseHeldNow() {', 'private func releaseLatch() {']
body = '\n'.join(member(button, n) for n in names).replace('private ', '')

stubs = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
func now() -> Double { ProcessInfo.processInfo.systemUptime }
func CACurrentMediaTime() -> Double { now() }
func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }
class LogStore { nonisolated(unsafe) static let shared = LogStore(); func log(_ s: String) {} }
enum FeedbackStyle { case light }
class UIImpactFeedbackGenerator { init(style: FeedbackStyle) {}; func impactOccurred() {} }
class TouchControlsModel { nonisolated(unsafe) static let shared = TouchControlsModel(); var hapticsEnabled = true }
'''
pad_stubs = r'''
enum AppState { case active, background }
class UIApplication { nonisolated(unsafe) static let shared = UIApplication(); var applicationState = AppState.active }
class UIEvent {}
class UIColor { nonisolated(unsafe) static let clear = UIColor() }
class UITouch: Hashable {
    var p = CGPoint.zero
    func location(in v: UIView) -> CGPoint { p }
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
// The app's owner bookkeeping (TouchGamepadState is the real one) and every change of the A button.
class GamepadInput {
    nonisolated(unsafe) static let shared = GamepadInput()
    nonisolated(unsafe) static var touchMinimumHold = 0.06
    var state = TouchGamepadState(), edges: [(Bool, Double)] = [], isDown = false
    func touch(owner: UUID, control: UUID, value: GamepadSample?, after: Double = 0) {
        if after > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + after) { self.apply(owner, control, value) } }
        else { apply(owner, control, value) }
    }
    func apply(_ o: UUID, _ c: UUID, _ v: GamepadSample?) {
        state.update(owner: o, control: c, value: v)
        let d = state.sample.buttons == 0x1000
        if d != isDown { isDown = d; edges.append((d, now())) }
    }
}
'''
pad_tests = r'''
// The pure rules.
check(TouchLongPress.delay(nil) == nil && TouchLongPress.delay(0) == nil && TouchLongPress.delay(-1) == nil, "0 is off")
check(TouchLongPress.delay(.nan) == nil && TouchLongPress.delay(.infinity) == nil, "not a number is off")
check(TouchLongPress.delay(0.3) == 0.3 && TouchLongPress.delay(9) == 1.5, "slider range")
var s = TouchLongPress()
let t1 = s.down(); check(s.up() == .tap && !s.due(t1), "lift first: tap, the late timer does nothing")
let t2 = s.down(); check(!s.due(t1) && s.due(t2) && !s.due(t2) && s.up() == .release && s.up() == .none, "hold once")
let t3 = s.down(); check(!s.cancel() && !s.due(t3) && s.up() == .none, "cancelled while timed")
let t4 = s.down(); check(s.due(t4) && s.cancel() && s.up() == .none, "cancelled while held")

let pad = GamepadInput.shared, id = UUID()
pad.state.configure([id])
func make(latch: Bool = false, delay: Double?, action: String = "A") -> TouchPadView {
    let v = TouchPadView(); v.layoutSubviews()
    v.configure(control: id, action: action, latch: latch, longDelay: delay) { _, _ in }
    pad.edges = []; return v
}
let D = 0.3
func up(_ e: [(Bool, Double)]) -> Bool { !pad.isDown && e.last?.0 != true }

var v = make(delay: D), f = UITouch(), t0 = now()
v.touchesBegan([f], with: nil); check(pad.edges.isEmpty, "pad: nothing at finger down")
wait(0.1); v.touchesEnded([f], with: nil); check(pad.edges.count == 1 && pad.isDown, "pad tap: pressed on the lift")
wait(0.5); check(pad.edges.count == 2 && !pad.isDown, "pad tap: one short press only")
check(pad.edges.count == 2 && pad.edges[1].1 - pad.edges[0].1 >= 0.055, "pad tap lasts the minimum hold")

GamepadInput.touchMinimumHold = 0                       // even with the minimum hold switched off
v = make(delay: D); v.touchesBegan([f], with: nil); wait(0.05); v.touchesEnded([f], with: nil); wait(0.2)
check(pad.edges.count == 2 && pad.edges[1].1 - pad.edges[0].1 >= 0.055, "pad tap has a length with min hold 0")
GamepadInput.touchMinimumHold = 0.06

v = make(delay: D); t0 = now(); v.touchesBegan([f], with: nil); wait(0.7)
check(pad.edges.count == 1 && pad.isDown && pad.edges[0].1 - t0 >= D - 0.01, "pad hold: pressed after the delay, stays")
v.touchesMoved([f], with: nil); check(pad.edges.count == 1, "pad hold: moving changes nothing")
v.touchesEnded([f], with: nil); wait(0.1); check(pad.edges.count == 2 && up(pad.edges), "pad hold: up with the finger")

v = make(delay: D); v.touchesBegan([f], with: nil); wait(0.1); v.touchesCancelled([f], with: nil); wait(0.5)
check(pad.edges.isEmpty, "pad: a cancelled touch sends nothing")
v = make(delay: D); v.touchesBegan([f], with: nil); wait(0.5); v.touchesCancelled([f], with: nil)
check(pad.edges.count == 2 && up(pad.edges), "pad: a cancelled hold is released")
v = make(delay: D); v.touchesBegan([f], with: nil); wait(0.1); v.interrupted(); wait(0.5)
check(pad.edges.isEmpty, "pad: app left while timed")
v = make(delay: D); v.touchesBegan([f], with: nil); wait(0.5); v.releaseAll()
check(up(pad.edges) && pad.edges.count == 2, "pad: removed while held")

let g = UITouch()                                       // a second finger neither presses nor releases
v = make(delay: D); v.touchesBegan([f], with: nil); wait(0.1); v.touchesBegan([g], with: nil); wait(0.4)
v.touchesEnded([g], with: nil); check(pad.edges.count == 1 && pad.isDown, "pad: second finger ignored")
v.touchesEnded([f], with: nil); check(up(pad.edges), "pad: last finger releases")

v = make(delay: D)                                      // two fast taps are two presses
for _ in 0..<2 { v.touchesBegan([f], with: nil); wait(0.05); v.touchesEnded([f], with: nil); wait(0.1) }
wait(0.4); check(pad.edges.count == 4 && up(pad.edges), "pad: two taps, two presses")

v = make(latch: true, delay: D)                         // Latch + delay
v.touchesBegan([f], with: nil); wait(0.05); v.touchesEnded([f], with: nil); wait(0.4)
check(pad.edges.count == 2 && up(pad.edges), "pad latch: a tap stays a tap")
v.touchesBegan([f], with: nil); wait(0.5); v.touchesEnded([f], with: nil); wait(0.2)
check(pad.edges.count == 3 && pad.isDown, "pad latch: long press stays down after the lift")
v.touchesBegan([f], with: nil); check(pad.edges.count == 4 && up(pad.edges), "pad latch: the next touch lets go")
wait(0.5); v.touchesEnded([f], with: nil); wait(0.1); check(pad.edges.count == 4, "pad latch: that touch presses nothing")

v = make(delay: nil); v.touchesBegan([f], with: nil); check(pad.isDown, "pad: no delay presses at once, as before")
v.touchesEnded([f], with: nil); wait(0.1); check(up(pad.edges) && pad.edges.count == 2, "pad: no delay, as before")
v = make(latch: true, delay: nil); v.touchesBegan([f], with: nil); v.touchesEnded([f], with: nil); check(pad.isDown, "pad: Latch without a delay, as before")
v.touchesBegan([f], with: nil); v.touchesEnded([f], with: nil); check(up(pad.edges), "pad: Latch without a delay lets go, as before")
v = make(delay: D, action: "D8"); f.p = CGPoint(x: 60, y: 32); v.touchesBegan([f], with: nil)
check(pad.state.sample.buttons == 8, "pad: the 8-way D-pad ignores a delay"); v.touchesEnded([f], with: nil)
exit(failures == 0 ? 0 : 1)
'''
key_stubs = r'''
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { true } }
struct GyroTouchGate { nonisolated(unsafe) static let shared = GyroTouchGate(); func set(_ i: UUID, _ d: Bool) {} }
enum MetalBackedView { static func toggleKeyboard() {} }
enum TouchPadAction { static func latchable(_ n: String) -> Bool { !["LS", "RS", "D8"].contains(n) } }
enum ControlAction: Equatable {
    case none, key(Int32), mouseLeft, mouseRight, mouseMiddle, scrollUp, scrollDown, keyboardToggle, joystickWASD, joystickArrows, pad(String)
    var label: String { "\(self)" }
}
struct TouchControl { var id = UUID(), action = ControlAction.key(65), latch: Bool?, extra: ControlAction?, rapid: Double?, longPress: Double?, gyroHold: Bool? }
/// SwiftUI's State: the view is a value, its state is shared by every copy (also those in a closure).
@propertyWrapper struct State<T> {
    final class Box { var v: T; init(_ v: T) { self.v = v } }
    let box: Box
    init(wrappedValue: T) { box = Box(wrappedValue) }
    var wrappedValue: T { get { box.v } nonmutating set { box.v = newValue } }
}
struct TouchControlButton {
    let control: TouchControl
    var m: TouchControlsModel { .shared }
    @State var latched = false; @State var rapidRunning = false; @State var rapidPressed = false
    @State var holdToken = 0; @State var rapidToken = 0; @State var scrollToken = 0
    @State var downAt = 0.0; @State var heldAction: ControlAction? = nil; @State var long = TouchLongPress()
    static let latchEnabled = true, rapidEnabled = true, longPressEnabled = true, minimumHold = 0.06
    @State var events: [(ControlAction, Bool, Double)] = []
    init(_ c: TouchControl) { control = c }
    func send(_ a: ControlAction, down: Bool) { events.append((a, down, now())) }
    func leave() { cancelLong(); releaseLatch(); stopRapid(immediate: true) }
'''
key_tests = r'''
}
let D = 0.3
/// Every press of an action is followed by its release: strictly down, up, down, up, ending up.
func clean(_ b: TouchControlButton, _ a: ControlAction) -> Bool {
    let e = b.events.filter { $0.0 == a }.map { $0.1 }
    return e.enumerated().allSatisfy { $0.element == ($0.offset % 2 == 0) } && e.count % 2 == 0
}
func tap(_ b: TouchControlButton, _ s: Double) { b.press(true); wait(s); b.press(false) }
let K = ControlAction.key(65)

var b = TouchControlButton(TouchControl(longPress: D)); b.press(true); check(b.events.isEmpty, "key: nothing at finger down")
wait(0.1); b.press(false); check(b.events.count == 1, "key tap: pressed on the lift"); wait(0.5)
check(b.events.count == 2 && clean(b, K) && b.events[1].2 - b.events[0].2 >= 0.055, "key tap: one short press")
b = TouchControlButton(TouchControl(longPress: D)); let t0 = now(); b.press(true); wait(0.7)
check(b.events.count == 1 && b.events[0].2 - t0 >= D - 0.01, "key hold: pressed after the delay")
b.press(false); wait(0.1); check(b.events.count == 2 && clean(b, K), "key hold: up with the finger")
b = TouchControlButton(TouchControl(longPress: D)); tap(b, 0.02); wait(0.02); tap(b, 0.01); wait(0.4)
check(b.events.count == 4 && clean(b, K), "key: two very fast taps, two presses")

b = TouchControlButton(TouchControl(extra: .mouseLeft, longPress: D)); tap(b, 0.5); wait(0.1)
check(b.events.count == 4 && clean(b, K) && clean(b, .mouseLeft), "key: Also press follows")

b = TouchControlButton(TouchControl(rapid: 10, longPress: D)); tap(b, 0.05); wait(0.5)
check(b.events.count == 2 && clean(b, K), "rapid: a tap is one press")
b = TouchControlButton(TouchControl(rapid: 10, longPress: D)); tap(b, 0.85); wait(0.3); let n = b.events.count
check(n >= 8 && clean(b, K), "rapid: the long press repeats (\(n) events)"); wait(0.3); check(b.events.count == n, "rapid: stops with the lift")

b = TouchControlButton(TouchControl(latch: true, longPress: D)); tap(b, 0.05); wait(0.4)
check(b.events.count == 2 && clean(b, K) && !b.latched, "latch: a tap stays a tap")
tap(b, 0.5); wait(0.2); check(b.events.count == 3 && b.latched, "latch: long press stays down after the lift")
b.press(true); check(b.events.count == 4 && clean(b, K) && !b.latched, "latch: the next touch lets go"); wait(0.5); b.press(false); wait(0.1)
check(b.events.count == 4, "latch: that touch presses nothing")

b = TouchControlButton(TouchControl(latch: true, rapid: 10, longPress: D)); tap(b, 0.4); let r1 = b.events.count; wait(0.4)
check(b.events.count > r1 + 3, "latch + rapid: keeps repeating after the lift"); tap(b, 0.05); wait(0.2); let r2 = b.events.count; wait(0.3)
check(b.events.count == r2 && clean(b, K), "latch + rapid: the next tap stops it")

for (name, c) in [("plain", TouchControl(longPress: D)), ("latch", TouchControl(latch: true, longPress: D)),
                  ("rapid", TouchControl(rapid: 10, longPress: D)), ("both", TouchControl(latch: true, rapid: 10, longPress: D))] {
    b = TouchControlButton(c); b.press(true); wait(0.1); b.leave(); wait(0.4); check(b.events.isEmpty, "\(name): left while timed")
    b.press(false); wait(0.1); check(b.events.isEmpty, "\(name): the late lift sends nothing")
    b = TouchControlButton(c); b.press(true); wait(0.45); b.leave(); let n = b.events.count; check(n > 0 && clean(b, K), "\(name): left while held")
    b.press(false); wait(0.3); check(b.events.count == n, "\(name): lift after leaving sends nothing")
}
b = TouchControlButton(TouchControl(action: .scrollDown, longPress: 0.6)); b.press(true); check(b.events.count == 1, "scroll: one notch at once")
wait(0.5); check(b.events.count == 1, "scroll: repeats only after its delay"); wait(0.4); b.press(false); check(b.events.count >= 2, "scroll: repeats")
// No delay: exactly as before.
b = TouchControlButton(TouchControl()); b.press(true); check(b.events.count == 1, "no delay: pressed at once"); wait(0.1); b.press(false); check(b.events.count == 2 && clean(b, K), "no delay: released")
b = TouchControlButton(TouchControl(latch: true)); tap(b, 0.05); check(b.latched && b.events.count == 1, "no delay: Latch taps on"); tap(b, 0.05); check(clean(b, K), "no delay: Latch taps off")
b = TouchControlButton(TouchControl(rapid: 10)); tap(b, 0.4); wait(0.1); check(b.events.count >= 6 && clean(b, K), "no delay: Rapid fire")
exit(failures == 0 ? 0 : 1)
'''


with tempfile.TemporaryDirectory(prefix='madeira-long-press-') as tmp:
    for name, text in [('pad', stubs + pad_stubs + pure + view + pad_tests),
                       ('key', stubs + pure[pure.index('struct TouchLongPress {'):pure.index('struct TouchGamepadState {')]
                        + rapid + key_stubs + body + key_tests)]:
        folder = Path(tmp) / name
        folder.mkdir()
        (folder / 'main.swift').write_text(text)
        exe = folder / 'check'
        # -parse-as-library is not used: main.swift runs top to bottom on the main thread.
        subprocess.run([os.environ.get('SWIFTC', 'swiftc'), '-swift-version', '5', '-suppress-warnings',
                        str(folder / 'main.swift'), '-o', str(exe)], check=True)
        subprocess.run([str(exe)], check=True, timeout=60)
        print(f'PASS: {name} buttons with a long press delay')

# The option is wired in the places that matter (catches a lost hunk on rebase).
for needle in ['var longPress: Double?', 'MADEIRA_TOUCH_LONG_PRESS', 'longDelay: longDelay)', 'Text("Long press delay")',
               'canLongPress(control.action) { longPressRow }', '.onChange(of: control.longPress)']:
    assert needle in content, needle
for hook in ['.onDisappear {', 'willResignActiveNotification)) { _ in', '.onChange(of: screen) { _, _ in cancelLong()',
             '.onChange(of: m.editing) { _, _ in cancelLong()']:
    assert 'cancelLong()' in button[button.index(hook):][:300], hook
print('PASS: long press wiring')
