// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. Changes copyright 2026 Madeira contributors.
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// Taken from https://github.com/tylerkaska112/Porthole (commit 99ec315, app/Sources/Amazon/AmazonLibrary.swift and
// AmazonInstaller.swift) by way of BCD by thebcd69 (https://github.com/thebcd69/bcd-games), both GPL-3.0-or-later. Modified
// for Madeira, December 2026: big files arrive in pieces and continue where they stopped; an update is complete and checked
// before the first installed file changes, and files the new build no longer has are removed; one spelling for every folder;
// two files with the same content no longer share a partial file; the update check. See THIRD-PARTY-NOTICES.md.
//
// Amazon's distribution service (JSON over HTTPS, an access token in a header): the account's entitlements, the live build
// ids and where a build's files are. And the work of one install, off the main actor: the signed manifest read and checked,
// every file fetched and checked against the manifest's SHA-256, and the program the game's own fuel.json names. The files are
// the ones Amazon serves this account, unchanged. Nothing here logs a token or a download address (they carry credentials);
// only counts, sizes and states.

import CryptoKit
import Foundation

struct AmazonGame: Codable, Identifiable, Hashable, Sendable {
    /// The product id ("amzn1.adg.product...").
    let id: String
    /// The entitlement id: what the download service wants when a game is installed.
    let entitlementID: String
    let title: String
    let artURL: String?

    /// https only: the address comes from Amazon's answer.
    var cover: URL? { artURL.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil } }
}

enum AmazonError: LocalizedError, Equatable {
    case invalid(String)
    var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
}

struct AmazonDownloadProgress: Equatable, Sendable {
    enum Phase: String, Sendable { case preparing, verifying, downloading, finishing }
    var phase: Phase = .preparing
    /// Verifying: file bytes to check and checked. Downloading: the build's bytes and those already here.
    var totalBytes: UInt64 = 0
    var doneBytes: UInt64 = 0
    var bytesPerSecond: Double = 0
    var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
}

/// The distribution service's calls.
enum AmazonAPI {
    private static let entitlements = URL(string: "https://gaming.amazon.com/api/distribution/entitlements")!
    private static let distribution = URL(string: "https://gaming.amazon.com/api/distribution/v2/public")!
    private static let targetPrefix = "com.amazon.animusdistributionservice."

    private static func call(_ url: URL, target: String, token: String, body: [String: Any]) async throws -> (json: [String: Any], status: Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(targetPrefix + target, forHTTPHeaderField: "X-Amz-Target")
        request.setValue(token, forHTTPHeaderField: "x-amzn-token")
        request.setValue("com.amazon.agslauncher.win/3.0.9202.1", forHTTPHeaderField: "UserAgent")
        request.setValue(AmazonAuth.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("amz-1.0", forHTTPHeaderField: "Content-Encoding")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 30
        let (data, response) = try await AmazonNetwork.data(for: request)
        return ((try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:], response.statusCode)
    }

    /// All entitlements, page by page.
    static func entitlementPages(token: String, serial: String) async throws -> [[String: Any]] {
        let hardware = SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02X", $0) }.joined()
        var all: [[String: Any]] = [], next: String?
        for _ in 0..<200 {
            let (json, status) = try await call(entitlements, target: "entitlement.AnimusEntitlementsService.GetEntitlements", token: token, body: [
                "Operation": "GetEntitlements", "clientId": "Sonic", "syncPoint": NSNull(), "nextToken": next.map { $0 as Any } ?? NSNull(), "maxResults": 50,
                "productIdFilter": NSNull(), "keyId": "d5dc8b8b-86c8-4fc4-ae93-18c0def5314d", "hardwareHash": hardware,
            ])
            guard status == 200, let page = json["entitlements"] as? [[String: Any]] else {
                throw AmazonError.invalid("Amazon did not list your games (answer \(status)). Try again later.")
            }
            all.append(contentsOf: page)
            guard let more = json["nextToken"] as? String, !more.isEmpty, more != next else { return all }
            next = more
        }
        return all
    }

    /// Where a game's files are: the build id and the address the manifest and files hang off.
    static func download(entitlementID: String, token: String) async throws -> (version: String, base: URL) {
        let (json, status) = try await call(distribution, target: "external.AnimusDistributionService.GetGameDownload", token: token,
                                            body: ["entitlementId": entitlementID, "Operation": "GetGameDownload"])
        guard status == 200, let version = json["versionId"] as? String, let link = (json["downloadUrl"] as? String).flatMap(URL.init(string:)),
              link.scheme == "https" else {
            throw AmazonError.invalid("Amazon did not give a download for this game (answer \(status)).")
        }
        return (version, link)
    }

    /// The newest build id of each product Amazon knows one for.
    static func liveVersions(_ productIDs: [String], token: String) async throws -> [String: String] {
        let (json, status) = try await call(distribution, target: "external.AnimusDistributionService.GetLiveVersionIds", token: token,
                                            body: ["adgProductIds": productIDs, "Operation": "GetLiveVersions"])
        guard status == 200 else { throw AmazonError.invalid("Amazon did not answer the update check (answer \(status)).") }
        return (json["adgProductIdToVersionIdMap"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
    }

    /// The games among the entitlements, by title: an account also holds in-game items ("Twitch:FuelEntitlement"),
    /// which have nothing to download. A product line Madeira does not know is kept rather than hidden.
    static func games(from entitlements: [[String: Any]]) -> (games: [AmazonGame], summary: String) {
        var byProduct: [String: AmazonGame] = [:], lines: [String: Int] = [:]
        for entitlement in entitlements {
            guard let product = entitlement["product"] as? [String: Any], let id = product["id"] as? String, !id.isEmpty,
                  let entitlementID = entitlement["id"] as? String,
                  let title = (product["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { continue }
            let line = (product["productLine"] as? String) ?? ""
            lines[line, default: 0] += 1
            guard !line.lowercased().hasSuffix("fuelentitlement"), byProduct[id] == nil else { continue }
            let detail = product["productDetail"] as? [String: Any]
            let details = detail?["details"] as? [String: Any]
            func text(_ dict: [String: Any]?, _ key: String) -> String? { (dict?[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            // The icon is the box art; the backgrounds are wide pictures.
            let art = text(detail, "iconUrl") ?? text(details, "backgroundUrl2") ?? text(details, "backgroundUrl1") ?? text(details, "logoUrl")
            byProduct[id] = AmazonGame(id: id, entitlementID: entitlementID, title: title, artURL: art)
        }
        let summary = lines.sorted { $0.key < $1.key }.map { "\($0.key.isEmpty ? "-" : $0.key)=\($0.value)" }.joined(separator: " ")
        let games = byProduct.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return (games, "entitlements=\(entitlements.count) games=\(games.count) lines: \(summary)")
    }
}

// MARK: - One install

/// An installed Amazon game, as recorded by Madeira.
struct AmazonInstalledGame: Codable, Equatable, Sendable {
    var productID: String
    var title: String
    /// Relative to drive_c, forward slashes: "Amazon/Some_Game_1a2b3c".
    var folder: String
    /// The program, relative to `folder`, forward slashes, and its arguments, from the game's own fuel.json.
    var launchExe: String
    var arguments: String
    /// The folder the program starts in (a C:\ path): the game's own, or the one fuel.json names.
    var workingWindowsPath: String
    /// Amazon's build id, so a newer build can be told apart later.
    var version: String
    var installBytes: Int64

    var programPath: String { folder + "/" + launchExe }
}

/// The address a build's files hang off. It can carry a signature that runs out, so it can be asked for again.
actor AmazonSource {
    private var base: URL
    private var generation = 0
    private let renewal: @Sendable () async throws -> URL
    init(base: URL, renewal: @escaping @Sendable () async throws -> URL) { self.base = base; self.renewal = renewal }

    /// Asks Amazon for a fresh address, unless another download already did since `seen`.
    func renew(after seen: Int) async throws {
        guard seen == generation else { return }
        let fresh = try await renewal()
        guard seen == generation else { return }
        base = fresh
        generation += 1
    }

    func address(_ name: String) throws -> (url: URL, generation: Int) {
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw AmazonError.invalid("Amazon gave a download address Madeira cannot read.") }
        c.path = (c.path.hasSuffix("/") ? c.path : c.path + "/") + name
        guard let url = c.url else { throw AmazonError.invalid("Amazon gave a download address Madeira cannot read.") }
        return (url, generation)
    }
}

/// Counts bytes from many downloads at once and reports at most four times a second.
final class AmazonMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let report: @Sendable (AmazonDownloadProgress) -> Void
    private let start = Date()
    private var state: AmazonDownloadProgress
    private var fetched: UInt64 = 0
    private var last = Date.distantPast

    init(_ phase: AmazonDownloadProgress.Phase, total: UInt64, done: UInt64 = 0, report: @escaping @Sendable (AmazonDownloadProgress) -> Void) {
        state = AmazonDownloadProgress(phase: phase, totalBytes: total, doneBytes: min(done, total))
        self.report = report
        report(state)
    }

    /// `had`: bytes an earlier try left, which count as done but not towards the speed.
    func add(_ bytes: UInt64, had: Bool = false) {
        lock.lock()
        state.doneBytes = min(state.totalBytes, state.doneBytes + bytes)
        if !had { fetched += bytes }
        let now = Date()
        var due: AmazonDownloadProgress?
        if now.timeIntervalSince(last) >= 0.25 || state.doneBytes == state.totalBytes {
            last = now
            if state.phase == .downloading { state.bytesPerSecond = Double(fetched) / max(0.5, now.timeIntervalSince(start)) }
            due = state
        }
        lock.unlock()
        if let due { report(due) }
    }

    /// A file that failed its check is fetched again.
    func take(_ bytes: UInt64) {
        lock.lock(); state.doneBytes -= min(state.doneBytes, bytes); lock.unlock()
    }
}

/// File work and network of one install, off the main actor.
enum AmazonInstall {
    static let installRoot = "Amazon"
    /// Partial files, inside the game's folder: the same volume, so a finished file only needs a rename.
    static let staging = ".madeira-download"
    /// A file this big arrives in pieces, so a pause does not lose what it already has.
    static let pieceBytes: UInt64 = 16 * 1024 * 1024

    struct Result: Sendable {
        var game: AmazonInstalledGame
        /// Every file of the build, relative to the game's folder (an update removes the ones a new build drops).
        var files: [String]
        var fetched: Int
        var kept: Int
        var removed: Int
    }

    /// The folder a game goes in: the title's plain letters, plus a few characters of the product id so two games never share one.
    static func folderName(id: String, title: String) -> String {
        let letters = title.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "_" }.joined()
        let squeezed = letters.split(separator: "_", omittingEmptySubsequences: true).joined(separator: "_")
        return (squeezed.isEmpty ? "game" : String(squeezed.prefix(40))) + "_" + tag(id)
    }
    static func tag(_ id: String) -> String { SHA256.hash(data: Data(id.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined() }

    /// A path from the manifest ("Bin\\game.exe") as a relative path with "/", or nil if it could leave the game's folder.
    static func safeRelativePath(_ raw: String) -> String? {
        let parts = raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, !raw.hasPrefix("/"), !raw.hasPrefix("\\"), !raw.contains(":"), !raw.unicodeScalars.contains(where: { $0.value < 32 }),
              !parts.contains(where: { $0 == "." || $0 == ".." || $0.utf8.count > 255 }), parts[0].lowercased() != staging else { return nil }
        return parts.joined(separator: "/")
    }

    /// Windows does not tell "Bin" from "bin", this device's storage does: the first spelling of a folder is used for all its files.
    struct Spelling {
        private var known: [String: String] = [:]
        mutating func path(_ relative: String) -> String {
            var key = "", out: [String] = []
            for part in relative.split(separator: "/").map(String.init) {
                key += "/" + part.lowercased()
                let spelled = known[key] ?? part
                known[key] = spelled
                out.append(spelled)
            }
            return out.joined(separator: "/")
        }
    }

    private struct Job: Sendable { let index: Int; let file: AmazonManifestFile; let path: String; var bytes: UInt64 { UInt64(file.size) } }

    /// Installs, updates or repairs `game` in `drive`/`folder`. `session` gives a valid access token. For a game that is
    /// already `installed`, every changed file is fetched and checked first and only then moved in.
    static func run(_ game: AmazonGame, folder: String, drive: URL, installed: Bool, previousFiles: [String],
                    session: @escaping @Sendable () async throws -> String,
                    progress: @escaping @Sendable (AmazonDownloadProgress) -> Void) async throws -> Result {
        progress(AmazonDownloadProgress())
        let entitlement = game.entitlementID
        let (version, base) = try await AmazonAPI.download(entitlementID: entitlement, token: try await session())
        let source = AmazonSource(base: base) { try await AmazonAPI.download(entitlementID: entitlement, token: try await session()).base }
        let (manifestFile, _) = try await get("manifest.proto", range: nil, source: source)
        defer { try? FileManager.default.removeItem(at: manifestFile) }
        let manifest = try AmazonManifest.parse(try Data(contentsOf: manifestFile))

        // Which files, where.
        let fm = FileManager.default
        let root = drive.appendingPathComponent(folder, isDirectory: true)
        let parts = root.appendingPathComponent(staging, isDirectory: true)
        var spelling = Spelling(), seen = Set<String>(), jobs: [Job] = []
        for file in manifest.files {
            guard let safe = safeRelativePath(file.path) else { throw AmazonError.invalid("Amazon's file list holds an unsafe path, so nothing was installed.") }
            guard file.hashAlgorithm == "sha256", file.hash.count == 32 else { throw AmazonError.invalid("This game's files use a checksum this version of Madeira does not know.") }
            guard seen.insert(safe.lowercased()).inserted else { continue }
            jobs.append(Job(index: jobs.count, file: file, path: spelling.path(safe)))
        }
        try fm.createDirectory(at: parts, withIntermediateDirectories: true)
        for directory in manifest.directories {
            if let safe = safeRelativePath(directory) { try? fm.createDirectory(at: root.appendingPathComponent(spelling.path(safe)), withIntermediateDirectories: true) }
        }

        // Files already in place (an earlier try, or the same in the new build) are kept when their hash matches.
        let total = jobs.reduce(UInt64(0)) { $0 + $1.bytes }
        let check = AmazonMeter(.verifying, total: total, report: progress)
        var todo: [Job] = [], have: UInt64 = 0
        for job in jobs {
            try Task.checkCancellation()
            if try matches(root.appendingPathComponent(job.path), job.file, meter: check) { have += job.bytes } else { todo.append(job) }
        }
        let needed = todo.reduce(UInt64(0)) { $0 + $1.bytes - min($1.bytes, max(size(of: part($1, in: parts)) ?? 0, size(of: ready($1, in: parts)) ?? 0)) }
        if let free = freeSpace(at: root), UInt64(max(0, free)) < needed + 256 * 1024 * 1024 {
            throw AmazonError.invalid("Not enough free space: this game needs about \(ByteCountFormatter.string(fromByteCount: Int64(clamping: needed), countStyle: .file)) more.")
        }
        AmazonLog.event("[amazon] build \(version.prefix(12)): files=\(jobs.count) to fetch=\(todo.count) MB=\(total / 1_048_576) already here MB=\(have / 1_048_576)")

        // Big files one after another, each in pieces; the small ones several together.
        let meter = AmazonMeter(.downloading, total: total, done: have, report: progress)
        for job in todo where job.bytes >= 2 * pieceBytes {
            try await fetch(job, root: root, parts: parts, direct: !installed, source: source, meter: meter)
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = todo.filter { $0.bytes < 2 * pieceBytes }.makeIterator()
            func add() {
                guard let job = next.next() else { return }
                group.addTask { try await fetch(job, root: root, parts: parts, direct: !installed, source: source, meter: meter) }
            }
            for _ in 0..<8 { add() }
            while try await group.next() != nil { add() }
        }
        try Task.checkCancellation()
        progress(AmazonDownloadProgress(phase: .finishing, totalBytes: total, doneBytes: total))

        // Everything is here and checked: the old build's leftovers go, then an update's files move in.
        var removed = 0
        let current = Set(jobs.map(\.path)), arriving = Set(todo.map { $0.path.lowercased() })
        for old in previousFiles where !current.contains(old) && safeRelativePath(old) == old {
            // The same file under another spelling only goes when its new spelling is about to move in.
            if seen.contains(old.lowercased()) && !arriving.contains(old.lowercased()) { continue }
            if (try? fm.removeItem(at: root.appendingPathComponent(old))) != nil { removed += 1 }
        }
        if installed { for job in todo { try place(ready(job, in: parts), at: root.appendingPathComponent(job.path)) } }
        let record = try finish(id: game.id, title: game.title, folder: folder, root: root, version: version, installBytes: Int64(clamping: total))
        try? fm.removeItem(at: parts)
        return Result(game: record, files: jobs.map(\.path), fetched: todo.count, kept: jobs.count - todo.count, removed: removed)
    }

    // MARK: One file

    private static func part(_ job: Job, in parts: URL) -> URL { parts.appendingPathComponent("\(job.file.hashHex)-\(job.index).part") }
    private static func ready(_ job: Job, in parts: URL) -> URL { parts.appendingPathComponent("\(job.file.hashHex)-\(job.index).ready") }

    private static func place(_ file: URL, at target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: file, to: target)
    }

    /// Fetches one file, checks it against the manifest's hash, and puts it in place (`direct`) or keeps it ready for the end.
    private static func fetch(_ job: Job, root: URL, parts: URL, direct: Bool, source: AmazonSource, meter: AmazonMeter) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let part = part(job, in: parts), ready = ready(job, in: parts), total = job.bytes
        if !direct, try matches(ready, job.file) { meter.add(total, had: true); return }
        for attempt in 1...2 {
            if let have = size(of: part), have > 0, have <= total { meter.add(have, had: true) }
            else { fm.createFile(atPath: part.path, contents: nil) }
            if total >= 2 * pieceBytes { try await pieces(job, part: part, source: source, meter: meter) }
            else if size(of: part) != total {
                if let old = size(of: part), old > 0 { meter.take(old) }
                let (file, _) = try await get("files/" + job.file.hashHex, range: nil, source: source)
                try? fm.removeItem(at: part)
                try fm.moveItem(at: file, to: part)
                meter.add(min(size(of: part) ?? 0, total))
            }
            if try matches(part, job.file) { break }
            let bad = min(size(of: part) ?? 0, total)
            try? fm.removeItem(at: part)
            meter.take(bad)
            if attempt == 2 {
                let name = job.path.split(separator: "/").last.map(String.init) ?? "A game file"
                throw AmazonError.invalid("\(name) failed Amazon's checksum twice. Try again (finished files are kept).")
            }
            AmazonLog.event("[amazon] a file failed its checksum; fetching it again")
        }
        try place(part, at: direct ? root.appendingPathComponent(job.path) : ready)
    }

    /// The rest of a big file, a few pieces at a time, written in order: whatever `part` holds is always the file's start.
    private static func pieces(_ job: Job, part: URL, source: AmazonSource, meter: AmazonMeter) async throws {
        let name = "files/" + job.file.hashHex, total = job.bytes
        var together = 1   // the first piece alone: a server that ignores ranges sends the whole file
        while true {
            try Task.checkCancellation()
            let have = size(of: part) ?? 0
            guard have < total else { return }
            var ranges: [Range<UInt64>] = [], at = have
            while at < total, ranges.count < together { ranges.append(at..<min(total, at + pieceBytes)); at += pieceBytes }
            let whole = try await withThrowingTaskGroup(of: (Int, URL, Bool).self) { group in
                for (index, range) in ranges.enumerated() {
                    group.addTask {
                        let (file, whole) = try await get(name, range: range, source: source)
                        return (index, file, whole)
                    }
                }
                // Each piece is saved as soon as the ones before it are, so a pause or a lost connection costs only what is under way.
                var early = [Int: (URL, Bool)](), next = 0, sentWhole = false, problem: Error?
                do {
                    while !sentWhole, let (index, file, whole) = try await group.next() {
                        early[index] = (file, whole)
                        while !sentWhole, let (file, whole) = early[next] {
                            if whole {
                                meter.take(size(of: part) ?? 0)
                                try? FileManager.default.removeItem(at: part)
                                try FileManager.default.moveItem(at: file, to: part)
                                meter.add(min(size(of: part) ?? 0, total))
                                sentWhole = true
                            } else {
                                guard size(of: file) == UInt64(ranges[next].count) else { throw AmazonAuthError.network }
                                try append(file, to: part)
                                meter.add(UInt64(ranges[next].count))
                                try? FileManager.default.removeItem(at: file)
                            }
                            early[next] = nil; next += 1
                        }
                    }
                } catch { problem = error }
                // Pieces nobody waits for any more leave no temporary files behind.
                group.cancelAll()
                while let rest = await group.nextResult() { if case .success((_, let file, _)) = rest { try? FileManager.default.removeItem(at: file) } }
                for (file, _) in early.values { try? FileManager.default.removeItem(at: file) }
                if let problem { throw problem }
                return sentWhole
            }
            if whole { return }
            together = 4
        }
    }

    /// One answer in a temporary file; true when the server sent the whole file instead of the range. An address that has run
    /// out of time answers 403: Amazon is asked for a fresh one. A connection that drops is tried again a few times.
    private static func get(_ name: String, range: Range<UInt64>?, source: AmazonSource) async throws -> (URL, Bool) {
        var renewals = 0, tries = 0
        while true {
            try Task.checkCancellation()
            let (url, generation) = try await source.address(name)
            var request = URLRequest(url: url)
            request.timeoutInterval = 60
            if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range") }
            var status = 0
            do {
                let (file, response) = try await AmazonNetwork.file(for: request)
                status = response.statusCode
                if status == 200 || (status == 206 && range != nil) { return (file, status == 200 && range != nil) }
                try? FileManager.default.removeItem(at: file)
            } catch AmazonAuthError.network { status = 0 }
            if status == 403, renewals < 2 { renewals += 1; try await source.renew(after: generation); continue }
            if status == 0 || status == 429 || status >= 500, tries < 3 {
                tries += 1
                try await Task.sleep(nanoseconds: retryDelay << UInt64(tries - 1))
                continue
            }
            if status == 0 { throw AmazonAuthError.network }
            throw AmazonError.invalid("Amazon's download server answered \(status). Try again later (finished files are kept).")
        }
    }
    private static let retryDelay: UInt64 = 1_000_000_000

    // MARK: Helpers

    static func size(of url: URL) -> UInt64? { (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value }

    static func freeSpace(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else { return nil }
        let important = values.volumeAvailableCapacityForImportantUsage, plain = values.volumeAvailableCapacity.map(Int64.init)
        if important == nil && plain == nil { return nil }
        return max(important ?? 0, plain ?? 0)
    }

    /// `body` for each block of a file, each read drained in its own autorelease pool: a repair reads the whole game.
    private static func blocks(of file: URL, _ body: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let block = try handle.read(upToCount: 4 * 1024 * 1024), !block.isEmpty else { return false }
            try body(block)
            return true
        }) { try Task.checkCancellation() }
    }

    /// Whether `url` is exactly the manifest's file. `meter` counts the file's bytes either way.
    static func matches(_ url: URL, _ file: AmazonManifestFile, meter: AmazonMeter? = nil) throws -> Bool {
        guard size(of: url) == UInt64(file.size) else { meter?.add(UInt64(file.size)); return false }
        var hash = SHA256()
        try blocks(of: url) { hash.update(data: $0); meter?.add(UInt64($0.count)) }
        return Data(hash.finalize()) == file.hash
    }

    private static func append(_ file: URL, to part: URL) throws {
        let out = try FileHandle(forWritingTo: part)
        defer { try? out.close() }
        try out.seekToEnd()
        try blocks(of: file) { try out.write(contentsOf: $0) }
    }

    /// The path with each part spelled as it is on disk (matched ignoring case), or nil when some part is not there.
    static func resolveCase(root: URL, _ relative: String) -> String? {
        var current = root, result: [String] = []
        for part in relative.split(separator: "/").map(String.init) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: current.path)) ?? []
            guard let match = names.first(where: { $0 == part }) ?? names.first(where: { $0.lowercased() == part.lowercased() }) else { return nil }
            result.append(match)
            current.appendPathComponent(match)
        }
        return result.joined(separator: "/")
    }

    /// Reads the game's fuel.json for the program that starts it.
    static func finish(id: String, title: String, folder: String, root: URL, version: String, installBytes: Int64) throws -> AmazonInstalledGame {
        let windowsRoot = "C:\\" + folder.replacingOccurrences(of: "/", with: "\\")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var command: String?, arguments: [String] = [], sub: String?
        if let name = names.first(where: { $0.lowercased() == "fuel.json" }), let data = try? Data(contentsOf: root.appendingPathComponent(name)),
           let launch = AmazonLaunch.parse(data) {
            command = launch.command.replacingOccurrences(of: "/", with: "\\")
            if let named = command, named.hasPrefix(".\\") { command = String(named.dropFirst(2)) }
            arguments = launch.arguments; sub = launch.workingSubdirectory
        } else {
            let programs = names.filter { $0.lowercased().hasSuffix(".exe") && !$0.lowercased().hasPrefix("unins") }
            if programs.count == 1 { command = programs[0] }
            AmazonLog.event("[amazon] no readable fuel.json; programs in the folder=\(programs.count)")
        }
        guard let command, let safe = safeRelativePath(command) else {
            throw AmazonError.invalid("The game is downloaded, but Madeira could not tell which program starts it. Use Add a Game and choose its .exe in \(windowsRoot).")
        }
        guard let program = resolveCase(root: root, safe) else {
            throw AmazonError.invalid("The game is downloaded, but the program it names (\(safe)) is not in it.")
        }
        var working = windowsRoot
        if let sub, let safe = safeRelativePath(sub), let real = resolveCase(root: root, safe) { working += "\\" + real.replacingOccurrences(of: "/", with: "\\") }
        return AmazonInstalledGame(productID: id, title: title, folder: folder, launchExe: program,
                                   arguments: arguments.map { $0.contains(" ") && !$0.contains("\"") ? "\"\($0)\"" : $0 }.joined(separator: " "),
                                   workingWindowsPath: working, version: version, installBytes: installBytes)
    }
}
