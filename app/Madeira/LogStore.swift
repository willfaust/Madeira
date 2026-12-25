import Foundation
import SwiftUI

/// (launch-logs) What Madeira does at its start with the log of the session before: summarize it, look for a fix, and
/// make the zips the team gets. None of it is needed to show the library, and iOS ends an app whose first screen takes
/// 20 s, so it waits until the library is on screen and the main thread is free, then runs one job at a time, at the
/// lowest priority. A tap on Get Help or Share Logs does not wait for it.
/// Off: env.MADEIRA_LAUNCH_LOGS = 0 (at once, side by side, and every line read the old way: LogWords, LogSummary.swift).
enum LaunchLogs {
    private static let queue = DispatchQueue(label: "madeira.launch-logs", qos: .background)
    private static let lock = NSLock()
    private static var waiting: [() -> Void]? = []   // nil: the library is on screen
    private static var asked = false

    /// Runs `work` once the library is on screen; at once when it is.
    static func whenShown(_ work: @escaping () -> Void) {
        lock.lock()
        if LogWords.on, waiting != nil {
            waiting?.append(work)
            let first = !asked; asked = true
            lock.unlock()
            // iOS started Madeira with no screen (a finished upload): there is no library to wait for.
            if first { DispatchQueue.main.async { if UIApplication.shared.applicationState == .background { open() } } }
            return
        }
        lock.unlock()
        work()
    }

    /// The same, one job after the other at the lowest priority.
    static func run(_ work: @escaping () -> Void) {
        guard LogWords.on else { DispatchQueue.global(qos: .utility).async(execute: work); return }
        whenShown { queue.async(execute: work) }
    }

    /// The library appeared (MadeiraApp): two seconds after the main thread is next free, the waiting jobs start.
    static func libraryShown() {
        DispatchQueue.main.async { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { open() } }
    }

    private static func open() {
        lock.lock(); let jobs = waiting ?? []; waiting = nil; lock.unlock()
        jobs.forEach { $0() }
    }
}

final class LogStore: ObservableObject {
    static let shared = LogStore()
    /// (hunt-log-files) Log times every reader understands, and a cleared log that keeps working. Off: env.MADEIRA_HUNT_LOG_FILES = 0.
    static let huntLogFiles = MadeiraConfig.flag("MADEIRA_HUNT_LOG_FILES")

    /// One row per unique signature — semantically identical events bucket here.
    @Published var entries: [LogEntry] = []

    private let logFileURL: URL
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        // (hunt-log-files) the player's 24-Hour Time setting rewrites "HH" without this (Apple QA1480)
        if LogStore.huntLogFiles { f.locale = Locale(identifier: "en_US_POSIX") }
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    // Tail-file reader (background)
    private var tail: LogTail?
    // madeira-bcd: thermal transitions, logged whether or not the HUD is shown
    private var thermalObserver: NSObjectProtocol?
    // Signature → index into `entries` so we can update in O(1)
    private var sigToIndex: [String: Int] = [:]
    // Lock for sigToIndex + pending mutations
    private let stateLock = NSLock()
    // Pending batched diffs to apply on main thread
    private var pendingNew: [LogEntry] = []
    private var pendingUpdates: [(index: Int, count: Int, lastRaw: String, lastTimestamp: Date)] = []
    private var flushTimer: Timer?
    private var displaySuppressed = false

    func setDisplayActive(_ active: Bool) {
        let disabled = !MadeiraConfig.flag("MADEIRA_UI_LOG_IDLE")
        let suppress = !active && !disabled
        stateLock.lock(); displaySuppressed = suppress; stateLock.unlock()
        tail?.setDisplayPaused(suppress)
        fputs("[ui-log-idle] display parsing suspended=\(suppress ? 1 : 0); file capture unchanged\n", stderr)
    }

    /// When true, UI flushes slowly (1.5s) instead of normally (200ms). Used
    /// during Wine runtime so SwiftUI list churn doesn't drag frame pacing.
    /// Tail reader keeps running either way — pending entries just batch up
    /// longer before reaching @Published. Setting this restarts the timer.
    var uiPaused = false {
        didSet { if oldValue != uiPaused { rescheduleFlush() } }
    }

    // Flush intervals (seconds)
    private let fastFlushInterval: TimeInterval = 0.2
    private let slowFlushInterval: TimeInterval = 1.5

    // Cap on distinct entries kept in memory
    private let maxEntries = 200

    struct LogEntry: Identifiable {
        let id = UUID()
        var firstTimestamp: Date
        var lastTimestamp: Date
        var signature: String
        var lastRaw: String
        var count: Int
        var level: Level

        enum Level: String {
            case info = "INFO"
            case success = "OK"
            case error = "ERR"
            case debug = "DBG"
        }
    }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        logFileURL = docs.appendingPathComponent("madeira-log.txt")

        // ml601: ROTATE, don't destroy.
        //
        // This used to truncate unconditionally, so relaunching the app before
        // pulling wiped the previous run. That cost us the first run in which
        // Steam's Library view actually rendered content (2026-08-09) — a result
        // we had never seen before and could not get back. Runs here are
        // expensive and often not reproducible on demand, so the previous log is
        // worth one file's worth of disk.
        //
        // Pull the previous run with the usual devicectl command, substituting
        // Documents/madeira-log.prev.txt for Documents/madeira-log.txt.
        let prevLogURL = docs.appendingPathComponent("madeira-log.prev.txt")
        if FileManager.default.fileExists(atPath: logFileURL.path) {
            try? FileManager.default.removeItem(at: prevLogURL)
            try? FileManager.default.moveItem(at: logFileURL, to: prevLogURL)
        }
        try? LogRuns.initialHeader().write(to: logFileURL, atomically: true, encoding: .utf8)   // madeira-log-summary: the block at the top
        // A session that never returned to the library (a crash, Force close) wrote
        // no madeira-summary.txt; summarize it now. A launch without a session
        // leaves the last summary in place (LogSummary.write).
        if FileManager.default.fileExists(atPath: prevLogURL.path) {
            // (launch-logs) Not again when it was summarized up to its last byte before Madeira closed.
            let read = LogSummary.wasRead(prevLogURL)
            LaunchLogs.run {
                if read, LogWords.on { return }
                if LogSummary.write(from: prevLogURL, source: "madeira-log.prev.txt (the previous run)") {
                    fputs("[log-summary] wrote \(LogSummary.fileName) from the previous run\n", stderr)
                }
            }
        }
        // Madeira swiped away from the app switcher ends without returning to the
        // library: summarize the session so far whenever Madeira goes to the background.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { [logFileURL] _ in
            var task = UIBackgroundTaskIdentifier.invalid
            task = UIApplication.shared.beginBackgroundTask(withName: "madeira-summary") {
                guard task != .invalid else { return }
                let finished = task; task = .invalid
                UIApplication.shared.endBackgroundTask(finished)
            }
            LogStore.shared.flushRepeats()
            DispatchQueue.global(qos: .utility).async {
                LogSummary.write(from: logFileURL, source: "madeira-log.txt (this session, up to when Madeira went to the background)")
                DispatchQueue.main.async {
                    guard task != .invalid else { return }
                    let finished = task; task = .invalid
                    UIApplication.shared.endBackgroundTask(finished)
                }
            }
        }

        // Start batch flush timer on main thread. Interval depends on uiPaused.
        DispatchQueue.main.async {
            self.rescheduleFlush()
        }

        // Tail the log file. Reads everything Wine + DXMT + FEX write via
        // dprintf(STDERR_FILENO, ...), wine_log_write, etc.
        tail = LogTail(path: logFileURL.path) { [weak self] line in
            LogTrail.see(line)   // a game's start steps, its errors and its end (LogTrail.swift)
            self?.tick(after: line)
            self?.handleRawLine(line)
        }
        tail?.start()

        #if !MADEIRA_WEB_ENGINE
        // Also accept programmatic logs from Swift/ObjC code via existing
        // C callbacks (kept for compatibility with code that doesn't write
        // to the log file).
        wine_set_ui_log_callback { cStr in
            guard let cStr = cStr else { return }
            let message = String(cString: cStr)
            LogStore.shared.handleRawLine(message)
        }
        jit_set_log_callback { cStr in
            guard let cStr = cStr else { return }
            let message = String(cString: cStr)
            LogStore.shared.handleRawLine(message)
            // ml359: also persist — jit_log lines (incl. the [no-footprint]
            // verdict) previously reached only the UI view, which dies with
            // the app; pulled logs never contained them.
            LogStore.shared.appendToFile(message, level: .info)
        }
        #else
        // The engine's log, DXMT's and what C code of the app prints go to stderr: into the file.
        // (line by line, so a crash loses nothing)
        let log = open(logFileURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if log >= 0 {
            dup2(log, STDERR_FILENO)
            dup2(log, STDOUT_FILENO)
            close(log)
            setvbuf(stdout, nil, _IOLBF, 0)
        }
        #endif

        // madeira-bcd: the HUD logged thermal transitions only while it was on
        // screen, so build 442's GTA V gameplay at ~34 fps with the P cores at
        // 1.5-1.7 GHz ([xp] GHz P=, 3.8-4.1 at the start) could not say whether
        // the phone was throttling. Log every transition, with the time.
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { _ in
            let process = ProcessInfo.processInfo
            LogStore.shared.log("[thermal] now \(DeviceLoadDiagnostics.thermalName(process.thermalState)) "
                                + "(low-power=\(process.isLowPowerModeEnabled ? 1 : 0))")
        }
    }

    /// Documents/madeira-log.txt, this run's log.
    var logURL: URL { logFileURL }

    /// Keeps this session's log under the program's name as well:
    /// Documents/logs/<exe>-<yyyy-MM-dd_HH-mm-ss>.txt, e.g.
    /// Crysis64.exe-2026-09-26_12-05-00.txt, so a run can be found and sent
    /// without renaming madeira-log.txt by hand.
    ///
    /// A hard link, not a copy: Wine, wineserver and the app all append to
    /// madeira-log.txt through their own descriptors right up to a crash, and
    /// both names see every line. The next app launch rotates madeira-log.txt
    /// to a new file, which leaves this name holding the finished run. Keeps
    /// the newest `keep` runs. A Steam game started through Madeira Dock is
    /// named by ntdll instead (process_ios.c, madeira_steam_session_log).
    func startSessionLog(program: String, keep: Int = 40) {
        let fm = FileManager.default
        let dir = logFileURL.deletingLastPathComponent().appendingPathComponent("logs")
        try? fm.createDirectory(atPath: dir.path, withIntermediateDirectories: true, attributes: nil)
        let stamp = DateFormatter()
        if Self.huntLogFiles { stamp.locale = Locale(identifier: "en_US_POSIX") }   // (hunt-log-files) as GameOwnLogs.lastLaunch reads it
        stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let safe = program.map { "/\\:*?\"<>|".contains($0) ? "_" : $0 }
        let url = dir.appendingPathComponent(String(safe) + "-" + stamp.string(from: Date()) + ".txt")
        do {
            try fm.linkItem(at: logFileURL, to: url)
            log("Session log: logs/\(url.lastPathComponent)")
        } catch {
            log("Session log: could not link logs/\(url.lastPathComponent) (\(error.localizedDescription))", level: .error)
        }
        let runs = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "txt" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        for old in runs.dropFirst(keep) { try? fm.removeItem(at: old) }
    }

    /// Once Wine points stderr at madeira-log.txt, the app's own log lines are
    /// written through stderr too (appendToFile); 0 keeps a per-call file handle.
    private static let viaStderr = MadeiraConfig.flag("MADEIRA_LOG_VIA_STDERR")

    /// Is fd 2 the log file itself (same device and inode)?
    private static func stderrIsFile(_ path: String) -> Bool {
        var err = stat(), file = stat()
        guard fstat(STDERR_FILENO, &err) == 0, stat(path, &file) == 0 else { return false }
        return err.st_dev == file.st_dev && err.st_ino == file.st_ino
    }

    /// Public entry point for Swift-side logging (kept for ContentView calls)
    func log(_ message: String, level: LogEntry.Level = .info) {
        // madeira-log-trail: an error says what was going on (the game and its last start step).
        let message = level == .error && LogTrail.enabled && !message.contains(" (during: ") ? message + LogTrail.during() : message
        handleRawLine(message)
        // Also append to the file so it shows up in pulled logs alongside Wine output
        guard Self.collapseRepeats else { appendToFile(message, level: level); return }
        // madeira-log-trail: the same line again within a minute is counted, not written; the
        // count is written before the next different line (or when Madeira goes to the background).
        repeatLock.lock()
        let now = Date()
        if message == lastWritten, now.timeIntervalSince(lastWrittenAt) < 60 {
            repeats += 1; lastWrittenAt = now
            repeatLock.unlock()
            return
        }
        let skipped = repeats, previous = lastWritten
        lastWritten = message; lastWrittenAt = now; repeats = 0
        repeatLock.unlock()
        if skipped > 0 { appendToFile(Self.repeatLine(skipped, previous), level: .info) }
        appendToFile(message, level: level)
    }

    /// (log-fixes) Wine, FEX and DXMT write into this file without a time. In each second that
    /// such lines arrive, one "[time]" line is written, so every one of them sits within about a
    /// second of a time (Sentry check Nov 9: 87-99% of a game's log had none).
    /// env.MADEIRA_LOG_TICK = 0 turns it off.
    private static let tickLines = MadeiraConfig.flag("MADEIRA_LOG_TICK")
    private var lastTick = 0
    func tick(after line: String) {
        guard Self.tickLines, !Self.hasTime(line) else { return }
        let second = Int(Date().timeIntervalSince1970)
        repeatLock.lock()
        let due = second != lastTick
        if due { lastTick = second }
        repeatLock.unlock()
        if due { appendToFile("[time]", level: .info) }
    }
    /// "[13:12:20.701] ..." (this file's own lines).
    static func hasTime(_ line: String) -> Bool {
        let u = line.utf8
        guard u.count > 3, u.first == UInt8(ascii: "[") else { return false }
        let second = u[u.index(after: u.startIndex)]
        return second >= UInt8(ascii: "0") && second <= UInt8(ascii: "9")
    }

    /// env.MADEIRA_LOG_COLLAPSE = 0 writes every repeated line again.
    private static let collapseRepeats = MadeiraConfig.flag("MADEIRA_LOG_COLLAPSE")
    private let repeatLock = NSLock()
    private var lastWritten = ""
    private var lastWrittenAt = Date.distantPast
    private var repeats = 0
    static func repeatLine(_ count: Int, _ line: String) -> String {
        "[log-repeat] repeated \(count) more time\(count == 1 ? "" : "s"): " + (line.count > 80 ? String(line.prefix(80)) + "…" : line)
    }
    /// Writes the count of lines held back as repeats.
    func flushRepeats() {
        repeatLock.lock()
        let skipped = repeats, previous = lastWritten
        repeats = 0; lastWritten = ""
        repeatLock.unlock()
        if skipped > 0 { appendToFile(Self.repeatLine(skipped, previous), level: .info) }
    }

    /// Called from tail-file callback (background queue) or C callback.
    private func handleRawLine(_ raw: String) {
        #if !MADEIRA_WEB_ENGINE
        JITPoolMeter.note(raw)   // the overlay's JIT memory, also while the live log is hidden
        #endif
        stateLock.lock(); let suppressed = displaySuppressed; stateLock.unlock()
        if suppressed { return }
        // Filter out lines we never want in UI (excessive byte spam, etc.)
        if shouldDropLine(raw) { return }

        let (sig, level) = LogPattern.canonicalize(raw)
        if sig.isEmpty { return }

        let now = Date()
        stateLock.lock()
        if let idx = sigToIndex[sig] {
            pendingUpdates.append((idx, 1, raw, now))
        } else {
            // Reserve an index slot — actual append happens on flush.
            // We can't know the true index here without holding entries,
            // so we'll resolve indices during flush.
            let entry = LogEntry(
                firstTimestamp: now,
                lastTimestamp: now,
                signature: sig,
                lastRaw: raw,
                count: 1,
                level: level
            )
            pendingNew.append(entry)
            // Map sig → -1 sentinel so subsequent same-sig lines from this
            // batch get treated as new too (will be merged during flush).
            sigToIndex[sig] = -1
        }
        stateLock.unlock()
    }

    /// (flight-recorder 2, must-fix 2) MADEIRA_FLIGHT_GPU on: the bridge expects DXMT debug lines in the flight ring.
    static var gpuOn: Bool {   // read when a DXMT line shows up (a game line sets it after launch), not cached
        guard let v = getenv("MADEIRA_FLIGHT_GPU") else { return false }
        return ["1", "on", "true", "yes"].contains(String(cString: v).lowercased())
    }
    final class DropCounter {
        private let lock = NSLock(); private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        func exchange() -> Int { lock.lock(); defer { lock.unlock() }; let v = n; n = 0; return v }
    }
    static let dxmtDropped = DropCounter()

    /// Filter rules for raw lines. Anything that returns true is dropped
    /// before signature canonicalization.
    private func shouldDropLine(_ raw: String) -> Bool {
        // Drop Wine's `trace:file:WriteFile` / `NtWriteFile` / `SysCall` chatter
        // — these are amplified by our own logging path (every dprintf is
        // dup2'd to the log fd, which then goes through Wine's file trace).
        // The signal lives in the original log lines, not these wrappers.
        if raw.contains("] [flight] ") { return true }   // (flight-recorder) the copied block: read it in the file (literal = FlightRecorder.tag, so host tests need no LogTrail.swift)
        // (flight-recorder 2, must-fix 2) With MADEIRA_FLIGHT_GPU on, DXMT debug lines belong in the ring. One that
        // reaches the log means the ring is not recording: do not parse a line per draw (the 1.35 s/frame class).
        // Counted here (no LogTrail.swift needed by host tests), reported by FlightRecorder.runEnded.
        if raw.contains("trace:dxmt: ") && Self.gpuOn { Self.dxmtDropped.add(); return true }
        if raw.contains("trace:file:WriteFile") { return true }
        if raw.contains("trace:file:NtWriteFile") { return true }
        if raw.contains("SysCall  NtWriteFile") { return true }
        if raw.contains("SysCall  NtQueryPerformanceCounter") { return true }
        if raw.contains("SysRet   NtWriteFile") { return true }
        if raw.contains("SysRet   NtQueryPerformanceCounter") { return true }
        #if !MADEIRA_WEB_ENGINE
        // Drop verbose IR dispatch (already silenced in FEX, but defensive)
        if raw.contains("[iOS] Arm64JIT: Dispatching Op") { return true }
        if raw.contains("[iOS] Decoder:") { return true }
        #endif
        return false
    }

    /// Reschedule flush timer with the appropriate interval for the current
    /// uiPaused state. Always runs on main RunLoop.
    private func rescheduleFlush() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.flushTimer?.invalidate()
            let interval = self.uiPaused ? self.slowFlushInterval : self.fastFlushInterval
            self.flushTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                self?.flushPending()
            }
        }
    }

    /// Apply pending changes to @Published entries (main thread).
    /// Runs on main thread, interval determined by uiPaused.
    private func flushPending() {

        stateLock.lock()
        let newBatch = pendingNew
        let updateBatch = pendingUpdates
        pendingNew.removeAll(keepingCapacity: true)
        pendingUpdates.removeAll(keepingCapacity: true)
        stateLock.unlock()

        if newBatch.isEmpty && updateBatch.isEmpty { return }

        // Apply updates (existing entries: bump count, update timestamp)
        for u in updateBatch {
            // Some indices may have been the -1 sentinel — match by signature
            if u.index < 0 || u.index >= entries.count { continue }
            entries[u.index].count += u.count
            entries[u.index].lastTimestamp = u.lastTimestamp
            entries[u.index].lastRaw = u.lastRaw
        }

        // Apply news: dedup against in-batch sigs (so if 5 same-sig lines
        // arrived in one batch, we get one entry with count=5)
        var batchSigToBatchIdx: [String: Int] = [:]
        var collapsedNew: [LogEntry] = []
        for var entry in newBatch {
            if let i = batchSigToBatchIdx[entry.signature] {
                collapsedNew[i].count += 1
                collapsedNew[i].lastTimestamp = entry.lastTimestamp
                collapsedNew[i].lastRaw = entry.lastRaw
            } else {
                // Or against the live entries list (race with this same flush)
                if let existing = entries.firstIndex(where: { $0.signature == entry.signature }) {
                    entries[existing].count += 1
                    entries[existing].lastTimestamp = entry.lastTimestamp
                    entries[existing].lastRaw = entry.lastRaw
                    continue
                }
                batchSigToBatchIdx[entry.signature] = collapsedNew.count
                collapsedNew.append(entry)
            }
        }

        // Append new entries. sigToIndex is read/written by handleRawLine on
        // Wine threads, so every mutation of it here MUST hold stateLock —
        // the unlocked writes corrupted the dictionary and threw an
        // NSException on the wineserver thread (2026-07-03).
        stateLock.lock()
        for entry in collapsedNew {
            entries.append(entry)
            let newIndex = entries.count - 1
            sigToIndex[entry.signature] = newIndex
        }

        // Reindex if we evicted
        if entries.count > maxEntries {
            // Drop oldest by lastTimestamp
            entries.sort { $0.lastTimestamp < $1.lastTimestamp }
            let drop = entries.count - maxEntries
            let removed = entries.prefix(drop).map { $0.signature }
            entries.removeFirst(drop)
            for sig in removed { sigToIndex.removeValue(forKey: sig) }
            // Reindex remaining
            sigToIndex.removeAll()
            for (i, e) in entries.enumerated() { sigToIndex[e.signature] = i }
            // Sort back to insertion order (by firstTimestamp)
            entries.sort { $0.firstTimestamp < $1.firstTimestamp }
            sigToIndex.removeAll()
            for (i, e) in entries.enumerated() { sigToIndex[e.signature] = i }
        }
        stateLock.unlock()
    }

    /// Manual clear (used by UI button)
    func clear() {
        stateLock.lock()
        sigToIndex.removeAll()
        pendingNew.removeAll()
        pendingUpdates.removeAll()
        stateLock.unlock()
        entries.removeAll()
        let viaStderr = Self.huntLogFiles && Self.stderrIsFile(logFileURL.path)
        // (hunt-log-files) the new file has its own inode: Wine's stderr follows it, as at Wine's start (WineProcessBridge.m)
        defer {
            if viaStderr, case let fd = open(logFileURL.path, O_WRONLY | O_APPEND), fd >= 0 { dup2(fd, STDERR_FILENO); close(fd) }
        }
        try? LogRuns.initialHeader().write(to: logFileURL, atomically: true, encoding: .utf8)   // madeira-log-summary: the block at the top
    }

    /// Write to file (called from `log()` for Swift-side messages so they
    /// land in the file alongside Wine/FEX output, picked up by the tail
    /// reader).
    private func appendToFile(_ message: String, level: LogEntry.Level = .info) {
        let line = "[\(dateFormatter.string(from: Date()))] [\(level.rawValue)] \(message)\n"
        // Once Wine has pointed stderr at this same file (O_APPEND,
        // WineProcessBridge), write through it. Device logs kept not
        // one line from here after Wine started, while every stderr line
        // arrived; the per-call handle below is the only difference, so the
        // one writer that demonstrably works is used. The tail reader already
        // shows stderr lines in the UI, exactly as it showed this file before.
        // MADEIRA_LOG_VIA_STDERR=0 keeps the per-call handle.
        if Self.viaStderr && Self.stderrIsFile(logFileURL.path) {
            fputs(line, stderr)
            return
        }
        if let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: logFileURL) {
                // The throwing calls: on a full disk write(_:) raises an exception that ends the app.
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            }
        }
    }
}
