import Foundation
import Network

/// The engine's page is served from http://127.0.0.1 (loopback only): a secure
/// context that can be cross-origin isolated, which shared memory needs, where
/// a page loaded from a file or a custom scheme isn't. HTTP/1.1, keep-alive,
/// Content-Length bodies: what the page's own requests use.
final class PageServer {
    struct Response { var status = 200, type = "text/plain", data = Data() }
    typealias Handler = (_ method: String, _ path: String, _ query: [String: String], _ body: Data?) -> Response

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "madeira.page-server", attributes: .concurrent)
    private let handler: Handler

    /// One port always: the origin, and what the page keeps for it, stay the same across launches.
    static let port: UInt16 = 47120

    init(handler: @escaping Handler) { self.handler = handler }

    private func makeListener() throws -> NWListener {
        let p = NWParameters.tcp
        p.requiredInterfaceType = .loopback
        p.allowLocalEndpointReuse = true
        return try NWListener(using: p, on: NWEndpoint.Port(rawValue: Self.port)!)
    }
    /// Listens; again after iOS took the socket back, as it may while the app
    /// is suspended (the page's requests that fail meanwhile are sent again).
    func start(ready: @escaping (Bool) -> Void) {
        listener?.cancel()
        guard let l = try? makeListener() else { ready(false); return }
        listener = l
        var told = false
        l.stateUpdateHandler = { state in
            switch state {
            case .ready where !told: told = true; ready(true)
            case .failed where !told: told = true; ready(false)
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            PageConnection(c, self.handler).start()
        }
        l.start(queue: queue)
    }
    func stop() { listener?.cancel(); listener = nil }
}

private final class PageConnection {
    private let conn: NWConnection, handler: PageServer.Handler, queue = DispatchQueue(label: "madeira.page-connection")
    private var buf = Data(), keep: PageConnection?

    init(_ conn: NWConnection, _ handler: @escaping PageServer.Handler) { self.conn = conn; self.handler = handler }
    func start() {
        keep = self
        conn.start(queue: queue)
        receive()
    }
    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.buf.append(data); self.process() }
            if done || error != nil { self.conn.cancel(); self.keep = nil; return }
            self.receive()
        }
    }
    private func process() {
        while let r = buf.range(of: Data("\r\n\r\n".utf8)) {
            let lines = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let parts = lines[0].split(separator: " ")
            guard parts.count >= 2 else { conn.cancel(); return }
            let length = lines.dropFirst().first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            guard buf.distance(from: r.upperBound, to: buf.endIndex) >= length else { return }
            let end = buf.index(r.upperBound, offsetBy: length), body = buf.subdata(in: r.upperBound..<end)
            buf = buf.subdata(in: end..<buf.endIndex)
            let url = URLComponents(string: String(parts[1]))
            var query: [String: String] = [:]
            url?.queryItems?.forEach { query[$0.name] = $0.value ?? "" }
            let res = handler(String(parts[0]), url?.path ?? "/", query, parts[0] == "POST" ? body : nil)
            // (cross-origin isolated, and never cached: the app's files are as near)
            var out = Data("""
                HTTP/1.1 \(res.status) \(res.status == 200 ? "OK" : "Error")\r
                Content-Type: \(res.type)\r
                Content-Length: \(res.data.count)\r
                Cross-Origin-Opener-Policy: same-origin\r
                Cross-Origin-Embedder-Policy: require-corp\r
                Cross-Origin-Resource-Policy: same-origin\r
                Cache-Control: no-store\r
                \r\n
                """.utf8)
            out.append(res.data)
            conn.send(content: out, completion: .contentProcessed { _ in })
        }
    }
}
