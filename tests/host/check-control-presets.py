#!/usr/bin/env python3
"""Exercise the production touch-control layout store without an iOS SDK.

Part A compiles the Foundation-only blocks (ControlAction/TouchControl from
ContentView.swift, the pure touch state from TouchGamepad.swift and the pure
preset state from TouchControlPresets.swift) on the host: the built-in
controller layout on phone and tablet screens, built-ins read-only, "Custom
Layout N" naming, encode/decode and what loading a layout puts on screen.
Where SwiftUI is available, it also checks the production canvas hit shape.

The preset is checked as data: its name, id and its 18 bindings, each an XInput
mapping that produces a non-neutral pad sample; and the key sticks' glyphs.

Part B checks the UI wiring in the same files: kill switches, the write-back
on the end of an edit, the default for new users only, and the session slot.
Set SWIFTC if Swift is not on PATH.
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
content = (app / 'ContentView.swift').read_text()
touch = (app / 'TouchGamepad.swift').read_text()
presets = (app / 'TouchControlPresets.swift').read_text()

# ---------------------------------------------------------------- Part A
actions = content[content.index('enum ControlAction: Codable'):content.index('final class TouchControlsModel')]
actions = actions.split('enum ButtonStyleOptions', 1)[0]   # 0.2.101: SwiftUI colours, not part of the layout core
pure_touch = touch.split('// MARK: - Pure touch state', 1)[1].split('// MARK: - UIKit touch lifetime', 1)[0]
pure_touch = pure_touch[pure_touch.index('struct GamepadSample'):]
pure = presets.split('// MARK: - Pure preset state', 1)[1].split('// MARK: - Persistence', 1)[0]
pure = pure[pure.index('struct ControlPreset'):]
for block in (actions, pure):
    assert 'SwiftUI' not in block and 'UIKit' not in block, 'the layout core stays Foundation-only'

tests = r'''
var failures = 0
func require(_ condition: @autoclosure () -> Bool, _ label: String) {
    if condition() { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 }
}

let screens: [(String, ControlPresetScreen)] = [
    ("6.3in phone", ControlPresetScreen(width: 874, height: 402, left: 59, right: 59, top: 0, bottom: 21)),
    ("6.1in phone", ControlPresetScreen(width: 844, height: 390, left: 47, right: 47, top: 0, bottom: 21)),
    ("6.9in phone", ControlPresetScreen(width: 956, height: 440, left: 62, right: 62, top: 0, bottom: 21)),
    ("4.7in phone", ControlPresetScreen(width: 667, height: 375)),
    ("insets unreported", ControlPresetScreen(width: 874, height: 402)),
    ("11in tablet", ControlPresetScreen(width: 1194, height: 834, top: 24, bottom: 20)),
    ("13in tablet", ControlPresetScreen(width: 1366, height: 1024, top: 24, bottom: 20)),
    ("mini tablet", ControlPresetScreen(width: 1133, height: 744, top: 24, bottom: 20)),
    ("phone, portrait", ControlPresetScreen(width: 402, height: 874, left: 0, right: 0, top: 62, bottom: 34)),
    // iPhone Duo (iPhone19,4), as held: inner 951x669 pt and outer 466x678 pt, both
    // with a 0,0,34,84 safe area (status bar and bars in an 84 pt right-hand column).
    ("Duo inner", ControlPresetScreen(width: 951, height: 669, right: 84, top: 0, bottom: 34)),
    ("Duo outer", ControlPresetScreen(width: 466, height: 678, right: 84, top: 0, bottom: 34)),
]
let expected = ["LS", "RS", "D↑", "D↓", "D←", "D→", "A", "B", "X", "Y",
                "LB", "RB", "LT", "RT", "View", "Menu", "L3", "R3"]
func find(_ cs: [TouchControl], _ name: String) -> TouchControl { cs.first { $0.action == .pad(name) }! }

// --- Built-in controller layout: complete, mapped, on screen, non-overlapping.
for (label, screen) in screens {
    let s = screen.landscape
    let cs = ControlPresetLayout.xbox(for: screen)
    let names = cs.compactMap { $0.action.padName }
    require(cs.count == expected.count && expected.allSatisfy { n in names.filter { $0 == n }.count == 1 },
            "\(label): sticks, D-pad, ABXY, bumpers, triggers, View/Menu, L3/R3 once each")
    require(names.allSatisfy(TouchPadAction.supported), "\(label): every control is a supported XInput mapping")
    require(cs.allSatisfy { $0.scale >= 0.5 && $0.scale <= 3.0 }, "\(label): scales inside the pinch clamp")
    require(cs.allSatisfy { $0.nx >= 0.03 && $0.nx <= 0.97 && $0.ny >= 0.03 && $0.ny <= 0.97 },
            "\(label): positions inside the editor's drag clamp")
    let m = ControlPresetLayout.margins(s)
    let safe = CGRect(x: m.left, y: m.top, width: s.width - m.left - m.right, height: s.height - m.top - m.bottom)
    let boxes = cs.map { ControlPresetLayout.box($0, screen: s) }
    require(boxes.allSatisfy { safe.contains($0) }, "\(label): every control inside the safe area")
    var overlaps: [String] = []
    for i in cs.indices { for j in cs.indices where j > i {
        let a = boxes[i], b = boxes[j]
        // Round controls (a square box) are compared as circles, so the face
        // diamond's diagonal neighbours may share box corners; anything else
        // (wide shoulders, Start/Select pills) as its drawn box. 2 pt gap.
        let dx = a.midX - b.midX, dy = a.midY - b.midY
        let round = abs(a.width - a.height) < 1e-9 && abs(b.width - b.height) < 1e-9
        if round ? (dx * dx + dy * dy).squareRoot() < a.width / 2 + b.width / 2 + 2
                 : a.insetBy(dx: -1, dy: -1).intersects(b) {
            overlaps.append("\(cs[i].action.label)/\(cs[j].action.label)")
        }
    } }
    require(overlaps.isEmpty, "\(label): no two controls overlap \(overlaps)")
    let bar = ControlPresetLayout.topBarRect(s)
    require(!boxes.contains { $0.intersects(bar) }, "\(label): the overlay's top buttons stay free")
    let l = find(cs, "LS"), r = find(cs, "RS"), up = find(cs, "D↑"), down = find(cs, "D↓")
    let left = find(cs, "D←"), right = find(cs, "D→")
    let a = find(cs, "A"), b = find(cs, "B"), x = find(cs, "X"), y = find(cs, "Y")
    let lt = find(cs, "LT"), lb = find(cs, "LB"), rt = find(cs, "RT"), rb = find(cs, "RB")
    let view = find(cs, "View"), menu = find(cs, "Menu")
    require(l.nx < 0.3 && l.ny > 0.6 && r.nx > 0.7 && r.ny > 0.6, "\(label): sticks in the bottom corners")
    require(down.ny < l.ny && up.ny < down.ny && left.nx < up.nx && up.nx < right.nx && abs(up.nx - down.nx) < 1e-9,
            "\(label): D-pad cross above the left stick")
    require(y.ny < x.ny && x.ny == b.ny && b.ny < a.ny && x.nx < y.nx && y.nx < b.nx && abs(y.nx - a.nx) < 1e-9
            && a.ny < r.ny && a.nx > 0.5, "\(label): Y top, X left, B right, A bottom, above the right stick")
    require(lt.ny < 0.2 && abs(lt.nx - lb.nx) < 1e-9 && lt.ny < lb.ny && lb.nx < 0.5
            && abs(rt.nx - rb.nx) < 1e-9 && rt.ny < rb.ny && rb.nx > 0.5,
            "\(label): shoulder columns in the top corners, triggers above bumpers")
    require(view.nx < 0.5 && menu.nx > 0.5 && abs(view.ny - menu.ny) < 1e-9, "\(label): View left of Menu, centre")
}
let ids = Set(ControlPresetLayout.xbox(for: .referencePhone).map { $0.id })
require(ids.count == expected.count, "built-in controls have distinct ids")

// --- The Xbox controller preset as data: what a user is offered and what each button does.
let builtIn = ControlPresetStore.builtIns
require(builtIn.count == 2 && builtIn[0].id == ControlPresetLayout.xboxID && builtIn[0].name == "Xbox controller"
        && builtIn[1].id == ControlPresetLayout.wasdID,
        "two built-ins: \"Xbox controller\" first, then the WASD keyboard (touch-layout-copy-rename)")
require(builtIn[0].controls.count == 18 && Set(builtIn[0].controls.compactMap { $0.action.padName }) == Set(expected),
        "the built-in binds the 18 controller inputs, none twice")
require(builtIn[0].controls.allSatisfy { c in
            guard let n = c.action.padName else { return false }
            return TouchPadAction.sample(n, x: 1, y: 1) != GamepadSample()
        }, "every built-in binding produces a non-neutral XInput sample when pressed or deflected")
require(ControlPresetStore().preset(ControlPresetLayout.xboxID)?.name == "Xbox controller"
        && ControlPresetStore(user: []).all.first?.id == ControlPresetLayout.xboxID,
        "a store with no user layouts still offers the built-in first")
let one = ControlPresetStore(user: [ControlPreset(id: "u", name: "Mine", controls: [])])
require(one.resolvedID(ControlPresetLayout.xboxID) == ControlPresetLayout.xboxID && one.resolvedID("u") == "u",
        "a game's remembered built-in or custom layout resolves")
require(one.resolvedID("gone") == nil && one.resolvedID(nil) == nil, "a deleted or absent layout resolves to none")

// --- The key sticks carry a glyph that tells them apart; nothing else does.
require(ControlAction.joystickWASD.stickGlyph == "keyboard", "the WASD stick's glyph is the keyboard")
require(ControlAction.joystickArrows.stickGlyph == "arrow.up.and.down.and.arrow.left.and.right",
        "the arrow-key stick's glyph is the arrows")
require(ControlAction.joystickWASD.stickGlyph != ControlAction.joystickArrows.stickGlyph, "WASD and Arrows differ")
let plain: [ControlAction] = [.none, .mouseLeft, .mouseRight, .keyboardToggle, .key(0x20), .pad("LS"), .pad("RS"), .pad("A")]
require(plain.allSatisfy { $0.stickGlyph == nil }, "no other control (nor the controller sticks) has a stick glyph")
require(ControlAction.joystickWASD.stickKeys == [0x57, 0x44, 0x53, 0x41]
        && ControlAction.joystickArrows.stickKeys == [0x26, 0x27, 0x28, 0x25], "the glyph does not change the keys a stick posts")

// --- Encode / decode round trip.
var store = ControlPresetStore()
var custom = TouchControl()
custom.nx = 0.2; custom.ny = 0.7; custom.scale = 1.4; custom.action = .key(0x20)
var stick = TouchControl(); stick.action = .pad("LS")
let layout = [custom, stick] + ControlPresetLayout.xbox(for: .referencePhone)
var n = 0
let fixedID: () -> String = { n += 1; return "user-\(n)" }
require(store.save(name: "  Racing  ", controls: layout, newID: fixedID) == .created("user-1"), "save creates")
require(store.save(name: "Shooter", controls: [custom], newID: fixedID) == .created("user-2"), "second layout")
require(store.preset("user-1")?.name == "Racing", "names are trimmed")
let data = try! store.encoded()
let back = try! ControlPresetStore.decoded(data)
require(back == store && back.user.count == 2, "user layouts round-trip through JSON")
require(back.preset("user-1")?.controls == layout, "keyboard and controller actions survive")
let text = String(decoding: data, as: UTF8.self)
require(!text.contains(ControlPresetLayout.xboxID), "built-ins are never written to the file")
let future = #"{"version":2,"presets":[]}"#
require((try? ControlPresetStore.decoded(Data(future.utf8))) == nil, "a newer file version is refused, not misread")
let smuggled = try! ControlPresetStore.decoded(Data(#"{"version":1,"presets":[{"id":"builtin.xbox","name":"X","controls":[]}]}"#.utf8))
require(smuggled.user.isEmpty && smuggled.preset(ControlPresetLayout.xboxID)?.controls.count == expected.count,
        "a file entry cannot shadow a built-in")
let saved = #"{"version":1,"presets":[{"id":"p","name":"Old","controls":[{"id":"6F1B5E2A-1C1D-4B7E-9C84-0A0B0C0D0E0F","nx":0.5,"ny":0.5,"scale":1,"action":{"pad":{"_0":"A"}}}]}]}"#
require((try? ControlPresetStore.decoded(Data(saved.utf8)))?.preset("p")?.controls.first?.action == .pad("A"),
        "a stored controller mapping decodes by name")

// --- Built-ins are read-only; naming.
let xbox = ControlPresetLayout.xboxID
require(ControlPresetStore.isBuiltIn(xbox) && store.all.first?.id == xbox, "the controller layout is built in and listed first")
require(!store.delete(id: xbox) && !store.overwrite(id: xbox, controls: []), "built-in not deletable or writable")
require(store.save(name: "xbox CONTROLLER ", controls: [], newID: fixedID) == .refusedBuiltIn, "a built-in's name is refused")
require(store.save(name: "   ", controls: [], newID: fixedID) == .refusedEmpty, "an empty name is refused")
require(store.save(name: "racing", controls: [custom], newID: fixedID) == .replaced("user-1")
        && store.preset("user-1")?.controls == [custom], "saving under a user layout's name replaces it")
require(store.overwrite(id: "user-2", controls: layout) && store.preset("user-2")?.controls == layout, "overwrite a user layout")
require(store.nextCustomName() == "Custom Layout 1", "first custom name")
_ = store.save(name: "Custom Layout 1", controls: [], newID: fixedID)
_ = store.save(name: "custom layout 3", controls: [], newID: fixedID)
require(store.nextCustomName() == "Custom Layout 2", "the lowest free number, case-insensitive")
_ = store.save(name: "Custom Layout 2", controls: [], newID: fixedID)
require(store.nextCustomName() == "Custom Layout 4", "numbers already taken are skipped")
require(store.delete(id: "user-2") && store.preset("user-2") == nil && !store.delete(id: "user-2"), "delete once")
require(ControlPresetStore.clean(String(repeating: "x", count: 99)).count == ControlPresetStore.maxNameLength, "names are capped")

// --- What loading puts on screen.
var wild = TouchControl(); wild.nx = -1; wild.ny = 5; wild.scale = 9; wild.action = .pad("A")
let loaded = ControlPresetStore.layout(of: ControlPreset(id: "w", name: "W", controls: [wild, wild]), screen: nil)
require(loaded.count == 2 && loaded[0].id != loaded[1].id && loaded[0].id != wild.id, "fresh ids on every load")
require(loaded[0].nx == 0.03 && loaded[0].ny == 0.97 && loaded[0].scale == 3.0, "positions and scale clamped")
let tablet = ControlPresetScreen(width: 1194, height: 834, top: 24, bottom: 20)
let fitted = ControlPresetStore.layout(of: ControlPresetStore.builtIns[0], screen: tablet)
require(fitted.map { $0.action } == ControlPresetLayout.xbox(for: tablet).map { $0.action }
        && fitted.map { $0.scale } == ControlPresetLayout.xbox(for: tablet).map { $0.scale },
        "a built-in is laid out again for the screen it is loaded on")

// --- Gesture zones ride with a layout and survive the file.
var zs = ControlPresetStore()
var zone = GestureZone(); zone.kind = .swipe; zone.x = 0.9; zone.w = 0.5
guard case .created(let zid) = zs.save(name: "Zoned", controls: [], zones: [zone]) else { fatalError() }
let reread = try! ControlPresetStore.decoded(try! zs.encoded())
let loadedZones = ControlPresetStore.zones(of: reread.preset(zid)!)
require(loadedZones.count == 1 && loadedZones[0].kind == .swipe, "a layout's zones survive saving and loading")
require(loadedZones[0].id != zone.id, "loaded zones get fresh ids")
require(loadedZones[0].x + loadedZones[0].w <= 1, "a loaded zone stays on screen")
let old = try! JSONDecoder().decode(ControlPreset.self, from: Data(#"{"id":"a","name":"Old","controls":[]}"#.utf8))
require(old.zones == nil && ControlPresetStore.zones(of: old).isEmpty, "layouts saved before zones still load")

__EDITOR_SIZE_TESTS__

if failures > 0 { print("\(failures) FAILED"); exit(1) }
print("PASS: built-in controller layout, layout store, naming and loading")
'''

# Compile the production editor callbacks against small state fixtures.
def function(source, start):
    i = source.index(start); b = source.index('{', i); depth = 1; k = b + 1
    while depth:
        depth += (source[k] == '{') - (source[k] == '}'); k += 1
    return source[i:k]


panel = content[content.index('struct MappingPanel: View {'):]
setter = panel.split('set: { value in', 1)[1].split('}), in:', 1)[0]
dismiss = function(content, 'private func dismissSelection()').split('{', 1)[1][:-1]
sizes = '\n'.join(function(content, signature) for signature in ('static func diameter(', 'static func size('))
canvas = function(content, 'private func editorCanvas(')
zones_src = (app / 'GestureZones.swift').read_text()
single_geometry = ('enum MappingPanel {\n    static let higEnabled = true\n    struct Placement { var center: CGPoint; var size: CGSize }\n'
                  + function(content, 'static func frame(control: TouchControl, screen: CGSize) -> CGRect {') + '\n'
                  + function(content, 'static func placement(control: TouchControl, screen: CGSize) -> Placement {')
                  + '\n}\n')
panel_geometry = ('enum GestureZonePanel {\n'
                  + function(zones_src, 'private static func centerX(zone: GestureZone, screen: CGSize) -> CGFloat {') + '\n'
                  + function(zones_src, 'static func column(zone: GestureZone, screen: CGSize) -> CGRect {') + '\n}\n')
group_geometry = ('enum GroupMappingPanel {\n'
                  + function(content[content.index('struct GroupMappingPanel: View'):], 'static func frame(screen: CGSize, controls: [TouchControl], editor: TouchControlEditState,')
                  + '\n}\n')
group_panel = function(content, 'struct GroupMappingPanel: View {')
tracking_callback = function(group_panel, 'private func sliderTrackingChanged(_ tracking: Bool)')
size_slider = function(content, 'private struct ControlEditorSizeSlider: UIViewRepresentable {')
native_slider = function(size_slider, 'final class TrackingSlider: UISlider {')
slider_teardown = function(size_slider, 'static func dismantleUIView(').split('{', 1)[1][:-1]
assert 'ControlEditorSizeSlider(value:' in group_panel
assert '@GestureState' not in group_panel and '.simultaneousGesture' not in group_panel
assert 'onEditingChanged: sliderTrackingChanged' in group_panel
assert 'slider.trackingChanged = onEditingChanged' in size_slider
assert 'if !slider.isTracking { slider.value = Float(value) }' in size_slider
assert 'slider.isEnabled = isEnabled' in size_slider
assert '#selector(Coordinator.changed(_:)), for: .valueChanged' in size_slider
editor_tests = r'''
final class EditorControls {
    static let shared = EditorControls()
    static let baseDiameter: CGFloat = 64
    var sizeScale = 1.0
    var controls: [TouchControl] = []
    var selected: UUID? = UUID()
    var editor = TouchControlEditState()
    var editing = true
    func index(of id: UUID?) -> Int? { controls.firstIndex { $0.id == id } }
''' + sizes + r'''
}
final class EditorZones {
    static var enabled = true
    var selected: UUID? = UUID()
    var zones: [GestureZone] = []
    func index(of id: UUID?) -> Int? { zones.firstIndex { $0.id == id } }
}
func setSize(_ control: TouchControl, _ value: Double, _ m: EditorControls) {
''' + setter + r'''
}
func dismissPanel(_ m: EditorControls, _ zones: EditorZones) {
''' + dismiss + r'''
}
let editor = EditorControls()
var first = TouchControl(), second = TouchControl()
editor.controls = [first, second]
setSize(first, 3.0, editor)
require(editor.controls[0].scale == 3 && editor.controls[1].scale == 1, "size slider changes only its selected control")
editor.controls[0].locked = true
setSize(first, 0.5, editor)
require(editor.controls[0].scale == 3, "size slider honours the current lock even with an older view value")
setSize(TouchControl(), 0.5, editor)
require(editor.controls.count == 2 && editor.controls[0].scale == 3, "a removed slider target is ignored")
editor.controls[0].locked = nil
setSize(first, 0.5, editor)
let resized = try! JSONDecoder().decode([TouchControl].self, from: JSONEncoder().encode(editor.controls))
require(resized[0].scale == 0.5 && resized[1].scale == 1, "slider sizes survive the controls file format")
let editorZones = EditorZones(), beforeDismiss = editor.controls
dismissPanel(editor, editorZones)
require(editor.selected == nil && editorZones.selected == nil && editor.editing,
        "an outside tap dismisses either panel and keeps edit mode")
require(editor.controls == beforeDismiss, "dismissing the panel preserves control edits")

let panelScreens = [CGSize(width: 568, height: 320), CGSize(width: 800, height: 400),
                    CGSize(width: 926, height: 428), CGSize(width: 1024, height: 768),
                    CGSize(width: 393, height: 852), CGSize(width: 40, height: 40), .zero]
for screen in panelScreens {
    let left = ControlEditorPanelLayout.single(screen: screen, controlX: screen.width * 0.2, height: 300)
    let right = ControlEditorPanelLayout.single(screen: screen, controlX: screen.width * 0.8, height: 300)
    require(left.minX >= screen.width / 2 && right.maxX <= screen.width / 2,
            "single panel stays on the opposite half: \(screen)")
    require(left.minY >= 0 && left.maxY <= screen.height && right.minX >= 0 && left.maxX <= screen.width,
            "fixed panel fits the available screen: \(screen)")
    require(left == ControlEditorPanelLayout.single(screen: screen, controlX: screen.width * 0.49, height: 300),
            "movement within one half does not move the panel: \(screen)")
}
let panelScreen = CGSize(width: 800, height: 400)
let justLeft = ControlEditorPanelLayout.single(screen: panelScreen, controlX: 399.9, height: 300)
let justRight = ControlEditorPanelLayout.single(screen: panelScreen, controlX: 400, height: 300)
require(justLeft.minX > justRight.maxX && justLeft.minY == justRight.minY && justLeft.size == justRight.size,
        "crossing the midpoint changes only the fixed side")
let topLeft = CGRect(x: 20, y: 90, width: 70, height: 60)
let topRight = CGRect(x: 700, y: 90, width: 70, height: 60)
let bottomLeft = CGRect(x: 20, y: 300, width: 70, height: 60)
let bottomRight = CGRect(x: 700, y: 300, width: 70, height: 60)
let openBottom = ControlEditorPanelLayout.group(screen: panelScreen, controls: [topLeft, topRight], dragged: nil)
require(openBottom.minY > topLeft.maxY && openBottom.intersection(topRight).isNull,
        "a group spanning both sides uses a clear fixed corner")
let clearLeft = ControlEditorPanelLayout.group(screen: panelScreen,
    controls: [bottomLeft, topRight, bottomRight], dragged: nil)
require(clearLeft.maxX <= 400 && clearLeft.maxY < bottomLeft.minY,
        "group placement compares both sides when one side is obstructed")
let draggedLeft = ControlEditorPanelLayout.group(screen: panelScreen,
    controls: [bottomLeft, topRight, bottomRight], dragged: bottomLeft)
require(draggedLeft.minX >= 400, "a dragged group member keeps the panel on its opposite half")
let draggedRight = ControlEditorPanelLayout.group(screen: panelScreen,
    controls: [bottomLeft, topRight, bottomRight], dragged: topRight)
require(draggedRight.maxX <= 400, "dragging across the midpoint switches the group panel's side")
let sameSide = ControlEditorPanelLayout.group(screen: panelScreen, controls: [topRight, bottomRight], dragged: nil)
require(sameSide.minX == 8 && sameSide.minY == 78, "a group on one half uses a stationary opposite panel")
var tracking = TouchControlEditState()
tracking.beginDrag(first.id, controls: [first, second])
require(tracking.draggedControlID == first.id, "placement can observe the drag without owning gesture state")
tracking.endDrag(first.id, moved: true, controls: [first, second])
require(tracking.draggedControlID == nil, "the placement focus ends with the actual drag")
tracking.setPanelResizing(true, controls: [first, second])
tracking.setPanelResizing(true, controls: resized)
require(tracking.panelResizeControls == [first, second], "slider tracking retains its original placement geometry")
tracking.setPanelResizing(false, controls: resized)
require(tracking.panelResizeControls == nil, "ending a slider releases its placement geometry")
tracking.setPanelResizing(true, controls: [first, second])
tracking.cancelGestures()
require(tracking.panelResizeControls == nil, "interruption releases the panel placement snapshot")
''' + single_geometry + group_geometry + r'''
var singleControl = TouchControl(); singleControl.nx = 0.2
let singleFrame = MappingPanel.frame(control: singleControl, screen: panelScreen)
require(singleFrame == ControlEditorPanelLayout.single(screen: panelScreen, controlX: 160, height: 300),
        "the production single-panel frame calls the fixed placement")
singleControl.nx = 0.8
let oppositeFrame = MappingPanel.frame(control: singleControl, screen: panelScreen)
require(oppositeFrame.maxX <= 400 && oppositeFrame.size == singleFrame.size,
        "the production single-panel frame follows a midpoint crossing")
var groupLeft = TouchControl(), groupRight = TouchControl()
groupLeft.nx = 0.15; groupLeft.ny = 0.625
groupRight.nx = 0.85; groupRight.ny = 0.35
let groupEditor = EditorControls()
func sliderTrackingChanged(_ tracking: Bool) {
    let m = groupEditor
''' + tracking_callback.split('{', 1)[1][:-1] + r'''
}
groupEditor.controls = [groupLeft, groupRight]
groupEditor.editor.select([groupLeft.id, groupRight.id], controls: groupEditor.controls)
let groupFrame = GroupMappingPanel.frame(screen: panelScreen, controls: groupEditor.controls,
    editor: groupEditor.editor, sizeScale: groupEditor.sizeScale)
sliderTrackingChanged(true)
groupEditor.controls[0].scale = 3; groupEditor.controls[1].scale = 3
require(GroupMappingPanel.frame(screen: panelScreen, controls: groupEditor.controls,
    editor: groupEditor.editor, sizeScale: groupEditor.sizeScale) == groupFrame,
        "the actual group panel stays fixed while its slider changes sizes")
// Native cancellation/teardown calls this callback without changing selection.
sliderTrackingChanged(false)
require(GroupMappingPanel.frame(screen: panelScreen, controls: groupEditor.controls,
    editor: groupEditor.editor, sizeScale: groupEditor.sizeScale) != groupFrame,
        "ending tracking releases slider placement without changing selection")
require(groupEditor.editor.selection == [groupLeft.id, groupRight.id],
        "slider cancellation keeps the edited group selected")
sliderTrackingChanged(true)
sliderTrackingChanged(false)
require(groupEditor.editor.panelResizeControls == nil,
        "normal and repeated slider releases are safe")
// Compile the production UISlider subclass against a lifecycle test double.
// This checks event ordering, not UIKit gesture recognition: a real App build
// and physical held-contact tests remain independent required gates.
class UITouch {}
class UIEvent {}
class UISlider {
    var acceptsTouch = true
    var onBegin: (() -> Void)?
    var onEnd: (() -> Void)?
    var onCancel: (() -> Void)?
    func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        onBegin?(); return acceptsTouch
    }
    func endTracking(_ touch: UITouch?, with event: UIEvent?) { onEnd?() }
    func cancelTracking(with event: UIEvent?) { onCancel?() }
}
''' + native_slider + r'''
func dismantleSlider(_ slider: TrackingSlider) {
''' + slider_teardown + r'''
}
func currentGroupFrame() -> CGRect {
    GroupMappingPanel.frame(screen: panelScreen, controls: groupEditor.controls,
        editor: groupEditor.editor, sizeScale: groupEditor.sizeScale)
}
let slider = TrackingSlider(), touch = UITouch()
var lifecycle: [Bool] = []
slider.trackingChanged = { on in lifecycle.append(on); sliderTrackingChanged(on) }
groupEditor.controls = [groupLeft, groupRight]
let beforeTracking = currentGroupFrame()
slider.onBegin = {
    require(groupEditor.editor.panelResizeControls != nil,
            "native tracking freezes before the first UISlider value update")
    groupEditor.controls[0].scale = 3; groupEditor.controls[1].scale = 3
    require(currentGroupFrame() == beforeTracking,
            "initial UISlider value update cannot move the panel")
}
require(slider.beginTracking(touch, with: nil), "native slider accepts tracking")
for scale in [2.0, 2.5, 3.0] {
    groupEditor.controls[0].scale = scale; groupEditor.controls[1].scale = scale
    require(currentGroupFrame() == beforeTracking,
            "native tracking stays frozen through continuous value updates")
}
slider.onEnd = {
    require(groupEditor.editor.panelResizeControls != nil,
            "the final UISlider value update happens before releasing placement")
}
slider.endTracking(touch, with: nil)
require(currentGroupFrame() != beforeTracking && groupEditor.editor.panelResizeControls == nil,
        "native release reevaluates the panel corner")
require(lifecycle == [true, false], "native tracking emits one balanced begin/end pair")
require(groupEditor.editor.selection == [groupLeft.id, groupRight.id],
        "native slider release retains the group selection")
slider.onEnd = nil
slider.endTracking(nil, with: nil)
dismantleSlider(slider)
require(lifecycle == [true, false], "repeated end and teardown do not release another edit")

// Interrupted contacts, rejected touches and removal release the same snapshot.
slider.onBegin = nil
require(slider.beginTracking(touch, with: nil), "a second touch starts normally")
slider.onCancel = {
    require(groupEditor.editor.panelResizeControls != nil,
            "native cancellation still owns the current placement")
}
slider.cancelTracking(with: nil)
require(groupEditor.editor.panelResizeControls == nil,
        "native cancellation releases placement")
slider.acceptsTouch = false
require(!slider.beginTracking(touch, with: nil) && groupEditor.editor.panelResizeControls == nil,
        "a rejected native touch releases its initial snapshot")
slider.acceptsTouch = true
require(slider.beginTracking(touch, with: nil), "tracking can resume after cancellation")
dismantleSlider(slider)
require(groupEditor.editor.panelResizeControls == nil && lifecycle == [true, false, true, false, true, false, true, false],
        "removing the native slider ends tracking exactly once")
require(groupEditor.editor.selection == [groupLeft.id, groupRight.id],
        "native cancellation and teardown retain the selection")

groupEditor.editor.beginDrag(groupLeft.id, controls: groupEditor.controls)
require(GroupMappingPanel.frame(screen: panelScreen, controls: groupEditor.controls,
    editor: groupEditor.editor, sizeScale: groupEditor.sizeScale).minX >= 400,
        "the production panel reads the actively dragged group member")
groupEditor.controls[0].nx = 0.6
require(GroupMappingPanel.frame(screen: panelScreen, controls: groupEditor.controls,
    editor: groupEditor.editor, sizeScale: groupEditor.sizeScale).maxX <= 400
    && groupEditor.editor.selection == [groupLeft.id, groupRight.id],
        "crossing the midpoint repositions the panel without replacing selection")
#if canImport(SwiftUI)
typealias TouchControlsModel = EditorControls
typealias GestureZonesModel = EditorZones
let m = editor, zones = editorZones
''' + panel_geometry + canvas + r'''
let canvasScreen = CGSize(width: 800, height: 400)
var canvasControl = TouchControl()
editor.controls = [canvasControl]
var ringZone = GestureZone(); ringZone.setRing(true, screen: CGSize(width: 874, height: 402))
ringZone.ring![1].with = .key(0x12)
require(ringZone.kind == .swipe && ringZone.swipe.isEmpty && !ringZone.feedsPad && ringZone.w < 0.1, "a radial menu is a small zone older versions read as an empty swipe")
require((try? JSONDecoder().decode(GestureZone.self, from: JSONEncoder().encode(ringZone))) == ringZone, "a radial menu is saved with its layout")
ringZone.ring![0] = RingSlot(action: .pad("A")); require(ringZone.feedsPad, "a controller slot connects the touch controller")
ringZone.setRing(false, kind: .stick, screen: CGSize(width: 874, height: 402))
require(ringZone.ring == nil && ringZone.kind == .stick && ringZone.swipe == GestureZone().swipe && ringZone.x + ringZone.w <= 1, "and back to a stick")
var canvasZone = GestureZone(); canvasZone.x = 0.4; canvasZone.w = 0.4
editorZones.zones = [canvasZone]
let area = editorCanvas(canvasScreen, top: 0)
require(!area.contains(CGPoint(x: 400, y: 200)), "a control overlapping a zone is excluded from canvas taps")
require(!area.contains(CGPoint(x: 600, y: 300)), "zone taps stay with the zone editor")
require(area.contains(CGPoint(x: 720, y: 380)), "empty space takes dismissal taps")
EditorZones.enabled = false
require(editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: 600, y: 300)), "disabled zones do not block dismissal")
EditorZones.enabled = true; editorZones.zones = []
require(editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: 490, y: 200)), "canvas starts beyond a normal-size control")
editor.controls[0].scale = 3
require(!editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: 490, y: 200)), "the tap exclusion follows a resized control")
editor.controls[0].action = .pad("RT"); editor.controls[0].scale = 1
require(!editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: 445, y: 200)), "wide shoulder controls keep their full touch region")
editor.controls = []; editor.selected = nil; editorZones.selected = nil
require(!editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: 400, y: 30)), "the top bar's taps never reach the dismissal")
require(!editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: 10, y: 60)), "the top bar strip spans the screen")
require(editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: 400, y: 80)), "below the top bar dismisses")
var panelControl = TouchControl(); panelControl.nx = 0.2; panelControl.ny = 0.2
editor.controls = [panelControl]; editor.selected = panelControl.id
let panelFrame = MappingPanel.frame(control: panelControl, screen: canvasScreen)
require(!editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: panelFrame.midX, y: panelFrame.midY)), "an open control panel's taps stay with the panel")
require(!editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: panelFrame.minX + 2, y: panelFrame.maxY - 2)), "the panel's corner stays with the panel")
require(editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: 790, y: 390)), "outside the panel still dismisses")
editor.selected = nil
require(editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: panelFrame.midX, y: panelFrame.midY)), "a closed panel does not block dismissal")
editor.controls = [groupLeft, groupRight]
editor.editor.select([groupLeft.id, groupRight.id], controls: editor.controls)
let canvasGroupFrame = GroupMappingPanel.frame(screen: canvasScreen, controls: editor.controls,
    editor: editor.editor, sizeScale: editor.sizeScale)
require(!editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: canvasGroupFrame.midX, y: canvasGroupFrame.midY)),
        "the group panel and canvas use the same corner")
editor.editor.select([], controls: editor.controls)
editor.controls = []
var panelZone = GestureZone(); panelZone.x = 0.0; panelZone.w = 0.2
editorZones.zones = [panelZone]; editorZones.selected = panelZone.id
let column = GestureZonePanel.column(zone: panelZone, screen: canvasScreen)
require(column.minX > 400, "a zone on the left gets its panel on the right")
require(!editorCanvas(canvasScreen, top: 0).contains(CGPoint(x: column.midX, y: 200)), "an open zone panel's taps stay with the panel")
#endif
'''
tests = tests.replace('__EDITOR_SIZE_TESTS__', editor_tests)

with tempfile.TemporaryDirectory(prefix='madeira-presets-') as tmp:
    src, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    # CoreGraphics where it exists: on macOS, Foundation alone no longer gives CGRect
    # its members (midX, width, ...); Linux's Foundation still does.
    header = 'import Foundation\n#if canImport(CoreGraphics)\nimport CoreGraphics\n#endif\n#if canImport(SwiftUI)\nimport SwiftUI\n#endif\n'
    # 0.2.101: stick-threshold's switch lives on the UIKit zone view, which the host does not compile
    header += 'enum GestureZoneView { static var thresholdEnabled: Bool { true } }\n'
    src.write_text(header + actions + pure_touch + pure + (app / 'TouchControlEditing.swift').read_text() + tests)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(app / 'ControlEditorPanelLayout.swift'), str(src), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
    # Prove that the real callback fixture detects a missing release, rather than
    # passing because the same corner happens to remain appropriate after resize.
    callback = 'm.editor.setPanelResizing(tracking, controls: m.controls)'
    original = src.read_text()
    assert original.count(callback) == 1
    src.write_text(original.replace(callback,
        'if tracking { m.editor.setPanelResizing(true, controls: m.controls) }'))
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(app / 'ControlEditorPanelLayout.swift'), str(src), '-o', str(exe)], check=True)
    missing_release = subprocess.run([str(exe)], capture_output=True, text=True)
    assert missing_release.returncode != 0 and (
        "FAIL: ending tracking releases slider placement without changing selection"
        in missing_release.stdout), 'the missing-release negative control must reject stale placement'
    print('PASS: missing slider-release negative control')
    # The old host fixture could not detect an early SwiftUI gesture reset.
    # Mutate the real native lifecycle methods to prove the new gates catch it.
    for name, old, new, failure in (
        ('missing native freeze', 'trackingChanged?(true)', '// no freeze',
         'native tracking freezes before the first UISlider value update'),
        ('early native release', 'return accepted', 'finishTracking(); return accepted',
         'native tracking stays frozen through continuous value updates'),
        ('missing native end', 'super.endTracking(touch, with: event)\n            finishTracking()',
         'super.endTracking(touch, with: event)', 'native release reevaluates the panel corner'),
        ('missing native cancellation', 'super.cancelTracking(with: event)\n            finishTracking()',
         'super.cancelTracking(with: event)', 'native cancellation releases placement'),
    ):
        assert original.count(old) == 1, name
        src.write_text(original.replace(old, new))
        subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(app / 'ControlEditorPanelLayout.swift'), str(src), '-o', str(exe)], check=True)
        rejected = subprocess.run([str(exe)], capture_output=True, text=True)
        assert rejected.returncode != 0 and 'FAIL: ' + failure in rejected.stdout, name
    print('PASS: native slider freeze/order/cancellation negative controls')

# ---------------------------------------------------------------- Part B
gamepad = (app / 'GamepadInput.swift').read_text()
for flag, where in (('MADEIRA_CONTROL_PRESETS', presets), ('MADEIRA_CONTROLS_EDITOR_DONE', content)):
    assert f'.flag("{flag}")' in where, flag + ' is a kill switch'
# Defaults an existing user would notice are opt-in: the built-in is never applied
# automatically and player 1 is not reserved unless the switch is set to 1.
assert '.optIn("MADEIRA_CONTROLS_XBOX_DEFAULT")' in presets and '.flag("MADEIRA_CONTROLS_XBOX_DEFAULT")' not in presets, 'MADEIRA_CONTROLS_XBOX_DEFAULT is opt-in'
# early-pad-default (Nov 19): MADEIRA_PAD_EARLY_SLOT is ON by default for a pad that is already paired when the game starts;
# env.MADEIRA_PAD_EARLY_SLOT = 0 turns it off. A game folder's value wins, then madeira.cfg, then the process environment.
assert 'MadeiraConfig.gameValue("env.MADEIRA_PAD_EARLY_SLOT")' in gamepad and 'MadeiraConfig.get("env.MADEIRA_PAD_EARLY_SLOT")' in gamepad \
    and 'environment["MADEIRA_PAD_EARLY_SLOT"]' in gamepad and 'env.MADEIRA_PAD_EARLY_SLOT = 0 turns this off' in gamepad, 'MADEIRA_PAD_EARLY_SLOT is default-on with a 0 off switch'
assert '!= "0"' in function(gamepad, 'static func flag('), 'only "0" disables'
assert '== "1"' in function(gamepad, 'static func optIn('), 'only "1" enables'
assert 'Self.xboxDefault' in function(presets, 'var defaultPending: Bool {'), 'the automatic built-in needs the opt-in'

model = content[content.index('final class TouchControlsModel'):content.index('/// Click-through EXCEPT')]
assert 'ControlPresetsModel.shared.editingEnded(baseline: editBaseline, zoneBaseline: editZoneBaseline)' in model
assert 'needsDefaultLayout = !FileManager.default.fileExists(atPath: Self.url.path)' in model, 'default only without a file'
assert 'var layout: String?' in model, 'older controls files still decode'
ended = function(presets, 'func editingEnded(baseline: [TouchControl], zoneBaseline: [GestureZone]) {')
assert ended.index('guard Self.enabled else { return }') < ended.index('s.overwrite(id: id'), 'write-back is switchable'
default = function(presets, 'func applyDefaultIfNeeded(screen: ControlPresetScreen) {')
assert 'm.controls.isEmpty' in default and 'm.needsDefaultLayout = false' in default, 'applied once, never over controls'
assert 'Self.touchPad' in function(presets, 'var defaultPending: Bool {'), 'no controller default without touch XInput'
overlay = function(content, 'struct TouchControlsOverlay: View {')
assert overlay.index('Color.clear.contentShape(editorCanvas(geo.size, top: geo.safeAreaInsets.top))') < overlay.index('GestureZonesLayer('), 'dismissal stays behind editable controls'
mapping_panel = function(content, 'struct MappingPanel: View {')
zone_panel = function((app / 'GestureZones.swift').read_text(), 'struct GestureZonePanel: View {')
for name, body in (('MappingPanel', mapping_panel), ('GestureZonePanel', zone_panel)):
    # iOS 26: a tap gesture on the panel took taps from its own buttons; the panel's
    # frame is left out of the dismissal area instead.
    assert '.onTapGesture { }' not in body, name + ' has no tap gesture over its buttons'
    # A measured frame published back into the model re-rendered the overlay from
    # inside its own layout, and the editor stopped taking taps (device test, Nov 6).
    assert 'onGeometryChange' not in body, name + ' publishes no measured frame'
assert 'Self.placement(control: control, screen: screen' in mapping_panel, 'the panel and the dismissal area share one placement'
assert 'Self.centerX(zone: zone, screen: screen)' in zone_panel, 'the zone panel and its column share one position'
assert 'editorPanelFrame' not in content, 'no measured panel frame in the model'
assert 'resizeDiameter' not in mapping_panel, 'panel anchoring does not follow a resized button'
project = (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text()
assert project.count('ControlEditorPanelLayout.swift in Sources') == 2, 'fixed placement is compiled into the app'
assert 'ControlPresetsModel.enabled && m.visible && !m.editing' in overlay, 'menu only while touch controls are shown'
assert 'if m.editing && Self.editorDone {' in overlay and 'Text("Done")' in overlay
assert 'TouchControlsOverlay.showsLayoutMenu(self) ? 3 : 2' in model, 'the menu button is hit-testable'
window = function(content, 'final class ControlsWindow: UIWindow {')
assert window.index('if m.editing {') < window.index('!hit.isDescendant(of: root)') \
    < window.index('guard m.hitsInteractive('), 'menu and dialog presentations take their touches in play mode'
reserve = function(gamepad, '@MainActor func reserveSessionSlot(touchControls: Bool) {')
assert reserve.index('if setting == "0" { return }') < reserve.index('touchState.reserved = true')   # early-pad-default: 0 is the off switch
run = function(content, 'private func runWineFullSequence(profile: LibraryEntry? = nil) {')
assert run.index('GamepadInput.shared.reserveSessionSlot(') < run.index('DispatchQueue.global'), 'reserved before Wine starts'

# The built-in reaches a library session: LibraryHUD replaces the overlay's top bar there, so the
# Session menu carries the same menu, and a game remembers the layout it was loaded from.
lib = (app / 'Library.swift').read_text()
hud = function(lib, 'struct LibraryHUD: View {')
# (session-menu-rows) The layout menu is a "Touch layout" card on the Session menu's main page, above FPS and Aspect.
main = function(hud, 'private var sessionMainScroll: some View {')
row = main.index('ControlLayoutMenu(style: .card')
assert 'if session && !m.editing { LibraryHUD() } else { topBar(top: geo.safeAreaInsets.top) }' in overlay, 'a session shows the HUD instead of the top bar'
assert 'ControlLayoutMenu' not in function(hud, '@ViewBuilder private var touchLookRows: some View {'), 'no longer on the Touch button look page'
assert main.index('LazyVGrid') < row < main.index('pickerBox("FPS limit")'), 'the card sits between the tiles and FPS / Aspect'
assert 'controls.visible && ControlPresetsModel.enabled' in main[row - 80:row], \
    'only while touch controls are on and MADEIRA_CONTROL_PRESETS is not 0'
assert 'model.saveCurrentProfile()' in main[row:row + 400], 'a chosen layout is saved to the game'
assert 'controls.editing = true' in main[row:row + 200], 'Edit this layout opens the editor like the Edit controls tile'
layout_menu = function(presets, 'struct ControlLayoutMenu: View {')
assert 'enum Style { case glass, row, card }' in layout_menu and 'LabeledContent("Controller layout")' in layout_menu
assert 'Button("Edit this layout"' in layout_menu and 'Text("Touch layout")' in layout_menu
assert 'ControlLayoutMenu()' in overlay, 'the overlay keeps its top-bar button, unchanged'
entry = function(lib, 'struct LibraryEntry: Codable, Identifiable {')
assert 'var controlLayout: String?' in entry, 'optional, so older library files decode'
model_lib = function(lib, 'final class LibraryModel: ObservableObject {')
begin = function(model_lib, 'func begin(_ entry: LibraryEntry')
assert 'store.resolvedID(entry.controlLayout)' in begin and 'savedLayout = controls.layoutID' in begin
assert begin.index('if let profile = entry.controls') < begin.index('resolvedID'), "the layout follows the game's own controls only"
assert 'entry.controlLayout = controls.layoutID' in function(model_lib, 'func saveCurrentProfile()')
fin = function(model_lib, 'private func finish()')
assert fin.index('saveCurrentProfile()') < fin.index('controls.layoutID = savedLayout'), 'the session restores the shared layout after saving'

# The WASD stick's centre glyph: drawn by the stick face, fed by the action.
face = function(content, 'struct JoystickFace: View {')
assert 'var glyph: String?' in face and 'Image(systemName: g)' in face, 'the stick face draws a glyph'
assert 'glyph: control.action.stickGlyph' in function(content, 'struct TouchControlButton: View {'), 'the overlay stick passes its glyph'
assert 'JoystickFace(held: s.held, dir: s.dir)' in content and 'JoystickFace(held: false, dir: -1)' in content, 'the portrait pad passes none, drawn as before'
assert '.opacity(glyph == nil || expanded ? 1 : 0)' in face, 'no glyph: the knob is always drawn'
print('PASS: switches (opt-in built-in default and session slot), edit write-back, layout menu, session-menu layout choice and stick glyph wiring')

# Slide between buttons: old entries default to on, both session menus use
# the same binding, and turning it off restores the original touch path.
slide = (app / 'TouchSlide.swift').read_text()
assert 'var touchSlide: Bool?' in entry and 'flag("MADEIRA_TOUCH_SLIDE", fallback: true)' in entry
assert 'controls.slideBetweenButtons = entry.slideBetweenButtons' in begin
assert 'entry.slideBetweenButtons = controls.slideBetweenButtons' in function(model_lib, 'func saveCurrentProfile()')
assert 'controls.slideBetweenButtons = savedSlide' in fin
assert 'TouchControlsHost.cancelSlides()' in fin and 'TouchControlsHost.cancelSlides()' in overlay
assert 'Toggle("Slide between buttons", isOn: $entry.slideBetweenButtons)' in lib
assert hud.count('Toggle("Slide between buttons", isOn: $controls.slideBetweenButtons)') == 2
assert 'guard model.slideBetweenButtons' in function(slide, 'func accepts(')
assert 'return super.hitTest(point, with: event)' in function(window, 'private func gameplayHit(')
assert 'for i in Array(presses.keys) { release(i) }' in function(slide, 'func reset()')
keys = (app / 'GameSetupShare.swift').read_text().split('static let controlKeys:', 1)[1].split('= [', 1)[1].split(']', 1)[0]
assert '"touchSlide"' in keys
print('PASS: touch slide settings, fallback and teardown wiring')

# A touch key or mouse button stays down for the minimum hold, so a game that reads key
# state once a frame sees a quick tap; a newer press or a removed control sends a
# held-back release at once, and a stale delayed release does nothing.
button = function(content, 'struct TouchControlButton: View {')
press = function(button, 'private func press(_ down: Bool) {')
# (touch-rapid) the plain press is the last "if down {" of the key case; the release with the
# minimum hold moved into releaseAfterMinimumHold, which the lift and a stopped rapid fire share.
assert 'releaseHeldNow()' in press.split('case .key, .mouseLeft', 1)[1].split('case .keyboardToggle', 1)[0].rsplit('if down {', 1)[1].split('return', 1)[0], 'a new press releases a held-back one first'
assert 'releaseAfterMinimumHold()' in press, 'the lift keeps the minimum hold'
after = function(button, 'private func releaseAfterMinimumHold(_ minimum: Double = TouchControlButton.minimumHold) {')
assert 'guard left > 0 else { sendAll(down: false); return }' in after, 'a long press releases at once'
assert 'guard holdToken == token, let action = heldAction else { return }' in after, 'a stale delayed release does nothing'
start = function(button, 'private func startRapid(_ rate: Double) {')
assert 'releaseHeldNow()' in start, 'rapid fire releases a held-back press first'
assert 'stopRapid(immediate: true)' in function(button, '.onDisappear {'), 'a removed control stops rapid fire'
held = function(button, 'private func releaseHeldNow() {')
assert 'holdToken &+= 1' in held and 'send(action, down: false)' in held
assert 'releaseHeldNow()' in function(button, '.onDisappear {'), 'a removed control leaves no key down'
hold = function(button, 'static var minimumHold: Double {')
assert '?? 60' in hold and 'min(max(ms, 0), 500)' in hold, '60 ms by default, 0 to 500'
assert 'getenv("MADEIRA_TOUCH_KEY_MIN_HOLD_MS")' in hold, 'a game config can set it'
print("PASS: touch keys keep a minimum hold")
