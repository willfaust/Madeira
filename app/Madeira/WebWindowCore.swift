// SPDX-License-Identifier: GPL-3.0-or-later
//
// [web-window] The parts of Madeira's own web window that need no UIKit, so that tests/host/check-web-window.py can
// run them on a computer against the real Windows side (build/webwindow/madeira_webview2.cpp): the wire format, the
// loopback server, file addresses, sizes, and the script that gives a page `window.chrome.webview`.
//
// PRIVACY: page addresses, messages, scripts, cookies and typed text go through here. Nothing here logs any of it.
// The only thing a log may hold is `WebPaths.logName`: "a web page", "a page of the program" or a host name.

import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: wire (build/webwindow/README.md)

struct WebFrame: Equatable {
    enum Op: UInt8 {
        case hello = 1, create, close, bounds, navigate, html, script, addScript, removeScript, post, go, setting, answer, cookies, focus
        case result = 65, navStart, navDone, state, message, newWindow, domLoaded, closeAsked, failed, commit
    }
    var op: Op
    var view: UInt32
    var id: UInt32 = 0
    var fields: [String] = []

    static let maxBody = 64 << 20

    func field(_ i: Int) -> String { i < fields.count ? fields[i] : "" }
    func on(_ i: Int) -> Bool { field(i) == "1" }

    private static func put(_ v: UInt32, _ d: inout Data) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    private static func read(_ d: [UInt8], _ at: Int) -> UInt32 {
        UInt32(d[at]) | UInt32(d[at + 1]) << 8 | UInt32(d[at + 2]) << 16 | UInt32(d[at + 3]) << 24
    }
    var packed: Data {
        var body = Data([op.rawValue])
        Self.put(view, &body)
        Self.put(id, &body)
        for f in fields {
            let bytes = Data(f.utf8)
            Self.put(UInt32(bytes.count), &body)
            body.append(bytes)
        }
        var out = Data()
        Self.put(UInt32(body.count), &out)
        out.append(body)
        return out
    }
    init(_ op: Op, view: UInt32, id: UInt32 = 0, _ fields: [String] = []) {
        self.op = op; self.view = view; self.id = id; self.fields = fields
    }
    /// The body of a frame (after its length). nil: malformed.
    init?(body b: [UInt8]) {
        guard b.count >= 9, let op = Op(rawValue: b[0]) else { return nil }
        self.op = op
        view = Self.read(b, 1)
        id = Self.read(b, 5)
        var at = 9
        while at < b.count {
            guard b.count - at >= 4 else { return nil }
            let n = Int(Self.read(b, at))
            at += 4
            guard n <= b.count - at else { return nil }
            fields.append(String(decoding: b[at ..< at + n], as: UTF8.self))
            at += n
        }
    }
}

// MARK: the loopback server

/// One program's connection. `send` may be called from any thread.
final class WebLink {
    let program: String          // "bambu-studio.exe"
    let folder: String           // its folder, "C:\Program Files\Bambu Studio"
    private let fd: Int32
    private let lock = NSLock()
    private var open = true

    fileprivate init(fd: Int32, program: String, folder: String) {
        self.fd = fd; self.program = program; self.folder = folder
    }
    func send(_ frame: WebFrame) {
        let data = frame.packed
        lock.lock(); defer { lock.unlock() }
        guard open else { return }
        if !WebServer.writeAll(fd, data) { open = false; shutdown(fd, Int32(SHUT_RDWR)) }
    }
    func end() {
        lock.lock(); defer { lock.unlock() }
        if open { open = false; shutdown(fd, Int32(SHUT_RDWR)) }
    }
}

/// Listens on 127.0.0.1 only, on a port the system picks, and talks only to a program that knows this session's key.
final class WebServer {
    private(set) var port: UInt16 = 0
    let key: String
    private var listener: Int32 = -1
    private let onLink: (WebLink) -> Void
    private let onFrame: (WebLink, WebFrame) -> Void
    private let onEnd: (WebLink) -> Void

    init(onLink: @escaping (WebLink) -> Void, onFrame: @escaping (WebLink, WebFrame) -> Void, onEnd: @escaping (WebLink) -> Void) {
        var random = SystemRandomNumberGenerator()
        key = (0 ..< 4).map { _ in String(format: "%016llx", random.next() as UInt64) }.joined()
        self.onLink = onLink; self.onFrame = onFrame; self.onEnd = onEnd
    }

    func start() -> Bool {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return false }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = 0
        a.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) } }
        guard bound == 0, listen(fd, 8) == 0 else { close(fd); return false }
        var b = sockaddr_in(), n = size
        _ = withUnsafeMutablePointer(to: &b) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) } }
        port = UInt16(bigEndian: b.sin_port)
        listener = fd
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR { continue }; return }
                guard let self else { close(c); return }
                Thread.detachNewThread { self.serve(c) }
            }
        }
        return true
    }
    func stop() {
        guard listener >= 0 else { return }
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
        listener = -1
    }

    private func serve(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        #if !canImport(Glibc)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        defer { close(fd) }
        // Nobody else on the device may use this: the first frame is small and holds the key, or the line is cut.
        guard let hello = Self.readFrame(fd, limit: 8192), hello.op == .hello, Self.same(hello.field(0), key) else { return }
        let link = WebLink(fd: fd, program: hello.field(1), folder: hello.field(2))
        onLink(link)
        while let frame = Self.readFrame(fd, limit: WebFrame.maxBody) { onFrame(link, frame) }
        link.end()
        onEnd(link)
    }
    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
    private static func readAll(_ fd: Int32, _ n: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: n), at = 0
        while at < n {
            let got = out.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + at, n - at, 0) }
            if got < 0 && errno == EINTR { continue }
            if got <= 0 { return nil }
            at += got
        }
        return out
    }
    private static func readFrame(_ fd: Int32, limit: Int) -> WebFrame? {
        guard let h = readAll(fd, 4) else { return nil }
        let n = Int(UInt32(h[0]) | UInt32(h[1]) << 8 | UInt32(h[2]) << 16 | UInt32(h[3]) << 24)
        guard n >= 9, n <= limit, let body = readAll(fd, n) else { return nil }
        return WebFrame(body: body)
    }
    fileprivate static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { p in
            var at = 0
            while at < p.count {
                #if canImport(Glibc)
                let n = Glibc.send(fd, p.baseAddress! + at, p.count - at, Int32(MSG_NOSIGNAL))
                #else
                let n = Darwin.send(fd, p.baseAddress! + at, p.count - at, 0)
                #endif
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                at += n
            }
            return true
        }
    }
}

// MARK: addresses

/// A program's own pages are files on its C: drive ("file:///C:/Program Files/App/web/index.html?lang=en"); WebKit
/// needs the file's real place in the app's container, and the program must see its own address again.
enum WebPaths {
    /// `address` as (file, the rest from "?" or "#"), when it is a file: address on a drive or a plain Windows path.
    static func windowsFile(_ address: String) -> (path: String, tail: String)? {
        guard address.lowercased().hasPrefix("file:") else { return nil }
        var s = String(address.dropFirst(5)), tail = ""
        if let cut = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { tail = String(s[cut...]); s = String(s[..<cut]) }
        s = s.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("/") { s.removeFirst() }
        s = s.removingPercentEncoding ?? s
        let c = Array(s.prefix(2))
        guard c.count == 2, c[0].isASCII, c[0].isLetter, c[1] == ":" || c[1] == "|" else { return nil }
        return (c[0].uppercased() + ":" + s.dropFirst(2), tail)
    }
    /// `path` ("C:/Program Files/x") below `drive` (the folder that is that drive), with each name matched the way
    /// Windows does (upper and lower case are the same). nil: no such file, or it leads out of the drive with "..".
    static func resolve(_ path: String, drive: URL) -> URL? {
        let fm = FileManager.default
        var at = drive, names: [String] = []
        for part in path.dropFirst(2).split(separator: "/").map(String.init) where part != "." {
            if part != ".." { names.append(part) } else if names.popLast() == nil { return nil }
        }
        for part in names {
            let exact = at.appendingPathComponent(part)
            if fm.fileExists(atPath: exact.path) { at = exact; continue }
            guard let list = try? fm.contentsOfDirectory(atPath: at.path),
                  let hit = list.first(where: { $0.compare(part, options: .caseInsensitive) == .orderedSame }) else { return nil }
            at = at.appendingPathComponent(hit)
        }
        return at
    }
    /// What the page may read: the program's own folder when the page is in it, else the page's folder.
    static func readable(page: URL, programFolder: URL?) -> URL {
        if let programFolder {
            let top = programFolder.standardizedFileURL.path
            if page.standardizedFileURL.path.hasPrefix(top + "/") { return programFolder }
        }
        return page.deletingLastPathComponent()
    }
    /// A file: address WebKit reports, as the program knows it. Anything else unchanged.
    static func toWindows(_ address: String, drives: [(letter: String, root: URL)]) -> String {
        guard address.hasPrefix("file://") else { return address }
        var s = String(address.dropFirst(7)), tail = ""
        if let cut = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { tail = String(s[cut...]); s = String(s[..<cut]) }
        let path = s.removingPercentEncoding ?? s
        for d in drives {
            for root in Set([d.root.standardizedFileURL.path, d.root.resolvingSymlinksInPath().path]) where path.hasPrefix(root + "/") {
                let rest = String(path.dropFirst(root.count))
                let allowed = CharacterSet.urlPathAllowed
                return "file:///" + d.letter + ":" + (rest.addingPercentEncoding(withAllowedCharacters: allowed) ?? rest) + tail
            }
        }
        return address
    }
    /// The only description of a page that may be logged. Never the path, the query or a file name: sign-in pages
    /// carry codes and tokens there.
    static func logName(_ address: String) -> String {
        let low = address.lowercased()
        if low.hasPrefix("file:") { return "a page of the program" }
        if low.hasPrefix("http://") || low.hasPrefix("https://"), let host = URLComponents(string: address)?.host, !host.isEmpty { return host }
        return "a web page"
    }
}

// MARK: sizes

/// Where the program put its page, in the guest's pixels.
struct WebPlace: Equatable {
    var rect = CGRect.zero       // the whole page
    var seen = CGRect.zero       // the part its parents leave visible
    var shown = false
    var zoom = 1.0
    var holes: [CGRect] = []     // windows that lie over it

    init() {}
    init?(_ fields: [String]) {
        guard fields.count >= 4, let r = Self.rect(fields[0]), let s = Self.rect(fields[1]), let z = Double(fields[3]) else { return nil }
        rect = r; seen = s
        shown = fields[2] == "1" && r.width > 0 && r.height > 0 && s.width > 0 && s.height > 0
        zoom = min(max(z / 1000, 0.25), 5)
        holes = fields.dropFirst(4).compactMap(Self.rect)
    }
    private static func rect(_ s: String) -> CGRect? {
        let n = s.split(separator: ",").compactMap { Int($0) }
        guard n.count == 4, n[2] >= 0, n[3] >= 0 else { return nil }
        return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    }
    /// (hunt-desktop-windows) The same area as `rects`, in pieces that do not overlap: an even-odd mask fills an area that
    /// two windows cover (a dialog and its open list) again.
    static func disjoint(_ rects: [CGRect]) -> [CGRect] {
        var out: [CGRect] = []
        for r in rects {
            var parts = [r]
            for o in out {
                parts = parts.flatMap { (p: CGRect) -> [CGRect] in
                    let x0 = max(p.minX, o.minX), x1 = min(p.maxX, o.maxX), y0 = max(p.minY, o.minY), y1 = min(p.maxY, o.maxY)
                    guard x0 < x1, y0 < y1 else { return [p] }
                    return [CGRect(x: p.minX, y: p.minY, width: p.width, height: y0 - p.minY),
                            CGRect(x: p.minX, y: y1, width: p.width, height: p.maxY - y1),
                            CGRect(x: p.minX, y: y0, width: x0 - p.minX, height: y1 - y0),
                            CGRect(x: x1, y: y0, width: p.maxX - x1, height: y1 - y0)].filter { $0.width > 0 && $0.height > 0 }
                }
            }
            out += parts
        }
        return out
    }
    /// `r` (guest pixels) in points, where the guest's `screen` rectangle is shown in `area`.
    static func points(_ r: CGRect, screen: CGRect, area: CGRect) -> CGRect {
        guard screen.width > 0, screen.height > 0 else { return .zero }
        let x = area.width / screen.width, y = area.height / screen.height
        return CGRect(x: area.minX + (r.minX - screen.minX) * x, y: area.minY + (r.minY - screen.minY) * y, width: r.width * x, height: r.height * y)
    }
}

// MARK: scripts

enum WebScript {
    static let handler = "madeiraWebWindow"

    /// `window.chrome.webview` as WebView2 pages know it. Runs before any script of the page, in the main frame:
    /// WebView2 gives a program the messages of inner frames only through an interface this does not have.
    static let bridge = """
    (function () {
      'use strict';
      if (window.chrome && window.chrome.webview) { return; }
      var port = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(handler);
      if (!port) { return; }
      var post = port.postMessage.bind(port), text = JSON.stringify, read = JSON.parse;
      var target = new EventTarget(), own = null;
      var webview = {
        postMessage: function (m) {
          var j = text(m);
          if (j === undefined) { throw new TypeError('The message cannot be sent'); }
          post({ json: j, text: typeof m === 'string' ? m : null });
        },
        addEventListener: function (t, f, o) { target.addEventListener(t, f, o); },
        removeEventListener: function (t, f, o) { target.removeEventListener(t, f, o); },
        dispatchEvent: function (e) { return target.dispatchEvent(e); },
        get onmessage() { return own; },
        set onmessage(f) {
          if (own) { target.removeEventListener('message', own); }
          own = typeof f === 'function' ? f : null;
          if (own) { target.addEventListener('message', own); }
        }
      };
      var chrome = window.chrome || {};
      chrome.webview = webview;
      if (!window.chrome) { Object.defineProperty(window, 'chrome', { value: chrome, configurable: true, writable: true }); }
      Object.defineProperty(window, '__madeiraWebWindowGive', { value: function (j) {
        target.dispatchEvent(new MessageEvent('message', { data: read(j), source: null }));
      } });
      window.close = function () { post({ close: true }); };
    })();
    """

    /// A page made for a computer's window has no viewport line, and an iPhone would lay it out 980 points wide.
    static let viewport = """
    (function () {
      if (document.querySelector('meta[name=viewport]') || !document.head) { return; }
      var m = document.createElement('meta');
      m.name = 'viewport';
      m.content = 'width=device-width, initial-scale=1, maximum-scale=1';
      document.head.appendChild(m);
    })();
    """

    static let domLoaded = "document.addEventListener('DOMContentLoaded', function () { window.webkit.messageHandlers.\(handler).postMessage({ dom: true }); });"

    /// The script that gives the page a message from the program. `json` is checked first: it is put into a script.
    static func give(json: String) -> String? {
        guard let d = json.data(using: .utf8), (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) != nil else { return nil }
        return "window.__madeiraWebWindowGive && window.__madeiraWebWindowGive(" + quote(json) + ");"
    }
    static func quote(_ s: String) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed])) ?? Data("\"\"".utf8)
        return String(decoding: d, as: UTF8.self)
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
    /// What evaluateJavaScript answered, as the JSON text ExecuteScript gives a program ("null" for nothing).
    static func json(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "null" }
        if let date = value as? Date {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return quote(f.string(from: date))
        }
        if let n = value as? NSNumber, !n.doubleValue.isFinite { return "null" }
        if value is String || value is NSNumber || JSONSerialization.isValidJSONObject(value) {
            if let d = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]) {
                return String(decoding: d, as: UTF8.self)
            }
        }
        return "null"
    }
}

// MARK: errors

enum WebError {
    /// An NSURLError code as WebView2's COREWEBVIEW2_WEB_ERROR_STATUS.
    static func status(_ code: Int) -> Int {
        switch code {
        case -999: return 14                    // OPERATION_CANCELED
        case -1001: return 7                    // TIMEOUT
        case -1003, -1006: return 13            // HOST_NAME_NOT_RESOLVED
        case -1004: return 12                   // CANNOT_CONNECT
        case -1005: return 10                   // CONNECTION_RESET
        case -1009, -1018, -1020: return 11     // DISCONNECTED
        case -1007, -1010: return 15            // REDIRECT_FAILED
        case -1011: return 8                    // ERROR_HTTP_INVALID_SERVER_RESPONSE
        case -1201: return 2                    // CERTIFICATE_EXPIRED
        case -1202: return 1                    // CERTIFICATE_COMMON_NAME_IS_INCORRECT
        case -1200, -1203, -1204: return 5      // CERTIFICATE_IS_INVALID
        case -1205, -1206: return 3             // CLIENT_CERTIFICATE_CONTAINS_ERRORS
        default: return 0                       // UNKNOWN
        }
    }
}

// MARK: cookies

enum WebCookies {
    private static func bare(_ d: String) -> String { (d.hasPrefix(".") ? String(d.dropFirst()) : d).lowercased() }
    static func same(_ a: String, _ b: String) -> Bool { bare(a) == bare(b) }
    /// Would a browser send this cookie to `url`?
    static func goes(domain: String, path: String, secure: Bool, to url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let d = bare(domain)
        guard host == d || (domain.hasPrefix(".") && host.hasSuffix("." + d)) else { return false }
        if secure && url.scheme?.lowercased() != "https" { return false }
        let p = url.path.isEmpty ? "/" : url.path
        return path.isEmpty || path == "/" || p == path || p.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }
}
