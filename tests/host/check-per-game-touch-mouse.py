#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Run production persistence, touch gating and cancellation with small UIKit stubs.

No iOS SDK is needed. Full SwiftUI type checking and device gestures still need Xcode/iOS.
"""
from pathlib import Path
import json
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
view = (root / 'app/Madeira/ContentView.swift').read_text(encoding='utf-8')
library = (root / 'app/Madeira/Library.swift').read_text(encoding='utf-8')


def member(source, header):
    start = source.index(header)
    brace = source.index('{', start)
    end, depth = brace + 1, 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


entry = library[library.index('    var touchMouse: Bool?'):library.index('    var controls: [TouchControl]?')]
policy = member(view, '@MainActor enum TouchMouseGate')
live = member(library, '    @Published var touchMouseEnabled: Bool? = nil').replace('@Published ', '')
setter = member(library, '    func setTouchMouseEnabled(')
methods = '\n'.join(member(view, header).replace('private ', '') for header in [
    '    private func postSurfacePointer(', '    private func postSurfaceTouchDown(',
    '    private func postSurfaceTouchMove(', '    private func postSurfaceTouchUp(',
    '    private func activeTouches(', '    private func cancelTouchMouseGesture(',
    '    private func tmgFilter(', '    private func tmResetGesture(',
])
state = view[view.index('    private var tmgSwallowed:'):view.index('    private func cancelTouchMouseGesture(')].replace('private ', '')
tm_state = view[view.index('    private var tmDownPoints:'):view.index('    /// Midpoint of every finger')]
tm_state = tm_state[:tm_state.index('    private var touchPointerMode:')].replace('private ', '')

swift = r'''
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@MainActor enum MadeiraConfig {
    static var game: String?, global: String?
    static func gameValue(_ key: String) -> String? { game }
    static func get(_ key: String) -> String? { global }
}
struct LogStore { static let shared = LogStore(); func log(_ text: String) {} }
struct LibraryEntry: Codable {
    var id = UUID()
    var controls: [String] = []
''' + entry + r'''
}
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
    var entries: [LibraryEntry] = []
    var current: UUID?
    var saved = Data()
''' + live + '\n' + setter + r'''
    func save(_ entry: LibraryEntry) {
        entries[entries.firstIndex { $0.id == entry.id }!] = entry
        saved = try! JSONEncoder().encode(entries)
    }
}
''' + policy + r'''
final class UITouch: Hashable {
    enum Phase { case began, moved, ended, cancelled }
    enum Kind { case direct, pencil, indirectPointer }
    var phase: Phase = .began
    let type: Kind
    init(_ type: Kind = .direct) { self.type = type }
    static func == (a: UITouch, b: UITouch) -> Bool { a === b }
    func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }
}
struct UIEvent {
    var allTouches: Set<UITouch>?
    func touches(for view: MetalBackedView) -> Set<UITouch>? { allTouches }
}
enum TouchPadRelease { static let on = true }
@MainActor enum SessionInput {
    static var pointers: [UInt32] = [], touches: [String] = []
    static func pointer(_ x: Int32, _ y: Int32, _ flags: UInt32, _ data: UInt32) { pointers.append(flags) }
    static func touchDown(_ x: Int32, _ y: Int32) { touches.append("down \(x) \(y)") }
    static func touchMove(_ x: Int32, _ y: Int32) { touches.append("move \(x) \(y)") }
    static func touchUp(_ x: Int32, _ y: Int32) { touches.append("up \(x) \(y)") }
    static func clear() { pointers = []; touches = [] }
}
@MainActor final class HardwareInput {
    static let shared = HardwareInput()
    var hardwareOwnsRelativeMotion = false
    var touchCursor = false
    func setTouchCursor(_ on: Bool) { touchCursor = on }
    struct Event { var x: Int32, y: Int32, flags: UInt32, data: UInt32 }
    func surfacePointerEvent(x: Int32, y: Int32, flags: UInt32, data: UInt32) -> Event? {
        Event(x: x, y: y, flags: flags, data: data)
    }
}
@MainActor final class MetalBackedView {
    static var views: [MetalBackedView] = []
    static func cancelTouchMouseGestures() { for view in views { view.cancelTouchMouseGesture() } }
    static var cursor = CGPoint(x: 13, y: 17)
    let F_MOVE: UInt32 = 1, F_LDOWN: UInt32 = 2, F_LUP: UInt32 = 4
    let F_RDOWN: UInt32 = 8, F_RUP: UInt32 = 16, F_ABS: UInt32 = 0x8000
    var touchPointerMode = false, desktopMode = false
    var pendingTapDown: ((MetalBackedView) -> Void)?, pendingTapUp: ((MetalBackedView) -> Void)?
    var tapUpToken = 0, dragPremoveToken = 0, touchGeneration = 0
    var dragPremoveDown: (Int32, Int32)?, dragPremoveLast: (Int32, Int32)?
    var dragActive = false, twoFingerActive = false, twoFingerMoved = false
    var dragTouch: UITouch?, directOwner: UITouch?, directRelTouch: UITouch?
    var directExtra: Set<ObjectIdentifier> = []
    var scrollAccum: CGFloat = 0, relCarryX: CGFloat = 0, relCarryY: CGFloat = 0
''' + tm_state + state + methods + r'''
}
@main struct Tests {
    @MainActor static func main() throws {
        // Old files lack the new key; existing controls and independent values survive a reload.
        let old = try JSONDecoder().decode(LibraryEntry.self, from: Data(#"{"id":"00000000-0000-0000-0000-000000000001","controls":["A","LS"]}"#.utf8))
        precondition(old.touchMouse == nil && old.touchMouseEnabled == nil && old.controls == ["A", "LS"])
        var other = LibraryEntry(); other.controls = ["D8"]
        let model = LibraryModel.shared
        model.entries = [old, other]; model.current = old.id
        let screen = MetalBackedView(); MetalBackedView.views = [screen]
        model.setTouchMouseEnabled(false, for: old.id)
        let restored = try JSONDecoder().decode([LibraryEntry].self, from: model.saved)
        precondition(restored[0].touchMouseEnabled == false && restored[1].touchMouseEnabled == nil)
        precondition(restored[0].controls == ["A", "LS"] && restored[1].controls == ["D8"])
        // Editing a different game's preference cannot change this running game.
        model.setTouchMouseEnabled(true, for: other.id)
        precondition(model.touchMouseEnabled == false)
        model.setTouchMouseEnabled(true, for: old.id)
        precondition(model.touchMouseEnabled == true && model.entries[0].touchMouse == true)

        // No restart, and no dependence on any of the three modes or overlay visibility.
        for enabled in [true, false, true] {
            model.setTouchMouseEnabled(enabled, for: old.id)
            for pad in [false, true] { for desktop in [false, true] { for overlay in [false, true] {
                TouchMouseGate.padOverlay = overlay
                precondition(TouchMouseGate.suppressing(touchpad: pad, desktop: desktop) == !enabled)
            } } }
        }
        // Returning to Automatic restores old-file semantics instead of saving a forced On.
        model.setTouchMouseEnabled(nil, for: old.id)
        let automatic = try JSONDecoder().decode([LibraryEntry].self, from: model.saved)
        precondition(automatic[0].touchMouse == nil && automatic[1].touchMouse == true)
        precondition(model.touchMouseEnabled == nil)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(automatic[0])) as! [String: Any]
        precondition(encoded["touchMouse"] == nil)

        // Automatic uses the original game > global > process policy, both inside and
        // outside the library. Changing the active game's config must not reuse the
        // first game's static mode. Cover every pointer mode and controller visibility.
        for game in [nil, "0", "1", "auto"] as [String?] {
            for global in [nil, "0", "1", "auto"] as [String?] {
                MadeiraConfig.game = game; MadeiraConfig.global = global
                let raw = game ?? global ?? ProcessInfo.processInfo.environment["MADEIRA_TOUCH_MOUSE"]
                let off = raw == "0", auto = raw != "0" && raw != "1"
                for current in [old.id, nil] as [UUID?] {
                    model.current = current
                    for pad in [false, true] { for desktop in [false, true] { for overlay in [false, true] {
                        TouchMouseGate.padOverlay = overlay
                        let expected = off || (auto && overlay && !pad && !desktop)
                        precondition(TouchMouseGate.suppressing(touchpad: pad, desktop: desktop) == expected)
                    } } }
                }
                // An explicit saved On/Off still wins over the configured default.
                model.current = old.id
                for enabled in [true, false] {
                    model.setTouchMouseEnabled(enabled, for: old.id)
                    precondition(TouchMouseGate.suppressing(touchpad: false, desktop: false) == !enabled)
                }
                model.setTouchMouseEnabled(nil, for: old.id)
            }
        }
        MadeiraConfig.game = nil; MadeiraConfig.global = nil
        model.current = old.id; model.touchMouseEnabled = true
        SessionInput.clear()

        // A held finger is cancelled live. Turning On again cannot revive that old contact.
        let finger = UITouch(), pencil = UITouch(.pencil)
        precondition(screen.tmgFilter([finger, pencil], .began) == [finger, pencil])
        screen.postSurfaceTouchDown(20, 30); screen.postSurfaceTouchMove(25, 35)
        screen.pendingTapDown = { $0.postSurfacePointer(0, 0, 2) }
        screen.pendingTapUp = { $0.postSurfacePointer(0, 0, 4) }
        screen.dragPremoveDown = (30, 40); screen.dragPremoveLast = (35, 45)
        screen.tmDownPoints[ObjectIdentifier(finger)] = .zero
        screen.tmDragTouch = finger; screen.tmResolved = true
        screen.dragActive = true; screen.dragTouch = finger
        screen.directOwner = finger; screen.directRelTouch = finger
        screen.twoFingerActive = true; screen.twoFingerMoved = true
        screen.scrollAccum = 7; screen.relCarryX = 9; screen.relCarryY = 11
        HardwareInput.shared.touchCursor = true
        let tapToken = screen.tapUpToken, dragToken = screen.dragPremoveToken
        let holdToken = screen.tmGeneration, desktopToken = screen.touchGeneration
        model.setTouchMouseEnabled(false, for: old.id)
        precondition(SessionInput.touches == ["down 20 30", "move 25 35", "up 25 35"])
        precondition(SessionInput.pointers.isEmpty, "a queued press must be discarded, never flushed")
        precondition(screen.pendingTapDown == nil && screen.pendingTapUp == nil && screen.dragPremoveDown == nil && screen.dragPremoveLast == nil)
        precondition(screen.tapUpToken != tapToken && screen.dragPremoveToken != dragToken)
        precondition(screen.tmGeneration != holdToken && screen.touchGeneration != desktopToken)
        precondition(screen.tmDownPoints.isEmpty && screen.tmDragTouch == nil && !screen.tmResolved)
        precondition(!screen.dragActive && screen.dragTouch == nil && screen.directOwner == nil && screen.directRelTouch == nil)
        precondition(!screen.twoFingerActive && !screen.twoFingerMoved && screen.scrollAccum == 0)
        precondition(screen.relCarryX == 0 && screen.relCarryY == 0 && !HardwareInput.shared.touchCursor)
        model.setTouchMouseEnabled(true, for: old.id)
        finger.phase = .moved; pencil.phase = .moved
        precondition(screen.tmgFilter([finger, pencil], .moved) == nil)
        precondition(screen.activeTouches(UIEvent(allTouches: [finger, pencil])).isEmpty)
        finger.phase = .ended; pencil.phase = .cancelled
        precondition(screen.tmgFilter([finger], .ended) == nil && screen.tmgFilter([pencil], .cancelled) == nil)
        precondition(screen.tmgActive.isEmpty && screen.tmgSwallowed.isEmpty)
        let fresh = UITouch()
        precondition(screen.tmgFilter([fresh], .began) == [fresh])
        _ = screen.tmgFilter([fresh], .ended)

        // Every pointer button (including swapped left/right) is released once, only if screen-owned.
        for mask: UInt32 in [2, 8, 32, 2 | 8 | 32] {
            SessionInput.clear()
            screen.postSurfacePointer(1, 2, mask | 0x8000)
            model.touchMouseEnabled = false
            precondition(SessionInput.pointers == [mask | 0x8000, (mask << 1) | 0x8000])
            screen.cancelTouchMouseGesture()
            precondition(SessionInput.pointers.count == 2, "cancellation must be idempotent")
            model.touchMouseEnabled = true
        }
        SessionInput.clear()
        screen.postSurfacePointer(1, 2, 2); screen.postSurfacePointer(1, 2, 4)
        screen.cancelTouchMouseGesture()
        precondition(SessionInput.pointers == [2, 4], "already released buttons need no second release")
        SessionInput.clear(); screen.cancelTouchMouseGesture()
        precondition(SessionInput.pointers.isEmpty && SessionInput.touches.isEmpty, "hardware/virtual inputs do not belong to the screen")

        // Remember the press transport if hardware takes or relinquishes relative motion mid-touch.
        for wasPointer in [false, true] {
            SessionInput.clear(); HardwareInput.shared.hardwareOwnsRelativeMotion = wasPointer
            screen.postSurfaceTouchDown(30, 50)
            HardwareInput.shared.hardwareOwnsRelativeMotion = !wasPointer
            screen.cancelTouchMouseGesture()
            if wasPointer {
                precondition(SessionInput.touches.isEmpty && SessionInput.pointers.count == 2)
                precondition(SessionInput.pointers.last! & 4 != 0)
            } else {
                precondition(SessionInput.touches == ["down 30 50", "up 30 50"] && SessionInput.pointers.isEmpty)
            }
        }

        // Disabled touches/pencil stay swallowed; hardware pointer contacts remain routable.
        model.touchMouseEnabled = false
        let blocked = UITouch(), stylus = UITouch(.pencil), mouse = UITouch(.indirectPointer)
        precondition(screen.tmgFilter([blocked, stylus, mouse], .began) == [mouse])
        model.touchMouseEnabled = true
        precondition(screen.tmgFilter([blocked, stylus, mouse], .moved) == [mouse])
        _ = screen.tmgFilter([blocked, stylus, mouse], .cancelled)
        precondition(screen.tmgSwallowed.isEmpty && screen.tmgActive.isEmpty)
        print("PASS: per-game persistence, live policy, held/queued input cancellation, touch lifetimes")
    }
}
'''

# UIKit/SwiftUI wiring is inspected here; the production non-UI methods above execute in Swift.
assert view.count('Self.touchMouseViews.add(self)') == 2
assert 'view.cancelTouchMouseGesture()' in member(view, '    static func cancelTouchMouseGestures(')
assert 'touchMouseEnabled = entry.touchMouseEnabled' in member(library, '    func begin(')
assert 'entry.touchMouseEnabled = touchMouseEnabled' in member(library, '    func saveCurrentProfile(')
finish = member(library, '    private func finish()')
assert 'MetalBackedView.cancelTouchMouseGestures()' in finish and 'touchMouseEnabled = nil' in finish
for callback, phase in [('Began', 'began'), ('Moved', 'moved'), ('Ended', 'ended'), ('Cancelled', 'cancelled')]:
    method = member(view, f'    override func touches{callback}(')
    assert method.index('interceptTouches(') < method.index(f'tmgFilter(touches, .{phase})')
assert library.count('            touchMousePicker\n') == 2
assert 'model.setTouchMouseEnabled(enabled, for: entry.id)' in member(library, '    private var touchMouseBinding:')
assert 'model.setTouchMouseEnabled(value, for: id)' in member(library, '    private var touchMousePicker:')
assert library.count('Text("Automatic").tag(nil as Bool?)') == 2
assert library.count('[nil, true, false] as [Bool?]') == 2
catalog = json.loads((root / 'app/Madeira/Localizable.xcstrings').read_text(encoding='utf-8'))
for key in ['Touchscreen mouse', 'Automatic keeps the existing touch settings. On and Off override them immediately.']:
    assert key in library
    assert set(catalog['strings'][key]['localizations']) == {'de', 'es', 'ko', 'pt-BR', 'ru', 'zh-Hans'}

with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / 'test.swift'
    source.write_text(swift, encoding='utf-8')
    binary = str(Path(directory) / 'test')
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), '-swift-version', '6', '-parse-as-library', str(source), '-o', binary], check=True)
    for mode in ['0', '1', 'auto']:
        subprocess.run([binary], env={**os.environ, 'MADEIRA_TOUCH_MOUSE': mode}, check=True)
    # These compile the same production-backed harness and must fail its behavior
    # assertions: forced-On defaults and ignored game/global settings were the regressions.
    mutations = [
        ('forced-on', 'get { touchMouse }', 'get { touchMouse ?? true }'),
        ('ignored-game', 'MadeiraConfig.gameValue("env.MADEIRA_TOUCH_MOUSE")', 'Optional<String>.none'),
        ('ignored-global', 'MadeiraConfig.get("env.MADEIRA_TOUCH_MOUSE")', 'Optional<String>.none'),
    ]
    for name, before, after in mutations:
        assert before in swift
        source.write_text(swift.replace(before, after, 1), encoding='utf-8')
        subprocess.run([os.environ.get('SWIFTC', 'swiftc'), '-swift-version', '6', '-parse-as-library', str(source), '-o', binary], check=True)
        result = subprocess.run([binary], env={**os.environ, 'MADEIRA_TOUCH_MOUSE': 'auto'}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        assert result.returncode != 0, f'{name} negative control unexpectedly passed'
print('PASS: session lifecycle, both menu styles and game-page wiring')
