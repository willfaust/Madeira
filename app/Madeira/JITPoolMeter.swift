// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// The JIT pool's use for the performance overlay ("JIT 374/560 MB"), read from
/// the log lines the pool already writes: `JIT pool: RX=..., size=560MB` when it
/// is set up, and `[jit-pool] image ... used=0x../0x..` or
/// `[jit-pool] EXHAUSTED ... bump=0x../0x..` as code is loaded into it. Its size
/// changes from launch to launch (iPadOS decides how much contiguous space is free),
/// and a game that runs out of it stops: CS2 at the Valve logo on 2026-10-25 had
/// 560 MB of 896 MB and ran out loading v8.dll. LogStore feeds every line; the
/// overlay reads `text` once a second.
///
/// A split pool (`pool-split = 1`) is one span of pool offsets with one or two holes
/// that are never handed out (ntdll logs `[jit-pool] split pool: ... hole [0x..,0x..)`
/// and `[jit-pool] pool-mid: ... hole 2 [0x..,0x..)`). The span size and the end of
/// the latest allocation both include a hole once code sits above it, so the holes
/// come off both numbers and the text says "split". Lines about pool-low's region C
/// (`[pool-low] region C`) describe a separate region and are not counted.
enum JITPoolMeter {
    struct State: Equatable {
        var sizeMB: Int?
        var used: UInt64 = 0
        var total: UInt64 = 0
        var exhausted = 0
        var shrunk = false
        var holes: [Hole] = []
        /// (pool-fit) FEX's code buffers at the top of the pool (`tail_resv=0x..`, or the warmer's
        /// `tail=0x..`), the highest head and tail of this session, and how often the pool refused
        /// FEX a buffer size (`tail CAP: refusing`, `TAIL REFUSED`). `used` above is the head only.
        var tail: UInt64 = 0
        var headPeak: UInt64 = 0
        var tailPeak: UInt64 = 0
        var refused = 0
    }

    /// Pool offsets [start, end) that are never handed out.
    struct Hole: Equatable { var start: UInt64; var end: UInt64 }

    private static let lock = NSLock()
    private static var state = State()

    static func reset() { lock.lock(); state = State(); lock.unlock() }

    static var current: State { lock.lock(); defer { lock.unlock() }; return state }

    /// Cheap for lines that are not the pool's: one `contains` each.
    static func note(_ line: String) {
        let warmer = line.contains("[pool-warmer] cycle=")
        guard warmer || line.contains("JIT pool: RX=") || line.contains("[jit-pool] ") || line.contains("no hole fits a ") else { return }
        lock.lock(); defer { lock.unlock() }
        state = next(state, line)
        JITPoolFit.observe(state, tick: warmer)   // (pool-fit) this game's measured pool use, kept for its next start
    }

    static func next(_ previous: State, _ line: String) -> State {
        var s = previous
        if line.contains("no hole fits a ") { s.shrunk = true }
        if let r = line.range(of: "JIT pool: RX="), let size = line[r.upperBound...].range(of: "size=") {
            let value = UInt64(line[size.upperBound...].prefix { $0.isNumber })
            if let value, value <= UInt64.max >> 20 { s.sizeMB = Int(value) }
        }
        // (pool-fit) the warmer's line, about once a minute: "[pool-warmer] cycle=30 touched=.. pages (head=0x.. tail=0x..)".
        if let r = line.range(of: "[pool-warmer] cycle=") {
            let rest = line[r.upperBound...]
            if let head = hexPair(rest, after: "(head=0x"), let tail = hexPair(rest, after: " tail=0x") {
                s.used = head.0; s.tail = tail.0
                s.headPeak = max(s.headPeak, s.used); s.tailPeak = max(s.tailPeak, s.tail)
            }
            return s
        }
        if let r = line.range(of: "[jit-pool] ") {
            let rest = line[r.upperBound...]
            if rest.contains("[pool-low] region C") { return s }
            if rest.contains("tail CAP: refusing") || rest.contains("TAIL REFUSED") { s.refused += 1 }
            if rest.hasPrefix("split pool:") || rest.hasPrefix("pool-mid:"), !rest.contains("ignored"),
               let found = Self.hole(rest, after: rest.hasPrefix("split pool:") ? "hole [0x" : "hole 2 [0x"),
               s.holes.count < 2, !s.holes.contains(where: { $0.start < found.end && found.start < $0.end }) {
                s.holes.append(found)
                return s
            }
            if let pair = hexPair(rest, after: "used=0x") ?? hexPair(rest, after: "bump=0x") {
                s.used = pair.0
                if pair.1 > 0 { s.total = pair.1 }
            }
            if let tail = hexPair(rest, after: "tail_resv=0x") { s.tail = tail.0 }
            if rest.contains("EXHAUSTED") { s.exhausted += 1 }
            s.headPeak = max(s.headPeak, s.used); s.tailPeak = max(s.tailPeak, s.tail)
        }
        return s
    }

    /// "JIT 374/560 MB", "JIT FULL 560 MB" once it ran out, "(small)" / "(split)" notes;
    /// nil before the pool is set up. A split pool's holes are left out of both numbers.
    static func text(_ s: State) -> String? {
        let gap = s.holes.reduce(UInt64(0)) { $0 + ($1.end - $1.start) }
        let below = s.holes.reduce(UInt64(0)) { $0 + (min(s.used, $1.end) > $1.start ? min(s.used, $1.end) - $1.start : 0) }
        let span = s.total > 0 ? s.total : UInt64(s.sizeMB ?? 0) << 20
        guard s.total > 0 || s.sizeMB != nil else { return nil }
        let total = span - min(gap, span), used = s.used - min(below, s.used)
        let totalMB = (total >> 20) + (total & ((1 << 20) - 1) >= 1 << 19 ? 1 : 0)
        let usedMB = (used >> 20) + (used & ((1 << 20) - 1) >= 1 << 19 ? 1 : 0)
        let notes = [s.shrunk ? "small" : nil, s.holes.isEmpty ? nil : "split"].compactMap { $0 }
        if s.exhausted > 0 { return "JIT FULL \(totalMB) MB" + (s.holes.isEmpty ? "" : " (split)") }
        return "JIT \(usedMB)/\(totalMB) MB" + (notes.isEmpty ? "" : " (" + notes.joined(separator: ", ") + ")")
    }

    /// "hole [0x1d000000,0x25000000)" -> Hole(0x1d000000, 0x25000000).
    static func hole(_ text: Substring, after marker: String) -> Hole? {
        guard let r = text.range(of: marker) else { return nil }
        let first = text[r.upperBound...].prefix { $0.isHexDigit }
        let rest = text[r.upperBound...].dropFirst(first.count)
        guard rest.hasPrefix(",0x"), let start = UInt64(first, radix: 16),
              let end = UInt64(rest.dropFirst(3).prefix { $0.isHexDigit }, radix: 16), end > start else { return nil }
        return Hole(start: start, end: end)
    }

    /// "used=0x78000/0x23000000" -> (0x78000, 0x23000000).
    static func hexPair(_ text: Substring, after marker: String) -> (UInt64, UInt64)? {
        guard let r = text.range(of: marker) else { return nil }
        let first = text[r.upperBound...].prefix { $0.isHexDigit }
        guard let a = UInt64(first, radix: 16) else { return nil }
        let rest = text[r.upperBound...].dropFirst(first.count)
        guard rest.hasPrefix("/0x") else { return (a, 0) }
        return (a, UInt64(rest.dropFirst(3).prefix { $0.isHexDigit }, radix: 16) ?? 0)
    }
}

/// (pool-fit) A JIT pool sized to what this game used before. Off by default; `env.MADEIRA_POOL_FIT = 1` in a
/// game's own config turns it on for that game, `env.MADEIRA_POOL_FIT = 0` there turns it off again.
///
/// Why: on iOS 26 and later the debugger's prepare step writes into every page of the pool, so the whole pool
/// (896 MB asked) counts against the app's memory limit from the first second, used or not
/// (JITAllocator.c; `[phys-map] bands ... poolRX=864/844` two cycles into a run). Nothing gives the unused pages
/// back (`[no-footprint] ... pool stays jetsam-counted`), so the pool's size is its cost. Player logs up to
/// Dec 22 2026: Rocket League's highest use in 13 runs was 274 MB of images and 160 MB of FEX code buffers,
/// SpaceEngine's in 9 runs 390 MB and 32 MB, in pools of 880 to 896 MB, on devices whose limit is 4096 MB.
///
/// How: each start of a game records the highest head (images, RWX pages) and tail (FEX code buffers) the pool
/// reached, per game, as the run goes on (an iOS memory kill leaves no time to save at the end). After
/// `needRuns` runs of `longRunSeconds` or more, the next start asks for
///     head peak x 1.15 + tail peak + `marginMB`, rounded up to 64 MB, at least `floorMB`
/// and keeps the standard size when that is within 128 MB of it. `marginMB` is the pool's own 48 MB headroom
/// (ios_pool_head_reserve) plus one more 128 MB code buffer than the game ever held, so FEX is granted exactly
/// what it was granted in the measured runs: the pool refuses a buffer size only when room is short
/// (ios_pool_code_cap), and each refusal writes a line.
///
/// A fitted run is "short" when the pool ran out (`EXHAUSTED`), refused FEX a buffer size, or passed 90 % full.
/// The following starts then use the standard pool until that run has left the last `keepRuns`; after two
/// short runs the game is never fitted again. A fitted run that ran out does not get pool-split lines written
/// (JITPoolAuto): the pool was small by this code's choice, not by iPadOS's.
///
/// Never fitted: a game or madeira.cfg `pool` line (its size wins), `pool-low = 1` (it places the pool by its
/// size), Dock's compact pool, a launch without a library entry.
enum JITPoolFit {
    static let floorMB = 448, marginMB = 176, longRunSeconds = 300, needRuns = 3, keepRuns = 6, keepGames = 200
    static let storeKey = "jitPoolFit.v1"

    struct Run: Codable, Equatable {
        var headMB = 0, tailMB = 0, poolMB = 0, seconds = 0
        var fitted = false, short = false
    }
    struct History: Codable, Equatable {
        var runs: [Run] = []
        var shortRuns = 0
        var lastUse = 0.0
    }
    enum Choice: Equatable {
        case fit(mb: Int, headMB: Int, tailMB: Int, runs: Int)
        case standard(String)
    }

    /// The pool for the next start of a game with this history. Pure.
    static func choose(_ h: History, standard: Int) -> Choice {
        if h.shortRuns >= 2 { return .standard("a fitted pool ran short twice for this game") }
        if h.runs.contains(where: \.short) { return .standard("a fitted pool ran short in one of the last \(keepRuns) runs") }
        let long = h.runs.filter { $0.seconds >= longRunSeconds && $0.headMB > 0 }
        guard long.count >= needRuns else {
            return .standard("\(long.count) of \(needRuns) runs of \(longRunSeconds / 60) minutes or more measured so far")
        }
        let head = long.map(\.headMB).max() ?? 0, tail = long.map(\.tailMB).max() ?? 0
        let want = max(floorMB, (head * 115 / 100 + tail + marginMB + 63) / 64 * 64)
        guard want + 128 <= standard else {
            return .standard("this game used \(head) MB of images and \(tail) MB of code buffers: the standard pool stays")
        }
        return .fit(mb: want, headMB: head, tailMB: tail, runs: long.count)
    }

    /// A head or tail figure without a split pool's holes: ntdll counts from the pool's two ends, so both
    /// include a hole (nobody's memory) once an image or a code buffer lies past it.
    static func headBytes(_ s: JITPoolMeter.State, _ used: UInt64) -> UInt64 {
        used - min(used, inHoles(s, 0, used))
    }
    static func tailBytes(_ s: JITPoolMeter.State, _ tail: UInt64) -> UInt64 {
        let span = s.total > 0 ? s.total : UInt64(s.sizeMB ?? 0) << 20
        return tail - min(tail, inHoles(s, span - min(tail, span), span))
    }
    private static func inHoles(_ s: JITPoolMeter.State, _ lo: UInt64, _ hi: UInt64) -> UInt64 {
        s.holes.reduce(UInt64(0)) { sum, hole in
            let a = max(hole.start, lo), b = min(hole.end, hi)
            return sum + (b > a ? b - a : 0)
        }
    }

    /// True when a fitted run's pool was too small: it ran out, refused FEX a buffer size, or passed 90 % full.
    static func ranShort(_ s: JITPoolMeter.State) -> Bool {
        if s.exhausted > 0 || s.refused > 0 { return true }
        let gap = s.holes.reduce(UInt64(0)) { $0 + ($1.end - $1.start) }
        let span = s.total > 0 ? s.total : UInt64(s.sizeMB ?? 0) << 20
        let room = span - min(gap, span)
        return room > 0 && (headBytes(s, s.used) + tailBytes(s, s.tail)) >= room / 10 * 9
    }

    /// `history` with the running session's figures written into its last run. Pure.
    static func updated(_ history: History, _ s: JITPoolMeter.State, seconds: Int) -> History {
        var h = history
        guard var run = h.runs.popLast() else { return h }
        run.headMB = max(run.headMB, Int(min(headBytes(s, s.headPeak) >> 20, 1 << 20)))
        run.tailMB = max(run.tailMB, Int(min(tailBytes(s, s.tailPeak) >> 20, 1 << 20)))
        if let size = s.sizeMB { run.poolMB = size }
        run.seconds = max(run.seconds, seconds)
        if run.fitted, !run.short, ranShort(s) { run.short = true; h.shortRuns += 1 }
        h.runs.append(run)
        return h
    }

    /// `history` with a new, empty run for a start that asks for `poolMB`. Pure.
    static func started(_ history: History, poolMB: Int, fitted: Bool, now: Double) -> History {
        var h = history
        h.runs.append(Run(poolMB: poolMB, fitted: fitted))
        if h.runs.count > keepRuns { h.runs.removeFirst(h.runs.count - keepRuns) }
        h.lastUse = now
        return h
    }

    static func key(windowsPath: String, steamAppID: Int?, dock: Bool) -> String {
        (steamAppID.map { "steam:\($0)" } ?? windowsPath.lowercased()) + (dock ? "|dock" : "")
    }

    // MARK: the running session

    private static let lock = NSLock()
    private static var currentKey: String?
    private static var startedAt = Date()
    private static var saved = JITPoolMeter.State()
    static var defaults: UserDefaults = .standard
    /// Where the "ran short" line goes (the launch sets it to the app's log).
    static var say: ((String) -> Void)?
    /// True while the running game's pool is a fitted one (JITPoolAuto asks).
    private(set) static var fittedNow = false

    static func load() -> [String: History] {
        guard let data = defaults.data(forKey: storeKey),
              let all = try? JSONDecoder().decode([String: History].self, from: data) else { return [:] }
        return all
    }

    private static func save(_ all: [String: History]) {
        var all = all
        if all.count > keepGames {
            for old in all.sorted(by: { $0.value.lastUse < $1.value.lastUse }).prefix(all.count - keepGames) { all[old.key] = nil }
        }
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: storeKey) }
    }

    /// Called at each start, before the pool is made. Returns the size to ask for and the line for the log
    /// (nil when the switch is off and nothing is measured or said).
    static func begin(key: String?, standard: Int, ownSize: Bool, enabled: Bool, now: Date = Date()) -> (poolMB: Int, log: String?) {
        lock.lock(); defer { lock.unlock() }
        currentKey = nil; fittedNow = false; saved = JITPoolMeter.State(); startedAt = now
        guard enabled, let key else { return (standard, nil) }
        var all = load()
        let history = all[key] ?? History()
        var size = standard, text: String
        if ownSize {
            text = "standard pool: this start has its own pool size (pool, pool-low or Dock's compact pool)"
        } else {
            switch choose(history, standard: standard) {
            case let .fit(mb, head, tail, runs):
                size = mb; fittedNow = true
                text = "pool \(mb) MB instead of \(standard): the highest use in \(runs) measured runs was \(head) MB of images and \(tail) MB of code buffers"
            case let .standard(why):
                text = "standard pool: \(why)"
            }
        }
        all[key] = started(history, poolMB: size, fitted: fittedNow, now: now.timeIntervalSince1970)
        save(all)
        currentKey = key
        return (size, "[pool-fit] \(key): \(text). env.MADEIRA_POOL_FIT = 0 in the game's own config turns this off")
    }

    /// From JITPoolMeter.note, for every pool line. Saves when the peaks moved by 8 MB or more, when the run
    /// turned short, and at each warmer line (`tick`, about once a minute) so the run's length is kept.
    static func observe(_ s: JITPoolMeter.State, tick: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let key = currentKey else { return }
        let moved = s.headPeak >= saved.headPeak + (8 << 20) || s.tailPeak >= saved.tailPeak + (8 << 20)
        let short = fittedNow && ranShort(s) && !ranShort(saved)
        guard tick || moved || short else { return }
        var all = load()
        guard let history = all[key] else { return }
        all[key] = updated(history, s, seconds: Int(Date().timeIntervalSince(startedAt)))
        save(all)
        saved = s
        if short {
            let text = "[pool-fit] \(key): the fitted pool ran short (full \(s.exhausted)x, refused \(s.refused)x, head \(s.used >> 20) MB + tail \(s.tail >> 20) MB of \(s.sizeMB ?? 0) MB); the next starts use the standard pool"
            // Not from here: this runs inside the log's own line handler, under the meter's lock.
            if let say { DispatchQueue.global(qos: .utility).async { say(text) } }
        }
    }
}
