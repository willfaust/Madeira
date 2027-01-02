#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""hunt-jit-setup: Enable JIT, Check setup and the Madeira JIT shortcut asked twice.

Compiles the production JITCoordinator (app/Madeira/JITSetup.swift) and JITNetworkShortcut
(JITNetwork.swift) with stand-ins for the helper extension, the network and UIKit, and runs
one case per bug. No device and no network. Off switch: env.MADEIRA_HUNT_JIT_SETUP = 0.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not SWIFTC:
    print('SKIP: no Swift compiler'); sys.exit(0)
setup = (root / 'app/Madeira/JITSetup.swift').read_text(encoding='utf-8')
net = (root / 'app/Madeira/JITNetwork.swift').read_text(encoding='utf-8')


def cut(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


coordinator = cut(setup, '@MainActor\nfinal class JITCoordinator', '/// LocalDevVPN, which built-in')
shortcut = cut(net, '@MainActor final class JITNetworkShortcut', '/// The port this device')
switch = cut(setup, 'enum HuntJITSetup {', '@MainActor\nfinal class JITCoordinator') if 'enum HuntJITSetup {' in setup else ''

STUBS = r'''
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T; init(wrappedValue: T) { self.wrappedValue = wrappedValue } }
func CFAbsoluteTimeGetCurrent() -> Double { Date().timeIntervalSinceReferenceDate }
func L(_ s: String) -> String { s }
enum Level { case error, success, info }
enum JITVPN { static func words(_ localDevVPN: String, _ wireGuard: String) -> String { localDevVPN } }   // jit-wireguard: LocalDevVPN is installed here
final class LogStore { static let shared = LogStore(); func log(_ s: String, level: Level = .info) { if getenv("VERBOSE") != nil { print("   ", s) } } }
enum MadeiraConfig {
    static var off = false
    static func flag(_ n: String, fallback: Bool = true) -> Bool { n == "MADEIRA_HUNT_JIT_SETUP" ? !off : fallback }
    static func set(_ k: String, _ v: String?) {}
}
struct SigningStatus { static let current = SigningStatus(); var debuggable = true; static let notDebuggableMessage = "sign" }
enum JITMethod: String { case automatic, stikDebug, builtIn }
enum MadeiraLCHelper { static let inside = false, enabled = true }
enum JITPairingFileStore {
    static let isImported = true, source = ""
    enum Source { case onDevice }
    static func data() throws -> Data { Data() }
    static func importFile(from: URL) throws {}
    static func store(_ d: Data, source: Source) throws {}
}
@MainActor final class OnDevicePairing { static let shared = OnDevicePairing(); func cancel() {} }
enum StikJITHelper {
    static var ready = false, isAvailable = false, jitFromBuiltIn = false, quietFalseErrors = true
    static let scriptData: Data? = Data()
    static var waits: [(Result<Void, Error>) -> Void] = []
    static func waitForDebugger(_ done: @escaping (Result<Void, Error>) -> Void) -> Timer { waits.append(done); return Timer(timeInterval: 9999, repeats: false) { _ in } }
    static func enableJIT(_ done: @escaping (Result<Void, Error>) -> Void) {}
}
struct MadeiraJITRequest {
    struct Response { var success: Bool; var message: String; var txmPresent: Bool? = nil }
    var name: String
    static func prepare(pairingData: Data, rsdPort: UInt16) -> Self { .init(name: "prepare") }
    static func enable(targetPID: Int32, pairingData: Data, scriptBase64: String, rsdPort: UInt16) -> Self { .init(name: "enable") }
    static let resetDDI = MadeiraJITRequest(name: "resetDDI")
}
// builtin-vpn: a copy without the permission goes straight on
@MainActor final class BuiltinVPN { static let shared = BuiltinVPN(); func prepare(then go: () -> Void) { go() }; func stop() {} }
@MainActor enum MadeiraBuiltInJIT {
    static let isAvailable = true, unavailableReason: String? = nil
    static var sent: [(name: String, done: (Result<MadeiraJITRequest.Response, Error>) -> Void)] = []
    static func send(_ r: MadeiraJITRequest, started: @escaping () -> Void = {}, completion: @escaping (Result<MadeiraJITRequest.Response, Error>) -> Void) {
        sent.append((r.name, completion)); started()
    }
}
enum RemotePairingPort {
    static let fallback: UInt16 = 49152
    static var found: UInt16 = 49152
    static func resolve(completion: @escaping @MainActor (UInt16) -> Void) { MainActor.assumeIsolated { completion(found) } }
}
enum LoopbackProbe {
    static let port: UInt16 = 62078
    static var lockdownd = true, vpnInterfaceUp = true, open: Set<UInt16> = []
    struct Result { let reachable: Bool; var milliseconds = 1.0; var detail = "" }
    static func check(timeout: Double, port: UInt16 = LoopbackProbe.port) -> Result { Result(reachable: port == LoopbackProbe.port ? lockdownd : open.contains(port)) }
    @MainActor static func check(completion: @escaping @MainActor (Result) -> Void) { completion(check(timeout: 0.4)) }
    @MainActor static func waitUntilReachable(within: Double, completion: @escaping @MainActor (Result) -> Void) { completion(check(timeout: 0.4)) }
}
final class NWPathMonitor {
    enum Kind { case cellular, wifi }
    struct Path { enum Status { case satisfied, no }; var status = Status.satisfied; func usesInterfaceType(_ k: Kind) -> Bool { k == .cellular } }
    var currentPath = Path(); func start(queue: DispatchQueue) {}
}
@MainActor final class UIApplication {
    static let shared = UIApplication(); var inputs: [String] = []
    func open(_ url: URL, completion: @escaping (Bool) -> Void) {
        inputs.append(URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "text" }!.value!)
    }
}
'''
CHECKS = r'''
@MainActor func check(_ ok: Bool, _ name: String) { print((ok ? "PASS: " : "FAIL: ") + name); if !ok { failures += 1 } }
@MainActor var failures = 0
@MainActor func reply(_ i: Int, _ success: Bool, _ message: String = "ok") { MadeiraBuiltInJIT.sent[i].done(.success(.init(success: success, message: message))) }
@MainActor func names() -> [String] { MadeiraBuiltInJIT.sent.map(\.name) }
@MainActor func run() {
    MadeiraConfig.off = CommandLine.arguments.contains("off")
    UserDefaults.standard.removeObject(forKey: "madeiraJITShortcutPendingDone")
    let c = JITCoordinator.shared, s = JITNetworkShortcut.shared
    c.method = .builtIn; s.enabled = false
    func failure(_ r: Result<Void, Error>) -> String? { if case .failure(let e) = r { return e.localizedDescription }; return nil }
    var results: [String] = []
    let note: (Result<Void, Error>) -> Void = { results.append(failure($0) ?? "on") }

    // F1: VPN off, Enable JIT fails; VPN on, Check setup fails for another reason.
    LoopbackProbe.lockdownd = false; LoopbackProbe.vpnInterfaceUp = false
    c.enable(completion: note)
    reply(0, false, "timed out")
    check(results == [JITCoordinator.ConnectionProblem.vpn.message], "setting: without LocalDevVPN Enable JIT asks for it")
    LoopbackProbe.lockdownd = true; LoopbackProbe.vpnInterfaceUp = true
    c.prepareBuiltIn(); reply(1, false, "the disk image could not be mounted")
    check(c.error == "the disk image could not be mounted" && c.connectionProblem == nil, "f1-stale-loopback: with LocalDevVPN connected since, Check setup shows its own error")

    // F2: the lookup found the moved port, which answers.
    RemotePairingPort.found = 52682; LoopbackProbe.open = [52682]
    c.prepareBuiltIn(); reply(2, false, "timed out")
    check(c.connectionProblem == nil && c.error == "timed out", "f2-moved-port: the port the helper used is asked, not 49152")

    // F3: Enable JIT again while the helper still attaches, and after the 90 s wait ended.
    results = []; MadeiraBuiltInJIT.sent = []; StikJITHelper.waits = []
    c.enable(completion: note); c.enable(completion: note)
    check(names() == ["enable"], "f3-second-enable: one request goes to the helper (sent: \(names()))")
    StikJITHelper.waits[0](.failure(NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "late"])))
    check(results == ["late", "late"], "f3-second-enable: both taps get the result (\(results))")
    results = []
    c.enable(completion: note)
    check(names() == ["enable"] && c.busy, "f3-after-timeout: the running request is waited for, not joined by a second one")
    StikJITHelper.ready = true
    StikJITHelper.waits.last?(.success(()))
    check(results == ["on"] && !c.busy && c.error == nil, "f3-after-timeout: the third tap is told JIT is on")

    // F4: Check setup and Reset while the helper's debugger is attached.
    c.prepareBuiltIn(); c.resetDDI()
    check(names() == ["enable"] && !c.busy && c.status == "Built-in JIT is attached.", "f4-check-while-attached: nothing waits behind the attached debugger (\(names()))")
    StikJITHelper.ready = false; reply(0, true)
    c.prepareBuiltIn()
    check(names().last == "prepare" && c.busy, "f4-check-while-attached: Check setup asks again once the helper is free")
    if let last = MadeiraBuiltInJIT.sent.last { last.done(.success(.init(success: true, message: "ready"))) }

    // F3: the request fails after its wait ended: the tap that waits is told at once.
    results = []; MadeiraBuiltInJIT.sent = []; StikJITHelper.waits = []
    c.enable(completion: note); StikJITHelper.waits[0](.failure(NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "late"])))
    c.enable(completion: note); reply(0, false, "helper words")
    check(results == ["late", "helper words"] && !c.busy, "f3-helper-fails-late: the waiting tap gets the helper's words (\(results))")

    // F5: back in Madeira before the shortcut finished, Enable JIT again.
    results = []; MadeiraBuiltInJIT.sent = []; StikJITHelper.waits = []; UIApplication.shared.inputs = []
    s.enabled = true; LoopbackProbe.lockdownd = false; LoopbackProbe.vpnInterfaceUp = false
    c.enable(completion: note); c.enable(completion: note)
    check(UIApplication.shared.inputs == ["start cellular", "start cellular"], "f5-shortcut-twice: only start runs (\(UIApplication.shared.inputs))")
    check(results.isEmpty && c.error == nil && s.cellularOffOnPurpose, "f5-shortcut-twice: no failure is shown, and Cellular Data is still owed (\(results))")
    // JIT setup's connect button takes over from an Enable JIT: that one must still end.
    UIApplication.shared.inputs = []
    c.connectWithShortcut()
    check(results.count == 1 && UIApplication.shared.inputs == ["start cellular"], "f5-connect-takes-over: the waiting Enable JIT ends and nothing is undone first (\(results.count), \(UIApplication.shared.inputs))")
    UIApplication.shared.inputs = []
    c.enable(completion: note)
    check(!c.busy && s.cellularOffOnPurpose, "f5-enable-takes-over: the connect action ends quietly")
    LoopbackProbe.lockdownd = true
    _ = s.handle(URL(string: "madeira://jit-network/success?result=")!)
    check(names() == ["enable"], "f5-enable-takes-over: the new Enable JIT goes on to the helper")
    UserDefaults.standard.removeObject(forKey: "madeiraJITShortcutPendingDone")

    // F7: which way JIT came on decides whether the early pool may be made.
    reply(0, false, "x"); s.enabled = false; StikJITHelper.jitFromBuiltIn = false
    c.enableBuiltIn()
    check(StikJITHelper.jitFromBuiltIn, "f7-method-flag: JIT setup's own Enable JIT counts as built-in")
    StikJITHelper.isAvailable = true; c.method = .stikDebug
    c.enable(completion: note)
    check(!StikJITHelper.jitFromBuiltIn, "f7-method-flag: StikDebug after a built-in try counts as StikDebug")

    // #794: debugger attaches, then detaches while idle without the helper completing.
    results = []; MadeiraBuiltInJIT.sent = []; StikJITHelper.waits = []
    StikJITHelper.isAvailable = false; StikJITHelper.ready = false; c.method = .builtIn
    c.enable(completion: note)
    StikJITHelper.ready = true
    StikJITHelper.waits[0](.success(()))
    StikJITHelper.ready = false   // debugger detached; reply(0, ...) never arrives
    c.enable(completion: note)
    check(names() == ["enable", "enable"] && c.busy, "detached-stale-helper: a new enable starts instead of waiting forever (\(names()))")
    reply(0, false, "old")
    check(c.busy && c.error == nil, "detached-stale-helper: a late completion from the old request is ignored")
    c.prepareBuiltIn()
    check(names() == ["enable", "enable"], "detached-stale-helper: Check setup still waits behind the new enable (\(names()))")
    StikJITHelper.ready = true
    StikJITHelper.waits[1](.success(()))
    check(results == ["on", "on"] && !c.busy && c.error == nil, "detached-stale-helper: the new enable attaches cleanly (\(results))")
    StikJITHelper.ready = false
    c.prepareBuiltIn()
    check(names().last == "prepare" && c.busy, "detached-stale-helper: Check setup recovers after detach too (\(names()))")
    if let last = MadeiraBuiltInJIT.sent.last { last.done(.success(.init(success: true, message: "ready"))) }
}
MainActor.assumeIsolated { run(); print(failures == 0 ? "ALL PASS" : "\(failures) FAILURE(S)"); exit(failures == 0 ? 0 : 1) }
'''
with tempfile.TemporaryDirectory() as tmp:
    main = Path(tmp) / 'main.swift'
    main.write_text(STUBS + switch + coordinator + shortcut + CHECKS, encoding='utf-8')
    exe = Path(tmp) / 'check'
    built = subprocess.run([SWIFTC, '-swift-version', '5', '-suppress-warnings', str(main), '-o', str(exe)], capture_output=True, text=True)
    if built.returncode:
        print(built.stdout + built.stderr); print('FAIL: the production code compiles with the stand-ins'); sys.exit(1)
    result = subprocess.run([str(exe)] + sys.argv[1:], timeout=60)
    sys.exit(result.returncode)
