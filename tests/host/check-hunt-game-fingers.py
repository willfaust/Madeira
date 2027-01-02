#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-game-fingers: fingers on the game view without Madeira Dock, the layout editor's drag, and the Classic page's keys.
Compiles the real touch code cut from ContentView.swift's MetalBackedView and the editor's drag code with stand-ins for
UIKit, and runs them; how SwiftUI is asked (the pinch and the key views) is a structure check. Needs swiftc."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
content, zones = (app / 'ContentView.swift').read_text(), (app / 'GestureZones.swift').read_text()
swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / 'sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc')
if not os.path.exists(swiftc):
    print('SKIP: no swiftc'); sys.exit(0)


def member(text, start):
    """One brace-matched member."""
    i = text.index(start)
    depth = 0
    for k in range(text.index('{', i), len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1] + '\n'
    raise AssertionError(start)


failures = 0


def check(ok, what):
    global failures
    print(('PASS ' if ok else 'FAIL ') + what)
    failures += not ok


switch = member(zones, 'enum HuntGameFingers {') if 'enum HuntGameFingers {' in zones else ''
view = member(content, 'final class MetalBackedView: UIView {')


def direct(name):
    """A touch method's part for a session without Madeira Dock, as it stands."""
    f = member(view, 'override func ' + name)
    return member(f[f.index('guard desktopMode else {'):], 'guard desktopMode else {')


i = view.index('private var directRelLast')
state = view[i:view.index('private func directRelativeMove', i)]
i = view.index('private var dragPremoveDown')
premove = view[i:view.index('private static var dragPremoveLogged', i)] + member(view, 'private func flushDragPremove()')
button = member(content, 'struct TouchControlButton: View {')
i = button.index('DragGesture(minimumDistance: 0, coordinateSpace: .global)')
changed = button[button.index('if m.editing {', i):button.index('} else if TouchPadRelease.on, UIApplication', i)] + '}'
i = button.index('.onEnded { value in', i)
ended = button[i + len('.onEnded { value in'):button.index('if m.editing {', i)]
start = 'var dragStart: CGPoint?' if 'var dragStart' in button else ''

program = r'''
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
nonisolated(unsafe) var switches: [String: Bool] = [:]
struct MadeiraConfig { nonisolated static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
final class UITouch: Hashable {
    enum Phase { case began, moved, ended, cancelled }
    var phase = Phase.began, at = CGPoint.zero, timestamp = 0.0
    func location(in v: AnyObject) -> CGPoint { at }
    static func == (a: UITouch, b: UITouch) -> Bool { a === b }
    func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }
}
''' + switch + r'''
/// (touch-cursor) The game points with a cursor, or turns a camera.
final class HardwareInput {
    nonisolated(unsafe) static let shared = HardwareInput(); static let touchCursorEnabled = true
    var touchPoints = true, drawn = false
    func setTouchCursor(_ on: Bool) { drawn = on }
}
/// The Windows side: the pointer and its left button, as winios_post_touch_* sends them.
final class View {
    var log: [String] = [], down = false, x = 0, relative = false, lead = 0.0
    let desktopMode = false
    let F_MOVE: UInt32 = 1, F_LDOWN: UInt32 = 2, F_LUP: UInt32 = 4
    var clicks: [UInt32] = []
    func postSurfacePointer(_ x: Int32, _ y: Int32, _ flags: UInt32) { if flags != F_MOVE { clicks.append(flags) } }
    func tapClick(down: (View) -> Void, up: (View) -> Void) { down(self); up(self) }
    var relCarryX: CGFloat = 0, relCarryY: CGFloat = 0
    func mapTouch(_ t: UITouch) -> (Int32, Int32) { (Int32(t.at.x), Int32(t.at.y)) }
    func postSurfaceTouchDown(_ x: Int32, _ y: Int32) { log.append("down \(x)"); down = true; self.x = Int(x) }
    func postSurfaceTouchMove(_ x: Int32, _ y: Int32) { log.append("move \(x)"); self.x = Int(x) }
    func postSurfaceTouchUp(_ x: Int32, _ y: Int32) { log.append("up \(x)"); down = false; self.x = Int(x) }
    func directRelativeTouch() -> Bool { relative }
    func directRelativeMove(_ t: UITouch) { log.append("look") }
    func pressAndRelease(down: (View) -> Void, up: (View) -> Void) { down(self); up(self) }
    static var dragPremoveLogged = 5
    static var lead = 0.0
    static func dragPremove() -> Double { lead }
''' + state.replace('private var directRelSlop', 'var directRelSlop') + premove + member(view, 'private func directRelativeTap(') + r'''
    func began(_ touches: Set<UITouch>) { ''' + direct('touchesBegan(') + r''' }
    func moved(_ touches: Set<UITouch>) { ''' + direct('touchesMoved(') + r''' }
    func ended(_ touches: Set<UITouch>) { ''' + direct('touchesEnded(') + r''' }
    func cancelled(_ touches: Set<UITouch>) { ''' + direct('touchesCancelled(') + r''' }
    func at(_ t: UITouch, _ x: Int, _ p: UITouch.Phase) { t.at = CGPoint(x: CGFloat(x), y: 5); t.phase = p
        switch p { case .began: began([t]); case .moved: moved([t]); case .ended: ended([t]); case .cancelled: cancelled([t]) } }
}
/// Finger `a` drags from 10; finger `b` comes down at 500 and lifts by `lift`; `a` drags on and lifts.
func twoFingers(_ v: View, lift: UITouch.Phase) {
    let a = UITouch(), b = UITouch()
    v.at(a, 10, .began); v.at(a, 20, .moved)
    v.at(b, 500, .began); v.at(b, 510, .moved); v.at(b, 510, lift)
    v.at(a, 30, .moved); check(v.down && v.x == 30, "C9 a second finger (\(lift)) leaves the first one's drag alone: \(v.log.joined(separator: ", "))")
    v.at(a, 30, .ended); check(!v.down && v.log.filter { $0.hasPrefix("up") }.count == 1, "C9 its own lift ends it, once")
}
twoFingers(View(), lift: .ended); twoFingers(View(), lift: .cancelled)
do {   // the first finger lifts first; the second then does nothing, and a new touch presses again
    let v = View(), a = UITouch(), b = UITouch(), c = UITouch()
    v.at(a, 10, .began); v.at(b, 500, .began); v.at(a, 10, .ended)
    v.at(b, 520, .moved); v.at(b, 520, .ended)
    check(v.log == ["down 10", "up 10"], "C9 the finger left over does not move the pointer: \(v.log.joined(separator: ", "))")
    v.at(c, 40, .began); check(v.down && v.x == 40, "the next touch presses"); v.at(c, 40, .ended)
    v.at(b, 60, .began); check(v.down && v.x == 60, "so does a finger that was the extra one before"); v.at(b, 60, .ended); check(!v.down, "and lifts")
}
do {   // Relative: the camera finger lifts first
    let v = View(), a = UITouch(), b = UITouch(); v.relative = true
    v.at(a, 10, .began); v.at(a, 20, .moved); v.at(b, 500, .began); v.at(a, 20, .ended); v.at(b, 520, .moved); v.at(b, 520, .ended)
    check(v.log == ["look"], "C9 Relative: the finger left over sends no jump: \(v.log.joined(separator: ", "))")
}
do {   // touch-cursor: Relative, a still short touch clicks once, only while the game points
    func tap(_ v: View, held: Double = 0.1, slid: Bool = false, end: UITouch.Phase = .ended) -> [UInt32] {
        let a = UITouch(); v.relative = true; v.at(a, 10, .began); v.directRelSlop = slid; a.timestamp = held; v.at(a, 10, end); return v.clicks
    }
    check(tap(View()) == [2, 4] && HardwareInput.shared.drawn, "touch-cursor: a tap presses and lifts once, at the drawn cursor")
    check(tap(View(), held: 0.6).isEmpty && tap(View(), slid: true).isEmpty, "touch-cursor: a long or sliding touch does not click")
    check(tap(View(), end: .cancelled).isEmpty, "touch-cursor: nor does a cancelled one")
    HardwareInput.shared.touchPoints = false; check(tap(View()).isEmpty, "touch-cursor: nor a tap in a camera game"); HardwareInput.shared.touchPoints = true
    let v = View(), a = UITouch(); v.at(a, 10, .began); check(!HardwareInput.shared.drawn && v.down, "touch-cursor: Absolute presses as before, no cursor drawn")
}
do {   // drag-premove: the second finger's tap inside the lead must not press for the first
    let v = View(), a = UITouch(), b = UITouch(); View.lead = 0.2
    v.at(a, 10, .began); v.at(b, 500, .began); v.at(b, 500, .ended)
    RunLoop.main.run(until: Date().addingTimeInterval(0.35))
    check(v.down && v.x == 10, "C9 drag-premove: the first finger's press still comes at its own place: \(v.log.joined(separator: ", "))"); View.lead = 0
}
switches["MADEIRA_HUNT_GAME_FINGERS"] = false
do { let v = View(), a = UITouch(), b = UITouch(); v.at(a, 10, .began); v.at(b, 500, .began); check(v.log == ["down 10", "down 500"], "0: as before") }
switches = [:]

// ---- the layout editor's drag
''' + content[content.index('enum ControlAction: Codable'):content.index('enum ButtonStyleOptions')] + r'''
enum TouchPadAction { static let dpad8 = "D-pad" }
''' + (app / 'TouchControlEditing.swift').read_text() + r'''
final class Model {
    var editing = true, controls = [TouchControl()]
    var sizeScale = 1.0
    var editor = TouchControlEditState()
    var selected: UUID? { didSet { editor.select(selected.map { [$0] } ?? [], controls: controls) } }
}
struct Value { var startLocation: CGPoint; var translation: CGSize }
final class Button {
    let m = Model(), screen = CGSize(width: 1000, height: 1000)
    var control: TouchControl { m.controls[0] }
    ''' + start + r'''
    func changed(_ v: Value) { ''' + changed + r''' }
    func ended() { ''' + ended + r''' }
}
let e = Button()
e.changed(Value(startLocation: CGPoint(x: 500, y: 500), translation: CGSize(width: 100, height: 0)))
e.changed(Value(startLocation: CGPoint(x: 500, y: 500), translation: CGSize(width: 300, height: 0)))
check(abs(e.control.nx - 0.8) < 0.001, "a drag moves the button with the finger")
// Control Center: the drag is cancelled, onEnded does not come. The next drag:
e.changed(Value(startLocation: CGPoint(x: 800, y: 500), translation: CGSize(width: -10, height: 0)))
check(abs(e.control.nx - 0.79) < 0.001, "C10 a drag after a cancelled one starts where the button is: \(e.control.nx)")
e.ended()
e.changed(Value(startLocation: CGPoint(x: 800, y: 500), translation: CGSize(width: 10, height: 0)))
check(abs(e.control.nx - 0.80) < 0.001, "and so does one after a finished drag")
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory() as d:
    p = Path(d)
    (p / 'main.swift').write_text(program)
    b = subprocess.run([swiftc, '-swift-version', '5', '-o', str(p / 't'), str(p / 'main.swift')], capture_output=True, text=True)
    if b.returncode:
        print('FAIL does not build\n' + '\n'.join(l for l in b.stderr.split('\n') if 'error' in l)[:3000]); sys.exit(1)
    r = subprocess.run([str(p / 't')], capture_output=True, text=True, timeout=60)
    print(r.stdout, end='')
    failures += r.returncode != 0
    if r.returncode < 0: print('FAIL crashed', r.stderr[-500:])

# ---- structure only
overlay = member(content, 'struct TouchControlsOverlay: View {')
check('.updating($pinching)' in overlay and '.onChange(of: pinching)' in overlay and '@GestureState private var pinching' in overlay,
      'C10 (structure only) a cancelled pinch in the editor forgets its base')
gone = '.onDisappear {'
left = 'UIApplication.willResignActiveNotification)) { _ in letGo() }'
key, stick = member(content, 'struct HoldKeyView: View {'), member(content, 'struct JoystickKeyView: View {')
check(gone in key and left in key and 'SessionInput.key(vk, 0)' in key[key.find('func letGo()'):], 'C11 (structure only) a Classic key goes up with its view and when the app is left')
check(gone in stick and left in stick and 'apply(-1)' in stick[stick.find('func letGo()'):], 'C11 (structure only) so do the Classic stick\'s arrows')
check('JoystickPadState.shared.center = .zero' in stick, 'C12 (structure only) the Classic stick\'s ring goes with its page')
sys.exit(1 if failures else 0)
