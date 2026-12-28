#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""pad-rumble-ask: which controllers are asked about, once each, and what the answer keeps.

The real PadRumbleAsk (ControllersSettings.swift) is compiled with swiftc and run with stand-ins for the controller, the
motors and the settings; its waits are shortened. PadOutput.m must read the same key. No swiftc: only the text checks run."""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
settings, pad = (app / 'ControllersSettings.swift').read_text(), (app / 'PadOutput.m').read_text()
failures = 0


def need(ok, what):
    global failures
    print('PASS' if ok else 'FAIL', what)
    failures += not ok


start = '@MainActor final class PadRumbleAsk'
need(start in settings, 'the question exists')
if start not in settings:
    sys.exit(1)
need('@"madeira.padRumbleFelt"' in pad and 'feltKey = "madeira.padRumbleFelt"' in settings, 'both sides use one settings key')
need('@"%@|%@", controller.vendorName ?: @"", controller.productCategory ?: @""' in pad
     and '"\\(c.vendorName ?? "")|\\(c.productCategory)"' in settings, 'both sides build the controller\'s key the same way')
swiftc = shutil.which('swiftc')
if sys.platform == 'darwin' or not swiftc:
    print('SKIP: needs swiftc on Linux; the question itself was not run')
    sys.exit(failures != 0)
i = settings.index(start)
model = settings[i:settings.index('\n}\n', i) + 3].replace('.seconds(3)', '.milliseconds(10)').replace('.milliseconds(600)', '.milliseconds(10)')
code = r'''
import Foundation
import CPad
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T }
final class GCController: @unchecked Sendable {
    let vendorName: String?, productCategory: String, haptics: Int?
    init(_ n: String?, _ k: String, haptics h: Int? = 1) { vendorName = n; productCategory = k; haptics = h }
    nonisolated(unsafe) static var live: [GCController] = []
    static func controllers() -> [GCController] { live }
}
enum CHHapticEngine {
    struct Can { let supportsHaptics: Bool }
    nonisolated(unsafe) static var phone = true
    static func capabilitiesForHardware() -> Can { Can(supportsHaptics: phone) }
}
enum MadeiraConfig {
    nonisolated(unsafe) static var lines: [String: String] = [:]
    static func get(_ k: String) -> String? { lines[k] }
    static func flag(_ n: String) -> Bool { lines["env." + n] != "0" }
}
final class LogStore: Sendable { static let shared = LogStore(); func log(_ s: String) {} }
@MainActor final class GamepadInput {
    static let shared = GamepadInput()
    func slotControllers(_ done: @escaping @MainActor ([GCController?]) -> Void) { done([GCController.live.first, nil, nil, nil]) }
}
nonisolated(unsafe) var shakes = 0
func madeira_pad_output_try() { shakes += 1 }
''' + model + r'''
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { failures += 1 } }
@MainActor func connect(_ c: GCController, free: Bool = true) async -> Bool {
    GCController.live = [c]; shakes = 0
    PadRumbleAsk.shared.asking = nil
    PadRumbleAsk.shared.look(free: { free })
    try? await Task.sleep(for: .milliseconds(80))
    return PadRumbleAsk.shared.asking === c && shakes == 1
}
@main struct Main {
    @MainActor static func main() async {
        UserDefaults.standard.removeObject(forKey: PadRumbleAsk.feltKey)
        let ask = PadRumbleAsk.shared
        let sony = GCController("DUALSHOCK 4 Wireless Controller", "DualShock 4"), xbox = GCController("Controller", "Xbox One")
        check(await connect(sony), "a new controller: it shakes once and the question is up")
        ask.asking = nil                                  // the alert closed first, then its button ran
        ask.answer(sony, felt: false)
        check(PadRumbleAsk.felt["DUALSHOCK 4 Wireless Controller|DualShock 4"] == false, "No is kept, also when the alert closed first")
        let again = await connect(sony); check(!again && shakes == 0, "the same controller later: not asked, no shake")
        check(await connect(xbox), "another controller: asked")
        ask.answer(xbox, felt: true); check(PadRumbleAsk.felt["Controller|Xbox One"] == true && PadRumbleAsk.felt.count == 2, "Yes is kept beside the first answer")
        let b = GCController("Backbone One", "MFi"); let known = await connect(b); check(!known && shakes == 0, "a model known not to rumble: not asked")
        let none = await connect(GCController("Thing", "HID", haptics: nil)); check(!none, "iOS reports no haptics: not asked")
        let pad = GCController("Pro Controller", "Switch Pro Controller")
        let busy = await connect(pad, free: false); check(!busy && shakes == 0, "a game is starting or running: not asked, no shake")
        CHHapticEngine.phone = false; let ipad = await connect(pad); check(!ipad, "an iPad: not asked"); CHHapticEngine.phone = true
        for line in ["env.MADEIRA_PAD_RUMBLE_ASK", "env.MADEIRA_PAD_RUMBLE_AUTO", "env.MADEIRA_FORCE_PHONE_RUMBLE"] {
            MadeiraConfig.lines = [line: "0"]; let off = await connect(pad); check(!off, "\(line) = 0: not asked")
        }
        MadeiraConfig.lines = [:]
        check(await connect(pad), "then: asked")
        ask.shakeAgain(pad); check(ask.asking == nil, "Shake Again closes the alert")
        try? await Task.sleep(for: .milliseconds(80)); check(ask.asking === pad && shakes == 2, "and shakes and asks again")
        ask.skip(); let skipped = await connect(pad); check(!skipped && PadRumbleAsk.felt.count == 2, "closed without an answer: nothing kept, not again in this app run")
        ask.again(); check(ask.asking === pad, "Settings' test asks anyway")
        UserDefaults.standard.removeObject(forKey: PadRumbleAsk.feltKey)
        exit(failures == 0 ? 0 : 1)
    }
}
'''
with tempfile.TemporaryDirectory(prefix='madeira-ask-') as tmp:
    t = Path(tmp)
    (t / 'CPad').mkdir()
    (t / 'CPad/module.modulemap').write_text('module CPad { header "WiniosPadRumble.h" }\n')
    shutil.copy(app / 'Winios/WiniosPadRumble.h', t / 'CPad')
    (t / 'check.swift').write_text(code)
    built = subprocess.run([swiftc, '-parse-as-library', '-swift-version', '5', '-I', str(t / 'CPad'), str(t / 'check.swift'), '-o', str(t / 'check')], capture_output=True, text=True)
    if built.returncode:
        print(built.stderr[-3000:])
        sys.exit(1)
    failures += subprocess.run([str(t / 'check')], timeout=60).returncode != 0
sys.exit(failures != 0)
