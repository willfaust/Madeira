// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// Madeira Dock: "Steam starts" (Game details › Steam). Madeira can start only one
/// 32-bit program per session, so a game whose 32-bit launcher starts the game
/// (Fallout: New Vegas's FalloutNVLauncher.exe) ends the session at the launcher's
/// Play: the game's code is never made executable. With a program chosen here, the
/// program Steam's launch entry names is kept beside it as "<name>.madeira-launcher"
/// and a copy of the chosen program takes its name, so Valve's client (which still
/// starts the game and checks ownership) starts the game itself. Without a choice
/// the kept launcher is put back. Both happen at a Dock start, while no session runs.
///
/// A Unity game finds its data by its own file name ("7DaysToDie.exe" reads
/// "7DaysToDie_Data"), so its copy under the launcher's name ("7dLauncher.exe") would
/// look for "7dLauncher_Data" and stop with "Data folder not found". For a chosen
/// program with a "<name>_Data" folder beside it, the swap adds a link named after the
/// launcher that points at that folder (relative, so it survives the app container
/// moving). Only a link Madeira made is ever removed; a real folder is never touched.
/// Switch: env.MADEIRA_DOCK_START_UNITY_DATA = 0 (no link).
///
/// (dock-start-dll-links-1) A chosen program that lives in another folder than the launcher
/// (Halo MCC: MCC/Binaries/Win64/MCC-Win64-Shipping.exe over mcclauncher.exe) cannot find its
/// own DLLs from the launcher's folder (log: c0000135, steam_api64.dll, EOSSDK, bink2w64 ... missing).
/// The swap then also links each ".dll" of the program's folder into the launcher's folder
/// (relative symbolic links, never over an existing file), listed in "<launcher>.madeira-dlllinks";
/// a restore removes exactly those links. Switch: env.MADEIRA_DOCK_START_DLL_LINKS = 0 (no links).
enum DockStartProgram {
    /// The launcher's file while a copy of the chosen program has its name. Not an
    /// .exe, so the Program picker does not list it.
    static let keptSuffix = ".madeira-launcher"
    private static let key = "MadeiraDockStartProgram"

    /// Games whose Steam launch entry starts a program that cannot work here, and the
    /// program to start instead until the player picks another (Game details › Steam).
    /// Rust (252490): Rust.exe starts Easy Anti-Cheat, which does not run here; RustClient.exe
    /// is the game (servers that do not require EAC). Assetto Corsa (244210): AssettoCorsa.exe
    /// is a .NET launcher (no Wine Mono: exit -1); acs.exe is the game (32-bit). Ideas from a
    /// community fork; not device-tested. A program missing from the folder fails in apply()
    /// and leaves Steam's own in place, as for any choice.
    /// Baldur's Gate 3 (1086940): bin/bg3_dx11.exe starts the game without Larian's launcher
    /// (LariLauncher.exe, a .NET + CefSharp program that stops at start here); Madeira Dock
    /// reached the main menu this way on the iPad, 0.2.101 (bg3-dock-bg3dx11). Off switch: pick
    /// "Steam's choice" in Game details > Steam (stored as the player's own choice).
    /// (ck3-own-program, Dec 25 2026) Crusader Kings III (1158310): Steam's entry is Paradox's launcher
    /// (launcher/dowser.exe), which first runs its own installer; that installer stops at "Error 0x80070583: Failed to
    /// create wixstdba main window", then "[CRITICAL] Failed to install Paradox Launcher" and dowser.exe exit code 1
    /// before any window (0.3.4 (304) iPhone19,4, two Get Help reports Dec 25). binaries/ck3.exe is the game; its
    /// DLLs come along by the DLL links above. Not device-tested. Off: pick "Steam's choice".
    static let recommended: [Int: String] = [252490: "RustClient.exe", 244210: "acs.exe",
                                             1086940: "bin/bg3_dx11.exe", 1158310: "binaries/ck3.exe"]
    /// (dock-eac-offline-2) Easy Anti-Cheat games whose own game exe starts without EAC when it is started
    /// directly (offline play only: no online matches). EAC's bootstrapper cannot run here (it asks for memory at
    /// 0x700100000000 and up, which iOS cannot give; Halo run 4 log, DroidDeck #1197). Elden Ring (1245620):
    /// Steam's launch entry is believed to be start_protected_game.exe (unchecked); the game is believed to be Game/eldenring.exe (the launcher's own folder, unchecked; a wrong path only makes apply() fail before touching any file). Same idea as
    /// DroidDeck PR #1039 (reads EasyAntiCheat/Settings.json); written here without its code. Not device-tested.
    /// Off: env.MADEIRA_DOCK_START_EAC_OFFLINE = 0, or pick Steam's own program.
    static let eacOffline: [Int: String] = [1245620: "Game/eldenring.exe"]
    /// (dock-eac-entry-2) Easy Anti-Cheat games whose Steam launch configuration has its own entry for the game without
    /// EAC, started by Valve's client in the game's own folder with that entry's own arguments (Steam's "Play ... Anti-Cheat
    /// Disabled" choice on Windows). Madeira Dock asks Valve's client for that entry instead of the default one, so Steam keeps
    /// running and no file is swapped. Halo MCC (976730): the default entry is mcclauncher.exe (EAC: "Failed to initialize Wine
    /// helper buffer", run 4 log); the game exe MCC/Binaries/Win64/MCC-Win64-Shipping.exe needs its own folder's DLLs (run 2:
    /// c0000135) and quits with exit code 1 when started without Steam (run 3; cause unproven). Offline play only.
    /// Matched by program path (case and slash direction ignored); no match = Steam's default entry, as before.
    /// Off: env.MADEIRA_DOCK_EAC_ENTRY = 0. Not device-tested.
    static let eacOfflineEntry: [Int: String] = [976730: "mcc/binaries/win64/mcc-win64-shipping.exe"]
    /// Set by the app at start (MadeiraApp.init) to read env.MADEIRA_DOCK_EAC_ENTRY (Foundation-only file, see above).
    nonisolated(unsafe) static var eacEntryEnabled: () -> Bool = { true }
    /// The launch entry index (config.launch key) of `appID`'s no-EAC entry among `entries` (index, executable as Steam
    /// spells it), or nil when the game has none listed, the switch is off, or no entry names that program.
    static func eacOfflineEntryIndex(_ appID: Int, entries: [(index: UInt32?, executable: String)]) -> UInt32? {
        guard eacEntryEnabled(), let want = eacOfflineEntry[appID] else { return nil }
        func norm(_ path: String) -> String {
            var p = path.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\", with: "/").lowercased()
            while p.hasPrefix("./") { p.removeFirst(2) }
            while p.hasPrefix("/") { p.removeFirst() }
            return p
        }
        return entries.first(where: { $0.index != nil && norm($0.executable) == want })?.index
    }
    /// Set by the app at start (MadeiraApp.init) to read env.MADEIRA_DOCK_START_EAC_OFFLINE; this file stays
    /// Foundation-only so the host check (tests/host/check-dock-start-program.py) compiles it alone.
    nonisolated(unsafe) static var eacOfflineEnabled: () -> Bool = { true }
    private static func recommendation(_ appID: Int) -> String? {
        if let own = recommended[appID] { return own }
        return eacOfflineEnabled() ? eacOffline[appID] : nil
    }
    /// (dock-keep-launcher) Launchers a game cannot start without, so no program takes their place: PlayGTAV.exe opens the
    /// Rockstar Games Launcher, and GTA V Enhanced started without it closes with its own box ("ERR_NO_LAUNCHER: Please run
    /// Grand Theft Auto V using Rockstar Games Launcher"). A choice stored before counts as Steam's own program, which puts a
    /// kept launcher back. Off: env.MADEIRA_DOCK_KEEP_LAUNCHER = 0.
    static let neededLaunchers: Set<String> = ["playgtav.exe"]
    static func usable(_ program: String?, launcher: String, keepLauncher: Bool) -> String? {
        let name = launcher.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map { $0.lowercased() } ?? ""
        return keepLauncher && neededLaunchers.contains(name) ? nil : program
    }

    /// Stored for a recommended game when the player picks Steam's own program, so the
    /// recommendation does not come back.
    static let steamOwn = ""

    /// The program (relative to the install folder, "FalloutNV.exe") Steam's launch
    /// entry is swapped for; nil: Steam's own. A game in `recommended` that the player
    /// never chose for gets its recommended program.
    static func chosen(_ appID: Int, defaults: UserDefaults = .standard) -> String? {
        let all = defaults.dictionary(forKey: key) as? [String: String]
        guard let stored = all?[String(appID)] else { return recommendation(appID) }
        return stored == steamOwn ? nil : stored
    }

    static func setChosen(_ appID: Int, _ program: String?, defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        all[String(appID)] = program ?? (recommendation(appID) != nil ? steamOwn : nil)
        defaults.set(all, forKey: key)
    }

    enum Outcome: Equatable {
        /// Nothing to do: no choice and nothing kept, or the copy is already in place.
        case unchanged
        /// The launcher was kept and the chosen program copied in its place.
        case swapped
        /// The same, for a Unity program: plus a link to its data folder under the
        /// launcher's name (the text names the link and where it points).
        case swappedUnity(String)
        /// The kept launcher was put back.
        case restored
        case failed(String)
    }

    /// Puts the chosen program (nil: none) in place of `launcher`, the program Steam's
    /// launch entry names; both are relative to `folder`, the game's install folder.
    static func apply(launcher: String, program: String?, folder: URL, dllLinks: Bool = false, unityData: Bool = true,
                      files: FileManager = .default) -> Outcome {
        guard safe(launcher) else { return .failed("Steam's launch entry \(launcher) is outside the game's folder") }
        let target = folder.appendingPathComponent(launcher)
        let kept = URL(fileURLWithPath: target.path + keptSuffix)
        let swapping = program.map { $0.lowercased() != launcher.lowercased() } ?? false
        do {
            guard swapping, let program else {
                // No choice (or Steam's own program): the kept launcher goes back, and a
                // data link Madeira made for a Unity copy goes with it.
                try? removeDllLinks(for: target, files: files)
                let unlinked = try removeDataLink(for: target, files: files)
                guard files.fileExists(atPath: kept.path) else { return unlinked ? .restored : .unchanged }
                if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
                try files.moveItem(at: kept, to: target)
                return .restored
            }
            guard safe(program) else { return .failed("\(program) is outside the game's folder") }
            let source = folder.appendingPathComponent(program)
            guard files.fileExists(atPath: source.path) else { return .failed("\(program) is not in the game's folder") }
            var copied = true
            if files.fileExists(atPath: target.path) {
                if files.fileExists(atPath: kept.path) {
                    // Already swapped: a copy of this program, or of an earlier choice.
                    if files.contentsEqual(atPath: target.path, andPath: source.path) {
                        copied = false
                    } else {
                        try files.removeItem(at: target)
                    }
                } else {
                    try files.moveItem(at: target, to: kept)
                }
            }
            if copied { try files.copyItem(at: source, to: target) }
            try linkDlls(of: source, for: target, enabled: dllLinks, files: files)
            switch try linkData(of: source, for: target, enabled: unityData, files: files) {
            case .linked(let note): return .swappedUnity(note)
            case .removed: return .swapped
            case .none: return copied ? .swapped : .unchanged
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static let linksSuffix = ".madeira-dlllinks"

    /// Links the ".dll" files beside `source` into the folder of `target` (when the two folders differ),
    /// skipping any name that already exists there. Earlier links of ours are removed first.
    private static func linkDlls(of source: URL, for target: URL, enabled: Bool, files: FileManager) throws {
        try removeDllLinks(for: target, files: files)
        let from = source.deletingLastPathComponent().standardizedFileURL
        let into = target.deletingLastPathComponent().standardizedFileURL
        guard enabled, from.path != into.path else { return }
        var made: [String] = []
        // A failure part-way still lists the links made so far, so a restore removes them.
        defer {
            if !made.isEmpty { try? made.joined(separator: "\n").write(toFile: target.path + linksSuffix, atomically: true, encoding: .utf8) }
        }
        for name in try files.contentsOfDirectory(atPath: from.path).sorted() where name.lowercased().hasSuffix(".dll") {
            let link = into.appendingPathComponent(name)
            if files.fileExists(atPath: link.path) || isLink(link, files: files) { continue }
            try files.createSymbolicLink(atPath: link.path,
                                         withDestinationPath: relativePath(from: into, to: from.appendingPathComponent(name)))
            made.append(name)
        }
    }

    /// Takes out the links listed in "<launcher>.madeira-dlllinks" (only symbolic links, only plain names).
    private static func removeDllLinks(for target: URL, files: FileManager) throws {
        let list = target.path + linksSuffix
        guard let text = try? String(contentsOfFile: list, encoding: .utf8) else { return }
        let dir = target.deletingLastPathComponent()
        for name in text.split(separator: "\n") where !name.contains("/") && !name.hasPrefix(".") {
            let link = dir.appendingPathComponent(String(name))
            if isLink(link, files: files) { try files.removeItem(at: link) }
        }
        try files.removeItem(atPath: list)
    }

    private enum DataLink { case none, removed, linked(String) }

    /// "<name>_Data" beside a program ("bin/7DaysToDie.exe" -> "bin/7DaysToDie_Data").
    static func dataFolder(of program: URL) -> URL {
        program.deletingLastPathComponent()
            .appendingPathComponent(program.deletingPathExtension().lastPathComponent + "_Data")
    }

    private static func isLink(_ url: URL, files: FileManager) -> Bool {
        (try? files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    /// Takes out the data link next to `target` when Madeira made it (a link, never a folder).
    private static func removeDataLink(for target: URL, files: FileManager) throws -> Bool {
        let link = dataFolder(of: target)
        guard isLink(link, files: files) else { return false }
        try files.removeItem(at: link)
        return true
    }

    /// Makes "<launcher>_Data" a link to the chosen program's Unity data folder, or takes
    /// out a link left from an earlier choice when this program has none (or with the
    /// switch off). A real "<launcher>_Data" folder is left as it is.
    private static func linkData(of source: URL, for target: URL, enabled: Bool, files: FileManager) throws -> DataLink {
        let data = dataFolder(of: source)
        let link = dataFolder(of: target)
        var isDirectory: ObjCBool = false
        guard enabled, files.fileExists(atPath: data.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return try removeDataLink(for: target, files: files) ? .removed : .none
        }
        let destination = relativePath(from: link.deletingLastPathComponent(), to: data)
        let name = link.lastPathComponent
        if isLink(link, files: files) {
            if (try? files.destinationOfSymbolicLink(atPath: link.path)) == destination {
                return .linked("\(name) -> \(destination) kept")
            }
            try files.removeItem(at: link)
        } else if files.fileExists(atPath: link.path) {
            // The launcher has a data folder of its own (a Unity launcher): not ours to change.
            return .linked("\(name) is a real folder, left as it is")
        }
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
        return .linked("\(name) -> \(destination)")
    }

    /// `to` relative to the folder `from` ("7DaysToDie_Data", "../bin/Game_Data").
    static func relativePath(from: URL, to: URL) -> String {
        let a = from.standardizedFileURL.pathComponents
        let b = to.standardizedFileURL.pathComponents
        var shared = 0
        while shared < a.count, shared < b.count, a[shared] == b[shared] { shared += 1 }
        let ups = Array(repeating: "..", count: a.count - shared)
        return (ups + b[shared...]).joined(separator: "/")
    }

    /// A relative path that stays inside the folder.
    private static func safe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }
}
