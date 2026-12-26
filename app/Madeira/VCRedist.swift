// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Microsoft's Visual C++ runtime for games, taken out of Microsoft's own installers on the
// device (docs/LIBRARY.md). Setup and Settings offer it; nothing is bundled and no Windows
// session runs.
//
// Many games need the Visual C++ 2015-2022 runtime. The app downloads the two installers
// (x64 and x86) from their versioned Microsoft URLs, checks them against pinned sizes and
// SHA-256 sums, and reads the runtime DLLs straight out of them: each installer is a WiX Burn
// bundle whose attached cabinet holds the packages, and the packages' own cabinets hold the
// DLLs as `<name>.dll_amd64` / `<name>.dll_x86` entries (CabinetReader.c, MSZIP). Every DLL is
// checked (PE machine, a signature directory, the pinned version) and kept byte for byte as
// Microsoft shipped it, in Documents/vcruntime (x64; the folder WineProcessBridge already
// consults before the bundled set, so a user-supplied copy keeps winning) and
// Documents/vcruntime32 (x86). At every session start the bridge links them into system32 and
// syswow64 over Wine's builtins; the x64 exemptions (vcruntime140.dll and msvcp140.dll stay
// ARM64EC builtins for the SEH and C++ EH paths) stay in force. Nothing restarts.
// Switches: env.MADEIRA_VCREDIST = 0 hides the feature; env.MADEIRA_VCREDIST_X86 = 0 keeps
// 32-bit programs on Wine's builtins (the bridge). Log tag: [vcredist].

import Foundation
import SwiftUI
import CryptoKit   // dotnet10-installer: SHA-512 of the downloads
import Network     // runtimes-auto: the network path (not cellular, not Low Data Mode)
import UIKit       // runtimes-auto: didBecomeActive

// MARK: - Pin

/// The installers, by the versioned URLs the aka.ms links redirect to and their SHA-256
/// sums. The hash in each URL is the file's SHA-256 as Microsoft publishes it. A new
/// runtime version is a new pin, not a moving link.
enum VCRedistPin {
    static let version = "14.44.35211.0"
    static let host = "download.visualstudio.microsoft.com"

    struct Package: Equatable, Sendable {
        let arch: String              // "x64" or "x86"
        let title: String
        let url: URL
        let sha256: String
        let bytes: Int64
        /// The suffix the installer's cabinets give this architecture's DLL entries.
        let entrySuffix: String
        var fileName: String { "VC_redist.\(arch).exe" }
    }

    static let x64 = Package(
        arch: "x64", title: "Visual C++ 2015-2022 x64",
        url: URL(string: "https://download.visualstudio.microsoft.com/download/pr/990c720a-46ce-4dc7-87b9-c2eb615d34b9/CC0FF0EB1DC3F5188AE6300FAEF32BF5BEEBA4BDD6E8E445A9184072096B713B/VC_redist.x64.exe")!,
        sha256: "cc0ff0eb1dc3f5188ae6300faef32bf5beeba4bdd6e8e445a9184072096b713b", bytes: 25_635_768, entrySuffix: ".dll_amd64")
    static let x86 = Package(
        arch: "x86", title: "Visual C++ 2015-2022 x86",
        url: URL(string: "https://download.visualstudio.microsoft.com/download/pr/990c720a-46ce-4dc7-87b9-c2eb615d34b9/0C09F2611660441084CE0DF425C51C11E147E6447963C3690F97E0B25C55ED64/VC_redist.x86.exe")!,
        sha256: "0c09f2611660441084ce0df425c51c11e147e6447963c3690f97e0b25c55ed64", bytes: 13_953_392, entrySuffix: ".dll_x86")
    static let packages = [x64, x86]
    static let totalBytes: Int64 = packages.reduce(0) { $0 + $1.bytes }
    static var totalMegabytes: Int { Int((Double(totalBytes) / 1_048_576).rounded()) }

    /// The runtime: the C++ runtime proper and MFC, the set tools/fetch-vcruntime.sh bundles.
    /// MFC's language DLLs and the managed mfcm140 are not taken.
    static let dllNames = ["concrt140.dll", "msvcp140.dll", "msvcp140_1.dll", "msvcp140_2.dll", "msvcp140_atomic_wait.dll",
                           "msvcp140_codecvt_ids.dll", "vcamp140.dll", "vccorlib140.dll", "vcomp140.dll", "vcruntime140.dll",
                           "vcruntime140_1.dll", "vcruntime140_threads.dll", "mfc140.dll", "mfc140u.dll"]
    /// Microsoft ships no vcruntime140_1.dll for x86 (it exists for x64 and ARM64 only).
    static func expectedNames(_ arch: String) -> [String] {
        arch == "x86" ? dllNames.filter { $0 != "vcruntime140_1.dll" } : dllNames
    }
}

// MARK: - PE facts, the cabinets, the folders

enum VCRedistError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Reading the installers and placing the DLLs. Pure functions over bytes and paths, so the
/// host checks can compile them (CabinetReader.c alongside).
enum VCRedistInstaller {
    /// Documents/vcruntime: the x64 folder the bridge already overlays (madeira-vcruntime-sources:
    /// Documents first, then the bundle). Documents/vcruntime32: the x86 folder it overlays into
    /// syswow64 (madeira_overlay_vcruntime32).
    static func folder(_ arch: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(arch == "x86" ? "vcruntime32" : "vcruntime", isDirectory: true)
    }

    /// "14.44.35211.0" -> [14, 44, 35211, 0]; nil for anything else.
    static func versionParts(_ text: String) -> [Int]? {
        var value = text.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("v") || value.hasPrefix("V") { value.removeFirst() }
        let parts = value.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, parts.count <= 4, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.map { $0! }
    }
    /// Whether a version is at least the pinned one (fields missing count as 0).
    static func atLeastPinned(_ version: String, pin: String = VCRedistPin.version) -> Bool {
        guard let have = versionParts(version), let want = versionParts(pin) else { return false }
        for index in 0..<max(have.count, want.count) {
            let h = index < have.count ? have[index] : 0, w = index < want.count ? want[index] : 0
            if h != w { return h > w }
        }
        return true
    }

    /// What a DLL's bytes say: the PE machine (0x8664 x64, 0x14c x86), whether the optional
    /// header has a security (Authenticode) directory, and the file version from
    /// VS_FIXEDFILEINFO. nil when the bytes are not a PE image.
    struct PEFacts: Equatable { var machine: UInt16; var signed: Bool; var version: String }
    static func peFacts(_ data: Data) -> PEFacts? {
        func u16(_ at: Int) -> UInt16? { at + 2 <= data.count ? UInt16(data[data.startIndex + at]) | UInt16(data[data.startIndex + at + 1]) << 8 : nil }
        func u32(_ at: Int) -> UInt32? {
            guard at + 4 <= data.count else { return nil }
            var v: UInt32 = 0
            for i in 0..<4 { v |= UInt32(data[data.startIndex + at + i]) << (8 * UInt32(i)) }
            return v
        }
        guard data.count > 0x40, data[data.startIndex] == 0x4D, data[data.startIndex + 1] == 0x5A,
              let pe = u32(0x3c).map(Int.init), u32(pe) == 0x4550, let machine = u16(pe + 4), let magic = u16(pe + 24) else { return nil }
        let directories = pe + 24 + (magic == 0x20b ? 112 : 96)
        let securitySize = u32(directories + 4 * 8 + 4) ?? 0
        // VS_FIXEDFILEINFO: signature 0xFEEF04BD, then strucVersion, dwFileVersionMS, dwFileVersionLS.
        let signature: [UInt8] = [0xBD, 0x04, 0xEF, 0xFE]
        var version = ""
        if let range = data.range(of: Data(signature)) {
            let at = data.distance(from: data.startIndex, to: range.lowerBound)
            if let ms = u32(at + 8), let ls = u32(at + 12) {
                version = "\(ms >> 16).\(ms & 0xffff).\(ls >> 16).\(ls & 0xffff)"
            }
        }
        return PEFacts(machine: machine, signed: securitySize > 0, version: version)
    }

    /// The DLL a cabinet entry stands for ("msvcp140.dll_amd64" -> "msvcp140.dll") when it is
    /// one of the wanted names of this architecture; nil otherwise.
    static func dllName(entry: String, package: VCRedistPin.Package) -> String? {
        let lower = entry.lowercased()
        guard lower.hasSuffix(package.entrySuffix.lowercased()) else { return nil }
        let name = String(lower.dropLast(package.entrySuffix.count - ".dll".count))
        return VCRedistPin.expectedNames(package.arch).contains(name) ? name : nil
    }

    /// Checks one DLL from the installer against its name and architecture.
    static func check(_ data: Data, name: String, package: VCRedistPin.Package) throws {
        guard let facts = peFacts(data) else { throw VCRedistError.message("\(name) in the installer is not a Windows DLL.") }
        let machine: UInt16 = package.arch == "x86" ? 0x14c : 0x8664
        guard facts.machine == machine else { throw VCRedistError.message("\(name) in the installer is for another architecture.") }
        guard facts.signed else { throw VCRedistError.message("\(name) in the installer carries no signature.") }
        guard atLeastPinned(facts.version) else { throw VCRedistError.message("\(name) in the installer is version \(facts.version), older than the pinned \(VCRedistPin.version).") }
    }

    /// The installer's DLLs for one architecture: every cabinet in the file is opened, every
    /// payload of it that is itself a cabinet is opened, and the wanted entries are taken (the
    /// first copy of each). Throws unless every expected name was found and passed `check`.
    static func extract(installer: URL, package: VCRedistPin.Package, progress: (Double) -> Void = { _ in }) throws -> [String: Data] {
        let exe = try Data(contentsOf: installer, options: .alwaysMapped)
        guard exe.count > 0x40, exe[exe.startIndex] == 0x4D, exe[exe.startIndex + 1] == 0x5A else {
            throw VCRedistError.message("\(package.fileName) is not a Windows program.")
        }
        var found: [String: Data] = [:]
        let wanted = Set(VCRedistPin.expectedNames(package.arch))
        try exe.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let marker = Data("MSCF".utf8)
            var from = 0
            while found.count < wanted.count, from < raw.count {
                guard let hit = exe.range(of: marker, in: exe.startIndex.advanced(by: from)..<exe.endIndex) else { break }
                let at = exe.distance(from: exe.startIndex, to: hit.lowerBound)
                var handle: OpaquePointer?
                guard madeira_cab_open(base + at, raw.count - at, &handle) == Int32(MADEIRA_CAB_OK), let outer = handle else {
                    from = at + 1           // "MSCF" inside some other data
                    continue
                }
                defer { madeira_cab_close(outer) }
                let length = Int(madeira_cab_length(outer))
                for index in 0..<madeira_cab_file_count(outer) where found.count < wanted.count {
                    let size = Int(madeira_cab_file_size(outer, index))
                    guard size >= 36, size <= 256 << 20 else { continue }
                    var payload = Data(count: size)
                    let rc = payload.withUnsafeMutableBytes { madeira_cab_extract(outer, index, $0.baseAddress, $0.count) }
                    guard rc == Int32(MADEIRA_CAB_OK) else {
                        throw VCRedistError.message("\(package.fileName) is damaged (\(String(cString: madeira_cab_strerror(rc)))).")
                    }
                    guard payload.starts(with: marker) else { continue }
                    try payload.withUnsafeBytes { (inner: UnsafeRawBufferPointer) in
                        var innerHandle: OpaquePointer?
                        guard madeira_cab_open(inner.baseAddress, inner.count, &innerHandle) == Int32(MADEIRA_CAB_OK), let cab = innerHandle else { return }
                        defer { madeira_cab_close(cab) }
                        for entry in 0..<madeira_cab_file_count(cab) {
                            guard let stored = madeira_cab_file_name(cab, entry),
                                  let name = dllName(entry: String(cString: stored), package: package), found[name] == nil else { continue }
                            let bytes = Int(madeira_cab_file_size(cab, entry))
                            guard bytes > 0, bytes <= 64 << 20 else { throw VCRedistError.message("\(name) in the installer has an impossible size.") }
                            var dll = Data(count: bytes)
                            let rc = dll.withUnsafeMutableBytes { madeira_cab_extract(cab, entry, $0.baseAddress, $0.count) }
                            guard rc == Int32(MADEIRA_CAB_OK) else {
                                throw VCRedistError.message("\(name) could not be unpacked (\(String(cString: madeira_cab_strerror(rc)))).")
                            }
                            try check(dll, name: name, package: package)
                            found[name] = dll
                            progress(Double(found.count) / Double(wanted.count))
                        }
                    }
                }
                from = at + max(length, 1)
            }
        }
        let missing = wanted.subtracting(found.keys).sorted()
        guard missing.isEmpty else {
            throw VCRedistError.message("\(package.fileName) did not hold \(missing.joined(separator: ", ")). Microsoft may have changed the installer; this build pins \(VCRedistPin.version).")
        }
        return found
    }

    /// Writes the DLLs into a staging folder next to `folder`, then swaps it into place: the
    /// old folder steps aside, the new one moves in, the old one goes. The folder is kept out
    /// of backups.
    static func install(_ files: [String: Data], into folder: URL) throws {
        let fm = FileManager.default
        let parent = folder.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(folder.lastPathComponent + ".new", isDirectory: true)
        let retired = parent.appendingPathComponent(folder.lastPathComponent + ".old", isDirectory: true)
        try? fm.removeItem(at: staging)
        try? fm.removeItem(at: retired)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for (name, data) in files { try data.write(to: staging.appendingPathComponent(name), options: .atomic) }
        #if canImport(Darwin)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var marked = staging; try? marked.setResourceValues(values)
        #endif
        let had = fm.fileExists(atPath: folder.path)
        if had { try fm.moveItem(at: folder, to: retired) }
        do {
            try fm.moveItem(at: staging, to: folder)
        } catch {
            if had { try? fm.moveItem(at: retired, to: folder) }   // put the old folder back
            throw error
        }
        try? fm.removeItem(at: retired)
    }

    /// The version installed in a folder: every expected name present as a regular PE file of
    /// the architecture, all of one version; nil otherwise (missing files, a mix, no folder).
    static func installedVersion(in folder: URL, package: VCRedistPin.Package) -> String? {
        var versions = Set<String>()
        for name in VCRedistPin.expectedNames(package.arch) {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name), options: .alwaysMapped),
                  let facts = peFacts(data), facts.machine == (package.arch == "x86" ? 0x14c : 0x8664), !facts.version.isEmpty else { return nil }
            versions.insert(facts.version)
        }
        return versions.count == 1 ? versions.first : nil
    }
}

// MARK: - Model

/// Setup's page and Settings › Visual C++ runtimes: download, unpack, check, place, report.
/// One install at a time, and none while a session runs (the bridge links the files at
/// session start; a running game may have them open).
@MainActor final class VCRedistModel: ObservableObject {
    static let shared = VCRedistModel()

    enum Phase: Equatable {
        case idle
        case downloading(Double)          // fraction of all bytes
        case installing(Double)           // fraction of the DLLs taken out and checked
    }

    @Published private(set) var phase: Phase = .idle
    /// Architecture -> installed version (VCRedistInstaller.installedVersion).
    @Published private(set) var installed: [String: String] = [:]
    @Published var error: String?

    /// `env.MADEIRA_VCREDIST = 0` (madeira.cfg or the environment) leaves the Visual C++ runtime
    /// installer out of setup and Settings. On by default.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_VCREDIST") }
    static let packages = VCRedistPin.packages

    /// The running download's progress observation (kept while it runs).
    private var observations: [NSKeyValueObservation] = []

    private init() {}

    var busy: Bool { phase != .idle }
    /// Every architecture's folder holds the whole set, at the pinned version or newer.
    var complete: Bool { Self.packages.allSatisfy { installed[$0.arch].map { VCRedistInstaller.atLeastPinned($0) } ?? false } }
    var status: String {
        switch phase {
        case .downloading(let f): return "Downloading… \(Int((f * 100).rounded()))%"
        case .installing(let f): return "Unpacking and checking… \(Int((f * 100).rounded()))%"
        case .idle:
            if complete {
                let versions = Set(installed.values)
                return "Installed" + (versions.count == 1 ? " (\(versions.first!))" : "")
            }
            if installed.isEmpty { return "Not installed" }
            return "Installed for " + installed.keys.sorted().joined(separator: ", ") + " only"
        }
    }

    private func log(_ line: String) { LogStore.shared.log("[vcredist] " + line) }

    func refresh() {
        var result: [String: String] = [:]
        for package in Self.packages {
            if let version = VCRedistInstaller.installedVersion(in: VCRedistInstaller.folder(package.arch), package: package) {
                result[package.arch] = version
            }
        }
        installed = result
    }

    /// Download both installers, take the DLLs out, check them, put them in place. Refused
    /// while a session runs.
    func install() {
        guard !busy else { return }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, LibraryModel.shared.current == nil else {
            error = "A session is running. Try again when it has ended."; return
        }
        error = nil
        phase = .downloading(0)
        log("install: \(Self.packages.map(\.title).joined(separator: ", ")) \(VCRedistPin.version), \(VCRedistPin.totalMegabytes) MB from Microsoft")
        Task { [weak self] in
            guard let self else { return }
            do {
                var downloaded: [(VCRedistPin.Package, URL)] = []
                var done: Int64 = 0
                for package in Self.packages {
                    let base = done
                    let file = try await self.download(package) { received in
                        self.phase = .downloading(Double(base + received) / Double(VCRedistPin.totalBytes))
                    }
                    downloaded.append((package, file))
                    done += package.bytes
                }
                self.phase = .installing(0)
                var placed: [String: Int] = [:]
                let count = Double(downloaded.count)
                for (offset, (package, file)) in downloaded.enumerated() {
                    let part = Double(offset) / count
                    let files = try await Task.detached(priority: .userInitiated) {
                        try VCRedistInstaller.extract(installer: file, package: package) { fraction in
                            Task { @MainActor in self.phase = .installing(part + fraction / count) }
                        }
                    }.value
                    try VCRedistInstaller.install(files, into: VCRedistInstaller.folder(package.arch))
                    placed[package.arch] = files.count
                    self.log("\(package.title): \(files.count) DLLs placed in \(VCRedistInstaller.folder(package.arch).lastPathComponent)")
                    try? FileManager.default.removeItem(at: file)
                }
                self.refresh()
                if self.complete {
                    self.phase = .idle
                    self.log("installed: \(self.installed.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")); the next session links them")
                } else {
                    self.fail("The DLLs were placed, but reading them back failed. Export the log.")
                }
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    /// One installer, to the temporary folder: checked by size and SHA-256.
    private func download(_ package: VCRedistPin.Package, progress: @escaping @MainActor (Int64) -> Void) async throws -> URL {
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("madeira-" + package.fileName)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: kept.path), (attrs[.size] as? Int64) == package.bytes,
           (try? WineMonoInstaller.sha256(of: kept)) == package.sha256 {
            log("\(package.fileName): already downloaded and verified")
            return kept
        }
        let temp: URL = try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: package.url) { temp, response, failure in
                if let failure { continuation.resume(throwing: failure); return }
                guard let temp, let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: VCRedistError.message("No response from Microsoft's download server.")); return
                }
                guard http.statusCode == 200 else {
                    continuation.resume(throwing: VCRedistError.message("Microsoft's download server answered \(http.statusCode) for \(package.fileName).")); return
                }
                guard response?.url?.host == VCRedistPin.host, response?.url?.scheme == "https" else {
                    continuation.resume(throwing: VCRedistError.message("\(package.fileName) was served from an unexpected address.")); return
                }
                // The temporary file is removed when this closure returns: keep it.
                try? FileManager.default.removeItem(at: kept)
                do { try FileManager.default.moveItem(at: temp, to: kept); continuation.resume(returning: kept) }
                catch { continuation.resume(throwing: error) }
            }
            observations.append(task.observe(\.countOfBytesReceived) { task, _ in
                let received = task.countOfBytesReceived
                Task { @MainActor in progress(min(received, package.bytes)) }
            })
            task.resume()
        }
        observations.removeAll()
        let attrs = try FileManager.default.attributesOfItem(atPath: temp.path)
        guard (attrs[.size] as? Int64) == package.bytes else {
            try? FileManager.default.removeItem(at: temp)
            throw VCRedistError.message("\(package.fileName) has an unexpected size (\(attrs[.size] ?? 0) bytes). Microsoft may have published a new version; this build pins \(VCRedistPin.version).")
        }
        guard try WineMonoInstaller.sha256(of: temp) == package.sha256 else {
            try? FileManager.default.removeItem(at: temp)
            throw VCRedistError.message("\(package.fileName) does not match its pinned SHA-256. Nothing was installed.")
        }
        log("\(package.fileName): \(package.bytes) bytes, SHA-256 verified")
        return temp
    }

    /// Removes both folders. The next session links Wine's builtins (and the bundled set) again.
    func remove() {
        guard !busy, wine_process_is_running() == 0, wineserver_is_running() == 0 else { return }
        for package in Self.packages { try? FileManager.default.removeItem(at: VCRedistInstaller.folder(package.arch)) }
        refresh()
        error = nil
        RuntimesAuto.noteRemoved(.visualCpp)   // (runtimes-auto) removed by hand: not fetched again
        log("removed")
    }

    private func fail(_ message: String) {
        phase = .idle
        error = message
        log("failed: " + message)
    }
}

// MARK: - Settings › Visual C++ runtimes

struct VCRedistSettingsSection: View {
    @ObservedObject private var redist = VCRedistModel.shared
    @State private var confirmRemove = false

    var body: some View {
        Section {
            LabeledContent("Visual C++ 2015-2022", value: redist.status)
            if case .downloading(let f) = redist.phase { ProgressView(value: f) }
            if case .installing(let f) = redist.phase { ProgressView(value: f) }
            if let error = redist.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if !redist.busy {
                Button { redist.install() } label: {
                    Label(redist.complete ? "Install again" : (redist.error == nil ? "Download and install" : "Try Again"),
                          systemImage: "arrow.down.circle")
                }
                .padRow("rt-vcredist-install") { redist.install() }
                if !redist.installed.isEmpty {
                    Button("Remove the runtime", role: .destructive) { confirmRemove = true }
                        .padRow("rt-vcredist-remove") { confirmRemove = true }
                }
            }
        } header: {
            Text("Visual C++ runtimes")
        } footer: {
            Text("Many Windows games need Microsoft's Visual C++ 2015-2022 runtime. Madeira downloads Microsoft's installers (about \(VCRedistPin.totalMegabytes) MB, version \(VCRedistPin.version)) and takes the runtime DLLs out of them on this device, as Microsoft shipped them, for 64-bit and 32-bit games. No Windows session runs and nothing restarts: the next game start uses them. Microsoft's licence terms for the redistributable apply to the files.")
        }
        .confirmationDialog("Remove the Visual C++ runtime?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { redist.remove() }
        } message: {
            Text("Games go back to Wine's own C++ runtime (and the copy bundled with this build, if any) at their next start.")
        }
        .onAppear { redist.refresh() }
    }
}

// MARK: - XAudio2 2.7 (DirectX June 2010)

// Older games (Dead Rising 2006, for one) load Microsoft's XAudio2 2.7 and get no sound, or
// load for ever, on Wine's own. Settings › Runtimes offers it. Nothing is bundled: the app
// downloads the DirectX June 2010 redistributable from Microsoft, checks its size and SHA-256,
// opens its cabinets (the same CabinetReader.c as above), and keeps xaudio2_7.dll (and xapofx1_5.dll) byte for byte in Documents/xaudio2 (x64) and
// Documents/xaudio2-32 (x86). At every session start the bridge links them into system32 and
// syswow64 and adds xaudio2_7=n,b (and xapofx1_5) to WINEDLLOVERRIDES unless the game
// sets its own. Log tag: [xaudio2].

enum XAudio2Pin {
    static let url = URL(string: "https://download.microsoft.com/download/8/4/A/84A35BF1-DAFE-4AE8-82AF-AD2AE20B6B14/directx_Jun2010_redist.exe")!
    static let fileName = "directx_Jun2010_redist.exe"
    static let sha256 = "053f76dcbb28802e23341b6a787e3b0791c0fa5c8d4d011b1044172dbf89c73b"
    static let bytes: Int64 = 100_275_120
    static var megabytes: Int { Int((Double(bytes) / 1_048_576).rounded()) }
    static let required = "xaudio2_7.dll"
    static let companions = ["xapofx1_5.dll"]
    /// The package carries every DirectX release back to 2007; this is the newest XAudio cabinet pair (2.7, 9.29.1962.0).
    static let cabinets = ["x64": "jun2010_xaudio_x64.cab", "x86": "jun2010_xaudio_x86.cab"]
    static var names: [String] { [required] + companions }
}

enum XAudio2Installer {
    static func folder(_ arch: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(arch == "x86" ? "xaudio2-32" : "xaudio2", isDirectory: true)
    }

    /// Which architecture a cabinet of the package belongs to ("Jun2010_XAudio_x64.cab" -> "x64");
    /// nil for every other cabinet (the package holds the XAudio cabinets of every release).
    static func arch(ofCabinet name: String) -> String? {
        let lower = name.lowercased()
        return XAudio2Pin.cabinets.first { $0.value == lower }?.key
    }

    /// Checks one DLL against its name and architecture (PE machine, a signature directory).
    static func check(_ data: Data, name: String, arch: String) throws {
        guard let facts = VCRedistInstaller.peFacts(data) else { throw VCRedistError.message("\(name) in the package is not a Windows DLL.") }
        guard facts.machine == (arch == "x86" ? 0x14c : 0x8664) else { throw VCRedistError.message("\(name) in the package is for another architecture.") }
        guard facts.signed else { throw VCRedistError.message("\(name) in the package carries no signature.") }
    }

    /// Both architectures' DLLs. Every cabinet of the executable is opened; the payloads that
    /// are XAudio cabinets of an architecture are opened; the wanted names are taken (first
    /// copy of each). Throws unless xaudio2_7.dll was found for both architectures.
    static func extract(installer: URL, progress: (Double) -> Void = { _ in }) throws -> [String: [String: Data]] {
        let exe = try Data(contentsOf: installer, options: .alwaysMapped)
        guard exe.count > 0x40, exe[exe.startIndex] == 0x4D, exe[exe.startIndex + 1] == 0x5A else {
            throw VCRedistError.message("\(XAudio2Pin.fileName) is not a Windows program.")
        }
        var found: [String: [String: Data]] = ["x64": [:], "x86": [:]]
        func complete() -> Bool { found.values.allSatisfy { $0[XAudio2Pin.required] != nil } }
        try exe.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let marker = Data("MSCF".utf8)
            var from = 0
            while !complete(), from < raw.count {
                guard let hit = exe.range(of: marker, in: exe.startIndex.advanced(by: from)..<exe.endIndex) else { break }
                let at = exe.distance(from: exe.startIndex, to: hit.lowerBound)
                var handle: OpaquePointer?
                guard madeira_cab_open(base + at, raw.count - at, &handle) == Int32(MADEIRA_CAB_OK), let outer = handle else {
                    from = at + 1
                    continue
                }
                defer { madeira_cab_close(outer) }
                let length = Int(madeira_cab_length(outer))
                for index in 0..<madeira_cab_file_count(outer) where !complete() {
                    guard let outerName = madeira_cab_file_name(outer, index),
                          let arch = arch(ofCabinet: String(cString: outerName)) else { continue }
                    let size = Int(madeira_cab_file_size(outer, index))
                    guard size >= 36, size <= 64 << 20 else { continue }
                    var payload = Data(count: size)
                    let rc = payload.withUnsafeMutableBytes { madeira_cab_extract(outer, index, $0.baseAddress, $0.count) }
                    guard rc == Int32(MADEIRA_CAB_OK) else {
                        throw VCRedistError.message("\(XAudio2Pin.fileName) is damaged (\(String(cString: madeira_cab_strerror(rc)))).")
                    }
                    guard payload.starts(with: marker) else { continue }
                    try payload.withUnsafeBytes { (inner: UnsafeRawBufferPointer) in
                        var innerHandle: OpaquePointer?
                        guard madeira_cab_open(inner.baseAddress, inner.count, &innerHandle) == Int32(MADEIRA_CAB_OK), let cab = innerHandle else { return }
                        defer { madeira_cab_close(cab) }
                        for entry in 0..<madeira_cab_file_count(cab) {
                            guard let stored = madeira_cab_file_name(cab, entry) else { continue }
                            let name = String(cString: stored).lowercased()
                            guard XAudio2Pin.names.contains(name), found[arch]?[name] == nil else { continue }
                            let bytes = Int(madeira_cab_file_size(cab, entry))
                            guard bytes > 0, bytes <= 16 << 20 else { throw VCRedistError.message("\(name) in the package has an impossible size.") }
                            var dll = Data(count: bytes)
                            let rc = dll.withUnsafeMutableBytes { madeira_cab_extract(cab, entry, $0.baseAddress, $0.count) }
                            guard rc == Int32(MADEIRA_CAB_OK) else {
                                throw VCRedistError.message("\(name) could not be unpacked (\(String(cString: madeira_cab_strerror(rc)))).")
                            }
                            try check(dll, name: name, arch: arch)
                            found[arch]?[name] = dll
                            progress(Double(found.values.reduce(0) { $0 + $1.count }) / Double(XAudio2Pin.names.count * 2))
                        }
                    }
                }
                from = at + max(length, 1)
            }
        }
        for arch in ["x64", "x86"] where found[arch]?[XAudio2Pin.required] == nil {
            throw VCRedistError.message("\(XAudio2Pin.fileName) did not hold \(XAudio2Pin.required) for \(arch). Microsoft may have changed the package.")
        }
        return found
    }

    /// Whether a folder holds xaudio2_7.dll as a PE file of the architecture.
    static func installed(_ arch: String) -> Bool {
        guard let data = try? Data(contentsOf: folder(arch).appendingPathComponent(XAudio2Pin.required), options: .alwaysMapped),
              let facts = VCRedistInstaller.peFacts(data) else { return false }
        return facts.machine == (arch == "x86" ? 0x14c : 0x8664)
    }
}

@MainActor final class XAudio2Model: ObservableObject {
    static let shared = XAudio2Model()

    enum Phase: Equatable { case idle, downloading(Double), installing }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var complete = false
    @Published var error: String?

    private var observations: [NSKeyValueObservation] = []
    private init() { refresh() }

    var busy: Bool { phase != .idle }
    var status: String {
        switch phase {
        case .downloading(let f): return "Downloading… \(Int((f * 100).rounded()))%"
        case .installing: return "Unpacking and checking…"
        case .idle: return complete ? "Installed" : "Not installed"
        }
    }

    private func log(_ line: String) { LogStore.shared.log("[xaudio2] " + line) }

    func refresh() { complete = XAudio2Installer.installed("x64") && XAudio2Installer.installed("x86") }

    func install() {
        guard !busy else { return }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, LibraryModel.shared.current == nil else {
            error = "A session is running. Try again when it has ended."; return
        }
        error = nil
        phase = .downloading(0)
        log("install: XAudio2 2.7 from Microsoft's DirectX June 2010 package, \(XAudio2Pin.megabytes) MB")
        Task { [weak self] in
            guard let self else { return }
            do {
                let file = try await self.download()
                self.phase = .installing
                let files = try await Task.detached(priority: .userInitiated) { try XAudio2Installer.extract(installer: file) }.value
                for (arch, dlls) in files {
                    try VCRedistInstaller.install(dlls, into: XAudio2Installer.folder(arch))
                    self.log("\(arch): \(dlls.keys.sorted().joined(separator: ", ")) placed in \(XAudio2Installer.folder(arch).lastPathComponent)")
                }
                try? FileManager.default.removeItem(at: file)
                self.refresh()
                self.phase = .idle
                if self.complete { self.log("installed; the next session links them") }
                else { self.fail("The DLLs were placed, but reading them back failed. Export the log.") }
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    private func download() async throws -> URL {
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("madeira-" + XAudio2Pin.fileName)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: kept.path), (attrs[.size] as? Int64) == XAudio2Pin.bytes,
           (try? WineMonoInstaller.sha256(of: kept)) == XAudio2Pin.sha256 {
            log("already downloaded and verified")
            return kept
        }
        let temp: URL = try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: XAudio2Pin.url) { temp, response, failure in
                if let failure { continuation.resume(throwing: failure); return }
                guard let temp, let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: VCRedistError.message("No response from Microsoft's download server.")); return
                }
                guard http.statusCode == 200 else {
                    continuation.resume(throwing: VCRedistError.message("Microsoft's download server answered \(http.statusCode).")); return
                }
                guard response?.url?.scheme == "https" else {
                    continuation.resume(throwing: VCRedistError.message("The package was served from an unexpected address.")); return
                }
                try? FileManager.default.removeItem(at: kept)
                do { try FileManager.default.moveItem(at: temp, to: kept); continuation.resume(returning: kept) }
                catch { continuation.resume(throwing: error) }
            }
            observations.append(task.observe(\.countOfBytesReceived) { task, _ in
                let received = min(task.countOfBytesReceived, XAudio2Pin.bytes)
                Task { @MainActor in self.phase = .downloading(Double(received) / Double(XAudio2Pin.bytes)) }
            })
            task.resume()
        }
        observations.removeAll()
        let attrs = try FileManager.default.attributesOfItem(atPath: temp.path)
        guard (attrs[.size] as? Int64) == XAudio2Pin.bytes, try WineMonoInstaller.sha256(of: temp) == XAudio2Pin.sha256 else {
            try? FileManager.default.removeItem(at: temp)
            throw VCRedistError.message("The download does not match its pinned size and SHA-256. Nothing was installed.")
        }
        log("\(XAudio2Pin.bytes) bytes, SHA-256 verified")
        return temp
    }

    /// Removes both folders. The next session goes back to Wine's own XAudio2.
    func remove() {
        guard !busy, wine_process_is_running() == 0, wineserver_is_running() == 0 else { return }
        for arch in ["x64", "x86"] { try? FileManager.default.removeItem(at: XAudio2Installer.folder(arch)) }
        refresh()
        error = nil
        RuntimesAuto.noteRemoved(.xaudio2)     // (runtimes-auto) removed by hand: not fetched again
        log("removed")
    }

    private func fail(_ message: String) {
        phase = .idle
        error = message
        log("failed: " + message)
    }
}

struct XAudio2SettingsSection: View {
    @ObservedObject private var model = XAudio2Model.shared
    @State private var confirmRemove = false

    var body: some View {
        Section {
            LabeledContent("XAudio2 2.7 (June 2010)", value: model.status)
            if case .downloading(let f) = model.phase { ProgressView(value: f) }
            if model.phase == .installing { ProgressView() }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
            if !model.busy {
                Button { model.install() } label: {
                    Label(model.complete ? "Install again" : (model.error == nil ? "Download and install" : "Try Again"),
                          systemImage: "arrow.down.circle")
                }
                .padRow("rt-xaudio2-install") { model.install() }
                if model.complete {
                    Button("Remove XAudio2", role: .destructive) { confirmRemove = true }
                        .padRow("rt-xaudio2-remove") { confirmRemove = true }
                }

            }
        } header: {
            Text("DirectX audio (XAudio2)")
        } footer: {
            Text("Some older games (Dead Rising 2006, for one) need Microsoft's XAudio2 2.7 and get no sound or load for ever without it. Madeira downloads Microsoft's DirectX June 2010 package (about \(XAudio2Pin.megabytes) MB), takes out only the XAudio2 files on this device, and uses them for every game. Nothing restarts: the next game start uses them. Microsoft's licence terms for the package apply to the files.")
        }
        .confirmationDialog("Remove XAudio2 2.7?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { model.remove() }
        } message: {
            Text("Games go back to Wine's own XAudio2 at their next start.")
        }
        .onAppear { model.refresh() }
    }
}

// MARK: - .NET 10 runtime (Settings › Runtimes)

/// Microsoft's .NET 10 Desktop Runtime for x64 games built with .NET 10 (Emuera and other
/// WinForms/WPF tools whose launcher says "You must install .NET Desktop Runtime"). Madeira
/// downloads Microsoft's two official zips (base runtime + Windows Desktop runtime), checks
/// size and SHA-512 against the pins, and unpacks them into the Wine prefix at
/// C:\Program Files\dotnet\x64 (the folder the app launcher searches by default on ARM
/// Windows; no registry entry needed). Nothing is bundled. Log tag: [dotnet10].
/// env.MADEIRA_DOTNET10 = 0 hides the feature.
enum DotNet10Pin {
    static let version = "10.0.9"
    static let host = "builds.dotnet.microsoft.com"
    struct Package: Sendable {
        let title: String, url: URL, sha512: String, bytes: Int64
        var fileName: String { url.lastPathComponent }
    }
    static let runtime = Package(
        title: ".NET Runtime 10.0.9 x64",
        url: URL(string: "https://builds.dotnet.microsoft.com/dotnet/Runtime/10.0.9/dotnet-runtime-10.0.9-win-x64.zip")!,
        sha512: "f690e9d14a93f38482cc5d3fd825efa9b422385f907587cbe3b53f5265f8a116e97a5ef0d906b8a905b5e164b20874468f461a437a9fcd9554073d36174be70f",
        bytes: 36_831_955)
    static let desktop = Package(
        title: ".NET Windows Desktop Runtime 10.0.9 x64",
        url: URL(string: "https://builds.dotnet.microsoft.com/dotnet/WindowsDesktop/10.0.9/windowsdesktop-runtime-10.0.9-win-x64.zip")!,
        sha512: "d87a22592f9bd231721dfff5ea01d45d9da67ace9caf690c5b3c6be0d66bdb86034bada364b36ec74f0abcd6b308856bff3736e6ba6c770fdfa2fde46bf042bb",
        bytes: 39_132_437)
    static let packages = [runtime, desktop]
    static var totalMegabytes: Int { Int((Double(packages.reduce(0) { $0 + $1.bytes }) / 1_048_576).rounded()) }
}

@MainActor final class DotNet10Model: ObservableObject {
    static let shared = DotNet10Model()
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_DOTNET10") }
    enum Phase: Equatable { case idle, downloading(Double), installing }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var installed = false
    @Published var error: String?
    private var observations: [NSKeyValueObservation] = []
    private init() {}

    var busy: Bool { phase != .idle }
    /// C:\Program Files\dotnet\x64 in the prefix.
    static var folder: URL { MadeiraDock.drive.appendingPathComponent("Program Files/dotnet/x64", isDirectory: true) }
    var status: String {
        switch phase {
        case .downloading(let f): return "Downloading… \(Int((f * 100).rounded()))%"
        case .installing: return "Unpacking…"
        case .idle: return installed ? "Installed (\(DotNet10Pin.version))" : "Not installed"
        }
    }
    private func log(_ line: String) { LogStore.shared.log("[dotnet10] " + line) }

    func refresh() {
        let fm = FileManager.default, base = Self.folder
        installed = fm.fileExists(atPath: base.appendingPathComponent("dotnet.exe").path)
            && fm.fileExists(atPath: base.appendingPathComponent("host/fxr/\(DotNet10Pin.version)").path)
            && fm.fileExists(atPath: base.appendingPathComponent("shared/Microsoft.NETCore.App/\(DotNet10Pin.version)").path)
            && fm.fileExists(atPath: base.appendingPathComponent("shared/Microsoft.WindowsDesktop.App/\(DotNet10Pin.version)").path)
    }

    func install() {
        guard !busy else { return }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, LibraryModel.shared.current == nil else {
            error = "A session is running. Try again when it has ended."; return
        }
        error = nil
        phase = .downloading(0)
        let total = Double(DotNet10Pin.packages.reduce(0) { $0 + $1.bytes })
        log("install: .NET \(DotNet10Pin.version) x64, \(DotNet10Pin.totalMegabytes) MB from Microsoft")
        Task { [weak self] in
            guard let self else { return }
            do {
                var files: [URL] = []
                var done: Int64 = 0
                for package in DotNet10Pin.packages {
                    let base = done
                    files.append(try await self.download(package) { received in
                        self.phase = .downloading(Double(base + received) / total)
                    })
                    done += package.bytes
                }
                self.phase = .installing
                let target = Self.folder
                try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    let scratch = fm.temporaryDirectory.appendingPathComponent("madeira-dotnet10", isDirectory: true)
                    try? fm.removeItem(at: scratch)
                    try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
                    defer { try? fm.removeItem(at: scratch) }
                    let base = scratch.appendingPathComponent("runtime", isDirectory: true)
                    let desktop = scratch.appendingPathComponent("desktop", isDirectory: true)
                    guard try ItchArchive.unpackAny(files[0], to: base) != nil, try ItchArchive.unpackAny(files[1], to: desktop) != nil else {
                        throw VCRedistError.message("A .NET download was not a zip file.")
                    }
                    // The desktop zip holds only shared/Microsoft.WindowsDesktop.App/<version>.
                    let shared = base.appendingPathComponent("shared", isDirectory: true)
                    try fm.createDirectory(at: shared, withIntermediateDirectories: true)
                    try fm.moveItem(at: desktop.appendingPathComponent("shared/Microsoft.WindowsDesktop.App", isDirectory: true),
                                    to: shared.appendingPathComponent("Microsoft.WindowsDesktop.App", isDirectory: true))
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let retired = target.deletingLastPathComponent().appendingPathComponent("x64.old", isDirectory: true)
                    try? fm.removeItem(at: retired)
                    let had = fm.fileExists(atPath: target.path)
                    if had { try fm.moveItem(at: target, to: retired) }
                    do { try fm.moveItem(at: base, to: target) }
                    catch { if had { try? fm.moveItem(at: retired, to: target) }; throw error }
                    try? fm.removeItem(at: retired)
                }.value
                for file in files { try? FileManager.default.removeItem(at: file) }
                self.refresh()
                self.phase = .idle
                if self.installed { self.log("installed in \(Self.folder.path)") }
                else { self.fail("The files were placed, but reading them back failed. Export the log.") }
            } catch { self.fail(error.localizedDescription) }
        }
    }

    private func download(_ package: DotNet10Pin.Package, progress: @escaping @MainActor (Int64) -> Void) async throws -> URL {
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("madeira-" + package.fileName)
        func sha512(_ file: URL) throws -> String {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hasher = SHA512()
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
        let temp: URL = try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: package.url) { temp, response, failure in
                if let failure { continuation.resume(throwing: failure); return }
                guard let temp, let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: VCRedistError.message("No response from Microsoft's download server.")); return
                }
                guard http.statusCode == 200 else {
                    continuation.resume(throwing: VCRedistError.message("Microsoft's download server answered \(http.statusCode) for \(package.fileName).")); return
                }
                guard response?.url?.scheme == "https", let host = response?.url?.host, host == DotNet10Pin.host || host.hasSuffix(".microsoft.com") else {
                    continuation.resume(throwing: VCRedistError.message("\(package.fileName) was served from an unexpected address.")); return
                }
                try? FileManager.default.removeItem(at: kept)
                do { try FileManager.default.moveItem(at: temp, to: kept); continuation.resume(returning: kept) }
                catch { continuation.resume(throwing: error) }
            }
            observations.append(task.observe(\.countOfBytesReceived) { task, _ in
                let received = task.countOfBytesReceived
                Task { @MainActor in progress(min(received, package.bytes)) }
            })
            task.resume()
        }
        observations.removeAll()
        let size = (try FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? Int64) ?? 0
        guard size == package.bytes, try sha512(temp) == package.sha512 else {
            try? FileManager.default.removeItem(at: temp)
            throw VCRedistError.message("\(package.fileName) does not match its pinned size and SHA-512. Nothing was installed.")
        }
        log("\(package.fileName): \(size) bytes, SHA-512 verified")
        return temp
    }

    func remove() {
        guard !busy, wine_process_is_running() == 0, wineserver_is_running() == 0 else { return }
        try? FileManager.default.removeItem(at: Self.folder)
        refresh(); error = nil; log("removed")
    }

    private func fail(_ message: String) { phase = .idle; error = message; log("failed: " + message) }
}

struct DotNet10SettingsSection: View {
    @ObservedObject private var model = DotNet10Model.shared
    @State private var confirmRemove = false
    var body: some View {
        Section {
            LabeledContent(".NET 10 Desktop Runtime", value: model.status)
            if case .downloading(let f) = model.phase { ProgressView(value: f) }
            if model.phase == .installing { ProgressView() }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
            if !model.busy {
                Button { model.install() } label: {
                    Label(model.installed ? "Install again" : (model.error == nil ? "Download and install" : "Try Again"),
                          systemImage: "arrow.down.circle")
                }
                .padRow("rt-dotnet10-install") { model.install() }
                if model.installed {
                    Button("Remove the runtime", role: .destructive) { confirmRemove = true }
                        .padRow("rt-dotnet10-remove") { confirmRemove = true }
                }
            }
        } header: {
            Text(".NET 10")
        } footer: {
            Text("Some games and tools are .NET 10 programs and stop with \"You must install .NET Desktop Runtime\". Madeira downloads Microsoft's own .NET \(DotNet10Pin.version) zips (about \(DotNet10Pin.totalMegabytes) MB), checks them, and unpacks them into the Windows folder Program Files\\dotnet on this device. Nothing restarts: the next game start finds it. Microsoft's licence terms for .NET apply.")
        }
        .confirmationDialog("Remove .NET 10?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { model.remove() }
        } message: { Text(".NET 10 programs will stop with the missing-runtime message again.") }
        .onAppear { model.refresh() }
    }
}

// MARK: - Game parts fetched automatically (runtimes-auto, Dec 11)

// A Windows PC already has Visual C++ and .NET Framework when a game starts. Here a player
// who taps "Skip setup" or "Set up later" never gets them, and finds out as a game that
// will not start. With env.MADEIRA_RUNTIMES_AUTO = 1 (OFF by default) Madeira fetches the
// missing parts by itself: 20 seconds after the app starts and each time it comes back to
// the front, while no session runs, setup is not on screen, and the network is neither
// expensive (cellular, a hotspot) nor in Low Data Mode. The downloads, pinned sums and
// installs are the models' own (VCRedistModel, WineMonoModel, XAudio2Model), unchanged.
//   - Visual C++ 2015-2022 (when env.MADEIRA_VCREDIST is on) and Wine Mono.
//   - XAudio2 2.7 only with env.MADEIRA_RUNTIMES_AUTO_XAUDIO2 = 1 as well: once installed
//     it replaces Wine's XAudio2 2.7 in every game, so it has its own switch (OFF by default).
// A part removed in Settings is not fetched again until it is installed by hand. One try
// a day for each part. Log tag: [runtimes-auto].
@MainActor enum RuntimesAuto {
    enum Part: String, CaseIterable { case visualCpp = "vcredist", wineMono = "wine-mono", xaudio2 = "xaudio2" }

    /// env.MADEIRA_RUNTIMES_AUTO = 1 turns the automatic fetch on. Off by default.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_RUNTIMES_AUTO", fallback: false) }
    /// env.MADEIRA_RUNTIMES_AUTO_XAUDIO2 = 1 adds XAudio2 2.7 to the automatic fetch. Off by default.
    static var xaudio2Enabled: Bool { MadeiraConfig.flag("MADEIRA_RUNTIMES_AUTO_XAUDIO2", fallback: false) }

    /// One try a day for each part (a failed download is tried again the next day).
    static let retrySeconds: TimeInterval = 86_400

    private static var started = false
    private static var checking = false
    private static func removedKey(_ part: Part) -> String { "runtimes-auto-removed-" + part.rawValue }
    private static func triedKey(_ part: Part) -> String { "runtimes-auto-tried-" + part.rawValue }
    private static func log(_ line: String) { LogStore.shared.log("[runtimes-auto] " + line) }

    /// Settings › Runtimes › Remove: the player took the part out, so it is left out.
    static func noteRemoved(_ part: Part) { UserDefaults.standard.set(true, forKey: removedKey(part)) }

    /// Which parts to fetch now. Pure, so it can be reasoned about (and checked) apart from the app:
    /// `missing` are the parts not installed, `removed` the ones the player removed, `tried` when each
    /// was last tried.
    static func wanted(missing: Set<Part>, removed: Set<Part>, tried: [Part: TimeInterval], now: TimeInterval,
                       xaudio2: Bool, visualCpp: Bool) -> [Part] {
        Part.allCases.filter { part in
            guard missing.contains(part), !removed.contains(part) else { return false }
            if part == .xaudio2 && !xaudio2 { return false }
            if part == .visualCpp && !visualCpp { return false }
            let last = tried[part] ?? 0
            return now - last > retrySeconds || (last - now > retrySeconds && MadeiraConfig.flag("MADEIRA_HUNT2_CLOCK"))      // (hunt2-clock) also after the clock was ahead and is right again. Off: env.MADEIRA_HUNT2_CLOCK = 0
        }
    }

    /// Called once at app start (MadeiraApp). Does nothing but listen while the switch is off.
    static func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in check(reason: "active") }
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000_000)   // after setup had its chance to open
            check(reason: "start")
        }
    }

    static func check(reason: String) {
        guard enabled, !checking else { return }
        // Never under a session, and never behind setup's own Get Game Parts page.
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, LibraryModel.shared.current == nil,
              !OnboardingModel.shared.presented else { return }
        let vc = VCRedistModel.shared, mono = WineMonoModel.shared, xaudio = XAudio2Model.shared
        guard !vc.busy, !mono.busy, !xaudio.busy else { return }
        vc.refresh(); mono.refresh(); xaudio.refresh()

        var missing = Set<Part>()
        if !vc.complete { missing.insert(.visualCpp) }
        if !WineMonoModel.available { missing.insert(.wineMono) }
        if !xaudio.complete { missing.insert(.xaudio2) }
        let defaults = UserDefaults.standard
        // A part that is installed again (by hand) is no longer "removed".
        for part in Part.allCases where !missing.contains(part) { defaults.removeObject(forKey: removedKey(part)) }
        let removed = Set(Part.allCases.filter { defaults.bool(forKey: removedKey($0)) })
        var tried: [Part: TimeInterval] = [:]
        for part in Part.allCases { tried[part] = defaults.double(forKey: triedKey(part)) }
        let now = Date().timeIntervalSince1970
        let parts = wanted(missing: missing, removed: removed, tried: tried, now: now,
                           xaudio2: xaudio2Enabled, visualCpp: VCRedistModel.enabled)
        guard !parts.isEmpty else { return }

        // One look at the network path: only on a connection that is neither expensive nor constrained.
        checking = true
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            monitor.cancel()
            let usable = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            Task { @MainActor in
                checking = false
                guard usable else { log("\(reason): waiting for Wi-Fi (missing \(parts.map(\.rawValue).joined(separator: ",")))"); return }
                // The session and setup may have started while the path was read.
                guard wine_process_is_running() == 0, wineserver_is_running() == 0, LibraryModel.shared.current == nil,
                      !OnboardingModel.shared.presented else { return }
                log("\(reason): fetching \(parts.map(\.rawValue).joined(separator: ","))")
                for part in parts {
                    UserDefaults.standard.set(now, forKey: triedKey(part))
                    switch part {
                    case .visualCpp: VCRedistModel.shared.install()
                    case .wineMono: WineMonoModel.shared.install()
                    case .xaudio2: XAudio2Model.shared.install()
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
    }
}

// MARK: - DirectX extras: Microsoft's d3dx / d3dcompiler DLLs, per game (dx-natives)

// (dx-natives) Wine has its own d3dx9_NN, d3dx10_NN, d3dx11_NN and d3dcompiler_NN. A few games draw wrongly or
// stop on them and run on Microsoft's (what `winetricks d3dx9` is for on a PC). Nothing is bundled: Settings ›
// Runtimes downloads the same DirectX June 2010 package as XAudio2 above, checks its size and SHA-256, and keeps
// the wanted DLLs byte for byte in Documents/dxnative (x64) and Documents/dxnative-32 (x86).
// They are used ONLY by a game whose own config has env.MADEIRA_DX_NATIVES = 1: the bridge
// (madeira_overlay_dxnatives, WineProcessBridge.m) links them over Wine's for that session, and every other
// session links Wine's own again. The Settings row is shown unless env.MADEIRA_DX_NATIVES_ROW = 0 (madeira.cfg).
// Log tag: [dx-natives].

enum DXNativesPin {
    /// The newest DLL of each family (June 2010), about 10 MB for both architectures.
    static let defaults = ["d3dx9_43", "d3dx10_43", "d3dx11_43", "d3dcompiler_43"]
    static let required = "d3dx9_43.dll"
    static let families = ["d3dx9_", "d3dx10_", "d3dx11_", "d3dcompiler_"]

    /// `defaults` plus the names in env.MADEIRA_DX_NATIVES_SET (madeira.cfg), e.g. "d3dx9_36,d3dx9_42": the
    /// package also holds every older release. A name outside the four families is dropped.
    static func bases(extra: String?) -> [String] {
        var out = defaults
        for raw in (extra ?? "").split(whereSeparator: { ",; ".contains($0) }) {
            var name = raw.lowercased()
            if name.hasSuffix(".dll") { name.removeLast(4) }
            guard families.contains(where: { name.hasPrefix($0) && Int(name.dropFirst($0.count)) != nil }),
                  !out.contains(name) else { continue }
            out.append(name)
        }
        return out
    }
}

enum DXNativesInstaller {
    static func folder(_ arch: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(arch == "x86" ? "dxnative-32" : "dxnative", isDirectory: true)
    }

    /// The architecture and DLL base name a cabinet of the package holds ("Jun2010_d3dx9_43_x64.cab" ->
    /// ("x64", "d3dx9_43")); nil for a cabinet that is not one of the wanted ones.
    static func wanted(cabinet name: String, bases: [String]) -> (arch: String, base: String)? {
        let lower = name.lowercased()
        guard lower.hasSuffix(".cab") else { return nil }
        let stem = lower.dropLast(4)
        for arch in ["x64", "x86"] where stem.hasSuffix("_" + arch) {
            let body = stem.dropLast(arch.count + 1)
            if let base = bases.first(where: { body.hasSuffix("_" + $0) }) { return (arch, base) }
        }
        return nil
    }

    /// The wanted DLLs of both architectures. Throws unless d3dx9_43.dll was found for both.
    static func extract(installer: URL, bases: [String]) throws -> [String: [String: Data]] {
        let exe = try Data(contentsOf: installer, options: .alwaysMapped)
        guard exe.count > 0x40, exe[exe.startIndex] == 0x4D, exe[exe.startIndex + 1] == 0x5A else {
            throw VCRedistError.message("\(XAudio2Pin.fileName) is not a Windows program.")
        }
        var found: [String: [String: Data]] = ["x64": [:], "x86": [:]]
        func complete() -> Bool { found.values.allSatisfy { $0.count >= bases.count } }
        try exe.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let marker = Data("MSCF".utf8)
            var from = 0
            while !complete(), from < raw.count {
                guard let hit = exe.range(of: marker, in: exe.startIndex.advanced(by: from)..<exe.endIndex) else { break }
                let at = exe.distance(from: exe.startIndex, to: hit.lowerBound)
                var handle: OpaquePointer?
                guard madeira_cab_open(base + at, raw.count - at, &handle) == Int32(MADEIRA_CAB_OK), let outer = handle else {
                    from = at + 1
                    continue
                }
                defer { madeira_cab_close(outer) }
                let length = Int(madeira_cab_length(outer))
                for index in 0..<madeira_cab_file_count(outer) where !complete() {
                    guard let outerName = madeira_cab_file_name(outer, index),
                          let want = wanted(cabinet: String(cString: outerName), bases: bases) else { continue }
                    let dllName = want.base + ".dll"
                    guard found[want.arch]?[dllName] == nil else { continue }
                    let size = Int(madeira_cab_file_size(outer, index))
                    guard size >= 36, size <= 64 << 20 else { continue }
                    var payload = Data(count: size)
                    let rc = payload.withUnsafeMutableBytes { madeira_cab_extract(outer, index, $0.baseAddress, $0.count) }
                    guard rc == Int32(MADEIRA_CAB_OK) else {
                        throw VCRedistError.message("\(XAudio2Pin.fileName) is damaged (\(String(cString: madeira_cab_strerror(rc)))).")
                    }
                    guard payload.starts(with: marker) else { continue }
                    try payload.withUnsafeBytes { (inner: UnsafeRawBufferPointer) in
                        var innerHandle: OpaquePointer?
                        guard madeira_cab_open(inner.baseAddress, inner.count, &innerHandle) == Int32(MADEIRA_CAB_OK), let cab = innerHandle else { return }
                        defer { madeira_cab_close(cab) }
                        for entry in 0..<madeira_cab_file_count(cab) {
                            guard let stored = madeira_cab_file_name(cab, entry),
                                  String(cString: stored).lowercased() == dllName else { continue }
                            let bytes = Int(madeira_cab_file_size(cab, entry))
                            guard bytes > 0, bytes <= 16 << 20 else { throw VCRedistError.message("\(dllName) in the package has an impossible size.") }
                            var dll = Data(count: bytes)
                            let rc = dll.withUnsafeMutableBytes { madeira_cab_extract(cab, entry, $0.baseAddress, $0.count) }
                            guard rc == Int32(MADEIRA_CAB_OK) else {
                                throw VCRedistError.message("\(dllName) could not be unpacked (\(String(cString: madeira_cab_strerror(rc)))).")
                            }
                            try XAudio2Installer.check(dll, name: dllName, arch: want.arch)   // PE machine + a signature directory
                            found[want.arch]?[dllName] = dll
                            break
                        }
                    }
                }
                from = at + max(length, 1)
            }
        }
        for arch in ["x64", "x86"] where found[arch]?[DXNativesPin.required] == nil {
            throw VCRedistError.message("\(XAudio2Pin.fileName) did not hold \(DXNativesPin.required) for \(arch). Microsoft may have changed the package.")
        }
        return found
    }

    /// The DLL names a folder holds as PE files of its architecture.
    static func installedNames(_ arch: String) -> [String] {
        let dir = folder(arch)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.lowercased().hasSuffix(".dll") }.filter {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent($0), options: .alwaysMapped),
                  let facts = VCRedistInstaller.peFacts(data) else { return false }
            return facts.machine == (arch == "x86" ? 0x14c : 0x8664)
        }.sorted()
    }
}

/// (dx-natives-from-game) The same Microsoft DLLs, taken from the DirectX cabinets a game ships in its own folder, so its
/// player downloads nothing. In a game's own config:
///     env.MADEIRA_DX_NATIVES = 1
///     env.MADEIRA_DX_NATIVES_FROM = redist/directx9c: d3dx9_42,d3dcompiler_42
/// The folder is a path inside the game's folder. Before the game starts, each named DLL that is not in Documents/dxnative
/// (x64) or Documents/dxnative-32 (x86) yet is unpacked there from "<release>_<name>_<x64|x86>.cab"; the game's files are only
/// read. A DLL that is missing or damaged is left out and logged, and Wine's own stays. Off: env.MADEIRA_DX_NATIVES = 0.
enum DXNativesFromGame {
    static func parse(_ raw: String?) -> (folder: String, bases: [String])? {
        guard let raw, let colon = raw.firstIndex(of: ":") else { return nil }
        let folder = raw[..<colon].trimmingCharacters(in: .whitespaces)
        let parts = folder.split(separator: "/", omittingEmptySubsequences: false)
        guard !folder.contains("\\"), parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let names = raw[raw.index(after: colon)...].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard !names.isEmpty, names.count <= 8, names.allSatisfy({ name in
            DXNativesPin.families.contains { name.hasPrefix($0) && Int(name.dropFirst($0.count)) != nil }
        }) else { return nil }
        return (folder, names)
    }

    /// One DLL out of a cabinet that holds it directly; throws when the cabinet or the DLL is not right.
    static func dll(_ name: String, cabinet: URL, arch: String) throws -> Data {
        let bytes = try Data(contentsOf: cabinet, options: .alwaysMapped)
        guard bytes.count >= 36, bytes.count <= 64 << 20 else { throw VCRedistError.message("\(cabinet.lastPathComponent) has an impossible size.") }
        return try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var handle: OpaquePointer?
            let opened = madeira_cab_open(raw.baseAddress, raw.count, &handle)
            guard opened == Int32(MADEIRA_CAB_OK), let cab = handle else {
                throw VCRedistError.message("\(cabinet.lastPathComponent) could not be read (\(String(cString: madeira_cab_strerror(opened)))).")
            }
            defer { madeira_cab_close(cab) }
            for index in 0..<madeira_cab_file_count(cab) {
                guard let stored = madeira_cab_file_name(cab, index), String(cString: stored).lowercased() == name else { continue }
                let size = Int(madeira_cab_file_size(cab, index))
                guard size > 0, size <= 16 << 20 else { throw VCRedistError.message("\(name) in \(cabinet.lastPathComponent) has an impossible size.") }
                var out = Data(count: size)
                let rc = out.withUnsafeMutableBytes { madeira_cab_extract(cab, index, $0.baseAddress, $0.count) }
                guard rc == Int32(MADEIRA_CAB_OK) else {
                    throw VCRedistError.message("\(name) could not be unpacked (\(String(cString: madeira_cab_strerror(rc)))).")
                }
                try XAudio2Installer.check(out, name: name, arch: arch)   // PE machine + a signature directory
                return out
            }
            throw VCRedistError.message("\(cabinet.lastPathComponent) does not hold \(name).")
        }
    }

    /// `game`: the game's install folder. `into` gives the folder of an architecture. Returns the DLLs placed, "x86/d3dx9_42.dll".
    static func place(_ want: (folder: String, bases: [String]), game: URL, into: (String) -> URL, have: (String) -> [String],
                      log: (String) -> Void) -> [String] {
        let fm = FileManager.default
        let source = game.appendingPathComponent(want.folder, isDirectory: true)
        let cabinets = ((try? fm.contentsOfDirectory(atPath: source.path)) ?? []).sorted()
        var placed: [String] = []
        for arch in ["x86", "x64"] {
            let present = Set(have(arch).map { $0.lowercased() })
            for base in want.bases where !present.contains(base + ".dll") {
                guard let cabinet = cabinets.first(where: { DXNativesInstaller.wanted(cabinet: $0, bases: [base])?.arch == arch }) else {
                    log("\(arch) \(base): no cabinet for it in \(want.folder)"); continue
                }
                do {
                    let data = try dll(base + ".dll", cabinet: source.appendingPathComponent(cabinet), arch: arch)
                    let folder = into(arch)
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    #if canImport(Darwin)
                    var values = URLResourceValues(); values.isExcludedFromBackup = true
                    var marked = folder; try? marked.setResourceValues(values)
                    #endif
                    try data.write(to: folder.appendingPathComponent(base + ".dll"), options: .atomic)
                    placed.append(arch + "/" + base + ".dll")
                } catch { log("\(arch) \(base): not placed: \(error.localizedDescription)") }
            }
        }
        return placed
    }

    /// `gameConfig`: the game's own config text (GameProfile.text).
    @MainActor static func prepare(game: URL, gameConfig: String, label: String) {
        let config = GameProfile.parse(gameConfig)
        guard config["env.MADEIRA_DX_NATIVES"]?.trimmingCharacters(in: .whitespaces) == "1", let raw = config["env.MADEIRA_DX_NATIVES_FROM"] else { return }
        func log(_ text: String) { LogStore.shared.log("[dx-natives] \(label) " + text) }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else { log("not taken from the game's folder: a Wine session is running"); return }
        guard let want = parse(raw) else { log("not taken from the game's folder: the line could not be read"); return }
        let placed = place(want, game: game, into: DXNativesInstaller.folder, have: DXNativesInstaller.installedNames, log: log)
        log(placed.isEmpty ? "nothing new taken from \(want.folder)" : "taken from the game's own \(want.folder): \(placed.joined(separator: ", "))")
        DXNativesModel.shared.refresh()
    }
}

@MainActor final class DXNativesModel: ObservableObject {
    static let shared = DXNativesModel()

    /// The Settings row is shown; env.MADEIRA_DX_NATIVES_ROW = 0 hides it. (limbo-dx-natives, Dec 25 2026: it was hidden by
    /// default, so a game whose own list has env.MADEIRA_DX_NATIVES = 1 had no row to download Microsoft's files from.
    /// An app feature: on by default, rule 24f. The files are still used only by games with the line.)
    static var rowEnabled: Bool { MadeiraConfig.flag("MADEIRA_DX_NATIVES_ROW", fallback: true) }

    @Published private(set) var working: String?      // "Downloading…" / "Unpacking and checking…"
    @Published private(set) var names: [String] = []  // installed for both architectures
    @Published var error: String?

    private init() { refresh() }

    var busy: Bool { working != nil }
    var complete: Bool { names.contains(DXNativesPin.required) }
    var status: String { working ?? (complete ? "Installed (\(names.count) files)" : "Not installed") }

    private func log(_ line: String) { LogStore.shared.log("[dx-natives] " + line) }

    func refresh() {
        let x86 = Set(DXNativesInstaller.installedNames("x86"))
        names = DXNativesInstaller.installedNames("x64").filter { x86.contains($0) }
    }

    func install() {
        guard !busy else { return }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, LibraryModel.shared.current == nil else {
            error = "A session is running. Try again when it has ended."; return
        }
        error = nil
        working = "Downloading…"
        let bases = DXNativesPin.bases(extra: MadeiraConfig.get("env.MADEIRA_DX_NATIVES_SET"))   // more d3dx / d3dcompiler names for DirectX extras to keep besides the four newest, e.g. d3dx9_36,d3dx9_42 (madeira.cfg; install again after changing it)
        log("install: \(bases.joined(separator: ", ")) from Microsoft's DirectX June 2010 package, \(XAudio2Pin.megabytes) MB")
        Task { [weak self] in
            guard let self else { return }
            do {
                let file = try await Self.download()
                self.working = "Unpacking and checking…"
                let files = try await Task.detached(priority: .userInitiated) {
                    try DXNativesInstaller.extract(installer: file, bases: bases)
                }.value
                for (arch, dlls) in files {
                    try VCRedistInstaller.install(dlls, into: DXNativesInstaller.folder(arch))
                    self.log("\(arch): \(dlls.keys.sorted().joined(separator: ", ")) placed in \(DXNativesInstaller.folder(arch).lastPathComponent)")
                }
                try? FileManager.default.removeItem(at: file)
                self.working = nil
                self.refresh()
                if self.complete { self.log("installed; used only by a game whose config has env.MADEIRA_DX_NATIVES = 1") }
                else { self.fail("The DLLs were placed, but reading them back failed. Export the log.") }
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    /// The same package, pin and kept file name as XAudio2Model's download.
    private static func download() async throws -> URL {
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("madeira-" + XAudio2Pin.fileName)
        func verified(_ url: URL) -> Bool {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), (attrs[.size] as? Int64) == XAudio2Pin.bytes else { return false }
            return (try? WineMonoInstaller.sha256(of: url)) == XAudio2Pin.sha256
        }
        if verified(kept) { return kept }
        let (temp, response) = try await URLSession.shared.download(from: XAudio2Pin.url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, response.url?.scheme == "https" else {
            try? FileManager.default.removeItem(at: temp)
            throw VCRedistError.message("Microsoft's download server did not send the package.")
        }
        try? FileManager.default.removeItem(at: kept)
        try FileManager.default.moveItem(at: temp, to: kept)
        guard verified(kept) else {
            try? FileManager.default.removeItem(at: kept)
            throw VCRedistError.message("The download does not match its pinned size and SHA-256. Nothing was installed.")
        }
        return kept
    }

    /// Removes both folders. Games with the line go back to Wine's own DLLs at their next start.
    func remove() {
        guard !busy, wine_process_is_running() == 0, wineserver_is_running() == 0 else { return }
        for arch in ["x64", "x86"] { try? FileManager.default.removeItem(at: DXNativesInstaller.folder(arch)) }
        refresh()
        error = nil
        log("removed")
    }

    private func fail(_ message: String) {
        working = nil
        error = message
        log("failed: " + message)
    }
}

struct DXNativesSettingsSection: View {
    @ObservedObject private var model = DXNativesModel.shared
    @State private var confirmRemove = false

    var body: some View {
        Section {
            LabeledContent("d3dx 9 / 10 / 11 and D3DCompiler", value: model.status)
            if model.busy { ProgressView() }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
            if !model.busy {
                Button { model.install() } label: {
                    Label(model.complete ? "Install again" : (model.error == nil ? "Download and install" : "Try Again"),
                          systemImage: "arrow.down.circle")
                }
                .padRow("rt-dxnatives-install") { model.install() }
                if model.complete {
                    Button("Remove DirectX extras", role: .destructive) { confirmRemove = true }
                        .padRow("rt-dxnatives-remove") { confirmRemove = true }
                }
            }
        } header: {
            Text("DirectX extras (per game)")
        } footer: {
            Text("A few games draw wrongly or stop on Wine's own d3dx files and run on Microsoft's. Madeira downloads Microsoft's DirectX June 2010 package (about \(XAudio2Pin.megabytes) MB) and keeps only those files on this device. A game uses them only when its own config has the line env.MADEIRA_DX_NATIVES = 1. Microsoft's licence terms for the package apply to the files.")
        }
        .confirmationDialog("Remove DirectX extras?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { model.remove() }
        } message: {
            Text("Games with the line go back to Wine's own files at their next start.")
        }
        .onAppear { model.refresh() }
    }
}

// MARK: - NVIDIA PhysX System Software, per game (physx-parts)

// (physx-parts) A Windows PC that has ever had a GeForce driver or a PhysX game has NVIDIA's PhysX System
// Software: PhysXLoader.dll and the engine DLLs under Program Files (x86)\NVIDIA Corporation\PhysX, found
// through the registry. A Steam game gets it from its install scripts (DockInstallers) and a GOG game from
// GOG's redistributables (GOGSetup); a game from anywhere else has nothing, and stops with PhysXLoader.dll
// missing or a "general protection fault". Nothing is bundled: Settings > Runtimes downloads NVIDIA's own
// two installers from NVIDIA's download server, checks each one's size and SHA-256, and keeps them in
// Documents/physx. They are run ONLY for a game whose own config has
//     env.MADEIRA_PHYSX = 1          (System Software 9.21.0713: PhysX SDK 2.7.1, 2.7.3 to 2.8.4, 3.x), or
//     env.MADEIRA_PHYSX_LEGACY = 1   (Legacy 9.13.0604: SDK 2.7.0 and older, 2.7.2: games up to about 2007)
// once per prefix, silently, before the game, by the same batch lines GOG's installers use (GOGSetup.batchLines,
// result files in C:\madeira-games\gog-setup; a failed installer is not run again until "Run again" in Settings).
// The Settings row is shown unless env.MADEIRA_PHYSX_ROW = 0 (madeira.cfg). Log tag: [physx-parts].

enum PhysXPin {
    struct Package: Sendable {
        let id: String          // the result file's name (GOGSetup.resultPath)
        let name: String
        let fileName: String
        let url: URL
        let sha256: String
        let bytes: Int64
        let arguments: String   // silent install
        let switchName: String  // the game's config line that asks for it
        var isPackage: Bool { fileName.lowercased().hasSuffix(".msi") }
    }
    /// NVIDIA PhysX System Software 9.21.0713 (2021): a 7-Zip self-extractor that runs NVIDIA's setup.exe.
    static let system = Package(
        id: "madeira-physx-system", name: "NVIDIA PhysX System Software 9.21.0713",
        fileName: "PhysX_9.21.0713_SystemSoftware.exe",
        url: URL(string: "https://us.download.nvidia.com/Windows/9.21.0713/PhysX_9.21.0713_SystemSoftware.exe")!,
        sha256: "26d62c5c347c15cb27c3be92bf10706113511b48b28aecc09f61ee58b3b62778", bytes: 27_152_680,
        arguments: "/s", switchName: "env.MADEIRA_PHYSX")
    /// NVIDIA PhysX Legacy System Software 9.13.0604 (2013): a Windows Installer package.
    static let legacy = Package(
        id: "madeira-physx-legacy", name: "NVIDIA PhysX Legacy System Software 9.13.0604",
        fileName: "PhysX-9.13.0604-SystemSoftware-Legacy.msi",
        url: URL(string: "https://us.download.nvidia.com/Windows/9.13.0604/PhysX-9.13.0604-SystemSoftware-Legacy.msi")!,
        sha256: "2b78df4a9004f5c4220d62c363709e5ac5e2e58df9f2284df0254cbfa4970d91", bytes: 20_154_368,
        arguments: "/qn", switchName: "env.MADEIRA_PHYSX_LEGACY")
    static let all = [system, legacy]
    static var megabytes: Int { Int((all.reduce(Int64(0)) { $0 + $1.bytes } + 500_000) / 1_000_000) }
}

enum PhysXInstaller {
    /// Where the two installers are kept on the device.
    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("physx", isDirectory: true)
    }
    /// Where a session sees them: C:\madeira-games\physx.
    static let windowsFolder = "C:\\madeira-games\\physx"

    static func keptURL(_ package: PhysXPin.Package) -> URL { folder.appendingPathComponent(package.fileName) }

    /// The kept file has the pinned size (its SHA-256 was checked when it was downloaded).
    static func kept(_ package: PhysXPin.Package) -> Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: keptURL(package).path)
        return (attrs?[.size] as? Int64) == package.bytes
    }

    /// "1" and nothing else asks for a package (the game's own config text, GameProfile.text).
    static func wanted(gameConfig: String) -> [PhysXPin.Package] {
        let own = GameProfile.parse(gameConfig)
        return PhysXPin.all.filter { own[$0.switchName]?.trimmingCharacters(in: .whitespaces) == "1" }
    }

    /// The batch lines that install what the game's config asks for and this prefix does not have yet, or nil.
    /// The lines are GOGSetup's, with their labels renamed so a GOG game's own lines can stand beside them.
    /// `log` gets one line for each thing left out, so a missing download is said, not silent.
    static func setupBatch(gameConfig: String, drive: URL, hasMsiexec: Bool, log: (String) -> Void) -> String? {
        let asked = wanted(gameConfig: gameConfig)
        guard !asked.isEmpty else { return nil }
        var programs: [GOGSetupProgram] = []
        for package in asked {
            guard GOGSetup.state(package.id, drive: drive) == .pending else { continue }   // done, or failed once: not again
            guard kept(package) else { log("\(package.switchName) = 1 but \(package.fileName) is not downloaded (Settings > Runtimes > PhysX)"); continue }
            if package.isPackage && !hasMsiexec { log("\(package.fileName) needs Windows Installer (msiexec.exe), which this build does not carry"); continue }
            guard place(package, drive: drive) else { log("could not place \(package.fileName) in \(windowsFolder)"); continue }
            programs.append(GOGSetupProgram(id: package.id, name: package.name, executable: package.fileName, arguments: package.arguments))
        }
        let lines = GOGSetup.batchLines(programs, folder: windowsFolder, drive: drive)
        guard !lines.isEmpty else { return nil }
        log("this start runs \(programs.map(\.executable).joined(separator: ", "))")
        return lines.map { $0.replacingOccurrences(of: "gogsetup", with: "physxsetup") }.joined(separator: "\r\n")
    }

    /// The installer inside drive_c: a hard link to the kept file where the volume allows it, else a copy.
    static func place(_ package: PhysXPin.Package, drive: URL) -> Bool {
        let fm = FileManager.default
        let dir = drive.appendingPathComponent("madeira-games/physx", isDirectory: true)
        let target = dir.appendingPathComponent(package.fileName)
        if ((try? fm.attributesOfItem(atPath: target.path))?[.size] as? Int64) == package.bytes { return true }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.removeItem(at: target)
            do { try fm.linkItem(at: keptURL(package), to: target) } catch { try fm.copyItem(at: keptURL(package), to: target) }
            return true
        } catch { return false }
    }
}

@MainActor final class PhysXModel: ObservableObject {
    static let shared = PhysXModel()

    /// The Settings row is shown; env.MADEIRA_PHYSX_ROW = 0 hides it. (physx-row-on, Dec 25 2026: it was hidden
    /// by default, so a game whose own list has env.MADEIRA_PHYSX = 1 logged "not downloaded (Settings > Runtimes
    /// > PhysX)" and the player had no row to download from. An app feature: on by default, rule 24f.)
    static var rowEnabled: Bool { MadeiraConfig.flag("MADEIRA_PHYSX_ROW", fallback: true) }

    @Published private(set) var working: String?
    @Published private(set) var complete = false
    @Published var error: String?

    private init() { refresh() }

    var busy: Bool { working != nil }
    var status: String { working ?? (complete ? "Downloaded" : "Not downloaded") }

    private func log(_ line: String) { LogStore.shared.log("[physx-parts] " + line) }

    func refresh() { complete = PhysXPin.all.allSatisfy { PhysXInstaller.kept($0) } }

    func install() {
        guard !busy else { return }
        error = nil
        working = "Downloading…"
        log("download: \(PhysXPin.all.map(\.fileName).joined(separator: ", ")) from NVIDIA, \(PhysXPin.megabytes) MB")
        Task { [weak self] in
            guard let self else { return }
            do {
                for package in PhysXPin.all where !PhysXInstaller.kept(package) {
                    self.working = "Downloading \(package.fileName)…"
                    try await Self.download(package)
                    self.log("\(package.fileName): kept, size and SHA-256 match")
                }
                self.working = nil
                self.refresh()
                self.log("downloaded; run only for a game whose config has env.MADEIRA_PHYSX = 1 or env.MADEIRA_PHYSX_LEGACY = 1")
            } catch {
                self.working = nil
                self.error = error.localizedDescription
                self.log("failed: " + error.localizedDescription)
            }
        }
    }

    private static func download(_ package: PhysXPin.Package) async throws {
        let (temp, response) = try await URLSession.shared.download(from: package.url)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, response.url?.scheme == "https" else {
            throw VCRedistError.message("NVIDIA's download server did not send \(package.fileName).")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: temp.path))?[.size] as? Int64
        let sum = try WineMonoInstaller.sha256(of: temp)
        guard size == package.bytes, sum == package.sha256 else {
            throw VCRedistError.message("\(package.fileName) does not match its pinned size and SHA-256. Nothing was kept.")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: PhysXInstaller.folder, withIntermediateDirectories: true)
        let kept = PhysXInstaller.keptURL(package)
        try? fm.removeItem(at: kept)
        try fm.moveItem(at: temp, to: kept)
    }

    /// Forgets that the installers ran (or failed) in this prefix: the next start of a game with the line runs them again.
    func runAgain() {
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else { error = "A session is running. Try again when it has ended."; return }
        GOGSetup.forget(PhysXPin.all.map(\.id), drive: LibraryModel.drive)
        log("results forgotten; the installers run again at the next start of a game with the line")
    }

    /// Removes the kept installers. What they installed in the prefix stays.
    func remove() {
        guard !busy, wine_process_is_running() == 0, wineserver_is_running() == 0 else { return }
        try? FileManager.default.removeItem(at: PhysXInstaller.folder)
        try? FileManager.default.removeItem(at: LibraryModel.drive.appendingPathComponent("madeira-games/physx", isDirectory: true))
        refresh()
        error = nil
        log("removed the kept installers")
    }
}

struct PhysXSettingsSection: View {
    @ObservedObject private var model = PhysXModel.shared
    @State private var confirmRemove = false

    var body: some View {
        Section {
            LabeledContent("NVIDIA PhysX installers", value: model.status)
            if model.busy { ProgressView() }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
            if !model.busy {
                if !model.complete {
                    Button { model.install() } label: {
                        Label(model.error == nil ? "Download" : "Try Again", systemImage: "arrow.down.circle")
                    }
                    .padRow("rt-physx-install") { model.install() }
                } else {
                    Button("Run again at the next start") { model.runAgain() }
                        .padRow("rt-physx-again") { model.runAgain() }
                    Button("Remove PhysX installers", role: .destructive) { confirmRemove = true }
                        .padRow("rt-physx-remove") { confirmRemove = true }
                }
            }
        } header: {
            Text("PhysX (per game)")
        } footer: {
            Text("Some games need NVIDIA's PhysX System Software and stop without it. Madeira downloads NVIDIA's two installers (about \(PhysXPin.megabytes) MB) and keeps them on this device. They are run once, before the game, only for a game whose own config has the line env.MADEIRA_PHYSX = 1 (most PhysX games) or env.MADEIRA_PHYSX_LEGACY = 1 (games up to about 2007). NVIDIA's licence terms apply to the software.")
        }
        .confirmationDialog("Remove PhysX installers?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { model.remove() }
        } message: {
            Text("What they already installed stays. Games with the line run without the installers until they are downloaded again.")
        }
        .onAppear { model.refresh() }
    }
}
