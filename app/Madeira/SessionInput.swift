// SPDX-License-Identifier: GPL-3.0-or-later
// Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
import Foundation

/// (hunt-session-keys) The key bar and the keyboard row's combinations go where every other key goes, so they also reach
/// a game on the Wine Linux engine. Off: env.MADEIRA_HUNT_SESSION_KEYS = 0.
enum HuntSessionKeys {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT_SESSION_KEYS") }
    static func post(_ vk: Int32, _ down: Int32) {
        if on { SessionInput.key(vk, down) } else { winios_post_key(vk, down) }
    }
}

/// (hunt2-linux-keys) On the Wine Linux engine a held key stays down when another key is pressed, and the number pad, Caps Lock,
/// Print Screen, Scroll Lock, Pause and Num Lock reach the game. Off: env.MADEIRA_HUNT2_LINUX_KEYS = 0.
enum Hunt2LinuxKeys {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT2_LINUX_KEYS") }
}

/// (hunt2-shared-holds) Two controls on one key or mouse button (a fire button for each thumb, a stick and a D-pad on the
/// arrows): it goes up when the last of them lets go, not the first. Off: env.MADEIRA_HUNT2_SHARED_HOLDS = 0.
enum SharedHolds {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT2_SHARED_HOLDS") }
    private static let lock = NSLock()
    /// Who holds each input now: a virtual key, or 0x10000 + a mouse button's down flag.
    nonisolated(unsafe) private static var owners: [Int32: Set<String>] = [:]
    /// Whether this press or release goes to the game.
    private static func passes(_ input: Int32, _ down: Bool, _ owner: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if down { owners[input, default: []].insert(owner) } else { owners[input]?.remove(owner) }
        return down || !on || owners[input]?.isEmpty ?? true
    }
    static func key(_ vk: Int32, _ down: Bool, by owner: String) {
        if passes(vk, down, owner) { SessionInput.key(vk, down ? 1 : 0) }
    }
    /// `flag`: MOUSEEVENTF's button down flag, or the up flag, which is twice that.
    static func button(_ flag: UInt32, _ down: Bool, by owner: String) {
        if passes(0x10000 + Int32(down ? flag : flag / 2), down, owner) { SessionInput.pointer(0, 0, flag, 0) }
    }
    /// A new session starts with nothing held.
    static func reset() { lock.lock(); owners.removeAll(); lock.unlock() }
}

/// All native calls remain the fallback. Only an explicitly installed Linux
/// session redirects input; the pad sampler and mouse queue may call off-main.
enum SessionInput {
    private final class Routes: @unchecked Sendable {
        let lock = NSLock()
        var key: ((Int32, Int32) -> Void)?
        var pointer: ((Int32, Int32, UInt32, UInt32) -> Void)?
        var text: ((UInt32, Int32, Int32) -> Void)?
        var cancel: (() -> Void)?
    }
    private static let routes = Routes()
    static func install(key: ((Int32, Int32) -> Void)?, pointer: ((Int32, Int32, UInt32, UInt32) -> Void)?,
                        text: ((UInt32, Int32, Int32) -> Void)?, cancel: (() -> Void)?) {
        routes.lock.lock(); defer { routes.lock.unlock() }
        routes.key = key; routes.pointer = pointer; routes.text = text; routes.cancel = cancel
    }
    static func key(_ vk: Int32, _ down: Int32) {
        routes.lock.lock(); let route = routes.key; routes.lock.unlock()
        if let route { route(vk, down) } else { winios_post_key(vk, down) }
    }
    static func pointer(_ x: Int32, _ y: Int32, _ flags: UInt32, _ data: UInt32) {
        routes.lock.lock(); let route = routes.pointer; routes.lock.unlock()
        if let route { route(x, y, flags, data) } else { winios_pointer(x, y, flags, data) }
    }
    static func touchDown(_ x: Int32, _ y: Int32) {
        routes.lock.lock(); let route = routes.pointer; routes.lock.unlock()
        if let route { route(x, y, 0x8003, 0) } else { winios_post_touch_down(x, y) }
    }
    static func touchMove(_ x: Int32, _ y: Int32) {
        routes.lock.lock(); let route = routes.pointer; routes.lock.unlock()
        if let route { route(x, y, 0x8001, 0) } else { winios_post_touch_move(x, y) }
    }
    static func touchUp(_ x: Int32, _ y: Int32) {
        routes.lock.lock(); let route = routes.pointer; routes.lock.unlock()
        if let route { route(x, y, 0x8004, 0) } else { winios_post_touch_up(x, y) }
    }
    static func text(_ scalar: UInt32, _ vk: Int32, _ shift: Int32, _ interval: Int32) -> Int32 {
        routes.lock.lock(); let route = routes.text; routes.lock.unlock()
        if let route { route(scalar, vk, shift); return 1 }
        return winios_try_post_text(scalar, vk, shift, interval)
    }
    static func cancelText() {
        routes.lock.lock(); let route = routes.cancel; routes.lock.unlock()
        if let route { route() } else { winios_cancel_text() }
    }
}
