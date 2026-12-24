// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 thebcd69 (BCD). Ported from BCD 0.1.1024, app/Madeira/BCDTurbo.swift and BCDInputPage.swift (GPL-3.0-only with
// additional terms under GPL-3.0 section 7, see THIRD-PARTY-NOTICES.md), changed for Madeira's PadAssist, December 2026.
//
// Macros: a button of player 1's controller, paired or on the screen, plays a short chain of presses instead of itself: once for
// each press, again and again while it is held, or held down until it is pressed again. Per game (PadAssistSettings.macros), none
// until the player sets one. GamepadInput.applyAssist runs them on the same sample as gyro aim and turbo, so XInput, the HID
// controller and keyboard-and-mouse mode all see the result. Off: env.MADEIRA_PAD_MACROS = 0.
import Foundation
import SwiftUI

// MARK: - Pure pad macros

enum PadMacroInput: String, CaseIterable, Sendable {
    case a, b, x, y, lb, rb, lt, rt, l3, r3, up, down, left, right, start, back

    /// XInput's button bit; 0 for the triggers.
    var mask: UInt16 {
        switch self {
        case .a: return 0x1000
        case .b: return 0x2000
        case .x: return 0x4000
        case .y: return 0x8000
        case .lb: return 0x0100
        case .rb: return 0x0200
        case .l3: return 0x0040
        case .r3: return 0x0080
        case .up: return 0x0001
        case .down: return 0x0002
        case .left: return 0x0004
        case .right: return 0x0008
        case .start: return 0x0010
        case .back: return 0x0020
        case .lt, .rt: return 0
        }
    }
    var title: String {
        switch self {
        case .up: return "D-pad up"
        case .down: return "D-pad down"
        case .left: return "D-pad left"
        case .right: return "D-pad right"
        case .start: return "Menu"
        case .back: return "View"
        default: return rawValue.uppercased()
        }
    }
    /// The buttons a macro can sit on.
    static let triggers: [PadMacroInput] = [.a, .b, .x, .y, .lb, .rb, .lt, .rt, .l3, .r3]
    static func named(_ text: String) -> PadMacroInput? {
        PadMacroInput(rawValue: text.trimmingCharacters(in: .whitespaces).lowercased())
    }
}

extension AssistPad {
    func holds(_ input: PadMacroInput) -> Bool {
        switch input {
        case .lt: return lt > GyroAim.triggerHeld
        case .rt: return rt > GyroAim.triggerHeld
        default: return buttons & input.mask != 0
        }
    }
    mutating func press(_ input: PadMacroInput) {
        switch input {
        case .lt: lt = 255
        case .rt: rt = 255
        default: buttons |= input.mask
        }
    }
    mutating func clear(_ input: PadMacroInput) {
        switch input {
        case .lt: lt = 0
        case .rt: rt = 0
        default: buttons &= ~input.mask
        }
    }
}

/// One macro as it plays: each step is a chord of inputs pressed together, an empty step a pause.
struct PadMacro: Equatable, Sendable {
    enum Mode: String, CaseIterable, Sendable {
        case once, repeating = "repeat", hold
        var title: String {
            switch self {
            case .once: return "Once for each press"
            case .repeating: return "Again and again while held"
            case .hold: return "Held down until pressed again"
            }
        }
    }
    var trigger: PadMacroInput
    var mode: Mode
    var steps: [[PadMacroInput]]
    /// Milliseconds a step is held, and the same again before the next one.
    var stepMillis: Int

    static let slots = 3
    static let maxSteps = 12
    static let stepChoices = [30, 60, 100, 150, 250]
    static let defaultStep = 60

    var total: Int { steps.count * 2 * stepMillis }

    /// The inputs down at `elapsed` milliseconds into a run.
    func output(at elapsed: Int) -> [PadMacroInput] {
        guard !steps.isEmpty, elapsed >= 0 else { return [] }
        let slot = elapsed / (2 * stepMillis)
        guard slot < steps.count, elapsed % (2 * stepMillis) < stepMillis else { return [] }
        return steps[slot]
    }

    /// "a, a, lb+a, -": a chord is names joined by +, "-" a pause; a step with an unknown name is dropped; at most maxSteps.
    static func parse(_ text: String) -> [[PadMacroInput]] {
        var out: [[PadMacroInput]] = []
        for token in text.lowercased().split(separator: ",") {
            let word = token.trimmingCharacters(in: .whitespaces)
            if word == "-" {
                out.append([])
            } else {
                let names = word.split(separator: "+")
                let inputs = names.compactMap { PadMacroInput.named(String($0)) }
                guard !inputs.isEmpty, inputs.count == names.count else { continue }
                var chord: [PadMacroInput] = []
                for input in inputs where !chord.contains(input) { chord.append(input) }
                out.append(chord)
            }
            if out.count == maxSteps { break }
        }
        return out
    }
    static func text(_ steps: [[PadMacroInput]]) -> String {
        steps.map { $0.isEmpty ? "-" : $0.map(\.rawValue).joined(separator: "+") }.joined(separator: ", ")
    }
    static func words(_ steps: [[PadMacroInput]]) -> String {
        steps.map { $0.isEmpty ? "pause" : $0.map(\.title).joined(separator: " + ") }.joined(separator: ", ")
    }

    /// The game's macros that can play: a button, at least one press, and one macro a button (the first).
    static func live(_ s: PadAssistSettings) -> [PadMacro] {
        var out: [PadMacro] = []
        for slot in s.macros.prefix(slots) {
            guard let button = PadMacroInput.named(slot.button), PadMacroInput.triggers.contains(button),
                  !out.contains(where: { $0.trigger == button }) else { continue }
            let steps = parse(slot.steps)
            guard steps.contains(where: { !$0.isEmpty }) else { continue }
            out.append(PadMacro(trigger: button, mode: Mode(rawValue: slot.mode) ?? .once, steps: steps,
                                stepMillis: max(20, min(500, s.macroStep))))
        }
        return out
    }
}

/// Plays the macros: which button was down at the last sample, and where each run is.
struct PadMacroPlayer: Sendable {
    private var wasDown = [Bool](repeating: false, count: PadMacro.slots)
    private var started = [UInt64?](repeating: nil, count: PadMacro.slots)
    private var holding = [Bool](repeating: false, count: PadMacro.slots)

    /// `raw` is the controller as the player holds it, `pad` what the game is about to see; `now` is in milliseconds.
    /// A macro's own button never reaches the game; what the macros press is added to the rest.
    mutating func apply(_ macros: [PadMacro], raw: AssistPad, to pad: inout AssistPad, now: UInt64) {
        var pressed: [PadMacroInput] = []
        for (i, macro) in macros.prefix(PadMacro.slots).enumerated() {
            let down = raw.holds(macro.trigger), was = wasDown[i]
            wasDown[i] = down
            pad.clear(macro.trigger)
            guard macro.total > 0 else { continue }
            switch macro.mode {
            case .once:
                if down && !was && started[i] == nil { started[i] = now }
                guard let t0 = started[i] else { continue }
                let elapsed = Int(clamping: now &- t0)
                if elapsed >= macro.total { started[i] = nil } else { pressed += macro.output(at: elapsed) }
            case .repeating:
                guard down else { started[i] = nil; continue }
                let t0 = started[i] ?? now
                started[i] = t0
                pressed += macro.output(at: Int(clamping: now &- t0) % macro.total)
            case .hold:
                if down && !was { holding[i].toggle() }
                if holding[i] { pressed += macro.steps.joined() }
            }
        }
        pressed.forEach { pad.press($0) }
    }

    mutating func reset() { self = PadMacroPlayer() }
}

// MARK: - Settings rows

/// The Macros part of the Gyro aim & turbo page (PadAssistPage). Steps are added with buttons, so neither a
/// keyboard nor a touch is needed.
struct PadMacroRows: View {
    @Binding var settings: PadAssistSettings?
    @State private var next = PadMacroInput.a

    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_PAD_MACROS") }

    private func slot(_ i: Int) -> PadAssistSettings.MacroSlot {
        let all = settings?.macros ?? []
        return i < all.count ? all[i] : PadAssistSettings.MacroSlot()
    }
    private func change(_ i: Int, _ edit: (inout PadAssistSettings.MacroSlot) -> Void) {
        var s = settings ?? PadAssistSettings()
        while s.macros.count <= i { s.macros.append(PadAssistSettings.MacroSlot()) }
        edit(&s.macros[i])
        while let last = s.macros.last, last == PadAssistSettings.MacroSlot() { s.macros.removeLast() }
        settings = s
    }
    private func setSteps(_ i: Int, _ steps: [[PadMacroInput]]) { change(i) { $0.steps = PadMacro.text(steps) } }

    var body: some View {
        ForEach(0..<PadMacro.slots, id: \.self) { i in
            // A slot appears once the one before it has a button.
            if i == 0 || !slot(i - 1).button.isEmpty || !slot(i).button.isEmpty { section(i) }
        }
        if settings?.macros.isEmpty == false {
            Section {
                let time = Binding(get: { settings?.macroStep ?? PadMacro.defaultStep },
                                   set: { var s = settings ?? PadAssistSettings(); s.macroStep = $0; settings = s })
                Picker("Step time", selection: time) {
                    ForEach(PadMacro.stepChoices, id: \.self) { Text("\($0) ms").tag($0) }
                }
                .padPicker("pa-macro-time", time, PadMacro.stepChoices)
            } footer: { Text("How long each press is held, and the pause after it.") }
        }
    }

    private func section(_ i: Int) -> some View {
        let macro = slot(i), steps = PadMacro.parse(macro.steps)
        let button = Binding(get: { slot(i).button }, set: { v in change(i) { $0.button = v } })
        let mode = Binding(get: { PadMacro.Mode(rawValue: slot(i).mode) ?? .once }, set: { v in change(i) { $0.mode = v.rawValue } })
        let full = steps.count >= PadMacro.maxSteps
        let canJoin = steps.last.map { !$0.isEmpty && !$0.contains(next) } ?? false
        return Section {
            Picker("Button", selection: button) {
                Text("Off").tag("")
                ForEach(PadMacroInput.triggers, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .padPicker("pa-macro\(i)-button", button, [""] + PadMacroInput.triggers.map(\.rawValue))
            if !macro.button.isEmpty {
                Picker("Plays", selection: mode) {
                    ForEach(PadMacro.Mode.allCases, id: \.self) { Text(LocalizedStringKey($0.title)).tag($0) }
                }
                .padPicker("pa-macro\(i)-mode", mode, PadMacro.Mode.allCases)
                LabeledContent("Presses") {
                    Text(steps.isEmpty ? "None yet" : PadMacro.words(steps)).multilineTextAlignment(.trailing)
                }
                Picker("Next press", selection: $next) {
                    ForEach(PadMacroInput.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .padPicker("pa-macro\(i)-next", $next, PadMacroInput.allCases)
                Button("Add press") { setSteps(i, steps + [[next]]) }.disabled(full)
                    .padRow("pa-macro\(i)-add", when: !full) { setSteps(i, steps + [[next]]) }
                Button("Press together with the last one") { setSteps(i, steps.dropLast() + [steps[steps.count - 1] + [next]]) }.disabled(!canJoin)
                    .padRow("pa-macro\(i)-join", when: canJoin) { setSteps(i, steps.dropLast() + [steps[steps.count - 1] + [next]]) }
                Button("Add pause") { setSteps(i, steps + [[]]) }.disabled(full)
                    .padRow("pa-macro\(i)-pause", when: !full) { setSteps(i, steps + [[]]) }
                Button("Remove the last one", role: .destructive) { setSteps(i, Array(steps.dropLast())) }.disabled(steps.isEmpty)
                    .padRow("pa-macro\(i)-remove", when: !steps.isEmpty) { setSteps(i, Array(steps.dropLast())) }
            }
        } header: { Text("Macro \(i + 1)") } footer: {
            if i == 0 {
                Text("The button plays these presses instead of itself, on the controller and on the touch controller. The game does not see the button while its macro is set. Up to 12 presses. Online games may not allow macros.")
            }
        }
    }
}
