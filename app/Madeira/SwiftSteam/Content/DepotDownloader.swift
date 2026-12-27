// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Jfishin, 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Derived from Jfishin's Madeira Steam client, used in Madeira with the
// author's permission (see docs/STEAM_SIGNIN.md, "Provenance"). Substantially
// rewritten by 125hz for the owned library and downloads (docs/STEAM_LIBRARY.md).

import Foundation
import zlib
import CommonCrypto
#if canImport(UIKit)
import UIKit
#endif

/// Progress for one application install, across all of its depots.
struct SteamDownloadProgress: Equatable, Sendable {
    enum Phase: String, Sendable { case preparing, checking, downloading, finishing }
    var phase: Phase = .preparing
    /// While preparing: what is being done, for the caption.
    var step: Step = .start
    enum Step: Sendable { case start, fileList, files }
    /// Compressed bytes to fetch for the whole install (all selected depots).
    var totalBytes: UInt64 = 0
    /// Compressed bytes already on disk, including chunks resumed from a
    /// previous attempt.
    var doneBytes: UInt64 = 0
    /// Part of `doneBytes` that was already on disk and checked by its SHA-1
    /// (a repair, an update, or a game moved between drives): not downloaded.
    var reusedBytes: UInt64 = 0
    /// While checking: bytes of files already on disk read so far, of all.
    var checkDone: UInt64 = 0
    var checkTotal: UInt64 = 0
    var bytesPerSecond: Double = 0
    /// Where chunks come from: the PC on this network (its host name) while
    /// it serves this download, nil for Steam's content servers only.
    var pcName: String?
    /// The PC stopped answering; the rest comes from Steam's servers.
    var pcDropped = false
    /// Why no PC on this network serves this download, when that is on (steam-lan-reason).
    var pcMiss: String?
    /// Bytes the PC has sent so far in this run.
    var pcBytes: UInt64 = 0

    var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
}

/// Orchestrates downloading an owned application's Windows depots from the
/// Steam content network into a Steam library folder.
///
/// Follows Steam's content protocol: the account's depot key and the
/// manifest request code come from the CM connection, which issues them only
/// to an account that owns the depot; manifests and chunks come from content
/// servers over HTTPS. Nothing here alters the downloaded files.
///
/// Behaviour:
/// - All manifests are fetched first, so progress covers the whole install.
/// - Completed chunks are journaled per depot manifest; a cancelled, failed or
///   interrupted install resumes without re-fetching them.
/// - Files are sized to their manifest length, so an update that shrinks a
///   file cannot leave stale trailing bytes.
/// - Chunk writes happen on the download tasks with pwrite, never on the
///   main actor; a dedicated URLSession keeps chunks out of the URL cache.
/// - Manifest paths are validated to stay inside the install folder, and
///   directory names are folded case-insensitively (Windows semantics on a
///   case-sensitive iOS volume).
/// - Each chunk retries on other content servers before the install fails.
@MainActor
final class DepotDownloader {
    private let session: SteamCMSession
    private var depotKeys: [UInt32: Data] = [:]
    /// (steam-library-complete) The account `depotKeys` came to: another account asks Steam itself, so a depot it does
    /// not own is left out instead of failing at its manifest. Set by the owner from its switch.
    private var keyAccount: UInt64 = 0
    var renewsDepotKeys = true
    /// "depot|host" -> "?auth=…" fragment and when to ask again. The
    /// downloader lives for the app run: a token is reused only until Steam's
    /// expiry, and a failed request only briefly, so Try again asks afresh.
    private var cdnAuthTokens: [String: (fragment: String, until: Date)] = [:]
    private let maxConcurrentChunks = 8
    private let attemptsPerChunk = 5
    private let hostPoolSize = 6
    /// Whether a content server leaves the chunk rotation only after repeated
    /// failures (ContentHostHealth). Set by the owner from its switch.
    var rotatesContentServers = true
    /// (steam-net-drop) A chunk waits up to two minutes for a lost network to return instead of
    /// failing the download after four seconds. Set by the owner from its switch.
    var waitsForNetwork = true
    /// (steam-shared-depot-retry) A shared depot Steam refuses under its owner app is asked for as the
    /// game being installed. Set by the owner from its switch.
    var retriesSharedDepots = true
    /// (steam-shared-depot-skip) A tiny shared depot Steam refuses both ways is left out, and the game
    /// installs without it. Set by the owner from its switch.
    var skipsRefusedSharedDepots = true
    /// The largest shared depot that may be left out. Bigger ones can be content the game needs.
    nonisolated static let skippableSharedBytes: UInt64 = 1 << 20
    /// (steam-licensed-language) A game whose files in the chosen language Steam refuses is taken in a
    /// language the account's license includes. Set by the owner from its switch.
    var takesLicensedLanguage = true
    private var offlineWaits: Int { waitsForNetwork ? 60 : 0 }

    private nonisolated static let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }()

    /// Replaces the content server directory (host tests only): the servers
    /// to fetch from, as `https://host` or `http://host:port` URLs.
    var contentHosts: ((_ appID: UInt32) async throws -> [String])?

    init(session: SteamCMSession) {
        self.session = session
    }

    // MARK: - Public API

    /// (steam-licensed-language) The app to install. Some copies are sold for certain languages only:
    /// Steam then refuses every language part of the others, and Black Ops II installed
    /// without any language files and stopped at its first screen. When Steam has refused
    /// all of the chosen language's own parts and the license lists none of them, the game's language
    /// becomes one whose parts the license does list, and `fetch` reads the app again
    /// for it. In every other case the app comes back unchanged. Nothing is
    /// asked for that the license does not include.
    func licensedLanguage(_ app: SteamAppInfo, ownedDepots: () async -> Set<UInt32>?,
                          fetch: () async throws -> SteamAppInfo?) async throws -> SteamAppInfo {
        guard takesLicensedLanguage else { return app }
        let parts = app.installDepots().filter { !$0.language.isEmpty && $0.dlcAppID == nil }
        guard !parts.isEmpty else { return app }
        for part in parts {
            try Task.checkCancellation()
            do {
                // One key is enough to go on as chosen; the install finds it cached.
                _ = try await dlcAwareDepotKey(part, app: app)
                return app
            } catch SteamError.depotKeyNotFound(_) {}
        }
        guard let owned = await ownedDepots(), owned.isDisjoint(with: parts.map(\.depotID)) else { return app }
        let refused = app.depotLanguage
        guard let language = app.licensedLanguages(owned).first else {
            SteamLog.event("[steam-language] app=\(app.appID) refused=\(refused) licensed=none")
            return app
        }
        SteamLog.event("[steam-language] app=\(app.appID) refused=\(refused) licensed=\(language)")
        SteamLanguage.chooseForGame(app.appID, language)
        SteamLanguage.noteRefused(app.appID, refused)
        return try await fetch() ?? app
    }

    /// Download an app into `steamApps/common/<installdir>` and write its
    /// appmanifest. Returns the install folder. Throws CancellationError when
    /// the calling task is cancelled; completed chunks stay journaled.
    func install(_ app: SteamAppInfo, steamApps: URL,
                 ownedDepots: @escaping () async -> Set<UInt32>? = { nil },
                 progress report: @escaping (SteamDownloadProgress) -> Void) async throws -> URL {
        // DLC depots come along when the account's licenses include them.
        var ownedDLC: Set<UInt32> = []
        if app.depots.contains(where: { $0.dlcAppID != nil }) { ownedDLC = await ownedDepots() ?? [] }
        let depots = app.installDepots(ownedDLC: ownedDLC)
        guard !depots.isEmpty else { throw SteamError.depotNotFound(app.appID) }
        // Before the key requests, so a refused depot still has its selection logged.
        SteamLog.event("[steam-depot] selection app=\(app.appID) build=\(app.branchBuildID) branch=\(app.branch) language=\(app.depotLanguage)/\(app.gameLanguage) \(app.depotSelectionSummary(ownedDLC: ownedDLC))")

        let folderName = SteamInstallFiles.safeFolderName(app.installDir.isEmpty ? "app_\(app.appID)" : app.installDir)
        let installURL = steamApps.appendingPathComponent("common", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        let journalDir = steamApps.appendingPathComponent("downloading", isDirectory: true)
            .appendingPathComponent("\(app.appID)", isDirectory: true)
        try FileManager.default.createDirectory(at: installURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)

        var state = SteamDownloadProgress()
        report(state)

        depotCache = steamApps.appendingPathComponent("depotcache", isDirectory: true)
        let hosts: [String]
        if let provider = contentHosts { hosts = try await provider(app.appID) } else { hosts = try await contentServers(appID: app.appID) }
        guard !hosts.isEmpty else { throw SteamError.chunkDownloadFailed("No content servers are available.") }

        // 1. Keys, manifests and per-host authorization for every depot.
        state.step = .fileList
        report(state)
        let prepStarted = Date()
        manifestStats = ManifestStats()
        let health = ContentHostHealth(rotates: rotatesContentServers)
        let pool = Array(hosts.prefix(hostPoolSize))
        var plans: [DepotPlan] = []
        var licenseSkipped: [UInt32] = []
        // The file lists of the installed build, for the files an update drops.
        let recorded = SteamInstallFiles.removesDropped ? SteamInstallFiles.manifests(appID: Int(app.appID), steamApps: steamApps) : [:]
        var previous: [DepotManifest] = []
        // The logged-on account, for the install record. Read while the session
        // is connected: it idles out during a long download.
        var accountID: UInt64 = 0
        for depot in depots {
            try Task.checkCancellation()
            guard let gid = depot.manifestID(app.branch) else { continue }
            let key: Data
            do {
                key = try await dlcAwareDepotKey(depot, app: app)
            } catch SteamError.depotKeyNotFound(let refused) where depot.dlcAppID != nil {
                // Owned DLC Steam still refuses a key for is left out; the game installs without it.
                licenseSkipped.append(refused)
                continue
            } catch SteamError.depotKeyNotFound(let refused) {
                // A depot Steam refuses AND the account's licenses do not
                // include is content this account does not own (another
                // edition, extra content): it is left out. Any other refusal
                // still fails.
                if let owned = await ownedDepots(), !owned.isEmpty, !owned.contains(refused) {
                    licenseSkipped.append(refused)
                    continue
                }
                throw SteamError.depotKeyNotFound(refused)
            }
            if session.steamID != 0 { accountID = session.steamID }
            // A depot from a DLC's own product info is the DLC's content (addDepotsInDLC).
            var contentAppID = depot.ownerApp ?? (!app.freeToDownload ? (depot.fromApp ?? app.appID) : app.appID)
            let oldGID = recorded[depot.depotID]
            if let oldGID, oldGID != gid, let old = await cachedManifest(depotID: depot.depotID, manifestGID: oldGID, key: key) {
                previous.append(old)
            }
            // A beta's own manifest is requested under its branch name.
            let manifest: DepotManifest
            do {
                manifest = try await fetchManifest(depotID: depot.depotID, appID: contentAppID, manifestGID: gid, key: key, hosts: hosts,
                                                   branch: depot.hasOwnManifest(app.branch) ? app.branch : nil, keep: oldGID)
            } catch SteamError.contentRefused(let status) where contentAppID != app.appID && contentAppID == depot.fromApp && retriesSharedDepots {
                // Steam can refuse a shared depot asked for as its owner app and give
                // it asked for as the game: 2K's games share depot 1523211 of app
                // 1523210, and without it the whole game failed to download.
                SteamLog.event("[steam-depot] shared depot refused app=\(app.appID) depot=\(depot.depotID) owner=\(contentAppID) status=\(status) retry=as-game")
                contentAppID = app.appID
                // The kept authorizations of this depot were asked for as the owner app.
                cdnAuthTokens = cdnAuthTokens.filter { !$0.key.hasPrefix("\(depot.depotID)|") }
                do {
                    manifest = try await fetchManifest(depotID: depot.depotID, appID: contentAppID, manifestGID: gid, key: key, hosts: hosts,
                                                       branch: depot.hasOwnManifest(app.branch) ? app.branch : nil, keep: oldGID)
                } catch SteamError.contentRefused(let again) {
                    // Refused as the owner app and as the game. 2K's shared depot is 80 bytes: one that
                    // small must not cost the player the whole game. Nor must one Steam names no size
                    // for (size=0 in the log). One known to be larger still fails the install.
                    let size = depot.publicSizeBytes
                    let skip = skipsRefusedSharedDepots && size <= Self.skippableSharedBytes
                    SteamLog.event("[steam-depot] shared depot refused app=\(app.appID) depot=\(depot.depotID) owner=\(app.appID) status=\(again) size=\(size) retry=none skipped=\(skip ? 1 : 0)")
                    guard skip else { throw SteamError.contentRefused(again) }
                    continue
                }
                SteamLog.event("[steam-depot] shared depot given app=\(app.appID) depot=\(depot.depotID)")
            }
            let auth = await cdnAuthFragments(depotID: depot.depotID, appID: contentAppID, hosts: pool)
            plans.append(DepotPlan(depotID: depot.depotID, manifestGID: gid, key: key, manifest: manifest,
                                   hosts: pool, auth: auth,
                                   declaredSize: depot.publicSizeBytes, health: health, installURL: installURL))
        }
        // Redistributables the game names (Steamworks Common Redistributables):
        // into the owner's own folder, as Valve's client installs them. Optional:
        // a depot that cannot be planned is logged and left out.
        var redistDepots: [SteamAppInfo.DepotInfo] = []
        for depot in app.redistDepots() {
            try Task.checkCancellation()
            guard let gid = depot.publicManifestID, let ownerID = depot.fromApp,
                  let owner = app.sharedOwners[ownerID] else { continue }
            let ownerFolder = SteamInstallFiles.safeFolderName(owner.installDir)
            guard !ownerFolder.isEmpty else { continue }
            let ownerURL = steamApps.appendingPathComponent("common", isDirectory: true)
                .appendingPathComponent(ownerFolder, isDirectory: true)
            do {
                let key: Data
                do { key = try await depotKey(depotID: depot.depotID, appID: ownerID) }
                catch SteamError.depotKeyNotFound(_) { key = try await depotKey(depotID: depot.depotID, appID: app.appID) }
                let manifest = try await fetchManifest(depotID: depot.depotID, appID: ownerID,
                                                       manifestGID: gid, key: key, hosts: hosts)
                let auth = await cdnAuthFragments(depotID: depot.depotID, appID: ownerID, hosts: pool)
                try FileManager.default.createDirectory(at: ownerURL, withIntermediateDirectories: true)
                plans.append(DepotPlan(depotID: depot.depotID, manifestGID: gid, key: key, manifest: manifest,
                                       hosts: pool, auth: auth,
                                       declaredSize: depot.publicSizeBytes, health: health, installURL: ownerURL))
                redistDepots.append(depot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                SteamLog.event("[steam-redist] skipped app=\(app.appID) depot=\(depot.depotID) owner=\(ownerID) reason=\(type(of: error))")
            }
        }
        if !redistDepots.isEmpty {
            SteamLog.event("[steam-redist] install app=\(app.appID) depots=\(redistDepots.map { String($0.depotID) }.joined(separator: ","))")
        }
        let dlcDepots = Set(depots.filter { $0.dlcAppID != nil }.map(\.depotID))
        if !app.dlcOff.isEmpty || !dlcDepots.isEmpty {
            SteamLog.event("[steam-dlc] install app=\(app.appID) off=\(app.dlcOff.count) dlc-depots=\(plans.filter { dlcDepots.contains($0.depotID) }.count)")
        }
        if !licenseSkipped.isEmpty {
            SteamLog.event("[steam-depot] license app=\(app.appID) skipped=\(licenseSkipped.map(String.init).joined(separator: ",")) kept=\(plans.map { String($0.depotID) }.joined(separator: ","))")
        }
        guard plans.contains(where: { $0.installURL == installURL }) else {
            if let refused = licenseSkipped.first { throw SteamError.depotKeyNotFound(refused) }
            throw SteamError.depotNotFound(app.appID)
        }

        // 2. Prepare files and load journals off the main actor.
        state.step = .files
        report(state)
        let filesStarted = Date()
        let prepared = try await Task.detached(priority: .userInitiated) {
            try Self.prepare(plans: plans, journalDir: journalDir)
        }.value
        // Where the wait before a check or download goes (a repair of a large
        // game spent 20 s here with no sign on screen).
        let stats = manifestStats
        func ms(_ seconds: TimeInterval) -> Int { Int(seconds * 1000) }
        SteamLog.event("[steam-depot] prepared app=\(app.appID) depots=\(plans.count) total-ms=\(ms(Date().timeIntervalSince(prepStarted))) "
            + "manifests-ms=\(ms(stats.fetchSeconds)) manifest-cached=\(stats.cached)/\(stats.cached + stats.fetched) manifest-kb=\(stats.bytes >> 10) "
            + "parse-ms=\(ms(stats.parseSeconds)) files-ms=\(ms(Date().timeIntervalSince(filesStarted))) files=\(prepared.fileCount)")
        state.totalBytes = prepared.totalBytes
        state.doneBytes = prepared.doneBytes
        state.phase = .downloading
        report(state)
        SteamLog.event("[steam-depot] install begin app=\(app.appID) depots=\(plans.count) files=\(prepared.fileCount) resume=\(prepared.doneBytes > 0 ? 1 : 0)")

        let remaining = prepared.remainingUncompressed
        if remaining > 0 {
            // Unknown free space does not block the download.
            if let free = installURL.freeSpace, case let available = UInt64(free) {
                if available < remaining { throw SteamError.insufficientDiskSpace(needed: remaining, available: available) }
                let headroom = available - remaining
                if headroom < 1_073_741_824 {
                    let freeMB = headroom / (1024 * 1024)
                    SteamLog.event("[steam-depot] low disk space warning: \(freeMB) MB free after install")
                }
            }
        }

        try await Self.resizeFiles(prepared)

        // 3a. Files already on disk (a repair, an update, a moved game): each is
        // read once, front to back in large blocks, a few files at a time, and
        // only the chunks that do not match are downloaded below.
        var work = prepared.pending
        try await checkExisting(plans: plans, prepared: prepared, work: &work, state: &state, report: report)

        // 3. Chunks: from a PC on this network first when one answers
        // (SteamLANPeer), from the content servers for the rest. Speed counts
        // only what is fetched from here on: bytes resumed or kept by the
        // check are already in doneBytes.
        // Nothing left to fetch (a repair that found every chunk): no PC is asked.
        let installedBuild = Self.installedBuild(appID: app.appID, steamApps: steamApps)
        let peer: SteamPeerChunkSource?
        if work.allSatisfy(\.isEmpty) {
            peer = nil
        } else {
            lanMiss = nil
            peer = await lanPeerSource(appID: app.appID, currentBuild: installedBuild == app.buildID ? 0 : installedBuild,
                                       depots: Set(plans.map(\.depotID)))
        }
        let peerStarted = Date()
        state.pcName = peer?.name
        state.pcMiss = peer == nil && explainsLAN ? lanMiss?.text : nil
        if let text = state.pcMiss { SteamLog.event("[steam-lan] shown: \(text)") }
        defer {
            if let peer {
                peer.close()
                let seconds = max(Date().timeIntervalSince(peerStarted), 0.001)
                SteamLog.event("[steam-lan] done app=\(app.appID) chunks=\(peer.chunks) bytes=\(peer.bytes) seconds=\(Int(seconds)) mbit/s=\(Int(Double(peer.bytes) * 8 / seconds / 1_000_000)) failures=\(peer.failures) used=\(peer.usable ? 1 : 0)")
            }
        }
        let started = Date()
        let resumedBytes = state.doneBytes
        var lastReport = Date.distantPast
        // One [steam-depot] speed line every 10 s, with whether Madeira was in
        // the background, so a log shows a background slowdown.
        var speedMark = (time: Date(), bytes: state.doneBytes)
        for (index, plan) in plans.enumerated() {
            let journal = try JournalWriter(url: prepared.journals[index])
            defer { journal.close() }
            let work = work[index]
            let paths = prepared.paths[index]
            // A PC answers many requests on one connection at once.
            let maximum = peer?.usable == true ? 16 : maxConcurrentChunks, attempts = attemptsPerChunk, waits = offlineWaits
            try await withThrowingTaskGroup(of: (UInt64, UInt64, Bool).self) { group in
                var next = 0
                func enqueue() {
                    guard next < work.count else { return }
                    let item = work[next]; next += 1
                    let chunk = plan.manifest.files[item.file].chunks[item.chunk]
                    let path = paths[item.file]
                    group.addTask(priority: .userInitiated) {
                        try await Self.fetchChunk(chunk, plan: plan, peer: peer, path: path, attempts: attempts, seed: item.file &+ item.chunk, offlineWaits: waits)
                        return (item.key, UInt64(chunk.compressedSize), false)
                    }
                }
                for _ in 0..<min(maximum, work.count) { enqueue() }
                for try await (key, bytes, reused) in group {
                    journal.append(key)
                    state.doneBytes += bytes
                    if reused { state.reusedBytes += bytes }
                    let now = Date()
                    if now.timeIntervalSince(lastReport) >= 0.25 {
                        lastReport = now
                        let elapsed = now.timeIntervalSince(started)
                        if elapsed > 1 { state.bytesPerSecond = Double(state.doneBytes &- resumedBytes) / elapsed }
                        if let peer {
                            state.pcBytes = peer.bytes
                            state.pcDropped = !peer.usable
                        }
                        report(state)
                    }
                    if now.timeIntervalSince(speedMark.time) >= 10 {
                        let window = now.timeIntervalSince(speedMark.time)
                        let kbPerS = Int(Double(state.doneBytes &- speedMark.bytes) / window / 1024)
                        speedMark = (now, state.doneBytes)
                        SteamLog.event("[steam-depot] speed app=\(app.appID) kb-per-s=\(kbPerS) background=\(Self.inBackground ? 1 : 0) done-mb=\(state.doneBytes >> 20)")
                    }
                    enqueue()
                }
            }
        }

        if state.reusedBytes > 0 {
            SteamLog.event("[steam-depot] checked app=\(app.appID) reused-bytes=\(state.reusedBytes) fetched-bytes=\(state.doneBytes &- resumedBytes)")
        }

        // Files of the installed build that the new one no longer has.
        if !previous.isEmpty {
            let old = previous
            let dropped = await Task.detached(priority: .userInitiated) {
                Self.removeDropped(old, plans: plans, paths: prepared.paths, folder: installURL)
            }.value
            SteamLog.event("[steam-depot] update app=\(app.appID) dropped-files=\(dropped)")
        }

        // 4. Install record. Sizes come from the manifests; no tree walk.
        state.phase = .finishing
        report(state)
        // A DLC depot's record entry names its DLC app, as Valve's client writes it.
        var dlcApps: [UInt32: Int] = [:]
        for depot in depots { if let dlc = depot.dlcAppID { dlcApps[depot.depotID] = Int(dlc) } }
        let installed = plans.map { plan in
            AppManifestWriter.InstalledDepot(depotID: Int(plan.depotID), manifestGID: plan.manifestGID,
                                             size: Int64(plan.manifest.totalUncompressedSize), dlcAppID: dlcApps[plan.depotID])
        }
        // Depots taken from another app are that app's content. Valve's client
        // refuses a launch until the owner app has its own record, so both
        // records are written the way the client writes them.
        var owners: [UInt32: UInt32] = [:]
        for depot in depots + redistDepots { if let from = depot.fromApp, from != app.appID { owners[depot.depotID] = from } }
        let own = installed.filter { owners[UInt32($0.depotID)] == nil }
        let shared = installed.filter { owners[UInt32($0.depotID)] != nil }
        // Files Valve's client must customize per user before they run, as
        // Windows-style install-relative paths for the record's CheckGuid block.
        let custom = plans.flatMap { plan in
            plan.manifest.files.filter { $0.flags & DepotManifest.customExecutableFlag != 0 && !$0.isDirectory }
                .map { $0.filename.replacingOccurrences(of: "/", with: "\\") }
        }
        if !custom.isEmpty { SteamLog.event("[steam-record] custom-executables app=\(app.appID) custom=\(custom.count)") }
        try AppManifestWriter.writeManifest(
            appID: app.appID, name: app.name, installDir: folderName, buildID: app.branchBuildID,
            steamID: accountID, sizeOnDisk: prepared.totalUncompressed,
            steamAppsPath: steamApps.path, installedDepots: own,
            sharedDepots: shared.map { ($0.depotID, Int(owners[UInt32($0.depotID)]!)) },
            customExecutables: custom, language: app.gameLanguage, betaKey: app.branch)
        if !shared.isEmpty {
            var written = 0, skipped = 0, kept = 0
            let toOwner = Set(redistDepots.map { Int($0.depotID) })
            for ownerID in Set(owners.values).sorted() {
                let depots = shared.filter { owners[UInt32($0.depotID)] == ownerID }
                guard !depots.isEmpty else { continue }
                // The owner keeps its own installdir, as in the record Valve's
                // client writes for it ("Shared Only"); the files stay in this
                // app's folder. Skipping owners with another folder left GTA V
                // Enhanced's owner 1899670 (installdir RGLSC) without the depot,
                // and every launch failed with "required app 1899670 not ready".
                guard let owner = app.sharedOwners[ownerID] else {
                    skipped += 1; continue
                }
                let ownerFolder = SteamInstallFiles.safeFolderName(owner.installDir)
                // An owner that is installed itself (a base game) keeps its own record: its files did not
                // change here, so its build, beta branch and own shared depots must not either.
                if SteamInstallFiles.keepsOwnerRecord, depots.allSatisfy({ !toOwner.contains($0.depotID) }), ownerFolder.caseInsensitiveCompare(folderName) != .orderedSame,
                   FileManager.default.fileExists(atPath: steamApps.appendingPathComponent("common/" + ownerFolder, isDirectory: true).path),
                   Set(depots.map(\.depotID)).isSubset(of: SteamInstallFiles.depots(appID: Int(ownerID), steamApps: steamApps)) {
                    kept += 1; continue
                }
                try AppManifestWriter.mergeOwnerManifest(ownerAppID: ownerID, ownerName: owner.name, ownerBuildID: owner.buildID,
                                                         installDir: ownerFolder.isEmpty ? folderName : ownerFolder,
                                                         steamID: accountID, steamAppsPath: steamApps.path,
                                                         depots: depots, language: app.gameLanguage)
                written += 1
            }
            SteamLog.event("[steam-shared-record] app=\(app.appID) shared=\(shared.count) owners-written=\(written) owners-kept=\(kept) owners-skipped=\(skipped)")
        }
        try? FileManager.default.removeItem(at: journalDir)
        SteamLog.event("[steam-depot] install complete app=\(app.appID) bytes=\(prepared.totalUncompressed) seconds=\(Int(Date().timeIntervalSince(started)))")
        return installURL
    }

    /// Whether a previous attempt left resumable progress for this app.
    nonisolated static func hasPartialDownload(appID: UInt32, steamApps: URL) -> Bool {
        let dir = steamApps.appendingPathComponent("downloading/\(appID)", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.hasSuffix(".journal") }
    }

    // MARK: - Plan

    struct DepotPlan: Sendable {
        let depotID: UInt32
        let manifestGID: UInt64
        let key: Data
        let manifest: DepotManifest
        let hosts: [String]
        let auth: [String: String]
        let declaredSize: UInt64
        let health: ContentHostHealth
        /// The folder the depot's files go to: the game's, or for a
        /// redistributable its owner app's.
        let installURL: URL
    }

    struct WorkItem: Sendable {
        let file: Int
        let chunk: Int
        var key: UInt64 { UInt64(file) << 32 | UInt64(chunk) }
    }

    struct Prepared: Sendable {
        var paths: [[String]] = []       // per depot, per file: absolute path ("" = skipped)
        var existing: [[Bool]] = []      // per depot, per file: had content before this install
        var pending: [[WorkItem]] = []   // per depot: chunks still to fetch
        var journals: [URL] = []
        /// Files to create or resize, once the free space is known to be enough.
        var resize: [(path: String, size: UInt64)] = []
        var totalBytes: UInt64 = 0
        var doneBytes: UInt64 = 0
        var totalUncompressed: UInt64 = 0
        var remainingUncompressed: UInt64 = 0
        var fileCount = 0
    }

    private nonisolated static func prepare(plans: [DepotPlan], journalDir: URL) throws -> Prepared {
        let fm = FileManager.default
        var result = Prepared()
        var folded: [URL: [String: String]] = [:]   // per folder: lowercased relative dir -> first spelling
        // Folders made (or found) during this pass: a game with 50,000 files
        // shares a few thousand folders, and each check is a file system call.
        var madeFolders: Set<String> = []
        func makeFolder(_ url: URL) throws {
            guard madeFolders.insert(url.path).inserted else { return }
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let journalNames = Set(plans.map { "depot_\($0.depotID)_\($0.manifestGID).journal" })
        // A journal for an older manifest describes different file contents.
        for name in (try? fm.contentsOfDirectory(atPath: journalDir.path)) ?? [] where !journalNames.contains(name) {
            try? fm.removeItem(at: journalDir.appendingPathComponent(name))
        }
        // Two depots can list the same file (a DLC or update depot replacing a
        // base file). Valve's client keeps the copy from the depot mounted
        // later. Without that rule both copies were written to one path; a
        // repair then checked each against the other's bytes and re-fetched
        // the earlier depot's chunks over the later one's, flipping the file
        // on every repair (Borderlands 2: the same 552 MB on each Repair, and
        // Steam's CEG step ending with 53, DataCorruption). Only the last
        // depot that lists a path writes it. A redistributable goes to its
        // owner's folder, so the same name there is another file.
        var lastOwner: [String: Int] = [:]
        for (index, plan) in plans.enumerated() {
            for file in plan.manifest.files where !file.isDirectory && file.flags & 0x200 == 0 {
                lastOwner[Self.overlapKey(file.filename, in: plan.installURL)] = index
            }
        }
        var overridden = 0
        let safe = SteamInstallFiles.downloadSafe
        let sparse = Set(plans.map(\.installURL).filter { safe && SteamInstallFiles.sparseFiles($0) })
        for (planIndex, plan) in plans.enumerated() {
            try Task.checkCancellation()
            let journalURL = journalDir.appendingPathComponent("depot_\(plan.depotID)_\(plan.manifestGID).journal")
            let done = JournalWriter.load(journalURL)
            var paths: [String] = []
            var existing: [Bool] = []
            var pending: [WorkItem] = []
            paths.reserveCapacity(plan.manifest.files.count)
            for (fileIndex, file) in plan.manifest.files.enumerated() {
                // A later depot lists this file too: its copy is the one installed.
                if !file.isDirectory, file.flags & 0x200 == 0,
                   let owner = lastOwner[Self.overlapKey(file.filename, in: plan.installURL)], owner != planIndex {
                    overridden += 1
                    paths.append(""); existing.append(false); continue
                }
                // Symlinks (flag 0x200) have no Windows meaning here; skip them.
                guard file.flags & 0x200 == 0,
                      // A folder's own last part is folded too (asked for as the folder of a file in it):
                      // "data" beside another depot's "Data" would be a second, empty folder.
                      let relative = SteamInstallFiles.safeRelativePath(file.isDirectory && safe ? file.filename + "/-" : file.filename,
                                                                        folded: &folded[plan.installURL, default: [:]]) else {
                    if file.flags & 0x200 == 0 { SteamLog.trace("rejected manifest path in depot \(plan.depotID)") }
                    paths.append(""); existing.append(false); continue
                }
                let url = plan.installURL.appendingPathComponent(relative)
                if file.isDirectory {
                    try makeFolder(safe ? url.deletingLastPathComponent() : url)
                    paths.append(""); existing.append(false); continue
                }
                try makeFolder(url.deletingLastPathComponent())
                var before = stat()
                let found = stat(url.path, &before) == 0
                let hadContent = found && before.st_size > 0
                existing.append(hadContent)
                // A regular file already at its manifest length (every file of
                // a repair) needs no open; anything else is created or resized.
                if !(found && (before.st_mode & S_IFMT) == S_IFREG && UInt64(before.st_size) == file.size) {
                    if safe { result.resize.append((url.path, file.size)) } else { try sizeFile(url.path, to: file.size) }
                }
                // The journal speaks for the file it was written beside. One that is gone or has
                // another length now (deleted in Files, changed) is downloaded or checked again.
                let sameFile = !safe || found && UInt64(max(0, before.st_size)) == file.size
                paths.append(url.path)
                result.fileCount += 1
                result.totalUncompressed += file.size
                var pendingBytes: UInt64 = 0
                for (chunkIndex, chunk) in file.chunks.enumerated() {
                    let item = WorkItem(file: fileIndex, chunk: chunkIndex)
                    result.totalBytes += UInt64(chunk.compressedSize)
                    if sameFile, done.contains(item.key) {
                        result.doneBytes += UInt64(chunk.compressedSize)
                    } else {
                        pending.append(item)
                        pendingBytes += UInt64(chunk.uncompressedSize)
                    }
                }
                // Space already allocated to an existing file is reused; only
                // its growth needs new space (sparse new files need all of it).
                // On APFS a file an earlier attempt sized is still mostly a hole:
                // only its allocated blocks count.
                let length = hadContent ? UInt64(before.st_size) : 0
                let beforeSize = sparse.contains(plan.installURL) ? min(length, UInt64(max(0, before.st_blocks)) * 512) : length
                result.remainingUncompressed += hadContent
                    ? (file.size > beforeSize ? file.size - beforeSize : 0) : pendingBytes
            }
            result.paths.append(paths)
            result.existing.append(existing)
            result.pending.append(pending)
            result.journals.append(journalURL)
        }
        if overridden > 0 {
            SteamLog.event("[steam-depot] overlap files=\(overridden) (a later depot's copy is installed, as Valve's client does)")
        }
        return result
    }

    /// Removes the files the installed build had and the new one does not list, as
    /// Valve's client does. Only a file that still has the old build's bytes goes:
    /// one a mod, the game or the player changed stays. Returns how many went.
    private nonisolated static func removeDropped(_ previous: [DepotManifest], plans: [DepotPlan], paths: [[String]], folder: URL) -> Int {
        var current: [String: String] = [:]
        for (plan, list) in zip(plans, paths) where plan.installURL == folder {
            for (file, path) in zip(plan.manifest.files, list) {
                let key = overlapKey(file.filename, in: folder)
                if !path.isEmpty || current[key] == nil { current[key] = path }
            }
        }
        var folded: [String: String] = [:]
        var removed = 0
        for old in previous {
            for file in old.files where !file.isDirectory && file.flags & 0x200 == 0 {
                guard let relative = SteamInstallFiles.safeRelativePath(file.filename, folded: &folded) else { continue }
                let path = folder.appendingPathComponent(relative).path
                var info = stat()
                guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, UInt64(info.st_size) == file.size else { continue }
                if let now = current[overlapKey(file.filename, in: folder)] {
                    // Still listed. Under another spelling the old name goes, unless the drive takes both as one file.
                    var other = stat()
                    guard !now.isEmpty, now != path, stat(now, &other) == 0, other.st_ino != info.st_ino else { continue }
                }
                let chunks = file.chunks.sorted { $0.offset < $1.offset }
                guard let same = try? checkFile(path, chunks: chunks), !same.contains(false), unlink(path) == 0 else { continue }
                removed += 1
            }
        }
        return removed
    }

    /// One install path in one folder, compared as Windows compares names: any case, either slash.
    private nonisolated static func overlapKey(_ filename: String, in folder: URL) -> String {
        folder.path + "\n" + filename.replacingOccurrences(of: "\\", with: "/").lowercased()
    }

    private nonisolated static func resizeFiles(_ prepared: Prepared) async throws {
        try await Task.detached(priority: .userInitiated) {
            for file in prepared.resize { try Self.sizeFile(file.path, to: file.size) }
        }.value
    }

    /// Create or resize a file to its manifest length. Existing bytes below
    /// that length are kept so resumed and updated installs reuse them.
    private nonisolated static func sizeFile(_ path: String, to size: UInt64) throws {
        let fd = open(path, O_WRONLY | O_CREAT, 0o644)
        guard fd >= 0 else { throw SteamError.chunkDownloadFailed("Cannot create a game file (errno \(errno)).") }
        defer { close(fd) }
        var info = stat()
        if fstat(fd, &info) == 0, UInt64(info.st_size) == size { return }
        guard ftruncate(fd, off_t(size)) == 0 else {
            throw SteamError.chunkDownloadFailed("Cannot size a game file (errno \(errno)).")
        }
    }

    // MARK: - Checking files on disk

    /// Checks every pending chunk of the files that had content before this
    /// install. Matching chunks are journaled and counted as done; `work`
    /// keeps only the chunks still to download.
    private func checkExisting(plans: [DepotPlan], prepared: Prepared, work: inout [[WorkItem]],
                               state: inout SteamDownloadProgress, report: (SteamDownloadProgress) -> Void) async throws {
        struct FileCheck: Sendable { let depot: Int; let file: Int; let path: String; let items: [WorkItem]; let chunks: [DepotManifest.ChunkEntry] }
        var checks: [FileCheck] = []
        for (index, plan) in plans.enumerated() {
            var byFile: [Int: [WorkItem]] = [:]
            for item in work[index] where prepared.existing[index][item.file] { byFile[item.file, default: []].append(item) }
            for (file, items) in byFile {
                let chunks = plan.manifest.files[file].chunks
                let sorted = items.sorted { chunks[$0.chunk].offset < chunks[$1.chunk].offset }
                checks.append(FileCheck(depot: index, file: file, path: prepared.paths[index][file], items: sorted,
                                        chunks: sorted.map { chunks[$0.chunk] }))
            }
        }
        guard !checks.isEmpty else { return }
        let total = checks.reduce(UInt64(0)) { $0 + $1.chunks.reduce(0) { $0 + UInt64($1.uncompressedSize) } }
        state.phase = .checking; state.checkTotal = total; state.checkDone = 0
        report(state)
        // A drive reached through iOS's user-space file system gains little from
        // more readers at once; this device's own storage takes more.
        let external = prepared.paths.joined().first { !$0.isEmpty }.map { $0.contains("/LiveFiles/") || $0.contains("/External/") } ?? false
        let width = external ? 4 : 8
        let journals = try plans.indices.map { try JournalWriter(url: prepared.journals[$0]) }
        defer { journals.forEach { $0.close() } }
        var bad: [[WorkItem]] = plans.map { _ in [] }
        var keepItems = work
        let started = Date()
        var lastReport = Date.distantPast
        try await withThrowingTaskGroup(of: (FileCheck, [Bool]).self) { group in
            var next = 0
            func enqueue() {
                guard next < checks.count else { return }
                let check = checks[next]; next += 1
                group.addTask(priority: .userInitiated) { (check, try Self.checkFile(check.path, chunks: check.chunks)) }
            }
            for _ in 0..<min(width, checks.count) { enqueue() }
            for try await (check, results) in group {
                for (i, ok) in results.enumerated() {
                    let item = check.items[i], chunk = check.chunks[i]
                    state.checkDone += UInt64(chunk.uncompressedSize)
                    if ok {
                        journals[check.depot].append(item.key)
                        state.doneBytes += UInt64(chunk.compressedSize)
                        state.reusedBytes += UInt64(chunk.compressedSize)
                    } else { bad[check.depot].append(item) }
                }
                if Date().timeIntervalSince(lastReport) >= 0.25 { lastReport = Date(); report(state) }
                enqueue()
            }
        }
        // Chunks not checked (new files) stay; checked ones stay only if they failed.
        for index in plans.indices {
            let checked = Set(checks.filter { $0.depot == index }.flatMap { $0.items.map(\.key) })
            let failed = Set(bad[index].map(\.key))
            keepItems[index] = work[index].filter { !checked.contains($0.key) || failed.contains($0.key) }
        }
        work = keepItems
        let seconds = max(Date().timeIntervalSince(started), 0.001)
        SteamLog.event("[steam-depot] check files=\(checks.count) read-mb=\(total >> 20) mb-per-s=\(Int(Double(total >> 20) / seconds)) readers=\(width) kept-bytes=\(state.reusedBytes) to-fetch-chunks=\(bad.reduce(0) { $0 + $1.count })")
        state.phase = .downloading
        report(state)
    }

    /// Whether Madeira is in the background (for the speed line).
    private static var inBackground: Bool {
        #if canImport(UIKit)
        return UIApplication.shared.applicationState == .background
        #else
        return false
        #endif
    }

    /// Reads one file once, front to back in blocks of up to 16 MB, and compares each
    /// chunk (sorted by offset) with its SHA-1. A missing or short file fails
    /// the chunks it cannot supply.
    private nonisolated static func checkFile(_ path: String, chunks: [DepotManifest.ChunkEntry]) throws -> [Bool] {
        var results = [Bool](repeating: false, count: chunks.count)
        guard !chunks.isEmpty else { return results }
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return results }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        _ = fcntl(fd, F_RDAHEAD, 1)
        // The read buffer is only as big as this file's chunks need (most
        // files are small), at most 16 MB, and is not zero-filled: a fresh
        // zeroed 16 MB buffer per file made a resume check of a big game
        // (18187 files) burn every core for minutes.
        let maxBlock = 16 << 20
        let span = chunks.reduce(UInt64(0)) { max($0, $1.offset + UInt64($1.uncompressedSize)) } &- chunks[0].offset
        let blockSize = Int(min(UInt64(maxBlock), max(span, 1)))
        let block = UnsafeMutableRawBufferPointer.allocate(byteCount: blockSize, alignment: 16)
        defer { block.deallocate() }
        var blockStart: UInt64 = 0, blockLength = 0
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        for (i, chunk) in chunks.enumerated() {
            if i % 16 == 0 { try Task.checkCancellation() }
            let length = Int(chunk.uncompressedSize)
            guard chunk.sha.count == Int(CC_SHA1_DIGEST_LENGTH), length > 0, length <= blockSize else { continue }
            // Refill when this chunk is not wholly inside the block.
            if chunk.offset < blockStart || chunk.offset + UInt64(length) > blockStart + UInt64(blockLength) {
                blockStart = chunk.offset
                blockLength = max(0, pread(fd, block.baseAddress, blockSize, off_t(chunk.offset)))
                if blockLength < length { continue }
            }
            let start = Int(chunk.offset - blockStart)
            _ = CC_SHA1(block.baseAddress! + start, CC_LONG(length), &digest)
            results[i] = Data(digest) == chunk.sha
        }
        return results
    }

    // MARK: - Chunks

    private nonisolated static func fetchChunk(_ chunk: DepotManifest.ChunkEntry, plan: DepotPlan, peer: SteamPeerChunkSource? = nil,
                                               path: String, attempts: Int, seed: Int, offlineWaits: Int = 60) async throws {
        if let peer, peer.serves(plan.depotID) {
            do {
                try await fetchChunkFromPeer(chunk, plan: plan, peer: peer, path: path)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if peer.allowsMissing, let lacking = error as? PeerLacksChunk {
                    if peer.missing < 3 { SteamLog.event("[steam-lan] chunk not on the PC (answer \(lacking.result))") }
                    if peer.recordMissing() {
                        SteamLog.event("[steam-lan] off host=\(peer.host) after \(peer.missing) missing chunks; content servers only")
                    }
                } else {
                    if peer.failures < 3 { SteamLog.event("[steam-lan] chunk failed: \(Self.peerFailure(error))") }
                    if peer.recordFailure() {
                        SteamLog.event("[steam-lan] off host=\(peer.host) after \(peer.failures) failures; content servers only")
                    }
                }
            }
        }
        var lastError: Error = SteamError.chunkDownloadFailed("No content server responded.")
        var attempt = 0, offline = 0
        while attempt < max(1, attempts) {
            try Task.checkCancellation()
            // Healthy servers first, starting from a per-chunk offset.
            let order = plan.health.order(plan.hosts, seed: seed)
            let host = order[(attempt + offline) % order.count]
            let url = "\(host)/depot/\(plan.depotID)/chunk/\(chunk.shaHex)\(plan.auth[host] ?? "")"
            let data: Data
            do {
                let encrypted = try await download(url)
                data = try ContentDecryptor.processChunk(encryptedData: encrypted, depotKey: plan.key,
                                                             expectedCRC: chunk.crc,
                                                             expectedSize: Int(chunk.uncompressedSize))
                guard data.count == Int(chunk.uncompressedSize) else { throw SteamError.checksumMismatch }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
                // Without a network every request fails at once: that uses up no attempt.
                if offline < offlineWaits, let code = (error as? URLError)?.code,
                   [.notConnectedToInternet, .dataNotAllowed, .cannotFindHost, .dnsLookupFailed].contains(code) {
                    if offline == 0 { SteamLog.trace("chunk waits for the network: \(failureReason(error))") }
                    if code == .cannotFindHost || code == .dnsLookupFailed { plan.health.recordFailure(host, reason: failureReason(error)) }
                    offline += 1
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                plan.health.recordFailure(host, reason: failureReason(error))
                attempt += 1
                SteamLog.trace("chunk attempt \(attempt) failed: \(failureReason(error))")
                if attempt < attempts { try await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000) }
                continue
            }
            // A verified chunk proves the CDN worked. Local I/O failures must
            // propagate without re-downloading it or penalizing the server.
            plan.health.recordSuccess(host)
            try write(data, to: path, offset: chunk.offset)
            return
        }
        throw lastError
    }

    /// One chunk from the PC's Steam client. Valve's client sends it decrypted
    /// and still compressed (`encrypted` false); the bytes are checked against
    /// the manifest's checksum and the chunk's SHA-1 before they are written.
    private nonisolated static func fetchChunkFromPeer(_ chunk: DepotManifest.ChunkEntry, plan: DepotPlan,
                                                       peer: SteamPeerChunkSource, path: String) async throws {
        let response = try await peer.fetch(depotID: plan.depotID, sha: chunk.sha)
        if response.result == 9 { throw PeerLacksChunk(result: response.result) }
        guard response.result == 1 else { throw SteamError.chunkDownloadFailed("The PC answered \(response.result).") }
        let expected = Int(chunk.uncompressedSize)
        let data: Data
        if response.encrypted {
            data = try ContentDecryptor.processChunk(encryptedData: response.data, depotKey: plan.key,
                                                     expectedCRC: chunk.crc, expectedSize: expected)
        } else {
            let raw = response.compressed || response.data.count != expected
                ? try ContentDecryptor.decompressChunk(compressedData: response.data, expectedSize: expected)
                : response.data
            if chunk.crc != 0, ContentDecryptor.adler32(raw) != chunk.crc { throw SteamError.checksumMismatch }
            data = raw
        }
        guard data.count == expected, sha1(data) == chunk.sha else { throw SteamError.checksumMismatch }
        try write(data, to: path, offset: chunk.offset)
        peer.recordSuccess(bytes: response.data.count)
    }

    /// The PC's answer 9 (FileNotFound) to a chunk request.
    private struct PeerLacksChunk: Error { let result: UInt32 }

    private nonisolated static func peerFailure(_ error: Error) -> String {
        if let lacking = error as? PeerLacksChunk { return "The PC answered \(lacking.result)." }
        if case SteamError.chunkDownloadFailed(let message) = error { return message }
        return failureReason(error)
    }

    private nonisolated static func sha1(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(data.count), &digest) }
        return Data(digest)
    }

    /// This run's instance ID in this device's remote-client status.
    private static let lanInstanceID = UInt64.random(in: 1...UInt64.max)

    /// A PC of this account on this network whose Steam client has the app,
    /// opened by Steam for it (SteamLANPeer). nil (content servers only) when
    /// the feature is off, no such PC answers, or Steam refuses.
    /// The build an earlier install recorded in `appmanifest_<appid>.acf`, 0 when none.
    private nonisolated static func installedBuild(appID: UInt32, steamApps: URL) -> UInt32 {
        let url = steamApps.appendingPathComponent("appmanifest_\(appID).acf")
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let range = text.range(of: #""buildid"\s+"([0-9]+)""#, options: .regularExpression) else { return 0 }
        return UInt32(String(text[range].filter(\.isNumber))) ?? 0
    }

    /// steam-lan-reason: the download says why no PC is used, and a few PCs
    /// that were passed over are found (SteamOwnedLibrary sets it from its switch).
    var explainsLAN = true
    /// Why the last `lanPeerSource` gave no PC.
    private var lanMiss: SteamLANMiss?
    /// iOS's Local Network question was waited for once in this run of the app.
    private var lanAsked = false

    private func lanPeerSource(appID: UInt32, currentBuild: UInt32, depots: Set<UInt32>) async -> SteamPeerChunkSource? {
        guard SteamLANSetting.enabled else {
            SteamLog.event("[steam-lan] off (Settings › Steam › Downloads from PCs on this network)")
            return nil
        }
        let localID = SteamLANSetting.localClientID
        let lan = CMsgClientLogon.localIPv4()
        guard lan.ip != 0 else {
            SteamLog.event("[steam-lan] skip: no local network address")
            lanMiss = .noNetwork
            return nil
        }
        let lanText = Self.dotted(lan.ip)
        let reason = explainsLAN
        let mask = reason ? SteamLANPeer.netmask(of: lan.ip) : 0xFFFF_FF00
        func near(_ address: String) -> Bool { SteamLANPeer.sameNetwork(address, local: lan.ip, mask: mask) }
        do {
            try await session.ensureConnected()
            let steamID = session.steamID
            let ownStatus = SteamLANPeer.statusPacket(clientID: localID, instanceID: Self.lanInstanceID, steamID: steamID,
                                                      hostname: "Madeira", lanIP: lanText)
            let relay = SteamLANRelay.shared
            relay.setOwn(clientID: localID, status: ownStatus)
            // Join the account's remote clients, as Valve's client does at sign-in;
            // the others answer through Steam with their statuses (SteamSession).
            try await session.sendServiceNotification(
                method: .remoteClientNotifyOnline,
                body: SteamLANPeer.onlineNotification(steamID: steamID, localClientID: localID, name: "Madeira"))
            try await session.sendServiceNotification(
                method: .remoteClientSendSteamBroadcastPacket,
                body: SteamLANPeer.steamBroadcast(steamID: steamID, clientID: localID, payload: ownStatus))
            // A discovery through Steam: the account's PCs answer with their
            // statuses the same way, addresses included.
            try await session.sendServiceNotification(
                method: .remoteClientSendSteamBroadcastPacket,
                body: SteamLANPeer.steamBroadcast(steamID: steamID, clientID: localID,
                                                  payload: SteamLANPeer.discoveryPacket(clientID: localID, sequence: 1)))

            // Candidates: the address set in Settings, then the account's PCs on
            // this network (the last one used first).
            var candidates: [(name: String, hosts: [String])] = []
            let fixed = SteamLANSetting.host
            if !fixed.isEmpty { candidates.append(("set in Settings", [fixed])) }
            var online: [SteamLANPeerStatus] = []
            for _ in 0..<6 {
                let found = relay.recent(excluding: localID).filter { $0.users.isEmpty || $0.users.contains(steamID) }
                online = found
                // A typed address does not end the wait: when it is wrong or
                // old, the PC Steam finds is tried next.
                if found.contains(where: { $0.addresses.contains(where: near) }) || (!fixed.isEmpty && !reason) {
                    let last = SteamLANSetting.peerClientID
                    for status in found.filter({ $0.clientID == last }) + found.filter({ $0.clientID != last }) {
                        // Steam lists an address once per adapter: ask each once.
                        var hosts: [String] = []
                        for address in status.addresses where near(address) && !(reason && hosts.contains(address)) { hosts.append(address) }
                        if !hosts.isEmpty { candidates.append((status.hostname, hosts)) }
                    }
                    break
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let lastHost = SteamLANSetting.lastHost
            if !lastHost.isEmpty, lastHost != fixed, near(lastHost),
               !candidates.contains(where: { $0.hosts.contains(lastHost) }) {
                candidates.append(("last used", [lastHost]))
            }
            guard !candidates.isEmpty else {
                SteamLog.event("[steam-lan] skip: no PC of this account on this network (\(lanText))")
                // Another iPhone or iPad with Madeira is no PC.
                let others = online.filter { $0.hostname != "Madeira" }
                if let pc = others.first(where: { !$0.addresses.isEmpty }) { lanMiss = .otherNetwork(pc.hostname) }
                else if let pc = others.first { lanMiss = .noAddress(pc.hostname) }
                else { lanMiss = .noPC }
                return nil
            }
            SteamLog.event("[steam-lan] candidates: " + candidates.map { "\($0.name)=\($0.hosts.joined(separator: ","))" }.joined(separator: " "))

            var asked = Set<UInt64>()
            for candidate in candidates {
                for host in candidate.hosts {
                    var report = await Task.detached(priority: .userInitiated) {
                        SteamLANPeer.discover(host: host, clientID: localID, status: ownStatus)
                    }.value
                    if reason, report.blocked, !lanAsked {
                        // The first local network use: iOS refuses until its
                        // question is answered, so ask again for a while, once.
                        lanAsked = true
                        SteamLog.event("[steam-lan] cannot send to \(host) yet: waiting for iOS's Local Network question")
                        report = await Task.detached(priority: .userInitiated) {
                            SteamLANPeer.discover(host: host, clientID: localID, status: ownStatus, attempts: 10)
                        }.value
                    }
                    guard let status = report.status else {
                        SteamLog.event("[steam-lan] no answer from \(candidate.name) at \(host) (\(report.note))")
                        if case .refused = lanMiss {} else {
                            let name = candidate.name == "set in Settings" || candidate.name == "last used" ? "The PC at \(host)" : candidate.name
                            lanMiss = report.blocked ? .notAllowed : .noAnswer(name)
                        }
                        continue
                    }
                    if reason, !asked.insert(status.clientID).inserted { break }  // refused already
                    // current_build_id is the build this device has (0: none, or
                    // a resumed install of the same build). The PC denies its own
                    // build ("Content Version").
                    let body = SteamLANPeer.peerServerRequest(localClientID: localID, steamID: steamID, serverClientID: status.clientID,
                                                              appID: appID, buildID: currentBuild)
                    let (eresult, reply) = try await session.callServiceMethodWithResult(method: .requestPeerContentServer, body: body, timeout: 15)
                    let server = try SteamLANPeer.parsePeerServerResponse(reply)
                    let served = server.depots.isEmpty ? depots : server.depots.intersection(depots)
                    guard server.port != 0, server.accessToken != 0, !served.isEmpty else {
                        SteamLog.event("[steam-lan] \(status.hostname) did not open app=\(appID) (bytes=\(reply.count) depots=\(served.count))")
                        lanMiss = eresult == 1 ? .noFiles(status.hostname) : .refused(status.hostname, eresult)
                        break
                    }
                    SteamLANSetting.peerClientID = status.clientID
                    let address = report.from.isEmpty ? host : report.from
                    SteamLANSetting.lastHost = address
                    SteamLog.event("[steam-lan] open app=\(appID) pc=\(status.hostname) at \(address):\(server.port) depots=\(served.sorted().map(String.init).joined(separator: ","))")
                    return SteamPeerChunkSource(host: address, port: server.port, appID: appID, depots: served, accessToken: server.accessToken,
                                                name: status.hostname, allowsMissing: reason)
                }
            }
            SteamLog.event("[steam-lan] skip: no PC on this network opened app=\(appID)")
            return nil
        } catch {
            SteamLog.event("[steam-lan] skip: request failed (\(Self.failureReason(error)))")
            lanMiss = .failed
            return nil
        }
    }

    private nonisolated static func dotted(_ ip: UInt32) -> String {
        "\(ip >> 24).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    private nonisolated static func failureReason(_ error: Error) -> String {
        if let url = error as? URLError { return "url\(url.code.rawValue)" }
        if case SteamError.chunkDecodeFailed(let format) = error { return "decode-\(format)" }
        if case SteamError.checksumMismatch = error { return "checksum" }
        if case SteamError.contentHTTP(let status) = error { return "http\(status)" }
        return "other"
    }

    private nonisolated static func write(_ data: Data, to path: String, offset: UInt64) throws {
        let fd = open(path, O_WRONLY)
        guard fd >= 0 else { throw SteamError.chunkDownloadFailed("Cannot open a game file (errno \(errno)).") }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let n = pwrite(fd, raw.baseAddress! + written, raw.count - written, off_t(offset) + off_t(written))
                guard n > 0 else { throw SteamError.chunkDownloadFailed("Cannot write a game file (errno \(errno)).") }
                written += n
            }
        }
    }

    private nonisolated static func download(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw SteamError.chunkDownloadFailed("Invalid content URL.") }
        let (data, response) = try await http.data(from: url)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(status) else {
            throw SteamError.contentHTTP((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return data
    }

    // MARK: - Manifest

    /// Time and bytes spent getting manifests during one install, for the log.
    struct ManifestStats { var cached = 0, fetched = 0, bytes = 0, fetchSeconds: TimeInterval = 0, parseSeconds: TimeInterval = 0 }
    private var manifestStats = ManifestStats()

    /// Manifests already fetched, by depot, manifest and depot key: a repair,
    /// a resumed install or a second check of the same build reads the file
    /// list from here instead of asking Steam and a content server again. A
    /// manifest ID names one immutable file list, so a hit is never stale.
    /// Madeira's own cache folder, not Valve's depotcache (see below).
    var manifestCacheFolder: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("SteamManifests", isDirectory: true)

    private nonisolated static func manifestCacheName(depotID: UInt32, manifestGID: UInt64, key: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        key.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(key.count), &digest) }
        return "\(depotID)_\(manifestGID)_\(digest.prefix(4).map { String(format: "%02x", $0) }.joined()).manifest"
    }

    /// A file list fetched earlier, from the cache only.
    private func cachedManifest(depotID: UInt32, manifestGID: UInt64, key: Data) async -> DepotManifest? {
        guard let file = manifestCacheFolder?.appendingPathComponent(
            Self.manifestCacheName(depotID: depotID, manifestGID: manifestGID, key: key)) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> DepotManifest? in
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? DepotManifest.parse(depotID: depotID, manifestGID: manifestGID, data: data, depotKey: key)
        }.value
    }

    private func fetchManifest(depotID: UInt32, appID: UInt32, manifestGID: UInt64,
                               key: Data, hosts: [String], branch: String? = nil, keep: UInt64? = nil) async throws -> DepotManifest {
        let cacheFolder = manifestCacheFolder
        let cacheFile = cacheFolder?.appendingPathComponent(Self.manifestCacheName(depotID: depotID, manifestGID: manifestGID, key: key))
        if let cacheFile, FileManager.default.fileExists(atPath: cacheFile.path) {
            let parseStarted = Date()
            let depotCache = depotCache
            let manifest = await Task.detached(priority: .userInitiated) { () -> DepotManifest? in
                guard let cached = try? Data(contentsOf: cacheFile),
                      let manifest = try? DepotManifest.parse(depotID: depotID, manifestGID: manifestGID, data: cached, depotKey: key),
                      !manifest.files.isEmpty else { return nil }
                Self.keepForValve(manifest, payload: cached, depotID: depotID, manifestGID: manifestGID, depotCache: depotCache)
                return manifest
            }.value
            if let manifest {
                manifestStats.cached += 1
                manifestStats.parseSeconds += Date().timeIntervalSince(parseStarted)
                return manifest
            }
            try? FileManager.default.removeItem(at: cacheFile)
        }
        let fetchStarted = Date()
        var requestCode = try await manifestRequestCode(depotID: depotID, appID: appID, manifestGID: manifestGID, branch: branch)
        var lastError: Error = SteamError.manifestFetchFailed("No content server returned the manifest.")
        // The first servers, and Valve's fallback when it is not among them.
        var servers = Array(hosts.prefix(6))
        if let fallback = hosts.last, !servers.contains(fallback) { servers.append(fallback) }
        // "host:status" for each refusal, for the log line when every server refuses.
        var refusals: [String] = []
        var authorized = 0
        var refusedStatus = 0
        // A server that refuses (401/403) is asked again once with a fresh
        // authorization; when no server answers and some refused, the round is
        // repeated once with a fresh request code (it is short-lived and Steam
        // may have answered without one).
        for round in 0..<2 {
            if round == 1 {
                guard !refusals.isEmpty else { break }
                SteamLog.event("[steam-depot] manifest refused app=\(appID) depot=\(depotID) code=\(requestCode == 0 ? "none" : "yes") tokens=\(authorized)/\(servers.count) refusals=\(refusals.joined(separator: ",")) retry=fresh-code")
                requestCode = try await manifestRequestCode(depotID: depotID, appID: appID, manifestGID: manifestGID, branch: branch)
                refusals = []; authorized = 0
            }
            for host in servers {
                try Task.checkCancellation()
                var auth = await cdnAuthFragment(depotID: depotID, appID: appID, host: host, refresh: round == 1)
                let code = requestCode == 0 ? "" : "/\(requestCode)"
                do {
                    let raw: Data
                    do {
                        raw = try await Self.download("\(host)/depot/\(depotID)/manifest/\(manifestGID)/5\(code)\(auth)")
                    } catch SteamError.contentHTTP(let status) where (status == 401 || status == 403) && round == 0 {
                        auth = await cdnAuthFragment(depotID: depotID, appID: appID, host: host, refresh: true)
                        raw = try await Self.download("\(host)/depot/\(depotID)/manifest/\(manifestGID)/5\(code)\(auth)")
                    }
                    manifestStats.fetched += 1
                    manifestStats.bytes += raw.count
                    manifestStats.fetchSeconds += Date().timeIntervalSince(fetchStarted)
                    let parseStarted = Date()
                    let depotCache = depotCache
                    let manifest = try await Task.detached(priority: .userInitiated) {
                        let (manifest, payload) = try Self.parseManifestKeepingPayload(raw, depotID: depotID, manifestGID: manifestGID, key: key)
                        Self.keepForValve(manifest, payload: payload, depotID: depotID, manifestGID: manifestGID, depotCache: depotCache)
                        if let cacheFolder, let cacheFile {
                            // One manifest per depot is kept, and the installed build's until its update is
                            // complete (`keep`): an older build's list is replaced.
                            let fm = FileManager.default
                            try? fm.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
                            for name in (try? fm.contentsOfDirectory(atPath: cacheFolder.path)) ?? []
                            where name.hasPrefix("\(depotID)_") && !(keep.map { name.hasPrefix("\(depotID)_\($0)_") } ?? false) {
                                try? fm.removeItem(at: cacheFolder.appendingPathComponent(name))
                            }
                            try? payload.write(to: cacheFile, options: .atomic)
                        }
                        return manifest
                    }.value
                    manifestStats.parseSeconds += Date().timeIntervalSince(parseStarted)
                    return manifest
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                    if case SteamError.contentHTTP(let status) = error, status == 401 || status == 403 {
                        refusals.append("\(URL(string: host)?.host ?? host):\(status)")
                        refusedStatus = status
                        if !auth.isEmpty { authorized += 1 }
                    }
                    SteamLog.trace("manifest from a content server failed: \(error.localizedDescription)")
                }
            }
        }
        if !refusals.isEmpty {
            SteamLog.event("[steam-depot] manifest refused app=\(appID) depot=\(depotID) code=\(requestCode == 0 ? "none" : "yes") tokens=\(authorized)/\(servers.count) refusals=\(refusals.joined(separator: ",")) retry=none")
            // Most servers refusing is a refusal, not a server outage.
            if refusals.count * 2 >= servers.count { throw SteamError.contentRefused(refusedStatus) }
        }
        throw lastError
    }

    /// Valve's client reads a depot's manifest from steamapps/depotcache when
    /// it prepares a per-user custom executable. Keep it for such depots only.
    private nonisolated static func keepForValve(_ manifest: DepotManifest, payload: Data, depotID: UInt32,
                                                 manifestGID: UInt64, depotCache: URL?) {
        guard let depotCache, manifest.files.contains(where: { $0.flags & DepotManifest.customExecutableFlag != 0 }) else { return }
        try? FileManager.default.createDirectory(at: depotCache, withIntermediateDirectories: true)
        let file = depotCache.appendingPathComponent("\(depotID)_\(manifestGID).manifest")
        let existing = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        if existing != payload.count { try? payload.write(to: file, options: .atomic) }
    }

    private nonisolated static func parseManifest(_ raw: Data, depotID: UInt32, manifestGID: UInt64, key: Data) throws -> DepotManifest {
        try parseManifestKeepingPayload(raw, depotID: depotID, manifestGID: manifestGID, key: key).0
    }

    /// The manifest and the binary manifest bytes it was parsed from (unzipped, decrypted).
    private nonisolated static func parseManifestKeepingPayload(_ raw: Data, depotID: UInt32, manifestGID: UInt64,
                                                                key: Data) throws -> (DepotManifest, Data) {
        // Content servers deliver the manifest as a single-entry ZIP.
        let payload = raw.starts(with: [0x50, 0x4B]) ? try unzipSingleFile(raw) : raw
        if let plain = try? DepotManifest.parse(depotID: depotID, manifestGID: manifestGID, data: payload, depotKey: key),
           !plain.files.isEmpty {
            return (plain, payload)
        }
        // Older depots encrypt the whole manifest with the depot key.
        let decrypted = try ContentDecryptor.decryptChunk(encryptedData: payload, depotKey: key)
        let inflated = (try? ContentDecryptor.decompressChunk(compressedData: decrypted, expectedSize: 0)) ?? decrypted
        return (try DepotManifest.parse(depotID: depotID, manifestGID: manifestGID, data: inflated, depotKey: key), inflated)
    }

    /// steamapps/depotcache while an install runs.
    private var depotCache: URL?

    /// Extract the single deflated entry from a manifest ZIP. No zip lib needed —
    /// parse the local file header and inflate the raw deflate stream.
    nonisolated static func unzipSingleFile(_ data: Data) throws -> Data {
        let data = Data(data)  // zero-based indices
        guard data.count > 30,
              data[0] == 0x50, data[1] == 0x4B, data[2] == 0x03, data[3] == 0x04 else {
            throw SteamError.manifestFetchFailed("Not a zip")
        }
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { Int(data[o]) | Int(data[o+1]) << 8 | Int(data[o+2]) << 16 | Int(data[o+3]) << 24 }
        let method = u16(8)
        let compSize = u32(18)
        let uncompSize = u32(22)
        let nameLen = u16(26), extraLen = u16(28)
        let start = 30 + nameLen + extraLen
        guard start + compSize <= data.count, method == 0 || method == 8,
              uncompSize <= ContentDecryptor.maximumChunkBytes * 4 else {
            throw SteamError.manifestFetchFailed("Bad zip entry (method \(method))")
        }
        let entry = data.subdata(in: start..<(start + compSize))
        if method == 0 { return entry }

        // Zip stores raw deflate — inflate with zlib, negative windowBits
        var strm = z_stream()
        let cap = max(uncompSize, 1024)
        var out = Data(count: cap)
        var n = -1
        entry.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                strm.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: UInt8.self).baseAddress)
                strm.avail_in = UInt32(entry.count)
                strm.next_out = dst.bindMemory(to: UInt8.self).baseAddress
                strm.avail_out = UInt32(cap)
                guard inflateInit2_(&strm, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return }
                let r = inflate(&strm, Z_FINISH)
                inflateEnd(&strm)
                if r == Z_STREAM_END { n = Int(strm.total_out) }
            }
        }
        guard n >= 0 else { throw SteamError.decompressionFailed }
        out.count = n
        return out
    }

    // MARK: - Depot Key

    /// The key of a depot the install takes: a depot from a DLC's own product
    /// info (`ownerApp`) is asked for under the DLC, then under the game when
    /// Steam refuses that; every other depot under the game.
    private func dlcAwareDepotKey(_ depot: SteamAppInfo.DepotInfo, app: SteamAppInfo) async throws -> Data {
        guard let owner = depot.ownerApp, owner != app.appID else {
            return try await depotKey(depotID: depot.depotID, appID: app.appID)
        }
        do {
            return try await depotKey(depotID: depot.depotID, appID: owner)
        } catch SteamError.depotKeyNotFound(_) {
            SteamLog.event("[steam-dlc] key app=\(app.appID) depot=\(depot.depotID) owner=\(owner) refused=1 retry=game")
            return try await depotKey(depotID: depot.depotID, appID: app.appID)
        }
    }

    private func depotKey(depotID: UInt32, appID: UInt32) async throws -> Data {
        if renewsDepotKeys, session.steamID != 0, session.steamID != keyAccount {
            depotKeys.removeAll()
            keyAccount = session.steamID
        }
        if let cached = depotKeys[depotID] { return cached }
        try await session.ensureConnected()

        var request = CMsgClientGetDepotDecryptionKey()
        request.depotID = depotID
        request.appID = appID

        let response = try await session.sendAndWait(
            eMsg: .clientGetDepotDecryptionKey,
            body: request.serialize(),
            responseEMsg: .clientGetDepotDecryptionKeyResponse,
            timeout: 15
        )

        let keyResponse = try CMsgClientGetDepotDecryptionKeyResponse.deserialize(from: response.body)
        // Steam only issues keys for depots this account owns.
        guard EResult(rawValue: UInt32(keyResponse.eresult))?.isSuccess == true,
              keyResponse.depotEncryptionKey.count == 32 else {
            SteamLog.event("[steam-depot] depot-key refused app=\(appID) depot=\(depotID) eresult=\(keyResponse.eresult)")
            throw SteamError.depotKeyNotFound(depotID)
        }

        depotKeys[depotID] = keyResponse.depotEncryptionKey
        return keyResponse.depotEncryptionKey
    }

    // MARK: - Manifest Request Code

    private func manifestRequestCode(depotID: UInt32, appID: UInt32, manifestGID: UInt64, branch: String? = nil) async throws -> UInt64 {
        try await session.ensureConnected()
        var encoder = ProtobufEncoder()
        encoder.writeUInt32(fieldNumber: 1, value: appID)
        encoder.writeUInt32(fieldNumber: 2, value: depotID)
        encoder.writeUInt64(fieldNumber: 3, value: manifestGID)
        // app_branch: a beta's manifest is issued under its branch.
        if let branch, branch != SteamAppInfo.publicBranch { encoder.writeString(fieldNumber: 4, value: branch) }

        // Steam can refuse for a moment (busy, rate limit): asked up to three
        // times. Without a code the content servers refuse the manifest (401).
        var eresult: Int32 = 0
        for attempt in 0..<3 {
            if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000) }
            let answer = try await session.callServiceMethodWithResult(
                method: .getManifestRequestCode,
                body: encoder.data,
                timeout: 15
            )
            eresult = answer.eresult
            var decoder = ProtobufDecoder(answer.body)
            while let tag = try decoder.readTag() {
                if tag.fieldNumber == 1 {
                    // manifest_request_code is fixed64 on the wire
                    let code = tag.wireType == .fixed64 ? try decoder.readFixed64() : try decoder.readVarint()
                    if code != 0 { return code }
                    continue
                }
                try decoder.skip(wireType: tag.wireType)
            }
            if eresult == 1 { break }  // No request code needed (older depots)
        }
        if eresult != 1 {
            SteamLog.event("[steam-depot] manifest-code refused app=\(appID) depot=\(depotID) eresult=\(eresult) tries=3")
        }
        return 0
    }

    // MARK: - CDN Discovery + Auth

    /// Content server discovery via the public Web API
    /// (IContentServerDirectoryService/GetServersForSteamPipe). No account
    /// token is attached; the directory does not require one.
    enum ServerEligibility: Equatable { case usable, noHTTPS, other }

    /// Directory fields as served by GetServersForSteamPipe: https_support
    /// ("mandatory", "optional", "unavailable"), use_as_proxy, and an optional
    /// allowed_app_ids restriction.
    nonisolated static func serverEligibility(_ server: [String: Any], appID: UInt32) -> ServerEligibility {
        if let https = (server["https_support"] as? String)?.lowercased(), https != "mandatory", https != "optional" {
            return .noHTTPS
        }
        if (server["use_as_proxy"] as? Bool) == true || (server["use_as_proxy"] as? NSNumber)?.boolValue == true {
            return .other
        }
        if let allowed = server["allowed_app_ids"] as? [Any], !allowed.isEmpty,
           !allowed.contains(where: { ($0 as? NSNumber)?.uint32Value == appID || ($0 as? String) == String(appID) }) {
            return .other
        }
        return .usable
    }

    private func contentServers(appID: UInt32) async throws -> [String] {
        var hosts: [String] = []
        do {
            // env.MADEIRA_STEAM_CELL_ID (madeira.cfg): a Steam cell id that replaces the
            // one Steam picked from the sign-in. Unset or not a number: unchanged.
            var cell = session.cellID
            if let raw = MadeiraConfig.get("env.MADEIRA_STEAM_CELL_ID"),
               let override = UInt32(raw.trimmingCharacters(in: .whitespaces)), override != 0 {
                cell = override
                SteamLog.event("[steam-cdn] cell id override \(override) (signed in as \(session.cellID))")
            }
            guard let url = URL(string: "https://api.steampowered.com/IContentServerDirectoryService/GetServersForSteamPipe/v1/?cell_id=\(cell)&max_servers=20") else {
                throw SteamError.chunkDownloadFailed("Bad content directory URL")
            }
            let (data, response) = try await Self.http.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw SteamError.chunkDownloadFailed("Content directory HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let resp = json["response"] as? [String: Any],
                  let servers = resp["servers"] as? [[String: Any]] else {
                throw SteamError.chunkDownloadFailed("Content directory returned unexpected data")
            }
            // In the directory's order. The directory marks some CDN servers
            // https_support "unavailable"; requesting them over HTTPS fails the
            // TLS handshake (NSURLError -1200). Such servers, proxy-only entries
            // and servers restricted to other apps are skipped.
            var skippedHTTP = 0, skippedOther = 0
            for server in servers {
                let host = (server["vhost"] as? String) ?? (server["host"] as? String) ?? ""
                guard Self.usableContentHost(host) else { skippedOther += 1; continue }
                switch Self.serverEligibility(server, appID: appID) {
                case .usable: break
                case .noHTTPS: skippedHTTP += 1; continue
                case .other: skippedOther += 1; continue
                }
                let entry = "https://\(host)"
                if !hosts.contains(entry) { hosts.append(entry) }
            }
            SteamLog.event("[steam-cdn] offered=\(servers.count) usable=\(hosts.count) skipped-no-https=\(skippedHTTP) skipped-other=\(skippedOther)")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            SteamLog.trace("content directory failed: \(error.localizedDescription)")
        }
        let fallback = "https://steampipe.akamaized.net"
        if !hosts.contains(fallback) { hosts.append(fallback) }
        return hosts
    }

    nonisolated static func usableContentHost(_ host: String) -> Bool {
        guard host.contains("."), !host.contains(" "), !host.contains("/"), !host.contains("*"),
              !host.contains("lancache"), !host.contains(":") else { return false }
        return host.hasSuffix(".steamcontent.com") || host.hasSuffix(".akamaized.net") ||
            host.hasSuffix(".steampipe.steamcontent.com") || host.hasSuffix(".steamstatic.com")
    }

    /// The authorization fragments for every host of a depot's pool, asked
    /// for at once rather than one round trip after another.
    private func cdnAuthFragments(depotID: UInt32, appID: UInt32, hosts: [String]) async -> [String: String] {
        await withTaskGroup(of: (String, String).self) { group in
            for host in hosts {
                group.addTask { @MainActor in (host, await self.cdnAuthFragment(depotID: depotID, appID: appID, host: host)) }
            }
            var auth: [String: String] = [:]
            for await (host, fragment) in group { auth[host] = fragment }
            return auth
        }
    }

    /// Drops every kept content-server authorization, so the next install
    /// asks Steam again (after the servers refused a download).
    func forgetAuthorization() {
        cdnAuthTokens.removeAll()
    }

    /// Unified-service GetCDNAuthToken → "?auth=…" query fragment for this
    /// depot on this host. An empty token is normal outside regional edge
    /// networks. Cached per depot and host until Steam's expiry (a failed
    /// request for a minute); `refresh` asks again whatever is cached.
    private func cdnAuthFragment(depotID: UInt32, appID: UInt32, host: String, refresh: Bool = false) async -> String {
        let cacheKey = "\(depotID)|\(host)"
        if !refresh, let cached = cdnAuthTokens[cacheKey], cached.until > Date() { return cached.fragment }

        // host_name must be the bare hostname, not the https:// URL
        let bareHost = URL(string: host)?.host ?? host

        var encoder = ProtobufEncoder()
        encoder.writeUInt32(fieldNumber: 1, value: depotID)  // depot_id = 1
        encoder.writeString(fieldNumber: 2, value: bareHost) // host_name = 2
        encoder.writeUInt32(fieldNumber: 3, value: appID)    // app_id = 3

        do {
            try await session.ensureConnected()
            let answer = try await session.callServiceMethodWithResult(
                method: .getCDNAuthToken,
                body: encoder.data,
                timeout: 10
            )
            var decoder = ProtobufDecoder(answer.body)
            var token = ""
            var expires: UInt64 = 0
            while let tag = try decoder.readTag() {
                switch tag.fieldNumber {
                case 1: token = try decoder.readString()            // token = 1
                case 2: expires = try decoder.readVarint()          // expiration_time = 2 (unix seconds)
                default: try decoder.skip(wireType: tag.wireType)
                }
            }
            let fragment = token.isEmpty ? "" : (token.hasPrefix("?") || token.hasPrefix("&") ? token : "?auth=\(token)")
            // A minute's margin before Steam's expiry; an hour when none is given;
            // a refused request (no token) is asked again after a minute.
            let now = Date()
            let until: Date
            if answer.eresult != 1 || token.isEmpty {
                until = now.addingTimeInterval(60)
            } else if expires > 0 {
                until = max(now, Date(timeIntervalSince1970: TimeInterval(expires)).addingTimeInterval(-60))
            } else {
                until = now.addingTimeInterval(3600)
            }
            if answer.eresult != 1 { SteamLog.trace("content authorization eresult=\(answer.eresult)") }
            cdnAuthTokens[cacheKey] = (fragment, until)
            return fragment
        } catch {
            SteamLog.trace("content authorization request failed; continuing without a token")
            cdnAuthTokens[cacheKey] = ("", Date().addingTimeInterval(60))
            return ""
        }
    }
}

/// Per-install content-server health. Chunks start on different servers
/// (spreading load); a server that keeps failing moves to the back of every
/// chunk's rotation, instead of each chunk rediscovering a bad server. A server
/// with only an occasional failure stays in the rotation: moving it back after
/// one failure would send every first attempt to the servers with none, and
/// since only a server that is tried can recover, the install would end up
/// on one server.
final class ContentHostHealth: @unchecked Sendable {
    /// Failures after which a server is demoted: it goes behind every server
    /// that has fewer, and the log says so.
    static let demoteAfter = 3

    private let lock = NSLock()
    private var failures: [String: Int] = [:]
    private var reported = 0
    private let rotates: Bool

    /// `rotates: false` orders by failure count first, as before: one failure
    /// sends a server behind every server with none.
    init(rotates: Bool = true) {
        self.rotates = rotates
    }

    func order(_ hosts: [String], seed: Int) -> [String] {
        guard !hosts.isEmpty else { return hosts }
        let rotated = (0..<hosts.count).map { hosts[($0 + seed) % hosts.count] }
        lock.lock(); let counts = failures; lock.unlock()
        let demoteAfter = Self.demoteAfter
        // Sort key: servers below the demotion point keep the seed rotation;
        // demoted ones follow, fewest failures first, then in rotation order.
        func key(_ entry: (offset: Int, element: String)) -> (Int, Int, Int) {
            let count = counts[entry.element] ?? 0
            if !rotates { return (count, entry.offset, 0) }
            return count >= demoteAfter ? (1, count, entry.offset) : (0, 0, entry.offset)
        }
        return rotated.enumerated()
            .sorted { key($0) < key($1) }
            .map(\.element)
    }

    func recordFailure(_ host: String, reason: String) {
        lock.lock()
        failures[host, default: 0] += 1
        let report = failures[host] == Self.demoteAfter && reported < 8
        if report { reported += 1 }
        lock.unlock()
        if report {
            let server = host.replacingOccurrences(of: "https://", with: "")
            DispatchQueue.main.async { SteamLog.event("[steam-cdn] host demoted host=\(server) reason=\(reason)") }
        }
    }

    func recordSuccess(_ host: String) {
        lock.lock()
        if let count = failures[host], count > 0 { failures[host] = count - 1 }
        lock.unlock()
    }
}

/// Append-only record of completed chunks for one depot manifest. Lines are
/// hexadecimal work-item keys. A lost tail only causes those chunks to be
/// fetched again.
final class JournalWriter {
    private let handle: FileHandle
    private var buffer = ""
    private var pending = 0

    init(url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try FileHandle(forUpdating: url)
        // A previous attempt killed mid-write can leave a partial last line;
        // start on a fresh line so the first new key is not glued onto it.
        let end = try handle.seekToEnd()
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1) != Data([0x0A]) { buffer = "x\n" }   // not a number: the cut-off key is ignored
            try handle.seekToEnd()
        }
    }

    func append(_ key: UInt64) {
        buffer += String(key, radix: 16) + "\n"
        pending += 1
        if pending >= 64 { flush() }
    }

    func flush() {
        guard !buffer.isEmpty else { return }
        // write(_:) raises an Objective-C exception on a full disk or an unplugged drive,
        // which ends the app. Lines not written: those chunks are checked again.
        do { try handle.write(contentsOf: Data(buffer.utf8)); buffer = "" } catch { buffer = "x\n" }
        pending = 0
    }

    func close() {
        flush()
        try? handle.close()
    }

    static func load(_ url: URL) -> Set<UInt64> {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var keys = Set<UInt64>()
        // Without its line end, the last line is a cut-off key.
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).dropLast() { if let key = UInt64(line, radix: 16) { keys.insert(key) } }
        return keys
    }
}

extension URL {
    /// Free bytes on the volume holding this path, or nil when unknown. The
    /// "important usage" figure is 0 or missing on external drives (exFAT and
    /// other user-space file systems), so the plain figure and statfs follow.
    /// Symlinks (drive_c/External/<name>) are resolved to the drive first.
    public var freeSpace: Int64? {
        var url = resolvingSymlinksInPath()
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        if let plain = values?.volumeAvailableCapacity, plain > 0 { return Int64(plain) }
        var info = statfs()
        if statfs(url.path, &info) == 0, info.f_bavail > 0 { return Int64(info.f_bavail) * Int64(info.f_bsize) }
        return nil
    }
}

// MARK: - Steam Workshop items

extension DepotDownloader {
    /// Downloads one Steam Workshop item stored as content (its
    /// `hcontent_file`): Valve's client keeps an app's Workshop items in the
    /// app's own depot (depot ID = app ID) unless the app names another one
    /// (`workshopDepot`), each item one manifest of it. The
    /// files go into `folder` (steamapps/workshop/content/<app>/<item>), with
    /// the same journal, check and chunk path as a game. Returns the item's
    /// size on disk. SteamWorkshop.swift writes the install record.
    func installWorkshopItem(appID: UInt32, workshopDepot: UInt32? = nil, itemID: UInt64, manifestGID: UInt64, into folder: URL,
                             journalDir: URL,
                             progress report: @escaping (SteamDownloadProgress) -> Void) async throws -> UInt64 {
        var state = SteamDownloadProgress()
        report(state)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let hosts: [String]
        if let provider = contentHosts { hosts = try await provider(appID) } else { hosts = try await contentServers(appID: appID) }
        guard !hosts.isEmpty else { throw SteamError.chunkDownloadFailed("No content servers are available.") }
        let depotID = workshopDepot ?? appID
        let key = try await depotKey(depotID: depotID, appID: appID)
        let manifest = try await fetchManifest(depotID: depotID, appID: appID, manifestGID: manifestGID, key: key, hosts: hosts)
        let pool = Array(hosts.prefix(hostPoolSize))
        let auth = await cdnAuthFragments(depotID: depotID, appID: appID, hosts: pool)
        let plan = DepotPlan(depotID: depotID, manifestGID: manifestGID, key: key, manifest: manifest, hosts: pool, auth: auth,
                             declaredSize: manifest.totalUncompressedSize, health: ContentHostHealth(rotates: rotatesContentServers), installURL: folder)
        let prepared = try await Task.detached(priority: .userInitiated) {
            try Self.prepare(plans: [plan], journalDir: journalDir)
        }.value
        state.totalBytes = prepared.totalBytes
        state.doneBytes = prepared.doneBytes
        state.phase = .downloading
        report(state)
        SteamLog.event("[steam-workshop] download begin app=\(appID) depot=\(depotID) item=\(itemID) files=\(prepared.fileCount) bytes=\(prepared.totalUncompressed)")
        if let free = folder.freeSpace, UInt64(free) < prepared.remainingUncompressed {
            throw SteamError.insufficientDiskSpace(needed: prepared.remainingUncompressed, available: UInt64(free))
        }
        try await Self.resizeFiles(prepared)
        var work = prepared.pending
        try await checkExisting(plans: [plan], prepared: prepared, work: &work, state: &state, report: report)
        let journal = try JournalWriter(url: prepared.journals[0])
        defer { journal.close() }
        let items = work[0], paths = prepared.paths[0], attempts = attemptsPerChunk, waits = offlineWaits
        let started = Date(), resumedBytes = state.doneBytes
        var lastReport = Date.distantPast
        try await withThrowingTaskGroup(of: (UInt64, UInt64).self) { group in
            var next = 0
            func enqueue() {
                guard next < items.count else { return }
                let item = items[next]; next += 1
                let chunk = plan.manifest.files[item.file].chunks[item.chunk]
                let path = paths[item.file]
                group.addTask {
                    try await Self.fetchChunk(chunk, plan: plan, path: path, attempts: attempts, seed: item.file &+ item.chunk, offlineWaits: waits)
                    return (item.key, UInt64(chunk.compressedSize))
                }
            }
            for _ in 0..<min(maxConcurrentChunks, items.count) { enqueue() }
            for try await (key, bytes) in group {
                journal.append(key)
                state.doneBytes += bytes
                let now = Date()
                if now.timeIntervalSince(lastReport) >= 0.25 {
                    lastReport = now
                    let elapsed = now.timeIntervalSince(started)
                    if elapsed > 1 { state.bytesPerSecond = Double(state.doneBytes &- resumedBytes) / elapsed }
                    report(state)
                }
                enqueue()
            }
        }
        state.phase = .finishing
        report(state)
        try? FileManager.default.removeItem(at: journalDir)
        SteamLog.event("[steam-workshop] download complete app=\(appID) item=\(itemID) bytes=\(prepared.totalUncompressed) seconds=\(Int(Date().timeIntervalSince(started)))")
        return prepared.totalUncompressed
    }
}
