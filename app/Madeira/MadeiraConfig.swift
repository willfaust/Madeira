import Foundation

/// ml1095: ONE configuration file for every runtime switch: Documents/madeira.cfg
///
///     # comments start with #
///     key = value        (whitespace trimmed; the value runs to the end of the
///                         line, so it may contain '='; the last line wins)
///
/// Keys are the old per-file names without "madeira-" and ".txt"
/// (swap-mb, vram-mb, pool, totalphys, wx, ...). Environment exports are
/// "env.NAME = value". DXMT options are one line, "dxmt = a=b;c=d".
///
/// The native side reads the same file through build/madeira_cfg.h with the
/// same rules. When madeira.cfg is ABSENT the legacy one-value-per-file layout
/// still works; when it is PRESENT the legacy files are ignored, so the one
/// file is the single source of truth. `migrateLegacy()` writes madeira.cfg
/// from whatever legacy files exist, once, so they can then be deleted.
enum MadeiraConfig {
    static let fileName = "madeira.cfg"

    /// Every switch that used to live in its own Documents/madeira-<key>.txt.
    static let legacyKeys = [
        "swap-mb", "swap-canary", "vram-mb", "pool", "totalphys", "inproc-sync", "wx",
        "mono-bridge", "ctx-frame", "tf-trace", "usd-time", "real-suspend", "mono-suspend",
        "arena", "arena-mb", "arena-test", "fexfail", "remote", "remote-batch", "d3d12",
        "apicensus", "shadow", "census", "wxprobe", "args", "valley-args",
        "jumbo-mb", "jumbo-keep-mb", "iat-noexec", "vmwatch", "no-local-read", "vsps-fill",
    ]

    /// Looked up once: FileManager.urls(for:in:) touches the file system on every call, and the
    /// library asked for it (through all()) many times per redraw on the main thread.
    static let documents: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    static var url: URL? { documents?.appendingPathComponent(fileName) }
    static var present: Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    /// All key/value pairs of madeira.cfg (empty when the file is absent).
    ///
    /// Cached: the library reads switches while it builds a page, which is the main thread in the middle
    /// of a scroll, and reading and parsing the file each time cost frames. Each call stats the file (a change by
    /// anyone is seen at once) and parses it again only when its modification time or size moved.
    /// The stat itself is skipped when the last one was under a second ago: during a download the
    /// library redraws several times a second and every card read switches, so the main thread spent
    /// most of its time in stat (Test 12 log, Nov 11). Madeira's own writes call invalidate().
    static func all() -> [String: String] {
        guard let u = url else { return [:] }
        let now = ProcessInfo.processInfo.systemUptime
        cache.lock.lock()
        // [cfg-calls]: says in the log when the cache is read hundreds of times a second (a screen
        // redrawing in a loop), once per 10 s at most.
        cache.calls += 1
        if now - cache.windowStart >= 10 {
            let rate = Double(cache.calls) / (now - cache.windowStart)
            if cache.windowStart > 0, rate > 200 { fputs("[cfg-calls] madeira.cfg read \(Int(rate)) times a second\n", stderr) }
            cache.calls = 0; cache.windowStart = now
        }
        if let hit = cache.value, now - cache.checkedAt < 1.0 { cache.lock.unlock(); return hit }
        cache.lock.unlock()
        var info = stat()
        #if os(Linux)   // the host checks compile this file on Linux, where stat has st_mtim
        let stamp: String = stat(u.path, &info) == 0 ? "\(info.st_mtim.tv_sec).\(info.st_mtim.tv_nsec).\(info.st_size)" : ""
        #else
        let stamp: String = stat(u.path, &info) == 0 ? "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec).\(info.st_size)" : ""
        #endif
        cache.lock.lock()
        defer { cache.lock.unlock() }
        cache.checkedAt = now
        if let hit = cache.value, cache.stamp == stamp { return hit }
        let parsed = stamp.isEmpty ? [:] : (readText(u).map(parse) ?? [:])
        cache.value = parsed; cache.stamp = stamp; cache.exists = !stamp.isEmpty
        return parsed
    }

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var value: [String: String]?
        var stamp = ""
        var exists = false
        var checkedAt: TimeInterval = -1_000
        var calls = 0
        var windowStart: TimeInterval = 0
    }
    private static let cache = Cache()
    /// `present`, from the same cache as `all()`: no file system call per read.
    private static var presentCached: Bool { _ = all(); cache.lock.lock(); defer { cache.lock.unlock() }; return cache.exists }
    private static func invalidate() { cache.lock.lock(); cache.value = nil; cache.lock.unlock() }

    /// The key/value pairs of text in madeira.cfg's syntax, the last line winning.
    static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = v }
        }
        return out
    }

    /// [cfg-lossy-decode] A config file as text. One byte that is not valid UTF-8 (a pasted Latin 1
    /// character, a cut multi-byte one) used to make the whole read fail, so every other key looked
    /// unset and the next write dropped them all (upstream issue 617). Now the file always decodes: bad bytes
    /// become U+FFFD and every key stays. nil only when the file cannot be read at all.
    nonisolated static func readText(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    /// The value for `key`, trimmed, or nil when unset. Falls back to the legacy
    /// file ONLY when madeira.cfg does not exist.
    static func get(_ key: String) -> String? {
        if presentCached { return all()[key] }
        guard let d = documents,
              let txt = try? String(contentsOf: d.appendingPathComponent("madeira-\(key).txt"), encoding: .utf8)
        else { return nil }
        return txt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A library game's own lines (Game details › This game's config): written to
    /// Application Support for each launch and named by MADEIRA_CFG_GAME, which
    /// build/madeira_cfg.h reads after madeira.cfg so a key there wins, and whose
    /// env.NAME lines WineProcessBridge.m exports after madeira.cfg's.
    static var gameURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("madeira-game.cfg")
    }

    /// `key` from the running game's own lines, or nil (also when empty). The
    /// native reader lets it win on its own; Swift readers that merge (dxmt) ask.
    /// madeira-bcd: whichever file MADEIRA_CFG_GAME names -- a game's own
    /// GameProfiles.swift file, or the merged madeira-game.cfg (applyGame) --
    /// with the same parser GameProfile uses.
    static func gameValue(_ key: String) -> String? {
        guard let p = getenv("MADEIRA_CFG_GAME"), case let path = String(cString: p), !path.isEmpty,
              let text = readText(URL(fileURLWithPath: path)) else { return nil }
        return parse(text)[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// (early-config-lines) A switch that is read before WineProcessBridge.m exports the env lines, or after a fix was
    /// turned on for this game in the environment only: the game's own line, then madeira.cfg's, then the environment,
    /// the order the native readers use. `old` is what the caller read before this, used while the switch is off.
    static func early(_ name: String, old: @autoclosure () -> String?) -> String? {
        guard flag("MADEIRA_EARLY_CONFIG_LINES") else { return old() }
        return gameValue("env." + name) ?? get("env." + name) ?? getenv(name).map { String(cString: $0) }
    }

    /// Makes `text` the running game's lines: written and exported as
    /// MADEIRA_CFG_GAME when it sets anything, otherwise the variable is unset
    /// and the file removed, so a previous game's lines never apply. Returns the
    /// pairs it applied; throws (with the variable unset) when the file cannot
    /// be written.
    ///
    /// madeira-bcd: a game's own GameProfiles.swift file (Application
    /// Support/GameConfigs/<hash>.cfg) is exported as MADEIRA_CFG_GAME by
    /// BCDLaunch.applyExtras on the main thread before this runs on the launch
    /// worker. That file stays the game's file: with no lines of the entry's own
    /// it is left exported exactly as it was (the owner's per-game profiles run
    /// unchanged); with some, both are written to madeira-game.cfg, the entry's
    /// lines first and the game's file after them, so a key the game's file sets
    /// wins. A launch without a game file (applyExtras unset the variable) is
    /// upstream's behaviour unchanged.
    @discardableResult
    static func applyGame(_ text: String?) throws -> [String: String] {
        endGame()
        let applied = try writeGame(text)
        // (game-line-first) `all()`, not flag(): the switch is app-wide and must not ask itself.
        if let on = all()["env.MADEIRA_GAME_LINE_FIRST"], !["0", "off", "no", "false"].contains(on.lowercased()) { running.set(applied) }
        return applied
    }

    /// (game-line-first) The running game's own lines, for flag(). Set by applyGame, cleared when the
    /// session ends (LibraryModel.finish), so Settings and the library never see a game's lines.
    /// Off by default: env.MADEIRA_GAME_LINE_FIRST = 1 in madeira.cfg turns this on; flag() reads madeira.cfg first, as before.
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var pairs: [String: String] = [:]
        func set(_ p: [String: String]) { lock.lock(); pairs = p; lock.unlock() }
        func value(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return pairs[key].flatMap { $0.isEmpty ? nil : $0 } }
    }
    private static let running = Running()
    static func endGame() { running.set([:]) }

    /// (cfg-semicolon) A game's own lines with one ";" taken off the end of a number: "pool-split = 1;" was read as "1;",
    /// which counts as off (player log: "[madeira-env] game MADEIRA_X64_IMAGE_NOCOPY=1;"). Only plain numbers: a list
    /// value may end in ";". Off: env.MADEIRA_CFG_SEMICOLON = 0 in madeira.cfg.
    static func withoutSemicolons(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?m)^([ \t]*[A-Za-z][A-Za-z0-9_.-]*[ \t]*=[ \t]*-?[0-9]+)[ \t]*;[ \t]*(?=\r?$)"#,
                                  with: "$1", options: .regularExpression)
    }

    private static func writeGame(_ raw: String?) throws -> [String: String] {
        let clean = flag("MADEIRA_CFG_SEMICOLON")
        let text = clean ? raw.map(withoutSemicolons) : raw
        let profileURL = bcdProfileURL()
        unsetenv("MADEIRA_CFG_GAME")
        let pairs = parse(text ?? "")
        guard let u = gameURL else { return [:] }
        if let profileURL {
            let ownText = readText(profileURL) ?? ""
            let profileText = clean ? withoutSemicolons(ownText) : ownText
            let profilePairs = parse(profileText)
            // The game's own file is read as it is, unless a semicolon was taken out of it: then the copy below is.
            if (pairs.isEmpty || text == nil) && profileText == ownText {
                try? FileManager.default.removeItem(at: u)
                if !profilePairs.isEmpty { setenv("MADEIRA_CFG_GAME", profileURL.path, 1) }
                return profilePairs
            }
            do {
                let text = text ?? ""
                let merged = (text.hasSuffix("\n") ? text : text + "\n")
                    + "# the game's own file (\(profileURL.lastPathComponent)), after the lines above so it wins\n"
                    + profileText
                try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try (merged.hasSuffix("\n") ? merged : merged + "\n").write(to: u, atomically: true, encoding: .utf8)
                setenv("MADEIRA_CFG_GAME", u.path, 1)
                return pairs.merging(profilePairs) { $1 }
            }
        }
        guard !pairs.isEmpty, let text else {
            try? FileManager.default.removeItem(at: u)
            return [:]
        }
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (text.hasSuffix("\n") ? text : text + "\n").write(to: u, atomically: true, encoding: .utf8)
        setenv("MADEIRA_CFG_GAME", u.path, 1)
        return pairs
    }

    /// madeira-bcd: the GameProfiles.swift file MADEIRA_CFG_GAME names right now
    /// (a file directly inside Application Support/GameConfigs), else nil --
    /// also for upstream's own madeira-game.cfg.
    private static func bcdProfileURL() -> URL? {
        // GameProfile.directory's folder, named here so this file compiles on its own
        // (the onboarding, runtime-settings and early-config host checks build it alone).
        guard let p = getenv("MADEIRA_CFG_GAME"), case let path = String(cString: p), !path.isEmpty,
              let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("GameConfigs", isDirectory: true)
        let url = URL(fileURLWithPath: path)
        guard url.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path,
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    static func bool(_ key: String, default dflt: Bool = false) -> Bool {
        guard let v = get(key) else { return dflt }
        return ["1", "on", "true", "yes"].contains(v)
    }

    /// Set or remove one key in madeira.cfg (Settings). Comments and every
    /// other line are kept; earlier lines for the key are dropped and the new
    /// value is appended; a nil value removes the key. Without madeira.cfg the
    /// legacy files are migrated first, so writing one key never hides the
    /// switches that still live in madeira-*.txt files.
    @discardableResult
    static func set(_ key: String, _ value: String?) -> Bool {
        guard let u = url else { return false }
        if !present { migrateLegacy(log: { _ in }) }
        let text = readText(u) ?? ""
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }).map(String.init)
        if lines.last == "" { lines.removeLast() }
        lines.removeAll { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { return false }
            return t[..<eq].trimmingCharacters(in: .whitespaces) == key
        }
        if let value { lines.append("\(key) = \(value)") }
        let out = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        defer { invalidate() }
        do { try out.write(to: u, atomically: true, encoding: .utf8); return true } catch { return false }
    }

    /// An app-side switch spelled like the native ones: the running game's own
    /// `env.NAME = value` line, else madeira.cfg's, else the process environment, else
    /// `fallback`: the order the native readers use (madeira_cfg_get). "0", "off",
    /// "no" and "false" (any case) mean off; any other value means on (ml-er9: was
    /// every value but "0").
    static func flag(_ name: String, fallback: Bool = true) -> Bool {
        func on(_ v: String) -> Bool { !["0", "off", "no", "false"].contains(v.lowercased()) }
        if let v = running.value("env." + name) { return on(v) }
        if presentCached, let v = all()["env." + name] { return on(v) }
        return getenv(name).map { on(String(cString: $0)) } ?? fallback
    }

    /// One-time migration: with no madeira.cfg and at least one legacy file,
    /// write madeira.cfg from them. Legacy files are left in place (ignored from
    /// now on) so nothing is destroyed; the log names them so they can be deleted.
    /// Returns the keys that were migrated.
    @discardableResult
    static func migrateLegacy(log: (String) -> Void) -> [String] {
        guard let d = documents, let u = url, !present else { return [] }
        var lines = ["# Madeira configuration (ml1095): one file for every switch.",
                     "# key = value; lines starting with # are comments; the last line wins.",
                     "# Keys are the old file names without 'madeira-' and '.txt'.",
                     "# Environment exports: env.NAME = value. DXMT options: dxmt = a=b;c=d.",
                     ""]
        var migrated: [String] = []
        for key in legacyKeys {
            guard let txt = try? String(contentsOf: d.appendingPathComponent("madeira-\(key).txt"), encoding: .utf8) else { continue }
            let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append("\(key) = \(v)")
            migrated.append(key)
        }
        if let txt = try? String(contentsOf: d.appendingPathComponent("madeira-dxmt.txt"), encoding: .utf8) {
            let parts = txt.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" })
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
            if !parts.isEmpty { lines.append("dxmt = " + parts.joined(separator: ";")); migrated.append("dxmt") }
        }
        if let txt = try? String(contentsOf: d.appendingPathComponent("madeira-env.txt"), encoding: .utf8) {
            for raw in txt.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "="), eq != line.startIndex else { continue }
                lines.append("env.\(line[..<eq]) = \(line[line.index(after: eq)...])")
            }
            migrated.append("env")
        }
        guard !migrated.isEmpty else { return [] }
        defer { invalidate() }
        do {
            try (lines.joined(separator: "\n") + "\n").write(to: u, atomically: true, encoding: .utf8)
            log("madeira.cfg written from legacy files (\(migrated.joined(separator: ", "))); the madeira-*.txt files are now ignored and can be deleted")
        } catch {
            log("madeira.cfg could not be written: \(error)")
            return []
        }
        return migrated
    }

    /// Once madeira.cfg exists the legacy files are dead weight: remove every
    /// known switch file (never logs, traces or the input map). Idempotent.
    /// Returns the names removed.
    @discardableResult
    static func deleteLegacyFiles(log: (String) -> Void) -> [String] {
        guard present, let d = documents else { return [] }
        var removed: [String] = []
        for name in legacyKeys.map({ "madeira-\($0).txt" }) + ["madeira-env.txt", "madeira-dxmt.txt"] {
            let u = d.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: u.path) else { continue }
            do { try FileManager.default.removeItem(at: u); removed.append(name) }
            catch { log("could not remove \(name): \(error)") }
        }
        if !removed.isEmpty { log("removed legacy config files (madeira.cfg is the one file now): " + removed.joined(separator: ", ")) }
        return removed
    }
}
