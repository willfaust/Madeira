// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 thebcd69 (BCD). Ported from BCD 0.1.1024, app/Madeira/BCDMagnifier.swift, BCDMagnifierBar.swift and BCDMagnifierLive.swift
// (GPL-3.0-only with additional terms under GPL-3.0 section 7, see THIRD-PARTY-NOTICES.md), changed for Madeira's session menu, December 2026.
//
// The magnifier: the running game's picture 1.5, 2 or 3 times as large round a point the player moves, to read small text in an installer
// or a launcher. Nothing is drawn twice: MetalBackedView.gameRect gives the presented layer a larger frame, the screen cuts it, and touches
// are mapped through the same rectangle, so a tap lands on what is under the finger. At 1x, how every game starts, gameRect is untouched.
// Off: env.MADEIRA_MAGNIFIER = 0.
import Combine
import Foundation
import SwiftUI
import UIKit

// MARK: - Pure magnifier

struct MagnifierState: Equatable {
    static let zooms: [Double] = [1, 1.5, 2, 3]
    /// The share of the visible part one press of an arrow moves the view by.
    static let panStep = 0.5

    /// 1 is off.
    var zoom = 1.0
    /// The point of the picture at the middle of the picture's own place, as shares of the picture (0...1).
    var u = 0.5, v = 0.5

    var isOn: Bool { zoom > 1.0001 }

    /// Keeps the enlarged picture's edges outside its own place.
    func clamped() -> MagnifierState {
        var s = self
        s.zoom = min(max(zoom.isFinite ? zoom : 1, 1), Self.zooms.last!)
        let half = 0.5 / s.zoom
        s.u = min(max(u.isFinite ? u : 0.5, half), 1 - half)
        s.v = min(max(v.isFinite ? v : 0.5, half), 1 - half)
        return s
    }
    func zoomed(to value: Double) -> MagnifierState {
        var s = self
        s.zoom = Self.zooms.min { abs($0 - value) < abs($1 - value) }!
        return s.clamped()
    }
    /// The next zoom up or down.
    func stepped(_ direction: Int) -> MagnifierState {
        let i = Self.zooms.firstIndex(of: zoomed(to: zoom).zoom)! + direction
        return zoomed(to: Self.zooms[min(max(i, 0), Self.zooms.count - 1)])
    }
    /// The view moved by `dx`, `dy` steps: right and down are positive.
    func panned(_ dx: Double, _ dy: Double) -> MagnifierState {
        var s = self
        s.u += dx * Self.panStep / max(1, zoom); s.v += dy * Self.panStep / max(1, zoom)
        return s.clamped()
    }
    /// The rectangle the enlarged picture takes, given its place at 1x: at 1x `base` itself.
    func rect(base: CGRect) -> CGRect {
        guard isOn else { return base }
        let s = clamped(), w = base.width * s.zoom, h = base.height * s.zoom
        return CGRect(x: base.midX - s.u * w, y: base.midY - s.v * h, width: w, height: h)
    }
    static func title(_ zoom: Double) -> String { zoom == 1 ? "Off" : String(format: "%g×", zoom) }
}

// MARK: - The magnifier on the running game

@MainActor final class Magnifier: ObservableObject {
    static let shared = Magnifier()
    /// Not with an external display: the phone shows no game picture to enlarge then.
    static var available: Bool { MadeiraConfig.flag("MADEIRA_MAGNIFIER") && !ExternalDisplay.active }

    @Published private(set) var state = MagnifierState()
    private var window: MagnifierWindow?
    private var watchers = Set<AnyCancellable>()

    func set(_ next: MagnifierState) {
        guard next != state else { return }
        let was = state.isOn
        state = next
        MetalBackedView.refreshDisplayMode(reason: "magnifier")
        if next.isOn != was { LogStore.shared.log("[magnifier] \(next.isOn ? "on \(next.zoom)x" : "off")") }
        if next.isOn { showBar() } else { window?.isHidden = true; window = nil; watchers.removeAll() }
    }

    private func showBar() {
        guard window == nil, let scene = UIApplication.shared.phoneScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        let w = MagnifierWindow(windowScene: scene)
        w.windowLevel = .normal + 103   // over the keyboard window (+102) and the touch controls (+101)
        w.backgroundColor = .clear
        let controller = UIHostingController(rootView: MagnifierBar(report: { [weak w] in w?.hitRect = $0 }))
        controller.view.backgroundColor = .clear
        w.rootViewController = controller
        w.isHidden = LibraryModel.shared.menu   // never made key: the game keeps the keyboard
        window = w
        // The bar goes with the session, and steps aside for the menu.
        let library = LibraryModel.shared
        Publishers.Merge(library.$current.map { _ in () }, library.$menu.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                if LibraryModel.shared.current == nil || !Magnifier.available { self?.set(MagnifierState()); return }
                self?.window?.isHidden = LibraryModel.shared.menu
            }
            .store(in: &watchers)
    }
}

/// Takes touches only on the bar; the rest of the screen is the game's.
private final class MagnifierWindow: UIWindow {
    var hitRect = CGRect.zero
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        hitRect.insetBy(dx: -4, dy: -4).contains(point) ? super.hitTest(point, with: event) : nil
    }
}

/// Smaller and larger, four arrows and a close; the handle moves the bar, which stays where it was left.
private struct MagnifierBar: View {
    let report: (CGRect) -> Void
    @ObservedObject private var magnifier = Magnifier.shared
    @AppStorage("magnifierBarX") private var nx = 0.5
    @AppStorage("magnifierBarY") private var ny = 0.0
    @GestureState private var drag = CGSize.zero
    @State private var barSize = CGSize(width: 380, height: 48)

    var body: some View {
        GeometryReader { geo in
            let c = center(geo, shift: drag)
            let frame = CGRect(x: c.x - barSize.width / 2, y: c.y - barSize.height / 2, width: barSize.width, height: barSize.height)
            bar(geo)
                .fixedSize()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { barSize = $0 }
                .position(c)
                .onAppear { report(frame) }
                .onChange(of: frame) { _, value in report(value) }
        }
        .ignoresSafeArea()
    }

    private func bar(_ geo: GeometryProxy) -> some View {
        let s = magnifier.state
        return HStack(spacing: 4) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.white.opacity(0.6)).frame(width: 40, height: 48).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { value in
                        let end = center(geo, shift: value.translation)
                        nx = end.x / max(1, geo.size.width); ny = end.y / max(1, geo.size.height)
                    })
                .accessibilityLabel("Move the magnifier bar")
            button("minus", "Smaller") { magnifier.set(s.stepped(-1)) }
            Text(verbatim: MagnifierState.title(s.zoom)).monospacedDigit().frame(minWidth: 40)
            button("plus", "Larger", s.zoom < MagnifierState.zooms.last!) { magnifier.set(s.stepped(1)) }
            button("chevron.left", "Move the view left") { magnifier.set(s.panned(-1, 0)) }
            button("chevron.up", "Move the view up") { magnifier.set(s.panned(0, -1)) }
            button("chevron.down", "Move the view down") { magnifier.set(s.panned(0, 1)) }
            button("chevron.right", "Move the view right") { magnifier.set(s.panned(1, 0)) }
            button("xmark", "Close the magnifier") { magnifier.set(MagnifierState()) }
        }
        .font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
        .padding(.trailing, 4).frame(height: 48)
        .background(Color.black.opacity(0.8), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 1))
    }

    private func button(_ symbol: String, _ label: LocalizedStringKey, _ on: Bool = true, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).opacity(on ? 1 : 0.35).frame(width: 36, height: 44).contentShape(Rectangle()) }
            .buttonStyle(.plain).disabled(!on).accessibilityLabel(label)
    }

    private func center(_ geo: GeometryProxy, shift: CGSize) -> CGPoint {
        let i = geo.safeAreaInsets, w = barSize.width / 2 + 8, h = barSize.height / 2 + 8
        return CGPoint(x: min(max(i.leading + w, geo.size.width * nx + shift.width), max(i.leading + w, geo.size.width - i.trailing - w)),
                       y: min(max(i.top + h, geo.size.height * ny + shift.height), max(i.top + h, geo.size.height - i.bottom - h)))
    }
}

/// The session menu's row, or its tile.
struct MagnifierRow: View {
    var tile = false
    @ObservedObject private var magnifier = Magnifier.shared
    var body: some View {
        if Magnifier.available {
            if tile {
                Menu { picker } label: { SessionTileLabel(title: "Magnifier", symbol: "plus.magnifyingglass", on: magnifier.state.isOn) }.buttonStyle(.plain)
            } else { picker.pickerStyle(.menu).padPicker("ss-magnifier", zoom, MagnifierState.zooms, when: PadSessionMenu.on) }
        }
    }
    private var zoom: Binding<Double> {
        Binding(get: { magnifier.state.zoom }, set: { zoom in
            magnifier.set(magnifier.state.zoomed(to: zoom))
            if zoom > 1 { LibraryModel.shared.menu = false }
        })
    }
    private var picker: some View {
        Picker("Magnifier", selection: zoom) {
            ForEach(MagnifierState.zooms, id: \.self) { Text(LocalizedStringKey(MagnifierState.title($0))).tag($0) }
        }
    }
}
