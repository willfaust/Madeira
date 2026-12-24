// SPDX-License-Identifier: GPL-3.0-or-later
// Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
import Foundation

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
