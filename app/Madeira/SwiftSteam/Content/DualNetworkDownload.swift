import Foundation
import Network

/// Fetches one URL over a chosen interface (Wi-Fi or cellular) with Network.framework,
/// so depot chunks can be split across both links. URLSession cannot pin an interface.
/// OFF by default (uses cellular data): Settings key "dualNetworkDownload" or env MADEIRA_DUAL_NETWORK_DOWNLOAD=1.
enum DualNetworkDownload {
    static var enabled: Bool {
        if UserDefaults.standard.bool(forKey: "dualNetworkDownload") { return true }
        return ProcessInfo.processInfo.environment["MADEIRA_DUAL_NETWORK_DOWNLOAD"] == "1"
    }

    /// A depot chunk is at most a few MB; anything larger is not a chunk.
    private static let maxBody = 32 * 1024 * 1024
    /// A connection that delivers nothing for this long is cancelled (the caller then falls back).
    private static let stallSeconds = 20.0

    private final class Stats: @unchecked Sendable {
        let lock = NSLock()
        var inflight: [NWInterface.InterfaceType: Int] = [.wifi: 0, .cellular: 0]
        var speed: [NWInterface.InterfaceType: Double] = [.wifi: 1, .cellular: 1] // bytes/s EMA
        var cellularFailures = 0
        // Log counters (env.MADEIRA_DUAL_NETWORK_LOG = 0 turns the lines off).
        var chunks: [NWInterface.InterfaceType: Int] = [.wifi: 0, .cellular: 0]
        var bytes: [NWInterface.InterfaceType: Int] = [.wifi: 0, .cellular: 0]
        var failures: [NWInterface.InterfaceType: Int] = [.wifi: 0, .cellular: 0]
        var lastLog = Date.distantPast
        var firstFailure: [NWInterface.InterfaceType: String] = [:]
        // rev 3: requests sent on a reused keep-alive connection vs on a new one (new = TCP+TLS handshake).
        var reused = 0, fresh = 0
    }
    private static var logOn: Bool { MadeiraConfig.flag("MADEIRA_DUAL_NETWORK_LOG", fallback: true) }
    /// Error text without the URL (a CDN URL can carry a token): URLError code, NWError text, or the type only.
    private static func brief(_ e: Error) -> String {
        if let u = e as? URLError { return "URLError \(u.code.rawValue)" }
        if let n = e as? NWError { return "NWError \(n)" }
        return String(describing: type(of: e))
    }
    private static func name(_ l: NWInterface.InterfaceType) -> String { l == .cellular ? "cellular" : "wifi" }
    /// One line at most every 10 s: chunks, MB and failures per link, so a log shows whether the second link carries data.
    private static func noteLog(force: Bool = false) {
        guard logOn else { return }
        stats.lock.lock()
        let now = Date()
        guard force || now.timeIntervalSince(stats.lastLog) >= 10 else { stats.lock.unlock(); return }
        stats.lastLog = now
        let w = stats.chunks[.wifi]!, c = stats.chunks[.cellular]!
        let line = "[dual-net] wifi chunks=\(w) mb=\(stats.bytes[.wifi]! / 1_048_576) fail=\(stats.failures[.wifi]!) | cellular chunks=\(c) mb=\(stats.bytes[.cellular]! / 1_048_576) fail=\(stats.failures[.cellular]!)"
            + " | conns reused=\(stats.reused) new=\(stats.fresh)"
            + (stats.cellularFailures >= 5 ? " | cellular given up after 5 failures" : "")
            + (stats.firstFailure.isEmpty ? "" : " | first failure: " + stats.firstFailure.map { "\(name($0.key)) \($0.value)" }.sorted().joined(separator: "; "))
        stats.lock.unlock()
        SteamLog.event(line)
    }
    private static let stats = Stats()

    /// Picks the link with the lowest (inflight+1)/speed, so the faster link gets more chunks.
    private static func pick() -> NWInterface.InterfaceType {
        stats.lock.lock(); defer { stats.lock.unlock() }
        if stats.cellularFailures >= 5 { return .wifi }   // cellular unusable: stop trying
        let w = Double(stats.inflight[.wifi]! + 1) / stats.speed[.wifi]!
        let c = Double(stats.inflight[.cellular]! + 1) / stats.speed[.cellular]!
        return w <= c ? .wifi : .cellular
    }

    /// Throws on any problem; the caller falls back to the normal URLSession path.
    static func fetch(_ url: URL) async throws -> Data {
        let link = pick()
        stats.lock.lock(); stats.inflight[link]! += 1; stats.lock.unlock()
        let start = Date()
        defer { stats.lock.lock(); stats.inflight[link]! -= 1; stats.lock.unlock() }
        do {
            let data = try await get(url, over: link)
            let rate = Double(data.count) / max(0.05, Date().timeIntervalSince(start))
            stats.lock.lock(); stats.speed[link] = stats.speed[link]! * 0.8 + rate * 0.2
            stats.chunks[link]! += 1; stats.bytes[link]! += data.count; stats.lock.unlock()
            noteLog()
            return data
        } catch {
            stats.lock.lock()
            if link == .cellular { stats.cellularFailures += 1 }
            stats.failures[link]! += 1
            let firstForLink = stats.failures[link]! == 1
            if stats.firstFailure[link] == nil { stats.firstFailure[link] = brief(error) }
            stats.lock.unlock()
            noteLog(force: firstForLink)
            throw error
        }
    }

    // MARK: - Connection reuse (rev 3)
    // Rev 2 opened a new TCP+TLS connection for every ~80 KB chunk; the log showed ~2.8 MB/s total.
    // Idle keep-alive connections are now kept per link+host and reused.
    private final class Pooled { let conn: NWConnection; var idleSince = Date(); init(_ c: NWConnection) { conn = c } }
    private static let poolLock = NSLock()
    private static var pool: [String: [Pooled]] = [:]
    private static let idleSeconds = 20.0, maxIdlePerKey = 8

    private static func take(_ key: String) -> Pooled? {
        poolLock.lock(); defer { poolLock.unlock() }
        while var list = pool[key], let p = list.popLast() {
            pool[key] = list
            if Date().timeIntervalSince(p.idleSince) < idleSeconds, case .ready = p.conn.state { return p }
            p.conn.cancel()
        }
        return nil
    }
    private static func give(_ key: String, _ p: Pooled) {
        poolLock.lock(); defer { poolLock.unlock() }
        var list = pool[key] ?? []
        if list.count >= maxIdlePerKey { p.conn.cancel(); return }
        p.idleSince = Date(); list.append(p); pool[key] = list
    }

    private static func connect(_ host: String, _ port: NWEndpoint.Port, tls: Bool, link: NWInterface.InterfaceType) async throws -> NWConnection {
        let params = tls ? NWParameters(tls: .init(), tcp: .init()) : NWParameters.tcp
        params.requiredInterfaceType = link
        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                var done = false
                let connectGuard = DispatchWorkItem { conn.cancel() }
                conn.stateUpdateHandler = { s in
                    guard !done else { return }
                    if case .preparing = s {} else if case .setup = s {} else { connectGuard.cancel() }
                    switch s {
                    case .ready: done = true; c.resume()
                    case .failed(let e): done = true; c.resume(throwing: e)
                    case .waiting(let e): done = true; c.resume(throwing: e) // e.g. no cellular route
                    case .cancelled: done = true; c.resume(throwing: URLError(.cancelled))
                    default: break
                    }
                }
                conn.start(queue: .global(qos: .userInitiated))
                DispatchQueue.global().asyncAfter(deadline: .now() + stallSeconds, execute: connectGuard)
            }
        } catch { conn.cancel(); throw error }
        return conn
    }

    private static func get(_ url: URL, over link: NWInterface.InterfaceType) async throws -> Data {
        guard let host = url.host else { throw URLError(.badURL) }
        let tls = url.scheme == "https"
        let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? (tls ? 443 : 80)))!
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        var path = comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath
        if let q = comps.percentEncodedQuery { path += "?" + q }
        let key = "\(link)|\(tls)|\(host)|\(port)"
        let req = Data("GET \(path) HTTP/1.1\r\nHost: \(host)\r\nConnection: keep-alive\r\nAccept: */*\r\n\r\n".utf8)
        // A reused connection may have been closed by the server while idle: retry once on a fresh one.
        if let reused = take(key) {
            if let data = try? await exchange(reused.conn, req, key: key) {
                stats.lock.lock(); stats.reused += 1; stats.lock.unlock()
                return data
            }
            reused.conn.cancel()
        }
        let conn = try await connect(host, port, tls: tls, link: link)
        stats.lock.lock(); stats.fresh += 1; stats.lock.unlock()
        return try await exchange(conn, req, key: key)
    }

    /// One request/response on `conn`. The connection goes back to the pool only after a clean,
    /// fully read Content-Length response with no "Connection: close" and no extra bytes.
    private static func exchange(_ conn: NWConnection, _ req: Data, key: String) async throws -> Data {
        do {
            try await send(conn, req)
            var buf = Data()
            var bodyStart: Int?
            var length = -1
            var close = false
            while true {
                let (chunk, eof) = try await receive(conn)
                buf.append(chunk)
                if bodyStart == nil, let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                    let lines = head.components(separatedBy: "\r\n")
                    let status = Int(lines[0].split(separator: " ").dropFirst().first ?? "") ?? 0
                    guard (200...299).contains(status) else { throw SteamError.contentHTTP(status) }
                    if lines.contains(where: { $0.lowercased().hasPrefix("transfer-encoding") }) { throw URLError(.cannotParseResponse) }
                    close = lines.contains(where: { $0.lowercased().hasPrefix("connection:") && $0.lowercased().contains("close") })
                    for l in lines where l.lowercased().hasPrefix("content-length:") {
                        let value = l.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        length = Int(value) ?? -1
                    }
                    guard length >= 0, length <= maxBody else { throw URLError(.dataLengthExceedsMaximum) }
                    bodyStart = r.upperBound
                }
                if buf.count > maxBody + 16 * 1024 { throw URLError(.dataLengthExceedsMaximum) }
                if let s = bodyStart, length >= 0, buf.count - s >= length {
                    let body = buf.subdata(in: s..<(s + length))
                    if !close, buf.count - s == length { give(key, Pooled(conn)) } else { conn.cancel() }
                    return body
                }
                if eof { throw URLError(.networkConnectionLost) }
            }
        } catch { conn.cancel(); throw error }
    }

    private static func send(_ c: NWConnection, _ d: Data) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: d, completion: .contentProcessed { e in e == nil ? k.resume() : k.resume(throwing: e!) })
        }
    }
    private static func receive(_ c: NWConnection) async throws -> (Data, Bool) {
        try await withCheckedThrowingContinuation { k in
            // Stall guard: cancelling makes the pending receive complete with an error.
            let guardItem = DispatchWorkItem { c.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + stallSeconds, execute: guardItem)
            c.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, e in
                guardItem.cancel()
                if let e { k.resume(throwing: e) } else { k.resume(returning: (data ?? Data(), isComplete && (data ?? Data()).isEmpty)) }
            }
        }
    }
}
