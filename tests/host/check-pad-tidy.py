#!/usr/bin/env python3
"""The controller's ring and hints (pad-tidy).

Source checks for the looks (room for the ring, hints away from the keyboard), then the real PadHighlight run with
check-pad-dock.py's stand-ins: a tab's own bar buttons are only reached while that tab is open. Needs swiftc for that part.
"""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path

host = Path(__file__).resolve().parent
app = host.parents[1] / 'app/Madeira'
pad, look, home, lib = ((app / n).read_text(encoding='utf-8') for n in ('PadHighlight.swift', 'NewLook.swift', 'LibraryHome.swift', 'Library.swift'))
failures = 0


def check(cond, what):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + what)
    failures += not cond


check('MadeiraConfig.flag("MADEIRA_PAD_TIDY")' in pad, 'the switch is read, on by default')
check('.padding(.leading, 16).padding(.trailing, PadTidy.on ? 12 : 0)' in look, '"Select" has room at both ends, so the ring goes around it')
check('.padding(.horizontal, PadTidy.on ? 6 : 2)' in look, "the Store's first and last filter have room for the ring (4 pt outside)")
bar = [m for m in re.findall(r'\.padItem\("(sl-(?:sort|add|desktop|accounts))"([^\n]*)', look)]
check(len(bar) == 5 and all('tab: "stores"' in rest for _, rest in bar), "the Store's bar buttons belong to its tab")
check('if pad.shown, !typing {' in lib and 'keyboardWillHideNotification' in lib, 'the hints hide while the on-screen keyboard is up')
if not shutil.which('swiftc') or 'enum PadTidy' not in pad:
    print('SKIP: the real code was not run')
    sys.exit(1 if failures else 0)
dock = (host / 'check-pad-dock.py').read_text(encoding='utf-8')
stubs = re.search(r"STUBS = r'''\n(.*?)'''", dock, re.S)[1]
code = pad[pad.index('@MainActor final class PadHighlight'):pad.index('    // MARK: Claim on the window')] + '\n    func installTouchWatch() {}\n    func watchClaim() {}\n}\n'
code = re.sub(r'private var windowSize: CGSize \{.*?\n    \}\n', 'private var windowSize: CGSize { CGSize(width: 800, height: 600) }\n', code, flags=re.S)
gates = ''.join(re.search(r'enum %s \{.*?\n\}\n' % n, pad, re.S)[0] for n in ('PadTidy', 'PadSessionMenu'))
main = r'''
final class LibraryController { nonisolated(unsafe) static let shared = LibraryController(); let commands = PassthroughSubject<String, Never>() }
var bad = 0
func expect(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
@MainActor func run() {
    let pad = PadHighlight.shared
    func item(_ y: CGFloat, tab: String? = nil) -> PadHighlight.Item { var i = PadHighlight.Item(frame: CGRect(x: 0, y: y, width: 300, height: 40), layer: "root", play: false, menu: false, grid: nil); i.tab = tab; return i }
    var pressed: [String] = []
    _ = pad.action.sink { pressed.append($0.0) }
    pad.show()
    pad.enterPage("stores")
    pad.register("sl-desktop", item(40, tab: "stores")); pad.register("sl-filter-all", item(200))
    pad.move(to: "sl-filter-all"); pad.handle("up")
    expect(pad.focus == "sl-desktop", "in the Store, up reaches its bar (\(pad.focus ?? "nothing"))")
    // Settings: iOS takes the Store's rows away, but its bar button stays registered.
    pad.unregister("sl-filter-all"); pad.enterPage("settings")
    pad.register("status", item(126)); pad.register("set-compatibility", item(413))
    pad.register("sl-desktop", item(40, tab: "stores"))   // measured again while hidden
    pad.move(to: "status"); pad.handle("up"); pad.handle("accept")
    expect(pad.focus == "status" && pressed == ["status"], "in Settings, up from the first row stays there and A presses it (\(pad.focus ?? "nothing"), \(pressed))")
    pad.unregister("status"); pad.unregister("set-compatibility"); pad.enterPage("stores"); pad.register("sl-filter-all", item(200))
    pad.move(to: "sl-filter-all"); pad.handle("up")
    expect(pad.focus == "sl-desktop", "back in the Store its bar is there again (\(pad.focus ?? "nothing"))")
}
MainActor.assumeIsolated { run() }
exit(bad == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory() as tmp:
    f = Path(tmp) / 'main.swift'; f.write_text(stubs + gates + code + main)
    subprocess.run(['swiftc', str(f), '-o', f'{tmp}/t'], check=True)
    failures += subprocess.run([f'{tmp}/t']).returncode
    print('With env.MADEIRA_PAD_TIDY = 0 (0.3.29) the same run must fail:')
    check(subprocess.run([f'{tmp}/t', 'MADEIRA_PAD_TIDY']).returncode != 0, 'the old behaviour is back')
print('check-pad-tidy:', 'FAIL' if failures else 'PASS')
sys.exit(1 if failures else 0)
