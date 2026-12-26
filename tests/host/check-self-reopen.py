#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""[self-reopen] Madeira opens itself again after a game, through the JIT helper (off by default).

Compiles the production MadeiraReopen (JITBuiltInHost.swift) and the request messages with stand-ins for the
helper, the VPN and exit, and runs each outcome: Madeira may end only after the helper has said that it is
connected, and every failure gives the player the notice there was before. With --require-swift a missing swiftc fails.
The waiting and launching (madeira_rppairing_reopen_app) has its own tests: cargo test in build/rppairing-ios.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda path: (root / path).read_text(encoding='utf-8')
host, library, content = (read(f'app/Madeira/{f}') for f in ('JITBuiltInHost.swift', 'Library.swift', 'ContentView.swift'))
helper, messages = read('app/MadeiraJITHelper/MadeiraJITHelper.swift'), read('app/Madeira/JITBuiltInMessages.swift')
project, rust, header = read('app/Madeira.xcodeproj/project.pbxproj'), read('build/rppairing-ios/src/lib.rs'), read('app/Madeira/MadeiraRPPairing.h')
failures = 0


def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def between(src, head, tail):
    start = src.index(head)
    return src[start:src.index(tail, start)]


reopen = between(host, '@MainActor\nenum MadeiraReopen {', '\n}\n') + '\n}\n'
require('MadeiraConfig.flag("MADEIRA_SELF_REOPEN", fallback: false)' in reopen, 'off unless the line says 1')
require('OVERLAY["env.MADEIRA_SELF_REOPEN"]' in read('build/tools/gen-config-catalog.py'), 'the catalog documents the switch')
begin = between(helper, 'func beginRequest(', '\n    }\n')
require(begin.index('signal(SIGTERM, SIG_IGN)') < begin.index('performExpiringActivity') < begin.index('MadeiraJITWork.queue'),
        'the helper holds itself up before the work, and does not wait behind an enable request')
launch = between(rust, 'pub unsafe extern "C" fn madeira_rppairing_reopen_app(', '\n}\n')
require(launch.index('AppServiceClient::connect_rsd') < launch.index('ready(context)') < launch.index('launch_after(pid'),
        'the app service is connected before Madeira may end')
require('.launch_application(bundle_id, &[], false, false,' in launch, 'the launch never asks iOS to end the running app')
require('madeira_rppairing_reopen_app(' in header and '"core_device"' in read('build/rppairing-ios/Cargo.toml'), 'declared, and idevice has the app service')
targets = [b for b in re.findall(r'buildSettings = \{.*?\n\t\t\t\};', project, re.S) if 'INFOPLIST_FILE = MadeiraJITHelper/Info.plist' in b]
require(len(targets) == 2 and all('"-lmadeira_rppairing"' in b and 'MadeiraJITHelper-Bridging-Header.h' in b
                                  and 'LIBRARY_SEARCH_PATHS' in b and 'HEADER_SEARCH_PATHS' in b for b in targets),
        'the helper links the library in Debug and Release')
force = [between(library, 'force close: the program ignored', 'exit(0)'), library[library.rindex('force close: the program ignored'):][:300]]
require(all('MadeiraReopen' not in f for f in force), 'Force close Madeira still only closes')
require(library.count('MadeiraReopen.run { exit(0) }') == 4, 'the four closes for a new run reopen when they can, else exit')
alert = between(library, 'func reopenForHeldGame() {', '\n    }\n')
require('Button("Reopen Madeira") { library.reopenForHeldGame() }' in content and alert.index('ready:') < alert.index('NextLibraryGame.set(id)') < alert.index('instead:'),
        'the held game is kept only when Madeira is about to end')
require(all(text in read('THIRD-PARTY-NOTICES.md') for text in ('Slashplayed', 'Straw Dynamics')) and (root / 'LICENSES/MIT-slashplayed.txt').exists()
        and (app / 'legal/LICENSE-slashplayed-MIT.txt').exists(), 'Slashplayed is credited with its licence')

swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: swiftc not found')
    sys.exit(1 if failures or '--require-swift' in sys.argv else 0)

require(reopen.count('exit(0)') == 1 and reopen.count('.now() + 14)') == 1, 'one exit and one time limit to stand in for')
swift = r"""
import Foundation
import Dispatch
func L(_ text: String) -> String { text }
enum JITMethod { case automatic, stikDebug, builtIn }
struct MadeiraConfig { static var on = true; static func flag(_ n: String, fallback: Bool = true) -> Bool { precondition(n == "MADEIRA_SELF_REOPEN" && !fallback); return on } }
final class LogStore { enum Level { case error }; static let shared = LogStore(); func log(_ text: String, level: Level? = nil) {} }
enum MadeiraLCHelper { static var inside = false }
final class JITCoordinator { static let shared = JITCoordinator(); var resolvedMethod = JITMethod.builtIn; var pairingImported = true }
enum LoopbackProbe { static var vpnInterfaceUp = true }
enum JITPairingFileStore { static func data() throws -> Data { Data([1]) } }
enum RemotePairingPort { static func resolve(completion: @escaping (UInt16) -> Void) { completion(50000) } }
enum MadeiraBuiltInJIT {
    static var isAvailable = true
    static var helperIdentifier: String? = "x.JITHelper"
    static var sent: [MadeiraJITRequest] = []
    static var answer: (Result<MadeiraJITRequest.Response, Error>) -> Void = { _ in }
    static func send(_ request: MadeiraJITRequest, completion: @escaping (Result<MadeiraJITRequest.Response, Error>) -> Void) {
        sent.append(try! JSONDecoder().decode(MadeiraJITRequest.self, from: JSONEncoder().encode(request))); answer = completion
    }
}
final class Bundle { static let main = Bundle(); var bundleIdentifier: String? = "x.app" }
// Darwin notifications
typealias Observer = (Any?, Any?, Any?, Any?, Any?) -> Void
enum Delivery { case deliverImmediately }
struct Center { static var names: [String] = []; static var observer: Observer = { _, _, _, _, _ in } }
func CFNotificationCenterGetDarwinNotifyCenter() -> Int { 0 }
func CFNotificationCenterAddObserver(_ c: Int, _ o: Any?, _ f: @escaping Observer, _ name: CFString, _ x: Any?, _ d: Delivery) {
    Center.names.append(name as String); Center.observer = f
}
typealias CFString = String
var events: [String] = []
""" + messages.replace('import Foundation', '') + reopen.replace('exit(0)', 'events.append("exit")').replace('.now() + 14)', '.now() + 0.3)') \
    .replace('private static var', 'static var') + r"""
@MainActor func settle(_ s: Double = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
@MainActor func start(_ change: () -> Void = {}) {
    settle(0.35)                                    // the time limit of the try before has passed
    MadeiraConfig.on = true; MadeiraLCHelper.inside = false; LoopbackProbe.vpnInterfaceUp = true
    JITCoordinator.shared.resolvedMethod = .builtIn; JITCoordinator.shared.pairingImported = true
    MadeiraReopen.failed = false; MadeiraReopen.attempt = nil
    MadeiraBuiltInJIT.sent = []; events = []; change()
    MadeiraReopen.run(ready: { events.append("ready") }, instead: { events.append("instead") })
}
@MainActor func never(_ change: () -> Void) {
    start(change)
    precondition(events == ["instead"] && MadeiraBuiltInJIT.sent.isEmpty && MadeiraReopen.closeTitle == "Close Madeira")
}
@MainActor func all() {
    never { MadeiraConfig.on = false }
    never { MadeiraLCHelper.inside = true }
    never { LoopbackProbe.vpnInterfaceUp = false }
    never { JITCoordinator.shared.resolvedMethod = .stikDebug }
    never { JITCoordinator.shared.pairingImported = false }
    start()                                         // connected: only then does Madeira end
    let request = MadeiraBuiltInJIT.sent[0]
    precondition(request.operation == .reopen && request.targetPID == getpid() && request.bundleID == "x.app" && request.rsdPort == 50000)
    precondition(Center.names.last == MadeiraJITRequest.reopenReadyName(pid: getpid(), bundleID: "x.app"))
    precondition(MadeiraReopen.closeTitle == "Reopen Madeira" && events.isEmpty)
    MadeiraReopen.run(instead: { events.append("second") }); precondition(events.isEmpty && MadeiraBuiltInJIT.sent.count == 1)
    Center.observer(nil, nil, nil, nil, nil); settle()
    precondition(events == ["ready", "exit"])
    start()                                         // the helper says no: the old notice, and no second offer
    MadeiraBuiltInJIT.answer(.success(.init(success: false, message: "no", txmPresent: nil)))
    precondition(events == ["instead"] && !MadeiraReopen.offered)
    Center.observer(nil, nil, nil, nil, nil); settle(); precondition(events == ["instead"])     // too late to end Madeira
    start(); MadeiraBuiltInJIT.answer(.failure(NSError(domain: "x", code: 7))); precondition(events == ["instead"])
    start(); settle(0.5); precondition(events == ["instead"])                                   // no answer at all
    print("swift ok")
}
MainActor.assumeIsolated { all() }
"""
with tempfile.TemporaryDirectory() as tmp:
    main = Path(tmp) / 'main.swift'
    main.write_text(swift, encoding='utf-8')
    built = subprocess.run([swiftc, '-swift-version', '5', '-o', f'{tmp}/t', str(main)], capture_output=True, text=True)
    if built.returncode:
        print('\n'.join(l for l in built.stderr.splitlines() if 'error' in l)[:3000])
    ran = subprocess.run([f'{tmp}/t'], capture_output=True, text=True, timeout=60) if built.returncode == 0 else built
    require(ran.returncode == 0 and 'swift ok' in ran.stdout, 'Madeira ends only when the helper is connected; every failure falls back')
    if ran.returncode:
        print(ran.stderr[:600])
sys.exit(1 if failures else 0)
