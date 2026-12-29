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
///
/// (dock-start-helper) A program that must run from its own folder (Lords of the Fallen) is not copied: a small Windows
/// program (build/start-helper) takes the launcher's name and starts it where it is. See `helperPrograms`.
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
    /// (dock-start-helper) Easy Anti-Cheat games the player can start offline without it, whose own program must stay in its own
    /// folder. OFF until the player turns it on (Game details > Steam > "Play offline without Easy Anti-Cheat", or that program
    /// under "Steam starts"); offline play only. Lords of the Fallen (2023, 1501750): Steam starts LOTF2.exe, which starts Easy
    /// Anti-Cheat; the game is LOTF2/Binaries/Win64/LOTF2-Win64-Shipping.exe, an Unreal program that finds its project and
    /// content from its own folder, so a copy in the game's root loses them. CrossOver's tip page for the game and players'
    /// guides start the same program in that folder. The launcher is kept as for any choice and a small helper takes its name;
    /// the game's program and the Easy Anti-Cheat files are not touched. Idea: "call me L" (twentyrru). Not device-tested.
    /// Off: Steam's choice; env.MADEIRA_DOCK_START_HELPER = 0 copies the program as for any other game (and hides the switch).
    static let helperPrograms: [Int: String] = [1501750: "LOTF2/Binaries/Win64/LOTF2-Win64-Shipping.exe"]
    /// Set by the app at start (MadeiraApp.init) to read env.MADEIRA_DOCK_START_HELPER (Foundation-only file, see below).
    nonisolated(unsafe) static var helperEnabled: () -> Bool = { true }
    /// The program Game details offers to start offline for `appID`; nil: none, or the switch is off.
    static func offlineOffer(_ appID: Int) -> String? { helperEnabled() ? helperPrograms[appID] : nil }
    /// Whether `program` is the one the helper starts for `appID`.
    static func usesHelper(_ appID: Int, _ program: String?) -> Bool {
        guard let own = offlineOffer(appID), let program else { return false }
        return program.replacingOccurrences(of: "\\", with: "/").lowercased() == own.lowercased()
    }
    /// Set by the app at start (MadeiraApp.init) to read env.MADEIRA_DOCK_START_EAC_OFFLINE; this file stays
    /// Foundation-only so the host check (tests/host/check-dock-start-program.py) compiles it alone.
    nonisolated(unsafe) static var eacOfflineEnabled: () -> Bool = { true }
    /// (paradox-own-program) Games Steam starts through Paradox's launcher (dowser.exe). It first installs the launcher with
    /// msiexec, which fails here, so no window comes ("Encountered installation error: exec: "msiexec": executable file not
    /// found in %PATH%", "Failed to install Paradox Launcher", dowser.exe exit code 1; Prison Architect 0.3.23, Cities:
    /// Skylines Dec 22, and Crusader Kings III above). The file beside it, launcher-settings.json, names the game's own
    /// program ("exePath", relative to that file), so every such game starts it unless the player picks another. Found at
    /// each Dock start (noteParadox) and stored, so Game details and Get Help show it too.
    /// Off: env.MADEIRA_DOCK_START_PARADOX = 0, or pick "Steam's choice" in Game details > Steam once it has been found.
    nonisolated(unsafe) static var paradoxEnabled: () -> Bool = { true }
    static let paradoxLauncher = "dowser.exe"
    private static let paradoxKey = "MadeiraDockStartParadox"

    /// The game's own program (relative to `folder`) named by the launcher-settings.json beside Paradox's launcher;
    /// nil: another launcher, no such file, or a program that is not an .exe inside the game's folder.
    static func paradoxProgram(launcher: String?, folder: URL, files: FileManager = .default) -> String? {
        guard let launcher = launcher?.replacingOccurrences(of: "\\", with: "/"), safe(launcher),
              launcher.split(separator: "/").last?.lowercased() == paradoxLauncher else { return nil }
        let base = launcher.split(separator: "/").dropLast().map(String.init)
        let settings = (base + ["launcher-settings.json"]).reduce(folder) { $0.appendingPathComponent($1) }
        guard let data = files.contents(atPath: settings.path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let named = (json["exePath"] as? String)?.replacingOccurrences(of: "\\", with: "/"),
              !named.hasPrefix("/"), named.lowercased().hasSuffix(".exe") else { return nil }
        // "../binaries/ck3.exe" from "launcher" is "binaries/ck3.exe"; a path that leaves the game's folder is not used.
        var parts = base
        for part in named.split(separator: "/").map(String.init) where part != "." {
            if part != ".." { parts.append(part); continue }
            guard !parts.isEmpty else { return nil }
            parts.removeLast()
        }
        let program = parts.joined(separator: "/")
        guard parts.last?.lowercased() != paradoxLauncher,
              files.fileExists(atPath: folder.appendingPathComponent(program).path) else { return nil }
        return program
    }

    /// Looks for the game's own program at a Dock start and stores it for `chosen`; a game no longer started through
    /// Paradox's launcher is forgotten. The program found, or nil.
    @discardableResult
    static func noteParadox(_ appID: Int, launcher: String?, folder: URL, defaults: UserDefaults = .standard) -> String? {
        let found = paradoxEnabled() ? paradoxProgram(launcher: launcher, folder: folder) : nil
        var all = defaults.dictionary(forKey: paradoxKey) as? [String: String] ?? [:]
        guard all[String(appID)] != found else { return found }
        all[String(appID)] = found
        defaults.set(all, forKey: paradoxKey)
        return found
    }

    private static func recommendation(_ appID: Int, defaults: UserDefaults) -> String? {
        if let own = recommended[appID] { return own }
        if paradoxEnabled(), let found = (defaults.dictionary(forKey: paradoxKey) as? [String: String])?[String(appID)] { return found }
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
        guard let stored = all?[String(appID)] else { return recommendation(appID, defaults: defaults) }
        return stored == steamOwn ? nil : stored
    }

    static func setChosen(_ appID: Int, _ program: String?, defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        all[String(appID)] = program ?? (recommendation(appID, defaults: defaults) != nil ? steamOwn : nil)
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
    /// `helper`: the small helper takes the launcher's place and starts the program in its own folder (no copy, no links).
    static func apply(launcher: String, program: String?, folder: URL, helper: Bool = false, dllLinks: Bool = false,
                      unityData: Bool = true, files: FileManager = .default) -> Outcome {
        guard safe(launcher) else { return .failed("Steam's launch entry \(launcher) is outside the game's folder") }
        let target = folder.appendingPathComponent(launcher)
        let kept = URL(fileURLWithPath: target.path + keptSuffix)
        let swapping = program.map { $0.lowercased() != launcher.lowercased() } ?? false
        let startFile = target.path + startSuffix
        do {
            // Steam updated or repaired the launcher while the helper had its name: that launcher is the newer one, so it is
            // the one to keep. (The start file exists only while the helper is in place.)
            if files.fileExists(atPath: startFile), files.fileExists(atPath: kept.path),
               files.fileExists(atPath: target.path), !isHelper(target, files: files) {
                try files.removeItem(at: kept)
                try files.removeItem(atPath: startFile)
            }
            guard swapping, let program else {
                // No choice (or Steam's own program): the kept launcher goes back, and a
                // data link Madeira made for a Unity copy goes with it.
                try? removeDllLinks(for: target, files: files)
                let unlinked = try removeDataLink(for: target, files: files)
                guard files.fileExists(atPath: kept.path) else { return unlinked ? .restored : .unchanged }
                if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
                try? files.removeItem(atPath: startFile)
                try files.moveItem(at: kept, to: target)
                return .restored
            }
            guard safe(program) else { return .failed("\(program) is outside the game's folder") }
            let source = folder.appendingPathComponent(program)
            guard files.fileExists(atPath: source.path) else { return .failed("\(program) is not in the game's folder") }
            if helper { return try putHelper(for: source, over: target, kept: kept, files: files) }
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
            if copied {
                // Before the copy: a start file beside another program would make the kept launcher look out of date.
                if files.fileExists(atPath: startFile) { try files.removeItem(atPath: startFile) }
                try files.copyItem(at: source, to: target)
            }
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

    /// Beside the helper: the program it starts, relative to the launcher's folder, written the Windows way.
    static let startSuffix = ".madeira-start"

    /// The helper under the launcher's name, and its start file. The launcher is kept first; links and copies of an earlier
    /// choice go. The start file is written only once no other program has the launcher's name (see apply).
    private static func putHelper(for source: URL, over target: URL, kept: URL, files: FileManager) throws -> Outcome {
        guard let program = Data(base64Encoded: helperBase64, options: .ignoreUnknownCharacters), !program.isEmpty else {
            return .failed("the start helper is damaged")
        }
        let start = Data(relativePath(from: target.deletingLastPathComponent(), to: source)
            .replacingOccurrences(of: "/", with: "\\").utf8)
        let startFile = URL(fileURLWithPath: target.path + startSuffix)
        try removeDllLinks(for: target, files: files)
        _ = try removeDataLink(for: target, files: files)
        if files.fileExists(atPath: kept.path), files.contents(atPath: startFile.path) == start, isHelper(target, files: files),
           files.contents(atPath: target.path) == program { return .unchanged }
        if files.fileExists(atPath: target.path) {
            if files.fileExists(atPath: kept.path) { try files.removeItem(at: target) } else { try files.moveItem(at: target, to: kept) }
        }
        try start.write(to: startFile, options: .atomic)
        try program.write(to: target, options: .atomic)
        return .swapped
    }

    /// Whether the file is Madeira's helper, of this or another version (a few KB that hold its name).
    static func isHelper(_ url: URL, files: FileManager = .default) -> Bool {
        guard let size = (try? files.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue, size <= 65536,
              let data = files.contents(atPath: url.path) else { return false }
        return data.range(of: Data("madeira-start-helper".utf8)) != nil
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

private extension DockStartProgram {
    /// build/start-helper/start_helper.c, compiled by build/start-helper/build.sh, which writes this text.
    // start-helper begin
    static let helperBase64 = """
        TVp4AAEAAAAEAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAeAAAAA4fug4AtAnNIbgBTM0hVGhpcyBwcm9n
        cmFtIGNhbm5vdCBiZSBydW4gaW4gRE9TIG1vZGUuJAAAUEUAAGSGAwAAAAAAAAAAAAAAAADwACIACwIOAAAGAAAABAAAAAAAABYQAAAAEAAAAAAAQAEA
        AAAAEAAAAAIAAAYAAAAAAAAABgAAAAAAAAAAUAQAAAQAAAAAAAACAGCBAAAQAAAAAAAAEAAAAAAAAAAAEAAAAAAAABAAAAAAAAAAAAAAEAAAAAAAAAAA
        AAAA6CAAACgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAKghAACYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAALnRleHQAAAAGBQAAABAAAAAGAAAABAAAAAAAAAAAAAAAAAAAIAAAYC5yZGF0YQAAawMA
        AAAgAAAABAAAAAoAAAAAAAAAAAAAAAAAAEAAAEAuZGF0YQAAAIAQBAAAMAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAADAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEiJyE2FwHQNMcmIFAhI/8FJOch1
        9cNBV0FWVldTSIPsYEjHRCRYAAAAAMdEJFAAAAAAx0QkVAEAAABIjTW/HwAARTH2MclIifJBuACAAAD/FYsRAACFwA+UwY2QD4D//4H6/3///w+SwgjK
        dAlIjRWhDwAA63GJwEiNDAC6AQAAAEUxwGZBgzwwXEQPRPJJg8AC/8JMOcF160iNDEZIjRWIDwAA/xVuEQAASMdEJDAAAAAAx0QkKAAAAADHRCQgAwAA
        AEiJ8boAAACAQbgBAAAARTHJ/xXWEAAASIP4/3URSI0VYw8AALkBAFNN6IECAABIicNIx0QkIAAAAABIjT38HgQATI1MJFBIicFIifpBuP8PAAD/Fd0Q
        AACFwHTBg3wkUAB0ukiJ2f8VeRAAAItEJFBFMclIhcB0HUUxyUEPtgw5g/kKdBCD+Q10C0n/wUw5yHXpQYnBRInwSI0ERrn/fwAARCnxiUwkKEiJRCQg
        TI0FiR4EALnp/QAAuggAAAD/FWkQAACFwA+EmQAAAEQB8GbHBEYAAEiNPWEeAQBMjXQkWEiJ8boAgAAASYn4TYnx/xUgEAAAicONQ/89/38AAA+SwE2L
        Bk2FwA+VwYTIdFZJKfhJ0ehB/8BIjTUeHgIASInxSIn6/xUyEAAA/xXUDwAASInHD7cAMclmhcB0OIXJdQ5mg/gJdDoPt9CD+iB0MjHSZoP4Ig+UwjHR
        D7dHAkiDxwLr1EiNFTYOAAC5AgBTTeg5AQAAMcDrCA+3RwJIg8cCZoP4IHTyD7fAg/gJdOpIifn/FdQPAAAB2AUDgP//Pf5///93CUiNFQ4OAADrvEiN
        HYYdAwBMjTUZDgAASInZTIny/xWLDwAASI0VbB0BAEyLPXUPAABIidlB/9dIidlMifJB/9dmgz8AdB1IjR1JHQMASI0V4A0AAEiJ2UH/10iJ2UiJ+kH/
        18cFKS0EAGgAAABIjQUiLQQASI0Ngy0EAEiJTCRISIlEJEBIiXQkODHAiUQkKIlEJCBIx0QkMAAAAABIjQ3yHAEASI0V6xwDAEUxwEUxyf8Vlw4AAIXA
        dRFIjRV2DQAAuQMAU03oPAAAAEiLDTMtBAD/FWUOAABIiw0eLQQAuv//////FasOAABIiw0MLQQASI10JFRIifL/FWYOAACLDv8VTg4AAEFXQVZBVFZX
        U0iD7DhIideJzrn0/////xVZDgAASInDRTH/TIl8JCBIjRVfDAAATIslYA4AAEyNdCQ0SInBQbgUAAAATYnxQf/USIn5/xVjDgAATIl8JCBIidlIifpB
        icBNifFB/9SJ8f8V3w0AAMzMzMzMzMzMzMzMzMzMzP8lsg0AAMzMzMzMzMzMzMz/JaoNAADMzMzMzMzMzMzM/yWiDQAAzMzMzMzMzMzMzP8lmg0AAMzM
        zMzMzMzMzMz/JZINAADMzMzMzMzMzMzM/yWKDQAAzMzMzMzMzMzMzP8lgg0AAMzMzMzMzMzMzMz/JXoNAADMzMzMzMzMzMzM/yVyDQAAzMzMzMzMzMzM
        zP8lag0AAMzMzMzMzMzMzMz/JWINAADMzMzMzMzMzMzM/yVaDQAAzMzMzMzMzMzMzP8lUg0AAMzMzMzMzMzMzMz/JUoNAADMzMzMzMzMzMzM/yVCDQAA
        zMzMzMzMzMzMzP8lOg0AAMzMzMzMzMzMzMz/JTINAADMzMzMzMzMzMzM/yUqDQAAzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzM
        zMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzM
        zMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzM
        zMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzG1hZGVpcmEtc3RhcnQtaGVscGVyADogb3duIHBhdGggbm90IGZvdW5kDQoALgBtAGEA
        ZABlAGkAcgBhAC0AcwB0AGEAcgB0AAAAOiBubyAubWFkZWlyYS1zdGFydCBmaWxlDQoAOiB1bnVzYWJsZSBwcm9ncmFtIHBhdGgNCgA6IGNvbW1hbmQg
        bGluZSB0b28gbG9uZw0KAAAiAAAAIAAAADogdGhlIHByb2dyYW0gY291bGQgbm90IGJlIHN0YXJ0ZWQNCgAA//////////8AAAAAAAAAAP//////////
        AAAAAAAAAAAQIQAAAAAAAAAAAABeIwAAqCEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQCIAAAAAAABOIgAAAAAAAFwiAAAAAAAAbiIAAAAAAAB8IgAAAAAA
        AI4iAAAAAAAApCIAAAAAAAC4IgAAAAAAAM4iAAAAAAAA3iIAAAAAAAD0IgAAAAAAAAAjAAAAAAAAFiMAAAAAAAAiIwAAAAAAAC4jAAAAAAAAOiMAAAAA
        AABGIwAAAAAAAFIjAAAAAAAAAAAAAAAAAABAIgAAAAAAAE4iAAAAAAAAXCIAAAAAAABuIgAAAAAAAHwiAAAAAAAAjiIAAAAAAACkIgAAAAAAALgiAAAA
        AAAAziIAAAAAAADeIgAAAAAAAPQiAAAAAAAAACMAAAAAAAAWIwAAAAAAACIjAAAAAAAALiMAAAAAAAA6IwAAAAAAAEYjAAAAAAAAUiMAAAAAAAAAAAAA
        AAAAAAAAQ2xvc2VIYW5kbGUAAABDcmVhdGVGaWxlVwAAAENyZWF0ZVByb2Nlc3NXAAAAAEV4aXRQcm9jZXNzAAAAR2V0Q29tbWFuZExpbmVXAAAAR2V0
        RXhpdENvZGVQcm9jZXNzAAAAAEdldEZ1bGxQYXRoTmFtZVcAAAAAR2V0TW9kdWxlRmlsZU5hbWVXAAAAAEdldFN0ZEhhbmRsZQAAAABNdWx0aUJ5dGVU
        b1dpZGVDaGFyAAAAUmVhZEZpbGUAAAAAV2FpdEZvclNpbmdsZU9iamVjdAAAAFdyaXRlRmlsZQAAAGxzdHJjYXRXAAAAAGxzdHJjcHlXAAAAAGxzdHJj
        cHluVwAAAGxzdHJsZW5BAAAAAGxzdHJsZW5XAABLRVJORUwzMi5kbGwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAA=
        """
    // start-helper end
}
