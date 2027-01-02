#!/usr/bin/env python3
"""Compile the actual editor state and layout types; exercise selection, movement,
snapping, resizing and interruption without UIKit. UI connections are separate checks.
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
content = (app / 'ContentView.swift').read_text()
editing = (app / 'TouchControlEditing.swift').read_text()
touch = (app / 'TouchGamepad.swift').read_text()
actions = content[content.index('enum ControlAction: Codable'):content.index('enum ButtonStyleOptions')]
touch = touch[touch.index('struct GamepadSample'):touch.index('// MARK: - UIKit touch lifetime')]
header = 'import Foundation\n#if canImport(CoreGraphics)\nimport CoreGraphics\n#endif\n'
button_source = content[content.index('struct TouchControlButton: View'):content.index('struct MappingPanel: View')]
drag_start = button_source.index('DragGesture(minimumDistance: 0, coordinateSpace: .global)')
changed = button_source[button_source.index('if m.editing {', drag_start):
                        button_source.index('} else if TouchPadRelease.on, UIApplication', drag_start)] + '}'
ended_start = button_source.index('.onEnded { value in', drag_start)
ended = button_source[button_source.index('if m.editing {', ended_start):
                      button_source.index('} else if let q = control.action.stickKeys', ended_start)] + '}'
callbacks = r'''
final class CallbackModel {
    var editing = true, sizeScale = 1.0
    var controls: [TouchControl]
    var editor = TouchControlEditState()
    var selected: UUID? { didSet { editor.select(selected.map { [$0] } ?? [], controls: controls) } }
    init(_ controls: [TouchControl]) { self.controls = controls }
}
struct DragValue { var startLocation: CGPoint; var translation: CGSize }
final class EditorFinger {
    let m: CallbackModel, id: UUID
    let screen = CGSize(width: 1000, height: 500)
    var dragStart: CGPoint?
    var control: TouchControl { m.controls.first { $0.id == id }! }
    init(_ m: CallbackModel, _ id: UUID) { self.m = m; self.id = id }
    func changed(_ v: DragValue) { __CHANGED__ }
    func ended(_ value: DragValue) { dragStart = nil; __ENDED__ }
}
let callbackModel = CallbackModel([a, b, fixed])
callbackModel.editor.select(ids, controls: callbackModel.controls)
let fingerA = EditorFinger(callbackModel, a.id), fingerB = EditorFinger(callbackModel, b.id)
let dragA = DragValue(startLocation: CGPoint(x: 200, y: 200), translation: CGSize(width: 20, height: 0))
fingerA.changed(dragA)
check(callbackModel.editor.selection == ids && near(callbackModel.controls[1].nx - callbackModel.controls[0].nx, 0.2), "real drag callback moves the group")
fingerA.ended(dragA)
check(callbackModel.editor.selection == ids, "real drag callback keeps group selected")
callbackModel.selected = a.id
fingerA.changed(DragValue(startLocation: CGPoint(x: 220, y: 200), translation: .zero))
fingerB.changed(DragValue(startLocation: CGPoint(x: 420, y: 300), translation: .zero))
check(callbackModel.selected == a.id && callbackModel.editor.selection == [a.id], "second finger cannot steal single selection")
callbackModel.controls = callbackModel.editor.pinch(1.2, controls: callbackModel.controls)
fingerB.ended(DragValue(startLocation: CGPoint(x: 420, y: 300), translation: .zero))
check(callbackModel.editor.pinching, "non-owning finger ending does not clear active pinch")
let stillPinched = callbackModel.editor.pinch(1.3, controls: callbackModel.controls)
check(near(stillPinched[0].scale, 1.3), "real callbacks preserve pinch-start baseline")
callbackModel.editor.endPinch()
fingerA.ended(DragValue(startLocation: CGPoint(x: 220, y: 200), translation: .zero))
'''.replace('__CHANGED__', changed).replace('__ENDED__', ended)

overlay_source = content[content.index('struct TouchControlsOverlay: View'):content.index('struct GroupMappingPanel: View')]

def callback_body(marker):
    start = overlay_source.index(marker) + len(marker)
    depth = 1
    for end in range(start, len(overlay_source)):
        depth += (overlay_source[end] == '{') - (overlay_source[end] == '}')
        if depth == 0:
            return overlay_source[start:end]
    raise AssertionError('unterminated overlay callback')

lifetime = r'''
final class ZonePinchProbe {
    var active = true
    func pinch(_ value: Double?) { active = value != nil }
}
enum TouchControlsHost {
    static var slidesActive = true
    static func cancelSlides() { slidesActive = false }
}
final class GamepadInput {
    static let shared = GamepadInput()
    var cleared = false
    func configureTouch(controls: [UUID]) { cleared = controls.isEmpty }
}
enum TouchMouseGate { static var padOverlay = true }
struct OverlayLifetimeProbe {
    let m: CallbackModel
    let zones = ZonePinchProbe()
    var marquee: CGRect? = CGRect(x: 10, y: 10, width: 50, height: 50)
    mutating func background() { __BACKGROUND__ }
    mutating func disappear() { __DISAPPEAR__ }
}
for leaving in [false, true] {
    let model = CallbackModel([a, b, fixed])
    model.editor.select(ids, controls: model.controls)
    model.editor.beginDrag(a.id, controls: model.controls)
    model.controls = model.editor.pinch(1.2, controls: model.controls)
    let retained = model.controls
    var probe = OverlayLifetimeProbe(m: model)
    TouchControlsHost.slidesActive = true
    TouchMouseGate.padOverlay = true
    GamepadInput.shared.cleared = false
    if leaving { probe.disappear() } else { probe.background() }
    check(!model.editor.pinching && probe.marquee == nil && !probe.zones.active,
          "overlay lifetime clears editor and zone gestures")
    check(!TouchControlsHost.slidesActive, "overlay lifetime cancels official button slides")
    check(model.controls == retained && model.editor.selection == ids,
          "overlay lifetime preserves edited geometry and selection")
    check(model.editor.drag(a.id, controls: model.controls, delta: CGSize(width: 100, height: 0),
          screen: screen, sizeScale: 1) == retained, "overlay lifetime discards old drag origins")
    if leaving {
        check(GamepadInput.shared.cleared && !TouchMouseGate.padOverlay,
              "leaving overlay clears virtual pad routing")
    }
    probe.disappear()  // Repeated cleanup is harmless.
}
'''.replace('__BACKGROUND__', callback_body('.onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in'))
lifetime = lifetime.replace('__DISAPPEAR__', callback_body('.onDisappear {'))
tests = r'''
var failures = 0
func check(_ value: @autoclosure () -> Bool, _ name: String) {
    if !value() { print("FAIL: " + name); failures += 1 }
}
func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
func control(_ x: Double, _ y: Double, _ scale: Double = 1) -> TouchControl {
    var c = TouchControl(); c.nx = x; c.ny = y; c.scale = scale; return c
}
let screen = CGSize(width: 1000, height: 500)
let a = control(0.2, 0.4), b = control(0.4, 0.6, 2), fixed = control(0.7, 0.4)
var cs = [a, b, fixed]
var state = TouchControlEditState()
let ids: Set<UUID> = [a.id, b.id]
state.select(ids.union([UUID()]), controls: cs)
check(state.selection == ids, "stale selection IDs are discarded")
let picked = TouchControlEditState.selected(in: CGRect(x: 150, y: 150, width: 300, height: 200),
    controls: cs, screen: screen, sizeScale: 1)
check(picked == ids, "marquee intersects the real button frames")
check(TouchControlEditState.selected(in: CGRect(x: 450, y: 350, width: -300, height: -200),
    controls: cs, screen: screen, sizeScale: 1) == ids, "marquee works in reverse")
var shoulder = control(0.5, 0.5); shoulder.action = .pad("RT")
let shoulderFrame = TouchControlEditState.frame(shoulder, screen: screen, sizeScale: 1)
check(shoulderFrame.width > shoulderFrame.height, "Madeira shoulder geometry is preserved")
check(TouchControlEditState.selected(in: CGRect(x: shoulderFrame.maxX - 1, y: 245, width: 2, height: 10),
    controls: [shoulder], screen: screen, sizeScale: 1).contains(shoulder.id), "marquee catches wide shoulder ends")
check(near(Double(TouchControlEditState.frame(a, screen: screen, sizeScale: 2).width), 128), "session size multiplier affects hit geometry")

state.beginDrag(a.id, controls: cs)
let moved = state.drag(a.id, controls: cs, delta: CGSize(width: 100, height: 25), screen: screen, sizeScale: 1)
check(near(moved[0].nx, 0.3) && near(moved[0].ny, 0.45), "group follows the pointer")
check(near(moved[1].nx - moved[0].nx, b.nx - a.nx) && near(moved[1].ny - moved[0].ny, b.ny - a.ny), "group retains relative positions")
check(moved[2] == fixed && moved[0].scale == a.scale, "move leaves other controls and sizes alone")
let bounded = state.drag(a.id, controls: cs, delta: CGSize(width: 2000, height: -2000), screen: screen, sizeScale: 1)
check(near(bounded[1].nx, 0.97) && near(bounded[0].ny, 0.03), "common translation clamps at both screen edges")
check(near(bounded[1].nx - bounded[0].nx, 0.2), "edge clamp preserves spacing")
check(state.drag(b.id, controls: cs, delta: .zero, screen: screen, sizeScale: 1) == cs, "a second drag cannot take ownership")
state.endDrag(a.id, moved: true, controls: moved)
check(state.selection == ids && state.alignmentX == nil, "drag keeps its group and clears guides")
state.beginDrag(a.id, controls: moved); state.endDrag(a.id, moved: false, controls: moved)
check(state.selection == [a.id], "tap selects just one member")

// Reuse BCD's exact 7 pt nearest edge/centre and 80 pt cross-axis proximity.
let target = control(0.5, 0.4)
cs = [a, target]
state.select([a.id], controls: cs); state.beginDrag(a.id, controls: cs)
let snapped = state.drag(a.id, controls: cs, delta: CGSize(width: 294, height: 0), screen: screen, sizeScale: 1)
check(near(snapped[0].nx, 0.5) && state.alignmentX != nil, "single control snaps within seven points")
let outside = state.drag(a.id, controls: cs, delta: CGSize(width: 292, height: 0), screen: screen, sizeScale: 1)
check(near(outside[0].nx, 0.492) && state.alignmentX == nil, "eight points does not snap")
let edge = state.drag(a.id, controls: cs, delta: CGSize(width: 230, height: 0), screen: screen, sizeScale: 1)
check(near(edge[0].nx, 0.436), "button edge snaps to target edge")
var far = target; far.ny = 0.95
let remote = state.drag(a.id, controls: [a, far], delta: CGSize(width: 294, height: 0), screen: screen, sizeScale: 1)
check(near(remote[0].nx, 0.494) && state.alignmentX == nil, "distant cross-axis targets do not attract")
let member = control(0.3, 0.4)
cs = [a, member, target]; state.select([a.id, member.id], controls: cs); state.beginDrag(a.id, controls: cs)
let groupSnap = state.drag(a.id, controls: cs, delta: CGSize(width: 194, height: 0), screen: screen, sizeScale: 1)
check(near(groupSnap[1].nx, 0.5) && near(groupSnap[1].nx - groupSnap[0].nx, 0.1), "any member can snap the whole group")
check(state.drag(a.id, controls: cs, delta: .zero, screen: .zero, sizeScale: 1) == cs, "zero screen is ignored")
check(state.drag(a.id, controls: cs, delta: CGSize(width: Double.nan, height: 0), screen: screen, sizeScale: 1) == cs, "invalid translation is ignored")

var locked = b; locked.locked = true
cs = [a, locked, fixed]; state.select(ids, controls: cs); state.beginDrag(locked.id, controls: cs)
check(state.drag(locked.id, controls: cs, delta: CGSize(width: 100, height: 0), screen: screen, sizeScale: 1) == cs, "locked member cannot move the group")
state.cancelGestures(); state.beginDrag(a.id, controls: cs)
let unlocked = state.drag(a.id, controls: cs, delta: CGSize(width: 100, height: 0), screen: screen, sizeScale: 1)
check(unlocked[1] == locked && near(unlocked[0].nx, 0.3), "locked members stay in place")

cs = [a, b, fixed]; state.select(ids, controls: cs)
let resized = state.pinch(1.25, controls: cs)
check(near(resized[0].scale, 1.25) && near(resized[1].scale, 2.5), "pinch scales a group proportionally")
let next = state.pinch(1.5, controls: resized)
check(near(next[0].scale, 1.5) && near(next[1].scale, 3), "pinch uses gesture-start sizes without compounding")
let capped = state.pinch(100, controls: next)
check(capped[0].scale == 1.5 && capped[1].scale == 3, "common upper clamp retains size ratio")
let small = state.pinch(0.01, controls: capped)
check(small[0].scale == 0.5 && small[1].scale == 1, "common lower clamp retains size ratio")
check(next[0].nx == a.nx && next[1].ny == b.ny && next[2] == fixed, "resize preserves centres and unselected controls")
check(state.pinch(.nan, controls: next) == next && state.pinch(0, controls: next) == next, "invalid magnification is ignored")
state.endPinch(); let secondPinch = state.pinch(1.1, controls: resized)
check(near(secondPinch[0].scale, 1.375), "new pinch takes a fresh baseline")
state.cancelGestures(); state.select([a.id], controls: cs)
check(state.pinch(2, controls: cs)[0].scale == 2, "single-selection pinch works")
state.cancelGestures(); state.select(ids, controls: [a, locked])
check(state.pinch(2, controls: [a, locked])[1] == locked, "pinch honours locks")

// Control Center cancellation, rotation and drag/pinch hand-off.
cs = [a, b]; state.select(ids, controls: cs); state.beginDrag(a.id, controls: cs)
let firstMove = state.drag(a.id, controls: cs, delta: CGSize(width: 100, height: 0), screen: screen, sizeScale: 1)
state.cancelGestures(); state.beginDrag(a.id, controls: firstMove)
let resumed = state.drag(a.id, controls: firstMove, delta: CGSize(width: -10, height: 0), screen: screen, sizeScale: 1)
check(near(resumed[0].nx, 0.29), "cancelled drag resumes at current position")
let pinched = state.pinch(1.1, controls: resumed); state.endPinch()
check(state.drag(a.id, controls: pinched, delta: CGSize(width: 150, height: 0), screen: screen, sizeScale: 1) == pinched, "remaining finger cannot jump after pinch")
state.endDrag(a.id, moved: false, controls: pinched)
check(state.selection == ids, "pinch ending cannot collapse a group into a tap")
state.cancelGestures()
check(state.selection == ids && !state.pinching && state.alignmentX == nil, "interruption clears only transient gesture state")
state.select([], controls: cs)
check(state.pinch(2, controls: cs) == cs, "empty selection pinch does nothing")
let saved = try! JSONEncoder().encode(resized)
check(try! JSONDecoder().decode([TouchControl].self, from: saved) == resized, "edited layout round-trips the unchanged schema")
check(!String(data: saved, encoding: .utf8)!.contains("selection"), "selection is never serialized")
__GESTURE_CALLBACKS__
print(failures == 0 ? "PASS: controller editor behavior" : "FAILED: controller editor behavior")
exit(failures == 0 ? 0 : 1)
'''
tests = tests.replace('__GESTURE_CALLBACKS__', callbacks + lifetime)

with tempfile.TemporaryDirectory(prefix='madeira-editor-') as tmp:
    src, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    types, core_source = Path(tmp) / 'LayoutTypes.swift', Path(tmp) / 'TouchControlEditing.swift'
    types.write_text(header + actions + touch)
    def run(core, harness=tests):
        src.write_text(header + harness)
        core_source.write_text(core)
        subprocess.run([os.environ.get('SWIFTC', 'swiftc'), '-swift-version', '5', str(types), str(core_source), str(src), '-o', str(exe)], check=True)
        return subprocess.run([str(exe)], capture_output=True, text=True, check=False)
    result = run(editing)
    print(result.stdout, end='')
    assert result.returncode == 0, result.stderr
    negative = run(editing.replace('var bestDistance = 7.0', 'var bestDistance = 0.0'))
    assert negative.returncode != 0 and 'single control snaps within seven points' in negative.stdout, 'missing-snap negative control must fail'
    for expression, message in [
        ('m.editor.cancelGestures()', 'overlay lifetime clears editor and zone gestures'),
        ('TouchControlsHost.cancelSlides()', 'overlay lifetime cancels official button slides'),
    ]:
        negative = run(editing, tests.replace(expression, '_ = 0', 2))
        assert negative.returncode != 0 and message in negative.stdout, 'missing overlay cleanup must fail: ' + expression
    print('PASS: real overlay cleanup callbacks and missing-cleanup negative controls')
    print('PASS: missing-snap negative control')

overlay = content[content.index('struct TouchControlsOverlay: View'):content.index('struct TouchControlButton: View')]
button = content[content.index('struct TouchControlButton: View'):content.index('struct MappingPanel: View')]
assert 'snapToGrid' not in content, 'snap is always on; no switch'
assert '.gesture(emptySpaceSelection(geo.size))' in overlay
assert 'GroupMappingPanel(screen: geo.size)' in overlay and 'm.editor.pinch(Double(v)' in overlay
assert '.updating($pinching)' in overlay and '.onChange(of: pinching)' in overlay
assert '.simultaneousGesture(scalePinch, including: m.editing ? .all : .subviews)' in overlay, 'pinch must coexist with button drags'
assert 'willResignActiveNotification' in overlay and 'm.editor.cancelGestures()' in overlay
assert '.updating($editorDragging)' in button and '.onChange(of: editorDragging)' in button
assert 'm.editor.beginDrag(control.id' in button and 'm.editor.drag(control.id' in button
assert 'm.editor.selection.contains(control.id)' in button
assert 'selectionWasPinched' in overlay and 'GroupMappingPanel.frame(screen: screen, controls: m.controls,' in overlay
project = (root / 'app/Madeira.xcodeproj/project.pbxproj').read_text()
assert project.count('TouchControlEditing.swift in Sources') == 2
print('PASS: editor UI and Xcode wiring (structure checks)')
