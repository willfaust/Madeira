// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// GOG cloud saves: the protocol and the sync decision, Foundation only (tests/host/check-gog-cloud.py).
//
// The protocol is the one heroic-gogdl's saves.py (GPL-3.0) and Heroic's getSaveSyncLocation speak: remote-config.gog.com names a
// game's save folders, cloudstorage.gog.com/v1/<user>/<client>/<location>/<path> holds one gzip object for each file, and the hash GOG
// lists is the MD5 of that gzip, not of the save. So a hash says "the same file" only next to a record of what was sent or fetched.
//
// GOG keeps no older versions: an upload replaces the cloud's file. So a cloud file is copied to this device before it is replaced,
// nothing is ever deleted in the cloud, and files the cloud does not have are left alone on the device.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import CryptoKit
import zlib

enum GOGCloudError: LocalizedError, Equatable {
    case invalid(String)
    case http(Int)
    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .http(let status):
            return status == 401 || status == 403 ? "GOG refused access to this game's cloud saves (HTTP \(status))."
                : "GOG's save service answered with HTTP \(status). Try again later."
        }
    }
}

// MARK: - Where a game keeps its saves

struct GOGSaveLocation: Codable, Equatable, Sendable {
    var name: String        // the cloud's folder for it
    var path: String        // "<?DOCUMENTS?>\\My Game\\Saves"

    /// The Windows part of a remote-config reply; nil when the game has no cloud saves. Throws when the reply is not one.
    static func parse(_ data: Data, clientID: String) throws -> [GOGSaveLocation]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [String: Any] else { throw GOGCloudError.invalid("GOG sent an unexpected answer about this game's save folders.") }
        guard let storage = (content["Windows"] as? [String: Any])?["cloudStorage"] as? [String: Any],
              (storage["enabled"] as? NSNumber)?.boolValue == true else { return nil }
        let named = (storage["locations"] as? [[String: Any]] ?? []).compactMap { item -> GOGSaveLocation? in
            guard let name = item["name"] as? String, !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != "..", name != ".",
                  let path = item["location"] as? String, !path.isEmpty else { return nil }
            return GOGSaveLocation(name: name, path: path)
        }
        if !named.isEmpty { return named }
        return [GOGSaveLocation(name: "__default", path: "<?APPLICATION_DATA_LOCAL?>/GOG.com/Galaxy/Applications/\(clientID)/Storage/Shared/Files")]
    }
}

struct GOGSavePaths {
    var drive: URL            // drive_c
    var userFolder: URL       // drive_c/users/<name>
    var installFolder: URL

    /// nil: an unknown placeholder, or a path that leaves drive_c or is one of its broad folders itself.
    func resolve(_ template: String) -> URL? {
        let parts = template.replacingOccurrences(of: "\\", with: "/").split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let first = parts.first else { return nil }
        let base: URL
        switch first.uppercased() {
        case "<?INSTALL?>": base = installFolder
        case "<?SAVED_GAMES?>": base = userFolder.appendingPathComponent("Saved Games", isDirectory: true)
        case "<?DOCUMENTS?>": base = userFolder.appendingPathComponent("Documents", isDirectory: true)
        case "<?APPLICATION_DATA_LOCAL?>": base = userFolder.appendingPathComponent("AppData/Local", isDirectory: true)
        case "<?APPLICATION_DATA_LOCAL_LOW?>": base = userFolder.appendingPathComponent("AppData/LocalLow", isDirectory: true)
        case "<?APPLICATION_DATA_ROAMING?>": base = userFolder.appendingPathComponent("AppData/Roaming", isDirectory: true)
        default: return nil
        }
        let anchor = base.standardizedFileURL.pathComponents
        var stack = anchor
        for part in parts.dropFirst() {
            if part == "." { continue }
            if part == ".." { if stack.count > 1 { stack.removeLast() }; continue }
            guard !part.contains(":"), !part.contains("<?"), part.utf8.count <= 255 else { return nil }
            stack.append(part)
        }
        let root = drive.standardizedFileURL.pathComponents
        // Never a whole Documents, AppData or install folder: only a folder below one.
        guard stack.count > anchor.count, Array(stack.prefix(root.count)) == root else { return nil }
        return EpicSavePaths.resolveCase(base: drive, parts: Array(stack.dropFirst(root.count)))
    }
}

// MARK: - Gzip

enum GOGGzip {
    /// Level 6, no time and no name, as gogdl writes it.
    static func pack(_ input: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, 6, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw GOGCloudError.invalid("Could not compress a save file.")
        }
        defer { deflateEnd(&stream) }
        return try run(&stream, input, limit: Int.max, step: { zlib.deflate(&$0, Z_FINISH) }, what: "Could not compress a save file.")
    }
    static func unpack(_ input: Data, limit: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw GOGCloudError.invalid("Could not unpack a cloud save.")
        }
        defer { inflateEnd(&stream) }
        return try run(&stream, input, limit: limit, step: { zlib.inflate(&$0, Z_NO_FLUSH) }, what: "A cloud save is damaged; nothing was changed.")
    }
    private static func run(_ stream: inout z_stream, _ input: Data, limit: Int, step: (inout z_stream) -> Int32, what: String) throws -> Data {
        var out = Data(), chunk = [UInt8](repeating: 0, count: 1 << 16)
        try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(raw.count)
            var status = Z_OK
            repeat {
                let made = chunk.withUnsafeMutableBufferPointer { buffer -> Int in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    status = step(&stream)
                    return buffer.count - Int(stream.avail_out)
                }
                guard status == Z_OK || status == Z_STREAM_END, made > 0 || status == Z_STREAM_END else { throw GOGCloudError.invalid(what) }
                out.append(chunk, count: made)
                guard out.count <= limit else { throw GOGCloudError.invalid("The cloud save is too large to sync.") }
            } while status != Z_STREAM_END
        }
        return out
    }
    static func md5(_ data: Data) -> String { Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

// MARK: - The cloud's side

struct GOGCloudFile: Equatable, Sendable {
    var name: String          // "<location>/<path>"
    var hash: String          // MD5 of the stored gzip
    var modified: Date?

    /// The hash GOG lists for a file that was deleted.
    static let deleted = "aadd86936a80ee8a369579c3926f1b3c"

    static func parse(_ data: Data) throws -> [GOGCloudFile] {
        guard let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw GOGCloudError.invalid("GOG's save service sent an unexpected answer.")
        }
        return try items.map { item in
            guard let name = item["name"] as? String, let hash = item["hash"] as? String else {
                throw GOGCloudError.invalid("GOG's save service sent an unexpected answer.")
            }
            return GOGCloudFile(name: name, hash: hash.lowercased(), modified: (item["last_modified"] as? String).flatMap(date))
        }
    }
    static func date(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        // Microseconds, or no zone at all (UTC).
        let plain = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: plain) ?? f.date(from: plain + "Z")
    }
    static func text(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.string(from: date) + "+00:00"
    }
}

protocol GOGCloudTransport: Sendable {
    /// Every object the account has for the game; none is an empty list.
    func list() async throws -> [GOGCloudFile]
    /// The stored bytes, still gzip or already unpacked by the connection, and the save's own time.
    func read(_ name: String) async throws -> (body: Data, modified: Date?)
    func write(_ name: String, gzip: Data, md5: String, modified: Date) async throws
}

struct GOGCloudHTTP: GOGCloudTransport {
    var token: String
    var userID: String
    var clientID: String
    var host = "https://cloudstorage.gog.com"
    /// GOG marks files written by its own client for a second sync unless the agent says not to, as gogdl's does.
    static let userAgent = "GOGGalaxyCommunicationService/2.0.13.27 (Windows_32bit) dont_sync_marker/true installation_source/gog"

    static func quoted(_ name: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-._~/")
        return name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
    }
    private func request(_ name: String?, method: String = "GET") throws -> URLRequest {
        guard let url = URL(string: "\(host)/v1/\(userID)/\(clientID)" + (name.map { "/" + Self.quoted($0) } ?? "")) else {
            throw GOGCloudError.invalid("A cloud save has a name Madeira cannot ask for.")
        }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        r.httpMethod = method
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue(Self.userAgent, forHTTPHeaderField: "X-Object-Meta-User-Agent")
        return r
    }
    func list() async throws -> [GOGCloudFile] {
        var r = try request(nil)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return [] }
        guard status == 200 else { throw GOGCloudError.http(status) }
        return try GOGCloudFile.parse(data)
    }
    func read(_ name: String) async throws -> (body: Data, modified: Date?) {
        let (file, response) = try await URLSession.shared.download(for: try request(name))
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw GOGCloudError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max <= Int(EpicSaveScan.maximumFileSize) else {
            throw GOGCloudError.invalid("The cloud save is too large to sync.")
        }
        return (try Data(contentsOf: file), http.value(forHTTPHeaderField: "X-Object-Meta-LocalLastModified").flatMap(GOGCloudFile.date))
    }
    func write(_ name: String, gzip: Data, md5: String, modified: Date) async throws {
        var r = try request(name, method: "PUT")
        r.setValue(GOGCloudFile.text(modified), forHTTPHeaderField: "X-Object-Meta-LocalLastModified")
        r.setValue(md5, forHTTPHeaderField: "Etag")
        r.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        let (_, response) = try await URLSession.shared.upload(for: r, from: gzip)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw GOGCloudError.http(status) }
    }
}

// MARK: - Comparing and copying

/// Both sides of one game, by the cloud's names.
struct GOGSaveView: Sendable {
    var folders: [String: URL]            // location name -> its folder on the device
    var device: [String: EpicDeviceSave]
    var cloud: [String: GOGCloudFile]
    var baseline: EpicSaveBaseline?
    var anyCase = true

    var deviceMap: [String: String] { device.mapValues(\.sha) }
    var cloudMap: [String: String] { cloud.mapValues(\.hash) }
}

enum GOGCloudSaves {
    static func scan(_ folders: [String: URL]) throws -> [String: EpicDeviceSave] {
        var out: [String: EpicDeviceSave] = [:], total: UInt64 = 0
        for (name, folder) in folders {
            for save in try EpicSaveScan.scan(folder, config: EpicSaveConfig(folder: "", include: [], exclude: [])) {
                out[name + "/" + save.path] = save
                total += save.size
            }
        }
        guard total <= EpicSaveScan.maximumTotal, out.count <= EpicSaveScan.maximumFiles else {
            throw GOGCloudError.invalid("This game's saves are too large to sync (over 2000 files or 128 MB).")
        }
        return out
    }

    /// The cloud's live files in the folders this game names. `anyCase`: names that differ only in case are one file, the newest.
    static func cloudFiles(_ all: [GOGCloudFile], folders: [String: URL], anyCase: Bool = true) -> [String: GOGCloudFile] {
        var out: [String: GOGCloudFile] = [:], spelling: [String: String] = [:]
        for file in all where file.hash != GOGCloudFile.deleted {
            guard let slash = file.name.firstIndex(of: "/"), folders[String(file.name[..<slash])] != nil,
                  file.name.index(after: slash) < file.name.endIndex else { continue }
            if anyCase {
                if let other = spelling[file.name.lowercased()].flatMap({ out[$0] }) {
                    if other.modified ?? .distantPast > file.modified ?? .distantPast { continue }
                    out[other.name] = nil
                }
                spelling[file.name.lowercased()] = file.name
            }
            out[file.name] = file
        }
        return out
    }

    /// `map` by the cloud's spelling of its names: Windows ignores case, so "Profile/1.sav" in the cloud and "profile/1.sav" here are
    /// one file. As two, an upload left the old save in the cloud beside the new one, and the next download put the old one over it.
    static func respelled<T>(_ map: [String: T], like cloud: [String: GOGCloudFile]) -> [String: T] {
        let spelling = Dictionary(cloud.keys.map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        var out: [String: T] = [:]
        for (name, value) in map {
            let own = spelling[name.lowercased()] ?? name
            if out[own] == nil || name == own { out[own] = value }
        }
        return out
    }

    /// `anyCase` (gog-cloud-spelling): the two sides' names are matched without case. false: letter for letter, as before.
    static func look(folders: [String: URL], baseline: EpicSaveBaseline?, transport: GOGCloudTransport, anyCase: Bool = true) async throws -> GOGSaveView {
        let device = try scan(folders), cloud = cloudFiles(try await transport.list(), folders: folders, anyCase: anyCase)
        guard anyCase else { return GOGSaveView(folders: folders, device: device, cloud: cloud, baseline: baseline, anyCase: false) }
        let known = baseline.map { EpicSaveBaseline(device: respelled($0.device, like: cloud), cloud: respelled($0.cloud, like: cloud), snapshot: $0.snapshot) }
        return GOGSaveView(folders: folders, device: respelled(device, like: cloud), cloud: cloud, baseline: known)
    }

    /// Whether the device's file is what the cloud holds: the pair was seen together before, or packing it gives GOG's hash.
    static func same(_ name: String, _ view: GOGSaveView) -> Bool {
        guard let save = view.device[name], let file = view.cloud[name] else { return false }
        if view.baseline?.device[name] == save.sha, view.baseline?.cloud[name] == file.hash { return true }
        guard let data = try? Data(contentsOf: save.url), let packed = try? GOGGzip.pack(data) else { return false }
        return GOGGzip.md5(packed) == file.hash
    }

    static func decide(_ view: GOGSaveView) -> EpicSaveVerdict {
        if !view.device.isEmpty, Set(view.device.keys) == Set(view.cloud.keys), view.device.keys.allSatisfy({ same($0, view) }) { return .inSync }
        return EpicSavePlanner.decide(device: view.deviceMap, cloud: view.cloudMap, baseline: view.baseline)
    }

    static func baseline(_ view: GOGSaveView) -> EpicSaveBaseline {
        EpicSaveBaseline(device: view.deviceMap, cloud: view.cloudMap, snapshot: nil)
    }

    /// A cloud object as the save it is. The connection may have undone Content-Encoding already: only bytes whose MD5 is the listed
    /// hash are still the gzip (a save can be a gzip file itself).
    static func fetch(_ file: GOGCloudFile, _ transport: GOGCloudTransport) async throws -> (data: Data, modified: Date?) {
        let got = try await transport.read(file.name)
        let limit = Int(EpicSaveScan.maximumFileSize)
        guard GOGGzip.md5(got.body) == file.hash else { return (got.body, got.modified ?? file.modified) }
        return (try GOGGzip.unpack(got.body, limit: limit), got.modified ?? file.modified)
    }

    /// Where a cloud name goes on the device: inside its location's folder, through no symbolic link.
    static func target(_ name: String, _ folders: [String: URL]) throws -> URL {
        guard let slash = name.firstIndex(of: "/"), let folder = folders[String(name[..<slash])],
              let parts = EpicManifest.components(String(name[name.index(after: slash)...])) else {
            throw GOGCloudError.invalid("A cloud save has an invalid file path; nothing was changed.")
        }
        var url = folder
        for part in parts {
            url = EpicSavePaths.resolveCase(base: url, parts: [part])
            if (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
                throw GOGCloudError.invalid("A cloud save path contains a symbolic link; nothing was changed.")
            }
        }
        return url
    }

    private static func keep(_ data: Data, _ name: String, in backup: URL) throws {
        guard let parts = EpicManifest.components(name) else { throw GOGCloudError.invalid("A cloud save has an invalid file path; nothing was changed.") }
        let url = parts.reduce(backup) { $0.appendingPathComponent($1) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// The cloud's files that differ, written over the device's. All are fetched and checked first; a replaced file goes to `backup`.
    static func download(_ view: GOGSaveView, backup: URL, transport: GOGCloudTransport,
                         validate: @MainActor () throws -> Void = {}) async throws -> (files: Int, backedUp: Int) {
        var ready: [(name: String, url: URL, data: Data, modified: Date?)] = [], total = 0
        for name in view.cloud.keys.sorted() where !same(name, view) {
            let url = try target(name, view.folders), got = try await fetch(view.cloud[name]!, transport)
            total += got.data.count
            guard total <= Int(EpicSaveScan.maximumTotal) else { throw GOGCloudError.invalid("The cloud save is too large to sync.") }
            ready.append((name, url, got.data, got.modified))
        }
        try await validate()
        var backedUp = 0
        for item in ready {
            try FileManager.default.createDirectory(at: item.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: item.url.path) {
                let old = try Data(contentsOf: item.url)
                if old == item.data { continue }
                try keep(old, item.name, in: backup)
                backedUp += 1
            }
            try item.data.write(to: item.url, options: .atomic)
            if let date = item.modified { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: item.url.path) }
        }
        return (ready.count, backedUp)
    }

    /// The device's files that differ, sent over the cloud's. The cloud's version of each is copied to `backup` first; if that
    /// fails, nothing is sent. Returns how many were sent and what the cloud lists afterwards.
    static func upload(_ view: GOGSaveView, backup: URL, transport: GOGCloudTransport,
                       validate: @MainActor () throws -> Void = {}) async throws -> (files: Int, backedUp: Int, cloud: [String: GOGCloudFile]) {
        guard !view.device.isEmpty else { throw GOGCloudError.invalid("There are no saves to upload.") }
        let names = view.device.keys.sorted().filter { !same($0, view) }
        var packed: [(name: String, gzip: Data, md5: String, modified: Date)] = []
        for name in names {
            let save = view.device[name]!, data = try Data(contentsOf: save.url)
            guard EpicSaveScan.hex(EpicCodec.sha1(data)) == save.sha else {
                throw GOGCloudError.invalid("A save file changed while it was being read. Try again when the game is not writing.")
            }
            let gzip = try GOGGzip.pack(data)
            packed.append((name, gzip, GOGGzip.md5(gzip), save.modified))
        }
        var backedUp = 0
        for name in names {
            guard let file = view.cloud[name] else { continue }
            try keep(try await fetch(file, transport).data, name, in: backup)
            backedUp += 1
        }
        for item in packed {
            try await validate()
            try await transport.write(item.name, gzip: item.gzip, md5: item.md5, modified: item.modified)
        }
        let after = cloudFiles(try await transport.list(), folders: view.folders, anyCase: view.anyCase)
        guard names.allSatisfy({ after[$0] != nil }) else { throw GOGCloudError.invalid("GOG did not list every uploaded save. Sync again to check.") }
        return (names.count, backedUp, after)
    }
}
