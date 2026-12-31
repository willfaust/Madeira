// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import Darwin
import Network

/// JIT pool size of a Dock session. A Dock session runs no desktop Steam
/// client (no Chromium helper fan-out), so it can live with a smaller pool.
/// Opt-in per launch (the Dock sheet's toggle, default from
/// `env.MADEIRA_DOCK_COMPACT_POOL`, off unless set to 1). It never applies
/// outside a Dock launch, and an explicit madeira.cfg `pool` still wins
/// because the caller applies that afterwards.
enum DockPerformancePolicy {
    static let compactPoolMB = 512

    static func sessionPoolMB(standard: Int, dock: Bool, compact: Bool) -> Int {
        dock && compact ? min(standard, compactPoolMB) : standard
    }
}

enum DockError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// A game Steam's client has installed in the prefix, read from its
/// `steamapps/appmanifest_<appid>.acf`.
struct DockGame: Identifiable, Equatable, Sendable, Codable {
    let id: Int                 // App ID
    let name: String
    let installDir: String      // one folder name under <library>/common
    let library: String         // drive-relative steamapps folder
    let installed: Bool         // StateFlags has "fully installed"
    let customExecutables: Bool // the install record lists per-user executables (CheckGuid)
    var needsRepair: Bool? = nil // (manifest-keep) the record cannot be read now; this is its last good reading

    /// Windows path of the game's folder, which Dock requires Valve's client to resolve to.
    var windowsInstallPath: String {
        "C:\\" + (library + "/common/" + installDir).replacingOccurrences(of: "/", with: "\\")
    }
}

/// (manifest-keep) A record that is there but cannot be read or parsed keeps the game's last good entry, marked
/// "needs repair", instead of dropping the game and offering Install (Dec 10 2026: garbled appmanifest files on a
/// drive; games left the library one scan at a time). Nothing is written to any library: the last good readings are
/// kept in the app's own settings. Every skipped record is logged. Off in every build until the drive investigation
/// says it is safe; on: env.MADEIRA_MANIFEST_KEEP = 1.
enum ManifestKeep {
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_MANIFEST_KEEP", default: false) }
    private static let key = "madeiraManifestLastGood.v1"
    private static let lock = NSLock()
    private static var last: [String: DockGame] = UserDefaults.standard.data(forKey: key)
        .flatMap { try? JSONDecoder().decode([String: DockGame].self, from: $0) } ?? [:]
    private static var changed = false
    private static var broken: [String: Int] = [:]      // record path -> the App ID its file name states
    private static var logged: [String: String] = [:]   // record path -> the line last logged for it
    private static var retried: Set<String> = []
    private static var retryWanted = false

    private static func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    private static func log(_ line: String) { DispatchQueue.main.async { LogStore.shared.log(line) } }

    /// The record is unreadable now: no install, update or repair may write over it.
    static func isBroken(_ appID: Int) -> Bool { enabled && locked { broken.values.contains(appID) } }

    static func reason(_ data: Data) -> String {
        if data.isEmpty { return "empty file" }
        if data.count > 1 << 20 { return "too big" }
        if data.contains(0) { return "NUL bytes (garbled)" }
        let opens = data.filter { $0 == UInt8(ascii: "{") }.count, closes = data.filter { $0 == UInt8(ascii: "}") }.count
        if opens == 0 { return "missing {" }
        if opens > closes { return "ends early (EOF)" }
        return "not a usable app record (text, appid or installdir)"
    }

    static func good(_ path: String, _ game: DockGame) {
        locked {
            broken[path] = nil; logged[path] = nil; retried.remove(path)
            if last[path] != game { last[path] = game; changed = true }
        }
    }

    /// A record that is listed but did not give a game. Returns its last good reading, if one is kept.
    static func bad(_ path: String, appID: Int?, reason: String) -> DockGame? {
        let on = enabled
        return locked {
            var kept: DockGame?
            if on {
                if let appID { broken[path] = appID }
                if retried.insert(path).inserted { retryWanted = true }
                kept = last[path]
                kept?.needsRepair = true
            }
            let line = "[manifest-keep] skipped C:/\(path): \(reason); " +
                (!on ? "keep is off" : kept == nil ? "no last good entry" : "last good entry kept (needs repair)")
            if logged[path] != line { logged[path] = line; log(line) }
            return kept
        }
    }

    /// Records that gave a game before and are no longer listed: dropped, and said in the log.
    static func gone(library: String, listed: Set<String>) {
        locked {
            let head = library + "/"
            for path in Set(last.keys).union(broken.keys) where path.hasPrefix(head) {
                let file = String(path.dropFirst(head.count))
                guard !file.contains("/"), !listed.contains(file) else { continue }
                log("[manifest-keep] record file gone: C:/\(path) (the game is no longer listed from it)")
                last[path] = nil; broken[path] = nil; logged[path] = nil; changed = true
            }
        }
    }

    /// The library's folder is there but cannot be listed: its last good entries.
    static func unlisted(_ library: String) -> [DockGame] {
        let on = enabled
        return locked {
            let head = library + "/"
            let kept = !on ? [] : last.filter { $0.key.hasPrefix(head) }.sorted { $0.key < $1.key }.map { entry -> DockGame in
                var game = entry.value; game.needsRepair = true; return game
            }
            let line = "[manifest-keep] cannot list C:/\(library): \(kept.count) last good entries kept"
            if logged[library] != line { logged[library] = line; log(line) }
            if on, retried.insert(library).inserted { retryWanted = true }
            return kept
        }
    }

    /// True once after a record failed for the first time: the scan reads again a few seconds later.
    static func takeRetry() -> Bool { locked { defer { retryWanted = false }; return retryWanted } }

    static func save() {
        locked {
            guard changed, enabled, let data = try? JSONEncoder().encode(last) else { return }
            changed = false
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Madeira Dock: a small headless host (madeira-dock, built by
/// build/madeira-dock/build.sh into arm64ec-windows/dockhost.exe) that loads
/// Valve's genuine Windows Steam client inside the Wine session, signs in
/// with the user's own refresh token and asks the client to start an
/// installed game with Valve's own LaunchApp. Valve's client performs the
/// online authentication and licence checks; the game and its DRM are
/// untouched. The host drives undocumented client interfaces and supports
/// only client builds it has verified by SHA-256; anything else fails closed
/// with a report code.
///
/// The app side is this contract: environment variables, a one-use sign-in
/// transfer file and a numeric report file (C:\madeira-dock.txt).
enum MadeiraDock {
    /// `env.MADEIRA_DOCK = 0` hides Dock. Without a built dockhost.exe it is hidden too.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_DOCK", default: true) && bundled }
    static var bundled: Bool {
        Bundle.main.url(forResource: "dockhost", withExtension: "exe", subdirectory: "arm64ec-windows") != nil
    }
    static let executable = "C:\\windows\\system32\\dockhost.exe"

    static var prefix: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!.appendingPathComponent("wine")
    }
    static var drive: URL { prefix.appendingPathComponent("drive_c") }
    static var clientRoot: URL { drive.appendingPathComponent(SteamRuntimeFiles.relativeRoot, isDirectory: true) }
    static var clientInstalled: Bool {
        FileManager.default.fileExists(atPath: clientRoot.appendingPathComponent("steamclient64.dll").path)
    }

    // MARK: Installed games

    static func validAppID(_ value: Int) -> Bool { value > 0 && UInt64(value) < UInt64(UInt32.max) }

    /// One folder name: no separators, drive letters, parent references or control characters.
    static func validFolderName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 240 && name != "." && name != ".." &&
            !name.contains("/") && !name.contains("\\") && !name.contains(":") && !name.contains("\"") &&
            !name.unicodeScalars.contains { $0.value < 32 } && !name.hasSuffix(" ") && !name.hasSuffix(".")
    }

    /// The game an app manifest describes, or nil when it is not one Dock can start.
    static func game(manifest data: Data, library: String) -> DockGame? {
        guard data.count <= 1 << 20, var parser = try? SteamKeyValues(data), let root = try? parser.read(),
              let state = root["AppState"], let appID = state["appid"]?.string.flatMap({ Int($0) }), validAppID(appID),
              let folder = state["installdir"]?.string, validFolderName(folder) else { return nil }
        let flags = state["StateFlags"]?.string.flatMap { UInt32($0) } ?? 0
        let name = state["name"]?.string.map { String($0.prefix(200)) } ?? ""
        return DockGame(id: appID, name: name.isEmpty ? "App \(appID)" : name, installDir: folder, library: library,
                        installed: flags & 4 != 0, customExecutables: !(state["CheckGuid"]?.fields.isEmpty ?? true))
    }

    /// A record's depots: the ones it lends from each owner app (`SharedDepots`, depot -> owner)
    /// and the ones installed for the app itself (`InstalledDepots`).
    static func depots(manifest data: Data) -> (lent: [Int: Set<String>], installed: Set<String>) {
        guard data.count <= 1 << 20, var parser = try? SteamKeyValues(data), let root = try? parser.read(),
              let state = root["AppState"], let appID = state["appid"]?.string.flatMap({ Int($0) }) else { return ([:], []) }
        var lent: [Int: Set<String>] = [:]
        for (depot, owner) in (state["SharedDepots"]?.fields ?? [:]).prefix(64) {
            guard let ownerID = owner.string.flatMap({ Int($0) }), validAppID(ownerID), ownerID != appID else { continue }
            lent[ownerID, default: []].insert(depot)
        }
        return (lent, Set((state["InstalledDepots"]?.fields ?? [:]).keys.prefix(256)))
    }

    /// [steam-refused-record] What the install records say when Steam refuses a start for missing content (17, 19, 20):
    /// the game's own record and the ones of the apps it takes shared depots from, with each depot it needs there.
    /// Numbers only, read once per refusal, nothing is written. No log said so far why Steam refuses.
    static func refusedRecords(app: Int, drive: URL) -> [String] {
        func record(_ id: Int) -> (SteamValue, Data)? {
            for library in steamLibraries(drive: drive) {
                let url = drive.appendingPathComponent(library + "/appmanifest_\(id).acf")
                guard let data = try? Data(contentsOf: url), data.count <= 1 << 20, var parser = try? SteamKeyValues(data),
                      let state = (try? parser.read())?["AppState"] else { continue }
                return (state, data)
            }
            return nil
        }
        func numbers(_ state: SteamValue) -> String {
            ["StateFlags", "UpdateResult", "buildid", "TargetBuildID"].map { "\($0)=\(state[$0]?.string.flatMap { UInt64($0) }.map(String.init) ?? "-")" }.joined(separator: " ")
        }
        guard let (own, data) = record(app) else { return ["app=\(app) record=missing"] }
        let lent = depots(manifest: data).lent
        var lines = ["app=\(app) \(numbers(own)) owners=\(lent.count)"]
        for (owner, needed) in lent.sorted(by: { $0.key < $1.key }).prefix(8) {
            guard let (state, _) = record(owner) else { lines.append("app=\(app) owner=\(owner) record=missing"); continue }
            let held = state["InstalledDepots"]?.fields ?? [:]
            let list = needed.sorted().prefix(16).map { "\($0):\(held[$0]?["manifest"]?.string.flatMap { UInt64($0) }.map(String.init) ?? "missing")" }
            lines.append("app=\(app) owner=\(owner) \(numbers(state)) needs=\(list.joined(separator: ","))")
        }
        return lines
    }

    /// Installed games in the client's own library (`<client>/steamapps`) and the other
    /// libraries on C: that its `libraryfolders.vdf` lists. Read-only.
    static func games(drive: URL) -> [DockGame] {
        let fm = FileManager.default
        let libraries = steamLibraries(drive: drive)
        let external = ExternalDrives.steamLibraries
        var result: [DockGame] = []
        // Apps that only lend depots to another install ("Shared Only", e.g. GTA V
        // Enhanced's RGL/SC 1899670) have a record but nothing to start. A game that
        // lends depots but has its own installed too (a base game whose depots its
        // expansions share) stays: the same test as the uninstall (SteamInstall.swift).
        var lent: [Int: Set<String>] = [:], installed: [Int: Set<String>] = [:]
        var from: [Int: String] = [:] // App ID -> the record its entry came from
        let keep = ManifestKeep.enabled
        func add(_ game: DockGame, depots held: Set<String>, path: String) {
            if let index = result.firstIndex(where: { $0.id == game.id }) {
                // The same App ID twice: the first one listed wins (the client's own, then the ones its
                // libraryfolders.vdf lists, then drive libraries), but a readable record beats a kept one.
                // Only that copy is ever offered for a move.
                let replace = result[index].needsRepair == true && game.needsRepair != true
                noteDuplicate(appID: game.id, using: replace ? path : from[game.id] ?? result[index].library,
                              other: replace ? from[game.id] ?? result[index].library : path)
                guard replace else { return }
                result.remove(at: index)
            }
            installed[game.id] = held
            from[game.id] = path
            result.append(game)
        }
        for library in libraries.prefix(32) {
            let folder = drive.appendingPathComponent(library, isDirectory: true)
            let isExternal = external.contains { $0.caseInsensitiveCompare(library) == .orderedSame }
            guard isExternal || folder.resolvingSymlinksInPath().path.hasPrefix(drive.resolvingSymlinksInPath().path + "/")
            else { continue }
            guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else {
                if fm.fileExists(atPath: folder.path) {
                    for game in ManifestKeep.unlisted(library) { add(game, depots: [], path: library) }
                }
                continue
            }
            let records = names.sorted().prefix(2000).filter { $0.hasPrefix("appmanifest_") && $0.hasSuffix(".acf") }
            ManifestKeep.gone(library: library, listed: Set(records))
            for file in records {
                let path = library + "/" + file
                let named = Int(file.dropFirst("appmanifest_".count).dropLast(".acf".count))
                var found: DockGame?, held = Set<String>(), why = ""
                do {
                    let data = try Data(contentsOf: folder.appendingPathComponent(file))
                    found = game(manifest: data, library: library)
                    if let other = found?.id, keep, let named, named != other {
                        found = nil; why = "holds the record of appid \(other)"
                    } else {
                        let read = depots(manifest: data)
                        lent.merge(read.lent) { $0.union($1) }
                        held = read.installed
                        if found == nil { why = ManifestKeep.reason(data) }
                    }
                } catch {
                    why = "read error \((error as NSError).code)"
                }
                if let found {
                    ManifestKeep.good(path, found)
                    add(found, depots: held, path: path)
                } else if let kept = ManifestKeep.bad(path, appID: named, reason: why) {
                    add(kept, depots: [], path: path)
                }
            }
        }
        ManifestKeep.save()
        result.removeAll { game in
            game.needsRepair != true && (lent[game.id].map { installed[game.id, default: []].isSubset(of: $0) } ?? false)
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static let duplicateLock = NSLock()
    private static var duplicatesLogged: Set<String> = []
    /// Logs one "[external] duplicate appid" line per pair (games() runs on any thread, so the log is written on the main one).
    private static func noteDuplicate(appID: Int, using: String, other: String) {
        let key = "\(appID)|\(using)|\(other)"
        duplicateLock.lock(); let isNew = duplicatesLogged.insert(key).inserted; duplicateLock.unlock()
        guard isNew else { return }
        DispatchQueue.main.async { LogStore.shared.log("[external] duplicate appid \(appID) in \(using) and \(other), using \(using)") }
    }

    /// The client's own library, the libraries on C: its `libraryfolders.vdf` lists and
    /// the ones on external drives, as drive_c-relative steamapps folders. Read-only.
    static func steamLibraries(drive: URL) -> [String] {
        let clientLibrary = SteamRuntimeFiles.relativeRoot + "/steamapps"
        var libraries = [clientLibrary]
        if let data = try? Data(contentsOf: drive.appendingPathComponent(clientLibrary + "/libraryfolders.vdf")),
           data.count <= 1 << 20, var parser = try? SteamKeyValues(data), let root = try? parser.read() {
            for (_, entry) in (root["libraryfolders"]?.fields ?? [:]).sorted(by: { $0.key < $1.key }) {
                guard let path = entry["path"]?.string?.replacingOccurrences(of: "\\\\", with: "\\"),
                      let relative = libraryRelative(path) else { continue }
                if !libraries.contains(where: { $0.caseInsensitiveCompare(relative) == .orderedSame }) { libraries.append(relative) }
            }
        }
        // Libraries on external drives (ExternalDrives.swift). They are reached
        // through drive_c/External/<name> links, so they resolve outside drive_c.
        let external = ExternalDrives.steamLibraries
        for library in external where !libraries.contains(where: { $0.caseInsensitiveCompare(library) == .orderedSame }) {
            libraries.append(library)
        }
        return libraries
    }

    // MARK: (steam-update-hold)

    /// (steam-update-hold) Valve's client, which Dock loads, schedules updates for every installed
    /// game whose install record says `AutoUpdateBehavior 0` ("always keep updated"), also while
    /// another game runs, and rewrites those records when it does. With the switch on, each record
    /// that still has the standard `"AutoUpdateBehavior"\t\t"0"` gets that one byte changed to `1`
    /// ("only update this game when I launch it"). Nothing else in the file is touched: no rewrite,
    /// no rename, no size change. Every changed record is listed in Documents/steam-update-hold.txt;
    /// with the switch off (the default) the listed records get the byte back and the list goes.
    /// A record with a NUL byte, one that does not parse, or one without exactly one standard
    /// line is left alone. Runs before the Wine session starts, so the client is not running.
    static let updateHoldListName = "steam-update-hold.txt"

    /// Where the one value byte is, when the record is clean and has the line exactly once.
    static func updateHoldOffset(in data: Data, value: UInt8) -> Int? {
        guard data.count <= 1 << 20, !data.contains(0) else { return nil }
        let key = Data("\"AutoUpdateBehavior\"".utf8)
        let line = key + Data("\t\t\"".utf8) + Data([value]) + Data("\"".utf8)
        guard let hit = data.range(of: line), let first = data.range(of: key),
              data.range(of: key, in: first.upperBound..<data.endIndex) == nil else { return nil }
        return hit.upperBound - 2 - data.startIndex
    }

    /// Changes one byte in place, only if it still holds `from`. Flushed before close.
    private static func updateHoldFlip(_ path: String, at offset: Int, from: UInt8, to: UInt8) -> Bool {
        let fd = open(path, O_RDWR)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var byte: UInt8 = 0
        guard pread(fd, &byte, 1, off_t(offset)) == 1, byte == from else { return false }
        byte = to
        guard pwrite(fd, &byte, 1, off_t(offset)) == 1 else { return false }
        if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
        return true
    }

    static func syncUpdateHold(drive: URL, enabled: Bool, log: (String) -> Void) {
        let fm = FileManager.default
        guard let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let listURL = documents.appendingPathComponent(updateHoldListName)
        let before = Set((try? String(contentsOf: listURL, encoding: .utf8))?
            .split(separator: "\n").map(String.init).filter { !$0.isEmpty } ?? [])
        if !enabled && before.isEmpty { return }   // off and nothing to undo: no file is read
        var held = before
        var changed = 0, left = 0
        if enabled {
            for library in steamLibraries(drive: drive).prefix(32) {
                let folder = drive.appendingPathComponent(library, isDirectory: true)
                guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { continue }
                for file in names.sorted().prefix(2000) where file.hasPrefix("appmanifest_") && file.hasSuffix(".acf") {
                    let url = folder.appendingPathComponent(file)
                    guard let data = try? Data(contentsOf: url), game(manifest: data, library: library) != nil,
                          let at = updateHoldOffset(in: data, value: UInt8(ascii: "0")) else { left += 1; continue }
                    if updateHoldFlip(url.path, at: at, from: UInt8(ascii: "0"), to: UInt8(ascii: "1")) {
                        held.insert(library + "/" + file); changed += 1
                    } else { left += 1 }
                }
            }
            log("[steam-update-hold] on: \(changed) install record(s) set to update only at launch, \(left) left as they are, \(held.count) held in all")
        } else {
            for relative in before.sorted() {
                let url = drive.appendingPathComponent(relative)
                // Not readable now (drive unplugged): stays listed for the next start.
                guard let data = try? Data(contentsOf: url) else { left += 1; continue }
                if let at = updateHoldOffset(in: data, value: UInt8(ascii: "1")) {
                    guard updateHoldFlip(url.path, at: at, from: UInt8(ascii: "1"), to: UInt8(ascii: "0")) else { left += 1; continue }
                    changed += 1
                }
                held.remove(relative)   // put back, or no longer the line Madeira set
            }
            log("[steam-update-hold] off: \(changed) install record(s) put back to always update, \(left) not reachable yet")
        }
        guard held != before else { return }
        if held.isEmpty { try? fm.removeItem(at: listURL) }
        else { try? (held.sorted().joined(separator: "\n") + "\n").write(to: listURL, atomically: true, encoding: .utf8) }
    }

    /// "C:\\Games\\SteamLibrary" -> "Games/SteamLibrary/steamapps" (C: only).
    static func libraryRelative(_ windowsPath: String) -> String? {
        let path = windowsPath.replacingOccurrences(of: "\\", with: "/")
        guard path.lowercased().hasPrefix("c:/") else { return nil }
        let parts = path.dropFirst(3).split(separator: "/").map(String.init)
        guard !parts.isEmpty, parts.count <= 16, parts.allSatisfy(validFolderName) else { return nil }
        return (parts + ["steamapps"]).joined(separator: "/")
    }

    /// Everything a launch needs, checked before any sign-in is handed over.
    static func validate(_ game: DockGame, drive: URL, bundled: Bool = MadeiraDock.bundled) throws {
        guard bundled else { throw DockError.message("Madeira Dock is not built into this app. Run build/madeira-dock/build.sh.") }
        guard validAppID(game.id), validFolderName(game.installDir) else {
            throw DockError.message("This game's Steam install record is invalid.")
        }
        guard FileManager.default.fileExists(atPath: drive.appendingPathComponent(SteamRuntimeFiles.relativeRoot + "/steamclient64.dll").path) else {
            throw DockError.message("Steam's client files are missing. Download Valve's client components first.")
        }
        var isFolder: ObjCBool = false
        guard game.installed,
              FileManager.default.fileExists(atPath: drive.appendingPathComponent(game.library + "/common/" + game.installDir).path, isDirectory: &isFolder),
              isFolder.boolValue else {
            throw DockError.message("Steam does not list this game as fully installed.")
        }
    }

    // MARK: Sign-in transfer

    /// Tokens stay in Keychain except for this bounded one-use transfer. The
    /// payload is not an ownership claim: Valve authenticates it in the guest.
    static func envelope(account: String, token: String, steamID: UInt64, appID: Int) throws -> Data {
        let name = Array(account.utf8), secret = Array(token.utf8)
        guard (1...64).contains(name.count), (1...8192).contains(secret.count),
              name.allSatisfy({ (33...126).contains($0) }),
              secret.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }),
              steamID >> 56 == 1, (steamID >> 52) & 15 == 1, (steamID >> 32) & 0xfffff == 1,
              steamID & 0xffffffff != 0, validAppID(appID) else {
            throw DockError.message("Your Steam sign-in cannot be handed to Dock. Sign in to Steam again in Madeira.")
        }
        var data = Data("MDOCK001".utf8)
        func append(_ value: UInt64, bytes: Int) {
            for i in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (i * 8))) }
        }
        append(steamID, bytes: 8); append(UInt64(appID), bytes: 4)
        append(UInt64(name.count), bytes: 2); append(UInt64(secret.count), bytes: 2)
        data.append(contentsOf: name); data.append(contentsOf: secret)
        return data
    }

    /// The JWT subject selects the account; it is deliberately not treated as
    /// authenticated identity. Only Valve accepting the token can establish it.
    static func subject(_ token: String) throws -> UInt64 {
        guard token.utf8.count <= 8192 else { throw DockError.message("Steam sign-in is too large.") }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw DockError.message("Steam sign-in needs renewal.") }
        var encoded = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["sub"] as? String, let id = UInt64(text) else {
            throw DockError.message("Steam sign-in needs renewal.")
        }
        return id
    }

    /// The seeded prefix has C: but no guaranteed Z: mapping. Wine's Unix
    /// namespace reaches the protected native file without a drive mapping
    /// and without moving the transfer into the user-visible Documents folder.
    static func handoffGuestPath(_ url: URL, unixNamespace: Bool = true) -> String {
        (unixNamespace ? "\\\\?\\unix" : "Z:") + url.path.replacingOccurrences(of: "/", with: "\\")
    }

    // MARK: Report

    /// The host's report: a bounded set of numeric fields, never arbitrary guest text.
    struct Report {
        var fields: [String: String] = [:]
        var result: Int? { fields["probe-result"].flatMap(Int.init) }
        var failure: String? {
            guard let result, result != 0 else { return nil }
            if result == 30 {
                if fields["session-unsupported-client"] == "1" || fields["session-user-method-mismatch"] != nil {
                    return "Madeira Dock does not support this Steam client build. Dock only drives client builds it has verified; the log has the client fingerprint and the failed check."
                }
                // [dock-code30] Steam's saved sign-in was refused as input (Sentry F9, Fallout: New Vegas).
                if fields["session-account-input-invalid"] == "1" {
                    return "Steam's saved sign-in has expired on this device. Sign in to Steam again in Madeira, then start the game."
                }
                return "Madeira Dock could not initialize the Steam session (code 30). Export the log to identify the failed check."
            }
            // The host waits 90 s after sign-in for Valve's client to count the game
            // among the account's subscriptions (madeira-dock src/session.c).
            if result == 34 {
                // [steam-refusal-words] EResult 15 is AccessDenied: Steam refused the saved sign-in (player log
                // bc923345, Steam Cloud got the same 15). Checking the connection does not help there.
                if fields["session-authenticated-online"] != "1", fields["session-connection-result"] == "15",
                   MadeiraConfig.flag("MADEIRA_STEAM_REFUSAL_WORDS", fallback: true) {
                    return "Steam refused this account's saved sign-in. Sign out and sign in again in Settings \u{203A} Steam, then start the game."
                }
                return fields["session-authenticated-online"] == "1"
                    ? "Steam signed in but did not confirm this game's license in time. Export the log before trying again."
                    : "Steam did not finish signing in. Check the connection and try again."
            }
            if result == 54, fields["launch-user-arguments-invalid"] != nil {
                return "The game's launch arguments are invalid or too long. Edit them in Game details and try again."
            }
            if result == 35 { return "Steam did not confirm a license for this game on the signed-in account." }
            // The host crashed (build/dock-patches/0004): usually a DLL that Valve's
            // client loaded on one of its own threads. Without this report the
            // starting screen waited for a game that could never start.
            if result == 60 {
                let code = fields["host-unhandled-exception"].flatMap(Int32.init)
                    .map { " (exception 0x" + String(UInt32(bitPattern: $0), radix: 16) + ")" } ?? ""
                return fields["session-authenticated-online"] == "1"
                    ? "Madeira Dock stopped: Steam's client crashed after signing in\(code), before it confirmed this game's license. Export the log and try again."
                    : "Madeira Dock stopped: Steam's client crashed\(code) before the game started. Export the log and try again."
            }
            // Offline start (madeira-dock docs/OFFLINE.md): Valve's client decides.
            if result == 50 {
                return fields["session-offline-abi"] == "0"
                    ? "There is no connection, and this Steam client build cannot be started offline by Madeira Dock. Connect to the internet and try again."
                    : "There is no connection, and Steam has nothing saved to sign this account in offline. Start a game once while online; Steam then allows offline starts until its offline sign-in expires."
            }
            if result == 51 { return "There is no connection, and Steam refused to sign in offline. Connect to the internet and start the game once. Export the log if it happens again." }
            if result == 52 { return "Steam signed in offline, but what it has saved does not list this game. Start this game once while online, then it can be played offline." }
            if result == 37 {
                if fields["session-native-handoff-app-mismatch"] == "1" {
                    return "Madeira Dock received a sign-in transfer for a different launch. Close the session and try again."
                }
                return "Madeira Dock could not read the one-use Steam sign-in transfer. Steam has not checked the login yet. Export the log before trying again."
            }
            // Valve's client could not prepare the game's per-user executable.
            if result == 49 {
                switch fields["ceg-result"].flatMap(Int.init) {
                case -1: return "Steam took too long to prepare this game's executable. Check the connection and try again."
                case 0: return "Steam did not start preparing this game's executable. Verify the game's files with Steam, then try again."
                case 10: return "Steam is busy with this game (updating or running). Try again in a moment."
                case -4: return "Steam's Windows service manager could not be started, so Steam could not prepare this game's executable."
                case -5: return "Steam's Windows service is not installed in Madeira's Windows setup, so Steam could not prepare this game's executable."
                default: return "Steam could not prepare this game's executable for your account (code \(fields["ceg-result"] ?? "?"))."
                }
            }
            if result == 45 || result == 48, fields["launch-option-missing"] != nil || fields["launch-option-invalid"] != nil {
                return "Steam rejected this game's launch option. Refresh the Steam library and try again."
            }
            if result == 45 || result == 48, let error = fields["launch-client-error"].flatMap(Int.init),
               (22...23).contains(error), fields["launch-config-wait"] != nil {
                return "Steam did not finish loading this game's configuration after signing in. Wait a minute and start the game again."
            }
            // The host asked again for up to three minutes while Steam still counted
            // another session of this account as playing (refusal 35); it still did.
            if result == 45 || result == 48, fields["launch-client-error"] == "35", fields["launch-session-wait"] != nil {
                return "Steam still says this account is playing in another session. Close the game on your other device (or wait a few minutes after a closed session) and start it again."
            }
            if result == 45 || result == 48, let error = fields["launch-client-error"].flatMap(Int.init),
               let reason = Self.launchRefusal(error, waited: result == 48) {
                return reason
            }
            return "Madeira Dock could not complete the Steam launch (code \(result)). Export the log before trying again."
        }

        /// Valve's own launch refusal (EAppUpdateError) in words. Numbers only
        /// come from the host report; nothing here changes what Steam decided.
        static func launchRefusal(_ error: Int, waited: Bool) -> String? {
            switch error {
            case 5: return "Steam did not confirm a license for this game on the signed-in account."
            case 6, 21: return "Steam could not reach its servers to start this game. Check the connection and try again."
            case 16: return "Steam reports this game is already running. Close it, then try again."
            case 17, 19, 20:
                return waited
                    ? "Steam could not finish installing content this game needs. Try again later."
                    : "Steam needs to install or update content this game depends on before it can start. Start the game again to let Madeira Dock wait for Steam."
            case 18: return "Steam does not see this game as installed."
            case 28: return "Steam could not find the game's executable."
            // Steam's CreateProcess for the game failed: Madeira could not load the program.
            case 29: return "Steam started this game's program, but Madeira could not load it (Steam reports an invalid platform). Export the log: it names the reason."
            // Player logs (Sonic X Shadow Generations, Persona 5 Royal, BioShock): the game's program
            // did not fit into Madeira's memory (c0000017), and Steam then reported 46.
            // env.MADEIRA_STEAM_46_WORDS = 0 (madeira.cfg) gives the old text back: no words for 46.
            case 46: return MadeiraConfig.flag("MADEIRA_STEAM_46_WORDS", fallback: false)
                ? "Steam started this game's program, but it could not be loaded. Export the log: it names the reason." : nil
            case 22, 23, 24: return "Steam could not read this game's configuration. Try again."
            case 25: return "Steam says this game is not released yet."
            case 26: return "Steam says this game is not available in your region."
            case 35: return "Steam says this account is playing in another session. Close the game on your other device and start it again."
            default: return MadeiraConfig.flag("MADEIRA_STEAM_REFUSAL_WORDS", fallback: true) ? MadeiraDock.moreRefusalWords(error) : nil
            }
        }
    }

    /// steam-refusal-words: the other start errors a player can do something about. The meanings are Valve's own
    /// (Steam_AppUpdateError_N in the Steam client's steamui_english.txt); before, all of them read
    /// "could not complete the Steam launch (code 45)". env.MADEIRA_STEAM_REFUSAL_WORDS = 0 gives that text back.
    static func moreRefusalWords(_ error: Int) -> String? {
        switch error {
        case 12, 43: return "Steam says there is not enough free storage for this game."
        case 13, 40, 42, 50: return "Steam says files of this game are missing or damaged. Verify the game's files, then try again."
        case 33: return "Steam says this shared game is in use by someone else in your Steam Family. Try again when they have stopped."
        case 34: return "Steam says the purchase of this game is still pending."
        case 45: return "Steam Families settings do not allow this game on this account. The parent or adult who manages the family can allow it."
        case 48: return "Steam says the playtime allowed for this account today is used up."
        default: return nil
        }
    }

    static let reportAllowed: Set<String> = ["probe-start-bits", "client-machine", "client-pe-timestamp",
        "load-client-begin", "load-client-error", "public-client021-present", "engine005-present",
        "engine-factory-result", "session-client-adapter", "session-unsupported-client", "session-user-method-mismatch",
        "session-private-abi-verified", "session-login-disabled", "session-native-handoff-invalid",
        "session-native-handoff-app-mismatch", "session-handoff-stage", "session-handoff-error",
        "session-account-input-invalid", "session-app-input-invalid",
        "session-native-token-submitted", "session-logon-start-result", "session-connection-result",
        "session-authenticated-online", "session-requested-app-entitled", "session-subscription-count",
        "session-requested-app-listed", "session-auth-test-result",
        "session-online-subscription-count", "session-online-app-zero-query", "session-online-callback-id",
        "session-timeout-subscription-count", "session-timeout-app-listed", "session-timeout-still-online",
        "session-online-blip", "session-online-blips", "session-online-lost", "session-entitlement-source",
        "session-offline-abi", "session-offline-requested", "session-offline-can", "session-offline-logon-result",
        "session-offline-logon-retry", "session-offline-logon-state", "session-offline-callback-id",
        "session-offline-entitled", "session-offline-listed", "session-offline-timeout-state",
        "session-offline-fallback", "session-offline-ready",
        "launch-user-arguments-bytes", "launch-user-arguments-invalid",
        "launch-game-running", "input-overlay-wanted", "input-overlay-process", "input-overlay-flag", "input-activate-available", "input-manifest-found", "input-manifest-bytes", "input-layout-named", "input-layout-bytes", "input-load", "input-activate", "friends-available", "friends-own-state", "friends-signin-available", "friends-signin", "friends-requested", "friends-own-game", "friends-total", "friends-valid-ids", "friends-named", "friends-playing", "friends-seconds", "friends-count", "friends-cmd-seq", "friends-cmd-result",
        "launch-client-error", "launch-option-index", "launch-option-invalid", "launch-option-missing",
        "launch-update-wait", "launch-update-retry", "launch-update-ready",
        "launch-config-wait", "launch-config-gave-up", "launch-session-wait", "launch-session-gave-up",
        "ceg-request", "ceg-request-result", "ceg-request-busy", "ceg-request-retry", "ceg-server-result", "ceg-job-result",
        "ceg-finished-jobs", "ceg-result", "ceg-already-prepared", "ceg-disabled", "ceg-unsupported-client",
        "ceg-scm", "ceg-scm-started", "ceg-scm-error", "ceg-service-registered", "ceg-service-install", "ceg-service-start", "ceg-service-start-retry", "ceg-service-stop", "ceg-scm-stopped",
        "game-scm", "game-scm-services", "game-scm-timeout", "launch-keep-alive", "launch-keep-alive-held",
        "launch-library-wait", "launch-library-wait-ready", "launch-library-wait-seconds", "launch-library-loaded-apps",
        "external-library-not-loaded", "external-library-loaded-without-app", "launch-library-lists-app",
        "launch-library-records-listed", "launch-library-records-readable", "launch-library-records-unopened", "launch-library-records-open-error",
        "shutdown-begin", "shutdown-complete", "host-crash-report", "host-unhandled-exception", "probe-result"]
    /// The host's report rounds (madeira-dock src/main.c).
    static let reportRounds: Set<String> = ["ml1820", "ml1830", "ml1860", "ml1870", "ml1970", "ml1990", "ml2000", "ml2011", "ml2015", "ml2016", "ml2020"]

    /// The largest report read. Dock bounds its friends lines, but a long session
    /// still writes more than the old 32 KB, and a report past the cap would hide
    /// probe-result at game end.
    static let reportCap = 1 << 20

    static func parseReport(_ data: Data) -> Report {
        guard data.count <= reportCap, let text = String(data: data, encoding: .utf8) else { return Report() }
        var report = Report()
        // Ignore a partial final line until the writer completes and flushes it.
        for line in text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
            let parts = line.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "[steam-host]", reportRounds.contains(String(parts[1])) else { continue }
            let field = parts[2].trimmingCharacters(in: .newlines).split(separator: "=", maxSplits: 1)
            guard field.count == 2 else { continue }
            let key = String(field[0]), value = String(field[1])
            if key == "client-sha256", value.utf8.count == 64,
               value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
                report.fields[key] = value
            } else if key == "session-callback-id", let number = Int32(value) {
                // Valve's callback IDs after sign-in (the host reports the first 16), in
                // order, as one field: the poll logs a field only when it changes.
                let ids = report.fields["session-callback-ids"]
                if (ids?.split(separator: ",").count ?? 0) < 16 {
                    report.fields["session-callback-ids"] = (ids.map { $0 + "," } ?? "") + String(number)
                }
            } else if reportAllowed.contains(key), let number = Int32(value) {
                report.fields[key] = String(number)
            }
        }
        return report
    }

    @MainActor private static var lastReport = Report()

    /// Reads C:\madeira-dock.txt and logs fields that changed ([dock-report]).
    @MainActor static func pollReport() -> Report {
        let url = drive.appendingPathComponent("madeira-dock.txt")
        guard let file = try? FileHandle(forReadingFrom: url) else { return lastReport }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: reportCap + 1), data.count <= reportCap else { return lastReport }
        let report = parseReport(data)
        for key in report.fields.keys.sorted() where report.fields[key] != lastReport.fields[key] {
            SteamLog.event("[dock-report] \(key)=\(report.fields[key]!)")
            if key == "launch-update-wait", let app = DockOffline.sessionApp {
                for line in refusedRecords(app: app, drive: drive) { SteamLog.event("[steam-refused-record] " + line) }
            }
        }
        // The host ended: its whole report, in order, so the sequence and repeats of
        // its numeric fields are in the diagnostic log (each line is `[steam-host]
        // <round> <field>=<number>`; nothing else is in the file).
        if report.fields["probe-result"] != nil, lastReport.fields["probe-result"] == nil {
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("[steam-host] ") }
            SteamLog.event("[dock-report-file] lines=\(lines.count)")
            for line in lines.prefix(400) { SteamLog.event("[dock-report-file] " + line.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        lastReport = report
        return report
    }

    // MARK: Launch

    private static var transferURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MadeiraDock", isDirectory: true).appendingPathComponent("launch.auth")
    }

    /// Removes an unconsumed transfer (session end, sign-out, app start).
    @MainActor static func cleanup() {
        if let url = transferURL { try? FileManager.default.removeItem(at: url) }
        unsetenv("MADEIRA_DOCK_AUTH_FILE")
        unsetenv("MADEIRA_DOCK_OFFLINE")
        // The friends feed and command too: a host that did not end cleanly
        // leaves them, and a later session must not show its list.
        DockFriends.shared.endSession()
    }

    /// Writes the one-use transfer to protected Application Support storage
    /// (complete file protection, mode 0600, excluded from backups, created
    /// exclusively) and puts only its guest path in the environment. No
    /// token, account name or path is logged.
    @MainActor static func writeHandoff(account: String, token: String, appID: Int) throws {
        cleanup()
        lastReport = Report()
        let report = drive.appendingPathComponent("madeira-dock.txt")
        if FileManager.default.fileExists(atPath: report.path) { try FileManager.default.removeItem(at: report) }
        guard let url = transferURL else { throw DockError.message("Dock's private transfer folder is unavailable.") }
        var data = try envelope(account: account, token: token, steamID: subject(token), appID: appID)
        defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
        let fm = FileManager.default
        var folder = url.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw DockError.message("Dock's transfer folder is invalid.")
        }
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw DockError.message("Madeira could not create Dock's private sign-in transfer.") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            try file.write(contentsOf: data); try file.close()
            setenv("MADEIRA_DOCK_AUTH_FILE", handoffGuestPath(url), 1)
            SteamLog.event("[dock-handoff] protected-file-ready=1")
        } catch { try? file.close(); cleanup(); throw error }
    }

    /// The host's environment for one launch.
    static func configure(_ game: DockGame, launchOption: UInt32 = 0, arguments: String = "") {
        for key in ["MADEIRA_STEAM_HOST_PROBE", "MADEIRA_STEAM_HOST_SESSION", "MADEIRA_STEAM_HOST_LOGIN", "MADEIRA_STEAM_HOST_LAUNCH"] {
            setenv(key, "1", 1)
        }
        setenv("MADEIRA_STEAM_HOST_APPID", String(game.id), 1)
        setenv("MADEIRA_DOCK_PERSONA_STATE", String(SteamOnlineStatus.current.rawValue), 1)
        setenv("MADEIRA_STEAM_HOST_LAUNCH_OPTION", String(launchOption), 1)
        setenv("MADEIRA_STEAM_HOST_CLIENT_DIR", SteamRuntimeFiles.windowsRoot, 1)
        setenv("MADEIRA_STEAM_HOST_EXPECTED_INSTALL", game.windowsInstallPath, 1)
        setenv("MADEIRA_GAME_FOLDER", game.windowsInstallPath, 1)   // (pool-code-foreground)
        setenv("MADEIRA_STEAM_HOST_LOG", "C:\\madeira-dock.txt", 1)
        // The client receives only this game's extra arguments, separately from the host's
        // explorer/cmd command. An empty profile clears any previous game's choice.
        if arguments.isEmpty { unsetenv("MADEIRA_STEAM_HOST_ARGUMENTS") }
        else { setenv("MADEIRA_STEAM_HOST_ARGUMENTS", arguments, 1) }
        // The install record lists per-user executables: Dock asks Valve's client to prepare
        // them before it launches. env.MADEIRA_DOCK_CEG = 0 never asks.
        if game.customExecutables && SteamSignIn.flag("MADEIRA_DOCK_CEG", default: true) {
            setenv("MADEIRA_STEAM_HOST_CEG", "1", 1)
        } else {
            unsetenv("MADEIRA_STEAM_HOST_CEG")
        }
        // Never let a stale environment choose the PC cached-account test path.
        unsetenv("MADEIRA_STEAM_HOST_ACCOUNT"); unsetenv("MADEIRA_STEAM_HOST_STEAMID")
        // Valve's client unloads DLLs while it starts and the loader can map a different
        // DLL of the same size at the same address. The engine's opt-in image-retire
        // switch (MADEIRA_JIT_IMAGE_RETIRE, off for every other session) gives that DLL
        // fresh code instead of the unloaded one's translation. Dock sessions turn it on;
        // an engine without the switch ignores the variable. env.MADEIRA_DOCK_IMAGE_RETIRE = 0
        // leaves it off, and an explicit env.MADEIRA_JIT_IMAGE_RETIRE in madeira.cfg still wins.
        let retire = SteamSignIn.flag("MADEIRA_DOCK_IMAGE_RETIRE", default: true)
        if retire { setenv("MADEIRA_JIT_IMAGE_RETIRE", "1", 1) }
        SteamLog.event("[dock-launch] image-retire=\(retire ? 1 : 0)")
        // While the loader loads Valve's client and its many imports, the emulator's
        // image-map handler can commit a page of its own heap under its interval lock; the
        // commit's notification then waits for that same lock and the host parks for good
        // (no report after load-client-begin). Wine's opt-in MADEIRA_IMAGE_MAP_GUARD (off for
        // every other session) keeps the emulator's own memory calls un-notified there, as
        // on the syscall path. Dock sessions turn it on; ntdll without the switch ignores it.
        // env.MADEIRA_DOCK_IMAGE_MAP_GUARD = 0 leaves it off.
        let guardMap = SteamSignIn.flag("MADEIRA_DOCK_IMAGE_MAP_GUARD", default: true)
        if guardMap { setenv("MADEIRA_IMAGE_MAP_GUARD", "1", 1) }
        SteamLog.event("[dock-launch] image-map-guard=\(guardMap ? 1 : 0)")
        // (tcp-connect-timeout) A Steam client start waited about 150 s on a connection to
        // crash.steampowered.com that never answered (device log 0.2.33: [srv-conn-done] dport=443
        // err=60, the game started at t+154 s). Wine's opt-in MADEIRA_CONNECT_TIMEOUT_MS fails a TCP
        // connect still pending after that many ms, as a refused one fails. Dock sessions default to
        // 10000; a value already set in madeira.cfg is kept; env.MADEIRA_DOCK_CONNECT_TIMEOUT = 0
        // leaves it unset.
        let connectTimeout = SteamSignIn.flag("MADEIRA_DOCK_CONNECT_TIMEOUT", default: true)
        if connectTimeout, getenv("MADEIRA_CONNECT_TIMEOUT_MS") == nil { setenv("MADEIRA_CONNECT_TIMEOUT_MS", "10000", 1) }
        SteamLog.event("[dock-launch] connect-timeout=\(connectTimeout ? 1 : 0)")
        DockOffline.configure(appID: game.id)
    }

    /// Wine's explorer opens a virtual desktop and starts the host in it. With
    /// `installers` (DockInstallers.script), cmd.exe first runs the game's one-time
    /// installs in the same session, then the host. No token is quoted: MADEIRA_ARGS is
    /// split at spaces and passed on as is, so quote characters would reach Wine
    /// literally, and none of these paths contains a space.
    /// madeira-bcd: `host` false runs only the installers; the session ends after them
    /// (DockInstallers.installsOnly).
    static func launchArguments(width: Int, height: Int, installers: String? = nil, host: Bool = true) -> String {
        guard let installers else { return "/desktop=madeira,\(width)x\(height) \(executable)" }
        guard host else { return "/desktop=madeira,\(width)x\(height) C:\\windows\\system32\\cmd.exe /c call \(installers)" }
        // The host gets NUL for its standard handles: started by cmd it inherits cmd's console handles,
        // which its C runtime rejects at start (log 2026-11-15, Arma 3 on Test 18: _invalid_parameter,
        // 0xC0000417 within 0.1 s, the start screen stayed on "First-time setup"). Started straight by
        // explorer, as without installers, it gets plain handles and runs.
        return "/desktop=madeira,\(width)x\(height) C:\\windows\\system32\\cmd.exe /c call \(installers) & \(executable) <nul >nul 2>nul"
    }

    /// Set on the main actor right before a Dock launch; read (and cleared) once by the
    /// launch worker, so only that launch sees it.
    nonisolated(unsafe) private static var launchRequest: (dock: Bool, compact: Bool) = (false, false)
    static func requestLaunch(compactPool: Bool) { launchRequest = (true, compactPool) }
    static func takeLaunchRequest() -> (dock: Bool, compact: Bool) {
        defer { launchRequest = (false, false) }
        return launchRequest
    }
}

/// Offline play for Steam games started through Madeira Dock.
///
/// Valve's client can log an account on without a connection, with an offline
/// logon ticket Steam issues to it during an online logon (desktop Steam's
/// Offline Mode). The host asks the client for exactly that (madeira-dock
/// docs/OFFLINE.md): Madeira decides nothing about ownership and stores no
/// ticket. What lives here is only what the app needs around it:
///
/// - whether the device has a network path, so a start without one asks for the
///   offline logon straight away (`MADEIRA_DOCK_OFFLINE=1`) instead of waiting
///   out a connection that cannot happen;
/// - a note of the last online start in which Valve's client confirmed a licence
///   and said the account can log on offline (the host's
///   `session-offline-ready=1`), for the Game details mark. Steam's offline
///   sign-in belongs to the ACCOUNT: with it, Valve's client answers the licence
///   question for any game from the list it cached, whether or not that game was
///   ever started online. So the note is one date for the account, plus the games
///   started online since, which matters only for a game whose per-user
///   executable Steam prepares on its first start (that needs a connection). It
///   is a display aid: an offline start is always decided by Valve's client.
///
/// `env.MADEIRA_DOCK_OFFLINE_LOGON = 0` removes the feature in the app and in
/// the host (which reads the same variable).
enum DockOffline {
    static let enabled = SteamSignIn.flag("MADEIRA_DOCK_OFFLINE_LOGON", default: true)

    private static let monitor = NWPathMonitor()
    private static var started = false
    /// Starts the path monitor. Called at app start, so the path is current by
    /// the time anything is launched.
    static func begin() {
        guard enabled, !started else { return }
        started = true
        monitor.start(queue: DispatchQueue(label: "madeira.dock-offline.path"))
    }
    /// No usable network path right now. False until the monitor has started.
    /// env.MADEIRA_DOCK_OFFLINE_CELLULAR_WAIT = 0 keeps the old check.
    static let cellularWait = SteamSignIn.flag("MADEIRA_DOCK_OFFLINE_CELLULAR_WAIT", default: true)
    static var networkDown: Bool {
        guard started, monitor.currentPath.status != .satisfied else { return false }
        // The JIT shortcut turned Cellular Data off and has not turned it back on yet: not really offline.
        if cellularWait, MainActor.assumeIsolated({ JITNetworkShortcut.shared.cellularOffOnPurpose }) { return false }
        return true
    }

    private static let key = "madeiraDockOfflineVerified", accountKey = "madeiraDockOfflineAccount"
    /// When Valve's client last reported, in an online start, that it can log this
    /// account on offline; nil if it never has on this installation.
    static var accountSaved: Date? {
        guard enabled else { return nil }
        var t = UserDefaults.standard.double(forKey: accountKey)
        // A build that kept only the per-game dates: the newest of those is the account's.
        if t <= 0, let all = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] {
            t = all.values.max() ?? 0
        }
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }
    /// When this game last started online in such a session; nil if it never has.
    static func verified(_ appID: Int) -> Date? {
        guard enabled, let all = UserDefaults.standard.dictionary(forKey: key) as? [String: Double],
              let t = all[String(appID)] else { return nil }
        return Date(timeIntervalSince1970: t)
    }
    /// What Game details says about a game the Dock starts.
    enum Mark: Equatable {
        case ready(Date)        // Steam can sign in offline; this game needs nothing more
        case needsFirstStart    // Steam can sign in offline, but prepares this game's program online first
        case needsOnline        // Steam has no offline sign-in saved yet
    }
    /// `preparedOnline`: the game's install record lists per-user executables,
    /// which Valve's client prepares on the first start, over the network.
    static func mark(_ appID: Int, preparedOnline: Bool) -> Mark {
        guard let saved = accountSaved else { return .needsOnline }
        if preparedOnline, verified(appID) == nil { return .needsFirstStart }
        return .ready(saved)
    }
    private static func save(_ appID: Int) {
        let now = Date().timeIntervalSince1970
        var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]
        all[String(appID)] = now
        UserDefaults.standard.set(all, forKey: key)
        UserDefaults.standard.set(now, forKey: accountKey)
    }
    /// Sign-in removed or changed: the notes belonged to that account.
    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: accountKey)
    }

    /// The app the running Dock session was started for.
    private(set) static var sessionApp: Int?
    private static var sessionMarked = false

    /// Part of MadeiraDock.configure: tells the host when there is no network.
    static func configure(appID: Int) {
        sessionApp = appID
        sessionMarked = false
        // steam-offline (untested): a game's own env.MADEIRA_STEAM_OFFLINE = 1 asks Valve's client for its
        // offline sign-in although there is a network, so that it does not start updating other games.
        // Off unless set. It needs the offline sign-in saved by an earlier online start.
        let asked = MadeiraConfig.gameValue("env.MADEIRA_STEAM_OFFLINE") ?? MadeiraConfig.get("env.MADEIRA_STEAM_OFFLINE")
        let forced = asked?.trimmingCharacters(in: .whitespaces) == "1"
        let offline = enabled && (networkDown || forced)
        if forced { SteamLog.event("[steam-offline] asked by config; offline sign-in requested=\(offline ? 1 : 0)") }
        if offline { setenv("MADEIRA_DOCK_OFFLINE", "1", 1) } else { unsetenv("MADEIRA_DOCK_OFFLINE") }
        SteamLog.event("[dock-offline] enabled=\(enabled ? 1 : 0) network=\(networkDown ? "down" : "up") request=\(offline ? 1 : 0) account-saved=\(accountSaved != nil ? 1 : 0) game-started-online=\(verified(appID) != nil ? 1 : 0)")
    }

    /// Follows the host's report (MadeiraDockModel.watchReport): an online start
    /// in which Valve's client confirmed the licence and reported that it can log
    /// the account on offline saves the game for offline play.
    @MainActor static func observe(_ fields: [String: String]) {
        guard enabled, !sessionMarked, let app = sessionApp,
              fields["session-offline-requested"] == nil,
              fields["session-requested-app-listed"] == "1",
              fields["session-offline-ready"] == "1" else { return }
        sessionMarked = true
        save(app)
        SteamLog.event("[dock-offline] Valve's client can log this account on offline: saved")
        NotificationCenter.default.post(name: changed, object: nil)
    }
    static let changed = Notification.Name("MadeiraDockOfflineChanged")
}

/// The Steam status Dock signs in to Friends with (Settings › Steam › Status),
/// passed to Dock as MADEIRA_DOCK_PERSONA_STATE; the raw value is Steam's
/// persona state. Offline, the default, leaves Friends off for the session:
/// Dock then sends Steam nothing of its own (madeira-dock README, "Friends").
enum SteamOnlineStatus: Int, CaseIterable, Identifiable {
    case online = 1, away = 3, invisible = 7, offline = 0
    var id: Int { rawValue }
    private static let key = "steamOnlineStatus"
    static var current: SteamOnlineStatus {
        get { (UserDefaults.standard.object(forKey: key) as? Int).flatMap(SteamOnlineStatus.init(rawValue:)) ?? .offline }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}
