// SPDX-License-Identifier: GPL-3.0-only
// Portions copyright 2026 thebcd69 (BCD), https://github.com/thebcd69/bcd-games (GPL-3.0-only), modified for Madeira on 2026-12-23.
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
//
// Smooth motion: iOS 26 makes pictures between a Direct3D game's frames (VideoFrames.m). This file is the setting: one
// `video-frames` line per game (1 or 3 pictures between two frames; nothing until picked) and its rows in
// Game details › Display and the Session menu, where a change counts at once.
// Off switch: env.MADEIRA_VIDEO_FRAMES = 0 (no rows, no pictures).

import SwiftUI

enum VideoFrames {
    static let key = "video-frames"

    /// The pictures a line asks for: 1 or 3, else 0.
    static func pictures(_ line: String?) -> Int {
        switch Int((line ?? "").trimmingCharacters(in: .whitespaces)) ?? 0 {
        case 1, 2: return 1
        case 3: return 3
        default: return 0
        }
    }

    /// The app-wide switch, for the rows. Rows only where iOS can do it.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_VIDEO_FRAMES") && supported }
    static let supported: Bool = {
        if #available(iOS 26.0, *) { return madeira_vframes_supported() != 0 }
        return false
    }()

    /// (hunt-screen-effects) A game's own setting, else madeira.cfg's; and what to keep for a choice: "Off" needs a line of
    /// its own (0) where madeira.cfg turns it on for every game. env.MADEIRA_HUNT_SCREEN_EFFECTS = 0: as before.
    static func shown(_ own: Int?) -> Int { own ?? appWide }
    static func kept(_ choice: Int) -> Int? { choice > 0 ? choice : appWide > 0 ? 0 : nil }
    private static var appWide: Int { MadeiraConfig.flag("MADEIRA_HUNT_SCREEN_EFFECTS") ? pictures(MadeiraConfig.get(key)) : 0 }

    /// What the running game uses. The panel is held at its maximum while it is not 0 (ProMotionIntent.maxHz).
    private(set) static var running = 0

    /// At launch, before the game draws: this game's `video-frames` line, else madeira.cfg's. A game's own
    /// `env.MADEIRA_VIDEO_FRAMES = 0` counts too, and MetalFX frame generation goes first.
    static func atLaunch(_ gameLines: [String: String]) {
        let asked = pictures(gameLines[key] ?? MadeiraConfig.get(key))
        let off = gameLines["env.MADEIRA_VIDEO_FRAMES"].map { ["0", "off", "no", "false"].contains($0.lowercased()) }
            ?? !MadeiraConfig.flag("MADEIRA_VIDEO_FRAMES")
        guard asked > 0 else { running = 0; madeira_vframes_set(0); return }
        let why = off ? "env.MADEIRA_VIDEO_FRAMES = 0" : !supported ? "this device or iOS version cannot do it"
            : LosslessScaling.live ? "Lossless Scaling frame generation is on for this game"
            : MadeiraConfig.flag("MADEIRA_FRAMEGEN", fallback: false) ? "MetalFX frame generation is on for this game" : nil
        running = why == nil ? asked : 0
        madeira_vframes_set(Int32(running))
        LogStore.shared.log("[video-frames] " + (why.map { "not used: \($0)" }
            ?? "up to \(asked) between two frames for this game (off: env.MADEIRA_VIDEO_FRAMES = 0)"))
        if running > 0 { DispatchQueue.main.async { holdPanel() } }
    }
    static func ended() { running = 0; madeira_vframes_set(0) }

    /// Session menu, main thread: at once.
    static func change(to pictures: Int) {
        guard pictures != running else { return }
        running = pictures
        madeira_vframes_set(Int32(pictures))
        LogStore.shared.log("[video-frames] changed in the menu: \(pictures)")
        holdPanel()
    }
    private static func holdPanel() {
        if !ObeliskLinuxSession.shared.isGameSession { ProMotionIntent.apply(mode: madeira_get_vsync_locked()) }
    }

    /// What it does right now, for the Session menu.
    static func status() -> String {
        var game = 0.0, made = 0.0, ms = 0.0
        var why = [CChar](repeating: 0, count: 200)
        switch madeira_vframes_status(&game, &made, &ms, &why, Int32(why.count)) {
        case 1: return L("Starting. The first pictures come after a few seconds.")
        case 2: return L("Ready, but the screen or the graphics chip has no room for more pictures. A lower FPS limit helps.")
        case 3: return String(format: L("The game draws %lld a second, iOS adds %lld."), Int(game.rounded()), Int(made.rounded()))
        case 4: return String(format: L("Not possible here: %@"), String(cString: why))
        default: return ""
        }
    }
}

/// The choice, and what it costs. `pictures` is the game's own setting (0 = off).
struct VideoFramesRows: View {
    let pictures: Int
    /// The Session menu: the running game changes at once.
    var live = false
    let commit: (Int) -> Void

    var body: some View {
        let choice = Binding(get: { pictures }, set: { commit($0) })
        let row = Picker("Smooth motion (iOS 26)", selection: choice) {
            Text("Off").tag(0)
            Text("One extra picture").tag(1)
            Text("Up to three extra pictures").tag(3)
        }
        if live { row.pickerStyle(.menu).padPicker("ss-videoframes", choice, [0, 1, 3], when: PadSessionMenu.on) }
        else { row.padItem("gd-videoframes", cornerRadius: 12, inset: -6) { commit(padNext([0, 1, 3], after: pictures)) } }
        if pictures > 0 {
            if live {
                TimelineView(.periodic(from: .now, by: 1)) { _ in Text(verbatim: VideoFrames.status()) }
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("iOS draws pictures between the game's frames. Adds a little input delay, uses about 30 MB of memory at 1280x720 plus Apple's own model, and more battery. Works up to about 1280x720, for Direct3D games. Best with a 30 FPS limit.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
