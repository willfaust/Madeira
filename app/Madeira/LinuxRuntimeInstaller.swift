// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Wine Linux's runtime, installed from a Voile release (github.com/Zagrios/Voile, GPL-3.0),
// the same archive Obelisk downloads on macOS. Madeira does not redistribute it: the app
// downloads it from Zagrios's release, or unpacks a copy the player downloaded from there.
// Only these parts of the archive are kept: linux/root (the Debian rootfs), linux/windows
// (Neptune's guest DLLs that match it), linux/wine (the Linux Wine built with them, linux-engine-183),
// Valve's client files (linux-steam-start) and runtime.json. Symbolic links are made as they are
// in the archive. Log tag: [linux-runtime].
//
// Which release: runtime/linux-runtime.json in Madeira's repository names the release this
// build's engine works with; the pin below is used when that file cannot be read. A newer
// Voile release is not taken on its own: the Linux engine bundled in the app has to match it
// (on 22 Nov, v26.3.0-26 guest DLLs against the v26.3.0-25 stack stopped Rocket League).
// This part uses Foundation, Compression and CryptoKit only (tests/host/check-linux-runtime.py).

import Foundation
import Compression
import CryptoKit

struct LinuxRuntimeRelease: Codable, Equatable {
    var version: String
    var url: URL
    var sha256: String
    var size: Int64
    /// The release's page, shown as a link.
    var page: URL

    static let pinned = LinuxRuntimeRelease(
        version: "v26.3.0-26",
        url: URL(string: "https://github.com/Zagrios/Voile/releases/download/v26.3.0-26/voile-v26.3.0-26.tar.xz")!,
        sha256: "16f7b25a8e3c177c6b2ddded3babf7667273d9f7a7f03778bbfca5026a1a47d2",
        size: 505_972_692,
        page: URL(string: "https://github.com/Zagrios/Voile/releases/tag/v26.3.0-26")!)

    /// Kept up to date in Madeira's repository when a newer runtime is checked with this engine.
    /// Madeira's own repository (camhoc/Madeira, main), so the release URL and its SHA-256 are Madeira's choice,
    /// not a third party's. Until runtime/linux-runtime.json is on main the fetch fails and the pin above is used.
    static let feed = URL(string: "https://raw.githubusercontent.com/camhoc/Madeira/main/runtime/linux-runtime.json")!
}

enum LinuxRuntimeError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum LinuxRuntimeInstaller {
    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let more: Bool = try autoreleasepool {
                guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
                hasher.update(data: chunk)
                return true
            }
            if !more { break }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Where an archive entry goes under the runtime folder, or nil to leave it out.
    /// "voile-<version>/linux/root/usr/bin/sh" → "root/usr/bin/sh". Nothing may leave the folder.
    static func relativePath(_ entry: String) -> String? {
        let parts = entry.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !entry.hasPrefix("/"), !parts.contains(".."), !parts.contains("."), parts.count >= 2,
              parts[0].hasPrefix("voile-") else { return nil }
        if parts.count == 2, parts[1] == "runtime.json" { return "runtime.json" }
        // (linux-steam-start) Valve's own client files, unmodified, for Steam games on Wine Linux: the Linux
        // client (linux/steam/linux64, about 47 MB) and the two Windows ones (steam/, about 46 MB).
        if parts.count >= 4, parts[1] == "linux", parts[2] == "steam", parts[3] == "linux64" { return parts[2...].joined(separator: "/") }
        if parts.count == 3, parts[1] == "steam", ["steamclient.dll", "steamclient64.dll"].contains(parts[2]) { return "steam/" + parts[2] }
        guard parts.count >= 3, parts[1] == "linux", ["root", "windows", "wine"].contains(parts[2]) else { return nil }
        return parts[2...].joined(separator: "/")
    }

    struct Result { var files = 0, links = 0, directories = 0 }

    /// Unpacks the release's tar.xz into `destination` (Apple's LZMA decoder reads the .xz
    /// container). `progress` gets the compressed bytes read so far.
    static func unpack(tarXZ: URL, into destination: URL, progress: (Int64) -> Void = { _ in }) throws -> Result {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let input = try FileHandle(forReadingFrom: tarXZ)
        defer { try? input.close() }

        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
            throw LinuxRuntimeError.message("The xz decoder could not start.")
        }
        defer { compression_stream_destroy(&stream) }

        let inCap = 1 << 20, outCap = 1 << 20
        let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: inCap)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outCap)
        defer { inBuf.deallocate(); outBuf.deallocate() }

        var tar = LinuxRuntimeTarReader(destination: destination)
        var inputDone = false, finished = false, read: Int64 = 0
        while !finished {
            try autoreleasepool {
                if stream.src_size == 0 && !inputDone {
                    let chunk = try input.read(upToCount: inCap) ?? Data()
                    if chunk.isEmpty { inputDone = true } else {
                        chunk.copyBytes(to: inBuf, count: chunk.count)
                        stream.src_ptr = UnsafePointer(inBuf)
                        stream.src_size = chunk.count
                        read += Int64(chunk.count)
                        progress(read)
                    }
                }
                stream.dst_ptr = outBuf
                stream.dst_size = outCap
                let status = compression_stream_process(&stream, inputDone ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                let produced = outCap - stream.dst_size
                if produced > 0 { try tar.consume(UnsafeBufferPointer(start: outBuf, count: produced)) }
                switch status {
                case COMPRESSION_STATUS_END: finished = true
                case COMPRESSION_STATUS_OK:
                    if inputDone && produced == 0 && stream.src_size == 0 {
                        throw LinuxRuntimeError.message("The archive ended early.")
                    }
                default: throw LinuxRuntimeError.message("The file is not a readable xz archive.")
                }
            }
        }
        try tar.finish()
        guard fm.fileExists(atPath: destination.appendingPathComponent("root/usr").path),
              fm.fileExists(atPath: destination.appendingPathComponent("runtime.json").path) else {
            throw LinuxRuntimeError.message("This archive is not a Voile runtime (no linux/root or runtime.json).")
        }
        return tar.result
    }
}

/// A streaming tar reader for the Voile archive: directories, files with their mode, symbolic
/// links, GNU long names and pax paths/link targets.
private struct LinuxRuntimeTarReader {
    let destination: URL
    private(set) var result = LinuxRuntimeInstaller.Result()
    private var header = [UInt8]()
    private var remaining: Int64 = 0
    private var padding: Int64 = 0
    private var sink: FileHandle?
    private var sinkPath: String?
    private var sinkMode: mode_t = 0o644
    private var collecting: UInt8 = 0          // 'L', 'K' or 'x': this entry's data is metadata
    private var collected = [UInt8]()
    private var nextName: String?
    private var nextLink: String?
    private var zeroBlocks = 0

    init(destination: URL) { self.destination = destination }

    mutating func consume(_ bytes: UnsafeBufferPointer<UInt8>) throws {
        var i = 0
        while i < bytes.count {
            if zeroBlocks >= 2 { return }
            if remaining > 0 {
                let n = Int(min(remaining, Int64(bytes.count - i)))
                let slice = UnsafeBufferPointer(rebasing: bytes[i..<(i + n)])
                if let sink { try sink.write(contentsOf: Data(slice)) }
                else if collecting != 0 { collected.append(contentsOf: slice) }
                remaining -= Int64(n); i += n
                if remaining == 0 { try endData() }
                continue
            }
            if padding > 0 {
                let n = Int(min(padding, Int64(bytes.count - i)))
                padding -= Int64(n); i += n
                continue
            }
            let n = min(512 - header.count, bytes.count - i)
            header.append(contentsOf: bytes[i..<(i + n)]); i += n
            if header.count == 512 { try beginEntry(); header.removeAll(keepingCapacity: true) }
        }
    }

    mutating func finish() throws {
        guard remaining == 0, header.isEmpty || header.allSatisfy({ $0 == 0 }) else {
            throw LinuxRuntimeError.message("The archive ended in the middle of a file.")
        }
        try closeSink()
    }

    private func field(_ start: Int, _ length: Int) -> String {
        String(decoding: header[start..<(start + length)].prefix { $0 != 0 }, as: UTF8.self)
    }

    private func octal(_ start: Int, _ length: Int) throws -> Int64 {
        let text = field(start, length).trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
        if text.isEmpty { return 0 }
        guard let value = Int64(text, radix: 8) else { throw LinuxRuntimeError.message("The archive has a damaged header.") }
        return value
    }

    private func clear(_ url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) == S_IFDIR { return }
        try FileManager.default.removeItem(at: url)
    }

    private mutating func beginEntry() throws {
        if header.allSatisfy({ $0 == 0 }) { zeroBlocks += 1; return }
        zeroBlocks = 0
        let size = try octal(124, 12)
        let mode = mode_t(try octal(100, 8) & 0o7777)
        let type = header[156]
        var name = field(0, 100)
        if Array(header[257..<263]) == Array("ustar\0".utf8) {
            let prefix = field(345, 155)
            if !prefix.isEmpty { name = prefix + "/" + name }
        }
        var link = field(157, 100)
        if let long = nextName { name = long; nextName = nil }
        if let long = nextLink { link = long; nextLink = nil }
        remaining = size
        padding = (512 - size % 512) % 512
        collecting = 0
        let fm = FileManager.default
        switch type {
        case UInt8(ascii: "L"), UInt8(ascii: "K"), UInt8(ascii: "x"):
            collecting = type; collected.removeAll(keepingCapacity: true)
        case UInt8(ascii: "g"):
            break
        case UInt8(ascii: "5"):
            if let path = LinuxRuntimeInstaller.relativePath(name) {
                try fm.createDirectory(at: destination.appendingPathComponent(path, isDirectory: true), withIntermediateDirectories: true)
                result.directories += 1
            }
        case UInt8(ascii: "0"), 0, UInt8(ascii: "7"):
            if let path = LinuxRuntimeInstaller.relativePath(name) {
                let url = destination.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try clear(url)
                guard fm.createFile(atPath: url.path, contents: nil) else {
                    throw LinuxRuntimeError.message("Could not write \(path).")
                }
                sink = try FileHandle(forWritingTo: url)
                sinkPath = url.path
                sinkMode = mode == 0 ? 0o644 : mode
                result.files += 1
            }
        case UInt8(ascii: "2"):
            if let path = LinuxRuntimeInstaller.relativePath(name) {
                guard !link.isEmpty else { throw LinuxRuntimeError.message("A link in the archive has no target: \(path).") }
                let url = destination.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try clear(url)
                try fm.createSymbolicLink(atPath: url.path, withDestinationPath: link)
                result.links += 1
            }
        case UInt8(ascii: "1"):
            if LinuxRuntimeInstaller.relativePath(name) != nil {
                throw LinuxRuntimeError.message("Hard links are not expected in the runtime archive.")
            }
        default:
            break
        }
        if remaining == 0 { try endData() }
    }

    private mutating func closeSink() throws {
        if let sink {
            try sink.close()
            if let sinkPath { chmod(sinkPath, sinkMode) }
        }
        sink = nil; sinkPath = nil
    }

    private mutating func endData() throws {
        try closeSink()
        let text = { (bytes: [UInt8]) in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
        if collecting == UInt8(ascii: "L") { nextName = text(collected) }
        else if collecting == UInt8(ascii: "K") { nextLink = text(collected) }
        else if collecting == UInt8(ascii: "x") {
            for record in String(decoding: collected, as: UTF8.self).split(separator: "\n") {
                guard let space = record.firstIndex(of: " ") else { continue }
                let pair = record[record.index(after: space)...]
                if pair.hasPrefix("path=") { nextName = String(pair.dropFirst(5)) }
                else if pair.hasPrefix("linkpath=") { nextLink = String(pair.dropFirst(9)) }
            }
        }
        collecting = 0
    }
}
