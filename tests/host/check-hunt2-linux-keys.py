#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-linux-keys: a hardware keyboard and the on-screen keys in a game on the Wine Linux engine. Compiles the real
SessionInput.swift, HardwareInput.swift's key code and ObeliskLinux.swift's key routes with a stand-in engine that keeps
the keys it was told are down (its release call lets go of all of them). Needs swiftc."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
hw, desk, linux, display, session = ((app / n).read_text() for n in
    ['HardwareInput.swift', 'DesktopKeys.swift', 'ObeliskLinux.swift', 'ObeliskLinuxDisplay.swift', 'SessionInput.swift'])
swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / 'sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc')


def member(text, start):
    """One brace-matched member."""
    i = text.index(start)
    depth = 0
    for k in range(text.index('{', i), len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1] + '\n'
    raise AssertionError(start)


types = ''.join(member(hw, s) for s in ['struct PasteStroke', 'struct PasteText {', 'struct PasteQueue', 'enum HardwareKeyMap {', 'struct HeldEdges<', 'struct FocusGate<'])
keys = ''.join(member(hw, s) for s in ['private func key(_ code: GCKeyCode', 'private func syncKeys() {', 'private func postedKey(',
                                       'func cancelPaste() {']).replace('private ', '')
routes = ''.join(member(linux, s) for s in ['private func installSessionInput(', 'private func endSessionInput()', 'private func routeKey(',
                                            'private static func macKey(', 'private func routePointer(']).replace('private ', '')
code = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0, switches: [String: Bool] = [:], native: [String] = []
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
func winios_post_key(_ vk: Int32, _ down: Int32) { native.append("\(vk):\(down)") }
func winios_pointer(_ x: Int32, _ y: Int32, _ flags: UInt32, _ data: UInt32) {}
func winios_post_touch_down(_ x: Int32, _ y: Int32) {}
func winios_post_touch_move(_ x: Int32, _ y: Int32) {}
func winios_post_touch_up(_ x: Int32, _ y: Int32) {}
func winios_try_post_text(_ scalar: UInt32, _ vk: Int32, _ shift: Int32, _ interval: Int32) -> Int32 { 1 }
func winios_cancel_text() { native.append("cancel") }
class InputSettings { nonisolated(unsafe) static let shared = InputSettings(); var commandIsControl = false }
struct Entry { var desktop = false }
class LibraryModel { nonisolated(unsafe) static let shared = LibraryModel(); var activeEntry: Entry? = Entry() }
struct GCKeyCode { let rawValue: Int }
class LibraryKeyInput {}
enum MetalBackedView { static let keyboardTarget: AnyObject? = nil }
enum FirstResponder { static let current: AnyObject? = nil }
struct PadState { var connected = 0, buttons: UInt16 = 0, left_trigger: UInt8 = 0, right_trigger: UInt8 = 0, lx: Int16 = 0, ly: Int16 = 0, rx: Int16 = 0, ry: Int16 = 0 }
final class GamepadInput { nonisolated(unsafe) static let shared = GamepadInput(); func setLinuxOutput(_ f: ((Int32, PadState?) -> Void)?) {} }
''' + types + member(desk, 'static func postedKey(').replace('static func', 'enum DesktopKeys { static func') + '}\n' + member(display, 'enum ObeliskKeyMap {') + r'''
struct Core {
    func pointer(_ x: Double, _ y: Double, _ f: UInt32, _ d: UInt32) {}
    func hostState(_ s: Int32, _ c: Int32, _ b: UInt16, _ lt: UInt8, _ rt: UInt8, _ lx: Int16, _ ly: Int16, _ rx: Int16, _ ry: Int16) {}
}
/// The Linux session's routes over an engine that remembers what is down.
final class Session: @unchecked Sendable {
    var down = Set<UInt32>(), pressed: [UInt32] = [], typed = "", core: Core? = Core()
    var linuxKeys = Set<Int32>(), linuxPointer = CGPoint.zero
    let desktopSize = CGSize(width: 1280, height: 720)
    func key(code: UInt32, down d: Bool, modifiers: UInt32) { if d { down.insert(code); pressed.append(code) } else { down.remove(code) } }
    func releaseKeys() { down.removeAll() }
    func typeText(code: UInt32, shift: Bool, text: String?) { typed += text ?? "" }
''' + routes + r'''
}
final class HardwareInput {
    static let pointerLockAvailable = false
    var keys = FocusGate<Int32>(), keysPosted = HeldEdges<Int32>(), deferredCommands: Set<Int32> = []
    var tickKeys = 0, keyboardFocused = true, pasteTimer: Timer?, pasteText = PasteQueue()
    func refreshFocus(_ why: String) {}; func log(_ s: String) {}; func startTicker() {}
    func pasteClipboard() {}; func togglePointerLock(why: String) {}
''' + keys + r'''
}
func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
let w = GCKeyCode(rawValue: 0x1A), space = GCKeyCode(rawValue: 0x2C), shift = GCKeyCode(rawValue: 0xE1)
let macW: UInt32 = 0x0D, macSpace: UInt32 = 0x31, macShift: UInt32 = 0x38
@MainActor func start() -> (Session, HardwareInput) { let s = Session(); s.installSessionInput(Core()); return (s, HardwareInput()) }
@MainActor func jump() -> Set<UInt32> {
    let (s, h) = start()
    h.key(w, true); settle(); h.key(space, true); settle()
    let held = s.down
    h.key(space, false); h.key(w, false); settle()
    check(s.down.isEmpty, "every key is up once the fingers are")
    return held
}
MainActor.assumeIsolated {
    check(jump() == [macW, macSpace], "K1 W stays down in the game when Space is pressed too")
    do {
        let (s, h) = start()
        h.key(shift, true); h.key(w, true); settle(); h.key(space, true); h.key(space, false); settle()
        check(s.down == [macShift, macW], "K1 running with Shift and W goes on after a tap of Space")
        SessionInput.key(0x44, 1); settle(); h.key(space, true); settle()   // an on-screen D held as the hardware Space comes
        check(s.down.contains(0x02), "K1 an on-screen key stays down too")
        s.endSessionInput()
        check(s.down.isEmpty, "the end of the session lets go of everything")
        native = []; SessionInput.key(0x44, 0); check(native == ["68:0"], "after it keys go to Wine iOS's queue")
    }
    do {
        let (s, _) = start()
        var missing: [Int32] = []
        let pad = (0x60...0x6b).map { Int32($0) } + [0x6d, 0x6e, 0x6f, 0x14, 0x2c, 0x91, 0x13, 0x90, 0xe2]
        for vk in pad { s.pressed = []; SessionInput.key(vk, 1); SessionInput.key(vk, 0); settle(); if s.pressed.count != 1 { missing.append(vk) } }
        check(missing.isEmpty, "K2 the number pad, Caps Lock, Print Screen, Scroll Lock, Pause and Num Lock reach the game\(missing.isEmpty ? "" : ": \(missing.count) of \(pad.count) do not")")
        s.pressed = []; for vk in [0x61, 0x65, 0x60, 0x6b, 0x14] as [Int32] { SessionInput.key(vk, 1); SessionInput.key(vk, 0) }; settle()
        check(s.pressed == [0x53, 0x57, 0x52, 0x45, 0x39], "K2 as the right keys: 1, 5, 0, + and Caps Lock")
        s.pressed = []; SessionInput.key(0x31, 1); SessionInput.key(0x70, 1); SessionInput.key(0x0D, 1); settle()
        check(s.pressed == [0x12, 0x7A, 0x24], "1, F1 and Enter are as before")
        s.endSessionInput()
    }
    switches["MADEIRA_HUNT2_LINUX_KEYS"] = false
    check(jump() == [macSpace], "switched off: as before")
}
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory(prefix='madeira-hunt2-') as tmp:
    main, exe, other = Path(tmp) / 'main.swift', Path(tmp) / 'check', Path(tmp) / 'SessionInput.swift'
    main.write_text(code)
    other.write_text(session)
    subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', str(main), str(other), '-o', str(exe)], check=True)
    sys.exit(subprocess.run([str(exe)], timeout=30).returncode)
