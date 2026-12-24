import Foundation
import SwiftUI
import UIKit

// MARK: - Pure touch state (also compiled by the host regression test)
struct GamepadSample: Equatable, Sendable {
    var buttons: UInt16 = 0
    var lt: UInt8 = 0, rt: UInt8 = 0
    var lx: Int16 = 0, ly: Int16 = 0, rx: Int16 = 0, ry: Int16 = 0

    static func axis(_ value: Double) -> Int16 {
        guard value.isFinite else { return 0 }
        let v = max(-1, min(1, value))
        return Int16((v * (v < 0 ? 32768 : 32767)).rounded())
    }

    /// Same arbitration as the fork: a physical stick outside its XInput
    /// dead zone wins; otherwise use a deflected touch stick. A resting touch
    /// stick must not erase a small physical deflection.
    static func merge(physical p: Self, touch t: Self) -> Self {
        var result = p
        result.buttons |= t.buttons
        result.lt = max(p.lt, t.lt); result.rt = max(p.rt, t.rt)
        if hypot(Double(p.lx), Double(p.ly)) <= 7849 && (t.lx != 0 || t.ly != 0) {
            result.lx = t.lx; result.ly = t.ly
        }
        if hypot(Double(p.rx), Double(p.ry)) <= 8689 && (t.rx != 0 || t.ry != 0) {
            result.rx = t.rx; result.ry = t.ry
        }
        return result
    }
}

enum TouchPadAction {
    static let buttons: [String: UInt16] = [
        "A": 0x1000, "B": 0x2000, "X": 0x4000, "Y": 0x8000,
        "D↑": 1, "D↓": 2, "D←": 4, "D→": 8,
        "LB": 0x0100, "RB": 0x0200, "L3": 0x0040, "R3": 0x0080,
        "Menu": 0x0010, "View": 0x0020, "Guide": 0x0400
    ]
    static func supported(_ name: String) -> Bool {
        buttons[name] != nil || ["LT", "RT", "LS", "RS", dpad8].contains(name)
    }

    // touch-dpad8 (Dec 21 2026, Discord player Anji Mito's "An Eight way D-pad"; the maintainer's go):
    // one round D-pad control that reads the thumb's angle from its centre and snaps it to
    // eight directions; a diagonal holds two D-pad buttons at once (up+right = 1|8), as a
    // real pad's rocker does. The thumb can roll between directions without lifting.
    // The four single D↑/D↓/D←/D→ buttons are unchanged (one finger = one direction).
    // Off: env.MADEIRA_TOUCH_DPAD8 = 0 hides it from the Controller list (saved ones still work).
    static let dpad8 = "D8"

    // pad-latch (Dec 21 2026, Discord player Rain's "hold-hold function (toggle)"; the maintainer's go):
    // a controller button with Latch on is pressed by one tap and let go by the next, like the
    // key and mouse buttons' Latch. Sticks and the 8-way D-pad are directional and never latch.
    // Off: env.MADEIRA_PAD_LATCH = 0 (or env.MADEIRA_BUTTON_LATCH = 0) hides it and ignores saved ones.
    static func latchable(_ name: String) -> Bool { supported(name) && !["LS", "RS", dpad8].contains(name) }
    // touch-pad-min-hold (Dec 22 2026; the idea, "TouchTapLatch", from upstream Madeira PR 681 by
    // Muhammad Mugni Hadi): the game reads player 1 as a snapshot, so a tap shorter than the time
    // between two of its reads was never seen (33 ms apart at 30 fps, more in a slow scene). A quick
    // tap on a controller button now stays down for this long, like the key buttons' minimum hold.
    // Sticks follow the finger and are never held.
    static let defaultMinimumHoldMs = 60.0
    /// `env.MADEIRA_TOUCH_PAD_MIN_HOLD_MS`: 0 to 500 in milliseconds (0 = off), anything else the default.
    static func minimumHold(_ raw: String?) -> Double {
        let ms = raw.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? defaultMinimumHoldMs
        return (ms.isFinite && ms >= 0 && ms <= 500 ? ms : defaultMinimumHoldMs) / 1000
    }
    /// Seconds a lifted button still has to stay down after being held for `held` seconds.
    static func remainingHold(_ name: String, held: Double, minimum: Double) -> Double {
        guard supported(name), !["LS", "RS"].contains(name), held.isFinite else { return 0 }
        return max(0, minimum - max(0, held))
    }

    /// Fraction of the control's radius the thumb must leave the centre before a direction counts.
    static let dpad8DeadZone = 0.25
    /// D-pad bits clockwise from up: up, up+right, right, down+right, down, down+left, left, up+left.
    static let dpad8Bits: [UInt16] = [1, 1 | 8, 8, 2 | 8, 2, 2 | 4, 4, 1 | 4]
    /// The sector 0...7 (0 = up, clockwise) for a vector with y UP, or -1 inside the dead zone.
    static func dpad8Sector(x: Double, y: Double) -> Int {
        guard x.isFinite, y.isFinite, hypot(x, y) >= dpad8DeadZone else { return -1 }
        var a = atan2(x, y) * 180 / .pi
        if a < 0 { a += 360 }
        return Int((a + 22.5) / 45) % 8
    }
    static func vector(x: Double, y: Double) -> (Double, Double) {
        guard x.isFinite && y.isFinite else { return (0, 0) }
        let length = max(1, hypot(x, y))
        return (x / length, y / length)
    }
    static func sample(_ name: String, x: Double = 0, y: Double = 0) -> GamepadSample {
        var result = GamepadSample()
        result.buttons = buttons[name] ?? 0
        if name == dpad8 {
            let k = dpad8Sector(x: x, y: y)
            result.buttons = k < 0 ? 0 : dpad8Bits[k]
            return result
        }
        if name == "LT" { result.lt = 255 }
        if name == "RT" { result.rt = 255 }
        let (x, y) = vector(x: x, y: y)
        if name == "LS" { result.lx = GamepadSample.axis(x); result.ly = GamepadSample.axis(y) }
        if name == "RS" { result.rx = GamepadSample.axis(x); result.ry = GamepadSample.axis(y) }
        return result
    }
}

struct TouchGamepadState {
    private struct Hold { var control: UUID; var value: GamepadSample }
    private var allowed = Set<UUID>()
    private var holds: [UUID: Hold] = [:]
    private var suspendedConnection = false
    private(set) var acceptingInput = true
    /// Player 1 stays connected at rest for the whole session, even with no
    /// visible touch control (GamepadInput.reserveSessionSlot). Layout changes
    /// and lifecycle clearing release holds but keep the reservation.
    var reserved = false
    var connected: Bool { reserved || (!allowed.isEmpty && (acceptingInput || suspendedConnection)) }

    mutating func configure(_ controls: Set<UUID>, acceptingInput: Bool = true) {
        // Menus temporarily suppress controls, not the controller identity.
        // Preserve an already exposed pad, without connecting one early while
        // the session is still launching. Hiding/removing all controls disconnects.
        suspendedConnection = connected && !controls.isEmpty && !acceptingInput
        self.acceptingInput = acceptingInput
        allowed = controls
        // Layout changes invalidate all in-flight gestures, including remaps
        // which preserve the control's ID.
        clear()
    }
    mutating func update(owner: UUID, control: UUID, value: GamepadSample?) {
        guard acceptingInput, allowed.contains(control), let value else { holds[owner] = nil; return }
        holds[owner] = Hold(control: control, value: value)
    }
    mutating func clear() { holds.removeAll() }
    var sample: GamepadSample {
        var result = GamepadSample()
        for hold in holds.values {
            let s = hold.value
            result.buttons |= s.buttons
            result.lt = max(result.lt, s.lt); result.rt = max(result.rt, s.rt)
            // Duplicate stick controls choose the stronger vector; lexical
            // tie-breaking makes equal opposite inputs deterministic.
            func stronger(_ x: Int16, _ y: Int16, _ a: Int16, _ b: Int16) -> Bool {
                let n = Int64(x) * Int64(x) + Int64(y) * Int64(y)
                let m = Int64(a) * Int64(a) + Int64(b) * Int64(b)
                return n > m || (n == m && (x > a || (x == a && y > b)))
            }
            if stronger(s.lx, s.ly, result.lx, result.ly) { result.lx = s.lx; result.ly = s.ly }
            if stronger(s.rx, s.ry, result.rx, result.ry) { result.rx = s.rx; result.ry = s.ry }
        }
        return result
    }
}
// MARK: - UIKit touch lifetime

/// UIKit supplies explicit cancellation and independent finger identities;
/// SwiftUI's DragGesture.onEnded alone cannot release every interrupted press.
struct TouchPadSurface: UIViewRepresentable {
    let control: UUID
    let action: String
    var latch = false
    let changed: (CGSize, Bool) -> Void
    func makeUIView(context: Context) -> TouchPadView { TouchPadView() }
    func updateUIView(_ view: TouchPadView, context: Context) {
        view.configure(control: control, action: action, latch: latch, changed: changed)
    }
    static func dismantleUIView(_ view: TouchPadView, coordinator: ()) { view.releaseAll() }
}

final class TouchPadView: UIView {
    private struct Finger { var owner: UUID; var start: CGPoint; var beganAt = CACurrentMediaTime() }
    private var fingers: [ObjectIdentifier: Finger] = [:]
    private var control = UUID()
    private var action = ""
    private var changed: ((CGSize, Bool) -> Void)?
    private var previousSize = CGSize.zero
    /// pad-latch: Latch is on for this button, and whether it is held down now (its own hold owner).
    private var latch = false
    private var latched = false
    private let latchOwner = UUID()

    init() {
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
            name: UIApplication.willResignActiveNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NotificationCenter.default.removeObserver(self) }
    func configure(control: UUID, action: String, latch: Bool = false, changed: @escaping (CGSize, Bool) -> Void) {
        let latch = latch && TouchPadAction.latchable(action)
        if self.control != control || self.action != action || self.latch != latch { releaseAll() }
        self.control = control; self.action = action; self.latch = latch; self.changed = changed
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if previousSize != bounds.size { releaseAll(); previousSize = bounds.size }
    }
    override func didMoveToWindow() { super.didMoveToWindow(); if window == nil { releaseAll() } }
    @objc private func interrupted() { releaseAll(); changed?(.zero, false) }
    func releaseAll() {
        for finger in fingers.values {
            GamepadInput.shared.touch(owner: finger.owner, control: control, value: nil)
        }
        fingers.removeAll()
        if latched {
            latched = false
            GamepadInput.shared.touch(owner: latchOwner, control: control, value: nil)
            changed?(.zero, false)
            LogStore.shared.log("[pad-latch] off (released) pad=\(action)")
        }
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if latch {
            // pad-latch: the first finger down flips it; lifts and further fingers do nothing.
            guard fingers.isEmpty, UIApplication.shared.applicationState == .active else { return }
            for touch in touches { fingers[ObjectIdentifier(touch)] = Finger(owner: UUID(), start: .zero) }
            latched.toggle()
            GamepadInput.shared.touch(owner: latchOwner, control: control,
                                      value: latched ? TouchPadAction.sample(action) : nil)
            changed?(.zero, latched)
            LogStore.shared.log("[pad-latch] \(latched ? "on" : "off") pad=\(action)")
            return
        }
        for touch in touches {
            fingers[ObjectIdentifier(touch)] = Finger(owner: UUID(), start: touch.location(in: self))
        }
        update(touches)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { if !latch { update(touches) } }
    private func update(_ touches: Set<UITouch>) {
        guard UIApplication.shared.applicationState == .active else { interrupted(); return }
        for touch in touches {
            guard let finger = fingers[ObjectIdentifier(touch)] else { continue }
            let point = touch.location(in: self)
            // touch-dpad8: the 8-way D-pad reads from its own centre, so the first touch on a
            // corner is already that diagonal; sticks read from where the finger landed.
            let eight = action == TouchPadAction.dpad8
            let origin = eight ? CGPoint(x: bounds.midX, y: bounds.midY) : finger.start
            let radius = max(1, bounds.width * (eight ? 0.5 : 0.35))
            let (x, y) = TouchPadAction.vector(x: Double((point.x - origin.x) / radius),
                                              y: Double((origin.y - point.y) / radius))
            GamepadInput.shared.touch(owner: finger.owner, control: control,
                value: TouchPadAction.sample(action, x: x, y: y))
            changed?(CGSize(width: x, height: -y), true)
        }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, lifted: true) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, lifted: false) }
    /// `lifted`: the finger came up by itself, so a short tap keeps its minimum hold; a cancelled one lets go now.
    private func finish(_ touches: Set<UITouch>, lifted: Bool) {
        if latch {
            for touch in touches { fingers[ObjectIdentifier(touch)] = nil }
            return            // a latched button stays down until the next tap
        }
        for touch in touches {
            guard let finger = fingers.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            let hold = lifted ? TouchPadAction.remainingHold(action, held: CACurrentMediaTime() - finger.beganAt,
                                                             minimum: GamepadInput.touchMinimumHold) : 0
            GamepadInput.shared.touch(owner: finger.owner, control: control, value: nil, after: hold)
        }
        if fingers.isEmpty { changed?(.zero, false) }
    }
}
