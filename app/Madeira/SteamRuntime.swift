// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// Portions copyright 2026 thebcd69 (BCD): the choice of Steam client build (the September 2026 and November 2026
// package pins, the build table and the words on each choice), taken from BCD 0.1.1023 app/Madeira/SteamRuntime.swift
// and BCDDock.swift (https://github.com/thebcd69/bcd-games), GPL-3.0-only, and modified for Madeira in December 2026:
// the change of build reuses Madeira's reseed (the player's folders stay in place). See LICENSE-BCD.md.

import Foundation
import zlib
#if canImport(CryptoKit)
import CryptoKit
#endif

// Valve's client components for Madeira Dock, fetched from Valve's own update
// CDN (one host, HTTPS) and checked against pinned sizes and SHA-256 sums; the
// unpacked steamclient64.dll must be the client build the Dock host supports.
// Pins never follow a moving client manifest. No Valve binary is bundled.
enum SteamRuntimeFiles {
    struct Package: Sendable {
        let file: String
        let bytes: Int
        let sha256: String
    }
    static let origin = "https://client-update.akamai.steamstatic.com/"
    static let packages = [
        Package(file: "bins_win32.zip.23e34a6d4b10596a44561a5100dac5585d2517da", bytes: 59_544_006,
                sha256: "8b712b2a3412a9066b7725f4e1c5cef9a7ca5b187b6585a5b92d25d09df0ba62"),
        Package(file: "bins_win64_win32.zip.f29d67dc38a4be027f1734802697c668621a6da1", bytes: 10_509_550,
                sha256: "345f6e4bdc19b27ae53bf752c21e2d894e0e899d94823222fb426e890d1226b5"),
        Package(file: "steam_win32.zip.3e96965d109fc2d4cc14206b2fc4ec960a746ed3", bytes: 2_307_664,
                sha256: "1369615c795b60de822876b4dc4042186cf58d0dc8f63ea1371167f667e16925")
    ]
    static let clientSHA256 = "71b391fe9f3e2006cbc81a5c75eef3eb4186012deabfdb2c8b7e8d4850ecf640"
    /// (keep-nov-client) Client builds Dock supports and Madeira keeps from self-updating
    /// (steam-pin-client, steam-pin-cfg; no reseed offered): the January build Madeira installs,
    /// and the Nov 13 2026 build (Dock adapter 202611, madeira-dock/docs/CLIENT_LAYOUTS.md).
    static let keptClientSHA256: Set<String> = [clientSHA256,
        "669fa08e259277fbf5a1dfe15ce88afe734e89151194304b44d92f418dcc985b",
        "caba4826aa3501039d095aee1843a6bfb270fb43a3ab4455b2d6733223579fee"]

    /// (dock-client-choice) The Valve client builds Madeira can install, oldest first; each one is a build the Dock host
    /// has an exact table for (madeira-dock src/client_layout.c: 202601, 202609, 202611). January 2026 stays the default.
    /// A game whose own Steam library is newer than the January client can be refused by it (an interface such as
    /// SteamUtils011 is missing); the two newer builds have those interfaces. The September and November pins are Valve's
    /// win64 packages (manifest versions 1788400362 and 1794536281): bins_win64 carries steamclient.dll and
    /// steamclient64.dll, steam_win64_steamrow carries steam.exe. Pins come from BCD 0.1.1023 (see the file header).
    /// tests/host/check-dock-components.py keeps every build's client hash equal to a Dock layout.
    struct Build: Sendable, Equatable {
        let id: Int
        let title: String
        /// The word on the choice.
        let short: String
        /// What Settings says under the choice.
        let detail: String
        let packages: [Package]
        let clientSHA256: String
        static func == (a: Build, b: Build) -> Bool { a.id == b.id }
    }
    static let january = Build(id: 202601, title: "January 2026", short: "Jan 2026",
        detail: "January 2026: the client Dock has been tested with the longest. The one to use unless a game asks for more.",
        packages: packages, clientSHA256: clientSHA256)
    static let september = Build(id: 202609, title: "September 2026", short: "Sep 2026",
        detail: "September 2026: for games that ask for a newer Steam interface than the January client has. Steam Friends may not be available with it.",
        packages: [
        Package(file: "bins_win64.zip.36f5d9202e79ab2aa3e3c5902e84bbd799d31fc0", bytes: 63_700_191,
                sha256: "93f5b6bea0267fd85dc8cc823fdab5c5fb55d7f3a1deab0598acefef0e133bce"),
        Package(file: "steam_win64_steamrow.zip.6f024698857e81681cf673422a8c1a4d06e2be7f", bytes: 2_668_385,
                sha256: "5dbc39918056cc8b7815daaa181eb3fa19a264b25dab33f3d1ad631b79ee3bb8")
        ], clientSHA256: "caba4826aa3501039d095aee1843a6bfb270fb43a3ab4455b2d6733223579fee")
    static let november = Build(id: 202611, title: "November 2026", short: "Nov 2026",
        detail: "November 2026: Valve's newest client that Dock knows, for games that ask for a Steam interface the others lack. Less tested: if a game no longer starts with it, switch back.",
        packages: [
        Package(file: "bins_win64.zip.119a215939f1426cff28bdf03a5c55fcd865720c", bytes: 64_658_652,
                sha256: "5c9337cc6712adc696db81d483cc63663559bcf8604539f6b745883f505526d6"),
        Package(file: "steam_win64_steamrow.zip.42bca491d43dcfea62720044b1b8abdbb185b3fc", bytes: 2_696_423,
                sha256: "3f23dea515f9ef1470fd69283603f6852a823598de0b11f743f97592e27bf49f")
        ], clientSHA256: "669fa08e259277fbf5a1dfe15ce88afe734e89151194304b44d92f418dcc985b")
    static let builds = [january, september, november]
    /// Settings > Madeira Dock's choice (UserDefaults): 202609 or 202611; anything else, or nothing, is January 2026.
    static let buildKey = "madeira.dock.clientBuild"
    static func build(id: Int) -> Build { builds.first { $0.id == id } ?? january }
    static func build(sha: String) -> Build? { builds.first { $0.clientSHA256 == sha } }
    /// The chosen build. `choice` off (env.MADEIRA_DOCK_CLIENT_CHOICE = 0) is January 2026 whatever was chosen.
    static func chosen(choice: Bool) -> Build {
        choice ? build(id: UserDefaults.standard.integer(forKey: buildKey)) : january
    }
    static let relativeRoot = "Program Files (x86)/Steam"
    static let windowsRoot = "C:\\Program Files (x86)\\Steam"

    enum Failure: LocalizedError {
        case invalidPackage, conflict, activeSession, prefixMissing
        var errorDescription: String? {
            switch self {
            case .invalidPackage: return "Steam's components could not be verified. Try downloading them again."
            case .conflict: return "Existing Steam files need attention. They were kept. Use the desktop setup option."
            case .activeSession: return "Close the running session before preparing Steam's components."
            case .prefixMissing: return "Madeira could not prepare its Windows environment."
            }
        }
    }

    static func validPath(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count < 240,
              !name.contains("\\"), !name.contains(":"),
              !name.unicodeScalars.contains(where: { $0.value < 32 }) else { return false }
        return !name.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0 == "." || $0 == ".." || $0.hasSuffix(".") || $0.hasSuffix(" ") }
    }

    static func destination(_ relative: String, under drive: URL) throws -> URL {
        guard validPath(relative) else { throw Failure.conflict }
        let fm = FileManager.default
        var result = drive
        for component in relative.split(separator: "/") {
            if fm.fileExists(atPath: result.path) {
                let matches = try fm.contentsOfDirectory(atPath: result.path)
                    .filter { $0.caseInsensitiveCompare(String(component)) == .orderedSame }
                guard matches.isEmpty || matches == [String(component)] else { throw Failure.conflict }
            }
            result.appendPathComponent(String(component))
            guard result.standardizedFileURL.path == result.resolvingSymlinksInPath().standardizedFileURL.path else {
                throw Failure.conflict
            }
        }
        return result
    }

    // Parse the central directory, then validate each local header. ZIP64,
    // encryption, symlinks and duplicate/case-colliding names are rejected.
    // Called only AFTER the whole archive's pinned SHA-256 has been checked.
    static func unpack(_ data: Data, write: (String, Data) throws -> Void) throws {
        func need(_ condition: Bool) throws { if !condition { throw Failure.invalidPackage } }
        try need(data.count >= 22 && data.count <= 64 * 1024 * 1024)
        func u16(_ p: Int) -> Int { Int(data[p]) | Int(data[p + 1]) << 8 }
        func u32(_ p: Int) -> Int { u16(p) | u16(p + 2) << 16 }
        guard let end = stride(from: data.count - 22, through: max(0, data.count - 65557), by: -1)
            .first(where: { u32($0) == 0x06054b50 && $0 + 22 + u16($0 + 20) == data.count }) else {
            throw Failure.invalidPackage
        }
        let count = u16(end + 10), central = u32(end + 16), centralSize = u32(end + 12)
        try need(u16(end + 4) == 0 && u16(end + 6) == 0 && u16(end + 8) == count && count <= 256)
        try need(central <= end && centralSize == end - central)
        var cursor = central, total = 0
        var seen = Set<String>()
        for _ in 0..<count {
            try Task.checkCancellation()
            try need(cursor + 46 <= end && u32(cursor) == 0x02014b50)
            let flags = u16(cursor + 8), method = u16(cursor + 10)
            let crc = UInt32(u32(cursor + 16)), compressed = u32(cursor + 20), size = u32(cursor + 24)
            let nameLength = u16(cursor + 28), local = u32(cursor + 42)
            let next = cursor + 46 + nameLength + u16(cursor + 30) + u16(cursor + 32)
            let kind = (u32(cursor + 38) >> 16) & 0xf000
            try need(next <= end && flags & 1 == 0 && (method == 0 || method == 8))
            try need(kind == 0 || kind == 0x8000 || kind == 0x4000)
            guard let rawName = String(data: data.subdata(in: cursor + 46..<cursor + 46 + nameLength), encoding: .utf8) else {
                throw Failure.invalidPackage
            }
            // Valve's Windows packages use backslashes. Normalize BEFORE all
            // traversal/duplicate checks, but compare local headers verbatim.
            let normalizedName = rawName.replacingOccurrences(of: "\\", with: "/")
            let directory = normalizedName.hasSuffix("/")
            let name = directory ? String(normalizedName.dropLast()) : normalizedName
            try need(validPath(name) && seen.insert(name.lowercased()).inserted)
            try need(size <= 64 * 1024 * 1024 && local + 30 <= central && u32(local) == 0x04034b50)
            try need(u16(local + 6) == flags && u16(local + 8) == method && u16(local + 26) == nameLength)
            let body = local + 30 + nameLength + u16(local + 28)
            try need(body <= central && compressed <= central - body)
            try need(data.subdata(in: local + 30..<local + 30 + nameLength) == Data(rawName.utf8))
            if flags & 8 == 0 { try need(u32(local + 18) == compressed && u32(local + 22) == size) }
            total += size
            try need(total <= 256 * 1024 * 1024)
            if directory { try need(size == 0 && compressed == 0); cursor = next; continue }
            let encoded = data.subdata(in: body..<body + compressed)
            var decoded: Data
            if method == 0 {
                try need(compressed == size); decoded = encoded
            } else {
                decoded = Data(count: max(size, 1))
                var stream = z_stream(), valid = false
                encoded.withUnsafeBytes { source in
                    decoded.withUnsafeMutableBytes { destination in
                        stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: UInt8.self).baseAddress)
                        stream.avail_in = UInt32(compressed)
                        stream.next_out = destination.bindMemory(to: UInt8.self).baseAddress
                        stream.avail_out = UInt32(max(size, 1))
                        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return }
                        let result = inflate(&stream, Z_FINISH)
                        valid = result == Z_STREAM_END && stream.total_in == compressed && stream.total_out == size
                        inflateEnd(&stream)
                    }
                }
                try need(valid); decoded.count = size
            }
            let actualCRC = decoded.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(size)) }
            try need(UInt32(actualCRC) == crc)
            try write(name, decoded)
            cursor = next
        }
        try need(cursor == end)
    }

    /// (steam-pin-client) Whether the file at `path` is exactly one of the kept client builds (keep-nov-client).
    static func isPinnedClient(atPath path: String) -> Bool {
        #if canImport(CryptoKit)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return false }
        return keptClientSHA256.contains(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        #else
        return false
        #endif
    }

    /// (steam-pin-cfg) Valve's bootstrapper reads steam.cfg in the Steam folder on EVERY start of
    /// steam.exe, however it was started (generated bat, Desktop, Start menu). While steamclient64.dll
    /// is exactly the pinned build, `BootStrapperInhibitAll=Enable` stops it moving the client to a
    /// newer build Dock refuses (code 30). Only a steam.cfg Madeira wrote itself is ever removed.
    static let pinCfgText = "BootStrapperInhibitAll=Enable\nBootStrapperForceSelfUpdate=False\n"
    static func syncPinCfg(prefix: String, enabled: Bool, log: (String) -> Void) {
        let fm = FileManager.default
        for dir in ["\(prefix)/drive_c/Program Files (x86)/Steam", "\(prefix)/drive_c/Program Files/Steam"] {
            let cfg = "\(dir)/steam.cfg"
            let mine = (try? String(contentsOfFile: cfg, encoding: .utf8)) == pinCfgText
            guard fm.fileExists(atPath: "\(dir)/steamclient64.dll") else { continue }
            if enabled && isPinnedClient(atPath: "\(dir)/steamclient64.dll") {
                if !fm.fileExists(atPath: cfg) {
                    do { try pinCfgText.write(toFile: cfg, atomically: true, encoding: .utf8)
                         log("[steam-pin-cfg] wrote steam.cfg: the pinned Steam client is kept, whichever way steam.exe is started") }
                    catch { log("[steam-pin-cfg] could not write steam.cfg: \(error.localizedDescription)") }
                }
            } else if mine {
                try? fm.removeItem(atPath: cfg)
                log("[steam-pin-cfg] removed Madeira's steam.cfg (switch off, or the client is not the pinned build)")
            }
        }
    }

    /// The registry value or file that stopped the last setup, for the log.
    nonisolated(unsafe) static var lastConflict: String?

    /// A REG_SZ line's value, unescaped ("C:\\\\Steam" in the hive is C:\Steam), or nil.
    static func stringValue(_ line: String, after prefix: String) -> String? {
        let rest = line.dropFirst(prefix.count)
        guard rest.hasPrefix("\""), rest.hasSuffix("\""), rest.count >= 2 else { return nil }
        return String(rest.dropFirst().dropLast())
            .replacingOccurrences(of: "\\\\", with: "\u{0}").replacingOccurrences(of: "\u{0}", with: "\\")
    }

    // Only fixed client-discovery paths are written. Never write user IDs,
    // licenses, login cache, tokens, or a value asserting ownership.
    // - stale: whether a value already there names a Steam client that is not
    //   on the drive (a C:\ path, unescaped). A Steam emulator shipped with a
    //   game, or a client removed since, leaves SteamPath / SteamClientDll64
    //   pointing at a folder without Steam: such a value is replaced (both hives
    //   keep their .dock-setup-bak copy), and any other differing value is kept.
    static func registry(_ text: String, machine: Bool, stale: (String) -> Bool = { _ in false }) throws -> String {
        guard text.hasPrefix("WINE REGISTRY Version 2") else { throw Failure.prefixMissing }
        let root = windowsRoot.replacingOccurrences(of: "\\", with: "\\\\")
        let sections: [(String, [(String, String)])] = machine
            ? [("Software\\\\Valve\\\\Steam", [("InstallPath", root)]),
               ("Software\\\\Wow6432Node\\\\Valve\\\\Steam", [("InstallPath", root)])]
            : [("Software\\\\Valve\\\\Steam", [("SteamPath", root), ("SteamExe", root + "\\\\steam.exe")]),
               ("Software\\\\Valve\\\\Steam\\\\ActiveProcess",
                [("SteamClientDll", root + "\\\\steamclient.dll"), ("SteamClientDll64", root + "\\\\steamclient64.dll")])]
        var lines = text.components(separatedBy: "\n")
        for (key, values) in sections {
            let header = "[\(key)]"
            let starts = lines.indices.filter { lines[$0].lowercased().hasPrefix(header.lowercased()) }
            guard starts.count <= 1 else { throw Failure.conflict }
            if let start = starts.first {
                let end = lines[(start + 1)...].firstIndex { $0.hasPrefix("[") } ?? lines.count
                var additions: [String] = []
                for (name, value) in values {
                    let prefix = "\"\(name)\"="
                    let found = lines[(start + 1)..<end].indices.filter { lines[$0].lowercased().hasPrefix(prefix.lowercased()) }
                    let expected = prefix + "\"\(value)\""
                    if found.count == 1, lines[found[0]] != expected, let old = stringValue(lines[found[0]], after: prefix),
                       stale(old) {
                        lines[found[0]] = expected
                        continue
                    }
                    guard found.isEmpty || found.map({ lines[$0] }) == [expected] else {
                        lastConflict = "\(key)\\\(name)"
                        throw Failure.conflict
                    }
                    if found.isEmpty { additions.append(expected) }
                }
                lines.insert(contentsOf: additions, at: end)
            } else {
                lines += ["", header] + values.map { "\"\($0.0)\"=\"\($0.1)\"" } + [""]
            }
        }
        return lines.joined(separator: "\n")
    }
}

#if canImport(CryptoKit)
private final class SteamRuntimeRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let url = request.url
        let allowed = url?.scheme == "https" && url?.host == "client-update.akamai.steamstatic.com"
            && (url?.port == nil || url?.port == 443) && url?.user == nil && url?.password == nil
        completionHandler(allowed ? request : nil)
    }
}

extension SteamRuntimeFiles {
    /// (dock-client-choice) env.MADEIRA_DOCK_CLIENT_CHOICE = 0 hides the choice and installs January 2026 only, as before.
    static var choiceEnabled: Bool { MadeiraConfig.flag("MADEIRA_DOCK_CLIENT_CHOICE", fallback: true) }
    static var selected: Build { chosen(choice: choiceEnabled) }

    /// The SHA-256 of a file read in 1 MB pieces; nil when it cannot be read.
    static func sha256(ofFile url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        } catch { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The build in the prefix's Steam folder: nil when there is no client, it is not one of `builds`, or it cannot be read.
    static func installedBuild(drive: URL) -> Build? {
        let url = drive.appendingPathComponent(relativeRoot + "/steamclient64.dll")
        guard FileManager.default.fileExists(atPath: url.path), let sha = sha256(ofFile: url) else { return nil }
        return build(sha: sha)
    }
}

/// (dock-client-need) Does a game ask Steam for something the installed client does not have? Valve's steam_api DLL,
/// which every such game ships, names each interface it asks for; steamclient64.dll names each one it can hand out.
/// Path of Exile 2 stops with "Unable to init Steam API: No SteamUtils011" on the January 2026 client; the November
/// 2026 client has that interface. Files are only read, never changed.
extension SteamRuntimeFiles {
    /// Interfaces newer than the January 2026 client, seen refused in a player's log. SteamUtils011: Steamworks SDK 1.65.
    static let newerInterfaces = ["SteamUtils011"]
    /// The client to offer: the newest one Dock has a table for.
    static let newest = november

    /// env.MADEIRA_DOCK_CLIENT_NEED = 0: Play never asks; the choice stays in Settings.
    static var needEnabled: Bool { choiceEnabled && MadeiraConfig.flag("MADEIRA_DOCK_CLIENT_NEED", fallback: true) }

    /// Whether the file names the interface as a whole, NUL-terminated word.
    static func names(_ interface: String, in url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return data.range(of: Data(interface.utf8) + [0]) != nil
    }

    /// The game's steam_api DLLs: those in its top folder, else the first ones a walk finds within `maxSeconds`.
    static func steamAPIFiles(in folder: URL, maxSeconds: Double = 1.5) -> [URL] {
        let wanted: Set<String> = ["steam_api64.dll", "steam_api.dll"]
        let top = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { wanted.contains($0.lastPathComponent.lowercased()) }
        if !top.isEmpty { return top }
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [],
                                                          errorHandler: { _, _ in true }) else { return [] }
        let start = Date()
        var found: [URL] = []
        for case let url as URL in walker {
            if wanted.contains(url.lastPathComponent.lowercased()) { found.append(url) }
            if found.count == 4 || Date().timeIntervalSince(start) > maxSeconds { break }
        }
        return found
    }

    /// The interface the game asks for and the client in `drive` lacks; nil when nothing is missing or no
    /// client is installed. The November 2026 client has every name in `newerInterfaces`, so it is never offered twice.
    static func missingInterface(gameFolder: URL, drive: URL) -> String? {
        let client = drive.appendingPathComponent(relativeRoot + "/steamclient64.dll")
        guard FileManager.default.fileExists(atPath: client.path) else { return nil }
        let files = steamAPIFiles(in: gameFolder)
        return newerInterfaces.first { name in files.contains { names(name, in: $0) } && !names(name, in: client) }
    }
}

actor SteamRuntimeInstaller {
    static let shared = SteamRuntimeInstaller()
    private var busy = false

    // (dock-client-reseed) Opt-in repair for a prefix whose Steam client is not the pinned build
    // (Dock refuses it: code 30, "does not support this Steam client build"). The client's own
    // files move to a ".madeira-client-bak-<time>" folder beside steamapps (nothing is deleted;
    // steamapps, userdata, config and ssfn* files stay where they are), then prepare() downloads
    // and verifies the pinned build as for a fresh prefix. Never runs by itself: the player taps
    // a button that only shows with env.MADEIRA_DOCK_CLIENT_RESEED = 1.
    /// Everything else in the Steam folder is the client and moves; these stay.
    static func reseedKeeps(_ name: String) -> Bool {
        let n = name.lowercased()
        return ["steamapps", "userdata", "config", "logs", "dumps"].contains(n) || n.hasPrefix("ssfn")
            || n.hasPrefix(".madeira-client-bak-") || n.hasPrefix(".dock-")
    }
    /// (dock-client-choice) `switching`: the change from one supported build to the one Settings chose. Same steps as the
    /// repair: the old client's own files move to the ".madeira-client-bak-<time>" folder, the player's folders stay where
    /// they are, and a failed download puts the old client back.
    func reseed(prefix: URL, switching: Bool = false, progress: @Sendable (String) async -> Void) async throws {
        guard !busy, !reseeding, wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw SteamRuntimeFiles.Failure.activeSession
        }
        reseeding = true; defer { reseeding = false }
        let fm = FileManager.default
        let root = prefix.appendingPathComponent("drive_c").appendingPathComponent(SteamRuntimeFiles.relativeRoot)
        let chosen = SteamRuntimeFiles.selected
        let replaceable: Bool
        if switching {
            let installed = SteamRuntimeFiles.sha256(ofFile: root.appendingPathComponent("steamclient64.dll"))
            replaceable = installed != nil && installed != chosen.clientSHA256
            if replaceable {
                SteamLog.event("[dock-client] switch: build \(installed.flatMap { SteamRuntimeFiles.build(sha: $0) }.map { String($0.id) } ?? "unknown") -> \(chosen.id)")
            }
        } else {
            replaceable = !SteamRuntimeFiles.isPinnedClient(atPath: root.appendingPathComponent("steamclient64.dll").path)
        }
        guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path,
              fm.fileExists(atPath: root.appendingPathComponent("steamclient64.dll").path), replaceable else {
            SteamRuntimeFiles.lastConflict = switching ? "the client is already the chosen build" : "no client to replace"
            throw SteamRuntimeFiles.Failure.conflict
        }
        let backup = root.appendingPathComponent(".madeira-client-bak-\(Int(Date().timeIntervalSince1970))")
        await progress("Setting the old Steam client aside…")
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        var moved: [String] = []
        do {
            for name in try fm.contentsOfDirectory(atPath: root.path) where !Self.reseedKeeps(name) {
                try fm.moveItem(at: root.appendingPathComponent(name), to: backup.appendingPathComponent(name))
                moved.append(name)
            }
            try await prepareFiles(prefix: prefix, progress: progress)
        } catch {
            // Restore the old client: anything prepare() already wrote under a moved name is
            // removed first. The backup folder is deleted only when every item is back.
            var allBack = true
            for name in moved {
                let target = root.appendingPathComponent(name), saved = backup.appendingPathComponent(name)
                if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: target) }
                do { try fm.moveItem(at: saved, to: target) } catch { allBack = false }
            }
            if allBack { try? fm.removeItem(at: backup) }
            else { SteamLog.event("[dock-client-reseed] some old files could not be put back; they stay in \(backup.lastPathComponent)") }
            throw error
        }
        // (dock-client-choice) A change of build keeps one set-aside client, the one just replaced. An older set-aside
        // folder is removed only when its steamclient64.dll is one of the builds above, which Valve's server still has;
        // a client Madeira does not know is never removed. Without this every change left a whole client behind.
        if switching {
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
            where name.hasPrefix(".madeira-client-bak-") && name != backup.lastPathComponent {
                let old = root.appendingPathComponent(name)
                guard let sha = SteamRuntimeFiles.sha256(ofFile: old.appendingPathComponent("steamclient64.dll")),
                      SteamRuntimeFiles.build(sha: sha) != nil else { continue }
                if (try? fm.removeItem(at: old)) != nil { SteamLog.event("[dock-client] removed the older set-aside client \(name)") }
            }
        }
    }

    // Runs before any Wine session in this app run; no Wine/JIT run.
    private var reseeding = false
    /// (dock-client-reseed) A reseed holds the installer: a second prepare() cannot interleave at its awaits.
    func prepare(prefix: URL, progress: @Sendable (String) async -> Void) async throws {
        guard !reseeding else { throw SteamRuntimeFiles.Failure.activeSession }
        try await prepareFiles(prefix: prefix, progress: progress)
    }

    private func prepareFiles(prefix: URL, progress: @Sendable (String) async -> Void) async throws {
        guard !busy, wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw SteamRuntimeFiles.Failure.activeSession
        }
        busy = true; defer { busy = false }
        SteamRuntimeFiles.lastConflict = nil
        let fm = FileManager.default
        // Do not let the template seeder overwrite a preexisting, unstamped
        // registry. Fresh downloads may have created drive_c/steamapps only.
        if !fm.fileExists(atPath: prefix.appendingPathComponent(".update-timestamp").path),
           ["system.reg", "user.reg"].contains(where: { fm.fileExists(atPath: prefix.appendingPathComponent($0).path) }) {
            SteamRuntimeFiles.lastConflict = "an unstamped registry"
            throw SteamRuntimeFiles.Failure.conflict
        }
        let drive = prefix.appendingPathComponent("drive_c")
        let root = drive.appendingPathComponent(SteamRuntimeFiles.relativeRoot)
        guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path else {
            SteamRuntimeFiles.lastConflict = "a linked Steam folder"
            throw SteamRuntimeFiles.Failure.conflict
        }
        // Existing installs are retained; this trial prepares missing files.
        guard !fm.fileExists(atPath: root.appendingPathComponent("steam.exe").path) else {
            SteamRuntimeFiles.lastConflict = "steam.exe already there"
            throw SteamRuntimeFiles.Failure.conflict
        }
        let stage = fm.temporaryDirectory.appendingPathComponent("madeira-runtime-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 60; configuration.timeoutIntervalForResource = 900
        let session = URLSession(configuration: configuration, delegate: SteamRuntimeRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var names = Set<String>(), files: [String] = []
        // (dock-client-choice) One read of the choice for the whole install.
        let chosen = SteamRuntimeFiles.selected
        SteamLog.event("[dock-client] download: build \(chosen.id) (\(chosen.packages.count) packages)")
        for (index, package) in chosen.packages.enumerated() {
            try Task.checkCancellation()
            await progress("Downloading Steam components (\(index + 1) of \(chosen.packages.count))…")
            let url = URL(string: SteamRuntimeFiles.origin + package.file)!
            let (temporary, response) = try await session.download(from: url)
            defer { try? fm.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url?.host == url.host, http.url?.scheme == "https",
                  (try temporary.resourceValues(forKeys: [.fileSizeKey])).fileSize == package.bytes else {
                throw SteamRuntimeFiles.Failure.invalidPackage
            }
            let archive = try Data(contentsOf: temporary, options: .mappedIfSafe)
            guard Self.hash(archive) == package.sha256 else { throw SteamRuntimeFiles.Failure.invalidPackage }
            await progress("Verifying Steam components…")
            try SteamRuntimeFiles.unpack(archive) { name, bytes in
                guard names.insert(name.lowercased()).inserted else { throw SteamRuntimeFiles.Failure.invalidPackage }
                let file = stage.appendingPathComponent(name)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: file, options: .atomic)
                files.append(name)
            }
        }
        guard Self.hash(try Data(contentsOf: stage.appendingPathComponent("steamclient64.dll"))) == chosen.clientSHA256,
              files.contains("steam.exe") else { throw SteamRuntimeFiles.Failure.invalidPackage }
        try Task.checkCancellation()
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else { throw SteamRuntimeFiles.Failure.activeSession }
        await progress("Preparing the Windows environment…")
        try Task.checkCancellation()
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else { throw SteamRuntimeFiles.Failure.activeSession }
        madeira_seed_prefix_if_needed(prefix.path)
        // Preflight all destinations and both hives before publishing anything.
        // A discovery value naming a C:\ folder (or a file in one) without steam.exe
        // points at no Steam client: an emulator's or a removed client's leftover.
        let stale: (String) -> Bool = { value in
            guard value.lowercased().hasPrefix("c:\\") else { return false }
            var folder = drive.appendingPathComponent(value.dropFirst(3).replacingOccurrences(of: "\\", with: "/"))
            if [".exe", ".dll"].contains(where: value.lowercased().hasSuffix) { folder.deleteLastPathComponent() }
            return !fm.fileExists(atPath: folder.appendingPathComponent("steam.exe").path)
        }
        var pending: [(URL, Data)] = []
        for (file, machine) in [("system.reg", true), ("user.reg", false)] {
            let url = prefix.appendingPathComponent(file)
            guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path else {
                throw SteamRuntimeFiles.Failure.conflict
            }
            let text = try String(contentsOf: url, encoding: .utf8)
            pending.append((url, Data(try SteamRuntimeFiles.registry(text, machine: machine, stale: stale).utf8)))
        }
        for name in files {
            let target = try SteamRuntimeFiles.destination(SteamRuntimeFiles.relativeRoot + "/" + name, under: drive)
            if fm.fileExists(atPath: target.path), !fm.contentsEqual(atPath: target.path, andPath: stage.appendingPathComponent(name).path) {
                SteamRuntimeFiles.lastConflict = name
                throw SteamRuntimeFiles.Failure.conflict
            }
        }
        try Task.checkCancellation()
        // No suspension during commit. steam.exe is last, so a check for an installed
        // client never mistakes a partial package for one. A retry accepts
        // identical files left by an interrupted commit, never replaces others.
        for (url, bytes) in pending {
            let backup = url.appendingPathExtension("dock-setup-bak")
            if !fm.fileExists(atPath: backup.path) { try fm.copyItem(at: url, to: backup) }
            try bytes.write(to: url, options: .atomic)
        }
        for name in files.sorted(by: { $0 == "steam.exe" ? false : ($1 == "steam.exe" ? true : $0 < $1) }) {
            let target = try SteamRuntimeFiles.destination(SteamRuntimeFiles.relativeRoot + "/" + name, under: drive)
            if fm.fileExists(atPath: target.path) { continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: stage.appendingPathComponent(name), to: target)
        }
        await progress("Steam components are ready.")
    }

    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
#endif
