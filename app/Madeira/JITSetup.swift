// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers

enum JITMethod: String, CaseIterable, Identifiable {
    case automatic
    case stikDebug
    case builtIn

    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .stikDebug: return "StikDebug"
        case .builtIn: return "Built-in StikJIT"
        }
    }
}

/// Where Built-in StikJIT's pairing file came from.
enum JITPairingSource: String {
    /// Made by Madeira on this device (iOS 27, OnDevicePairing).
    case onDevice
    /// Imported from a file made on a computer.
    case imported
}

/// This iPhone's remote pairing file for Built-in StikJIT. It is a credential
/// for the device itself, so it lives in the Keychain (this device only, while
/// unlocked), as the Steam sign-in token does, and never in Documents, where
/// the Files app and every Windows program in Madeira could read it. Its bytes
/// go only to the bundled helper, over XPC, for one request. A copy an earlier
/// build left at Documents/StikJIT/pairingFile.plist moves into the Keychain
/// and is deleted; an installer that already holds this device's pairing file
/// (SideInstaller) hands it over by writing it there.
enum JITPairingFileStore {
    private static let service = "MadeiraJITPairing"
    private static let account = "rppairing"
    private static let sourceKey = "madeiraJITPairingSource"

    static var isImported: Bool { (try? data()) != nil }

    /// Files stored before on-device pairing existed were all imported.
    static var source: JITPairingSource? {
        guard isImported else { return nil }
        return UserDefaults.standard.string(forKey: sourceKey).flatMap(JITPairingSource.init(rawValue:)) ?? .imported
    }

    static func data() throws -> Data {
        moveLegacyFile()
        var result: AnyObject?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data, !data.isEmpty else {
            throw NSError(domain: "MadeiraJIT", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: L("No pairing file is stored for this device.")])
        }
        return data
    }

    static func importFile(from source: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try store(try Data(contentsOf: source), source: .imported)
    }

    /// Validates an RPPairing plist and makes it the pairing file.
    static func store(_ data: Data, source: JITPairingSource) throws {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any],
              let publicKey = dictionary["public_key"] as? Data, publicKey.count == 32,
              let privateKey = dictionary["private_key"] as? Data, privateKey.count == 32,
              let identifier = dictionary["identifier"] as? String, !identifier.isEmpty else {
            throw NSError(domain: "MadeiraJIT", code: 10,
                          userInfo: [NSLocalizedDescriptionKey:
                            L("That is not a StikDebug remote pairing file. Create one with iloader and try again.")])
        }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(item as CFDictionary)
        var add = item
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: "MadeiraJIT", code: 12,
                          userInfo: [NSLocalizedDescriptionKey:
                            "The pairing file could not be saved in the Keychain (\(status)). Unlock this device and try again."])
        }
        UserDefaults.standard.set(source.rawValue, forKey: sourceKey)
    }

    /// Documents/StikJIT/pairingFile.plist, where builds before the Keychain kept it,
    /// and where an installer leaves one for Madeira to take in.
    private static var legacyFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StikJIT", isDirectory: true)
    }

    private static func moveLegacyFile() {
        let manager = FileManager.default
        let file = legacyFolder.appendingPathComponent("pairingFile.plist")
        guard manager.fileExists(atPath: file.path), let data = try? Data(contentsOf: file) else { return }
        let kept = UserDefaults.standard.string(forKey: sourceKey).flatMap(JITPairingSource.init(rawValue:)) ?? .imported
        // Deleted only once the Keychain holds it (a locked device keeps it for later).
        if (try? store(data, source: kept)) != nil {
            try? manager.removeItem(at: file)
            if (try? manager.contentsOfDirectory(atPath: legacyFolder.path))?.isEmpty == true {
                try? manager.removeItem(at: legacyFolder)
            }
            LogStore.shared.log("[jit] pairing file moved from Documents into the Keychain")
        }
    }
}

/// (hunt-jit-setup) Enable JIT, Check setup and the Madeira JIT shortcut asked twice. Off: env.MADEIRA_HUNT_JIT_SETUP = 0.
enum HuntJITSetup {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT_JIT_SETUP") }
}

@MainActor
final class JITCoordinator: ObservableObject {
    static let shared = JITCoordinator()

    enum CoordinatorError: LocalizedError {
        case setupRequired(String)
        case pairingMissing
        case scriptMissing

        var errorDescription: String? {
            switch self {
            case .setupRequired(let message): return message
            case .pairingMissing: return L("Pair this device or import its pairing file first.")
            case .scriptMissing: return L("Madeira's JIT script is missing from this installation. Reinstall Madeira.")
            }
        }
    }

    /// Why the built-in helper could not reach this device, read from its error.
    enum ConnectionProblem: Equatable {
        /// Nothing answered at LocalDevVPN's address: the VPN is off or not routing.
        case vpn
        /// The device closed the connection, usually because it no longer accepts this
        /// pairing (every new pairing replaces the last).
        case pairing
        /// LocalDevVPN is on and lockdownd answers, but the device does not answer on the JIT port
        /// (env.MADEIRA_JIT_PORT_PROBE = 0 never reports this).
        case device

        init?(helperMessage: String) {
            let text = helperMessage.lowercased()
            let has = { (needles: [String]) in needles.contains(where: text.contains) }
            if has(["connectionreset", "connection reset", "device refused connection"]) {
                self = .pairing
            } else if has(["connectionrefused", "connection refused", "timedout", "timed out",
                           "networkunreachable", "network unreachable", "hostunreachable", "host unreachable", "no route"]) {
                self = .vpn
            } else {
                return nil
            }
        }

        var message: String {
            switch self {
            case .vpn:
                return JITVPN.words("Madeira couldn't reach this device. Connect LocalDevVPN, then try again.",
                                    "Madeira couldn't reach this device. Use Wi-Fi, open SideStore, turn on its tunnel in WireGuard, then try again.")
            case .pairing:
                return JITVPN.words("This device closed the connection, which usually means it no longer accepts Madeira's pairing. Pair again, and check that LocalDevVPN is connected.",
                                    "This device closed the connection, which usually means it no longer accepts Madeira's pairing. Pair again, and check that WireGuard is on.")
            case .device:
                return JITVPN.words("LocalDevVPN is on, but this device isn't answering for JIT. Turn LocalDevVPN off and on, use Wi-Fi instead of cellular, or pair again in Settings › JIT.",
                                    "WireGuard is on, but this device isn't answering for JIT. Turn WireGuard off and on, use Wi-Fi instead of cellular, or pair again in Settings › JIT.")
            }
        }
    }

    @Published var method: JITMethod {
        didSet { UserDefaults.standard.set(method.rawValue, forKey: "madeiraJITMethod") }
    }
    @Published private(set) var connectionProblem: ConnectionProblem?
    /// What the last loopback check found (nil: none ran). A JIT failure after it found no
    /// lockdownd is a LocalDevVPN problem whatever the helper's message says: a network
    /// that accepts any connection makes the helper's read end early ("early eof").
    private var loopbackAnswered: Bool?
    /// The port the JIT helper connects to on the device (the helper's "Timed out connecting to 10.7.0.1:49152").
    private static let jitPort: UInt16 = 49152
    /// (hunt-jit-setup) The port the last request was sent with; RemotePairingPort may have found another one.
    private var helperPort = RemotePairingPort.fallback
    /// (hunt-jit-setup) The helper's enable request runs, which lasts as long as its debugger does. The helper takes one
    /// request at a time, so anything sent meanwhile would wait behind it and run in the middle of the game.
    private var helperEnabling = false
    /// The first enable's own wait for the debugger has ended (attached, failed or timed out).
    private var helperWaitOver = false
    /// Whether that enable actually attached a debugger (unlike a wait that timed out before attach).
    private var helperAttached = false
    /// Incremented per enable attempt or stale recovery so a late completion from an old request cannot clobber a new one.
    private var helperGeneration = 0
    /// Enables asked for while that request runs: they share its result instead of sending another request.
    private var helperWaiters: [(Result<Void, Error>) -> Void] = []
    private var helperWaitersTimer: Timer?
    @Published var showSetup = false
    @Published private(set) var busy = false
    @Published private(set) var status: String?
    @Published private(set) var error: String?
    @Published private(set) var txmPresent: Bool?
    @Published private(set) var pairingImported = JITPairingFileStore.isImported
    @Published private(set) var pairingSource = JITPairingFileStore.source

    private init() {
        method = UserDefaults.standard.string(forKey: "madeiraJITMethod")
            .flatMap(JITMethod.init(rawValue:)) ?? .automatic
    }

    var resolvedMethod: JITMethod {
        guard method == .automatic else { return method }
        return StikJITHelper.isAvailable ? .stikDebug : .builtIn
    }

    var automaticDescription: String {
        if MadeiraLCHelper.inside && MadeiraLCHelper.enabled {
            return L("Inside LiveContainer, Automatic means StikDebug. Built-in StikJIT has to be chosen by hand.")
        }
        return StikJITHelper.isAvailable
            ? L("StikDebug is installed, so Madeira will open it directly.")
            : L("StikDebug was not detected, so Madeira will use its built-in helper.")
    }

    /// (builtin-vpn) What Madeira's own VPN is doing, before a JIT step starts.
    func showStatus(_ text: String) { status = text }

    func refreshPairingStatus() {
        pairingImported = JITPairingFileStore.isImported
        pairingSource = JITPairingFileStore.source
    }

    func enable(completion: @escaping (Result<Void, Error>) -> Void) {
        guard SigningStatus.current.debuggable else {
            completion(.failure(NSError(
                domain: "MadeiraJIT", code: 11,
                userInfo: [NSLocalizedDescriptionKey: SigningStatus.notDebuggableMessage])))
            return
        }
        if StikJITHelper.ready {
            completion(.success(()))
            return
        }
        error = nil
        status = nil
        connectionProblem = nil
        // (builtin-vpn) Madeira's own VPN first, when it is on and nothing answers yet. If it can't do it, the
        // steps below run as they always did.
        BuiltinVPN.shared.prepare { [weak self] in self?.enableThroughLoopback(completion) }
    }

    private func enableThroughLoopback(_ completion: @escaping (Result<Void, Error>) -> Void) {
        ensureLoopback(then: { [weak self] restoreOnFailure in
            self?.enableResolved { result in
                if case .failure = result { BuiltinVPN.shared.stop() }   // (builtin-vpn) only what Madeira started
                // Nothing will hold the network open now: put back what the shortcut changed.
                if restoreOnFailure, case .failure = result {
                    JITNetworkShortcut.shared.restoreIfNeeded {}
                }
                completion(result)
            }
        }, stopped: { [weak self] message in
            // The shortcut itself failed: say so (no connect action, which would only run
            // it again), skip a JIT attempt that cannot reach the device, and put back
            // whatever it changed before it stopped.
            self?.status = nil
            self?.error = message
            JITNetworkShortcut.shared.restoreIfNeeded {}
            completion(.failure(NSError(domain: "MadeiraJIT", code: 14,
                                        userInfo: [NSLocalizedDescriptionKey: message])))
        })
    }

    /// LocalDevVPN's loopback first (milliseconds when it already works). When it does
    /// not answer and the Madeira JIT shortcut is on, the shortcut turns Cellular Data
    /// off without Wi-Fi and connects LocalDevVPN, and the loopback is checked again
    /// while the VPN settles. Either way JIT is then attempted, so a failure still gets
    /// the usual explanation. `proceed`'s argument: the shortcut ran.
    private func ensureLoopback(then proceed: @escaping (Bool) -> Void, stopped: @escaping (String) -> Void) {
        let vpnWasUp = LoopbackProbe.vpnInterfaceUp
        LoopbackProbe.check { [weak self] probe in
            LogStore.shared.log(String(format: "[jit-loopback] %@ in %.0f ms (vpn-interface=%d, %@)",
                                       probe.reachable ? "reachable" : "unreachable", probe.milliseconds,
                                       vpnWasUp ? 1 : 0, probe.detail))
            self?.loopbackAnswered = probe.reachable
            guard let self, !probe.reachable, JITNetworkShortcut.shared.enabled else { proceed(false); return }
            status = "Running the \(JITNetworkShortcut.name) shortcut…"
            JITNetworkShortcut.shared.startEnabling { [weak self] outcome in
                if case .superseded = outcome { return }   // (hunt-jit-setup) a newer Enable JIT carries on
                if case .failed(let why) = outcome {
                    stopped(JITNetworkShortcut.stoppedMessage(why))
                    return
                }
                // LocalDevVPN's Connect returns before its tunnel routes (about 5 s
                // on the 18 Pro): go on the moment lockdownd answers.
                self?.status = L("Waiting for LocalDevVPN…")
                let waitStart = CFAbsoluteTimeGetCurrent()
                LoopbackProbe.waitUntilReachable(within: 15) { [weak self] probe in
                    LogStore.shared.log(String(format: "[jit-loopback] after the shortcut: %@ after %.1f s (vpn-interface=%d, %@)",
                                               probe.reachable ? "reachable" : "unreachable",
                                               CFAbsoluteTimeGetCurrent() - waitStart,
                                               LoopbackProbe.vpnInterfaceUp ? 1 : 0, probe.detail))
                    self?.loopbackAnswered = probe.reachable
                    proceed(true)
                }
            }
        }
    }

    /// JIT setup's connect action with the Madeira JIT shortcut on: the shortcut connects
    /// LocalDevVPN (turning Cellular Data off without Wi-Fi); then the loopback is checked.
    func connectWithShortcut() {
        busy = true
        error = nil
        status = "Running the \(JITNetworkShortcut.name) shortcut…"
        JITNetworkShortcut.shared.start { [weak self] outcome in
            if case .superseded = outcome { self?.busy = false; return }   // (hunt-jit-setup) Enable JIT carries on
            if case .failed(let why) = outcome {
                self?.busy = false
                self?.status = nil
                self?.error = StikJITHelper.quietFalseErrors && why == "Shortcuts could not be opened"
                    ? JITNetworkShortcut.stoppedMessage(why)
                    : "The \(JITNetworkShortcut.name) shortcut did not run: \(why)."
                JITNetworkShortcut.shared.restoreIfNeeded {}
                return
            }
            LoopbackProbe.waitUntilReachable(within: 15) { [weak self] probe in
                self?.busy = false
                if probe.reachable {
                    self?.connectionProblem = nil
                    self?.status = L("LocalDevVPN reaches this device.")
                } else {
                    self?.status = nil
                    self?.error = ConnectionProblem.vpn.message
                    JITNetworkShortcut.shared.restoreIfNeeded {}
                }
            }
        }
    }

    private func enableResolved(_ completion: @escaping (Result<Void, Error>) -> Void) {
        switch resolvedMethod {
        case .automatic:
            assertionFailure("Automatic must resolve to a concrete JIT method")
        case .stikDebug:
            guard StikJITHelper.isAvailable else {
                let message = L("StikDebug is not installed. Install it or choose Built-in StikJIT.")
                error = message
                showSetup = true
                completion(.failure(CoordinatorError.setupRequired(message)))
                return
            }
            busy = true
            if HuntJITSetup.on { StikJITHelper.jitFromBuiltIn = false }   // (hunt-jit-setup)
            status = L("Waiting for StikDebug…")
            StikJITHelper.enableJIT { [weak self] result in
                Task { @MainActor in
                    self?.busy = false
                    self?.status = (try? result.get()).map { _ in L("StikDebug is attached.") }
                    if case .failure(let failure) = result { self?.error = failure.localizedDescription }
                    completion(result)
                }
            }
        case .builtIn:
            guard JITPairingFileStore.isImported else {
                let message = L("Pair this device or import its pairing file to finish Built-in StikJIT setup.")
                error = message
                showSetup = true
                completion(.failure(CoordinatorError.setupRequired(message)))
                return
            }
            StikJITHelper.jitFromBuiltIn = true   // [jit-early-pool]
            enableBuiltIn(completion: completion)
        }
    }

    func importPairingFile(_ source: URL) {
        do {
            try JITPairingFileStore.importFile(from: source)
            OnDevicePairing.shared.cancel()
            refreshPairingStatus()
            status = L("Pairing file imported.")
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// OnDevicePairing finished: its file becomes the pairing file and Built-in StikJIT the method.
    func storeOnDevicePairing(_ data: Data) throws {
        try JITPairingFileStore.store(data, source: .onDevice)
        refreshPairingStatus()
        method = .builtIn
        status = L("Paired in Madeira.")
        error = nil
    }

    func prepareBuiltIn() {
        guard SigningStatus.current.debuggable else {
            error = SigningStatus.notDebuggableMessage
            return
        }
        guard MadeiraBuiltInJIT.isAvailable else {
            error = MadeiraBuiltInJIT.unavailableReason
            return
        }
        guard let pairing = try? JITPairingFileStore.data() else {
            error = CoordinatorError.pairingMissing.localizedDescription
            return
        }
        if helperTaken() { return }
        busy = true
        error = nil
        connectionProblem = nil
        status = JITVPN.words("Checking LocalDevVPN and the Developer Disk Image…", "Checking WireGuard and the Developer Disk Image…")
        RemotePairingPort.resolve { [weak self] port in
            self?.helperPort = port
            MadeiraBuiltInJIT.send(.prepare(pairingData: pairing, rsdPort: port)) { [weak self] result in
                guard let self else { return }
                busy = false
                switch result {
                case .success(let response):
                    txmPresent = response.txmPresent
                    status = response.success ? response.message : nil
                    error = response.success ? nil : helperFailure(response.message)
                case .failure(let failure):
                    error = failure.localizedDescription
                }
            }
        }
    }

    func enableBuiltIn(completion: @escaping (Result<Void, Error>) -> Void = { _ in }) {
        if StikJITHelper.ready {   // a second debugger cannot attach
            error = nil
            status = L("Built-in JIT is attached.")
            completion(.success(()))
            return
        }
        guard MadeiraBuiltInJIT.isAvailable else {
            let failure = NSError(
                domain: "MadeiraJIT", code: 12,
                userInfo: [NSLocalizedDescriptionKey:
                    MadeiraBuiltInJIT.unavailableReason ?? L("Built-in JIT is unavailable.")])
            error = failure.localizedDescription
            completion(.failure(failure))
            return
        }
        guard let pairing = try? JITPairingFileStore.data() else {
            error = CoordinatorError.pairingMissing.localizedDescription
            completion(.failure(CoordinatorError.pairingMissing))
            return
        }
        guard let script = StikJITHelper.scriptData else {
            error = CoordinatorError.scriptMissing.localizedDescription
            completion(.failure(CoordinatorError.scriptMissing))
            return
        }

        if HuntJITSetup.on {   // (hunt-jit-setup)
            connectionProblem = nil
            StikJITHelper.jitFromBuiltIn = true
            clearStaleHelperIfDetached()
            if helperEnabling { joinEnable(completion); return }
            helperEnabling = true
            helperWaitOver = false
            helperAttached = false
            helperGeneration += 1
        }
        busy = true
        error = nil
        status = L("Starting Madeira's JIT helper…")
        RemotePairingPort.resolve { [weak self] port in
            self?.helperPort = port
            self?.sendEnable(pairing: pairing, script: script, rsdPort: port, completion: completion)
        }
    }

    /// (hunt-jit-setup) An enable while the helper's enable request already runs: wait for that one's debugger.
    private func joinEnable(_ completion: @escaping (Result<Void, Error>) -> Void) {
        LogStore.shared.log("[jit-built-in] the helper is already enabling JIT: this request waits for it")
        busy = true
        error = nil
        status = L("Waiting for Madeira's JIT helper to attach…")
        helperWaiters.append(completion)
        guard helperWaitOver, helperWaitersTimer == nil else { return }   // else the first enable's wait ends this one too
        helperWaitersTimer = StikJITHelper.waitForDebugger { [weak self] result in self?.endWaiters(result) }
    }

    /// (hunt-jit-setup) The enable the waiting ones share has its result.
    private func endWaiters(_ result: Result<Void, Error>) {
        helperWaitersTimer?.invalidate()
        helperWaitersTimer = nil
        guard !helperWaiters.isEmpty else { return }
        let waiters = helperWaiters
        helperWaiters = []
        busy = false
        switch result {
        case .success: status = L("Built-in JIT is attached."); error = nil
        case .failure(let failure): error = failure.localizedDescription
        }
        waiters.forEach { $0(result) }
    }

    /// (hunt-jit-setup) If the debugger attached for the running enable request and later detached
    /// without the helper completing, clear the stale state so a new request can run instead of waiting forever.
    private func clearStaleHelperIfDetached() {
        guard HuntJITSetup.on, helperEnabling, helperAttached, !StikJITHelper.ready else { return }
        LogStore.shared.log("[jit-built-in] the debugger detached before the helper answered: clearing stale state")
        helperEnabling = false
        helperWaitOver = false
        helperAttached = false
        helperGeneration += 1
        helperWaitersTimer?.invalidate()
        helperWaitersTimer = nil
    }

    /// (hunt-jit-setup) Whether the helper is busy with its enable request; says so instead of sending it another one.
    private func helperTaken() -> Bool {
        clearStaleHelperIfDetached()
        guard HuntJITSetup.on, helperEnabling else { return false }
        error = nil
        connectionProblem = nil
        status = StikJITHelper.ready ? L("Built-in JIT is attached.") : L("Waiting for Madeira's JIT helper to attach…")
        return true
    }

    private func sendEnable(pairing: Data, script: Data, rsdPort: UInt16,
                            completion: @escaping (Result<Void, Error>) -> Void) {
        let generation = helperGeneration
        var readinessTimer: Timer?
        var readinessFinished = false
        MadeiraBuiltInJIT.send(
            .enable(targetPID: getpid(), pairingData: pairing,
                    scriptBase64: script.base64EncodedString(), rsdPort: rsdPort),
            started: { [weak self] in
                guard let self, self.helperGeneration == generation else { return }
                self.status = L("Waiting for Madeira's JIT helper to attach…")
                readinessTimer = StikJITHelper.waitForDebugger { [weak self] result in
                    guard let self, self.helperGeneration == generation, !readinessFinished else { return }
                    readinessFinished = true
                    self.helperWaitOver = true
                    self.busy = false
                    switch result {
                    case .success:
                        self.helperAttached = true
                        self.status = L("Built-in JIT is attached.")
                        self.error = nil
                    case .failure(let failure):
                        self.error = failure.localizedDescription
                    }
                    completion(result)
                    self.endWaiters(result)
                }
            },
            completion: { [weak self] result in
                guard let self else { return }
                guard self.helperGeneration == generation else {
                    LogStore.shared.log("[jit-built-in] ignoring completion from a stale helper request")
                    return
                }
                self.helperEnabling = false
                self.helperAttached = false
                switch result {
                case .success(let response):
                    self.txmPresent = response.txmPresent
                    LogStore.shared.log("[jit-built-in] \(response.message)",
                                        level: response.success ? .success : .error)
                    if !response.success, !readinessFinished || !self.helperWaiters.isEmpty {
                        self.busy = false
                        let message = self.helperFailure(response.message)
                        self.error = message
                        let failure = NSError(
                            domain: "MadeiraJIT", code: 13,
                            userInfo: [NSLocalizedDescriptionKey: message])
                        if !readinessFinished {
                            readinessFinished = true
                            readinessTimer?.invalidate()
                            completion(.failure(failure))
                        }
                        self.endWaiters(.failure(failure))
                    }
                case .failure(let failure):
                    if !readinessFinished {
                        readinessFinished = true
                        readinessTimer?.invalidate()
                        self.busy = false
                        self.error = failure.localizedDescription
                        completion(.failure(failure))
                    }
                    self.endWaiters(.failure(failure))
                }
            })
    }

    /// The helper's failure as shown: a connection problem gets its plain explanation
    /// (the helper's own message is already in the log).
    private func helperFailure(_ message: String) -> String {
        // (hunt-jit-setup) "Not reachable" may date from an earlier Enable JIT: LocalDevVPN can be connected since.
        if HuntJITSetup.on, loopbackAnswered == false { loopbackAnswered = LoopbackProbe.check(timeout: 0.4).reachable }
        let jitPort = HuntJITSetup.on ? helperPort : Self.jitPort
        var problem = ConnectionProblem(helperMessage: message) ?? (loopbackAnswered == false ? .vpn : nil)
        // (jit-port-probe) The helper timed out or was refused, yet LocalDevVPN is up and lockdownd answers (checked
        // again now: the last loopback result may be old): "Connect LocalDevVPN" is never the right advice. Ask the JIT
        // port itself (0.4 s, only here on a failure): no answer means the device is not answering for JIT; an answer
        // means a one-off, and the helper's own words are shown.
        if problem == .vpn, loopbackAnswered != false, MadeiraConfig.flag("MADEIRA_JIT_PORT_PROBE"), LoopbackProbe.vpnInterfaceUp,
           LoopbackProbe.check(timeout: 0.4).reachable {
            let probe = LoopbackProbe.check(timeout: 0.4, port: jitPort)
            LogStore.shared.log(String(format: "[jit-port-probe] port %d: %@ in %.0f ms (%@); helper said: %@",
                                       Int(jitPort), probe.reachable ? "answers" : "no answer", probe.milliseconds,
                                       probe.detail, message))
            problem = probe.reachable ? nil : .device
        }
        connectionProblem = problem
        return connectionProblem?.message ?? message
    }

    func resetDDI() {
        if helperTaken() { return }
        busy = true
        error = nil
        if HuntJITSetup.on { connectionProblem = nil }   // (hunt-jit-setup)
        status = L("Resetting the Developer Disk Image cache…")
        MadeiraBuiltInJIT.send(.resetDDI) { [weak self] result in
            self?.busy = false
            switch result {
            case .success(let response):
                self?.status = response.success ? response.message : nil
                self?.error = response.success ? nil : response.message
            case .failure(let failure):
                self?.error = failure.localizedDescription
            }
        }
    }
}

/// LocalDevVPN, which built-in JIT and StikDebug reach the device through: open it to
/// connect when it is installed, otherwise its App Store page.
enum LocalDevVPN {
    static let appStore = URL(string: "https://apps.apple.com/us/app/localdevvpn/id6755608044")!
    /// `enable` connects the VPN; `scheme` has LocalDevVPN return to Madeira a second later.
    static let connect = URL(string: "localdevvpn://enable?scheme=madeira")!

    static var isInstalled: Bool { UIApplication.shared.canOpenURL(URL(string: "localdevvpn://")!) }
    static var actionTitle: String { isInstalled ? L("Connect LocalDevVPN") : L("Get LocalDevVPN") }

    static func open() {
        let installed = isInstalled
        LogStore.shared.log("[jit] LocalDevVPN \(installed ? "connect" : "app-store")")
        UIApplication.shared.open(installed ? connect : appStore)
    }
}

/// (jit-wireguard, Dec 24 2026) LocalDevVPN left the App Store in December 2026, so a player who does not have it
/// is sent to the free WireGuard app instead. SideStore exports the tunnel (SideStore.conf: this device is 10.7.0.10,
/// only 10.7.0.1 goes in) and its EMProxy server answers it, so SideStore stays open in the background. Nothing changes
/// where LocalDevVPN is installed. LoopbackProbe takes either: both tunnels are in 10.7.0.0/16.
/// env.MADEIRA_JIT_WIREGUARD = 0 in madeira.cfg offers LocalDevVPN to everyone, as before.
enum JITVPN {
    static let enabled = MadeiraConfig.flag("MADEIRA_JIT_WIREGUARD")
    static let wireGuardAppStore = URL(string: "https://apps.apple.com/us/app/wireguard/id1441195209")!

    static var usesWireGuard: Bool { enabled && !LocalDevVPN.isInstalled }
    static func words(_ localDevVPN: String, _ wireGuard: String) -> String { L(usesWireGuard ? wireGuard : localDevVPN) }
    static var actionTitle: String { usesWireGuard ? L("Set Up WireGuard") : LocalDevVPN.actionTitle }

    /// LocalDevVPN connects from here; WireGuard can't be, so JIT setup opens at its steps.
    @MainActor static func open() {
        guard usesWireGuard else { LocalDevVPN.open(); return }
        LogStore.shared.log("[jit] WireGuard steps")
        JITCoordinator.shared.showSetup = true
    }

    static func openAppStore() {
        LogStore.shared.log("[jit] WireGuard app-store")
        UIApplication.shared.open(wireGuardAppStore)
    }

    /// Labels read in SideStore 0.7.0's source (Dec 16 2026).
    static let steps = [
        "Install WireGuard from the App Store. You also need SideStore 0.7.0 or newer, set up on this device, and Wi-Fi.",
        "In SideStore, open Settings, then User Customizations. Tap the share button next to Export WireGuard Config, share the file to WireGuard and allow the VPN.",
        "On the same SideStore page, turn on EMProxy (WireGuard) Server and tap Restart Now. SideStore closes; open it again.",
        "In WireGuard, turn on the SideStore tunnel.",
        "Leave SideStore open in the background, come back to Madeira and tap Enable JIT.",
    ]
}

/// The WireGuard steps as rows: JIT setup and first-run setup show the same ones.
struct WireGuardSteps: View {
    var body: some View {
        ForEach(Array(JITVPN.steps.enumerated()), id: \.offset) { index, step in
            Text(verbatim: "\(index + 1). \(L(step))").fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The fix a JIT connection problem offers: pair again (rejected pairing) and LocalDevVPN.
/// With the Madeira JIT shortcut on, LocalDevVPN is connected by the shortcut, never by
/// its link: `retry` enables JIT again (which runs the shortcut when the loopback does not
/// answer); without it the shortcut runs on its own.
@MainActor func jitConnectionActions(_ problem: JITCoordinator.ConnectionProblem,
                                     retry: (() -> Void)? = nil,
                                     then dismiss: @escaping () -> Void = {}) -> some View {
    Group {
        if problem == .pairing || problem == .device {
            Button(OnDevicePairing.isSupported ? L("Pair Again") : L("Open JIT Setup")) {
                dismiss()
                if OnDevicePairing.isSupported { OnDevicePairing.shared.start() }
                JITCoordinator.shared.showSetup = true
            }
        }
        if JITNetworkShortcut.shared.enabled {
            Button("Connect with \(JITNetworkShortcut.name)") {
                dismiss()
                if let retry { retry() } else { JITCoordinator.shared.connectWithShortcut() }
            }
        } else {
            // Already on the JIT setup page, WireGuard's steps are on it.
            if !(JITVPN.usesWireGuard && JITCoordinator.shared.showSetup) {
                Button(problem == .device && !JITVPN.usesWireGuard ? L("Open LocalDevVPN") : JITVPN.actionTitle) { dismiss(); JITVPN.open() }
            }
        }
    }
}

/// Why Enable JIT failed, for the Settings › JIT row and the top banner (env.MADEIRA_JIT_ERROR_ROW).
struct JITFailure: Equatable {
    let message: String
    /// One line saying what to do, when the failure has a known fix.
    let fix: String?
    let problem: JITCoordinator.ConnectionProblem?

    /// The line shown under "Couldn't start": the known fix, else the error's own words.
    var line: String {
        if let fix { return L(fix) }
        switch problem {
        case .vpn: return JITVPN.words("Connect LocalDevVPN, then try again.", "Use Wi-Fi, open SideStore, turn on its tunnel in WireGuard, then try again.")
        case .pairing: return JITVPN.words("Pair this device again, and check that LocalDevVPN is connected.", "Pair this device again, and check that WireGuard is on.")
        case .device: return JITVPN.words("Turn LocalDevVPN off and on, use Wi-Fi instead of cellular, or pair again.", "Turn WireGuard off and on, use Wi-Fi instead of cellular, or pair again.")
        case nil: return message
        }
    }
}

/// The row at the top of Settings › JIT while the last Enable JIT failed.
struct JITFailureRow: View {
    let failure: JITFailure
    @ObservedObject private var model = LibraryModel.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Couldn't start", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.red)
            Text(failure.line).font(.subheadline).foregroundStyle(.secondary)
            // Each button is its own tap target: a plain-style button in a Form row would
            // otherwise fire every button in the row at once.
            Group {
                if let problem = failure.problem {
                    jitConnectionActions(problem, retry: model.retryJIT) { model.jitFailure = nil }
                }
                Button("Try Again") { model.retryJIT?() }
            }
            .buttonStyle(.borderless).frame(minHeight: 44, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }
}

/// The fallback while Settings › JIT is not on screen: a banner at the top with the one line and Try Again.
struct JITFailureBanner: View {
    let failure: JITFailure
    @ObservedObject private var model = LibraryModel.shared
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Couldn't start JIT").font(.subheadline.weight(.semibold))
                Text(failure.line).font(.footnote).foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    Button("Try Again") { model.retryJIT?() }
                    if let problem = failure.problem {
                        jitConnectionActions(problem, retry: model.retryJIT) { model.jitFailure = nil }
                    }
                }
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44, alignment: .leading)
            }
            Spacer(minLength: 0)
            Button { model.jitFailure = nil } label: {
                Image(systemName: "xmark").font(.footnote.weight(.semibold)).frame(width: 44, height: 44)
            }
            .accessibilityLabel(L("Dismiss"))
        }
        .padding(.leading, 14).padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 12).padding(.top, 6)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .contain)
    }
}

struct JITSettingsSection: View {
    @ObservedObject private var coordinator = JITCoordinator.shared
    @ObservedObject private var library = LibraryModel.shared
    @ObservedObject private var onboarding = OnboardingModel.shared
    @ObservedObject private var shortcut = JITNetworkShortcut.shared
    @State private var showJITHelp = false

    var body: some View {
        Section {
            if let failure = library.jitFailure { JITFailureRow(failure: failure) }
            Picker("JIT method", selection: $coordinator.method) {
                ForEach(JITMethod.allCases) { method in
                    Text(method.title).tag(method)
                }
            }
            .onAppear { library.jitRowVisible = true }
            .onDisappear { library.jitRowVisible = false }
            .padPicker("jit-method", $coordinator.method, Array(JITMethod.allCases))
            Button {
                coordinator.showSetup = true
            } label: {
                Label("JIT setup", systemImage: "bolt.badge.clock")
            }
            .padRow("jit-setup") { coordinator.showSetup = true }
            // jit-help: plain steps for the JIT problems players report most. Off switch: env.MADEIRA_JIT_HELP = 0.
            if JITHelp.enabled {
                Button {
                    showJITHelp = true
                } label: {
                    Label("Help with JIT", systemImage: "questionmark.circle")
                }
                .padRow("jit-help") { showJITHelp = true }
                .sheet(isPresented: $showJITHelp) { JITHelpView() }
            }
            if onboarding.available {
                Button {
                    onboarding.rerun()
                } label: {
                    Label("Run setup again", systemImage: "wand.and.stars")
                }
                .padRow("jit-setup-again") { onboarding.rerun() }
            }
            if coordinator.method == .automatic {
                Text(coordinator.automaticDescription)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if JITShortcutFile.supported, let url = JITShortcutFile.url {
                Button {
                    LogStore.shared.log("[jit-shortcut] add: iCloud link")
                    UIApplication.shared.open(JITShortcutFile.iCloudLink)
                } label: {
                    Label("Add the \(JITNetworkShortcut.name) shortcut", systemImage: "plus.square.on.square")
                }
                .padRow("jit-shortcut-add") {
                    LogStore.shared.log("[jit-shortcut] add: iCloud link")
                    UIApplication.shared.open(JITShortcutFile.iCloudLink)
                }
                ShareLink(item: url) {
                    Label("No internet connection? Add local copy", systemImage: "square.and.arrow.up")
                }
            }
            Toggle("\(JITNetworkShortcut.name) shortcut", isOn: $shortcut.enabled)
                .padToggle("jit-shortcut", $shortcut.enabled)
            if BuiltinVPN.offered { BuiltinVPNRows() }
            JITReflectorRows()

        } header: {
            Text("JIT")
        } footer: {
            if JITVPN.usesWireGuard {
                Text("The \(JITNetworkShortcut.name) shortcut works with LocalDevVPN only. With WireGuard, leave it off.")
            } else {
            Text("When LocalDevVPN can't reach this device, Enable JIT runs your \(JITNetworkShortcut.name) shortcut: it turns Cellular Data off when there's no Wi-Fi and connects LocalDevVPN, then puts both back once the game has started. Each run opens Shortcuts for a moment.")
            }
        }
    }
}

struct JITSetupView: View {
    @ObservedObject private var coordinator = JITCoordinator.shared
    @ObservedObject private var pairing = OnDevicePairing.shared
    @State private var importing = false
    @Environment(\.dismiss) private var dismiss

    private var pairingLabel: String {
        switch coordinator.pairingSource {
        case .onDevice: return L("Paired in Madeira")
        case .imported: return L("File imported")
        case nil: return L("Not set up")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Method", selection: $coordinator.method) {
                        ForEach(JITMethod.allCases) { method in
                            Text(method.title).tag(method)
                        }
                    }
                    if coordinator.method == .automatic {
                        Text(coordinator.automaticDescription)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    LabeledContent("StikDebug",
                                   value: MadeiraLCHelper.inside && MadeiraLCHelper.enabled ? L("Can't be checked here")
                                        : StikJITHelper.isAvailable ? L("Installed") : L("Not detected"))
                    LabeledContent("Built-in helper",
                                   value: MadeiraBuiltInJIT.isAvailable ? "Available" : "Unavailable")
                    if MadeiraLCHelper.inside {   // livecontainer-jit: which step is missing
                        Text(MadeiraLCHelper.state.message).font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("JIT method")
                } footer: {
                    Text("Automatic uses StikDebug when it is installed. Madeira does not silently change methods after a failure.")
                }

                if coordinator.method != .stikDebug {
                    Section {
                        LabeledContent("Pairing", value: pairingLabel)
                        if OnDevicePairing.isSupported {
                            Button(coordinator.pairingSource == .onDevice ? L("Pair in Madeira again") : L("Pair in Madeira")) {
                                pairing.start()
                            }
                            .disabled(pairing.active)
                            OnDevicePairingPanel()
                        }
                        Button("Import pairing file") { importing = true }
                        Link("How to create a pairing file",
                             destination: URL(string: "https://github.com/StikDebug/StikDebug-Guide/blob/main/pairing_file.md")!)
                        if !JITVPN.usesWireGuard { Button(LocalDevVPN.actionTitle) { LocalDevVPN.open() } }
                    } header: {
                        Text("Built-in StikJIT")
                    } footer: {
                        Text(OnDevicePairing.isSupported
                             ? "Pair in Madeira or import a pairing file made on a computer, connect \(JITVPN.usesWireGuard ? "WireGuard" : "LocalDevVPN"), then check setup. The pairing file is kept in this device's Keychain."
                             : "Import this device's pairing file, connect \(JITVPN.usesWireGuard ? "WireGuard" : "LocalDevVPN"), then check setup. The pairing file is kept in this device's Keychain. Pairing in Madeira needs iOS 27 or later.")
                    }

                    Section {
                        Button("Check setup") { BuiltinVPN.shared.prepare { coordinator.prepareBuiltIn() } }
                            .disabled(coordinator.busy || !coordinator.pairingImported)
                        Button("Enable JIT") { BuiltinVPN.shared.prepare { coordinator.enableBuiltIn() } }
                            .disabled(coordinator.busy || !coordinator.pairingImported)
                        Button("Reset Developer Disk Image", role: .destructive) {
                            coordinator.resetDDI()
                        }.disabled(coordinator.busy)
                    }
                } else {
                    Section {
                        if StikJITHelper.isAvailable {
                            Button("Enable JIT with StikDebug") { coordinator.enable() { _ in } }
                        } else {
                            Link("Install StikDebug",
                                 destination: URL(string: "https://github.com/StikDebug/StikDebug/releases/latest")!)
                        }
                    } footer: {
                        Text(JITVPN.words("StikDebug needs a pairing file and an active LocalDevVPN connection. Madeira sends its own script automatically.",
                                          "StikDebug needs a pairing file and WireGuard turned on. Madeira sends its own script automatically."))
                    }
                }

                if JITVPN.usesWireGuard {
                    Section {
                        WireGuardSteps()
                        Button("Get WireGuard") { JITVPN.openAppStore() }
                    } header: {
                        Text(verbatim: "WireGuard")
                    } footer: {
                        Text("WireGuard needs Wi-Fi: it turns itself off in Airplane Mode, and it can't enable JIT over cellular.")
                    }
                }

                if coordinator.busy {
                    Section { HStack { ProgressView(); Text(coordinator.status ?? "Working…") } }
                } else if let error = coordinator.error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        if let problem = coordinator.connectionProblem { jitConnectionActions(problem) }
                    }
                } else if let status = coordinator.status {
                    Section { Label(status, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                }
                if let txm = coordinator.txmPresent {
                    Section { LabeledContent("TXM/SPTM", value: txm ? L("Present") : L("Not present")) }
                }
            }
            .navigationTitle("JIT setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { coordinator.showSetup = false; dismiss() }
                }
            }
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.propertyList, .data]) { result in
            if case .success(let url) = result {
                coordinator.importPairingFile(url)
            } else if case .failure(let failure) = result {
                LogStore.shared.log("[jit-built-in] pairing import failed: \(failure.localizedDescription)",
                                    level: .error)
            }
        }
        .onAppear { coordinator.refreshPairingStatus() }
    }
}

/// Settings › JIT: explicit opt-in for an external VPN reflector routing 10.7.0.1 back to
/// this device (such as Tailscale), verified cryptographically with this device's pairing file.
struct JITReflectorRows: View {
    @ObservedObject private var reflector = JITReflector.shared

    var body: some View {
        Toggle("External JIT reflector", isOn: $reflector.enabled)
            .padToggle("jit-reflector", $reflector.enabled)
        if reflector.enabled {
            Button {
                reflector.test()
            } label: {
                Label(reflector.testing ? L("Testing JIT reflector…") : L("Test JIT reflector"),
                      systemImage: "point.3.connected.trianglepath.dotted")
            }
            .disabled(reflector.testing)
            .padRow("jit-reflector-test") { reflector.test() }
            Text("Allows a non-LocalDevVPN tunnel (such as Tailscale) advertising 10.7.0.1 to reach this device. Verified with this device's pairing file before enabling JIT.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let result = reflector.lastResult {
            Text(verbatim: result).font(.caption).foregroundStyle(.secondary)
        }
    }
}


/// jit-help (Dec 4 2026): bundled, works offline. Text from guides/16-setup-and-jit-troubleshooting.md.
enum JITHelp {
    static let enabled = MadeiraConfig.flag("MADEIRA_JIT_HELP")

    static var sections: [(title: String, steps: [String])] {
        JITVPN.usesWireGuard ? [("Set up WireGuard", JITVPN.steps)] + wireGuardSections + commonSections
                             : localDevVPNSections + commonSections
    }

    /// (jit-wireguard) The same problems, for a player without LocalDevVPN.
    private static let wireGuardSections: [(title: String, steps: [String])] = [
        ("JIT is off or not found", [
            "Use Wi-Fi, not cellular or Airplane Mode.",
            "Open SideStore and leave it in the background. Don't swipe it away: it answers WireGuard.",
            "In WireGuard, turn the SideStore tunnel off and on.",
            "Still nothing: in SideStore open Settings, then Developer Options, and tap Start EMProxy.",
            "In Madeira, tap Run setup again and import a fresh pairing file if asked.",
            "Check Developer Mode is on in Settings > Privacy & Security. Turn it off and on again, then restart.",
        ]),
        ("JIT worked, then stopped", [
            "Connect to Wi-Fi with internet, with SideStore open in the background and WireGuard on.",
            "Tap JIT setup, then Reset Developer Disk Image at the bottom.",
            "Tap Check setup, which downloads the image again, then Enable JIT. Restart the device if it still fails.",
        ]),
        ("iOS 18 or older than iOS 26", [
            "The built-in helper needs iOS 26. Pick StikDebug as the JIT method.",
            "StikDebug works on iOS 17.4 and newer. Make a pairing file with iloader, turn on WireGuard, then tap Enable JIT.",
        ]),
    ]

    private static let localDevVPNSections: [(title: String, steps: [String])] = [
        ("JIT is off or not found", [
            "Open LocalDevVPN and connect it. Use Wi-Fi, not cellular.",
            "Open StikDebug once with LocalDevVPN connected, force close it, and open it again so it can mount the developer disk image. This needs Wi-Fi internet.",
            "In Madeira, tap Run setup again and import a fresh pairing file if asked.",
            "Check Developer Mode is on in Settings > Privacy & Security. Turn it off and on again, then restart.",
            "Turn off other VPNs, DNS ad blockers and firewalls for the first launch.",
        ]),
        ("JIT worked, then stopped", [
            "Reconnect LocalDevVPN.",
            "Connect to Wi-Fi with internet, tap JIT setup, then Reset Developer Disk Image at the bottom.",
            "Tap Check setup, which downloads the image again, then Enable JIT. If you use StikDebug, open it once on Wi-Fi first. Restart the device if it still fails.",
        ]),
        ("iOS 18 or older than iOS 26", [
            "The built-in helper needs iOS 26. Pick StikDebug as the JIT method.",
            "StikDebug works on iOS 17.4 and newer. Make a pairing file with iloader, connect LocalDevVPN, then tap Enable JIT.",
        ]),
    ]

    private static let commonSections: [(title: String, steps: [String])] = [
        ("Install problems", [
            "Install the Madeira .ipa directly with your sideloading app. LiveContainer is not needed.",
            "If LiveContainer crashes on install, do not install or open one LiveContainer from inside another.",
            "Apple ID sign-in error 503 in SideStore: turn off On-Device Anisette, pick a different server under Anisette Servers, and sign in again.",
        ]),
    ]
}

struct JITHelpView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                ForEach(JITHelp.sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(Array(section.steps.enumerated()), id: \.offset) { index, step in
                            Text("\(index + 1). \(step)")
                        }
                    }
                }
                Section {
                    Text("Still stuck? Open a game's page and tap Get Help, or use Get Help from Claude. It sends us the log.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Help with JIT")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
