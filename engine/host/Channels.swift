import Foundation

/// The page's channels to the app: files in the page's private file system
/// (OPFS) that the app maps, each served by a thread of its own
/// (kernel/linux/web/chan_file.js, channel/channel_file.c). A round trip is
/// some microseconds, where one to the loopback server is hundreds.
final class Channels {
    static let shared = Channels()
    private struct Channel { let base: UnsafeMutablePointer<UInt8>, run: UnsafeMutablePointer<Int32> }
    private var open: [String: Channel] = [:]
    private let lock = NSLock()

    /// What answers each kind of request.
    private static func handler(_ kind: String) -> channel_handler? {
        switch kind {
        case "xlat", "kern": return { req, len, resp, cap in // (translations and code; the kernel's file and network requests)
            guard len >= 32 else { return -22 }
            let op = UnsafeRawPointer(req!).loadUnaligned(as: UInt32.self)
            if op == 48 { return net_request(req! + 32, len - 32, resp, cap) }
            return op >= 64 ? madeira_fs_call(req, len, resp, cap) : Translator.shared.request(req!, Int(len), resp!, Int(cap))
        }
        case "gpu": return wmt_app_serve // (one per guest thread: Direct3D's calls block, and some belong to their thread)
        case "ui": return madeira_ui_call
        case "input": return madeira_input_call
        default: return nil
        }
    }

    /// /chan/attach?kind=...&magic=...: the file that starts with `magic` is mapped and served. -> an error, or nil.
    func attach(kind: String, magic: String) -> String? {
        let handler = Self.handler(kind)
        guard handler != nil || kind == "netev" else { return "no channel kind \(kind)" }
        guard !magic.isEmpty, let path = Self.find(magic) else { return "no file with that magic" }
        let fd = Darwin.open(path, O_RDWR)
        guard fd >= 0 else { return "open: errno \(errno)" }
        let p = mmap(nil, CHANNEL_FILE_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        close(fd)
        guard let p, p != MAP_FAILED else { return "mmap: errno \(errno)" }
        let c = Channel(base: p.assumingMemoryBound(to: UInt8.self), run: .allocate(capacity: 1))
        c.run.pointee = 1
        lock.lock()
        open[magic] = c
        lock.unlock()
        // A GPU channel's thread stays once its session is over: what the
        // guest left behind (an encoder it never ended) would abort the app
        // (Metal asserts) when the thread's autorelease pool drained.
        let last = (c.base + 64).withMemoryRebound(to: UInt32.self, capacity: 1) { $0.pointee }
        let t = Thread {
            if let handler { channel_serve(c.base, handler, c.run, last) } else { net_events_serve(c.base, c.run) }
            while kind == "gpu" { sleep(3600) }
        }
        // (below the game's own threads, which the web view runs as
        // userInitiated: above them, these had a quarter of both fast cores)
        t.qualityOfService = kind == "input" ? QualityOfService.userInteractive : .default
        t.stackSize = Translator.stackSize
        t.name = "channel \(kind)"
        t.start()
        (c.base + 136).withMemoryRebound(to: UInt32.self, capacity: 1) { $0.pointee = 1 } // (ready)
        return nil
    }

    /// The page is gone: no channel is served any more.
    func reset() {
        lock.lock()
        let old = open
        open = [:]
        lock.unlock()
        for c in old.values { c.run.pointee = 0 }
        // (a thread may still be in a request)
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { for c in old.values { munmap(c.base, CHANNEL_FILE_SIZE); c.run.deallocate() } }
    }

    /// The page's file, by its first bytes: under this app's own website data,
    /// where the page's private file system is kept, with names of its own.
    private static func find(_ magic: String) -> String? {
        let want = Array(magic.utf8), root = NSHomeDirectory() + "/Library/WebKit"
        guard let e = FileManager.default.enumerator(atPath: root) else { return nil }
        for case let rel as String in e where rel.contains("FileSystem") {
            var st = stat()
            guard stat(root + "/" + rel, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= want.count else { continue }
            let fd = Darwin.open(root + "/" + rel, O_RDONLY)
            guard fd >= 0 else { continue }
            var buf = [UInt8](repeating: 0, count: want.count)
            let n = read(fd, &buf, want.count)
            close(fd)
            if n == want.count && buf == want { return root + "/" + rel }
        }
        return nil
    }
}
