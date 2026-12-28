#!/usr/bin/env python3
"""One selection with a controller (pad-focus-gate).

Source checks: the window asks PadFocusGate before iPadOS's own focus moves. Then the real answer (PadFocusGate.refuses)
and the real row test (inRow) run with stand-ins for UIKit (needs swiftc; without it that part is skipped). That UIKit asks
the window on a device is Apple's documented behaviour, not something this can show.
"""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
pad = (app / 'PadHighlight.swift').read_text(encoding='utf-8')
failures = 0


def check(cond, what):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + what)
    failures += not cond


check('MadeiraConfig.flag("MADEIRA_PAD_FOCUS_GATE")' in pad, 'the switch is read, on by default')
check(len(re.findall(r'GamepadEventClaim\.install\(on: window\)\n\s+PadFocusGate\.install\(on: window\)', pad)) == 2,
      'the gate goes on the window wherever its controller claim does')
gate = re.search(r'enum PadFocusGate \{.*?\n\}\n', pad, re.S)
check(gate is not None and 'if MainActor.assumeIsolated({ refuses(context) }) { return false }' in gate[0]
      and 'return before(me, sel, context)' in gate[0], 'a refused row stops there; anything else is up to the window as before')
if gate is None or not shutil.which('swiftc'):
    print('SKIP: the real code was not run')
    sys.exit(1 if failures else 0)
code = gate[0]
code = code[:code.index('    @MainActor static func refuses(_ context')] + '}\n'
source = r'''
import Foundation
enum MadeiraConfig { static func flag(_ k: String) -> Bool { true } }
protocol UIFocusEnvironment: AnyObject { var parentFocusEnvironment: UIFocusEnvironment? { get } }
protocol UIFocusItem: UIFocusEnvironment {}
class UIView: UIFocusItem { var up: UIView?; init(_ up: UIView? = nil) { self.up = up }; var parentFocusEnvironment: UIFocusEnvironment? { up } }
class UICollectionViewCell: UIView {}
final class ListCollectionViewCell<A, B>: UICollectionViewCell {}
final class _UIContextMenuCell: UICollectionViewCell {}
''' + code + r'''
@main struct T {
    @MainActor static func main() {
        var bad = 0
        func expect(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
        func no(controller: Bool = true, key: Bool = false, setup: Bool = false, drives: Bool = true, row: Bool = true, text: Bool = false) -> Bool {
            PadFocusGate.refuses(controller: controller, keyHeld: key, setup: setup, drives: drives, row: row, text: text)
        }
        expect(no(), "0.3.29's case: a controller, Settings' rows, iPadOS's focus moving to a row: refused")
        expect(!no(controller: false), "no controller: a keyboard walks the list as before")
        expect(!no(key: true), "a keyboard's key is down: let through")
        expect(!no(setup: true), "first-time setup: let through")
        expect(!no(drives: false), "a page with nothing of Madeira's to highlight: let through")
        expect(!no(row: false), "an alert's button, a menu: let through")
        expect(!no(text: true), "a text field in a row: let through")
        let window = UIView(), cell = ListCollectionViewCell<Int, Int>(UIView(window))
        expect(PadFocusGate.inRow(cell) && PadFocusGate.inRow(UIView(UIView(cell))), "a row, and selectable text inside one, count as a row")
        expect(!PadFocusGate.inRow(_UIContextMenuCell(window)) && !PadFocusGate.inRow(UIView(window)) && !PadFocusGate.inRow(nil), "a menu's row and a plain button do not")
        exit(bad == 0 ? 0 : 1)
    }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    f = Path(tmp) / 't.swift'; f.write_text(source)
    subprocess.run(['swiftc', '-parse-as-library', str(f), '-o', f'{tmp}/t'], check=True)
    failures += subprocess.run([f'{tmp}/t']).returncode
print('check-pad-focus-gate:', 'FAIL' if failures else 'PASS')
sys.exit(1 if failures else 0)
