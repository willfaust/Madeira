#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(hunt-session-keys) The key bar and the keyboard row's Alt+Tab and Alt+Enter on the Wine Linux engine.

Compiles the real SessionInput.swift and DesktopKeys.swift with the button code cut from LibraryKeyBar.swift and
Library.swift. A Linux session installs a route; every key must take it, and without one the native queue gets the
same events. Without swiftc the test fails.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
library = (app / 'Library.swift').read_text()
bar = (app / 'LibraryKeyBar.swift').read_text()
session = (app / 'SessionInput.swift').read_text()


def cut(text, start, end):
    assert text.count(start) == 1, start
    i = text.index(start) + len(start)
    return text[i:text.index(end, i)]


press = cut(bar, 'button.addAction(UIAction { [weak button] _ in\n', '            }, for: .touchUpInside)')
press = re.sub(r'.*button\?\.isSelected.*\n', '', press)
hide = cut(bar, 'guard window != nil else { return }\n', '        held.removeAll()')
chord = cut(library, '} else if let chord = DesktopKeys.chord(vk) {\n', '                } else { self.press(vk) }')
fixture = r'''
var native: [String] = [], linux: [String] = []
func winios_post_key(_ vk: Int32, _ down: Int32) { native.append("\(vk):\(down)") }
func winios_pointer(_ x: Int32, _ y: Int32, _ flags: UInt32, _ data: UInt32) {}
func winios_post_touch_down(_ x: Int32, _ y: Int32) {}
func winios_post_touch_move(_ x: Int32, _ y: Int32) {}
func winios_post_touch_up(_ x: Int32, _ y: Int32) {}
func winios_try_post_text(_ scalar: UInt32, _ vk: Int32, _ shift: Int32, _ interval: Int32) -> Int32 { 1 }
func winios_cancel_text() {}
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { true } }
enum Bar {
    static var held = Set<Int32>()
    static func press(_ code: Int32) {
PRESS
    }
    static func hide() {
HIDE
        held.removeAll()
    }
}
final class Row {
    var held = Set<Int32>()
    func press(_ vk: Int32) {
        if let chord = DesktopKeys.chord(vk) {
CHORD
        }
    }
}
@main struct Main {
    static func main() {
        func say(_ name: String, _ ok: Bool) { print((ok ? "PASS: " : "FAIL: ") + name) }
        func took(_ work: () -> Void) -> ([String], [String]) { native = []; linux = []; work(); return (native, linux) }
        let altTab = DesktopKeys.chordBase, esc: Int32 = 0x1b, ctrl: Int32 = 0x11
        let chordKeys = ["18:1", "9:1", "9:0", "18:0"]
        let plain = took { Bar.press(altTab); Bar.press(esc); Bar.press(ctrl); Bar.hide(); Row().press(altTab) }
        say("Wine iOS: the native queue gets every key", plain.1.isEmpty && plain.0 == chordKeys + ["27:1", "27:0", "17:1", "17:0"] + chordKeys)
        SessionInput.install(key: { linux.append("\($0):\($1)") }, pointer: nil, text: nil, cancel: nil)
        let keys = took { Bar.press(altTab); Bar.press(esc) }
        say("Wine Linux: the key bar's keys reach the game", keys.0.isEmpty && keys.1 == chordKeys + ["27:1", "27:0"])
        let latch = took { Bar.press(ctrl); Bar.hide() }
        say("Wine Linux: a held Ctrl is pressed, and released when the bar closes", latch.0.isEmpty && latch.1 == ["17:1", "17:0"])
        let row = took { Row().press(altTab) }
        say("Wine Linux: the keyboard row's Alt+Tab reaches the game", row.0.isEmpty && row.1 == chordKeys)
    }
}
'''.replace('PRESS', press).replace('HIDE', hide).replace('CHORD', chord)
compiler = os.environ.get('SWIFTC') or shutil.which('swiftc')
assert compiler, 'swiftc is required'
with tempfile.TemporaryDirectory(prefix='hunt-session-keys-') as d:
    t = Path(d)
    (t / 'Fixture.swift').write_text(fixture)
    subprocess.run([compiler, '-swift-version', '5', '-parse-as-library', str(app / 'SessionInput.swift'), str(app / 'DesktopKeys.swift'),
                    str(t / 'Fixture.swift'), '-o', str(t / 'run')], check=True)
    run = subprocess.run([str(t / 'run')], capture_output=True, text=True, timeout=30)
print(run.stdout, end='')
failed = run.returncode != 0 or 'FAIL: ' in run.stdout or run.stdout.count('PASS: ') != 4
print('check-hunt-session-keys: ' + ('FAIL' if failed else 'PASS'))
sys.exit(1 if failed else 0)
