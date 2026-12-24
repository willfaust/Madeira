// (log-outbox, Dec 10 2026, the maintainer: "i want every log"). Every log the app would send (crash reports, Get Help reports,
// Get Help zips, the auto-sent logs after a crash) goes through this outbox to the server's POST /logs, which has no
// limits and no Sentry. A log is saved on disk FIRST, uploaded by a background URLSession (it keeps going after Madeira
// is closed), and deleted only when the server answers {"ok":true} (the bytes are in R2). Anything else keeps it and
// tries again later (30 s, 2 min, 10 min, 1 h, 6 h, then every 6 h) and at every launch, network change and every 5 min.
// Nothing expires by age; the only cap is 2 GB on disk (oldest dropped, logged). On in test builds, off in public ones; env.MADEIRA_LOG_OUTBOX = 0 / 1 decides
// (when off, the old routes alone run, as before).
import Foundation
import Network
import SwiftUI
import UIKit

final class LogOutbox: NSObject, ObservableObject, URLSessionDataDelegate {
    static let shared = LogOutbox()
    // (log-every-run, Dec 18 2026, the maintainer: "we need to get more logging") ON in every build, public too.
    // Was: off unless a test build set it, so public players sent no full logs at all. Off: env.MADEIRA_LOG_OUTBOX = 0.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_LOG_OUTBOX", fallback: true) }
    /// (log-outbox-missing-file, Dec 22 2026) uploadTask(with:fromFile:) ends the app when the file is gone
    /// (developer.apple.com/forums/thread/86184), and an upload that finishes deletes its file while kick()
    /// may be about to start the same log again. So the check, the start of an upload and every delete take
    /// fileLock, and a log is marked free only after its files are gone. Off: env.MADEIRA_LOG_OUTBOX_GUARD = 0.
    private static var guardFiles: Bool { MadeiraConfig.flag("MADEIRA_LOG_OUTBOX_GUARD", fallback: true) }
    /// (outbox-switch-off) "Send crash reports" off means nothing kept is sent: logs saved without a tap are deleted
    /// here, waiting or on their way. What the player sent with a tap stays. Off: env.MADEIRA_LOG_OUTBOX_SWITCH_OFF = 0.
    private static var obeysSwitch: Bool { MadeiraConfig.flag("MADEIRA_LOG_OUTBOX_SWITCH_OFF", fallback: true) }
    static let automaticKinds: Set<String> = ["crash-report", "auto-logs", "run-logs", "run-logs-killed", "app-log"]
    /// (log-every-run) Every game run's log goes up, also runs that ended normally or were quit, and the
    /// whole app log of each Madeira session, at the next start. Off: env.MADEIRA_LOG_EVERY_RUN = 0
    /// (then only runs that crashed send, as in 215). Still needs Settings > Logs > Send crash reports on.
    static var everyRun: Bool { autoSend && everyRunLine }
    /// (send-logs-text) The line alone, for the texts that say what is sent.
    static var everyRunLine: Bool { MadeiraConfig.flag("MADEIRA_LOG_EVERY_RUN", fallback: true) }

    struct Item: Codable {
        var id: String
        var kind: String          // crash-report, help-report, help-zip, auto-logs, share-logs
        var game: String
        var file: String          // name of the body file in the folder
        var contentType: String
        var created: Date
        var attempts: Int
        var nextTry: Date
        var lastStatus: Int
        var truncated: Bool
    }

    /// How many logs are still waiting to reach the server (for the "Logs sent" note).
    @Published private(set) var waiting = 0
    @Published private(set) var lastSent: Date?

    private let lock = NSLock()
    private let fileLock = NSLock()
    private var inFlight = Set<String>()
    private var answers = [Int: Data]()
    private let monitor = NWPathMonitor()
    private var timer: Timer?
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: "madeira.log-outbox")
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        c.waitsForConnectivity = true
        c.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()
    /// (log-every-run) While Madeira is on screen, uploads go through a normal session: iOS may hold
    /// background-session uploads for its energy budget even when started in the foreground
    /// (developer.apple.com/forums/thread/849761). Cut off by the app leaving: kept, and the retry goes
    /// through the background session. Off: env.MADEIRA_LOG_FG_SESSION = 0.
    private lazy var fgSession: URLSession = {
        let c = URLSessionConfiguration.default
        c.waitsForConnectivity = false
        c.timeoutIntervalForRequest = 120
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()
    private var onScreen = false

    static let maxBody = 80 * 1024 * 1024        // the server takes 90 MB; a bigger log keeps its END
    static let maxDisk: UInt64 = 2 * 1024 * 1024 * 1024
    static let backoff: [TimeInterval] = [30, 120, 600, 3600, 21600]

    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let f = base.appendingPathComponent("log-outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }

    /// Call once at launch (after LogTrail.install()).
    func start() {
        guard Self.enabled else { LogStore.shared.log("[log-outbox] off (env.MADEIRA_LOG_OUTBOX = 0)"); return }
        monitor.pathUpdateHandler = { [weak self] path in if path.status == .satisfied { self?.kick() } }
        monitor.start(queue: DispatchQueue(label: "madeira.log-outbox.path"))
        DispatchQueue.main.async {
            self.timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.kick() }
            self.setOnScreen(UIApplication.shared.applicationState == .active)
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setOnScreen(true); self?.kick()
            }
            NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setOnScreen(false)
            }
        }
        _ = session  // reattaches to uploads a closed Madeira left running
        kick()
    }

    // MARK: Adding a log

    /// Saves `data` (never nil, never skipped) and starts sending. Returns the log's id.
    @discardableResult
    func enqueue(kind: String, data: Data, game: String = "", contentType: String = "application/octet-stream", id: String = UUID().uuidString) -> String? {
        guard Self.enabled else { return nil }
        var body = data
        var truncated = false
        if body.count > Self.maxBody { body = body.suffix(Self.maxBody); truncated = true }
        let file = id + ".bin"
        do { try body.write(to: Self.folder.appendingPathComponent(file), options: .atomic) }
        catch { LogStore.shared.log("[log-outbox] could not save \(kind): \(error.localizedDescription)", level: .error); return nil }
        save(Item(id: id, kind: kind, game: game, file: file, contentType: contentType, created: Date(), attempts: 0,
                  nextTry: Date(), lastStatus: 0, truncated: truncated))
        LogStore.shared.log("[log-outbox] saved \(kind) \(id.prefix(8)) (\(body.count) bytes\(truncated ? ", end only" : ""))")
        kick()
        return id
    }

    /// Same for a file already on disk (a zip): copied, so the caller can delete its own.
    @discardableResult
    func enqueue(kind: String, fileAt url: URL, game: String = "", contentType: String = "application/zip", id: String = UUID().uuidString) -> String? {
        guard Self.enabled, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return enqueue(kind: kind, data: data, game: game, contentType: contentType, id: id)
    }

    // MARK: Sending

    private func setOnScreen(_ value: Bool) { lock.lock(); onScreen = value; lock.unlock() }

    func kick() {
        guard Self.enabled else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            if Self.obeysSwitch, !CrashReports.on { dropAutomatic() }
            trimDisk()
            let items = all().sorted { $0.created < $1.created }
            DispatchQueue.main.async { self.waiting = items.count }
            for item in items where item.nextTry <= Date() {
                lock.lock(); let fresh = inFlight.insert(item.id).inserted; lock.unlock()
                guard fresh else { continue }
                if Self.guardFiles { sendIfThere(item.id) } else { send(item) }
            }
        }
    }

    private func dropAutomatic() {
        let items = all().filter { Self.automaticKinds.contains($0.kind) }
        for item in items { removeFiles(item) }
        guard !items.isEmpty else { return }
        let ids = Set(items.map(\.id))
        // A running upload of one of them stops; its end finds no log and keeps nothing.
        fileLock.lock(); let sessions = [session, fgSession]; fileLock.unlock()
        for s in sessions {
            s.getAllTasks { tasks in for t in tasks where ids.contains(t.taskDescription ?? "") { t.cancel() } }
        }
        LogStore.shared.log("[log-outbox] Send crash reports is off: \(items.count) saved log(s) deleted, not sent")
    }

    /// Reads the log again from disk (the caller's list may be old) and starts it while no delete can run.
    private func sendIfThere(_ id: String) {
        fileLock.lock(); defer { fileLock.unlock() }
        let json = Self.folder.appendingPathComponent(id + ".json")
        guard let item = (try? Data(contentsOf: json)).flatMap({ try? JSONDecoder().decode(Item.self, from: $0) }),
              item.nextTry <= Date() else { release(id); return }
        guard let body = try? FileHandle(forReadingFrom: Self.folder.appendingPathComponent(item.file)) else {
            try? FileManager.default.removeItem(at: json)
            release(id)
            LogStore.shared.log("[log-outbox] \(item.kind) \(id.prefix(8)): its file is gone, dropped", level: .error)
            return
        }
        try? body.close()
        send(item)
    }

    private func removeFiles(_ item: Item) {
        fileLock.lock(); defer { fileLock.unlock() }
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(item.file))
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(item.id + ".json"))
    }

    private func send(_ item: Item) {
        guard let key = GetHelp.key else { release(item.id); return }
        var r = URLRequest(url: GetHelpCore.server.appendingPathComponent("logs"))
        r.httpMethod = "POST"
        r.setValue(key, forHTTPHeaderField: "x-madeira-key")
        r.setValue(item.id, forHTTPHeaderField: "x-log-id")
        r.setValue(item.kind, forHTTPHeaderField: "x-log-kind")
        r.setValue(item.contentType, forHTTPHeaderField: "content-type")
        r.setValue(BuildStamp.text, forHTTPHeaderField: "x-app-version")
        r.setValue(GetHelp.playerID ?? "", forHTTPHeaderField: "x-player-id")
        r.setValue(ascii(item.game), forHTTPHeaderField: "x-game")
        r.setValue(ClaudeHelp.deviceLine().components(separatedBy: "\n").first.map(ascii) ?? "", forHTTPHeaderField: "x-device")
        lock.lock(); let fg = onScreen && MadeiraConfig.flag("MADEIRA_LOG_FG_SESSION"); lock.unlock()
        let task = (fg ? fgSession : session).uploadTask(with: r, fromFile: Self.folder.appendingPathComponent(item.file))
        task.taskDescription = item.id
        task.resume()
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); answers[dataTask.taskIdentifier, default: Data()].append(data); lock.unlock()
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription else { return }
        lock.lock(); let body = answers.removeValue(forKey: task.taskIdentifier) ?? Data(); lock.unlock()
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let ok = error == nil && status == 200
            && ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["ok"] as? Bool == true
        let freeLast = Self.guardFiles
        if !freeLast { release(id) }
        defer { if freeLast { release(id); kick() } }
        guard var item = all().first(where: { $0.id == id }) else { return }
        if ok {
            removeFiles(item)
            LogStore.shared.log("[log-outbox] sent \(item.kind) \(id.prefix(8)) after \(item.attempts + 1) try(ies)")
            DispatchQueue.main.async { self.lastSent = Date() }
        } else {
            item.attempts += 1
            item.lastStatus = status
            item.nextTry = Date().addingTimeInterval(Self.backoff[min(item.attempts - 1, Self.backoff.count - 1)])
            save(item)
            LogStore.shared.log("[log-outbox] \(item.kind) \(id.prefix(8)) not stored yet (HTTP \(status), \(error.map { String(describing: $0) } ?? "no error")), kept, try \(item.attempts)",
                                level: .error)
        }
        if !freeLast { kick() }
    }

    // MARK: Disk

    private func save(_ item: Item) {
        guard let data = try? JSONEncoder().encode(item) else { return }
        try? data.write(to: Self.folder.appendingPathComponent(item.id + ".json"), options: .atomic)
    }

    private func all() -> [Item] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.compactMap {
            (try? Data(contentsOf: Self.folder.appendingPathComponent($0))).flatMap { try? JSONDecoder().decode(Item.self, from: $0) }
        }
    }

    /// Over 2 GB: the oldest go (and the log says so). Normally never reached.
    private func trimDisk() {
        var items = all().sorted { $0.created < $1.created }
        func size(_ i: Item) -> UInt64 {
            ((try? FileManager.default.attributesOfItem(atPath: Self.folder.appendingPathComponent(i.file).path))?[.size] as? UInt64) ?? 0
        }
        var total = items.reduce(0) { $0 + size($1) }
        while total > Self.maxDisk, let oldest = items.first {
            total -= size(oldest); items.removeFirst()
            removeFiles(oldest)
            LogStore.shared.log("[log-outbox] disk cap: dropped the oldest log \(oldest.id.prefix(8))", level: .error)
        }
    }

    private func release(_ id: String) { lock.lock(); inFlight.remove(id); lock.unlock() }
    private func ascii(_ s: String) -> String { String(s.unicodeScalars.filter { $0.isASCII && $0.value >= 32 }.prefix(80).map(Character.init)) }
}

/// "Logs sent" note with a Share button (the maintainer Dec 10): shown after a crash or after the player shares logs.
/// `zip` is the zip the app made (the same one the outbox sent); Share hands it to the system share sheet.
struct LogsSentNote: View {
    @ObservedObject var outbox = LogOutbox.shared
    var zip: URL?
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: outbox.waiting == 0 ? "checkmark.circle.fill" : "arrow.up.circle")
            VStack(alignment: .leading, spacing: 2) {
                Text(outbox.waiting == 0 ? L("Logs sent") : L("Logs will be sent")).font(.headline)
                Text(outbox.waiting == 0 ? L("The Madeira team has them. You don't need to do anything.")
                                         : L("Saved on this device. They send by themselves when there is a connection."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if let zip { ShareLink(item: zip) { Text("Share") } }
        }
        .padding(12)
    }
}

// MARK: A game run's logs

extension LogOutbox {
    /// Logs of a game that stopped by itself go without a tap only while Settings > Logs > Send crash reports is on.
    static var autoSend: Bool { enabled && CrashReports.on && GetHelp.key != nil }

    /// The same scrubbed zip Get Help sends, queued. title "": the last log with a game in it.
    /// `runOnly` (log-every-run): this run's log (sure-noise repeats cut, see log-noise-cut) and the end of madeira-log.txt only,
    /// not the earlier run, so one upload per run carries no copy of another.
    static func sendRun(kind: String, title: String, windowsPath: String, runOnly: Bool = false, done: (@Sendable (URL?) -> Void)? = nil) {
        let device = ClaudeHelp.deviceLine() + "\nMadeira " + BuildStamp.text
        let job = BackgroundTime.begin("log-outbox \(kind)")
        DispatchQueue.global(qos: .utility).async {
            let report = GetHelp.report(game: nil, title: title.isEmpty ? nil : title, device: device)
            let zip = GetHelpUpload.make(title: title, windowsPath: windowsPath, report: report, gameText: nil, device: device, runOnly: runOnly)
            if let zip {
                shared.enqueue(kind: kind, fileAt: zip, game: title)
                if runOnly { try? FileManager.default.removeItem(at: zip) }   // the outbox keeps its own copy
            } else {
                LogStore.shared.log("[log-outbox] \(kind) for \(title.isEmpty ? "the last game" : title): no zip made", level: .error)
            }
            DispatchQueue.main.async { done?(zip); BackgroundTime.end(job) }
        }
    }

    /// (log-every-run) The whole app log of the last Madeira session (madeira-log.prev.txt), scrubbed and zipped,
    /// once per start. Sessions with no game in them count too.
    static func sendAppLog(_ log: URL, ended: Date) {
        guard everyRun else { return }
        let job = BackgroundTime.begin("log-outbox app-log")
        DispatchQueue.global(qos: .utility).async {
            defer { DispatchQueue.main.async { BackgroundTime.end(job) } }
            let url = LogFiles.shareFolder.appendingPathComponent("app-log-\(UUID().uuidString).zip")
            var cap = GetHelpUpload.firstLogCap
            for _ in 0..<6 {
                try? FileManager.default.removeItem(at: url)
                do {
                    let zip = try LogZip(url: url)
                    try zip.add(name: "device.txt", data: Data((ClaudeHelp.deviceLine() + "\nMadeira " + BuildStamp.text
                        + "\nsession log ended " + ISO8601DateFormatter().string(from: ended) + "\n").utf8))
                    // (log-noise-cut) same repeat cut as Get Help (off: env.MADEIRA_UPLOAD_SLIM = 0), last 2 MB whole.
                    let slim = GetHelpUpload.slimLogs ? LogSlim() : nil
                    try zip.add(name: "madeira-log.txt", data: GetHelpUpload.scrubbedTail(log, cap: cap, slim: slim,
                                                                                         keepTail: GetHelpUpload.slimTailBytes))
                    try zip.finish()
                } catch {
                    LogStore.shared.log("[log-outbox] app-log zip failed: \(error)", level: .error)
                    try? FileManager.default.removeItem(at: url); return
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? Int.max
                if size <= maxBody { break }
                cap /= 2
            }
            shared.enqueue(kind: "app-log", fileAt: url, game: "")
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// (log-every-run) A little time from iOS to finish making a log zip when Madeira leaves the screen.
enum BackgroundTime {
    static func begin(_ name: String) -> UIBackgroundTaskIdentifier {
        guard Thread.isMainThread else { return .invalid }
        var id = UIBackgroundTaskIdentifier.invalid
        id = UIApplication.shared.beginBackgroundTask(withName: name) { UIApplication.shared.endBackgroundTask(id); id = .invalid }
        return id
    }
    static func end(_ id: UIBackgroundTaskIdentifier) {
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }
}

/// Settings > Logs: send the last game's logs to the team, then say so.
struct SendLogsToTeamSection: View {
    @State private var zip: URL?
    @State private var busy = false
    private func send() {
        guard !busy else { return }
        busy = true
        LogOutbox.sendRun(kind: "share-logs", title: "", windowsPath: "") { made in
            Task { @MainActor in zip = made; busy = false }
        }
    }
    var body: some View {
        Section {
            Button(action: send) { Text(busy ? L("Getting the logs ready…") : L("Send Logs to the Team")) }
                .disabled(busy)
                .padRow("logs-send-team") { send() }
            if let zip { LogsSentNote(zip: zip) }
        } footer: {
            Text("Sends the last game's log and your settings to the Madeira team, with personal details taken out.")
        }
    }
}
