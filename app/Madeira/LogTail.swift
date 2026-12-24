import Foundation

/// Tails a file: opens it, seeks to end, watches for appends via DispatchSource,
/// reads new bytes on a background queue, splits into lines, and passes each
/// line to a callback. Callback runs on the tail's background queue, not main.
final class LogTail {
    private let path: String
    private let onLine: (String) -> Void
    private var fd: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var pollTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.madeira.logtail", qos: .utility)
    private var lineBuffer = Data()
    private var readBuffer = [UInt8](repeating: 0, count: 64 * 1024)
    private var lastSize: off_t = 0
    private var displayPaused = false
    /// Poll ticks since the last read while the display is paused.
    private var pausedTicks = 0
    /// (hunt-log-files) Files read before the log was replaced, until their watch has ended.
    private var replaced = Set<Int32>()
    private static let followsPath = MadeiraConfig.flag("MADEIRA_HUNT_LOG_FILES")

    func setDisplayPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self, self.displayPaused != paused else { return }
            self.displayPaused = paused
            if paused { self.source?.suspend() }
            else {
                // Hidden lines were read once a second (readWhilePaused).
                self.source?.resume()
                self.readAvailable()
            }
        }
    }

    init(path: String, onLine: @escaping (String) -> Void) {
        self.path = path
        self.onLine = onLine
    }

    func start() {
        queue.async { [weak self] in
            self?.openAndWatch()
        }
    }

    func stop() {
        queue.async { [weak self] in
            if self?.displayPaused == true { self?.source?.resume(); self?.displayPaused = false }
            self?.source?.cancel()
            self?.source = nil
            self?.pollTimer?.cancel()
            self?.pollTimer = nil
            if let fd = self?.fd, fd >= 0 {
                close(fd)
                self?.fd = -1
            }
        }
    }

    private func openAndWatch() {
        // Open for reading; allow blocking but we'll read incrementally
        fd = open(path, O_RDONLY | O_NONBLOCK)
        if fd < 0 {
            // File may not exist yet — retry after delay
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.openAndWatch()
            }
            return
        }

        // Seek to start so we get the whole log (so the UI matches the file)
        lseek(fd, 0, SEEK_SET)
        lastSize = 0

        // Watch for size growth via DispatchSource (kqueue under the hood)
        let s = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename],
            queue: queue
        )
        s.setEventHandler { [weak self] in
            self?.readAvailable()
        }
        let mine = fd
        s.setCancelHandler { [weak self] in
            if self?.replaced.remove(mine) != nil { close(mine); return }
            if let fd = self?.fd, fd >= 0 {
                close(fd)
                self?.fd = -1
            }
        }
        s.resume()
        source = s
        if displayPaused { s.suspend() }

        // Initial drain
        readAvailable()

        // Also poll every 250ms as a backup — DispatchSource on iOS sometimes
        // misses appends across processes (Wine writes the file, we read it)
        guard pollTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.reopenIfReplaced()
            if self.displayPaused { self.readWhilePaused() } else { self.readAvailable() }
        }
        t.resume()
        pollTimer = t
    }

    /// (hunt-log-files) Clear Log puts a new file at the path: the rest of the old one is read, then the new one is followed.
    private func reopenIfReplaced() {
        var now = stat(), mine = stat()
        guard Self.followsPath, fd >= 0, stat(path, &now) == 0, fstat(fd, &mine) == 0,
              now.st_ino != mine.st_ino || now.st_dev != mine.st_dev else { return }
        readAvailable()
        lineBuffer.removeAll()
        replaced.insert(fd)
        fd = -1
        if displayPaused { source?.resume() }   // a suspended source never runs its cancel handler
        source?.cancel()
        openAndWatch()
    }

    /// With the live log hidden the file is still read, once a second instead of on
    /// every write: the overlay's JIT memory (JITPoolMeter) counts the pool's lines,
    /// and LogStore drops the rest unparsed. Paused before, the meter stayed at 0 with
    /// Live logs off (New Vegas, 2026-10-26).
    private func readWhilePaused() {
        pausedTicks += 1
        guard pausedTicks >= 4 else { return }
        pausedTicks = 0
        readAvailable()
    }

    private func readAvailable() {
        guard fd >= 0 else { return }
        while true {
            let n = readBuffer.withUnsafeMutableBytes { ptr in
                read(fd, ptr.baseAddress, ptr.count)
            }
            if n <= 0 { break }
            lineBuffer.append(contentsOf: readBuffer[0..<n])
            flushLines()
        }
    }

    private func flushLines() {
        var start = lineBuffer.startIndex
        while start < lineBuffer.endIndex, let nlIdx = lineBuffer[start...].withUnsafeBytes({ raw -> Int? in
            guard raw.count > 0, let base = raw.baseAddress,
                  let hit = memchr(base, 0x0A, raw.count) else { return nil }
            return start + base.distance(to: UnsafeRawPointer(hit))
        }) {
            if nlIdx > start, let line = String(data: lineBuffer[start..<nlIdx], encoding: .utf8),
               !line.isEmpty {
                onLine(line)
            }
            start = nlIdx + 1
        }
        if start > lineBuffer.startIndex { lineBuffer.removeSubrange(lineBuffer.startIndex..<start) }
        // Don't let the buffer grow unbounded if a single "line" is huge
        if lineBuffer.count > 1024 * 1024 {
            lineBuffer.removeAll(keepingCapacity: true)
        }
    }
}
