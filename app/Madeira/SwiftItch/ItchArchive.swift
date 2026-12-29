// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import zlib

// Unpacking an itch.io download (docs/ITCH.md). Most itch.io games are a .zip of the
// game's folder, often several GB, so the archive is read from its file a piece at a
// time, never whole: the central directory (ZIP64 too), then each entry stored or
// deflated, its CRC-32 checked. Entries land in a staging folder that replaces the
// install folder only when every entry is in. Names that leave the folder, absolute
// names, encrypted entries, symbolic links and two names Windows would see as one
// (Wine's drive_c is case-insensitive) stop the unpack.

enum ItchArchiveError: LocalizedError {
    case notZip
    case damaged(String)
    case unsupported(String)
    case unsafeName(String)

    var errorDescription: String? {
        switch self {
        case .notZip: return "This download is not a .zip archive."
        case .damaged(let what): return "The downloaded archive is damaged (\(what)). Download it again."
        case .unsupported(let what): return "Madeira cannot unpack this archive yet (\(what))."
        case .unsafeName(let name): return "The archive has a file Madeira will not unpack (\(name))."
        }
    }

    var reason: String {
        switch self {
        case .notZip: return "not-zip"
        case .damaged(let what): return "damaged-" + what
        case .unsupported(let what): return "unsupported-" + what
        case .unsafeName: return "unsafe-name"
        }
    }
}

enum ItchArchive {
    struct Entry: Equatable {
        var name: String          // "/" separators, no trailing "/"
        var directory: Bool
        var method: Int
        var crc: UInt32
        var compressed: UInt64
        var size: UInt64
        var localOffset: UInt64
    }

    /// Whether a file starts like a zip archive.
    static func isZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data([0x50, 0x4b, 0x03, 0x04])
    }

    private static func read(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else { throw ItchArchiveError.damaged("short-read") }
        return data
    }

    private static func u16(_ d: Data, _ p: Int) -> UInt64 { UInt64(d[d.startIndex + p]) | UInt64(d[d.startIndex + p + 1]) << 8 }
    private static func u32(_ d: Data, _ p: Int) -> UInt64 { u16(d, p) | u16(d, p + 2) << 16 }
    private static func u64(_ d: Data, _ p: Int) -> UInt64 { u32(d, p) | u32(d, p + 4) << 32 }

    /// A name made safe to join under the install folder, or nil.
    static func safeName(_ raw: String) -> String? {
        let name = raw.replacingOccurrences(of: "\\", with: "/")
        guard !name.hasPrefix("/"), !name.contains(":"), !name.contains("\u{0}") else { return nil }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let trimmed = parts.last == "" ? Array(parts.dropLast()) : parts
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return trimmed.joined(separator: "/")
    }

    /// The archive's entries, from its central directory.
    static func entries(_ url: URL) throws -> [Entry] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        guard length >= 22 else { throw ItchArchiveError.notZip }
        let tailSize = Int(min(length, 65_557))
        let tail = try read(handle, at: length - UInt64(tailSize), count: tailSize)
        guard let eocd = stride(from: tailSize - 22, through: 0, by: -1).first(where: { u32(tail, $0) == 0x06054b50 }) else {
            throw ItchArchiveError.notZip
        }
        guard u16(tail, eocd + 4) == 0, u16(tail, eocd + 6) == 0 else { throw ItchArchiveError.unsupported("split archive") }
        var count = u16(tail, eocd + 10), directorySize = u32(tail, eocd + 12), directoryOffset = u32(tail, eocd + 16)
        // ZIP64: the locator sits right before the end record and points at the ZIP64 end record.
        let eocdOffset = length - UInt64(tailSize) + UInt64(eocd)
        if count == 0xffff || directorySize == 0xffff_ffff || directoryOffset == 0xffff_ffff, eocdOffset >= 20 {
            let locator = try read(handle, at: eocdOffset - 20, count: 20)
            guard u32(locator, 0) == 0x07064b50 else { throw ItchArchiveError.damaged("zip64-locator") }
            let record = try read(handle, at: u64(locator, 8), count: 56)
            guard u32(record, 0) == 0x06064b50 else { throw ItchArchiveError.damaged("zip64-end") }
            count = u64(record, 32); directorySize = u64(record, 40); directoryOffset = u64(record, 48)
        }
        guard count <= 1_000_000, directorySize <= 512 << 20, directorySize <= length, directoryOffset <= length - directorySize else {
            throw ItchArchiveError.damaged("directory")
        }
        let directory = try read(handle, at: directoryOffset, count: Int(directorySize))
        var cursor = 0
        var entries: [Entry] = []
        var seen = Set<String>()
        for _ in 0..<count {
            guard cursor + 46 <= directory.count, u32(directory, cursor) == 0x02014b50 else { throw ItchArchiveError.damaged("entry") }
            let flags = u16(directory, cursor + 8), method = Int(u16(directory, cursor + 10))
            let crc = UInt32(u32(directory, cursor + 16))
            var compressed = u32(directory, cursor + 20), size = u32(directory, cursor + 24)
            let nameLength = Int(u16(directory, cursor + 28)), extraLength = Int(u16(directory, cursor + 30))
            let commentLength = Int(u16(directory, cursor + 32))
            let madeBy = u16(directory, cursor + 4) >> 8, external = u32(directory, cursor + 38)
            var local = u32(directory, cursor + 42)
            let next = cursor + 46 + nameLength + extraLength + commentLength
            guard next <= directory.count else { throw ItchArchiveError.damaged("entry") }
            let nameData = directory.subdata(in: directory.startIndex + cursor + 46 ..< directory.startIndex + cursor + 46 + nameLength)
            // Bit 11: UTF-8 names; older archivers wrote code page 437, read as Latin-1 here.
            let raw = (flags & 0x800 != 0 ? String(data: nameData, encoding: .utf8) : nil)
                ?? String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            // ZIP64 extra field: the 8-byte values, in order, for the 32-bit fields set to all ones.
            var extra = cursor + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = u16(directory, extra), length = Int(u16(directory, extra + 2))
                guard extra + 4 + length <= extraEnd else { break }
                if id == 0x0001 {
                    var p = extra + 4
                    if size == 0xffff_ffff, p + 8 <= extra + 4 + length { size = u64(directory, p); p += 8 }
                    if compressed == 0xffff_ffff, p + 8 <= extra + 4 + length { compressed = u64(directory, p); p += 8 }
                    if local == 0xffff_ffff, p + 8 <= extra + 4 + length { local = u64(directory, p); p += 8 }
                }
                extra += 4 + length
            }
            cursor = next
            guard flags & 1 == 0 else { throw ItchArchiveError.unsupported("encrypted files") }
            let directoryEntry = raw.hasSuffix("/") || raw.hasSuffix("\\")
            // Unix "made by" with a link mode: a symbolic link.
            if madeBy == 3, (external >> 16) & 0xf000 == 0xa000 { throw ItchArchiveError.unsafeName(raw) }
            guard let name = safeName(raw) else { throw ItchArchiveError.unsafeName(raw) }
            guard seen.insert(name.lowercased()).inserted else {
                if directoryEntry { continue }
                throw ItchArchiveError.unsafeName(name)
            }
            if !directoryEntry { guard method == 0 || method == 8 else { throw ItchArchiveError.unsupported("compression method \(method)") } }
            entries.append(Entry(name: name, directory: directoryEntry, method: method, crc: crc,
                                 compressed: compressed, size: size, localOffset: local))
        }
        return entries
    }

    /// Unpacks `archive` into `destination`, replacing what was there only once every
    /// entry is in. `progress` gets the bytes written so far and the total.
    @discardableResult
    static func unpack(_ archive: URL, to destination: URL, keepOld: Bool = false,
                       progress: (UInt64, UInt64) -> Void = { _, _ in }) throws -> UInt64 {
        let list = try entries(archive)
        let total = list.reduce(UInt64(0)) { $0 &+ $1.size }   // from the archive's own list: may be any number
        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent("." + destination.lastPathComponent + ".unpacking", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var done: UInt64 = 0
        do {
            for entry in list {
                try Task.checkCancellation()
                let target = staging.appendingPathComponent(entry.name, isDirectory: entry.directory)
                if entry.directory { try fm.createDirectory(at: target, withIntermediateDirectories: true); continue }
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let header = try read(handle, at: entry.localOffset, count: 30)
                guard u32(header, 0) == 0x04034b50 else { throw ItchArchiveError.damaged("local-header") }
                let start = entry.localOffset + 30 + u16(header, 26) + u16(header, 28)
                guard fm.createFile(atPath: target.path, contents: nil) else { throw ItchArchiveError.damaged("write") }
                let output = try FileHandle(forWritingTo: target)
                defer { try? output.close() }
                try handle.seek(toOffset: start)
                let crc = try copy(entry, from: handle, to: output) { written in progress(done + written, total) }
                guard crc == entry.crc else { throw ItchArchiveError.damaged("crc") }
                done += entry.size
                progress(done, total)
            }
            try ItchKeep.replace(destination, with: staging, keepOld: keepOld)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        return total
    }

    /// (game-import) One entry of `archive` into the file `target`, its CRC-32 checked. `progress` gets the bytes written.
    static func extract(_ entry: Entry, of archive: URL, to target: URL, progress: (UInt64) -> Void = { _ in }) throws {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let header = try read(handle, at: entry.localOffset, count: 30)
        guard u32(header, 0) == 0x04034b50 else { throw ItchArchiveError.damaged("local-header") }
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw ItchArchiveError.damaged("write") }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        try handle.seek(toOffset: entry.localOffset + 30 + u16(header, 26) + u16(header, 28))
        guard try copy(entry, from: handle, to: output, progress: progress) == entry.crc else { throw ItchArchiveError.damaged("crc") }
        try output.synchronize()
    }

    /// The next piece of a file. Its own autorelease pool: a file of several GB is read in one go of the task, and the
    /// pieces would all stay in memory until its end.
    private static func piece(_ input: FileHandle, _ count: Int) throws -> Data {
        #if canImport(ObjectiveC)
        return try autoreleasepool { try input.read(upToCount: count) ?? Data() }
        #else
        return try input.read(upToCount: count) ?? Data()
        #endif
    }

    /// One entry's data, stored or deflated, to `output`; returns its CRC-32.
    private static func copy(_ entry: Entry, from input: FileHandle, to output: FileHandle,
                             progress: (UInt64) -> Void) throws -> UInt32 {
        let chunk = 1 << 20
        var crc = crc32(0, nil, 0)
        var left = entry.compressed
        var written: UInt64 = 0
        if entry.method == 0 {
            guard entry.compressed == entry.size else { throw ItchArchiveError.damaged("stored-size") }
            while left > 0 {
                try Task.checkCancellation()
                let data = try piece(input, Int(min(UInt64(chunk), left)))
                guard !data.isEmpty else { throw ItchArchiveError.damaged("short-read") }
                crc = data.withUnsafeBytes { crc32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
                try output.write(contentsOf: data)
                left -= UInt64(data.count); written += UInt64(data.count)
                progress(written)
            }
            return UInt32(crc)
        }
        var stream = z_stream()
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ItchArchiveError.damaged("inflate-init")
        }
        defer { inflateEnd(&stream) }
        var out = [UInt8](repeating: 0, count: chunk)
        var finished = false
        while !finished {
            try Task.checkCancellation()
            let packed = left > 0 ? try piece(input, Int(min(UInt64(chunk), left))) : Data()
            if left > 0 && packed.isEmpty { throw ItchArchiveError.damaged("short-read") }
            left -= UInt64(packed.count)
            let before = written
            try packed.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(source.count)
                repeat {
                    let status: Int32 = out.withUnsafeMutableBytes { destination in
                        stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                        stream.avail_out = uInt(chunk)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    guard status == Z_OK || status == Z_STREAM_END || (status == Z_BUF_ERROR && stream.avail_in == 0) else {
                        throw ItchArchiveError.damaged("inflate")
                    }
                    let produced = chunk - Int(stream.avail_out)
                    if produced > 0 {
                        let piece = Data(out[0..<produced])
                        crc = piece.withUnsafeBytes { crc32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
                        try output.write(contentsOf: piece)
                        written += UInt64(produced)
                        guard written <= entry.size else { throw ItchArchiveError.damaged("size") }
                    }
                    if status == Z_STREAM_END { finished = true; break }
                    if status == Z_BUF_ERROR { break }
                } while stream.avail_out == 0 || stream.avail_in > 0
            }
            progress(written)
            // No input left and nothing more came out: the stream ends early.
            if !finished && packed.isEmpty && written == before { throw ItchArchiveError.damaged("truncated") }
        }
        guard written == entry.size else { throw ItchArchiveError.damaged("size") }
        return UInt32(crc)
    }
}

// MARK: .7z (itch_7z.c)

// A .7z unpacks the way a .zip does: the same name checks (a symbolic link stops it
// too), every file CRC-checked, into a staging folder that replaces the destination
// only when every file is in. The decoding is itch_7z.c's, a folder at a time as a
// stream, so a solid archive of several GB never sits in memory.

extension ItchArchive {
    /// Whether a file starts like a .7z archive.
    static func is7z(_ url: URL) -> Bool { i7z_is_7z(url.path) != 0 }

    private static func sevenZipError(_ code: Int32, _ reason: String) -> ItchArchiveError {
        switch Int(code) {
        case I7Z_NOT_7Z: return .damaged("not-7z")
        case I7Z_UNSUPPORTED:
            return .unsupported(reason == "encrypted" ? "a password-protected .7z" : ".7z " + reason)
        case I7Z_MEMORY: return .unsupported(".7z needs more memory than this device gives (\(reason))")
        case I7Z_IO: return .damaged("7z-read")
        default: return .damaged("7z-" + reason)
        }
    }

    /// The C reader's output, written into the staging folder.
    private final class SevenZipOutput {
        let staging: URL
        let names: [String?]
        let total: UInt64
        let progress: (UInt64, UInt64) -> Void
        var output: FileHandle?
        var done: UInt64 = 0
        var reported: UInt64 = 0
        var failure: Error?

        init(staging: URL, names: [String?], total: UInt64, progress: @escaping (UInt64, UInt64) -> Void) {
            self.staging = staging; self.names = names; self.total = total; self.progress = progress
        }

        func handle(_ event: Int32, _ item: UInt32, _ data: UnsafePointer<UInt8>?, _ length: Int) -> Int32 {
            do {
                switch Int(event) {
                case I7Z_BEGIN:
                    try Task.checkCancellation()
                    guard Int(item) < names.count, let name = names[Int(item)] else { throw ItchArchiveError.damaged("7z-item") }
                    let target = staging.appendingPathComponent(name)
                    let fm = FileManager.default
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard fm.createFile(atPath: target.path, contents: nil) else { throw ItchArchiveError.damaged("write") }
                    output = try FileHandle(forWritingTo: target)
                case I7Z_DATA:
                    guard let output, let data else { throw ItchArchiveError.damaged("7z-order") }
                    try output.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: data), count: length, deallocator: .none))
                    done += UInt64(length)
                    if done - reported >= 8 << 20 {
                        reported = done
                        progress(done, total)
                        try Task.checkCancellation()
                    }
                default:
                    try output?.close()
                    output = nil
                }
                return 0
            } catch {
                failure = error
                try? output?.close()
                output = nil
                return 1
            }
        }
    }

    private static let sevenZipSink: i7z_sink = { context, event, item, data, length in
        guard let context else { return 1 }
        return Unmanaged<SevenZipOutput>.fromOpaque(context).takeUnretainedValue().handle(event, item, data, length)
    }

    /// Unpacks the .7z `archive` into `destination`, replacing what was there only once
    /// every file is in. `progress` gets the bytes written so far and the total.
    @discardableResult
    static func unpack7z(_ archive: URL, to destination: URL, keepOld: Bool = false,
                         progress: @escaping (UInt64, UInt64) -> Void = { _, _ in }) throws -> UInt64 {
        var opened: OpaquePointer?
        let reasonSize = 64
        var reason = [CChar](repeating: 0, count: reasonSize)
        let status = i7z_open(archive.path, &opened, &reason, reasonSize)
        guard status == Int32(I7Z_OK), let z = opened else { throw sevenZipError(status, String(cString: reason)) }
        defer { i7z_close(z) }
        var names: [String?] = []
        var seen = Set<String>()
        for item in 0..<i7z_count(z) {
            let flags = Int(i7z_flags(z, item))
            let raw = String(cString: i7z_name(z, item))
            if flags & I7Z_ITEM_ANTI != 0 { names.append(nil); continue }
            if flags & I7Z_ITEM_LINK != 0 { throw ItchArchiveError.unsafeName(raw) }
            guard let name = safeName(raw) else { throw ItchArchiveError.unsafeName(raw) }
            let directory = flags & I7Z_ITEM_DIR != 0
            if !seen.insert(name.lowercased()).inserted, !directory { throw ItchArchiveError.unsafeName(name) }
            names.append(name)
        }
        let total = i7z_total(z)
        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent("." + destination.lastPathComponent + ".unpacking", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            // Folders and empty files first: they have no data in the archive.
            for (item, name) in names.enumerated() {
                guard let name else { continue }
                let flags = Int(i7z_flags(z, UInt32(item)))
                let target = staging.appendingPathComponent(name)
                if flags & I7Z_ITEM_DIR != 0 {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                } else if flags & I7Z_ITEM_STREAM == 0 {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard fm.createFile(atPath: target.path, contents: nil) else { throw ItchArchiveError.damaged("write") }
                }
            }
            let output = SevenZipOutput(staging: staging, names: names, total: total, progress: progress)
            let result = withExtendedLifetime(output) {
                i7z_extract(z, sevenZipSink, Unmanaged.passUnretained(output).toOpaque(), &reason, reasonSize)
            }
            if let failure = output.failure { throw failure }
            guard result == Int32(I7Z_OK) else { throw sevenZipError(result, String(cString: reason)) }
            progress(total, total)
            try ItchKeep.replace(destination, with: staging, keepOld: keepOld)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        return total
    }

    /// Unpacks a .zip or .7z by its contents; nil when it is neither.
    static func unpackAny(_ archive: URL, to destination: URL, keepOld: Bool = false,
                          progress: @escaping (UInt64, UInt64) -> Void = { _, _ in }) throws -> UInt64? {
        if isZip(archive) { return try unpack(archive, to: destination, keepOld: keepOld, progress: progress) }
        if is7z(archive) { return try unpack7z(archive, to: destination, keepOld: keepOld, progress: progress) }
        return nil
    }

    /// Archives inside an unpacked download: some itch.io builds are a .zip that holds
    /// the game's real archive (a .7z and a README, say). Every .zip and .7z within two
    /// levels of `folder` unpacks where it lies, its files beside it, and then goes.
    /// Returns the bytes unpacked and the bytes of the archives removed; `rar` is set
    /// when a .rar was there, which Madeira cannot unpack.
    static func unpackInner(in folder: URL, progress: @escaping (UInt64, UInt64) -> Void = { _, _ in })
        throws -> (unpacked: UInt64, removed: UInt64, rar: Bool) {
        let fm = FileManager.default
        var archives: [URL] = []
        var rar = false
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.path
        if let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in walker {
                let relative = String(url.resolvingSymlinksInPath().standardizedFileURL.path.dropFirst(base.count + 1))
                if relative.split(separator: "/").count > 2 { walker.skipDescendants(); continue }
                let ext = url.pathExtension.lowercased()
                if ext == "rar" { rar = true }
                guard ext == "7z" || ext == "zip" else { continue }
                if isZip(url) || is7z(url) { archives.append(url) }
            }
        }
        var unpacked: UInt64 = 0, removed: UInt64 = 0
        for archive in archives {
            try Task.checkCancellation()
            let parent = archive.deletingLastPathComponent()
            let inner = parent.appendingPathComponent(".madeira-inner", isDirectory: true)
            try? fm.removeItem(at: inner)
            guard let bytes = try unpackAny(archive, to: inner, progress: progress) else { continue }
            do {
                // The archive's files join its folder; one already there is replaced.
                let existing = Dictionary(((try? fm.contentsOfDirectory(atPath: parent.path)) ?? []).map { ($0.lowercased(), $0) },
                                          uniquingKeysWith: { first, _ in first })
                for name in try fm.contentsOfDirectory(atPath: inner.path) {
                    if let old = existing[name.lowercased()], old != inner.lastPathComponent {
                        try fm.removeItem(at: parent.appendingPathComponent(old))
                    }
                    try fm.moveItem(at: inner.appendingPathComponent(name), to: parent.appendingPathComponent(name))
                }
                try fm.removeItem(at: inner)
            } catch {
                try? fm.removeItem(at: inner)
                throw error
            }
            let size = (try? fm.attributesOfItem(atPath: archive.path)[.size] as? UInt64) ?? 0
            if (try? fm.removeItem(at: archive)) != nil { removed += size }
            unpacked += bytes
        }
        return (unpacked, removed, rar && archives.isEmpty)
    }
}

/// (store-update-keep) An update of an itch.io or Game Jolt game brings a whole new folder. What the player has in the
/// old one -- saves, settings and mods of games that keep them beside the program -- comes along. The old folder waits
/// beside the new one until the update is complete, and goes back when it fails or Madeira is closed in the middle.
/// Whose a file is follows from its date: unpacking writes every file of the build in one run, so what is newer than
/// that (a save) or older (a mod copied in with its own date) is the player's. Old files of the build itself are not
/// kept: a stale script or .pak beside new ones can stop a game.
enum ItchKeep {
    static let changedFolder = "Files from before the update"
    private static let planName = ".madeira-keep.json"

    private static func beside(_ target: URL, _ what: String) -> URL {
        target.deletingLastPathComponent().appendingPathComponent("." + target.lastPathComponent + "." + what, isDirectory: true)
    }
    /// The old folder while the new one is being completed / while the player's files move over.
    static func aside(_ target: URL) -> URL { beside(target, "before-update") }
    static func carrying(_ target: URL) -> URL { beside(target, "carrying") }

    /// Puts `staging` in place of `destination`; with `keepOld` the old folder is set aside, else it goes.
    static func replace(_ destination: URL, with staging: URL, keepOld: Bool) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: destination.path) else { try fm.moveItem(at: staging, to: destination); return }
        guard keepOld else {
            try fm.removeItem(at: destination)
            try fm.moveItem(at: staging, to: destination)
            return
        }
        let old = aside(destination)
        try fm.moveItem(at: destination, to: old)   // recover() ran first: nothing is there
        do { try fm.moveItem(at: staging, to: destination) }
        catch { try? fm.moveItem(at: old, to: destination); throw error }
    }

    /// The update failed after the folders changed places: the old one comes back.
    static func undo(_ target: URL) {
        let fm = FileManager.default, old = aside(target)
        guard fm.fileExists(atPath: old.path) else { return }
        try? fm.removeItem(at: target)
        try? fm.moveItem(at: old, to: target)
    }

    /// Before an update and at start: what an update left when Madeira was closed in the middle of it.
    static func recover(_ target: URL) { carry(target); undo(target) }

    /// Uninstall: nothing of the game stays beside its folder.
    static func remove(_ target: URL) {
        for url in [target, aside(target), carrying(target), beside(target, "not-moved")] { try? FileManager.default.removeItem(at: url) }
    }

    struct File { var path: String; var date: Date; var size: Int64 }

    /// The files that are not the build's. `made`: when the folder was made (unpacking began). `installed`: when it
    /// was complete; nil for a game installed before this was written down. Then the build's files are those that
    /// follow each other without a pause: 2 minutes, and a second for every MB of the file.
    static func players(_ files: [File], made: Date?, installed: Date?) -> [String] {
        let begin = made.map { $0.addingTimeInterval(-5) } ?? .distantPast
        var out: [String] = [], last = made, mine = false
        for file in files.sorted(by: { $0.date < $1.date }) {
            if file.date < begin { out.append(file.path); continue }
            if let installed { mine = file.date > installed }
            else if !mine, let last, file.date.timeIntervalSince(last) > 120 + Double(file.size) / 1_000_000 { mine = true }
            if mine { out.append(file.path) } else { last = file.date }
        }
        return out
    }

    /// The new folder is complete: the player's files move over and the old folder goes. Returns how many came along.
    @discardableResult
    static func finish(_ target: URL, installed: Date?, oldProgram: String?, skip: String = ".madeira") -> Int {
        let fm = FileManager.default, old = aside(target)
        guard let walker = fm.enumerator(atPath: old.path) else { return 0 }
        var files: [File] = []
        while let path = walker.nextObject() as? String {
            guard path != oldProgram, !path.hasPrefix(skip),
                  let info = try? fm.attributesOfItem(atPath: old.appendingPathComponent(path).path),
                  info[.type] as? FileAttributeType == .typeRegular, let date = info[.modificationDate] as? Date else { continue }
            files.append(File(path: path, date: date, size: (info[.size] as? NSNumber)?.int64Value ?? 0))
        }
        let made = (try? fm.attributesOfItem(atPath: old.path))?[.creationDate] as? Date
        // A build whose one folder has the version in its name ("Game 1.1"): its saves go to the new one ("Game 1.2").
        var rename: (String, String)?
        if let oldProgram, let slash = oldProgram.firstIndex(of: "/") {
            let was = String(oldProgram[..<slash])
            let now = ((try? fm.contentsOfDirectory(atPath: target.path)) ?? []).filter { name in
                var folder: ObjCBool = false
                return !name.hasPrefix(".") && fm.fileExists(atPath: target.appendingPathComponent(name).path, isDirectory: &folder) && folder.boolValue
            }
            if now.count == 1, !fm.fileExists(atPath: target.appendingPathComponent(was).path) { rename = (was + "/", now[0] + "/") }
        }
        var plan: [String: String] = [:]
        for path in players(files, made: made, installed: installed) {
            plan[path] = rename.map { path.hasPrefix($0.0) ? $0.1 + path.dropFirst($0.0.count) : path } ?? path
        }
        // What moves is on disk before anything does, so that a closed Madeira can go on with it.
        do {
            try JSONEncoder().encode(plan).write(to: old.appendingPathComponent(planName), options: .atomic)
            try fm.moveItem(at: old, to: carrying(target))
        } catch { return 0 }
        return carry(target)
    }

    /// A file the new build has too stays the build's; the player's changed copy goes to `changedFolder`. Programs go
    /// there as well, renamed, so that none can be taken for the game.
    @discardableResult
    private static func carry(_ target: URL) -> Int {
        let fm = FileManager.default, old = carrying(target)
        guard let data = try? Data(contentsOf: old.appendingPathComponent(planName)),
              let plan = try? JSONDecoder().decode([String: String].self, from: data) else { return 0 }
        var moved = 0, all = true
        for (path, place) in plan.sorted(by: { $0.key < $1.key }) {
            let from = old.appendingPathComponent(path)
            guard fm.fileExists(atPath: from.path) else { continue }
            var name = place, to = target.appendingPathComponent(name)
            let program = to.pathExtension.lowercased() == "exe"
            if program || fm.fileExists(atPath: to.path) {
                if fm.contentsEqual(atPath: from.path, andPath: to.path) { continue }
                if !name.hasPrefix(changedFolder + "/") { name = changedFolder + "/" + name }
                to = target.appendingPathComponent(program ? name + ".old" : name)
                try? fm.removeItem(at: to)
            }
            do {
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: from, to: to)
                moved += 1
            } catch { all = false }
        }
        if all { try? fm.removeItem(at: old) } else {   // what could not be moved is not thrown away
            try? fm.removeItem(at: beside(target, "not-moved"))
            try? fm.moveItem(at: old, to: beside(target, "not-moved"))
        }
        return moved
    }
}
