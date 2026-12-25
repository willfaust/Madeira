import Foundation
import UIKit
import WebKit

/// A Windows session: a program, its Wine, and the engine that runs them as
/// WebAssembly in a web view (docs/WEB_ENGINE.md). The app prepares one
/// (`prepare`: the prefix, the files the guest sees, the page's server), then
/// starts it with what the environment says (`start`: MADEIRA_EXE and the
/// rest), and polls how it goes. When the program ends, so does its session;
/// the next one can start in the same run of the app.
final class WineSession: NSObject, WKNavigationDelegate {
    static let shared = WineSession()

    private enum State { case none, preparing, ready, running, ending }
    private let lock = NSLock()
    private var state = State.none
    private var launch: Launch?
    private var webView: WKWebView?
    private var server: PageServer?
    private var watching = false
    private var prefix = ""

    // What the last session's program ended with, until the next begins.
    private var exitCode: Int32 = 0
    private var crashStatus: UInt32?
    private var failure: String?
    private var steamRequest: UInt32?

    // The session's Windows programs.
    private struct Program { let pid: Int, path: String, started: Date }
    private var programs: [Int: Program] = [:]
    private var mainPid: Int?, mainEnded = false

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    var isServing: Bool { locked { state != .none } }
    var isReady: Bool { locked { state == .ready || state == .running } }
    var isRunning: Bool { locked { state == .running } }
    var lastExitCode: Int32 { locked { exitCode } }
    var lastCrashStatus: UInt32? { locked { crashStatus } }
    var requestedSteamApp: UInt32? { locked { steamRequest } }
    /// Why the session ended, in words, when it wasn't the program's doing.
    var lastFailure: String? { locked { failure } }
    func forgetExit() { locked { exitCode = 0; crashStatus = nil; steamRequest = nil; failure = nil } }
    /// A game in the session asked Steam to start another (steam://run/<App ID>).
    private func steamAppRequested(_ id: UInt32) {
        engineLog("[engine] a game asks Steam to start app \(id): the app does, after this session")
        locked { steamRequest = id }
    }

    // MARK: - Starting

    /// The prefix, the guest's files and the page's server. Off the main thread.
    func prepare(prefix: String) -> Bool {
        guard locked({ () -> Bool in guard state == .none else { return false }; state = .preparing; return true }) else { return false }
        self.prefix = prefix
        // (madeira.cfg and frame captures, for Direct3D's side in the app)
        setenv("MADEIRA_DOCS_DIR", FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path, 1)
        madeira_seed_prefix_if_needed(prefix)
        guard mountFiles() else { locked { state = .none }; return false }
        madeira_ui_reset()
        if server != nil { locked { state = .ready }; return true }
        let s = PageServer { [weak self] in self?.answer($0, $1, $2, $3) ?? .init(status: 503) }
        server = s
        s.start { [weak self] up in
            guard let self else { return }
            if !up { engineLog("[engine] the page's server didn't start"); self.server = nil }
            self.locked { self.state = up ? .ready : .none }
        }
        if !watching {
            watching = true
            NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
                self?.server?.start { up in if !up { engineLog("[engine] the page's server didn't come back") } }
            }
        }
        return true
    }

    /// The guest's file system (fs/host_fs.h): the prefix over the app's own
    /// Windows files, Wine and its libraries, and folders outside the prefix
    /// its drive letters lead to.
    private func mountFiles() -> Bool {
        guard let guest = Bundle.main.resourceURL?.appendingPathComponent("Guest"),
              FileManager.default.fileExists(atPath: guest.appendingPathComponent("id").path) else {
            engineLog("[engine] this build has no Guest folder (engine/guest/stage-root.py)")
            return false
        }
        madeira_fs_reset()
        let root = guest.appendingPathComponent("root").path
        madeira_fs_mount("/", nil, root, nil)
        madeira_fs_mount("/home/user/.wine", prefix, guest.appendingPathComponent("prefix").path, root)
        for zones in ["/var/db/timezone/zoneinfo", "/usr/share/zoneinfo"] where FileManager.default.fileExists(atPath: zones) {
            madeira_fs_mount("/usr/share/zoneinfo", nil, zones, nil)
            break
        }
        // (links in the prefix name folders by their place on this device: the
        // drives' in dosdevices, Wine Mono's in the app or downloaded)
        let fm = FileManager.default
        var folders = Set([Bundle.main.bundleURL.path, fm.urls(for: .documentDirectory, in: .userDomainMask)[0].path,
                           fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path])
        let drives = prefix + "/dosdevices"
        for name in (try? fm.contentsOfDirectory(atPath: drives)) ?? [] {
            if let to = try? fm.destinationOfSymbolicLink(atPath: drives + "/" + name), to.hasPrefix("/"), to != "/" { folders.insert(to) }
        }
        for f in folders { madeira_fs_mount(f, f, nil, nil) }
        return true
    }

    /// Runs what the environment names. The interface hears of it by polling.
    func start() -> Bool {
        guard locked({ state == .ready }) else { return false }
        guard let l = Launch(prefix: prefix) else {
            locked { crashStatus = 0xC000000D; exitCode = Int32(bitPattern: 0xC000000D) } // (STATUS_INVALID_PARAMETER)
            teardown()
            return false
        }
        locked { launch = l; programs = [:]; mainPid = nil; mainEnded = false; exitCode = 0; crashStatus = nil; steamRequest = nil; failure = nil; state = .running }
        engineLog("[engine] starting \(l.program) in \(l.cwd)")
        net_loopback_alias("10.0.2.2")
        winios_session_reset() // (the compositor for this kind of session: a desktop, or a game's picture)
        DispatchQueue.main.async { self.openPage() }
        return true
    }

    private func openPage() {
        let cfg = WKWebViewConfiguration()
        cfg.preferences.inactiveSchedulingPolicy = .none
        // (in the window, or WebKit slows it down; under the interface, as it shows nothing)
        let v = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: cfg)
        v.navigationDelegate = self
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        v.accessibilityElementsHidden = true
        #if DEBUG
        v.isInspectable = true
        #endif
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.isKeyWindow }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first
        window?.insertSubview(v, at: 0)
        webView = v
        v.load(URLRequest(url: URL(string: "http://127.0.0.1:\(PageServer.port)/engine.html")!))
    }

    // MARK: - Ending

    /// Ends the session: the wineserver saves the registry first.
    func stop() {
        guard locked({ () -> Bool in guard state == .running else { return false }; state = .ending; return true }) else { return }
        DispatchQueue.main.async {
            self.webView?.evaluateJavaScript("self.madeiraStop && madeiraStop()")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if self.locked({ self.state == .ending }) { self.teardown() } }
        }
    }

    private func teardown() {
        locked { state = .ending }
        let close = {
            self.webView?.stopLoading()
            self.webView?.navigationDelegate = nil
            self.webView?.removeFromSuperview()
            self.webView = nil // (its process ends, and with it every thread of the guest)
            Channels.shared.reset()
            DispatchQueue.global().async {
                Translator.shared.reset()
                madeira_audio_reset()
                Launch.clearEnvironment()
                self.locked { self.state = .none; self.launch = nil }
                engineLog("[engine] the session ended")
            }
        }
        if Thread.isMainThread { close() } else { DispatchQueue.main.async(execute: close) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard locked({ state == .running || state == .ending }) else { return }
        // (iOS ends the web view's process at 2 GB on an iPhone, by far the likeliest reason)
        engineLog("[engine] iOS ended the web view's process: most likely the game needed more memory than it may have")
        locked {
            crashStatus = 0xC0000017 // (STATUS_NO_MEMORY)
            exitCode = Int32(bitPattern: 0xC0000017)
            failure = "iOS closed the game: most likely it needed more memory than one may have here."
        }
        teardown()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        engineLog("[engine] the page didn't load: \(error.localizedDescription)")
        teardown()
    }

    /// A Windows program started or ended (kernel.js `processes`).
    private func program(_ e: [String: Any]) {
        guard let pid = e["pid"] as? Int, let raw = e["path"] as? String else { return }
        let path = raw.hasPrefix("\\??\\") ? String(raw.dropFirst(4)) : raw
        if e["what"] as? String == "start" {
            engineLog("[engine] \(path) started (process \(pid))")
            locked {
                programs[pid] = Program(pid: pid, path: path, started: Date())
                if mainPid == nil, let l = launch, l.isMain(path) { mainPid = pid }
            }
            return
        }
        let status = UInt32(truncatingIfNeeded: e["status"] as? Int ?? 0), signal = e["signal"] as? Int ?? 0
        engineLog("[engine] \(path) ended: 0x\(String(status, radix: 16))\(signal != 0 ? ", signal \(signal)" : "")")
        if status == 0, signal == 0, path.lowercased().hasSuffix("\\wineboot.exe") { madeira_prefix_was_set_up(prefix) }
        let over = locked { () -> Bool in
            programs[pid] = nil
            if pid == mainPid && !mainEnded {
                mainEnded = true
                exitCode = Int32(bitPattern: signal != 0 ? 0xC0000005 : status)
                if signal != 0 { crashStatus = 0xC0000005 } else if status >> 30 == 3 { crashStatus = status }
            }
            // A launcher that started the game and left doesn't end the session:
            // it goes on while a program that isn't Windows' own runs.
            guard mainEnded, let l = launch else { return false }
            return !l.waitsForChildren || !programs.values.contains { !Launch.isHelper($0.path) }
        }
        // (a moment for a program that is just starting)
        if over {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
                let still = locked { launch?.waitsForChildren == true && programs.values.contains { !Launch.isHelper($0.path) } }
                if !still { stop() }
            }
        }
    }

    // MARK: - What the page asks

    private func answer(_ method: String, _ path: String, _ query: [String: String], _ body: Data?) -> PageServer.Response {
        if path == "/session" {
            guard let l = locked({ launch }), let d = l.json() else { return .init(status: 503) }
            return .init(type: "application/json", data: d)
        }
        if path == "/event" {
            guard let body, let e = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return .init(status: 400) }
            event(e)
            return .init()
        }
        if path == "/net/wait" { // (the network's events, held open until there are some: net_web.js)
            var out = Data(count: 1 << 14)
            let n = out.withUnsafeMutableBytes { o in (body ?? Data()).withUnsafeBytes { net_wait($0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count), o.bindMemory(to: UInt8.self).baseAddress, UInt32(o.count)) } }
            if n < 0 { return .init(status: n == -125 ? 410 : 500) }
            return .init(type: "application/octet-stream", data: out.prefix(Int(n)))
        }
        if path == "/log" {
            if let body { FileHandle.standardError.write(body) }
            return .init()
        }
        if path == "/chan/attach" {
            if let e = Channels.shared.attach(kind: query["kind"] ?? "", magic: query["magic"] ?? "") { return .init(status: 500, data: Data(e.utf8)) }
            return .init()
        }
        if path.hasPrefix("/xlat/") {
            guard let d = Translator.shared.handle(path: path, query: query, body: body) else { return .init(status: 500) }
            return .init(type: "application/octet-stream", data: d)
        }
        // The page's own files (engine/kernel, bundled as Engine).
        let name = String(path.drop { $0 == "/" })
        guard method == "GET", !name.isEmpty, !name.contains(".."), let base = Bundle.main.resourceURL,
              let d = try? Data(contentsOf: base.appendingPathComponent("Engine").appendingPathComponent(name)) else { return .init(status: 404) }
        let type = name.hasSuffix(".html") ? "text/html; charset=utf-8" : name.hasSuffix(".js") ? "text/javascript; charset=utf-8" : "application/octet-stream"
        return .init(type: type, data: d)
    }

    private func event(_ e: [String: Any]) {
        switch e["event"] as? String {
        case "up": engineLog("[engine] the guest kernel is up")
        case "process" where e["what"] as? String == "steam":
            if let id = (e["app"] as? Int).flatMap({ UInt32(exactly: $0) }) { steamAppRequested(id) }
        case "process": program(e)
        case "busy": if let tids = e["tids"] as? [Int], let l = locked({ launch }) { l.remember(busy: tids) }
        case "end":
            engineLog("[engine] Wine ended with \(e["code"] as? Int ?? 0)")
            if e["why"] as? String == "unsupported" {
                locked { failure = "This version of iOS can't run Madeira's engine: its WebKit lacks WebAssembly features the engine needs. Update iOS and try again." }
            }
            if locked({ state == .running || state == .ending }) { teardown() }
        default: break
        }
    }
}

/// Windows files the app ships (Guest: guest/stage-root.py).
enum GuestFiles {
    private static func at(_ path: String) -> URL? {
        guard let u = Bundle.main.resourceURL?.appendingPathComponent("Guest/" + path), FileManager.default.fileExists(atPath: u.path) else { return nil }
        return u
    }
    /// One of Madeira's own programs, which every prefix has in C:\\windows\\system32.
    static func program(_ name: String) -> URL? { at("prefix/drive_c/windows/system32/" + name) }
    /// One of Wine's.
    static func wine(_ name: String, bits: Int = 64) -> URL? { at("root/opt/wine/lib/wine/" + (bits == 32 ? "i386" : "x86_64") + "-windows/" + name) }
}

/// A line in the session's log (Documents/madeira-log.txt, through stderr).
func engineLog(_ s: String) {
    var now = time(nil), t = tm()
    localtime_r(&now, &t)
    fputs(String(format: "[%02d:%02d:%02d] ", t.tm_hour, t.tm_min, t.tm_sec) + s + "\n", stderr)
}
