// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import NetworkExtension
import SwiftUI

/// (builtin-vpn) The app's side of Madeira's own VPN (the MadeiraTunnel extension), which gives JIT the path to
/// this device that LocalDevVPN gives it. Enable JIT asks for it only when the loopback does not answer; when it
/// is off or can't do it, the Madeira JIT shortcut and LocalDevVPN follow exactly as before. It is stopped once
/// the game's JIT memory is mapped. iOS asks once to allow the VPN configuration.
///
/// It needs the packet tunnel permission, which a free Apple account can't sign and a signing app may drop. So it
/// is offered only in a copy whose signature kept it, in the app and in the extension; every other copy has no
/// Settings rows for it and never asks iOS for a VPN. env.MADEIRA_BUILTIN_VPN = 0 turns it off.
/// Log tag: [builtin-vpn].
@MainActor final class BuiltinVPN: ObservableObject {
    static let shared = BuiltinVPN()

    /// Whether this copy was signed so that iOS can start the VPN; an unreadable signature counts as no.
    static let offered = signing.app.tunnelAllowed == true && signing.tunnel?.tunnelAllowed == true

    @Published var enabled = offered && MadeiraConfig.flag("MADEIRA_BUILTIN_VPN") {
        didSet {
            guard enabled != oldValue else { return }
            failures = 0
            MadeiraConfig.set("env.MADEIRA_BUILTIN_VPN", enabled ? "1" : "0")
            log("setting on=\(enabled ? 1 : 0)")
        }
    }
    @Published private(set) var lastResult: String?
    @Published private(set) var working = false

    /// The extension inside this copy. Its bundle id is read from it, not built from the app's: a signing app
    /// chooses its own.
    private static let tunnel: Bundle? = Bundle.main.builtInPlugInsURL
        .flatMap { Bundle(url: $0.appendingPathComponent("MadeiraTunnel.appex")) }

    /// What the signing app left of the permission, for the app and for the extension.
    static let signing: (app: SignedEntitlements, tunnel: SignedEntitlements?) = {
        func read(_ bundle: Bundle, _ name: String) -> SignedEntitlements {
            SignedEntitlements(bundle: bundle.bundleURL,
                               executable: bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String ?? name)
        }
        return (read(.main, "Madeira"), tunnel.map { read($0, "MadeiraTunnel") })
    }()

    static var signingWords: String {
        guard let tunnel = signing.tunnel else { return L("VPN part missing") }
        switch (signing.app.tunnelAllowed, tunnel.tunnelAllowed) {
        case (true, true): return L("Kept")
        case (false, false): return L("Removed")
        case (false, _): return L("Removed from the app")
        case (_, false): return L("Removed from the VPN part")
        default: return L("Couldn't be read")
        }
    }

    private var manager: NETunnelProviderManager?
    /// Madeira started the tunnel and has not stopped it.
    private var started = false
    private var waiting: [() -> Void] = []
    private var toldNotOffered = false
    /// Failed tries in a row, kept between starts.
    private var failures: Int {
        get { UserDefaults.standard.integer(forKey: "builtinVPNFailures") }
        set { UserDefaults.standard.set(newValue, forKey: "builtinVPNFailures") }
    }

    private func log(_ text: String, error: Bool = false) {
        LogStore.shared.log("[builtin-vpn] \(text)", level: error ? .error : .info)
    }

    /// Connects Madeira's VPN when it is on and the loopback does not answer, then goes on either way. A second
    /// call while the first still works waits for the same answer.
    func prepare(then proceed: @escaping () -> Void) {
        if !Self.offered, !toldNotOffered {
            toldNotOffered = true
            log("not offered in this copy: app \(Self.signing.app.summary(bundleID: Bundle.main.bundleIdentifier)); "
                + "tunnel \(Self.signing.tunnel?.summary(bundleID: Self.tunnel?.bundleIdentifier) ?? "extension missing")")
        }
        guard enabled else { proceed(); return }
        waiting.append(proceed)
        guard !working else { return }
        working = true
        Task {
            _ = await openLoopback()
            working = false
            let ready = waiting
            waiting = []
            ready.forEach { $0() }
        }
    }

    /// Settings › JIT › Test Madeira's VPN: the whole path without JIT, then off again.
    func test() {
        guard !working else { return }
        working = true
        Task {
            let begin = Date()
            _ = await openLoopback()
            stop()
            // (vpn-test-hold) With another VPN on, the test is over in 10 ms: "Testing…" stays for a second and the
            // result carries its time, so that each tap is seen to do something. The last result stays until then,
            // or the page would jump.
            let left = 1 - Date().timeIntervalSince(begin)
            if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
            lastResult = lastResult.map { "\(Date().formatted(date: .omitted, time: .standard)): \($0)" }
            working = false
        }
    }

    private func openLoopback() async -> Bool {
        let before = await probe(within: 0)
        if before.reachable, await adoptRunning() {
            log("already on: \(before.detail)")
            failures = 0
            lastResult = L("Works: Madeira's VPN reaches this device.")
            return true
        }
        if before.reachable {
            log("not needed: \(before.detail)")
            lastResult = L("Not needed: another VPN already reaches this device. Turn it off to test Madeira's.")
            return true
        }
        log("signing app: \(Self.signing.app.summary(bundleID: Bundle.main.bundleIdentifier))")
        log("signing tunnel: \(Self.signing.tunnel?.summary(bundleID: Self.tunnel?.bundleIdentifier) ?? "extension missing")")
        JITCoordinator.shared.showStatus(L("Connecting Madeira's VPN…"))
        let begin = Date()
        do {
            try await connect()
        } catch {
            // iOS's own errors keep their code: NEVPNErrorDomain 5 is a missing permission.
            let code = error is Failure ? "" : " (\((error as NSError).domain) \((error as NSError).code))"
            log("failed: \(error.localizedDescription)\(code)", error: true)
            lastResult = String(format: L("Didn't connect: %@"), error.localizedDescription + code)
            stop()
            let reason = error as NSError
            failed(refused: reason.domain == NEVPNErrorDomain && reason.code == NEVPNError.Code.configurationReadWriteFailed.rawValue)
            return false
        }
        log(String(format: "connected after %.1f s", Date().timeIntervalSince(begin)))
        let after = await probe(within: 6)
        askTunnel()
        log("loopback \(after.reachable ? "reachable" : "unreachable") (\(after.detail))", error: !after.reachable)
        lastResult = after.reachable ? L("Works: Madeira's VPN reaches this device.")
                                     : String(format: L("Connected, but this device didn't answer (%@)."), after.detail)
        if after.reachable { failures = 0 } else { stop(); failed(refused: false) }
        return after.reachable
    }

    /// Turns the setting off when iOS (or the player, at its question) refused the VPN, or at the second failure in
    /// a row: otherwise every Play would ask or wait again before the shortcut's turn.
    private func failed(refused: Bool) {
        failures += 1
        guard refused || failures >= 2 else { return }
        log("turned off: \(refused ? "not allowed" : "failed \(failures) times in a row")")
        enabled = false
        lastResult = (lastResult.map { $0 + " " } ?? "") + L("Madeira's own VPN is now off. Turn it on to try again.")
    }

    /// iOS keeps the tunnel up when Madeira is closed or killed after Enable JIT. The next start takes it over, or
    /// nothing would ever stop it. False when the VPN that answers is not Madeira's.
    private func adoptRunning() async -> Bool {
        if started { return true }
        guard let running = (try? await NETunnelProviderManager.loadAllFromPreferences())?
            .first(where: { $0.connection.status == .connected }) else { return false }
        manager = running
        started = true
        return true
    }

    private func probe(within seconds: TimeInterval) async -> LoopbackProbe.Result {
        await withCheckedContinuation { continuation in
            LoopbackProbe.waitUntilReachable(within: seconds) { continuation.resume(returning: $0) }
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    /// Makes or reuses the VPN configuration, starts the tunnel and returns once iOS says it is connected.
    private func connect() async throws {
        guard let identifier = Self.tunnel?.bundleIdentifier else {
            throw Failure(errorDescription: L("this copy of Madeira has no VPN part"))
        }
        // iOS hands an app only its own configurations.
        let manager = try await NETunnelProviderManager.loadAllFromPreferences().first ?? NETunnelProviderManager()
        let known = (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
        if known != identifier || !manager.isEnabled {
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = identifier
            proto.serverAddress = "Madeira"   // only shown in iOS Settings: there is no server
            manager.protocolConfiguration = proto
            manager.localizedDescription = "Madeira"
            manager.isEnabled = true
            log("saving the VPN configuration (iOS asks the first time)")
            try await manager.saveToPreferences()
            // A configuration that was just saved can't start until it is read back.
            try await manager.loadFromPreferences()
        }
        self.manager = manager
        started = true
        let begin = Date()
        do {
            try await start(manager)
        } catch where Date().timeIntervalSince(begin) < 6 {
            // (vpn-start-retry) The first start after iOS saved the configuration can fail at once (seen: "an internal
            // error occurred", NEVPNConnectionErrorDomain 12) while the next one connects. One more try, no loop.
            let reason = error as NSError
            log("first start failed (\(reason.domain) \(reason.code)); trying once more")
            manager.connection.stopVPNTunnel()
            try await Task.sleep(nanoseconds: 1_000_000_000)
            try await manager.loadFromPreferences()
            try await start(manager)
        }
    }

    /// Starts the tunnel and returns once iOS says it is connected.
    private func start(_ manager: NETunnelProviderManager) async throws {
        try manager.connection.startVPNTunnel()

        let begin = Date()
        while manager.connection.status != .connected {
            let status = manager.connection.status, waited = Date().timeIntervalSince(begin)
            // Still "disconnected" two seconds after the start: iOS refused it, or the extension ended.
            if status == .invalid || (status == .disconnected && waited > 2) {
                throw await lastError(manager.connection)
                    ?? Failure(errorDescription: String(format: L("iOS stopped the VPN (status %d)"), status.rawValue))
            }
            if waited > 12 {
                throw Failure(errorDescription: String(format: L("no connection in 12 seconds (status %d)"), status.rawValue))
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Why iOS ended the last connection, in its own words.
    private func lastError(_ connection: NEVPNConnection) async -> Error? {
        await withCheckedContinuation { continuation in
            connection.fetchLastDisconnectError { continuation.resume(returning: $0) }
        }
    }

    /// Logs how many packets went through the tunnel: "in=0" means iOS never routed any into it.
    private func askTunnel() {
        guard let session = manager?.connection as? NETunnelProviderSession else { return }
        do {
            try session.sendProviderMessage(Data("status".utf8)) { reply in
                let text = reply.map { String(decoding: $0, as: UTF8.self) } ?? "no answer"
                LogStore.shared.log("[builtin-vpn] tunnel: \(text)")
            }
        } catch {
            log("tunnel message: \(error.localizedDescription)")
        }
    }

    /// Turns off the tunnel that Madeira started; any other VPN is left alone.
    func stop() {
        guard started else { return }
        started = false
        manager?.connection.stopVPNTunnel()
        log("stopped")
    }

    /// From the launch thread, once the debugger has left: stops the tunnel and waits (two seconds at most) until
    /// its route is gone, so Steam's first look at the network is not in the middle of the change.
    nonisolated static func stopBlocking() {
        let stopped = DispatchQueue.main.sync {
            MainActor.assumeIsolated { () -> Bool in
                let was = shared.started
                shared.stop()
                return was
            }
        }
        guard stopped else { return }
        let deadline = Date().addingTimeInterval(2)
        while LoopbackProbe.localDevVPNInterfaceUp, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    }
}

/// Settings › JIT: the switch, whether the signing app kept the permission, a test, and what it found.
struct BuiltinVPNRows: View {
    @ObservedObject private var vpn = BuiltinVPN.shared

    var body: some View {
        Toggle("Madeira's own VPN", isOn: $vpn.enabled)
            .padToggle("jit-builtin-vpn", $vpn.enabled)
        if vpn.enabled {
            LabeledContent("VPN permission after signing", value: BuiltinVPN.signingWords)
            Button {
                vpn.test()
            } label: {
                Label(vpn.working ? L("Testing Madeira's VPN…") : L("Test Madeira's VPN"), systemImage: "network")
            }
            .disabled(vpn.working)
            .padRow("jit-builtin-vpn-test") { vpn.test() }
        }
        if let result = vpn.lastResult {
            Text(verbatim: result).font(.caption).foregroundStyle(.secondary)
        }
    }
}
