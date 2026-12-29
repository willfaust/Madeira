#!/usr/bin/env python3
"""The controller on the starting screen and in the in-game Session menu (pad-start-screen, pad-session-menu).

Source checks, then the real code run with stand-ins (needs swiftc; without it that part is skipped):
- LibraryController and LibrarySessionOverlay's own onAppear / onChange bodies, in the order a Dock start gives them:
  the starting screen is up while the game gets ready, then LibraryModel.begin starts the session under it.
- PadHighlight's handle(_:), layers and moves, with the Session menu open over a running game.
"""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
lib = (app / 'Library.swift').read_text(encoding='utf-8')
pad = (app / 'PadHighlight.swift').read_text(encoding='utf-8')
failures = 0


def check(cond, what):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + what)
    failures += not cond


def body(text, head):
    """The braces' content after `head`."""
    i = text.index(head) + len(head)
    i = text.index('{', i - 1) if text[i - 1] == '{' else text.index('{', i)
    depth = 0
    for j in range(i, len(text)):
        depth += {'{': 1, '}': -1}.get(text[j], 0)
        if depth == 0:
            return text[i + 1:j]
    raise ValueError(head)


has_menu = 'enum PadSessionMenu' in pad   # pad-session-menu is a patch of its own
check('MadeiraConfig.flag("MADEIRA_PAD_START_SCREEN")' in pad, 'the starting screen\'s switch is read, on by default')
starts = re.findall(r'\.padLayer\("start", start: failed \? "ln-help" : ([^,]+),', lib)
check(starts and all(s == 'PadStartScreen.first' for s in starts), 'the starting screen starts on the log, not on Stop')
if has_menu:
    check('MadeiraConfig.flag("MADEIRA_PAD_SESSION_MENU")' in pad, 'the Session menu\'s switch is read, on by default')
    tabs = lib[lib.index('private var sessionTabsMenu'):lib.index("/// The Session menu's tabs (session-tabs).\nenum SessionTab")]
    controls = re.findall(r'^\s*(?:let quit = )?(?:Button|Toggle|Picker|LabeledContent|FPSChoice)\b', tabs, re.M)
    rows = re.findall(r'\.pad(?:Row|Item|Toggle|Picker|Range)\("ss-', tabs)
    check(len(rows) >= 25, f'the Session menu\'s rows take the highlight ({len(rows)} rows, {len(controls)} controls)')
    ids = re.findall(r'\.pad(?:Row|Item|Toggle|Picker|Range)\("(ss-[^"]+)"', tabs)
    check(len(ids) == len(set(ids)), 'every row has its own id')
else:
    print('SKIP: pad-session-menu is not in this source')

swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no swiftc, the real code was not run')
    sys.exit(1 if failures else 0)

controller = lib[lib.index('final class LibraryController'):lib.index('enum FrontendChoice')]
overlay = lib[lib.index('.position(x: geo.size.width / 2, y: geo.size.height / 2)'):]
appear = body(overlay, 'model.saveCurrentProfile()\n            if model.startingScreen, !model.menu ')
starting = body(overlay, '.onChange(of: model.startingScreen) { _, starting in'[:-len(' _, starting in')]).replace('_, starting in', '', 1)
launching = ''
if '.onChange(of: model.launching)' in overlay:
    launching = body(overlay, '.onChange(of: model.launching) {').replace('_, launching in', '', 1)
begin = 'LibraryController.shared.configure(enabled: enabled, ownsInput: false)'
check(lib.count(begin) == 1 and 0 < lib.index('preparing = nil; launching = true;') - lib.index(begin) < 900,
      'a session\'s start gives the pad to the game, then goes from preparing to launching')

highlight = pad[pad.index('@MainActor final class PadHighlight'):pad.index('    // MARK: Claim on the window')] + '''
    func installTouchWatch() {}
    func watchClaim() {}
}
'''
highlight = re.sub(r'private var windowSize: CGSize \{.*?\n    \}\n', 'private var windowSize: CGSize { CGSize(width: 800, height: 600) }\n', highlight, flags=re.S)

STUBS = r'''
import Foundation
final class AnyCancellable {}
final class PassthroughSubject<T, E> {
    var sinks: [(T) -> Void] = []
    func send(_ v: T) { sinks.forEach { $0(v) } }
    func sink(_ f: @escaping (T) -> Void) -> AnyCancellable { sinks.append(f); return AnyCancellable() }
}
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<V> { var wrappedValue: V }
struct Animation { static func easeOut(duration: Double) -> Animation { Animation() } }
struct Transaction { var disablesAnimations = false }
func withAnimation(_ a: Animation?, _ f: () -> Void) { f() }
func withTransaction(_ t: Transaction, _ f: () -> Void) { f() }
enum UIAccessibility { static let isReduceMotionEnabled = false }
enum MadeiraConfig {
    nonisolated(unsafe) static let off = Set(CommandLine.arguments.dropFirst())
    static func flag(_ k: String) -> Bool { !off.contains(k) }
}
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ s: String) {} }
enum LogTrail { static func pressedUnused(_ b: UInt32) {} ; static let ring = ""; static func pressed(_ s: String, ownsMenus: Bool, before: String) {} }
enum ClassicStart { static let on = false }
final class LaunchCurtain { nonisolated(unsafe) static let shared = LaunchCurtain(); func dropArt() {} }
enum PadLayer { static let root = "root" }
enum PadLayerKeep { static let on = true }
enum PadPopKeep { static let on = true }
enum PadDpadRows { static let on = true }
final class OnboardingModel { nonisolated(unsafe) static let shared = OnboardingModel(); var presented = false }
final class LibraryModel {
    nonisolated(unsafe) static let shared = LibraryModel()
    var enabled = true, menu = false, launching = false, preparing: String?, current: String?
    var startingScreen: Bool { launching || preparing != nil }
}
'''
MAIN = r'''
final class Overlay {
    let model = LibraryModel.shared
    var was: (Bool, Bool)?
    func appear() { if model.startingScreen, !model.menu { @@APPEAR@@ } }
    func startingChanged(_ starting: Bool) { @@STARTING@@ }
    func launchingChanged(_ launching: Bool) { @@LAUNCHING@@ }
    // One pass, as SwiftUI compares the values it drew last with the ones it draws now.
    func render() {
        let now = (model.startingScreen, model.launching)
        if let was {
            if was.0 != now.0 { startingChanged(now.0) }
            if was.1 != now.1 { launchingChanged(now.1) }
        } else { appear() }
        was = now
    }
}
var bad = 0
func expect(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
@MainActor func run() {
    let model = LibraryModel.shared, controller = LibraryController.shared
    func begin() {
        controller.configure(enabled: model.enabled, ownsInput: false)
        model.preparing = nil; model.launching = true; model.current = "game"
    }
    controller.configure(enabled: true, ownsInput: true)
    // The starting screen comes up while the game gets ready, then the session starts under it.
    var overlay = Overlay()
    model.preparing = "game"; overlay.render(); begin(); overlay.render()
    expect(controller.ownsInput, "the starting screen keeps the controller when the session starts under it")
    model.launching = false; overlay.render()
    expect(!controller.ownsInput, "the game gets the controller when it shows")
    // The start is already over by the next pass: the game keeps the controller.
    model.current = nil; overlay = Overlay()
    model.preparing = "game"; overlay.render(); begin(); model.launching = false; overlay.render()
    expect(!controller.ownsInput, "a start that ends at once leaves the controller to the game")
    // No getting ready first.
    model.current = nil; overlay = Overlay(); begin(); overlay.render()
    expect(controller.ownsInput, "a start with no wait first: the starting screen has the controller")
    model.launching = false; overlay.render()

    guard hasMenu else { return }
    // The Session menu over the running game.
    let pad = PadHighlight.shared
    pad.start()
    func item(_ y: CGFloat, _ layer: String) -> PadHighlight.Item { .init(frame: CGRect(x: 0, y: y, width: 300, height: 40), layer: layer, play: false, menu: false, grid: nil) }
    pad.register("cover", item(0, "root"))
    var pressed: [String] = []
    _ = pad.action.sink { pressed.append($0.0) }
    let send = { (c: String) in controller.commands.send(c) }
    send("down"); send("accept")
    expect(!pad.shown && pressed.isEmpty, "nothing of Madeira's moves while the game has no menu over it")
    model.menu = true
    send("down"); send("accept")
    expect(!pad.shown && pressed.isEmpty, "a menu with no layer of its own (the classic one) never presses what is behind it")
    pad.push("session", start: "ss-tabs", back: nil, play: nil)
    pad.show()
    for (i, id) in ["ss-done", "ss-tabs", "ss-touch", "ss-quit"].enumerated() { pad.register(id, item(CGFloat(i) * 50, "session")) }
    expect(pad.focus == "ss-tabs", "the menu opens on its tabs (\(pad.focus ?? "nothing"))")
    send("down"); send("accept")
    expect(pad.focus == "ss-touch" && pressed == ["ss-touch"], "down and A reach the menu's rows (\(pad.focus ?? "nothing"), \(pressed))")
    pad.push("get-help", start: nil, back: nil, play: nil)
    send("accept"); send("down")
    expect(pressed == ["ss-touch"], "Get Help over the menu: A does not press the menu behind it")
    pad.pop("get-help"); pad.pop("session"); model.menu = false
    send("down"); send("accept")
    expect(pressed == ["ss-touch"], "the menu closed: the game's presses move nothing")
}
MainActor.assumeIsolated { run() }
exit(bad == 0 ? 0 : 1)
'''
gates = '\n'.join(re.search(r'enum ' + n + r' \{.*?\n\}\n', pad, re.S).group(0) for n in ('PadStartScreen', 'PadSessionMenu', 'PadFollow', 'PadTidy') if 'enum ' + n in pad)
main = f'let hasMenu = {str(has_menu).lower()}\n' + MAIN.replace('@@APPEAR@@', appear).replace('@@STARTING@@', starting).replace('@@LAUNCHING@@', launching)
with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / 'main.swift'
    src.write_text(STUBS + gates + controller + highlight + main, encoding='utf-8')
    built = subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', str(src), '-o', tmp + '/t'], capture_output=True, text=True)
    check(built.returncode == 0, 'the real code builds with the stand-ins')
    if built.returncode:
        print(built.stdout + built.stderr)
    else:
        ran = subprocess.run([tmp + '/t'], capture_output=True, text=True, timeout=60)
        print(ran.stdout + ran.stderr[-1500:], end='')
        check(ran.returncode == 0, 'the run above')
        switches = [('MADEIRA_PAD_START_SCREEN', 'starting screen keeps the controller')]
        if has_menu:
            switches.append(('MADEIRA_PAD_SESSION_MENU', "reach the menu's rows"))
        for key, words in switches:
            old = subprocess.run([tmp + '/t', key], capture_output=True, text=True, timeout=60).stdout
            check(any(l.startswith('FAIL') and words in l for l in old.splitlines()), f'env.{key} = 0: as before')
print('check-pad-dock: ' + ('OK' if not failures else f'{failures} FAILED'))
sys.exit(1 if failures else 0)
