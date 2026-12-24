// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Akshay CM
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import CryptoKit
import Foundation
import UIKit

// The Epic Games account's games and their downloads (docs/EPIC.md).
//
// Epic decides ownership: the list is the account's Windows assets, and a build's
// manifest is only served to an account that owns it. Games download unmodified
// from Epic's CDN into C:\Program Files\Epic Games\<folder> and start as their own
// program in Wine, with a one-use Epic sign-in code on the command line (the
// launcher's own -AUTH_PASSWORD/-AUTH_TYPE=exchangecode arguments), so the game
// signs in to Epic Online Services itself. There is no Epic launcher in the
// prefix. `env.MADEIRA_EPIC = 0` turns the whole thing off.
// Log tags: [epic-library], [epic-download], [epic-launch] (app names, counts and
// short reason codes; never account data).

/// A game the account owns.
struct EpicOwnedGame: Codable, Identifiable, Hashable, Sendable {
    var appName: String
    var title: String
    var namespace: String
    var catalogItemID: String
    var buildVersion: String
    var cover: URL?
    var wide: URL?
    var folderName: String
    var canRunOffline: Bool
    var requiresOwnershipToken: Bool
    var additionalCommandLine: String?
    /// The catalog's category paths ("games", "engines", ...); nil in a list cached
    /// before they were kept, which looks the game up again.
    var categories: [String]? = nil
    var id: String { appName }
}

/// DLC the account owns that has files of its own. Epic lists it as another asset of the
/// account, with a build and a manifest of its own that installs into the game's folder.
struct EpicOwnedDLC: Codable, Identifiable, Hashable, Sendable {
    var appName: String
    var title: String
    var namespace: String
    var catalogItemID: String
    var buildVersion: String
    /// The game's catalog item.
    var mainGameID: String
    var id: String { appName }
}

/// DLC installed in a game's folder.
struct EpicInstalledDLC: Codable, Sendable {
    var title: String
    /// The build Epic listed when it was installed.
    var buildVersion: String
    var installBytes: Int64
    /// The build's content keys, to read the saved manifest again (as the game's `secrets`).
    var secrets: [String: String]?
}

/// A game Madeira installed: where, which build and how it starts.
struct EpicInstalledGame: Codable, Sendable {
    var appName: String
    var title: String
    var namespace: String
    var catalogItemID: String
    /// The install folder, relative to drive_c ("Program Files/Epic Games/rocketleague").
    var folder: String
    var buildVersion: String
    /// The program, relative to the install folder, with "/" separators.
    var launchExe: String
    var launchCommand: String
    var installBytes: Int64
    var canRunOffline: Bool
    var requiresOwnershipToken: Bool
    var additionalCommandLine: String?
    /// The build's content keys (encrypted builds only), to read the saved manifest again.
    var secrets: [String: String]?
    /// Installed DLC by app name; nil in a record from before Madeira installed DLC.
    var dlc: [String: EpicInstalledDLC]? = nil
    /// DLC Epic would not hand out or Madeira cannot read, with the build that was asked for:
    /// asked again for a newer build and by Repair.
    var dlcSkipped: [String: String]? = nil
    var programPath: String { folder + "/" + launchExe }
}

@MainActor final class EpicLibrary: ObservableObject {
    static let shared = EpicLibrary()

    /// Off with `env.MADEIRA_EPIC = 0`.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_EPIC", default: true) }

    /// Owned DLC with files of its own downloads with its game. `env.MADEIRA_EPIC_DLC = 0`: DLC is
    /// left out, as before.
    static var dlcEnabled: Bool { MadeiraConfig.flag("MADEIRA_EPIC_DLC") }

    /// (epic-download-safe) What a stopped Epic download keeps, resumes and cleans up. Off: `env.MADEIRA_EPIC_DOWNLOAD_SAFE = 0`.
    static var downloadSafe: Bool { SteamSignIn.flag("MADEIRA_EPIC_DOWNLOAD_SAFE", default: true) }

    @Published private(set) var signedIn = false
    private(set) var accountID: String?
    @Published private(set) var accountName: String?
    @Published private(set) var owned: [EpicOwnedGame] = []
    @Published private(set) var dlc: [EpicOwnedDLC] = []
    /// App names of DLC the player turned off (EpicDLCRows).
    @Published private(set) var dlcOff = Set(UserDefaults.standard.stringArray(forKey: "epicDLCOff") ?? [])
    @Published private(set) var installed: [String: EpicInstalledGame] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var libraryUpdated: Date?
    @Published var error: String?

    struct Download: Equatable {
        enum Kind: String { case install, update, repair }
        enum State: Equatable { case queued, active, paused, failed(String) }
        var kind: Kind
        var state: State
        var progress = EpicDownloadProgress()
    }
    @Published private(set) var downloads: [String: Download] = [:]
    private var queue: [String] = []
    private var active: (app: String, task: Task<Void, Never>)?
    /// Uninstalls whose files are still being deleted: a new install of the game waits for them.
    private var removals: [String: Task<Void, Never>] = [:]
    private var inSession = false
    private var resumeAfterSession = Set<String>()
    private var resumeAfterBackground = Set<String>()
    private var started = false
    private var timer: Timer?
    /// iOS 26 and later: a continued-processing task keeps the queue running in the
    /// background ("<bundle id>.download.epic"); earlier iOS: the short grace period,
    /// then a clean pause. Ported from willfaust/Madeira#207 (iediot).
    private lazy var background = SteamDownloadBackground(source: "Epic Games", suffix: "epic")
    private let api = EpicAPI.shared
    private let downloader = EpicDownloader()

    private init() { loadInstalled(); restoreInterrupted() }

    /// An update or repair that Madeira was closed in the middle of comes back as paused, so the
    /// half-updated game is not started before Resume finishes it (as GOGLibrary).
    private func restoreInterrupted() {
        guard Self.enabled, Self.downloadSafe else { return }
        for app in installed.keys {
            guard let repair = EpicJournal.interruptedRepair(at: Self.journalURL(app)) else { continue }
            downloads[app] = Download(kind: repair ? .repair : .update, state: .paused)
        }
    }

    var hasActiveDownload: Bool { downloads.values.contains { $0.state == .active || $0.state == .queued } }
    func game(_ app: String) -> EpicOwnedGame? { owned.first { $0.appName == app } }

    // MARK: Files

    static var drive: URL { LibraryModel.drive }
    static let installRoot = "Program Files/Epic Games"
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var cacheURL: URL { support.appendingPathComponent("epic-library.json") }
    private static var installedURL: URL { support.appendingPathComponent("epic-installed.json") }
    private static func manifestURL(_ app: String) -> URL {
        support.appendingPathComponent("epic-manifests", isDirectory: true).appendingPathComponent(safeName(app) + ".manifest")
    }
    private static func journalURL(_ app: String) -> URL {
        support.appendingPathComponent("epic-downloads", isDirectory: true).appendingPathComponent(safeName(app) + ".journal")
    }
    /// There while a first install runs in a folder that had files before it (a copy from a
    /// computer, a game Madeira lost track of): Cancel then leaves the folder.
    private static func keepURL(_ app: String) -> URL { journalURL(app).deletingPathExtension().appendingPathExtension("keep") }
    /// A file or folder name made from Epic's text: no separators, no dots at the ends.
    static func safeName(_ text: String) -> String {
        let banned = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = String(text.unicodeScalars.map { banned.contains($0) ? "_" : Character($0) })
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        return cleaned.isEmpty ? "game" : String(cleaned.prefix(120))
    }
    private struct Cache: Codable { var version: Int; var updated: Date; var account: String; var games: [EpicOwnedGame]; var dlc: [EpicOwnedDLC]? = nil }
    private static func accountKey(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Lifecycle

    /// Called when the library shows the Epic section; once per app run.
    func start() {
        guard Self.enabled, !started else { return }
        started = true
        background.attach(active: { [weak self] in self?.hasActiveDownload == true },
                          pause: { [weak self] in self?.pauseForBackground() },
                          resume: { [weak self] in self?.resumeFromBackground(); self?.reconcileSession() })
        Task {
            let account = await api.account()
            signedIn = account != nil
            accountID = account?.id
            accountName = account?.name
            if let account { loadCache(account: account.id) }
            EpicLog.event("[epic-library] start signed-in=\(signedIn ? 1 : 0) cached=\(owned.count) installed=\(installed.count)")
            if signedIn, !(-60...6 * 3600).contains(Date().timeIntervalSince(libraryUpdated ?? .distantPast))   /* (store-clock-ahead) a date ahead counts as old */ {
                await refreshLibrary(interactive: false)
            }
            if signedIn { EpicCloud.shared.startupCheck() }
        }
    }

    private func loadCache(account: String) {
        guard let data = try? Data(contentsOf: Self.cacheURL), data.count <= 32 << 20,
              let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == 1,
              cache.account == Self.accountKey(account) else { return }
        owned = cache.games; dlc = cache.dlc ?? []; libraryUpdated = cache.updated
        // A list from before Madeira kept DLC is read again.
        if Self.dlcEnabled, cache.dlc == nil { libraryUpdated = nil }
    }

    private func writeCache(account: String) {
        guard let updated = libraryUpdated else { return }
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Cache(version: 1, updated: updated, account: Self.accountKey(account), games: owned, dlc: dlc))
            .write(to: Self.cacheURL, options: .atomic)
    }

    private func loadInstalled() {
        guard let data = try? Data(contentsOf: Self.installedURL),
              let records = try? JSONDecoder().decode([String: EpicInstalledGame].self, from: data) else { return }
        // A record whose program is gone (the folder was deleted in Files) is dropped. One saved
        // with the manifest's spelling of the program takes the name on disk (as GOGLibrary).
        var repaired = false
        installed = records.compactMapValues { record in
            guard let exe = Self.onDisk(record.launchExe, folder: record.folder) else { return nil }
            var record = record
            if exe != record.launchExe { record.launchExe = exe; repaired = true }
            return record
        }
        if repaired { writeInstalled() }
    }

    /// The program as the files on this device spell it, each part matched ignoring case; nil: not there.
    private static func onDisk(_ program: String, folder: String) -> String? {
        let root = drive.appendingPathComponent(folder, isDirectory: true)
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(program).path) { return program }
        guard let parts = EpicManifest.components(program), let url = EpicPathResolver(root: root).existing(parts) else { return nil }
        return url.pathComponents.suffix(parts.count).joined(separator: "/")
    }

    private func writeInstalled() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(installed).write(to: Self.installedURL, options: .atomic)
    }

    // MARK: Account

    /// The authorization code from Epic's login page (EpicSignInView).
    func signIn(code: String) async throws {
        let session = try await api.signIn(authorizationCode: code)
        signedIn = true
        accountName = session.displayName
        accountID = session.accountID
        owned = []; dlc = []; libraryUpdated = nil
        await refreshLibrary(interactive: true)
        EpicCloud.shared.startupCheck()
    }

    /// Removes the tokens and the cached list. Installed games stay; they need a
    /// sign-in again to start online or to update.
    func signOut() {
        for app in Array(downloads.keys) { pause(app) }
        Task { await api.signOut() }
        try? FileManager.default.removeItem(at: Self.cacheURL)
        signedIn = false; accountName = nil; accountID = nil; owned = []; dlc = []; libraryUpdated = nil
    }

    private func handle(_ error: Error, context: String, report: Bool) {
        if case EpicAPIError.signedOut = error {
            signedIn = false; accountName = nil; accountID = nil
        }
        let reason = (error as? EpicAPIError)?.reason ?? (error as? URLError).map { "url-\($0.code.rawValue)" } ?? String(describing: type(of: error))
        EpicLog.event("[epic-library] \(context) failed reason=\(reason)")
        if report { self.error = error.localizedDescription }
    }

    // MARK: Library

    func refreshLibrary(interactive: Bool = true) async {
        guard Self.enabled, signedIn, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let assets = try await api.assets().filter { $0.namespace != "ue" }
            var known = Dictionary(owned.map { ($0.appName, $0) }, uniquingKeysWith: { a, _ in a })
            let knownDLC = Dictionary(dlc.map { ($0.appName, $0) }, uniquingKeysWith: { a, _ in a })
            // Catalog details for new games, games whose build changed and games cached without
            // their categories; at most eight at once.
            let wanted = assets.filter {
                (known[$0.appName] == nil || known[$0.appName]?.buildVersion != $0.buildVersion || known[$0.appName]?.categories == nil)
                    && knownDLC[$0.appName]?.buildVersion != $0.buildVersion
            }
            var details: [String: EpicCatalogItem] = [:]
            try await withThrowingTaskGroup(of: (String, EpicCatalogItem?).self) { group in
                var next = 0
                func add() {
                    guard next < wanted.count else { return }
                    let asset = wanted[next]; next += 1
                    group.addTask { [api] in (asset.appName, try? await api.catalogItem(namespace: asset.namespace, id: asset.catalogItemId)) }
                }
                for _ in 0..<8 { add() }
                while let (app, item) = try await group.next() {
                    if let item { details[app] = item }
                    add()
                }
            }
            // An item whose details did not arrive, and that is not known from before, is asked
            // for once more, one at a time: without details it is missing from the list.
            var missing = wanted.filter { details[$0.appName] == nil && known[$0.appName] == nil && knownDLC[$0.appName] == nil }
            if Self.dlcEnabled {
                for asset in missing.prefix(50) {
                    details[asset.appName] = try? await api.catalogItem(namespace: asset.namespace, id: asset.catalogItemId)
                }
                missing.removeAll { details[$0.appName] != nil }
            }
            var addOns: [EpicOwnedDLC] = []
            var games: [EpicOwnedGame] = []
            for asset in assets {
                if let item = details[asset.appName] {
                    if item.isDLC, let main = item.mainGameID, item.attributes["ThirdPartyManagedApp"] == nil {
                        addOns.append(EpicOwnedDLC(appName: asset.appName, title: item.title.isEmpty ? asset.appName : item.title,
                                                   namespace: asset.namespace, catalogItemID: asset.catalogItemId,
                                                   buildVersion: asset.buildVersion, mainGameID: main))
                    }
                    if item.isDLC || item.attributes["ThirdPartyManagedApp"] != nil || !Self.isGame(categories: item.categories) {
                        known[asset.appName] = nil; continue
                    }
                    let images = item.images
                    games.append(EpicOwnedGame(
                        appName: asset.appName, title: item.title.isEmpty ? asset.appName : item.title, namespace: asset.namespace,
                        catalogItemID: asset.catalogItemId, buildVersion: asset.buildVersion,
                        cover: images["DieselGameBoxTall"] ?? images["OfferImageTall"] ?? images["Thumbnail"],
                        wide: images["DieselGameBox"] ?? images["OfferImageWide"],
                        folderName: Self.safeName(item.attributes["FolderName"] ?? asset.appName),
                        canRunOffline: (item.attributes["CanRunOffline"] ?? "true").lowercased() == "true",
                        requiresOwnershipToken: (item.attributes["OwnershipToken"] ?? "false").lowercased() == "true",
                        additionalCommandLine: item.attributes["AdditionalCommandLine"], categories: item.categories))
                } else if var game = known[asset.appName], Self.isGame(categories: game.categories ?? []) {
                    game.buildVersion = asset.buildVersion
                    games.append(game)
                } else if var item = knownDLC[asset.appName] {
                    item.buildVersion = asset.buildVersion
                    addOns.append(item)
                }
            }
            owned = games.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            dlc = addOns.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            libraryUpdated = Date()
            if let account = await api.account() { writeCache(account: account.id); accountName = account.name }
            EpicLog.event("[epic-library] owned assets=\(assets.count) games=\(owned.count) dlc=\(dlc.count) no-details=\(missing.count)")
        } catch {
            handle(error, context: "library", report: interactive)
        }
    }

    /// Whether a catalog item with these categories belongs in the games list. Not games:
    /// mods (as Legendary) and add-ons ("addons/durable", "addons/consumable": ported from
    /// willfaust/Madeira#207, iediot), and Unreal Engine content outside the "ue"
    /// namespace: marketplace assets, plugins and sample projects ("Animation Starter
    /// Pack"), and engines and editors ("ARK ModKit (UE4)" is filed under "engines" and
    /// "applications"). An item filed under "games" always stays.
    static func isGame(categories: [String]) -> Bool {
        let roots = Set(categories.map { $0.split(separator: "/").first.map(String.init) ?? $0 })
        if roots.contains("mods") || roots.contains("addons") { return false }
        if roots.contains("games") { return true }
        return roots.isDisjoint(with: ["assets", "plugins", "projects", "engines"])
    }

    func updateAvailable(_ app: String) -> Bool {
        guard let record = installed[app], let latest = game(app)?.buildVersion, !latest.isEmpty else { return false }
        // A download that did not finish left files of another build, also when Epic went back to this one.
        return latest != record.buildVersion || !dlcPending(app).isEmpty || StoreDownloadSafe.on && hasPartialDownload(app)
    }

    // MARK: DLC

    /// The DLC with files of its own that the account owns for a game.
    func ownedDLC(_ app: String) -> [EpicOwnedDLC] {
        guard Self.dlcEnabled, let main = game(app)?.catalogItemID ?? installed[app]?.catalogItemID else { return [] }
        return dlc.filter { $0.mainGameID == main }
    }

    func setDLC(_ app: String, on: Bool) {
        if on { dlcOff.remove(app) } else { dlcOff.insert(app) }
        UserDefaults.standard.set(dlcOff.sorted(), forKey: "epicDLCOff")
    }

    /// Owned DLC an installed game does not have yet, or has in an older build.
    func dlcPending(_ app: String) -> [EpicOwnedDLC] {
        guard let record = installed[app] else { return [] }
        return ownedDLC(app).filter {
            !dlcOff.contains($0.appName) && record.dlc?[$0.appName]?.buildVersion != $0.buildVersion
                && record.dlcSkipped?[$0.appName] != $0.buildVersion
        }
    }

    /// The files (lowercased names) of a game's installed DLC, from the saved manifests.
    private func dlcFiles(_ record: EpicInstalledGame?) async -> Set<String> {
        let saved = (record?.dlc ?? [:]).map { (Self.manifestURL($0.key), $0.value.secrets ?? [:]) }
        guard !saved.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            var names = Set<String>()
            for (url, secrets) in saved {
                guard let data = try? Data(contentsOf: url), let manifest = try? EpicManifest.parse(data, secrets: secrets) else { continue }
                names.formUnion(manifest.files.map { $0.name.lowercased() })
            }
            return names
        }.value
    }

    /// Downloads the owned DLC of a game whose own files are complete into the game's folder.
    /// Epic decides ownership here as for the game: it hands out a DLC's manifest only to an
    /// account that owns it. One it refuses, or whose format Madeira cannot read, is left out
    /// (`dlcSkipped`); a pause, a connection problem or a full disk stops the download, and it
    /// goes on from there. `recheck`: the game's own files changed, so installed DLC is looked at too.
    private func installDLC(_ app: String, base: EpicManifest, repair: Bool, recheck: Bool) async throws -> Bool {
        let baseFiles = Set(base.files.map { $0.name.lowercased() })
        var changed = false
        for item in ownedDLC(app) where !dlcOff.contains(item.appName) {
            try Task.checkCancellation()
            guard let record = installed[app] else { break }
            let have = record.dlc?[item.appName]
            if !repair {
                if have?.buildVersion == item.buildVersion, !recheck { continue }
                if have == nil, record.dlcSkipped?[item.appName] == item.buildVersion { continue }
            }
            do {
                let location = try await api.manifestLocation(EpicAsset(
                    appName: item.appName, labelName: "Live", buildVersion: item.buildVersion,
                    catalogItemId: item.catalogItemID, namespace: item.namespace))
                let data = try await api.manifest(location)
                let manifest = try await Task.detached(priority: .userInitiated) { try EpicManifest.parse(data, secrets: location.secrets) }.value
                let previousURL = Self.manifestURL(item.appName), previousSecrets = have?.secrets ?? [:]
                let previous = have == nil ? nil : await Task.detached(priority: .utility) {
                    (try? Data(contentsOf: previousURL)).flatMap { try? EpicManifest.parse($0, secrets: previousSecrets) }
                }.value
                EpicLog.event("[epic-download] dlc start app=\(app) dlc=\(item.appName) files=\(manifest.files.count) chunks=\(manifest.chunks.count)")
                let result = try await downloader.install(
                    manifest: manifest, baseURLs: location.baseURLs, secrets: location.secrets,
                    folder: Self.drive.appendingPathComponent(record.folder, isDirectory: true),
                    previous: repair && !Self.downloadSafe ? nil : previous, verifyAll: repair, keep: baseFiles, journal: Self.journalURL(item.appName)) { progress in
                        Task { @MainActor in
                            EpicLibrary.shared.downloads[app]?.progress = progress
                            EpicLibrary.shared.background.progress(doneBytes: progress.doneBytes, totalBytes: progress.totalBytes)
                        }
                    }
                try? data.write(to: previousURL, options: .atomic)
                guard var updated = installed[app] else { break }
                var all = updated.dlc ?? [:]
                all[item.appName] = EpicInstalledDLC(title: item.title, buildVersion: item.buildVersion, installBytes: result.installBytes,
                                                     secrets: location.secrets.isEmpty ? nil : location.secrets)
                updated.dlc = all
                updated.dlcSkipped?[item.appName] = nil
                updated.installBytes += result.installBytes - (have?.installBytes ?? 0)
                installed[app] = updated
                writeInstalled()
                changed = true
                EpicLog.event("[epic-download] dlc done app=\(app) dlc=\(item.appName) written=\(result.filesWritten) kept=\(result.filesKept) fetched=\(result.bytesFetched)")
            } catch {
                guard !Task.isCancelled, Self.leavesOutDLC(error) else { throw error }
                guard var updated = installed[app] else { break }
                var skipped = updated.dlcSkipped ?? [:]
                skipped[item.appName] = item.buildVersion
                updated.dlcSkipped = skipped
                installed[app] = updated
                writeInstalled()
                EpicLog.event("[epic-download] dlc left out app=\(app) dlc=\(item.appName) reason=\((error as? EpicAPIError)?.reason ?? "format")")
            }
        }
        return changed
    }

    /// Whether the game goes on without a DLC after this error: Epic refused it or has no
    /// download for it, or its format cannot be read. Anything else is worth trying again.
    static func leavesOutDLC(_ error: Error) -> Bool {
        switch error {
        case EpicAPIError.signedOut: return false
        case EpicAPIError.http(let status): return (400..<500).contains(status) && status != 408 && status != 429
        case EpicAPIError.manifestHash: return false
        case EpicAPIError.epic(let code, _): return !code.contains("throttled") && !code.contains("server_error")
        case is EpicAPIError: return true
        case EpicFormatError.unsupported, EpicFormatError.missingKey, EpicFormatError.unsafePath: return true
        default: return false
        }
    }

    func hasPartialDownload(_ app: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.journalURL(app).path)
    }

    /// An installed game's update stopped while it replaced files, also after Cancel: its folder holds files of two builds.
    func updateUnfinished(_ app: String) -> Bool {
        guard Self.downloadSafe, let record = installed[app] else { return false }
        return EpicJournal.holdsTwoBuilds(at: Self.journalURL(app), installed: app + "#" + record.buildVersion)
    }

    // MARK: Downloads

    func install(_ app: String) {
        let repair = updateUnfinished(app) && EpicJournal.interruptedRepair(at: Self.journalURL(app)) == true
        enqueue(app, kind: installed[app] == nil ? .install : repair ? .repair : .update)
    }
    func repair(_ app: String) { enqueue(app, kind: .repair) }

    /// `resuming`: a download that Madeira itself paused goes on. It waits for a save sync instead of giving up.
    private func enqueue(_ app: String, kind: Download.Kind, resuming: Bool = false) {
        guard Self.enabled else { return }
        guard signedIn else { error = "Sign in to Epic Games to download games."; return }
        guard resuming && Self.downloadSafe || !EpicCloud.shared.isBusy else { error = "Wait for Epic save sync to finish, then try again."; return }
        if queue.contains(app) { return }
        // Still running, unless it was just told to stop: then it waits for its own end and goes on.
        if let current = active, current.app == app, !Self.downloadSafe || !current.task.isCancelled { return }
        if inSession { resumeAfterSession.insert(app); downloads[app] = Download(kind: kind, state: .paused); return }
        var item = downloads[app] ?? Download(kind: kind, state: .queued)
        item.state = .queued
        downloads[app] = item
        queue.append(app)
        startTimer()
        pump()
    }

    func pause(_ app: String) {
        if let index = queue.firstIndex(of: app) {
            queue.remove(at: index)
            downloads[app]?.state = .paused
        }
        if let current = active, current.app == app { current.task.cancel() }
        resumeAfterSession.remove(app)
    }

    /// Stops a download. A first install also loses its partial files; an update
    /// or a repair is only stopped.
    func cancel(_ app: String) {
        let running = active?.app == app ? active?.task : nil
        let firstInstall = installed[app] == nil
        pause(app)
        downloads[app] = nil
        if !firstInstall, Self.downloadSafe, let record = installed[app] {
            let folder = Self.drive.appendingPathComponent(record.folder, isDirectory: true)
            let journals = ([app] + ownedDLC(app).map(\.appName)).map(Self.journalURL)
            Task {
                await running?.value
                guard downloads[app] == nil, active?.app != app else { return }
                for journal in journals { EpicDownloader.discardParts(journal: journal, folder: folder) }
            }
        }
        guard firstInstall, let game = game(app) else { return }
        let folder = Self.drive.appendingPathComponent(Self.installRoot).appendingPathComponent(game.folderName)
        Task {
            await running?.value
            let keep = FileManager.default.fileExists(atPath: Self.keepURL(app).path)
            if !keep { try? FileManager.default.removeItem(at: folder) } else if Self.downloadSafe {
                EpicDownloader.discardParts(journal: Self.journalURL(app), folder: folder)
            }
            try? FileManager.default.removeItem(at: Self.journalURL(app))
            try? FileManager.default.removeItem(at: Self.keepURL(app))
            EpicLog.event("[epic-download] cancelled app=\(app) partial-files-removed=\(keep ? 0 : 1)")
        }
    }

    /// Deletes the game's files and its library entry (its per-game settings).
    func uninstall(_ app: String) {
        guard let record = installed[app], !inSession, !EpicCloud.shared.isBusy else { return }
        pause(app); downloads[app] = nil
        installed[app] = nil
        writeInstalled()
        LibraryModel.shared.removeEpic(appName: app)
        let folder = Self.drive.appendingPathComponent(record.folder, isDirectory: true)
        let apps = [app] + (record.dlc ?? [:]).keys
        let records = apps.map(Self.manifestURL) + apps.map(Self.journalURL)
        removals[app] = Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: folder)
            for url in records { try? FileManager.default.removeItem(at: url) }
        }
        EpicCloud.shared.forget(app)   // (epic-saves-gone)
        EpicLog.event("[epic-download] uninstalled app=\(app)")
    }

    private func pump() {
        guard active == nil, !inSession, !queue.isEmpty, !(Self.downloadSafe && EpicCloud.shared.isBusy) else { return }
        let app = queue.removeFirst()
        downloads[app]?.state = .active
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(app)
        }
        active = (app, task)
        background.downloadStarted(appID: 0, name: game(app)?.title ?? installed[app]?.title ?? "Epic game")
    }

    private func run(_ app: String) async {
        let kind = downloads[app]?.kind ?? .install
        var outcome = SteamDownloadBackground.Outcome.paused
        downloader.safe = Self.downloadSafe
        if let removal = removals.removeValue(forKey: app) { await removal.value }
        do {
            guard let game = game(app) ?? installed[app].map({ record in
                EpicOwnedGame(appName: record.appName, title: record.title, namespace: record.namespace, catalogItemID: record.catalogItemID,
                              buildVersion: record.buildVersion, folderName: URL(fileURLWithPath: record.folder).lastPathComponent,
                              canRunOffline: record.canRunOffline, requiresOwnershipToken: record.requiresOwnershipToken,
                              additionalCommandLine: record.additionalCommandLine)
            }) else { throw EpicAPIError.invalid("unknown-game") }
            let asset = EpicAsset(appName: game.appName, labelName: "Live", buildVersion: game.buildVersion,
                                  catalogItemId: game.catalogItemID, namespace: game.namespace)
            let location = try await api.manifestLocation(asset)
            let data = try await api.manifest(location)
            let manifest = try await Task.detached(priority: .userInitiated) { try EpicManifest.parse(data, secrets: location.secrets) }.value
            let launch = manifest.launchExe.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !launch.isEmpty, EpicManifest.components(launch) != nil else {
                throw EpicFormatError.unsupported("no start program in the manifest")
            }
            let record = installed[app]
            let folder = record?.folder ?? (Self.installRoot + "/" + game.folderName)
            let target = Self.drive.appendingPathComponent(folder, isDirectory: true)
            if StoreDownloadSafe.on, record == nil, !hasPartialDownload(app), !((try? FileManager.default.contentsOfDirectory(atPath: target.path)) ?? []).isEmpty {
                try FileManager.default.createDirectory(at: Self.keepURL(app).deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: Self.keepURL(app))
            }
            // The installed build's file list, so an update keeps unchanged files without reading them.
            let previousData = try? Data(contentsOf: Self.manifestURL(app))
            let previousSecrets = record?.secrets ?? [:]
            let previous = await Task.detached(priority: .utility) { previousData.flatMap { try? EpicManifest.parse($0, secrets: previousSecrets) } }.value
            EpicLog.event("[epic-download] start app=\(app) kind=\(kind.rawValue) files=\(manifest.files.count) chunks=\(manifest.chunks.count) level=\(manifest.featureLevel)")
            let dlcNames = await dlcFiles(record)
            let result = try await downloader.install(
                manifest: manifest, baseURLs: location.baseURLs, secrets: location.secrets,
                folder: Self.drive.appendingPathComponent(folder, isDirectory: true),
                previous: kind == .repair && !Self.downloadSafe ? nil : previous, verifyAll: kind == .repair, keep: dlcNames, journal: Self.journalURL(app)) { progress in
                    Task { @MainActor in
                        EpicLibrary.shared.downloads[app]?.progress = progress
                        EpicLibrary.shared.background.progress(doneBytes: progress.doneBytes, totalBytes: progress.totalBytes)
                    }
                }
            try? FileManager.default.createDirectory(at: Self.manifestURL(app).deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.manifestURL(app), options: .atomic)
            var finished = EpicInstalledGame(
                appName: app, title: game.title, namespace: game.namespace, catalogItemID: game.catalogItemID, folder: folder,
                buildVersion: manifest.buildVersion.isEmpty ? location.buildVersion : manifest.buildVersion,
                launchExe: Self.onDisk(launch, folder: folder) ?? launch, launchCommand: manifest.launchCommand, installBytes: result.installBytes,
                canRunOffline: game.canRunOffline, requiresOwnershipToken: game.requiresOwnershipToken,
                additionalCommandLine: game.additionalCommandLine, secrets: location.secrets.isEmpty ? nil : location.secrets)
            finished.dlc = record?.dlc
            finished.dlcSkipped = kind == .repair ? nil : record?.dlcSkipped
            finished.installBytes += (record?.dlc ?? [:]).values.reduce(0) { $0 + $1.installBytes }
            installed[app] = finished
            writeInstalled()
            // Epic served a newer build than the list read earlier names: that is no update to offer.
            if Self.downloadSafe, let at = owned.firstIndex(where: { $0.appName == app }), owned[at].buildVersion != finished.buildVersion {
                owned[at].buildVersion = finished.buildVersion
                if let accountID { writeCache(account: accountID) }
            }
            try? FileManager.default.removeItem(at: Self.keepURL(app))
            // The game is complete and in the library before its DLC downloads.
            if !ownedDLC(app).isEmpty {
                await LibraryModel.shared.upsertEpic(finished, cover: game.cover)
                if try await installDLC(app, base: manifest, repair: kind == .repair, recheck: result.filesWritten > 0),
                   let record = installed[app] { finished = record }
            }
            queue.removeAll { $0 == app }
            downloads[app] = nil
            outcome = .completed
            await LibraryModel.shared.upsertEpic(finished, cover: game.cover)
            EpicLog.event("[epic-download] done app=\(app) written=\(result.filesWritten) kept=\(result.filesKept) fetched=\(result.bytesFetched)")
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                // Resumed while it was stopping: it is in the queue again and stays "waiting".
                if downloads[app] != nil, !queue.contains(app) { downloads[app]?.state = .paused }
                EpicLog.event("[epic-download] paused app=\(app)")
            } else {
                downloads[app]?.state = .failed(error.localizedDescription)
                outcome = .failed(error.localizedDescription)
                handle(error, context: "download app=\(app)", report: false)
            }
        }
        active = nil
        background.downloadEnded(appID: 0, name: game(app)?.title ?? installed[app]?.title ?? "Epic game",
                                 outcome: outcome, queueEmpty: queue.isEmpty)
        pump()
    }

    // MARK: Sessions and the background

    /// A game session is starting or ended: downloads pause for it (memory, I/O
    /// and CPU belong to the game) and continue afterwards. Idempotent.
    func sessionChanged(active running: Bool) {
        guard running != inSession else { return }
        inSession = running
        if running {
            if let current = active, wantsResume(current.app, current.task) { resumeAfterSession.insert(current.app); current.task.cancel() }
            for app in queue { resumeAfterSession.insert(app); downloads[app]?.state = .paused }
            queue.removeAll()
            if !resumeAfterSession.isEmpty { EpicLog.event("[epic-download] paused for a game session count=\(resumeAfterSession.count)") }
        } else {
            let resume = resumeAfterSession.sorted()
            resumeAfterSession.removeAll()
            for app in resume { enqueue(app, kind: downloads[app]?.kind ?? .install, resuming: true) }
        }
    }

    /// Not a download the player paused or cancelled that is still coming to its end.
    private func wantsResume(_ app: String, _ task: Task<Void, Never>) -> Bool {
        !Self.downloadSafe || downloads[app] != nil && !task.isCancelled
    }

    var sessionRunning: Bool {
        LibraryModel.shared.current != nil || wine_process_is_running() != 0 || wineserver_is_running() != 0
    }

    func reconcileSession() { sessionChanged(active: sessionRunning) }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reconcileSession()
                self.pump()   // one that waited for a save sync
                if !self.hasActiveDownload, self.resumeAfterSession.isEmpty { self.timer?.invalidate(); self.timer = nil }
            }
        }
    }

    /// iOS ended Madeira's background time (the grace period before iOS 26, or the
    /// continued-processing task): downloads pause cleanly (finished files are
    /// journaled) and continue when Madeira is active.
    private func pauseForBackground() {
        if let current = active, wantsResume(current.app, current.task) { resumeAfterBackground.insert(current.app); current.task.cancel() }
        for app in queue { resumeAfterBackground.insert(app); downloads[app]?.state = .paused }
        queue.removeAll()
        EpicLog.event("[epic-download] paused for the background count=\(resumeAfterBackground.count)")
    }

    private func resumeFromBackground() {
        let apps = resumeAfterBackground.sorted()
        resumeAfterBackground.removeAll()
        for app in apps { enqueue(app, kind: downloads[app]?.kind ?? .install, resuming: true) }
    }

    // MARK: Launch

    /// The arguments Epic's launcher gives a game: a fresh one-use sign-in code for
    /// the account, the app and the account's name and id. Without a connection,
    /// a game Epic marks as playable offline starts without the code.
    func launchArguments(appName app: String) async throws -> String {
        try await launchArgumentList(appName: app, quote: true).joined(separator: " ")
    }

    /// The same arguments, one per element. `quote` keeps the Windows command-line quoting
    /// launchArguments has always used; the Wine Linux route passes plain argv elements.
    func launchArgumentList(appName app: String, quote: Bool = false) async throws -> [String] {
        guard let record = installed[app] else { throw EpicAPIError.invalid("not-installed") }
        var code = ""
        var ownershipFile: String?
        do {
            code = try await api.exchangeCode()
            if record.requiresOwnershipToken {
                let token = try await api.ownershipToken(namespace: record.namespace, catalogItemID: record.catalogItemID)
                let name = "epic-\(Self.safeName(record.namespace + record.catalogItemID)).ovt"
                let url = Self.drive.appendingPathComponent("madeira-games", isDirectory: true).appendingPathComponent(name)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try token.write(to: url, options: .atomic)
                ownershipFile = "C:\\madeira-games\\" + name
            }
        } catch let error as URLError where record.canRunOffline {
            EpicLog.event("[epic-launch] app=\(app) offline reason=url-\(error.code.rawValue)")
        } catch EpicAPIError.http(let status) where status >= 500 && record.canRunOffline && SteamSignIn.flag("MADEIRA_EPIC_OFFLINE_5XX", default: true) {
            // (epic-offline-5xx) Epic's servers are down: as without a connection. Off: `env.MADEIRA_EPIC_OFFLINE_5XX = 0`.
            EpicLog.event("[epic-launch] app=\(app) offline reason=http-\(status)")
        } catch EpicAPIError.signedOut {
            signedIn = false; accountName = nil; accountID = nil
            throw EpicAPIError.signedOut
        }
        let account = await api.account()
        func quoted(_ s: String) -> String { quote && s.contains(" ") ? "\"\(s)\"" : s }
        let name = (account?.name ?? "").replacingOccurrences(of: "\"", with: "")
        var args: [String] = []
        func split(_ line: String) -> [String] { quote ? [line] : line.split(separator: " ").map(String.init) }
        if !record.launchCommand.isEmpty { args += split(record.launchCommand) }
        if let extra = record.additionalCommandLine, !extra.isEmpty { args += split(extra) }
        args += ["-AUTH_LOGIN=unused", "-AUTH_PASSWORD=\(code)", "-AUTH_TYPE=exchangecode", "-epicapp=\(app)", "-epicenv=Prod"]
        if let ownershipFile { args.append(quoted("-epicovt=\(ownershipFile)")) }
        args += ["-EpicPortal", quoted("-epicusername=\(name)"), "-epicuserid=\(account?.id ?? "")", "-epiclocale=en",
                 "-epicsandboxid=\(record.namespace)"]
        EpicLog.event("[epic-launch] app=\(app) online=\(code.isEmpty ? 0 : 1) ovt=\(ownershipFile == nil ? 0 : 1)")
        return args
    }
}
