// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import CryptoKit
import Foundation
import UIKit

// Amazon Games in Madeira (docs/AMAZON.md): the signed-in account's games, what is
// installed and the download queue. Shaped like the other stores (EALibrary.swift).
// The sign-in, Amazon's service and the work of one install are in SwiftAmazon/.

@MainActor final class AmazonLibrary: ObservableObject {
    static let shared = AmazonLibrary()

    /// Off with `env.MADEIRA_AMAZON = 0`.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_AMAZON", default: true) }

    @Published private(set) var signedIn = false
    @Published private(set) var accountName: String?
    @Published private(set) var owned: [AmazonGame] = []
    @Published private(set) var installed: [String: AmazonInstalledGame] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var libraryUpdated: Date?
    /// The newest build id Amazon named for each installed game.
    @Published private(set) var latestVersion: [String: String] = [:]
    @Published var error: String?

    struct Download: Equatable {
        enum Kind: String { case install, update, repair }
        enum State: Equatable { case queued, active, paused, failed(String) }
        var kind: Kind
        var state: State
        var progress = AmazonDownloadProgress()
    }
    @Published private(set) var downloads: [String: Download] = [:]
    private var queue: [String] = []
    private var active: (id: String, task: Task<Void, Never>)?
    /// A first install cancelled while it ran: its files go once its work has stopped.
    private var discarding = Set<String>()
    private var inSession = false
    private var resumeAfterSession = Set<String>()
    private var resumeAfterBackground = Set<String>()
    private var started = false
    private var timer: Timer?
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private let auth = AmazonAuth.shared

    private init() { loadInstalled() }

    var hasActiveDownload: Bool { downloads.values.contains { $0.state == .active || $0.state == .queued } }
    func game(_ id: String) -> AmazonGame? { owned.first { $0.id == id } }

    // MARK: Files

    static var drive: URL { LibraryModel.drive }
    static let installRoot = AmazonInstall.installRoot
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var cacheURL: URL { support.appendingPathComponent("amazon-library.json") }
    private static var installedURL: URL { support.appendingPathComponent("amazon-installed.json") }
    /// The installed build's file names, so an update can remove what the new build no longer has.
    private static func filesURL(_ id: String) -> URL {
        support.appendingPathComponent("amazon-files", isDirectory: true).appendingPathComponent(AmazonInstall.tag(id) + ".json")
    }
    private func folder(_ id: String) -> String? {
        installed[id]?.folder ?? game(id).map { Self.installRoot + "/" + AmazonInstall.folderName(id: id, title: $0.title) }
    }
    /// A game's folder on disk; nil for anything that is not a folder right inside C:\Amazon.
    private func folderURL(_ id: String) -> URL? {
        guard let folder = folder(id) else { return nil }
        let parts = folder.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == Self.installRoot, !["", ".", ".."].contains(parts[1]) else { return nil }
        return Self.drive.appendingPathComponent(folder, isDirectory: true)
    }
    private struct Cache: Codable { var version: Int; var updated: Date; var account: String; var games: [AmazonGame] }
    private static func accountKey(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Lifecycle

    /// Called when the library shows the Amazon section; once per app run.
    func start() {
        guard Self.enabled, !started else { return }
        started = true
        if auth.signedIn {
            signedIn = true
            accountName = auth.accountName
            loadCache()
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.beginGrace() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.endGrace(); self?.resumeFromBackground() }
        }
        if signedIn, owned.isEmpty { Task { await refreshLibrary(interactive: false) } }
    }

    private func loadCache() {
        guard let account = auth.accountID, let data = try? Data(contentsOf: Self.cacheURL), let cache = try? JSONDecoder().decode(Cache.self, from: data),
              cache.version == 1, cache.account == Self.accountKey(account) else { return }
        owned = cache.games
        libraryUpdated = cache.updated
    }

    private func writeCache() {
        guard let account = auth.accountID else { return }
        let cache = Cache(version: 1, updated: libraryUpdated ?? Date(), account: Self.accountKey(account), games: owned)
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(cache).write(to: Self.cacheURL, options: .atomic)
    }

    private func loadInstalled() {
        guard let data = try? Data(contentsOf: Self.installedURL),
              let records = try? JSONDecoder().decode([AmazonInstalledGame].self, from: data) else { return }
        installed = Dictionary(records.map { ($0.productID, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func writeInstalled() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(installed.values.sorted { $0.productID < $1.productID }).write(to: Self.installedURL, options: .atomic)
    }

    // MARK: Account

    /// Amazon's login page for this device (a fresh challenge each time).
    func loginURL() -> URL { auth.beginLogin() }

    /// The code from Amazon's login page (AmazonSignInView).
    func signIn(code: String) async throws {
        try await auth.finishLogin(code: code)
        signedIn = true
        accountName = auth.accountName
        owned = []; libraryUpdated = nil
        await refreshLibrary(interactive: true)
    }

    /// Removes the tokens and the cached list. Installed games stay and still start.
    func signOut() {
        for id in Array(downloads.keys) { pause(id) }
        auth.signOut()
        signedOut()
    }

    private func signedOut() {
        try? FileManager.default.removeItem(at: Self.cacheURL)
        signedIn = false; accountName = nil; owned = []; libraryUpdated = nil; latestVersion = [:]
    }

    private func handle(_ error: Error, context: String, report: Bool) {
        if signedIn, !auth.signedIn { signedOut() }   // Amazon no longer honours the saved sign-in
        if error is CancellationError { return }
        let reason: String
        switch error {
        case let error as AmazonAuthError: reason = error.reason
        case AmazonError.invalid(let message): reason = message
        case let error as AmazonManifestError: reason = error.localizedDescription
        default: reason = "\((error as NSError).domain) \((error as NSError).code)"
        }
        AmazonLog.event("[amazon] \(context) failed: \(reason)")
        if report { self.error = error.localizedDescription }
    }

    // MARK: Library

    func refreshLibrary(interactive: Bool = true) async {
        guard Self.enabled, signedIn, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let account = auth.accountID
        do {
            let session = try await auth.session()
            let (games, summary) = AmazonAPI.games(from: try await AmazonAPI.entitlementPages(token: session.token, serial: session.serial))
            // Signed out, or in with another account, while Amazon answered.
            guard signedIn, auth.accountID == account else { return }
            owned = games
            libraryUpdated = Date()
            writeCache()
            AmazonLog.event("[amazon] library \(summary)")
        } catch {
            handle(error, context: "library", report: interactive)
            return
        }
        await checkForUpdates(Array(installed.keys))
    }

    /// Notes the newest builds (a game shows Update when its own differs).
    func checkForUpdates(_ ids: [String]) async {
        let ids = ids.filter { installed[$0] != nil }
        guard Self.enabled, signedIn, !ids.isEmpty else { return }
        do {
            let live = try await AmazonAPI.liveVersions(ids, token: try await auth.session().token)
            guard signedIn else { return }
            for (id, version) in live where installed[id] != nil && !version.isEmpty { latestVersion[id] = version }
        } catch { handle(error, context: "update check", report: false) }
    }

    func updateAvailable(_ id: String) -> Bool {
        guard let record = installed[id], let latest = latestVersion[id] else { return false }
        return latest != record.version
    }

    /// A first install was paused or failed: its files are on disk.
    func hasPartialDownload(_ id: String) -> Bool {
        guard installed[id] == nil, let folder = folderURL(id) else { return false }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(AmazonInstall.staging).path)
    }

    /// In the working folder of a first install whose game folder was there before it: Cancel then leaves that folder.
    private static let hereBefore = "here-before"

    // MARK: Downloads

    func install(_ id: String) { enqueue(id, kind: downloads[id]?.kind ?? (installed[id] == nil ? .install : .update)) }
    func repair(_ id: String) { enqueue(id, kind: .repair) }

    private func enqueue(_ id: String, kind: Download.Kind) {
        guard signedIn else { error = AmazonAuthError.notSignedIn.localizedDescription; return }
        if queue.contains(id) { return }
        // Still running, unless it was just told to stop: then it waits for its own end and goes on.
        if let current = active, current.id == id, !current.task.isCancelled { return }
        downloads[id] = Download(kind: kind, state: .queued, progress: downloads[id]?.progress ?? AmazonDownloadProgress())
        queue.append(id)
        startTimer()
        pump()
    }

    /// Stops a download, keeping its finished files; Resume continues from them.
    func pause(_ id: String) {
        if let index = queue.firstIndex(of: id) {
            queue.remove(at: index)
            downloads[id]?.state = .paused
        }
        if let current = active, current.id == id { current.task.cancel() }
        resumeAfterSession.remove(id); resumeAfterBackground.remove(id)
    }

    /// Removes a first install's partial files; stops an update or repair without touching the installed game.
    func cancel(_ id: String) {
        pause(id)
        let kind = downloads[id]?.kind ?? .install
        downloads[id] = nil
        if active?.id == id { discarding.insert(id) } else { discard(id) }
        AmazonLog.event("[amazon-download] cancelled id=\(id) kind=\(kind.rawValue)")
    }

    private func discard(_ id: String) {
        guard let folder = folderURL(id) else { return }
        let staging = folder.appendingPathComponent(AmazonInstall.staging, isDirectory: true)
        let keep = installed[id] != nil || LibraryModel.shared.hasProgram(under: self.folder(id) ?? "") || FileManager.default.fileExists(atPath: staging.appendingPathComponent(Self.hereBefore).path)
        try? FileManager.default.removeItem(at: keep ? staging : folder)
    }

    /// Deletes the game's files and records; its library entry goes with them.
    func uninstall(_ id: String) {
        guard downloads[id] == nil, active?.id != id, installed[id] != nil else { return }
        if let folder = folderURL(id) { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.removeItem(at: Self.filesURL(id))
        installed[id] = nil; latestVersion[id] = nil
        writeInstalled()
        LibraryModel.shared.removeAmazon(productID: id)
        AmazonLog.event("[amazon] uninstalled id=\(id)")
    }

    private func pump() {
        guard active == nil, !inSession, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        downloads[id]?.state = .active
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(id)
        }
        active = (id, task)
    }

    private func run(_ id: String) async {
        let kind = downloads[id]?.kind ?? .install
        do {
            guard let game = game(id), let folder = folder(id) else {
                throw AmazonError.invalid("This game is not in the Amazon library Madeira has. Refresh the library and try again.")
            }
            let record = installed[id]
            if record == nil, !hasPartialDownload(id), let here = folderURL(id), FileManager.default.fileExists(atPath: here.path) {
                let staging = here.appendingPathComponent(AmazonInstall.staging, isDirectory: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try Data().write(to: staging.appendingPathComponent(Self.hereBefore))
            }
            let previous = (try? Data(contentsOf: Self.filesURL(id))).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            AmazonLog.event("[amazon-download] start id=\(id) kind=\(kind.rawValue)")
            let auth = self.auth
            let result = try await AmazonInstall.run(
                game, folder: folder, drive: Self.drive, installed: record != nil, previousFiles: previous,
                session: { try await auth.session().token }) { progress in
                    Task { @MainActor in
                        let library = AmazonLibrary.shared
                        if library.active?.id == id { library.downloads[id]?.progress = progress }
                    }
                }
            let finished = result.game
            installed[id] = finished
            latestVersion[id] = finished.version
            writeInstalled()
            try? FileManager.default.createDirectory(at: Self.filesURL(id).deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(result.files).write(to: Self.filesURL(id), options: .atomic)
            await LibraryModel.shared.upsertAmazon(finished, previous: record, cover: game.cover)
            queue.removeAll { $0 == id }
            discarding.remove(id)
            downloads[id] = nil
            AmazonLog.event("[amazon-download] done id=\(id) fetched=\(result.fetched) kept=\(result.kept) removed=\(result.removed)")
        } catch {
            if Task.isCancelled || error is CancellationError {
                // Resumed while it was stopping: it is in the queue again and stays "waiting".
                if downloads[id]?.state == .active { downloads[id]?.state = .paused }
                AmazonLog.event("[amazon-download] paused id=\(id)")
            } else {
                downloads[id]?.state = .failed(error.localizedDescription)
                handle(error, context: "download id=\(id)", report: false)
            }
            if discarding.remove(id) != nil { discard(id) }
        }
        active = nil
        pump()
    }

    // MARK: Sessions

    /// A game session is starting or ended: downloads pause for it and continue afterwards. Idempotent.
    func sessionChanged(active running: Bool) {
        guard running != inSession else { return }
        inSession = running
        if running {
            if let current = active, downloads[current.id] != nil, !current.task.isCancelled { resumeAfterSession.insert(current.id); current.task.cancel() }
            for id in queue { resumeAfterSession.insert(id); downloads[id]?.state = .paused }
            queue.removeAll()
            if !resumeAfterSession.isEmpty { AmazonLog.event("[amazon-download] paused for a game session count=\(resumeAfterSession.count)") }
        } else {
            let resume = resumeAfterSession.sorted()
            resumeAfterSession.removeAll()
            for id in resume where downloads[id] != nil { enqueue(id, kind: downloads[id]?.kind ?? .install) }
            pump()
        }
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
                if !self.hasActiveDownload, self.resumeAfterSession.isEmpty { self.timer?.invalidate(); self.timer = nil }
            }
        }
    }

    private func beginGrace() {
        guard hasActiveDownload, grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "Amazon download") { [weak self] in
            MainActor.assumeIsolated {
                self?.pauseForBackground()
                self?.endGrace()
            }
        }
    }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    private func pauseForBackground() {
        if let current = active, downloads[current.id] != nil, !current.task.isCancelled { resumeAfterBackground.insert(current.id); current.task.cancel() }
        for id in queue { resumeAfterBackground.insert(id); downloads[id]?.state = .paused }
        queue.removeAll()
        AmazonLog.event("[amazon-download] paused for the background count=\(resumeAfterBackground.count)")
    }

    private func resumeFromBackground() {
        let ids = resumeAfterBackground.sorted()
        resumeAfterBackground.removeAll()
        for id in ids where downloads[id] != nil { enqueue(id, kind: downloads[id]?.kind ?? .install) }
    }
}
