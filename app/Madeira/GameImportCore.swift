// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 camhawk
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// (game-import) Copies a game the player already has, a folder or a .zip in Files, into Madeira.
// After Playport's local game importer (legal/PLAYPORT.txt), brought to Madeira by intraducine in
// willfaust/Madeira#478: one stage on the destination's own volume, finished files kept for a
// resume, and one rename that puts the whole game in place. The .zip reader is ItchArchive's.
//
// Nothing here writes to the source, and nothing shows up under Games until every file is in.

import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum GameImportError: LocalizedError, Equatable {
    case empty
    case name(String)
    case sameName(String)
    case unreadable(String)
    case changed
    case exists(String)
    case space(needed: Int64, free: Int64)
    case write(String, Int32)

    var errorDescription: String? {
        func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        switch self {
        case .empty: return "There are no files to import there."
        case .name(let n): return "Windows can't use the name \"\(n)\". Rename it, then import again."
        case .sameName(let n): return "Two files have the same name for Windows: \(n)."
        case .unreadable(let n): return "\(n) can't be read. If it is in iCloud, download it in Files first."
        case .changed: return "The game's files changed since the import began. Cancel it and import again."
        case .exists(let n): return "There is already a folder named \(n) in Games."
        case .space(let needed, let free): return "Not enough free space: \(size(needed)) needed, \(size(free)) free."
        case .write(let n, let code):
            return code == ENOSPC ? "The storage filled up while copying \(n)." : "\(n) could not be written (error \(code))."
        }
    }
}

/// What an import copies: worked out once at the start and again at the end, to see that the source stayed the same.
struct GameImportPlan: Equatable {
    struct File: Codable, Equatable {
        var path: String        // under the game's folder, "/" separators
        var size: UInt64
        var stamp: Double       // a folder's file: when it changed; an archive's: its CRC-32
    }
    var files: [File]
    var folders: [String]
    var total: UInt64 { files.reduce(0) { $0 &+ $1.size } }

    static func isZip(_ url: URL) -> Bool { url.pathExtension.lowercased() == "zip" && !url.hasDirectoryPath }

    static func make(_ source: URL) throws -> GameImportPlan {
        let plan = isZip(source) ? try archive(source).plan : try folder(source)
        guard !plan.files.isEmpty else { throw GameImportError.empty }
        var seen = Set<String>()
        for path in plan.files.map(\.path) + plan.folders {
            if let bad = path.split(separator: "/").map(String.init).first(where: { !windowsName($0) }) { throw GameImportError.name(bad) }
            guard seen.insert(path.lowercased()).inserted else { throw GameImportError.sameName(path) }
        }
        return plan
    }

    /// Files a Mac or Files leaves behind, never the game's.
    static func isLeftover(_ parts: [String]) -> Bool {
        parts.contains("__MACOSX") || parts.last == ".DS_Store" || parts.last?.hasPrefix("._") == true
    }

    /// A name Windows can hold: Wine could not open the file otherwise.
    static func windowsName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, !name.hasSuffix("."), !name.hasSuffix(" "),
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || "<>:\"/\\|?*".unicodeScalars.contains($0) }) else { return false }
        let stem = name.split(separator: ".", maxSplits: 1).first.map { $0.lowercased() } ?? ""
        let device = stem.count == 4 && (stem.hasPrefix("com") || stem.hasPrefix("lpt")) && ("1"..."9").contains(stem.last!)
        return !device && !["con", "prn", "aux", "nul"].contains(stem)
    }

    /// Links are left out: what they point at may be outside the picked folder.
    private static func folder(_ root: URL) throws -> GameImportPlan {
        var plan = GameImportPlan(files: [], folders: [])
        func walk(_ url: URL, _ parts: [String]) throws {
            try Task.checkCancellation()
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
                throw GameImportError.unreadable(url.lastPathComponent)
            }
            for name in names.sorted() where !isLeftover([name]) {
                // A file that is only in iCloud: ".name.icloud" stands in for it.
                if name.hasPrefix("."), name.hasSuffix(".icloud") { throw GameImportError.unreadable(String(name.dropFirst().dropLast(7))) }
                let item = url.appendingPathComponent(name)
                var info = stat()
                guard lstat(item.path, &info) == 0 else { throw GameImportError.unreadable(name) }
                let path = (parts + [name]).joined(separator: "/")
                switch info.st_mode & S_IFMT {
                case S_IFDIR: plan.folders.append(path); try walk(item, parts + [name])
                case S_IFREG:
                    #if canImport(Darwin)
                    let changed = Double(info.st_mtimespec.tv_sec)
                    #else
                    let changed = Double(info.st_mtim.tv_sec)
                    #endif
                    plan.files.append(File(path: path, size: UInt64(info.st_size), stamp: changed))
                default: break
                }
            }
        }
        try walk(root, [])
        return plan
    }

    /// An archive's plan, and its entry for each path. One folder at the top that holds everything is the game's own
    /// folder and is left off.
    static func archive(_ url: URL) throws -> (plan: GameImportPlan, entries: [String: ItchArchive.Entry]) {
        var list = try ItchArchive.entries(url).map { (parts: $0.name.split(separator: "/").map(String.init), entry: $0) }
            .filter { !isLeftover($0.parts) }
        if Set(list.map { $0.parts[0] }).count == 1, list.allSatisfy({ $0.parts.count > 1 || $0.entry.directory }) {
            list = list.compactMap { $0.parts.count > 1 ? (Array($0.parts.dropFirst()), $0.entry) : nil }
        }
        var plan = GameImportPlan(files: [], folders: []), entries: [String: ItchArchive.Entry] = [:]
        for (parts, entry) in list {
            let path = parts.joined(separator: "/")
            if entry.directory { plan.folders.append(path); continue }
            plan.files.append(File(path: path, size: entry.size, stamp: Double(entry.crc)))
            entries[path] = entry
        }
        return (plan, entries)
    }
}

/// One import. `stage` is a folder of its own on the destination's volume; it holds the plan, the files so far
/// and the piece of the file that a pause stopped in.
struct GameImporter {
    let source: URL
    let stage: URL
    let games: URL
    let folder: String
    /// Free bytes on the volume of a URL; nil when it does not say.
    var freeSpace: (URL) -> Int64? = { _ in nil }

    private struct State: Codable { var files: [GameImportPlan.File]; var partial: String?; var partialBytes: UInt64 = 0 }
    private var stateFile: URL { stage.appendingPathComponent("import.json") }
    private var filesFolder: URL { stage.appendingPathComponent("files", isDirectory: true) }
    private var part: URL { stage.appendingPathComponent("part") }

    /// `wanted`, or "wanted 2", "wanted 3"...: a name Windows can hold that is not in `taken`.
    static func freeName(_ wanted: String, taken: [String]) -> String {
        var base = wanted.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix(".") || base.hasSuffix(" ") { base.removeLast() }
        if base.hasPrefix(".") || !GameImportPlan.windowsName(base) { base = "Game" }
        let used = Set(taken.map { $0.lowercased() })
        guard used.contains(base.lowercased()) else { return base }
        return (2...).lazy.map { "\(base) \($0)" }.first { !used.contains($0.lowercased()) }!
    }

    /// Copies what is still missing, then moves the whole game into `games`/`folder`. Stops with CancellationError when the
    /// task is cancelled; the stage stays, and the next run goes on from there.
    func run(progress: (UInt64, UInt64) -> Void = { _, _ in }) throws -> URL {
        let fm = FileManager.default
        let plan = try GameImportPlan.make(source)
        let entries = GameImportPlan.isZip(source) ? try GameImportPlan.archive(source).entries : [:]
        let final = games.appendingPathComponent(folder, isDirectory: true)
        guard !fm.fileExists(atPath: final.path) else { throw GameImportError.exists(folder) }
        try fm.createDirectory(at: filesFolder, withIntermediateDirectories: true)
        var state = State(files: plan.files)
        if let data = try? Data(contentsOf: stateFile) {
            guard let saved = try? JSONDecoder().decode(State.self, from: data), saved.files == plan.files else { throw GameImportError.changed }
            state = saved
        }
        func save() throws { try JSONEncoder().encode(state).write(to: stateFile, options: .atomic) }
        for path in plan.folders { try fm.createDirectory(at: filesFolder.appendingPathComponent(path), withIntermediateDirectories: true) }

        var todo: [GameImportPlan.File] = [], done: UInt64 = 0
        for file in plan.files {
            if Self.size(filesFolder.appendingPathComponent(file.path)) == file.size { done += file.size } else { todo.append(file) }
        }
        let clones = entries.isEmpty && Self.sameVolume(source, stage)
        if !clones { try checkSpace(plan.total &- done) }
        try save()
        progress(done, plan.total)
        for file in todo {
            try Task.checkCancellation()
            let target = filesFolder.appendingPathComponent(file.path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let entry = entries[file.path] {
                try? fm.removeItem(at: part)
                try ItchArchive.extract(entry, of: source, to: part) { progress(done + $0, plan.total) }
            } else {
                let from = source.appendingPathComponent(file.path)
                // A pause inside this file: go on after the bytes that were on disk then.
                let start = state.partial == file.path && Self.size(part) ?? 0 >= state.partialBytes ? state.partialBytes : 0
                if start > 0 || !Self.clone(from, part) {
                    if clones, start == 0 { try checkSpace(file.size) }
                    var written = start
                    do { try Self.copy(from, part, from: start) { written = $0; progress(done + $0, plan.total) } } catch {
                        if error is CancellationError { state.partial = file.path; state.partialBytes = written; try? save() }
                        throw error
                    }
                }
            }
            guard Self.size(part) == file.size else { throw GameImportError.changed }
            guard rename(part.path, target.path) == 0 else { throw GameImportError.write(file.path, errno) }
            done += file.size
            progress(done, plan.total)
        }
        try Task.checkCancellation()
        guard try GameImportPlan.make(source) == plan else { throw GameImportError.changed }
        guard rename(filesFolder.path, final.path) == 0 else { throw GameImportError.write(folder, errno) }
        try? fm.removeItem(at: stage)
        return final
    }

    /// Room for what is left, 5 % more and 256 MB for the rest of the device.
    private func checkSpace(_ bytes: UInt64) throws {
        guard let free = freeSpace(stage) else { return }
        let needed = Int64(clamping: bytes &+ bytes / 20 &+ 256 << 20)
        guard free >= needed else { throw GameImportError.space(needed: needed, free: free) }
    }

    private static func size(_ url: URL) -> UInt64? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return UInt64(info.st_size)
    }

    private static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        #if canImport(Darwin)
        var x = stat(), y = stat()
        return stat(a.path, &x) == 0 && stat(b.path, &y) == 0 && x.st_dev == y.st_dev
        #else
        return false
        #endif
    }

    /// On one APFS volume a copy takes no time and no space.
    private static func clone(_ from: URL, _ to: URL) -> Bool {
        #if canImport(Darwin)
        unlink(to.path)
        return copyfile(from.path, to.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0
        #else
        return false
        #endif
    }

    /// Copies from byte `start` on. `wrote` gets the size of the copy so far; when this stops, that much is on disk.
    static func copy(_ from: URL, _ to: URL, from start: UInt64, wrote: (UInt64) -> Void) throws {
        let name = from.lastPathComponent
        let input = open(from.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw GameImportError.unreadable(name) }
        defer { close(input) }
        let output = open(to.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard output >= 0 else { throw GameImportError.write(name, errno) }
        defer { close(output) }
        guard ftruncate(output, off_t(start)) == 0, lseek(output, off_t(start), SEEK_SET) >= 0,
              lseek(input, off_t(start), SEEK_SET) >= 0 else { throw GameImportError.write(name, errno) }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        var total = start
        while true {
            if Task.isCancelled { fsync(output); throw CancellationError() }
            let got = read(input, buffer.baseAddress, buffer.count)
            if got < 0, errno == EINTR { continue }
            guard got >= 0 else { throw GameImportError.unreadable(name) }
            if got == 0 { break }
            var off = 0
            while off < got {
                let n = write(output, buffer.baseAddress! + off, got - off)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw GameImportError.write(name, errno) }
                off += n
            }
            total += UInt64(got)
            wrote(total)
        }
        guard fsync(output) == 0 else { throw GameImportError.write(name, errno) }
    }
}
