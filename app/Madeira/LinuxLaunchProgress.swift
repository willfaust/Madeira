// SPDX-License-Identifier: GPL-3.0-or-later
// Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
import Foundation

/// Only observations advance the stage. No elapsed-time or percentage estimate.
struct LinuxLaunchProgress {
    enum Stage: Int, CaseIterable {
        case preparing, runtime, prefix, arena, program, antiCheat, window, renderer, frames
        var key: String { ["preparing","runtime","prefix","arena","program","anti-cheat","window","renderer","frames"][rawValue] }
        var label: String {
            ["Preparing Wine Linux…", "Linux runtime ready", "Linux prefix ready", "JIT arena opened",
             "Wine launched the program", "Anti-cheat launcher observed", "Launcher window created; waiting for game rendering…",
             "Render swapchain created", "First displayed frames confirmed"][rawValue]
        }
    }
    private(set) var current: Stage = .preparing
    private(set) var observed: [Stage] = []
    private var pending = Data()
    private var discardingLine = false

    @discardableResult mutating func mark(_ stage: Stage) -> Bool {
        guard !observed.contains(stage) else { return false }
        observed.append(stage)
        if stage.rawValue >= current.rawValue { current = stage }
        return true
    }
    /// A native positive presentation of a new 3D buffer ends game loading.
    /// Launcher/GDI presentations and swapchain creation alone do not.
    @discardableResult mutating func confirmRenderedFrames(_ count: UInt64) -> Bool {
        guard count > 0 else { return false }
        let renderer = mark(.renderer)
        let frames = mark(.frames)
        return renderer || frames
    }
    @discardableResult mutating func consume(_ bytes: Data) -> Bool {
        pending.append(bytes)
        var changed = false
        var consumed = pending.startIndex
        while let newline = pending[consumed...].firstIndex(of: 10) {
            let length = pending.distance(from: consumed, to: newline)
            let line = pending[consumed..<newline]
            if !discardingLine && length <= 64 * 1024 {
                changed = consumeLine(String(decoding: line, as: UTF8.self)) || changed
            }
            consumed = pending.index(after: newline)
            discardingLine = false
        }
        pending.removeSubrange(pending.startIndex..<consumed)
        if pending.count > 64 * 1024 { pending.removeAll(keepingCapacity: false); discardingLine = true }
        return changed
    }
    @discardableResult mutating func consumeLine(_ line: String) -> Bool {
        // A credential-bearing line is not displayed, logged, or interpreted.
        if line.uppercased().contains("AUTH_" + "PASSWORD") { return false }
        if line.contains("arène JIT RX") && line.contains("Mio") { return mark(.arena) }
        if line.contains("[linux-game] stage=game") { return mark(.program) }
        if line.localizedCaseInsensitiveContains("EasyAntiCheat") || line.localizedCaseInsensitiveContains("anticheatlauncher") { return mark(.antiCheat) }
        if line.hasPrefix("[wsd-ios] client ") && line.contains(" : fenêtre ") { return mark(.window) }
        if line.contains("neptune: guest swapchain: created") { return mark(.renderer) }
        return false
    }
}
