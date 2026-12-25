import Foundation

/// The translator (engine/translator: FEX's frontend and the WebAssembly
/// backend), for the engine's page: a guest thread asks for the code at an
/// address, the kernel says what code is mapped where. Translations are kept
/// in Caches/xlat-cache, so a program's second start is faster.
final class Translator {
    static let shared = Translator()
    private let lock = NSLock()
    private var spaces: [UInt32: OpaquePointer] = [:]

    /// Memory above 4 GB is paged through a page table (paged, direct); x86's
    /// memory ordering is kept where the session's `tsoMods` say (tsosel).
    private static let options = "linux=1 depth=64 paged=1 tsosel=3 tlbbits=12 direct=1"
    private lazy var cacheDir: String = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("xlat-cache")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // (the translator keeps its own in <dir>/<its build>: the rest is another version's)
        let mine = String(cString: fexwasm_build_id())
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where n != mine { try? fm.removeItem(atPath: dir.appendingPathComponent(n).path) }
        }
        return dir.path
    }()

    /// The backend's emitter recurses once per level of a unit's dominator
    /// tree, and a long function goes thousands of frames deep: past a
    /// secondary thread's 512 KB. Reserved, not used, until touched.
    static let stackSize = 64 << 20
    /// Runs f on a thread with that stack: the server's threads are GCD's.
    static func onBigStack<T>(_ f: @escaping () -> T) -> T {
        if Thread.current.stackSize >= stackSize { return f() }
        var r: T?
        let done = DispatchSemaphore(value: 0)
        let t = Thread { r = f(); done.signal() }
        t.stackSize = stackSize
        t.start()
        done.wait()
        return r!
    }

    private func translator(_ space: UInt32) -> OpaquePointer? { // (under the lock)
        if let have = spaces[space] { return have }
        guard let made = fexwasm_create(nil, 0, 0, "\(Self.options) cache=\(cacheDir)") else { return nil }
        spaces[space] = made
        return made
    }
    /// A session is over: its code is forgotten (what was translated stays on disk).
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        for t in spaces.values { fexwasm_destroy(t) }
        spaces = [:]
        pending?.buf.deallocate()
        pending = nil
    }

    /// What the page asks for before its channels are up: /xlat/<what>?space=<n>&...
    func handle(path: String, query: [String: String], body: Data?) -> Data? {
        Self.onBigStack { [self] in
            lock.lock()
            defer { lock.unlock() }
            let space = UInt32(query["space"] ?? "0") ?? 0
            if path == "/xlat/drop" {
                if let t = spaces.removeValue(forKey: space) { fexwasm_destroy(t) }
                return Data()
            }
            guard let t = translator(space) else { return nil }
            func bytes(_ b: fexwasm_bytes) -> Data { b.size > 0 ? Data(bytes: b.data, count: b.size) : Data() }
            switch path {
            case "/xlat/config": return Data(String(cString: fexwasm_config_json(t)).utf8)
            case "/xlat/dispatcher": return bytes(fexwasm_dispatcher(t))
            case "/xlat/state": return bytes(fexwasm_state(t))
            case "/xlat/unit": return bytes(fexwasm_unit_mode(t, UInt32(query["rip"] ?? "0") ?? 0, UInt32(query["mode"] ?? "0") ?? 0))
            case "/xlat/region":
                let b = body ?? Data()
                return bytes(b.withUnsafeBytes { fexwasm_region(t, $0.bindMemory(to: UInt8.self).baseAddress, b.count) })
            default: return nil
            }
        }
    }

    private var pending: (space: UInt32, addr: UInt64, buf: UnsafeMutablePointer<UInt8>, size: Int, abi: UInt32)?

    /// A request through a channel: { u32 op, u32 space (and in its top byte,
    /// for 2, how to translate the code: fexwasm_map_code_abi), u64 a, b, c }
    /// and bytes -> the response's length or -errno.
    ///   1 a unit (a: its address, b: its mode)      2 code (a: address, b: size, c: where these bytes go in it)
    ///   4 code is gone (a, b)                       5 a space is gone
    ///   6 code written in place (a)                 7 a region of units
    ///   9 a unit (a, b as 1), or its pack          10 a pack's module (a)
    ///   11 units a thread keeps running, for packs  12 packs not to give any more
    func request(_ req: UnsafePointer<UInt8>, _ len: Int, _ resp: UnsafeMutablePointer<UInt8>, _ cap: Int) -> Int32 {
        let r = UnsafeRawPointer(req), body = req + 32, n = len - 32
        let op = r.loadUnaligned(as: UInt32.self), space0 = r.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
        let a = r.loadUnaligned(fromByteOffset: 8, as: UInt64.self), b = r.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
        let c = r.loadUnaligned(fromByteOffset: 24, as: UInt64.self), space = space0 & 0xffffff, abi = space0 >> 24
        lock.lock()
        defer { lock.unlock() }
        if op == 5 {
            if let t = spaces.removeValue(forKey: space) { fexwasm_destroy(t) }
            return 0
        }
        guard let t = translator(space) else { return -12 }
        func give(_ out: fexwasm_bytes) -> Int32 {
            guard out.size <= cap else { return -7 }
            if out.size > 0 { memcpy(resp, out.data, out.size) }
            return Int32(out.size)
        }
        switch op {
        case 1: return give(fexwasm_unit_mode(t, UInt32(truncatingIfNeeded: a), UInt32(truncatingIfNeeded: b)))
        case 2: // (a mapping is one piece to FEX, and can be bigger than a request)
            if c == 0 {
                pending?.buf.deallocate()
                pending = (space, a, UnsafeMutablePointer<UInt8>.allocate(capacity: max(Int(b), 1)), Int(b), abi)
            }
            guard let p = pending, p.space == space, p.addr == a, Int(c) + n <= p.size else { return -22 }
            memcpy(p.buf + Int(c), body, n)
            if Int(c) + n == p.size {
                fexwasm_map_code_abi(t, a, p.buf, p.size, p.abi)
                p.buf.deallocate()
                pending = nil
            }
            return 0
        case 4: fexwasm_unmap_code(t, a, b); return 0
        case 6: fexwasm_patch_code(t, a, body, n); return 0
        case 7: return give(fexwasm_region(t, body, n))
        case 9: return give(fexwasm_pack(t, UInt32(truncatingIfNeeded: a), UInt32(truncatingIfNeeded: b)))
        case 10: return give(fexwasm_pack_module(t, a))
        case 11: fexwasm_pack_kept(t, body, n); return 0
        case 12: fexwasm_pack_retire(t, body, n); return 0
        default: return -38
        }
    }
}
