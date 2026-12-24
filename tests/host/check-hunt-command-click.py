#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-command-click: "Command works as Control" and a mouse click. Compiles HardwareInput.swift's key and button code
(with its real key gate, edges, key map and DesktopKeys' mapping) and checks what Windows is sent. Needs swiftc."""
from pathlib import Path
import os, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
hw, desk = (app / 'HardwareInput.swift').read_text(), (app / 'DesktopKeys.swift').read_text()


def member(text, start):
    """One brace-matched member."""
    i = text.index(start)
    j = text.index('{', i)
    depth = 0
    for k in range(j, len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1] + '\n'
    raise AssertionError(start)


def optional(text, start):      # absent before the fix
    return member(text, start) if start in text else ''


real = ''.join(member(hw, s) for s in ['struct PasteStroke', 'struct PasteText {', 'enum HardwareKeyMap {', 'enum MouseButton: Int', 'struct HeldEdges<', 'struct FocusGate<'])
body = ''.join(member(hw, s) for s in ['private func key(_ code: GCKeyCode', 'private func syncKeys() {', 'private func postedKey(',
                                       'private func syncButtons() {', 'private func releaseAll(_ why: String) {'])
body = (body + optional(hw, 'private func postCommandForClick() {')).replace('private ', '')
code = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0, sent: [String] = [], switches: [String: Bool] = [:]
func check(_ got: [String], _ want: [String], _ what: String) {
    print((got == want ? "PASS " : "FAIL ") + what + (got == want ? "" : " \(got)")); if got != want { failures += 1 }
}
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
/// What Windows is sent, by name.
enum SessionInput {
    static let names: [Int32: String] = [0x5b: "Win", 0x5c: "RWin", 0xa2: "Ctrl", 0xa3: "RCtrl", 0xa0: "Shift", 0x43: "C"]
    static func key(_ vk: Int32, _ d: Int32) { sent.append((names[vk] ?? "\(vk)") + (d == 1 ? "+" : "-")) }
    static func pointer(_ x: Int32, _ y: Int32, _ f: UInt32, _ d: UInt32) {
        sent.append([2: "Left+", 4: "Left-", 8: "Right+", 16: "Right-"][f] ?? "\(f)")
    }
}
class InputSettings { nonisolated(unsafe) static let shared = InputSettings(); var commandIsControl = true }
struct Entry { var desktop = true }
class LibraryModel { nonisolated(unsafe) static let shared = LibraryModel(); var activeEntry: Entry? = Entry() }
struct MouseTuning { static let current = MouseTuning(); func swapped(_ b: MouseButton) -> MouseButton { b } }
struct GCKeyCode { let rawValue: Int }
class LibraryKeyInput {}
enum MetalBackedView { static let keyboardTarget: AnyObject? = LibraryKeyInput() }
enum FirstResponder { static let current: AnyObject? = nil }
struct Reset { func reset() {} }
''' + real + member(desk, 'static func postedKey(').replace('static func', 'enum DesktopKeys { static func') + '}\n' + r'''
final class HardwareInput {
    static let pointerLockAvailable = false
    var keys = FocusGate<Int32>(), keysPosted = HeldEdges<Int32>(), buttonsPosted = HeldEdges<MouseButton>()
    var deferredCommands: Set<Int32> = [], gameButtons: Set<MouseButton> = [], pendingButtons: [MouseButton: Bool] = [:]
    var tickKeys = 0, keyboardFocused = true
    let motionLock = NSLock(), carry = Reset(), wheel = Reset()
    func refreshFocus(_ why: String) {}; func log(_ s: String) {}; func startTicker() {}
    func cancelPaste() {}; func pasteClipboard() { sent.append("paste") }; func togglePointerLock(why: String) {}
''' + body + r'''
    func press(_ b: MouseButton, _ down: Bool) { if down { gameButtons.insert(b) } else { gameButtons.remove(b) }; syncButtons() }
}
let cmd = GCKeyCode(rawValue: 0xE3), rcmd = GCKeyCode(rawValue: 0xE7), shift = GCKeyCode(rawValue: 0xE1), c = GCKeyCode(rawValue: 6), v = GCKeyCode(rawValue: 0x19)
func run(_ f: (HardwareInput) -> Void) -> [String] { sent = []; f(HardwareInput()); return sent }
func click(_ h: HardwareInput, _ b: MouseButton = .left) { h.press(b, true); h.press(b, false) }

check(run { $0.key(cmd, true); click($0); $0.key(cmd, false) }, ["Ctrl+", "Left+", "Left-", "Ctrl-"], "D6 Command-click is Control-click")
check(run { $0.key(cmd, true); click($0); click($0); $0.key(cmd, false) }, ["Ctrl+", "Left+", "Left-", "Left+", "Left-", "Ctrl-"], "D6 several clicks with Command held")
check(run { $0.key(rcmd, true); click($0, .right); $0.key(rcmd, false) }, ["RCtrl+", "Right+", "Right-", "RCtrl-"], "D6 the right Command and the right button")
check(run { $0.key(cmd, true); $0.press(.left, true); $0.key(cmd, false); $0.press(.left, false) }, ["Ctrl+", "Left+", "Ctrl-", "Left-"], "D6 Command let go first")
check(run { $0.key(cmd, true); click($0); $0.key(c, true); $0.key(c, false); $0.key(cmd, false) }, ["Ctrl+", "Left+", "Left-", "C+", "C-", "Ctrl-"], "D6 a click, then Command-C")
check(run { $0.key(cmd, true); click($0); $0.releaseAll("left") }, ["Ctrl+", "Left+", "Left-", "Ctrl-"], "D6 leaving the app lets Control go")
check(run { $0.key(cmd, true); click($0); $0.key(v, true); $0.key(v, false); $0.key(cmd, false) }, ["Ctrl+", "Left+", "Left-", "Ctrl-", "paste"], "D6 a click, then Command-V")
check(run { $0.key(cmd, true); $0.key(cmd, false) }, ["Win+", "Win-"], "a tap of Command still opens the Start menu")
check(run { $0.key(cmd, true); $0.key(c, true); $0.key(c, false); $0.key(cmd, false) }, ["Ctrl+", "C+", "C-", "Ctrl-"], "Command-C is as before")
check(run { $0.key(shift, true); click($0); $0.key(shift, false) }, ["Shift+", "Left+", "Left-", "Shift-"], "Shift-click is as before")
check(run { $0.press(.left, true); $0.key(cmd, true); $0.press(.left, false); $0.key(cmd, false) }, ["Left+", "Left-", "Win+", "Win-"], "Command during a drag waits, as before")
let before = ["Left+", "Left-", "Win+", "Win-"]
InputSettings.shared.commandIsControl = false
check(run { $0.key(cmd, true); click($0); $0.key(cmd, false) }, before, "with the setting off nothing changes")
InputSettings.shared.commandIsControl = true; LibraryModel.shared.activeEntry = Entry(desktop: false)
check(run { $0.key(cmd, true); click($0); $0.key(cmd, false) }, before, "in a game nothing changes")
LibraryModel.shared.activeEntry = Entry(); switches["MADEIRA_HUNT_COMMAND_CLICK"] = false
check(run { $0.key(cmd, true); click($0); $0.key(cmd, false) }, before, "switched off: as before")
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory(prefix='madeira-hunt-') as tmp:
    main, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    main.write_text(code)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), '-swift-version', '5', '-suppress-warnings', str(main), '-o', str(exe)], check=True)
    sys.exit(subprocess.run([str(exe)], timeout=30).returncode)
