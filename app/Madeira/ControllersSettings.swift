// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// controllers-tab (Dec 17 2026): Settings › Controllers. Lists the paired
// controllers with the player (XInput slot 0-3) each one is for Windows games,
// their type and battery; swaps players; a live button test per controller;
// the "Community controller layouts" toggle (layout-share) and "Player lights".
//
//    env.MADEIRA_CONTROLLERS_TAB = 1   shows the page (default OFF)
//
// The page only reads GameController and asks GamepadInput (which owns the
// slots on its queue) for the slot list and for swaps. With the switch off
// nothing here runs and GamepadInput behaves as before.

import SwiftUI
import CoreHaptics
@preconcurrency import GameController

enum ControllersTab {
    /// Off by default: the Settings row and everything on the page.
    static var enabled: Bool { MadeiraConfig.get("env.MADEIRA_CONTROLLERS_TAB") == "1" }

    /// "Community controller layouts" toggle. Starts on.
    static let layoutShareKey = "madeira.layoutShare"
    /// "Player lights" toggle. Starts on.
    static let playerLightsKey = "madeira.playerLights"

    /// The layout-share switch (CommunityLayouts.enabled): an explicit
    /// env.MADEIRA_LAYOUT_SHARE = 0 or 1 in madeira.cfg wins; with no line it
    /// follows the toggle here when this page is on, else it stays off.
    static var layoutShareOn: Bool {
        if let v = MadeiraConfig.get("env.MADEIRA_LAYOUT_SHARE") { return v != "0" }
        guard enabled else { return false }
        return UserDefaults.standard.object(forKey: layoutShareKey) as? Bool ?? true
    }

    /// GamepadInput sets each pad's playerIndex to its slot when this is true.
    static var playerLightsOn: Bool {
        guard enabled else { return false }
        return UserDefaults.standard.object(forKey: playerLightsKey) as? Bool ?? true
    }

    static func typeName(_ c: GCController) -> String {
        let cat = c.productCategory.lowercased()
        if cat.contains("xbox") { return "Xbox" }
        if cat.contains("dualsense") { return "DualSense" }
        if cat.contains("dualshock") { return "DualShock 4" }
        if cat.contains("switch") || cat.contains("joy-con") { return "Nintendo" }
        if cat.contains("mfi") { return "MFi" }
        return c.productCategory.isEmpty ? "Controller" : c.productCategory
    }

    static func batteryText(_ c: GCController) -> String {
        guard let b = c.battery else { return "Unknown" }
        let pct = "\(Int((b.batteryLevel * 100).rounded()))%"
        switch b.batteryState {
        case .charging: return "\(pct), charging"
        case .full: return "Full"
        case .discharging: return "\(pct), not charging"
        default: return b.batteryLevel > 0 ? pct : "Unknown"
        }
    }
}

/// The slot list, refreshed on connect/disconnect and every 2 s (battery).
@MainActor final class ControllersModel: ObservableObject {
    @Published var slots: [GCController?] = [nil, nil, nil, nil]
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?

    func start() {
        guard observers.isEmpty else { return }
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // GamepadInput refreshes its slots on the same notification; read after it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { self?.reload() } }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        reload()
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        timer?.invalidate(); timer = nil
    }

    func reload() {
        GamepadInput.shared.slotControllers { [weak self] list in self?.slots = list }
    }

    func swap(_ a: Int, _ b: Int) {
        GamepadInput.shared.swapSlots(a, b) { [weak self] list in self?.slots = list }
    }

    struct Filled: Identifiable {
        let slot: Int
        let controller: GCController
        var id: Int { slot }
    }
    var filled: [Filled] {
        slots.enumerated().compactMap { i, c in c.map { Filled(slot: i, controller: $0) } }
    }
}

struct ControllersSettingsPage: View {
    @StateObject private var model = ControllersModel()
    @AppStorage(ControllersTab.layoutShareKey) private var layoutShare = true
    @AppStorage(ControllersTab.playerLightsKey) private var playerLights = true

    var body: some View {
        Group {
            Section {
                if model.filled.isEmpty {
                    Text("No controller connected").foregroundStyle(.secondary)
                }
                ForEach(model.filled) { item in
                    NavigationLink {
                        ControllerDetailPage(model: model, slot: item.slot)
                    } label: { ControllerRow(controller: item.controller, slot: item.slot) }
                }
            } header: { Text("Connected") } footer: {
                Text("Windows games see up to 4 controllers. Each one you pair gets the next free player. Pair more in iOS Settings › Bluetooth. Touch controls, when a game shows them, are player 1 as well.")
            }
            if model.filled.count >= 2 {
                Section {
                    Button("Swap Player \(model.filled[0].slot + 1) and Player \(model.filled[1].slot + 1)") {
                        model.swap(model.filled[0].slot, model.filled[1].slot)
                    }
                } footer: {
                    Text("Applies at once, also in a running game. Lasts until the controller disconnects.")
                }
            }
            Section {
                if MadeiraConfig.get("env.MADEIRA_LAYOUT_SHARE") != nil {
                    LabeledContent("Community controller layouts",
                                   value: ControllersTab.layoutShareOn ? "On (madeira.cfg)" : "Off (madeira.cfg)")
                } else {
                    Toggle("Community controller layouts", isOn: $layoutShare)
                }
            } header: { Text("Layouts") } footer: {
                Text("Shows the Controller Layouts button on game pages, where you can use or share touch and controller layouts other players uploaded.")
            }
            Section {
                Toggle("Player lights", isOn: $playerLights)
                    .onChange(of: playerLights) { _, _ in GamepadInput.shared.applyPlayerLightsNow() }
            } header: { Text("Players") } footer: {
                Text("Lights the player number on controllers that have player lights (PlayStation, Switch).")
            }
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }
}

private struct ControllerRow: View {
    let controller: GCController
    let slot: Int
    var body: some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.vendorName ?? "Controller").lineLimit(1)
                    Text("\(ControllersTab.typeName(controller)) · \(ControllersTab.batteryText(controller))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } icon: { Image(systemName: "gamecontroller.fill") }
            Spacer()
            Text("Player \(slot + 1)")
                .font(.caption.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Color.accentColor))
        }
    }
}

struct ControllerDetailPage: View {
    @ObservedObject var model: ControllersModel
    @State var slot: Int
    @State private var rumbleNote: String?

    private var controller: GCController? { model.slots.indices.contains(slot) ? model.slots[slot] : nil }

    var body: some View {
        Form {
            if let controller {
                Section {
                    ButtonTestView(controller: controller)
                        .frame(height: 230)
                        .listRowInsets(EdgeInsets())
                } header: { Text("Button test") } footer: {
                    Text("Press anything: it lights up here. The game gets this controller as player \(slot + 1).")
                }
                Section {
                    Picker("Player", selection: Binding(get: { slot }, set: { new in
                        guard new != slot else { return }
                        let old = slot
                        model.swap(old, new)
                        slot = new
                    })) {
                        ForEach(0..<4, id: \.self) { Text("\($0 + 1)").tag($0) }
                    }
                    LabeledContent("Type", value: ControllersTab.typeName(controller))
                    LabeledContent("Battery", value: ControllersTab.batteryText(controller))
                    Button("Rumble to find it") { rumbleNote = ControllerRumble.pulse(controller) }
                    if let rumbleNote { Text(rumbleNote).font(.footnote).foregroundStyle(.secondary) }
                } header: { Text("This controller") } footer: {
                    Text("Changing the player swaps with whoever has it. Games that read only player 1 ignore the others.")
                }
            } else {
                Text("This controller disconnected.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Player \(slot + 1)").navigationBarTitleDisplayMode(.inline)
    }
}

/// What the controller sends, read on the main thread ~30 times a second.
private struct ButtonTestView: View {
    let controller: GCController

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30)) { _ in
            if let pad = controller.extendedGamepad { drawing(pad) }
            else { Text("This controller has no full gamepad profile.").foregroundStyle(.secondary) }
        }
    }

    private func drawing(_ p: GCExtendedGamepad) -> some View {
        GeometryReader { g in
            let w = g.size.width
            ZStack {
                bar("LT", p.leftTrigger.value).position(x: 70, y: 22)
                bar("RT", p.rightTrigger.value).position(x: w - 70, y: 22)
                pill("LB", p.leftShoulder.isPressed).position(x: 70, y: 50)
                pill("RB", p.rightShoulder.isPressed).position(x: w - 70, y: 50)
                stick(p.leftThumbstick, p.leftThumbstickButton?.isPressed ?? false).position(x: 70, y: 110)
                dpad(p.dpad).position(x: w * 0.36, y: 180)
                pill("View", p.buttonOptions?.isPressed ?? false).position(x: w / 2 - 34, y: 100)
                pill("Menu", p.buttonMenu.isPressed).position(x: w / 2 + 34, y: 100)
                stick(p.rightThumbstick, p.rightThumbstickButton?.isPressed ?? false).position(x: w * 0.64, y: 180)
                face("Y", p.buttonY.isPressed).position(x: w - 70, y: 80)
                face("X", p.buttonX.isPressed).position(x: w - 102, y: 112)
                face("B", p.buttonB.isPressed).position(x: w - 38, y: 112)
                face("A", p.buttonA.isPressed).position(x: w - 70, y: 144)
            }
        }
    }

    private func face(_ t: String, _ on: Bool) -> some View {
        Text(t).font(.system(size: 14, weight: .bold))
            .frame(width: 30, height: 30)
            .background(Circle().fill(on ? Color.accentColor : Color(.systemGray5)))
            .foregroundStyle(on ? Color.white : Color.secondary)
    }
    private func pill(_ t: String, _ on: Bool) -> some View {
        Text(t).font(.system(size: 10, weight: .semibold))
            .frame(width: 60, height: 16)
            .background(Capsule().fill(on ? Color.accentColor : Color(.systemGray5)))
            .foregroundStyle(on ? Color.white : Color.secondary)
    }
    private func bar(_ t: String, _ v: Float) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(t).font(.system(size: 10)).foregroundStyle(.secondary)
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.systemGray5))
                Capsule().fill(Color.accentColor).frame(width: CGFloat(max(0, min(1, v))) * 60)
            }.frame(width: 60, height: 8)
        }
    }
    private func stick(_ s: GCControllerDirectionPad, _ pressed: Bool) -> some View {
        ZStack {
            Circle().stroke(pressed ? Color.accentColor : Color(.systemGray4), lineWidth: 2).frame(width: 56, height: 56)
            Circle().fill(Color.accentColor).frame(width: 16, height: 16)
                .offset(x: CGFloat(s.xAxis.value) * 20, y: CGFloat(-s.yAxis.value) * 20)
        }
    }
    private func dpad(_ d: GCControllerDirectionPad) -> some View {
        let cell: (Bool) -> AnyView = { on in
            AnyView(RoundedRectangle(cornerRadius: 3).fill(on ? Color.accentColor : Color(.systemGray5)).frame(width: 18, height: 18))
        }
        return VStack(spacing: 2) {
            cell(d.up.isPressed)
            HStack(spacing: 20) { cell(d.left.isPressed); cell(d.right.isPressed) }
            cell(d.down.isPressed)
        }
    }
}

/// A short buzz on one controller, through its own haptics engine.
@MainActor enum ControllerRumble {
    private static var engines: [ObjectIdentifier: CHHapticEngine] = [:]

    static func pulse(_ controller: GCController) -> String? {
        guard let haptics = controller.haptics,
              let engine = engines[ObjectIdentifier(controller)] ?? haptics.createEngine(withLocality: .default) else {
            return "This controller has no rumble iOS can reach."
        }
        engines[ObjectIdentifier(controller)] = engine
        do {
            try engine.start()
            let event = CHHapticEvent(eventType: .hapticContinuous,
                                      parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: 1)],
                                      relativeTime: 0, duration: 0.5)
            let player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
            try player.start(atTime: CHHapticTimeImmediate)
            LogStore.shared.log("[controllers-tab] rumble pulse on \(controller.vendorName ?? "?")")
            return nil
        } catch {
            LogStore.shared.log("[controllers-tab] rumble failed: \(error)")
            return "Rumble did not start on this controller."
        }
    }
}

/// pad-rumble-ask: iOS can report haptics for a controller that has no motors, and some pass for another model. So the
/// first time a controller connects in the Library, on an iPhone, it shakes once and Madeira asks whether the player
/// felt it. The answer is kept for that controller and decides where its rumble plays (PadOutput.m, pad_rumble_felt).
/// Not asked: a model known not to rumble on iOS, a choice made in Settings, or a game that is starting or running.
/// Off: env.MADEIRA_PAD_RUMBLE_ASK = 0.
@MainActor final class PadRumbleAsk: ObservableObject {
    static let shared = PadRumbleAsk()
    static let feltKey = "madeira.padRumbleFelt"
    /// The controller the question is about.
    @Published var asking: GCController?
    private var skipped: Set<String> = []       // closed without an answer: not again in this app run
    private var waiting: Task<Void, Never>?

    static var on: Bool {
        CHHapticEngine.capabilitiesForHardware().supportsHaptics && MadeiraConfig.flag("MADEIRA_PAD_RUMBLE_ASK")
            && MadeiraConfig.flag("MADEIRA_PAD_RUMBLE_AUTO") && MadeiraConfig.get("env.MADEIRA_FORCE_PHONE_RUMBLE") == nil
    }
    /// The same text PadOutput.m builds.
    static func key(_ c: GCController) -> String { "\(c.vendorName ?? "")|\(c.productCategory)" }
    static var felt: [String: Bool] { UserDefaults.standard.dictionary(forKey: feltKey) as? [String: Bool] ?? [:] }

    /// Player 1's controller, when it is one to ask about.
    private func unknown(_ slots: [GCController?]) -> GCController? {
        guard let c = slots.first ?? nil, c.haptics != nil, winios_pad_name_without_rumble(c.vendorName ?? "") == 0,
              Self.felt[Self.key(c)] == nil, !skipped.contains(Self.key(c)) else { return nil }
        return c
    }

    /// Asks once the Library is up with nothing over it; gives up after two minutes.
    func look(free: @escaping @MainActor () -> Bool) {
        waiting?.cancel()
        guard Self.on, asking == nil else { return }
        waiting = Task { @MainActor [weak self] in
            for _ in 0..<40 {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                guard free() else { continue }
                GamepadInput.shared.slotControllers { slots in
                    if Self.on, self.asking == nil, free(), let c = self.unknown(slots) { self.ask(c) }
                }
                return
            }
        }
    }

    /// Settings' button: asks again, whatever was answered before.
    func again() {
        waiting?.cancel()
        GamepadInput.shared.slotControllers { slots in
            if let c = slots.first ?? nil { self.ask(c) }
        }
    }

    func ask(_ c: GCController) {
        madeira_pad_output_try()
        asking = c
    }

    // The alert may clear `asking` before its button's action runs, so each action is given its controller.
    func answer(_ c: GCController, felt: Bool) {
        var all = Self.felt
        all[Self.key(c)] = felt
        UserDefaults.standard.set(all, forKey: Self.feltKey)
        LogStore.shared.log("[pad-rumble] \"\(c.vendorName ?? "no name")\" (\(c.productCategory)): the player \(felt ? "felt it" : "felt nothing, the iPhone rumbles")")
        asking = nil
    }

    func skip() {
        if let c = asking { skipped.insert(Self.key(c)) }
        asking = nil
    }

    func shakeAgain(_ c: GCController) {
        asking = nil                            // the alert closes with its button: it comes back with the next shake
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            if GCController.controllers().contains(where: { $0 === c }) { ask(c) }
        }
    }
}

/// The question, over the Library (ContentView).
struct PadRumbleAskHost: ViewModifier {
    /// Nothing is starting, running or being asked.
    let free: @MainActor () -> Bool
    @ObservedObject private var model = PadRumbleAsk.shared

    func body(content: Content) -> some View {
        content
            .onAppear { model.look(free: isFree) }
            .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in model.look(free: isFree) }
            .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { note in
                if let c = note.object as? GCController, c === model.asking { model.asking = nil }
            }
            .alert("Did your controller shake?", isPresented: Binding(get: { model.asking != nil }, set: { if !$0 { model.skip() } }), presenting: model.asking) { c in
                Button("Yes") { model.answer(c, felt: true) }
                Button("No") { model.answer(c, felt: false) }
                Button("Shake Again") { model.shakeAgain(c) }
            } message: { _ in
                Text("Some controllers have no rumble, and iOS doesn't say which. If yours didn't shake, your iPhone shakes in games instead.")
            }
            .background { NewLookPopupLayer(shown: HuntPadPopups.on && model.asking != nil) { model.skip() } }
    }

    @MainActor private func isFree() -> Bool {
        guard free(), UIApplication.shared.applicationState == .active else { return false }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return !windows.contains { $0.rootViewController?.presentedViewController != nil }
    }
}
