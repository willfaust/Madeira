import UIKit

/// Helper to enable JIT via StikDebug/StikJIT URL scheme.
/// Opens StikDebug with Madeira's bundled script, polls for CS_DEBUGGED,
/// then allocates JIT memory and detaches the debugger.
enum StikJITHelper {
    /// [big-map] LOG ONLY (env.MADEIRA_BIG_MAP = 0 turns it off). Lists every mapping of 64 MB or more in
    /// [0x100000000, 0x180000000) with its VM tag, protection, share mode, resident pages and the VM object
    /// id, tagged with `when`. Called at app start and just before the JIT pool request, so a mapping that
    /// shows in the second list and not the first was made in between (OW2 181: 0x12824c000+223MB and
    /// 0x16f9fc000+249MB, tag 0, almost nothing resident, and nothing names who made them). Read-only
    /// vm_region_recurse_64; allocates nothing; at most 16 lines per call. It cannot name the caller.
    static func logBigMappings(_ when: String) {
        if !MadeiraConfig.flag("MADEIRA_BIG_MAP") { return }
        var oa: vm_address_t = 0x100000000
        var logged = 0
        while oa < 0x180000000 && logged < 16 {
            var osz: vm_size_t = 0
            var odepth: natural_t = 0
            var oinfo = vm_region_submap_info_data_64_t()
            var ocnt = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<Int32>.size)
            let okr = withUnsafeMutablePointer(to: &oinfo) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(ocnt)) {
                    vm_region_recurse_64(mach_task_self_, &oa, &osz, &odepth, $0, &ocnt)
                }
            }
            if okr != KERN_SUCCESS || oa >= 0x180000000 { break }
            if osz >= 64 << 20 {
                LogStore.shared.log(String(format: "[big-map] %@: 0x%lx+%luMB tag=%u prot=%d/%d share=%d resident=%u pages obj=0x%llx",
                                           when, Int(oa), Int(osz >> 20), oinfo.user_tag, oinfo.protection, oinfo.max_protection,
                                           Int(oinfo.share_mode), oinfo.pages_resident, UInt64(oinfo.object_id)))
                logged += 1
            }
            oa += osz
        }
        logMidMap(when)   // [mid-map] log only: what occupies 12-64 GB (env.MADEIRA_MID_MAP = 0 = off)
    }

    /// [mid-map] (fix folder mid-map) LOG ONLY (env.MADEIRA_MID_MAP = 0 turns it off). Names what occupies
    /// 12 GB to 64 GB, [0x300000000, 0x1000000000): on the 512 GB map `[va-profile]` shows fixed maps at
    /// 32-63 GB refused (kr=3) and `[va-gaps]` lists no free gap there, while a 63 GB map has ~52 GB free
    /// at 0x300000000. Neighbouring regions with the same tag/protection/share mode are joined into one
    /// run. Prints runs and free gaps of 64 MB or more (at most 40 lines) and one summary line, tagged
    /// with `when`. Called from logBigMappings, so it runs at app start and just before the JIT pool
    /// request. Read-only vm_region_recurse_64; allocates nothing; stops after 20000 regions.
    static func logMidMap(_ when: String) {
        if !MadeiraConfig.flag("MADEIRA_MID_MAP", fallback: true) { return }
        let lo: UInt64 = 0x300000000, hi: UInt64 = 0x1000000000
        var oa: vm_address_t = vm_address_t(lo)
        var cursor = lo                         // end of the last region seen (clamped into [lo, hi))
        var lines = 0, regions = 0, runs = 0
        var mappedBytes: UInt64 = 0, freeBytes: UInt64 = 0, bigGap: UInt64 = 0, bigGapAt: UInt64 = 0
        var runStart: UInt64 = 0, runEnd: UInt64 = 0, runRegions = 0, runResident: UInt64 = 0
        var runTag: UInt32 = 0, runProt: Int32 = 0, runMax: Int32 = 0, runShare = 0
        var haveRun = false, truncated = false
        func emit(_ s: String) { if lines < 40 { LogStore.shared.log(s); lines += 1 } }
        func flushRun() {
            if !haveRun { return }
            runs += 1
            if runEnd - runStart >= 64 << 20 {
                emit(String(format: "[mid-map] %@: 0x%llx+%lluMB tag=%u prot=%d/%d share=%ld regions=%ld resident=%llu pages",
                            when, runStart, (runEnd - runStart) >> 20, runTag, runProt, runMax, runShare, runRegions, runResident))
            }
            haveRun = false
        }
        func gap(_ from: UInt64, _ to: UInt64) {
            if to <= from { return }
            let g = to - from
            freeBytes += g
            if g > bigGap { bigGap = g; bigGapAt = from }
            if g >= 64 << 20 { emit(String(format: "[mid-map] %@: FREE 0x%llx+%lluMB", when, from, g >> 20)) }
        }
        while UInt64(oa) < hi {
            if regions >= 20000 { truncated = true; break }
            var osz: vm_size_t = 0
            var odepth: natural_t = 0
            var oinfo = vm_region_submap_info_data_64_t()
            var ocnt = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<Int32>.size)
            let okr = withUnsafeMutablePointer(to: &oinfo) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(ocnt)) {
                    vm_region_recurse_64(mach_task_self_, &oa, &osz, &odepth, $0, &ocnt)
                }
            }
            if okr != KERN_SUCCESS || UInt64(oa) >= hi { break }
            regions += 1
            let rs = max(UInt64(oa), lo), re = min(UInt64(oa) + UInt64(osz), hi)
            if rs > cursor { flushRun(); gap(cursor, rs) }
            let share = Int(oinfo.share_mode)
            if haveRun && rs == runEnd && oinfo.user_tag == runTag && oinfo.protection == runProt
                && oinfo.max_protection == runMax && share == runShare {
                runEnd = re; runRegions += 1; runResident += UInt64(oinfo.pages_resident)
            } else {
                flushRun()
                haveRun = true; runStart = rs; runEnd = re; runRegions = 1; runResident = UInt64(oinfo.pages_resident)
                runTag = oinfo.user_tag; runProt = oinfo.protection; runMax = oinfo.max_protection; runShare = share
            }
            mappedBytes += re - rs
            cursor = re
            oa += osz
        }
        flushRun()
        if !truncated { gap(cursor, hi) }
        LogStore.shared.log(String(format: "[mid-map] %@: summary 12-64GB mapped=%lluMB free=%lluMB largest-free=0x%llx+%lluMB regions=%ld runs=%ld%@ rev=mid-map-1",
                                   when, mappedBytes >> 20, freeBytes >> 20, bigGapAt, bigGap >> 20, regions, runs,
                                   truncated ? " TRUNCATED at 20000 regions" : ""))
    }


    // madeira-jit.js in Copy Bundle Resources is the only script source.

    enum RequestError: LocalizedError {
        case scriptMissing
        case invalidRequest
        case unavailable
        case timedOut

        var errorDescription: String? {
            switch self {
            case .scriptMissing:
                return "Madeira's JIT script is missing from this installation. Reinstall Madeira."
            case .invalidRequest:
                return "Madeira could not create the StikDebug request."
            case .unavailable:
                return "StikDebug is not installed. Install it, or configure Built-in StikJIT."
            case .timedOut:
                return "StikDebug did not attach to Madeira within 90 seconds. Check its pairing file and \(JITVPN.usesWireGuard ? "WireGuard" : "LocalDevVPN"), then try again."
            }
        }
    }

    /// The script in Copy Bundle Resources is the single source used by both
    /// StikDebug and Built-in StikJIT.
    static var scriptData: Data? {
        guard let url = Bundle.main.url(forResource: "madeira-jit", withExtension: "js") else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Check whether StikDebug is installed. `stikdebug` is its canonical scheme;
    /// the older `stikjit` alias remains declared for compatibility.
    static var isAvailable: Bool {
        guard let url = URL(string: "stikdebug://enable-jit") else { return false }
        // livecontainer-jit: inside LiveContainer canOpenURL asks LiveContainer's own list of schemes, which
        // has no stikdebug, so it always says no (upstream issue 678). Opening the URL decides there instead.
        if MadeiraLCHelper.inside && MadeiraLCHelper.enabled { return true }
        return UIApplication.shared.canOpenURL(url)
    }

    /// Open StikDebug with our JIT script embedded in the URL.
    /// PID targets this running process rather than asking StikDebug to launch a
    /// replacement instance by bundle ID.
    static func enableJIT(completion: @escaping (Result<Void, Error>) -> Void) {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let scriptData else {
            completion(.failure(RequestError.scriptMissing))
            return
        }
        var components = URLComponents()
        components.scheme = "stikdebug"
        components.host = "enable-jit"
        components.queryItems = [
            URLQueryItem(name: "bundle-id", value: bundleID),
            URLQueryItem(name: "pid", value: String(getpid())),
            URLQueryItem(name: "script-data", value: scriptData.base64EncodedString()),
        ]
        guard let url = components.url else {
            LogStore.shared.log("Failed to build StikJIT URL", level: .error)
            completion(.failure(RequestError.invalidRequest))
            return
        }

        LogStore.shared.log("Opening StikDebug to enable JIT...")

        UIApplication.shared.open(url, options: [:]) { success in
            if !success {
                LogStore.shared.log("Failed to open StikDebug. Is it installed?", level: .error)
                completion(.failure(RequestError.unavailable))
                return
            }
            waitForDebugger(completion: completion)
        }
    }

    /// ml1235 (local, 2026-10-02) is folded in here: upstream's waitForDebugger
    /// waits for `ready` (CS_DEBUGGED and a live debugger), which is what ml1235's
    /// pollForJIT did; the flag-only poll reported success at once in the
    /// flagged-without-debugger state. `ready` reads the flag silently (below).
    /// Opening a URL only proves iOS accepted it. Readiness requires both the
    /// sticky CS_DEBUGGED flag and a live debugger that can answer Madeira's BRK.
    @discardableResult
    static func waitForDebugger(timeout: TimeInterval = 90,
                                completion: @escaping (Result<Void, Error>) -> Void) -> Timer {
        let deadline = Date().addingTimeInterval(timeout)
        let timer = Timer(timeInterval: 0.5, repeats: true) { timer in
            if ready {
                timer.invalidate()
                LogStore.shared.log("JIT enabled and debugger attached.", level: .success)
                completion(.success(()))
            } else if Date() >= deadline {
                timer.invalidate()
                LogStore.shared.log(RequestError.timedOut.localizedDescription, level: .error)
                completion(.failure(RequestError.timedOut))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// Allocate a JIT memory pool via BRK #0xf00d, then detach the debugger.
    /// Call this after CS_DEBUGGED is confirmed.
    /// Returns the allocated RX base address and RW mapping, or nil on failure.
    static func allocateAndDetach(poolSize: Int = 128 * 1024 * 1024) -> (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)? {
        guard let result = allocatePool(poolSize: poolSize) else { return nil }
        // Don't detach yet — Wine needs the debugger to prepare PE DLL code pages.
        // Detach will happen later via detachDebugger().
        return result
    }

    /// Why the last allocatePool() returned nil, in words for the person playing
    /// (the library shows it); nil after a success.
    private(set) static var poolFailure: String?
    static let noDebuggerMessage = "JIT is switched on, but StikDebug is not attached to Madeira, so the JIT memory cannot "
        + "be set up. This happens when JIT is enabled from StikDebug's own app list. Tap Enable JIT: StikDebug then "
        + "reopens Madeira with Madeira's script, ready to play."

    // MARK: jit-lost-debugger
    /// The debugger was attached when Play was pressed, answered the pool request with 0 and is gone
    /// (P_TRACED is clear). Nothing is wrong with the placement, so the app stays open and JIT can be enabled again.
    static let lostDebuggerMessage = "The app that switched on JIT stopped answering before the game started. "
        + "Tap Enable JIT, then press Play as soon as it is on."
    /// Shown at the next start after Madeira was closed while it waited for that answer.
    static let poolStallMessage = "Last time the screen stood still because the app that switched on JIT stopped answering. "
        + "Switch JIT on again and press Play within 20 seconds, or set up Built-in StikJIT in JIT setup."
    /// env.MADEIRA_JIT_LOST_DEBUGGER = 0: a request answered with 0 closes Madeira after 10 s, as before.
    static var lostDebuggerCheck: Bool { MadeiraConfig.flag("MADEIRA_JIT_LOST_DEBUGGER", fallback: true) }
    private static let poolWaitKey = "madeira.pool-request-open"

    /// The pool request suspends the whole app, so nothing in this app run can report a debugger that never
    /// answers. The mark is on disk before the request and gone after it; finding it at start-up names the stall.
    static func markPoolRequest(open: Bool) {
        guard lostDebuggerCheck else { return }
        if open { UserDefaults.standard.set(true, forKey: poolWaitKey) } else { UserDefaults.standard.removeObject(forKey: poolWaitKey) }
        UserDefaults.standard.synchronize()   // the app may be suspended or ended before the next automatic write
    }
    /// True once, when the last app run ended inside a pool request.
    static func takePoolStall() -> Bool {
        guard UserDefaults.standard.bool(forKey: poolWaitKey) else { return false }
        UserDefaults.standard.removeObject(forKey: poolWaitKey)
        return lostDebuggerCheck
    }

    /// [jit-detach-stall] The same mark around the detach step, which also stops the whole app until the JIT app answers.
    private static let detachWaitKey = "madeira.detach-open"
    static func markDetach(open: Bool) {
        guard lostDebuggerCheck else { return }
        if open { UserDefaults.standard.set(true, forKey: detachWaitKey) } else { UserDefaults.standard.removeObject(forKey: detachWaitKey) }
        UserDefaults.standard.synchronize()   // the app may never run again after the next line
    }
    /// True once, when the last app run ended inside the detach step.
    static func takeDetachStall() -> Bool {
        guard UserDefaults.standard.bool(forKey: detachWaitKey) else { return false }
        UserDefaults.standard.removeObject(forKey: detachWaitKey)
        return lostDebuggerCheck
    }

    /// Whether the debugger is still there after it answered 0. A debugger that ends its session resumes the app
    /// first and detaches after that, so it gets up to 3 s to leave.
    private static func debuggerStays() -> Bool {
        for _ in 0..<30 where isDebuggerAttached() { usleep(100_000) }
        return isDebuggerAttached()
    }

    enum PoolRefusal: Equatable { case neverAttached, lost, answeredZero, placement }
    /// Why there is no pool. `attachedBefore`: P_TRACED before the request; `attachedNow`: after it.
    static func poolRefusal(unanswered: Bool, attachedBefore: Bool, attachedNow: Bool, check: Bool) -> PoolRefusal {
        guard unanswered else { return .placement }
        if !attachedBefore { return .neverAttached }
        return check && !attachedNow ? .lost : .answeredZero
    }

    /// [jit-attach] LOG ONLY: how long the JIT debugger has been attached, and whether it left before any game asked
    /// for JIT memory. Times are clock seconds; the library looks every 2 s, so a line can be 2 s late.
    struct AttachTrace {
        private var since: Double?
        /// The line to log when the debugger came or went since the last look.
        mutating func look(attached: Bool, poolTaken: Bool, now: Double) -> String? {
            if poolTaken { since = nil; return nil }   // it leaves after the pool by design
            if attached {
                guard since == nil else { return nil }
                since = now
                return "the debugger is attached"
            }
            guard let start = since else { return nil }
            since = nil
            return "the debugger left \(Int(now - start + 0.5)) s after it was first seen, no pool request made"
        }
        func attachedFor(now: Double) -> Double? { since.map { now - $0 } }
        func age(now: Double) -> String {
            since.map { "\(Int(now - $0 + 0.5)) s after it was first seen" } ?? "not attached"
        }
    }
    // The library looks on the main thread, a Wine Linux start asks for its pool on another.
    private static let attachTraceLock = NSLock()
    private static var attachTrace = AttachTrace()

    /// Called every 2 s by the library (LibraryJITState), and with `request` right before the pool request.
    static func traceAttach(request: Bool = false) {
        let now = Date().timeIntervalSince1970
        attachTraceLock.lock()
        let change = attachTrace.look(attached: isDebuggerAttached(), poolTaken: poolTaken || (earlyPool != nil && !earlyPoolRefused), now: now)
        let age = attachTrace.age(now: now)
        if request { requestAge = attachTrace.attachedFor(now: now) }   // [jit-early-auto]
        attachTraceLock.unlock()
        if let change { LogStore.shared.log("[jit-attach] rev=jit-attach-trace-1 " + change) }
        if request { LogStore.shared.log("[jit-attach] pool request: debugger " + age) }
    }

    // MARK: jit-early-pool
    /// env.MADEIRA_JIT_EARLY_POOL = 1 (madeira.cfg; off by default): when Play has not come 25 s after a JIT app
    /// outside Madeira's own helper attached, the library makes the usual pool then, while that app still answers,
    /// and lets the debugger go. The next start uses it. Player logs, Dec 19-22: with such an app 14 of 24 requests
    /// later than 45 s got no answer, 1 of 37 between 30 and 45 s. Built-in StikJIT (2 of 40) keeps asking at Play.
    /// [jit-early-auto] Without the line it turns itself on after this device lost a late request once.
    static var earlyPoolOn: Bool { MadeiraConfig.flag("MADEIRA_JIT_EARLY_POOL", fallback: earlyAuto == .on) }
    enum EarlyAuto: Int { case off, on, gaveUp }
    private static let earlyAutoKey = "madeira.jit-early-auto"
    static var earlyAuto: EarlyAuto { EarlyAuto(rawValue: UserDefaults.standard.integer(forKey: earlyAutoKey)) ?? .off }
    /// How long the debugger had been attached at the last pool request; nil when none was seen.
    private static var requestAge: Double?
    /// A lost request turns it on when the early pool would have come before it; a lost early request turns it off for good.
    static func earlyAutoNext(_ now: EarlyAuto, early: Bool, builtIn: Bool, age: Double?, ram: UInt64) -> EarlyAuto {
        if early { return now == .on ? .gaveUp : now }
        guard now == .off, !builtIn, let age, age > 40, earlyPoolFits(ram: ram) else { return now }
        return .on
    }
    private static func setEarlyAuto(_ next: EarlyAuto, _ why: String) {
        guard next != earlyAuto else { return }
        UserDefaults.standard.set(next.rawValue, forKey: earlyAutoKey)
        LogStore.shared.log("[jit-early-pool] rev=jit-early-auto-1 " + (next == .on ? "on from now on" : "off again, for good") + ": " + why
            + " (env.MADEIRA_JIT_EARLY_POOL = 0 in madeira.cfg keeps it off, 1 keeps it on)")
    }
    static func noteLostRequest(early: Bool) {
        setEarlyAuto(earlyAutoNext(earlyAuto, early: early, builtIn: jitFromBuiltIn, age: requestAge, ram: ProcessInfo.processInfo.physicalMemory),
                     early ? "the JIT app did not answer in the library either"
                           : "the JIT app did not answer \(Int(requestAge ?? 0)) s after it attached, so the library asks sooner")
    }
    /// JIT came from Built-in StikJIT in this app run (JITSetup.swift).
    static var jitFromBuiltIn = false

    /// Everything allocatePool reads that can differ between the library and a game's start.
    struct PoolPlan: Equatable {
        var sizeMB: Int
        var exeWindowMB = 0        // a window wider than 128 MB, measured from the game's own exe
        var oneRegion = false      // Wine Linux
        var shortMapSlot = false   // short-map-fex-arena: this start takes the 4 GB slot by itself
        var lines: [String: String] = [:]
    }
    /// check-jit-early-pool.py fails when allocatePool or its helpers read a key that is not listed here.
    static let planKeys = ["exe-window-mb", "pool-split", "pool-page-fit", "pool-pair", "pool-pair-below", "pool-pair-below-wins",
                           "pool-low", "pool-low-margin", "pool-mid", "pool-addr-probe"]
    static let planEnvKeys = ["MADEIRA_SC_PA_POOLS", "MADEIRA_SHORT_MAP_WOW_SLOT", "MADEIRA_SHORT_MAP_ALIAS", "MADEIRA_RW_ALIAS_RETRY",
                              "MADEIRA_NO_EXE_WINDOW", "MADEIRA_EXE_WINDOW_FIT", "MADEIRA_EXE_WINDOW_CARVE", "MADEIRA_EXE_WINDOW_SHORT", "MADEIRA_EPIC_EXE_WINDOW", "MADEIRA_POOL_SPLIT_AUTO",
                              "MADEIRA_POOL_WINDOW_GUARD", "MADEIRA_POOL_STRAY_KEEP", "MADEIRA_POOL_TOPUP", "MADEIRA_SHORT_MAP_ROOM"]
    /// short-map-fex-arena: what the app exports about a start. Compared as one answer (shortMapSlot), not line by line:
    /// on a usual map they change nothing about the pool, and a 32-bit game must not have to enable JIT again there.
    static let planStartKeys = ["MADEIRA_LAUNCH_32BIT", "MADEIRA_SWAP_X64_TITLE", "MADEIRA_WOW_HOLD_WINDOWS"]
    private static func currentPlan(sizeMB: Int) -> PoolPlan {
        var plan = PoolPlan(sizeMB: sizeMB, exeWindowMB: exeWindowAutoMB > 128 ? exeWindowAutoMB : 0, oneRegion: contiguousOnly)
        for key in planKeys { plan.lines[key] = MadeiraConfig.gameValue(key) ?? MadeiraConfig.get(key) }
        for name in planEnvKeys {
            plan.lines[name] = MadeiraConfig.gameValue("env." + name) ?? MadeiraConfig.get("env." + name)
                ?? getenv(name).map { String(cString: $0) }
        }
        plan.shortMapSlot = shortMapSlotAuto()
        return plan
    }

    enum EarlyMoment: Equatable { case tooSoon, now, tooLate }
    /// Not in the first 25 s (nearly every start comes by then, and works), and not after 40 s, when the
    /// answer may no longer come and the library would stand still for nothing.
    static func earlyMoment(attachedFor seconds: Double) -> EarlyMoment {
        seconds < 25 ? .tooSoon : (seconds <= 40 ? .now : .tooLate)
    }
    /// The pool counts against the app's memory from the moment it is made: 8 GB devices and up only.
    static func earlyPoolFits(ram: UInt64) -> Bool { ram >= 7_000 << 20 }

    enum EarlyVerdict: Equatable { case use, replace, askAgain }
    static func earlyVerdict(held: PoolPlan, wanted: PoolPlan, attached: Bool) -> EarlyVerdict {
        held == wanted ? .use : (attached ? .replace : .askAgain)
    }
    /// The parts of a pool span that are pool memory: the holes hold the main thread's stack and must never be unmapped.
    static func poolPieces(base: Int, size: Int, holes: [(off: Int, end: Int)]) -> [(base: Int, size: Int)] {
        var pieces: [(base: Int, size: Int)] = []
        var at = 0
        for hole in holes.sorted(by: { $0.off < $1.off }) {
            if hole.off > at { pieces.append((base: base + at, size: hole.off - at)) }
            at = max(at, hole.end)
        }
        if size > at { pieces.append((base: base + at, size: size - at)) }
        return pieces
    }

    static let earlyPoolMessage = "This game needs its JIT memory set up another way than the one Madeira prepared. "
        + "Tap Enable JIT, then press Play as soon as it is on."
    private static let poolRequestLock = NSLock()   // an early request and a start's own never overlap
    private static var earlyPool: (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int, plan: PoolPlan)?
    /// A start could not use the early pool: JIT has to be enabled again, so `ready` no longer counts it.
    private static var earlyPoolRefused = false
    /// The early request already let the debugger go: the start's own detach has nobody to ask.
    private static var earlyDetached = false
    private static var earlyPoolTried = false

    /// Called every 2 s by the library. `idle`: Madeira is in front, nothing is starting, running or downloading.
    static func takePoolEarly(idle: @autoclosure () -> Bool) {
        guard earlyPoolOn, !earlyPoolTried, !poolTaken, !jitFromBuiltIn, isDebuggerAttached() else { return }
        attachTraceLock.lock()
        let seconds = attachTrace.attachedFor(now: Date().timeIntervalSince1970)
        attachTraceLock.unlock()
        guard let seconds, earlyMoment(attachedFor: seconds) == .now,
              earlyPoolFits(ram: ProcessInfo.processInfo.physicalMemory), idle() else { return }
        earlyPoolTried = true
        // A MADEIRA_ line of madeira.cfg is not in the environment before a start, where allocatePool reads it.
        if let line = planEnvKeys.first(where: { MadeiraConfig.get("env." + $0) != nil }) {
            LogStore.shared.log("[jit-early-pool] rev=jit-early-pool-1 not taken: madeira.cfg sets env.\(line)")
            return
        }
        let sizeMB = MadeiraConfig.get("pool").flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .flatMap { (256...1152).contains($0) ? $0 : nil } ?? 896
        DispatchQueue.global(qos: .userInitiated).async {
            poolRequestLock.lock()
            defer { poolRequestLock.unlock() }
            guard !poolTaken, isDebuggerAttached() else { return }   // a start came first
            let plan = currentPlan(sizeMB: sizeMB)
            LogStore.shared.log("[jit-early-pool] rev=jit-early-pool-1 the debugger has been attached \(Int(seconds)) s and no game was started: "
                + "making the \(sizeMB)MB pool now (env.MADEIRA_JIT_EARLY_POOL = 0 leaves it to Play)")
            let started = Date()
            markPoolRequest(open: true)
            let pool = requestPool(poolSize: sizeMB << 20, early: true)
            markPoolRequest(open: false)
            guard let pool else {
                LogStore.shared.log(String(format: "[jit-early-pool] no pool after %.1f s; Play asks for its own", Date().timeIntervalSince(started)), level: .error)
                return
            }
            earlyPool = (rx: pool.rx, rw: pool.rw, size: pool.size, plan: plan)
            poolTaken = false   // held for the first start, which may still need another one
            markDetach(open: true)
            jit26_detach()
            markDetach(open: false)
            earlyDetached = true
            LogStore.shared.log(String(format: "[jit-early-pool] held %dMB after %.1f s, debugger let go; %lluMB left for Madeira",
                                       pool.size >> 20, Date().timeIntervalSince(started), jit_available_memory() >> 20), level: .success)
        }
    }

    /// Gives the early pool back, both views, so that the start's own request finds the place free.
    private static func releaseEarlyPool() {
        guard let held = earlyPool else { return }
        earlyPool = nil
        earlyPoolRefused = false
        earlyDetached = false
        let rx = Int(bitPattern: held.rx)
        var pieces = poolPieces(base: rx, size: held.size, holes: [poolHole, poolHole2].compactMap { $0 })
        var alias = Int(bitPattern: held.rw)
        let aliasEnd = alias + held.size
        if let low = poolLow { pieces.append((base: low.rx, size: low.size)); alias -= rx - low.rx }
        var kr = vm_deallocate(mach_task_self_, vm_address_t(alias), vm_size_t(aliasEnd - alias))
        for piece in pieces { kr = max(kr, vm_deallocate(mach_task_self_, vm_address_t(piece.base), vm_size_t(piece.size))) }
        LogStore.shared.log("[jit-early-pool] released (kr=\(kr))")
    }

    /// The region a debugger made but did not report: exactly the requested size, starting where a free run
    /// started before the request, and not there before. Any other change of the map is left alone.
    static func unreportedRegion(size: UInt, freeBefore: [UInt], mapped: [(base: UInt, size: UInt)]) -> UInt? {
        let hits = mapped.filter { $0.size == size && freeBefore.contains($0.base) }
        return hits.count == 1 ? hits[0].base : nil
    }

    /// This app run's pool exists. The debugger detaches right after the pool is
    /// made, by design, so from then on "no debugger attached" is the normal state.
    private(set) static var poolTaken = false

    /// madeira-bcd split pool (`pool-split = 1`): the pool offsets [off, end) that
    /// lie between its two debugger regions (the main thread's stack and our
    /// PROT_NONE placeholders). ContentView exports it as WINE_IOS_JIT_HOLE; ntdll
    /// never hands it out. nil for a pool of one region.
    private(set) static var poolHole: (off: Int, end: Int)?

    /// madeira-bcd pool-mid (`pool-mid = 1` with pool-split; off by default, so GTA's
    /// pool is untouched): a free run of 64MB or more between the split pool's two regions, taken
    /// as a third debugger region M in the same span. RDR2 on build 470: a 71MB
    /// mapping sat in the band at image load, the pool came out as 285 + 319MB around
    /// a 291MB hole holding 213MB of free space, and the image copies ran it dry
    /// (d3dcompiler_47.dll, ERR_GFX_INIT). With M, poolHole is the part below M and
    /// poolHole2 the part above it (the stack); ContentView exports it as
    /// WINE_IOS_JIT_HOLE2. nil without M.
    private(set) static var poolHole2: (off: Int, end: Int)?
    private static var poolMid: (base: vm_address_t, size: vm_address_t)?

    /// madeira-bcd pool-low (`pool-low = 1`): region C, a third debugger region below
    /// the executable window whose RW alias sits at the pool's RX->RW distance. It is
    /// not part of the pool span; ntdll carves FEX's code buffers from it first.
    /// ContentView exports it as WINE_IOS_JIT_TAIL_REGION. nil without it.
    private(set) static var poolLow: (rx: Int, size: Int)?

    /// madeira-bcd Social Club layout 2 (`env.MADEIRA_SC_PA_POOLS = 2` in the game's
    /// file or madeira.cfg; virtual_ios.c, ios_sc2_boot_holds): the RW alias goes to
    /// 0x7900000000 and [0x7000000000, +4 GB) is held PROT_NONE before anything can
    /// land there, for libcef.dll's PartitionAlloc pools; ntdll takes the hold over.
    /// The alias holds no guest pointers, so its address is free (ml1037).
    static let scLayout2Alias: vm_address_t = 0x7900000000
    private static let scLayout2Hold: vm_address_t = 0x7000000000
    private static let scLayout2HoldSize: vm_size_t = 0x100000000
    private static var scHoldTaken = false

    /// The usual RW alias hint, 0x7000000000. On a short address map (max address above 0x7000000000 and
    /// below 0x7200000000, e.g. 0x7180000000 = 454 GB) the 4 GB-aligned slot [0x7000000000, 0x7100000000) is the
    /// only one a 32-bit program's guest window can take, and an alias placed there blocks it
    /// ("[wow-window] SHORT MAP ... free only when the JIT pool is elsewhere", then Dock code 45). The alias has no
    /// placement requirement of its own (ml1037), so on such a map the hint is 0x7100000000, the 2 GB above that slot.
    /// DEFAULT OFF (187): env.MADEIRA_SHORT_MAP_ALIAS = 1 turns it on; unset or 0 keeps 0x7000000000.
    private static func defaultRwAliasHint() -> vm_address_t {
        var low: UInt64 = 0, high: UInt64 = 0
        guard MadeiraConfig.flag("MADEIRA_SHORT_MAP_ALIAS", fallback: false) || shortMapWowHoldTaken, jit_task_map_range(&low, &high),
              high > 0x7000000000, high < 0x7200000000 else { return 0x7000000000 }
        if !shortMapAliasLogged {
            shortMapAliasLogged = true
            LogStore.shared.log(String(format: "[short-map-alias] the map ends at 0x%llx: RW alias hint 0x7100000000, so the 4 GB slot at 0x7000000000 stays free for a 32-bit program's window", high))
        }
        return 0x7100000000
    }
    private static var shortMapAliasLogged = false

    /// short-map-wow-slot (fix folder fix short-map-wow-slot): `env.MADEIRA_SHORT_MAP_WOW_SLOT = 1`
    /// in a game's own config, OFF by default. On a map that ends below 0x7200000000 (0x7180000000 = 454 GB)
    /// a 32-bit program's guest window can only take [0x7000000000, +4 GB), and the RW alias landed there
    /// (Isaac 215: "JIT pool: RX=0x148000000, RW=0x7000000000", then "BOOT FAILED at stage
    /// 'guest-window-reserve'", Dock code 45). Hold that slot PROT_NONE BEFORE the pool is made, send the
    /// alias above it (defaultRwAliasHint, 0x7100000000), and tell ntdll (WINE_IOS_SHORT_MAP_WOW_HOLD),
    /// which turns the hold into the session's guest-window placeholder, or gives it back when no 32-bit
    /// program is expected. Never on a 512 GB or 63 GB map, never with Social Club layout 2.
    private static let shortMapWowHoldBase: vm_address_t = 0x7000000000
    private static let shortMapWowHoldSize: vm_size_t = 0x100000000
    private static var shortMapWowHoldTaken = false
    /// The game itself is 32-bit: its library entry is, or its Steam folder has 32-bit programs and the largest is not 64-bit.
    static func shortMapWowAuto(entryIs32: Bool, folderHas32: Bool, largestIs64: Bool) -> Bool {
        !largestIs64 && (entryIs32 || folderHas32)
    }
    /// The three lines are planStartKeys: jit-early-pool compares the answer.
    private static func shortMapSlotAuto() -> Bool {
        var low: UInt64 = 0, high: UInt64 = 0
        return shortMapWowAuto(entryIs32: getenv("MADEIRA_LAUNCH_32BIT") != nil,
                               folderHas32: (getenv("MADEIRA_WOW_HOLD_WINDOWS").map { String(cString: $0) } ?? "0") != "0",
                               largestIs64: getenv("MADEIRA_SWAP_X64_TITLE") != nil)
            && jit_task_map_range(&low, &high) && high > 0x7140000000 && high < 0x7200000000
    }
    /// The slot is taken for this start: the game's own line or the automatic answer, on a map where it can work.
    private static func wantsShortMapSlot() -> Bool {
        // short-map-slot-arena: the last source is the environment, where TestDefaults.applyForGame puts the fixes written for this game.
        let v = (MadeiraConfig.gameValue("env.MADEIRA_SHORT_MAP_WOW_SLOT") ?? MadeiraConfig.get("env.MADEIRA_SHORT_MAP_WOW_SLOT")
                 ?? getenv("MADEIRA_SHORT_MAP_WOW_SLOT").map { String(cString: $0) } ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // short-map-fex-arena: with no line of its own the slot is taken by itself for a game that is 32-bit (it cannot
        // start on such a map without it). 0 keeps it off. A 64-bit game with 32-bit helpers never gets it by itself.
        let auto = v.isEmpty && shortMapSlotAuto()
        guard v == "1" || auto, !scHoldTaken else { return false }
        let sc = (MadeiraConfig.gameValue("env.MADEIRA_SC_PA_POOLS") ?? MadeiraConfig.get("env.MADEIRA_SC_PA_POOLS") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sc.hasPrefix("2") else { return false }
        var low: UInt64 = 0, high: UInt64 = 0
        // The alias (up to ~1.1 GB) must fit above the slot: the map has to reach past 0x7140000000.
        return jit_task_map_range(&low, &high) && high > 0x7140000000 && high < 0x7200000000
    }

    /// short-map-room (fix folder fix short-map-room): with the slot held, the pool's RW alias and the
    /// emulator's arena share the 2 GB above it. An 896 MB pool leaves the arena 640 to 704 MB, and Steam alone fills
    /// 624 of them before the game starts (Undertale, Half-Life 2 on 304 and 306: "[va-scan] FAILED
    /// window=0x7154000000..0x7180000000 size=0x802000 ... STATUS_NO_MEMORY", then dockhost.exe c0000005).
    /// 384 MB leaves 1152 to 1216. The 64-bit emulator also reserves 8 MB per thread for a call table it does not use
    /// (MADEIRA_FEX_CALLRET_ELIDE); 64 KB is enough. The answer is the pool size for this start.
    /// Only for a start that takes the slot and has no pool size of its own. env.MADEIRA_SHORT_MAP_ROOM = 0 turns both off.
    static let shortMapPoolMB = 384
    private static var shortMapRoomSetCallRet = false
    static func shortMapRoom(poolMB: Int, ownSize: Bool) -> Int {
        if shortMapRoomSetCallRet { unsetenv("MADEIRA_FEX_CALLRET_RESERVE_KB"); shortMapRoomSetCallRet = false }   // the start before
        guard MadeiraConfig.flag("MADEIRA_SHORT_MAP_ROOM"), wantsShortMapSlot() else { return poolMB }
        let key = "MADEIRA_FEX_CALLRET_RESERVE_KB"
        if MadeiraConfig.gameValue("env." + key) == nil, MadeiraConfig.get("env." + key) == nil, getenv(key) == nil {
            setenv(key, "64", 1)
            shortMapRoomSetCallRet = true
        }
        let size = ownSize ? poolMB : min(poolMB, shortMapPoolMB)
        LogStore.shared.log("[short-map-room] rev=short-map-room-1 32-bit game on a short address map: JIT pool \(size)MB"
            + (ownSize ? " (its own setting kept)" : " instead of \(poolMB)MB") + ", call tables 64 KB per thread"
            + (shortMapRoomSetCallRet ? "" : " (its own setting kept)") + " (env.MADEIRA_SHORT_MAP_ROOM = 0 turns this off)")
        return size
    }

    private static func takeShortMapWowHold() {
        guard !shortMapWowHoldTaken else { return }
        unsetenv("WINE_IOS_SHORT_MAP_WOW_HOLD")
        guard wantsShortMapSlot() else { return }
        var low: UInt64 = 0, high: UInt64 = 0
        _ = jit_task_map_range(&low, &high)
        var a = shortMapWowHoldBase
        let kr = vm_allocate(mach_task_self_, &a, shortMapWowHoldSize, 0 /* VM_FLAGS_FIXED */)
        guard kr == KERN_SUCCESS, a == shortMapWowHoldBase else {
            if kr == KERN_SUCCESS { vm_deallocate(mach_task_self_, a, shortMapWowHoldSize) }
            LogStore.shared.log(String(format: "[short-map-wow] the map ends at 0x%llx but [0x%lx,+4GB) is not free (kr=%d) -- usual placement",
                                       high, Int(shortMapWowHoldBase), kr), level: .error)
            return
        }
        _ = vm_protect(mach_task_self_, a, shortMapWowHoldSize, 0, VM_PROT_NONE)
        shortMapWowHoldTaken = true
        setenv("WINE_IOS_SHORT_MAP_WOW_HOLD", String(format: "%lx", Int(shortMapWowHoldBase)), 1)
        LogStore.shared.log(String(format: "[short-map-wow] the map ends at 0x%llx: [0x%lx,+4GB) held for a 32-bit program's window; RW alias goes above it",
                                   high, Int(shortMapWowHoldBase)))
    }

    /// The alias did not fit above the held slot: give the slot back so the alias can be placed as
    /// before (the 32-bit program then fails as it did; a 64-bit game is unaffected). True if released.
    private static func dropShortMapWowHold(_ kr: kern_return_t) -> Bool {
        guard shortMapWowHoldTaken else { return false }
        vm_deallocate(mach_task_self_, shortMapWowHoldBase, shortMapWowHoldSize)
        shortMapWowHoldTaken = false
        unsetenv("WINE_IOS_SHORT_MAP_WOW_HOLD")
        LogStore.shared.log(String(format: "[short-map-wow] the RW alias did not fit above the held slot (kr=%d) -- hold released, usual placement", kr),
                            level: .error)
        return true
    }

    /// The RW alias hint: 0x7900000000 with the hold taken for layout 2, else the
    /// usual 0x7000000000.
    private static func rwAliasHint() -> vm_address_t {
        if scHoldTaken { return scLayout2Alias }
        let v = (MadeiraConfig.gameValue("env.MADEIRA_SC_PA_POOLS") ?? MadeiraConfig.get("env.MADEIRA_SC_PA_POOLS") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // [big-picture-room] The slot held since image load: this start's, or given back for any other game.
        let early = vm_address_t(madeira_early_sc2_take())
        if early != 0, !v.hasPrefix("2") {
            vm_deallocate(mach_task_self_, early, scLayout2HoldSize)
            LogStore.shared.log("[big-picture-room] this game does not use the slot held since image load: given back")
        }
        guard v.hasPrefix("2") else { return defaultRwAliasHint() }
        let earlyStatus = madeira_early_sc2_status()
        if earlyStatus >= 0 {
            LogStore.shared.log("[big-picture-room] slot asked for at image load: \(earlyStatus == 0 ? "held" : "already taken then (kr=\(earlyStatus))")")
        }
        var a = scLayout2Hold
        let kr = early == scLayout2Hold ? KERN_SUCCESS : vm_allocate(mach_task_self_, &a, scLayout2HoldSize, 0 /* VM_FLAGS_FIXED */)
        // Lost (kr=3), or won by asking early: the next launch asks at image load.
        if (kr == KERN_NO_SPACE || early != 0), MadeiraConfig.flag("MADEIRA_BIG_PICTURE_ROOM") { madeira_early_sc2_ask_next_launch() }
        guard kr == KERN_SUCCESS, a == scLayout2Hold else {
            if kr == KERN_SUCCESS { vm_deallocate(mach_task_self_, a, scLayout2HoldSize) }
            // Name the occupant: the first region at or above the hold.
            var ra = scLayout2Hold
            var rs: vm_size_t = 0
            var info = vm_region_basic_info_data_64_t()
            var cnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
            var obj: mach_port_t = 0
            let rkr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(cnt)) {
                    vm_region_64(mach_task_self_, &ra, &rs, VM_REGION_BASIC_INFO_64, $0, &cnt, &obj)
                }
            }
            LogStore.shared.log(String(format: "[sc-cef] layout 2: [0x%lx,+4GB) is not free (kr=%d; first region 0x%lx+0x%lx prot=%d/%d, region kr=%d) -- usual RW alias placement",
                                       Int(scLayout2Hold), kr, Int(ra), Int(rs), Int(info.protection), Int(info.max_protection), rkr),
                                level: .error)
            return defaultRwAliasHint()
        }
        _ = vm_protect(mach_task_self_, a, scLayout2HoldSize, 0, VM_PROT_NONE)
        scHoldTaken = true
        LogStore.shared.log(String(format: "[sc-cef] layout 2: [0x%lx,+4GB) held for libcef.dll's pools; RW alias hint 0x%lx",
                                   Int(scLayout2Hold), Int(scLayout2Alias)))
        return scLayout2Alias
    }

    /// [big-picture-room] Set before the pool request of a Steam Big Picture start.
    static var bigPictureStart = false
    static let bigPictureReopenMessage = "Another part of Madeira took the memory space Steam Big Picture needs. "
        + "Close Madeira from the app switcher, open it again and press Play."
    static let bigPictureShortMapMessage = "Steam Big Picture needs more memory space than this copy of Madeira has. "
        + "It needs Madeira installed with Memory+."

    /// Why Big Picture cannot draw in this start, or nil. Without layout 2 its web helper dies on an int3 and
    /// restarts without end, so the start stops here with words instead. Only when the game's config asks for
    /// layout 2; env.MADEIRA_BIG_PICTURE_ROOM = 0 starts it anyway, as before.
    static func bigPictureProblem(setting: String, holdTaken: Bool, mapEnd: UInt64?) -> String? {
        guard setting.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("2") else { return nil }
        if let mapEnd, mapEnd < 0x8000000000 { return bigPictureShortMapMessage }
        return holdTaken ? nil : bigPictureReopenMessage
    }

    /// Layout 2 only if the alias landed exactly at 0x7900000000; otherwise the hold
    /// goes back and the caller maps the alias the usual way (ntdll then uses layout 1).
    private static func rwAliasKeep(_ rw: vm_address_t) -> Bool {
        guard scHoldTaken, rw != scLayout2Alias else { return true }
        vm_deallocate(mach_task_self_, scLayout2Hold, scLayout2HoldSize)
        scHoldTaken = false
        LogStore.shared.log(String(format: "[sc-cef] layout 2: the RW alias landed at 0x%lx, not 0x%lx -- hold released, usual placement",
                                   Int(rw), Int(scLayout2Alias)), level: .error)
        return false
    }

    /// Layout 2's FIXED alias mapping failed: give the hold back (ntdll then uses layout 1).
    private static func rwAliasDrop(_ kr: kern_return_t) {
        guard scHoldTaken else { return }
        vm_deallocate(mach_task_self_, scLayout2Hold, scLayout2HoldSize)
        scHoldTaken = false
        LogStore.shared.log(String(format: "[sc-cef] layout 2: the RW alias could not be mapped at 0x%lx (kr=%d) -- hold released, usual placement",
                                   Int(scLayout2Alias), kr), level: .error)
    }

    /// quiet-false-errors: "[no-footprint] pool applied=false" is written on every player
    /// run, including runs that played fine (all 18 of 18 RAN Get Help reports, Nov 22), so
    /// at [ERR] it only filled crash reports (GET-HELP-LOGS-87). It stays in the log as INFO.
    /// env.MADEIRA_QUIET_FALSE_ERRORS = 0 puts it back to [ERR].
    static let quietFalseErrors = MadeiraConfig.flag("MADEIRA_QUIET_FALSE_ERRORS")
    static func noFootprintLevel(_ applied: Bool) -> LogStore.LogEntry.Level {
        applied ? .success : (quietFalseErrors ? .info : .error)
    }

    // 0 treats JIT as ready whenever CS_DEBUGGED is set, as before, without asking whether a debugger is attached.
    private static let attachCheck = MadeiraConfig.flag("MADEIRA_JIT_ATTACH_CHECK")

    /// JIT can serve a launch: CS_DEBUGGED is set, and either a debugger is
    /// attached to answer the pool request or this run's pool exists already.
    /// CS_DEBUGGED alone is not enough: it stays set after a debugger leaves, which
    /// is the state StikDebug's own app list (attach, then detach) leaves behind.
    /// ml1235: the flag is read without jit_check_debugged's log line; the library
    /// polls this every 2 s for the whole app run (and waitForDebugger every 0.5 s).
    static var ready: Bool {
        guard SigningStatus.current.debugged else { return false }
        return !attachCheck || poolTaken || isDebuggerAttached() || (earlyPool != nil && !earlyPoolRefused)
    }

    /// CS_DEBUGGED is set but nothing can answer a pool request: JIT has to be
    /// enabled again, through Madeira, before a game can start.
    static var flaggedWithoutDebugger: Bool { SigningStatus.current.debugged && !ready }

    /// ml1234: the early pool placeholder is unmapped once per app run. A launch that
    /// fails without a debugger now leaves the app up, and a second pool request
    /// unmapped the placeholder's range again, under whatever had been mapped there
    /// since (malloc, Metal, IOSurface).
    private static var earlyPoolReleased = false

    /// madeira-bcd exe-window-mb, automatic: the window a game's own fixed-base
    /// exe needs, measured from its PE header before the session starts
    /// (fixedBaseWindowMB). 0: nothing larger than the 128MB window was found.
    /// Read once by the next allocatePool, then cleared, so it never carries over
    /// to another game.
    static var exeWindowAutoMB = 0
    /// [exe-window-fit] A listed window that is smaller than the game's own exe cannot hold it. Hogwarts Legacy's list says
    /// 448 (another copy's exe); the Epic copy's needs 464, and Windows error 0xC0000018 ended the start. The larger of the
    /// two is used. A listed 128 or less still turns the wide window off. Off: env.MADEIRA_EXE_WINDOW_FIT = 0.
    static func exeWindowMB(listed: String, measured: Int, fit: Bool) -> Int {
        guard !listed.isEmpty else { return measured }
        let mb = Int(listed) ?? 0
        return fit && mb > 128 ? max(mb, measured) : mb
    }
    /// What an earlier pool request of this app run added to the window; no session has started since.
    private static var exeWindowExtension: (base: vm_address_t, size: vm_size_t)?

    /// [exe-room-after] Bytes kept free right behind a fixed-base exe, by file name. Fallout76.exe (0x140000000 to
    /// 0x1474c8000) asks for 16 MB of executable memory behind itself, 16 MB higher each time. The JIT pool began at
    /// 0x148000000, so every request near it was refused ("[alloc-fail] ... hint=0x1484c9000 size=0x1001000") and the
    /// block came at 0x70...; the game's 32-bit jump back to 0x142075673 then ended at 0x7042075673 (0xC0000005, 0.3.4).
    /// 48 MB hold two such blocks. The exe need not be a fixed-base one. Off: exe-window-mb = 128 in the game's own config.
    /// -3: the Xbox app copy starts Project76_GamePass.exe (0x140000000 to 0x14769a000), which asks the same way.
    static let roomAfterExe: [String: UInt64] = ["fallout76.exe": 48 << 20, "project76_gamepass.exe": 48 << 20]

    /// madeira-bcd: the largest executable window (MB, 16MB steps) that an exe
    /// under `folder` needs: one whose relocations are stripped (or that has no
    /// relocation directory), based in [0x140000000, 0x180000000), ending above
    /// the 128MB window. Only the first 4KB of each exe are read. nil when none
    /// needs more than 128MB.
    static func fixedBaseWindowMB(in folder: URL) -> (mb: Int, exe: String)? {
        fixedBaseWindowWalk(in: folder, limited: false).need
    }

    /// [start-scan] The same walk, with what it did (`summary`, for the log). `limited`
    /// (env.MADEIRA_START_SCAN_BG, on by default): it stops after 200000 entries or 3
    /// seconds, whichever comes first, and says so; the exes read up to then still count.
    /// Known limit: one file-system call that never returns still holds the walk (the
    /// UI stays live; the log's last line is then "exe-window walk starting").
    /// Touches no shared state, so it may run off the main thread.
    /// `main`: the largest 64-bit exe, when it is a fixed-base one ([fixed-base-check]).
    static func fixedBaseWindowWalk(in folder: URL, limited: Bool) -> (need: (mb: Int, exe: String)?, summary: String, main: FixedBaseProgram?) {
        let winBase: UInt64 = 0x140000000, ceiling: UInt64 = 0x180000000
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            return (need: nil, summary: "folder could not be opened", main: nil)
        }
        var best: (end: UInt64, exe: String)? = nil
        var largest: (bytes: Int, program: FixedBaseProgram?)? = nil
        var seen = 0
        var entries = 0
        var stopped = "end of folder"
        let started = Date()
        for case let url as URL in walker {
            entries += 1
            if limited {
                if entries > 200_000 { stopped = "entry limit 200000"; break }
                if entries % 256 == 0, Date().timeIntervalSince(started) > 3 { stopped = "time limit 3 s"; break }
            }
            guard url.pathExtension.lowercased() == "exe" else { continue }
            if limited, Date().timeIntervalSince(started) > 3 { stopped = "time limit 3 s"; break }
            seen += 1
            if seen > 256 { break }
            guard let fh = try? FileHandle(forReadingFrom: url) else { continue }
            let head = (try? fh.read(upToCount: 4096)) ?? Data()
            try? fh.close()
            let b = [UInt8](head)
            guard let image = peImage64(b) else { continue }
            let inRange = image.base >= winBase && image.base < ceiling
            let span = image.fixed && inRange
                ? FixedBaseProgram(exe: url.lastPathComponent, base: UInt(image.base), end: UInt(image.end)) : nil
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if bytes > (largest?.bytes ?? 0) { largest = (bytes: bytes, program: span) }
            // [exe-room-after] -2: Fallout76.exe keeps its relocations (Characteristics 0x22), so it is no fixed-base
            // program, yet it loads at its preferred address and needs the room all the same.
            let room = roomAfterExe[url.lastPathComponent.lowercased()]
            guard span != nil || (room != nil && inRange) else { continue }
            let end = image.end + (room ?? 0)
            if end > winBase + (128 << 20) && end > (best?.end ?? 0) {
                best = (end: end, exe: url.lastPathComponent)
            }
        }
        let summary = "entries=\(entries) exes=\(min(seen, 256)) stopped=\(seen > 256 ? "exe limit 256" : stopped)"
            + (best == nil && stopped != "end of folder" ? " (stopped early: a fixed-base exe after this point is not seen; set exe-window-mb by hand if the game needs it)" : "")
        guard let found = best else { return (need: nil, summary: summary, main: largest?.program) }
        let mb = Int((found.end - winBase + (16 << 20) - 1) >> 24) * 16
        return (need: (mb: mb, exe: found.exe), summary: summary, main: largest?.program)
    }

    /// A 64-bit exe that can only load at its own address (relocations stripped, or none).
    struct FixedBaseProgram: Equatable, Sendable { var exe: String; var base: UInt; var end: UInt }

    /// The load address of a 64-bit exe from the first 4KB of its file, and whether it can load
    /// only there. nil when it is not a 64-bit PE image.
    static func peImage64(_ b: [UInt8]) -> (base: UInt64, end: UInt64, fixed: Bool)? {
        func u16(_ o: Int) -> UInt64 { o >= 0 && o + 2 <= b.count ? UInt64(b[o]) | UInt64(b[o + 1]) << 8 : 0 }
        func u32(_ o: Int) -> UInt64 { u16(o) | u16(o + 2) << 16 }
        func u64(_ o: Int) -> UInt64 { u32(o) | u32(o + 4) << 32 }
        guard b.count >= 0x40, b[0] == 0x4d, b[1] == 0x5a else { return nil }
        let pe = Int(u32(0x3c))
        guard pe > 0, pe + 24 + 160 <= b.count, u32(pe) == 0x4550 else { return nil }
        let opt = pe + 24
        guard u16(opt) == 0x20b else { return nil }              // PE32+ only
        let base = u64(opt + 24)
        let end = base.addingReportingOverflow(u32(opt + 56))
        guard !end.overflow else { return nil }
        return (base: base, end: end.partialValue, fixed: u16(pe + 22) & 0x1 != 0 || u32(opt + 112 + 5 * 8 + 4) == 0)
    }

    // MARK: - [fixed-base-check] is a game's one possible address free in this app run?
    //
    // iOS puts the app's own memory heap at a random place each time Madeira opens. In 14 of 393 full
    // player logs (Dec 2026) it began inside [0x140000000, +128MB), and in others inside the larger range a
    // big exe needs (FF Resonance, Project DIVA, Black Ops III). It is there before any of our code runs and
    // cannot be moved, so the game's program ended with "failed to create main module ... c0000018" in that
    // app run, whatever its settings. The next app run usually has the address free: Sonic X Shadow
    // Generations (0.2.221) failed at 20:41:34 and had it at 20:42:33 on the same model of iPhone.
    // Off: env.MADEIRA_FIXED_BASE_CHECK = 0.

    enum FixedBaseVerdict: Equatable { case free, reopen(at: UInt), never(at: UInt) }

    /// `mapped`: what is mapped now, in address order, without Madeira's own holds. `windowHeld`: the
    /// 128MB at 0x140000000 were held at image load. Without that hold, Steam's helper (dockhost.exe, same
    /// preferred address) takes the address before the game's program starts, so a Dock start fails even
    /// when the program's own range is free (Hard Reset Redux). The main thread's stack (VM tag 30) is there
    /// in every app run, so opening Madeira again does not help a program that reaches it.
    static func fixedBaseVerdict(_ program: FixedBaseProgram, mapped: [(base: UInt, size: UInt, tag: UInt32)],
                                 windowHeld: Bool, dock: Bool) -> FixedBaseVerdict {
        let hits = mapped.filter { $0.base < program.end && $0.base + $0.size > program.base }
        if let stack = hits.first(where: { $0.tag == 30 }) { return .never(at: stack.base) }
        if let first = hits.first { return .reopen(at: first.base) }
        return dock && !windowHeld && program.base < 0x148000000 ? .reopen(at: 0x140000000) : .free
    }

    /// The verdict for this app run, before a session starts (the holds of image load are still in place).
    static func fixedBaseVerdict(_ program: FixedBaseProgram, dock: Bool) -> FixedBaseVerdict {
        let holds: [(UInt, UInt)] = [(UInt(madeira_early_window_base), UInt(madeira_early_window_size)),
                                     (UInt(madeira_early_pool_base), UInt(madeira_early_pool_size)),
                                     (UInt(madeira_early_poolb_base), UInt(madeira_early_poolb_size))].filter { $0.1 > 0 }
            // [jit-early-pool] given back when this game cannot use it
            + (earlyPool.map { held in poolPieces(base: Int(bitPattern: held.rx), size: held.size, holes: [poolHole, poolHole2].compactMap { $0 })
                .map { (UInt($0.base), UInt($0.size)) } } ?? [])
        var mapped: [(base: UInt, size: UInt, tag: UInt32)] = []
        var at = vm_address_t(program.base)
        while at < vm_address_t(program.end) {
            var size: vm_size_t = 0
            var depth: natural_t = 0
            var info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<Int32>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                    vm_region_recurse_64(mach_task_self_, &at, &size, &depth, $0, &count)
                }
            }
            guard kr == KERN_SUCCESS, size > 0, at < vm_address_t(program.end) else { break }
            let base = UInt(at), end = UInt(at) + UInt(size)
            if !holds.contains(where: { base >= $0.0 && end <= $0.0 + $0.1 }) {
                mapped.append((base: base, size: UInt(size), tag: info.user_tag))
            }
            at += vm_address_t(size)
        }
        return fixedBaseVerdict(program, mapped: mapped, windowHeld: madeira_early_window_base != 0, dock: dock)
    }

    /// The fixed-base program at `url`, nil when it can load anywhere (or cannot be read).
    static func fixedBaseProgram(at url: URL) -> FixedBaseProgram? {
        guard url.pathExtension.lowercased() == "exe", let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let image = peImage64([UInt8]((try? fh.read(upToCount: 4096)) ?? Data())), image.fixed,
              image.base >= 0x140000000, image.base < 0x180000000 else { return nil }
        return FixedBaseProgram(exe: url.lastPathComponent, base: UInt(image.base), end: UInt(image.end))
    }

    /// Allocate a JIT memory pool via BRK #0xf00d WITHOUT detaching the debugger.
    /// The debugger stays attached so Wine can use BRK to prepare PE code pages.
    /// Set by Wine Linux before its pool request: its arena needs one region.
    static var contiguousOnly = false

    static func allocatePool(poolSize: Int = 128 * 1024 * 1024) -> (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)? {
        poolRequestLock.lock()
        defer { poolRequestLock.unlock() }
        if let held = earlyPool {   // [jit-early-pool]
            let wanted = currentPlan(sizeMB: poolSize >> 20)
            switch earlyVerdict(held: held.plan, wanted: wanted, attached: isDebuggerAttached()) {
            case .use:
                poolFailure = nil
                earlyPool = nil
                poolTaken = true
                exeWindowAutoMB = 0
                LogStore.shared.log("[jit-early-pool] this start uses the \(held.size >> 20)MB pool made in the library", level: .success)
                return (rx: held.rx, rw: held.rw, size: held.size)
            case .askAgain:
                earlyPoolRefused = true
                poolFailure = earlyPoolMessage
                if earlyAuto == .on { setEarlyAuto(.gaveUp, "a game needs its JIT memory set up another way") }
                exeWindowAutoMB = 0
                LogStore.shared.log("[jit-early-pool] not usable for this start (held \(held.plan), wanted \(wanted)) and no debugger "
                    + "is attached: JIT has to be enabled again", level: .error)
                return nil
            case .replace:
                LogStore.shared.log("[jit-early-pool] not usable for this start (held \(held.plan), wanted \(wanted)): asking for its own")
                releaseEarlyPool()
            }
        }
        return requestPool(poolSize: poolSize, early: false)
    }

    /// `early`: from the library ([jit-early-pool]); a refusal then leaves Madeira open.
    private static func requestPool(poolSize requestedPoolSize: Int, early: Bool) -> (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)? {
        var poolSize = requestedPoolSize      // ml1036: may shrink to fit, see the hole census below
        poolFailure = nil
        LogStore.shared.log("Allocating \(poolSize / 1024 / 1024)MB JIT pool via debugger...")
        // madeira-bcd Social Club layout 2: take the [0x7000000000, +4 GB) hold
        // FIRST. Taken at alias time it lost the race on build 348 (GTA log
        // 2026-10-03 08:00: "is not free (kr=3)", the RW alias then landed at
        // 0x7014f68000 and libcef.dll's 32 GB pools had no slot -> int3): the
        // kernel hands out 0x7000000000 to the first large ANYWHERE request
        // (the debugger's pool regions, ml78/ml596). rwAliasHint() is
        // idempotent once the hold is taken; a no-op without layout 2.
        _ = rwAliasHint()
        if bigPictureStart, !early, MadeiraConfig.flag("MADEIRA_BIG_PICTURE_ROOM") {   // [big-picture-room]
            var low: UInt64 = 0, high: UInt64 = 0
            let known = jit_task_map_range(&low, &high)
            let setting = MadeiraConfig.gameValue("env.MADEIRA_SC_PA_POOLS") ?? MadeiraConfig.get("env.MADEIRA_SC_PA_POOLS") ?? ""
            if let problem = bigPictureProblem(setting: setting, holdTaken: scHoldTaken, mapEnd: known ? high : nil) {
                poolFailure = problem
                LogStore.shared.log(String(format: "[big-picture-room] start stopped: slot held=%d, map ends at 0x%llx (env.MADEIRA_BIG_PICTURE_ROOM = 0 starts it anyway)",
                                           scHoldTaken ? 1 : 0, high), level: .error)
                return nil
            }
        }
        // short-map-wow-slot: hold the 454 GB map's only guest-window slot first, for the same reason.
        takeShortMapWowHold()

        let debuggerAttached = isDebuggerAttached()
        LogStore.shared.log("[jit-debugger] attached=\(debuggerAttached ? 1 : 0) at the pool request")
        traceAttach(request: true)
        // With no debugger attached, a JIT request fails the launch with a message; 0 lets it crash the app as before.
        // CS_DEBUGGED stays set after a debugger detaches (JIT enabled by a tool
        // that attaches and leaves, or without Madeira's script), and the pool
        // request below is a BRK only a debugger can answer: with nobody attached
        // it killed the app (EXC_BREAKPOINT in jit26_prepare_region). P_TRACED says
        // whether a debugger is attached now. The handler cannot take a BRK away
        // from an attached debugger, which sees the exception first, so a wrong
        // reading costs nothing.
        if !debuggerAttached && MadeiraConfig.flag("MADEIRA_JIT_TRAP_FALLBACK") {
            jit_arm_trap_fallback()
            LogStore.shared.log("[jit-debugger] no debugger is attached although CS_DEBUGGED is set: "
                + "an unanswered pool request now fails the launch instead of crashing the app", level: .error)
        }

        // iOS-Madeira: FEX's dispatcher emit has a position-dependent encoding
        // bug — only works when the JIT pool lands at a high enough address
        // (empirically ≥ 0x119000000, so dispatcher at +0x7ffc130 has top byte
        // 0x12). When iOS allocates 0x114-0x117xxx the dispatcher's literal-
        // pool fixups silently break and execution branches to zero memory
        // before the first compiled block runs. Pre-claim ~96MB of low address
        // space to push the next ANYWHERE allocation up.
        //
        // We keep these allocations alive for the lifetime of the process —
        // freeing them could let iOS reuse them and cause aliasing issues.
        var pinChunks: [vm_address_t] = []
        let chunkSize = 16 * 1024 * 1024  // 16 MB per chunk
        // Pin until the allocation frontier crosses the mode-A threshold
        // (0x119000000) instead of a fixed 96MB. A fixed count loses the
        // ASLR lottery whenever the base slide is low (observed 2026-07-03:
        // 6 chunks ended at 0x118790000, pool landed 8.4MB short of the
        // threshold and the run fast-failed). vm_allocate is zero-fill
        // reserve-only, so extra chunks don't add resident footprint.
        // The BAD POOL check below stays as the safety net for non-
        // sequential placements.
        let pinTarget: vm_address_t = 0x119000000
        let maxChunks = 32                 // safety cap (512 MB of reservation)
        for i in 0..<maxChunks {
            var addr: vm_address_t = 0
            let kr = vm_allocate(mach_task_self_, &addr, vm_size_t(chunkSize), VM_FLAGS_ANYWHERE)
            if kr == KERN_SUCCESS {
                // ml1036: if the frontier is ALREADY past the threshold this chunk
                // pins nothing useful and costs 16MB of the scarcest VA we have
                // (the low gap must hold the pool AND the 0x140000000 window).
                if addr >= pinTarget {
                    vm_deallocate(mach_task_self_, addr, vm_size_t(chunkSize))
                    LogStore.shared.log(String(format: "JIT-pool frontier already at 0x%lx — no pin needed", Int(addr)))
                    break
                }
                pinChunks.append(addr)
                LogStore.shared.log(String(format: "JIT-pool pin chunk %d at 0x%lx (16MB)", i, Int(addr)))
                if addr + vm_address_t(chunkSize) >= pinTarget { break }
            } else {
                LogStore.shared.log("JIT-pool pin chunk \(i) FAILED kr=\(kr)", level: .error)
                break
            }
        }

        // Ask debugger to allocate RX pages (x0=0 triggers _M allocation).
        // With pin chunks claimed, this should land at a higher address.
        //
        // Two placement constraints (violating either bricks the session):
        // - LOW BOUND: FEX has a position-dependent emit bug below
        //   0x119000000 (mode A: dispatcher branches to zero memory before
        //   block 0 runs; higher-address mode B is runtime-patched in
        //   signal_arm64_ios.c init_syscall_frame).
        // - GUEST WINDOW (ml78, 2026-07-13): with the 896MB pool the kernel
        //   often places the region at 0x7000000000 — inside the guest
        //   x86-64 64GB window [0x70,0x80)G where Wine packs PE images and
        //   the fault handlers classify PCs as guest addresses. Executing
        //   pool code there hangs the first pool call silently (black
        //   screen / wallpaper-only desktop).
        // Reject bad placements and re-roll: a bad region is freed when the
        // kernel allows, otherwise kept alive as a pin.
        // ⚠️ ml596: the old claim that the next pick "must land elsewhere" is FALSE.
        // ml595 freed and re-requested three times and the kernel handed back the
        // SAME 0x7000000000 hole each time, so the retry loop is not a strategy —
        // it is three identical attempts. Failure is therefore deterministic within
        // a launch and the caller must abort rather than run without a pool. A real
        // fix needs explicit placement (hinted allocation / reserve-and-carve),
        // not a re-roll; simply pinning the bad region to force a different address
        // costs another 896MB against the 4096MB jetsam ceiling.
        // ml1034: HOLD THE EXECUTABLE WINDOW BEFORE ALLOCATING RX.
        //
        // ml977 reserved [0x140000000,0x150000000) only AFTER the RX pool was
        // allocated, so on the iPhone 18 Pro the pool got there first and the
        // reservation could only report the loss:
        //
        //   ml977: could NOT reserve the executable window (kr=3)
        //   ml977: RX pool overlaps the executable window -- RX placement, not RW,
        //          would need changing
        //   ml977: RX=[0x122000000,0x142000000)          <- contains 0x140000000
        //   ml985: preferred base 0x140000000+0x70000 REFUSED status=0xc0000018
        //
        // RDR2.exe has BASERELOC rva=0 size=0, so it CANNOT be relocated: moved
        // to 0x146a90000, every absolute pointer in it stayed behind. Its TLS
        // AddressOfCallBacks still read 0x1432ba978 (relocated it would be
        // 0x14954a978), call_tls_callbacks walked that stale array and called
        // garbage:
        //
        //   CompileBlock: REFUSING low/invalid RIP=0x170
        //   [redeliv] 2000 identical redeliveries pc=0x0 -- unrecoverable host
        //             fault misdelivered to guest -> terminating
        //
        // The diagnosis was already in our own log; only the ORDER was wrong. So
        // reserve first: the debugger's allocator cannot hand back a range that
        // is already mapped, which removes the collision without naming an RX
        // address ourselves. Failure is still never fatal -- we log and continue
        // exactly as before, and MADEIRA_NO_EXE_WINDOW=1 skips it.
        let firstPoolRequest = shortWindowPossible   // [exe-window-short]
        shortWindowPossible = false
        let exeWinBase: vm_address_t = 0x140000000
        // ml1037: 128MB, not 256MB. The census on the iPhone 18 Pro read
        //   0x12067c000+505MB | [window 256MB] | 0x150000000+500MB | 0x16fa24000+261MB
        // i.e. the window itself was what split the low gap into pieces too small
        // for the pool, and the 496MB pool that did fit ran out mid-load
        // ("EXEC ALLOC FAILED ... JIT pool exhausted", exit 0xc000012d: 406MB of
        // image copies + 64MB of live code buffers). Halving the window gives the
        // hole above it ~628MB contiguous. The largest fixed-base image we ship
        // against ends at +117MB; ntdll hands the window to the first fixed map
        // of >=64MB that fits, and reads the size from WINE_IOS_EXE_WINDOW.
        var exeWinSize: vm_address_t = 0x8000000           // 128MB
        // madeira-bcd exe-window-mb: a fixed-base main image larger than the window
        // cannot load at all. The Adventures of Elliot's Elliot-Win64-Shipping.exe
        // is 473MB with its relocations stripped (characteristics 0x23): the 128MB
        // window could not hold it, the pool started at 0x148000000, and the loader
        // failed with "failed to create main module ... c0000018". MapleStory.exe
        // (183MB, issue #329) is the same case. `exe-window-mb = N` in the game's
        // own file (or madeira.cfg) widens the window to N MB once the early pool
        // placeholder above it is released (below), so the pool is placed above the
        // image instead.
        // Unset, the size measured from the game's own fixed-base exe before the session
        // (exeWindowAutoMB, Madeira Dock launches) is used; 128 or less turns that off.
        let exeWinWantedMB: Int = {
            let autoMB = exeWindowAutoMB
            exeWindowAutoMB = 0
            let text = (MadeiraConfig.gameValue("exe-window-mb") ?? MadeiraConfig.get("exe-window-mb") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let fit = MadeiraConfig.early("MADEIRA_EXE_WINDOW_FIT", old: nil) != "0"
            let mb = exeWindowMB(listed: text, measured: autoMB, fit: fit)
            if let listed = Int(text), mb != listed {
                LogStore.shared.log("[exe-window-fit] exe-window-mb = \(listed) is too small for this game's exe: \(mb) MB used")
            }
            guard mb > 128 else { return 0 }
            return min(mb, 960)                             // the window must end below 0x180000000
        }()
        if !poolTaken, let old = exeWindowExtension {
            vm_deallocate(mach_task_self_, old.base, old.size)
            exeWindowExtension = nil
        }
        func overlapsExeWindow(_ base: vm_address_t, _ len: vm_address_t) -> Bool {
            return base < exeWinBase + exeWinSize && base + len > exeWinBase
        }
        let skipWindow = (MadeiraConfig.early("MADEIRA_NO_EXE_WINDOW", old: ProcessInfo.processInfo.environment["MADEIRA_NO_EXE_WINDOW"]).map { $0 != "0" } ?? false)
        var windowHeld = false
        if !skipWindow && madeira_early_window_base == UInt(exeWinBase) && madeira_early_window_size == UInt(exeWinSize) {
            // ml1040: already held since image load (JITAllocator.c constructor).
            windowHeld = true
            setenv("WINE_IOS_EXE_WINDOW", String(format: "%lx:%lx", Int(exeWinBase), Int(exeWinSize)), 1)
            LogStore.shared.log("ml1040: executable window [0x140000000,+128MB) held since image load", level: .success)
        } else if !skipWindow {
            var winAddr: vm_address_t = exeWinBase
            let krWin = vm_allocate(mach_task_self_, &winAddr, vm_size_t(exeWinSize), 0 /* VM_FLAGS_FIXED */)
            if krWin == KERN_SUCCESS && winAddr == exeWinBase {
                windowHeld = true
                setenv("WINE_IOS_EXE_WINDOW", String(format: "%lx:%lx", Int(exeWinBase), Int(exeWinSize)), 1)
                LogStore.shared.log("ml1034: reserved executable window [0x140000000,0x150000000) BEFORE "
                    + "RX allocation - a fixed-base main image can now load where it must; "
                    + "ntdll releases it on demand", level: .success)
            } else {
                if krWin == KERN_SUCCESS { vm_deallocate(mach_task_self_, winAddr, vm_size_t(exeWinSize)) }
                LogStore.shared.log("ml1034: could NOT reserve the executable window (kr=\(krWin)) BEFORE "
                    + "RX - something else already holds 0x140000000; a non-relocatable image will be "
                    + "displaced and its absolute pointers will be stale", level: .error)
                // ml1097: NAME the occupant. The ml1095 build hit this on every launch
                // (0x140000000+88MB taken before the image-load constructor ran)
                // and nothing said what it was.
                var pa = vm_address_t(exeWinBase)
                var ps: vm_size_t = 0
                var pinfo = vm_region_basic_info_data_64_t()
                var pcnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
                var pobj: mach_port_t = 0
                let pkr = withUnsafeMutablePointer(to: &pinfo) {
                    $0.withMemoryRebound(to: Int32.self, capacity: Int(pcnt)) {
                        vm_region_64(mach_task_self_, &pa, &ps, VM_REGION_BASIC_INFO_64, $0, &pcnt, &pobj)
                    }
                }
                var depth: natural_t = 0
                var sinfo = vm_region_submap_info_data_64_t()
                var scnt = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<Int32>.size)
                var sa = vm_address_t(exeWinBase)
                var ss: vm_size_t = 0
                _ = withUnsafeMutablePointer(to: &sinfo) {
                    $0.withMemoryRebound(to: Int32.self, capacity: Int(scnt)) {
                        vm_region_recurse_64(mach_task_self_, &sa, &ss, &depth, $0, &scnt)
                    }
                }
                var dl = Dl_info()
                let named = dladdr(UnsafeRawPointer(bitPattern: UInt(exeWinBase)), &dl) != 0
                let image = named && dl.dli_fname != nil ? String(cString: dl.dli_fname) : "(no dyld image)"
                LogStore.shared.log(String(format: "ml1097: occupant of 0x140000000: region 0x%lx+%luMB prot=%d/%d (kr=%d) user_tag=%u share=%d resident=%u pages; %@",
                                           Int(pa), Int(ps >> 20), pinfo.protection, pinfo.max_protection, pkr,
                                           sinfo.user_tag, Int(sinfo.share_mode), sinfo.pages_resident, image), level: .error)
                // [win-occupants] what sat in the window at image load, before any of our code ran
                // (the ml1097 line above is read later and may differ).
                var occ = madeira_early_win_occ
                let occN = Int(madeira_early_win_occ_n)
                if occN == 0 {
                    LogStore.shared.log("[win-occupants] at image load: none recorded (the window claim did not fail then, or the scan found nothing)")
                }
                // [exe-window-short] the whole 128MB is lost, but its start is often still free: keep
                // [0x140000000, first occupant) for the game's own fixed-base program.
                let short = MadeiraConfig.early("MADEIRA_EXE_WINDOW_SHORT", old: ProcessInfo.processInfo.environment["MADEIRA_EXE_WINDOW_SHORT"])
                if short == "1" || (short != "0" && epicBehindHelper(end: exeWinBase + exeWinSize, occupantFound: pkr == KERN_SUCCESS, occupant: pa)) {   // 1: hold the free start of a window that something else sits in; unset: only for an Epic game that needs it (epic-exe-window)
                    holdShortExeWindow(base: exeWinBase, end: exeWinBase + exeWinSize, occupantFound: pkr == KERN_SUCCESS,
                                       occupant: pa, firstRequest: firstPoolRequest)
                }
                for i in 0..<min(occN, 6) {
                    let o = withUnsafePointer(to: &occ) { $0.withMemoryRebound(to: madeira_win_occ.self, capacity: 6) { $0[i] } }
                    LogStore.shared.log(String(format: "[win-occupants] at image load: 0x%lx+%luKB tag=%u prot=%u",
                                               Int(o.base), Int(o.size >> 10), o.tag, o.prot), level: .error)
                }
            }
        }

        // [main-stack-move] what the startup stack move did (JITAllocator.c); "off" when not asked for.
        let msmNote = String(cString: madeira_stack_move_note())
        if msmNote != "off" { LogStore.shared.log("[main-stack-move] \(msmNote)", level: msmNote.hasPrefix("moved") ? .success : .error) }
        let goodLow = 0x119000000
        let guestLo = 0x7000000000
        let guestHi = 0x8000000000

        // ml1036: HOLE CENSUS, then size the pool to what can actually be placed.
        //
        // ml1034 held the window first, and the very next launch could not place
        // the pool at all: three identical "BAD POOL placement 0x7000000000"
        // and an abort. The debugger's allocator is first-fit with no address
        // hint, and on this phone the usable low gap is small -- from the slide-
        // dependent frontier (0x11ed.. to 0x1258.. observed) up to the window.
        // With the frontier at 0x1223d0000 that is 460MB: a 512MB pool does not
        // fit, so the kernel falls through to the guest window, which we refuse.
        // Before ml1034 the same launch would have "worked" by swallowing
        // 0x140000000 and then killing any fixed-base game -- so the choice is
        // between a smaller pool and a run that cannot survive. Measure the
        // holes, log them, and take the largest pool that fits.
        // ml1040: the run directly above the window has been held since image load
        // so that nothing of ours could land in it. Release it now -- the very
        // next allocation of this size is the debugger's.
        var plugs: [(vm_address_t, vm_size_t)] = []
        // madeira-bcd split pool switch (see SPLIT POOL below); the census reads it too.
        // Wine Linux (ObeliskLinux.swift) maps the pool as one arena: never split it.
        let splitSet = contiguousOnly ? "0" : (MadeiraConfig.gameValue("pool-split") ?? MadeiraConfig.get("pool-split") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if contiguousOnly { LogStore.shared.log("[pool-split] Wine Linux session: one contiguous region, no split") }
        // [pool-split-auto] Test 18 reports: ~90 of 120 shrunk pools came from games with no
        // pool-split line; with it the same phones got 864-880MB (single run above the
        // window is only 560-631MB, the main thread's stack sits in it). Unset now means
        // on; the split only acts when the single pool would not fit ("no split needed"
        // otherwise). An explicit pool-split = 0 (game or madeira.cfg) still wins.
        let splitAuto = splitSet.isEmpty
            && (MadeiraConfig.early("MADEIRA_POOL_SPLIT_AUTO", old: ProcessInfo.processInfo.environment["MADEIRA_POOL_SPLIT_AUTO"]).map { $0 != "0" } ?? true)
        let splitValue = splitAuto ? "1" : splitSet
        if splitAuto {
            LogStore.shared.log("[pool-split-auto] pool-split is not set: on for this launch (a line pool-split = 0, or env.MADEIRA_POOL_SPLIT_AUTO = 0, turns this off)")
        }
        // Opt-in: keep page-sized remainders in A/B instead of discarding up to
        // 16MB from each free run. The requested A+B budget and region C stay unchanged.
        let pageFit = ["1", "on", "true", "yes"].contains(splitValue)
            && ["1", "on", "true", "yes"].contains((MadeiraConfig.gameValue("pool-page-fit")
                ?? MadeiraConfig.get("pool-page-fit") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        if pageFit {
            LogStore.shared.log("[pool-split] page-fit=1: A/B requests fit 16KB pages within the requested \(requestedPoolSize >> 20)MB budget; C retains pool-low-margin")
        }
        // madeira-bcd pool-pair (below): region A's run and the size the single-region
        // pool would have had, for the check after the request.
        var pairA: (base: vm_address_t, size: vm_address_t)? = nil
        var pairSingle = 0
        var pairBelow = false   // pool-pair-below: A below the window, B above it
        let pairBelowOn = ["1", "on", "true", "yes"].contains((MadeiraConfig.gameValue("pool-pair-below")
            ?? MadeiraConfig.get("pool-pair-below") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        // pool-pair-below-wins (opt-in, `pool-pair-below-wins = 1` with pool-pair-below = 1; default off): the below
        // pair is also tried when a pair ABOVE the window was found, and replaces it when it is larger. Demon Slayer
        // Hinokami Chronicles 215 (iPhone18,1, 2 player logs): "pair above the window: A=0x161000000+192MB
        // B=0x16e0a0000+272MB total=464MB (single best was 304MB at 0x12c118000, below the window ...)" then
        // "[jit-pool] EXHAUSTED"; the below pair (that 304-336 MB run + the ~288 MB run above) was never considered
        // because the pair above existed. Off: pool-pair-below-wins = 0 (or unset) = 215 behaviour.
        let pairBelowWins = pairBelowOn && ["1", "on", "true", "yes"].contains((MadeiraConfig.gameValue("pool-pair-below-wins")
            ?? MadeiraConfig.get("pool-pair-below-wins") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        // [pool-b-hold-next] this game asks the next start of Madeira to hold region B's run from image load
        // (JITAllocator.c); any other game takes the request away. Off: env.MADEIRA_POOL_B_HOLD_NEXT unset or 0.
        let holdNext = MadeiraConfig.early("MADEIRA_POOL_B_HOLD_NEXT", old: nil)?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        let holdMarked = madeira_early_poolb_next_launch(holdNext ? 1 : 0) == 1
        if holdNext {
            LogStore.shared.log("[pool-b-hold-next] rev=1 this start: \(madeira_early_poolb_state == 1 ? "held since image load" : "not held"); next start of Madeira: \(holdMarked ? "will hold it" : "the marker could not be written") (env.MADEIRA_POOL_B_HOLD_NEXT = 0 turns this off)")
        }
        let earlyPoolBase = vm_address_t(madeira_early_pool_base)
        let earlyPoolSize = vm_address_t(madeira_early_pool_size)
        // exe-window-carve (LEGO Batman LotDK 215 log, Metaphor Dock run): the widening
        // below runs AFTER the placeholder is unmapped, so anything that maps first-fit in
        // between lands at 0x148000000 ("first blocker ... region 0x148000000+4096KB
        // user_tag=2", malloc). With env.MADEIRA_EXE_WINDOW_CARVE = 1 the part of the
        // placeholder the window needs is never unmapped: it becomes the extension.
        // Off by default. placeholderState is for the log line after a failed widen.
        let carveOn = (MadeiraConfig.early("MADEIRA_EXE_WINDOW_CARVE", old: ProcessInfo.processInfo.environment["MADEIRA_EXE_WINDOW_CARVE"]).map { $0 != "0" } ?? false)
        let carveWanted: vm_address_t = (exeWinWantedMB > 0 && windowHeld && vm_address_t(exeWinWantedMB) << 20 > exeWinSize)
            ? (vm_address_t(exeWinWantedMB) << 20) - exeWinSize : 0
        var carvedExt: vm_address_t = 0
        var placeholderState = "never obtained at image load (ml1040)"
        if earlyPoolBase != 0 && earlyPoolReleased {
            placeholderState = "already released by an earlier pool request in this app run (ml1234)"
            LogStore.shared.log(String(format: "ml1234: the early pool placeholder 0x%lx+%luMB was released by an earlier pool request in this run; not unmapped again",
                                       Int(earlyPoolBase), Int(earlyPoolSize >> 20)))
        } else if earlyPoolBase != 0 {
            placeholderState = String(format: "released just now (0x%lx+%luMB)", Int(earlyPoolBase), Int(earlyPoolSize >> 20))
            if carveOn && carveWanted > 0 && earlyPoolBase == exeWinBase + exeWinSize && earlyPoolSize > carveWanted {
                vm_deallocate(mach_task_self_, earlyPoolBase + carveWanted, vm_size_t(earlyPoolSize - carveWanted))
                carvedExt = carveWanted
                LogStore.shared.log(String(format: "[exe-window-carve] rev=1 kept 0x%lx+%luMB of the early pool placeholder as the window's extension; released the rest 0x%lx+%luMB",
                                           Int(earlyPoolBase), Int(carveWanted >> 20), Int(earlyPoolBase + carveWanted),
                                           Int((earlyPoolSize - carveWanted) >> 20)), level: .success)
            } else {
                if carveOn && carveWanted > 0 {
                    LogStore.shared.log(String(format: "[exe-window-carve] rev=1 on, but not used: placeholder 0x%lx+%luMB does not start at the window's end 0x%lx or is not larger than the %luMB the window needs",
                                               Int(earlyPoolBase), Int(earlyPoolSize >> 20), Int(exeWinBase + exeWinSize),
                                               Int(carveWanted >> 20)), level: .error)
                }
                vm_deallocate(mach_task_self_, earlyPoolBase, vm_size_t(earlyPoolSize))
            }
            earlyPoolReleased = true
            LogStore.shared.log(String(format: "ml1040: released the early pool placeholder 0x%lx+%luMB for the debugger",
                                       Int(earlyPoolBase), Int(earlyPoolSize >> 20)))
            // [pool-b-hold] (JITAllocator.c): the run above the main thread's stack, held
            // since image load so nothing lands where pool-split's region B goes.
            if madeira_early_poolb_base != 0 {
                vm_deallocate(mach_task_self_, vm_address_t(madeira_early_poolb_base), vm_size_t(madeira_early_poolb_size))
                LogStore.shared.log(String(format: "[pool-b-hold] rev=pool-b-hold-2 released 0x%lx+%luMB (held since image load for region B; on through madeira.cfg pool-b-hold = 1 or the last game's env.MADEIRA_POOL_B_HOLD_NEXT = 1)",
                                           Int(madeira_early_poolb_base), Int(madeira_early_poolb_size >> 20)))
            } else if madeira_early_poolb_state == 2 {
                LogStore.shared.log(String(format: "[pool-b-hold] rev=pool-b-hold-2 on, but nothing was held at image load: no free run of 64MB or more within 8 regions above 0x%lx, below 0x180000000",
                                           Int(madeira_early_intruder_base)), level: .error)
            } else if madeira_early_poolb_state == 3 {
                LogStore.shared.log("[pool-b-hold] rev=pool-b-hold-2 on, but skipped: the placeholder was taken above a blocking mapping (early-pool-above), so there is no run above the stack to hold")
            }
            // madeira-bcd: what the placeholder ran into at image load. Normally the
            // main thread's stack (VM tag 30); anything else that low splits the pool.
            if madeira_early_intruder_base != 0 {
                LogStore.shared.log(String(format: "ml1135: the placeholder ended at the mapping 0x%lx+%luMB (VM tag %u, prot %u), already there at image load",
                                           Int(madeira_early_intruder_base), Int(madeira_early_intruder_size >> 20),
                                           madeira_early_intruder_tag, madeira_early_intruder_prot))
            }
        } else {
            LogStore.shared.log("ml1040: no early pool placeholder was obtained — placement is left to chance", level: .error)
            // ml1135: what was already mapped above the window at image load (user_tag
            // is the VM_MEMORY_* allocation tag; 0 = untagged anonymous memory).
            if madeira_early_intruder_base != 0 {
                LogStore.shared.log(String(format: "ml1135: the placeholder was blocked at image load by a mapping at 0x%lx+%luMB (VM tag %u, prot %u) -- this is what shrinks the JIT pool",
                                           Int(madeira_early_intruder_base), Int(madeira_early_intruder_size >> 20),
                                           madeira_early_intruder_tag, madeira_early_intruder_prot), level: .error)
            }
        }
        // madeira-bcd exe-window-mb (see above): the placeholder above the window was
        // just released, so the run directly above it is free; take the extension
        // before the census and the pool request see it. Fails visibly, never fatally:
        // the window then stays 128MB, as without the setting.
        if exeWinWantedMB > 0 && windowHeld && carvedExt > 0 {
            // exe-window-carve: the extension has been held since image load (PROT_NONE).
            exeWindowExtension = (base: exeWinBase + exeWinSize, size: vm_size_t(carvedExt))
            exeWinSize += carvedExt
            setenv("WINE_IOS_EXE_WINDOW", String(format: "%lx:%lx", Int(exeWinBase), Int(exeWinSize)), 1)
            LogStore.shared.log(String(format: "[exe-window] widened to [0x%lx,0x%lx) %luMB for a large fixed-base image "
                + "(exe-window-carve: kept from the placeholder); the pool is placed above it", Int(exeWinBase),
                Int(exeWinBase + exeWinSize), Int(exeWinSize >> 20)), level: .success)
        } else if exeWinWantedMB > 0 && windowHeld {
            let wanted = vm_address_t(exeWinWantedMB) << 20
            var ext = exeWinBase + exeWinSize
            let extSize = wanted - exeWinSize
            let kr = vm_allocate(mach_task_self_, &ext, vm_size_t(extSize), 0 /* VM_FLAGS_FIXED */)
            if kr == KERN_SUCCESS && ext == exeWinBase + exeWinSize {
                vm_protect(mach_task_self_, ext, vm_size_t(extSize), 0, VM_PROT_NONE)
                exeWindowExtension = (base: ext, size: vm_size_t(extSize))
                exeWinSize = wanted
                setenv("WINE_IOS_EXE_WINDOW", String(format: "%lx:%lx", Int(exeWinBase), Int(exeWinSize)), 1)
                LogStore.shared.log(String(format: "[exe-window] widened to [0x%lx,0x%lx) %luMB for a large fixed-base image "
                    + "(exe-window-mb); the pool is placed above it", Int(exeWinBase), Int(exeWinBase + exeWinSize),
                    Int(exeWinSize >> 20)), level: .success)
            } else {
                if kr == KERN_SUCCESS { vm_deallocate(mach_task_self_, ext, vm_size_t(extSize)) }
                LogStore.shared.log(String(format: "[exe-window] could NOT widen the window to %dMB (kr=%d): something already "
                    + "holds [0x%lx,0x%lx) -- it stays 128MB, and an image larger than that cannot load at its base",
                    exeWinWantedMB, kr, Int(exeWinBase + exeWinSize), Int(exeWinBase) + (exeWinWantedMB << 20)), level: .error)
                // ml-er4: name the first mapping in the wanted run, as ml1097 does for 0x140000000
                // (log only). vm_region_64 gives the region at or above the start address.
                let wantEnd = exeWinBase + wanted
                var ba = exeWinBase + exeWinSize
                var bs: vm_size_t = 0
                var binfo = vm_region_basic_info_data_64_t()
                var bcnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
                var bobj: mach_port_t = 0
                let bkr = withUnsafeMutablePointer(to: &binfo) {
                    $0.withMemoryRebound(to: Int32.self, capacity: Int(bcnt)) {
                        vm_region_64(mach_task_self_, &ba, &bs, VM_REGION_BASIC_INFO_64, $0, &bcnt, &bobj)
                    }
                }
                if bkr == KERN_SUCCESS && ba < wantEnd {
                    var bdepth: natural_t = 0
                    var bsinfo = vm_region_submap_info_data_64_t()
                    var bscnt = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<Int32>.size)
                    var bsa = ba
                    var bss: vm_size_t = 0
                    _ = withUnsafeMutablePointer(to: &bsinfo) {
                        $0.withMemoryRebound(to: Int32.self, capacity: Int(bscnt)) {
                            vm_region_recurse_64(mach_task_self_, &bsa, &bss, &bdepth, $0, &bscnt)
                        }
                    }
                    var bdl = Dl_info()
                    let bnamed = dladdr(UnsafeRawPointer(bitPattern: UInt(ba)), &bdl) != 0
                    let bimage = bnamed && bdl.dli_fname != nil ? String(cString: bdl.dli_fname) : "(no dyld image)"
                    let gap = ba > exeWinBase + exeWinSize ? ba - (exeWinBase + exeWinSize) : 0
                    LogStore.shared.log(String(format: "[exe-window] ml-er4: first blocker in [0x%lx,0x%lx): region 0x%lx+%luKB prot=%d/%d "
                        + "user_tag=%u share=%d, %luMB above the window's end (the window could grow to %luMB); %@",
                        Int(exeWinBase + exeWinSize), Int(wantEnd), Int(ba), Int(bs >> 10), binfo.protection,
                        binfo.max_protection, bsinfo.user_tag, Int(bsinfo.share_mode), Int(gap >> 20),
                        Int((exeWinSize + gap) >> 20), bimage), level: .error)
                } else {
                    LogStore.shared.log(String(format: "[exe-window] ml-er4: no mapping found in [0x%lx,0x%lx) (vm_region kr=%d, next region 0x%lx); "
                        + "the failure (kr=%d) is not an occupant", Int(exeWinBase + exeWinSize), Int(wantEnd), bkr, Int(ba), kr), level: .error)
                }
                // exe-window-carve: which case this was (log only). "released just now" and
                // still blocked = something mapped in the microseconds between unmap and
                // widen; "earlier pool request" = a launch before this one in the same app run.
                LogStore.shared.log("[exe-window] ml-er4b: early pool placeholder " + placeholderState
                    + (carveOn ? "; exe-window-carve on" : "; exe-window-carve off (env.MADEIRA_EXE_WINDOW_CARVE = 1 keeps the window's part)"),
                    level: .error)
            }
        } else if exeWinWantedMB > 0 {
            LogStore.shared.log("[exe-window] exe-window-mb = \(exeWinWantedMB) ignored: the executable window is not held", level: .error)
        }
        let windowGuard = !windowHeld && !skipWindow
            && (MadeiraConfig.early("MADEIRA_POOL_WINDOW_GUARD", old: ProcessInfo.processInfo.environment["MADEIRA_POOL_WINDOW_GUARD"]).map { $0 != "0" } ?? true)
        if windowGuard {
            LogStore.shared.log("[pool-window-guard] the executable window is not held: the census skips it and its free part is plugged during the pool request (env.MADEIRA_POOL_WINDOW_GUARD = 0 turns this off)")
        }
        do {
            var holes: [(base: vm_address_t, size: vm_address_t)] = []
            var addr = vm_address_t(goodLow)
            var prevEnd = vm_address_t(goodLow)
            while addr < vm_address_t(guestLo) {
                var rsize: vm_size_t = 0
                var info = vm_region_basic_info_data_64_t()
                var cnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
                var obj: mach_port_t = 0
                let kr = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: Int32.self, capacity: Int(cnt)) {
                        vm_region_64(mach_task_self_, &addr, &rsize, VM_REGION_BASIC_INFO_64, $0, &cnt, &obj)
                    }
                }
                if kr != KERN_SUCCESS { break }
                let start = min(addr, vm_address_t(guestLo))
                if start > prevEnd {
                    // [pool-window-guard] the window was not held (something else sits in
                    // it): never count its free part as a pool hole, or the pool lands on
                    // 0x140000000 and is rejected (Project Playtime, run #2).
                    var parts: [(vm_address_t, vm_address_t)] = [(prevEnd, start)]
                    if windowGuard {
                        let wEnd = exeWinBase + exeWinSize
                        parts = parts.flatMap { (lo, hi) -> [(vm_address_t, vm_address_t)] in
                            guard lo < wEnd && hi > exeWinBase else { return [(lo, hi)] }
                            return [(lo, min(hi, exeWinBase)), (max(lo, wEnd), hi)].filter { $0.1 > $0.0 }
                        }
                    }
                    for (lo, hi) in parts where hi - lo >= 64 << 20 { holes.append((lo, hi - lo)) }
                }
                prevEnd = max(prevEnd, addr + vm_address_t(rsize))
                addr = prevEnd
            }
            let desc = holes.map { String(format: "0x%lx+%luMB", Int($0.base), Int($0.size >> 20)) }.joined(separator: " ")
            LogStore.shared.log("ml1036: free holes >=64MB in [0x119000000,0x7000000000) with the window held: "
                + (desc.isEmpty ? "NONE" : desc))
            // [pool-occupants] LOG ONLY (env.MADEIRA_POOL_OCCUPANTS = 0 turns it off). The census names the free
            // holes but not what fills the gaps between them: RE4 had three holes on 0.2.99 and two smaller ones on
            // 0.2.101 (about 400-500 MB more mapped at launch) and nothing says what maps it. List the mappings of
            // 8 MB or more in [0x119000000, 0x180000000) with their VM tag, protection and resident pages (the
            // first 24), so the next sweep can compare two builds. Read-only: vm_region_recurse_64, no allocation.
            if MadeiraConfig.early("MADEIRA_POOL_OCCUPANTS", old: ProcessInfo.processInfo.environment["MADEIRA_POOL_OCCUPANTS"]) != "0" {
                var oa = vm_address_t(goodLow)
                var logged = 0
                while oa < 0x180000000 && logged < 24 {
                    var osz: vm_size_t = 0
                    var odepth: natural_t = 0
                    var oinfo = vm_region_submap_info_data_64_t()
                    var ocnt = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<Int32>.size)
                    let okr = withUnsafeMutablePointer(to: &oinfo) {
                        $0.withMemoryRebound(to: Int32.self, capacity: Int(ocnt)) {
                            vm_region_recurse_64(mach_task_self_, &oa, &osz, &odepth, $0, &ocnt)
                        }
                    }
                    if okr != KERN_SUCCESS || oa >= 0x180000000 { break }
                    if osz >= 8 << 20 {
                        LogStore.shared.log(String(format: "[pool-occupants] 0x%lx+%luMB tag=%u prot=%d/%d share=%d resident=%u pages",
                                                   Int(oa), Int(osz >> 20), oinfo.user_tag, oinfo.protection, oinfo.max_protection,
                                                   Int(oinfo.share_mode), oinfo.pages_resident))
                        logged += 1
                    }
                    oa += osz
                }
            }
            let largest = holes.map { $0.size }.max() ?? 0
            // madeira-bcd pool-pair (pool-split only): two runs ABOVE the window, split
            // only by the main thread's stack, can beat the largest single run when that
            // one lies BELOW the window, where the pool cannot split ("the gap would
            // hold the executable window"). GTA V build 364, 21:00 and 23:47: 470MB below
            // vs 369+331MB / 436+327MB above -> a 464MB pool and "[jit-pool] EXHAUSTED";
            // the pair gives 688 / 752MB. Region A takes the run above the window (every
            // lower run that could hold it is plugged, so first-fit lands there) and
            // takeSecondRegion then takes B exactly as for any split pool. Used only when
            // the pair is larger than the single-region pool;
            // `pool-pair = 0` in the game's file or madeira.cfg turns it off.
            // madeira-bcd: also when the single pool lands ABOVE the window, in the
            // higher of two runs there. takeSecondRegion only looks above the pool, so
            // the lower run was lost: The Adventures of Elliot (480MB window) got a
            // 288MB pool at 0x16d848000+295MB while 0x15e000000+240MB sat unused below
            // it, and FEX rebuilt its code cache 2,329 times in five minutes. Region A
            // may now be any run of 128MB or more: B continues the same pool span.
            let pairOff = ["0", "off", "false", "no"].contains((MadeiraConfig.gameValue("pool-pair")
                ?? MadeiraConfig.get("pool-pair") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            let ceiling: vm_address_t = 0x180000000           // SHARED_REGION_BASE_ARM64, as takeSecondRegion
            let singleFit = largest < vm_address_t(poolSize)
                ? poolRunSize(available: largest, wanted: vm_address_t(poolSize), pageFit: pageFit)
                : vm_address_t(poolSize)
            if ["1", "on", "true", "yes"].contains(splitValue) && windowHeld && !pairOff && singleFit < vm_address_t(poolSize) {
                // Where the single-region request lands: first-fit, past ml1040's plugs
                // (holes below the placeholder, only when a hole above it fits).
                let steered = earlyPoolBase != 0 && holes.contains { $0.base + $0.size > earlyPoolBase && $0.size >= singleFit }
                let singleAt = holes.first(where: { $0.size >= singleFit && !(steered && $0.base + $0.size <= earlyPoolBase) })
                if let s = singleAt {
                    var best = singleFit
                    var bestB: (base: vm_address_t, size: vm_address_t) = (base: 0, size: 0)
                    for run in holes where run.base >= exeWinBase + exeWinSize && run.base < ceiling {
                        let aFit = min(poolRunSize(available: min(run.size, ceiling - run.base),
                                                  wanted: vm_address_t(poolSize), pageFit: pageFit), vm_address_t(poolSize))
                        guard aFit >= 128 << 20, aFit < vm_address_t(poolSize) else { continue }
                        // B as takeSecondRegion picks it: the largest run in [A's end, ceiling),
                        // the rest of A's own run included.
                        let aEnd = run.base + aFit
                        var bRun: (base: vm_address_t, size: vm_address_t) = (base: aEnd, size: min(run.base + run.size, ceiling) - aEnd)
                        for h in holes where h.base > run.base && h.base < ceiling && min(h.base + h.size, ceiling) - h.base > bRun.size {
                            bRun = (base: h.base, size: min(h.base + h.size, ceiling) - h.base)
                        }
                        let bFit = poolRunSize(available: bRun.size, wanted: vm_address_t(poolSize) - aFit, pageFit: pageFit)
                        if bFit >= 64 << 20 && aFit + bFit > best {
                            best = aFit + bFit
                            pairA = (base: run.base, size: aFit)
                            bestB = (base: bRun.base, size: bFit)
                        }
                    }
                    // [pool-pair-below] OPT-IN (`pool-pair-below = 1` in the game's file or madeira.cfg; default off): when no
                    // pair above the window beats the single run, take region A BELOW the window and B above it, the window
                    // lying in the hole between them (RE Requiem 182: 364MB below + 286MB above = 650MB, against 352MB). Region A
                    // is a run below the window, B is as takeSecondRegion picks it (the largest run above A, which must lie
                    // above the window), and pool-mid = 1 may still add the run between them. The pair is used only when it
                    // beats the single run by 64MB or more; the placement checks and the fallback below are the pool-pair ones.
                    let abovePair = pairA.map { (base: $0.base, size: $0.size, total: best) }
                    if (pairA == nil || pairBelowWins) && pairBelowOn {
                        let winEnd = exeWinBase + exeWinSize
                        for run in holes where run.base + run.size <= exeWinBase {
                            let aFit = min(poolRunSize(available: run.size, wanted: vm_address_t(poolSize), pageFit: pageFit),
                                           vm_address_t(poolSize))
                            guard aFit >= 64 << 20, aFit < vm_address_t(poolSize) else { continue }
                            let aEnd = run.base + aFit
                            var bRun: (base: vm_address_t, size: vm_address_t) = (base: aEnd, size: run.base + run.size - aEnd)
                            for h in holes where h.base > run.base && h.base < ceiling && min(h.base + h.size, ceiling) - h.base > bRun.size {
                                bRun = (base: h.base, size: min(h.base + h.size, ceiling) - h.base)
                            }
                            guard bRun.base >= winEnd else { continue }
                            let bFit = poolRunSize(available: bRun.size, wanted: vm_address_t(poolSize) - aFit, pageFit: pageFit)
                            if bFit >= 64 << 20 && aFit + bFit >= singleFit + 64 << 20 && aFit + bFit > best {
                                best = aFit + bFit
                                pairA = (base: run.base, size: aFit)
                                bestB = (base: bRun.base, size: bFit)
                                pairBelow = true
                            }
                        }
                        if pairBelow, let ap = abovePair {
                            LogStore.shared.log(String(format: "[pool-pair-below] pool-pair-below-wins: the pair below (%luMB) beats "
                                + "the pair above the window (A=0x%lx+%luMB, %luMB in all)",
                                Int(best >> 20), Int(ap.base), Int(ap.size >> 20), Int(ap.total >> 20)), level: .success)
                        } else if pairBelowWins, let ap = abovePair {
                            LogStore.shared.log(String(format: "[pool-pair-below] pool-pair-below-wins: no pair below beats the pair above "
                                + "the window (%luMB, A=0x%lx); it stays", Int(ap.total >> 20), Int(ap.base)))
                        }
                        if pairBelow {
                            LogStore.shared.log(String(format: "[pool-pair-below] A=0x%lx+%luMB below the window, B=0x%lx+%luMB above it, "
                                + "total=%luMB (single best was %luMB at 0x%lx; pool-pair-below = 0 turns this off)",
                                Int(pairA!.base), Int(pairA!.size >> 20), Int(bestB.base), Int(bestB.size >> 20),
                                Int(best >> 20), Int(singleFit >> 20), Int(s.base)), level: .success)
                        }
                    }
                    if let pa = pairA {
                        pairSingle = Int(singleFit)
                        poolSize = Int(pa.size)
                        if !pairBelow {
                        LogStore.shared.log(String(format: "[pool-split] ml1036 pair above the window: A=0x%lx+%luMB B=0x%lx+%luMB "
                            + "total=%luMB (single best was %luMB at 0x%lx, %@; "
                            + "pool-pair = 0 turns this off)",
                            Int(pa.base), Int(pa.size >> 20), Int(bestB.base), Int(bestB.size >> 20), Int(best >> 20),
                            Int(singleFit >> 20), Int(s.base),
                            s.base + s.size <= exeWinBase ? "below the window, where the pool cannot split"
                                                          : "above the window, with a run below it the split could not reach"),
                            level: .success)
                        }
                        if best < 500 << 20 {
                            LogStore.shared.log("⚠️ SMALL JIT POOL (\(best >> 20)MB) on this launch: expect ~1 s freezes in heavy games. "
                                + "Quit and relaunch the app for a smooth session.", level: .error)
                        }
                        // The debugger allocates first-fit: plug every lower run that could
                        // hold region A (as takeSecondRegion does for B); released after the request.
                        for h in freeRuns(0x100000000, pa.base, minSize: pa.size) {
                            var a = h.base
                            if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                                if a == h.base {
                                    plugs.append((a, vm_size_t(h.size)))
                                    LogStore.shared.log(String(format: "[pool-split] ml1036 pair: plugged lower run 0x%lx+%luMB so first-fit lands at 0x%lx",
                                                               Int(h.base), Int(h.size >> 20), Int(pa.base)))
                                } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                            }
                        }
                    }
                }
            }
            if pairA == nil && largest < vm_address_t(poolSize) {
                let fit = Int(poolRunSize(available: largest, wanted: vm_address_t(poolSize), pageFit: pageFit))
                if fit >= 256 << 20 {
                    LogStore.shared.log("ml1036: no hole fits a \(poolSize >> 20)MB pool — SHRINKING to \(fit >> 20)MB "
                        + "(the alternative is a pool in the guest window or on top of 0x140000000, "
                        + "both of which are fatal)", level: .error)
                    poolSize = fit
                    // ml1135: ~400MB of the pool is PE image copies, so below ~500MB FEX's
                    // code cache is starved and rolls over every few seconds in game
                    // (ph-rdr90: 432MB pool, 52 rollovers, a ~1 s freeze each).
                    if fit < 500 << 20 {
                        LogStore.shared.log("⚠️ SMALL JIT POOL (\(fit >> 20)MB) on this launch: expect ~1 s freezes in heavy games. "
                            + "Quit and relaunch the app for a smooth session.", level: .error)
                    }
                } else {
                    LogStore.shared.log("ml1036: largest hole is only \(largest >> 20)MB — cannot place a usable pool",
                                        level: .error)
                }
            }
            // ml1040: the debugger allocates first-fit. If a LOWER hole also fits
            // the final pool size it would win and strand the pool below the
            // window again, so plug those for the duration of the request.
            // ml1097: a hole that CONTAINS or ADJOINS the released placeholder is the
            // pool's own landing site, never a "lower hole" -- when the window was not
            // held, the placeholder's run merged with the free space below it and
            // the old test plugged the only hole that fit (every launch of ml1095
            // ended in the guest window). Plug only holes ending below the placeholder.
            // Plug only when a hole at or above the placeholder can take the pool.
            // On an iPhone 17 Pro Max the placeholder got 559MB, the pool was shrunk
            // to the 610MB hole BELOW the window, and that hole was then plugged as
            // a "lower hole" -- so nothing could hold 608MB, all three placements
            // fell into the guest window and the app killed itself. The hole below
            // ends under 0x140000000, so a pool there is safe; steering only helps
            // if the target fits.
            let aboveFits = holes.contains { $0.base + $0.size > earlyPoolBase && $0.size >= vm_address_t(poolSize) }
            if pairA == nil && earlyPoolBase != 0 && windowHeld && !aboveFits {
                LogStore.shared.log("ml1040: no hole above the window fits \(poolSize >> 20)MB — not plugging, the pool takes the hole below it")
            }
            if pairA == nil && earlyPoolBase != 0 && windowHeld && aboveFits {
                for h in holes where h.base + h.size <= earlyPoolBase && h.size >= vm_address_t(poolSize) {
                    var a = h.base
                    if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* FIXED */) == KERN_SUCCESS && a == h.base {
                        plugs.append((a, vm_size_t(h.size)))
                        LogStore.shared.log(String(format: "ml1040: plugged lower hole 0x%lx+%luMB so first-fit lands above the window",
                                                   Int(h.base), Int(h.size >> 20)))
                    } else if a != h.base { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                }
            }
        }

        // [pool-window-guard] first-fit must not land in the window's free part.
        if windowGuard {
            for h in freeRuns(exeWinBase, exeWinBase + exeWinSize, minSize: 0x4000) {
                var a = h.base
                if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                    if a == h.base {
                        plugs.append((a, vm_size_t(h.size)))
                        LogStore.shared.log(String(format: "[pool-window-guard] plugged 0x%lx+%luKB inside the executable window",
                                                   Int(h.base), Int(h.size >> 10)))
                    } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                }
            }
        }
        var rxPtrOpt: UnsafeMutableRawPointer? = nil
        var requestUnanswered = false
        let freeBeforeRequest = lostDebuggerCheck
            ? freeRuns(vm_address_t(goodLow), vm_address_t(guestLo), minSize: vm_address_t(poolSize)).map { $0.base } : []
        for attempt in 0..<3 {
            let brkStart = Date()
            guard let p = jit26_prepare_region(nil, poolSize), p != UnsafeMutableRawPointer(bitPattern: 0) else {
                LogStore.shared.log("Debugger failed to allocate RX memory (attempt \(attempt))", level: .error)
                requestUnanswered = true
                // [pool-rx-retry] Dec 19, 216 logs: 14 launches (3+ players) ended here after one BRK that
                // the attached debugger held 13-54 s and answered with 0, then "BAD POOL ... Killing in 10s".
                // With env.MADEIRA_POOL_RX_RETRY = 1 (game config or madeira.cfg), ask once more while the
                // debugger is still attached, before giving up. Off (unset or 0) = old behaviour.
                // [jit-lost-debugger] asked of a debugger that has left, the second request would only trap.
                if attempt == 0 && debuggerAttached && (!lostDebuggerCheck || debuggerStays())
                    && MadeiraConfig.early("MADEIRA_POOL_RX_RETRY", old: ProcessInfo.processInfo.environment["MADEIRA_POOL_RX_RETRY"]) == "1" {
                    LogStore.shared.log(String(format: "[pool-rx-retry] rev=pool-rx-retry-1 the debugger answered 0 after %.1f s "
                        + "for %luMB: asking once more (env.MADEIRA_POOL_RX_RETRY = 0 turns this off)",
                        Date().timeIntervalSince(brkStart), poolSize >> 20))
                    continue
                }
                break
            }
            let a = Int(bitPattern: p)
            let inGuestWindow = a + poolSize > guestLo && a < guestHi
            // ml1034: a pool covering 0x140000000 displaces a non-relocatable
            // main image, which is fatal later and unrecoverable.
            let hitsExeWindow = overlapsExeWindow(vm_address_t(a), vm_address_t(poolSize))
            if a >= goodLow && !inGuestWindow && !hitsExeWindow {
                rxPtrOpt = p
                break
            }
            LogStore.shared.log(String(format: "BAD POOL placement 0x%lx (%@) — re-rolling (attempt %d)",
                                       a,
                                       a < goodLow ? "mode A low"
                                         : (hitsExeWindow ? "swallows the 0x140000000 executable window"
                                                          : "guest 64G window"),
                                       attempt), level: .error)
            let dkr = vm_deallocate(mach_task_self_, vm_address_t(a), vm_size_t(poolSize))
            LogStore.shared.log(dkr == KERN_SUCCESS
                ? "  bad region freed"
                : "  bad region kept as pin (vm_deallocate kr=\(dkr))")
        }
        // ml1040: the plugs existed only to steer first-fit; give the VA back.
        for (a, sz) in plugs { vm_deallocate(mach_task_self_, a, sz) }
        // madeira-bcd pool-pair: region A must sit at the run chosen by the census and
        // region B must be taken now. Otherwise fall back to the single-region pool the
        // census would have made (pairSingle), as if pool-pair were off.
        poolMid = nil   // pool-mid: set only by takeSecondRegion (here for pool-pair, or below)
        let topup = poolTopupOn && !contiguousOnly
        strayLow = nil  // pool-stray-keep: set only by the pool-pair call below, used or given back by takeLowRegion
        var pairSecond: (base: vm_address_t, size: vm_address_t)? = nil
        if let pa = pairA, let p = rxPtrOpt {
            let got = vm_address_t(bitPattern: p)
            if got == pa.base {
                pairSecond = takeSecondRegion(above: got + vm_address_t(poolSize), want: requestedPoolSize - poolSize, pageFit: pageFit,
                                              exeWindow: (exeWinBase, exeWinSize), gapMayHoldWindow: pairBelow,
                                              keepStray: poolStrayKeepOn && poolLowOn && !pairBelow)
            }
            if let second = pairSecond {
                let midNote = poolMid.map { String(format: ", region M 0x%lx+%luMB (pool-mid)", Int($0.base), Int($0.size >> 20)) } ?? ""
                LogStore.shared.log(String(format: "[pool-split] ml1036 pair placed: region A 0x%lx+%luMB, region B 0x%lx+%luMB%@, "
                    + "%luMB in all (the single-region pool would have been %luMB)",
                    Int(got), poolSize >> 20, Int(second.base), Int(second.size >> 20), midNote,
                    (poolSize + Int(second.size) + Int(poolMid?.size ?? 0)) >> 20, pairSingle >> 20), level: .success)
            } else {
                let why: String = got == pa.base
                    ? "region B was not taken"
                    : String(format: "region A landed at 0x%lx, not 0x%lx", Int(got), Int(pa.base))
                LogStore.shared.log("[pool-split] ml1036 pair FAILED: \(why) — falling back to the single-region "
                    + "\(pairSingle >> 20)MB pool", level: .error)
                // pool-pair-below: when A sits at its run and only B was not taken, A alone is as large as the single
                // run (the same run), and the replacement request would have to fit around A: keep A, B stays refused.
                // pool-stray-keep: likewise when B was kept for region C (it sits where the single pool would go).
                if strayLow != nil {
                    LogStore.shared.log("[pool-stray-keep] keeping region A alone; no single-region request")
                } else if pairSingle > poolSize && !(pairBelow && got == pa.base) {
                    // A region that missed A's run may sit in the hole the single pool
                    // needs: give it back first. Region A at its run stays held until the
                    // replacement is good (it cannot be in the way: it is above the window).
                    if got != pa.base {
                        let dkr = vm_deallocate(mach_task_self_, got, vm_size_t(poolSize))
                        LogStore.shared.log("[pool-split] ml1036 pair: region released (kr=\(dkr))")
                        rxPtrOpt = nil
                    }
                    var replaced = false
                    if let q = jit26_prepare_region(nil, pairSingle), q != UnsafeMutableRawPointer(bitPattern: 0) {
                        let qa = Int(bitPattern: q)
                        let qGuest = qa + pairSingle > guestLo && qa < guestHi
                        if qa >= goodLow && !qGuest && !overlapsExeWindow(vm_address_t(qa), vm_address_t(pairSingle)) {
                            if let old = rxPtrOpt { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: old), vm_size_t(poolSize)) }
                            rxPtrOpt = q
                            poolSize = pairSingle
                            replaced = true
                        } else {
                            let dkr = vm_deallocate(mach_task_self_, vm_address_t(qa), vm_size_t(pairSingle))
                            LogStore.shared.log(String(format: "BAD POOL placement 0x%lx for the %luMB fallback — released (kr=%d)",
                                                       qa, pairSingle >> 20, dkr), level: .error)
                        }
                    } else {
                        LogStore.shared.log("Debugger failed to allocate RX memory (pool-pair fallback, \(pairSingle >> 20)MB)", level: .error)
                    }
                    if replaced {
                        LogStore.shared.log("[pool-split] ml1036 pair fallback: the pool is \(poolSize >> 20)MB in one region, "
                            + "as without pool-pair")
                    } else if rxPtrOpt != nil {
                        LogStore.shared.log("[pool-split] ml1036 pair fallback failed: keeping region A alone (\(poolSize >> 20)MB)",
                                            level: .error)
                    } else {
                        LogStore.shared.log("[pool-split] ml1036 pair fallback failed: no pool region", level: .error)
                    }
                }
            }
        }
        guard let rxPtr = rxPtrOpt else {
            let refusal = poolRefusal(unanswered: requestUnanswered, attachedBefore: debuggerAttached,
                                      attachedNow: requestUnanswered && debuggerAttached && lostDebuggerCheck && debuggerStays(),
                                      check: lostDebuggerCheck)
            if refusal == .lost {
                poolFailure = lostDebuggerMessage
                noteLostRequest(early: early)   // [jit-early-auto]
                LogStore.shared.log("[jit-lost-debugger] rev=jit-lost-debugger-1 the debugger left without answering the pool "
                    + "request (attached=1 before it, attached=0 after it): Madeira stays open, JIT can be enabled again "
                    + "(env.MADEIRA_JIT_LOST_DEBUGGER = 0 closes it as before)", level: .error)
                releaseUnreportedRegion(size: vm_address_t(poolSize), freeBefore: freeBeforeRequest)
                return nil
            }
            if refusal == .neverAttached {
                // Nothing answered the BRK: there is no pool and no placement to
                // re-roll, so the app stays up and says what to do.
                poolFailure = noDebuggerMessage
                LogStore.shared.log("[jit-debugger] the pool request was not answered: no debugger is attached. "
                    + "Enable JIT with Madeira's Enable JIT button, so that StikDebug attaches with Madeira's "
                    + "script and stays attached until the game starts.", level: .error)
                return nil
            }
            poolFailure = requestUnanswered
                ? "The debugger could not allocate the JIT memory. Restart Madeira, enable JIT and try again."
                : "The JIT memory landed at an address Madeira cannot use. Restart Madeira, enable JIT and try again."
            if early { return nil }
            LogStore.shared.log("BAD POOL: no valid placement after retries. Killing in 10s — please relaunch.", level: .error)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 10) {
                LogStore.shared.log("BAD POOL — exiting now. Relaunch the app.", level: .error)
                exit(0)
            }
            return nil
        }
        let rxAddr = Int(bitPattern: rxPtr)
        LogStore.shared.log("RX pool at \(String(format: "%p", rxAddr))")

        // Create RW mapping via vm_remap
        var rwAddr: vm_address_t = 0
        var curProt: vm_prot_t = 0
        var maxProt: vm_prot_t = 0

        // task #35: place the RW alias BELOW the 64GB carveout floor.
        // With VM_FLAGS_ANYWHERE the kernel picks the first free address above
        // the GPU carveout [64G,448G) — which is 0x7000000000 exactly. That is
        // the base of a 16GB jumbo slot, so this 896MB data-only mapping was
        // sterilizing a whole slot that CEF's PartitionAlloc needs. The top
        // window [448G,512G) holds only four such slots and CEF wants at least
        // four pools, so we cannot afford to spend one on ourselves.
        // Data-only (never executed — exec always goes through the RX alias),
        // so placement is unconstrained; fall back to ANYWHERE if all candidates
        // are taken, which restores the previous behaviour exactly.
        // ml91: six hand-picked candidates (8/12/16/24/32/48G) ALL failed —
        // sub-64G is far more crowded than assumed. Sweep the whole region on a
        // 1GB stride instead of guessing. Each failed vm_remap(FIXED) is cheap,
        // so ~58 probes at startup costs nothing and finds any real hole.
        // ml92 measured the real map: there is NO sub-64G space at all. The only
        // "free" region down there (0..0x102454000) is __PAGEZERO, and 4G-64G is
        // fully reserved (malloc xzone) — 58 probes on a 1GB stride found nothing.
        // Usable VA is exactly one ~63GB window, 0x7038000000..0x7fffdf0000.
        //
        // That window holds four 16GB-aligned slots (448/464/480/496G) and CEF's
        // PartitionAlloc wants one pool per slot. Landing here at 0x7000000000
        // spends the 448G slot on an 896MB mapping. Slot 496G is ALREADY ruined
        // by Wine furniture (PE images at ~0x7e874c0000 = 505.8G), so parking at
        // the very top costs nothing that isn't already lost and hands 448G back
        // to PartitionAlloc intact.
        // ml91/ml92/ml93: relocating this alias was tried and REVERTED. The map
        // says usable VA is a single ~63GB window (0x7038000000..0x7fffdf0000);
        // sub-64G is __PAGEZERO plus a fully-reserved 4G-64G band, so 58 probes
        // on a 1GB stride found nothing (ml92). Parking at the top of space
        // instead (0x7fc8000000) DID place, but Wine allocates its furniture
        // top-down — the TEB landed 1.25MB below us at 0x7fc7ec0000, pool copies
        // came out zero-filled, and libarm64ecfex died on 8 exec faults before
        // CEF was even reached (ml93). There is nowhere to put an 896MB mapping
        // that does not cost either a 16GB PartitionAlloc slot or Wine's own
        // furniture. The kernel pick (0x7000000000, base of the window) is the
        // least harmful: it spends the 448G slot but leaves the top — where Wine
        // clusters — alone.
        // ml96 census: CEF needs THREE 16GB pools (48GB), not the 144GB a naive
        // sum suggested — #3/#4/#5 are one pool re-rolling its hint, and the two
        // 32GB requests are that same pool over-reserving for 16GB ALIGNMENT.
        // 48GB fits in the 63GB window, so the third pool fails only because no
        // 16GB-ALIGNED slot is left: 464G and 480G are taken, 496G is broken by
        // Wine furniture, and 448G is spent on this 896MB alias.
        //
        // Freeing 448G should let pool 3 land. ml93 tried that and failed by
        // parking at 0x7fc8000000 — the extreme top, exactly where Wine
        // allocates its furniture top-down (the TEB landed 1.25MB below us and
        // pool copies came back zeroed). The map says 0x7c00000000..0x7e874c0000
        // is free, so take the BOTTOM of the already-broken 496G slot instead
        // and leave the top for Wine.
        // DO NOT relocate this alias without new evidence. Three placements were
        // measured against the default kernel pick (0x7000000000, which the
        // kernel picks because it is the first free address above the GPU
        // carveout):
        //   0x7000000000 (default)  ml94=8, ml96=1  exec faults, reaches libcef
        //   0x7fc8000000 (top)      ml93=8          exec faults, dies before CEF
        //   0x7c00000000 (496G)     ml97=16, ml98=16 exec faults, dies before CEF
        // Same fault class in every case (pool page loses content/exec, on a
        // recycled range) — relocation makes an EXISTING intermittent bug worse
        // rather than introducing a new one. Two mechanisms were proposed and
        // BOTH disproven: Wine furniture collision (ml93) and the reclaim-recover
        // band claiming the alias (ml97; the band exclusion landed in
        // signal_arm64_ios.c and did NOT change the count). Whatever couples the
        // alias base to pool stability is still unidentified.
        //
        // Cost of staying here: the alias occupies the base of the 448G slot, so
        // PartitionAlloc gets only two of the three 16GB-aligned pools it needs
        // (see the ml96 [jumbo#N] census). Freeing that slot is worth doing —
        // but by moving WINE's furniture out of 496G, not by moving this.
        // ml977: RESERVE the x64 executable window, then let the kernel place RW.
        //
        // Every x64 Windows executable defaults to ImageBase 0x140000000, and an
        // image with no relocation directory MUST have it. RDR2.exe is exactly
        // that (ImageBase 0x140000000, BASERELOC rva=0 size=0, DYNAMIC_BASE
        // clear). In rdr40/rdr41 the kernel placed this RW alias adjacent to the
        // RX pool -- RX=0x119eb0000, RW=RX+512MB -- so the alias covered
        // 0x140000000, the loader's no-clobber fixed map failed, the exe was
        // placed elsewhere WITHOUT relocations, and its TLS AddressOfCallBacks
        // stayed 0x1432ba978: an address inside this alias. call_tls_callbacks
        // then read its callback list out of pool backing memory.
        //
        // ml976 tried a list of FIXED candidates (0x150000000 upward) and every
        // one returned KERN_NO_SPACE (=3): those ranges are occupied, so a
        // non-overwriting remap correctly refused. ml976 then returned nil,
        // which aborted pool allocation and stopped Wine from starting at all --
        // "JIT pool allocation FAILED". A placement experiment must never brick
        // the launch; that was the bug, not the refusal.
        //
        // So invert it: RESERVE [0x140000000, +256MB) up front, then ask for RW
        // with VM_FLAGS_ANYWHERE exactly as before. The kernel cannot choose a
        // range that overlaps a mapping we already hold, so adjacency is ruled
        // out without naming any address ourselves, and the reservation also
        // stops unrelated allocations and earlier relocatable images from taking
        // the window first. rwAddr is seeded with 0x150000000 as a floor hint so
        // the search starts just above the window rather than jumping far away
        // (a large alias offset is legal -- FEX derives DualMap::WriteOffset from
        // the real RW-RX distance -- but a near placement stays closest to the
        // measured-good configuration).
        //
        // Failure is never fatal here: if the window cannot be reserved we log it
        // and continue with the kernel's choice, which is the pre-ml976 behaviour.
        // MADEIRA_NO_EXE_WINDOW=1 skips the reservation entirely.
        // ml1034: the reservation and the RX overlap rejection both happen before
        // the pool is allocated now (see above). This is a post-hoc assertion: if
        // it fires, the debugger handed back a range covering a window we held,
        // which should be impossible.
        let rxAddrV = vm_address_t(bitPattern: rxPtr)
        if overlapsExeWindow(rxAddrV, vm_address_t(poolSize)) {
            LogStore.shared.log("ml1034: RX pool STILL overlaps the executable window despite reserving "
                + "it first (windowHeld=\(windowHeld)) — a non-relocatable main image will be displaced",
                level: .error)
        }

        // madeira-bcd POOL-LOW: `pool-low = 1` in the game's own file or in madeira.cfg.
        // Off by default; nothing below runs without it.
        //
        // Every GTA V log has a 416-476MB free run BELOW the executable window (the
        // ml1036 census above), while the pool above it ran its head dry (build 374,
        // 2026-10-04 09:25: 557 of 560MB below the hole, 112MB of the pool spent on
        // FEX code buffers). That run cannot join the pool's span -- the window would
        // then lie inside [RX, RX+size), which ntdll and FEX treat as pool memory --
        // so it becomes a third debugger region, region C, outside the span, with its
        // RW alias at the pool's RX->RW distance (one reservation for C and the pool,
        // mapLowAlias). ntdll carves FEX's code buffers from C first
        // (WINE_IOS_JIT_TAIL_REGION) and the whole pool span is left to the PE image
        // copies. `pool-low-margin` MB (128 by default) of the run stay free for the
        // children's relocatable main exes. Costs C's size in footprint, like region B.
        poolLow = nil
        var lowRegion: (base: vm_address_t, size: vm_address_t)? = nil
        var topupNoB = false     // pool-topup: region B was refused twice and region C stands in for it
        if poolLowOn {
            lowRegion = takeLowRegion(poolRx: rxAddrV, exeWindow: (exeWinBase, exeWinSize), pageFit: pageFit)
        } else if topup && ["1", "on", "true", "yes"].contains(splitValue) && poolSize < requestedPoolSize
                    && rxAddrV >= exeWinBase + exeWinSize {
            // [pool-topup] region B first (as the split below would take it), so that what is still missing is known;
            // region C then gets that much and no more: the total never passes the size that was asked for.
            if pairSecond == nil {
                pairSecond = takeSecondRegion(above: rxAddrV + vm_address_t(poolSize), want: requestedPoolSize - poolSize,
                                              pageFit: pageFit, exeWindow: (exeWinBase, exeWinSize))
            }
            let have = poolSize + Int(pairSecond?.size ?? 0) + Int(poolMid?.size ?? 0)
            let missing = topupMissing(asked: requestedPoolSize, have: have)
            LogStore.shared.log("[pool-topup] rev=pool-topup-1 \(have >> 20)MB of the \(requestedPoolSize >> 20)MB asked for is placed"
                + (poolMid.map { " (\(Int($0.size) >> 20)MB of it between the regions)" } ?? "")
                + (missing > 0 ? "; asking for up to \(missing >> 20)MB below the window" : "; nothing more to add")
                + " (env.MADEIRA_POOL_TOPUP = 0 turns this off)")
            topupNoB = pairSecond == nil
            if missing > 0 && !poolLowRefused {
                lowRegion = takeLowRegion(poolRx: rxAddrV, exeWindow: (exeWinBase, exeWinSize), pageFit: pageFit,
                                          atMost: vm_address_t(missing))
            }
        }
        // Region C is taken and its alias failed: give it back, the pool works as without it.
        func dropLowRegion(_ why: String) {
            guard let low = lowRegion else { return }
            let dkr = vm_deallocate(mach_task_self_, low.base, vm_size_t(low.size))
            LogStore.shared.log("[pool-low] \(why) -- region C released (kr=\(dkr)); code buffers stay in the pool",
                                level: .error)
            lowRegion = nil
        }
        // The pool and C are mapped: say so and keep C for ContentView.
        func lowReady(_ rwBase: vm_address_t, _ low: (base: vm_address_t, size: vm_address_t), _ rw: vm_address_t) {
            let exemptC = jit_make_region_no_footprint(UnsafeMutableRawPointer(bitPattern: rwBase)!, Int(low.size),
                                                       "pool-RW-alias-low")
            LogStore.shared.log(String(format: "[pool-low] region C RX [0x%lx,0x%lx) %luMB, RW [0x%lx,0x%lx) at the pool's "
                + "distance 0x%lx (one RW reservation from 0x%lx); FEX code buffers come from C first, the pool span is "
                + "left to the image copies (no-footprint %@)",
                Int(low.base), Int(low.base + low.size), Int(low.size >> 20), Int(rwBase), Int(rwBase + low.size),
                Int(rw) - Int(rxAddrV), Int(rwBase), exemptC ? "applied" : "REFUSED"),
                level: exemptC ? .success : .error)
            StikJITHelper.poolLow = (rx: Int(low.base), size: Int(low.size))
        }

        // madeira-bcd SPLIT POOL: `pool-split = 1` in the game's own file or in
        // madeira.cfg. Off by default; nothing below runs without it.
        //
        // Executable memory can only come from the debugger and can only live in
        // the low band under the dyld shared region (0x180000000): everything from
        // there to 0x7000000000 is the shared region, the kernel's reserved range
        // and the GPU carveout, and [0x7000000000, 0x8000000000) is the guest
        // window. Above the 128MB executable window that band holds
        // [0x148000000, 0x180000000) = 896MB, but iOS puts the main thread's stack
        // in it, so the largest run is 560-631MB (2026-10-02: GTA V Enhanced
        // 624/608/592MB, God of War 560MB) and the census above shrinks the pool
        // to it. GTA's Social Club then cannot get the 240MB copy of libcef.dll.
        // The run above the stack (258-325MB in the same logs) is taken here as a
        // second debugger region and both are aliased as ONE pool span with one
        // RX->RW distance, so ntdll and FEX keep a single [RX, RX+size) range;
        // WINE_IOS_JIT_HOLE tells ntdll never to hand out the part in between.
        // Costs the second region's size in footprint (debugger-blessed pages are
        // dirty from birth) -- the total stays within the requested pool size.
        // (splitValue is read before the hole census, which uses it for pool-pair.)
        poolHole = nil
        poolHole2 = nil
        if ["1", "on", "true", "yes"].contains(splitValue) {
            if poolSize >= requestedPoolSize {
                LogStore.shared.log("[pool-split] the pool got its full \(poolSize >> 20)MB in one region — no split needed")
            } else if topupNoB && lowRegion != nil {
                LogStore.shared.log("[pool-topup] no region B: the pool above the window stays \(poolSize >> 20)MB, region C holds the code buffers")
            } else if let second = pairSecond ?? takeSecondRegion(above: rxAddrV + vm_address_t(poolSize), want: requestedPoolSize - poolSize, pageFit: pageFit,
                                                                  exeWindow: (exeWinBase, exeWinSize)) {
                if pageFit {
                    LogStore.shared.log("[pool-split] page-fit A=\(poolSize >> 10)KB B=\(second.size >> 10)KB usable=\((vm_address_t(poolSize) + second.size + (poolMid?.size ?? 0)) >> 10)KB budget=\(requestedPoolSize >> 10)KB; native mappings retained")
                }
                // madeira-bcd pool-low: C, A (pool-mid: M) and B in one RW reservation (C first)
                if let low = lowRegion {
                    var lowRegions: [(rx: vm_address_t, size: vm_address_t)] = [(rx: low.base, size: low.size),
                                                                                (rx: rxAddrV, size: vm_address_t(poolSize))]
                    if let mid = poolMid { lowRegions.append((rx: mid.base, size: mid.size)) }
                    lowRegions.append((rx: second.base, size: second.size))
                    if let rwLow = mapLowAlias(lowRegions) {
                        let span = Int(second.base + second.size - rxAddrV)
                        let holeEnd = Int(second.base - rxAddrV)
                        let rw = rwLow + (rxAddrV - low.base)
                        let rwPtr = UnsafeMutableRawPointer(bitPattern: rw)!
                        LogStore.shared.log("ml977: RX=[\(String(format: "%p", Int(rxAddrV))),\(String(format: "%p", Int(rxAddrV) + span))) "
                            + "RW=[\(String(format: "%p", Int(rw))),\(String(format: "%p", Int(rw) + span))) "
                            + "offset=0x\(String(Int(rw) - Int(rxAddrV), radix: 16)) windowHeld=\(windowHeld) rwOverlap=false",
                            level: .success)
                        let exemptA = jit_make_region_no_footprint(rwPtr, poolSize, "pool-RW-alias")
                        let exemptB = jit_make_region_no_footprint(rwPtr + holeEnd, Int(second.size), "pool-RW-alias-2")
                        let exemptM = poolMid.map { jit_make_region_no_footprint(rwPtr + Int($0.base - rxAddrV), Int($0.size), "pool-RW-alias-mid") } ?? true
                        LogStore.shared.log("[no-footprint] pool applied=\(exemptA && exemptB && exemptM)", level: StikJITHelper.noFootprintLevel(exemptA && exemptB && exemptM))
                        splitHoles(aSize: poolSize, bOff: holeEnd, rxBase: rxAddrV)
                        if poolMid == nil {
                        LogStore.shared.log(String(format: "[pool-split] JIT pool = RX [0x%lx,0x%lx) %luMB + [0x%lx,0x%lx) %luMB as one "
                            + "%luMB span; pool offsets [0x%lx,0x%lx) (%luMB, the main thread's stack) are never handed out",
                            Int(rxAddrV), Int(rxAddrV) + poolSize, poolSize >> 20,
                            Int(second.base), Int(second.base + second.size), Int(second.size >> 20),
                            (poolSize + Int(second.size)) >> 20, poolSize, holeEnd, (holeEnd - poolSize) >> 20),
                            level: .success)
                        } else {
                            LogStore.shared.log(midLayoutText(rxA: rxAddrV, sizeA: poolSize, second: second), level: .success)
                        }
                        lowReady(rwLow, low, rw)
                        LogStore.shared.log("JIT pool ready (debugger still attached).", level: .success)
                        poolTaken = true
                        return (rx: rxPtr, rw: rwPtr, size: span)
                    }
                    dropLowRegion("no RW alias for the split pool with region C")
                }
                // pool-mid: A, M and B in one RW reservation; without M (or if that
                // mapping fails, M then given back) the two-region alias as before
                var rwSplit: vm_address_t? = nil
                if let mid = poolMid {
                    rwSplit = mapLowAlias([(rx: rxAddrV, size: vm_address_t(poolSize)), (rx: mid.base, size: mid.size),
                                           (rx: second.base, size: second.size)], tag: "[pool-mid]")
                    if rwSplit == nil {
                        let dkr = vm_deallocate(mach_task_self_, mid.base, vm_size_t(mid.size))
                        poolMid = nil
                        LogStore.shared.log("[pool-split] pool-mid: no RW alias for three regions — third region released (kr=\(dkr))",
                                            level: .error)
                    }
                }
                if rwSplit == nil {
                    rwSplit = mapSplitAlias(rxA: rxAddrV, sizeA: vm_address_t(poolSize), rxB: second.base, sizeB: second.size)
                }
                if let rw = rwSplit {
                    let span = Int(second.base + second.size - rxAddrV)
                    let holeEnd = Int(second.base - rxAddrV)
                    let rwPtr = UnsafeMutableRawPointer(bitPattern: rw)!
                    LogStore.shared.log("ml977: RX=[\(String(format: "%p", Int(rxAddrV))),\(String(format: "%p", Int(rxAddrV) + span))) "
                        + "RW=[\(String(format: "%p", Int(rw))),\(String(format: "%p", Int(rw) + span))) "
                        + "offset=0x\(String(Int(rw) - Int(rxAddrV), radix: 16)) windowHeld=\(windowHeld) rwOverlap=false",
                        level: .success)
                    // one exemption request per region: they are separate VM objects
                    let exemptA = jit_make_region_no_footprint(rwPtr, poolSize, "pool-RW-alias")
                    let exemptB = jit_make_region_no_footprint(rwPtr + holeEnd, Int(second.size), "pool-RW-alias-2")
                    let exemptM = poolMid.map { jit_make_region_no_footprint(rwPtr + Int($0.base - rxAddrV), Int($0.size), "pool-RW-alias-mid") } ?? true
                    LogStore.shared.log("[no-footprint] pool applied=\(exemptA && exemptB && exemptM)", level: StikJITHelper.noFootprintLevel(exemptA && exemptB && exemptM))
                    splitHoles(aSize: poolSize, bOff: holeEnd, rxBase: rxAddrV)
                    if poolMid == nil {
                    LogStore.shared.log(String(format: "[pool-split] JIT pool = RX [0x%lx,0x%lx) %luMB + [0x%lx,0x%lx) %luMB as one "
                        + "%luMB span; pool offsets [0x%lx,0x%lx) (%luMB, the main thread's stack) are never handed out",
                        Int(rxAddrV), Int(rxAddrV) + poolSize, poolSize >> 20,
                        Int(second.base), Int(second.base + second.size), Int(second.size >> 20),
                        (poolSize + Int(second.size)) >> 20, poolSize, holeEnd, (holeEnd - poolSize) >> 20),
                        level: .success)
                    } else {
                        LogStore.shared.log(midLayoutText(rxA: rxAddrV, sizeA: poolSize, second: second), level: .success)
                    }
                    LogStore.shared.log("JIT pool ready (debugger still attached).", level: .success)
                    poolTaken = true
                    return (rx: rxPtr, rw: rwPtr, size: span)
                }
                let dkr = vm_deallocate(mach_task_self_, second.base, vm_size_t(second.size))
                LogStore.shared.log("[pool-split] no RW alias for the split pool — second region released (kr=\(dkr)); "
                    + "the pool stays \(poolSize >> 20)MB in one region", level: .error)
                if let mid = poolMid {   // pool-mid: the third region goes with it
                    _ = vm_deallocate(mach_task_self_, mid.base, vm_size_t(mid.size))
                    poolMid = nil
                }
            }
        }

        // madeira-bcd pool-low: C and the one-region pool in one RW reservation (C first)
        if let low = lowRegion {
            if let rwLow = mapLowAlias([(rx: low.base, size: low.size), (rx: rxAddrV, size: vm_address_t(poolSize))]) {
                let rw = rwLow + (rxAddrV - low.base)
                let rwPtr = UnsafeMutableRawPointer(bitPattern: rw)!
                LogStore.shared.log("ml977: RX=[\(String(format: "%p", Int(rxAddrV))),\(String(format: "%p", Int(rxAddrV) + poolSize))) "
                    + "RW=[\(String(format: "%p", Int(rw))),\(String(format: "%p", Int(rw) + poolSize))) "
                    + "offset=0x\(String(Int(rw) - Int(rxAddrV), radix: 16)) windowHeld=\(windowHeld) rwOverlap=false",
                    level: .success)
                let exempt = jit_make_region_no_footprint(rwPtr, poolSize, "pool-RW-alias")
                LogStore.shared.log("[no-footprint] pool applied=\(exempt)", level: StikJITHelper.noFootprintLevel(exempt))
                lowReady(rwLow, low, rw)
                LogStore.shared.log("JIT pool ready (debugger still attached).", level: .success)
                poolTaken = true
                return (rx: rxPtr, rw: rwPtr, size: poolSize)
            }
            dropLowRegion("no RW alias for the pool with region C")
        }
        // ml1037: the hint used to be 0x150000000 ("just above the window"), and
        // the alias duly took the 500MB hole there -- the very hole the RX pool
        // now needs. The alias has no placement requirement of its own (FEX
        // derives WriteOffset from the real distance), so send it high, where it
        // lived in every run before ml977, and keep the scarce low gap for RX.
        rwAddr = rwAliasHint()   // 0x7000000000, or 0x7900000000 for Social Club layout 2
        // Layout 2 maps the alias FIXED: an ANYWHERE hint at 0x7900000000 is not
        // honoured (build 338, 2026-10-02 19:33: it landed at 0x7100000000).
        let rwFixed = rwAddr == scLayout2Alias
        var kr1 = vm_remap(
            mach_task_self_,
            &rwAddr,
            vm_size_t(poolSize),
            0,
            rwFixed ? 0 /* VM_FLAGS_FIXED */ : VM_FLAGS_ANYWHERE,
            mach_task_self_,
            vm_address_t(bitPattern: rxPtr),
            0, // copy = false
            &curProt,
            &maxProt,
            VM_INHERIT_NONE
        )
        if rwFixed && kr1 != KERN_SUCCESS {
            rwAliasDrop(kr1)
            rwAddr = 0x7000000000
            kr1 = vm_remap(mach_task_self_, &rwAddr, vm_size_t(poolSize), 0, VM_FLAGS_ANYWHERE,
                           mach_task_self_, vm_address_t(bitPattern: rxPtr), 0, &curProt, &maxProt, VM_INHERIT_NONE)
        } else if kr1 == KERN_SUCCESS && !rwAliasKeep(rwAddr) {
            vm_deallocate(mach_task_self_, rwAddr, vm_size_t(poolSize))
            rwAddr = 0x7000000000
            kr1 = vm_remap(mach_task_self_, &rwAddr, vm_size_t(poolSize), 0, VM_FLAGS_ANYWHERE,
                           mach_task_self_, vm_address_t(bitPattern: rxPtr), 0, &curProt, &maxProt, VM_INHERIT_NONE)
        }

        // A process without the extended-virtual-addressing entitlement has a map
        // that ends at 0xfc0000000 (63 GB). The 0x7000000000 hint is past its end,
        // and an ANYWHERE search that starts past the end of the map does not
        // wrap: every alias failed with KERN_NO_SPACE although ~50 GB was free.
        // Upstream (ba3ab26) then retries once with no hint. The kernel's choice
        // is the LOWEST hole that fits: with a pool small enough for the hole
        // below the executable window, ml1040's plug there is released just
        // before this remap, so a hint-less alias would take [0x11e800000,..),
        // where Wine later maps sub-floor x64 images. So ask just above the RX
        // pool first (0x300000000 on the device's 2026-10-02 census), and only
        // then take the kernel's choice. On a 512 GB map the first request
        // (above: the high hint, or layout 2's fixed alias) succeeds as before.
        // Places the JIT pool's RW alias lower when the 0x7000000000 hint is past the end of the address map (63 GB maps): just above the RX pool, then where the kernel chooses; 0 fails at the hint as before.
        if kr1 != KERN_SUCCESS && dropShortMapWowHold(kr1) {
            rwAddr = 0x7000000000
            kr1 = vm_remap(mach_task_self_, &rwAddr, vm_size_t(poolSize), 0, VM_FLAGS_ANYWHERE,
                           mach_task_self_, vm_address_t(bitPattern: rxPtr), 0, &curProt, &maxProt, VM_INHERIT_NONE)
        }
        let aliasRetry = MadeiraConfig.flag("MADEIRA_RW_ALIAS_RETRY")
        if kr1 == KERN_NO_SPACE && aliasRetry {
            for hint in [rxAddrV + vm_address_t(poolSize), 0] {
                rwAddr = hint
                kr1 = vm_remap(
                    mach_task_self_,
                    &rwAddr,
                    vm_size_t(poolSize),
                    0,
                    VM_FLAGS_ANYWHERE,
                    mach_task_self_,
                    vm_address_t(bitPattern: rxPtr),
                    0, // copy = false
                    &curProt,
                    &maxProt,
                    VM_INHERIT_NONE
                )
                LogStore.shared.log(String(format: "[rw-alias] high hint out of reach; %@ kr=%d RW=0x%lx",
                                           hint == 0 ? "kernel placement" : String(format: "above the RX pool (hint 0x%lx)", Int(hint)),
                                           kr1, Int(rwAddr)), level: kr1 == KERN_SUCCESS ? .info : .error)
                if kr1 != KERN_NO_SPACE { break }
            }
        }

        guard kr1 == KERN_SUCCESS else {
            LogStore.shared.log("vm_remap failed: \(kr1)", level: .error)
            poolFailure = "Madeira could not map its JIT memory (vm_remap error \(kr1)). Restart Madeira and try again; "
                + "if it keeps happening, send the diagnostic log."
            return nil
        }

        let rwOverlaps = overlapsExeWindow(rwAddr, vm_address_t(poolSize))
        LogStore.shared.log("ml977: RX=[\(String(format:"%p",Int(rxAddrV))),"
            + "\(String(format:"%p",Int(rxAddrV + vm_address_t(poolSize))))) "
            + "RW=[\(String(format:"%p",Int(rwAddr))),"
            + "\(String(format:"%p",Int(rwAddr + vm_address_t(poolSize))))) "
            + "offset=0x\(String(Int(rwAddr) - Int(rxAddrV), radix: 16)) "
            + "windowHeld=\(windowHeld) rwOverlap=\(rwOverlaps)",
            level: rwOverlaps ? .error : .success)

        // Set RW protection
        let kr2 = vm_protect(mach_task_self_, rwAddr, vm_size_t(poolSize), 0, VM_PROT_READ | VM_PROT_WRITE)
        guard kr2 == KERN_SUCCESS else {
            LogStore.shared.log("vm_protect(RW) failed: \(kr2)", level: .error)
            vm_deallocate(mach_task_self_, rwAddr, vm_size_t(poolSize))
            poolFailure = "Madeira could not make its JIT memory writable (vm_protect error \(kr2)). Restart Madeira and try again; "
                + "if it keeps happening, send the diagnostic log."
            return nil
        }

        let rwPtr = UnsafeMutableRawPointer(bitPattern: rwAddr)!
        LogStore.shared.log("RW mapping at \(String(format: "%p", Int(bitPattern: rwPtr)))")

        // ml358: the pool has NEVER been jetsam-exempt. jit_region_create()
        // applies NO_FOOTPRINT, but this path takes its RX pages from the
        // debugger and vm_remaps the RW alias, so every written pool page has
        // counted against phys_footprint in full — which is what killed ml357
        // ("Terminated due to memory issue" with 848MB of pool written). Apply
        // the ledger exemption to the shared object now that both aliases
        // exist; the helper logs footprint either side, so the next log says
        // whether the kernel honoured it. Non-fatal if refused.
        // ml360: the entry must be made over the RW ALIAS, not the RX view —
        // ml360's run showed mach_make_memory_entry_64(READ|WRITE) over the
        // debugger's RX pages fails with KERN_PROTECTION_FAILURE. Same vm
        // object either way; the RW alias actually permits the access.
        let exempt = jit_make_region_no_footprint(rwPtr, poolSize, "pool-RW-alias")
        // ml359: log the verdict through LogStore.log (which appends to the
        // file) — the ml358 run lost it because the jit_log callback only fed
        // the UI view. Detail (kr / footprint delta) is in the jit_log lines.
        LogStore.shared.log("[no-footprint] pool applied=\(exempt)", level: StikJITHelper.noFootprintLevel(exempt))

        LogStore.shared.log("JIT pool ready (debugger still attached).", level: .success)
        poolTaken = true

        return (rx: rxPtr, rw: rwPtr, size: poolSize)
    }

    /// Default requests retain the 16MB rounding. The page-fit opt-in never
    /// rounds a request up; A/B stay within their budget and C keeps its margin.
    private static func poolRunSize(available: vm_address_t, wanted: vm_address_t,
                                    pageFit: Bool) -> vm_address_t {
        let granule: vm_address_t = pageFit ? 0x4000 : 16 << 20
        let request: vm_address_t
        if pageFit {
            request = wanted & ~(granule - 1)
        } else {
            guard wanted <= vm_address_t.max - (granule - 1) else { return 0 }
            request = (wanted + granule - 1) & ~(granule - 1)
        }
        return min(available & ~(granule - 1), request)
    }

    /// [jit-lost-debugger] Gives back a region the debugger made for a request it never answered: it would
    /// take the place of the next request's pool in this app run.
    private static func releaseUnreportedRegion(size: vm_address_t, freeBefore: [vm_address_t]) {
        var mapped: [(base: UInt, size: UInt)] = []
        for start in freeBefore {
            var addr = start
            var rsize: vm_size_t = 0
            var info = vm_region_basic_info_data_64_t()
            var cnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
            var obj: mach_port_t = 0
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(cnt)) {
                    vm_region_64(mach_task_self_, &addr, &rsize, VM_REGION_BASIC_INFO_64, $0, &cnt, &obj)
                }
            }
            if kr == KERN_SUCCESS { mapped.append((UInt(addr), UInt(rsize))) }
        }
        guard let base = unreportedRegion(size: UInt(size), freeBefore: freeBefore.map { UInt($0) }, mapped: mapped) else { return }
        let kr = vm_deallocate(mach_task_self_, vm_address_t(base), vm_size_t(size))
        LogStore.shared.log(String(format: "[jit-lost-debugger] released the %luMB region the debugger left at 0x%lx (kr=%d)",
                                   Int(size >> 20), Int(base), kr))
    }

    /// madeira-bcd split pool: the free runs of at least `minSize` in [lo, hi).
    private static func freeRuns(_ lo: vm_address_t, _ hi: vm_address_t,
                                 minSize: vm_address_t) -> [(base: vm_address_t, size: vm_address_t)] {
        var runs: [(base: vm_address_t, size: vm_address_t)] = []
        var prevEnd = lo
        while prevEnd < hi {
            var addr = prevEnd
            var rsize: vm_size_t = 0
            var info = vm_region_basic_info_data_64_t()
            var cnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
            var obj: mach_port_t = 0
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(cnt)) {
                    vm_region_64(mach_task_self_, &addr, &rsize, VM_REGION_BASIC_INFO_64, $0, &cnt, &obj)
                }
            }
            let start = kr == KERN_SUCCESS ? min(addr, hi) : hi
            if start > prevEnd && start - prevEnd >= minSize { runs.append((prevEnd, start - prevEnd)) }
            if kr != KERN_SUCCESS || addr >= hi || rsize == 0 { break }
            prevEnd = max(prevEnd, addr + vm_address_t(rsize))
        }
        return runs
    }

    /// madeira-bcd split pool: the pool offsets ntdll never hands out, from region A's
    /// size and region B's offset. One hole [A's end, B); with pool-mid's region M the
    /// part below M becomes poolHole and the part above it poolHole2 (an empty part is
    /// no hole: then the other one is poolHole alone).
    private static func splitHoles(aSize: Int, bOff: Int, rxBase: vm_address_t) {
        poolHole2 = nil
        guard let mid = poolMid else {
            poolHole = bOff > aSize ? (off: aSize, end: bOff) : nil
            return
        }
        let mOff = Int(mid.base - rxBase)
        let mEnd = mOff + Int(mid.size)
        let below: (off: Int, end: Int)? = mOff > aSize ? (off: aSize, end: mOff) : nil
        let above: (off: Int, end: Int)? = bOff > mEnd ? (off: mEnd, end: bOff) : nil
        poolHole = below ?? above
        poolHole2 = below == nil ? nil : above
    }

    /// madeira-bcd pool-mid: the "[pool-split] JIT pool = ..." line for three regions.
    private static func midLayoutText(rxA: vm_address_t, sizeA: Int,
                                      second: (base: vm_address_t, size: vm_address_t)) -> String {
        var text = String(format: "[pool-split] JIT pool = RX [0x%lx,0x%lx) %luMB", Int(rxA), Int(rxA) + sizeA, sizeA >> 20)
        var total = sizeA + Int(second.size)
        if let mid = poolMid {
            text += String(format: " + [0x%lx,0x%lx) %luMB (pool-mid)", Int(mid.base), Int(mid.base + mid.size), Int(mid.size >> 20))
            total += Int(mid.size)
        }
        text += String(format: " + [0x%lx,0x%lx) %luMB as one %luMB span; pool offsets", Int(second.base),
                       Int(second.base + second.size), Int(second.size >> 20), total >> 20)
        if let h = poolHole {
            text += String(format: " [0x%lx,0x%lx) (%luMB, the mapping below the third region)", h.off, h.end, (h.end - h.off) >> 20)
        }
        if let h = poolHole2 {
            text += String(format: " and [0x%lx,0x%lx) (%luMB, the main thread's stack)", h.off, h.end, (h.end - h.off) >> 20)
        }
        return text + " are never handed out"
    }

    /// [exe-window-short] what holdShortExeWindow decides, from the first mapping at or above `base`:
    /// how much of [base, end) is free below it (whole 16KB pages, 1MB or more; else 0).
    static func shortExeWindow(base: UInt, end: UInt, occupantFound: Bool, occupant: UInt) -> UInt {
        guard occupantFound, occupant > base else { return 0 }
        let size = (min(occupant, end) - base) & ~UInt(0x3fff)
        return size >= 1 << 20 ? size : 0
    }

    /// [epic-exe-window] The program of the Epic game being started when it can load at one address only, else nil
    /// (ContentView.startLibraryEntry). An Epic game starts as the child of Madeira's own EpicGamesLauncher.exe
    /// (LibraryEntry.epicParent), which prefers the same 0x140000000. With the window lost it took the address, and the
    /// game ended with "failed to create main module ... status c0000018" (Alan Wake Remastered, 0.3.6: iOS's heap at
    /// 0x145d00000, the game needs [0x140000000,0x140f65000)).
    static var epicFixedBase: FixedBaseProgram?

    /// The free start of the lost window holds the whole program, so holding it (exe-window-short) lets the game load.
    static func epicWindowFits(_ program: FixedBaseProgram, end: UInt, occupantFound: Bool, occupant: UInt) -> Bool {
        let base: UInt = 0x140000000
        return program.base == base && program.end > base
            && program.end - base <= shortExeWindow(base: base, end: end, occupantFound: occupantFound, occupant: occupant)
    }

    private static func epicBehindHelper(end: vm_address_t, occupantFound: Bool, occupant: vm_address_t) -> Bool {
        guard let program = epicFixedBase, MadeiraConfig.flag("MADEIRA_EPIC_EXE_WINDOW", fallback: true) else { return false }   // default on; 0: off
        let fits = epicWindowFits(program, end: UInt(end), occupantFound: occupantFound, occupant: UInt(occupant))
        LogStore.shared.log(String(format: "[epic-exe-window] %@ can load only at [0x%lx,0x%lx) and starts behind EpicGamesLauncher.exe: %@ (env.MADEIRA_EPIC_EXE_WINDOW = 0 turns this off)",
                                   program.exe, program.base, program.end,
                                   fits ? "the free start of the window is held for it" : "the free start of the window is too small for it"),
                            level: fits ? .success : .error)
        return fits
    }

    /// The first pool request of this app run is still to come. ntdll reads WINE_IOS_EXE_WINDOW once per app run
    /// (ios_exe_win_init), so a hold made for a later start would never be released.
    private static var shortWindowPossible = true

    /// [exe-window-short] env.MADEIRA_EXE_WINDOW_SHORT = 1. When something sits inside [0x140000000, +128MB) at
    /// start, nothing was held, and dockhost.exe (relocatable, preferred base 0x140000000) took the address first; a
    /// game program with its relocations stripped then failed with "failed to create main module ... c0000018"
    /// (Hard Reset Redux on 0.2.221, a 16KB malloc page at 0x147d00000 or 0x141d00000). Hold the free part below
    /// the first mapping instead: ntdll releases it to a fixed-base program that fits. `windowHeld` stays false, so
    /// the pool is placed exactly as before.
    private static func holdShortExeWindow(base: vm_address_t, end: vm_address_t, occupantFound: Bool, occupant: vm_address_t,
                                           firstRequest: Bool) {
        guard firstRequest else {
            LogStore.shared.log("[exe-window-short] not the first start since Madeira opened: no short window (close Madeira and start this game first)")
            return
        }
        let size = shortExeWindow(base: UInt(base), end: UInt(end), occupantFound: occupantFound, occupant: UInt(occupant))
        guard size > 0 else {
            LogStore.shared.log("[exe-window-short] nothing free at 0x140000000: no short window (closing and reopening Madeira may move it)")
            return
        }
        var a = base
        let kr = vm_allocate(mach_task_self_, &a, vm_size_t(size), 0 /* VM_FLAGS_FIXED */)
        guard kr == KERN_SUCCESS else {
            LogStore.shared.log("[exe-window-short] could not hold \(size >> 10)KB at 0x140000000 (kr=\(kr))", level: .error)
            return
        }
        _ = vm_protect(mach_task_self_, a, vm_size_t(size), 0, VM_PROT_NONE)
        setenv("WINE_IOS_EXE_WINDOW", String(format: "%lx:%lx", Int(base), Int(size)), 1)
        LogStore.shared.log("[exe-window-short] rev=exe-window-short-1 holding [0x140000000,+\(size >> 10)KB) for a fixed-base program that fits "
            + "(env.MADEIRA_EXE_WINDOW_SHORT = 0 turns this off)", level: .success)
    }

    /// `pool-low = 1` in the game's own file or in madeira.cfg (region C, see POOL-LOW in allocatePool).
    private static var poolLowOn: Bool {
        ["1", "on", "true", "yes"].contains((MadeiraConfig.gameValue("pool-low") ?? MadeiraConfig.get("pool-low") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// [pool-stray-keep] env.MADEIRA_POOL_STRAY_KEEP = 1 (off by default; on for Cyberpunk 2077). When region B lands
    /// below the executable window instead of in its run, "released (kr=0)" frees nothing: the very next census still
    /// shows the range as taken. Five of five player launches with pool-low, for example Cyberpunk 2077 on 0.2.229
    /// (iPhone): B = [0x124c8c000,0x134ce0000) released at 12:51:02.668, and at .678 "[pool-low] free runs below the
    /// window: 0x134ce0000+179MB ... no region C" -- the free run starts at the exact byte where B ended. XNU leaves a
    /// permanent map entry in place without access and still returns KERN_SUCCESS (vm_map_delete); that this is why is
    /// unproven. So 240-331 MB of prepared executable memory was lost, region C with it, and the pool then ran out
    /// ("[jit-pool] EXHAUSTED"). With the switch on:
    ///   1. the lower runs are plugged again until none is left that could take B (a run that another thread
    ///      maps into between the census and the plug is refused, and first-fit then takes it);
    ///   2. a B that still lands below the window is kept and becomes region C.
    private static var poolStrayKeepOn: Bool {
        MadeiraConfig.early("MADEIRA_POOL_STRAY_KEEP", old: ProcessInfo.processInfo.environment["MADEIRA_POOL_STRAY_KEEP"]) == "1"
    }
    /// [pool-topup] env.MADEIRA_POOL_TOPUP = 1 (off by default; on for the games it was written for). 463 player launches
    /// that asked for 848 MB or more (builds 209 to 229): 351 got 848 MB or more and 2 of them ran out ("[jit-pool]
    /// EXHAUSTED"); 112 got less and 14 ran out. What cut the short ones: a 16 KB libmalloc block at +0x1d00000 of a
    /// 32 MB step above the window, there before any of our code runs (45 launches), a program window widened to
    /// 336 to 528 MB (18), or region B landing below the window. In most a free run of 200 to 500 MB was left over.
    /// With the switch on and a split pool shorter than asked:
    ///   1. the free run between regions A and B becomes region M, as with `pool-mid = 1` (`pool-mid = 0` still wins);
    ///   2. what is then still missing, 96 MB or more, is taken below the window as region C, as with `pool-low = 1`
    ///      but never more than is missing, so the pool costs no more memory than one that fitted.
    /// A game with its own `pool-low = 1` keeps that behaviour. `pool-low = 0` in its config turns part 2 off.
    private static var poolTopupOn: Bool {
        MadeiraConfig.early("MADEIRA_POOL_TOPUP", old: ProcessInfo.processInfo.environment["MADEIRA_POOL_TOPUP"]) == "1"
    }

    /// [pool-topup] an explicit `pool-low = 0` (the game's own file or madeira.cfg): no region C.
    private static var poolLowRefused: Bool {
        ["0", "off", "false", "no"].contains((MadeiraConfig.gameValue("pool-low") ?? MadeiraConfig.get("pool-low") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// [pool-topup] how much region C may add, in whole 16 MB steps: 0 when less than 96 MB is missing.
    static func topupMissing(asked: Int, have: Int) -> Int {
        let missing = asked - have
        return missing >= 96 << 20 ? missing & ~((16 << 20) - 1) : 0
    }
    private static var strayLow: (base: vm_address_t, size: vm_address_t)? = nil

    /// The lowest address the pool or region C may use (mode A, see allocatePool).
    private static let lowRegionFloor: vm_address_t = 0x119000000

    /// [pool-stray-keep] may a region B that landed at [base, base + size) serve as region C? Whole, 64 MB or more,
    /// above the low floor and below both the executable window and the pool.
    static func strayFitsLow(base: UInt, size: UInt, floor: UInt, window: UInt, pool: UInt) -> Bool {
        size >= 64 << 20 && base >= floor && base < window && size <= window - base && window <= pool
    }

    /// madeira-bcd split pool: the second debugger region. It is the largest free
    /// run between the first region and the dyld shared region (0x180000000), at
    /// most `want` (rounded up to 16MB by default, down to 16KB with page-fit)
    /// and at least 64MB. The debugger allocates
    /// first-fit, so every lower run that could take it is plugged for the request,
    /// as ml1040 does for the first region. The part between the two regions (the
    /// main thread's stack) gets PROT_NONE placeholders in its free gaps, so
    /// nothing else lands inside the pool's span. Returns nil, holding nothing,
    /// when no run qualifies or the region landed anywhere else.
    private static func takeSecondRegion(above aEnd: vm_address_t, want: Int, pageFit: Bool,
                                         exeWindow: (base: vm_address_t, size: vm_address_t),
                                         gapMayHoldWindow: Bool = false, keepStray: Bool = false)
        -> (base: vm_address_t, size: vm_address_t)? {
        guard want > 0 else { return nil }
        let ceiling: vm_address_t = 0x180000000           // SHARED_REGION_BASE_ARM64
        let runs = freeRuns(aEnd, ceiling, minSize: 64 << 20)
        let desc = runs.map { String(format: "0x%lx+%luMB", Int($0.base), Int($0.size >> 20)) }.joined(separator: " ")
        guard let best = runs.max(by: { $0.size < $1.size }) else {
            LogStore.shared.log("[pool-split] no free run of 64MB or more between the pool and 0x180000000 — the pool stays "
                + "one region", level: .error)
            return nil
        }
        let size = poolRunSize(available: best.size, wanted: vm_address_t(want), pageFit: pageFit)
        // The part between the regions must never hold the executable window:
        // the fixed-base main image would then sit inside the pool's span.
        // pool-pair-below (opt-in, `pool-pair-below = 1`): the pool is deliberately split around the window,
        // region A below it and B above it; the window then lies in WINE_IOS_JIT_HOLE, which ntdll never hands out.
        let gapHitsWindow = !gapMayHoldWindow && aEnd < exeWindow.base + exeWindow.size && best.base > exeWindow.base
        guard size >= 64 << 20, !gapHitsWindow else {
            LogStore.shared.log("[pool-split] free runs above the pool: \(desc) — "
                + (gapHitsWindow ? "the gap would hold the executable window" : "none fits 64MB")
                + "; the pool stays one region", level: .error)
            return nil
        }
        var plugs: [(vm_address_t, vm_size_t)] = []
        for h in freeRuns(0x100000000, best.base, minSize: size) {
            var a = h.base
            if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                if a == h.base { plugs.append((a, vm_size_t(h.size))) } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
            }
        }
        if poolStrayKeepOn {   // [pool-stray-keep] plug what the round above missed, a few times at most
            var rounds = 0
            var left = freeRuns(0x100000000, best.base, minSize: size)
            let missed = left.map { String(format: "0x%lx+%luMB", Int($0.base), Int($0.size >> 20)) }.joined(separator: " ")
            while !left.isEmpty && rounds < 8 {
                rounds += 1
                for h in left {
                    var a = h.base
                    if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                        if a == h.base { plugs.append((a, vm_size_t(h.size))) } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                    }
                }
                left = freeRuns(0x100000000, best.base, minSize: size)
            }
            if rounds > 0 {
                LogStore.shared.log("[pool-stray-keep] rev=pool-stray-keep-1 \(missed) could still take the \(size >> 20)MB second region after "
                    + "the first plugs; \(rounds) more round(s), \(left.count) left (env.MADEIRA_POOL_STRAY_KEEP = 0 turns this off)")
            }
        }
        let got = jit26_prepare_region(nil, Int(size))
        for (a, sz) in plugs { vm_deallocate(mach_task_self_, a, sz) }
        guard let p = got, p != UnsafeMutableRawPointer(bitPattern: 0) else {
            LogStore.shared.log("[pool-split] the debugger did not allocate the second region (\(size >> 20)MB) — the pool "
                + "stays one region", level: .error)
            return nil
        }
        let b = vm_address_t(bitPattern: p)
        if b < aEnd || b + size > ceiling || (!gapMayHoldWindow && aEnd < exeWindow.base + exeWindow.size && b > exeWindow.base) {
            if keepStray && strayFitsLow(base: UInt(b), size: UInt(size), floor: UInt(lowRegionFloor),
                                         window: UInt(exeWindow.base), pool: UInt(aEnd)) {
                strayLow = (b, size)
                LogStore.shared.log(String(format: "[pool-stray-keep] rev=pool-stray-keep-1 the second region landed at 0x%lx+%luMB, below "
                    + "the window, not in the run at 0x%lx -- kept for region C (env.MADEIRA_POOL_STRAY_KEEP = 0 turns this off)",
                    Int(b), Int(size >> 20), Int(best.base)))
                return nil
            }
            let dkr = vm_deallocate(mach_task_self_, b, vm_size_t(size))
            LogStore.shared.log(String(format: "[pool-split] the second region landed at 0x%lx, not in the run at 0x%lx — "
                + "released (kr=%d); the pool stays one region", Int(b), Int(best.base), dkr), level: .error)
            return nil
        }
        // madeira-bcd pool-mid: the largest free run between the regions, when the
        // budget leaves 64MB for it, as a third debugger region M (see poolHole2).
        // Placed first-fit like B, every lower run that could take it plugged.
        poolMid = nil
        let midText = (MadeiraConfig.gameValue("pool-mid") ?? MadeiraConfig.get("pool-mid") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let midBudget = want - Int(size)
        if (["1", "on", "true", "yes"].contains(midText) || (midText.isEmpty && poolTopupOn)) && midBudget >= 64 << 20,
           let run = freeRuns(aEnd, b, minSize: 64 << 20).max(by: { $0.size < $1.size }) {
            let msize = poolRunSize(available: run.size, wanted: vm_address_t(midBudget), pageFit: pageFit)
            if msize >= 64 << 20 {
                var mplugs: [(vm_address_t, vm_size_t)] = []
                for h in freeRuns(0x100000000, run.base, minSize: msize) {
                    var a = h.base
                    if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                        if a == h.base { mplugs.append((a, vm_size_t(h.size))) } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                    }
                }
                let mgot = jit26_prepare_region(nil, Int(msize))
                for (a, sz) in mplugs { vm_deallocate(mach_task_self_, a, sz) }
                if let mp = mgot, mp != UnsafeMutableRawPointer(bitPattern: 0) {
                    let m = vm_address_t(bitPattern: mp)
                    if m >= run.base && m + msize <= run.base + run.size {
                        poolMid = (base: m, size: msize)
                        LogStore.shared.log(String(format: "[pool-split] pool-mid: third debugger region 0x%lx+%luMB in the free run "
                            + "0x%lx+%luMB between the regions (pool-mid = 1)",
                            Int(m), Int(msize >> 20), Int(run.base), Int(run.size >> 20)), level: .success)
                    } else {
                        let dkr = vm_deallocate(mach_task_self_, m, vm_size_t(msize))
                        LogStore.shared.log(String(format: "[pool-split] pool-mid: the third region landed at 0x%lx, not in the run "
                            + "at 0x%lx — released (kr=%d)", Int(m), Int(run.base), dkr), level: .error)
                    }
                } else {
                    LogStore.shared.log("[pool-split] pool-mid: the debugger did not allocate the third region (\(msize >> 20)MB)",
                                        level: .error)
                }
            }
        }
        // PROT_NONE placeholders over the free gaps between the regions.
        var held = 0
        for g in freeRuns(aEnd, b, minSize: 0x4000) {
            var a = g.base
            if vm_allocate(mach_task_self_, &a, vm_size_t(g.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                if a == g.base {
                    _ = vm_protect(mach_task_self_, a, vm_size_t(g.size), 1, VM_PROT_NONE)
                    held += Int(g.size)
                } else { vm_deallocate(mach_task_self_, a, vm_size_t(g.size)) }
            }
        }
        LogStore.shared.log(String(format: "[pool-split] second debugger region 0x%lx+%luMB (free runs above the pool: %@); "
            + "between the regions: %luKB, %luKB of it free and now held PROT_NONE",
            Int(b), Int(size >> 20), desc, Int(b - aEnd) >> 10, held >> 10))
        return (b, size)
    }

    /// madeira-bcd pool-low: region C, the third debugger region. It is a free run in
    /// [0x119000000, the executable window) less `pool-low-margin` MB (128 by default)
    /// left free at the run's bottom, where Wine maps the children's relocatable main
    /// exes (PlayGTAV.exe 0x122c20000, Launcher.exe 0x129340000, RockstarService.exe
    /// 0x12ac20000 in the GTA V logs), in 16MB steps by default or 16KB with page-fit,
    /// and at least 64MB; it takes the run's TOP, next to the window. A run with a
    /// free run of the margin's size below it keeps no margin of its own: the children
    /// load bottom-up and find that run first (build 437: 134 + 184 MB, Launcher.exe at
    /// the bottom of the 134 MB run; with the margin counted inside each run neither
    /// qualified, the code buffers went to the pool tail and the image copies ran out).
    /// Of the runs, the one that leaves the largest C is taken. The debugger allocates
    /// first-fit, so the margin and every lower run that could take C are plugged for
    /// the request, as takeSecondRegion does. Only when the pool lies above the
    /// window: C must never be inside the pool's span. Returns nil, holding nothing,
    /// when no run qualifies or the region landed anywhere else.
    private static func takeLowRegion(poolRx: vm_address_t,
                                      exeWindow: (base: vm_address_t, size: vm_address_t),
                                      pageFit: Bool, atMost: vm_address_t = .max)
        -> (base: vm_address_t, size: vm_address_t)? {
        let lowFloor = lowRegionFloor                       // the pool's own low bound (mode A, see above)
        let marginText = (MadeiraConfig.gameValue("pool-low-margin") ?? MadeiraConfig.get("pool-low-margin") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let marginMB = max(0, min(Int(marginText) ?? 128, 4096))
        let margin = vm_address_t(marginMB) << 20
        // [pool-stray-keep] a region B that landed below the window is already prepared, and its range does not come
        // back when it is released: it is region C. No margin is kept (its bottom cannot be given back either).
        if let stray = strayLow {
            strayLow = nil
            if strayFitsLow(base: UInt(stray.base), size: UInt(stray.size), floor: UInt(lowFloor),
                            window: UInt(exeWindow.base), pool: UInt(poolRx)) {
                LogStore.shared.log(String(format: "[pool-stray-keep] region C 0x%lx+%luMB = the second region that landed below the window",
                                           Int(stray.base), Int(stray.size >> 20)), level: .success)
                return stray
            }
            let dkr = vm_deallocate(mach_task_self_, stray.base, vm_size_t(stray.size))
            LogStore.shared.log("[pool-stray-keep] the kept region does not fit below the pool -- released (kr=\(dkr))", level: .error)
        }
        guard poolRx >= exeWindow.base + exeWindow.size else {
            LogStore.shared.log(String(format: "[pool-low] the pool starts at 0x%lx, not above the executable window -- "
                + "no region C (the free run below the window is the pool's own)", Int(poolRx)), level: .error)
            return nil
        }
        let runs = freeRuns(lowFloor, exeWindow.base, minSize: 64 << 20)
        let desc = runs.map { String(format: "0x%lx+%luMB", Int($0.base), Int($0.size >> 20)) }.joined(separator: " ")
        // The margin a run keeps at its bottom: none when a lower run alone holds it.
        let ownMargin = { (r: (base: vm_address_t, size: vm_address_t)) -> vm_address_t in
            runs.contains(where: { $0.base < r.base && $0.size >= margin }) ? 0 : margin
        }
        let fits = runs.map { r -> (run: (base: vm_address_t, size: vm_address_t), keep: vm_address_t, size: vm_address_t) in
            let keep = ownMargin(r)
            let available = r.size > keep ? r.size - keep : 0
            let wanted = min(available, atMost)              // pool-topup: no more than the pool still lacks
            return (r, keep, poolRunSize(available: available, wanted: wanted, pageFit: pageFit))
        }
        let pick = fits.max(by: { $0.size < $1.size })
        let best = pick?.run
        let size = pick?.size ?? 0
        guard let best = best, size >= 64 << 20 else {
            LogStore.shared.log("[pool-low] free runs below the window: \(desc.isEmpty ? "none of 64MB" : desc) -- none "
                + "leaves 64MB after the \(marginMB)MB margin (pool-low-margin); no region C", level: .error)
            return nil
        }
        let target = best.base + best.size - size        // the run's top; the margin stays at its bottom
        var plugs: [(vm_address_t, vm_size_t)] = []
        var plugRuns = freeRuns(0x100000000, best.base, minSize: size)
        if target > best.base { plugRuns.append((base: best.base, size: target - best.base)) }
        for h in plugRuns {
            var a = h.base
            if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                if a == h.base { plugs.append((a, vm_size_t(h.size))) } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
            }
        }
        let got = jit26_prepare_region(nil, Int(size))
        for (a, sz) in plugs { vm_deallocate(mach_task_self_, a, sz) }
        guard let p = got, p != UnsafeMutableRawPointer(bitPattern: 0) else {
            LogStore.shared.log("[pool-low] the debugger did not allocate region C (\(size >> 20)MB) -- code buffers stay "
                + "in the pool", level: .error)
            return nil
        }
        let c = vm_address_t(bitPattern: p)
        if c < lowFloor || c + size > exeWindow.base || c + size > poolRx {
            let dkr = vm_deallocate(mach_task_self_, c, vm_size_t(size))
            LogStore.shared.log(String(format: "[pool-low] region C landed at 0x%lx, not below the window in the run at 0x%lx -- "
                + "released (kr=%d); code buffers stay in the pool", Int(c), Int(best.base), dkr), level: .error)
            return nil
        }
        LogStore.shared.log(String(format: "[pool-low] region C 0x%lx+%luMB (free runs below the window: %@; %luMB of the "
            + "run left free for the low images, pool-low-margin = %ld%@)%@",
            Int(c), Int(size >> 20), desc, Int((best.size - size) >> 20), marginMB,
            (pick?.keep == 0 && margin > 0 ? ", held by a lower run" : "") as String,
            c == target ? "" : String(format: " -- not at the run's top 0x%lx, a plug failed", Int(target))))
        if pageFit {
            LogStore.shared.log("[pool-low] page-fit C=\(size >> 10)KB; run remainder=\((best.size - size) >> 10)KB, pool-low-margin=\(margin >> 10)KB")
        }
        return (c, size)
    }

    /// madeira-bcd pool-low: ONE RW reservation from region C's RX base to the pool's
    /// end, each region aliased at its own RX offset in it, so C and the pool share
    /// the pool's RX->RW distance (FEX has one DualMap::WriteOffset for every code
    /// buffer). `regions` ascend by RX address, C first; the parts between them (the
    /// executable window, the main thread's stack) stay reserved PROT_NONE. Placement
    /// as mapSplitAlias: 0x7000000000 ANYWHERE, or FIXED at 0x7900000000 for Social
    /// Club layout 2 (the reservation then starts there; ntdll reads its base from C).
    /// Returns the reservation's base, or nil with nothing left mapped.
    private static func mapLowAlias(_ regions: [(rx: vm_address_t, size: vm_address_t)],
                                    tag: String = "[pool-low]") -> vm_address_t? {
        guard let first = regions.first, let last = regions.last, regions.count >= 2 else { return nil }
        let span = last.rx + last.size - first.rx
        var rw: vm_address_t = rwAliasHint()
        let rwFixed = rw == scLayout2Alias
        var kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), rwFixed ? 0 /* VM_FLAGS_FIXED */ : VM_FLAGS_ANYWHERE)
        if rwFixed && kr != KERN_SUCCESS {
            rwAliasDrop(kr)
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        } else if kr == KERN_SUCCESS && !rwAliasKeep(rw) {
            vm_deallocate(mach_task_self_, rw, vm_size_t(span))
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        if kr != KERN_SUCCESS && dropShortMapWowHold(kr) {
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        if kr == KERN_NO_SPACE && MadeiraConfig.flag("MADEIRA_RW_ALIAS_RETRY") {
            rw = 0
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        guard kr == KERN_SUCCESS else {
            LogStore.shared.log("\(tag) could not reserve \(span >> 20)MB for the RW alias (kr=\(kr))", level: .error)
            return nil
        }
        var curProt: vm_prot_t = 0
        var maxProt: vm_prot_t = 0
        var failed: String? = nil
        for r in regions {
            let want = rw + (r.rx - first.rx)
            var a = want
            let krMap = vm_remap(mach_task_self_, &a, vm_size_t(r.size), 0, 0 /* VM_FLAGS_FIXED */ | VM_FLAGS_OVERWRITE,
                                 mach_task_self_, r.rx, 0, &curProt, &maxProt, VM_INHERIT_NONE)
            let krRW = krMap == KERN_SUCCESS
                ? vm_protect(mach_task_self_, a, vm_size_t(r.size), 0, VM_PROT_READ | VM_PROT_WRITE)
                : krMap
            if krMap != KERN_SUCCESS || krRW != KERN_SUCCESS || a != want {
                failed = String(format: "region 0x%lx+%luMB: remap %d, protect %d, at 0x%lx not 0x%lx",
                                Int(r.rx), Int(r.size >> 20), krMap, krRW, Int(a), Int(want))
                break
            }
        }
        if let why = failed {
            vm_deallocate(mach_task_self_, rw, vm_size_t(span))
            LogStore.shared.log(String(format: "%@ RW alias at 0x%lx failed (%@)", tag, Int(rw), why), level: .error)
            return nil
        }
        // the parts between the regions are not pool memory: reserved, never accessible
        for i in 1..<regions.count {
            let gapLo = regions[i - 1].rx + regions[i - 1].size
            if regions[i].rx > gapLo {
                _ = vm_protect(mach_task_self_, rw + (gapLo - first.rx), vm_size_t(regions[i].rx - gapLo), 1, VM_PROT_NONE)
            }
        }
        return rw
    }

    /// madeira-bcd split pool: ONE RW alias for both regions at the same RX->RW
    /// distance, so the pool is a single span for ntdll and FEX. The alias of the
    /// part between them stays reserved and PROT_NONE. Returns the alias base, or
    /// nil with nothing left mapped.
    private static func mapSplitAlias(rxA: vm_address_t, sizeA: vm_address_t,
                                      rxB: vm_address_t, sizeB: vm_address_t) -> vm_address_t? {
        let span = rxB + sizeB - rxA
        // ml1037: the alias goes high, where it always lived (0x7000000000);
        // 0x7900000000 for Social Club layout 2 (rwAliasHint).
        var rw: vm_address_t = rwAliasHint()
        // Layout 2: FIXED at 0x7900000000 (an ANYWHERE hint there is not honoured).
        let rwFixed = rw == scLayout2Alias
        var kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), rwFixed ? 0 /* VM_FLAGS_FIXED */ : VM_FLAGS_ANYWHERE)
        if rwFixed && kr != KERN_SUCCESS {
            rwAliasDrop(kr)
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        } else if kr == KERN_SUCCESS && !rwAliasKeep(rw) {
            vm_deallocate(mach_task_self_, rw, vm_size_t(span))
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        if kr != KERN_SUCCESS && dropShortMapWowHold(kr) {
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        if kr == KERN_NO_SPACE && MadeiraConfig.flag("MADEIRA_RW_ALIAS_RETRY") {
            rw = 0
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        guard kr == KERN_SUCCESS else {
            LogStore.shared.log("[pool-split] could not reserve \(span >> 20)MB for the RW alias (kr=\(kr))", level: .error)
            return nil
        }
        var curProt: vm_prot_t = 0
        var maxProt: vm_prot_t = 0
        var a = rw
        let krA = vm_remap(mach_task_self_, &a, vm_size_t(sizeA), 0, 0 /* VM_FLAGS_FIXED */ | VM_FLAGS_OVERWRITE,
                           mach_task_self_, rxA, 0, &curProt, &maxProt, VM_INHERIT_NONE)
        var b = rw + (rxB - rxA)
        let krB = krA == KERN_SUCCESS
            ? vm_remap(mach_task_self_, &b, vm_size_t(sizeB), 0, 0 /* VM_FLAGS_FIXED */ | VM_FLAGS_OVERWRITE,
                       mach_task_self_, rxB, 0, &curProt, &maxProt, VM_INHERIT_NONE)
            : krA
        let krHole = vm_protect(mach_task_self_, rw + sizeA, vm_size_t(rxB - rxA - sizeA), 1, VM_PROT_NONE)
        let krRW = krB == KERN_SUCCESS
            ? max(vm_protect(mach_task_self_, rw, vm_size_t(sizeA), 0, VM_PROT_READ | VM_PROT_WRITE),
                  vm_protect(mach_task_self_, b, vm_size_t(sizeB), 0, VM_PROT_READ | VM_PROT_WRITE))
            : krB
        guard krA == KERN_SUCCESS, krB == KERN_SUCCESS, krRW == KERN_SUCCESS, a == rw, b == rw + (rxB - rxA) else {
            vm_deallocate(mach_task_self_, rw, vm_size_t(span))
            LogStore.shared.log(String(format: "[pool-split] RW alias at 0x%lx failed (remap %d/%d, protect %d, hole %d)",
                                       Int(rw), krA, krB, krRW, krHole), level: .error)
            return nil
        }
        return rw
    }

    /// Detach the debugger. Call this after Wine is done loading PE DLLs.
    static func detachDebugger() {
        LogStore.shared.log("Detaching debugger...")
        // [pool-addr-probe] test only, default off, log only (R-J2): pool-addr-probe = 1 (plain region) or 2 (remap)
        if let pm = Int(MadeiraConfig.gameValue("pool-addr-probe") ?? MadeiraConfig.get("pool-addr-probe") ?? "0"), pm == 1 || pm == 2 {
            madeira_pool_addr_probe(Int32(pm))
        }
        let attached = isDebuggerAttached(), t0 = Date()
        // [jit-early-pool] the debugger was let go in the library: this trap would have nobody to answer it.
        if !earlyDetached || attached {
            markDetach(open: true)
            jit26_detach()
            markDetach(open: false)
        }
        earlyDetached = false
        LogStore.shared.log("[jit-detach] attached before=\(attached) after=\(isDebuggerAttached()), took \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        // task #34: signal in-process waiters (share-probe poller). CS_DEBUGGED
        // is sticky post-detach, so an env flag is the reliable signal.
        setenv("MADEIRA_DETACHED", "1", 1)
        LogStore.shared.log("Debugger detached.", level: .success)
    }
}
