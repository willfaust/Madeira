// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Getting this device's own network path ready for JIT (docs/JIT.md).
//
// Built-in StikJIT and StikDebug reach this device's lockdownd through
// LocalDevVPN's loopback, which works on Wi-Fi or with no network at all but
// not over cellular data. Enable JIT first checks the loopback directly
// (LoopbackProbe, milliseconds when it works). Only when that fails, and the
// Madeira JIT shortcut is turned on, does Madeira run the shortcut to turn
// Cellular Data off (when there is no Wi-Fi) and connect LocalDevVPN; once a
// game's JIT pool is mapped and the debugger has left, it runs it again to put
// both back. Log tags: [jit-loopback], [jit-shortcut].

import Darwin
import Foundation
import Network
import UIKit

/// Whether LocalDevVPN's loopback reaches this device's lockdownd at 10.7.0.1:62078
/// (the address StikDebug uses). Two steps, neither depending on what lockdownd says
/// (over USB it answers a plain QueryType; through the tunnel it closed the connection):
/// 1. The route: the interface traffic to 10.7.0.1 would leave by, asked of the kernel
///    with an unsent UDP connect (no packets, microseconds). Not a VPN interface means
///    LocalDevVPN is not routing it, so a network that accepts any connection (a proxy;
///    the 18 Pro's Wi-Fi has one) is never asked.
///    It must also be LocalDevVPN's interface, whose address is in 10.7.0.0/16 (10.7.1.1
///    on the 18 Pro): another VPN carrying all traffic (172.19.0.1 there) also routes
///    10.7.0.1 and accepts the connection, but the JIT helper then reads "early eof".
/// 2. Through LocalDevVPN: a TCP connection, at most `timeout`. Through a working
///    tunnel it opens in milliseconds; over cellular data, where the tunnel does not
///    work, it fails. Nothing is sent, and it is closed at once.
enum LoopbackProbe {
    static let address = "10.7.0.1"
    static let port: UInt16 = 62078

    struct Result {
        let reachable: Bool
        let milliseconds: Double
        let detail: String
    }

    struct Route {
        let interface: String
        let address: String
        /// utun (packet tunnels such as LocalDevVPN), ipsec or ppp.
        var isVPN: Bool { ["utun", "ipsec", "ppp"].contains { interface.hasPrefix($0) } }
        /// LocalDevVPN's own tunnel: a VPN interface whose address is in its 10.7.0.0/16.
        var isLocalDevVPN: Bool { isVPN && address.hasPrefix("10.7.") }
    }

    private static func target(port: UInt16 = LoopbackProbe.port) -> sockaddr_in? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        return inet_pton(AF_INET, address, &addr.sin_addr) == 1 ? addr : nil
    }

    private static func connect(_ fd: Int32, _ addr: inout sockaddr_in) -> Int32 {
        withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    /// The interface and local address traffic to 10.7.0.1 would leave by; nil without a route.
    static func route() -> Route? {
        guard var addr = target() else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard connect(fd, &addr) == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard got == 0 else { return nil }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var sin = local.sin_addr
        inet_ntop(AF_INET, &sin, &text, socklen_t(INET_ADDRSTRLEN))
        return Route(interface: interfaceName(holding: local.sin_addr.s_addr) ?? "?", address: String(cString: text))
    }

    private static func interfaceName(holding ip: in_addr_t) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            if let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
               sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1, { $0.pointee.sin_addr.s_addr }) == ip {
                return String(cString: entry.pointee.ifa_name)
            }
            cursor = entry.pointee.ifa_next
        }
        return nil
    }

    /// Blocks for at most `timeout`; use `check(timeout:completion:)` from the main thread.
    /// `requireVPN` is false only for host tests, whose listeners are on lo0. `port` is lockdownd's
    /// (62078) unless a caller asks about another port on the same address (the JIT port, 49152).
    static func check(timeout: TimeInterval = 0.4, requireVPN: Bool = true, port: UInt16 = LoopbackProbe.port) -> Result {
        let start = CFAbsoluteTimeGetCurrent()
        func done(_ ok: Bool, _ detail: String) -> Result {
            Result(reachable: ok, milliseconds: (CFAbsoluteTimeGetCurrent() - start) * 1000, detail: detail)
        }
        guard let route = route() else { return done(false, "no route") }
        if requireVPN, !route.isVPN { return done(false, "routed via \(route.interface), not a VPN") }
        if requireVPN, !route.isLocalDevVPN {
            return done(false, "routed via \(route.interface) \(route.address): another VPN, not LocalDevVPN")
        }
        guard var addr = target(port: port) else { return done(false, "bad address") }
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return done(false, "socket: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        if connect(fd, &addr) != 0 {
            guard errno == EINPROGRESS else { return done(false, String(cString: strerror(errno))) }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Int32(max(1, (start + timeout - CFAbsoluteTimeGetCurrent()) * 1000)))
            guard ready > 0 else { return done(false, ready == 0 ? "timed out via \(route.interface)" : String(cString: strerror(errno))) }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            guard err == 0 else { return done(false, "\(String(cString: strerror(err))) via \(route.interface)") }
        }
        return done(true, "connected via \(route.interface) \(route.address)")
    }

    static func check(timeout: TimeInterval = 0.4, completion: @escaping @MainActor (Result) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = check(timeout: timeout)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
        }
    }

    /// Checks again until the loopback answers or `within` seconds pass: a VPN that
    /// was just connected needs a moment before it routes.
    static func waitUntilReachable(within: TimeInterval, completion: @escaping @MainActor (Result) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = CFAbsoluteTimeGetCurrent() + within
            var result = check(timeout: 0.4)
            while !result.reachable, CFAbsoluteTimeGetCurrent() < deadline {
                Thread.sleep(forTimeInterval: 0.25)
                result = check(timeout: 0.4)
            }
            let final = result
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(final) } }
        }
    }

    /// LocalDevVPN is connected: traffic to 10.7.0.1 leaves by its tunnel. Instant: no
    /// network traffic.
    static var vpnInterfaceUp: Bool { route()?.isLocalDevVPN ?? false }
}

/// The Madeira JIT shortcut, two ways to add it. `iCloudLink` opens Shortcuts straight at
/// Add Shortcut, but needs a connection: iOS opens a shortcut directly only from an iCloud
/// link (its import-shortcut URL refuses any other). The bundled copy
/// (app/Madeira/Madeira JIT.shortcut, a signed export) installs with none, but only the
/// share sheet can hand a file to Shortcuts: iOS gives Shortcuts that file only when the
/// user picks it there. Shortcuts names an import after the file, "Madeira JIT".
///
/// The link lives only while the shared shortcut stays in its owner's library: deleting
/// it there breaks the link ("Shortcut Not Found"), as happened to the first one.
///
/// THE TWO MUST BE THE SAME SHORTCUT: change it, then share a new iCloud link and export
/// a new file (Share › Options › Anyone › Save to Files), and replace both here. The
/// file's signing certificate expires on 26 Oct 2027. iOS 27 and later only: it keeps the
/// previous VPN with Store Content, which iOS 26 lacks.
enum JITShortcutFile {
    static let iCloudLink = URL(string: "https://www.icloud.com/shortcuts/0cd955d14dd240e3aa3fed5fa9248a37")!
    static var url: URL? { Bundle.main.url(forResource: "Madeira JIT", withExtension: "shortcut") }
    static var supported: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))
    }
}

/// The user's "Madeira JIT" shortcut (docs/JIT.md has its steps). Input "start",
/// with "cellular" when Madeira sees cellular data and no Wi-Fi: keep the VPN that is
/// connected (Get Current VPN into Store Content; iOS connects one VPN at a time, so
/// LocalDevVPN replaces it), turn Cellular Data off (only when asked), connect
/// LocalDevVPN, and output that VPN, which tells Madeira whether one was on. Input
/// "done", with "cellular" when "start" had it: turn Cellular Data back on; "vpn-off":
/// disconnect LocalDevVPN (no VPN was on); "vpn-restore": connect the kept VPN again.
/// Only Store Content keeps a VPN that Set VPN accepts: as text (a file, or a name
/// Madeira passed back) it is only a name, which Set VPN cannot convert ("couldn't
/// convert from Text to VPN"). Madeira runs "done" after any "start".
///
/// An app can only run a shortcut by opening the Shortcuts app, so each run leaves
/// Madeira for a moment and comes back through x-callback-url
/// (madeira://jit-network/...). Off unless Settings › JIT › Madeira JIT shortcut
/// turns it on (madeira.cfg env.MADEIRA_JIT_SHORTCUT = 1): without the shortcut the
/// Shortcuts app would only report that it is missing.
@MainActor final class JITNetworkShortcut: ObservableObject {
    static let shared = JITNetworkShortcut()
    static let name = "Madeira JIT"

    /// Settings › JIT › Madeira JIT shortcut: when LocalDevVPN's loopback does not answer,
    /// Enable JIT runs the shortcut. Off unless it is 1.
    @Published var enabled = MadeiraConfig.flag("MADEIRA_JIT_SHORTCUT", fallback: false) {
        didSet {
            guard enabled != oldValue else { return }
            MadeiraConfig.set("env.MADEIRA_JIT_SHORTCUT", enabled ? "1" : nil)
            LogStore.shared.log("[jit-shortcut] setting on=\(enabled ? 1 : 0)")
        }
    }

    /// `superseded`: an Enable JIT ran "start" again while this run had not returned (hunt-jit-setup).
    enum Outcome { case done(String), failed(String), superseded }

    /// quiet-false-errors: what Enable JIT says when the shortcut stopped. "Shortcuts could
    /// not be opened" (GET-HELP-LOGS-1D4) means the Shortcuts app itself would not open,
    /// so "check its steps" was no help: name the two ways out instead.
    /// env.MADEIRA_QUIET_FALSE_ERRORS = 0 keeps the old wording.
    static func stoppedMessage(_ why: String) -> String {
        if StikJITHelper.quietFalseErrors, why == "Shortcuts could not be opened" {
            return "Madeira couldn't open the Shortcuts app. Install Shortcuts from the App Store, or turn off \(name) shortcut in Settings › JIT and connect LocalDevVPN yourself."
        }
        return "Your \(name) shortcut stopped: \(why) Check its steps in Shortcuts, then try again."
    }

    /// Cellular data is carrying traffic and there is no Wi-Fi: the case LocalDevVPN's
    /// loopback cannot work in. From the system's network path, kept current.
    var cellularOnly: Bool {
        let path = monitor.currentPath
        return path.status == .satisfied && path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
    }
    private let monitor = NWPathMonitor()

    private init() {
        monitor.start(queue: DispatchQueue(label: "madeira.jit-network.path"))
    }

    /// The "done" input owed since a "start" (see above); nil when none. Kept on disk, so
    /// a run that ends between them (Madeira closed or crashed) is put back at the next
    /// launch. Main thread.
    private static let pendingKey = "madeiraJITShortcutPendingDone"
    private var pending: String? {
        get { UserDefaults.standard.string(forKey: Self.pendingKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.pendingKey) }
    }
    /// True while "start cellular" ran and its "done" has not: Cellular Data is off on purpose,
    /// so the network being down is not the player's situation (DockOffline).
    var cellularOffOnPurpose: Bool { pending?.hasPrefix("done cellular") == true }
    private var waiting: ((Outcome) -> Void)?
    private var timeout: Timer?
    /// (hunt-jit-setup) The next run() is another Enable JIT's "start".
    private var startForEnable = false
    /// (hunt-jit-setup) run() is telling the run it replaces; the "done" now owed belongs to the new run.
    private var replacing = false

    /// (hunt-jit-setup) "start" for an Enable JIT: one that still waits gets `.superseded`, since this one carries on.
    func startEnabling(completion: @escaping (Outcome) -> Void) {
        startForEnable = HuntJITSetup.on
        start(completion: completion)
    }

    /// Runs "start". Pending from before it runs: even a "start" that fails part-way may
    /// have changed something.
    func start(completion: @escaping (Outcome) -> Void) {
        let cellular = cellularOnly
        // A "done" still owed from an earlier "start" keeps its words: Cellular Data is already off by now.
        let owed = pending ?? ""
        let base = cellular || owed.hasPrefix("done cellular") ? "done cellular" : "done"
        let owedVPN = [" vpn-restore", " vpn-off"].first { owed.hasSuffix($0) } ?? ""
        // LocalDevVPN already connected (its tunnel just does not work over cellular
        // data): "done" leaves it. Until "start" reports the VPN, "done" leaves VPNs alone.
        let localDevVPNWasUp = LoopbackProbe.vpnInterfaceUp
        pending = base + owedVPN
        run(cellular ? "start cellular" : "start") { [weak self] outcome in
            if case .done(let output) = outcome, !localDevVPNWasUp, owedVPN.isEmpty {
                let vpnWasOn = !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                self?.pending = base + (vpnWasOn ? " vpn-restore" : " vpn-off")
            }
            completion(outcome)
        }
    }

    /// Runs "done" when "start" ran since the last "done", then calls `completion`.
    func restoreIfNeeded(completion: @escaping () -> Void) {
        if replacing { completion(); return }
        guard let input = pending else { completion(); return }
        pending = nil
        run(input) { _ in completion() }
    }

    /// At launch: a run that ended between "start" and "done" left the device without
    /// cellular data or its VPN; put them back.
    func restoreLeftover() {
        guard pending != nil, enabled else { return }
        LogStore.shared.log("[jit-shortcut] an earlier run ended before done: restoring now")
        restoreIfNeeded {}
    }

    /// From the launch thread, right after the debugger detached: runs "done" if
    /// needed and blocks until Madeira is back (or `timeout` passes). Nothing draws
    /// yet at that point, so the moment in the background is safe.
    nonisolated static func restoreBlocking(timeout: TimeInterval = 30) {
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { shared.restoreIfNeeded { finished.signal() } }
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            LogStore.shared.log("[jit-shortcut] done did not return within \(Int(timeout)) s; continuing", level: .error)
        }
    }

    private func run(_ input: String, completion: @escaping (Outcome) -> Void) {
        replacing = HuntJITSetup.on
        finish(startForEnable ? .superseded : .failed("superseded"))
        replacing = false
        startForEnable = false
        var c = URLComponents()
        c.scheme = "shortcuts"
        c.host = "x-callback-url"
        c.path = "/run-shortcut"
        c.queryItems = [
            URLQueryItem(name: "name", value: Self.name),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: input),
            URLQueryItem(name: "x-success", value: "madeira://jit-network/success"),
            URLQueryItem(name: "x-error", value: "madeira://jit-network/error"),
            URLQueryItem(name: "x-cancel", value: "madeira://jit-network/cancel")
        ]
        guard let url = c.url else { completion(.failed("bad shortcut URL")); return }
        LogStore.shared.log("[jit-shortcut] run input=\(input)")
        waiting = completion
        timeout = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(.failed("the shortcut did not return within 60 s")) }
        }
        UIApplication.shared.open(url) { [weak self] opened in
            if !opened { MainActor.assumeIsolated { self?.finish(.failed("Shortcuts could not be opened")) } }
        }
    }

    /// madeira://jit-network/{success|error|cancel}, from Shortcuts' x-callback-url.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme == "madeira", url.host == "jit-network" else { return false }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in query.first { $0.name == name }?.value ?? "" }
        switch url.path {
        case "/success": finish(.done(value("result")))
        case "/error":   finish(.failed(value("errorMessage").isEmpty ? "the shortcut failed" : value("errorMessage")))
        default:         finish(.failed("the shortcut was cancelled"))
        }
        return true
    }

    private func finish(_ outcome: Outcome) {
        timeout?.invalidate()
        timeout = nil
        guard let waiting else { return }
        self.waiting = nil
        switch outcome {
        case .done(let result): LogStore.shared.log("[jit-shortcut] returned output=\(result.isEmpty ? "none" : "a VPN name")")
        case .failed(let why):  LogStore.shared.log("[jit-shortcut] failed: \(why)", level: .error)
        case .superseded:       LogStore.shared.log("[jit-shortcut] this run is replaced by the next one")
        }
        waiting(outcome)
    }
}

/// The port this device's own Remote Pairing service listens on, StikJIT's `rsdPort`
/// (and the self-refresh's install port). From willfaust/Madeira 7ff0e0e. It used to be 49152 on every device; on iOS
/// 27.0.1 it moved (the 18 Pro advertised 52682 while a 13 Pro on an older iOS kept
/// 49152), and a connection to 49152 timed out through a working LocalDevVPN.
///
/// remoted advertises it as `_remotepairing._tcp` (Info.plist NSBonjourServices). Every
/// other Apple device on the network advertises one too, so the instance taken is the one
/// whose resolved addresses belong to this device's own interfaces. 49152 when none does
/// within `timeout` (or Local Network access is off). Log tag: [jit-port].
///
/// (upstream-jit-port-lookup rev 2) The lookup runs only when 49152 does not answer while lockdownd does, through the
/// same LocalDevVPN: a device that answers there keeps 49152 and nothing is browsed. madeira.cfg `jit-port-lookup = 0`
/// = always 49152, nothing asked.
final class RemotePairingPort: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    static let fallback: UInt16 = 49152
    /// madeira.cfg `jit-port-lookup = 0` turns the lookup off (always 49152, as before).
    static var enabled: Bool { MadeiraConfig.bool("jit-port-lookup", default: true) }
    /// 49152 is silent and lockdownd is not: the port moved, or the device is not answering for JIT. Blocks up to 0.8 s.
    static func moved() -> Bool {
        !LoopbackProbe.check(timeout: 0.4, port: fallback).reachable && LoopbackProbe.check(timeout: 0.4).reachable
    }

    /// Strong references while a lookup runs (NetServiceBrowser keeps only a weak delegate).
    private static var running: [RemotePairingPort] = []

    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var otherPorts: [Int] = []
    private var finished = false
    private let localAddresses = RemotePairingPort.ownAddresses()
    private let started = CFAbsoluteTimeGetCurrent()
    private let completion: @MainActor (UInt16) -> Void

    private init(completion: @escaping @MainActor (UInt16) -> Void) {
        self.completion = completion
    }

    /// From the main thread; `completion` runs on the main thread.
    static func resolve(timeout: TimeInterval = 3, completion: @escaping @MainActor (UInt16) -> Void) {
        guard enabled else {
            MainActor.assumeIsolated { completion(fallback) }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let look = moved()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if look { browse(timeout: timeout, completion: completion) } else { completion(fallback) }
                }
            }
        }
    }

    private static func browse(timeout: TimeInterval, completion: @escaping @MainActor (UInt16) -> Void) {
        let lookup = RemotePairingPort(completion: completion)
        running.append(lookup)
        lookup.browser.delegate = lookup
        lookup.browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { _ in
            lookup.finish(nil, "no service of this device")
        }
    }

    /// From any thread.
    static func resolve(timeout: TimeInterval = 3) async -> UInt16 {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                resolve(timeout: timeout) { continuation.resume(returning: $0) }
            }
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 2)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? 0
        finish(nil, code == -72008 ? "Local Network access is off for Madeira" : "browse error \(code)")
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard sender.port > 0, sender.port <= Int(UInt16.max) else { return }
        let ours = (sender.addresses ?? []).contains { data in
            RemotePairingPort.key(of: data).map(localAddresses.contains) ?? false
        }
        if ours {
            finish(UInt16(sender.port), "this device's service")
        } else {
            otherPorts.append(sender.port)
        }
    }

    private func finish(_ port: UInt16?, _ how: String) {
        guard !finished else { return }
        finished = true
        browser.stop()
        services.forEach { $0.stop() }
        let others = otherPorts.isEmpty ? "" : ", other devices on \(otherPorts.map(String.init).joined(separator: ","))"
        LogStore.shared.log(String(format: "[jit-port] %d (%@%@) in %.0f ms",
                                   Int(port ?? Self.fallback), port == nil ? "fallback: \(how)" : how,
                                   others, (CFAbsoluteTimeGetCurrent() - started) * 1000),
                            level: port == nil ? .error : .info)
        Self.running.removeAll { $0 === self }
        let chosen = port ?? Self.fallback
        MainActor.assumeIsolated { completion(chosen) }
    }

    /// This device's interface addresses (IPv4 and IPv6, loopback excluded) as raw bytes.
    private static func ownAddresses() -> Set<Data> {
        var result = Set<Data>()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr,
                  Int32(entry.pointee.ifa_flags) & IFF_LOOPBACK == 0,
                  let raw = key(of: address) else { continue }
            result.insert(raw)
        }
        return result
    }

    private static func key(of data: Data) -> Data? {
        guard data.count >= MemoryLayout<sockaddr>.size else { return nil }
        return data.withUnsafeBytes { bytes in
            bytes.baseAddress.flatMap { key(of: $0.assumingMemoryBound(to: sockaddr.self)) }
        }
    }

    private static func key(of address: UnsafePointer<sockaddr>) -> Data? {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                var raw = $0.pointee.sin_addr
                return Data(bytes: &raw, count: MemoryLayout<in_addr>.size)
            }
        case AF_INET6:
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                var raw = $0.pointee.sin6_addr
                var bytes = Data(bytes: &raw, count: MemoryLayout<in6_addr>.size)
                // getifaddrs embeds the interface index in a link-local address (fe80::/10,
                // bytes 2-3, KAME style); Bonjour's addresses carry it in sin6_scope_id.
                if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { bytes[2] = 0; bytes[3] = 0 }
                return bytes
            }
        default:
            return nil
        }
    }
}
