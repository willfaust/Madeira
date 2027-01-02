// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 thebcd69 (BCD). Geometry and touch rules ported from BCD 0.1.1024, app/Madeira/BCDRadial.swift and BCDRadialViews.swift
// (GPL-3.0-only with additional terms under GPL-3.0 section 7, see THIRD-PARTY-NOTICES.md), changed for Madeira's gesture zones, December 2026.
//
// The radial menu: a gesture zone (GestureZones.swift) drawn as one small button. A finger on it opens a ring of up to eight inputs: slide
// to one and let go, or lift at once and tap one. A game with more keys than a touch layout has room for gets them within a thumb's
// reach. It is placed, sized, saved and shared with the layout like any other zone; a layout has none until the player adds one. Older
// versions of Madeira read it as a swipe zone that presses nothing. Off: env.MADEIRA_RADIAL_MENU = 0.
import Foundation
import SwiftUI
import UIKit

// MARK: - Pure ring rules

/// Where the ring and its slots go, and which slot a finger is over.
enum TouchRingGeometry {
    /// The button's diameter and a slot's, in points.
    static let handle: CGFloat = 54, slot: CGFloat = 56
    /// A finger this close to the ring's centre, or further than `reach` times the radius from it, is over no slot.
    static let dead: CGFloat = 0.38, reach: CGFloat = 2.2
    /// A press that has moved less than this when the finger lifts leaves the ring open for a tap.
    static let tapTravel: CGFloat = 18

    static func radius(screen: CGSize) -> CGFloat { min(screen.width, screen.height) >= 700 ? 118 : 94 }

    /// The ring's centre: the button's, moved in so every slot stays on the screen inside the safe area.
    static func center(handle: CGPoint, screen: CGSize, radius: CGFloat,
                       insets: (left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat)) -> CGPoint {
        let pad = radius + slot / 2 + 4
        let minX = insets.left + pad, maxX = screen.width - insets.right - pad
        let minY = insets.top + pad, maxY = screen.height - insets.bottom - pad
        return CGPoint(x: minX <= maxX ? min(max(handle.x, minX), maxX) : screen.width / 2,
                       y: minY <= maxY ? min(max(handle.y, minY), maxY) : screen.height / 2)
    }

    /// A slot's centre: `position` 0 is straight up, and they go clockwise in eighths.
    static func slotCenter(_ position: Int, ring: CGPoint, radius: CGFloat) -> CGPoint {
        let angle = Double(position) * .pi / 4
        return CGPoint(x: ring.x + radius * CGFloat(sin(angle)), y: ring.y - radius * CGFloat(cos(angle)))
    }

    /// The slot (0...7) the point is over, nil near the centre or too far out. Eight sectors of 45°, the first centred on up.
    static func position(of point: CGPoint, ring: CGPoint, radius: CGFloat) -> Int? {
        let dx = Double(point.x - ring.x), dy = Double(point.y - ring.y)
        let distance = (dx * dx + dy * dy).squareRoot()
        guard distance >= Double(radius * dead), distance <= Double(radius * reach) else { return nil }
        var degrees = atan2(dx, -dy) * 180 / .pi
        if degrees < 0 { degrees += 360 }
        return Int((degrees + 22.5) / 45) % 8
    }
}

/// What one finger on the ring does, from touch-down to lift.
struct TouchRingTouch: Equatable {
    private(set) var isOpen = false
    /// The ring was left open by a short press: the next touch chooses.
    private(set) var sticky = false
    private(set) var highlighted: Int?
    private var start = CGPoint.zero
    private var travelled: CGFloat = 0
    private var active = false

    /// The finger went down: on the button (it opens), or anywhere while the ring waits for a tap.
    mutating func began(at point: CGPoint, position: Int?, filled: Set<Int>) {
        start = point; travelled = 0; active = true
        if isOpen { highlighted = position.flatMap { filled.contains($0) ? $0 : nil } } else { isOpen = true; sticky = false; highlighted = nil }
    }

    mutating func moved(to point: CGPoint, position: Int?, filled: Set<Int>) {
        guard active else { return }
        travelled = max(travelled, hypot(point.x - start.x, point.y - start.y))
        // A finger that has hardly moved from the button is not choosing yet, whatever slot lies under it.
        guard sticky || travelled >= TouchRingGeometry.tapTravel else { highlighted = nil; return }
        highlighted = position.flatMap { filled.contains($0) ? $0 : nil }
    }

    /// The finger lifted: the slot that was chosen, nil for none (the ring closed, or waits for a tap).
    mutating func ended() -> Int? {
        guard active else { return nil }
        active = false
        let chosen = highlighted
        highlighted = nil
        if !sticky && travelled < TouchRingGeometry.tapTravel { sticky = true; return nil }
        isOpen = false; sticky = false
        return chosen
    }

    /// The touch was taken away (the app left the foreground, a menu opened): everything closes, nothing runs.
    mutating func cancelled() { self = TouchRingTouch() }
}

// MARK: - The ring on the screen

/// The one ring that can be open. Main thread.
final class TouchRingModel: ObservableObject {
    static let shared = TouchRingModel()
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_RADIAL_MENU") }

    @Published private(set) var touch = TouchRingTouch()
    private(set) var zone: GestureZone?
    private(set) var center = CGPoint.zero
    private(set) var radius: CGFloat = 94

    private var filled: Set<Int> {
        Set((zone?.ring ?? []).prefix(8).enumerated().compactMap { $1.action == .none ? nil : $0 })
    }

    /// `p` in the window. `zone` is the button's when it opens the ring, nil for the tap that chooses.
    /// `around`: where the ring goes when no button opened it (the Apple Pencil).
    func began(_ p: CGPoint, zone new: GestureZone?, in window: UIWindow?, around: CGPoint? = nil) {
        if let new, !touch.isOpen, let window {
            zone = new
            let size = window.bounds.size, i = window.safeAreaInsets, r = new.rect(in: size)
            radius = TouchRingGeometry.radius(screen: size)
            center = TouchRingGeometry.center(handle: around ?? CGPoint(x: r.midX, y: r.midY), screen: size, radius: radius,
                                              insets: (i.left, i.right, i.top, i.bottom))
            if HuntTouchFeel.haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }   // (hunt-touch-feel)
        }
        guard zone != nil else { return }
        touch.began(at: p, position: position(p), filled: filled)
    }
    func moved(_ p: CGPoint) {
        var next = touch
        next.moved(to: p, position: position(p), filled: filled)
        if next.highlighted != touch.highlighted, next.highlighted != nil, HuntTouchFeel.haptics { UISelectionFeedbackGenerator().selectionChanged() }   // (hunt-touch-feel)
        if next != touch { touch = next }
    }
    func ended() {
        guard let zone, let i = touch.ended(), let slots = zone.ring, i < slots.count else { return }
        let slot = slots[i]
        LogStore.shared.log("[ctl-radial] slot=\(i + 1) \(slot.name)")
        guard let with = slot.with, case .key(let vk) = with else { GestureZoneView.pulse(slot.action, control: zone.id); return }
        // Alt+Tab: the held key goes down first and comes up last.
        let owner = UUID().uuidString   // (hunt2-shared-holds)
        SharedHolds.key(vk, true, by: owner)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { GestureZoneView.pulse(slot.action, control: zone.id) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { SharedHolds.key(vk, false, by: owner) }
    }
    func cancel() { if touch != TouchRingTouch() { touch.cancelled() } }

    private func position(_ p: CGPoint) -> Int? { TouchRingGeometry.position(of: p, ring: center, radius: radius) }
}

extension RingSlot {
    static func label(_ a: ControlAction) -> String {
        switch a {
        case .pad(let n): return PadBindings.displayName(n)
        case .key(0x1B): return "Esc"
        case .mouseLeft: return "L click"
        case .mouseRight: return "R click"
        case .mouseMiddle: return "M click"
        case .keyboardToggle: return "⌨"
        default: return ControllerBindsPage.describe(a, input: "")
        }
    }
    var name: String {
        let main = action == .none ? "—" : RingSlot.label(action)
        guard let with, case .key(let vk) = with else { return main }
        return RingSlot.label(.key(vk)) + "+" + main
    }
}

/// Takes the ring's touches: the button's zone (`zone`), or the whole screen while the ring waits for a tap (nil).
struct TouchRingSurface: UIViewRepresentable {
    let zone: GestureZone?
    func makeUIView(context: Context) -> TouchRingView { TouchRingView() }
    func updateUIView(_ view: TouchRingView, context: Context) { view.zone = zone }
    static func dismantleUIView(_ view: TouchRingView, coordinator: ()) { view.gone() }
}

final class TouchRingView: UIView {
    var zone: GestureZone?
    private var finger: UITouch?

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted), name: UIApplication.willResignActiveNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NotificationCenter.default.removeObserver(self) }
    @objc private func interrupted() { finger = nil; TouchRingModel.shared.cancel() }
    /// The surface left the screen. The tap surface leaves because the ring closed; the button's leaves with its layout or for a menu.
    func gone() { if finger != nil || zone != nil { interrupted() } }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard finger == nil, let t = touches.first else { return }
        finger = t
        TouchRingModel.shared.began(t.location(in: nil), zone: zone, in: window)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let finger, touches.contains(finger) { TouchRingModel.shared.moved(finger.location(in: nil)) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let f = finger, touches.contains(f) else { return }
        finger = nil
        TouchRingModel.shared.ended()
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let f = finger, touches.contains(f) { interrupted() }
    }
}

/// The buttons and the open ring, over the touch controls.
struct TouchRingLayer: View {
    let screen: CGSize
    let opacity: Double
    @ObservedObject private var zones = GestureZonesModel.shared
    @ObservedObject private var ring = TouchRingModel.shared

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(zones.zones.filter { $0.ring != nil }) { zone in
                if !(ring.touch.isOpen && ring.zone?.id == zone.id) {
                    let r = zone.rect(in: screen)
                    TouchRingButton().position(x: r.midX, y: r.midY).opacity(opacity)
                }
            }
            if ring.touch.isOpen {
                ringView
                if ring.touch.sticky { TouchRingSurface(zone: nil).frame(width: screen.width, height: screen.height) }
            }
        }
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
        .transaction { $0.animation = nil }
    }

    private var ringView: some View {
        let slots = ring.zone?.ring ?? [], size = TouchRingGeometry.slot
        return ZStack {
            Circle().fill(Color.black.opacity(0.32)).frame(width: (ring.radius + size) * 2, height: (ring.radius + size) * 2)
                .position(ring.center)
            // The middle is where a finger chooses nothing.
            Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.white.opacity(0.55)).position(ring.center)
            ForEach(0..<min(8, slots.count), id: \.self) { i in
                let lit = ring.touch.highlighted == i
                if slots[i].action != .none {
                    Text(slots[i].name)
                        .font(.system(size: slots[i].name.count > 4 ? 12 : 15, weight: .heavy, design: .rounded))
                        .lineLimit(1).minimumScaleFactor(0.5).padding(3)
                        .foregroundStyle(.white)
                        .frame(width: size, height: size)
                        .background(Circle().fill(lit ? Color.accentColor : Color.black.opacity(0.75)))
                        .overlay(Circle().strokeBorder(.white.opacity(lit ? 0.9 : 0.4), lineWidth: lit ? 2 : 1))
                        .scaleEffect(lit ? 1.12 : 1)
                        .position(TouchRingGeometry.slotCenter(i, ring: ring.center, radius: ring.radius))
                }
            }
        }
        .allowsHitTesting(false)
    }
}

struct TouchRingButton: View {
    var body: some View {
        Image(systemName: "circle.grid.cross.fill").font(.system(size: 22, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
            .frame(width: TouchRingGeometry.handle, height: TouchRingGeometry.handle)
            .background(Circle().fill(Color.black.opacity(0.45)))
            .overlay(Circle().strokeBorder(.white.opacity(0.4), lineWidth: 1))
            .allowsHitTesting(false)
            .accessibilityLabel("Radial menu")
    }
}

// MARK: - The zone panel's rows

/// The eight slots in the zone panel, two columns so the panel fits a phone.
struct TouchRingSlots: View {
    @Binding var slots: [RingSlot]

    private static let groups: [(String, [ControlAction])] = [
        ("Keys", [0x1B, 0x09, 0x0D, 0x20, 0x08, 0x10, 0x11, 0x12, 0x26, 0x28, 0x25, 0x27, 0x2E, 0x2D, 0x24, 0x23, 0x21, 0x22].map { .key($0) }),
        ("Letters", (0x41...0x5A).map { .key($0) }),
        ("Numbers", (0x30...0x39).map { .key($0) }),
        ("Function keys", (0x70...0x7B).map { .key($0) }),
        ("Mouse", [.mouseLeft, .mouseRight, .mouseMiddle, .scrollUp, .scrollDown]),
        ("Controller", ["A", "B", "X", "Y", "LB", "RB", "LT", "RT", "L3", "R3", "D↑", "D↓", "D←", "D→", "Menu", "View"].map { .pad($0) }),
    ]

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            ForEach(0..<8, id: \.self) { i in cell(i) }
        }
        Text("Put a finger on the button and slide to a slot, or tap the button and then a slot. Slot 1 is at the top; the rest go clockwise.")
            .font(.caption).foregroundStyle(.white.opacity(0.6)).fixedSize(horizontal: false, vertical: true)
    }

    private func slot(_ i: Int) -> RingSlot { i < slots.count ? slots[i] : RingSlot() }
    private func set(_ i: Int, _ edit: (inout RingSlot) -> Void) {
        var all = slots
        while all.count < 8 { all.append(RingSlot()) }
        edit(&all[i])
        if all[i].action == .none || all[i].action.isPad { all[i].with = nil }
        slots = all
    }

    private func cell(_ i: Int) -> some View {
        let s = slot(i)
        return Menu {
            Button("None") { set(i) { $0.action = .none } }
            ForEach(Self.groups, id: \.0) { group in
                Menu(LocalizedStringKey(group.0)) {
                    ForEach(group.1, id: \.self) { a in Button(RingSlot.label(a)) { set(i) { $0.action = a } } }
                }
            }
            Button("Show keyboard") { set(i) { $0.action = .keyboardToggle } }
            if s.action != .none, !s.action.isPad, s.action != .keyboardToggle {
                Menu("Hold with it") {
                    Button("Nothing") { set(i) { $0.with = nil } }
                    ForEach([Int32](arrayLiteral: 0x11, 0x10, 0x12), id: \.self) { vk in
                        Button(RingSlot.label(.key(vk))) { set(i) { $0.with = .key(vk) } }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: "\(i + 1)").foregroundStyle(.white.opacity(0.6))
                Text(s.action == .none ? "None" : s.name).fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 0)
            }
            .font(.subheadline).padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(.white.opacity(0.15)))
        }
    }
}
