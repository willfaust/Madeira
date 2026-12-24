import Foundation
import SwiftUI
import UIKit

/// Gesture zones: invisible rectangles on screen where a gesture becomes input.
///
/// - A stick zone is a floating stick: the finger's landing point is the center,
///   and dragging from it deflects a controller stick (LS/RS) or a key stick
///   (WASD/arrows).
///
/// - A swipe zone turns a swipe into a short press of one input per direction
///   (D-pad by default), optionally limited to horizontal or vertical swipes,
///   and a tap into another.
///
/// - A look zone moves the mouse by the finger's motion, like a trackpad.
///
/// Zones sit under the touch controls: a control drawn over a zone keeps its
/// touches. They are edited in the controls editor, with the zone button.
// GestureZoneKind, SwipeDirections and GestureZone live in TouchControlPresets.swift's
// pure section: layouts store zones, and the host test compiles that section alone.

/// (touch-pad-release) No key or button stays down when its finger's lift never comes. Off: env.MADEIRA_TOUCH_PAD_RELEASE = 0.
enum TouchPadRelease {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_TOUCH_PAD_RELEASE") }
}

/// (hunt-game-fingers) One finger's press, drag or key ends only with that finger. Off: env.MADEIRA_HUNT_GAME_FINGERS = 0.
enum HuntGameFingers {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT_GAME_FINGERS") }
}

/// (hunt-touch-feel) "Haptic feedback" holds for zones and radial menus too and is kept when changed in a game; a latched
/// controller button follows a screen change. Off: env.MADEIRA_HUNT_TOUCH_FEEL = 0.
enum HuntTouchFeel {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT_TOUCH_FEEL") }
    static var haptics: Bool { !on || TouchControlsModel.shared.hapticsEnabled }
}

/// (hunt2-layout-editor) A zone dragged after a drag that was cut off starts where it is, and a session that ends with the
/// editor open keeps its edited controls as unsaved ones. Off: env.MADEIRA_HUNT2_LAYOUT_EDITOR = 0.
enum Hunt2LayoutEditor {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT2_LAYOUT_EDITOR") }
}

final class GestureZonesModel: ObservableObject {
    static let shared = GestureZonesModel()
    static let enabled = GamepadInput.flag("MADEIRA_GESTURE_ZONES")

    /// Saved once edits pause: a drag changes the zones every frame, and a file
    /// write per frame made moving a box lag.
    @Published var zones: [GestureZone] = [] { didSet { scheduleSave() } }
    /// The zones that feed the controller; the overlay reconfigures the pad
    /// only when this changes, not on every move.
    var padZoneIDs: Set<UUID> { Set(zones.filter(\.feedsPad).map(\.id)) }
    private var saveWork: DispatchWorkItem?
    private func scheduleSave() {
        guard !loading else { return }
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }
    @Published var selected: UUID?

    private var loading = false
    private static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("madeira-gesture-zones.json")
    }
    private init() {
        loading = true
        if let d = try? Data(contentsOf: Self.url),
           let z = try? JSONDecoder().decode([GestureZone].self, from: d) { zones = z }
        loading = false
    }
    private func save() {
        guard !loading, !TouchControlsModel.holdsGameLayout, !(TouchPadRelease.on && TouchControlsModel.shared.offlineEdit), let d = try? JSONEncoder().encode(zones) else { return }
        try? d.write(to: Self.url, options: .atomic)
    }

    func index(of id: UUID?) -> Int? { id.flatMap { id in zones.firstIndex { $0.id == id } } }
    func contains(_ p: CGPoint, in bounds: CGRect) -> Bool {
        Self.enabled && (TouchRingModel.shared.touch.isOpen
            || zones.contains { $0.contains(p, in: bounds.size) && ($0.ring == nil || TouchRingModel.enabled) })
    }
    /// Pinch in the editor: scales the selected zone about its centre.
    private var pinchBase: GestureZone?
    func pinch(_ factor: Double?) {
        guard let i = index(of: selected), zones[i].locked != true else { return }
        guard let f = factor else { pinchBase = nil; return }
        if pinchBase == nil { pinchBase = zones[i] }
        guard let b = pinchBase else { return }
        let w = min(max(b.w * f, 0.06), 1), h = min(max(b.h * f, 0.08), 1)
        zones[i].w = w; zones[i].h = h
        zones[i].x = min(max(b.x + (b.w - w) / 2, 0), 1 - w)
        zones[i].y = min(max(b.y + (b.h - h) / 2, 0), 1 - h)
    }
    func add() {
        var z = GestureZone()
        // A second zone defaults to the right half, as a look or right stick area.
        if zones.contains(where: { $0.x < 0.5 }) { z.x = 0.6; z.stick = .pad("RS") }
        zones.append(z)
        selected = z.id
    }
}

// MARK: - Touch handling

struct GestureZoneSurface: UIViewRepresentable {
    let zone: GestureZone
    func makeUIView(context: Context) -> GestureZoneView { GestureZoneView() }
    func updateUIView(_ view: GestureZoneView, context: Context) { view.configure(zone) }
    static func dismantleUIView(_ view: GestureZoneView, coordinator: ()) { view.releaseAll() }
}

final class GestureZoneView: UIView {
    private struct Finger {
        var owner = UUID()
        var origin: CGPoint
        var last: CGPoint
        var began: TimeInterval
        var swiped = false
        var stickDir = -1
        var thresholdOn = false
        var thresholdOwner = UUID()   // its own pad hold, so it does not replace the stick's
        /// (look-click-sides) The mouse button of the side this finger landed in, whether it is
        /// still waiting for the hold, and whether the button is down.
        var side: ControlAction?
        var sidePending = false
        var sidePressed = false
    }
    private var fingers: [ObjectIdentifier: Finger] = [:]
    /// The one finger that drives a stick or look zone; later fingers are ignored.
    private var driver: ObjectIdentifier?
    private var zone = GestureZone()
    private var carryX = 0.0, carryY = 0.0
    /// (swipe-count) The number the last swipe pressed, 1...countTo.
    private var countValue = 1

    init() {
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
            name: UIApplication.willResignActiveNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NotificationCenter.default.removeObserver(self); stickTimer?.invalidate() }

    func configure(_ z: GestureZone) {
        if z.kind != zone.kind || z.stick != zone.stick || z.mouseStick != zone.mouseStick || z.thresholdAction != zone.thresholdAction { releaseAll() }
        if z.countTo != zone.countTo { countValue = 1 }
        zone = z
    }
    override func didMoveToWindow() { super.didMoveToWindow(); if window == nil { releaseAll() } }
    @objc private func interrupted() { releaseAll() }

    func releaseAll() {
        for f in fingers.values { release(f) }
        fingers.removeAll()
        driver = nil
        stopMouseStick()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let p = t.location(in: self)
            let key = ObjectIdentifier(t)
            fingers[key] = Finger(origin: p, last: p, began: t.timestamp)
            if zone.kind != .swipe, driver == nil { driver = key }
            if key == driver, let a = clickSide(p) {
                fingers[key]?.side = a
                fingers[key]?.sidePending = true
                let began = t.timestamp
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.sideHold) { [weak self] in self?.sideHoldFired(key, began) }
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard UIApplication.shared.applicationState == .active else { releaseAll(); return }
        for t in touches {
            let key = ObjectIdentifier(t)
            guard var f = fingers[key] else { continue }
            let p = t.location(in: self)
            switch zone.kind {
            case .stick where key == driver: moveStick(&f, p)
            case .look where key == driver:
                if f.sidePending {
                    // Held still in a click side: no camera motion until the hold fires or the finger
                    // moves past the slop (then it is a plain look and no button is pressed).
                    guard hypot(p.x - f.origin.x, p.y - f.origin.y) > Self.sideSlop else { continue }
                    f.sidePending = false; f.side = nil
                }
                look(&f, p)
            case .swipe: swipe(&f, p)
            default: break
            }
            f.last = p
            fingers[key] = f
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, tapAllowed: true) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, tapAllowed: false) }

    private func finish(_ touches: Set<UITouch>, tapAllowed: Bool) {
        for t in touches {
            let key = ObjectIdentifier(t)
            guard let f = fingers.removeValue(forKey: key) else { continue }
            if zone.kind == .swipe, tapAllowed, !f.swiped,
               hypot(f.last.x - f.origin.x, f.last.y - f.origin.y) < 12, t.timestamp - f.began < 0.3 {
                pulse(zone.tap)
            }
            if f.sidePending, tapAllowed, zone.sideTapClicks == true, let a = f.side {
                pulse(a)
                LogStore.shared.log("[ctl-look-sides] tap \(a == .mouseLeft ? "left" : "right")")
            }
            release(f)
            if key == driver { driver = nil; carryX = 0; carryY = 0; stopMouseStick() }
        }
    }

    private func release(_ f: Finger) {
        if zone.kind == .stick, zone.mouseStick != true {
            if zone.stick.isPad { GamepadInput.shared.touch(owner: f.owner, control: zone.id, value: nil) }
            if let q = zone.stick.stickKeys { for vk in PadKeyboardMouse.sectorKeys(f.stickDir, q) { SharedHolds.key(vk, false, by: f.owner.uuidString) } }
        }
        if zone.kind == .stick, f.thresholdOn, let a = zone.thresholdAction { holdThreshold(a, f, down: false) }
        if f.sidePressed, let a = f.side {
            holdThreshold(a, f, down: false)
            LogStore.shared.log("[ctl-look-sides] up \(a == .mouseLeft ? "left" : "right")")
        }
    }

    // ---- look: click sides (look-click-sides) ----
    // A finger held still in the left or right part of a Look zone presses that mouse button;
    // moving it afterwards drags with the button down, and lifting it lets go.

    /// env.MADEIRA_LOOK_CLICK_SIDES = 1: the zone panel offers click sides and the zone honours them. Off by default.
    static var clickSidesEnabled: Bool { MadeiraConfig.flag("MADEIRA_LOOK_CLICK_SIDES", fallback: true) }
    /// How long a finger stays still before the button goes down, and how far it may wander meanwhile.
    static let sideHold = 0.3
    static let sideSlop: CGFloat = 10

    private func clickSide(_ p: CGPoint) -> ControlAction? {
        guard zone.kind == .look, Self.clickSidesEnabled, bounds.width > 0 else { return nil }
        let fx = Double(p.x / bounds.width)
        if let l = zone.leftClickSide, l > 0, fx <= l { return .mouseLeft }
        if let r = zone.rightClickSide, r > 0, fx >= 1 - r { return .mouseRight }
        return nil
    }

    private func sideHoldFired(_ key: ObjectIdentifier, _ began: TimeInterval) {
        guard var f = fingers[key], f.began == began, f.sidePending, let a = f.side else { return }
        f.sidePending = false
        f.sidePressed = true
        fingers[key] = f
        holdThreshold(a, f, down: true)
        if HuntTouchFeel.haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }   // (hunt-touch-feel)
        LogStore.shared.log("[ctl-look-sides] down \(a == .mouseLeft ? "left" : "right")")
    }

    // ---- stick ----

    private func moveStick(_ f: inout Finger, _ p: CGPoint) {
        let radius = 70 / max(0.25, zone.sensitivity)
        let x = Double(p.x - f.origin.x) / radius, y = Double(f.origin.y - p.y) / radius
        updateThreshold(&f, hypot(x, y))
        if zone.mouseStick == true {
            if Self.mouseStickEnabled { startMouseStick(x, y) }
        } else if let name = zone.stick.padName {
            GamepadInput.shared.touch(owner: f.owner, control: zone.id,
                                      value: TouchPadAction.sample(name, x: x, y: y))
        } else if let q = zone.stick.stickKeys {
            let next = PadKeyboardMouse.sector(min(1, x), min(1, y))
            guard next != f.stickDir else { return }
            let old = Set(PadKeyboardMouse.sectorKeys(f.stickDir, q)), new = Set(PadKeyboardMouse.sectorKeys(next, q))
            for vk in old.subtracting(new) { SharedHolds.key(vk, false, by: f.owner.uuidString) }   // (hunt2-shared-holds)
            for vk in new.subtracting(old) { SharedHolds.key(vk, true, by: f.owner.uuidString) }
            f.stickDir = next
        }
    }

    // ---- threshold action ----
    // Past `thresholdAt` of full push the zone also holds one more action; it lets go
    // 0.05 below that, so a thumb resting on the edge does not flicker it.

    /// env.MADEIRA_STICK_THRESHOLD = 0: no threshold action is offered or sent.
    static var thresholdEnabled: Bool { MadeiraConfig.flag("MADEIRA_STICK_THRESHOLD") }

    private func updateThreshold(_ f: inout Finger, _ deflection: Double) {
        guard Self.thresholdEnabled, let a = zone.thresholdAction, a != .none else { return }
        let at = min(1, max(0.5, zone.thresholdAt ?? 0.9))
        if !f.thresholdOn, deflection >= at {
            f.thresholdOn = true; holdThreshold(a, f, down: true)
            LogStore.shared.log("[ctl-threshold] on action=\(GestureZonePanel.name(a)) at=\(at)")
        } else if f.thresholdOn, deflection < at - 0.05 {
            f.thresholdOn = false; holdThreshold(a, f, down: false)
            LogStore.shared.log("[ctl-threshold] off action=\(GestureZonePanel.name(a))")
        }
    }

    /// Presses or releases `a` the way a held button would. Scroll and the keyboard toggle
    /// have no held state: they fire once when the stick crosses the point.
    private func holdThreshold(_ a: ControlAction, _ f: Finger, down: Bool) {
        let owner = f.thresholdOwner.uuidString   // (hunt2-shared-holds)
        switch a {
        case .pad(let name):
            // The zone's id is the control the pad surface allows; the owner is separate from the stick's.
            GamepadInput.shared.touch(owner: f.thresholdOwner, control: zone.id,
                                      value: down ? TouchPadAction.sample(name) : nil)
        case .key(let vk): SharedHolds.key(vk, down, by: owner)
        case .mouseLeft:   SharedHolds.button(MouseTuning.current.swapped(down ? 0x0002 : 0x0004), down, by: owner)
        case .mouseRight:  SharedHolds.button(MouseTuning.current.swapped(down ? 0x0008 : 0x0010), down, by: owner)
        case .mouseMiddle: SharedHolds.button(down ? 0x0020 : 0x0040, down, by: owner)
        case .scrollUp, .scrollDown, .keyboardToggle: if down { pulse(a) }
        case .none, .joystickWASD, .joystickArrows: break
        }
    }

    // ---- mouse stick ----
    // The stick moves the mouse for as long as it is held off centre: speed follows
    // how far it is pushed. A timer keeps it going while the finger rests.

    /// env.MADEIRA_MOUSE_STICK = 0: a Mouse stick zone sends nothing and the Output menu
    /// does not offer Mouse.
    static var mouseStickEnabled: Bool { MadeiraConfig.flag("MADEIRA_MOUSE_STICK") }
    /// Mouse counts per second at full deflection and speed 1.
    private static let mouseStickRate = 900.0
    private static let deadZone = 0.12
    private var stickVec = (x: 0.0, y: 0.0)
    private var stickTimer: Timer?
    private var stickTime = 0.0
    /// MouseTuning read once per touch, not 120 times a second (it reads the environment).
    private var stickTuning = MouseTuning()

    private func startMouseStick(_ x: Double, _ y: Double) {
        let m = hypot(x, y)
        if m <= Self.deadZone { stickVec = (0, 0) }
        else {
            // Rescale past the dead zone, cap at full, and ease the low end for fine aim.
            let t = min(1, (m - Self.deadZone) / (1 - Self.deadZone))
            let k = t * t / m
            stickVec = (x * k, y * k)
        }
        guard stickTimer == nil else { return }
        stickTuning = MouseTuning.current
        LogStore.shared.log("[ctl-mouse-stick] on speed=\(zone.mouseStickSpeed ?? 1) stickSpeed=\(stickTuning.stickSpeed)")
        stickTime = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in self?.mouseStickTick() }
        RunLoop.main.add(timer, forMode: .common)
        stickTimer = timer
    }

    private func mouseStickTick() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = min(0.05, now - stickTime); stickTime = now
        guard stickVec.x != 0 || stickVec.y != 0 else { return }
        let tuning = stickTuning
        let gain = Self.mouseStickRate * (zone.mouseStickSpeed ?? 1) * tuning.stickSpeed * dt
        let xSign = zone.mouseInvertX == true ? -1.0 : 1.0
        let ySign = (zone.mouseInvertY ?? tuning.invertY) ? -1.0 : 1.0
        carryX += stickVec.x * gain * xSign
        carryY -= stickVec.y * gain * ySign   // stick up is positive; screen down is positive
        let dx = carryX.rounded(.towardZero), dy = carryY.rounded(.towardZero)
        carryX -= dx; carryY -= dy
        if dx != 0 || dy != 0 { HardwareInput.shared.postRelative(Int32(dx), Int32(dy)) }
    }

    private func stopMouseStick() {
        if stickTimer != nil { LogStore.shared.log("[ctl-mouse-stick] off") }
        stickTimer?.invalidate(); stickTimer = nil
        stickVec = (0, 0)
        carryX = 0; carryY = 0
    }

    // ---- look ----

    private func look(_ f: inout Finger, _ p: CGPoint) {
        let tuning = MouseTuning.current
        carryX += Double(p.x - f.last.x) * 2 * zone.sensitivity * tuning.speed
        carryY += Double(p.y - f.last.y) * 2 * zone.sensitivity * tuning.speed * tuning.yFactor
        let dx = carryX.rounded(.towardZero), dy = carryY.rounded(.towardZero)
        carryX -= dx; carryY -= dy
        if dx != 0 || dy != 0 { HardwareInput.shared.postRelative(Int32(dx), Int32(dy)) }
    }

    // ---- swipe ----

    /// A swipe fires once its length passes the threshold, then measures again
    /// from where it fired, so one long stroke or a back-and-forth repeats.
    private func swipe(_ f: inout Finger, _ p: CGPoint) {
        let threshold = 36 / max(0.25, zone.sensitivity)
        let dx = p.x - f.origin.x, dy = p.y - f.origin.y
        let dir: String?
        switch zone.directions {
        case .horizontal: dir = abs(dx) >= threshold ? (dx > 0 ? "right" : "left") : nil
        case .vertical:   dir = abs(dy) >= threshold ? (dy > 0 ? "down" : "up") : nil
        case .four:
            if hypot(dx, dy) < threshold { dir = nil }
            else if abs(dx) > abs(dy) { dir = dx > 0 ? "right" : "left" }
            else { dir = dy > 0 ? "down" : "up" }
        }
        guard let dir else { return }
        f.swiped = true
        f.origin = p
        if Self.countEnabled, let to = zone.countTo, to >= 2, zone.directions != .four {
            // (swipe-count) Right / down is the next number, left / up the one before.
            let n = min(to, 10)
            var v = countValue + ((dir == "right" || dir == "down") ? 1 : -1)
            if v > n { v = zone.countWrap == true ? 1 : n }
            if v < 1 { v = zone.countWrap == true ? n : 1 }
            countValue = v
            pulse(.key(v == 10 ? 0x30 : Int32(0x30 + v)))
            LogStore.shared.log("[ctl-swipe-count] \(dir) -> \(v)")
            return
        }
        pulse(zone.swipe[dir] ?? .none)
    }

    /// env.MADEIRA_SWIPE_COUNT = 1: swipe zones offer and honour "Count 1 to N". Off by default.
    static var countEnabled: Bool { MadeiraConfig.flag("MADEIRA_SWIPE_COUNT", fallback: true) }

    /// A short press: long enough for a game polling at 30 Hz to see it.
    private func pulse(_ action: ControlAction) { Self.pulse(action, control: zone.id) }
    /// `control`: the zone the controller surface lets press its buttons.
    static func pulse(_ action: ControlAction, control: UUID) {
        let hold = 0.07, tapped = UUID().uuidString   // (hunt2-shared-holds)
        switch action {
        case .pad(let name):
            let owner = UUID()
            GamepadInput.shared.touch(owner: owner, control: control, value: TouchPadAction.sample(name))
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
                GamepadInput.shared.touch(owner: owner, control: control, value: nil)
            }
        case .key(let vk):
            SharedHolds.key(vk, true, by: tapped)
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) { SharedHolds.key(vk, false, by: tapped) }
        case .mouseLeft, .mouseRight:
            let tuning = MouseTuning.current
            let down = tuning.swapped(action == .mouseLeft ? 0x0002 : 0x0008), up = tuning.swapped(action == .mouseLeft ? 0x0004 : 0x0010)
            SharedHolds.button(down, true, by: tapped)
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) { SharedHolds.button(up, false, by: tapped) }
        case .mouseMiddle:
            SharedHolds.button(0x0020, true, by: tapped)
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) { SharedHolds.button(0x0040, false, by: tapped) }
        case .scrollUp, .scrollDown:
            SessionInput.pointer(0, 0, 0x0800, action.wheelDelta)
        case .keyboardToggle:
            MetalBackedView.toggleKeyboard()
        case .none, .joystickWASD, .joystickArrows:
            break
        }
        if HuntTouchFeel.haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }   // (hunt-touch-feel)
    }
}

// MARK: - Views

/// The zones layer, under the touch controls. In play the zones are invisible
/// touch surfaces; in the editor they are outlined boxes to drag and resize.
struct GestureZonesLayer: View {
    let screen: CGSize
    let editing: Bool
    @ObservedObject private var z = GestureZonesModel.shared

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(z.zones) { zone in
                let r = zone.rect(in: screen)
                Group {
                    if editing { GestureZoneEditBox(zone: zone, screen: screen) }
                    else if zone.ring != nil { if TouchRingModel.enabled { TouchRingSurface(zone: zone) } }
                    else { GestureZoneSurface(zone: zone) }
                }
                .frame(width: r.width, height: r.height)
                .position(x: r.midX, y: r.midY)
            }
        }
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
    }
}

private struct GestureZoneEditBox: View {
    let zone: GestureZone
    let screen: CGSize
    @ObservedObject private var z = GestureZonesModel.shared
    @State private var base: GestureZone?
    @State private var starts: [(at: CGPoint, zone: GestureZone)] = []   // (hunt2-layout-editor)

    private var selected: Bool { z.selected == zone.id }
    private var outline: RoundedRectangle { RoundedRectangle(cornerRadius: 12) }

    /// Which edges a handle moves: -1 the left/top edge, 1 the right/bottom edge, 0 neither.
    private static let handles: [(x: Int, y: Int)] = [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]

    var body: some View {
        GeometryReader { g in
            ZStack {
                outline
                    .fill(Color.cyan.opacity(selected ? 0.18 : 0.08))
                    .overlay(outline.stroke(Color.cyan.opacity(0.8), style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
                    .overlay(sideParts(g.size))
                    .overlay(Text(caption).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white))
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { v in edit(v.startLocation) { b, i in
                            z.zones[i].x = min(max(b.x + v.translation.width / screen.width, 0), 1 - b.w)
                            z.zones[i].y = min(max(b.y + v.translation.height / screen.height, 0), 1 - b.h)
                        } }
                        .onEnded { _ in base = nil; starts = [] })
                if zone.locked == true {
                    Image(systemName: "lock.fill").font(.system(size: 13)).foregroundStyle(.white.opacity(0.8))
                        .position(x: g.size.width - 16, y: 16)
                } else if selected {
                    ForEach(0..<Self.handles.count, id: \.self) { k in
                        handle(Self.handles[k], in: g.size)
                    }
                }
            }
        }
    }

    private func handle(_ h: (x: Int, y: Int), in size: CGSize) -> some View {
        Circle().fill(Color.white).frame(width: 18, height: 18)
            .overlay(Circle().stroke(Color.cyan, lineWidth: 3))
            .frame(width: 44, height: 44)          // a finger-sized target around the dot
            .contentShape(Rectangle())
            .position(x: size.width / 2 * CGFloat(1 + h.x), y: size.height / 2 * CGFloat(1 + h.y))
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { v in edit(v.startLocation) { b, i in
                    let dx = v.translation.width / screen.width, dy = v.translation.height / screen.height
                    let minW = 0.06, minH = 0.08
                    var x = b.x, y = b.y, w = b.w, hh = b.h
                    if h.x == -1 { let nx = min(max(b.x + dx, 0), b.x + b.w - minW); w = b.w + (b.x - nx); x = nx }
                    if h.x == 1 { w = min(max(b.w + dx, minW), 1 - b.x) }
                    if h.y == -1 { let ny = min(max(b.y + dy, 0), b.y + b.h - minH); hh = b.h + (b.y - ny); y = ny }
                    if h.y == 1 { hh = min(max(b.h + dy, minH), 1 - b.y) }
                    z.zones[i].x = x; z.zones[i].y = y; z.zones[i].w = w; z.zones[i].h = hh
                } }
                .onEnded { _ in base = nil; starts = [] })
    }

    private func edit(_ start: CGPoint, _ apply: (GestureZone, Int) -> Void) {
        z.selected = zone.id
        TouchControlsModel.shared.selected = nil
        guard zone.locked != true, let i = z.index(of: zone.id) else { return }
        if Hunt2LayoutEditor.on {
            // (hunt2-layout-editor) A cancelled drag has no onEnded: each drag, known by where it began, has its own base.
            let from = starts.first { $0.at == start }?.zone ?? z.zones[i]
            if !starts.contains(where: { $0.at == start }) { starts.append((start, from)) }
            apply(from, i)
            return
        }
        if base == nil { base = z.zones[i] }
        if let b = base { apply(b, i) }
    }

    /// (look-click-sides) The click parts of a Look zone, drawn in the editor.
    @ViewBuilder private func sideParts(_ size: CGSize) -> some View {
        if zone.kind == .look, GestureZoneView.clickSidesEnabled {
            let l = CGFloat(zone.leftClickSide ?? 0), r = CGFloat(zone.rightClickSide ?? 0)
            ZStack(alignment: .topLeading) {
                if l > 0 {
                    Rectangle().fill(Color.orange.opacity(0.22))
                        .overlay(Text("L").font(.system(size: 15, weight: .bold)).foregroundStyle(.white.opacity(0.9)))
                        .frame(width: size.width * l, height: size.height)
                }
                if r > 0 {
                    Rectangle().fill(Color.pink.opacity(0.22))
                        .overlay(Text("R").font(.system(size: 15, weight: .bold)).foregroundStyle(.white.opacity(0.9)))
                        .frame(width: size.width * r, height: size.height)
                        .offset(x: size.width * (1 - r))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .allowsHitTesting(false)
        }
    }

    private var caption: String {
        if zone.ring != nil { return "Radial" }
        switch zone.kind {
        case .stick: return "Stick: " + (zone.mouseStick == true ? "Mouse" : GestureZonePanel.name(zone.stick))
        case .look:  return "Look"
        case .swipe: return "Swipe: " + zone.directions.title
        }
    }
}

/// Settings for the selected zone, shown at the centre of the screen.
struct GestureZonePanel: View {
    let zone: GestureZone
    let screen: CGSize
    @ObservedObject private var z = GestureZonesModel.shared

    static let stickChoices: [ControlAction] = [.pad("LS"), .pad("RS"), .joystickWASD, .joystickArrows]
    static let pressChoices: [ControlAction] = [.none,
        .pad("D↑"), .pad("D↓"), .pad("D←"), .pad("D→"),
        .pad("A"), .pad("B"), .pad("X"), .pad("Y"), .pad("LB"), .pad("RB"), .pad("LT"), .pad("RT"),
        .pad("L3"), .pad("R3"), .pad("Menu"), .pad("View"),
        .key(0x26), .key(0x28), .key(0x25), .key(0x27), .key(0x20), .key(0x0D), .key(0x1B), .key(0x09),
        .key(0x10), .key(0x45), .key(0x51), .key(0x46), .mouseLeft, .mouseRight,
        .mouseMiddle, .scrollUp, .scrollDown]

    static func name(_ a: ControlAction) -> String {
        switch a {
        case .pad(let n): return PadBindings.displayName(n)
        case .joystickWASD: return "WASD"
        case .joystickArrows: return "Arrows"
        case .none: return "None"
        default: return a.label
        }
    }

    private var i: Int? { z.index(of: zone.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Gesture zone").font(.headline)
                Spacer()
                Button {
                    if let i { z.zones[i].locked = zone.locked == true ? nil : true }
                } label: { Image(systemName: zone.locked == true ? "lock.fill" : "lock.open") }
                .iconLabel(zone.locked == true ? "Unlock zone" : "Lock zone")
                // A locked zone has no delete button.
                if zone.locked != true {
                    Button(role: .destructive) {
                        if let i { z.zones.remove(at: i) }
                        z.selected = nil
                    } label: { Image(systemName: "trash") }
                    .iconLabel("Delete zone")
                }
                Button { z.selected = nil } label: { Image(systemName: "xmark") }
                .iconLabel("Close")
            }
            Picker("Kind", selection: kindChoice) {
                ForEach(GestureZoneKind.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                if TouchRingModel.enabled || zone.ring != nil { Text("Radial").tag(GestureZoneKind?.none) }
            }.pickerStyle(.segmented)
            if zone.ring != nil {
                TouchRingSlots(slots: Binding(get: { zone.ring ?? [] }, set: { v in if let i { z.zones[i].ring = v } }))
            } else { switch zone.kind {
            case .stick:
                row("Stick acts as", stickMenu)
                if zone.mouseStick == true {
                    hint("Moves the pointer or camera like a mouse. Push further to go faster.")
                }
                if GestureZoneView.thresholdEnabled {
                    row("When pushed far", menu(Binding(get: { zone.thresholdAction ?? .none },
                                                 set: { v in if let i { z.zones[i].thresholdAction = v == .none ? nil : v } }),
                                         Self.pressChoices))
                    hint("Also presses this when the stick is pushed all the way. For example Shift to sprint.")
                    if zone.thresholdAction != nil {
                        HStack {
                            Text("Push point").font(.subheadline)
                            Slider(value: Binding(get: { zone.thresholdAt ?? 0.9 },
                                                  set: { v in if let i { z.zones[i].thresholdAt = v } }), in: 0.5...1)
                            percent(zone.thresholdAt ?? 0.9)
                        }
                    }
                }
                if zone.mouseStick == true {
                    HStack {
                        Text("Mouse speed").font(.subheadline)
                        Slider(value: Binding(get: { zone.mouseStickSpeed ?? 1 },
                                              set: { v in if let i { z.zones[i].mouseStickSpeed = v } }), in: 0.25...3)
                        percent(zone.mouseStickSpeed ?? 1)
                    }
                    Toggle("Invert X", isOn: Binding(get: { zone.mouseInvertX ?? false },
                                                     set: { v in if let i { z.zones[i].mouseInvertX = v ? true : nil } }))
                        .font(.subheadline)
                    Toggle("Invert Y", isOn: Binding(get: { zone.mouseInvertY ?? MouseTuning.current.invertY },
                                                     set: { v in if let i { z.zones[i].mouseInvertY = v == MouseTuning.current.invertY ? nil : v } }))
                        .font(.subheadline)
                }
            case .look:
                if GestureZoneView.clickSidesEnabled { clickSidesOptions }
            case .swipe:
                Picker("Directions", selection: binding(\.directions)) {
                    ForEach(SwipeDirections.allCases, id: \.self) { Text($0.title) }
                }.pickerStyle(.segmented)
                if GestureZoneView.countEnabled, zone.directions != .four { countOptions }
                if !(GestureZoneView.countEnabled && zone.countTo != nil && zone.directions != .four) {
                    ForEach(directionsShown, id: \.self) { d in
                        row(d.capitalized, menu(swipeBinding(d), Self.pressChoices))
                    }
                }
                row("Tap", menu(binding(\.tap), Self.pressChoices))
            } }
            LayerButtons { mv in if let i { mv.apply(&z.zones, i) } }
            hint("Draw order: zones always sit under buttons.")
            if zone.ring == nil {
                HStack {
                    Text(zone.kind == .swipe ? "Swipe length" : "Sensitivity").font(.subheadline)
                    Slider(value: binding(\.sensitivity), in: 0.25...3)
                    percent(zone.sensitivity)
                }
            }
        }
        .padding(14)
        .frame(width: min(340, screen.width - 32))
        .foregroundStyle(.white)
        .background(GlassShape())
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.18), lineWidth: 1))
        // Panel gaps must not dismiss the selection beneath them: the editor's
        // dismissal area leaves the panel's column out (GestureZonePanel.column).
        .contentShape(Rectangle())
        .position(x: panelX, y: screen.height / 2)
    }

    // (look-click-sides) Hold a side of a Look zone to press a mouse button, then drag.
    @ViewBuilder private var clickSidesOptions: some View {
        Toggle("Hold sides to click", isOn: Binding(
            get: { (zone.leftClickSide ?? 0) > 0 || (zone.rightClickSide ?? 0) > 0 },
            set: { on in
                guard let i else { return }
                z.zones[i].leftClickSide = on ? 0.3 : nil
                z.zones[i].rightClickSide = on ? 0.3 : nil
                if !on { z.zones[i].sideTapClicks = nil }
            }))
            .font(.subheadline)
        if (zone.leftClickSide ?? 0) > 0 || (zone.rightClickSide ?? 0) > 0 {
            hint("Hold a finger still in the left part for a left click or the right part for a right click, then slide to drag with it held. Anywhere else, or sliding straight away, just looks.")
            HStack {
                Text("Left click part").font(.subheadline)
                Slider(value: Binding(get: { zone.leftClickSide ?? 0 },
                                      set: { v in if let i { z.zones[i].leftClickSide = v < 0.02 ? nil : v } }), in: 0...0.5)
                percent(zone.leftClickSide ?? 0)
            }
            HStack {
                Text("Right click part").font(.subheadline)
                Slider(value: Binding(get: { zone.rightClickSide ?? 0 },
                                      set: { v in if let i { z.zones[i].rightClickSide = v < 0.02 ? nil : v } }), in: 0...0.5)
                percent(zone.rightClickSide ?? 0)
            }
            Toggle("Quick tap clicks too", isOn: Binding(get: { zone.sideTapClicks ?? false },
                                                         set: { v in if let i { z.zones[i].sideTapClicks = v ? true : nil } }))
                .font(.subheadline)
        }
    }

    // (swipe-count) Swipes step a number key 1...N back and forth (hotbar).
    @ViewBuilder private var countOptions: some View {
        row("Count numbers", Menu {
            Button("Off") { if let i { z.zones[i].countTo = nil; z.zones[i].countWrap = nil } }
            ForEach(2...10, id: \.self) { n in
                Button("1 to \(n == 10 ? "0 (10 keys)" : String(n))") { if let i { z.zones[i].countTo = n } }
            }
        } label: {
            Text(zone.countTo.map { "1 to \($0 == 10 ? "0" : String($0))" } ?? "Off").font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(.white.opacity(0.15)))
        })
        if zone.countTo != nil {
            hint(zone.directions == .horizontal
                 ? "Swipe right for the next number key, left for the one before, like scrolling a hotbar."
                 : "Swipe down for the next number key, up for the one before, like scrolling a hotbar.")
            Toggle("Wrap around", isOn: Binding(get: { zone.countWrap ?? false },
                                                set: { v in if let i { z.zones[i].countWrap = v ? true : nil } }))
                .font(.subheadline)
        }
    }

    /// The side of the screen the zone covers less of.
    private var panelX: CGFloat { Self.centerX(zone: zone, screen: screen) }

    private static func centerX(zone: GestureZone, screen: CGSize) -> CGFloat {
        let half = min(340, screen.width - 32) / 2 + 16
        return zone.x + zone.w / 2 < 0.5 ? screen.width - half : half
    }

    /// The full-height column the panel is centred in (its height follows its
    /// content), with a little slop, for the editor's dismissal area.
    static func column(zone: GestureZone, screen: CGSize) -> CGRect {
        let w = min(340, screen.width - 32) + 8
        return CGRect(x: centerX(zone: zone, screen: screen) - w / 2, y: 0, width: w, height: screen.height)
    }

    private var directionsShown: [String] {
        switch zone.directions {
        case .four: return GestureZone.directionNames
        case .horizontal: return ["left", "right"]
        case .vertical: return ["up", "down"]
        }
    }

    /// One line of plain-words help under a setting.
    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.white.opacity(0.6))
            .fixedSize(horizontal: false, vertical: true)
    }
    private func percent(_ v: Double) -> some View {
        Text("\(Int((v * 100).rounded()))%").font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.7)).frame(width: 44, alignment: .trailing)
    }

    private func row(_ title: String, _ content: some View) -> some View {
        HStack { Text(title).font(.subheadline); Spacer(); content }
    }

    /// The stick Output menu: the usual choices plus Mouse (unless MADEIRA_MOUSE_STICK = 0).
    private var stickMenu: some View {
        Menu {
            ForEach(Self.stickChoices, id: \.self) { a in
                Button(Self.name(a)) { if let i { z.zones[i].stick = a; z.zones[i].mouseStick = nil } }
            }
            if GestureZoneView.mouseStickEnabled {
                Button("Mouse") { if let i { z.zones[i].mouseStick = true } }
            }
        } label: {
            Text(zone.mouseStick == true ? "Mouse" : Self.name(zone.stick)).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(.white.opacity(0.15)))
        }
    }

    private func menu(_ b: Binding<ControlAction>, _ choices: [ControlAction]) -> some View {
        Menu {
            ForEach(choices, id: \.self) { a in Button(Self.name(a)) { b.wrappedValue = a } }
        } label: {
            Text(Self.name(b.wrappedValue)).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(.white.opacity(0.15)))
        }
    }

    /// (radial-menu) nil is the radial menu.
    private var kindChoice: Binding<GestureZoneKind?> {
        Binding(get: { zone.ring != nil ? nil : zone.kind },
                set: { v in if let i { z.zones[i].setRing(v == nil, kind: v ?? .swipe, screen: screen) } })
    }
    private func binding<T>(_ path: WritableKeyPath<GestureZone, T>) -> Binding<T> {
        Binding(get: { zone[keyPath: path] },
                set: { v in if let i { z.zones[i][keyPath: path] = v } })
    }
    private func swipeBinding(_ d: String) -> Binding<ControlAction> {
        Binding(get: { zone.swipe[d] ?? .none },
                set: { v in if let i { z.zones[i].swipe[d] = v } })
    }
}

// MARK: - Layering

/// Later items draw on top and take touches first; this moves one item in that order.
enum LayerMove: CaseIterable {
    case front, forward, backward, back
    var icon: String {
        switch self {
        case .front: "arrow.up.to.line"; case .forward: "arrow.up"
        case .backward: "arrow.down"; case .back: "arrow.down.to.line"
        }
    }
    var label: String {
        switch self {
        case .front: "Bring to front"; case .forward: "Bring forward"
        case .backward: "Send backward"; case .back: "Send to back"
        }
    }
    func apply<T>(_ a: inout [T], _ i: Int) {
        let item = a.remove(at: i)
        let j: Int
        switch self {
        case .front: j = a.count
        case .forward: j = min(i + 1, a.count)
        case .backward: j = max(i - 1, 0)
        case .back: j = 0
        }
        a.insert(item, at: j)
    }
}

/// The four layer buttons, for the control and zone settings panels.
struct LayerButtons: View {
    let move: (LayerMove) -> Void
    var body: some View {
        HStack(spacing: 0) {
            Text("Draw order").font(.subheadline).foregroundStyle(.white.opacity(0.7))
            Spacer()
            ForEach(LayerMove.allCases, id: \.self) { m in
                Button { move(m) } label: {
                    Image(systemName: m.icon).font(.system(size: 15))
                        .foregroundStyle(.white).frame(width: 40, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(m.label)
            }
        }
    }
}
