import SwiftUI
import UniformTypeIdentifiers
import UIKit
import BackgroundTasks

/// (folder-pick-open) The signing tool gave this copy an App ID that differs from its bundle ID. iOS checks a picked
/// folder's grant against the App ID, but the picker hands it the bundle ID: the grant is refused and Open does nothing.
/// While a folder picker of ours is open on such a copy, the picker is told the App ID this copy is really signed with.
/// Nothing is hooked on any other copy. Off: env.MADEIRA_FOLDER_PICK_ID = 0.
/// From BCD by thebcd69 (thebcd69/bcd-games, ExternalGamesPicker.swift), GPL-3.0-only with the additional terms in
/// LICENSE-BCD.md; shortened for Madeira 2026-12-24.
@MainActor enum FolderPickIdentity {
    nonisolated(unsafe) private static var open = false
    private static var hooked = false

    /// The App ID to name, or nil when the two agree, the App ID is a wildcard, or the profile can't be read.
    nonisolated static func target(appID: String?, bundleID: String?) -> String? {
        guard let appID, let bundleID, !appID.isEmpty, !bundleID.isEmpty, !appID.hasSuffix("*"), appID != bundleID else { return nil }
        return appID
    }

    /// (folder-pick-signed) The App ID in the program's own signature is what iOS checks the grant against. The profile is
    /// only the second choice: some signing tools leave none in the app, and a wildcard profile names no App ID.
    nonisolated static func signedAppID(signature: [String: Any]?, profile: String?) -> String? {
        let full = signature?["application-identifier"] as? String
        // "ABCDE12345.com.example.app": the App ID is what follows the team.
        let own = full?.split(separator: ".", maxSplits: 1).dropFirst().first.map(String.init)
        if let own, !own.isEmpty, !own.hasSuffix("*") { return own }
        return profile
    }

    static func begin() {
        let bundleID = Bundle.main.bundleIdentifier
        guard MadeiraConfig.flag("MADEIRA_FOLDER_PICK_ID") else { return }
        let signature = MadeiraConfig.flag("MADEIRA_FOLDER_PICK_SIGNED") ? BuiltinVPN.signing.app.signed : nil
        let profile = SigningProfile.embedded?.appIdentifier
        guard let appID = target(appID: signedAppID(signature: signature, profile: profile), bundleID: bundleID) else {
            // No identifier is named: which of the two could be read, so a report shows why nothing was changed.
            LogStore.shared.log("[folder-pick] picker opened as iOS builds it: signature App ID \(signature?["application-identifier"] == nil ? "not read" : "read"), profile App ID \(profile == nil ? "not read" : "read"); a difference from the bundle ID would have been corrected")
            return
        }
        if !hooked { hooked = hook(appID: appID, bundleID: bundleID ?? "") }
        open = hooked
        LogStore.shared.log("[folder-pick] this copy's App ID differs from its bundle ID; the picker is told the App ID: \(hooked ? "yes" : "no, iOS has no such setting here")")
    }

    static func end() { open = false }

    private static func hook(appID: String, bundleID: String) -> Bool {
        let name = NSSelectorFromString("setHostIdentifier:")
        guard let type = NSClassFromString("DOCConfiguration"), let method = class_getInstanceMethod(type, name) else { return false }
        typealias Setter = @convention(c) (AnyObject, Selector, NSString?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let block: @convention(block) (AnyObject, NSString?) -> Void = { object, host in
            let ours = open && (host == nil || host! as String == bundleID)
            original(object, name, ours ? appID as NSString : host)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        return true
    }
}

/// Folders the user picked outside the app, usually on a USB or SSD drive.
///
/// iOS only lets the app reach them through the folder picker. The picked URL
/// is kept as a bookmark in Documents/madeira-external.json, and on every launch
/// (before the wineserver starts) each one is opened again and linked into the
/// prefix twice: as drive_c/External/<name>, so the library and the executable
/// browser work unchanged, and as dosdevices/<letter>:, so Windows lists it as a
/// drive. A folder whose drive is not plugged in is left out until next time.
struct ExternalFolder: Codable, Identifiable {
    var id = UUID()
    var name: String
    var letter: String
    var bookmark: Data
    /// Madeira's Steam downloads go to <folder>/SteamLibrary on this drive.
    var steamInstalls: Bool? = nil
    var libraryID: String? = nil
}

final class ExternalDrives: ObservableObject {
    static let shared = ExternalDrives()
    @Published private(set) var folders: [ExternalFolder] = []
    /// Folders opened this launch, by id, with the path they resolved to.
    @Published private(set) var mounted: [UUID: URL] = [:]
    /// The note shown after adding a folder where no Steam library was found.
    @Published var steamNote: String?

    private static var store: URL { LibraryModel.documents.appendingPathComponent("madeira-external.json") }
    static var linkRoot: URL { MadeiraDock.drive.appendingPathComponent("External", isDirectory: true) }
    private static var dosdevices: URL { MadeiraDock.prefix.appendingPathComponent("dosdevices", isDirectory: true) }

    /// Steam libraries (drive_c-relative steamapps folders) on the drives opened
    /// this launch, and the one Steam downloads go to. Read from any thread
    /// (MadeiraDock.games runs off the main thread), so kept behind a lock.
    private static let lock = NSLock()
    private static var libraries: [String] = []
    private static var installTarget: String?
    private static var installMissing: String?
    private static var opened: [String: (root: URL, identity: String?)] = [:]
    /// When each opened root last passed validateRoot (a directory read and a
    /// marker-file read on the drive). A drive busy with a download can take
    /// seconds to answer, and the Steam cloud check asked on the main thread
    /// (iOS killed Madeira for that, 0x8BADF00D, Nov 17). Only callers that pass
    /// `cached: true` (read-only Steam cloud lookups) reuse a pass, for 30 s.
    /// Off with `env.MADEIRA_EXTERNAL_VERIFY_CACHE = 0`.
    private static var verifiedAt: [String: Date] = [:]
    private static let verifyCacheSeconds: TimeInterval = 30
    private var loadFailure: Error?
    static var steamLibraries: [String] { lock.lock(); defer { lock.unlock() }; return libraries }
    /// The library Madeira's Steam downloads go to, or nil for drive_c's own.
    static var steamInstallLibrary: String? { lock.lock(); defer { lock.unlock() }; return installTarget }
    /// The name of the drive Steam downloads go to when it is not connected.
    static var steamInstallMissing: String? { lock.lock(); defer { lock.unlock() }; return installMissing }
    /// Where Steam libraries are looked for inside a picked folder.
    private static let libraryFolders = ["", "SteamLibrary", "Steam", "Program Files (x86)/Steam", "Program Files/Steam"]

    private init() {
        do {
            let data = try Data(contentsOf: Self.store)
            guard data.count <= 32 << 20 else { throw ExternalStorageError.invalidRecord }
            let list = try JSONDecoder().decode([ExternalFolder].self, from: data)
            try Self.validate(list)
            folders = list
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { }
        catch { loadFailure = error; LogStore.shared.log("[external] saved registrations could not be read; files kept") }
    }

    private static func validate(_ list: [ExternalFolder]) throws {
        guard list.count <= 22, Set(list.map(\.id)).count == list.count,
              list.filter({ $0.steamInstalls == true }).count <= 1,
              Set(list.map { $0.name.lowercased() }).count == list.count,
              Set(list.map(\.letter)).count == list.count else { throw ExternalStorageError.invalidRecord }
        for folder in list {
            guard try ExternalStoragePath.components(folder.name) == [folder.name],
                  folder.letter.count == 1, "defghijklmnopqrstuvwxy".contains(folder.letter),
                  !folder.bookmark.isEmpty, folder.bookmark.count <= 1 << 20,
                  folder.libraryID == nil || UUID(uuidString: folder.libraryID!) != nil else { throw ExternalStorageError.invalidRecord }
        }
    }

    private func save(_ list: [ExternalFolder]) throws {
        if let loadFailure { throw loadFailure }
        try Self.validate(list)
        try JSONEncoder().encode(list).write(to: Self.store, options: .atomic)
        onMain { self.folders = list }
    }

    /// 183 review fix (external-launch-async): mountAll and add now run on their own threads, and SwiftUI must see
    /// @Published changes on the main thread. Runs `f` there (at once when already on it). Never called with
    /// openGate held by the main thread: with the switch on, the main thread never takes openGate.
    private func onMain(_ f: () -> Void) {
        if Thread.isMainThread { f() } else { DispatchQueue.main.sync(execute: f) }
    }

    private func publishOpened() {
        onMain {
            let next = Dictionary(uniqueKeysWithValues: self.folders.compactMap { folder in
                self.mounted[folder.id].map { (folder.name, (root: $0, identity: folder.libraryID)) }
            })
            Self.lock.lock(); Self.opened = next; Self.verifiedAt = [:]; Self.lock.unlock()
        }
    }

    static func externalRoot(for relative: String, cached: Bool = false) throws -> (root: URL, identity: String?)? {
        guard let name = driveName(library: relative) else { return nil }
        lock.lock(); let folder = opened[name]; lock.unlock()
        guard let folder else { throw ExternalStorageError.unavailable }
        let cacheOn = cached && MadeiraConfig.flag("MADEIRA_EXTERNAL_VERIFY_CACHE")
        if cacheOn {
            lock.lock(); let at = verifiedAt[folder.root.path]; lock.unlock()
            if let at, Date().timeIntervalSince(at) < verifyCacheSeconds { return folder }
        }
        try validateRoot(folder.root, identity: folder.identity)
        if cacheOn { lock.lock(); verifiedAt[folder.root.path] = Date(); lock.unlock() }
        return folder
    }

    // MARK: external-validate-stat
    // Dec 6 2026, build 190, iPad16,8: 0x8BADF00D (scene watchdog) with the exFAT drive plugged in. The crash report shows
    // madeira.external-mount-launch inside __getattrlist <- URL.resourceValues <- validateRoot holding CoreServices'
    // MountInfo lock, and the main thread plus 4 other threads (a cache write, cover-cache trim, crash-report scan,
    // scene persistence) all waiting on that lock in MountInfoPrepare. URL resource values take that process-wide lock;
    // plain stat()/lstat() do not, so a stuck drive now blocks only the thread that asked about it.
    // Off: env.MADEIRA_EXTERNAL_STAT_VALIDATE = 0 (the old URL calls).
    static var statValidate: Bool { MadeiraConfig.flag("MADEIRA_EXTERNAL_STAT_VALIDATE") }

    private static func validateRoot(_ root: URL, identity: String?, forceStat: Bool = false) throws {
        if statValidate || forceStat {
            var info = stat()
            guard stat(root.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw ExternalStorageError.unavailable }
        } else {
            guard try root.checkResourceIsReachable(),
                  try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw ExternalStorageError.unavailable }
        }
        if let identity { try ExternalStorageIdentity.verify(identity, root: root, useStat: statValidate || forceStat) }
    }

    static func nativeURL(_ relative: String, write: Bool = false, cached: Bool = false) throws -> URL {
        _ = try ExternalStoragePath.components(relative)
        guard let external = try externalRoot(for: relative, cached: cached) else { return MadeiraDock.drive.appendingPathComponent(relative) }
        if write, try external.root.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly == true {
            throw CocoaError(.fileWriteVolumeReadOnly)
        }
        let parts = try ExternalStoragePath.components(relative)
        return parts.count == 2 ? external.root : try ExternalStoragePath.native(parts.dropFirst(2).joined(separator: "/"), root: external.root)
    }

    // MARK: external-launch-async
    // Opening a saved drive (bookmark resolve, reachability read, marker read, Steam scan) talks to the FileProvider daemon
    // and can block for good when it does not answer. On 0.2.182 it ran on the main thread at launch (MadeiraApp onAppear)
    // and iOS killed Madeira: 0x8BADF00D, scene-create watchdog, 19.6 s (iPad16,8, Nov 29 21:54 MT).
    // env.MADEIRA_EXTERNAL_LAUNCH_ASYNC = 0 restores the old calls on the main thread.
    static var launchAsync: Bool { MadeiraConfig.flag("MADEIRA_EXTERNAL_LAUNCH_ASYNC") }
    private static let openGate = NSLock()
    private static let gateSeconds: TimeInterval = 12
    private static let addSeconds: TimeInterval = 20

    /// Launch: opens the saved drives on their own thread and returns at once. A drive that answers late shows up when it does
    /// (mountAll ends by refreshing the Steam lists); one that never answers only stays "Not connected".
    @MainActor static func mountAllAtLaunch() {
        let mount = { ExternalDrives.shared.mountAll() }
        let thread = Thread { mount() }
        thread.name = "madeira.external-mount-launch"
        thread.qualityOfService = .userInitiated
        thread.start()
        startLateWatch()
    }

    /// The folder picker's result: the same add(), off the main thread, and `done` runs on the main thread once, with the
    /// error (or nil), after the add ends or after 20 s, whichever comes first. A timed-out add may still finish later.
    @MainActor static func addAtPick(_ url: URL, done: @escaping @MainActor (Error?) -> Void) {
        final class Once: @unchecked Sendable { let l = NSLock(); var fired = false
            var isDone: Bool { l.lock(); defer { l.unlock() }; return fired }
            func fire() -> Bool { l.lock(); defer { l.unlock() }; if fired { return false }; fired = true; return true } }
        let once = Once()
        let finish: @Sendable (Error?) -> Void = { error in
            guard once.fire() else { return }
            Task { @MainActor in done(error) }
        }
        let work = { try ExternalDrives.shared.add(url) }
        let thread = Thread { do { try work(); finish(nil) } catch { finish(error) } }
        thread.name = "madeira.external-add"
        thread.qualityOfService = .userInitiated
        thread.start()
        DispatchQueue.global().asyncAfter(deadline: .now() + addSeconds) {
            guard !once.isDone else { return }
            LogStore.shared.log("[external] adding the drive is taking over 20 s; waiting no longer", level: .error)
            finish(LibraryError.message("The drive did not answer in time. Check the drive and try again."))
        }
    }

    /// Opens every saved folder and refreshes the links. Safe to call again; it
    /// must run before the wineserver starts for Windows to list the drives.
    /// (drive-choice-kept) A drive can take a while to answer, and Settings is open meanwhile: what the player changed there
    /// since (where Steam games go, a drive that was removed) stays. Off: env.MADEIRA_DRIVE_CHOICE_KEPT = 0.
    @MainActor func mountAll() {
        guard loadFailure == nil, wine_process_is_running() == 0 else { return }
        // MADEIRA (external-launch-async): one open or add at a time, and a caller never waits behind a stuck one for good.
        let gated = Self.launchAsync
        if gated {
            guard Self.openGate.lock(before: Date().addingTimeInterval(Self.gateSeconds)) else {
                LogStore.shared.log("[external] another drive open is still stuck; skipped this one", level: .error); return
            }
        }
        defer { if gated { Self.openGate.unlock() } }
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.linkRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.dosdevices, withIntermediateDirectories: true)
        let kept = MadeiraConfig.flag("MADEIRA_DRIVE_CHOICE_KEPT")
        var next: [ExternalFolder] = [], fresh: [UUID: Data] = [:]
        onMain { next = self.folders }
        for (i, folder) in next.enumerated() {
            LogStore.shared.log("[external] \(folder.name): checking")         // external-mount-wait: before validateRoot of an already-open drive
            if let root = mounted[folder.id], (try? Self.validateRoot(root, identity: folder.libraryID)) != nil { continue }
            onMain { self.mounted.removeValue(forKey: folder.id)?.stopAccessingSecurityScopedResource() }
            LogStore.shared.log("[external] \(folder.name): opening")          // external-mount-wait: shows where a stuck open stops
            var openStep = "saved bookmark"   // (play-drive-message) which part of the open failed, for the log line below
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: folder.bookmark, bookmarkDataIsStale: &stale)
                openStep = "access"
                guard url.startAccessingSecurityScopedResource() else { throw ExternalStorageError.unavailable }
                do {
                    openStep = "folder check"
                    try Self.validateRoot(url, identity: folder.libraryID)
                    openStep = "link"
                    try link(folder, to: url, owned: true)
                    openStep = "bookmark refresh"
                    if stale { next[i].bookmark = try url.bookmarkData(); fresh[folder.id] = next[i].bookmark }
                    var registered = true
                    onMain {
                        registered = !kept || self.folders.contains { $0.id == folder.id }
                        if registered { self.mounted[folder.id] = url }
                    }
                    guard registered else { url.stopAccessingSecurityScopedResource(); unlink(folder); continue }
                    Self.setProblem(nil, for: folder.name)
                    LogStore.shared.log("[external] \(folder.name): opened")
                } catch { url.stopAccessingSecurityScopedResource(); throw error }
            } catch {
                noteFailure(folder, error, step: openStep)
                unlink(folder)
            }
        }
        do {
            if kept {
                var failed: Error?
                onMain {
                    var now = self.folders
                    for i in now.indices { if let bookmark = fresh[now[i].id] { now[i].bookmark = bookmark } }
                    if !fresh.isEmpty { do { try self.save(now) } catch { failed = error } }
                }
                if let failed { throw failed }
            } else { try save(next) }
        } catch { LogStore.shared.log("[external] bookmark refresh could not be saved") }
        LogStore.shared.log("[external] links done; listing Steam libraries")
        publishOpened()
        refreshSteam()
        // This runs on the drive's own thread; the Steam models belong to the main thread.
        Task { @MainActor in SteamOwnedLibrary.shared.externalStorageReconnected() }
        // external-launch-async: this ran after the first screen was built, so tell the Steam list to look again.
        if gated { Task { @MainActor in SteamGamesModel.shared.refresh() } }
    }

    // MARK: external-late-drives
    // Saved drives were opened at app start and inside the Wine start only, so one plugged in after Madeira opened stayed
    // "Not connected" and Play failed until Madeira was restarted. The saved bookmark does work once the drive is there:
    // two player logs (0.2.216, 0.2.225) show "unavailable" at app start and "opened" for the same folder in the same run.
    // iOS tells an app nothing when a drive is mounted (Apple, forums thread 773970), so a missing drive is tried again
    // every few seconds while Madeira is on screen, on coming back to Madeira, on Play and at the start of a Steam download.
    // Nothing here runs on the main thread or while a game runs. On by default: env.MADEIRA_EXTERNAL_LATE_DRIVES = 0 turns all of it off.
    static var lateDrives: Bool { launchAsync && MadeiraConfig.flag("MADEIRA_EXTERNAL_LATE_DRIVES") }
    private static let lateEvery: TimeInterval = 5
    private static let lateWait: TimeInterval = 10

    /// Why a saved folder is not open: its drive is not there, or iOS refused the folder.
    enum Problem { case absent, refused }
    private static var problems: [String: Problem] = [:]      // by folder name, behind `lock`
    private static func setProblem(_ problem: Problem?, for name: String) { lock.lock(); problems[name] = problem; lock.unlock() }
    private static func problem(_ name: String) -> Problem? { lock.lock(); defer { lock.unlock() }; return problems[name] }

    /// NSFileProviderErrorDomain -2001 is what every unplugged drive gives ("No valid file provider found with identifier
    /// com.apple.filesystems.UserFS.FileProvider"); a folder missing from the drive that is there gives a no-such-file error.
    static func classify(_ error: Error) -> Problem {
        let e = error as NSError
        if e.domain == "NSFileProviderErrorDomain", e.code == -2001 { return .absent }
        if e.domain == NSCocoaErrorDomain, [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code) { return .absent }
        return .refused
    }

    /// The last failure logged per folder, so trying again every few seconds adds no line. Only touched behind openGate.
    private var lastFailure: [UUID: String] = [:]
    private func noteFailure(_ folder: ExternalFolder, _ error: Error, step: String, late: Bool = false) {
        Self.setProblem(Self.classify(error), for: folder.name)
        let e = error as NSError
        var codes = "\(e.domain) \(e.code)"
        if let under = e.userInfo[NSUnderlyingErrorKey] as? NSError { codes += " < \(under.domain) \(under.code)" }
        let line = "\(folder.name) unavailable: \(error.localizedDescription) (failed at: \(step); \(codes))"
        if late, lastFailure[folder.id] == line { return }
        lastFailure[folder.id] = line
        LogStore.shared.log("[external] " + line)
    }

    /// Opens saved folders that are not open. A folder that was open and whose drive went away is closed first. Off the main
    /// thread only. `ids`: only these folders (nil: all). Returns false when it did not get its turn (another open is stuck).
    @discardableResult
    private func openLate(_ ids: Set<UUID>?, why: String, wait: TimeInterval) -> Bool {
        guard loadFailure == nil, wine_process_is_running() == 0, wineserver_is_running() == 0 else { return true }
        // A named drive that is open and answers needs no turn: another drive's stuck open must not hold it up.
        var saved: [ExternalFolder] = [], open: [UUID: URL] = [:]
        if let ids {
            onMain { open = self.mounted }
            if ids.allSatisfy({ open[$0].map(Self.answers) ?? false }) { return true }
        }
        guard Self.openGate.lock(before: Date().addingTimeInterval(wait)) else { return false }
        defer { Self.openGate.unlock() }
        onMain { saved = self.folders; open = self.mounted }
        var changed = false
        for folder in saved where ids?.contains(folder.id) ?? true {
            if let root = open[folder.id] {
                if Self.answers(root) { continue }
                LogStore.shared.log("[external] \(folder.name): its drive went away")
                onMain { self.mounted.removeValue(forKey: folder.id)?.stopAccessingSecurityScopedResource() }
                unlink(folder); changed = true
            }
            if openOneLate(folder, why: why) { changed = true }
        }
        guard changed else { return true }
        publishOpened()
        refreshSteam()
        Task { @MainActor in
            SteamOwnedLibrary.shared.externalStorageReconnected()
            SteamGamesModel.shared.refresh()
        }
        return true
    }

    private static func answers(_ root: URL) -> Bool { var info = stat(); return stat(root.path, &info) == 0 }

    private func openOneLate(_ folder: ExternalFolder, why: String) -> Bool {
        var step = "saved bookmark"
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: folder.bookmark, bookmarkDataIsStale: &stale)
            step = "access"
            guard url.startAccessingSecurityScopedResource() else { throw ExternalStorageError.unavailable }
            do {
                step = "folder check"
                try Self.validateRoot(url, identity: folder.libraryID, forceStat: true)
                step = "link"
                try link(folder, to: url, owned: true)
            } catch { url.stopAccessingSecurityScopedResource(); throw error }
            let fresh = stale ? try? url.bookmarkData() : nil
            var kept = false
            onMain {
                // Removed in Settings meanwhile: leave it closed.
                guard let i = self.folders.firstIndex(where: { $0.id == folder.id }) else { return }
                kept = true
                self.mounted[folder.id] = url
                if let fresh { var next = self.folders; next[i].bookmark = fresh; try? self.save(next) }
            }
            guard kept else { url.stopAccessingSecurityScopedResource(); unlink(folder); return false }
            Self.setProblem(nil, for: folder.name)
            lastFailure[folder.id] = nil
            // refreshSteam dropped this drive's two-level search result while it was away: take back the saved one.
            if deepCache[folder.id] == nil,
               let known = (UserDefaults.standard.dictionary(forKey: Self.deepKey) as? [String: [String]])?[folder.id.uuidString] {
                deepCache[folder.id] = (known, .distantPast)
            }
            LogStore.shared.log("[external] \(folder.name): opened late (\(why))")
            return true
        } catch {
            noteFailure(folder, error, step: step, late: true)
            unlink(folder)
            return false
        }
    }

    @MainActor private static var lateBusy = false
    @MainActor private static var lateTimer: Timer?
    @MainActor private static func startLateWatch() {
        guard lateDrives, lateTimer == nil else { return }
        _ = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { tryLate(onlyAbsent: false, why: "back in Madeira") }
        }
        let timer = Timer.scheduledTimer(withTimeInterval: lateEvery, repeats: true) { _ in
            MainActor.assumeIsolated { tryLate(onlyAbsent: true, why: "plugged in") }
        }
        timer.tolerance = 2
        lateTimer = timer
    }

    /// One try in the background; none while the last one is still at it, a game runs or a game is being moved.
    @MainActor private static func tryLate(onlyAbsent: Bool, why: String) {
        let drives = ExternalDrives.shared
        guard !drives.folders.isEmpty, !lateBusy, UIApplication.shared.applicationState == .active,
              wine_process_is_running() == 0, wineserver_is_running() == 0, GameMover.shared.moving == nil, lateDrives else { return }
        var ids: Set<UUID>?
        if onlyAbsent {
            let waiting = Set(drives.folders.filter { drives.mounted[$0.id] == nil && problem($0.name) == .absent }.map(\.id))
            guard !waiting.isEmpty else { return }
            ids = waiting
        }
        lateBusy = true
        lateThread { drives.openLate(ids, why: why, wait: 1) } done: { _ in lateBusy = false }
    }

    private static func lateThread(_ work: @escaping () -> Bool, done: @escaping @MainActor (Bool) -> Void) {
        let thread = Thread { let ok = work(); Task { @MainActor in done(ok) } }
        thread.name = "madeira.external-late"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Opens the drive that `library` ("External/<name>/...") is on when it is not open, then says what is wrong with it, or nil
    /// when it is open. Waits 10 s at most; a stuck open goes on by itself.
    @MainActor static func openNow(_ library: String, why: String) async -> String? {
        guard lateDrives, let name = driveName(library: library), wine_process_is_running() == 0, wineserver_is_running() == 0,
              let id = shared.folders.first(where: { $0.name == name })?.id else { return nil }
        let late = L("%@ did not answer in time. Check the drive and try again.")
        let answered: Bool = await withCheckedContinuation { continuation in
            var waiting = true
            let finish: @MainActor (Bool) -> Void = { ok in
                guard waiting else { return }
                waiting = false; continuation.resume(returning: ok)
            }
            lateThread({ shared.openLate([id], why: why, wait: lateWait) }, done: finish)
            Task { @MainActor in try? await Task.sleep(nanoseconds: UInt64(lateWait * 1_000_000_000)); finish(false) }
        }
        if shared.mounted[id] != nil, answered { return nil }
        guard answered else { return String(format: late, name) }
        if problem(name) == .refused {
            return String(format: L("iOS did not let Madeira open %@. In Settings › External drives, tap Add drive or folder and pick the same folder again. Its games stay in the library."), name)
        }
        return String(format: L("%@ isn't connected. Connect it, then try again."), name)
    }

    /// The folder picked is one already saved that is not open (its marker file says so): give that one the new access, so its
    /// name, drive letter and library games go on working, instead of adding it a second time as "<name> 2". Behind openGate.
    private func reopenPicked(_ url: URL, bookmark: Data) throws -> Bool {
        guard Self.lateDrives, let i = folders.firstIndex(where: { folder in
            guard let id = folder.libraryID, !(mounted[folder.id].map(Self.answers) ?? false) else { return false }
            return (try? ExternalStorageIdentity.verify(id, root: url)) != nil
        }) else { return false }
        var next = folders
        next[i].bookmark = bookmark
        let folder = next[i]
        try link(folder, to: url, owned: true)
        do { try save(next) } catch { unlink(folder); throw error }
        onMain {
            self.mounted[folder.id]?.stopAccessingSecurityScopedResource()      // open before its drive was unplugged
            self.mounted[folder.id] = url; self.lastPicked = folder.id
        }
        Self.setProblem(nil, for: folder.name)
        lastFailure[folder.id] = nil
        publishOpened()
        refreshSteam()
        LogStore.shared.log("[external] \(folder.name): the same folder was picked again; opened with the new access")
        return true
    }
    /// The folder the last Add drive or folder ended with: a new one, or a saved one picked again.
    private(set) var lastPicked: UUID?

    /// Finds the Steam libraries on the opened drives, makes the chosen download
    /// folder, and lists them all in the Steam client's libraryfolders.vdf so
    /// Valve's client (started by Madeira Dock) can start their games.
    func refreshSteam() {
        let fm = FileManager.default
        var found: [String] = [], target: String?, missing: String?
        var deepOnes: Set<String> = []          // libraries from the two-level search: kept out of the log loop below (no disk read)
        loadDeepCacheOnce()
        for folder in folders {
            if folder.steamInstalls == true { target = "External/\(folder.name)/SteamLibrary/steamapps" }
            guard mounted[folder.id] != nil, Self.isConnected(folder.name) else {
                if folder.steamInstalls == true { missing = folder.name }
                deepCache[folder.id] = nil          // a drive that is not here has no libraries to keep
                continue
            }
            if folder.steamInstalls == true {
                do {
                    let common = try Self.nativeURL("External/\(folder.name)/SteamLibrary/steamapps/common", write: true)
                    try fm.createDirectory(at: common, withIntermediateDirectories: true)
                } catch { missing = folder.name }
            }
            for sub in Self.libraryFolders {
                let apps = sub.isEmpty ? "steamapps" : sub + "/steamapps"
                var isDir: ObjCBool = false
                if let appsURL = try? Self.nativeURL("External/\(folder.name)/" + apps),
                   fm.fileExists(atPath: appsURL.path, isDirectory: &isDir), isDir.boolValue {
                    found.append("External/\(folder.name)/" + apps)
                }
            }
            // The folder holds none of the usual libraries: a search one and two folders down for a real "steamapps"
            // (a drive added from its root, or from a folder above Steam's) runs OFF the main thread; this pass only reads its
            // kept result. env.MADEIRA_EXTERNAL_DEEP_SEARCH = 0 turns the search and its alert off.
            // It runs for every folder (a library Madeira made itself, SteamLibrary, must not hide the others), and its result
            // is kept until a newer successful search replaces it, so a refresh in between never drops those games.
            if Self.deepSearchOn {
                let cached = deepCache[folder.id]
                if cached.map({ Date().timeIntervalSince($0.at) > Self.deepRecheckAfter }) ?? true { startDeepSearch(folder) }
                let usual = found.filter { $0.hasPrefix("External/\(folder.name)/") }
                for path in cached?.libraries ?? [] {
                    let full = "External/\(folder.name)/" + path
                    // Not one the usual places already gave, and not inside one of them.
                    if usual.contains(where: { $0.caseInsensitiveCompare(full) == .orderedSame }) { continue }
                    // A usual library at the folder's top (External/<name>/steamapps) is the one pair already allowed beside others.
                    let rootDir = "External/\(folder.name)/".lowercased()
                    if usual.contains(where: { u in
                        let dir = String(u.dropLast("steamapps".count)).lowercased()
                        return dir != rootDir && full.lowercased().hasPrefix(dir)
                    }) { continue }
                    found.append(full); deepOnes.insert(full)
                }
            }
        }
        // What each drive library holds, to tell a moved game's state from the log.
        for library in found where !deepOnes.contains(library) {
            let apps = MadeiraDock.drive.appendingPathComponent(library)
            let records = ((try? fm.contentsOfDirectory(atPath: apps.path)) ?? []).filter { $0.hasPrefix("appmanifest_") }
            let folders = (try? fm.contentsOfDirectory(atPath: apps.appendingPathComponent("common").path)) ?? []
            LogStore.shared.log("[external] \(library) records=\(records.count) folders=\(folders.sorted().joined(separator: "|"))")
        }
        Self.lock.lock(); Self.libraries = found; Self.installTarget = target; Self.installMissing = missing; Self.lock.unlock()
        Self.listInSteamClient(found.map { String($0.dropLast("/steamapps".count)) })
        LogStore.shared.log("[external] steam libraries=\(found.count) install=\(target ?? "drive_c")")
    }

    // MARK: Two-level Steam library search (off the main thread)

    static var deepSearchOn: Bool { MadeiraConfig.flag("MADEIRA_EXTERNAL_DEEP_SEARCH", fallback: true) }
    /// A search result is re-made (off the main thread, which also drops a library that went away) when it is older than this.
    private static let deepRecheckAfter: TimeInterval = 20
    /// Result of the last successful search per folder (libraries relative to the folder; empty = looked, found none).
    /// A failed read never replaces it (a drive that is busy for a moment must not make its games vanish); it is dropped
    /// when the folder is removed or unmounted.
    private var deepCache: [UUID: (libraries: [String], at: Date)] = [:]
    private var deepRunning: Set<UUID> = []
    /// Folders just added whose "no Steam games" note has not been decided yet, and the ones already told (once each).
    private var notePending: Set<UUID> = []
    private var noteGiven: Set<UUID> = []

    /// The last search results are kept in UserDefaults (no drive read), so the first scan after a launch already lists those
    /// libraries; they count as old, so a new search starts at once and replaces them.
    private static let deepKey = "madeiraExternalDeepLibraries.v1"
    private var deepLoaded = false
    private func loadDeepCacheOnce() {
        guard !deepLoaded else { return }
        deepLoaded = true
        guard let stored = UserDefaults.standard.dictionary(forKey: Self.deepKey) as? [String: [String]] else { return }
        for (key, libraries) in stored { if let id = UUID(uuidString: key) { deepCache[id] = (libraries, .distantPast) } }
    }
    private func saveDeepCache() {
        var stored: [String: [String]] = [:]
        for (id, value) in deepCache where !value.libraries.isEmpty { stored[id.uuidString] = value.libraries }
        UserDefaults.standard.set(stored, forKey: Self.deepKey)
    }

    private func startDeepSearch(_ folder: ExternalFolder) {
        guard !deepRunning.contains(folder.id) else { return }
        deepRunning.insert(folder.id)
        let id = folder.id, name = folder.name
        let previous = deepCache[id]?.libraries ?? []
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.deepSearch(name: name, previous: previous)
            await MainActor.run { self?.finishDeepSearch(id: id, name: name, result: result) }
        }
    }

    @MainActor private func finishDeepSearch(id: UUID, name: String, result: (libraries: [String], checked: Int, failed: Int)?) {
        deepRunning.remove(id)
        let decide = notePending.remove(id) != nil          // the note is decided once, by the first search that ends
        guard folders.contains(where: { $0.id == id && $0.name == name }), mounted[id] != nil else { deepCache[id] = nil; return }
        guard let result else {
            // The drive could not be read at all: the last good result stays, and nothing is searched again before the next refresh.
            LogStore.shared.log("[external] \(name): the two-level search could not read the drive; the last result is kept")
            return
        }
        var libraries = result.libraries
        if result.failed > 0 {
            // Some folders could not be read: keep what was known before, so a library in one of them is not lost.
            for old in deepCache[id]?.libraries ?? [] where !libraries.contains(old) { libraries.append(old) }
        }
        let before = deepCache[id]?.libraries
        deepCache[id] = (libraries, Date())
        saveDeepCache()
        if before != libraries {
            LogStore.shared.log("[external] \(name): two-level search for 'steamapps' looked in \(result.checked) places (\(result.failed) unreadable), found \(libraries.isEmpty ? "none" : libraries.joined(separator: ", "))")
            refreshSteam()
            SteamGamesModel.shared.refresh()
        }
        guard decide, libraries.isEmpty, result.failed == 0, !noteGiven.contains(id) else { return }
        // After the picker and the Find games sheet have closed: an alert shown now can be dropped. Re-checked then.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard Self.deepSearchOn, !self.noteGiven.contains(id),
                  let folder = self.folders.first(where: { $0.id == id }), self.mounted[id] != nil,
                  let cached = self.deepCache[id], cached.libraries.isEmpty,
                  !Self.steamLibraries.contains(where: { $0.hasPrefix("External/\(folder.name)/") }) else { return }
            self.noteGiven.insert(id)
            self.steamNote = String(format: L("No Steam games found in '%@'. If your Steam games are on this drive, remove it and add the folder that contains 'steamapps'."), folder.name)
        }
    }

    /// Words in a folder name that mark a copy rather than a live library.
    private static let copyWords: Set<String> = ["backup", "backups", "bak", "old", "copy", "trash", "recycle", "archive", "archived"]
    private static func looksLikeCopy(_ name: String) -> Bool {
        name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { copyWords.contains(String($0)) }
    }
    /// Folders no library is looked for in (hidden, the recycle bin, system folders).
    private static func skipped(_ name: String) -> Bool {
        name.hasPrefix(".") || name.hasPrefix("$") || name.contains(":") || ["system volume information", "lost+found", "found.000", "common", "recovery"].contains(name.lowercased())
    }

    /// The libraries one and two folders below External/<name>, or nil when the folder itself cannot be read; a folder below that
    /// cannot be read is skipped and counted in `failed`. Disk reads: off the main thread only.
    /// A library is a plain Steam one: a folder called steamapps that holds a "common" folder and an appmanifest_*.acf, in a path
    /// whose names do not say backup/old/copy/trash. Never a library and one inside it. No cap on how many folders are looked at.
    nonisolated private static func deepSearch(name: String, previous: [String]) -> (libraries: [String], checked: Int, failed: Int)? {
        let fm = FileManager.default
        guard let root = try? nativeURL("External/\(name)"), let top = try? fm.contentsOfDirectory(atPath: root.path) else { return nil }
        func folderNames(_ url: URL) -> [String]? {
            guard let names = try? fm.contentsOfDirectory(atPath: url.path) else { return nil }
            return names.sorted().filter { child in
                var isDir: ObjCBool = false
                return !skipped(child) && fm.fileExists(atPath: url.appendingPathComponent(child).path, isDirectory: &isDir) && isDir.boolValue
            }
        }
        var libraries: [String] = [], checked = 0, failed = 0
        for first in top.sorted() where !skipped(first) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.appendingPathComponent(first).path, isDirectory: &isDir), isDir.boolValue else { continue }
            let seconds: [String] = folderNames(root.appendingPathComponent(first)) ?? { failed += 1; return [] }()
            for path in [first + "/steamapps"] + seconds.map({ first + "/" + $0 + "/steamapps" }) {
                checked += 1
                if path.split(separator: "/").contains(where: { looksLikeCopy(String($0)) }) { continue }
                let url = root.appendingPathComponent(path)
                var apps: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &apps), apps.boolValue else { continue }
                guard let inside = try? fm.contentsOfDirectory(atPath: url.path) else { failed += 1; continue }
                var common: ObjCBool = false
                guard inside.contains(where: { $0.hasPrefix("appmanifest_") && $0.hasSuffix(".acf") }),
                      fm.fileExists(atPath: url.appendingPathComponent("common").path, isDirectory: &common), common.boolValue else { continue }
                if libraries.contains(where: { path.hasPrefix($0.dropLast("steamapps".count)) }) { continue }
                libraries.append(path)
            }
        }
        // A library found last time and not now: it is dropped only when it is really gone. A stat that failed for another
        // reason (the drive hiccuped) counts as unreadable, which keeps it.
        for old in previous where !libraries.contains(old) {
            do { _ = try fm.attributesOfItem(atPath: root.appendingPathComponent(old).path) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { continue }
            catch { failed += 1 }
        }
        return (libraries, checked, failed)
    }

    /// Adds `C:\<folder>` entries for the libraries Valve's client does not list yet, and
    /// drops a leftover External entry above one of them (ExternalSteamLibraries.staleParents).
    /// Both of the client's libraryfolders.vdf files are written: config/ is the one Valve's
    /// client reads, steamapps/ its copy (the same pair Big Picture's ml2230 writes).
    private static func listInSteamClient(_ relative: [String]) {
        guard !relative.isEmpty else { return }
        let paths = [SteamRuntimeFiles.relativeRoot] + relative
        // DJMAX RESPECT V (Sentry Nov 16, 0.2.26): a drive held a library at its top (SteamLibrary_Win) and Madeira's
        // own one inside it (SteamLibrary_Win/SteamLibrary); both were written, but Valve's client later listed only the
        // top one and the game in the inner one stopped with code 41. Log such pairs so the next report shows whether
        // the client dropped the inner library (cause not proven).
        // env.MADEIRA_EXTERNAL_NESTED_LOG = 0 turns the line off.
        for outer in relative where MadeiraConfig.flag("MADEIRA_EXTERNAL_NESTED_LOG", fallback: true) {
            for inner in relative where inner.hasPrefix(outer + "/") {
                LogStore.shared.log("[external] nested libraries: C:\\\(outer.replacingOccurrences(of: "/", with: "\\")) holds C:\\\(inner.replacingOccurrences(of: "/", with: "\\")); both are listed in libraryfolders.vdf")
            }
        }
        // Drive libraries: a leftover entry above a drive's Steam library (C:\External\steam
        // when the games are in C:\External\steam\SteamLibrary) is removed from Steam's
        // libraryfolders.vdf, so Valve's client lists the real library and Dock does not stop
        // with code 41. 0 keeps every entry.
        let prune = MadeiraConfig.flag("MADEIRA_EXTERNAL_PRUNE_PARENT_LIBRARIES", fallback: true)
        // Drive libraries: Madeira also lists them in Steam's config/libraryfolders.vdf (the
        // file Valve's client reads), when it exists, beside steamapps/libraryfolders.vdf.
        // 0 writes steamapps/ only.
        let subfolders = MadeiraConfig.flag("MADEIRA_EXTERNAL_STEAM_CONFIG_VDF", fallback: true) ? ["config", "steamapps"] : ["steamapps"]
        for sub in subfolders {
            let vdf = MadeiraDock.drive.appendingPathComponent(SteamRuntimeFiles.relativeRoot + "/" + sub + "/libraryfolders.vdf")
            do {
                let existing: Data?
                do { existing = try Data(contentsOf: vdf) }
                catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { existing = nil }
                // config/ is Valve's own: only an existing one is updated, never created.
                if sub == "config" && existing == nil { continue }
                let data = try ExternalSteamLibraries.add(paths: paths, to: existing, pruneParents: prune)
                guard data != existing else { continue }
                try FileManager.default.createDirectory(at: vdf.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: vdf, options: .atomic)
                LogStore.shared.log("[external] \(sub)/libraryfolders.vdf updated (libraries=\(relative.count) prune=\(prune ? 1 : 0))")
            } catch { LogStore.shared.log("[external] Steam \(sub) library metadata was kept: \(error.localizedDescription)") }
        }
    }

    /// "External/<name>/..." -> "<name>", or nil for drive_c.
    static func driveName(library: String) -> String? {
        let parts = library.split(separator: "/", maxSplits: 2).map(String.init)
        return parts.count >= 2 && parts[0] == "External" ? parts[1] : nil
    }
    static func isConnected(_ name: String) -> Bool {
        (try? externalRoot(for: "External/" + name)) != nil
    }
    /// (this-device-name) What the player's own device is called in place lists: This iPad on an
    /// iPad, This iPhone on an iPhone. Read from the model identifier (utsname), so it works off
    /// the main actor too. env.MADEIRA_THIS_DEVICE_NAME = 0 keeps This iPhone everywhere.
    static let thisDevice: String = {
        guard MadeiraConfig.flag("MADEIRA_THIS_DEVICE_NAME") else { return "This iPhone" }
        return L(CompatReport.device.hasPrefix("iPad") ? "This iPad" : "This iPhone")
    }()
    /// Places a Steam game can be installed or moved to: this device's own
    /// library and <folder>/SteamLibrary on each connected drive.
    var steamTargets: [(name: String, library: String)] {
        [(ExternalDrives.thisDevice, SteamInstallPaths.libraryRelative)] + folders.filter { mounted[$0.id] != nil }
            .map { ($0.name, "External/\($0.name)/SteamLibrary/steamapps") }
    }
    /// Places a non-Steam game can be moved to: drive_c/Games, or <folder>/Games.
    var gameTargets: [(name: String, root: String)] {
        [(ExternalDrives.thisDevice, "Games")] + folders.filter { mounted[$0.id] != nil }.map { ($0.name, "External/\($0.name)/Games") }
    }

    /// Sends Madeira's Steam downloads to this folder (nil: back to drive_c).
    func setSteamInstalls(_ id: UUID?) {
        var next = folders
        for i in next.indices { next[i].steamInstalls = next[i].id == id ? true : nil }
        do { try save(next); refreshSteam() }
        catch { LogStore.shared.log("[external] install target was not changed: \(error.localizedDescription)") }
    }

    /// Adds a folder picked with the folder picker and links it right away.
    func add(_ url: URL) throws {
        if let loadFailure { throw loadFailure }
        guard wine_process_is_running() == 0 else { throw LibraryError.message("Close the running game before adding a drive.") }
        let gated = Self.launchAsync
        if gated {
            guard Self.openGate.lock(before: Date().addingTimeInterval(Self.gateSeconds)) else {
                throw LibraryError.message("Another drive is still opening. Try again in a moment.")
            }
        }
        defer { if gated { Self.openGate.unlock() } }
        guard url.startAccessingSecurityScopedResource() else { throw LibraryError.message("Madeira could not open that folder.") }
        let bookmark: Data
        do { bookmark = try url.bookmarkData() } catch { url.stopAccessingSecurityScopedResource(); throw error }
        do { if try reopenPicked(url, bookmark: bookmark) { return } } catch { url.stopAccessingSecurityScopedResource(); throw error }
        let used = Set(folders.map(\.letter))
        guard let letter = "defghijklmnopqrstuvwxy".map(String.init).first(where: {
            !used.contains($0) && (try? FileManager.default.attributesOfItem(atPath: Self.dosdevices.appendingPathComponent($0 + ":").path)) == nil
        }) else {
            url.stopAccessingSecurityScopedResource()
            throw LibraryError.message("No free drive letters.")
        }
        var name = url.lastPathComponent.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined()
        if name.isEmpty { name = "Drive" }
        let base = name; var n = 2
        while folders.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { name = "\(base) \(n)"; n += 1 }
        var folder = ExternalFolder(name: name, letter: letter, bookmark: bookmark)
        do {
            guard !mounted.values.contains(where: { $0.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() }) else {
                throw LibraryError.message("That folder is already registered.")
            }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey, .volumeIsLocalKey, .volumeIsReadOnlyKey])
            guard values.isDirectory == true, values.isUbiquitousItem != true, values.volumeIsLocal == true else {
                throw LibraryError.message("Choose a folder on a local USB or SSD drive.")
            }
            if values.volumeIsReadOnly != true { folder.libraryID = try ExternalStorageIdentity.register(root: url) }
            try Self.validate(folders + [folder])
            try link(folder, to: url, owned: false)
            do { try save(folders + [folder]) } catch { unlink(folder); throw error }
            onMain { self.mounted[folder.id] = url; self.lastPicked = folder.id }
        } catch { url.stopAccessingSecurityScopedResource(); throw error }
        publishOpened()
        // The two-level search (off the main thread) decides, when it ends, whether this folder gets a "no Steam games" note.
        if Self.deepSearchOn { onMain { _ = self.notePending.insert(folder.id) } }
        refreshSteam()
        LogStore.shared.log("[external] added \(letter.uppercased()): \(name) -> \(url.path)")
    }

    /// Forgets a folder. Its files stay on the drive; the library entries that
    /// start programs on it (and its Steam games' entries) are removed.
    @MainActor func remove(_ id: UUID) {
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        guard wine_process_is_running() == 0, GameMover.shared.moving == nil,
              SteamOwnedLibrary.shared.moveBlocker("external") == nil else {
            LogStore.shared.log("[external] drive kept while a game, download or cloud operation uses storage")
            return
        }
        do { try save(folders.filter { $0.id != id }) }
        catch { LogStore.shared.log("[external] drive registration could not be removed"); return }
        let prefix = "External/\(folder.name)/"
        let library = LibraryModel.shared
        for entry in library.entries where entry.relativePath.hasPrefix(prefix) {
            if let appID = entry.steamAppID { library.removeSteam(appID: appID) } else { library.remove(entry.id) }
        }
        unlink(folder)
        mounted.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
        deepCache[id] = nil; notePending.remove(id); saveDeepCache()
        publishOpened()
        refreshSteam()
        Task { @MainActor in SteamGamesModel.shared.refresh() }
        LogStore.shared.log("[external] removed \(folder.name)")
    }

    private func link(_ folder: ExternalFolder, to url: URL, owned: Bool) throws {
        let fm = FileManager.default
        for container in [Self.linkRoot, Self.dosdevices] {
            try fm.createDirectory(at: container, withIntermediateDirectories: true)
            guard try fm.attributesOfItem(atPath: container.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw ExternalStorageError.mappingConflict
            }
        }
        let links = [Self.linkRoot.appendingPathComponent(folder.name), Self.dosdevices.appendingPathComponent(folder.letter + ":")]
        for path in links { try ExternalStorageMapping.validate(path, root: url, owned: owned) }
        for path in links { try ExternalStorageMapping.replace(path, root: url, owned: owned) }
    }

    private func unlink(_ folder: ExternalFolder) {
        // Only links are removed, never what they point at.
        for path in [Self.linkRoot.appendingPathComponent(folder.name).path,
                     Self.dosdevices.appendingPathComponent(folder.letter + ":").path] {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil { try? FileManager.default.removeItem(atPath: path) }
        }
    }

    /// The real roots of the folders opened this launch.
    var roots: [(name: String, path: String)] {
        folders.compactMap { f in mounted[f.id].map { (f.name, $0.resolvingSymlinksInPath().path) } }
    }
}

/// Games already on an external folder: the programs that look like a game's
/// own executable, a few folders deep. Steam libraries are left to Steam.
enum ExternalGameScan {
    private static let skipNames = ["unins", "setup", "install", "redist", "vcredist", "vc_redist", "dxsetup", "directx",
                                    "dotnet", "crash", "report", "update", "patch", "launcherhelper", "helper", "cef",
                                    "touchup", "easyanticheat", "battleye", "ue4prereq", "prereq", "config", "settings"]
    private static let skipFolders: Set<String> = ["steamapps", "_commonredist", "commonredist", "redist",
                                                   "redistributables", "directx", "dotnet", "vcredist", "__installer", "windows", "system32",
                                                   "$recycle.bin", "system volume information", "engine", "node_modules"]

    /// (hunt-lists-drives) On by default. Off: env.MADEIRA_HUNT_LISTS_DRIVES = 0.
    static var fixed: Bool { MadeiraConfig.flag("MADEIRA_HUNT_LISTS_DRIVES") }

    /// (external-scan-games) A game that only starts like a helper ("CrashBandicoot4.exe") is listed, and so is one in a
    /// folder called Windows, as Unreal's own packaging names it. Off: env.MADEIRA_EXTERNAL_SCAN_GAMES = 0.
    private static let careful = MadeiraConfig.flag("MADEIRA_EXTERNAL_SCAN_GAMES")
    private static let crashTools = ["report", "handler", "pad", "send", "dump", "logger", "upload", "client", "catch", "monitor", "service", "sight", "rpt"]

    /// Whether a program's name (lower case) is that of a helper, not of a game.
    static func isHelper(_ name: String) -> Bool {
        // (hunt-lists-drives) UnityCrashHandler64.exe: the word is in the middle.
        if fixed, crashTools.contains(where: { name.contains("crash" + $0) }) { return true }
        return skipNames.contains { skip in
            if careful, skip == "crash", !crashTools.contains(where: { name.contains($0) }), name != "crash.exe" { return false }
            return name.hasPrefix(skip) || name.contains("_" + skip) || name.contains("-" + skip)
        }
    }

    /// (hunt-lists-drives) The game's folder to name an entry after, past Binaries/Win64, bin and the like; nil when the
    /// program is in none of its own.
    static func title(_ url: URL, root: URL) -> String? {
        let relative = "games/" + url.path.dropFirst(root.path.count + 1)        // "games": gameFolder stops there
        var folder = GameMover.gameFolder(relative)
        // Unreal: <game>/<Project>/Binaries/Win64, with <game>/Engine beside <Project>.
        let above = (folder as NSString).deletingLastPathComponent
        if relative.lowercased().contains("/binaries/"), above.contains("/"),
           FileManager.default.fileExists(atPath: root.appendingPathComponent(above.dropFirst(6) + "/Engine").path) { folder = above }
        return folder.contains("/") ? (folder as NSString).lastPathComponent : nil
    }

    /// Every subfolder is searched, within a budget of folders and time so a
    /// huge drive still returns.
    static func scan(_ root: URL) -> [URL] {
        var found: [URL] = [], budget = Budget()
        walk(root, depth: 40, into: &found, budget: &budget)
        return found
    }

    private static func isWindowsItself(_ folder: URL) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains { $0.lowercased() == "system32" }
    }

    private struct Budget { var folders = 0; let deadline = Date().addingTimeInterval(20) }

    private static func walk(_ folder: URL, depth: Int, into found: inout [URL], budget: inout Budget) {
        budget.folders += 1
        guard found.count < 1000, budget.folders < 50_000, Date() < budget.deadline, let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) else { return }
        for item in items.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let name = item.lastPathComponent.lowercased()
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let skipped = skipFolders.contains(name) && !(careful && name == "windows" && !isWindowsItself(item))
                if depth > 0, !skipped, !item.isSymlink { walk(item, depth: depth - 1, into: &found, budget: &budget) }
            } else if item.pathExtension.lowercased() == "exe", !isHelper(name) {
                found.append(item)
            }
        }
    }
}

private extension URL {
    var isSymlink: Bool { (try? resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true }
}

/// Lists the games found on one external folder and adds the chosen ones.
struct ExternalGamesSheet: View {
    let folder: ExternalFolder
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = LibraryModel.shared
    @State private var found: [URL]?
    @State private var chosen: Set<URL> = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let found {
                    if found.isEmpty { Text("No games found. Steam games on this drive show up in the Steam section.").foregroundStyle(.secondary) }
                    ForEach(found, id: \.self) { url in
                        let added = isAdded(url)
                        Button { if chosen.contains(url) { chosen.remove(url) } else { chosen.insert(url) } } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(url.deletingPathExtension().lastPathComponent)
                                    Text(String(url.path.dropFirst(root.path.count + 1))).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if added { Text("Added").foregroundStyle(.secondary) }
                                else if chosen.contains(url) { Image(systemName: "checkmark") }
                            }
                        }
                        .disabled(added)
                    }
                } else {
                    HStack { ProgressView(); Text("Looking for games") }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(folder.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Add \(chosen.count)") { add() }.disabled(chosen.isEmpty) }
            }
        }
        .task {
            let root = root
            found = await Task.detached(priority: .userInitiated) { ExternalGameScan.scan(root) }.value
        }
    }

    private func isAdded(_ url: URL) -> Bool {
        guard let relative = LibraryModel.relativeToDrive(url) else { return false }
        return library.entries.contains { $0.relativePath.caseInsensitiveCompare(relative) == .orderedSame }
    }

    private func add() {
        var failed: [String] = []
        for url in chosen.sorted(by: { $0.path < $1.path }) {
            do {
                var entry = try LibraryModel.inspect(url)
                // A program's own name is often generic: use its folder's.
                let parent = url.deletingLastPathComponent()
                if ExternalGameScan.fixed { entry.title = ExternalGameScan.title(url, root: root) ?? entry.title }
                else if parent.path != root.path { entry.title = parent.lastPathComponent }
                library.save(entry)
            } catch { failed.append(url.lastPathComponent + ": " + error.localizedDescription) }
        }
        LogStore.shared.log("[external] added games=\(chosen.count - failed.count) from \(folder.name)")
        if failed.isEmpty { dismiss() } else { error = failed.joined(separator: "\n"); chosen = [] }
    }
}

/// Settings › External drives.
struct ExternalDrivesSection: View {
    @ObservedObject private var drives = ExternalDrives.shared
    @State private var picking = false
    @State private var adding = false
    @State private var error: String?
    @State private var scanning: ExternalFolder?
    /// The drive whose own row opened Find games; nil: Add drive or folder.
    @State private var scanRow: UUID?
    @State private var removing: ExternalFolder?

    var body: some View {
        Group {
            // The dialogs and the sheet go on ONE view (a modifier on the Group would attach them to both):
            // the page's Form (SettingsPages.swift), as a Section is several views too (PresentOnce).
            drivesSection.presents(!PresentOnce.on) { $0.batchMoveDialogs() }
            BatchMoveSection()      // BatchMove.swift: Move Games… and Move All Games to <drive>…
        }
    }

    private var drivesSection: some View {
        Section {
            ForEach(drives.folders) { folder in
                HStack {
                    Text(folder.letter.uppercased() + ":").font(.body.monospaced())
                    Text(folder.name)
                    Spacer()
                    Text(drives.mounted[folder.id] == nil ? "Not connected" : "Connected").foregroundStyle(.secondary)
                }
                .swipeActions { Button("Remove", role: .destructive) { removing = folder } }
                if drives.mounted[folder.id] != nil {
                    Button("Find games on \(folder.name)") { scanRow = folder.id; scanning = folder }
                        .padRow("drive-scan-\(folder.id.uuidString)") { scanRow = folder.id; scanning = folder }
                        .presents(PresentOnce.on) { $0.sheet(item: scan(from: folder.id)) { scanSheet($0) } }
                }
            }
            Button("Add drive or folder") { FolderPickIdentity.begin(); picking = true }
                .disabled(adding)
                .padRow("drive-add") { FolderPickIdentity.begin(); picking = true }
                .presents(PresentOnce.on) { driveImporter($0).sheet(item: scan(from: nil)) { scanSheet($0) } }
            if !drives.folders.isEmpty {
                let target = Binding<UUID?>(
                    get: { drives.folders.first { $0.steamInstalls == true }?.id },
                    set: { drives.setSteamInstalls($0) })
                Picker("Install Steam games on", selection: target) {
                    Text(L(ExternalDrives.thisDevice)).tag(UUID?.none)
                    ForEach(drives.folders) { Text($0.name).tag(UUID?.some($0.id)) }
                }
                .padPicker("drive-steam-target", target, [UUID?.none] + drives.folders.map { UUID?.some($0.id) })
            }

            if adding { HStack { ProgressView(); Text("Opening the drive…") } }
            if let error { Text(error).foregroundStyle(.red) }
        } header: { Text("External drives") } footer: {
            Text("Pick a folder on a USB or SSD drive, or a whole drive that already has games on it. Windows sees it as a drive letter and as C:\\External\\<name>. Find games adds the games on it to the library; Steam libraries on it (steamapps or SteamLibrary) show up in the Steam section. Install Steam games on picks where new Steam downloads go by default (each install can still pick another place); on a drive they go into <name>\\SteamLibrary. Unplugging the drive while a game runs will close it. Restart Madeira after adding a folder for Windows to list the new drive.")
        }
        .onChange(of: picking) { _, now in if !now { FolderPickIdentity.end() } }
        .presents(!PresentOnce.on) { driveImporter($0) }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { folder in
            Button("Remove", role: .destructive) { drives.remove(folder.id) }
        } message: { _ in
            Text("Madeira forgets this drive and removes its games from the library. The files on the drive are kept.")
        }
        .presents(!PresentOnce.on) { $0.sheet(item: $scanning) { scanSheet($0) } }
    }

    /// The folder picker of "Add drive or folder", on that row (PresentOnce).
    private func driveImporter(_ row: some View) -> some View {
        row
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            // external-launch-async: adding talks to the drive (bookmark, marker file, Steam scan); off the main thread, 20 s at most.
            guard ExternalDrives.launchAsync else {
                do {
                    try drives.add(try result.get()); error = nil
                    SteamGamesModel.shared.refresh()
                    scanRow = nil; scanning = drives.folders.last
                } catch { self.error = error.localizedDescription }
                return
            }
            let url: URL
            do { url = try result.get() } catch { self.error = error.localizedDescription; return }
            error = nil; adding = true
            ExternalDrives.addAtPick(url) { failure in
                adding = false
                if let failure { self.error = failure.localizedDescription; return }
                SteamGamesModel.shared.refresh()
                // Offer the games already on it.
                scanRow = nil; scanning = drives.folders.first { $0.id == drives.lastPicked } ?? drives.folders.last
            }
        }
    }
    /// Find games: on the row that asked (a drive's own, or Add drive after adding one).
    private func scan(from row: UUID?) -> Binding<ExternalFolder?> {
        Binding(get: { scanRow == row ? scanning : nil }, set: { if $0 != nil || scanRow == row { scanning = $0 } })
    }
    @ViewBuilder private func scanSheet(_ folder: ExternalFolder) -> some View {
        if let root = drives.mounted[folder.id] { ExternalGamesSheet(folder: folder, root: root.resolvingSymlinksInPath()) }
    }
}

/// Moves an installed game between this device and external drives: copies
/// it, checks the copy, then deletes the original. A failed or cancelled move
/// removes the partial copy and leaves the original as it was.
@MainActor final class GameMover: ObservableObject {
    static let shared = GameMover()
    /// The entry being moved, and how far along (0...1).
    @Published private(set) var moving: UUID?
    @Published private(set) var progress = 0.0
    /// What the move is doing, and bytes copied of the total with the copy speed (move-speed).
    enum Stage: Sendable { case copying, checking, removing }
    @Published private(set) var stage = Stage.copying
    @Published private(set) var copiedBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var bytesPerSecond: Double = 0
    /// (time, bytes copied) from the last few seconds, for the speed.
    private var speedSamples: [(Date, Int64)] = []
    /// Counts moves, so a late report from the last game never lands on the next one's screen.
    private var generation = 0
    /// `env.MADEIRA_MOVE_SPEED = 0` hides the size and speed line on the move screens.
    static var speedShown: Bool { MadeiraConfig.flag("MADEIRA_MOVE_SPEED") }
    /// `env.MADEIRA_MOVE_CHECK_WALK = 0`: the copy check lists folders with FileManager's path enumerator, as 0.2.77.
    nonisolated static var checkWalk: Bool { MadeiraConfig.flag("MADEIRA_MOVE_CHECK_WALK") }

    /// "12.3 GB of 98.4 GB · 85 MB/s", "Checking the copy…" or "Removing the original…"; nil before the sizes are known.
    var detailText: String? {
        switch stage {
        case .checking: return L("Checking the copy…")
        case .removing: return L("Removing the original…")
        case .copying:
            guard totalBytes > 0 else { return nil }
            let done = ByteCountFormatter.string(fromByteCount: copiedBytes, countStyle: .file)
            let all = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            var text = String(format: L("%@ of %@"), done, all)
            if bytesPerSecond > 0 {
                text += " · " + String(format: L("%@/s"), ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file))
            }
            return text
        }
    }

    private func report(copied: Int64, total: Int64, move: Int) {
        guard move == generation else { return }
        copiedBytes = copied; totalBytes = total
        let now = Date()
        speedSamples.append((now, copied))
        speedSamples.removeAll { now.timeIntervalSince($0.0) > 3 }
        if let first = speedSamples.first, now.timeIntervalSince(first.0) >= 0.5 {
            bytesPerSecond = Double(copied - first.1) / now.timeIntervalSince(first.0)
        }
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    /// (move-keep-settings) Off: env.MADEIRA_MOVE_KEEP_SETTINGS = 0.
    nonisolated static var keepsSettings: Bool { MadeiraConfig.flag("MADEIRA_MOVE_KEEP_SETTINGS") }

    /// What a non-Steam entry's move takes along: the program's folder, or the
    /// folder above it when the program sits in a bin/Win64-style subfolder.
    nonisolated static func gameFolder(_ relativePath: String) -> String {
        var parts = relativePath.split(separator: "/").map(String.init).dropLast()
        let inner: Set<String> = ["bin", "bin32", "bin64", "binaries", "win32", "win64", "x86", "x64", "x86_64", "system", "game", "release", "shipping"]
        while parts.count > 1, inner.contains(parts.last!.lowercased()) { parts = parts.dropLast() }
        // Never a top-level container such as "Games" or "External/<name>" itself.
        return parts.joined(separator: "/")
    }

    /// (move-safe) Move to takes only a folder that is the game's own, whole with its empty folders and file dates, and a
    /// game does not start while its files are on their way. Off: env.MADEIRA_MOVE_SAFE = 0.
    nonisolated static var safe: Bool { MadeiraConfig.flag("MADEIRA_MOVE_SAFE") }

    /// Folders that hold more than one game, by their last name.
    private static let containers: Set<String> = ["games", "program files", "program files (x86)", "programs", "common files", "windows", "system32",
        "syswow64", "users", "public", "programdata", "appdata", "local", "locallow", "roaming", "temp", "tmp", "desktop", "downloads",
        "documents", "my documents", "my games", "saved games", "onedrive", "steam", "steamlibrary", "common", "epic games", "gog games",
        "ea games", "amazon", "itch", "gamejolt", "xboxgames"]

    /// Whether `folder` (relative to drive_c) is Windows' own, a store's, or one that holds other programs or files too. Moving
    /// it would take all of that along and delete it here. A name only: no disk is read.
    static func isShared(_ folder: String, stores: [String]) -> Bool {
        var parts = folder.lowercased().split(separator: "/").map(String.init)
        let whole = parts.joined(separator: "/")
        if parts.first == "external" { parts = Array(parts.dropFirst(2)) }
        guard let first = parts.first, let last = parts.last else { return true }
        if first == "windows" || parts.contains("steamapps") || containers.contains(last) { return true }
        if first == "users", parts.count < 4 { return true }                    // Users/<name>, or a folder right in it
        if ["program files", "program files (x86)"].contains(first), parts.count > 1, ["steam", "common files"].contains(parts[1]) { return true }
        // A store's install: this folder, one inside it or one around it.
        return stores.contains { store in
            let store = store.lowercased()
            return store == whole || store.hasPrefix(whole + "/") || whole.hasPrefix(store + "/")
        }
    }

    /// The folder a move of this entry takes, or nil when Move to has nothing of its own to take.
    static func ownFolder(_ entry: LibraryEntry, stores: [String]) -> String? {
        let folder = gameFolder(entry.relativePath)
        return isShared(folder, stores: stores) ? nil : folder
    }

    /// Whether a game's files are being moved right now, by its own move or by that of a program in the same folder.
    func isMoving(_ entry: LibraryEntry) -> Bool {
        guard Self.safe, let moving else { return false }
        if moving == entry.id { return true }
        return movingFolder.map { entry.relativePath.lowercased().hasPrefix($0.lowercased() + "/") } ?? false
    }
    private var movingFolder: String?

    /// Where a library entry is now (a drive name, or ExternalDrives.thisDevice).
    static func place(_ relativePath: String) -> String {
        ExternalDrives.driveName(library: relativePath) ?? ExternalDrives.thisDevice
    }

    func move(_ entry: LibraryEntry, toSteamLibrary target: String? = nil, toRoot root: String? = nil) async throws -> LibraryEntry {
        guard moving == nil else { throw Failure(errorDescription: "Another game is being moved.") }
        guard wine_process_is_running() == 0, !Self.safe || LibraryModel.shared.current == nil else { throw Failure(errorDescription: "Close the running game first.") }
        guard SteamOwnedLibrary.shared.moveBlocker("move", scoped: true, appID: entry.steamAppID) == nil else { throw Failure(errorDescription: "Wait for downloads and cloud operations to finish.") }
        var entry = entry
        var items: [(from: URL, to: URL)] = []
        var newPath: String
        var movedFolder: (from: String, to: String)?
        if let appID = entry.steamAppID {
            guard SteamOwnedLibrary.shared.downloads[appID] == nil else { throw Failure(errorDescription: "Wait for the download to finish or cancel it first.") }
            guard let target, let game = SteamGamesModel.shared.games.first(where: { $0.id == appID }) else {
                throw Failure(errorDescription: "Steam does not list this game as installed.")
            }
            // An empty name or one of only spaces, dots and slashes would point at the whole "common" folder.
            guard !game.installDir.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n./\\")).isEmpty else {
                throw Failure(errorDescription: "This game's Steam install record has no usable folder name, so it was not moved.")
            }
            guard game.library.caseInsensitiveCompare(target) != .orderedSame else { return entry }
            guard SteamInstallPaths.isManaged(library: target) else { throw ExternalStorageError.invalidRecord }
            // Two Steam games can have the same folder: moving one would take the other's files away.
            if let other = SteamGamesModel.shared.games.first(where: { $0.id != appID && $0.library.caseInsensitiveCompare(game.library) == .orderedSame
                && $0.installDir.caseInsensitiveCompare(game.installDir) == .orderedSame }) {
                throw Failure(errorDescription: "\(other.name) uses the same folder, so this game was not moved.")
            }
            let fromGame = try ExternalDrives.nativeURL(game.library + "/common/" + game.installDir, write: true)
            let toGame = try ExternalDrives.nativeURL(target + "/common/" + game.installDir, write: true)
            items.append((fromGame, toGame))
            let manifest = "/appmanifest_\(appID).acf"
            items.append((try ExternalDrives.nativeURL(game.library + manifest, write: true),
                          try ExternalDrives.nativeURL(target + manifest, write: true)))
            let journal = "downloading/\(appID)"
            let fromJournal = try ExternalDrives.nativeURL(game.library + "/" + journal, write: true)
            if FileManager.default.fileExists(atPath: fromJournal.path) {
                items.append((fromJournal, try ExternalDrives.nativeURL(target + "/" + journal, write: true)))
            }
            // (move-workshop) The game finds its Workshop items beside itself (steamapps/workshop), so they go along.
            // Where the new place has items of this game already, those are the ones in use from now on.
            if SteamWorkshopModel.movesAlong {
                guard !SteamWorkshopModel.shared.downloading else { throw Failure(errorDescription: "Wait for the Workshop downloads to finish or stop them first.") }
                let content = "/workshop/content/\(appID)", list = "/workshop/appworkshop_\(appID).acf"
                let from = try [content, list].map { try ExternalDrives.nativeURL(game.library + $0, write: true) }
                let to = try [content, list].map { try ExternalDrives.nativeURL(target + $0, write: true) }
                if from.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }),
                   !to.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                    items += Array(zip(from, to)).map { (from: $0.0, to: $0.1) }
                }
            }
            newPath = target + "/common/" + game.installDir
        } else {
            guard let root else { throw Failure(errorDescription: "Choose where to move the game.") }
            var folder = Self.gameFolder(entry.relativePath)
            // Unreal: <game>/<Project>/Binaries/Win64, with <game>/Engine beside <Project>. The whole game goes.
            let above = (folder as NSString).deletingLastPathComponent
            if Self.keepsSettings, entry.relativePath.lowercased().contains("/binaries/"), !above.isEmpty,
               let engine = try? ExternalDrives.nativeURL(above + "/Engine"), FileManager.default.fileExists(atPath: engine.path) { folder = above }
            let name = (folder as NSString).lastPathComponent
            guard !folder.isEmpty, !["games", "external"].contains(folder.lowercased()), folder.split(separator: "/").count >= (folder.hasPrefix("External/") ? 3 : 1)
            else { throw Failure(errorDescription: "This game's folder cannot be moved.") }
            if Self.safe {
                func has(_ name: String) -> Bool { (try? ExternalDrives.nativeURL(folder + "/" + name)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
                guard !Self.isShared(folder, stores: BatchMove.storeFolders), !has("steam.exe"), !has("steamapps") else {
                    throw Failure(errorDescription: String(format: L("The folder %@ holds more than this game, so it was not moved. Put the game in a folder of its own first."), name))
                }
            }
            let dest = root + "/" + name
            guard dest.caseInsensitiveCompare(folder) != .orderedSame else { return entry }
            items.append((try ExternalDrives.nativeURL(folder, write: true), try ExternalDrives.nativeURL(dest, write: true)))
            newPath = dest + entry.relativePath.dropFirst(folder.count)
            movedFolder = (from: folder, to: dest)
        }
        if let name = ExternalDrives.driveName(library: newPath), !ExternalDrives.isConnected(name) {
            throw Failure(errorDescription: "\(name) is not connected.")
        }
        let copy = items.map { (from: $0.from.resolvingSymlinksInPath(), to: $0.to) }

        movingFolder = movedFolder?.from ?? (entry.steamAppID == nil ? nil : entry.relativePath)
        moving = entry.id; progress = 0
        stage = .copying; copiedBytes = 0; totalBytes = 0; bytesPerSecond = 0; speedSamples = []
        generation += 1
        let thisMove = generation
        let oldPath = entry.relativePath
        MoveBackground.shared.started(entry.title)
        defer { moving = nil; movingFolder = nil; MoveBackground.shared.ended() }
        LogStore.shared.log("[move] \(entry.title): \(entry.relativePath) -> \(newPath)")
        let started = Date()
        try await Task.detached(priority: .userInitiated) {
            try Self.copyVerifyDelete(copy, progress: { fraction in
                Task { @MainActor in GameMover.shared.progress = fraction; MoveBackground.shared.progress(fraction) }
            }, onBytes: { copied, total in
                Task { @MainActor in GameMover.shared.report(copied: copied, total: total, move: thisMove) }
            }, onStage: { next in
                Task { @MainActor in if GameMover.shared.generation == thisMove { GameMover.shared.stage = next } }
            })
        }.value
        let seconds = Date().timeIntervalSince(started)
        if Self.speedShown, totalBytes > 0, seconds > 0 {
            LogStore.shared.log("[move-speed] \(entry.title): \(totalBytes) bytes in \(Int(seconds)) s (copy, check and delete), average \(Int(Double(totalBytes) / seconds / 1_000_000)) MB/s")
        }
        // The copy can take an hour: settings changed meanwhile are in the stored entry, not in this one.
        if Self.keepsSettings, let stored = LibraryModel.shared.entries.first(where: { $0.id == entry.id }) { entry = stored }
        let oldWindowsPath = entry.windowsPath
        entry.relativePath = newPath
        LibraryPrefs.copyAll(from: oldWindowsPath, to: entry.windowsPath)      // before save: it writes a config for a new path
        LibraryModel.shared.save(entry)
        if let appID = entry.steamAppID, let target {
            SteamOwnedLibrary.shared.installMoved(appID, to: target)
            if newPath.hasPrefix("External/") { ExternalDrives.shared.refreshSteam() }
            SteamGamesModel.shared.refresh()
        }
        if Self.keepsSettings { LibraryModel.shared.movedPaths[entry.id] = (from: oldPath, to: newPath) }
        if Self.keepsSettings, let movedFolder {
            // Other programs of the same folder in the library (a launcher, a second .exe) went with it.
            let from = movedFolder.from, to = movedFolder.to
            for other in LibraryModel.shared.entries where other.id != entry.id && other.relativePath.hasPrefix(from + "/") {
                var next = other
                next.relativePath = to + String(other.relativePath.dropFirst(from.count))
                LibraryPrefs.copyAll(from: other.windowsPath, to: next.windowsPath)
                LibraryModel.shared.movedPaths[other.id] = (from: other.relativePath, to: next.relativePath)
                LibraryModel.shared.save(next)
            }
        }
        LogStore.shared.log("[move] done \(entry.title)")
        return entry
    }

    /// Copies one file in 8 MB pieces, reporting each piece, so a large file
    /// moves the progress bar too.
    nonisolated private static func copyFile(_ from: URL, to: URL, copied: (Int64) -> Void) throws {
        guard FileManager.default.createFile(atPath: to.path, contents: nil) else {
            throw Failure(errorDescription: "Could not write \(to.lastPathComponent).")
        }
        let input = try FileHandle(forReadingFrom: from), output = try FileHandle(forWritingTo: to)
        defer { try? input.close(); try? output.close() }
        while true {
            let chunk = try autoreleasepool { try input.read(upToCount: 8 << 20) } ?? Data()
            if chunk.isEmpty { break }
            try output.write(contentsOf: chunk)
            copied(Int64(chunk.count))
        }
        try output.synchronize()
        // Some games load their add-ons in the order of the files' dates (Oblivion, Fallout 3, New Vegas), and saves are
        // listed by date. A drive that keeps no dates changes nothing about the copy.
        if safe, let dates = try? FileManager.default.attributesOfItem(atPath: from.path) {
            try? FileManager.default.setAttributes(dates.filter { $0.key == .modificationDate || $0.key == .creationDate }, ofItemAtPath: to.path)
        }
    }

    nonisolated private static func copyVerifyDelete(_ wanted: [(from: URL, to: URL)], progress: @escaping (Double) -> Void,
                                                     onBytes: @escaping (Int64, Int64) -> Void = { _, _ in },
                                                     onStage: @escaping (Stage) -> Void = { _ in }) throws {
        let fm = FileManager.default
        // The copy is made under another name and gets its own at the end, so a copy that was cut off
        // (Madeira closed) is known for what it is: it is removed here, and the game can be moved again.
        let finals = wanted.map { $0.to }
        let items = !keepsSettings ? wanted : wanted.map { (from: $0.from, to: $0.to.deletingLastPathComponent().appendingPathComponent(".madeira-moving-" + $0.to.lastPathComponent)) }
        for item in items where keepsSettings && fm.fileExists(atPath: item.to.path) { try fm.removeItem(at: item.to) }
        var empty: [URL] = []        // folders without anything in them: a game may write there without making them
        func files(_ url: URL) -> [(URL, Int64)] {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
            if !isDir.boolValue { return [(url, Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))] }
            // Any folder that cannot be read fails the move: a skipped folder
            // would be missing from the copy and then deleted with the original.
            var out: [(URL, Int64)] = [], unreadable: URL?
            // move-check-walk: the URL enumerator hands back each file's REAL path ("/private/var/..."), while the
            // folder's own path here is resolved without "/private" ("/var/..."), so cutting the folder's path off
            // left 8 extra characters and every file was copied into a wrong subfolder (0.2.79 log:
            // "only in the copy: ack Ops/BlackOps.exe"). This walk builds every file's URL from the folder's own path.
            if checkWalk {
                func walk(_ dir: URL) {
                    guard unreadable == nil else { return }
                    guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { unreadable = dir; return }
                    if safe, names.isEmpty { empty.append(dir) }
                    for name in names.sorted() {
                        let child = dir.appendingPathComponent(name)
                        let attributes = try? fm.attributesOfItem(atPath: child.path)
                        let type = attributes?[.type] as? FileAttributeType
                        if type == .typeDirectory { walk(child) }
                        else if type == .typeRegular { out.append((child, (attributes?[.size] as? NSNumber)?.int64Value ?? 0)) }
                        else { unreadable = child }          // a link or anything else fails the move, as before
                        if unreadable != nil { return }
                    }
                }
                walk(url)
                if let unreadable { failure = "Could not read \(unreadable.lastPathComponent)." }
                return out
            }
            let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]) { failed, _ in
                unreadable = failed; return false
            }
            while let item = walker?.nextObject() as? URL {
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
                if values?.isRegularFile == true { out.append((item, Int64(values?.fileSize ?? 0))) }
                else if values?.isDirectory != true { unreadable = item; break }
            }
            if let unreadable { failure = "Could not read \(unreadable.lastPathComponent)." }
            return out
        }
        var failure: String?
        let sources = items.map { files($0.from) }
        // Made again by path from the item each belongs to.
        let folders: [[String]] = items.map { item -> [String] in
            let prefix: String = item.from.path + "/"
            let inside: [String] = empty.map(\.path).filter { $0.hasPrefix(prefix) }
            return inside.map { String($0.dropFirst(prefix.count)) }
        }
        if let failure { throw Failure(errorDescription: failure) }
        let total = sources.flatMap { $0 }.reduce(Int64(0)) { $0 + $1.1 }
        guard !sources.isEmpty, !(sources.first?.isEmpty ?? true) else { throw Failure(errorDescription: "The game's files were not found.") }
        for final in finals where fm.fileExists(atPath: final.path) {
            throw Failure(errorDescription: "\(final.lastPathComponent) already exists there.")
        }
        if let parent = items.first?.to.deletingLastPathComponent() {
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            // FAT32 holds no file of 4 GB or more.
            let largest = sources.flatMap { $0 }.map(\.1).max() ?? 0
            if let type = parent.fileSystemType?.lowercased(), ["msdos", "fat", "fat32", "vfat"].contains(type), largest >= 1 << 32 {
                throw Failure(errorDescription: "This drive is formatted FAT32, which cannot hold this game's files over 4 GB. Use an exFAT or APFS drive.")
            }
            if let free = parent.freeSpace, free < total + 256 << 20 {
                throw Failure(errorDescription: "Not enough free space: \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) needed.")
            }
        }
        var done: Int64 = 0, lastReport = Date.distantPast
        var named: [URL] = []
        do {
            for (index, item) in items.enumerated() {
                let base = item.from.path
                for (file, size) in sources[index] {
                    // Never copy a file whose path does not start with its folder's path: it would land in a wrong place.
                    if checkWalk, file.path != base, !file.path.hasPrefix(base + "/") {
                        LogStore.shared.log("[move] copy: \(file.path) is not inside \(base)")
                        throw Failure(errorDescription: "Could not work out where \(file.lastPathComponent) goes.")
                    }
                    let relative = file.path == base ? "" : String(file.path.dropFirst(base.count + 1))
                    let dest = relative.isEmpty ? item.to : item.to.appendingPathComponent(relative)
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try copyFile(file, to: dest) { bytes in
                        done += bytes
                        if Date().timeIntervalSince(lastReport) > 0.2 {
                            lastReport = Date(); progress(total > 0 ? Double(done) / Double(total) : 1); onBytes(done, total)
                        }
                    }
                    let copied = Int64((try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
                    guard copied == size else { throw Failure(errorDescription: "The copy of \(file.lastPathComponent) does not match.") }
                }
            }
            for (item, names) in zip(items, folders) {
                for name in names { try fm.createDirectory(at: item.to.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true) }
            }
            onBytes(done, total)
            onStage(.checking)
            // Check the whole copy before anything is deleted. Both sides are listed by
            // path relative to their own folder (no shared path prefix to mismatch, such
            // as /private/var vs /var through the drive's link) and by Unicode-normalized
            // name, so a drive that stores names in another form is not a false mismatch.
            for (index, item) in items.enumerated() {
                func tree(_ root: URL) -> [String: Int64] {
                    var out: [String: Int64] = [:], isDir: ObjCBool = false
                    guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else { return out }
                    func size(_ path: String) -> Int64 { ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? -1 }
                    if !isDir.boolValue { out[""] = size(root.path); return out }
                    // The path enumerator gives names relative to the folder's real path, cut by the length of the
                    // path it was given: when those differ (the copy's path on the drive, 8 characters off in the
                    // 0.2.77 log: "ack Ops/BlackOps.exe" for "BlackOps.exe"), every file looks missing and extra.
                    // This walk builds each name itself from the folder names, so no path is ever cut.
                    if checkWalk {
                        func walk(_ dir: String, _ prefix: String) {
                            guard let names = try? fm.contentsOfDirectory(atPath: dir) else {
                                LogStore.shared.log("[move] check: could not list \(prefix.isEmpty ? "the top folder" : prefix)")
                                return
                            }
                            for name in names {
                                let full = dir + "/" + name, relative = prefix.isEmpty ? name : prefix + "/" + name
                                let type = (try? fm.attributesOfItem(atPath: full))?[.type] as? FileAttributeType
                                if type == .typeDirectory { walk(full, relative) }
                                else if type == .typeRegular { out[relative.precomposedStringWithCanonicalMapping] = size(full) }
                            }
                        }
                        walk(root.path, "")
                        return out
                    }
                    guard let walker = fm.enumerator(atPath: root.path) else { return out }
                    while let relative = walker.nextObject() as? String {
                        let full = root.appendingPathComponent(relative).path
                        guard (try? fm.attributesOfItem(atPath: full))?[.type] as? FileAttributeType == .typeRegular else { continue }
                        out[relative.precomposedStringWithCanonicalMapping] = size(full)
                    }
                    return out
                }
                let copied = tree(item.to)
                // The original is listed again, in case it changed or was only partly read.
                let original = tree(item.from)
                guard copied == original, original.count == sources[index].count else {
                    let missing = original.keys.filter { copied[$0] == nil }.sorted()
                    let extra = copied.keys.filter { original[$0] == nil }.sorted()
                    let sizes = original.keys.filter { copied[$0] != nil && copied[$0] != original[$0] }.sorted()
                    LogStore.shared.log("[move] check failed for \(item.from.lastPathComponent): copy \(copied.count) files, original \(original.count), first listing \(sources[index].count); missing \(missing.count) extra \(extra.count) size-differs \(sizes.count)")
                    for name in missing.prefix(5) { LogStore.shared.log("[move] check: missing from the copy: \(name) (\(original[name] ?? -1) bytes)") }
                    for name in extra.prefix(5) { LogStore.shared.log("[move] check: only in the copy: \(name) (\(copied[name] ?? -1) bytes)") }
                    for name in sizes.prefix(5) { LogStore.shared.log("[move] check: size differs: \(name) copy \(copied[name] ?? -1) original \(original[name] ?? -1)") }
                    throw Failure(errorDescription: "The copy is incomplete (\(copied.count) of \(original.count) files).")
                }
            }
            for (item, final) in zip(items, finals) where keepsSettings && fm.fileExists(atPath: item.to.path) { try fm.moveItem(at: item.to, to: final); named.append(final) }
        } catch {
            for url in items.map({ $0.to }) + named { try? fm.removeItem(at: url) }
            throw error
        }
        progress(1)
        LogStore.shared.log("[move] copied and checked files=\(sources.reduce(0) { $0 + $1.count }) bytes=\(total)")
        onStage(.removing)
        // The copy is already checked, so the move stands; a source that cannot be
        // removed (read-only or busy files) is logged rather than left unexplained,
        // because it keeps using the old drive's space.
        // A Steam game's record goes before its folder: closed halfway, the library uses the whole copy, not the half original.
        for item in items.reversed() {
            do { try fm.removeItem(at: item.from) }
            catch { LogStore.shared.log("[move] copied, but the original \(item.from.lastPathComponent) could not be removed: \(error.localizedDescription)") }
        }
    }
}

/// Game details › Location: where the game is and Move to.
struct GameMoveSection: View {
    @Binding var entry: LibraryEntry
    @ObservedObject private var mover = GameMover.shared
    @ObservedObject private var drives = ExternalDrives.shared
    @State private var error: String?
    /// "120 GB free of 500 GB" for each place, by its library or root.
    @State private var sizes: [String: String] = [:]

    var body: some View {
        let here = GameMover.place(entry.relativePath)
        let steam = entry.steamAppID != nil
        let targets: [(name: String, value: String)] = steam ? drives.steamTargets.map { ($0.name, $0.library) } : drives.gameTargets.map { ($0.name, $0.root) }
        Section {
            LabeledContent("Installed on", value: here)
            if mover.moving == entry.id {
                ProgressView(value: mover.progress) { Text("Moving") } currentValueLabel: { Text("\(Int(mover.progress * 100))%") }
                if GameMover.speedShown, let detail = mover.detailText {
                    Text(detail).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
            } else if targets.count > 1 {
                Menu("Move to") {
                    ForEach(targets.filter { $0.name != here }, id: \.value) { target in
                        Button { start(target.value, steam: steam) } label: {
                            Text(target.name)
                            if let size = sizes[target.value] { Text(size) }
                        }
                    }
                }
                .disabled(mover.moving != nil)
            }
            if let error { Text(error).foregroundStyle(.red) }
        } header: { Text("Install Location") } footer: {
            Text("Moving copies the game, checks the copy, then deletes the original. Keep the drive connected until it finishes.")
        }
        .task(id: targets.map(\.value).joined()) {
            let drive = LibraryModel.drive
            var next: [String: String] = [:]
            for target in targets {
                let url = drive.appendingPathComponent(target.value)
                let free = url.freeSpace
                let total = url.volumeTotal
                let f = ByteCountFormatter.string(fromByteCount: free ?? 0, countStyle: .file)
                next[target.value] = switch (free, total) {
                case let (_?, total?): "\(f) free of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
                case (_?, nil): "\(f) free"
                default: nil
                }
            }
            sizes = next
        }
    }

    private func start(_ value: String, steam: Bool) {
        error = nil
        Task {
            do {
                let moved = try await GameMover.shared.move(entry, toSteamLibrary: steam ? value : nil, toRoot: steam ? nil : value)
                if !GameMover.keepsSettings { entry = moved }
                entry.relativePath = moved.relativePath      // only the place: the page may hold settings changed during the copy
            }
            catch { self.error = error.localizedDescription }
        }
    }
}

extension URL {
    /// The volume's file system ("exfat", "msdos", "apfs", ...), or nil.
    var fileSystemType: String? {
        var url = resolvingSymlinksInPath()
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return nil }
        return withUnsafeBytes(of: info.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
    /// Total bytes of the volume holding this path (statfs), or nil.
    var volumeTotal: Int64? {
        var url = resolvingSymlinksInPath()
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        if let total = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity, total > 0 { return Int64(total) }
        var info = statfs()
        if statfs(url.path, &info) == 0, info.f_blocks > 0 { return Int64(info.f_blocks) * Int64(info.f_bsize) }
        return nil
    }
}

/// A move shown by iOS like a Steam download (SteamDownloadBackground.swift):
/// on iOS 26 and later a continued-processing task with the move's progress,
/// which also keeps Madeira running if it leaves the foreground. Its
/// identifier "<bundle id>.download.move" is covered by Info.plist's
/// `.download.*` entry.
@MainActor final class MoveBackground {
    static let shared = MoveBackground(suffix: "move")
    /// The batch uninstall's task ("<bundle id>.download.uninstall"); the batch
    /// move uses `shared` too, held across its games with batchStarted.
    static let uninstall = MoveBackground(suffix: "uninstall")
    private let suffix: String
    private init(suffix: String) { self.suffix = suffix }
    private var task: AnyObject?
    private var registered = false
    private var title = ""
    private var fraction = 0.0
    /// A batch holds the task from its first game to its last: one game ending
    /// does not end it, so it is not lost when Madeira is in the background.
    private var batch = false
    private var batchDone = 0
    private var batchTotal = 1
    private var onExpire: (@MainActor () -> Void)?
    private var tag: String { suffix == "move" ? "move" : "batch-" + suffix }

    private var identifier: String? {
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        return permitted.first { $0.hasSuffix(".download.*") }.map { String($0.dropLast()) + suffix }
    }

    func started(_ name: String) {
        guard !batch else { return }
        begin("Moving \(name)")
    }

    /// `onExpire` runs if iOS ends the task (or the user stops it from the system UI): the batch stops after its current game.
    func batchStarted(_ name: String, total: Int, onExpire: (@MainActor () -> Void)? = nil) {
        batch = true; batchDone = 0; batchTotal = max(1, total); self.onExpire = onExpire
        begin(name)
    }

    /// The batch moved on: `done` games are finished; `title` names the next.
    func batchStep(done: Int, title: String) {
        batchDone = done; self.title = title
        fraction = Double(done) / Double(batchTotal)
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(min(1, fraction) * 1000)
            task.updateTitle(title, subtitle: "Madeira")
        }
    }

    func batchEnded() {
        batch = false
        onExpire = nil
        finish()
    }

    private func begin(_ newTitle: String) {
        title = newTitle; fraction = 0
        guard #available(iOS 26.0, *), let identifier else { return }
        if !registered {
            registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
                guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
                MainActor.assumeIsolated { self?.attach(task) }
            }
            guard registered else { LogStore.shared.log("[\(tag)] background task refused"); return }
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: "Madeira")
        request.strategy = .fail
        do { try BGTaskScheduler.shared.submit(request) } catch { LogStore.shared.log("[\(tag)] background task not submitted") }
    }

    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask) {
        guard batch || GameMover.shared.moving != nil else { task.setTaskCompleted(success: true); return }
        self.task = task
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = Int64(fraction * 1000)
        task.updateTitle(title, subtitle: "Madeira")
        let tag = self.tag, expire = onExpire
        task.expirationHandler = {
            LogStore.shared.log("[\(tag)] background time ended")
            Task { @MainActor in expire?() }
        }
    }

    func progress(_ value: Double) {
        fraction = batch ? (Double(batchDone) + min(1, value)) / Double(batchTotal) : value
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(min(1, fraction) * 1000)
            task.updateTitle(title, subtitle: "\(Int(min(1, fraction) * 100))% · Madeira")
        }
    }

    func ended() {
        guard !batch else { return }
        finish()
    }

    private func finish() {
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask { task.setTaskCompleted(success: true) }
        task = nil
    }
}
