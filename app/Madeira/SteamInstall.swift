// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

// Where Madeira's own Steam downloads live, and how one is read and removed
// (docs/STEAM_LIBRARY.md). Foundation only, so tests/host/check-steam-library.py
// compiles this file as it is.
//
// A download goes into Madeira Dock's own Steam library folder,
// C:\Program Files (x86)\Steam\steamapps, as `common/<installdir>` plus Steam's
// `appmanifest_<appid>.acf` install record. That is exactly the layout
// Madeira Dock's discovery (MadeiraDock.games) reads and Valve's client, which
// Dock starts the game through, understands: a game is "installed" for Dock
// once its record says so, and the record is written last.

enum SteamInstallPaths {
    /// The library folder, relative to drive_c (the value `DockGame.library` has).
    static let libraryRelative = "Program Files (x86)/Steam/steamapps"

    static func steamApps(drive: URL) -> URL { drive.appendingPathComponent(libraryRelative, isDirectory: true) }
    static func common(drive: URL) -> URL { steamApps(drive: drive).appendingPathComponent("common", isDirectory: true) }

    /// Whether an install (its drive-relative library folder) is in the library
    /// Madeira downloads into, and so can be updated or removed here.
    /// A library on an external drive (drive_c/External/<name>/...) counts too.
    static func isManaged(library: String) -> Bool {
        if library.caseInsensitiveCompare(libraryRelative) == .orderedSame { return true }
        guard let parts = try? ExternalStoragePath.components(library) else { return false }
        return parts.count >= 3 && parts[0] == "External" && parts.last == "steamapps"
    }
}

enum SteamInstallFiles {
    /// The `buildid` the install record of an app states, or nil when there is
    /// no readable record.
    static func buildID(appID: Int, steamApps: URL) -> Int? {
        guard let state = record(appID: appID, steamApps: steamApps) else { return nil }
        return state["buildid"]?.string.flatMap { Int($0) }
    }

    /// The language the install record states (`UserConfig.language`), or nil.
    static func language(appID: Int, steamApps: URL) -> String? {
        guard let state = record(appID: appID, steamApps: steamApps),
              let language = state["UserConfig"]?["language"]?.string, !language.isEmpty else { return nil }
        return language.lowercased()
    }

    /// The beta branch the install record names (`UserConfig.BetaKey`, as
    /// Madeira's downloads and Valve's client write it), or nil for public.
    static func betaKey(appID: Int, steamApps: URL) -> String? {
        guard let state = record(appID: appID, steamApps: steamApps),
              let key = (state["MountedConfig"]?["BetaKey"] ?? state["UserConfig"]?["BetaKey"])?.string,
              !key.isEmpty, key.lowercased() != "public", key.utf8.count <= 64 else { return nil }
        return key
    }

    /// The depots the install record holds: its own (`InstalledDepots`) and
    /// those shared from other apps (`SharedDepots`).
    static func depots(appID: Int, steamApps: URL) -> Set<Int> {
        guard let state = record(appID: appID, steamApps: steamApps) else { return [] }
        let keys = Array((state["InstalledDepots"]?.fields ?? [:]).keys) + Array((state["SharedDepots"]?.fields ?? [:]).keys)
        return Set(keys.prefix(512).compactMap { Int($0) })
    }

    /// (steam-download-safe) Off: env.MADEIRA_STEAM_DOWNLOAD_SAFE = 0.
    nonisolated static var downloadSafe: Bool { SteamSignIn.flag("MADEIRA_STEAM_DOWNLOAD_SAFE", default: true) }
    /// (steam-download-safe) An update removes the files the new build dropped. Off: env.MADEIRA_STEAM_REMOVE_DROPPED = 0.
    nonisolated static var removesDropped: Bool { SteamSignIn.flag("MADEIRA_STEAM_REMOVE_DROPPED", default: true) }
    /// (steam-download-safe) Off by default: no run has shown yet that Valve's client accepts it. On: env.MADEIRA_STEAM_KEEP_OWNER_RECORD = 1.
    nonisolated static var keepsOwnerRecord: Bool { SteamSignIn.flag("MADEIRA_STEAM_KEEP_OWNER_RECORD", default: false) }

    /// Whether files in this folder can have holes (APFS). exFAT writes every byte.
    nonisolated static func sparseFiles(_ folder: URL) -> Bool {
        #if canImport(Darwin)
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else { return false }
        return withUnsafeBytes(of: &info.f_fstypename) { $0.starts(with: Array("apfs".utf8)) }
        #else
        return false
        #endif
    }

    /// The manifest of each depot the install record holds as its own.
    static func manifests(appID: Int, steamApps: URL) -> [UInt32: UInt64] {
        guard let state = record(appID: appID, steamApps: steamApps) else { return [:] }
        var found: [UInt32: UInt64] = [:]
        for (key, depot) in (state["InstalledDepots"]?.fields ?? [:]).prefix(512) {
            if let id = UInt32(key), let gid = depot["manifest"]?.string.flatMap({ UInt64($0) }) { found[id] = gid }
        }
        return found
    }

    /// The DLC the install record holds: each `InstalledDepots` entry with a
    /// `dlcappid` (written by Madeira's downloads and by Valve's client), by DLC
    /// app, with the bytes its depots take when the record states them.
    static func installedDLC(appID: Int, steamApps: URL) -> [Int: Int64] {
        guard let state = record(appID: appID, steamApps: steamApps) else { return [:] }
        var found: [Int: Int64] = [:]
        for (_, depot) in (state["InstalledDepots"]?.fields ?? [:]).prefix(512) {
            guard let dlc = depot["dlcappid"]?.string.flatMap({ Int($0) }), dlc > 0 else { continue }
            let size = depot["size"]?.string.flatMap { Int64($0) } ?? 0
            found[dlc, default: 0] += max(size, 0)
        }
        return found
    }

    /// The install size the record states (`SizeOnDisk`, bytes), or nil.
    static func sizeOnDisk(appID: Int, steamApps: URL) -> Int64? {
        guard let state = record(appID: appID, steamApps: steamApps),
              let size = state["SizeOnDisk"]?.string.flatMap({ Int64($0) }), size > 0 else { return nil }
        return size
    }

    /// Removes an app's install: its folder under `common`, its record, its
    /// resume journal and the records of the apps that own its shared depots
    /// (those describe the same folder). Only paths strictly inside
    /// `steamApps/common` are removed.
    /// (steam-owner-record) An owner record stays while another installed game lends depots from that owner
    /// (`libraries`: the Steam libraries to look in besides this one), and while the owner is a game with depots of
    /// its own. Off: env.MADEIRA_STEAM_OWNER_RECORD = 0.
    nonisolated static func delete(appID: Int, folderName: String, steamApps: URL, keepShared: Bool = true,
                                   libraries: [URL] = []) throws {
        guard appID > 0, appID <= Int(UInt32.max), folderName == safeFolderName(folderName) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let fm = FileManager.default
        let root = steamApps.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CocoaError(.fileNoSuchFile)
        }
        // Validate every target before changing anything. Never follow common,
        // downloading, a game folder or an install record outside this library.
        func target(_ relative: String) throws -> URL {
            var url = root
            for component in relative.split(separator: "/") {
                url.appendPathComponent(String(component))
                do {
                    let attributes = try fm.attributesOfItem(atPath: url.path)
                    guard attributes[.type] as? FileAttributeType != .typeSymbolicLink else {
                        throw CocoaError(.fileWriteInvalidFileName)
                    }
                } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                    [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) { }
            }
            return url
        }
        let folder = try target("common/" + folderName)
        let journal = try target("downloading/\(appID)")
        let recordURL = try target("appmanifest_\(appID).acf")
        var shared: [URL] = []
        var trimmed: [(url: URL, depots: Set<String>)] = []
        if let state = record(appID: appID, steamApps: root) {
            for (_, owner) in (state["SharedDepots"]?.fields ?? [:]).sorted(by: { $0.key < $1.key }).prefix(64) {
                guard let ownerID = owner.string.flatMap({ Int($0) }), ownerID > 0, ownerID != appID else { continue }
                let ownerURL = try target("appmanifest_\(ownerID).acf")
                guard let ownerState = record(appID: ownerID, steamApps: root),
                      let dir = ownerState["installdir"]?.string else { continue }
                let mine = Set((state["SharedDepots"]?.fields ?? [:]).filter { $0.value.string == owner.string }.map { $0.key })
                let held = Set((ownerState["InstalledDepots"]?.fields ?? [:]).keys)
                if keepsOwnerRecords {
                    guard !shared.contains(ownerURL), !trimmed.contains(where: { $0.url == ownerURL }) else { continue }
                    let others = lentDepots(owner: ownerID, except: appID, libraries: [root] + libraries)
                    // Depots nobody lends: the owner is installed as a game itself (Half-Life beside its expansions).
                    guard held.isSubset(of: mine.union(others)) else { continue }
                    if others.isEmpty { shared.append(ownerURL) }
                    else if held.isSubset(of: mine) || dir.caseInsensitiveCompare(folderName) == .orderedSame {
                        trimmed.append((ownerURL, mine.subtracting(others)))
                    }
                    continue
                }
                guard dir.caseInsensitiveCompare(folderName) == .orderedSame || held.isSubset(of: mine) else { continue }
                shared.append(ownerURL)
            }
        }
        // (steam-shared-folder) Two Steam games can name the same install folder: it stays while another game's record
        // names it. Off: env.MADEIRA_STEAM_SHARED_FOLDER = 0 (it goes, as before).
        var payload = [folder]
        if keepShared {
            let going = Set((shared + [recordURL]).map(\.lastPathComponent))
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
                guard name.hasPrefix("appmanifest_"), name.hasSuffix(".acf"), !going.contains(name),
                      let other = Int(name.dropFirst("appmanifest_".count).dropLast(4)),
                      let dir = record(appID: other, steamApps: root)?["installdir"]?.string,
                      dir.caseInsensitiveCompare(folderName) == .orderedSame else { continue }
                NSLog("[steam-uninstall] app %d: the folder is app %d's too, kept", appID, other)
                payload = []
            }
        }
        // Missing targets are already removed; every other I/O failure is real.
        // Keep the primary install record until all payload/journal work succeeds.
        for url in payload + [journal] + shared + [recordURL] {
            do { try fm.removeItem(at: url) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError { }
        }
        // What only this game lent leaves the owner's record: with it, the owner would count as an installed game.
        for owner in trimmed { dropDepots(owner.depots, from: owner.url) }
    }

    nonisolated static var keepsOwnerRecords: Bool { SteamSignIn.flag("MADEIRA_STEAM_OWNER_RECORD", default: true) }

    /// The depots that installed games other than `except` lend from the owner app, by their `SharedDepots`.
    nonisolated private static func lentDepots(owner: Int, except appID: Int, libraries: [URL]) -> Set<String> {
        var lent = Set<String>()
        for library in Set(libraries.map { $0.resolvingSymlinksInPath().standardizedFileURL }) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? [] {
                guard name.hasPrefix("appmanifest_"), name.hasSuffix(".acf"),
                      let other = Int(name.dropFirst("appmanifest_".count).dropLast(4)), other != appID, other != owner,
                      let state = record(appID: other, steamApps: library) else { continue }
                for (depot, from) in state["SharedDepots"]?.fields ?? [:] where from.string == String(owner) { lent.insert(depot) }
            }
        }
        return lent
    }

    /// Takes depots out of a record's `InstalledDepots`, leaving every other line as it is. A record that
    /// is not in the layout Valve's client and Madeira write is left alone.
    nonisolated private static func dropDepots(_ depots: Set<String>, from url: URL) {
        guard !depots.isEmpty, let data = try? Data(contentsOf: url), data.count <= 1 << 20,
              let text = String(data: data, encoding: .utf8) else { return }
        func fields(_ text: String) -> Set<String>? {
            guard var parser = try? SteamKeyValues(Data(text.utf8)), let root = try? parser.read(),
                  let state = root["AppState"] else { return nil }
            return Set((state["InstalledDepots"]?.fields ?? [:]).keys)
        }
        var kept: [String] = [], depth = 0, inside = false, skipping = false
        for line in text.components(separatedBy: "\n") {
            let word = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if depth == 1, word.lowercased() == "\"installeddepots\"" { inside = true }
            if inside, depth == 2, word.hasPrefix("\""), depots.contains(word.trimmingCharacters(in: CharacterSet(charactersIn: "\""))) { skipping = true }
            if !skipping { kept.append(line) }
            if word == "{" { depth += 1 }
            if word == "}" {
                depth -= 1
                if depth == 2 { skipping = false }
                if depth == 1 { inside = false }
            }
        }
        let result = kept.joined(separator: "\n")
        guard let before = fields(text), let after = fields(result), after == before.subtracting(depots) else { return }
        try? result.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Validates a manifest path and folds directory spelling to the first
    /// one seen (case-insensitively). Returns nil for anything that could
    /// escape the install folder.
    nonisolated static func safeRelativePath(_ name: String, folded: inout [String: String]) -> String? {
        let parts = name.replacingOccurrences(of: "\\", with: "/").split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, parts.count <= 64, name.utf8.count < 1024,
              !parts.contains(where: { $0 == "." || $0 == ".." || $0.contains(":") ||
                  $0.unicodeScalars.contains(where: { $0.value < 0x20 }) }) else { return nil }
        var built: [String] = []
        for (index, part) in parts.enumerated() {
            if index == parts.count - 1 { built.append(part); break }
            let key = (built + [part]).joined(separator: "/").lowercased()
            if let existing = folded[key] {
                built = existing.split(separator: "/").map(String.init)
            } else {
                built.append(part)
                folded[key] = built.joined(separator: "/")
            }
        }
        return built.joined(separator: "/")
    }

    /// Install folders come from app metadata; keep them to one safe component.
    nonisolated static func safeFolderName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        guard !cleaned.isEmpty, cleaned != ".", cleaned != "..", !cleaned.contains(":"),
              !cleaned.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return "app" }
        return cleaned
    }

    /// What the install check found: the record says `recorded` bytes are installed,
    /// the game's folder holds `found`.
    struct InstallShortfall: Equatable, Sendable {
        let recorded: Int64
        let found: Int64
        var missing: Int64 { recorded - found }
    }

    /// The install check's answer (steam-install-check-2).
    enum InstallCheck: Equatable, Sendable {
        /// No large gap, or nothing to check (no record, or under 2 GB recorded).
        case fine
        /// The folder holds far less than the record says. A missing or empty folder counts as 0 bytes.
        case short(InstallShortfall)
        /// The check could not be finished (walk too long, folder unreadable); the reason is for the log.
        case notChecked(String)
    }

    /// Whether an install record says far more than the folder holds (a game copied
    /// from a PC while Steam was updating it, an unfinished copy, files removed by
    /// hand). Compares the record's `SizeOnDisk` with the file sizes under
    /// `common/<installDir>`. Reports only a large gap (the folder holds under 70 % of
    /// the recorded bytes AND at least 1 GB is missing), so ordinary differences
    /// (compression, skipped optional depots, a few removed files) never warn.
    /// A folder that does not exist, or holds no files, counts as 0 bytes found.
    /// `.notChecked` when the walk passes `maxEntries` / `maxSeconds` or the folder
    /// cannot be read. Read-only; walks the drive, so call it off the main actor.
    /// Switch off: `env.MADEIRA_INSTALL_CHECK = 0`.
    nonisolated static func installCheck(appID: Int, installDir: String, steamApps: URL,
                                         maxEntries: Int = 300_000, maxSeconds: Double = 2) -> InstallCheck {
        guard let recorded = sizeOnDisk(appID: appID, steamApps: steamApps), recorded >= 2 << 30 else { return .fine }
        let folder = steamApps.appendingPathComponent("common", isDirectory: true)
            .appendingPathComponent(safeFolderName(installDir), isDirectory: true)
        var isDir: ObjCBool = false
        var found: Int64 = 0
        if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) {
            guard isDir.boolValue else { return .notChecked("common/\(installDir) is not a folder") }
            guard let walker = FileManager.default.enumerator(
                at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [], errorHandler: { _, _ in true }) else { return .notChecked("folder unreadable") }
            let start = Date()
            var entries = 0
            for case let url as URL in walker {
                entries += 1
                if entries > maxEntries { return .notChecked("walk stopped at \(maxEntries) entries") }
                if Date().timeIntervalSince(start) > maxSeconds {
                    return .notChecked("walk stopped after \(Int(maxSeconds)) s (\(entries) entries)")
                }
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true, let size = values.fileSize else { continue }
                found += Int64(size)
            }
        }
        guard found < recorded * 7 / 10, recorded - found >= 1 << 30 else { return .fine }
        return .short(InstallShortfall(recorded: recorded, found: found))
    }

    /// The `AppState` block of `appmanifest_<appid>.acf` when the file is
    /// readable, bounded, and names this app.
    private static func record(appID: Int, steamApps: URL) -> SteamValue? {
        let url = steamApps.appendingPathComponent("appmanifest_\(appID).acf")
        guard let data = try? Data(contentsOf: url), data.count <= 1 << 20,
              var parser = try? SteamKeyValues(data), let root = try? parser.read(),
              let state = root["AppState"], state["appid"]?.string == String(appID) else { return nil }
        return state
    }
}
