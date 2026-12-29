// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI

// Steam games in the library (docs/LIBRARY.md, "Steam setup", and
// docs/STEAM_LIBRARY.md): the games Steam has installed in the prefix, which is
// Madeira Dock's own discovery (MadeiraDock.games: Steam's
// appmanifest_<appid>.acf records in the client's library and the other C:
// libraries its libraryfolders.vdf lists), and the account's owned games that
// are not installed yet (SteamOwnedLibrary), which can be installed here.
// Play starts an installed game through Madeira Dock's launch path
// (ContentView.startDock), so Valve's own client signs in, checks the licence
// and starts it. No program names are involved: a game is its App ID.
// Log tag: [steam-games] (App IDs and counts only).

// MARK: - Rules (Foundation only; tests/host/check-onboarding.py compiles this part)

enum SteamGamesRules {
    /// One game of the section: installed by Steam, owned by the account, or both.
    struct Item: Identifiable, Equatable {
        let id: Int
        var name: String
        var installed: DockGame?
        var owned: SteamOwnedGame?
    }

    /// What a game's card says about it.
    enum Status: Equatable {
        case notInstalled, partlyInstalled, installed, updateAvailable, needsRepair
        case queued, downloading(Int), paused, failed

        /// The card's state pill, or nil for an installed game: its card shows only
        /// the pills of any library game (32-bit or 64-bit, graphics API, install
        /// size), and a newer build adds "Update" to them.
        var badge: String? {
            switch self {
            case .notInstalled: return "Not installed"
            case .partlyInstalled: return "Not fully installed"
            case .needsRepair: return "Needs repair"
            case .installed: return nil
            case .updateAvailable: return "Update"
            case .queued: return "Waiting"
            case .downloading(let percent): return "Downloading \(percent)%"
            case .paused: return "Paused"
            case .failed: return "Download failed"
            }
        }

        /// Whether the card shows the installed game's library pills.
        var showsFormat: Bool { self == .installed || self == .updateAvailable || self == .needsRepair }
    }

    /// A download's state, as far as the status needs it.
    enum Transfer: Equatable { case queued, active(percent: Int), paused, failed }

    static func status(installed: DockGame?, transfer: Transfer?, updateAvailable: Bool) -> Status {
        if let transfer {
            switch transfer {
            case .queued: return .queued
            case .active(let percent): return .downloading(max(0, min(100, percent)))
            case .paused: return .paused
            case .failed: return .failed
            }
        }
        guard let installed else { return .notInstalled }
        if installed.needsRepair == true { return .needsRepair }
        if !installed.installed { return .partlyInstalled }
        return updateAvailable ? .updateAvailable : .installed
    }

    /// The games of both lists by App ID, installed ones first (each group by
    /// name), filtered by the library's search text. A game Steam installed
    /// but the account does not list (or that is listed before the library
    /// loaded) keeps the name of its install record.
    static func items(installed: [DockGame], owned: [SteamOwnedGame], search: String) -> [Item] {
        var byID: [Int: Item] = [:]
        for game in owned { byID[game.id] = Item(id: game.id, name: game.name, installed: nil, owned: game) }
        for game in installed {
            if var item = byID[game.id] { item.installed = game; byID[game.id] = item }
            else { byID[game.id] = Item(id: game.id, name: game.name, installed: game, owned: nil) }
        }
        let text = search.trimmingCharacters(in: .whitespaces)
        let all = byID.values.filter { text.isEmpty || $0.name.localizedCaseInsensitiveContains(text) }
        return all.sorted {
            let a = $0.installed != nil, b = $1.installed != nil
            if a != b { return a }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    /// The Steam section's groups, as in the fork's sectioned library: games
    /// being downloaded that Steam has no install record for yet, the games
    /// Steam has installed (both listed under the section's title), and the
    /// account's other games (its "Not installed" group). Each keeps `items`'
    /// order.
    struct Groups: Equatable {
        var downloading: [Item] = []
        var installed: [Item] = []
        var notInstalled: [Item] = []
    }

    static func groups(_ items: [Item], downloading: Set<Int>) -> Groups {
        var groups = Groups()
        for item in items {
            if item.installed != nil { groups.installed.append(item) }
            else if downloading.contains(item.id) { groups.downloading.append(item) }
            else { groups.notInstalled.append(item) }
        }
        return groups
    }

    /// What a game's library entry records, for the library's Sort by menu:
    /// when Madeira last started it, its size, and its place in the library.
    struct Recorded: Equatable {
        var lastPlayed: Date?
        var bytes: Int64?
        var position: Int
    }

    /// Installed games in the library's Sort by order ("played", "name",
    /// "added" or "size"), compared as the library compares the games you
    /// added. A game without a library entry yet (never opened, or installed
    /// by Steam's client) sorts as never played, of unknown size and, for
    /// "added", after the games that have one; ties go by name.
    static func sorted(_ items: [Item], by sort: String, recorded: [Int: Recorded]) -> [Item] {
        func byName(_ a: Item, _ b: Item) -> Bool {
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
        return items.sorted { a, b in
            let ra = recorded[a.id], rb = recorded[b.id]
            switch sort {
            case "added":
                if ra?.position != rb?.position { return (ra?.position ?? -1) > (rb?.position ?? -1) }
            case "played":
                if ra?.lastPlayed != rb?.lastPlayed { return (ra?.lastPlayed ?? .distantPast) > (rb?.lastPlayed ?? .distantPast) }
            case "size":
                if ra?.bytes != rb?.bytes { return (ra?.bytes ?? -1) > (rb?.bytes ?? -1) }
            default:
                break
            }
            return byName(a, b)
        }
    }

    /// Whether the library shows the Steam section: Dock is available, and there is
    /// a game to show, a sign-in whose library is on its way, or (with the owned
    /// library on) a signed-out account the section invites to sign in.
    static func showsSection(dock: Bool, library: Bool = false, signedIn: Bool, count: Int) -> Bool {
        dock && (count > 0 || signedIn || library)
    }

    /// Whether the section shows its "Sign in to Steam" card instead of the account's games.
    static func showsSignIn(library: Bool, signedIn: Bool) -> Bool { library && !signedIn }

    /// Why Play is not offered yet, or nil when Dock can be asked to start the game.
    /// Valve's client still decides at launch.
    static func blocker(installed: Bool, client: Bool, signedIn: Bool, updating: Bool = false) -> String? {
        if !installed { return "Steam does not list this game as fully installed yet." }
        if updating { return "This game is being downloaded. Play is available when it is done." }
        if !client { return "Madeira Dock needs Valve's client components. Download them in Settings › Steam › Madeira Dock." }
        if !signedIn { return "Sign in to Steam in Settings › Steam to play." }
        return nil
    }

    /// Steam's public store artwork for an App ID (no account data).
    static func cover(_ appID: Int) -> URL? {
        guard appID > 0 else { return nil }
        return URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(appID)/library_600x900.jpg")
    }

    static let assetBase = "https://shared.akamai.steamstatic.com/store_item_assets/steam/apps/"

    /// A store artwork file name is a relative path of plain characters.
    static func safeAssetName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 256 && !name.hasPrefix("/") && !name.contains("..") &&
            name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-/".unicodeScalars.contains($0)) }
    }

    /// Artwork candidates for an App ID, in order: the capsule named in the
    /// game's product info (newer apps publish it only under a hashed folder),
    /// the legacy path, the same for a demo's full game, then the header image.
    /// A card tries them one after another.
    static func artwork(appID: Int, owned: (Int) -> SteamOwnedGame?) -> [URL] {
        var urls: [URL] = []
        func add(_ url: URL?) { if let url, !urls.contains(url) { urls.append(url) } }
        func asset(_ id: Int, _ name: String?) -> URL? {
            guard let name, safeAssetName(name) else { return nil }
            return URL(string: assetBase + "\(id)/" + name)
        }
        func direct(_ id: Int) {
            add(asset(id, owned(id)?.libraryCapsule))
            add(cover(id))
        }
        direct(appID)
        if let parent = owned(appID)?.parentID, parent != appID { direct(parent) }
        add(asset(appID, owned(appID)?.headerImage))
        return urls
    }
}

/// "Start with: The game" on a Steam game's Game details page: the game's own
/// program runs in Wine without Steam, which suits games that do not need Steam
/// (DRM-free ones). Which program is Steam's own launch configuration for the app
/// (its product info's `config.launch`), never a list of program names; when that
/// names nothing that can run here, the user picks one of the install folder's
/// programs. Madeira Dock stays the default.
enum SteamDirectStart {
    /// LibraryEntry.steamStart for this start; nil there is Madeira Dock.
    static let mode = "game"

    /// What "The game" starts: the program, relative to the install folder and
    /// spelt as on disk, its arguments, and its working folder (nil: the program's
    /// own folder; "": the install folder).
    struct Choice: Equatable {
        var program: String
        var arguments: String
        var folder: String?
        var launchIndex: UInt32? = nil
    }

    /// Launch types Steam gives entries that are not the game itself.
    static let otherKinds: Set<String> = ["server", "editor", "vr", "othervr", "openvroverlay", "osvr", "manual"]

    /// A path from Steam's launch configuration in slash form (bin/game.exe), or nil
    /// for anything that could leave the install folder or is not a plain name: an
    /// absolute path, a drive, "..", a control or reserved character. "." parts go.
    static func relativePath(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\", with: "/")
        guard !text.hasPrefix("/"), text.utf8.count <= 512,
              !text.unicodeScalars.contains(where: { $0.value < 0x20 || "<>:\"|?*".unicodeScalars.contains($0) }) else { return nil }
        var parts: [Substring] = []
        for part in text.split(separator: "/") where part != "." {
            if part == ".." { return nil }
            parts.append(part)
        }
        return parts.joined(separator: "/")
    }

    /// `relative` found under `root` one name at a time, exactly or else without case
    /// (as Windows finds it): its spelling on disk, or nil when a name is missing, the
    /// last one is not of the kind asked for, or the result leaves `root`.
    static func onDisk(_ relative: String, in root: URL, directory: Bool) -> String? {
        let fm = FileManager.default
        var url = root
        var spelled: [String] = []
        for part in relative.split(separator: "/").map(String.init) {
            guard let names = try? fm.contentsOfDirectory(atPath: url.path),
                  let name = names.first(where: { $0 == part }) ?? names.first(where: { $0.caseInsensitiveCompare(part) == .orderedSame })
            else { return nil }
            url.appendPathComponent(name)
            spelled.append(name)
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue == directory else { return nil }
        let base = root.resolvingSymlinksInPath().path
        let target = url.resolvingSymlinksInPath().path
        guard target == base ? directory : target.hasPrefix(base + "/") else { return nil }
        return spelled.joined(separator: "/")
    }

    /// The launch entry "The game" starts. Candidates are the Windows entries (no
    /// platform list, or one naming Windows) outside beta branches and of a kind that is
    /// the game itself; Steam's default comes first ("default", then no type or "none",
    /// then the other options), each in Steam's order with a 64-bit entry before one
    /// for any architecture before a 32-bit one. The first candidate whose program is a
    /// Windows program (.exe) inside the install folder, and whose working folder (when
    /// it names one) exists there, is taken.
    /// madeira steam-branch-launch (camhawk): `branch` is the beta the install record names (BetaKey). With
    /// env.MADEIRA_STEAM_BRANCH_LAUNCH = 1 an entry whose betakey list names it is a candidate and comes before the
    /// public entries, as in Steam. Unset or 0: public entries only.
    static func choose(_ options: [SteamLaunchOption], installFolder root: URL, branch: String? = nil) -> Choice? {
        let active = MadeiraConfig.flag("MADEIRA_STEAM_BRANCH_LAUNCH", fallback: false)
            ? branch?.lowercased().trimmingCharacters(in: .whitespaces) : nil
        func onBranch(_ option: SteamLaunchOption) -> Bool {
            guard let active, !active.isEmpty, active != "public" else { return false }
            return option.betaKey.lowercased().split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == active }
        }
        func rank(_ option: SteamLaunchOption) -> Int? {
            let type = option.type.lowercased()
            let branchEntry = onBranch(option)
            guard option.betaKey.isEmpty || branchEntry, !otherKinds.contains(type),
                  option.requiredDLC == nil || option.requiredDLC == "" || option.requiredDLC == "0",
                  option.oslist.isEmpty || option.oslist.lowercased().contains("windows") else { return nil }
            let kind: Int
            if type == "default" { kind = 0 } else if type.isEmpty || type == "none" { kind = 1 } else { kind = 2 }
            let arch: Int
            if option.osarch == "64" { arch = 0 } else if option.osarch.isEmpty { arch = 1 } else { arch = 2 }
            return (branchEntry ? 0 : 9) + kind * 3 + arch
        }
        var ranked: [(rank: Int, index: Int, option: SteamLaunchOption)] = []
        for (index, option) in options.enumerated() {
            if let value = rank(option) { ranked.append((rank: value, index: index, option: option)) }
        }
        ranked.sort { a, b in a.rank != b.rank ? a.rank < b.rank : a.index < b.index }
        let spaces = CharacterSet.whitespaces
        for entry in ranked {
            let option = entry.option
            guard let path = relativePath(option.executable), !path.isEmpty,
                  URL(fileURLWithPath: path).pathExtension.lowercased() == "exe",
                  let program = onDisk(path, in: root, directory: false) else { continue }
            var folder: String? = nil
            if !option.workingDir.trimmingCharacters(in: spaces).isEmpty {
                guard let relative = relativePath(option.workingDir) else { continue }
                if relative.isEmpty {
                    folder = ""
                } else {
                    guard let found = onDisk(relative, in: root, directory: true) else { continue }
                    folder = found
                }
            }
            return Choice(program: program, arguments: option.arguments.trimmingCharacters(in: spaces), folder: folder,
                          launchIndex: option.index)
        }
        return nil
    }

    /// (dock-launch-entry-fallback) The launch entry Madeira Dock asks Steam for when `choose`
    /// found no .exe on disk: the same candidates (Windows, outside beta branches, the game
    /// itself, ranked as in `choose`), the best one's index, whatever its program is (a .bat
    /// is Steam's to start). nil when there is none.
    static func dockFallbackIndex(_ options: [SteamLaunchOption]) -> UInt32? {
        var best: (rank: Int, order: Int, index: UInt32)? = nil
        for (order, option) in options.enumerated() {
            let type = option.type.lowercased()
            guard let index = option.index, option.betaKey.isEmpty, !otherKinds.contains(type),
                  option.requiredDLC == nil || option.requiredDLC == "" || option.requiredDLC == "0",
                  option.oslist.isEmpty || option.oslist.lowercased().contains("windows") else { continue }
            let kind = type == "default" ? 0 : (type.isEmpty || type == "none" ? 1 : 2)
            let arch = option.osarch == "64" ? 0 : (option.osarch.isEmpty ? 1 : 2)
            let rank = kind * 3 + arch
            if best == nil || rank < best!.rank || (rank == best!.rank && order < best!.order) {
                best = (rank, order, index)
            }
        }
        return best?.index
    }

    /// The install folder's Windows programs for the Program picker: every .exe up to
    /// six folders deep (linked folders are not followed), at most 400, sorted.
    static func programs(in root: URL) -> [String] {
        let fm = FileManager.default
        var found: [String] = []
        func walk(_ url: URL, _ prefix: String, _ depth: Int) {
            guard depth <= 6, let names = try? fm.contentsOfDirectory(atPath: url.path) else { return }
            for name in names.sorted() where !name.hasPrefix(".") && found.count < 400 {
                let child = url.appendingPathComponent(name)
                let relative = prefix.isEmpty ? name : prefix + "/" + name
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    if (try? fm.destinationOfSymbolicLink(atPath: child.path)) == nil { walk(child, relative, depth + 1) }
                } else if child.pathExtension.lowercased() == "exe" {
                    found.append(relative)
                }
            }
        }
        walk(root, "", 0)
        return found.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The program a Steam game's library pills describe (32-bit or 64-bit, graphics
    /// API), found as "The game" finds it: the user's pick while it is installed, else
    /// Steam's launch configuration, else the install folder's only program; nil when
    /// none is known (the card then shows only the install size).
    static func program(picked: String?, options: [SteamLaunchOption]?, installFolder root: URL) -> String? {
        if let picked, !picked.isEmpty, let found = onDisk(picked, in: root, directory: false) { return found }
        if let options, let choice = choose(options, installFolder: root) { return choice.program }
        let found = programs(in: root)
        return found.count == 1 ? found[0] : nil
    }

    /// Why Play is not offered for "The game" yet, or nil. No Steam client or sign-in
    /// is involved; the game's own program must be chosen.
    static func blocker(installed: Bool, program: String?, updating: Bool = false) -> String? {
        if !installed { return "Steam does not list this game as fully installed yet." }
        if updating { return "This game is being downloaded. Play is available when it is done." }
        if (program ?? "").isEmpty { return "Choose the program to start in Game details › Steam › Program." }
        return nil
    }
}

// MARK: - Model

/// The games Steam has installed in the prefix (Dock's discovery, off the main
/// thread), with the build each Madeira-managed install records.
@MainActor final class SteamGamesModel: ObservableObject {
    static let shared = SteamGamesModel()
    @Published private(set) var games: [DockGame] = []
    /// `buildid` of each install in Madeira's own library folder, by App ID.
    @Published private(set) var builds: [Int: Int] = [:]
    /// The language each of those install records names (`UserConfig.language`).
    @Published private(set) var languages: [Int: String] = [:]
    /// The depots each of those install records holds.
    @Published private(set) var depots: [Int: Set<Int>] = [:]
    /// The DLC each of those install records names (`dlcappid`), with their bytes.
    @Published private(set) var installedDLC: [Int: [Int: Int64]] = [:]
    /// The beta branch each of those install records names (`BetaKey`); none for public.
    @Published private(set) var branches: [Int: String] = [:]
    private var scanning = false
    /// (new-look) The install records were read at least once since Madeira started: until then an
    /// empty list means "not read yet", not "nothing installed".
    @Published private(set) var scanned = false
    /// A refresh was asked for while a scan ran (an install record was just
    /// written): scan again once it ends.
    private var rescan = false
    private var lastCount = -1

    /// The last scan's result, kept so the next launch's first page already has the installed games (their pills, sizes
    /// and update badges) and the scan only confirms it.
    private struct Snapshot: Codable { var games: [DockGame]; var builds: [Int: Int] }
    private static let snapshotKey = "madeiraSteamInstalledSnapshot.v1"

    private init() {
        guard LibraryGridArm.enabled, MadeiraDock.enabled,
              let data = UserDefaults.standard.data(forKey: Self.snapshotKey),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        games = snapshot.games; builds = snapshot.builds; lastCount = snapshot.games.count
    }

    /// Reads the install records again, off the main thread.
    func refresh() {
        guard MadeiraDock.enabled else { return }
        guard !scanning else { rescan = true; return }
        scanning = true
        let drive = MadeiraDock.drive
        Task.detached(priority: .utility) {
            let found = MadeiraDock.games(drive: drive)
            var builds: [Int: Int] = [:], languages: [Int: String] = [:], depots: [Int: Set<Int>] = [:]
            var dlc: [Int: [Int: Int64]] = [:], branches: [Int: String] = [:]
            for game in found where SteamInstallPaths.isManaged(library: game.library) && game.installed {
                let steamApps = drive.appendingPathComponent(game.library, isDirectory: true)
                if let build = SteamInstallFiles.buildID(appID: game.id, steamApps: steamApps) {
                    builds[game.id] = build
                }
                languages[game.id] = SteamInstallFiles.language(appID: game.id, steamApps: steamApps)
                depots[game.id] = SteamInstallFiles.depots(appID: game.id, steamApps: steamApps)
                dlc[game.id] = SteamInstallFiles.installedDLC(appID: game.id, steamApps: steamApps)
                branches[game.id] = SteamInstallFiles.betaKey(appID: game.id, steamApps: steamApps)
            }
            let recorded = builds, recordedLanguages = languages, recordedDepots = depots, recordedDLC = dlc
            let recordedBranches = branches
            await MainActor.run {
                self.scanning = false
                if !self.scanned { self.scanned = true }
                let again = self.rescan
                self.rescan = false
                let lost = self.games.filter { old in !found.contains { $0.id == old.id } }
                if !lost.isEmpty {
                    // Which installed games disappeared from a scan, and the library each one was in (a drive that
                    // could not be read leaves no other trace).
                    LogStore.shared.log("[steam-games] scan found \(found.count), was \(self.games.count); missing: " + lost.prefix(20).map { "\($0.name) (\($0.library))" }.joined(separator: "; "))
                }
                if self.games != found { self.games = found }
                if self.builds != recorded { self.builds = recorded }
                if LibraryGridArm.enabled {
                    let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
                    if let data = try? encoder.encode(Snapshot(games: found, builds: recorded)),
                       data != UserDefaults.standard.data(forKey: Self.snapshotKey) {
                        UserDefaults.standard.set(data, forKey: Self.snapshotKey)
                    }
                }
                if self.languages != recordedLanguages { self.languages = recordedLanguages }
                if self.depots != recordedDepots { self.depots = recordedDepots }
                if self.installedDLC != recordedDLC { self.installedDLC = recordedDLC }
                if self.branches != recordedBranches { self.branches = recordedBranches }
                if ManifestKeep.takeRetry() { // (manifest-keep) read the failed records once more
                    Task { @MainActor in try? await Task.sleep(nanoseconds: 5_000_000_000); self.refresh() }
                }
                if found.count != self.lastCount {
                    self.lastCount = found.count
                    LogStore.shared.log("[steam-games] installed=\(found.count) ready=\(found.filter(\.installed).count)")
                }
                if again { self.refresh() }
            }
        }
    }
}

// MARK: - Library section

private struct SteamGameSelection: Identifiable { let id: Int }

/// The library's Steam section, laid out as the fork's sectioned library: under
/// the **Steam** title the games being downloaded and the games Steam has
/// installed in the prefix (the title collapses them), then the account's
/// other games under **Not installed**, which folds on its own. The library's
/// **Other games** section (LibraryView) follows. An installed game opens its
/// Game details page (the library's own, LibraryDetail, with the Steam section
/// below), where Play starts it through Madeira Dock; a game that is not
/// installed opens its download sheet. Cards follow the library's layout, and
/// installed games its Sort by choice. Pull down on the library to read the
/// install records and the account's library again.
struct SteamGamesSection: View {
    /// Which half the library asks for: the installed games under the Steam
    /// title, the Not installed group, or both together (the old layout).
    enum Part { case all, installed, notInstalled }
    let search: String
    /// The library's layout and Sort by choices and its width (LibraryView).
    var layout = "cards"
    var sort = "played"
    var width: CGFloat = 390
    var part: Part = .all
    /// Opens a game's Game details page (LibraryView's details sheet).
    let open: (LibraryEntry) -> Void
    @ObservedObject private var model = SteamGamesModel.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var library = LibraryModel.shared
    /// Select mode and the batch uninstall (BatchUninstall.swift); its state lives in that singleton.
    @ObservedObject private var batch = BatchUninstall.shared
    @State private var confirmBatch = false
    @Environment(\.scenePhase) private var scenePhase
    // Collapsed state of the installed games (the Steam title) and of Not installed.

    @AppStorage("madeiraLibraryHideInstalled") private var hideInstalled = false
    @AppStorage("madeiraSteamShowUninstalled") private var showUninstalled = true
    /// (new-look) The store's page lists games to install first; the installed ones fold away under them (closed at first).
    @AppStorage("madeiraNewLookSteamShowInstalled") private var showInstalled = false
    @State private var selected: SteamGameSelection?
    @State private var showSignIn = false
    @State private var showWorkshop = false
    /// Add a Free Game: the alert that asks for the app ID or link, and Steam's answer.
    @State private var askingFree = false
    @State private var freeText = ""
    @State private var addingFree = false
    @State private var freeResult: String?

    /// env.MADEIRA_FREE_GAME_SHEET = 0: Add a Free Game asks in an alert again, as in 0.2.180. Read once.
    static let freeSheet = MadeiraConfig.flag("MADEIRA_FREE_GAME_SHEET")

    /// MADEIRA_LIBRARY_COLLAPSE=0: the section titles do not collapse.
    /// (new-look) Never in the new look: a store's page always shows its games.
    static var collapsible: Bool { false }
    private var libraryEnabled: Bool { SteamOwnedLibrary.enabled }

    /// Whether the library shows this section, and with it the sectioned
    /// layout (the games you added then sit under Other games).
    /// True when the account has installed or downloading games: the library
    /// then shows them first and its own games after; otherwise its own games
    /// come first and the Steam section (sign-in, Not installed) follows.
    @MainActor static var hasInstalled: Bool {
        let library = SteamOwnedLibrary.enabled, account = SteamOwnedLibrary.shared
        let owned = library ? account.listed : []
        let items = SteamGamesRules.items(installed: SteamGamesModel.shared.games, owned: owned, search: "")
        let groups = SteamGamesRules.groups(items, downloading: Set(account.downloads.keys))
        return !groups.installed.isEmpty || !groups.downloading.isEmpty
    }

    @MainActor static var shown: Bool {
        let library = SteamOwnedLibrary.enabled, account = SteamOwnedLibrary.shared
        let owned = library ? account.listed : []
        let total = SteamGamesRules.items(installed: SteamGamesModel.shared.games, owned: owned, search: "").count
        return SteamGamesRules.showsSection(dock: MadeiraDock.enabled, library: library,
                                            signedIn: library && account.signedIn, count: total)
    }

    /// Pull to refresh on the library: the install records again and, when
    /// signed in, the account's library.
    @MainActor static func refresh() async {
        SteamGamesModel.shared.refresh()
        if SteamOwnedLibrary.enabled && SteamOwnedLibrary.shared.signedIn {
            await SteamOwnedLibrary.shared.refreshLibrary(interactive: true)
        }
        // The GOG section refreshes with the same pull (GOGGames.swift).
        if GOGLibrary.enabled && GOGLibrary.shared.signedIn {
            await GOGLibrary.shared.refreshLibrary(interactive: true)
        }
        // The itch.io section refreshes with the same pull (ItchGames.swift).
        if ItchLibrary.enabled && ItchLibrary.shared.signedIn {
            await ItchLibrary.shared.refreshLibrary(interactive: true)
        }
        // The Epic Games section refreshes with the same pull (EpicGames.swift).
        if EpicLibrary.enabled && EpicLibrary.shared.signedIn {
            await EpicLibrary.shared.refreshLibrary(interactive: true)
        }
        // The EA app section refreshes with the same pull (EAGames.swift).
        if EALibrary.enabled && EALibrary.shared.signedIn {
            await EALibrary.shared.refreshLibrary(interactive: true)
        }
        // The Amazon Games section refreshes with the same pull (AmazonGames.swift).
        if AmazonLibrary.enabled && AmazonLibrary.shared.signedIn {
            await AmazonLibrary.shared.refreshLibrary(interactive: true)
        }
        // The Xbox section refreshes with the same pull (XboxGames.swift).
        if XboxLibrary.enabled && XboxLibrary.shared.signedIn {
            await XboxLibrary.shared.refreshLibrary(interactive: true)
        }
    }

    /// Sort by data from the Steam games' library entries.
    private var recorded: [Int: SteamGamesRules.Recorded] {
        var result: [Int: SteamGamesRules.Recorded] = [:]
        for (position, entry) in library.entries.enumerated() {
            if let appID = entry.steamAppID {
                result[appID] = SteamGamesRules.Recorded(lastPlayed: entry.lastPlayed, bytes: entry.folderBytes, position: position)
            }
        }
        return result
    }

    var body: some View {
        let owned = libraryEnabled ? steam.listed : []
        let signedIn = libraryEnabled && steam.signedIn
        let items = SteamGamesRules.items(installed: model.games, owned: owned, search: search)
        let groups = SteamGamesRules.groups(items, downloading: Set(steam.downloads.keys))
        let installed = SteamGamesRules.sorted(groups.installed, by: sort, recorded: recorded)
        // (new-look) Games to install come first (the Library tab already has the installed ones): what is
        // downloading stays on top, the installed games go under Not installed in a group that starts closed.
        let fold = part == .all
        let top = fold ? groups.downloading : groups.downloading + installed
        let collapsible = Self.collapsible
        Group {
            if Self.shown {
                VStack(alignment: .leading, spacing: 14) {
                    if part != .notInstalled {
                    LibrarySectionHeader(title: "Steam", count: installed.count,
                                         collapsed: collapsible ? $hideInstalled : nil) {
                        if steam.refreshing { ProgressView().accessibilityLabel("Refreshing Steam library") }
                        // The Workshop area: every installed game's Workshop items (SteamWorkshop.swift).
                        if SteamOwnedLibrary.workshopEnabled && signedIn && !installed.isEmpty {
                            Button { showWorkshop = true } label: {
                                Label("Workshop", systemImage: "square.stack.3d.up").font(.subheadline)
                            }
                            .accessibilityLabel("Steam Workshop")
                            .padItem("steam-workshop", cornerRadius: 12) { showWorkshop = true }
                        }
                    }
                    // Signed out: the account's games need a sign-in; say so here rather
                    // than hiding the section until someone finds Settings › Steam.
                    if SteamGamesRules.showsSignIn(library: libraryEnabled, signedIn: steam.signedIn) {
                        SteamSignInCard { showSignIn = true }
                    }
                    // Saves that differ on the two sides wait for a choice on the game's page.
                    // A line here, not an alert: an alert would close a page that is open.
                    if SteamOwnedLibrary.cloudEnabled, !steam.cloudUndecided.isEmpty {
                        let names = steam.cloudUndecided.compactMap { id in model.games.first { $0.id == id }?.name }
                        Label("Steam Cloud: \(names.joined(separator: ", ")) \(names.count == 1 ? "has" : "have") saves that differ from this device's. Open the game's details to choose which to keep.",
                              systemImage: "exclamationmark.icloud")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    if let waiting = steam.cloudWaitingFor {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Syncing \(model.games.first { $0.id == waiting }?.name ?? "the game")'s Steam Cloud saves, then starting it…")
                        }.font(.footnote).foregroundStyle(.secondary)
                    }
                    if hideInstalled && collapsible {
                        EmptyView()
                    } else if !top.isEmpty {
                        LibraryCells(items: top, layout: layout, width: width) { item, list, dense in
                            cell(item, list: list, dense: dense)
                        }
                    } else if signedIn && !steam.refreshing && groups.notInstalled.isEmpty && installed.isEmpty && search.isEmpty {
                        Text(steam.libraryUpdated == nil ? "Pull down to load your Steam library."
                             : "No Windows games were found in this Steam library.").foregroundStyle(.secondary)
                    }
                    }
                    if part != .installed && signedIn && !groups.notInstalled.isEmpty {
                        Button {
                            var instant = Transaction(); instant.disablesAnimations = true; withTransaction(instant) { showUninstalled.toggle() }   // at once (the maintainer, Nov 7)
                        } label: {
                            HStack {
                                Text("Not installed").font(.headline)
                                Text("\(groups.notInstalled.count)").font(.subheadline).foregroundStyle(.secondary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                    .rotationEffect(.degrees(showUninstalled ? 90 : 0)).foregroundStyle(.secondary)
                            }.contentShape(Rectangle()).frame(minHeight: 44)
                        }.buttonStyle(.plain)
                            .accessibilityValue(showUninstalled ? "Shown" : "Hidden")
                            .padItem("steam-not-installed", cornerRadius: 16) { showUninstalled.toggle() }
                        if showUninstalled {
                            LibraryCells(items: groups.notInstalled, layout: layout, width: width) { item, list, dense in
                                cell(item, list: list, dense: dense)
                            }
                        }
                    }
                    if fold && !installed.isEmpty {
                        // Nothing to install or download: the installed games just show, with a plain title.
                        let only = top.isEmpty && !(signedIn && !groups.notInstalled.isEmpty)
                        // Select: the installed games Madeira's downloads own can be removed together.
                        let removable = installed.compactMap { item in item.installed.flatMap { BatchUninstall.eligible($0) ? item.id : nil } }
                        HStack(spacing: 8) {
                            NewLookInstalledHeader(id: "steam-installed", count: installed.count, open: only ? nil : $showInstalled)
                            if BatchUninstall.enabled, !batch.selecting, !batch.running, !removable.isEmpty {
                                Button(L("Select")) { showInstalled = true; batch.begin() }
                                    .padItem("batch-select", cornerRadius: 12) { showInstalled = true; batch.begin() }
                            }
                        }
                        BatchUninstallBar(eligible: removable, confirm: $confirmBatch)
                        if only || showInstalled || batch.selecting {
                            LibraryCells(items: installed, layout: layout, width: width) { item, list, dense in
                                cell(item, list: list, dense: dense)
                            }
                        }
                    }
                    // (store page) A free game (TF2 and the like) shows only once the account has
                    // added it on Steam; this asks Steam for its free license from here.
                    if fold && signedIn {
                        NewLookSheetButton(id: "steam-add-free", title: addingFree ? L("Adding…") : L("Add a Free Game"),
                                           symbol: "plus") {
                            guard !addingFree else { return }
                            freeText = ""; askingFree = true
                        }
                        .frame(maxWidth: 360)
                        .disabled(addingFree)
                    }
                }
            } else {
                // Nothing to show yet: an empty placeholder keeps the scan below running.
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
        }
        // The library reappears after every session, so this also rereads after a game.
        .onAppear {
            model.refresh()
            if libraryEnabled { steam.start(); steam.reconcileSession() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.refresh()
                if libraryEnabled { steam.reconcileSession(); steam.refreshAfterForeground() }
            }
        }
        .sheet(item: $selected) { selection in
            SteamGameSheet(appID: selection.id) { entry in
                // Let the download sheet finish dismissing before presenting the details page.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(entry) }
            }
        }
        .sheet(isPresented: $showSignIn) { SteamSignInView() }
        .sheet(isPresented: $showWorkshop) { SteamWorkshopHub() }
        // (new-look) Search's "In your stores": this game's sheet, once the Steam page shows.
        .onReceive(LibraryStoreSheets.shared.$steamGame) { game in
            guard let game else { return }
            LibraryStoreSheets.shared.steamGame = nil
            selected = SteamGameSelection(id: game.id)
        }
        // Add a Free Game: Apple's form sheet (Cancel and Add in the bar, the field in a grouped row).
        // The old alert put a text field in a glass popup that overflowed on iOS 27 (the maintainer, Nov 28).
        // env.MADEIRA_FREE_GAME_SHEET = 0 brings the alert back.
        .sheet(isPresented: Binding(get: { askingFree && Self.freeSheet }, set: { askingFree = $0 })) {
            FreeGameSheet(text: $freeText) { text in
                guard !addingFree else { return }
                askingFree = false
                addingFree = true
                Task { @MainActor in
                    let answer = await steam.addFreeGame(text)
                    // Let the sheet finish closing first: an alert shown while it dismisses is dropped.
                    try? await Task.sleep(for: .milliseconds(500))
                    freeResult = answer
                    addingFree = false
                }
            }
        }
        .alert(L("Add a Free Game"), isPresented: Binding(get: { askingFree && !Self.freeSheet }, set: { askingFree = $0 })) {
            TextField(L("App ID or store link"), text: $freeText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(L("Add")) {
                let text = freeText
                addingFree = true
                Task { @MainActor in
                    freeResult = await steam.addFreeGame(text)
                    addingFree = false
                }
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("A free-to-play Steam game you have never added, such as Team Fortress 2 (440). Steam adds it to your account."))
        }
        .alert(L("Add a Free Game"), isPresented: Binding(get: { freeResult != nil }, set: { if !$0 { freeResult = nil } })) {
            Button(L("OK"), role: .cancel) { freeResult = nil }
        } message: { Text(freeResult ?? "") }
        .alert("Steam", isPresented: Binding(get: { steam.error != nil }, set: { if !$0 { steam.error = nil } })) {
            Button("OK", role: .cancel) { steam.error = nil }
        } message: { Text(steam.error ?? "") }
        // One question for the whole batch (Apple's confirmation dialog, destructive button, Cancel).
        .confirmationDialog(batch.selected.count == 1 ? L("Uninstall 1 game?") : String(format: L("Uninstall %d games?"), batch.selected.count),
                            isPresented: $confirmBatch, titleVisibility: .visible) {
            Button(batch.selected.count == 1 ? L("Uninstall 1 Game") : String(format: L("Uninstall %d Games"), batch.selected.count),
                   role: .destructive) { batch.uninstallSelected() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(batch.freesSentence + L("Cloud saves stay in Steam. You can install them again later."))
        }
        .sheet(item: $batch.result) { BatchResultSheet(result: $0) }
    }

    private func cell(_ item: SteamGamesRules.Item, list: Bool, dense: Bool) -> some View {
        // Select mode: a tap marks or unmarks a game Uninstall can remove; the others dim. No disk is read here.
        let selectable = batch.selecting && (item.installed.map { BatchUninstall.eligible($0) } ?? false)
        return Button {
            if batch.selecting { if selectable { batch.toggle(item.id) } } else { select(item) }
        } label: {
            Group {
                if InteractionFrameRate.smoothScroll {
                    SteamGameCell(item: item, state: .now(item), list: list, dense: dense)
                } else {
                    SteamGameLiveCell(item: item, list: list, dense: dense)
                }
            }
                .overlay(alignment: .topTrailing) {
                    if selectable {
                        let marked = batch.selected.contains(item.id)
                        Image(systemName: marked ? "checkmark.circle.fill" : "circle")
                            .font(.title2)
                            .foregroundStyle(marked ? Color.accentColor : Color.secondary)
                            .background(Circle().fill(.background))
                            .padding(8)
                            .accessibilityLabel(marked ? L("Selected") : L("Not selected"))
                    }
                }
                .opacity(batch.selecting && !selectable ? 0.4 : 1)
        }
        .libraryCardButtonStyle(grid: !list, pad: "steam:\(item.id)")
    }

    /// An installed game (by Madeira's download or by Steam's client) opens its
    /// Game details page; any other game opens its download sheet.
    private func select(_ item: SteamGamesRules.Item) {
        if let installed = item.installed {
            open(LibraryModel.shared.steamEntry(installed, title: item.name))
        } else {
            selected = SteamGameSelection(id: item.id)
        }
    }
}

/// Add a Free Game's question: Apple's form in a medium sheet. The field sits in a grouped row with
/// the explanation under it; Cancel and Add are in the navigation bar, so nothing lines up by hand.
struct FreeGameSheet: View {
    @Binding var text: String
    let add: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L("App ID or store link"), text: $text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.done)
                        .focused($focused)
                        .onSubmit { if !trimmed.isEmpty { add(text) } }
                } footer: {
                    Text(L("A free-to-play Steam game you have never added, such as Team Fortress 2 (440). Steam adds it to your account."))
                }
            }
            .navigationTitle(L("Add a Free Game"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(L("Add")) { add(text) }.disabled(trimmed.isEmpty) }
            }
        }
        .presentationDetents([.medium])
        .padSheet()
        .task { try? await Task.sleep(for: .milliseconds(250)); focused = true }
    }
}

/// The signed-out Steam section's invitation to sign in.
struct SteamSignInCard: View {
    var signIn: () -> Void
    var body: some View {
        Button(action: signIn) {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 30)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sign in to Steam").font(.headline)
                    Text("See your Steam games here and install them without leaving Madeira.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }.padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
            .padItem("signin:steam", cornerRadius: 16, press: signIn)
    }
}

// MARK: - Artwork

/// A game's artwork: its candidates in turn until one loads.
struct SteamGameArtwork: View {
    let appID: Int
    /// A game that is not downloaded: no controller glyph while the artwork loads (the
    /// card draws its download glyph instead), and a soft circle of blur in the middle
    /// of the art for that glyph to sit on.
    var notDownloaded = false
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @State private var index = 0

    var body: some View {
        if LibraryCachedArtwork.enabled {
            // The cache's copy, the blur spot baked in for a not-downloaded game as the zoomable grid draws it (LibraryCoverCache.swift).
            LibraryCachedArtwork(source: cachedSource, glyph: notDownloaded ? nil : "gamecontroller.fill")
        } else {
            asyncArtwork
        }
    }

    private var cachedSource: LibraryCoverCache.Source {
        var source = LibraryCoverCache.Source.steam(appID)
        source.spot = notDownloaded
        return source
    }

    @ViewBuilder private var asyncArtwork: some View {
        let urls = SteamGamesRules.artwork(appID: appID) { steam.game($0) }
        GeometryReader { geometry in
            ZStack {
                Color(uiColor: .secondarySystemFill)
                if !notDownloaded {
                    Image(systemName: "gamecontroller.fill").font(.largeTitle).foregroundStyle(.secondary)
                }
                AsyncImage(url: index < urls.count ? urls[index] : nil) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                            .overlay { if notDownloaded { SteamArtworkBlurSpot(image: image, size: geometry.size) } }
                    case .failure:
                        Color.clear.onAppear { if index + 1 < urls.count { index += 1 } }
                    default:
                        Color.clear
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .accessibilityHidden(true)
        .task(id: appID) { index = 0 }
    }
}

/// A soft circle of progressive blur in the middle of a game's artwork, under a
/// not-downloaded game's download glyph. There is no variable blur for views, so
/// it stacks copies of the same loaded image, each blurred more and masked to a
/// smaller radial fade: the blur ramps from the centre out to the sharp artwork
/// with no edge. Sizes follow the artwork's shorter side, so a list thumbnail gets
/// the same look as a grid card.
private struct SteamArtworkBlurSpot: View {
    let image: Image
    let size: CGSize
    /// (blur radius, fade radius) as fractions of the shorter side, outermost first.
    private static let steps: [(blur: CGFloat, radius: CGFloat)] = [(0.008, 0.55), (0.015, 0.42), (0.025, 0.30)]

    var body: some View {
        let side = min(size.width, size.height)
        ZStack {
            ForEach(Self.steps.indices, id: \.self) { i in
                image.resizable().scaledToFill()
                    .frame(width: size.width, height: size.height).clipped()
                    .blur(radius: side * Self.steps[i].blur, opaque: true)
                    .mask {
                        RadialGradient(stops: [.init(color: .black, location: 0), .init(color: .black.opacity(0.85), location: 0.35),
                                               .init(color: .black.opacity(0.35), location: 0.7), .init(color: .clear, location: 1)],
                                       center: .center, startRadius: 0, endRadius: side * Self.steps[i].radius)
                    }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Cards

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
}

extension SteamOwnedLibrary.Download {
    var transfer: SteamGamesRules.Transfer {
        switch state {
        case .queued: return .queued
        case .active: return .active(percent: Int(progress.fraction * 100))
        case .paused: return .paused
        case .failed: return .failed
        }
    }
}

/// A game's card, or its row in the library's list layouts (as the fork's
/// library rows: artwork, name, state and playtime, or the download's progress).
/// Handed its state by the section, which watches the three models: a change that is not this card's leaves it alone.
struct SteamGameCell: View {
    /// What the card shows of its game, read from the three models at once.
    struct CardState {
        var download: SteamOwnedLibrary.Download?
        var status: SteamGamesRules.Status
        var entry: LibraryEntry?
        var playtime: SteamPlaytime?
        var build: Int?
        var launchesKnown: Bool

        @MainActor static func now(_ item: SteamGamesRules.Item) -> CardState {
            let steam = SteamOwnedLibrary.shared, games = SteamGamesModel.shared
            let download = steam.downloads[item.id]
            // (manifest-keep) A game whose record cannot be read, with or without a kept entry, says so.
            let status: SteamGamesRules.Status = download == nil && ManifestKeep.isBroken(item.id) ? .needsRepair
                : SteamGamesRules.status(installed: item.installed, transfer: download?.transfer,
                                         updateAvailable: steam.updateAvailable(appID: item.id, installedBuild: games.builds[item.id],
                                                                                installedBranch: games.branches[item.id]))
            // An installed game's format (bits, graphics API, size) is kept on its library entry.
            return CardState(download: download, status: status, entry: LibraryModel.shared.entry(steamAppID: item.id),
                         playtime: steam.playtime[item.id], build: games.builds[item.id],
                         launchesKnown: steam.game(item.id)?.launches != nil)
        }
    }

    let item: SteamGamesRules.Item
    let state: CardState
    var list = false
    var dense = false

    var body: some View {
        let download = state.download, status = state.status, entry = state.entry
        let notDownloaded = item.installed?.installed != true && download == nil
        Group {
            if list && dense {
                // One short row per game.
                HStack(spacing: 10) {
                    SteamGameArtwork(appID: item.id, notDownloaded: notDownloaded).frame(width: 28, height: 42)
                        .overlay { if notDownloaded { notDownloadedFace(.caption) } }
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                        if let download { SteamDownloadStatus(download: download) }
                        else if let summary = state.playtime?.summary {
                            Text(summary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 6)
                    pills(status, entry).fixedSize()
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            } else if list {
                HStack(spacing: 14) {
                    SteamGameArtwork(appID: item.id, notDownloaded: notDownloaded).frame(width: 48, height: 72)
                        .overlay { overlay(download) }
                        .overlay { if notDownloaded { notDownloadedFace(.title3) } }
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.name).font(.headline).lineLimit(2)
                        if let download { SteamDownloadStatus(download: download) } else { pills(status, entry) }
                        if download == nil, let summary = state.playtime?.summary {
                            Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }.padding(10).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    SteamGameArtwork(appID: item.id, notDownloaded: notDownloaded).aspectRatio(2.0 / 3.0, contentMode: .fit)
                        .overlay { overlay(download) }
                        .overlay { if notDownloaded { notDownloadedFace(.largeTitle) } }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .modifier(LibraryCardArtworkPress())
                    Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                    pills(status, entry)
                    if let played = state.playtime?.played {
                        Text(played).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }.padding(4)
            }
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
        // Read once per install folder, build and picked program, and again when Steam's
        // launch configuration arrives (LibraryModel.refreshSteamMetadata).
        .task(id: "\(status.showsFormat) \(item.installed?.windowsInstallPath ?? "") \(state.build ?? 0) " +
                  "\(entry?.steamProgram ?? "") \(state.launchesKnown)", priority: .utility) {
            if status.showsFormat, let game = item.installed { await LibraryModel.shared.refreshSteamMetadata(game, title: item.name) }
        }
    }

    /// An installed game shows the pills of any library game (bits, graphics API,
    /// size, and "Update" when a newer build exists); any other state its badge.
    @ViewBuilder private func pills(_ status: SteamGamesRules.Status, _ entry: LibraryEntry?) -> some View {
        if status.showsFormat, let entry {
            LibraryBadges(entry: entry, note: status.badge).foregroundStyle(.secondary)
        } else if let text = status.badge {
            badge(text)
        }
    }

    private func badge(_ text: String) -> some View {
        Text(L(text))
            .font(.caption2.weight(.medium)).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 4)
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(.secondary)
    }

    /// A game that is not downloaded: its artwork dimmed with black, which darkens it
    /// in light and dark mode alike (fading it instead lightened it in light mode and
    /// let the placeholder controller show through the art), under an iCloud-style
    /// download glyph at half opacity. The artwork blurs softly under the glyph
    /// (SteamArtworkBlurSpot).
    private func notDownloadedFace(_ font: Font) -> some View {
        ZStack {
            Color.black.opacity(0.4)
            Image(systemName: "icloud.and.arrow.down").font(font.weight(.medium))
                .foregroundStyle(.white.opacity(0.5))
        }
    }

    @ViewBuilder private func overlay(_ download: SteamOwnedLibrary.Download?) -> some View {
        if let download {
            ZStack {
                Color.black.opacity(0.45)
                switch download.state {
                case .active:
                    ProgressView(value: download.progress.fraction).progressViewStyle(.circular).tint(.white)
                case .queued: Image(systemName: "clock").font(.title2).foregroundStyle(.white)
                case .paused: Image(systemName: "pause.circle.fill").font(.title).foregroundStyle(.white)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.yellow)
                }
            }
        }
    }
}

/// env.MADEIRA_LIBRARY_SMOOTH_SCROLL = 0: the card watches the three models itself, as before.
private struct SteamGameLiveCell: View {
    let item: SteamGamesRules.Item
    let list: Bool
    let dense: Bool
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var games = SteamGamesModel.shared
    @ObservedObject private var library = LibraryModel.shared
    var body: some View { SteamGameCell(item: item, state: .now(item), list: list, dense: dense) }
}

/// Progress, speed and the state of one download.
struct SteamDownloadStatus: View {
    let download: SteamOwnedLibrary.Download
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: download.progress.fraction)
            Text(caption).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if let source { source.font(.caption).foregroundStyle(.secondary) }
            if source != nil, let miss = download.progress.pcMiss {
                Text(miss).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    /// Where the bytes come from while downloading: the PC on this network
    /// (Steam's local network game transfers) or Steam's servers.
    private var source: Label<Text, Image>? {
        let p = download.progress
        guard case .active = download.state, p.phase == .downloading else { return nil }
        if let pc = p.pcName {
            if p.pcDropped { return Label("From Steam's servers (\(pc) stopped answering)", systemImage: "cloud") }
            let sent = p.pcBytes > 0 ? " · \(formatBytes(Int64(p.pcBytes))) so far" : ""
            return Label("From \(pc) on this network\(sent)", systemImage: "desktopcomputer")
        }
        return Label("From Steam's servers", systemImage: "cloud")
    }
    private var caption: String {
        let p = download.progress
        switch download.state {
        case .queued: return "Waiting to start…"
        case .paused: return p.totalBytes > 0 ? "Paused at \(Int(p.fraction * 100))%" : "Paused"
        case .failed(let message): return message
        case .active:
            switch p.phase {
            case .preparing:
                switch p.step {
                case .start: return "Preparing download…"
                case .fileList: return "Getting the game's file list from Steam…"
                case .files: return "Looking over the game's files…"
                }
            case .checking:
                let done = p.checkTotal > 0 ? Int(Double(p.checkDone) / Double(p.checkTotal) * 100) : 0
                return "Checking files already there: \(done)% · \(formatBytes(Int64(p.checkDone))) of \(formatBytes(Int64(p.checkTotal)))"
            case .finishing: return "Finishing…"
            case .downloading:
                var parts = ["\(Int(p.fraction * 100))%", "\(formatBytes(Int64(p.doneBytes))) of \(formatBytes(Int64(p.totalBytes)))"]
                // Files already on the drive are checked, not downloaded again.
                if p.reusedBytes > 0 { parts.append("\(formatBytes(Int64(p.reusedBytes))) already there") }
                if p.bytesPerSecond > 0 {
                    parts.append("\(formatBytes(Int64(p.bytesPerSecond)))/s")
                    let left = Double(p.totalBytes - min(p.doneBytes, p.totalBytes)) / p.bytesPerSecond
                    // Unknown while files on the drive are still being checked.
                    if left.isFinite, left > 60, p.reusedBytes == 0 { parts.append("about \(Int(left / 60) + 1) min left") }
                }
                return parts.joined(separator: " · ")
            }
        }
    }
}

// MARK: - Game language

/// Tells the pages that show a game's language that a choice changed
/// (SteamLanguage keeps the choices).
final class SteamGameLanguageChoices: ObservableObject {
    static let shared = SteamGameLanguageChoices()

    @MainActor func choose(_ appID: Int, _ code: String?) {
        SteamLanguage.chooseForGame(UInt32(appID), code)
        objectWillChange.send()
    }
}

/// Game language on a Steam game's pages: Default follows Settings › Steam ›
/// Game language; the list is the languages the game supports (all of them
/// when the cached library does not say).
struct SteamGameLanguagePicker: View {
    let appID: Int
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var choices = SteamGameLanguageChoices.shared

    var body: some View {
        let game = steam.game(appID)
        let supported = Set((game?.languages ?? []) + (game?.depotLanguages ?? []))
        let current = SteamLanguage.gameChoice(UInt32(appID))
        let options = SteamLanguage.all.filter { supported.isEmpty || supported.contains($0.code) || $0.code == current }
        let language = Binding(get: { current ?? "" }, set: { choices.choose(appID, $0.isEmpty ? nil : $0) })
        Picker("Game language", selection: language) {
            Text("Default (\(SteamLanguage.name(SteamLanguage.download)))").tag("")
            ForEach(options, id: \.code) { Text($0.name).tag($0.code) }
        }
        .pickerStyle(.navigationLink)
        .padPicker("st-game-language", language, [""] + options.map { $0.code })
        if let current, let refused = SteamLanguage.refused(UInt32(appID)) {
            let missing = SteamLanguage.name(refused), used = SteamLanguage.name(current)
            Text("Your copy of this game does not include \(missing). Madeira uses \(used), which it includes.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Version (Steam branches)

/// Tells the pages that show a game's version that the choice or the kept beta
/// code changed (SteamBranch keeps them).
final class SteamBranchChoices: ObservableObject {
    static let shared = SteamBranchChoices()

    @MainActor func choose(_ appID: Int, _ name: String) {
        SteamBranch.choose(name, for: appID)
        objectWillChange.send()
    }

    @MainActor func forgetCode(_ appID: Int) {
        SteamBranch.setCode(nil, branches: [], for: appID)
        objectWillChange.send()
    }

    @MainActor func changed() { objectWillChange.send() }
}

/// Version on a Steam game's pages, like Steam's Betas tab: the public build and
/// the game's beta branches, a password-protected one once its beta code was
/// entered here. The choice applies to the game's next download, update or
/// repair. Shown when Steam lists a beta for the game; the pages that show it
/// read the game's branches again once per run (SteamOwnedLibrary.refreshBranches).
struct SteamBranchPicker: View {
    let appID: Int
    /// The branch the install record names; nil before the game is installed.
    var installedBranch: String?
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var choices = SteamBranchChoices.shared
    @State private var askingCode = false
    @State private var code = ""
    @State private var checking = false
    @State private var codeResult: String?

    var body: some View {
        let branches = steam.game(appID)?.branches ?? []
        let unlocked = Set(SteamBranch.unlocked(appID))
        let options = branches.filter { !$0.passwordRequired || unlocked.contains($0.name) }
        let current = SteamBranch.chosen(appID)
        let hasPrivate = branches.contains(where: \.passwordRequired) || !unlocked.isEmpty
        Group {
            if branches.count > 1 || current != SteamAppInfo.publicBranch {
                let version = Binding(get: { current }, set: { choices.choose(appID, $0) })
                Picker("Version", selection: version) {
                    ForEach(options, id: \.name) { Text(Self.label($0)).tag($0.name) }
                    if !options.contains(where: { $0.name == current }) { Text(current).tag(current) }
                }
                .pickerStyle(.navigationLink)
                .padPicker("st-version", version, options.map { $0.name })
                if let note = note(current, branches: branches) {
                    Text(note).font(.caption).foregroundStyle(current == SteamAppInfo.publicBranch ? Color.secondary : Color.orange)
                }
                if hasPrivate {
                    if SteamBranch.code(appID) == nil {
                        Button { code = ""; codeResult = nil; askingCode = true } label: {
                            Label("Enter beta code", systemImage: "key")
                        }.disabled(!steam.signedIn || checking)
                        .padRow("st-beta-code", when: steam.signedIn && !checking) { code = ""; codeResult = nil; askingCode = true }
                    } else {
                        Button("Remove beta code", role: .destructive) { choices.forgetCode(appID) }
                            .padRow("st-beta-code-remove") { choices.forgetCode(appID) }
                    }
                }
                if checking { LabeledContent("Checking the beta code") { ProgressView() } }
                if let codeResult { Text(codeResult).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .alert("Beta code", isPresented: $askingCode) {
            TextField("Code", text: $code)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Check") { check() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The code the game's developer gave for a private beta, as in Steam's Betas tab. Steam checks it.")
        }
    }

    /// "public" reads as Steam's own label; a beta shows its description when it has one.
    static func label(_ branch: SteamAppInfo.Branch) -> String {
        if branch.name == SteamAppInfo.publicBranch { return "Public (default)" }
        return branch.description.isEmpty ? branch.name : "\(branch.name) – \(branch.description.prefix(60))"
    }

    private func note(_ current: String, branches: [SteamAppInfo.Branch]) -> String? {
        let installed = installedBranch ?? SteamAppInfo.publicBranch
        if installedBranch != nil, current != installed {
            return current == SteamAppInfo.publicBranch
                ? "Installed: \(installed). Download below goes back to the public build."
                : "Installed: \(installed == SteamAppInfo.publicBranch ? "public" : installed). Download below switches to \(current)."
        }
        guard current != SteamAppInfo.publicBranch else { return nil }
        if branches.contains(where: { $0.name == current && $0.passwordRequired }), SteamBranch.code(appID) == nil {
            return "This beta needs its beta code."
        }
        return "A beta build: it can be unstable, and its saves may not work on the public build."
    }

    private func check() {
        let typed = code
        checking = true
        codeResult = nil
        Task { @MainActor in
            defer { checking = false }
            let (opened, problem) = await steam.enterBetaCode(typed, appID: appID)
            if let problem {
                codeResult = problem
            } else if opened.isEmpty {
                codeResult = "Steam did not accept that code for this game."
            } else {
                codeResult = "Opened: " + opened.joined(separator: ", ") + "."
                if opened.count == 1 { choices.choose(appID, opened[0]) } else { choices.changed() }
            }
        }
    }
}

// MARK: - DLC

/// Tells the pages that show a game's DLC that a switch moved (SteamDLC keeps
/// the choices).
final class SteamDLCChoices: ObservableObject {
    static let shared = SteamDLCChoices()

    @MainActor func set(_ dlcID: Int, on: Bool, for appID: Int) {
        SteamDLC.setOn(dlcID, on, for: appID)
        objectWillChange.send()
    }
}

/// The DLC the account owns for a Steam game: a switch for each one with files
/// (on: downloaded with the game), its size and, for an installed game, whether
/// the install has it. A DLC without files only unlocks content: no switch.
struct SteamDLCRows: View {
    let appID: Int
    /// The depots the game's install record holds; nil before it is installed.
    var installedDepots: Set<Int>?
    /// The DLC the install record names (`dlcappid`), with their bytes.
    var installedDLC: [Int: Int64] = [:]
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var choices = SteamDLCChoices.shared

    var body: some View {
        let off = SteamDLC.off(appID)
        ForEach(steam.game(appID)?.dlc ?? []) { dlc in
            if dlc.depots.isEmpty {
                LabeledContent(dlc.name, value: "No download")
            } else {
                let on = Binding(get: { !off.contains(dlc.id) }, set: { choices.set(dlc.id, on: $0, for: appID) })
                Toggle(isOn: on) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dlc.name)
                        let note = detail(dlc)
                        if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .padToggle("st-dlc-\(dlc.id)", on)

            }
        }
    }

    /// Its size when Steam states one (old games often do not) and, for an
    /// installed game, whether the install record has it (by its depots or
    /// by `dlcappid`, with the recorded size).
    private func detail(_ dlc: SteamOwnedDLC) -> String {
        let size = dlc.downloadBytes > 0 ? "About " + formatBytes(Int64(clamping: dlc.downloadBytes)) : nil
        guard let installedDepots else { return size ?? "" }
        if let bytes = installedDLC[dlc.id] { return bytes > 0 ? "Installed, " + formatBytes(bytes) : "Installed" }
        if Set(dlc.depots).isSubset(of: installedDepots) { return "Installed" }
        return size.map { $0 + ", not installed" } ?? "Not installed"
    }
}

// MARK: - Download sheet

/// A game the account owns that is not installed: Install, Pause, Resume and
/// Cancel of its download. When the download finishes the sheet's button reads
/// Open, which opens the game's Game details page, where Play starts it.
struct SteamGameSheet: View {
    let appID: Int
    /// Opens the installed game's Game details page (after this sheet closes).
    var open: (LibraryEntry) -> Void
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var games = SteamGamesModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var freeSpace: Int64?
    /// (sheet-update) Update was pressed in this sheet.
    @State private var updateTried = false
    @State private var partial = false
    /// False until the partial-download check has answered (it runs off the main thread).
    @State private var partialKnown = false
    @State private var confirmCancel = false
    @ObservedObject private var drives = ExternalDrives.shared
    /// Redraws the sizes when a DLC switch changes (dlc-size-total).
    @ObservedObject private var dlcChoices = SteamDLCChoices.shared
    /// Where a new download goes (Install on); the setting's choice by default.
    @State private var target: String?
    /// `env.MADEIRA_DLC_SIZE_TOTAL = 0`: the size rows show the game alone, as 0.2.85.
    static let dlcSizeTotal = MadeiraConfig.flag("MADEIRA_DLC_SIZE_TOTAL")
    /// `env.MADEIRA_PAUSE_FILLED = 0`: Pause is the light bordered button again, as 0.2.85.
    static let pauseFilled = MadeiraConfig.flag("MADEIRA_PAUSE_FILLED")

    /// The DLC that downloads with the game (owned, has files, switched on): bytes to download and on disk,
    /// and whether every one of them states a size.
    private func dlcOn(_ game: SteamOwnedGame) -> (download: UInt64, install: UInt64, downloadKnown: Bool, installKnown: Bool) {
        guard Self.dlcSizeTotal, SteamOwnedLibrary.dlcEnabled, let dlc = game.dlc else { return (0, 0, true, true) }
        let off = SteamDLC.off(appID)
        var download: UInt64 = 0, install: UInt64 = 0, downloadKnown = true, installKnown = true
        for item in dlc where !item.depots.isEmpty && !off.contains(item.id) {
            download = download.addingReportingOverflow(item.downloadBytes).overflow ? .max : download + item.downloadBytes
            install = install.addingReportingOverflow(item.installBytes).overflow ? .max : install + item.installBytes
            if item.downloadBytes == 0 { downloadKnown = false }
            if item.installBytes == 0 { installKnown = false }
        }
        return (download, install, downloadKnown, installKnown)
    }

    /// "About 97.69 GB", with "Game 28.78 GB + DLC 68.91 GB" under it when DLC is on.
    @ViewBuilder private func sizeRow(_ title: String, game: UInt64, dlc: UInt64, allKnown: Bool) -> some View {
        if dlc == 0 {
            LabeledContent(L(title), value: (allKnown ? "About " : "At least ") + formatBytes(Int64(clamping: game)))
        } else {
            let sum = game.addingReportingOverflow(dlc)
            LabeledContent(L(title)) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text((allKnown ? "About " : "At least ") + formatBytes(Int64(clamping: sum.overflow ? UInt64.max : sum.partialValue)))
                    Text("Game \(formatBytes(Int64(clamping: game))) + DLC \(formatBytes(Int64(clamping: dlc)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    /// "Why this rating" for the run pill in the top card.
    @State private var runWhy = false
    /// (install-on-retarget) A place picked for a download under way, waiting for its yes.
    @State private var askMove: (library: String, oldConnected: Bool)?

    /// The run pill's game: the Library's copy of this Steam app when there is one, else a stand-in
    /// that carries only the app id (so the lookup is steam:<id>, as on the game page).
    private func runBadgeEntry(_ name: String) -> LibraryEntry {
        if let saved = LibraryModel.shared.entries.first(where: { $0.steamAppID == appID }) { return saved }
        var entry = LibraryEntry(title: name, relativePath: "", bits: 0)
        entry.steamAppID = appID
        return entry
    }

    var body: some View {
        let owned = SteamOwnedLibrary.enabled ? steam.listed : []
        let item = SteamGamesRules.items(installed: games.games, owned: owned, search: "").first { $0.id == appID }
        NavigationStack {
            Form {
                if let item {
                    Section {
                        HStack(spacing: 20) {
                            SteamGameArtwork(appID: appID).frame(width: 120, height: 180)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            VStack(alignment: .leading, spacing: 12) {
                                Text(item.name).font(.title2.bold())
                                if let summary = steam.playtime[appID]?.summary {
                                    Text(summary).font(.subheadline).foregroundStyle(.secondary)
                                }
                                if RunBadge.enabled {
                                    let runEntry = runBadgeEntry(item.name)
                                    RunStatusPill(entry: runEntry, padID: "ss-run-status", pad: false) { runWhy = true }
                                        .sheet(isPresented: Self.whyTop ? .constant(false) : $runWhy) { RunStatusWhySheet(entry: runEntry) }
                                }
                                primaryAction(item)
                                    .disabled(steam.retargeting.contains(appID))
                                    .padSheet { primaryPress(item)?() }
                                    // (run-badge-store) Y in this sheet: "Why this rating", as on the game page.
                                    .padLayerAlt(RunBadge.enabled ? { runWhy = true } : nil)
                            }
                        }.padding(.vertical, 24)
                            .listRowBackground(
                                SteamGameArtwork(appID: appID).blur(radius: 4)
                                    .overlay(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.55))
                                    .clipped()
                            )
                    }
                    if let download = steam.downloads[appID] {
                        Section("Download") {
                            SteamDownloadStatus(download: download)
                            Button("Cancel download", role: .destructive) { confirmCancel = true }
                                .disabled(steam.retargeting.contains(appID))
                            if case .failed = download.state {
                                Text("Downloaded parts are kept. Try again to continue where it stopped.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section {
                        if SteamOwnedLibrary.retargetEnabled {
                            installOnRow(item)
                        } else {
                        let choices = drives.steamTargets
                        if choices.count > 1, item.owned != nil, !games.games.contains(where: { $0.id == appID }) {
                            Picker("Install on", selection: Binding(get: { target ?? steam.library(for: appID) }, set: { target = $0 })) {
                                ForEach(choices, id: \.library) { Text($0.name).tag($0.library) }
                            }
                            .disabled(steam.downloads[appID] != nil || partial || !partialKnown)
                        }
                        }
                        if item.installed == nil { SteamGameLanguagePicker(appID: appID) }
                        if item.installed == nil { SteamBranchPicker(appID: appID) }
                        if item.installed == nil, let game = steam.game(appID) {
                            let dlc = dlcOn(game)
                            if let bytes = game.downloadBytes {
                                sizeRow("Download size", game: bytes, dlc: dlc.download, allKnown: dlc.downloadKnown)
                            }
                            if let bytes = game.installBytes {
                                sizeRow("Size on this device", game: bytes, dlc: dlc.install, allKnown: dlc.installKnown)
                            }
                            if game.downloadBytes == nil && game.installBytes == nil {
                                Text("Steam states no size for this game. Refresh your Steam library to read it again.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let freeSpace { LabeledContent("Free space there", value: formatBytes(freeSpace)) }
                        Text(SteamGameSheet.downloadNote)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if item.installed == nil, SteamOwnedLibrary.dlcEnabled, let dlc = steam.game(appID)?.dlc, !dlc.isEmpty {
                        Section {
                            SteamDLCRows(appID: appID)
                        } header: {
                            Text("DLC")
                        } footer: {
                            Text("DLC you own downloads with the game, as in Steam. Turn one off to leave its files out; a change applies when the download next starts or resumes. " + (Self.dlcSizeTotal ? "The sizes above include the DLC that is on." : "The sizes above are the game's alone."))
                        }
                    }
                    Section {
                        Link(destination: URL(string: "https://store.steampowered.com/app/\(appID)/")!) {
                            Label("View in the Steam Store", systemImage: "safari")
                        }
                    }
                } else {
                    ContentUnavailableView("Game unavailable", systemImage: "questionmark.square.dashed",
                                           description: Text("Refresh your Steam library and try again."))
                }
            }
            .navigationTitle("Steam").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: "\(String(describing: steam.downloads[appID]?.state))\(target ?? "")") {
                let found = await steam.hasPartialDownloadAsync(appID)
                if Task.isCancelled { return }   // a newer run owns the answer
                partial = found; partialKnown = true
                freeSpace = SteamOwnedLibrary.drive.appendingPathComponent(target ?? steam.library(for: appID)).freeSpace
            }
            .task(id: appID) { await steam.refreshBranches(appID) }
            .confirmationDialog("Cancel this download? Downloaded files are deleted.", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Cancel download", role: .destructive) {
                    steam.cancelInstall(appID, installed: games.games.contains { $0.id == appID })
                }
                Button("Keep downloading", role: .cancel) {}
            }
        }
        // (why-sheet-top) Presented from the sheet itself, not from inside its first row.
        .sheet(isPresented: Self.whyTop ? $runWhy : .constant(false)) { RunStatusWhySheet(entry: runBadgeEntry(item?.name ?? "")) }
    }

    /// (why-sheet-top, Nov 25 2026) "Why this rating" over this sheet hung off the rating pill inside
    /// the Form's first row. While another game downloaded, that row was rebuilt with every progress
    /// update, and the why sheet closed and reopened about 20 times in 2 s (the maintainer's 0.2.100 iPad log,
    /// 21:45:15.49 to 21:45:17.29: "layer sheet closed" / "layer sheet opened" / "why sheet: Schedule I"
    /// over and over, cause from the log's timing, not proven). It is now attached to the sheet's
    /// NavigationStack, outside the list. env.MADEIRA_WHY_SHEET_TOP = 0: on the pill, as 0.2.100.
    static let whyTop = MadeiraConfig.flag("MADEIRA_WHY_SHEET_TOP")

    /// (install-on-retarget) Install on, also while a download is stuck on an unplugged drive (the maintainer,
    /// Nov 22: Fallout 4 failed with "steam is not connected" and the row was gone, because only
    /// connected drives are listed). That drive is listed as not connected, so the row says where the
    /// download is aimed. For a download already under way (or one with a place of its own, which a
    /// relaunch keeps), a pick asks first, then moves the download (SteamOwnedLibrary.retarget).
    /// Drive names read as drives ("steam" was the folder's own name). Connected or not comes from the
    /// drives mounted this launch (steamTargets), never a drive read in body.
    /// The controller: A on the row asks where to (the same question); before a download, A and the
    /// D-pad step through the places as on other pickers.
    @ViewBuilder private func installOnRow(_ item: SteamGamesRules.Item) -> some View {
        let mounted = drives.steamTargets
        let connected = Set(mounted.compactMap { ExternalDrives.driveName(library: $0.library) })
        // Settings › External drives picked a drive that is unplugged and this game has no place of its
        // own: its download fails on that drive (SteamOwnedLibrary.run), so the row shows that drive.
        let settingMissing = target == nil && steam.chosenLibrary(for: appID) == nil ? ExternalDrives.steamInstallMissing : nil
        let started = steam.downloads[appID] != nil || partial || steam.chosenLibrary(for: appID) != nil
        let current = settingMissing.map { "External/\($0)/SteamLibrary/steamapps" }
            ?? (started ? steam.library(for: appID) : (target ?? steam.library(for: appID)))
        let missing = settingMissing ?? ExternalDrives.driveName(library: current).flatMap { connected.contains($0) ? nil : $0 }
        let base: [(name: String, library: String)] = mounted.map { choice in
            (ExternalDrives.driveName(library: choice.library).map { Self.driveLabel($0) } ?? choice.name, choice.library)
        }
        let extra: [(name: String, library: String)] = missing.flatMap { name in
            base.contains { $0.library == current } ? nil : [(String(format: L("%@, not connected"), Self.driveLabel(name)), current)]
        } ?? []
        let choices = base + extra
        let state = steam.downloads[appID]?.state
        let busy = state == .active || state == .queued || steam.retargeting.contains(appID) || !partialKnown
        let oldConnected = ExternalDrives.driveName(library: current).map { connected.contains($0) } ?? true
        if choices.count > 1, item.owned != nil, !games.games.contains(where: { $0.id == appID }) {
            let pick = Binding<String>(get: { current }, set: { new in
                guard new != current else { return }
                if started { target = nil; askMove = (new, oldConnected) } else { target = new }
            })
            Picker("Install on", selection: pick) {
                ForEach(choices, id: \.library) { Text($0.name).tag($0.library) }
            }
            .disabled(busy)
            .modifier(InstallOnPad(started: started, busy: busy, pick: pick, values: choices.map(\.library), ask: {
                askMove = (choices.first { $0.library != current }?.library ?? current, oldConnected)
            }))
            .confirmationDialog(L("Download to another place?"),
                                isPresented: Binding(get: { askMove != nil }, set: { if !$0 { askMove = nil } }),
                                titleVisibility: .visible, presenting: askMove) { ask in
                ForEach(choices.filter { $0.library != current }, id: \.library) { place in
                    Button(String(format: L("Download to %@"), place.name)) {
                        steam.retarget(appID, to: place.library, oldConnected: ask.oldConnected)
                    }
                }
                Button(L("Cancel"), role: .cancel) {}
            } message: { ask in
                Text(ask.oldConnected ? L("The parts downloaded so far move there, and the download continues.")
                                      : L("The drive is not connected, so its parts stay on it and the download starts over there."))
            }
            if steam.retargeting.contains(appID) {
                Text("Moving the parts downloaded so far…").font(.caption).foregroundStyle(.secondary)
            } else if started, missing != nil {
                Text("Pick another place to download there instead. The parts already on the drive can't be moved while it is unplugged, so the download starts over there.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    /// A drive by name: "steam" reads as "Steam drive".
    static func driveLabel(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let capital = trimmed.prefix(1).uppercased() + trimmed.dropFirst()
        return capital.lowercased().hasSuffix("drive") ? capital : capital + " " + L("drive")
    }

    static let downloadNote = "Games download directly from Steam with your account, to this device or to the drive picked under Install on. You can leave Madeira while it downloads: on iOS 26 and later iOS shows the download's progress and keeps it going; on earlier versions it pauses after a short while and continues when you return. A download pauses while a game is running and continues afterwards."

    /// (sheet-update) An installed game Madeira manages that Steam lists as not fully installed (Steam
    /// wants an update: the Store list's "Update"), or that has a newer build on Steam (the game page's
    /// "Update available — download"): the sheet's main button is Update, with Open under it.
    /// the maintainer, Nov 24 2026 (0.2.100 iPad): the Store list said "Update" for CS2, its sheet offered only
    /// Open and Done, and he closed it with nothing started (log 21:41:15 tap on the bar's Done).
    /// env.MADEIRA_SHEET_UPDATE = 0: Open only, as in 0.2.100. Read once.
    static let sheetUpdate = MadeiraConfig.flag("MADEIRA_SHEET_UPDATE")
    private func updateOffered(_ installed: DockGame) -> Bool {
        guard Self.sheetUpdate, SteamOwnedLibrary.enabled, steam.downloads[appID] == nil,
              SteamInstallPaths.isManaged(library: installed.library) else { return false }
        return !installed.installed
            || steam.updateAvailable(appID: appID, installedBuild: games.builds[appID], installedBranch: games.branches[appID])
    }
    /// (sheet-update) An installed game's update is downloading: the main button is Pause or Resume
    /// (as for a first install), not Open, so the press visibly did something.
    private var updating: Bool { Self.sheetUpdate && steam.downloads[appID] != nil }
    /// Update pressed in this sheet: an error shown under it is this press's, never an older one.
    private func startUpdate() {
        updateTried = true
        steam.error = nil
        LogStore.shared.log("[steam-sheet] update \(appID) from the sheet")
        steam.install(appID)
    }

    @ViewBuilder private func primaryAction(_ item: SteamGamesRules.Item) -> some View {
        if let installed = item.installed, updateOffered(installed) {
            VStack(alignment: .leading, spacing: 8) {
                Button { startUpdate() } label: { steamActionLabel("Update", symbol: "arrow.down.circle.fill") }
                .buttonStyle(.borderedProminent)
                .disabled(!steam.signedIn)
                Button {
                    let entry = LibraryModel.shared.steamEntry(installed, title: item.name)
                    dismiss(); open(entry)
                } label: { steamActionLabel("Open", symbol: "play.fill") }
                .buttonStyle(.bordered)
                // A on the sheet is Update; Open is its own controller item under it.
                .padItem("ss-open", capsule: true) {
                    let entry = LibraryModel.shared.steamEntry(installed, title: item.name)
                    dismiss(); open(entry)
                }
                if !steam.signedIn {
                    Text("Sign in to Steam to download the update.").font(.caption).foregroundStyle(.secondary)
                }
                if updateTried, let error = steam.error {
                    // Why the update did not start (no room, a file operation running...), in the sheet itself.
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if let installed = item.installed, !updating {
            // The download finished (or Steam's client installed the game): its Game details page.
            Button {
                let entry = LibraryModel.shared.steamEntry(installed, title: item.name)
                dismiss(); open(entry)
            } label: {
                HStack(spacing: 10) { Image(systemName: "play.fill"); Text("Open").fontWeight(.semibold) }.frame(minWidth: 100, minHeight: 30)
            }.buttonStyle(.borderedProminent)
        } else if let download = steam.downloads[appID] {
            switch download.state {
            case .active, .queued:
                if Self.pauseFilled {
                    // A light bordered button over the blurred cover read as faded or turned off (the maintainer, 0.2.84).
                    Button { steam.pause(appID) } label: { steamActionLabel("Pause", symbol: "pause.fill") }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button { steam.pause(appID) } label: { steamActionLabel("Pause", symbol: "pause.fill") }
                        .buttonStyle(.bordered)
                }
            case .paused:
                Button { steam.install(appID) } label: { steamActionLabel("Resume", symbol: "arrow.down.circle.fill") }
                    .buttonStyle(.borderedProminent)
            case .failed:
                Button { steam.install(appID) } label: { steamActionLabel("Try Again", symbol: "arrow.clockwise") }
                    .buttonStyle(.borderedProminent)
            }
        } else if ManifestKeep.isBroken(appID) {
            Button {} label: { steamActionLabel("Needs repair", symbol: "wrench.and.screwdriver") }
                .buttonStyle(.bordered).disabled(true)
        } else if item.owned != nil {
            Button { steam.install(appID, library: partial ? nil : target) } label: {
                steamActionLabel(partial ? "Resume download" : "Install", symbol: "arrow.down.circle.fill")
            }.buttonStyle(.borderedProminent).disabled(!steam.signedIn || !partialKnown)
        }
    }

    /// What A on a controller does on this sheet (PadHighlight.swift): the same as the button above.
    private func primaryPress(_ item: SteamGamesRules.Item) -> (() -> Void)? {
        // (install-on-retarget) Nothing while the download's parts move (the button is greyed too).
        if SteamOwnedLibrary.retargetEnabled, steam.retargeting.contains(appID) { return nil }
        if let installed = item.installed, updateOffered(installed) {
            return steam.signedIn ? { startUpdate() } : nil
        }
        if let installed = item.installed, !updating {
            // The download finished (or Steam's client installed the game): its Game details page.
            return { let entry = LibraryModel.shared.steamEntry(installed, title: item.name); dismiss(); open(entry) }
        } else if let download = steam.downloads[appID] {
            switch download.state {
            case .active, .queued:
                return { steam.pause(appID) }
            case .paused:
                return { steam.install(appID) }
            case .failed:
                return { steam.install(appID) }
            }
        } else if ManifestKeep.isBroken(appID) {
            return nil
        } else if item.owned != nil {
            return steam.signedIn && partialKnown ? { steam.install(appID, library: partial ? nil : target) } : nil
        }
        return nil
    }
}

/// Explicit glyph and title: a Label inside a bordered button in a Form row
/// renders title-only, so the icon is drawn directly.
func steamActionLabel(_ title: String, symbol: String) -> some View {
    HStack(spacing: 8) {
        Image(systemName: symbol)
        Text(L(title)).fontWeight(.semibold)
    }.frame(minWidth: 100, minHeight: 30)
}

// MARK: - Game details: Steam Cloud

/// The Steam Cloud section of a Steam game's Game details page: how the
/// account's cloud saves compare with the saves in the prefix, and the
/// download of cloud saves. A save that differs on the two sides is never
/// replaced without the user choosing it here (docs/STEAM_CLOUD.md).
/// The session menu's "Upload saves and close Madeira" (SteamOwnedLibrary.uploadForQuit).
struct SteamCloudQuitRow: View {
    let appID: Int
    /// The Session menu's Quit game button: drawn beside Upload saves, or alone when
    /// the upload is not offered (not signed in).
    var beside: AnyView? = nil
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @State private var confirmReplace = false

    private var working: Bool { if case .working = steam.cloudQuit { return true }; if case .done = steam.cloudQuit { return true }; return false }

    private func run(replaceCloud: Bool) {
        Task {
            await steam.uploadForQuit(appID, replaceCloud: replaceCloud)
            guard case .done(let count) = steam.cloudQuit else { return }
            LogStore.shared.log("[steam-cloud] app=\(appID) quit-upload done files=\(count): closing Madeira")
            LogTrail.playerCloses("Upload saves and close")   // (quit-upload-end)
            try? await Task.sleep(nanoseconds: 1_200_000_000)   // long enough to read the result
            exit(0)
        }
    }

    var body: some View {
        if SteamOwnedLibrary.cloudQuitEnabled, steam.signedIn {
            VStack(alignment: .leading, spacing: 8) {
                if let beside {
                    HStack(spacing: 10) {
                        Button { run(replaceCloud: false) } label: {
                            VStack(spacing: 2) {
                                Label("Upload saves", systemImage: "icloud.and.arrow.up")
                                Text("and close").font(.caption2).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity)
                        }.buttonStyle(.bordered).tint(.gray).foregroundStyle(.primary).disabled(working)
                        .padItem("ss-upload", cornerRadius: 12, when: PadSessionMenu.on && !working) { run(replaceCloud: false) }
                        beside
                    }
                } else {
                    Button("Upload saves and close Madeira", systemImage: "icloud.and.arrow.up") { run(replaceCloud: false) }
                        .disabled(working)
                }
                switch steam.cloudQuit {
                case .working(let text):
                    HStack(spacing: 10) { ProgressView(); Text(text).font(.callout) }
                case .done(let count):
                    Label(count == 0 ? "Steam Cloud is already up to date. Closing…" : "Uploaded \(count) save\(count == 1 ? "" : "s"). Closing…",
                          systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
                case .failed(let message):
                    Text("Not uploaded, Madeira stays open: \(message)").font(.callout).foregroundStyle(.orange)
                case .conflict(let count):
                    Text("Not uploaded: \(count) save\(count == 1 ? " was" : "s were") also changed in Steam Cloud, by another device or with no record of a sync here. Uploading would replace the cloud's \(count == 1 ? "copy" : "copies").")
                        .font(.callout).foregroundStyle(.orange)
                    Button("Replace the Steam Cloud saves and close", role: .destructive) { confirmReplace = true }
                        .confirmationDialog("Replace the Steam Cloud saves with this device's?", isPresented: $confirmReplace, titleVisibility: .visible) {
                            Button("Replace the cloud saves", role: .destructive) { run(replaceCloud: true) }
                            Button("Cancel", role: .cancel) { }
                        } message: { Text("The saves in Steam Cloud are overwritten for every device. Their current copies are saved first, in Files › Madeira › Steam Cloud Backups.") }
                case nil:
                    EmptyView()
                }
                Text("Save in the game first. Steam signs out when the upload starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if let beside {
            beside
        }
    }
}

/// Whether Steam Cloud saves sync: Settings › Steam Cloud saves, kept in madeira.cfg as
/// env.MADEIRA_STEAM_CLOUD (on unless it is 0; docs/STEAM_CLOUD.md). Turning it back on
/// syncs the installed games at once.
@MainActor final class SteamCloudSetting: ObservableObject {
    static let shared = SteamCloudSetting()
    @Published var on = SteamSignIn.flag("MADEIRA_STEAM_CLOUD", default: true) {
        didSet {
            guard on != oldValue else { return }
            MadeiraConfig.set("env.MADEIRA_STEAM_CLOUD", on ? nil : "0")
            SteamLog.event("[steam-cloud] setting on=\(on ? 1 : 0)")
            if on { SteamOwnedLibrary.shared.cloudTurnedOn() } else { SteamOwnedLibrary.shared.cloudTurnedOff() }
        }
    }
}

struct SteamCloudSection: View {
    let appID: Int
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @State private var confirmCloud = false
    @State private var confirmDevice = false

    private static func when(_ seconds: UInt64) -> String {
        seconds == 0 ? "unknown date" : Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .abbreviated, time: .shortened)
    }
    private static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }
    private static func saves(_ count: Int) -> String { "\(count) save\(count == 1 ? "" : "s")" }

    var body: some View {
        if SteamOwnedLibrary.cloudEnabled {
            Section {
                rows
            } header: {
                Text("Steam Cloud")
            } footer: {
                Text("Syncs when Madeira starts and when this page opens, not while you play. Use Upload saves when you stop. Replaced saves go to Files › Madeira › Steam Cloud Backups.")
            }
        }
    }

    @ViewBuilder private var rows: some View {
        let state = steam.cloud[appID]
        if !steam.signedIn {
            Text("Sign in to Steam to use Steam Cloud.").foregroundStyle(.secondary)
        } else if let state {
            switch state.phase {
            case .checking:
                HStack(spacing: 10) { ProgressView(); Text("Checking Steam Cloud…").foregroundStyle(.secondary) }
            case .downloading(let done, let total):
                ProgressView(value: Double(done), total: Double(max(total, 1))) { Text("Downloading \(done) of \(total)") }
            case .uploading(let done, let total):
                ProgressView(value: Double(done), total: Double(max(total, 1))) { Text("Uploading \(done) of \(total)") }
            case .failed(let message):
                Text(message).font(.callout).foregroundStyle(.orange)
                Button("Try Again") { Task { await steam.syncCloud(appID) } }
                    .padRow("cloud-try-again") { Task { await steam.syncCloud(appID) } }
            case .ready:
                ready(state)
            }
        } else {
            Text("Not synced yet.").foregroundStyle(.secondary)
                .task { await steam.syncCloud(appID) }
            Button("Sync now") { Task { await steam.syncCloud(appID) } }
                .padRow("cloud-sync-now") { Task { await steam.syncCloud(appID) } }
        }
    }

    @ViewBuilder private func ready(_ state: SteamCloudState) -> some View {
        let audit = state.audit
        let conflicts = state.conflicts
        let same = audit.count(.same)
        if audit.entries.isEmpty {
            Text("No saves in Steam Cloud or on this device for this game.").foregroundStyle(.secondary)
        }
        if !conflicts.isEmpty {
            let missing = conflicts.filter { $0.kind == .cloudOnly }.count
            Label(missing == conflicts.count ? "\(Self.saves(missing)) synced here before \(missing == 1 ? "is" : "are") missing on this device"
                  : "\(Self.saves(conflicts.count)) differ between Steam Cloud and this device", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            ForEach(conflicts) { entry in
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name).font(.subheadline.weight(.medium))
                    Text("Steam Cloud: \(Self.when(entry.cloudTime)) · \(Self.size(entry.cloudSize))\(entry.kind != .cloudOnly && entry.cloudTime > entry.localTime ? " · newer" : "")")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(entry.kind == .cloudOnly ? "This device: missing (it was synced here before)"
                         : "This device: \(Self.when(entry.localTime)) · \(Self.size(entry.localSize))\(entry.localTime > entry.cloudTime ? " · newer" : "")")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Nothing is changed until you choose which to keep.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Keep the Steam Cloud saves…") { confirmCloud = true }
                .padRow("cloud-keep-the-steam-cloud-sav") { confirmCloud = true }
                .confirmationDialog("Use the Steam Cloud version of \(Self.saves(conflicts.count)) on this device? This device's copies are saved first, in Files › Madeira › Steam Cloud Backups.",
                                    isPresented: $confirmCloud, titleVisibility: .visible) {
                    Button("Use the Steam Cloud saves", role: .destructive) { Task { await steam.resolveCloud(appID, useCloud: true) } }
                    Button("Cancel", role: .cancel) {}
                }
            Button("Keep this device's saves…") { confirmDevice = true }
                .padRow("cloud-keep-this-device-s-saves") { confirmDevice = true }
                .confirmationDialog("Keep this device's version of \(Self.saves(conflicts.count))? Saves that differ replace Steam Cloud's for every device; the cloud's copies are saved first, in Files › Madeira › Steam Cloud Backups. Saves missing on this device stay missing, and Steam Cloud keeps them.",
                                    isPresented: $confirmDevice, titleVisibility: .visible) {
                    Button("Keep this device's saves", role: .destructive) { Task { await steam.resolveCloud(appID, useCloud: false) } }
                    Button("Cancel", role: .cancel) {}
                }
        } else if !audit.entries.isEmpty {
            let waiting = audit.count(.differ) + audit.count(.cloudOnly) + audit.count(.localOnly)
            if waiting == 0 {
                Label("In sync", systemImage: "checkmark.icloud").foregroundStyle(.secondary)
            } else {
                // One-sided leftovers: a file deleted on one side, or automatic sync turned off.
                LabeledContent("Not synced", value: Self.saves(waiting))
            }
        }
        if same > 0 { LabeledContent("Same on both", value: "\(same)") }
        if let problem = state.problem {
            Text(problem).font(.callout).foregroundStyle(.orange)
        }
        if let last = state.lastDownload, last.files > 0 {
            Text("Downloaded \(Self.saves(last.files))."
                 + (last.backedUp > 0 ? " \(Self.saves(last.backedUp)) replaced on this device \(last.backedUp == 1 ? "was" : "were") backed up." : ""))
                .font(.caption).foregroundStyle(.secondary)
        }
        if let last = state.lastUpload, last > 0 {
            Text("Uploaded \(Self.saves(last)).").font(.caption).foregroundStyle(.secondary)
        }
        Button("Sync now") { Task { await steam.syncCloud(appID) } }
            .padRow("cloud-sync-now-2") { Task { await steam.syncCloud(appID) } }
    }
}

// MARK: - Game details: the Steam section

/// The Steam section of a Steam game's Game details page (LibraryDetail): how
/// the game starts (Madeira Dock, the default, with its per-launch pool choice and
/// one-time installs; or The game, its own program without Steam, SteamDirectStart),
/// its update, a repair of its files and Uninstall.
/// One row of Game details › Steam › Installed DLC.
struct InstalledDLC: Identifiable, Equatable {
    let id: Int
    let bytes: Int64
}

/// Uninstall on the game's own page, under its settings: players looked for it there and
/// did not find it on the Steam page below Repair (about eight asked after 0.2.0). The same
/// rule and question as the Steam page's button: only a game Madeira downloaded into Dock's
/// own library folder, and not while a download runs.
struct SteamUninstallSection: View {
    let entry: LibraryEntry
    /// The game was uninstalled: the page closes without saving.
    var uninstalled: () -> Void
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var games = SteamGamesModel.shared
    @State private var confirmUninstall = false

    var body: some View {
        let appID = entry.steamAppID ?? 0
        let installed = games.games.first { $0.id == appID }
        let managed = installed.map { SteamInstallPaths.isManaged(library: $0.library) } ?? false
        if appID != 0, managed, steam.downloads[appID] == nil {
            Section {
                Button("Uninstall", systemImage: "trash", role: .destructive) { confirmUninstall = true }
                    .foregroundStyle(.red)
            }
            .confirmationDialog("Uninstall \(entry.title)? Its downloaded files are deleted from where it is installed. Saves stored elsewhere are kept.",
                                isPresented: $confirmUninstall, titleVisibility: .visible) {
                Button("Uninstall", role: .destructive) {
                    if let installed { steam.uninstall(installed) }
                    uninstalled()
                }
            }
        }
    }
}

struct SteamEntrySection: View {
    @Binding var entry: LibraryEntry
    /// The game was uninstalled: the page closes without saving.
    var uninstalled: () -> Void
    @ObservedObject private var dock = MadeiraDockModel.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var games = SteamGamesModel.shared
    @ObservedObject private var languageChoices = SteamGameLanguageChoices.shared
    @ObservedObject private var dlcChoices = SteamDLCChoices.shared
    @ObservedObject private var branchChoices = SteamBranchChoices.shared
    @State private var confirmUninstall = false
    @State private var freeSpace: Int64?
    /// "The game": the install folder's programs (the Program picker) and whether
    /// Steam's launch configuration is being read.
    @State private var programs: [String] = []
    @State private var resolving = false
    /// Madeira Dock's "Steam starts" choice (DockStartProgram); nil: Steam's own program.
    @State private var dockProgram: String?
    /// The DLC Steam's install record lists for this game (app ID, bytes), and their names.
    @State private var installedDLC: [InstalledDLC]?
    @State private var dlcNames: [Int: String] = [:]
    /// Owned DLC and Installed DLC opened or closed, so the controller's A can open them (pad-pages).
    @State private var ownedDLCOpen = false
    @State private var installedDLCOpen = false

    var body: some View {
        let appID = entry.steamAppID ?? 0
        let installed = games.games.first { $0.id == appID }
        let download = steam.downloads[appID]
        // Madeira manages (updates, repairs, removes) only what it downloaded into Dock's own library folder.
        let managed = installed.map { SteamInstallPaths.isManaged(library: $0.library) } ?? false
        let downloads = SteamOwnedLibrary.enabled && managed
        let direct = entry.startsSteamGameDirectly
        Section {
            let startWith = Binding(get: { direct ? SteamDirectStart.mode : "dock" }, set: { choose($0) })
            Picker("Start with", selection: startWith) {
                Text("Madeira Dock").tag("dock")
                Text("The game").tag(SteamDirectStart.mode)
            }
            .padPicker("st-start-with", startWith, ["dock", SteamDirectStart.mode])
            if direct {
                // The game's own program, from Steam's launch configuration or chosen here.
                if resolving && entry.steamProgram == nil {
                    LabeledContent("Program") { ProgressView() }
                } else if programs.isEmpty && entry.steamProgram == nil {
                    Text("No Windows program found.")
                        .font(.caption).foregroundStyle(.orange)
                } else {
                    let program = Binding(get: { entry.steamProgram ?? "" }, set: { pick($0) })
                    Picker("Program", selection: program) {
                        if entry.steamProgram == nil { Text("Choose…").tag("") }
                        ForEach(pickerPrograms, id: \.self) { Text($0).tag($0) }
                    }.pickerStyle(.navigationLink)
                    .padPicker("st-program", program, pickerPrograms)
                    if entry.steamProgramSource == "steam" {
                        if (entry.steamProgramArguments ?? "").isEmpty {
                            Text("From Steam's launch settings.").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("From Steam's launch settings, with its arguments.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                if !dock.clientInstalled {
                    Text("Needs Valve's client: Settings › Steam › Madeira Dock.")
                        .font(.caption).foregroundStyle(.orange)
                }
                // (dock-start-helper) A game that can start offline without Easy Anti-Cheat: off until the player turns it on.
                if let own = DockStartProgram.offlineOffer(appID) {
                    let offline = Binding(get: { DockStartProgram.usesHelper(appID, dockProgram) },
                                          set: { pickDockProgram($0 ? own : "") })
                    Toggle("Play offline without Easy Anti-Cheat", isOn: offline)
                        .padToggle("st-eac-offline", offline)
                    Text("Offline play only: no online co-op or invasions. Steam still starts the game. Its own launcher is kept, and goes back at the next start after you turn this off.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                // A program in place of the one Steam's launch entry names (DockStartProgram).
                let steamStarts = Binding(get: { dockProgram ?? "" }, set: { pickDockProgram($0) })
                Picker("Steam starts", selection: steamStarts) {
                    Text("Steam's choice").tag("")
                    ForEach(dockPrograms, id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.navigationLink)
                .padPicker("st-steam-starts", steamStarts, [""] + dockPrograms)
                if DockStartProgram.usesHelper(appID, dockProgram) {
                    // Said above, by the offline switch.
                } else if dockProgram != nil {
                    Text("Madeira puts a copy of this program in place of the one Steam starts (the launcher is kept, and goes back with Steam's choice). Steam still starts the game and checks ownership.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("For a game whose launcher closes Madeira when it starts the game (Fallout: New Vegas): pick the game's own program.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Smaller JIT pool (512 MB) for this launch", isOn: $dock.compactPool)
                    .padToggle("st-compact-pool", $dock.compactPool)
                // The game's One-time installs choice (Madeira Dock, DockInstallers).
                if DockInstallers.choiceEnabled, dock.installPrograms[appID] != nil {
                    let runInstalls = Binding(get: { dock.installRunNext[appID] ?? true },
                                              set: { dock.setRunsInstallers(appID, $0) })
                    Picker("One-time installs", selection: runInstalls) {
                        Text("Run at next start").tag(true)
                        Text("Skip").tag(false)
                    }.pickerStyle(.menu)
                    .padPicker("st-one-time", runInstalls, [true, false])
                    DockInstallRequestRows(dock: dock, appID: appID, name: entry.title)
                }
            }
            if let download {
                SteamDownloadStatus(download: download)
                switch download.state {
                case .active, .queued: Button("Pause update") { steam.pause(appID) }.padRow("st-pause") { steam.pause(appID) }
                case .paused, .failed: Button("Resume update") { steam.install(appID) }.padRow("st-resume") { steam.install(appID) }
                }
            } else if downloads, steam.updateAvailable(appID: appID, installedBuild: games.builds[appID], installedBranch: games.branches[appID]) {
                Button { steam.install(appID) } label: { Label("Update available — download", systemImage: "arrow.down.circle") }
                    .disabled(!steam.signedIn)
                    .padRow("st-update", when: steam.signedIn) { steam.install(appID) }
            }
            if managed, let recorded = games.languages[appID] {
                if downloads { SteamGameLanguagePicker(appID: appID) }
                LabeledContent("Installed language", value: SteamLanguage.name(recorded))
                if downloads, download == nil,
                   let wanted = steam.game(appID)?.languageToDownload(recorded: recorded, installedDepots: games.depots[appID] ?? []) {
                    Button { steam.repair(appID) } label: {
                        Label("Download in \(SteamLanguage.name(wanted))", systemImage: "character.bubble")
                    }.disabled(!steam.signedIn)
                    .padRow("st-language-download", when: steam.signedIn) { steam.repair(appID) }
                    Text("Adds the game's \(SteamLanguage.name(wanted)) content and tells Steam to start it in that language. Files of the current language are kept.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if downloads {
                let installedBranch = games.branches[appID] ?? SteamAppInfo.publicBranch
                SteamBranchPicker(appID: appID, installedBranch: installedBranch)
                let chosen = SteamBranch.chosen(appID)
                if download == nil, chosen != installedBranch {
                    Button { steam.install(appID) } label: {
                        Label(chosen == SteamAppInfo.publicBranch ? "Download the public build" : "Download \(chosen)",
                              systemImage: "arrow.triangle.branch")
                    }.disabled(!steam.signedIn)
                    .padRow("st-branch-download", when: steam.signedIn) { steam.install(appID) }
                    Text("Files that match are kept; only what differs is downloaded. Steam then starts the game on this version.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if downloads, SteamOwnedLibrary.dlcEnabled, let owned = steam.game(appID)?.dlc, !owned.isEmpty {
                let installedDepots = games.depots[appID] ?? []
                let installedDLC = games.installedDLC[appID] ?? [:]
                DisclosureGroup(isExpanded: $ownedDLCOpen) {
                    SteamDLCRows(appID: appID, installedDepots: installedDepots, installedDLC: installedDLC)
                    Text("A DLC turned off is left out of the next update or repair; its files stay until you uninstall the game.")
                        .font(.caption).foregroundStyle(.secondary)
                } label: {
                    // The label is the row the highlight rings (the open group's rows are their own items).
                    Text("Owned DLC (\(owned.count))").padToggle("st-owned-dlc", $ownedDLCOpen)
                }
                if download == nil, let missing = steam.game(appID)?.dlcToDownload(installedDepots: installedDepots, installedDLC: Set(installedDLC.keys)),
                   !missing.isEmpty {
                    Button { steam.repair(appID) } label: {
                        Label(missing.count == 1 ? "Download DLC: \(missing[0].name)" : "Download \(missing.count) DLC",
                              systemImage: "puzzlepiece.extension")
                    }.disabled(!steam.signedIn)
                    .padRow("st-dlc-download", when: steam.signedIn) { steam.repair(appID) }
                    Text("Adds the DLC's files to the game. The game's own files are checked and kept, so this takes a little longer than the DLC alone.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if downloads, download == nil {
                Button { steam.repair(appID) } label: { Label("Repair installed files", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(!steam.signedIn)
                    .padRow("st-repair", when: steam.signedIn) { steam.repair(appID) }
            }
            LabeledContent("App ID", value: String(appID))
            if let dlc = installedDLC {
                if dlc.isEmpty {
                    LabeledContent("Installed DLC", value: "None")
                } else {
                    DisclosureGroup(isExpanded: $installedDLCOpen) {
                        ForEach(dlc) { item in
                            LabeledContent(dlcNames[item.id] ?? "DLC \(item.id)",
                                           value: item.bytes > 0 ? formatBytes(item.bytes) : "")
                        }
                    } label: {
                        LabeledContent("Installed DLC", value: String(dlc.count)).padToggle("st-installed-dlc", $installedDLCOpen)
                    }

                }
            }
            if let freeSpace { LabeledContent("Free space where the game is installed", value: formatBytes(freeSpace)) }
            if let status = dock.status {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Last Dock result").font(.caption).foregroundStyle(.secondary)
                    Text(status).font(.footnote)
                }
            }
            if managed, download == nil {
                Button("Uninstall", role: .destructive) { confirmUninstall = true }
                    .padRow("st-uninstall") { confirmUninstall = true }
            }

        } header: {
            Text("Steam")
        } footer: {
            if direct {
                Text("Runs the game without Steam. DRM-free games only.")
            } else {
                Text("Starts through Valve's Steam client, signed in as you.")
            }
        }
        .onAppear { dock.refresh(); games.refresh(); dockProgram = DockStartProgram.chosen(appID) }
        .task(id: "\(String(describing: download?.state)) \(installed?.library ?? "")") {
            freeSpace = SteamOwnedLibrary.drive.appendingPathComponent(installed?.library ?? steam.library(for: appID)).freeSpace
        }
        .task(id: "\(entry.steamStart ?? "dock") \(installed?.installed == true) \(download == nil)") { await resolveProgram() }
        .task(id: "\(installed?.installed == true) \(download == nil) \(games.builds[appID] ?? 0)") { await loadDLC() }
        .task(id: appID) { if downloads { await steam.refreshBranches(appID) } }
        .confirmationDialog("Uninstall \(entry.title)? Its downloaded files are deleted from where it is installed. Saves stored elsewhere are kept.",
                            isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) {
                if let installed { steam.uninstall(installed) }
                uninstalled()
            }
        }
    }

    /// "Steam starts" rows: the folder's programs, and a kept choice that is not among them.
    private var dockPrograms: [String] {
        guard let chosen = dockProgram, !programs.contains(chosen) else { return programs }
        return [chosen] + programs
    }

    /// Madeira Dock's "Steam starts": the next Dock start puts the program in place
    /// (or the kept launcher back for Steam's choice).
    private func pickDockProgram(_ program: String) {
        guard let appID = entry.steamAppID else { return }
        let next: String? = program.isEmpty ? nil : program
        guard next != dockProgram else { return }
        dockProgram = next
        DockStartProgram.setChosen(appID, next)
        LogStore.shared.log("[dock-start-program] app=\(appID) chosen=\(next ?? "steam")")
    }

    /// The Program picker's rows: the folder's programs, and a kept choice that is not among them.
    private var pickerPrograms: [String] {
        guard let chosen = entry.steamProgram, !programs.contains(chosen) else { return programs }
        return [chosen] + programs
    }

    /// Start with: Madeira Dock (stored as no choice, the default) or The game.
    private func choose(_ mode: String) {
        let next: String? = mode == SteamDirectStart.mode ? mode : nil
        guard next != entry.steamStart else { return }
        entry.steamStart = next
        LogStore.shared.log("[steam-start] app=\(entry.steamAppID ?? 0) mode=\(next == nil ? "dock" : "game")")
    }

    /// The Program picker's choice; it is kept over Steam's launch configuration.
    private func pick(_ program: String) {
        guard !program.isEmpty, program != entry.steamProgram else { return }
        entry.steamProgram = program
        entry.steamProgramArguments = nil
        entry.steamProgramFolder = nil
        entry.steamProgramSource = "choice"
        LogStore.shared.log("[steam-start] app=\(entry.steamAppID ?? 0) program=choice")
    }

    /// Game details › Steam › Installed DLC: the install record's DLC depots, by DLC app.
    private func loadDLC() async {
        guard let appID = entry.steamAppID, let game = games.games.first(where: { $0.id == appID }), game.installed else {
            installedDLC = nil
            return
        }
        let steamApps = MadeiraDock.drive.appendingPathComponent(game.library, isDirectory: true)
        let found = await Task.detached(priority: .utility) {
            SteamInstallFiles.installedDLC(appID: appID, steamApps: steamApps)
        }.value
        let list = found.map { InstalledDLC(id: $0.key, bytes: $0.value) }.sorted { $0.id < $1.id }
        installedDLC = list
        LogStore.shared.log("[steam-dlc] app=\(appID) installed-dlc=\(list.count)")
        guard !list.isEmpty else { return }
        dlcNames = await steam.names(ofDLC: list.map(\.id), gameAppID: appID)
    }

    /// "The game": lists the install folder's programs and, unless the user picked one that
    /// is still there, takes Steam's launch configuration for the app (SteamDirectStart.choose);
    /// failing that, the only program when there is exactly one.
    private func resolveProgram() async {
        guard let appID = entry.steamAppID else { return }
        let folder = LibraryModel.drive.appendingPathComponent(entry.relativePath, isDirectory: true)
        let found = await Task.detached(priority: .userInitiated) { SteamDirectStart.programs(in: folder) }.value
        programs = found
        // Madeira Dock's "Steam starts" needs only the list.
        guard entry.startsSteamGameDirectly else { return }
        // Nothing could be listed (the game's drive is not connected): what was chosen stays.
        if GamePageCurrent.on, found.isEmpty, entry.steamProgram != nil { return }
        if entry.steamProgramSource == "choice", let program = entry.steamProgram, found.contains(program) { return }
        resolving = true
        let options = await steam.launchOptions(appID: appID) ?? []
        resolving = false
        guard entry.startsSteamGameDirectly, entry.steamAppID == appID else { return }
        let choice = await Task.detached(priority: .userInitiated) { SteamDirectStart.choose(options, installFolder: folder) }.value
        if let choice {
            entry.steamProgram = choice.program
            entry.steamProgramArguments = choice.arguments.isEmpty ? nil : choice.arguments
            entry.steamProgramFolder = choice.folder
            entry.steamProgramSource = "steam"
        } else if let program = entry.steamProgram, found.contains(program) {
            // Kept: an earlier choice that is still installed.
        } else if found.count == 1 {
            entry.steamProgram = found[0]
            entry.steamProgramArguments = nil; entry.steamProgramFolder = nil
            entry.steamProgramSource = "only"
        } else {
            entry.steamProgram = nil
            entry.steamProgramArguments = nil; entry.steamProgramFolder = nil
            entry.steamProgramSource = nil
        }
        LogStore.shared.log("[steam-start] app=\(appID) launch-entries=\(options.count) programs=\(found.count) source=\(entry.steamProgramSource ?? "none")")
    }
}

/// (install-on-retarget) The Install on row for the controller: before a download, A and the D-pad step
/// through the places (padPicker); once a download is under way, A asks where to (nothing moves on a
/// D-pad step). Off with the row itself (env.MADEIRA_INSTALL_ON_RETARGET = 0).
private struct InstallOnPad: ViewModifier {
    let started: Bool
    let busy: Bool
    let pick: Binding<String>
    let values: [String]
    let ask: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if started {
            content.padRow("st-install-on", when: !busy) { ask() }
        } else {
            content.padPicker("st-install-on", pick, values, when: !busy)
        }
    }
}
