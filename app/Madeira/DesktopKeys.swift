// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// Keys for Windows programs on the Wine desktop: the on-screen keyboard's extra row and Command
/// as Control. Foundation only (tests/host/check-desktop-keys.py compiles it).
enum DesktopKeys {
    /// The accessory row above the on-screen keyboard: (title, Windows virtual-key code). -1 pastes, 0 closes.
    private static let editing: [(title: String, vk: Int32)] = [
        ("Paste", -1), ("Esc", 0x1b), ("Ctrl", 0x11), ("Shift", 0x10), ("Alt", 0x12), ("Tab", 0x09), ("Enter", 0x0d),
        ("←", 0x25), ("↑", 0x26), ("↓", 0x28), ("→", 0x27),
        ("Home", 0x24), ("End", 0x23), ("PgUp", 0x21), ("PgDn", 0x22), ("Del", 0x2e),
    ]
    private static let functionKeys: [(title: String, vk: Int32)] = (1...12).map { (title: "F\($0)", vk: Int32(0x6f + $0)) }
    private static let close: [(title: String, vk: Int32)] = [("Done", 0)]
    /// (key-bar) env.MADEIRA_KEY_BAR = 1 adds the floating key bar and the extra keys below (off by default).
    static var barEnabled: Bool { MadeiraConfig.flag("MADEIRA_KEY_BAR", fallback: false) }
    /// Keys the row lacked: Insert, the Windows key, and two combinations games and Windows ask for.
    /// A combination's code is chordBase + its index in `chords`, so the row's (title, code) pairs stay as they are.
    static let chordBase: Int32 = 0x10000
    static let chords: [(title: String, keys: [Int32])] = [("Alt+Tab", [0x12, 0x09]), ("Alt+Enter", [0x12, 0x0d])]
    private static var extras: [(title: String, vk: Int32)] {
        chords.enumerated().map { (title: $0.element.title, vk: chordBase + Int32($0.offset)) } + [("Win", 0x5b), ("Ins", 0x2d)]
    }
    static var accessory: [(title: String, vk: Int32)] {
        barEnabled ? editing + extras + functionKeys + close : editing + functionKeys + close
    }
    /// What the floating key bar shows, in order. Same codes as the row; no Paste, no Done (the bar has a close button).
    static var bar: [(title: String, vk: Int32)] {
        let latches = editing.filter { modifiers.contains($0.vk) }
        let others = editing.filter { !modifiers.contains($0.vk) && $0.vk != -1 }
        return Array(others.prefix(1)) + extras + latches + Array(others.dropFirst()) + functionKeys
    }

    /// The combination a code stands for, nil for an ordinary key.
    static func chord(_ code: Int32) -> [Int32]? {
        let i = Int(code - chordBase)
        return code >= chordBase && i < chords.count ? chords[i].keys : nil
    }
    /// The key events of a combination as (code, 1 down / 0 up): each key down in order, then up in reverse.
    /// A key already held (a latch the player set) is neither pressed nor released again.
    static func chordEvents(_ keys: [Int32], held: Set<Int32>) -> [(Int32, Int32)] {
        let mine = keys.filter { !held.contains($0) }
        return mine.map { ($0, 1) } + mine.reversed().map { ($0, 0) }
    }

    /// Held between presses until pressed again, not tapped.
    static let modifiers: Set<Int32> = [0x10, 0x11, 0x12]

    /// Command is Windows' key (VK_LWIN, VK_RWIN); on a Mac it does what Control does elsewhere, so with
    /// the setting on it is posted as Control (VK_LCONTROL, VK_RCONTROL) when it is part of a shortcut.
    static func postedKey(_ vk: Int32, commandIsControl: Bool) -> Int32 {
        guard commandIsControl else { return vk }
        switch vk {
        case 0x5b: return 0xa2
        case 0x5c: return 0xa3
        default: return vk
        }
    }
}
