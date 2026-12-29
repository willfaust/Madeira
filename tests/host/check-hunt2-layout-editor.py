#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-layout-editor: dragging and resizing a gesture zone after a drag that iOS cut off, and a session that ends with
the editor open. Compiles the zone box's drag code cut from GestureZones.swift, and LibraryModel.finish()'s part from the
save to the shared layout's return with the real editing switch and editingEnded. Needs swiftc."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
content, zones, presets, library = ((app / n).read_text() for n in
    ['ContentView.swift', 'GestureZones.swift', 'TouchControlPresets.swift', 'Library.swift'])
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


def closure(text, start):
    """What a gesture's closure runs."""
    body = member(text, start)[len(start):].strip()
    return body[body.index(' in ') + 4:-1] + '\n'


switch = member(zones, 'enum Hunt2LayoutEditor {') if 'enum Hunt2LayoutEditor {' in zones else ''
box = member(zones, 'private struct GestureZoneEditBox: View {')
handle = member(box, 'private func handle(')
starts = 'var starts: [(at: CGPoint, zone: GestureZone)] = []' if '@State private var starts' in box else ''
edit = member(box, 'private func edit(').replace('private ', '')
finish = member(library, 'private func finish() {')
a, b = finish.index('madeira_pad_output_session_end() }'), 'if ControlPresetsModel.enabled { controls.layoutID = savedLayout }'
finish = finish[finish.index('\n', a):finish.index(b) + len(b)]
editing = member(content, '@Published var editing = false {').replace('@Published ', '')
ended = member(presets, 'func editingEnded(')
unsaved = member(presets, 'var currentIsUnsaved: Bool {')
code = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0, switches: [String: Bool] = [:]
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
struct GestureZone: Equatable { var id = 1, x = 0.1, y = 0.1, w = 0.3, h = 0.3; var locked: Bool? }
struct TouchControl: Equatable { var nx = 0.5 }
final class GestureZonesModel {
    nonisolated(unsafe) static let shared = GestureZonesModel()
    var zones: [GestureZone] = [], selected: Int?
    func index(of id: Int?) -> Int? { zones.firstIndex { $0.id == id } }
}
''' + switch + r'''
struct Value { var startLocation: CGPoint; var translation: CGSize }
/// The editor's box of one zone: `changed`, `resized` and `ended` are what its gestures run.
final class Box {
    let z = GestureZonesModel.shared, screen = CGSize(width: 1000, height: 1000), h = (x: 1, y: 1)
    var zone: GestureZone { z.zones[0] }
    var base: GestureZone?
    ''' + starts + r'''
''' + edit + r'''
    func changed(_ v: Value) { ''' + closure(box, '.onChanged ') + r''' }
    func resized(_ v: Value) { ''' + closure(handle, '.onChanged ') + r''' }
    func ended(_ v: Value) { ''' + closure(box, '.onEnded ') + r''' }
}
func at(_ x: Double, _ dx: Double) -> Value { Value(startLocation: CGPoint(x: x, y: 200), translation: CGSize(width: dx, height: 0)) }
func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
func cutOff() -> Double {
    let b = Box(); b.z.zones = [GestureZone()]
    b.changed(at(200, 200)); b.changed(at(200, 400))   // Control Center comes: no end; the zone stays at 0.5
    b.changed(at(600, 10)); let x = b.zone.x; b.ended(at(600, 10)); return x
}
check(near(cutOff(), 0.51), "K5 a zone dragged after a cut-off drag starts where it is")
do {
    let b = Box(); b.z.zones = [GestureZone()]
    b.changed(at(200, 400)); b.resized(at(800, 100))
    check(near(b.zone.x, 0.5) && near(b.zone.w, 0.4), "K5 so does a resize")
}
do {
    let b = Box(); b.z.zones = [GestureZone(x: 0.5)]
    b.changed(at(600, -100)); b.changed(at(600, -200)); b.ended(at(600, -200))
    check(near(b.zone.x, 0.3), "an ordinary drag follows the finger"); b.changed(at(600, 100)); check(near(b.zone.x, 0.4), "and another from the same place starts anew")
    b.z.zones[0].locked = true; b.ended(at(600, 0)); b.changed(at(300, 300)); check(near(b.zone.x, 0.4), "a locked zone stays")
}

// ---- a session that ends with the editor open
struct Entry { var id = 1, controls: [TouchControl]?, zones: [GestureZone]?, controlLayout: String? }
struct ControlPresetStore {
    var written: [TouchControl]?
    static func isBuiltIn(_ id: String) -> Bool { id.hasPrefix("builtin") }
    mutating func overwrite(id: String, controls: [TouchControl], zones: [GestureZone]) -> Bool { written = controls; return true }
}
final class ControlPresetsModel {
    nonisolated(unsafe) static let shared = ControlPresetsModel(); static let enabled = true
    var store = ControlPresetStore(), readOnly = false
    func persist() {}; func log(_ s: String) {}
''' + ended + unsaved + r'''
}
enum OfflineLayoutEdit { static func finish() {} }
final class TouchControlsModel {
    nonisolated(unsafe) static let shared = TouchControlsModel(); nonisolated(unsafe) static var holdsGameLayout = false
    var controls: [TouchControl] = [], visible = true, sizeScale = 1.0, slideBetweenButtons = true, layoutID: String?, selected: Int?, offlineEdit = false
    var editBaseline: [TouchControl] = [], editZoneBaseline: [GestureZone] = []
''' + editing + r'''
}
enum DirectXPill { static let enabled = false }
final class GamepadInput { nonisolated(unsafe) static let shared = GamepadInput(); func setPadAssist(_ a: Int?) {} }
final class LibraryModel {
    nonisolated(unsafe) static let shared = LibraryModel()
    var saved = Entry(), current: Int? = 1, activeEntry: Entry? = Entry(), sawProcess = false, steamMissHints = false, dxLogStart = 0
    var controllerMode: String?, controllerBinds: [String: Int] = [:], padMouseVertical = 1.0, padAssist: Int?
    var savedControls = [TouchControl(nx: 0.9)], savedVisible = true, savedSize = 1.0, savedSlide = true, savedZones: [GestureZone] = [], savedLayout: String? = "mine"
    func noteDirectX(_ id: Int, from: Int) {}; func noteSteamMiss(_ e: Entry, from: Int) {}
    func saveCurrentProfile() {
        guard current != nil else { return }
        let c = TouchControlsModel.shared
        saved.controls = c.controls; saved.zones = GestureZonesModel.shared.zones; saved.controlLayout = c.layoutID
    }
    func finish() {
''' + finish + r'''
        current = nil
    }
}
/// A game on `layout` ends while its layout is edited (`edit`) or not. What its entry keeps.
func session(_ layout: String, edit: Bool, move: Bool = true) -> Entry {
    let m = TouchControlsModel.shared, l = LibraryModel.shared
    l.current = 1; l.saved = Entry(); TouchControlsModel.holdsGameLayout = true
    m.controls = [TouchControl()]; m.layoutID = layout; GestureZonesModel.shared.zones = []
    if edit { m.editing = true; if move { m.controls[0].nx = 0.2 } }
    l.finish()
    check(!m.editing && m.layoutID == "mine" && m.controls == [TouchControl(nx: 0.9)] && !TouchControlsModel.holdsGameLayout, "the player's own controls are back (\(layout), \(edit ? "edited" : "as is"))")
    return l.saved
}
/// What the next session of the game shows: is a switch to another layout asked about first?
func asks(_ e: Entry) -> Bool {
    let m = TouchControlsModel.shared; m.controls = e.controls ?? []; m.layoutID = e.controlLayout
    return ControlPresetsModel.shared.currentIsUnsaved
}
var e = session("builtin.xbox", edit: true)
check(e.controls == [TouchControl(nx: 0.2)], "the edit is kept in the game")
check(e.controlLayout == nil && asks(e), "K6 an edited built-in layout is unsaved controls: the next layout switch asks before it drops them")
e = session("builtin.xbox", edit: true, move: false); check(e.controlLayout == "builtin.xbox", "an editor left with nothing changed keeps the built-in")
e = session("builtin.xbox", edit: false); check(e.controlLayout == "builtin.xbox" && !asks(e), "no editor: as before")
e = session("custom", edit: true); check(e.controlLayout == "custom" && ControlPresetsModel.shared.store.written == [TouchControl(nx: 0.2)], "a custom layout takes the edit, as before")
switches["MADEIRA_HUNT2_LAYOUT_EDITOR"] = false
e = session("builtin.xbox", edit: true)
check(near(cutOff(), 0.11) && e.controlLayout == "builtin.xbox", "switched off: as before")
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory(prefix='madeira-hunt2-') as tmp:
    main, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    main.write_text(code)
    subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', str(main), '-o', str(exe)], check=True)
    sys.exit(subprocess.run([str(exe)], timeout=30).returncode)
