// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Jfishin, 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// The library and download model is adapted from the account model built
// around Jfishin's Madeira Steam client (used with the author's permission,
// see docs/STEAM_SIGNIN.md, "Provenance"); the integration with sign-in,
// Madeira Dock and the library is 125hz's.

import CryptoKit
import Foundation
import UIKit

// The account's owned Steam games and their downloads (docs/STEAM_LIBRARY.md).
//
// Steam itself decides ownership: the library comes from the account's
// licenses over a Steam connection, and depot keys are only issued for
// depots the account owns. Games download unmodified from Steam's content
// servers into Madeira Dock's Steam library folder (SteamInstall.swift) and
// start through Madeira Dock like any installed game. The only sign-in is
// SteamSignIn's: the connection reads its token from the same Keychain item
// and never stores one of its own. `env.MADEIRA_STEAM_LIBRARY = 0` turns the
// whole thing off (the library then lists installed games only).
// Log tags: [steam-library], [steam-depot], [steam-playtime], [steam-account]
// (App IDs, counts and short reason codes; never account data).

// MARK: - Owned games

struct SteamOwnedGame: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var name: String
    var installDir: String
    var buildID: Int
    /// Store artwork names from PICS (see SteamArtwork); nil in older caches.
    var libraryCapsule: String?
    var libraryHero: String?
    var libraryLogo: String?
    var headerImage: String?
    var parentID: Int?
    /// Steam's launch configuration, for "Start with: The game" (SteamDirectStart);
    /// nil in older caches, which then ask Steam once (SteamOwnedLibrary.launchOptions).
    var launches: [SteamLaunchOption]?
    /// Steam API language names the game supports and those it has language
    /// depots for (SteamAppInfo.languages, DepotInfo.language); nil in older caches.
    var languages: [String]?
    var depotLanguages: [String]?
    /// The language-pack depots a Windows install of each language takes.
    var languageDepots: [String: [Int]]?
    /// About how much a Windows install downloads and takes on disk
    /// (SteamAppInfo.downloadSize / installSize); nil in older caches or when
    /// Steam states no size.
    var downloadBytes: UInt64?
    var installBytes: UInt64?
    /// The game has a Steam Workshop (SteamAppInfo.workshopVisible); nil in older caches.
    var workshop: Bool?
    /// The DLC the account owns for the game (SteamOwnedDLC), by name; nil in
    /// older caches, whose downloads then take no DLC until the next refresh.
    var dlc: [SteamOwnedDLC]?
    /// Steam's branches of the game, public first (SteamAppInfo.branches), for
    /// Game details › Steam › Version; nil in older caches.
    var branches: [SteamAppInfo.Branch]?

    init(_ info: SteamAppInfo, ownedDLC: [UInt32: SteamAppInfo] = [:], licensedDepots: Set<UInt32> = []) {
        id = Int(info.appID)
        name = info.name
        installDir = info.installDir
        buildID = Int(info.buildID)
        libraryCapsule = info.libraryCapsule; libraryHero = info.libraryHero; libraryLogo = info.libraryLogo; headerImage = info.headerImage
        parentID = info.parentID.map(Int.init)
        launches = info.launches
        languages = info.languages.sorted()
        let depotLanguages = Set(info.depots.map { $0.language.lowercased() }.filter { !$0.isEmpty })
        self.depotLanguages = depotLanguages.sorted()
        var languageDepots: [String: [Int]] = [:]
        for language in depotLanguages.prefix(64) {
            languageDepots[language] = info.installDepots(language: language)
                .filter { $0.language.lowercased() == language }.map { Int($0.depotID) }
        }
        self.languageDepots = languageDepots
        let download = info.downloadSize(for: "windows", licensed: licensedDepots)
        let install = info.installSize(for: "windows", licensed: licensedDepots)
        downloadBytes = download > 0 ? download : nil
        installBytes = install > 0 ? install : nil
        workshop = info.workshopVisible
        dlc = SteamOwnedDLC.list(for: info, owned: ownedDLC, licensedDepots: licensedDepots)
        branches = info.branches
    }

    /// The build Steam lists for a branch of the game: the branch's own, else
    /// the public build (also for "public", nil and a branch no longer listed).
    func buildID(branch: String?) -> Int {
        guard let branch, branch != SteamAppInfo.publicBranch,
              let entry = branches?.first(where: { $0.name == branch }), entry.buildID > 0 else { return buildID }
        return Int(entry.buildID)
    }

    /// The owned DLC left on whose files an installed game lacks (its record
    /// names none of them by `dlcappid`, `installedDLC`, and lacks some of
    /// their depots), for Download DLC on its page.
    func dlcToDownload(installedDepots: Set<Int>, installedDLC: Set<Int> = []) -> [SteamOwnedDLC] {
        let off = SteamDLC.off(id)
        return (dlc ?? []).filter { !off.contains($0.id) && !$0.depots.isEmpty && !installedDLC.contains($0.id) &&
            !Set($0.depots).isSubset(of: installedDepots) }
    }

    /// The language to offer on an installed game's page (Download in ...):
    /// the language an install made now would take, when the record names
    /// another or lacks one of its language-pack depots (a record whose
    /// language was edited by hand). Nil when nothing is missing or an older
    /// cache does not say.
    func languageToDownload(recorded: String?, installedDepots: Set<Int>) -> String? {
        guard let wanted = installLanguage else { return nil }
        if wanted != recorded { return wanted }
        let needed = Set(languageDepots?[wanted] ?? [])
        return needed.isSubset(of: installedDepots) ? nil : wanted
    }

    /// The language an install made now would record (SteamAppInfo.gameLanguage),
    /// or nil when an older cache does not say.
    var installLanguage: String? {
        guard let languages, let depotLanguages else { return nil }
        let wanted = SteamLanguage.download(for: UInt32(id))
        if languages.contains(wanted) || depotLanguages.contains(wanted) { return wanted }
        return "english"
    }

    var folderName: String { SteamInstallFiles.safeFolderName(installDir.isEmpty ? "app_\(id)" : installDir) }
}

/// One DLC the account owns for a game: its name and the depots it adds to
/// a Windows install of the game, with about how much they download and take
/// on disk. A DLC without depots only unlocks content the game already has:
/// nothing to download.
struct SteamOwnedDLC: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var name: String
    var depots: [Int]
    var downloadBytes: UInt64
    var installBytes: UInt64

    /// The owned DLC of a game: owned DLC apps whose parent is the game, or
    /// which the game lists or its depots name; by name, at most 1024.
    /// A DLC whose files Steam keeps in its own product info (the game has
    /// `depots.hasdepotsindlc`) counts those depots too (`ownDepots`,
    /// env.MADEIRA_STEAM_DLC_OWN_DEPOTS): before 230 Phantom Liberty read
    /// "No download" and could not be added to an installed Cyberpunk 2077.
    static func list(for game: SteamAppInfo, owned: [UInt32: SteamAppInfo], licensedDepots: Set<UInt32> = [],
                     ownDepots: Bool = SteamOwnedLibrary.dlcOwnDepots) -> [SteamOwnedDLC] {
        let known = Set(game.knownDLC)
        let ids = owned.values.filter { $0.type == .dlc && ($0.parentID == game.appID || known.contains($0.appID)) }
            .map(\.appID).filter { $0 != game.appID }
        var game = game
        if ownDepots {
            for id in ids.sorted() {
                guard let dlc = owned[id], !game.depots.contains(where: { $0.dlcAppID == id }) else { continue }
                game.addDepotsInDLC(dlc)
            }
        }
        func total(_ depots: [SteamAppInfo.DepotInfo], _ bytes: (SteamAppInfo.DepotInfo) -> UInt64) -> UInt64 {
            depots.reduce(0) { sum, depot in
                let (next, overflow) = sum.addingReportingOverflow(bytes(depot))
                return overflow ? UInt64.max : next
            }
        }
        return ids.prefix(1024).map { id in
            let depots = game.dlcDepots(id)
            let counted = SteamAppInfo.countedForSize(depots, licensed: licensedDepots)
            let download = total(counted) { $0.publicDownloadBytes > 0 ? $0.publicDownloadBytes : $0.maxSize }
            let install = total(counted) { $0.publicSizeBytes > 0 ? $0.publicSizeBytes : ($0.publicDownloadBytes > 0 ? $0.publicDownloadBytes : $0.maxSize) }
            let name = owned[id]?.name ?? ""
            return SteamOwnedDLC(id: Int(id), name: name.isEmpty ? "DLC \(id)" : name,
                                 depots: depots.map { Int($0.depotID) }, downloadBytes: download, installBytes: install)
        }.sorted { a, b in
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }
}

// MARK: - Playtime

/// Steam's own playtime record for one app (Player.GetOwnedGames, the
/// signed-in account's own library through its existing connection): minutes
/// played in total and the last time played (Unix seconds, 0 = never).
struct SteamPlaytime: Codable, Equatable, Sendable {
    var minutes: Int
    var lastPlayed: Int

    var played: String? {
        guard minutes > 0 else { return nil }
        if minutes < 60 { return "\(minutes) min played" }
        let hours = Double(minutes) / 60
        return hours < 10 ? String(format: "%.1f hrs played", hours) : "\(Int(hours.rounded())) hrs played"
    }

    func lastPlayedText(formatter: DateFormatter = SteamPlaytime.dayFormatter) -> String? {
        guard lastPlayed > 0 else { return nil }
        return "Last played " + formatter.string(from: Date(timeIntervalSince1970: TimeInterval(lastPlayed)))
    }

    /// With Madeira's own record of the last start, when that is later: Steam's can be weeks behind.
    func with(own: Date?) -> SteamPlaytime {
        var copy = self
        if let own { copy.lastPlayed = max(lastPlayed, Int(own.timeIntervalSince1970)) }
        return copy
    }

    /// "12.5 hrs played · Last played Yesterday"
    var summary: String? {
        let parts = [played, lastPlayedText()].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium; formatter.timeStyle = .none; formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    /// CPlayer_GetOwnedGames_Response: games = 2 { appid = 1, playtime_forever = 4, rtime_last_played = 11 }.
    static func parse(_ data: Data) throws -> [Int: SteamPlaytime] {
        var decoder = ProtobufDecoder(data)
        var result: [Int: SteamPlaytime] = [:]
        while let tag = try decoder.readTag() {
            guard tag.fieldNumber == 2, tag.wireType == .lengthDelimited else { try decoder.skip(wireType: tag.wireType); continue }
            var game = ProtobufDecoder(try decoder.readBytes())
            var app = 0, minutes = 0, last = 0
            while let field = try game.readTag() {
                switch (field.fieldNumber, field.wireType) {
                case (1, .varint): app = Int(truncatingIfNeeded: Int32(truncatingIfNeeded: try game.readVarint()))
                case (4, .varint): minutes = Int(truncatingIfNeeded: Int32(truncatingIfNeeded: try game.readVarint()))
                case (11, .varint): last = Int(truncatingIfNeeded: UInt32(truncatingIfNeeded: try game.readVarint()))
                default: try game.skip(wireType: field.wireType)
                }
            }
            if app > 0, minutes > 0 || last > 0 { result[app] = SteamPlaytime(minutes: max(0, minutes), lastPlayed: max(0, last)) }
            if result.count > 100_000 { break }
        }
        return result
    }
}

// MARK: - The account between the app and a game session

/// One Steam account, two possible users: the app's own connection (library,
/// playtime, downloads) and Valve's client in a game session, to which Madeira
/// Dock hands the same sign-in. A second logon with the same account replaces
/// the first one's session, so only one may be logged on: the app's connection
/// logs off, and its socket is closed, before Dock writes the one-use sign-in
/// transfer, and it comes back only after the game session ended.
/// Foundation only (check-steam-library.py compiles and runs it).
@MainActor final class SteamConnectionGate {
    private let closeConnection: @MainActor () async -> Void
    private let reopenConnection: @MainActor () -> Void
    /// The app's connection may be used (no game session holds the account).
    private(set) var open = true
    /// Madeira Dock holds the account: from before its sign-in transfer is
    /// written until its session ended (or its start failed).
    private(set) var heldForDock = false
    private var closing: Task<Void, Never>?

    /// `close` logs the app's connection off and returns once its socket is
    /// closed; `reopen` lets it connect again.
    init(close: @escaping @MainActor () async -> Void, reopen: @escaping @MainActor () -> Void) {
        closeConnection = close
        reopenConnection = reopen
    }

    /// A game session starts. Idempotent: the task finishes when the socket is closed.
    @discardableResult func close() -> Task<Void, Never> {
        if let closing { return closing }
        open = false
        let task = Task { await closeConnection() }
        closing = task
        return task
    }

    /// Madeira Dock is about to hand the sign-in to Valve's client: returns only
    /// once the app's connection is logged off and closed. Until `releaseDock()`
    /// the connection stays closed whatever else happens.
    func holdForDock() async {
        heldForDock = true
        await close().value
    }

    /// Madeira Dock's session ended, or its start failed.
    func releaseDock() { heldForDock = false }

    /// The app takes the account back while the game session still runs, to upload
    /// its saves before the app quits. One way: the session's client loses its
    /// logon and the app does not hand the account back.
    func takeOver() async {
        await closing?.value
        open = true
        closing = nil
        reopenConnection()
    }

    /// Lets the app's connection back when no game session runs and Dock does
    /// not hold the account. Returns whether it reopened.
    @discardableResult func reopen(sessionRunning: Bool) -> Bool {
        guard !open, !sessionRunning, !heldForDock else { return false }
        open = true
        closing = nil
        reopenConnection()
        return true
    }
}

// MARK: - Model

@MainActor
final class SteamOwnedLibrary: ObservableObject {
    static let shared = SteamOwnedLibrary()

    /// Off with `env.MADEIRA_STEAM_LIBRARY = 0`, or without Madeira Dock (a
    /// downloaded game starts through it).
    static var enabled: Bool { MadeiraDock.enabled && SteamSignIn.flag("MADEIRA_STEAM_LIBRARY", default: true) }
    /// Owned DLC is listed and downloaded with its game (SteamDLC); off with
    /// `env.MADEIRA_STEAM_DLC = 0`, when downloads take no DLC as before.
    static var dlcEnabled: Bool { SteamSignIn.flag("MADEIRA_STEAM_DLC", default: true) }
    /// A DLC's files that Steam keeps in the DLC's own product info
    /// (`depots.hasdepotsindlc`, Cyberpunk 2077's Phantom Liberty) are listed
    /// and downloaded with the game (SteamOwnedDLC.list, run, addDepotsInDLC).
    /// `env.MADEIRA_STEAM_DLC_OWN_DEPOTS = 0`: only the game's own depots count, as 229.
    nonisolated static var dlcOwnDepots: Bool { MadeiraConfig.flag("MADEIRA_STEAM_DLC_OWN_DEPOTS") }
    /// (steam-licensed-size) The download and installed sizes leave out the depots the account's
    /// licenses lack, such as another region's (SteamAppInfo.countedForSize).
    /// `env.MADEIRA_STEAM_LICENSED_SIZE = 0`: every selected depot counts, as 331.
    nonisolated static var licensedSize: Bool { MadeiraConfig.flag("MADEIRA_STEAM_LICENSED_SIZE") }
    /// On by default. env.MADEIRA_STEAM_CDN_ROTATE = 0 restores ordering the
    /// content servers by failure count first: one failure sends a server behind
    /// every server with none, so downloads narrow to the servers that have not
    /// failed. Read once, when the downloader is created.
    static var cdnRotationEnabled: Bool { SteamSignIn.flag("MADEIRA_STEAM_CDN_ROTATE", default: true) }

    @Published private(set) var signedIn = false
    @Published private(set) var owned: [SteamOwnedGame] = [] { didSet { ownedRevision &+= 1 } }
    /// steam-multi-account (`env.MADEIRA_STEAM_MULTI_ACCOUNT = 1`): the games only the
    /// other saved accounts own, from their last cached lists. Empty when the switch is off.
    @Published private(set) var otherGames: [SteamOwnedGame] = [] { didSet { ownedRevision &+= 1 } }
    /// App ID -> the saved account that owns it (games in `otherGames` only).
    private(set) var otherOwners: [Int: String] = [:]
    /// What the library lists: the signed-in account's games, then the other accounts'.
    var listed: [SteamOwnedGame] { otherGames.isEmpty ? owned : owned + otherGames }
    /// Changes with every write to `owned`, so a reader can keep what it derived from the records.
    private(set) var ownedRevision = 0
    @Published private(set) var refreshing = false
    @Published private(set) var libraryUpdated: Date?
    /// The last time asking Steam for the account's games failed for a reason other than an
    /// expired sign-in (no connection, Steam down); nil once a request works again. Search says
    /// so instead of quietly finding nothing (the maintainer, Nov 11 2026).
    @Published private(set) var libraryUnreachable: Date?
    /// Steam's playtime and last played, by App ID.
    @Published private(set) var playtime: [Int: SteamPlaytime] = [:]
    @Published var error: String?

    struct Download: Equatable {
        enum State: Equatable { case queued, active, paused, failed(String) }
        var state: State
        var progress = SteamDownloadProgress()
    }
    @Published private(set) var downloads: [Int: Download] = [:]
    private var queue: [Int] = []
    private var active: (id: Int, task: Task<Void, Never>)?
    /// A game session runs: downloads wait, and the Steam connection stays closed.
    private var inSession = false
    private var resumeAfterSession = Set<Int>()
    /// Downloads paused because iOS ended Madeira's background time.
    private var resumeAfterBackgroundIDs = Set<Int>()
    /// (steam-queue-return) Downloads asked for again while their stopped run was still ending: it starts them when it has ended.
    private var restartWhenEnded = Set<Int>()
    /// `env.MADEIRA_STEAM_QUEUE_RETURN = 0`: a download asked for while its last run still ends stays paused, one that was
    /// stopped by hand can start again later by itself, and a session whose saves were sent with Upload saves
    /// never ends for downloads and the library, as before.
    static var queueReturn: Bool { MadeiraConfig.flag("MADEIRA_STEAM_QUEUE_RETURN") }

    private let session = SteamSession()
    /// The app's connection is closed while a game session (or Madeira Dock) holds the account.
    private lazy var gate = SteamConnectionGate(close: { [session] in await session.suspend() },
                                                reopen: { [session] in session.resume() })
    private lazy var fetcher: SteamLibraryFetcher = {
        let fetcher = SteamLibraryFetcher(session: session)
        fetcher.renewsOwnedDepots = SteamSession.completeLibrary
        return fetcher
    }()
    private lazy var downloader: DepotDownloader = {
        let downloader = DepotDownloader(session: session)
        downloader.rotatesContentServers = Self.cdnRotationEnabled
        downloader.renewsDepotKeys = SteamSession.completeLibrary
        downloader.waitsForNetwork = SteamSignIn.flag("MADEIRA_STEAM_NET_DROP", default: true)
        downloader.retriesSharedDepots = SteamSignIn.flag("MADEIRA_STEAM_SHARED_DEPOT_RETRY", default: true)
        downloader.skipsRefusedSharedDepots = SteamSignIn.flag("MADEIRA_STEAM_SHARED_DEPOT_SKIP", default: true)
        downloader.takesLicensedLanguage = SteamSignIn.flag("MADEIRA_STEAM_LICENSED_LANGUAGE", default: true)
        // steam-lan-reason: a download says why no PC on this network is used.
        downloader.explainsLAN = SteamSignIn.flag("MADEIRA_STEAM_LAN_REASON", default: true)
        return downloader
    }()
    private var started = false
    private var lastLibraryRefreshAttempt: Date?
    /// Which account the cached list belongs to: a SHA-256 of the account name,
    /// so the cache file holds no name.
    private var cachedAccount: String?
    private static func accountKey(_ name: String?) -> String? {
        name.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() }
    }
    private var timer: Timer?

    var hasActiveDownload: Bool { downloads.values.contains { $0.state == .active || $0.state == .queued } }
    /// The first record of each app in `listed`, made again at the first question after `ownedRevision` moved.
    private var byID: (revision: Int, games: [Int: SteamOwnedGame]) = (-1, [:])
    func game(_ appID: Int) -> SteamOwnedGame? {
        guard InteractionFrameRate.smoothScroll else {
            return owned.first { $0.id == appID } ?? (otherGames.isEmpty ? nil : otherGames.first { $0.id == appID })
        }
        if byID.revision != ownedRevision {
            byID = (ownedRevision, Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
        }
        return byID.games[appID]
    }
    /// The saved account that owns a game the signed-in account does not (steam-multi-account).
    func otherOwner(of appID: Int) -> String? { otherOwners[appID] }

    // MARK: Files

    static var drive: URL { MadeiraDock.drive }
    /// The library downloads go to: drive_c's own, or the external drive picked
    /// in Settings › External drives.
    static var installLibrary: String { ExternalDrives.steamInstallLibrary ?? SteamInstallPaths.libraryRelative }
    static var steamApps: URL { drive.appendingPathComponent(installLibrary, isDirectory: true) }
    /// Library chosen for one download (the install sheet's Install on), kept
    /// through completion, so offline repairs and resumes use the same place.
    private static let targetsKey = "steam-install-targets"
    private var targets: [Int: String] = (UserDefaults.standard.dictionary(forKey: "steam-install-targets") as? [String: String] ?? [:])
        .reduce(into: [:]) { if let id = Int($1.key) { $0[id] = $1.value } }
    private func setTarget(_ appID: Int, _ library: String?) {
        targets[appID] = library
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: targets.map { (String($0.key), $0.value) }), forKey: Self.targetsKey)
    }
    /// Games whose folder already held files before their first download here (copied from a PC, or its
    /// record was lost): Cancel download keeps that folder.
    private static let foundKey = "steam-install-found"
    private func hadFiles(_ appID: Int) -> Bool {
        StoreDownloadSafe.on && (UserDefaults.standard.array(forKey: Self.foundKey) as? [Int] ?? []).contains(appID)
    }
    private func setHadFiles(_ appID: Int, _ on: Bool) {
        var ids = Set(UserDefaults.standard.array(forKey: Self.foundKey) as? [Int] ?? [])
        if on { ids.insert(appID) } else { ids.remove(appID) }
        UserDefaults.standard.set(ids.sorted(), forKey: Self.foundKey)
    }
    /// The library a download of `appID` goes to.
    func library(for appID: Int) -> String { targets[appID] ?? Self.installLibrary }
    /// The library picked for this game's download, nil when it follows Settings › External drives.
    func chosenLibrary(for appID: Int) -> String? { targets[appID] }
    func installMoved(_ appID: Int, to library: String) { setTarget(appID, library) }
    func steamApps(for appID: Int) -> URL { Self.drive.appendingPathComponent(library(for: appID), isDirectory: true) }
    private static var supportFolder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var cacheURL: URL { supportFolder.appendingPathComponent("steam-library.json") }
    /// steam-multi-account: each account's last list, by account key (no names on disk).
    private static func accountCacheURL(_ key: String) -> URL {
        supportFolder.appendingPathComponent("steam-accounts", isDirectory: true).appendingPathComponent(key + ".json")
    }
    private static var playtimeURL: URL { supportFolder.appendingPathComponent("steam-playtime.json") }
    private struct Cache: Codable { var version: Int; var updated: Date; var account: String; var games: [SteamOwnedGame] }
    /// Free games added with Add a Free Game. Steam can grant a free game as the app
    /// itself, with no package (TF2, Test 15 log: packages=0 apps=1), and the library is
    /// built from the license list's packages, so these app IDs are kept and read too.
    private static var freeAppsURL: URL { supportFolder.appendingPathComponent("steam-free-apps.json") }
    private struct FreeApps: Codable { var account: String; var apps: [UInt32] }
    private func freeApps() -> [UInt32] {
        guard let account = Self.accountKey(SteamSignIn.accountName),
              let data = try? Data(contentsOf: Self.freeAppsURL), data.count <= 1 << 20,
              let saved = try? JSONDecoder().decode(FreeApps.self, from: data), saved.account == account else { return [] }
        return Array(saved.apps.prefix(256))
    }
    private func keepFreeApps(_ ids: [UInt32]) {
        guard let account = Self.accountKey(SteamSignIn.accountName) else { return }
        var apps = freeApps()
        for id in ids where !apps.contains(id) { apps.append(id) }
        try? FileManager.default.createDirectory(at: Self.supportFolder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(FreeApps(account: account, apps: Array(apps.suffix(256)))).write(to: Self.freeAppsURL, options: .atomic)
    }

    // MARK: Lifecycle

    /// Called when the library shows the Steam section. Reads the cached list
    /// and refreshes it when it is older than six hours; once per app run.
    func start() {
        guard Self.enabled, !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: SteamSignIn.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.signInChanged() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.timesAway += 1 }
        }
        SteamDownloadBackground.shared.attach(self)
        signedIn = SteamSignIn.isSignedIn
        if signedIn { loadCaches() }
        reloadOtherAccounts()   // steam-multi-account (empty when off)
        SteamLog.event("[steam-library] start signed-in=\(signedIn ? 1 : 0) cached=\(owned.count)")
        if signedIn { refreshIfStale() }
    }

    private func refreshIfStale() {
        if !(-60...6 * 3600).contains(Date().timeIntervalSince(libraryUpdated ?? .distantPast))   /* (store-clock-ahead) a date ahead counts as old */ {
            refreshAfterForeground()
        } else {
            Task { await refreshPlaytime() }   // playtime changes more often than the library
        }
    }

    /// An offline first load stays eligible when the app returns to the foreground.
    /// Reserve the attempt before scheduling it, so repeated activation callbacks
    /// cannot queue more requests while the first task is waiting to run.
    func refreshAfterForeground() {
        guard Self.enabled, signedIn, !refreshing, !inSession else { return }
        let now = Date()
        guard !(-60...6 * 3600).contains(now.timeIntervalSince(libraryUpdated ?? .distantPast))   /* (store-clock-ahead) a date ahead counts as old */,
              now.timeIntervalSince(lastLibraryRefreshAttempt ?? .distantPast) >= 60 else { return }
        lastLibraryRefreshAttempt = now
        Task { await refreshLibrary(interactive: false) }
    }

    /// Sign-in was stored or removed (SteamSignIn.didChange).
    private func signInChanged() {
        defer { reloadOtherAccounts() }   // steam-multi-account (empty when off)
        let now = SteamSignIn.isSignedIn
        guard now != signedIn || (now && Self.accountKey(SteamSignIn.accountName) != cachedAccount) else { return }
        signedIn = now
        cloudAccountChanged()
        if !now {
            for id in Array(downloads.keys) { pause(id) }
            session.logoff()
            clearCaches()
            owned = []; libraryUpdated = nil; playtime = [:]; downloads = [:]; libraryUnreachable = nil
            SteamLog.event("[steam-library] signed out: list cleared")
        } else if SteamAccounts.enabled && cachedAccount != nil {
            // steam-multi-account: another saved account took the place of the signed-in one.
            accountSwitched()
            Task { await refreshLibrary(interactive: true) }
        } else {
            owned = []; libraryUpdated = nil; playtime = [:]
            Task { await refreshLibrary(interactive: true) }
        }
    }

    // MARK: Several accounts (steam-multi-account, off by default)

    /// The signed-in account changed to another saved one: the app's connection logs
    /// off (it is logged on as the old account), downloads pause (Steam gives depot keys
    /// to the owner only; Resume switches back), and the new account's last list shows
    /// at once. Playtime comes back with the next refresh.
    private func accountSwitched() {
        for id in Array(downloads.keys) where downloads[id]?.state == .active || downloads[id]?.state == .queued {
            pause(id)
        }
        session.logoff()
        cloudAccountChanged()
        writeCache()   // the outgoing account's list, under its own key (cachedAccount is still its)
        owned = []; libraryUpdated = nil; playtime = [:]; libraryUnreachable = nil
        loadCaches()
        signedIn = true
        SteamLog.event("[steam-account] switched: cached=\(owned.count)")
    }

    /// Reads the other saved accounts' last lists; a game the signed-in account owns
    /// is listed once, as its own. A removed or signed-out account's list file goes.
    private func reloadOtherAccounts() {
        guard SteamAccounts.enabled, signedIn else {
            if !otherGames.isEmpty { otherGames = [] }
            otherOwners = [:]
            return
        }
        let mine = Set(owned.map(\.id))
        let saved = SteamAccounts.savedNames
        var games: [SteamOwnedGame] = [], owners: [Int: String] = [:]
        for name in saved {
            guard let key = Self.accountKey(name), let cache = Self.readCache(Self.accountCacheURL(key)), cache.account == key else { continue }
            for game in cache.games where !mine.contains(game.id) && owners[game.id] == nil {
                games.append(game); owners[game.id] = name
            }
        }
        var names = saved
        if let active = SteamSignIn.accountName { names.append(active) }
        let keep = Set(names.compactMap { name in Self.accountKey(name).map { key in key + ".json" } })
        let folder = Self.supportFolder.appendingPathComponent("steam-accounts", isDirectory: true)
        for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !keep.contains(file) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(file))
        }
        otherOwners = owners
        otherGames = games.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        SteamLog.event("[steam-account] other accounts=\(saved.count) extra games=\(games.count)")
    }

    /// Before a game the signed-in account does not own starts or downloads: the saved
    /// account that owns it becomes the signed-in one, so Madeira Dock, Steam Cloud and
    /// the download all use the owner. Returns a message when it could not switch; nil
    /// when nothing was needed or the switch worked. Never while a game session runs.
    func useOwner(of appID: Int) -> String? {
        guard SteamAccounts.enabled, signedIn, !owned.isEmpty, !owned.contains(where: { $0.id == appID }),
              let owner = otherOwners[appID] else { return nil }
        guard !inSession, !sessionRunning, !gate.heldForDock else { return nil }
        guard SteamSignIn.switchAccount(to: owner) else {
            return "This game belongs to your Steam account \(owner), and Madeira could not switch to it. Its sign-in may have expired: in Settings › Steam, remove it and add it again."
        }
        accountSwitched()
        reloadOtherAccounts()
        SteamLog.event("[steam-account] switched to the owner of app \(appID)")
        return nil
    }

    private static func readCache(_ url: URL) -> Cache? {
        guard let data = try? Data(contentsOf: url), data.count <= 64 << 20,
              let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == 2 else { return nil }
        return cache
    }

    private func loadCaches() {
        let account = Self.accountKey(SteamSignIn.accountName)
        cachedAccount = account
        var mainCache = false
        if let data = try? Data(contentsOf: Self.cacheURL), data.count <= 64 << 20,
           let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == 2, cache.account == account {
            owned = cache.games; libraryUpdated = cache.updated; mainCache = true
        } else if SteamAccounts.enabled, let account, let cache = Self.readCache(Self.accountCacheURL(account)), cache.account == account {
            // steam-multi-account: an account switched back in shows its own last list.
            owned = cache.games; libraryUpdated = cache.updated
        }
        // The playtime file belongs to the account of the main cache.
        if mainCache, !owned.isEmpty, let data = try? Data(contentsOf: Self.playtimeURL), data.count <= 16 << 20,
           let cached = try? JSONDecoder().decode([Int: SteamPlaytime].self, from: data) {
            playtime = cached
        }
    }

    private func clearCaches() {
        cachedAccount = nil
        DockOffline.clear()   // the offline notes belonged to that account
        try? FileManager.default.removeItem(at: Self.cacheURL)
        try? FileManager.default.removeItem(at: Self.playtimeURL)
        try? FileManager.default.removeItem(at: Self.freeAppsURL)
        // steam-multi-account: no account is signed in, so no account's list is kept.
        try? FileManager.default.removeItem(at: Self.supportFolder.appendingPathComponent("steam-accounts", isDirectory: true))
    }

    // MARK: Library

    /// (steam-away-retry) How often Madeira went to the background. iOS stops the app there, so a list being
    /// asked for then ends as a timeout the moment Madeira is back (the maintainer, 0.3.29: 0.06 s after), and "Steam
    /// Can't Be Reached" stayed up though nobody had asked Steam again. That failure is not counted: the
    /// list is asked for once more. env.MADEIRA_STEAM_AWAY_RETRY = 0: as in 0.3.29.
    private var timesAway = 0
    nonisolated static func askAgain(away: Bool, again: Bool, signInGone: Bool, on: Bool) -> Bool {
        on && away && !again && !signInGone
    }

    /// `interactive` refreshes (sign-in, the Refresh button) tell the user
    /// about failures; the automatic one only logs transient ones, so an
    /// offline start does not raise an alert.
    func refreshLibrary(interactive: Bool = true, again: Bool = false) async {
        guard Self.enabled, signedIn, !refreshing, !inSession else { return }
        lastLibraryRefreshAttempt = Date()
        refreshing = true
        defer { refreshing = false }
        let away = timesAway
        do {
            var apps = try await fetcher.fetchOwnedApps()
            // Free games granted as an app with no package are not in the license list.
            let known = Set(apps.map(\.appID))
            let extra = freeApps().filter { !known.contains($0) }
            if !extra.isEmpty {
                let infos = (try? await fetcher.fetchAppInfos(appIDs: extra)) ?? []
                apps += infos.filter { $0.type.isPlayable }
                SteamLog.event("[steam-free] library adds kept free apps=\(extra.count) read=\(infos.count)")
            }
            var ownedDLC: [UInt32: SteamAppInfo] = [:]
            if Self.dlcEnabled { for dlc in fetcher.ownedDLC { ownedDLC[dlc.appID] = dlc } }
            let licensed = Self.licensedSize ? fetcher.licensedDepots : []
            let games = apps.filter(\.installableOnWindows).map { SteamOwnedGame($0, ownedDLC: ownedDLC, licensedDepots: licensed) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            owned = games
            libraryUpdated = Date()
            libraryUnreachable = nil
            cachedAccount = Self.accountKey(SteamSignIn.accountName)
            writeCache()
            reloadOtherAccounts()   // steam-multi-account: a game now owned here leaves the others' list
            SteamLog.event("[steam-library] owned apps=\(apps.count) windows-installable=\(games.count) dlc=\(ownedDLC.count)")
            await refreshPlaytime()
            LosslessSetupModel.shared.renewIfDue()
        } catch {
            var signInGone = false
            if case SteamError.logonDenied(let code) = error, SteamError.signInExpiredCodes.contains(code) { signInGone = true }
            if Self.askAgain(away: timesAway != away, again: again, signInGone: signInGone, on: MadeiraConfig.flag("MADEIRA_STEAM_AWAY_RETRY")) {
                SteamLog.event("[steam-library] cut off in the background (\(Self.reason(error))): asking once more")
                // A moment for the network to come back; signed out or in a game by then: the guard above stops it.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                refreshing = false
                await refreshLibrary(interactive: interactive, again: true)
                return
            }
            if !signInGone { libraryUnreachable = Date() }
            handleSessionError(error, context: "library", report: interactive)
        }
    }

    // MARK: Add a free game

    /// The app ID in what the player typed: the number itself, or a store or
    /// SteamDB link with `/app/<id>` in it. nil when there is none.
    nonisolated static func freeGameAppID(_ text: String) -> UInt32? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UInt32(text), id > 0 { return id }
        guard let range = text.range(of: "/app/") else { return nil }
        let digits = text[range.upperBound...].prefix { $0.isASCII && $0.isNumber }
        guard let id = UInt32(digits), id > 0 else { return nil }
        return id
    }

    /// Adds a free Steam game to the signed-in account (Steam's free license, as
    /// its "Add to Library" button does), then rereads the library so the game
    /// shows. A free game the account never added has no license, so it is not
    /// in the license list the library is built from. Returns what to tell the player.
    func addFreeGame(_ text: String) async -> String {
        guard let appID = Self.freeGameAppID(text) else {
            return L("Type the game's Steam app ID (the number in its store link), or paste the store link.")
        }
        guard Self.enabled, signedIn else { return L("Sign in to Steam first.") }
        guard !inSession else { return L("Quit the game that is running, then try again.") }
        if let game = game(Int(appID)) {
            return String(format: L("%@ is already in your Steam library."), game.name)
        }
        do {
            let answer = try await fetcher.requestFreeLicense(appID: appID)
            guard answer.eresult == 1, !(answer.grantedApps.isEmpty && answer.grantedPackages.isEmpty) else {
                return L("Steam did not add this game. It may not be free, or it may not be available in your region.")
            }
            keepFreeApps(answer.grantedApps.isEmpty ? [appID] : answer.grantedApps)
            // The granted packages are in the license list now (SteamLibraryFetcher), and
            // Steam also pushes a new list itself. Read the library until the game is in it;
            // a read already running (pull down, coming back to the app) is waited for.
            for attempt in 1...4 {
                var waited = 0
                while refreshing && waited < 40 { try? await Task.sleep(nanoseconds: 250_000_000); waited += 1 }
                if attempt > 1 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
                await refreshLibrary(interactive: false)
                if let game = game(Int(appID)) {
                    SteamLog.event("[steam-free] added app=\(appID) reads=\(attempt)")
                    return String(format: L("%@ was added to your Steam library."), game.name)
                }
                SteamLog.event("[steam-free] read \(attempt) app=\(appID) not in library owned=\(owned.count) unreachable=\(libraryUnreachable == nil ? 0 : 1)")
            }
            // Still not there: say why when Steam's app info tells (no Windows download).
            if let info = try? await fetcher.fetchAppInfo(appID: appID) {
                SteamLog.event("[steam-free] app=\(appID) type=\(info.type) windows=\(info.supportsWindows ? 1 : 0) installable=\(info.installableOnWindows ? 1 : 0)")
                if !info.installableOnWindows {
                    return String(format: L("Steam added %@ to your account, but it has no Windows download Madeira can install."), info.name)
                }
                return String(format: L("Steam added %@ to your account. Pull down on the Library to show it."), info.name)
            }
            return L("Steam added the game to your account. Pull down on the Library to show it.")
        } catch {
            handleSessionError(error, context: "free", report: false)
            return SteamSignIn.message(error)
        }
    }

    private func writeCache() {
        guard let account = cachedAccount, let updated = libraryUpdated else { return }
        try? FileManager.default.createDirectory(at: Self.supportFolder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Cache(version: 2, updated: updated, account: account, games: owned))
            .write(to: Self.cacheURL, options: .atomic)
        if SteamAccounts.enabled {
            // steam-multi-account: a copy per account, read while another account is signed in.
            let url = Self.accountCacheURL(account)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(Cache(version: 2, updated: updated, account: account, games: owned))
                .write(to: url, options: .atomic)
        }
    }

    /// DLC names by app ID, asked of Steam once per DLC while the app runs.
    private var dlcNames: [Int: String] = [:]

    /// The names of DLC apps (Game details › Steam › Installed DLC): known ones at
    /// once, the others asked of Steam (signed in, no session running), at most 32,
    /// in one request; any still unnamed take the name of their depot in the
    /// game's own app info.
    func names(ofDLC ids: [Int], gameAppID: Int) async -> [Int: String] {
        var result: [Int: String] = [:]
        for id in ids {
            if let name = dlcNames[id] ?? game(id)?.name { result[id] = name }
        }
        let missing = ids.filter { result[$0] == nil && $0 > 0 && $0 <= Int(UInt32.max) }.prefix(32)
        guard !missing.isEmpty else { return result }
        guard Self.enabled, signedIn, !inSession else {
            SteamLog.event("[steam-dlc] names skipped signed-in=\(signedIn ? 1 : 0) session=\(inSession ? 1 : 0)")
            return result
        }
        func keep(_ id: Int, _ name: String) {
            let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            guard !name.isEmpty, result[id] == nil else { return }
            dlcNames[id] = name
            result[id] = name
        }
        do {
            for info in try await fetcher.fetchAppInfos(appIDs: missing.map { UInt32($0) }) {
                keep(Int(info.appID), info.name)
            }
        } catch {
            SteamLog.event("[steam-dlc] DLC app info failed: \(error)")
        }
        if missing.contains(where: { result[$0] == nil }), gameAppID > 0, gameAppID <= Int(UInt32.max) {
            do {
                for depot in try await fetcher.fetchAppInfo(appID: UInt32(gameAppID))?.depots ?? [] {
                    if let dlc = depot.dlcAppID { keep(Int(dlc), depot.name) }
                }
            } catch {
                SteamLog.event("[steam-dlc] game app info failed: \(error)")
            }
        }
        SteamLog.event("[steam-dlc] names asked=\(missing.count) found=\(missing.filter { result[$0] != nil }.count)")
        return result
    }

    /// Steam's launch configuration for an owned app, for "Start with: The game"
    /// (SteamDirectStart): from the cached library, else asked of Steam once over the
    /// app's own connection (signed in, no session running) and kept in the cache.
    /// nil when it cannot be had; the Program picker then decides.
    func launchOptions(appID: Int) async -> [SteamLaunchOption]? {
        if let cached = game(appID)?.launches, cached.allSatisfy({ $0.index != nil }) { return cached }
        guard Self.enabled, signedIn, !inSession, appID > 0, appID <= Int(UInt32.max) else { return nil }
        do {
            guard let info = try await fetcher.fetchAppInfo(appID: UInt32(appID)) else { return nil }
            if let index = owned.firstIndex(where: { $0.id == appID }) {
                owned[index].launches = info.launches
                writeCache()
            }
            SteamLog.event("[steam-start] launch configuration app=\(appID) entries=\(info.launches.count)")
            return info.launches
        } catch {
            handleSessionError(error, context: "start", report: false)
            return nil
        }
    }

    private func handleSessionError(_ error: Error, context: String, report: Bool = true) {
        if case SteamError.logonDenied(let code) = error, SteamError.signInExpiredCodes.contains(code) {
            self.error = "Your Steam sign-in is no longer valid. Sign out and sign in again in Settings › Steam."
            SteamLog.event("[steam-account] stored sign-in rejected code=\(code)")
            return
        }
        if report { self.error = SteamSignIn.message(error) }
        SteamLog.event("[steam-\(context)] failed reason=\(Self.reason(error)) reported=\(report ? 1 : 0)")
    }

    // MARK: Playtime

    /// The account's own Player.GetOwnedGames over the existing connection.
    private func requestOwnedGamesPlaytime() async throws -> Data {
        try await session.ensureConnected()
        var request = ProtobufEncoder()
        request.writeUInt64(fieldNumber: 1, value: session.steamID)   // steamid
        request.writeBool(fieldNumber: 2, value: false)                // include_appinfo
        request.writeBool(fieldNumber: 3, value: true)                 // include_played_free_games
        request.writeBool(fieldNumber: 5, value: true)                 // include_free_sub
        return try await session.callServiceMethod(method: .getOwnedGames, body: request.data, timeout: 20)
    }

    func refreshPlaytime() async {
        guard Self.enabled, signedIn, !inSession else { return }
        do {
            let parsed = try SteamPlaytime.parse(try await requestOwnedGamesPlaytime())
            playtime = parsed
            try? FileManager.default.createDirectory(at: Self.supportFolder, withIntermediateDirectories: true)
            try? JSONEncoder().encode(parsed).write(to: Self.playtimeURL, options: .atomic)
            SteamLog.event("[steam-playtime] apps=\(parsed.count)")
            await auditCloudSaves()
        } catch {
            SteamLog.event("[steam-playtime] unavailable reason=\(Self.reason(error))")
        }
    }

    // MARK: Steam Workshop (docs/STEAM_WORKSHOP.md)

    /// Off with `env.MADEIRA_STEAM_WORKSHOP = 0`: no Workshop page or area.
    static var workshopEnabled: Bool { enabled && SteamSignIn.flag("MADEIRA_STEAM_WORKSHOP", default: true) }
    /// Workshop calls use the app's own connection: signed in, and no game
    /// session holds the account (Valve's client has it then).
    var workshopReady: Bool { Self.workshopEnabled && signedIn && !inSession }
    /// The logged-on account's ID (the low half of its SteamID), as Valve's
    /// client records it beside an item it keeps for that account.
    var workshopAccountID: UInt32 { UInt32(truncatingIfNeeded: session.steamID) }

    /// One PublishedFile call (SteamWorkshop.swift). `body` gets the account's SteamID.
    func workshopCall(_ method: SteamServiceMethod, timeout: TimeInterval = 20,
                      body: (UInt64) -> Data) async throws -> (eresult: Int32, body: Data) {
        guard workshopReady else { throw SteamError.disconnected }
        try await session.ensureConnected()
        return try await session.callServiceMethodWithResult(method: method, body: body(session.steamID), timeout: timeout)
    }

    /// Downloads one Workshop item's content into its folder (DepotDownloader).
    func downloadWorkshopItem(appID: UInt32, itemID: UInt64, manifestGID: UInt64, into folder: URL, journalDir: URL,
                              progress: @escaping (SteamDownloadProgress) -> Void) async throws -> UInt64 {
        guard workshopReady else { throw SteamError.disconnected }
        try await session.ensureConnected()
        let depot = await workshopDepot(appID)
        try Task.checkCancellation()
        return try await downloader.installWorkshopItem(appID: appID, workshopDepot: depot, itemID: itemID, manifestGID: manifestGID,
                                                        into: folder, journalDir: journalDir, progress: progress)
    }

    /// (steam-workshop-depot) The depot a game keeps its Workshop items in when that is not its own number.
    /// `env.MADEIRA_STEAM_WORKSHOP_DEPOT = 0`: always the game's own number, as before.
    private var workshopDepots: [UInt32: UInt32?] = [:]
    private func workshopDepot(_ appID: UInt32) async -> UInt32? {
        guard SteamSignIn.flag("MADEIRA_STEAM_WORKSHOP_DEPOT", default: true) else { return nil }
        if let known = workshopDepots[appID] { return known }
        guard let info = try? await fetcher.fetchAppInfo(appID: appID) else { return nil }
        workshopDepots[appID] = .some(info.workshopDepot)
        return info.workshopDepot
    }

    // MARK: Steam Cloud (docs/STEAM_CLOUD.md)

    /// Steam Cloud is on unless Settings › Steam Cloud saves turns it off, kept in
    /// madeira.cfg as `env.MADEIRA_STEAM_CLOUD = 0` (SteamCloudSetting). Off: no checks, no section.
    static var cloudEnabled: Bool { enabled && SteamSignIn.flag("MADEIRA_STEAM_CLOUD", default: true) }
    /// `env.MADEIRA_STEAM_CLOUD_AUTO = 0`: compare only; nothing is copied
    /// either way without the user asking on the game's page.
    static var cloudAutomatic: Bool { SteamSignIn.flag("MADEIRA_STEAM_CLOUD_AUTO", default: true) }
    /// `env.MADEIRA_STEAM_CLOUD_REMOTECACHE = 0`: Valve's client's remotecache.vdf
    /// is left as the client wrote it, as before SteamRemoteCache.
    static var cloudRemoteCache: Bool { SteamSignIn.flag("MADEIRA_STEAM_CLOUD_REMOTECACHE", default: true) }
    private var remoteCacheOffLogged = false

    /// Steam Cloud state of the games checked in this app run, by App ID.
    @Published private(set) var cloud: [Int: SteamCloudState] = [:]
    private var cloudAudited = false
    /// Copies of the saves a sync replaced, where the Files app shows them
    /// (Madeira › Steam Cloud Backups): `<game> (<App ID>)/<time>/device/...` for a
    /// device file a download replaced, `.../cloud/...` for a cloud file an upload
    /// replaced (Steam keeps none).
    static var cloudBackupsFolder: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("Steam Cloud Backups", isDirectory: true)
    }
    private static func cloudBackup(_ appID: Int) -> URL {
        let name = SteamGamesModel.shared.games.first { $0.id == appID }?.name ?? ""
        let safe = String(name.map { "/\\:*?\"<>|".contains($0) ? "-" : $0 }.prefix(80))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        return cloudBackupsFolder.appendingPathComponent(safe.isEmpty ? "\(appID)" : "\(safe) (\(appID))", isDirectory: true)
            .appendingPathComponent(stamp, isDirectory: true)
    }

    // The record of what was last the same on both sides: SHA-1 (hex) by app
    // and file, or a mark (SteamCloudPlan.missingMark). Without it a difference
    // cannot be told from a change, so a file with no record is never copied
    // over the other side unasked.
    private static var cloudBaselineURL: URL { supportFolder.appendingPathComponent("steam-cloud-sync.json") }
    private struct CloudBaseline: Codable { var account: String; var apps: [String: [String: String]] }
    private var cloudBaseline: [String: [String: String]]?

    private func baseline(_ appID: Int) -> [String: String] {
        if cloudBaseline == nil {
            // No account now (signed out, or the Keychain is locked): nothing is read and nothing kept.
            let account = Self.accountKey(SteamSignIn.accountName)
            if account == nil, SteamCloudPlan.recordFixes { return [:] }
            if let data = try? Data(contentsOf: Self.cloudBaselineURL), data.count <= 16 << 20,
               let stored = try? JSONDecoder().decode(CloudBaseline.self, from: data), stored.account == account {
                cloudBaseline = stored.apps
            } else {
                cloudBaseline = [:]
            }
        }
        return cloudBaseline?["\(appID)"] ?? [:]
    }

    /// Another account, or none, is signed in: the record in memory and what the checks found
    /// belong to the account that left. The file is read again, and only for its own account.
    private func cloudAccountChanged() {
        guard SteamCloudPlan.recordFixes else { return }
        cloudBaseline = nil
        cloud.removeAll()
        cloudAudited = false
    }

    private func recordBaseline(_ appID: Int, settled: [String: String]) {
        guard !settled.isEmpty, let account = Self.accountKey(SteamSignIn.accountName) else { return }
        var files = baseline(appID)
        var changed = false
        for (key, sha) in settled where files[key] != sha { files[key] = sha; changed = true }
        guard changed else { return }
        cloudBaseline?["\(appID)"] = files
        try? FileManager.default.createDirectory(at: Self.supportFolder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(CloudBaseline(account: account, apps: cloudBaseline ?? [:]))
            .write(to: Self.cloudBaselineURL, options: .atomic)
    }

    /// Steam Cloud saves was turned on in Settings: forget what earlier checks
    /// found (a transfer stopped by turning it off ends first) and sync the
    /// installed games now.
    func cloudTurnedOn() {
        objectWillChange.send()
        Task {
            for _ in 0..<150 where !cloudBusy.isEmpty { try? await Task.sleep(nanoseconds: 200_000_000) }
            guard Self.cloudEnabled else { return }
            cloud.removeAll()
            if case .working = cloudQuit {} else { cloudQuit = nil }
            cloudAudited = false
            await auditCloudSaves()
        }
    }

    /// Steam Cloud saves was turned off in Settings: nothing is checked or
    /// copied any more, a running transfer stops between files, and what the
    /// checks found is dropped. Saves stay where they are, on both sides.
    func cloudTurnedOff() {
        cloud.removeAll()
        if case .working = cloudQuit {} else { cloudQuit = nil }
    }

    /// Logs once per app run that Steam Cloud is off by the setting.
    private var cloudOffLogged = false
    private func noteCloudOff() {
        guard Self.enabled, !Self.cloudEnabled, !cloudOffLogged else { return }
        cloudOffLogged = true
        SteamLog.event("[steam-cloud] off (setting)")
    }

    /// Once per app run: syncs each installed Steam game, then says which
    /// games have saves that need a choice.
    private func auditCloudSaves() async {
        noteCloudOff()
        guard !cloudAudited, !inSession, Self.cloudEnabled else { return }
        cloudAudited = true
        let games = SteamGamesModel.shared.games.filter(\.installed).prefix(40)
        SteamLog.event("[steam-cloud] sync games=\(games.count) automatic=\(Self.cloudAutomatic ? 1 : 0)")
        for game in games {
            guard !inSession else { break }
            await syncCloud(game.id)
            // Cut off by a game start: the sync runs again after the game (refreshPlaytime).
            if cloudCutOff { cloudAudited = false }
        }
    }

    /// App IDs of the games whose saves need the user's choice. The library
    /// says so in its Steam section; an alert would close an open game page.
    var cloudUndecided: [Int] { cloud.filter { !$0.value.conflicts.isEmpty }.keys.sorted() }

    /// What a cloud operation on one game needs: the app's save configuration
    /// and where its folders are in the prefix.
    private func cloudContext(_ appID: Int) async throws -> (info: SteamAppInfo, paths: SteamCloudPaths)? {
        guard appID > 0, appID <= Int(UInt32.max),
              let game = SteamGamesModel.shared.games.first(where: { $0.id == appID }),
              let user = SteamCloudPaths.userFolder(drive: Self.drive) else { return nil }
        try await session.ensureConnected()
        let steamID = session.steamID
        guard let info = try await fetcher.fetchAppInfo(appID: UInt32(appID)) else { return nil }
        let drive = Self.drive
        // The drive check reads the disk, so it runs off the main thread and may
        // reuse a 30 s pass (env.MADEIRA_EXTERNAL_VERIFY_CACHE = 0: the old in-line calls).
        let library = game.library, installDir = game.installDir
        let external: (root: URL, identity: String?)?
        let install: URL
        if MadeiraConfig.flag("MADEIRA_EXTERNAL_VERIFY_CACHE") {
            (external, install) = try await Task.detached(priority: .utility) {
                (try ExternalDrives.externalRoot(for: library, cached: true),
                 try ExternalDrives.nativeURL(library + "/common/" + installDir, cached: true))
            }.value
        } else {
            external = try ExternalDrives.externalRoot(for: library)
            install = try ExternalDrives.nativeURL(library + "/common/" + installDir)
        }
        let paths = SteamCloudPaths(
            drive: drive, userFolder: user.url,
            installFolder: install,
            remoteFolder: MadeiraDock.clientRoot.appendingPathComponent("userdata/\(steamID & 0xFFFF_FFFF)/\(appID)/remote", isDirectory: true),
            steamID: steamID, overrides: info.rootOverrides, externalLibraryRoot: external?.root, externalLibraryID: external?.identity)
        return (info, paths)
    }

    /// `refused`: Steam gave a result other than OK. The list is then empty without saying that the cloud is.
    private func cloudListing(_ appID: Int) async throws -> (list: SteamCloudListing, refused: Int32?) {
        var request = ProtobufEncoder()
        request.writeUInt32(fieldNumber: 1, value: UInt32(appID))      // appid
        request.writeUInt64(fieldNumber: 2, value: 0)                  // synced_change_number: the whole list
        let answer = try await session.callServiceMethodWithResult(method: .cloudGetAppFileChangelist, body: request.data, timeout: 20)
        // 0: the answer names no result.
        let refused = SteamSession.readsJobStatus && answer.eresult != 1 && answer.eresult != 0
        return (try SteamCloudListing.parse(answer.body), refused ? answer.eresult : nil)
    }

    /// `env.MADEIRA_STEAM_CLOUD_RESUME = 0`: a check or transfer that a game start cuts off is kept
    /// as failed, the start-up sync does not go on after the game, and Play asks at once while the
    /// game's own check still runs, as before.
    static var cloudResume: Bool { MadeiraConfig.flag("MADEIRA_STEAM_CLOUD_RESUME") }
    /// `env.MADEIRA_STEAM_CLOUD_DEDUPE = 0`: a save whose content Steam already stores stops the
    /// whole upload ("Steam did not accept a save file"), as before.
    static var cloudDedupe: Bool { MadeiraConfig.flag("MADEIRA_STEAM_CLOUD_DEDUPE") }
    /// (steam-cloud-problem) `env.MADEIRA_STEAM_CLOUD_PROBLEM = 0`: an upload that works hides that a download in the same
    /// sync stopped, so Play starts on the older save without asking, as before.
    static var cloudProblemKept: Bool { MadeiraConfig.flag("MADEIRA_STEAM_CLOUD_PROBLEM") }
    /// Whether cloud work stopped because a game session took the account's connection.
    private var cloudCutOff: Bool { Self.cloudResume && cloudBlocked }

    private var cloudBusy: Set<Int> = []
    private var deleting: Set<Int> = []
    var hasStorageWork: Bool {
        hasActiveDownload || !cloudBusy.isEmpty || !deleting.isEmpty || cloud.values.contains { $0.phase == .checking }
    }

    /// `env.MADEIRA_MOVE_IGNORE_STALE_CLOUD = 0`: moving a game (and removing a
    /// drive) waits for all cloud work of every game, as before. On, moving a
    /// game waits only for its own cloud work (another game's check or sync
    /// reads and writes only that game's files; the launch-time check of every
    /// installed game used to refuse a move for as long as it ran), and a
    /// check left at .checking with no check running no longer blocks.
    static var moveIgnoresStaleCloud: Bool { SteamSignIn.flag("MADEIRA_MOVE_IGNORE_STALE_CLOUD", default: true) }
    /// Cloud checks that are running now (checkCloud), by App ID.
    private var checkingSince: [Int: Date] = [:]

    /// What stops a game move or a drive removal, for the log line when one is refused.
    struct StorageBlockers {
        var download = false
        var cloudBusy: [Int] = []
        var deleting: [Int] = []
        var checking: [Int] = []
        var isEmpty: Bool { !download && cloudBusy.isEmpty && deleting.isEmpty && checking.isEmpty }
        var summary: String {
            func ids(_ list: [Int]) -> String { list.isEmpty ? "-" : list.map(String.init).joined(separator: ",") }
            return "download=\(download) cloudBusy=\(ids(cloudBusy)) deleting=\(ids(deleting)) checking=\(ids(checking))"
        }
    }

    /// `scoped`: a game move, which cares about cloud work of `appID` only
    /// (nil for a game that is not from Steam). Not scoped: every game's.
    func storageBlockers(scoped: Bool = false, appID: Int? = nil) -> StorageBlockers {
        let relaxed = Self.moveIgnoresStaleCloud
        func relevant(_ id: Int) -> Bool { !(relaxed && scoped) || id == appID }
        var result = StorageBlockers()
        result.download = hasActiveDownload
        result.deleting = deleting.sorted()
        // A running transfer (cloudBusy) always counts for the game it belongs to.
        result.cloudBusy = cloudBusy.filter(relevant).sorted()
        result.checking = cloud.keys.filter { id in
            guard relevant(id), cloud[id]?.phase == .checking else { return false }
            return !relaxed || checkingSince[id] != nil     // .checking but not running: stale
        }.sorted()
        return result
    }

    /// A game move or drive removal is refused while this returns something; logs why.
    func moveBlocker(_ what: String, scoped: Bool = false, appID: Int? = nil) -> StorageBlockers? {
        let blockers = storageBlockers(scoped: scoped, appID: appID)
        guard !blockers.isEmpty else { return nil }
        LogStore.shared.log("[\(what)] blocked: \(blockers.summary)")
        return blockers
    }
    func externalStorageReconnected() {
        for (id, var state) in cloud where SteamGamesModel.shared.games.contains(where: { $0.id == id && ExternalDrives.driveName(library: $0.library) != nil }) {
            state.retryFailedCheck(); cloud[id] = state
        }
    }

    /// Compares the game's cloud saves with the prefix and returns what to do
    /// about the differences. Reads only (it records files found identical).
    @discardableResult
    func checkCloud(_ appID: Int, again: Bool = false) async -> SteamCloudPlan? {
        guard Self.cloudEnabled, signedIn, !cloudBlocked else { return nil }
        guard !deleting.contains(appID), GameMover.shared.moving == nil else { return nil }
        let before = cloud[appID]
        var state = before ?? SteamCloudState()
        var step = "app-info"      // which answer could not be read, for the log
        state.phase = .checking
        cloud[appID] = state
        checkingSince[appID] = Date()
        defer { checkingSince[appID] = nil }
        do {
            guard let context = try await cloudContext(appID) else {
                state.phase = .failed(Self.cloudNoFolders); cloud[appID] = state; return nil
            }
            step = "file-list"
            let answer = try await cloudListing(appID)
            if let refused = answer.refused {
                SteamLog.event("[steam-cloud] app=\(appID) file-list refused result=\(refused) synced-before=\(baseline(appID).isEmpty ? 0 : 1)")
                // A game that has synced has cloud saves this answer does not show. One that never
                // did is left alone: nothing is copied either way on an answer that lists nothing.
                guard baseline(appID).isEmpty else { throw SteamError.requestRefused(refused) }
                state.audit = SteamCloudAudit(); state.conflicts = []; state.checked = Date(); state.phase = .ready
                cloud[appID] = state
                return SteamCloudPlan()
            }
            let listing = answer.list
            step = "compare"
            let saveFiles = context.info.saveFiles, paths = context.paths, drive = Self.drive
            let result = try await Task.detached(priority: .utility) { () -> (SteamCloudAudit, String?) in
                let audit = try SteamCloudAudit.run(listing: listing, saveFiles: saveFiles, paths: paths)
                // Every cloud file missing and nothing local: the game may keep its saves elsewhere.
                var elsewhere: String?
                if audit.cloudFiles > 0, audit.count(.cloudOnly) == audit.cloudFiles, audit.count(.localOnly) == 0,
                   let first = audit.entries.first {
                    elsewhere = SteamCloudAudit.findElsewhere(cloudPath: first.path, drive: drive) ?? "(not found)"
                }
                return (audit, elsewhere)
            }.value
            _ = try paths.validateInstallURL(paths.installFolder)
            let audit = result.0
            // Valve's client in a session shows the game only the files its list
            // names (SteamRemoteCache); not while that client runs.
            if !Self.cloudRemoteCache {
                if !remoteCacheOffLogged {
                    remoteCacheOffLogged = true
                    SteamLog.event("[steam-cloud] remotecache off (MADEIRA_STEAM_CLOUD_REMOTECACHE=0)")
                }
            } else if !inSession, let written = SteamRemoteCache.write(appID: appID, audit: audit, paths: paths) {
                SteamLog.event("[steam-cloud] app=\(appID) remotecache synced=\(written.synced) device-only=\(written.local) dropped=\(written.dropped) change=\(audit.changeNumber)")
            }
            let plan = SteamCloudPlan.make(audit: audit, baseline: baseline(appID))
            recordBaseline(appID, settled: plan.settled)
            state.audit = audit; state.conflicts = plan.conflicts; state.checked = Date(); state.phase = .ready
            cloud[appID] = state
            let roots = Set(saveFiles.map(\.root)).sorted().joined(separator: ",")
            SteamLog.event("[steam-cloud] app=\(appID) \(audit.summary) patterns=\(saveFiles.count) roots=\(roots.isEmpty ? "-" : roots) overrides=\(context.info.rootOverrides.count) | plan download=\(plan.download.count) upload=\(plan.upload.count) ask=\(plan.conflicts.count)")
            if let elsewhere = result.1 { SteamLog.event("[steam-cloud] app=\(appID) saves-found-elsewhere=\(elsewhere == "(not found)" ? 0 : 1)") }
            return plan
        } catch {
            if cloudCutOff {
                // The start closed the connection: this says nothing about the saves. The next
                // Play (or the sync after the game) checks them again.
                if var kept = before, kept.phase == .ready { kept.checked = nil; cloud[appID] = kept } else { cloud[appID] = nil }
                SteamLog.event("[steam-cloud] app=\(appID) check stopped by a game start step=\(step)")
                return nil
            }
            if case SteamError.protobufError(let detail) = error, SteamSession.readsJobStatus, !again {
                SteamLog.event("[steam-cloud] app=\(appID) unreadable answer step=\(step) detail=\"\(detail)\": asking again")
                return await checkCloud(appID, again: true)
            }
            state.phase = .failed(SteamSignIn.message(error)); cloud[appID] = state
            SteamLog.event("[steam-cloud] app=\(appID) failed reason=\(Self.reason(error)) step=\(step)")
            return nil
        }
    }

    /// Compares, then copies what changed on one side only: new and changed
    /// cloud saves come down, new and changed device saves go up. Saves that
    /// need a choice are left for the game's page.
    func syncCloud(_ appID: Int) async {
        guard !cloudBusy.contains(appID) else { return }
        cloudBusy.insert(appID)
        defer { cloudBusy.remove(appID) }
        guard let plan = await checkCloud(appID), Self.cloudAutomatic else { return }
        var changed = false
        if Self.cloudProblemKept { cloud[appID]?.problem = nil }   // of an earlier sync: a transfer that stops again says so again
        if !plan.download.isEmpty { changed = await download(appID, plan.download) || changed }
        let stopped = cloud[appID]?.problem
        if !plan.upload.isEmpty, !inSession { changed = await upload(appID, plan.upload) || changed }
        // The upload starts with no problem: a download that stopped before it still counts, or Play would
        // start the game on the old save without a word.
        if Self.cloudProblemKept, let stopped, cloud[appID]?.problem == nil { cloud[appID]?.problem = stopped }
        if changed { await checkCloud(appID) }
    }

    /// The user's choice for the saves that differ: the cloud's replace the
    /// device's (which are backed up first), or the device's replace the cloud's.
    func resolveCloud(_ appID: Int, useCloud: Bool) async {
        guard Self.cloudEnabled, !cloudBusy.contains(appID), let state = cloud[appID], state.phase == .ready, !state.conflicts.isEmpty else { return }
        guard !deleting.contains(appID), GameMover.shared.moving == nil else { return }
        cloudBusy.insert(appID)
        defer { cloudBusy.remove(appID) }
        SteamLog.event("[steam-cloud] app=\(appID) choice=\(useCloud ? "cloud" : "device") files=\(state.conflicts.count)")
        if useCloud {
            _ = await download(appID, state.conflicts)
        } else {
            // A save missing on this device stays missing; the cloud keeps its copy.
            let gone = state.conflicts.filter { $0.kind == .cloudOnly }
            recordBaseline(appID, settled: Dictionary(gone.map { ($0.key, SteamCloudPlan.deletedMark + SteamCloudPlan.hex($0.cloudSHA)) },
                                                      uniquingKeysWith: { a, _ in a }))
            let present = state.conflicts.filter { $0.kind != .cloudOnly }
            if !present.isEmpty { _ = await upload(appID, present) }
        }
        await checkCloud(appID)
    }

    /// Downloads the given cloud files into the prefix. Each is checked
    /// against Steam's checksum before anything is written, and a file it
    /// replaces is backed up first. Returns whether any file arrived.
    private func download(_ appID: Int, _ wanted: [SteamCloudEntry]) async -> Bool {
        guard Self.cloudEnabled, signedIn, !inSession, var state = cloud[appID], !wanted.isEmpty else { return false }
        state.phase = .downloading(done: 0, of: wanted.count); state.problem = nil; cloud[appID] = state
        let backup = Self.cloudBackup(appID).appendingPathComponent("device", isDirectory: true)
        var done = 0, backedUp = 0
        var settled: [String: String] = [:]
        do {
            guard let context = try await cloudContext(appID) else { throw SteamFileError.invalid("This game's save folders could not be found.") }
            for entry in wanted {
                guard !inSession, Self.cloudEnabled else { throw CancellationError() }
                guard let place = context.paths.location(cloudPath: entry.path) else { continue }
                let file = try await cloudFile(appID, entry)
                // A game may have started while this file came in: it has read its saves by now.
                if SteamCloudPlan.recordFixes, inSession || !Self.cloudEnabled { throw CancellationError() }
                let url = try context.paths.resolve(base: place.base, parts: place.parts)
                let existed = FileManager.default.fileExists(atPath: url.path)
                let label = SteamCloudPaths.split(entry.path).root ?? "remote"
                try SteamCloudTransfer.place(file, at: url, backupTo: backup, relative: [label] + place.parts, time: entry.cloudTime)
                done += 1; if existed { backedUp += 1 }
                settled[entry.key] = SteamCloudPlan.hex(entry.cloudSHA)
                state.phase = .downloading(done: done, of: wanted.count); cloud[appID] = state
            }
            SteamLog.event("[steam-cloud] app=\(appID) downloaded files=\(done) backed-up=\(backedUp)")
        } catch {
            SteamLog.event("[steam-cloud] app=\(appID) download failed after=\(done) reason=\(Self.reason(error)) game-start=\(cloudCutOff ? 1 : 0)")
            if cloudCutOff { state.checked = nil } else {
                state.problem = "Steam Cloud download stopped: \(SteamSignIn.message(error)) Saves already downloaded are in place; nothing else was changed."
            }
        }
        recordBaseline(appID, settled: settled)
        state.lastDownload = (done, backedUp); state.phase = .ready; cloud[appID] = state
        return done > 0
    }

    /// One cloud file's bytes, checked against the SHA-1 of the comparison:
    /// a file that changed in the cloud since then throws.
    private func cloudFile(_ appID: Int, _ entry: SteamCloudEntry) async throws -> Data {
        var request = ProtobufEncoder()
        request.writeUInt32(fieldNumber: 1, value: UInt32(appID))    // appid
        request.writeString(fieldNumber: 2, value: entry.path)       // filename
        let info = try SteamCloudDownloadInfo.parse(
            try await session.callServiceMethod(method: .cloudClientFileDownload, body: request.data, timeout: 20))
        return try await SteamCloudTransfer.fetch(info, expectedSHA: entry.cloudSHA)
    }

    /// A number Steam uses to tell this device's uploads from other machines'.
    private static var cloudClientID: UInt64 {
        let url = supportFolder.appendingPathComponent("steam-cloud-client-id")
        if let text = try? String(contentsOf: url, encoding: .utf8), let stored = UInt64(text), stored != 0 { return stored }
        let fresh = UInt64.random(in: 1...UInt64(Int64.max))
        try? FileManager.default.createDirectory(at: supportFolder, withIntermediateDirectories: true)
        try? String(fresh).write(to: url, atomically: true, encoding: .utf8)
        return fresh
    }

    /// Uploads the given device saves to Steam Cloud as one batch. Returns
    /// whether Steam accepted any file; the comparison that follows is what
    /// confirms the cloud now holds them.
    private func upload(_ appID: Int, _ wanted: [SteamCloudEntry]) async -> Bool {
        guard Self.cloudEnabled, signedIn, !cloudBlocked, var state = cloud[appID], !wanted.isEmpty else { return false }
        state.phase = .uploading(done: 0, of: wanted.count); state.problem = nil; cloud[appID] = state
        var done = 0
        var batchID: UInt64 = 0
        func complete(_ ok: Bool) async {
            guard batchID != 0 else { return }
            var request = ProtobufEncoder()
            request.writeUInt32(fieldNumber: 1, value: UInt32(appID))        // appid
            request.writeUInt64(fieldNumber: 2, value: batchID)              // batch_id
            request.writeUInt32(fieldNumber: 3, value: ok ? 1 : 2)           // batch_eresult: OK / Fail
            _ = try? await session.callServiceMethod(method: .cloudCompleteAppUploadBatch, body: request.data, timeout: 30)
        }
        do {
            guard let context = try await cloudContext(appID) else { throw SteamFileError.invalid("This game's save folders could not be found.") }
            // Steam keeps no copy of a cloud file an upload replaces: keep one here
            // first. If one cannot be fetched (or the cloud changed since the check),
            // nothing is uploaded.
            let replaced = wanted.filter { !$0.cloudSHA.isEmpty }
            if !replaced.isEmpty {
                let backup = Self.cloudBackup(appID).appendingPathComponent("cloud", isDirectory: true)
                for entry in replaced {
                    guard !cloudBlocked, Self.cloudEnabled else { throw CancellationError() }
                    guard let place = context.paths.location(cloudPath: entry.path) else { continue }
                    let file = try await cloudFile(appID, entry)
                    var target = backup.appendingPathComponent(SteamCloudPaths.split(entry.path).root ?? "remote", isDirectory: true)
                    for part in place.parts { target.appendPathComponent(part) }
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try file.write(to: target, options: .atomic)
                }
                SteamLog.event("[steam-cloud] app=\(appID) cloud copies backed up before upload files=\(replaced.count)")
            }
            var begin = ProtobufEncoder()
            begin.writeUInt32(fieldNumber: 1, value: UInt32(appID))          // appid
            begin.writeString(fieldNumber: 2, value: "Madeira")              // machine_name
            for entry in wanted { begin.writeString(fieldNumber: 3, value: entry.path) }   // files_to_upload
            begin.writeUInt64(fieldNumber: 5, value: Self.cloudClientID)     // client_id
            begin.writeUInt64(fieldNumber: 6, value: UInt64(context.info.buildID))   // app_build_id
            var batch = ProtobufDecoder(try await session.callServiceMethod(method: .cloudBeginAppUploadBatch, body: begin.data, timeout: 30))
            while let tag = try batch.readTag() {
                if tag.fieldNumber == 1, tag.wireType == .varint { batchID = try batch.readVarint() } else { try batch.skip(wireType: tag.wireType) }
            }
            guard batchID != 0 else { throw SteamFileError.invalid("Steam did not open an upload for this game.") }
            for entry in wanted {
                guard !cloudBlocked, Self.cloudEnabled else { throw CancellationError() }
                guard let place = context.paths.location(cloudPath: entry.path) else { continue }
                let url = try context.paths.resolve(base: place.base, parts: place.parts)
                let file = try Data(contentsOf: url)
                guard file.count <= SteamCloudTransfer.maxFileBytes else { throw SteamFileError.invalid("A save is too large to upload.") }
                let sha = Data(Insecure.SHA1.hash(data: file))
                let time = UInt64(max(0, (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? Date().timeIntervalSince1970))
                var request = ProtobufEncoder()
                request.writeUInt32(fieldNumber: 1, value: UInt32(appID))            // appid
                request.writeUInt32(fieldNumber: 2, value: UInt32(file.count))       // file_size
                request.writeUInt32(fieldNumber: 3, value: UInt32(file.count))       // raw_file_size
                request.writeBytes(fieldNumber: 4, value: sha)                       // file_sha
                request.writeUInt64(fieldNumber: 5, value: time)                     // time_stamp
                request.writeString(fieldNumber: 6, value: entry.path)               // filename
                request.writeUInt32(fieldNumber: 7, value: 0xFFFF_FFFF)              // platforms_to_sync: all
                request.writeUInt32(fieldNumber: 9, value: session.cellID)           // cell_id
                request.writeUInt64(fieldNumber: 13, value: batchID)                 // upload_batch_id
                let reply = try await session.callServiceMethodWithResult(method: .cloudClientBeginFileUpload, body: request.data, timeout: 30)
                let answer = try SteamCloudUploadBlock.parse(reply.body)
                if Self.cloudDedupe, SteamCloudUploadBlock.alreadyStored(result: reply.eresult, blocks: answer.blocks.count) {
                    // Nothing to send or commit; the batch names the file. The comparison
                    // after the upload is what shows that the cloud has it.
                    SteamLog.event("[steam-cloud] app=\(appID) upload file=\(done + 1)/\(wanted.count) bytes=\(file.count) already-stored=1 result=\(reply.eresult)")
                    done += 1
                    state.phase = .uploading(done: done, of: wanted.count); cloud[appID] = state
                    continue
                }
                guard !answer.encrypt else { throw SteamFileError.invalid("Steam asked for an encrypted upload, which is not supported.") }
                var sent = true
                var statuses: [Int] = []
                do { statuses = try await SteamCloudTransfer.send(file, blocks: answer.blocks) } catch {
                    sent = false
                    SteamLog.event("[steam-cloud] app=\(appID) upload part failed reason=\(Self.reason(error))")
                }
                var commit = ProtobufEncoder()
                commit.writeBool(fieldNumber: 1, value: sent)                        // transfer_succeeded
                commit.writeUInt32(fieldNumber: 2, value: UInt32(appID))             // appid
                commit.writeBytes(fieldNumber: 3, value: sha)                        // file_sha
                commit.writeString(fieldNumber: 4, value: entry.path)                // filename
                var committed = false
                var outcome = ProtobufDecoder(try await session.callServiceMethod(method: .cloudClientCommitFileUpload, body: commit.data, timeout: 30))
                while let tag = try outcome.readTag() {
                    if tag.fieldNumber == 1, tag.wireType == .varint { committed = try outcome.readVarint() != 0 } else { try outcome.skip(wireType: tag.wireType) }
                }
                SteamLog.event("[steam-cloud] app=\(appID) upload file=\(done + 1)/\(wanted.count) bytes=\(file.count) parts=\(answer.blocks.count) result=\(reply.eresult) http=\(statuses.map(String.init).joined(separator: ",")) committed=\(committed ? 1 : 0)")
                guard sent, committed else { throw SteamFileError.invalid("Steam did not accept a save file.") }
                done += 1
                state.phase = .uploading(done: done, of: wanted.count); cloud[appID] = state
            }
            await complete(true)
            SteamLog.event("[steam-cloud] app=\(appID) uploaded files=\(done) blocks-per-file=steam-decided")
        } catch {
            await complete(false)
            SteamLog.event("[steam-cloud] app=\(appID) upload failed after=\(done) reason=\(Self.reason(error)) game-start=\(cloudCutOff ? 1 : 0)")
            if cloudCutOff { state.checked = nil } else {
                state.problem = "Steam Cloud upload stopped: \(SteamSignIn.message(error)) This device's saves were not changed."
            }
        }
        state.lastUpload = done; state.phase = .ready; cloud[appID] = state
        return done > 0
    }

    // MARK: Before Play

    private static let cloudNoFolders = "This game's save folders could not be found."

    /// Why a game should not start yet: its saves may not be the latest.
    /// `env.MADEIRA_STEAM_CLOUD_PLAY_CHECK = 0` starts games without asking.
    enum CloudHold: Equatable {
        /// A check or a transfer is running.
        case syncing
        /// Not checked in this app run yet (Play pressed before the start-up sync got
        /// to it), or the last check is older than `cloudFresh`: checked before the
        /// start, without asking.
        case stale
        /// The check or a transfer failed (why).
        case unchecked(String?)
        /// Saves that need the user's choice (count).
        case conflict(Int)
    }
    static var cloudPlayCheck: Bool { cloudEnabled && SteamSignIn.flag("MADEIRA_STEAM_CLOUD_PLAY_CHECK", default: true) }
    private static let cloudFresh: TimeInterval = 600
    /// The game whose saves are being synced before it starts (the library says so).
    @Published private(set) var cloudWaitingFor: Int?

    func cloudHold(_ appID: Int) -> CloudHold? {
        guard Self.cloudEnabled else { noteCloudOff(); return nil }
        guard Self.cloudPlayCheck, signedIn, !inSession else { return nil }
        if cloudBusy.contains(appID) { return .syncing }
        guard let state = cloud[appID] else { return .stale }
        switch state.phase {
        case .checking, .downloading, .uploading: return .syncing
        // No prefix yet (first start): there is nothing to compare with.
        case .failed(let message): return message == Self.cloudNoFolders ? nil : .unchecked(message)
        case .ready: break
        }
        if let problem = state.problem { return .unchecked(problem) }
        if !state.conflicts.isEmpty { return .conflict(state.conflicts.count) }
        if !(-60...Self.cloudFresh).contains(Date().timeIntervalSince(state.checked ?? .distantPast))   /* (store-clock-ahead) */ { return .stale }
        return nil
    }

    /// Whether Play waits for the game's running check without asking first: a check takes
    /// seconds, while a transfer may take long and is asked about.
    func cloudCheckOnly(_ appID: Int) -> Bool {
        guard Self.cloudResume, cloudWaitingFor == nil else { return false }
        switch cloud[appID]?.phase {
        case .downloading, .uploading: return false
        default: return true
        }
    }

    /// Waits for a running sync, syncs once more, and returns what still holds the start.
    /// `patience`: how long it waits before Play asks (seconds).
    func settleCloud(_ appID: Int, patience: Int = 120) async -> CloudHold? {
        guard Self.cloudPlayCheck else { return nil }
        cloudWaitingFor = appID
        defer { cloudWaitingFor = nil }
        for _ in 0..<(patience * 5) where cloudBusy.contains(appID) { try? await Task.sleep(nanoseconds: 200_000_000) }
        if patience < 120, cloudBusy.contains(appID) || cloudHold(appID) == nil {
            let hold = cloudHold(appID)
            SteamLog.event("[steam-cloud] app=\(appID) before-play waited for the running check result=\(hold.map { "\($0)" } ?? "clear")")
            return hold
        }
        cloud[appID]?.problem = nil      // a transfer that stops again says so again
        await syncCloud(appID)
        let hold = cloudHold(appID)
        SteamLog.event("[steam-cloud] app=\(appID) before-play sync result=\(hold.map { "\($0)" } ?? "clear")")
        return hold == .stale ? nil : hold
    }

    // MARK: Upload and quit

    /// A game cannot be closed from Madeira, so its saves otherwise reach the
    /// cloud only at the next app start. The session menu's "Upload saves and
    /// close Madeira" sends them now: the app takes the account back from the
    /// session's client, uploads what changed on this device, and the app quits.
    /// Nothing is downloaded while the game runs. `env.MADEIRA_STEAM_CLOUD_QUIT = 0`
    /// hides the button.
    static var cloudQuitEnabled: Bool { cloudEnabled && SteamSignIn.flag("MADEIRA_STEAM_CLOUD_QUIT", default: true) }

    enum CloudQuit: Equatable {
        case working(String)
        /// The cloud's copies changed too (count): uploading would replace them.
        case conflict(Int)
        case failed(String)
        /// Uploaded (count) and confirmed; the app may quit.
        case done(Int)
    }
    @Published private(set) var cloudQuit: CloudQuit?
    /// The app holds the account although a session runs (uploadForQuit).
    private var cloudTakeover = false
    private var cloudBlocked: Bool { inSession && !cloudTakeover }

    /// Uploads the running game's changed saves. `replaceCloud` also sends the
    /// saves that changed in the cloud as well, replacing the cloud's copies.
    func uploadForQuit(_ appID: Int, replaceCloud: Bool = false) async {
        guard Self.cloudQuitEnabled, signedIn, !cloudBusy.contains(appID) else { return }
        if case .working = cloudQuit { return }
        cloudBusy.insert(appID)
        defer { cloudBusy.remove(appID) }
        cloudQuit = .working("Connecting to Steam…")
        if !cloudTakeover {
            cloudTakeover = true
            await gate.takeOver()
            SteamLog.event("[steam-cloud] app=\(appID) quit-upload: connection reopened during the session")
        }
        func failure() -> String {
            if case .failed(let message)? = cloud[appID]?.phase { return message }
            return cloud[appID]?.problem ?? "Steam Cloud could not be reached."
        }
        // The game is still running and may be writing: go on once two looks,
        // 2 s apart, find the same device files.
        var plan: SteamCloudPlan?
        var seen: [String: Data] = [:]
        for round in 0..<5 {
            cloudQuit = .working(round == 0 ? "Checking saves…" : "Waiting for the game to finish saving…")
            guard let look = await checkCloud(appID) else {
                SteamLog.event("[steam-cloud] app=\(appID) quit-upload: check failed")
                cloudQuit = .failed(failure()); return
            }
            let now = (look.upload + look.conflicts).reduce(into: [String: Data]()) { $0[$1.key] = $1.localSHA }
            plan = look
            if round > 0, now == seen { break }
            seen = now
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        guard let plan else { cloudQuit = .failed(failure()); return }
        // A save missing on this device has nothing to upload; it waits for its choice.
        let differing = plan.conflicts.filter { $0.kind != .cloudOnly }
        if !differing.isEmpty, !replaceCloud {
            SteamLog.event("[steam-cloud] app=\(appID) quit-upload: held, conflicts=\(differing.count) upload=\(plan.upload.count)")
            cloudQuit = .conflict(differing.count); return
        }
        let wanted = plan.upload + (replaceCloud ? differing : [])
        guard !wanted.isEmpty else {
            SteamLog.event("[steam-cloud] app=\(appID) quit-upload: nothing to upload")
            cloudQuit = .done(0); return
        }
        cloudQuit = .working("Uploading \(wanted.count) save\(wanted.count == 1 ? "" : "s")…")
        _ = await upload(appID, wanted)
        guard cloud[appID]?.problem == nil, cloud[appID]?.lastUpload == wanted.count else {
            cloudQuit = .failed(failure()); return
        }
        // The comparison records the uploaded files as in sync for the next start.
        cloudQuit = .working("Confirming…")
        guard let after = await checkCloud(appID) else { cloudQuit = .failed(failure()); return }
        let sent = Set(wanted.map(\.key))
        let left = (after.upload + after.conflicts).filter { sent.contains($0.key) }.count
        SteamLog.event("[steam-cloud] app=\(appID) quit-upload: uploaded=\(wanted.count) replaced-cloud=\(replaceCloud ? 1 : 0) changed-since=\(left)")
        cloudQuit = .done(wanted.count)
    }

    // MARK: Game sessions

    /// A game session is starting (ContentView starts the Wine session) or ended.
    /// Downloads pause for a session (memory and I/O belong to the game) and
    /// continue afterwards; the app's Steam connection is closed for the whole
    /// session (SteamConnectionGate). Idempotent.
    func sessionChanged(active running: Bool) {
        guard Self.enabled, running != inSession else { return }
        if running {
            inSession = true
            if let current = active {
                // One the player just paused or cancelled is only ending: it does not come back after the game.
                if !Self.queueReturn || !current.task.isCancelled || restartWhenEnded.remove(current.id) != nil {
                    resumeAfterSession.insert(current.id)
                }
                current.task.cancel()
            }
            for id in queue { resumeAfterSession.insert(id); downloads[id]?.state = .paused }
            queue.removeAll()
            gate.close()
            SteamWorkshopModel.shared.stopForSession()
            SteamLog.event("[steam-depot] paused for a game session count=\(resumeAfterSession.count)")
        } else {
            // Madeira Dock may still hold the account (dockEnded() releases it).
            // After Upload saves (uploadForQuit) the connection is open already; the session is over all the same.
            if !(Self.queueReturn && cloudTakeover && gate.open && !gate.heldForDock) {
                guard gate.reopen(sessionRunning: false) else { return }
            }
            inSession = false
            if Self.queueReturn, cloudTakeover {
                cloudTakeover = false
                if case .working = cloudQuit {} else { cloudQuit = nil }
            }
            let resume = resumeAfterSession.sorted()
            resumeAfterSession.removeAll()
            for id in resume { install(id) }
            if !resume.isEmpty { SteamLog.event("[steam-depot] resumed after a game session count=\(resume.count)") }
            // Steam records the session's playtime when the game ends.
            Task { try? await Task.sleep(nanoseconds: 5_000_000_000); await self.refreshPlaytime() }
        }
    }

    /// Before Madeira Dock writes the one-use sign-in transfer for Valve's
    /// client (ContentView.startDock): downloads stop (the running one is
    /// awaited), and the app's own connection logs off and its socket closes.
    /// Returns when the account is free; the connection stays closed until
    /// `dockEnded()` and the end of the session.
    func prepareDock() async {
        let running = active?.task
        sessionChanged(active: true)
        await running?.value
        await gate.holdForDock()
        SteamLog.event("[steam-library] connection closed for Madeira Dock")
    }

    /// Madeira Dock's session ended, or its start failed (MadeiraDockModel,
    /// ContentView.startDock): the connection comes back once no session runs.
    func dockEnded() {
        guard gate.heldForDock else { return }
        gate.releaseDock()
        reconcileSession()
    }

    /// Whether a Wine session runs in this app run (any interface).
    private var sessionRunning: Bool {
        LibraryModel.shared.current != nil || wine_process_is_running() != 0 || wineserver_is_running() != 0
    }

    /// Compares the app's session state with what downloads assumed. Called
    /// when the section appears, when the app becomes active and every few
    /// seconds while something downloads.
    func reconcileSession() {
        sessionChanged(active: sessionRunning)
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reconcileSession()
                if !self.hasActiveDownload, self.resumeAfterSession.isEmpty { self.timer?.invalidate(); self.timer = nil }
            }
        }
    }

    // MARK: Background

    /// iOS ended Madeira's background time: pause everything, to continue
    /// when Madeira is active again (SteamDownloadBackground). Finished
    /// chunks are journaled, so nothing is lost.
    func pauseForBackground() {
        if let current = active {
            if !Self.queueReturn || !current.task.isCancelled || restartWhenEnded.remove(current.id) != nil {
                resumeAfterBackgroundIDs.insert(current.id)
            }
            current.task.cancel()
        }
        for id in queue { resumeAfterBackgroundIDs.insert(id); downloads[id]?.state = .paused }
        queue.removeAll()
        SteamLog.event("[steam-depot] paused for the background count=\(resumeAfterBackgroundIDs.count)")
    }

    func resumeAfterBackground() {
        guard !resumeAfterBackgroundIDs.isEmpty else { return }
        let ids = resumeAfterBackgroundIDs.sorted()
        resumeAfterBackgroundIDs.removeAll()
        for id in ids { install(id) }
        SteamLog.event("[steam-depot] resumed after the background count=\(ids.count)")
    }

    // MARK: Downloads

    /// Whether Steam lists a newer build than the installed record, on the
    /// branch the record names (`installedBranch`, `BetaKey`; nil: public).
    func updateAvailable(appID: Int, installedBuild: Int?, installedBranch: String? = nil) -> Bool {
        guard let installedBuild, let latest = game(appID)?.buildID(branch: installedBranch), latest > 0 else { return false }
        return latest != installedBuild && (latest > installedBuild || installedBranch != nil)
    }

    // MARK: Branches

    /// Apps whose branch list was read again this run (refreshBranches).
    private var branchesRead = Set<Int>()

    /// Reads a game's branches from Steam once per run (signed in, no session
    /// running), so Version lists a beta added since the library was cached.
    func refreshBranches(_ appID: Int) async {
        guard Self.enabled, signedIn, !inSession, appID > 0, appID <= Int(UInt32.max),
              branchesRead.insert(appID).inserted else { return }
        do {
            guard let info = try await fetcher.fetchAppInfo(appID: UInt32(appID)),
                  let index = owned.firstIndex(where: { $0.id == appID }) else { return }
            if owned[index].branches != info.branches {
                owned[index].branches = info.branches
                writeCache()
            }
            SteamLog.event("[steam-branch] app=\(appID) branches=\(info.branches.count) private=\(info.branches.filter(\.passwordRequired).count)")
        } catch {
            branchesRead.remove(appID)
            handleSessionError(error, context: "branch", report: false)
        }
    }

    /// Checks a beta code with Steam (signed in, no session running). A code
    /// that opens a branch of the game is kept (SteamBranch). Returns the
    /// branches it opened ([] when Steam does not accept it), or why Steam
    /// could not be asked.
    func enterBetaCode(_ code: String, appID: Int) async -> (branches: [String], problem: String?) {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, code.utf8.count <= 256, appID > 0, appID <= Int(UInt32.max) else { return ([], nil) }
        guard Self.enabled, signedIn else { return ([], "Sign in to Steam to enter a beta code.") }
        guard !inSession else { return ([], "Close the game first: Steam checks the code over Madeira's own connection.") }
        do {
            let opened = try await fetcher.checkBetaCode(appID: UInt32(appID), code: code).keys.sorted()
            if !opened.isEmpty {
                SteamBranch.setCode(code, branches: opened, for: appID)
                branchesRead.remove(appID)
                await refreshBranches(appID)
            }
            return (opened, nil)
        } catch {
            handleSessionError(error, context: "branch", report: false)
            return ([], SteamSignIn.message(error))
        }
    }

    func hasPartialDownload(_ appID: Int) -> Bool {
        DepotDownloader.hasPartialDownload(appID: UInt32(appID), steamApps: steamApps(for: appID))
    }

    /// Same answer, read off the main thread: the downloading folder can be on a
    /// drive busy with a download (iOS killed Madeira for a main-thread read
    /// there, Nov 17). Off with `env.MADEIRA_PARTIAL_ASYNC = 0` (reads in line).
    func hasPartialDownloadAsync(_ appID: Int) async -> Bool {
        guard SteamSignIn.flag("MADEIRA_PARTIAL_ASYNC", default: true) else { return hasPartialDownload(appID) }
        let apps = steamApps(for: appID)
        return await Task.detached(priority: .utility) {
            DepotDownloader.hasPartialDownload(appID: UInt32(appID), steamApps: apps)
        }.value
    }

    /// (manifest-keep) Nothing is downloaded or moved over a game whose install record cannot be read.
    private func refusedForRecord(_ appID: Int) -> Bool {
        guard ManifestKeep.isBroken(appID)
                || SteamGamesModel.shared.games.first(where: { $0.id == appID })?.needsRepair == true else { return false }
        error = "Steam's record for this game can't be read, so nothing is downloaded over it. Check the drive first."
        SteamLog.event("[manifest-keep] app=\(appID) install refused: its record cannot be read")
        return true
    }

    /// Installs or updates a game: queues it and starts when nothing else downloads.
    /// `library` picks where a new download goes; nil keeps the earlier choice
    /// (or the default from Settings › External drives).
    func install(_ appID: Int, library: String? = nil) {
        guard Self.enabled else { return }
        guard !deleting.contains(appID), !retargeting.contains(appID), GameMover.shared.moving == nil else { error = "Wait for the file operation to finish."; return }
        guard signedIn else { error = "Sign in to Steam to download games."; return }
        if let current = active, current.id == appID {
            if Self.queueReturn, current.task.isCancelled { restartWhenEnded.insert(appID) }
            return
        }
        if queue.contains(appID) { return }
        // steam-multi-account: a game of another saved account downloads as that account.
        if let problem = useOwner(of: appID) { error = problem; return }
        if refusedForRecord(appID) { return }
        let installed = SteamGamesModel.shared.games.first(where: { $0.id == appID })?.library
        let target = ExternalInstallTarget.select(existing: targets[appID], installed: installed, requested: library, fallback: Self.installLibrary)
        guard SteamInstallPaths.isManaged(library: target) else { error = "The install library is invalid."; return }
        setTarget(appID, target)
        if inSession {
            resumeAfterSession.insert(appID); downloads[appID] = Download(state: .paused); return
        }
        var item = downloads[appID] ?? Download(state: .queued)
        item.state = .queued
        downloads[appID] = item
        queue.append(appID)
        // A game ran earlier in this app run: what it leaves behind keeps Madeira busy, and menus and
        // downloads crawl until Madeira is reopened (Test 12 logs, Nov 11). Said once per app run.
        if LibraryModel.sessionsThisRun > 0, !Self.restartHintShown {
            Self.restartHintShown = true
            LibraryModel.shared.restartEntry = nil
            LibraryModel.shared.restartNotice = L("A game ran since Madeira was opened. Downloads and menus can be slow until Madeira is reopened. Tap Close Madeira, then open Madeira again. The download keeps what it has so far.")
            SteamLog.event("[restart-hint] a download started after a game ran in this app run")
        }
        startTimer()
        pump()
    }
    private static var restartHintShown = false

    /// (install-on-retarget, Nov 22 2026) A download that has not finished moves to another library
    /// (the install sheet's Install on). the maintainer's Fallout 4 was aimed at a drive that was unplugged:
    /// every Try Again failed with "<drive> is not connected", and install(library:) keeps the earlier
    /// target first (ExternalInstallTarget.select), so the sheet could not change it.
    /// - The old place is reachable: the game's folder (steamapps/common/<folder>) moves first, and its
    ///   journal (steamapps/downloading/<id>) only after the folder moved in full (or there was none):
    ///   the journal marks chunks as done without checking them, so a journal without its files would
    ///   finish with empty files. Without the journal, files already there are checked by SHA-1.
    ///   If either already exists at the new place, nothing is moved and the download starts over there.
    /// - The old place is an unplugged drive: nothing can be moved; the download starts over on the
    ///   new place, and the parts stay on that drive.
    /// Then the download starts again. env.MADEIRA_INSTALL_ON_RETARGET = 0: no retarget (as in 0.2.84).
    static var retargetEnabled: Bool { enabled && SteamSignIn.flag("MADEIRA_INSTALL_ON_RETARGET", default: true) }
    /// Games whose parts are being moved by retarget: Install, Cancel and Uninstall wait for it.
    @Published private(set) var retargeting: Set<Int> = []
    /// `connected`: whether the old place's drive is mounted, from ExternalDrives' list of this launch
    /// (no drive read on the main thread: the Nov 17 watchdog kill).
    func retarget(_ appID: Int, to library: String, oldConnected connected: Bool) {
        guard Self.retargetEnabled else { return }
        if refusedForRecord(appID) { return }
        let old = self.library(for: appID)
        guard library != old || targets[appID] == nil, SteamInstallPaths.isManaged(library: library) else { return }
        if inSession { error = "Close the game first."; return }
        guard active?.id != appID, !queue.contains(appID), !deleting.contains(appID), !retargeting.contains(appID),
              GameMover.shared.moving == nil else { error = "Pause the download and wait for the file operation to finish."; return }
        guard !SteamGamesModel.shared.games.contains(where: { $0.id == appID }) else { return }   // installed: Move, not this
        let folder = game(appID)?.folderName
        resumeAfterSession.remove(appID)
        setTarget(appID, library)
        guard connected, library != old else {
            SteamLog.event("[install-on] app=\(appID) retarget old=\(connected ? "same" : "unreachable") parts-moved=0")
            install(appID)
            return
        }
        retargeting.insert(appID)
        Task { @MainActor in
            let moved = await Task.detached(priority: .utility) { () -> String in
                let fm = FileManager.default
                // Each path through nativeURL (its per-part checks), as GameMover does.
                func url(_ base: String, _ part: String) -> URL? { try? ExternalDrives.nativeURL(base + "/" + part, write: true) }
                let journal = "downloading/\(appID)"
                let common = folder.map { "common/" + $0 }
                guard let jFrom = url(old, journal), let jTo = url(library, journal) else { return "unreadable" }
                let cFrom = common.flatMap { url(old, $0) }, cTo = common.flatMap { url(library, $0) }
                if fm.fileExists(atPath: jTo.path) || (cTo.map { fm.fileExists(atPath: $0.path) } ?? false) { return "target-exists" }
                var folderMoved = false
                if let cFrom, let cTo, fm.fileExists(atPath: cFrom.path) {
                    do {
                        try fm.createDirectory(at: cTo.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.moveItem(at: cFrom, to: cTo)
                        folderMoved = true
                    } catch {
                        // Files already copied are kept as a head start (no journal: checked by SHA-1).
                        return "files-failed"
                    }
                }
                // The journal only goes with its files: no folder moved (none found under this name, or
                // unreadable) leaves it behind, and the download starts over at the new place.
                guard folderMoved else { return "none" }
                guard fm.fileExists(atPath: jFrom.path) else { return "files" }
                do {
                    try fm.createDirectory(at: jTo.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: jFrom, to: jTo)
                    return "files+journal"
                } catch {
                    try? fm.removeItem(at: jTo)   // never a part-copied journal
                    return "files"
                }
            }.value
            retargeting.remove(appID)
            SteamLog.event("[install-on] app=\(appID) retarget old=reachable moved=\(moved)")
            // Cancelled meanwhile (its target was cleared): stay cancelled.
            guard targets[appID] == library else { return }
            install(appID)
        }
    }

    func pause(_ appID: Int) {
        if let current = active, current.id == appID {
            current.task.cancel()
        } else if let index = queue.firstIndex(of: appID) {
            queue.remove(at: index)
            downloads[appID]?.state = .paused
        }
        resumeAfterSession.remove(appID)
        if Self.queueReturn { resumeAfterBackgroundIDs.remove(appID); restartWhenEnded.remove(appID) }
    }

    /// Stops a download. A first-time install also loses its partial files;
    /// an update of an installed game is only paused, never deleted.
    func cancelInstall(_ appID: Int, installed: Bool) {
        guard !deleting.contains(appID), !retargeting.contains(appID), !cloudBusy.contains(appID), cloud[appID]?.phase != .checking,
              GameMover.shared.moving == nil else { error = "Wait for the file operation to finish."; return }
        let running = active?.id == appID ? active?.task : nil
        pause(appID)
        downloads[appID] = nil
        guard !installed, let game = game(appID) else { return }
        let library = library(for: appID)
        deleting.insert(appID)
        Task { @MainActor in
            defer { deleting.remove(appID) }
            await running?.value
            do {
                let apps = try ExternalDrives.nativeURL(library, write: true)
                if hadFiles(appID) {
                    // Not a folder this download made: only the resume journal goes.
                    let journal = apps.appendingPathComponent("downloading/\(appID)", isDirectory: true)
                    if FileManager.default.fileExists(atPath: journal.path) { try FileManager.default.removeItem(at: journal) }
                    setTarget(appID, nil)
                    SteamLog.event("[steam-depot] cancelled app=\(appID) folder-kept=1")
                    return
                }
                try SteamInstallFiles.delete(appID: appID, folderName: game.folderName, steamApps: apps,
                                                    keepShared: SteamSignIn.flag("MADEIRA_STEAM_SHARED_FOLDER", default: true),
                                                    libraries: Self.recordLibraries())
                setTarget(appID, nil)
                SteamLog.event("[steam-depot] cancelled app=\(appID) partial-files-removed=1")
            } catch { self.error = "The partial install was kept: " + error.localizedDescription }
        }
    }

    /// Every Steam library that is connected now, for the records of games that share depots (steam-owner-record).
    private static func recordLibraries() -> [URL] {
        MadeiraDock.steamLibraries(drive: drive).map { drive.appendingPathComponent($0, isDirectory: true) }
    }

    /// Checks an installed game's files against the current Steam build and
    /// downloads what is missing or changed: the downloader compares every chunk
    /// already on disk by its SHA-1 before fetching it.
    func repair(_ appID: Int) {
        SteamLog.event("[steam-repair] app=\(appID) requested=1")
        install(appID)
    }

    /// Removes an install that Madeira's downloads own (its library folder is
    /// Madeira Dock's own), with its library entry (its per-game settings).
    func uninstall(_ game: DockGame) { _ = beginUninstall(game) }

    /// The one uninstall path (the game's page and the batch uninstall use it): its
    /// guards run now, and the returned task ends true once the install is removed,
    /// false when it could not be (`error` says why). nil: refused, nothing started.
    /// `report: false` (the batch uninstall) keeps the reason in `lastUninstallError` and leaves `error` (the Steam alert) alone.
    func beginUninstall(_ game: DockGame, report: Bool = true) -> Task<Bool, Never>? {
        lastUninstallError = nil
        guard SteamInstallPaths.isManaged(library: game.library), !inSession else { return nil }
        guard !deleting.contains(game.id), !cloudBusy.contains(game.id), cloud[game.id]?.phase != .checking,
              GameMover.shared.moving == nil else {
            lastUninstallError = "Wait for the file operation to finish."
            if report { error = lastUninstallError }
            return nil
        }
        let running = active?.id == game.id ? active?.task : nil
        pause(game.id); downloads[game.id] = nil
        deleting.insert(game.id)
        return Task { @MainActor in
            defer { deleting.remove(game.id) }
            await running?.value
            do {
                let apps = try ExternalDrives.nativeURL(game.library, write: true)
                let libraries = Self.recordLibraries()
                try await Task.detached(priority: .utility) {
                    try SteamInstallFiles.delete(appID: game.id, folderName: game.installDir, steamApps: apps,
                                                        keepShared: SteamSignIn.flag("MADEIRA_STEAM_SHARED_FOLDER", default: true),
                                                        libraries: libraries)
                }.value
                LibraryModel.shared.removeSteam(appID: game.id)
                DockInstallers.setRunsNext(game.id, true, prefix: MadeiraDock.prefix)
                setTarget(game.id, nil)
                SteamGamesModel.shared.refresh()
                SteamLog.event("[steam-depot] uninstalled app=\(game.id)")
                return true
            } catch {
                let why = "The install could not be removed: " + error.localizedDescription
                self.lastUninstallError = why
                if report { self.error = why }
                return false
            }
        }
    }

    private(set) var lastUninstallError: String?

    /// A delete, a cloud sync or a cloud check of this game is running (the batch uninstall waits for it).
    func storageBusy(_ appID: Int) -> Bool {
        deleting.contains(appID) || cloudBusy.contains(appID) || cloud[appID]?.phase == .checking
    }

    // MARK: Lossless Scaling (LosslessScalingLive.swift): one app's licence, and a download for Madeira's own use
    // From BCD (Copyright 2026 thebcd69, GPL-3.0-only, LICENSE-BCD.md), modified for Madeira in December 2026.

    /// A download for Madeira's own use is running: the games in the queue wait, because both share one downloader.
    private var ownDownload = false

    private func readyForOwnUse() throws {
        guard Self.enabled, signedIn else { throw SteamFileError.invalid(L("Sign in to Steam first, in Settings.")) }
        guard !inSession else { throw SteamFileError.invalid(L("A game is running. Try again when it has ended.")) }
    }

    /// Whether the signed-in account's licences hold `appID`, asked of Steam now (not the library's cache).
    func licenceNow(appID: UInt32) async throws -> Bool {
        try readyForOwnUse()
        return try await fetcher.ownedAppIDs().contains(appID)
    }

    /// Downloads one version of `appID` with the account's own licence into `steamApps`, a folder of Madeira's own (not a Steam
    /// library: no library entry is made and nothing is registered with Dock). Returns the folder the files are in, or nil when
    /// Steam has no such version.
    func downloadForApp(appID: UInt32, branch: String, steamApps: URL, progress: @escaping (SteamDownloadProgress) -> Void) async throws -> URL? {
        try readyForOwnUse()
        guard active == nil, !ownDownload else { throw SteamFileError.invalid(L("A game is downloading. Try again when it has finished or is paused.")) }
        ownDownload = true
        defer { ownDownload = false; pump() }
        guard var info = try await fetcher.fetchInstallInfo(appID: appID) else { throw SteamError.appInfoNotFound(appID) }
        try await fetcher.applyBranch(&info, branch: branch, code: nil)
        guard info.branch == branch else { return nil }
        SteamLog.event("[steam-depot] download for Madeira's own use app=\(appID) branch=\(branch)")
        return try await downloader.install(info, steamApps: steamApps,
                                            ownedDepots: { [weak self] in try? await self?.fetcher.ownedDepotIDs() }, progress: progress)
    }

    private func pump() {
        guard active == nil, !ownDownload, !inSession, !queue.isEmpty else { return }
        let appID = queue.removeFirst()
        downloads[appID]?.state = .active
        SteamDownloadBackground.shared.downloadStarted(appID: appID, name: game(appID)?.name ?? "Steam game")
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(appID)
        }
        active = (appID, task)
    }

    private func run(_ appID: Int) async {
        var outcome = SteamDownloadBackground.Outcome.paused
        do {
            // The chosen drive is unplugged: fail rather than fill this device.
            // (external-late-drives) A drive plugged in after Madeira opened is opened now; one already open is only looked at.
            if ExternalDrives.lateDrives {
                let place = targets[appID] == nil ? ExternalDrives.steamInstallMissing.map { "External/" + $0 } : nil
                _ = await ExternalDrives.openNow(place ?? self.library(for: appID), why: "Steam download")
            }
            let library = library(for: appID)
            if targets[appID] == nil, let missing = ExternalDrives.steamInstallMissing {
                throw SteamDriveMissing(name: missing)
            }
            if let name = ExternalDrives.driveName(library: library), !ExternalDrives.isConnected(name) {
                throw SteamDriveMissing(name: name)
            }
            guard var info = try await fetcher.fetchInstallInfo(appID: UInt32(appID)) else {
                throw SteamError.appInfoNotFound(UInt32(appID))
            }
            // (steam-licensed-language) A copy without the chosen language is taken in one it has.
            let choice = SteamLanguage.gameChoice(UInt32(appID))
            info = try await downloader.licensedLanguage(info, ownedDepots: { try? await self.fetcher.ownedDepotIDs() },
                                                         fetch: { try await self.fetcher.fetchInstallInfo(appID: UInt32(appID)) })
            if SteamLanguage.gameChoice(UInt32(appID)) != choice { SteamGameLanguageChoices.shared.objectWillChange.send() }
            // An installed game stays in the folder its record names, also when Steam's
            // folder name for the game has changed since (its saves, settings and mods are there).
            if SteamInstallFiles.downloadSafe, !info.installDir.isEmpty,
               let kept = SteamGamesModel.shared.games.first(where: { $0.id == appID && $0.library == library })?.installDir,
               kept == SteamInstallFiles.safeFolderName(kept), kept != info.installDir,
               let old = try? ExternalDrives.nativeURL(library + "/common/" + kept, write: true),
               FileManager.default.fileExists(atPath: old.path) {
                SteamLog.event("[steam-depot] app=\(appID) keeps its install folder")
                info.installDir = kept
            }
            // Owned DLC comes along unless the player turned it off (SteamDLC);
            // with the switch off, none does.
            info.dlcOff = Self.dlcEnabled ? SteamDLC.offApps(appID) : Set(info.knownDLC)
            // The depots of the DLC apps the account owns count as owned too: a
            // package often lists the DLC app but not its depots (New Vegas's
            // Courier's Stash). Steam still refuses a key for anything not owned.
            let ownedApps = Self.dlcEnabled ? Set((game(appID)?.dlc ?? []).map { UInt32($0.id) }) : []
            // The version the player picked (SteamBranch); a beta code is checked with Steam again.
            let branch = SteamBranch.chosen(appID)
            if let fallback = SteamBranch.defaultBranch(appID), fallback == branch {
                SteamLog.event("[steam-branch] app=\(appID) default=\(branch)")
            }
            try await fetcher.applyBranch(&info, branch: branch, code: SteamBranch.code(appID))
            // Owned DLC whose files are in its own product info, not the game's
            // (hasdepotsindlc: Phantom Liberty): read now and added to the
            // selection. A DLC turned off is not read. A failed read leaves the
            // DLC out; the game installs without it.
            if Self.dlcOwnDepots {
                let read = ownedApps.subtracting(info.dlcOff)
                    .filter { id in !info.depots.contains(where: { $0.dlcAppID == id }) }.sorted().prefix(256)
                if !read.isEmpty {
                    var added = 0
                    do {
                        for dlc in try await fetcher.fetchAppInfos(appIDs: Array(read)) where read.contains(dlc.appID) {
                            added += info.addDepotsInDLC(dlc)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        SteamLog.event("[steam-dlc] own-depots app=\(appID) read-failed=\(type(of: error))")
                    }
                    SteamLog.event("[steam-dlc] own-depots app=\(appID) hasdepotsindlc=\(info.hasDepotsInDLC ? 1 : 0) dlc-read=\(read.count) added=\(added)")
                }
            }
            let dlcDepots = Set(info.depots.filter { $0.dlcAppID.map { ownedApps.contains($0) } ?? false }.map(\.depotID))
            let steamApps = try ExternalDrives.nativeURL(library, write: true)
            let common = try ExternalDrives.nativeURL(library + "/common", write: true)
            _ = try ExternalDrives.nativeURL(library + "/common/" + SteamInstallFiles.safeFolderName(info.installDir.isEmpty ? "app_\(appID)" : info.installDir), write: true)
            _ = try ExternalDrives.nativeURL(library + "/downloading/\(appID)", write: true)
            try FileManager.default.createDirectory(at: common, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: steamApps.appendingPathComponent("downloading/\(appID)").path) {
                // A first start (no resume journal folder yet): are there files already?
                let folder = common.appendingPathComponent(SteamInstallFiles.safeFolderName(info.installDir.isEmpty ? "app_\(appID)" : info.installDir))
                setHadFiles(appID, !((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)
            }
            SteamLog.event("[steam-depot] install app=\(appID) library=\(library)")
            let folder = try await downloader.install(info, steamApps: steamApps,
                                                      ownedDepots: { [weak self] in
                let licensed = try? await self?.fetcher.ownedDepotIDs()
                return licensed.map { $0.union(dlcDepots) } ?? (dlcDepots.isEmpty ? nil : dlcDepots)
            }) { [weak self] progress in
                self?.downloads[appID]?.progress = progress
                SteamDownloadBackground.shared.progress(progress)
            }
            downloads[appID] = nil
            // A new library on a drive is listed for Dock and Valve's client.
            if library.hasPrefix("External/") { ExternalDrives.shared.refreshSteam() }
            // The install record is written last: the game is now "installed" for Dock, and it
            // gets its library entry (its Game details page and settings; an existing one is kept).
            LibraryModel.shared.upsertSteam(DockGame(id: appID, name: info.name, installDir: folder.lastPathComponent,
                                                     library: library, installed: true,
                                                     customExecutables: false), title: info.name)
            SteamLog.event("[steam-depot] library entry app=\(appID)")
            SteamGamesModel.shared.refresh()
            outcome = .completed
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                if downloads[appID] != nil { downloads[appID]?.state = .paused }
                SteamLog.event("[steam-depot] paused app=\(appID)")
            } else if case SteamError.logonDenied = error {
                downloads[appID]?.state = .failed(SteamSignIn.message(error))
                handleSessionError(error, context: "depot")
                outcome = .failed(SteamSignIn.message(error))
            } else if let missing = error as? SteamDriveMissing {
                let message = String(format: ExternalDrives.lateDrives
                    ? L("%@ is not connected. Plug it in and try again, or choose %@ under Settings › External drives.")
                    : L("%@ is not connected. Plug it in and restart Madeira, or choose %@ under Settings › External drives."), missing.name, ExternalDrives.thisDevice)
                downloads[appID]?.state = .failed(message)
                SteamLog.event("[steam-depot] failed app=\(appID) reason=drive-missing")
                outcome = .failed(message)
            } else {
                // Refused by the content servers: Try again asks Steam for new authorization.
                if case SteamError.contentHTTP(let status) = error, status == 401 || status == 403 { downloader.forgetAuthorization() }
                if case SteamError.contentRefused = error { downloader.forgetAuthorization() }
                downloads[appID]?.state = .failed(SteamSignIn.message(error))
                SteamLog.event("[steam-depot] failed app=\(appID) reason=\(Self.reason(error))")
                outcome = .failed(SteamSignIn.message(error))
            }
        }
        active = nil
        SteamDownloadBackground.shared.downloadEnded(appID: appID, name: game(appID)?.name ?? "Steam game",
                                                     outcome: outcome, queueEmpty: queue.isEmpty)
        if restartWhenEnded.remove(appID) != nil, downloads[appID]?.state == .paused { install(appID) }
        pump()
    }

    // MARK: Messages

    /// Short, credential-free reason for the log.
    static func reason(_ error: Error) -> String {
        switch error {
        case SteamError.logonDenied(let code): return "logon-\(code)"
        case SteamError.connectionTimeout: return "timeout"
        case SteamError.disconnected: return "disconnected"
        case SteamError.connectionFailed: return "connect"
        case SteamError.transportFailed(_, let code): return "net-\(code)"
        case SteamError.noServersAvailable: return "no-servers"
        case SteamError.protobufError, SteamError.invalidMessage: return "unreadable"
        case SteamError.requestFailed: return "request-failed"
        case SteamError.requestRefused(let code): return "result-\(code)"
        case SteamError.depotKeyNotFound: return "depot-key"
        case SteamError.depotNotFound: return "no-windows-depot"
        case SteamError.insufficientDiskSpace: return "disk-space"
        case SteamError.betaCodeNeeded: return "beta-code"
        case SteamError.checksumMismatch: return "checksum"
        case SteamError.decompressionFailed: return "decompress"
        case SteamError.chunkDecodeFailed(let format): return "decode-\(format)"
        case SteamError.manifestFetchFailed: return "manifest"
        case SteamError.chunkDownloadFailed: return "chunk"
        case SteamError.contentHTTP(let status): return "http-\(status)"
        case SteamError.contentRefused(let status): return "refused-\(status)"
        case let url as URLError: return "url-\(url.code.rawValue)"
        default: return String(describing: type(of: error))
        }
    }
}

/// The external drive Steam downloads go to is not connected.
struct SteamDriveMissing: Error { let name: String }
