// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import UIKit

/// An Xbox PC / Microsoft Store game the account owns or can install via Game Pass.
struct XboxOwnedGame: Codable, Identifiable, Hashable, Sendable {
    var productId: String
    var title: String
    var cover: URL?
    var wide: URL?
    var isGamePass: Bool
    var id: String { productId }
}

/// An Xbox game Madeira installed: where and how it starts.
struct XboxInstalledGame: Codable, Sendable {
    var productId: String
    var title: String
    /// The install folder, relative to drive_c ("XboxGames/<Folder>").
    var folder: String
    /// The program, relative to the install folder, with "/" separators.
    var launchExe: String
    var installBytes: Int64
    var programPath: String { folder + "/" + launchExe }
}

struct XboxDownloadProgress: Equatable, Sendable {
    enum Phase: String, Equatable, Sendable { case preparing, downloading, finishing }
    var phase: Phase = .preparing
    var doneBytes: UInt64 = 0
    var totalBytes: UInt64 = 0
    var status: String = "Preparing…"
    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, Double(doneBytes) / Double(totalBytes))
    }
}

private struct XboxAccountPayload: Decodable {
    let puid: String
    let username: String
    let gamertag: String?
    let xuid: String?
}

private struct XboxLibraryPayload: Codable {
    let subscription: String?
    let items: [XboxOwnedGame]
    /// xbox-xsts-reason: optional Xbox tokens Xbox refused ("[xbox-auth] ..." codes, no tokens).
    let notices: [String]?
    /// (xbox-library-whole) A part of the list could not be fetched just now.
    var incomplete: Bool?
}

private struct XboxManifestPayload: Decodable {
    let title: String
    let launchExe: String
    let installBytes: UInt64
}

// BEGIN xbox-program-pick
/// The installer names a game's program from MicrosoftGame.config, and when it can't read that it takes the
/// first .exe it finds, which can be a helper (Hollow Knight: Silksong started UnityCrashHandler64.exe).
/// A helper, or a pick the config does not name, is swapped for the game's own program; any other pick is left alone.
/// Off with `env.MADEIRA_XBOX_PROGRAM_PICK = 0`.
enum XboxProgramPick {
    static func isHelper(_ path: String) -> Bool {
        let name = (path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path).lowercased()
        return ["unitycrashhandler", "crashpad_handler", "crashreport", "unins", "vc_redist", "vcredist", "dxsetup", "gamelaunchhelper"]
            .contains(where: name.hasPrefix)
    }

    static func program(in folder: URL, picked: String) -> String {
        guard SteamSignIn.flag("MADEIRA_XBOX_PROGRAM_PICK", default: true) else { return picked }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        // A program the package keeps encrypted is on disk as "<name>.xodusenc".
        let exes = names.map { $0.hasSuffix(".xodusenc") ? String($0.dropLast(9)) : $0 }
            .filter { $0.lowercased().hasSuffix(".exe") && !isHelper($0) }
        // 1. The game's own config, whatever its spelling (MicrosoftGame.Config) or text encoding.
        if let config = names.first(where: { $0.lowercased() == "microsoftgame.config" }),
           let data = try? Data(contentsOf: folder.appendingPathComponent(config)),
           let text = String(data: data, encoding: data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) ? .utf16 : .utf8) {
            let listed = executables(text)
            // (xbox-program-config) A pick the config does not name was the first .exe of the folder: Hades II got
            // F10.exe, its bug reporter. One the config names is right.
            if !isHelper(picked), listed.contains(where: { $0.caseInsensitiveCompare(picked) == .orderedSame }) { return picked }
            for name in listed where !isHelper(name) {
                let plain = folder.appendingPathComponent(name).path
                if FileManager.default.fileExists(atPath: plain) || FileManager.default.fileExists(atPath: plain + ".xodusenc") {
                    return name
                }
            }
        }
        guard isHelper(picked) else { return picked }
        // 2. A Unity game's program sits next to a folder with its name and "_Data".
        let folders = Set(names.map { $0.lowercased() })
        if let unity = exes.first(where: { folders.contains($0.lowercased().dropLast(4) + "_data") }) { return unity }
        // 3. The only program left.
        return exes.count == 1 ? exes[0] : picked
    }

    /// The Name of every <Executable> in a MicrosoftGame.config, in order, with "/" separators.
    static func executables(_ xml: String) -> [String] {
        guard let tag = try? NSRegularExpression(pattern: #"<Executable\s[^>]*?\bName\s*=\s*(?:"([^"]+)"|'([^']+)')"#) else { return [] }
        return tag.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)).compactMap { match in
            (Range(match.range(at: 1), in: xml) ?? Range(match.range(at: 2), in: xml))
                .map { xml[$0].replacingOccurrences(of: "\\", with: "/") }
        }
    }
}
// END xbox-program-pick

@MainActor final class XboxLibrary: ObservableObject {
    static let shared = XboxLibrary()

    /// Off with `env.MADEIRA_XBOX = 0`.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_XBOX", default: true) }
    /// (xbox-downloads) A stopped download goes on, a full disk is said, and downloads pause with
    /// Madeira in the background. Off: env.MADEIRA_XBOX_DOWNLOAD_SAFE = 0.
    static var downloadSafe: Bool { SteamSignIn.flag("MADEIRA_XBOX_DOWNLOAD_SAFE", default: true) }
    /// (xbox-mp-rp-slash) The store token is asked for "http://mp.microsoft.com/", as Microsoft documents it.
    /// Off: env.MADEIRA_XBOX_MP_RP_SLASH = 0 (without the slash, as in 235).
    static var mpSlash: Bool { SteamSignIn.flag("MADEIRA_XBOX_MP_RP_SLASH", default: true) }
    /// (xbox-init-background) Xbox's start-up (madeira_xodus_init) runs off the main thread at launch:
    /// 235 had a launch killed by iOS's watchdog with the main thread waiting inside it.
    /// Off: env.MADEIRA_XBOX_INIT_BACKGROUND = 0 (on the main thread, as in 235).
    static var initBackground: Bool { SteamSignIn.flag("MADEIRA_XBOX_INIT_BACKGROUND", default: true) }
    /// (xbox-saves-safe) Xbox saves are written and synced whole, and stay apart per account. The Xbox runtime in
    /// Wine and the bridge in madeira-xodus read it too. Off: env.MADEIRA_XBOX_SAVES_SAFE = 0.
    static var savesSafe: Bool { SteamSignIn.flag("MADEIRA_XBOX_SAVES_SAFE", default: true) }
    /// (xbox-launch-safe) A game that was unlocked for a start that never came is locked again before the next
    /// start, and a start that waited too long for JIT unlocks it again. Off: env.MADEIRA_XBOX_LAUNCH_SAFE = 0.
    static var launchSafe: Bool { SteamSignIn.flag("MADEIRA_XBOX_LAUNCH_SAFE", default: true) }
    /// (xbox-library-whole) Games stay in the list when a part of it could not be fetched, and a refresh that
    /// was running at a sign-out does not bring the old account's list back. Off: env.MADEIRA_XBOX_LIBRARY_WHOLE = 0.
    static var libraryWhole: Bool { SteamSignIn.flag("MADEIRA_XBOX_LIBRARY_WHOLE", default: true) }
    /// Counts sign-ins and sign-outs: a refresh belongs to the one it started in.
    private var session = 0
    /// The one start-up run in flight; every async caller awaits this same task.
    private var initTask: Task<Void, Never>?

    @Published private(set) var signedIn = false
    @Published private(set) var accountName: String?
    @Published private(set) var subscriptionName: String?
    @Published private(set) var owned: [XboxOwnedGame] = []
    @Published private(set) var installed: [String: XboxInstalledGame] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var libraryUpdated: Date?
    @Published var error: String?
    private var sessionBackedOff = false
    private var loggedBackoffOnce = false

    struct Download: Equatable {
        enum State: Equatable { case queued, active, paused, failed(String) }
        var state: State
        var progress = XboxDownloadProgress()
    }
    @Published private(set) var downloads: [String: Download] = [:]
    private var queue: [String] = []
    private var active: (id: String, task: Task<Void, Never>, cancelFlag: UnsafeMutablePointer<Int32>)?
    private var started = false
    private var xodusReady = false
    private lazy var background = SteamDownloadBackground(source: "Xbox", suffix: "xbox")

    private init() { loadInstalled() }

    var hasActiveDownload: Bool { downloads.values.contains { $0.state == .active || $0.state == .queued } }
    func game(_ productId: String) -> XboxOwnedGame? { owned.first { $0.productId == productId } }

    // MARK: Files

    static var drive: URL { LibraryModel.drive }
    static let installRoot = "XboxGames"
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var cacheURL: URL { support.appendingPathComponent("xbox-library.json") }
    private static var installedURL: URL { support.appendingPathComponent("xbox-installed.json") }

    static func safeName(_ text: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\r\n\t")
        let cleaned = text.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? "XboxGame" : cleaned
    }

    // MARK: Lifecycle & Auth

    func start() {
        guard Self.enabled, !started else { return }
        started = true
        if Self.downloadSafe { background.attach(active: { [weak self] in self?.hasActiveDownload == true },
                          pause: { [weak self] in self?.pauseForBackground() },
                          resume: { [weak self] in self?.resumeFromBackground() }) }
        relockLeftovers()
        repairPrograms()
        loadCache()
        guard Self.initBackground else {
            ensureInitialized()
            syncAuthState()
            if signedIn && owned.isEmpty {
                Task { await refreshLibrary(interactive: false) }
            }
            return
        }
        Task {
            await ensureInitializedAsync()
            // A failed background start-up must not be retried here on the main thread (syncAuthState
            // would call ensureInitialized()); the next refresh, sign-in or Play retries it off-main.
            guard xodusReady else { return }
            syncAuthState()
            if signedIn && owned.isEmpty {
                await refreshLibrary(interactive: false)
            }
        }
    }

    /// Runs madeira_xodus_init; callable from any thread (the Rust side lets one caller in at a time).
    nonisolated private static func runInit(home: String, runtime: String) -> (ok: Bool, error: String?) {
        try? FileManager.default.createDirectory(atPath: runtime, withIntermediateDirectories: true)
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = madeira_xodus_init(home, runtime, &errPtr)
        if rc == 0 { return (true, nil) }
        let msg = errPtr.map { ptr -> String in
            let s = String(cString: ptr)
            madeira_xodus_string_free(ptr)
            return s
        }
        return (false, msg)
    }

    private func applyInit(_ result: (ok: Bool, error: String?)) {
        if result.ok {
            xodusReady = true
        } else if let msg = result.error {
            LogStore.shared.log("[xbox-init] \(msg)", level: .error)
        }
    }

    /// Main-thread start-up, for the callers that can't wait (sign-in page, sign-out, launch setup).
    /// If the background run is still going, this waits for it inside madeira_xodus_init and then returns.
    func ensureInitialized() {
        guard !xodusReady else { return }
        applyInit(Self.runInit(home: NSHomeDirectory(), runtime: Self.support.path))
    }

    /// Start-up off the main thread. A refresh, sign-in or Play that comes first awaits the same run.
    func ensureInitializedAsync() async {
        guard !xodusReady else { return }
        guard Self.initBackground else { ensureInitialized(); return }
        if initTask == nil {
            let home = NSHomeDirectory(), runtime = Self.support.path
            initTask = Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) { XboxLibrary.runInit(home: home, runtime: runtime) }.value
                guard let self else { return }
                self.applyInit(result)
                if !result.ok { self.initTask = nil }   // a later caller tries again
            }
        }
        await initTask?.value
    }

    func syncAuthState() {
        ensureInitialized()
        let isSigned = madeira_xodus_is_signed_in() != 0
        signedIn = isSigned
        if isSigned, let ptr = madeira_xodus_account_json() {
            let json = String(cString: ptr)
            madeira_xodus_string_free(ptr)
            if let data = json.data(using: .utf8),
               let payload = try? JSONDecoder().decode(XboxAccountPayload.self, from: data) {
                accountName = payload.gamertag ?? payload.username
            }
        } else {
            accountName = nil
        }
    }

    func loginURL(market: String = "en-US") -> URL {
        ensureInitialized()
        if let ptr = madeira_xodus_login_url(market) {
            let str = String(cString: ptr)
            madeira_xodus_string_free(ptr)
            if let url = URL(string: str) { return url }
        }
        return URL(string: "https://login.live.com/")!
    }

    enum ExchangeResult {
        case signedIn
        case inlineAuth(URL)
    }

    func exchangeDAToken(_ daJson: String, finish: Bool) async throws -> ExchangeResult {
        await ensureInitializedAsync()
        return try await Task.detached(priority: .userInitiated) {
            var inlinePtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = madeira_xodus_exchange_da_token(daJson, finish ? 1 : 0, &inlinePtr, &errPtr)
            if rc == 0 {
                return .signedIn
            } else if rc == 1, let inlinePtr {
                let urlStr = String(cString: inlinePtr)
                madeira_xodus_string_free(inlinePtr)
                if let url = URL(string: urlStr) {
                    return .inlineAuth(url)
                }
            }
            let msg: String
            if let errPtr {
                msg = String(cString: errPtr)
                madeira_xodus_string_free(errPtr)
            } else {
                msg = "Xbox sign-in failed"
            }
            throw NSError(domain: "XboxLibrary", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }.value
    }

    func completeSignIn() async {
        session += 1
        sessionBackedOff = false
        loggedBackoffOnce = false
        syncAuthState()
        await refreshLibrary(interactive: true)
    }

    func signOut() {
        ensureInitialized()
        madeira_xodus_sign_out()
        session += 1
        signedIn = false
        sessionBackedOff = false
        loggedBackoffOnce = false
        accountName = nil
        subscriptionName = nil
        owned = []
        libraryUpdated = nil
        try? FileManager.default.removeItem(at: Self.cacheURL)
    }

    // MARK: Library

    func refreshLibrary(interactive: Bool) async {
        guard Self.enabled else { return }
        await ensureInitializedAsync()
        if Self.initBackground && !xodusReady { return }   // start-up failed; no main-thread retry
        syncAuthState()
        guard signedIn, !refreshing else { return }
        if !interactive && sessionBackedOff { return }
        if interactive {
            sessionBackedOff = false
            loggedBackoffOnce = false
        }
        refreshing = true
        let mine = session
        defer {
            refreshing = false
            // Another account signed in meanwhile, and its own refresh found this one running.
            if Self.libraryWhole, mine != session, signedIn { Task { await refreshLibrary(interactive: false) } }
        }

        let market = Locale.current.region?.identifier ?? "US"
        setenv("MADEIRA_XBOX_MP_RP_SLASH", Self.mpSlash ? "1" : "0", 1)
        setenv("MADEIRA_XBOX_LAUNCH_SAFE", Self.launchSafe ? "1" : "0", 1)
        setenv("MADEIRA_XBOX_LIBRARY_WHOLE", Self.libraryWhole ? "1" : "0", 1)
        do {
            let json = try await Task.detached(priority: .userInitiated) {
                var outPtr: UnsafeMutablePointer<CChar>?
                var errPtr: UnsafeMutablePointer<CChar>?
                let rc = madeira_xodus_fetch_library(market, &outPtr, &errPtr)
                if rc == 0, let outPtr {
                    let s = String(cString: outPtr)
                    madeira_xodus_string_free(outPtr)
                    return s
                }
                let msg = errPtr.map {
                    let s = String(cString: $0)
                    madeira_xodus_string_free($0)
                    return s
                } ?? "Failed to fetch Xbox library"
                throw NSError(domain: "XboxLibrary", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
            }.value
            if Self.libraryWhole, mine != session { return }

            if let data = json.data(using: .utf8) {
                let payload = try JSONDecoder().decode(XboxLibraryPayload.self, from: data)
                // xbox-mp-rp-slash: how many games came back (a count only), so a log shows whether the list filled.
                LogStore.shared.log("[xbox-library] games=\(payload.items.count) token-refusals=\(payload.notices?.count ?? 0)")
                for notice in payload.notices ?? [] {
                    if notice.contains("http=400") {
                        sessionBackedOff = true
                        if !loggedBackoffOnce {
                            loggedBackoffOnce = true
                            LogStore.shared.log("[xbox-library] \(notice)", level: .error)
                        }
                    } else {
                        LogStore.shared.log("[xbox-library] \(notice)", level: .error)
                    }
                }
                if Self.libraryWhole, payload.incomplete == true {
                    let fetched: Set<String> = Set(payload.items.map { $0.productId })
                    let kept = owned.filter { !fetched.contains($0.productId) }
                    LogStore.shared.log("[xbox-library] incomplete: \(kept.count) game(s) of the last list kept")
                    subscriptionName = payload.subscription ?? subscriptionName
                    owned = payload.items + kept
                } else {
                    subscriptionName = payload.subscription
                    owned = payload.items
                }
                libraryUpdated = Date()
                saveCache()
                syncAuthState()
            }
        } catch {
            if Self.libraryWhole, mine != session { return }
            if interactive {
                self.error = error.localizedDescription
            }
            let msg = error.localizedDescription
            if msg.contains("http=400") {
                sessionBackedOff = true
                if !loggedBackoffOnce {
                    loggedBackoffOnce = true
                    LogStore.shared.log("[xbox-library] \(msg)", level: .error)
                }
            } else {
                // xbox-xsts-reason: through LogStore, so the code reaches the logs players send
                // (stderr reaches madeira-log.txt only while a game runs).
                LogStore.shared.log("[xbox-library] \(msg)", level: .error)
            }
        }
    }

    // MARK: Downloads

    func install(_ productId: String) {
        guard signedIn, let game = game(productId) else { return }
        if let current = downloads[productId], current.state == .active || current.state == .queued {
            return
        }
        downloads[productId] = Download(state: .queued)
        if !queue.contains(productId) { queue.append(productId) }
        pumpQueue(titleHint: game.title)
    }

    func pause(_ productId: String) {
        if active?.id == productId, let flag = active?.cancelFlag {
            flag.pointee = 1
            active?.task.cancel()
        }
        queue.removeAll { $0 == productId }
        if var dl = downloads[productId] {
            dl.state = .paused
            downloads[productId] = dl
        }
    }

    private var resumeAfterBackground: [String] = []
    private func pauseForBackground() {
        let ids = (active.map { [$0.id] } ?? []) + queue
        for id in ids where downloads[id]?.state == .active || downloads[id]?.state == .queued {
            if !resumeAfterBackground.contains(id) { resumeAfterBackground.append(id) }
            pause(id)
        }
    }
    private func resumeFromBackground() {
        let ids = resumeAfterBackground
        resumeAfterBackground.removeAll()
        for id in ids where downloads[id]?.state == .paused { install(id) }
    }

    func cancel(_ productId: String) {
        let running = active?.id == productId ? active?.task : nil
        pause(productId)
        downloads.removeValue(forKey: productId)
        if installed[productId] == nil, let game = game(productId) {
            let folder = Self.drive.appendingPathComponent(Self.installRoot + "/" + Self.safeName(game.title))
            guard Self.downloadSafe, let running else {
                try? FileManager.default.removeItem(at: folder)
                return
            }
            // The download still writes there until it has stopped. Started again meanwhile: it goes on with the files.
            Task {
                await running.value
                guard downloads[productId] == nil, installed[productId] == nil else { return }
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    func uninstall(_ productId: String) {
        if let record = installed.removeValue(forKey: productId) {
            let folder = Self.drive.appendingPathComponent(record.folder)
            try? FileManager.default.removeItem(at: folder)
            saveInstalled()
        }
    }

    func reconcileSession() {
        // Keep auth/queue state fresh after returning from a game or background.
        if started { syncAuthState() }
        checkUnlockedSession()
    }

    // MARK: Launch licence (xbox-launch-unlock)
    //
    // After the Xodus project's `run` (GPL-3.0, github.com/xodus-gaming/xodus);
    // written for Madeira by camhawk. Files the package keeps encrypted stay
    // encrypted on disk. Each Play fetches the game's licence through the
    // signed-in Xbox account and unlocks them (madeira_xodus_prepare_launch);
    // no licence, no launch. The unlocked copies are deleted when the session
    // ends, and at the next start of the library after a crash or force quit.

    private var unlocked: Set<URL> = []
    private var unlockedSeenRunning = false
    private var unlockedSince = Date.distantPast
    private var unlockTimer: Timer?

    nonisolated static var sessionRunning: Bool {
        wine_process_is_running() != 0 || wineserver_is_running() != 0
    }

    private func installFolder(for entry: LibraryEntry) -> URL? {
        guard let pid = entry.xboxProductID, let record = installed[pid] else { return nil }
        return Self.drive.appendingPathComponent(record.folder, isDirectory: true)
    }

    /// Before Play: licence check and unlock. Throws (and leaves nothing unlocked) without a licence.
    func unlockForLaunch(_ entry: LibraryEntry) async throws {
        guard let folder = installFolder(for: entry) else { return }
        await ensureInitializedAsync()
        // An earlier start that never ran: its timer must not lock the game in the middle of this one.
        if Self.launchSafe, !unlocked.isEmpty, LibraryModel.shared.current == nil, !Self.sessionRunning {
            unlockTimer?.invalidate()
            unlockTimer = nil
            let earlier = unlocked
            unlocked = []
            await Task.detached(priority: .userInitiated) { for folder in earlier { XboxLibrary.relock(folder) } }.value
        }
        setenv("MADEIRA_XBOX_LAUNCH_SAFE", Self.launchSafe ? "1" : "0", 1)
        setenv("MADEIRA_XBOX_DOWNLOAD_SAFE", Self.downloadSafe ? "1" : "0", 1)
        let market = Locale.current.region?.identifier ?? "US"
        let path = folder.path
        try await Task.detached(priority: .userInitiated) { () throws -> Void in
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = madeira_xodus_prepare_launch(path, market, &errPtr)
            if rc == 0 { return }
            let msg = errPtr.map {
                let s = String(cString: $0)
                madeira_xodus_string_free($0)
                return s
            } ?? "Xbox licence check failed"
            throw NSError(domain: "XboxLibrary", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }.value
        if Self.launchSafe { unlocked.insert(folder) } else { unlocked = [folder] }
        unlockedSeenRunning = false
        unlockedSince = Date()
        unlockTimer?.invalidate()
        unlockTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkUnlockedSession() }
        }
    }

    /// False when the game was locked again while its start still waited for something: it is unlocked anew then.
    func isUnlocked(_ entry: LibraryEntry) -> Bool {
        guard Self.launchSafe, let folder = installFolder(for: entry) else { return true }
        return unlocked.contains(folder)
    }

    /// Locks the game again once its session has run and ended, or if it never started within 2 minutes.
    private func checkUnlockedSession() {
        guard !unlocked.isEmpty else {
            unlockTimer?.invalidate()
            unlockTimer = nil
            return
        }
        if LibraryModel.shared.current != nil || Self.sessionRunning {
            unlockedSeenRunning = true
            return
        }
        guard unlockedSeenRunning || Date().timeIntervalSince(unlockedSince) > 120 else { return }
        let folders = unlocked
        unlocked = []
        unlockTimer?.invalidate()
        unlockTimer = nil
        Task.detached(priority: .utility) { for folder in folders { XboxLibrary.relock(folder) } }
    }

    nonisolated static func relock(_ folder: URL) {
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = madeira_xodus_finish_launch(folder.path, &errPtr)
        if let errPtr {
            fputs("[xbox-launch] relock failed: \(String(cString: errPtr))\n", stderr)
            madeira_xodus_string_free(errPtr)
        } else if rc > 0 {
            fputs("[xbox-launch] relocked \(rc) file(s) in \(folder.lastPathComponent)\n", stderr)
        }
    }

    /// Leftovers of a crash or force quit: every installed game is locked again (none is running at app start).
    private func relockLeftovers() {
        guard LibraryModel.shared.current == nil, !Self.sessionRunning else { return }
        let folders = installed.values
            .map { Self.drive.appendingPathComponent($0.folder, isDirectory: true) }
            .filter { !unlocked.contains($0) }
        guard !folders.isEmpty else { return }
        Task.detached(priority: .utility) { for folder in folders { XboxLibrary.relock(folder) } }
    }

    static func clearEnvironment() {
        unsetenv("XODUS_SOCKET")
        unsetenv("MADEIRA_XBOX_IPC_PORT")
        unsetenv("MADEIRA_XBOX_IPC_KEY")
        unsetenv("MADEIRA_XBOX_SIGNED_IN")
        unsetenv("MADEIRA_XBOX_GAMERTAG")
        unsetenv("MADEIRA_XBOX_XUID")
        unsetenv("MADEIRA_XBOX_PRODUCT_ID")
    }

    func prepareLaunch(_ entry: LibraryEntry) {
        guard let product = entry.xboxProductID else { return }
        ensureInitialized()
        let runtimeDir = Self.support.path
        setenv("XDG_RUNTIME_DIR", runtimeDir, 1)
        setenv("XODUS_SOCKET", runtimeDir + "/xodus.sock", 1)
        setenv("MADEIRA_XBOX_SAVES_SAFE", Self.savesSafe ? "1" : "0", 1)
        // camhawk (Madeira): games see a signed-in Xbox user only when the player
        // really is signed in; the token bridge needs its per-run key.
        unsetenv("MADEIRA_XBOX_IPC_PORT")
        unsetenv("MADEIRA_XBOX_IPC_KEY")
        unsetenv("MADEIRA_XBOX_SIGNED_IN")
        unsetenv("MADEIRA_XBOX_GAMERTAG")
        unsetenv("MADEIRA_XBOX_XUID")
        unsetenv("MADEIRA_XBOX_PRODUCT_ID")
        guard madeira_xodus_is_signed_in() == 1 else { return }
        setenv("MADEIRA_XBOX_SIGNED_IN", "1", 1)
        setenv("MADEIRA_XBOX_PRODUCT_ID", product, 1)   // mcd2-xbox-store: which game a Store licence token is for
        let tcpPort = madeira_xodus_tcp_port()
        if tcpPort > 0, let keyPtr = madeira_xodus_ipc_key() {
            let key = String(cString: keyPtr)
            madeira_xodus_string_free(keyPtr)
            setenv("MADEIRA_XBOX_IPC_PORT", String(tcpPort), 1)
            setenv("MADEIRA_XBOX_IPC_KEY", key, 1)
        }
        if let ptr = madeira_xodus_account_json() {
            let json = String(cString: ptr)
            madeira_xodus_string_free(ptr)
            if let data = json.data(using: .utf8),
               let payload = try? JSONDecoder().decode(XboxAccountPayload.self, from: data) {
                if let gtg = payload.gamertag, !gtg.isEmpty {
                    setenv("MADEIRA_XBOX_GAMERTAG", gtg, 1)
                }
                if let xid = payload.xuid, !xid.isEmpty {
                    setenv("MADEIRA_XBOX_XUID", xid, 1)
                }
            }
        }
    }

    private func pumpQueue(titleHint: String? = nil) {
        guard active == nil, let nextId = queue.first else { return }
        queue.removeFirst()
        guard let game = game(nextId) else {
            downloads.removeValue(forKey: nextId)
            pumpQueue()
            return
        }

        let folderRel = Self.installRoot + "/" + Self.safeName(game.title)
        let destURL = Self.drive.appendingPathComponent(folderRel, isDirectory: true)
        let market = Locale.current.region?.identifier ?? "US"
        let cancelFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        cancelFlag.initialize(to: 0)

        setenv("MADEIRA_XBOX_LAUNCH_SAFE", Self.launchSafe ? "1" : "0", 1)
        setenv("MADEIRA_XBOX_DOWNLOAD_SAFE", Self.downloadSafe ? "1" : "0", 1)
        setenv("MADEIRA_XBOX_PROGRAM_PICK", SteamSignIn.flag("MADEIRA_XBOX_PROGRAM_PICK", default: true) ? "1" : "0", 1)
        downloads[nextId] = Download(state: .active, progress: XboxDownloadProgress(phase: .preparing, doneBytes: 0, totalBytes: 0, status: "Preparing…"))
        background.downloadStarted(appID: 0, name: game.title)

        let calm = Self.downloadSafe
        let task = Task {
            let result = await Task.detached(priority: .utility) { () -> Result<XboxManifestPayload, Error> in
                final class Box {
                    let id: String
                    let onDisk: Int64
                    let calm: Bool
                    private let lock = NSLock()
                    private var shown = Date.distantPast
                    init(id: String, onDisk: Int64, calm: Bool) { self.id = id; self.onDisk = onDisk; self.calm = calm }
                    /// (xbox-progress-calm) Xodus reports after every piece from the network, thousands a second on a fast line,
                    /// and each one was a job of its own for the main thread. Four a second, as in the other stores; the start
                    /// (which checks the space) and the end always. Off with env.MADEIRA_XBOX_DOWNLOAD_SAFE = 0.
                    func shows(_ done: UInt64, of total: UInt64) -> Bool {
                        guard calm else { return true }
                        lock.lock(); defer { lock.unlock() }
                        let age = Date().timeIntervalSince(shown)
                        guard done == 0 || done >= total || age >= 0.25 || age < 0 else { return false }
                        shown = Date()
                        return true
                    }
                }
                let box = Unmanaged.passRetained(Box(id: nextId, onDisk: StorageScan.size(of: destURL), calm: calm))
                defer { box.release() }

                let cb: MadeiraXodusProgressCallback = { ctx, done, total, statusPtr in
                    guard let ctx else { return }
                    let box = Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue()
                    guard box.shows(done, of: total) else { return }
                    let id = box.id, onDisk = box.onDisk
                    let status = statusPtr.map { String(cString: $0) } ?? "Downloading…"
                    Task { @MainActor in
                        guard var dl = XboxLibrary.shared.downloads[id], dl.state == .active else { return }
                        // The game's size is known once, before its first byte: a full disk would otherwise wait without end.
                        if XboxLibrary.downloadSafe, done == 0, total > 0, let free = EpicDownloader.freeSpace(at: XboxLibrary.drive),
                           UInt64(clamping: free) + UInt64(clamping: onDisk) < total {
                            dl.state = .failed("Not enough free space: this game needs \(ByteCountFormatter.string(fromByteCount: Int64(clamping: total), countStyle: .file)).")
                            XboxLibrary.shared.downloads[id] = dl
                            if XboxLibrary.shared.active?.id == id { XboxLibrary.shared.active?.cancelFlag.pointee = 1 }
                            return
                        }
                        dl.progress = XboxDownloadProgress(
                            phase: total > 0 ? .downloading : .preparing,
                            doneBytes: done,
                            totalBytes: total,
                            status: status
                        )
                        XboxLibrary.shared.downloads[id] = dl
                        XboxLibrary.shared.background.progress(doneBytes: done, totalBytes: total)
                    }
                }

                var manifestPtr: UnsafeMutablePointer<CChar>?
                var errPtr: UnsafeMutablePointer<CChar>?
                let rc = madeira_xodus_install_game(
                    nextId,
                    destURL.path,
                    market,
                    cb,
                    box.toOpaque(),
                    cancelFlag,
                    &manifestPtr,
                    &errPtr
                )
                if rc == 0, let manifestPtr {
                    let json = String(cString: manifestPtr)
                    madeira_xodus_string_free(manifestPtr)
                    if let data = json.data(using: .utf8),
                       let parsed = try? JSONDecoder().decode(XboxManifestPayload.self, from: data) {
                        return .success(parsed)
                    }
                }
                let msg = errPtr.map {
                    let s = String(cString: $0)
                    madeira_xodus_string_free($0)
                    return s
                } ?? "Xbox download failed"
                return .failure(NSError(domain: "XboxLibrary", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg]))
            }.value

            cancelFlag.deallocate()
            self.active = nil

            switch result {
            case .success where Self.downloadSafe && self.downloads[nextId] == nil && self.installed[nextId] == nil:
                // Cancelled while its last file was finished: `cancel` removes the folder.
                self.background.downloadEnded(appID: 0, name: game.title, outcome: .paused, queueEmpty: self.queue.isEmpty)
            case .success(let manifest):
                let record = XboxInstalledGame(
                    productId: nextId,
                    title: manifest.title.isEmpty ? game.title : manifest.title,
                    folder: folderRel,
                    launchExe: XboxProgramPick.program(in: destURL, picked: manifest.launchExe),
                    installBytes: Int64(manifest.installBytes)
                )
                self.installed[nextId] = record
                self.saveInstalled()
                self.downloads.removeValue(forKey: nextId)
                // Paused and started again in its last moment: it is here now.
                if Self.downloadSafe { self.queue.removeAll { $0 == nextId } }
                let entry = LibraryModel.shared.xboxEntry(record)
                LibraryModel.shared.save(entry)
                self.background.downloadEnded(appID: 0, name: game.title, outcome: .completed, queueEmpty: self.queue.isEmpty)
            case .failure(let err):
                let outcome: SteamDownloadBackground.Outcome
                // Cancelled (no row left), paused, or already waiting again: only a running download can fail.
                if self.downloads[nextId]?.state == .active {
                    self.downloads[nextId] = Download(state: .failed(err.localizedDescription))
                    outcome = .failed(err.localizedDescription)
                } else {
                    outcome = .paused
                }
                self.background.downloadEnded(appID: 0, name: game.title, outcome: outcome, queueEmpty: self.queue.isEmpty)
            }
            self.pumpQueue()
        }

        active = (nextId, task, cancelFlag)
    }

    // MARK: Persistence

    private func loadCache() {
        guard let data = try? Data(contentsOf: Self.cacheURL) else { return }
        if let payload = try? JSONDecoder().decode(XboxLibraryPayload.self, from: data) {
            subscriptionName = payload.subscription
            owned = payload.items
        } else if let items = try? JSONDecoder().decode([XboxOwnedGame].self, from: data) {
            owned = items
        }
    }

    private func saveCache() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        let payload = XboxLibraryPayload(subscription: subscriptionName, items: owned, notices: nil)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: Self.cacheURL, options: .atomic)
        }
    }

    private func loadInstalled() {
        guard let data = try? Data(contentsOf: Self.installedURL),
              let records = try? JSONDecoder().decode([String: XboxInstalledGame].self, from: data) else { return }
        installed = records
    }

    /// (xbox-program-pick) Games already installed with a helper as their program get the right one.
    private func repairPrograms() {
        for (pid, record) in installed {
            let folder = Self.drive.appendingPathComponent(record.folder, isDirectory: true)
            let exe = XboxProgramPick.program(in: folder, picked: record.launchExe)
            guard exe != record.launchExe else { continue }
            var fixed = record
            fixed.launchExe = exe
            installed[pid] = fixed
            // A program the player chose by hand stays.
            if LibraryModel.shared.entries.contains(where: { $0.xboxProductID == pid && $0.relativePath == record.programPath }) {
                LibraryModel.shared.save(LibraryModel.shared.xboxEntry(fixed))
            }
            saveInstalled()
        }
    }

    private func saveInstalled() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(installed) {
            try? data.write(to: Self.installedURL, options: .atomic)
        }
    }
}
