import Foundation
import SwiftUI
import UIKit

// ============================================================================
// ml1530/ml1970 — NAMED TOUCH-CONTROL LAYOUTS.
//
// A layout is the landscape editor's `TouchControlsModel.controls`. The user's
// own layouts ("Custom Layout 1", "Custom Layout 2", ...) are kept app-wide in
// Documents/madeira-control-presets.json, beside madeira-controls.json, so a
// device backup carries them. Built-ins ship in code and can be loaded but
// never changed: there is one, a full XInput layout named "Xbox controller".
//
// madeira-controls.json stays the working copy the overlay draws; it records
// which layout it was loaded from (`TouchControlsModel.layoutID`) so edits made
// in the editor are written back to that custom layout when editing ends.
//
// The layout menu is offered in two places: the landscape overlay's top bar
// (`ControlLayoutMenu`) and, in a library session, where LibraryHUD replaces
// that bar, as a "Controller layout" row of the in-game Session menu (the same
// view, `.row` style). A library game remembers its layout (`LibraryEntry.
// controlLayout`); other games and the overlay outside the library keep the
// one shared working copy.
//
// Switches (Documents/madeira.cfg `env.NAME = value`, or the environment):
//   MADEIRA_CONTROL_PRESETS=0        no layout menu, no write-back (default on)
//   MADEIRA_CONTROLS_XBOX_DEFAULT=1  a user with no controls file gets the
//                                    built-in once (default OFF: otherwise the
//                                    built-in is only applied from the menu)
// ============================================================================

// MARK: - Pure preset state (also compiled by the host regression test)

struct ControlPreset: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var controls: [TouchControl]
    /// Gesture zones (GestureZones.swift). Optional, so layouts saved before
    /// zones existed still decode; nil reads as none.
    var zones: [GestureZone]? = nil
}

enum GestureZoneKind: String, Codable, CaseIterable {
    case stick, swipe, look
    var title: String { switch self { case .stick: "Stick"; case .swipe: "Swipe"; case .look: "Look" } }
}

enum SwipeDirections: String, Codable, CaseIterable {
    case four, horizontal, vertical
    var title: String { switch self { case .four: "All"; case .horizontal: "Left/Right"; case .vertical: "Up/Down" } }
}

/// (radial-menu) One slot of a radial menu: a press, and a key held while it is pressed (Alt+Tab).
struct RingSlot: Codable, Equatable {
    var action: ControlAction = .none
    var with: ControlAction?
    /// What a new radial menu holds, clockwise from the top: Esc, Tab, Enter, Space, I, M, F5, F9.
    static let defaults = [0x1B, 0x09, 0x0D, 0x20, 0x49, 0x4D, 0x74, 0x78].map { RingSlot(action: .key($0)) }
}

struct GestureZone: Codable, Identifiable, Equatable {
    static let directionNames = ["up", "down", "left", "right"]

    var id = UUID()
    /// Top-left corner and size, as fractions of the screen.
    var x = 0.04, y = 0.3, w = 0.36, h = 0.62
    var kind: GestureZoneKind = .stick
    /// Stick zones: .pad("LS"), .pad("RS"), .joystickWASD or .joystickArrows.
    var stick: ControlAction = .pad("LS")
    /// Stick zones: true sends relative mouse motion scaled by how far the stick is
    /// pushed, instead of `stick` (GestureZones.swift). nil = off; old layouts decode.
    var mouseStick: Bool?
    /// Mouse stick: speed multiplier, 0.25...3 (nil = 1).
    var mouseStickSpeed: Double?
    /// Mouse stick: invert an axis. nil = Y follows the game's Invert Y setting, X is not inverted.
    var mouseInvertX: Bool?
    var mouseInvertY: Bool?
    /// Stick zones: an extra action held while the stick is pushed past `thresholdAt`
    /// (e.g. Shift for auto-sprint). nil/.none = off; old layouts decode.
    var thresholdAction: ControlAction?
    /// Fraction of full deflection where it fires, 0.5...1 (nil = 0.9).
    var thresholdAt: Double?
    /// Swipe zones: what each direction presses.
    var swipe: [String: ControlAction] = ["up": .pad("D↑"), "down": .pad("D↓"),
                                          "left": .pad("D←"), "right": .pad("D→")]
    var directions: SwipeDirections = .four
    /// Swipe zones: a tap that did not become a swipe.
    var tap: ControlAction = .none
    /// Stick: full deflection distance is 70 pt / sensitivity. Swipe: the swipe
    /// length is 36 pt / sensitivity. Look: mouse counts per point.
    var sensitivity = 1.0
    func contains(_ p: CGPoint, in size: CGSize) -> Bool { rect(in: size).contains(p) }
    /// Locked in place: the editor selects it but will not move or resize it.
    var locked: Bool?
    /// (look-click-sides) Look zones: the left / right part of the zone, as a fraction of its
    /// width, where a held finger presses the left / right mouse button and then drags with it.
    /// nil or 0 = off; old layouts decode. env.MADEIRA_LOOK_CLICK_SIDES = 1 honours them.
    var leftClickSide: Double?
    var rightClickSide: Double?
    /// (look-click-sides) A quick tap in a side clicks that button once. nil = off.
    var sideTapClicks: Bool?
    /// (swipe-count) Swipe zones (Left/Right or Up/Down): each swipe steps a number 1...countTo
    /// and presses that number key (10 = the 0 key), like scrolling a hotbar. nil = off.
    /// env.MADEIRA_SWIPE_COUNT = 1 honours it.
    var countTo: Int?
    /// (swipe-count) Past the last number go back to 1 (and below 1 to the last). nil = stop at the ends.
    var countWrap: Bool?
    /// (radial-menu) Up to eight slots, clockwise from the top: the zone is a radial menu's button (TouchRing.swift) and `kind` does not
    /// count. Kept beside kind = swipe with nothing to press, so an older Madeira still reads the layout. nil = not a radial menu.
    var ring: [RingSlot]?

    /// Turns the zone into a radial menu's button in the same place, or back into a zone of `kind`.
    mutating func setRing(_ on: Bool, kind new: GestureZoneKind = .swipe, screen: CGSize) {
        guard on != (ring != nil), screen.width > 0, screen.height > 0 else { kind = on ? .swipe : new; return }
        let cx = x + w / 2, cy = y + h / 2, plain = GestureZone()
        ring = on ? RingSlot.defaults : nil
        kind = on ? .swipe : new
        swipe = on ? [:] : plain.swipe
        tap = .none; countTo = nil
        w = on ? min(1, 72 / Double(screen.width)) : plain.w
        h = on ? min(1, 72 / Double(screen.height)) : plain.h
        x = min(max(cx - w / 2, 0), 1 - w); y = min(max(cy - h / 2, 0), 1 - h)
    }

    func rect(in size: CGSize) -> CGRect {
        CGRect(x: x * size.width, y: y * size.height, width: w * size.width, height: h * size.height)
    }
    var feedsPad: Bool {
        if let ring { return ring.contains { $0.action.isPad } }
        switch kind {
        case .stick: return (mouseStick != true && stick.isPad) || (GestureZoneView.thresholdEnabled && (thresholdAction?.isPad ?? false))
        case .swipe: return tap.isPad || swipe.values.contains { $0.isPad }
        case .look: return false
        }
    }
}


/// The screen a built-in layout is placed on, in points, with its safe-area
/// insets. Built-ins are laid out in points from the edges and then normalised
/// to THIS screen, so one layout reads right on a phone and on a tablet.
struct ControlPresetScreen: Equatable {
    var width: Double
    var height: Double
    var left = 0.0, right = 0.0, top = 0.0, bottom = 0.0

    /// The overlay is landscape-only, so a portrait screen is laid out as the
    /// landscape one it rotates to: the top/bottom insets move to the sides.
    var landscape: ControlPresetScreen {
        guard height > width else { return self }
        let side = max(top, bottom)
        return ControlPresetScreen(width: height, height: width, left: side, right: side,
                                   top: 0, bottom: min(bottom, 21))
    }

    /// A 6.3-inch phone in landscape: what the stored copy of a built-in is
    /// laid out for. Loading lays it out again for the real screen.
    static let referencePhone = ControlPresetScreen(width: 874, height: 402,
                                                    left: 59, right: 59, top: 0, bottom: 21)
}

enum ControlPresetLayout {
    static let xboxID = "builtin.xbox"
    static let xboxName = "Xbox controller"
    /// The keyboard built-in: a WASD stick on the left, the keys and mouse buttons most
    /// PC games want on the right, and a look zone over the right half. It does not need
    /// touch XInput (no pad buttons).
    static let wasdID = "builtin.wasd"
    static let wasdName = "WASD keyboard"
    /// Mirrors `TouchControlsModel.baseDiameter`.
    static let baseDiameter = 64.0

    /// The margins a built-in keeps from each edge, whatever the reported insets.
    static func margins(_ s: ControlPresetScreen) -> (left: Double, right: Double, top: Double, bottom: Double) {
        (max(s.left, 16), max(s.right, 16), max(s.top, 8), max(s.bottom, 8))
    }

    /// The overlay's own buttons, centred at the top (TouchControlsModel.
    /// hitsInteractive claims this band). A built-in leaves it free.
    static func topBarRect(_ s: ControlPresetScreen) -> CGRect {
        CGRect(x: s.width / 2 - 100, y: 0, width: 200, height: 76)
    }

    /// The drawn bounding box, in points: `baseDiameter` × the control's scale
    /// for a round button, the pad button's own shape otherwise (a wide
    /// shoulder, a Start/Select pill), centred on its normalised position.
    static func box(_ c: TouchControl, screen s: ControlPresetScreen) -> CGRect {
        let z = c.action.controlSize(diameter: CGFloat(baseDiameter * c.scale))
        return CGRect(x: c.nx * s.width - Double(z.width) / 2, y: c.ny * s.height - Double(z.height) / 2,
                      width: Double(z.width), height: Double(z.height))
    }

    /// The built-in keyboard layout, placed in points from the safe-area edges like
    /// `xbox(for:)` and then normalised to the screen it is loaded on:
    ///
    ///   Esc (top left corner)                                  Tab (top right corner)
    ///   Shift above the WASD stick, Ctrl on its right (bottom left)
    ///   Bottom right, a grid from the corner: R click above L click in the rightmost
    ///   column, then Space and E, then Enter and F. The look zone is `wasdZones()`.
    static func wasd(for screen: ControlPresetScreen) -> [TouchControl] {
        let s = screen.landscape
        let W = s.width, H = s.height
        guard W > 0, H > 0 else { return [] }
        let k = min(max(H / 400, 1.0), 1.3)
        let (L, R, T, B) = margins(s)
        var out: [TouchControl] = []
        func add(_ action: ControlAction, _ scale: Double, _ x: Double, _ y: Double) {
            var c = TouchControl()
            c.action = action
            c.scale = scale
            c.nx = x / W
            c.ny = y / H
            out.append(c)
        }
        let keyScale = 0.85 * k, key = baseDiameter * keyScale, step = key + 8 * k

        // WASD stick: bottom left, clear of the home indicator.
        let stickScale = 1.6 * k, stick = baseDiameter * stickScale
        let stickX = L + 12 * k + stick / 2, stickY = H - B - 12 * k - stick / 2
        add(.joystickWASD, stickScale, stickX, stickY)
        // Shift above the stick, Ctrl on its right, level with its lower edge.
        add(.key(0x10), keyScale, stickX, stickY - stick / 2 - 10 * k - key / 2)
        add(.key(0x11), keyScale, stickX + stick / 2 + 10 * k + key / 2, stickY + stick / 2 - key / 2)

        // Esc and Tab: the top corners, beside the overlay's own top band.
        let cornerY = T + 6 * k + key / 2
        add(.key(0x1B), keyScale, L + 6 * k + key / 2, cornerY)
        add(.key(0x09), keyScale, W - R - 6 * k - key / 2, cornerY)

        // Right side: a grid of keys from the bottom right corner, the clicks in the
        // rightmost column under the thumb.
        func column(_ i: Double) -> Double { W - R - 6 * k - key / 2 - i * step }
        func row(_ j: Double) -> Double { H - B - 12 * k - key / 2 - j * step }
        add(.mouseLeft, keyScale, column(0), row(0))
        add(.mouseRight, keyScale, column(0), row(1))
        add(.key(0x20), keyScale, column(1), row(0))   // Space
        add(.key(0x45), keyScale, column(1), row(1))   // E
        add(.key(0x0D), keyScale, column(2), row(0))   // Enter
        add(.key(0x46), keyScale, column(2), row(1))   // F
        return out
    }

    /// The keyboard built-in's look zone: the right half of the screen, under the buttons.
    static func wasdZones() -> [GestureZone] {
        var z = GestureZone()
        z.kind = .look
        z.x = 0.5; z.y = 0.08; z.w = 0.5; z.h = 0.9
        return [z]
    }

    /// The built-in controller layout, using the editor's controller mappings:
    ///
    ///   LT LB  (top left)                              (top right)  RB RT
    ///   D-pad  above the left stick        A/B/X/Y diamond above the right stick
    ///   LS (bottom left)  L3    View  Menu     R3  RS (bottom right)
    ///
    /// Placed in points from the safe-area edges, then normalised. `k` scales
    /// the whole thing up on a tall (tablet) screen, where a phone-sized stick
    /// would be lost; every scale stays inside the editor's 0.5–3.0 pinch clamp.
    static func xbox(for screen: ControlPresetScreen) -> [TouchControl] {
        let s = screen.landscape
        let W = s.width, H = s.height
        guard W > 0, H > 0 else { return [] }
        let k = min(max(H / 400, 1.0), 1.3)
        let (L, R, T, B) = margins(s)
        var out: [TouchControl] = []
        func add(_ name: String, _ scale: Double, _ x: Double, _ y: Double) {
            var c = TouchControl()
            c.action = .pad(name)
            c.scale = scale
            c.nx = x / W
            c.ny = y / H
            out.append(c)
        }
        func d(_ scale: Double) -> Double { baseDiameter * scale }
        let stickScale = 1.45 * k, faceScale = 0.78 * k, dpadScale = 0.7 * k
        let shoulderScale = 0.88 * k, systemScale = 0.75 * k, clickScale = 0.62 * k

        // Sticks: bottom corners, clear of the home indicator.
        let stick = d(stickScale)
        let stickY = H - B - 12 * k - stick / 2
        let lStickX = L + 76 * k, rStickX = W - R - 76 * k
        add("LS", stickScale, lStickX, stickY)
        add("RS", stickScale, rStickX, stickY)
        let stickTop = stickY - stick / 2

        // Shoulders: a column in each top corner, trigger above bumper as on
        // the controller. Drawn 1.6× as wide as they are tall and 0.74 d high
        // (ControlAction.controlSize), so the column is two of those plus a gap.
        let sh = d(shoulderScale), shW = sh * 1.6, shH = sh * 0.74
        let shoulderX = shW / 2 + 6 * k
        let triggerY = T + 6 * k + shH / 2
        let bumperY = triggerY + shH + 8 * k
        add("LT", shoulderScale, L + shoulderX, triggerY)
        add("LB", shoulderScale, L + shoulderX, bumperY)
        add("RB", shoulderScale, W - R - shoulderX, bumperY)
        add("RT", shoulderScale, W - R - shoulderX, triggerY)
        // The columns' bottom and inner edge, for placing the D-pad cross and
        // the face diamond below them (or, on a short screen, inboard of them).
        let rowBottom = bumperY + shH / 2
        let columnInner = shoulderX + shW / 2 + 10 * k

        // D-pad: a tight cross at the left edge, between the shoulder column
        // and the stick, so the middle of the screen stays clear. When the
        // screen is too short for that stack (a phone with a tall column), the
        // cross moves inboard of the column instead and rises beside it.
        let dp = d(dpadScale), arm = dp + 6 * k
        let stacked = rowBottom + 8 * k + 2 * arm + dp <= stickTop - 8 * k
        let dpadX = stacked ? L + 6 * k + arm + dp / 2 : L + columnInner + arm + dp / 2
        let dpadY = stacked ? rowBottom + 8 * k + arm + dp / 2
                            : max(stickTop - 22 * k - arm - dp / 2, T + 6 * k + arm + dp / 2)
        add("D↑", dpadScale, dpadX, dpadY - arm)
        add("D←", dpadScale, dpadX - arm, dpadY)
        add("D→", dpadScale, dpadX + arm, dpadY)
        add("D↓", dpadScale, dpadX, dpadY + arm)

        // A/B/X/Y: a tight diamond at the right edge, mirroring the D-pad.
        // Diagonal neighbours sit o·√2 apart, which clears one face button's
        // diameter.
        let face = d(faceScale)
        let o = face / 2 + 22 * k
        let cx = stacked ? W - R - 6 * k - o - face / 2 : W - R - columnInner - o - face / 2
        let cy = stacked ? rowBottom + 8 * k + o + face / 2
                         : max(stickTop - 22 * k - o - face / 2, T + 6 * k + o + face / 2)
        add("Y", faceScale, cx, cy - o)
        add("X", faceScale, cx - o, cy)
        add("B", faceScale, cx + o, cy)
        add("A", faceScale, cx, cy + o)

        // View / Menu: bottom centre, between the sticks.
        let sys = d(systemScale)
        let sysY = H - B - 20 * k - sys / 2
        add("View", systemScale, W / 2 - 46 * k, sysY)
        add("Menu", systemScale, W / 2 + 46 * k, sysY)

        // L3 / R3: small buttons on the inner side of each stick, level with
        // its bottom edge.
        let click = d(clickScale)
        let clickY = stickY + stick / 2 - click / 2
        add("L3", clickScale, lStickX + stick / 2 + 20 * k + click / 2, clickY)
        add("R3", clickScale, rStickX - stick / 2 - 20 * k - click / 2, clickY)
        return out
    }
}

/// The layout list: built-ins (read-only, in code), then the user's own
/// (persisted). Pure value type; `ControlPresetsModel` owns the file.
struct ControlPresetStore: Equatable {
    static let builtIns: [ControlPreset] = [
        ControlPreset(id: ControlPresetLayout.xboxID, name: ControlPresetLayout.xboxName,
                      controls: ControlPresetLayout.xbox(for: .referencePhone)),
        ControlPreset(id: ControlPresetLayout.wasdID, name: ControlPresetLayout.wasdName,
                      controls: ControlPresetLayout.wasd(for: .referencePhone), zones: ControlPresetLayout.wasdZones()),
    ]
    static let maxNameLength = 40

    private(set) var user: [ControlPreset] = []

    init(user: [ControlPreset] = []) { self.user = user.filter { !Self.isBuiltIn($0.id) } }

    var all: [ControlPreset] { Self.builtIns + user }

    static func isBuiltIn(_ id: String) -> Bool { builtIns.contains { $0.id == id } }

    func preset(_ id: String) -> ControlPreset? { all.first { $0.id == id } }

    /// The id if a layout still has it, else nil: a game's remembered layout may
    /// have been deleted since, and controls that no layout holds are unsaved.
    func resolvedID(_ id: String?) -> String? { id.flatMap { preset($0)?.id } }

    static func clean(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameLength))
    }

    /// Case-insensitive, whitespace-trimmed: "xbox controller " IS the built-in.
    func named(_ name: String) -> ControlPreset? {
        let n = Self.clean(name).lowercased()
        guard !n.isEmpty else { return nil }
        return all.first { $0.name.lowercased() == n }
    }

    /// "Custom Layout N", the lowest N not taken.
    func nextCustomName() -> String {
        var n = 1
        while named("Custom Layout \(n)") != nil { n += 1 }
        return "Custom Layout \(n)"
    }

    /// "<name> copy", then "<name> copy 2", ...: the lowest one not taken, cut so
    /// the whole name stays inside the length limit.
    func copyName(of name: String) -> String {
        let base = String(Self.clean(name).prefix(Self.maxNameLength - 8))
        var n = 1
        while true {
            let candidate = n == 1 ? "\(base) copy" : "\(base) copy \(n)"
            if named(candidate) == nil { return candidate }
            n += 1
        }
    }

    enum RenameResult: Equatable {
        case renamed
        case refusedBuiltIn       // built-ins keep their names
        case refusedTaken         // another layout already has that name
        case refusedEmpty
    }

    /// Rename a user layout. A name any OTHER layout has (built-ins included) is
    /// refused; the layout's own name, in any case, is allowed (fixes capitals).
    mutating func rename(id: String, to name: String) -> RenameResult {
        guard let i = user.firstIndex(where: { $0.id == id }) else { return .refusedBuiltIn }
        let n = Self.clean(name)
        guard !n.isEmpty else { return .refusedEmpty }
        if let other = named(n), other.id != id { return .refusedTaken }
        user[i].name = n
        return .renamed
    }

    enum SaveResult: Equatable {
        case created(String)      // new user layout, its id
        case replaced(String)     // an existing user layout of that name, its id
        case refusedBuiltIn       // the name is a built-in's: pick another
        case refusedEmpty
    }

    /// Save a layout under a name. A built-in's name is refused (built-ins are
    /// never overwritten); a user layout's name replaces that layout in place.
    mutating func save(name: String, controls: [TouchControl], zones: [GestureZone] = [],
                       newID: () -> String = { UUID().uuidString }) -> SaveResult {
        let n = Self.clean(name)
        guard !n.isEmpty else { return .refusedEmpty }
        if let existing = named(n) {
            if Self.isBuiltIn(existing.id) { return .refusedBuiltIn }
            guard let i = user.firstIndex(where: { $0.id == existing.id }) else { return .refusedEmpty }
            user[i].controls = controls
            user[i].zones = zones.isEmpty ? nil : zones
            return .replaced(existing.id)
        }
        let id = newID()
        user.append(ControlPreset(id: id, name: n, controls: controls, zones: zones.isEmpty ? nil : zones))
        return .created(id)
    }

    /// Overwrite a user layout's controls. false for a built-in or a missing id.
    mutating func overwrite(id: String, controls: [TouchControl], zones: [GestureZone] = []) -> Bool {
        guard let i = user.firstIndex(where: { $0.id == id }) else { return false }
        user[i].controls = controls
        user[i].zones = zones.isEmpty ? nil : zones
        return true
    }

    /// false for a built-in or a missing id.
    mutating func delete(id: String) -> Bool {
        guard let i = user.firstIndex(where: { $0.id == id }) else { return false }
        user.remove(at: i)
        return true
    }

    private struct File: Codable { var version: Int; var presets: [ControlPreset] }

    /// Only the user's layouts are written; built-ins live in code.
    func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(File(version: 1, presets: user))
    }

    static func decoded(_ data: Data) throws -> ControlPresetStore {
        let f = try JSONDecoder().decode(File.self, from: data)
        guard f.version == 1 else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "preset file version \(f.version)"))
        }
        return ControlPresetStore(user: f.presets)
    }

    /// What loading a layout puts on screen: its controls with FRESH ids (a
    /// control's id keys its touch state, and two loads of one layout must not
    /// share them), positions inside the editor's drag clamp, and scales inside
    /// the pinch clamp. A built-in is laid out again for the screen it is
    /// loaded on.
    static func layout(of p: ControlPreset, screen: ControlPresetScreen?) -> [TouchControl] {
        var controls = p.controls
        if let screen {
            let fitted = p.id == ControlPresetLayout.xboxID ? ControlPresetLayout.xbox(for: screen)
                : p.id == ControlPresetLayout.wasdID ? ControlPresetLayout.wasd(for: screen) : []
            if !fitted.isEmpty { controls = fitted }
        }
        return controls.map { c in
            var c = c
            c.id = UUID()
            c.nx = min(max(c.nx, 0.03), 0.97)
            c.ny = min(max(c.ny, 0.03), 0.97)
            c.scale = min(max(c.scale, 0.5), 3.0)
            return c
        }
    }
}

extension ControlPresetStore {
    /// A layout's zones as loaded: fresh ids (an id keys the zone's touch
    /// state), rectangles kept on screen.
    static func zones(of p: ControlPreset) -> [GestureZone] {
        (p.zones ?? []).map { z in
            var z = z
            z.id = UUID()
            z.w = min(max(z.w, 0.06), 1); z.h = min(max(z.h, 0.08), 1)
            z.x = min(max(z.x, 0), 1 - z.w); z.y = min(max(z.y, 0), 1 - z.h)
            return z
        }
    }
}

// MARK: - Persistence and overlay actions

/// Owns madeira-control-presets.json and applies layouts to TouchControlsModel.
/// Main thread only, like the overlay that drives it.
final class ControlPresetsModel: ObservableObject {
    static let shared = ControlPresetsModel()
    static let enabled = GamepadInput.flag("MADEIRA_CONTROL_PRESETS")
    /// Opt-in. "No madeira-controls.json" is not a fresh install: the file is
    /// only written once the controls or their visibility change, so an
    /// existing user who never touched them has none either and would get an
    /// 18-button overlay they did not ask for. Nothing on disk tells the two
    /// apart reliably, so the built-in is applied automatically only on request.
    static let xboxDefault = GamepadInput.optIn("MADEIRA_CONTROLS_XBOX_DEFAULT")

    @Published private(set) var store = ControlPresetStore()
    /// A file that exists and cannot be read is left untouched: saving is
    /// refused instead of overwriting it.
    private(set) var readOnly = false
    private var logged = 0

    private static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("madeira-control-presets.json")
    }

    private init() {
        guard let d = try? Data(contentsOf: Self.url) else { return }
        do {
            store = try ControlPresetStore.decoded(d)
        } catch {
            readOnly = true
            log("unreadable file kept, saving disabled: \(error.localizedDescription)")
        }
    }

    /// The controller built-in needs touch XInput; without it its buttons are inert.
    private static var touchPad: Bool { MainActor.assumeIsolated { GamepadInput.touchEnabled } }

    /// What the layout menu lists.
    var available: [ControlPreset] {
        ControlPresetStore.builtIns.filter { $0.id != ControlPresetLayout.xboxID || Self.touchPad } + store.user
    }

    var active: ControlPreset? { TouchControlsModel.shared.layoutID.flatMap { store.preset($0) } }

    /// On-screen controls that no layout holds: switching away would lose them.
    var currentIsUnsaved: Bool {
        let m = TouchControlsModel.shared
        return m.layoutID == nil && (!m.controls.isEmpty || !GestureZonesModel.shared.zones.isEmpty)
    }

    /// With MADEIRA_CONTROLS_XBOX_DEFAULT=1, a user with no madeira-controls.json gets the controller layout the
    /// first time the landscape overlay appears.
    var defaultPending: Bool {
        TouchControlsModel.shared.needsDefaultLayout && Self.enabled && Self.xboxDefault && Self.touchPad
    }

    private func log(_ line: String) {
        guard logged < 64 else { return }
        logged += 1
        fputs("[controls-layout] ml1970 \(line)\n", stderr)
    }

    @discardableResult private func persist() -> Bool {
        guard !readOnly else { return false }
        do {
            try store.encoded().write(to: Self.url, options: .atomic)
            return true
        } catch {
            log("write failed: \(error.localizedDescription)")
            return false
        }
    }

    /// The landscape screen the overlay is laid out on.
    static func currentScreen() -> ControlPresetScreen {
        let window = UIApplication.shared.phoneScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
        guard let window, window.bounds.width > 0 else { return .referencePhone }
        let i = window.safeAreaInsets
        let s = ControlPresetScreen(width: Double(window.bounds.width), height: Double(window.bounds.height),
                                    left: Double(i.left), right: Double(i.right),
                                    top: Double(i.top), bottom: Double(i.bottom))
        return s.landscape
    }

    /// Never over a layout the user already has: only when no controls file existed.
    func applyDefaultIfNeeded(screen: ControlPresetScreen) {
        let m = TouchControlsModel.shared
        guard m.needsDefaultLayout else { return }
        let apply = defaultPending && m.controls.isEmpty
        m.needsDefaultLayout = false
        guard apply else { return }
        load(ControlPresetLayout.xboxID, screen: screen, reason: "new-user-default")
    }

    /// Replace the on-screen layout with this one.
    func load(_ id: String, screen: ControlPresetScreen, reason: String = "chosen") {
        guard let p = store.preset(id) else { return }
        let m = TouchControlsModel.shared
        let controls = ControlPresetStore.layout(of: p, screen: screen)
        m.selected = nil
        m.controls = controls
        GestureZonesModel.shared.selected = nil
        GestureZonesModel.shared.zones = ControlPresetStore.zones(of: p)
        m.layoutID = p.id
        log("loaded layout=\(ControlPresetStore.isBuiltIn(p.id) ? p.id : "custom") controls=\(controls.count) reason=\(reason)")
    }

    /// Keep the unsaved on-screen controls as the next "Custom Layout N".
    @discardableResult func keepCurrent() -> Bool {
        guard !readOnly else { return false }
        let m = TouchControlsModel.shared
        var s = store
        guard case .created(let id) = s.save(name: s.nextCustomName(), controls: m.controls,
                                             zones: GestureZonesModel.shared.zones) else { return false }
        store = s
        m.layoutID = id
        persist()
        log("kept on-screen controls as a custom layout controls=\(m.controls.count)")
        return true
    }

    /// "Create new layout": an empty custom layout, made active, opened in the editor.
    @discardableResult func createLayout() -> Bool {
        guard !readOnly else { return false }
        var s = store
        guard case .created(let id) = s.save(name: s.nextCustomName(), controls: []) else { return false }
        store = s
        persist()
        let m = TouchControlsModel.shared
        m.selected = nil
        m.controls = []
        GestureZonesModel.shared.selected = nil
        GestureZonesModel.shared.zones = []
        m.layoutID = id
        m.visible = true
        m.editing = true
        log("created custom layout")
        return true
    }

    /// Copy a layout (a built-in too) as a new custom layout and make the copy
    /// the active one. A built-in's copy is laid out for this screen first.
    @discardableResult func duplicate(_ id: String) -> Bool {
        guard !readOnly, let p = store.preset(id) else { return false }
        var s = store
        let controls = ControlPresetStore.layout(of: p, screen: Self.currentScreen())
        let zones = ControlPresetStore.zones(of: p)
        guard case .created(let newID) = s.save(name: s.copyName(of: p.name), controls: controls, zones: zones) else { return false }
        store = s
        persist()
        load(newID, screen: Self.currentScreen(), reason: "duplicate")
        return true
    }

    /// Rename a custom layout.
    func rename(_ id: String, to name: String) -> ControlPresetStore.RenameResult {
        guard !readOnly else { return .refusedBuiltIn }
        var s = store
        let r = s.rename(id: id, to: name)
        if r == .renamed { store = s; persist(); log("renamed custom layout") }
        return r
    }

    /// Delete a custom layout. The on-screen copy of a deleted active layout
    /// becomes the controller layout, or stays as unsaved controls without it.
    @discardableResult func delete(_ id: String) -> Bool {
        guard !readOnly else { return false }
        var s = store
        guard s.delete(id: id) else { return false }
        store = s
        persist()
        log("deleted custom layout")
        let m = TouchControlsModel.shared
        if m.layoutID == id {
            if Self.touchPad { load(ControlPresetLayout.xboxID, screen: Self.currentScreen(), reason: "deleted") }
            else { m.layoutID = nil }
        }
        return true
    }

    /// An edit session ended. Edits to a custom layout are written back to it;
    /// a built-in stays as shipped, so an edited copy of one becomes unsaved
    /// controls that the menu offers to keep before switching away.
    func editingEnded(baseline: [TouchControl], zoneBaseline: [GestureZone]) {
        guard Self.enabled else { return }
        let m = TouchControlsModel.shared
        guard let id = m.layoutID else { return }
        if ControlPresetStore.isBuiltIn(id) {
            if baseline != m.controls || zoneBaseline != GestureZonesModel.shared.zones {
                m.layoutID = nil
                log("edited built-in kept as unsaved controls=\(m.controls.count)")
            }
            return
        }
        var s = store
        guard !readOnly, s.overwrite(id: id, controls: m.controls, zones: GestureZonesModel.shared.zones) else { return }
        store = s
        persist()
        log("saved custom layout controls=\(m.controls.count)")
    }
}

// MARK: - Layout menu (landscape overlay, library session menu)

/// The layout menu: the controller built-in, the user's custom layouts,
/// "Create new layout" (opens the editor on an empty layout) and deleting the
/// active custom layout. Shown only while touch controls are on. `.glass` is
/// the overlay's round top-bar button; `.row` is a labelled row of the library
/// session's Session menu.
struct ControlLayoutMenu: View {
    enum Style { case glass, row, card }

    @ObservedObject private var presets = ControlPresetsModel.shared
    @ObservedObject private var m = TouchControlsModel.shared
    private let style: Style
    /// Called after a layout was loaded, created or deleted, with true when the
    /// editor was opened (a library session saves the game's profile, and closes
    /// its menu to show the editor).
    private let didChoose: ((_ openedEditor: Bool) -> Void)?
    /// The card style's "Edit this layout" item (the Session menu's Edit controls tile does the same).
    private let onEdit: (() -> Void)?

    init(style: Style = .glass, onEdit: (() -> Void)? = nil, didChoose: ((_ openedEditor: Bool) -> Void)? = nil) {
        self.style = style
        self.onEdit = onEdit
        self.didChoose = didChoose
    }

    private enum Choice: Equatable { case load(String), create }
    @State private var pending: Choice?
    @State private var confirmDelete: ControlPreset?
    @State private var renaming: ControlPreset?
    @State private var renameText = ""
    @State private var renameProblem: String?

    var body: some View {
        Group {
            if style == .row {
                LabeledContent("Controller layout") { menu }
            } else if style == .card {
                menu.buttonStyle(.plain)
            } else {
                menu
            }
        }
        .alert("Keep the current controls?", isPresented: shown($pending)) {
            if !presets.readOnly {
                Button("Keep as \u{201C}\(presets.store.nextCustomName())\u{201D}") {
                    let choice = pending
                    pending = nil
                    presets.keepCurrent()
                    perform(choice)
                }
            }
            Button("Replace", role: .destructive) {
                let choice = pending
                pending = nil
                perform(choice)
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text("The controls on screen are not saved in a layout.")
        }
        .alert("Rename layout", isPresented: shown($renaming)) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                guard let p = renaming else { return }
                renaming = nil
                switch presets.rename(p.id, to: renameText) {
                case .renamed: didChoose?(false)
                case .refusedTaken: renameProblem = "Another layout already has that name."
                case .refusedEmpty: renameProblem = "A layout needs a name."
                case .refusedBuiltIn: renameProblem = "Built-in layouts keep their names. Copy it first."
                }
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert("Could not rename", isPresented: Binding(get: { renameProblem != nil },
                                                        set: { if !$0 { renameProblem = nil } })) {
            Button("OK", role: .cancel) { renameProblem = nil }
        } message: {
            Text(renameProblem ?? "")
        }
        .alert("Delete \u{201C}\(confirmDelete?.name ?? "")\u{201D}?", isPresented: shown($confirmDelete)) {
            Button("Delete", role: .destructive) {
                if let p = confirmDelete, presets.delete(p.id) { didChoose?(false) }
                confirmDelete = nil
            }
            Button("Cancel", role: .cancel) { confirmDelete = nil }
        }
    }

    private var menu: some View {
        Menu {
            Section("Controller layout") {
                ForEach(presets.available) { p in
                    Button { request(.load(p.id)) } label: {
                        if m.layoutID == p.id { Label(p.name, systemImage: "checkmark") }
                        else if ControlPresetStore.isBuiltIn(p.id) { Label(p.name, systemImage: "gamecontroller") }
                        else { Text(p.name) }
                    }
                }
            }
            if let onEdit {
                Button("Edit this layout", systemImage: "slider.horizontal.3", action: onEdit)
            }
            if !presets.readOnly {
                Button("Create new layout", systemImage: "plus") { request(.create) }
            }
            if let a = presets.active, !presets.readOnly {
                Button("Copy \u{201C}\(a.name)\u{201D}", systemImage: "plus.square.on.square") {
                    if presets.duplicate(a.id) { didChoose?(false) }
                }
            }
            if let a = presets.active, !ControlPresetStore.isBuiltIn(a.id), !presets.readOnly {
                Button("Rename\u{2026}", systemImage: "pencil") {
                    renameText = a.name
                    renaming = a
                }
                Button("Delete \u{201C}\(a.name)\u{201D}", systemImage: "trash", role: .destructive) {
                    confirmDelete = a
                }
            }
        } label: {
            switch style {
            case .glass:
                // Same look as the overlay's glass buttons; stroke glyph only.
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(GlassShape(circle: true))
            case .row:
                HStack(spacing: 4) {
                    Text(presets.active?.name ?? "Custom")
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            case .card:
                // A full-width card on the Session menu's main page, in the same fill as the FPS and Aspect cards.
                HStack {
                    Text("Touch layout").foregroundStyle(.primary)
                    Spacer()
                    HStack(spacing: 4) {
                        Text(presets.active?.name ?? "Custom")
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }.foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
            }
        }
        .accessibilityLabel("Controller layout")
    }

    private func shown<T>(_ b: Binding<T?>) -> Binding<Bool> {
        Binding(get: { b.wrappedValue != nil }, set: { if !$0 { b.wrappedValue = nil } })
    }

    private func request(_ choice: Choice) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if presets.currentIsUnsaved { pending = choice } else { perform(choice) }
    }

    private func perform(_ choice: Choice?) {
        switch choice {
        case .load(let id):
            presets.load(id, screen: ControlPresetsModel.currentScreen())
            didChoose?(false)
        case .create:
            if presets.createLayout() { didChoose?(true) }
        case nil: break
        }
    }
}

// MARK: - (layout-manager) Touch layouts outside a game
//
// Sambecat's Discord suggestion (Dec 8 2026): reuse a layout on another game without the
// jank, rename layouts, and set them up without being in a game. Everything here is behind
// env.MADEIRA_LAYOUT_MANAGER = 1 (madeira.cfg, off by default):
//  - the game page's While playing section gets a "Touch layout" row (pick a layout for this
//    game before it starts) and "Manage layouts" (this sheet);
//  - a game whose controls came from a custom layout loads that layout's CURRENT buttons and
//    zones when it starts (Library.swift), so an edit made anywhere reaches every game using it;
//  - Edit opens the usual controls editor over a dark screen, outside any game.

extension ControlPresetsModel {
    static var managerEnabled: Bool { enabled && MadeiraConfig.flag("MADEIRA_LAYOUT_MANAGER", fallback: true) }

    /// Copy a layout as a new custom one without touching the on-screen controls.
    @discardableResult func copyQuietly(_ id: String) -> String? {
        guard !readOnly, let p = store.preset(id) else { return nil }
        var s = store
        guard case .created(let newID) = s.save(name: s.copyName(of: p.name),
                                                controls: ControlPresetStore.layout(of: p, screen: Self.currentScreen()),
                                                zones: ControlPresetStore.zones(of: p)) else { return nil }
        store = s
        persist()
        log("copied layout (manager)")
        return newID
    }

    /// A game's own controls kept as the next "Custom Layout N", without touching the on-screen controls.
    func keepQuietly(controls: [TouchControl], zones: [GestureZone]) -> Bool {
        guard !readOnly else { return false }
        var s = store
        guard case .created = s.save(name: s.nextCustomName(), controls: controls, zones: zones) else { return false }
        let before = store
        store = s
        guard persist() else { store = before; return false }
        log("kept a game's own controls (manager)")
        return true
    }

    /// An empty custom layout, without touching the on-screen controls.
    func createQuietly() -> String? {
        guard !readOnly else { return nil }
        var s = store
        guard case .created(let id) = s.save(name: s.nextCustomName(), controls: []) else { return nil }
        store = s
        persist()
        log("created custom layout (manager)")
        return id
    }
}

/// Editing a custom layout outside a game: the on-screen controls are put aside, the layout
/// is loaded into the editor, and when Done ends the edit (TouchControlsModel.editing) the
/// edit is written to the layout (editingEnded) and the old controls come back.
enum OfflineLayoutEdit {
    private static var saved: (controls: [TouchControl], zones: [GestureZone], layout: String?, visible: Bool)?

    static func start(_ id: String) {
        let presets = ControlPresetsModel.shared
        let library = LibraryModel.shared
        guard ControlPresetsModel.managerEnabled, !presets.readOnly, saved == nil,
              !ControlPresetStore.isBuiltIn(id), presets.store.preset(id) != nil,
              library.current == nil, library.preparing == nil else { return }
        let m = TouchControlsModel.shared
        saved = (m.controls, GestureZonesModel.shared.zones, m.layoutID, m.visible)
        // First: while it is on, the shared layout's files are not written (the edit goes to the layout).
        m.offlineEdit = true
        presets.load(id, screen: ControlPresetsModel.currentScreen(), reason: "offline-edit")
        m.visible = true
        TouchControlsHost.attach()
        m.editing = true
        fputs("[controls-layout] offline edit start\n", stderr)
    }

    /// Called once the edit has been written back.
    static func finish() {
        guard let s = saved else { return }
        saved = nil
        let m = TouchControlsModel.shared
        m.offlineEdit = false
        m.selected = nil
        m.controls = s.controls
        GestureZonesModel.shared.selected = nil
        GestureZonesModel.shared.zones = s.zones
        m.layoutID = s.layout
        m.visible = s.visible
        fputs("[controls-layout] offline edit done\n", stderr)
    }
}

/// The game page's "Touch layout" row: which saved layout this game starts with.
struct GameTouchLayoutRow: View {
    @Binding var entry: LibraryEntry
    let save: () -> Void
    @ObservedObject private var presets = ControlPresetsModel.shared
    @State private var manage = false
    /// The layout picked while the game has controls that no layout holds: ask first, as in the game.
    @State private var pending: ControlPreset?

    /// This game's controls are only in its entry: picking a layout would lose them.
    private var hasOwn: Bool {
        presets.store.resolvedID(entry.controlLayout) == nil
            && TouchPadRelease.on && (entry.controls?.isEmpty == false || entry.zones?.isEmpty == false)
    }
    private func request(_ p: ControlPreset) {
        if hasOwn { pending = p } else { use(p) }
    }

    var body: some View {
        Group {
            Menu {
                ForEach(presets.available) { p in
                    Button { request(p) } label: {
                        if entry.controlLayout == p.id { Label(p.name, systemImage: "checkmark") } else { Text(p.name) }
                    }
                }
            } label: {
                LabeledContent("Touch layout") {
                    Text(presets.store.preset(entry.controlLayout ?? "")?.name ?? (entry.controls?.isEmpty == false ? "This game's own" : "None"))
                }
            }
            Button("Manage layouts", systemImage: "square.stack.3d.up") { manage = true }
                .alert("Keep the current controls?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                       presenting: pending) { p in
                    if !presets.readOnly {
                        Button("Keep as \u{201C}\(presets.store.nextCustomName())\u{201D}") {
                            if presets.keepQuietly(controls: entry.controls ?? [], zones: entry.zones ?? []) { use(p) }
                        }
                    }
                    Button("Replace", role: .destructive) { use(p) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("The controls on screen are not saved in a layout.")
                }
                .presents(PresentOnce.on) { layoutsSheet($0) }
        }
        .presents(!PresentOnce.on) { layoutsSheet($0) }
    }

    /// The layouts sheet, on the Manage layouts row: the Group is two rows (PresentOnce).
    private func layoutsSheet(_ row: some View) -> some View {
        row
        .sheet(isPresented: $manage) {
            TouchLayoutsManager(currentForGame: entry.controlLayout) { p in
                guard hasOwn else { use(p); return }
                // The question shows once the sheet is gone.
                manage = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { pending = p }
            }
        }
    }

    private func use(_ p: ControlPreset) {
        entry.controlLayout = p.id
        entry.controls = ControlPresetStore.layout(of: p, screen: ControlPresetsModel.currentScreen())
        entry.zones = ControlPresetStore.zones(of: p)
        entry.touchControls = true
        save()
        fputs("[controls-layout] game uses layout=\(ControlPresetStore.isBuiltIn(p.id) ? p.id : "custom")\n", stderr)
    }
}

/// Every layout: use it for this game, edit, copy, rename, delete. No game needs to run.
struct TouchLayoutsManager: View {
    var currentForGame: String?
    var useForGame: ((ControlPreset) -> Void)?
    @ObservedObject private var presets = ControlPresetsModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var renaming: ControlPreset?
    @State private var renameText = ""
    @State private var problem: String?
    @State private var confirmDelete: ControlPreset?

    init(currentForGame: String? = nil, useForGame: ((ControlPreset) -> Void)? = nil) {
        self.currentForGame = currentForGame
        self.useForGame = useForGame
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(presets.available) { p in row(p) }
                } footer: {
                    Text("Layouts belong to the app, not to one game. Edit one here and every game that uses it gets the change the next time it starts.")
                }
                if !presets.readOnly {
                    Section {
                        Button("New layout", systemImage: "plus") {
                            if let id = presets.createQuietly() { OfflineLayoutEdit.start(id) }
                        }
                    }
                }
            }
            .navigationTitle("Touch Layouts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .alert("Rename layout", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                guard let p = renaming else { return }
                renaming = nil
                switch presets.rename(p.id, to: renameText) {
                case .renamed: break
                case .refusedTaken: problem = "Another layout already has that name."
                case .refusedEmpty: problem = "A layout needs a name."
                case .refusedBuiltIn: problem = "Built-in layouts keep their names. Copy it first."
                }
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert("Could not rename", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) { problem = nil }
        } message: { Text(problem ?? "") }
        .alert("Delete \u{201C}\(confirmDelete?.name ?? "")\u{201D}?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("Delete", role: .destructive) {
                if let p = confirmDelete { presets.delete(p.id) }
                confirmDelete = nil
            }
            Button("Cancel", role: .cancel) { confirmDelete = nil }
        } message: { Text("Games that use it keep their own copy of its buttons.") }
    }

    private func row(_ p: ControlPreset) -> some View {
        let builtIn = ControlPresetStore.isBuiltIn(p.id)
        return Menu {
            if let useForGame {
                Button("Use for this game", systemImage: "checkmark.circle") { useForGame(p) }
            }
            if !builtIn {
                Button("Edit", systemImage: "slider.horizontal.3") { OfflineLayoutEdit.start(p.id) }
            }
            if !presets.readOnly {
                Button("Copy", systemImage: "plus.square.on.square") { presets.copyQuietly(p.id) }
            }
            if !builtIn, !presets.readOnly {
                Button("Rename\u{2026}", systemImage: "pencil") { renameText = p.name; renaming = p }
                Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = p }
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name).foregroundStyle(Color.primary)
                    Text(builtIn ? "Built-in" : "\(p.controls.count) buttons, \(p.zones?.count ?? 0) zones")
                        .font(.caption).foregroundStyle(Color.secondary)
                }
                Spacer()
                if currentForGame == p.id { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
            }
            .contentShape(Rectangle())
        }
    }
}
