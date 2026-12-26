// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// MadeiraLCHelper (end of file) is ported from BCD 0.1.1024 (thebcd69), GPL-3.0-only with section 7 terms;
// portions copyright 2026 le0-VV (its lookup for LiveContainer 3.8.14).

import Foundation

/// The private NSExtension API (ExtensionFoundation) that starts an app extension of
/// Madeira's own: the same calls LiveContainer uses to start its LiveProcess.
@objc private protocol NSExtensionClassShim {
    @objc(extensionWithIdentifier:error:)
    func `extension`(withIdentifier identifier: String) throws -> AnyObject
}

@objc private protocol NSExtensionShim {
    @objc(beginExtensionRequestWithInputItems:completion:)
    func beginExtensionRequest(withInputItems items: [Any], completion: @escaping (NSUUID?) -> Void)
    @objc(pidForRequestIdentifier:)
    func pid(forRequestIdentifier identifier: NSUUID) -> Int32
    @objc(setRequestCompletionBlock:)
    func setRequestCompletionBlock(_ block: @escaping (NSUUID?, [Any]?) -> Void)
    @objc(setRequestCancellationBlock:)
    func setRequestCancellationBlock(_ block: @escaping (NSUUID?, NSError?) -> Void)
    @objc(setRequestInterruptionBlock:)
    func setRequestInterruptionBlock(_ block: @escaping (NSUUID?) -> Void)
}

/// Starts the separate helper process required to debug Madeira without
/// deadlocking Madeira itself.
///
/// The helper is a classic app extension (PlugIns/MadeiraJITHelper.appex, on
/// com.apple.ar.viewer as LiveContainer's LiveProcess is), started by the bundle ID it
/// has in this installation. Sideloaders that sign with the user's own Apple ID rename
/// Madeira's bundle ID and the helper's along with it (SideStore, AltStore and Plume
/// append the team ID), and that is all this lookup needs. An ExtensionKit extension
/// point, which the helper used before, is named in files sideloaders do not rewrite, so
/// iOS registered none for a renamed Madeira ("Failed to add observer").
///
/// One extension request per MadeiraJITRequest: the request goes as JSON in the input
/// item's userInfo, and the helper completes the request with the JSON response in the
/// returned item's userInfo. Log tag: [jit-helper].
@MainActor
enum MadeiraBuiltInJIT {
    static let helperFile = "MadeiraJITHelper.appex"

    /// Requests that have started and not finished, kept alive until they do.
    private static var running: [HelperRequest] = []

    static var unavailableReason: String? {
#if targetEnvironment(simulator)
        return "Built-in JIT is available only on a physical device."
#else
        guard #available(iOS 26.0, *) else {
            return "Built-in JIT requires iOS 26 or later."
        }
        if MadeiraLCHelper.inside, MadeiraLCHelper.state != .ready {
            return MadeiraLCHelper.state.message
        }
        return nil
#endif
    }

    static var isAvailable: Bool { unavailableReason == nil }

    /// The helper's bundle ID in this installation, read from its own Info.plist; nil when
    /// a sideloader left it out.
    static var helperIdentifier: String? {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent(helperFile) else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }

    static func send(_ request: MadeiraJITRequest,
                     started: @escaping () -> Void = {},
                     completion: @escaping (Result<MadeiraJITRequest.Response, Error>) -> Void) {
        func fail(_ code: Int, _ message: String) {
            LogStore.shared.log("[jit-helper] \(message)", level: .error)
            completion(.failure(NSError(domain: "MadeiraBuiltInJIT", code: code,
                                        userInfo: [NSLocalizedDescriptionKey: message])))
        }
        guard unavailableReason == nil else {
            fail(1, unavailableReason ?? "Built-in JIT is unavailable.")
            return
        }
        guard let identifier = helperIdentifier else {
            fail(2, "Madeira's JIT helper is missing from this installation. Choose StikDebug in Settings → JIT, or reinstall Madeira and keep its app extensions if your sideloader asks.")
            return
        }
        if NSClassFromString("NSExtension") == nil {
            dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW)
        }
        guard let extensionClass = NSClassFromString("NSExtension") else {
            fail(3, "iOS did not provide the extension API Madeira's JIT helper needs.")
            return
        }
        let factory = unsafeBitCast(extensionClass as AnyObject, to: NSExtensionClassShim.self)
        let found: AnyObject
        do { found = try factory.extension(withIdentifier: identifier) }
        catch {
            fail(2, "Madeira's JIT helper (\(identifier)) could not be found: \(error.localizedDescription) Choose StikDebug in Settings → JIT. If your sideloader removed the helper, reinstall Madeira and keep its app extensions.")
            return
        }
        guard let data = try? JSONEncoder().encode(request) else {
            fail(4, "The request for Madeira's JIT helper could not be encoded.")
            return
        }
        let helper = HelperRequest(extension: found, operation: request.operation.rawValue, completion: completion)
        running.append(helper)
        helper.begin(data: data, identifier: identifier, started: started)
    }

    fileprivate static func finished(_ helper: HelperRequest) {
        running.removeAll { $0 === helper }
    }
}

/// One request to the helper, from its start to its one result.
@MainActor
private final class HelperRequest {
    private let shim: NSExtensionShim
    private let `extension`: AnyObject   // the NSExtension, kept alive for the request
    private let operation: String
    private var completion: ((Result<MadeiraJITRequest.Response, Error>) -> Void)?

    init(extension found: AnyObject, operation: String,
         completion: @escaping (Result<MadeiraJITRequest.Response, Error>) -> Void) {
        self.extension = found
        self.shim = unsafeBitCast(found, to: NSExtensionShim.self)
        self.operation = operation
        self.completion = completion
    }

    func begin(data: Data, identifier: String, started: @escaping () -> Void) {
        // The blocks can arrive on any queue; everything below runs on the main thread.
        shim.setRequestCompletionBlock { [weak self] _, items in
            let info = (items?.first as? NSExtensionItem)?.userInfo
            let payload = info?[MadeiraJITRequest.Response.itemKey] as? Data
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.returned(payload) } }
        }
        shim.setRequestCancellationBlock { [weak self] _, error in
            let message = error?.localizedDescription ?? "the request was cancelled"
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.end(.failure(Self.error(5, "Madeira's JIT helper stopped: \(message)")))
            } }
        }
        shim.setRequestInterruptionBlock { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.end(.failure(Self.error(6, "Madeira's JIT helper stopped unexpectedly. Try again.")))
            } }
        }
        let item = NSExtensionItem()
        item.userInfo = [MadeiraJITRequest.itemKey: data]
        shim.beginExtensionRequest(withInputItems: [item]) { [weak self] uuid in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                guard let uuid else {
                    self.end(.failure(Self.error(7, "Madeira's JIT helper did not start. Choose StikDebug in Settings → JIT, or reinstall Madeira and keep its app extensions if your sideloader asks.")))
                    return
                }
                LogStore.shared.log("[jit-helper] \(self.operation): started \(identifier) as pid \(self.shim.pid(forRequestIdentifier: uuid))")
                started()
            } }
        }
    }

    private func returned(_ payload: Data?) {
        guard let payload, let response = try? JSONDecoder().decode(MadeiraJITRequest.Response.self, from: payload) else {
            end(.failure(Self.error(8, "Madeira's JIT helper finished without an answer.")))
            return
        }
        LogStore.shared.log("[jit-helper] \(operation): finished success=\(response.success ? 1 : 0)")
        end(.success(response))
    }

    private func end(_ result: Result<MadeiraJITRequest.Response, Error>) {
        guard let completion else { return }   // the first result counts
        self.completion = nil
        if case .failure(let error) = result {
            LogStore.shared.log("[jit-helper] \(operation): \(error.localizedDescription)", level: .error)
        }
        MadeiraBuiltInJIT.finished(self)
        completion(result)
    }

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "MadeiraBuiltInJIT", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// self-reopen: Madeira runs one game each time it is opened. With Built-in StikJIT the helper can open it again:
/// it connects to this device's app service, says so, Madeira ends, and the helper opens it once the process is gone.
/// Madeira ends only after the helper is connected; when that fails, the player gets the notice there was before.
/// Off by default: env.MADEIRA_SELF_REOPEN = 1 in madeira.cfg turns it on. Log tag: [self-reopen].
@MainActor
enum MadeiraReopen {
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_SELF_REOPEN", fallback: false) }
    /// The helper needs the pairing file and LocalDevVPN, and a try that failed in this app run is not repeated.
    static var offered: Bool {
        enabled && !failed && !MadeiraLCHelper.inside && JITCoordinator.shared.resolvedMethod == .builtIn
            && MadeiraBuiltInJIT.isAvailable && MadeiraBuiltInJIT.helperIdentifier != nil
            && JITCoordinator.shared.pairingImported && LoopbackProbe.vpnInterfaceUp
    }
    /// What the button that closes Madeira says.
    static var closeTitle: String { offered ? L("Reopen Madeira") : L("Close Madeira") }

    private static var failed = false
    /// The running try: what to do before Madeira ends, and what to do instead when it cannot reopen.
    private static var attempt: (ready: () -> Void, instead: () -> Void)?

    /// Ends Madeira so that it opens again by itself, after `ready`; `instead` when that is not possible.
    static func run(ready: @escaping () -> Void = {}, instead: @escaping () -> Void) {
        guard attempt == nil else { return }
        guard offered, let bundleID = Bundle.main.bundleIdentifier, let pairing = try? JITPairingFileStore.data() else {
            instead()
            return
        }
        attempt = (ready, instead)
        LogStore.shared.log("[self-reopen] asking the JIT helper to open Madeira again")
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in DispatchQueue.main.async { MainActor.assumeIsolated { MadeiraReopen.end() } } },
            MadeiraJITRequest.reopenReadyName(pid: getpid(), bundleID: bundleID) as CFString, nil, .deliverImmediately)
        RemotePairingPort.resolve { port in
            MadeiraBuiltInJIT.send(.reopen(pid: getpid(), bundleID: bundleID, pairingData: pairing, rsdPort: port)) { result in
                switch result {
                case .success(let response): giveUp(response.message)
                case .failure(let error): giveUp(error.localizedDescription)
                }
            }
        }
        // The port lookup takes up to 3.8 s and the helper gives itself 8 s to connect.
        DispatchQueue.main.asyncAfter(deadline: .now() + 14) { giveUp("the helper did not answer in time") }
    }

    /// The helper is connected and waits for this process to end.
    private static func end() {
        guard let attempt else { return }
        attempt.ready()
        LogStore.shared.log("[self-reopen] the helper is connected; Madeira ends now and the helper opens it again")
        exit(0)
    }

    private static func giveUp(_ why: String) {
        guard let attempt else { return }
        self.attempt = nil
        failed = true
        LogStore.shared.log("[self-reopen] Madeira cannot open itself again: \(why)", level: .error)
        attempt.instead()
    }
}

/// livecontainer-jit: LiveContainer 3.8.13 (nightly of Nov 8 2026) and newer can start a guest app's own
/// extensions ("Helper Process Support", a switch in the app's settings there). This finds out once per
/// run whether it does so for Madeira's JIT helper; a normal installation never gets past `inside`.
/// Off switch: env.MADEIRA_LC_JIT = 0 in madeira.cfg (both JIT methods are refused there, as before).
enum MadeiraLCHelper {
    enum State: String {
        case off, multitask, tooOld, switchOff, notPrepared, noHelper, ready

        var message: String {
            switch self {
            case .ready:
                return "Built-in JIT works here through LiveContainer's Helper Process Support."
            case .off:
                return "Built-in JIT is unavailable inside LiveContainer. Choose StikDebug instead."
            case .multitask:
                return "Built-in JIT can't start in a LiveContainer multitask window. Open Madeira full screen, or choose StikDebug."
            case .tooOld:
                return "Built-in JIT needs LiveContainer 3.8.13 or newer. Update LiveContainer and install Madeira in it again, or choose StikDebug."
            case .switchOff:
                return "In LiveContainer, open Madeira's settings, turn on Helper Process Support, then open Madeira again. Or choose StikDebug."
            case .notPrepared:
                return "Helper Process Support is on, but LiveContainer sets the helper up only when an app is installed. Install Madeira in LiveContainer again, or choose StikDebug."
            case .noHelper:
                return "LiveContainer did not provide Madeira's JIT helper. Check that LiveContainer was installed with its app extensions, or choose StikDebug."
            }
        }
    }

    static let inside = getenv("LC_HOME_PATH") != nil
    static let enabled = MadeiraConfig.flag("MADEIRA_LC_JIT", fallback: true)
    static let state: State = look()

    /// Pure, for the host check. `switchOn` is nil when LiveContainer has no such setting.
    static func decide(enabled: Bool, multitask: Bool, switchOn: Bool?, prepared: Bool, found: Bool) -> State {
        guard enabled else { return .off }
        if multitask { return .multitask }
        guard let switchOn else { return .tooOld }
        guard switchOn else { return .switchOff }
        guard prepared else { return .notPrepared }
        return found ? .ready : .noHelper
    }

    private static func look() -> State {
        guard inside else { return .off }
        let multitask = getenv("LP_HOME_PATH") != nil   // set only in LiveContainer's multitask process
        let info = NSDictionary(contentsOfFile: (Bundle.main.bundlePath as NSString).appendingPathComponent("LCAppInfo.plist"))
        let switchOn = info?["helperProcessesSupport"] as? Bool
        let helper = Bundle.main.builtInPlugInsURL?.appendingPathComponent("MadeiraJITHelper.appex")
        let prepared = helper.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("LCAppExtension.plist").path) } ?? false
        // The lookup itself is made only when everything before it is in order.
        let ask = decide(enabled: enabled, multitask: multitask, switchOn: switchOn, prepared: prepared, found: true) == .ready
        var found: String?
        if ask, let helper, let identifier = Bundle(url: helper)?.bundleIdentifier {
            if NSClassFromString("NSExtension") == nil {
                dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW)
            }
            if let extensionClass = NSClassFromString("NSExtension"),
               let object = try? unsafeBitCast(extensionClass as AnyObject, to: NSExtensionClassShim.self).extension(withIdentifier: identifier),
               let cls = object_getClass(object) {
                found = String(cString: class_getName(cls))
            }
        }
        let state = decide(enabled: enabled, multitask: multitask, switchOn: switchOn, prepared: prepared, found: found != nil)
        LogStore.shared.log("[lc-helper] multitask=\(multitask ? 1 : 0) switch=\(switchOn.map { $0 ? "on" : "off" } ?? "absent") "
                            + "prepared=\(prepared ? 1 : 0) found=\(found ?? (ask ? "none" : "not asked")) -> \(state.rawValue)")
        return state
    }
}

/// ml1310: the opt-in extension-process probe (docs/PROCESS_MODEL_ML1310.md). With
/// env.MADEIRA_EXT_PROBE = 1 in madeira.cfg, each session start asks the JIT helper
/// extension what its own process may map and logs the answer as "[ext-probe] ml1310 ...".
/// Read-only in the helper; it needs no pairing file and never waits behind JIT.
@MainActor
enum MadeiraExtensionProbe {
    static func runIfRequested() {
        // MADEIRA_EXT_PROBE=1: at session start the JIT helper extension reports the address space and memory limit its own process gets (ml1310 feasibility probe for extension processes)
        guard MadeiraConfig.flag("MADEIRA_EXT_PROBE", fallback: false) else { return }
        if let reason = MadeiraBuiltInJIT.unavailableReason {
            LogStore.shared.log("[ext-probe] ml1310 skipped: \(reason)")
            return
        }
        LogStore.shared.log("[ext-probe] ml1310 asking the helper extension")
        MadeiraBuiltInJIT.send(.probe) { result in
            switch result {
            case .success(let response):
                LogStore.shared.log("[ext-probe] ml1310 \(response.message)")
            case .failure(let error):
                LogStore.shared.log("[ext-probe] ml1310 failed: \(error.localizedDescription)", level: .error)
            }
        }
    }
}
