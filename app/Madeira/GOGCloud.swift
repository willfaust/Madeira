// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// GOG cloud saves in the app: when the sync runs, what it shows on a game's page, and the switches. The same shape as
// EpicCloud.swift; the protocol and the copying are in SwiftGOG/GOGCloudSaves.swift. docs/GOG.md, "Cloud saves".

import SwiftUI

/// Settings › GOG: whether saves sync, and whether this device's newer saves are sent
/// without being asked. `env.MADEIRA_GOG_CLOUD = 0` turns the sync off; downloads and the
/// comparison are on by default, uploading is not (`env.MADEIRA_GOG_CLOUD_AUTO_UPLOAD = 1`).
@MainActor final class GOGCloudSetting: ObservableObject {
    static let shared = GOGCloudSetting()
    @Published var on = MadeiraConfig.flag("MADEIRA_GOG_CLOUD", fallback: true) {
        didSet {
            guard on != oldValue else { return }
            MadeiraConfig.set("env.MADEIRA_GOG_CLOUD", on ? nil : "0")
            LogStore.shared.log("[gog-cloud] setting on=\(on ? 1 : 0)")
            if on { GOGCloud.shared.startupCheck() }
        }
    }
    @Published var autoUpload = MadeiraConfig.flag("MADEIRA_GOG_CLOUD_AUTO_UPLOAD", fallback: false) {
        didSet {
            guard autoUpload != oldValue else { return }
            MadeiraConfig.set("env.MADEIRA_GOG_CLOUD_AUTO_UPLOAD", autoUpload ? "1" : nil)
            LogStore.shared.log("[gog-cloud] setting auto-upload=\(autoUpload ? 1 : 0)")
        }
    }
}

@MainActor final class GOGCloud: ObservableObject {
    static let shared = GOGCloud()

    enum Phase: Equatable {
        case idle, checking, downloading, uploading, ready
        case unsupported            // the game has no cloud saves
        case failed(String)
    }
    struct State {
        var phase = Phase.idle
        var verdict: EpicSaveVerdict?
        var deviceFiles = 0, cloudFiles = 0
        var deviceDate: Date?, cloudDate: Date?
        var deviceBytes: UInt64 = 0
        var note: String?
    }
    @Published private(set) var states: [String: State] = [:]
    private var busy = Set<String>()
    var isBusy: Bool { !busy.isEmpty }

    // What is remembered between runs: the game's save folder rule and the last state both sides agreed on.
    private struct Record: Codable {
        var accountID: String?
        var locations: [GOGSaveLocation]?   // the last ones GOG named, for when it cannot be asked
        var baseline: EpicSaveBaseline?
    }
    private var records: [String: Record] = {
        guard let data = try? Data(contentsOf: GOGCloud.storeURL),
              let value = try? JSONDecoder().decode([String: Record].self, from: data) else { return [:] }
        return value
    }()
    private static var storeURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("gog-cloud-sync.json")
    }
    /// Uninstalled: what was in sync then says nothing about a later install, whose new start would
    /// count as this device's newer save. The next check compares afresh: no saves here means download, others ask.
    func forget(_ app: String) {
        guard records[app]?.baseline != nil else { return }
        records[app]?.baseline = nil
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? FileManager.default.createDirectory(at: Self.storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.storeURL, options: .atomic)
    }

    static var enabled: Bool { GOGCloudSetting.shared.on }
    func state(_ app: String) -> State { states[app] ?? State() }
    private func update(_ app: String, _ change: (inout State) -> Void) {
        var s = states[app] ?? State()
        change(&s)
        states[app] = s
    }
    private func log(_ text: String) { LogStore.shared.log("[gog-cloud] " + text) }

    /// Copies of the saves a download replaced on this device or an upload replaced at GOG, where the Files app shows them
    /// (Madeira › GOG Cloud Backups): `<game> (<app>)/<time>/...`.
    static var backupsFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("GOG Cloud Backups", isDirectory: true)
    }
    private static func backup(for record: GOGInstalledGame, _ mark: String = "") -> URL {
        let safe = String(record.title.map { "/\\:*?\"<>|".contains($0) ? "-" : $0 }.prefix(80))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        return backupsFolder.appendingPathComponent(safe.isEmpty ? record.productID : "\(safe) (\(record.productID))", isDirectory: true)
            .appendingPathComponent(mark + stamp, isDirectory: true)
    }

    // MARK: what a run needs

    private struct Context {
        var record: GOGInstalledGame
        var folders: [String: URL]
        var account: String
        var transport: GOGCloudHTTP
    }
    private struct Looked {
        var context: Context
        var view: GOGSaveView
        var verdict: EpicSaveVerdict
    }
    /// Asked once in an app run: the save folders GOG names for the game's Galaxy client; [] is a game without cloud saves.
    private var asked: [String: [GOGSaveLocation]] = [:]

    private func locations(_ app: String, client: GOGGalaxyClient) async throws -> [GOGSaveLocation] {
        if let known = asked[app] { return known }
        do {
            let url = URL(string: "https://remote-config.gog.com/components/galaxy_client/clients/\(client.clientID)?component_version=2.0.45")!
            let (data, response) = try await GalaxyHTTPSession.shared.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw GOGCloudError.http(status) }
            let found = try GOGSaveLocation.parse(data, clientID: client.clientID) ?? []
            asked[app] = found
            return found
        } catch {
            if let last = records[app]?.locations { return last }
            throw error
        }
    }

    private func context(_ app: String) async throws -> Context? {
        guard GOGLibrary.shared.installed[app] != nil else { return nil }
        guard GOGLibrary.shared.downloads[app] == nil else {
            throw GOGCloudError.invalid("Finish or cancel this game's download before you sync saves.")
        }
        if GOGLibrary.shared.installed[app]?.galaxy == nil { await GOGLibrary.shared.checkForUpdate(app) }
        guard let record = GOGLibrary.shared.installed[app] else { return nil }
        guard let client = record.galaxy else {
            // A record from before Madeira kept the build's Galaxy client says nothing about cloud saves.
            guard record.setup == nil else { return nil }
            throw GOGCloudError.invalid("Update or repair this game once, then sync its saves.")
        }
        let named = try await locations(app, client: client)
        guard !named.isEmpty else { return nil }
        guard let account = await GOGAPI.shared.account()?.id else { throw GOGAPIError.signedOut }
        let token = try await GOGAPI.shared.gameToken(for: client)
        var stored = records[app] ?? Record()
        if stored.accountID != account { stored = Record(accountID: account) }
        stored.locations = named
        records[app] = stored
        persist()
        let drive = LibraryModel.drive
        guard let user = SteamCloudPaths.userFolder(drive: drive)?.url else {
            throw GOGCloudError.invalid("The Wine prefix has no user folder yet. Start a game once, then sync.")
        }
        let paths = GOGSavePaths(drive: drive, userFolder: user, installFolder: drive.appendingPathComponent(record.folder, isDirectory: true))
        var folders: [String: URL] = [:]
        for location in named {
            guard let folder = paths.resolve(location.path) else {
                throw GOGCloudError.invalid("This game keeps its saves in a place Madeira does not know yet.")
            }
            folders[location.name] = folder
        }
        return Context(record: record, folders: folders, account: account,
                       transport: GOGCloudHTTP(token: token.accessToken.value, userID: token.userID, clientID: client.clientID))
    }

    /// Off the main thread: reading and packing the saves is not its work.
    nonisolated private static func compare(_ context: Context, _ baseline: EpicSaveBaseline?) async throws -> (GOGSaveView, EpicSaveVerdict) {
        let view = try await GOGCloudSaves.look(folders: context.folders, baseline: baseline, transport: context.transport,
                                                anyCase: MadeiraConfig.flag("MADEIRA_GOG_CLOUD_SPELLING", fallback: true))
        return (view, GOGCloudSaves.decide(view))
    }

    private func look(_ app: String) async throws -> Looked? {
        guard let context = try await context(app) else { return nil }
        let (view, verdict) = try await Self.compare(context, records[app]?.baseline)
        try validate(context)
        return Looked(context: context, view: view, verdict: verdict)
    }

    private func show(_ app: String, _ looked: Looked) {
        update(app) { s in
            s.phase = .ready
            s.verdict = looked.verdict
            s.deviceFiles = looked.view.device.count
            s.deviceBytes = looked.view.device.values.reduce(0) { $0 + $1.size }
            s.deviceDate = looked.view.device.values.map(\.modified).max()
            s.cloudFiles = looked.view.cloud.count
            s.cloudDate = looked.view.cloud.values.compactMap(\.modified).max()
        }
    }

    // MARK: actions

    /// Compares the device with the cloud. `automatic` (opening the page, starting Madeira) also
    /// downloads a newer cloud save and, only if the setting asks for it, uploads a newer device save.
    func check(_ app: String, automatic: Bool = true) async {
        guard Self.enabled, GOGLibrary.shared.signedIn, !GOGLibrary.shared.sessionRunning, !busy.contains(app) else { return }
        busy.insert(app); defer { busy.remove(app) }
        update(app) { $0.phase = .checking; $0.note = nil }
        do {
            guard let looked = try await look(app) else {
                update(app) { $0.phase = .unsupported }
                return
            }
            show(app, looked)
            log("app=\(app) check verdict=\(looked.verdict) device=\(looked.view.device.count) cloud=\(looked.view.cloud.count)")
            if looked.verdict == .inSync || looked.verdict == .empty { remember(app, looked) }
            guard automatic else { return }
            switch looked.verdict {
            case .download: await download(app, looked)
            case .upload where GOGCloudSetting.shared.autoUpload: await upload(app, looked)
            default: break
            }
        } catch {
            fail(app, error)
        }
    }

    /// The Sync now button: does what the comparison says. A conflict waits for the user's choice.
    func syncNow(_ app: String) async {
        guard Self.enabled, GOGLibrary.shared.signedIn, !GOGLibrary.shared.sessionRunning, !busy.contains(app) else { return }
        busy.insert(app); defer { busy.remove(app) }
        update(app) { $0.phase = .checking; $0.note = nil }
        do {
            guard let looked = try await look(app) else { update(app) { $0.phase = .unsupported }; return }
            show(app, looked)
            switch looked.verdict {
            case .download: await download(app, looked)
            case .upload: await upload(app, looked)
            case .inSync, .empty: remember(app, looked); update(app) { $0.note = looked.verdict == .empty ? "No saves yet." : "Already in sync." }
            case .conflict: update(app) { $0.note = "The saves differ. Choose which to keep." }
            }
        } catch {
            fail(app, error)
        }
    }

    /// The user's choice for a conflict: GOG's saves come down, or this device's go up.
    func resolve(_ app: String, useCloud: Bool) async {
        guard Self.enabled, GOGLibrary.shared.signedIn, !GOGLibrary.shared.sessionRunning, !busy.contains(app) else { return }
        busy.insert(app); defer { busy.remove(app) }
        update(app) { $0.phase = .checking; $0.note = nil }
        do {
            guard let looked = try await look(app) else { update(app) { $0.phase = .unsupported }; return }
            show(app, looked)
            if useCloud {
                guard !looked.view.cloud.isEmpty else { update(app) { $0.note = "GOG has no saves for this game." }; return }
                await download(app, looked)
            } else {
                await upload(app, looked)
            }
        } catch {
            fail(app, error)
        }
    }

    func startupCheck() {
        guard Self.enabled, GOGLibrary.shared.signedIn else { return }
        Task {
            for app in GOGLibrary.shared.installed.keys.sorted() {
                await check(app, automatic: true)
            }
        }
    }

    private func remember(_ app: String, _ looked: Looked) {
        var record = records[app] ?? Record()
        record.baseline = GOGCloudSaves.baseline(looked.view)
        records[app] = record
        persist()
    }

    private func validate(_ context: Context) throws {
        guard Self.enabled, GOGLibrary.shared.signedIn, !GOGLibrary.shared.sessionRunning,
              records[context.record.productID]?.accountID == context.account else {
            throw GOGCloudError.invalid("The account or game session changed. Try sync again when no game is running.")
        }
    }

    private func download(_ app: String, _ looked: Looked) async {
        update(app) { $0.phase = .downloading }
        do {
            let result = try await GOGCloudSaves.download(looked.view, backup: Self.backup(for: looked.context.record),
                                                          transport: looked.context.transport, validate: { try self.validate(looked.context) })
            var next = looked
            let folders = looked.context.folders
            next.view.device = try await Task.detached(priority: .utility) { try GOGCloudSaves.scan(folders) }.value
            next.verdict = .inSync
            remember(app, next)
            log("app=\(app) downloaded files=\(result.files) backed-up=\(result.backedUp)")
            show(app, next)
            update(app) { $0.note = "Downloaded \(result.files) save file\(result.files == 1 ? "" : "s")."
                + (result.backedUp > 0 ? " \(result.backedUp) replaced on this device \(result.backedUp == 1 ? "was" : "were") backed up." : "") }
        } catch {
            fail(app, error)
        }
    }

    private func upload(_ app: String, _ looked: Looked) async {
        update(app) { $0.phase = .uploading }
        do {
            let result = try await GOGCloudSaves.upload(looked.view, backup: Self.backup(for: looked.context.record, "from GOG "),
                                                        transport: looked.context.transport, validate: { try self.validate(looked.context) })
            var next = looked
            next.view.cloud = result.cloud
            next.verdict = .inSync
            remember(app, next)
            log("app=\(app) uploaded files=\(result.files) cloud-copies-kept=\(result.backedUp)")
            show(app, next)
            update(app) { $0.note = "Uploaded \(result.files) save file\(result.files == 1 ? "" : "s")."
                + (result.backedUp > 0 ? " GOG's older \(result.backedUp == 1 ? "copy was" : "copies were") kept on this device." : "") }
        } catch {
            fail(app, error)
        }
    }

    private func fail(_ app: String, _ error: Error) {
        let message = error.localizedDescription
        log("app=\(app) failed: \(message)")
        update(app) { $0.phase = .failed(message) }
    }
}

/// A game's GOG cloud saves, on its Game details page below the GOG section.
struct GOGCloudSection: View {
    let appName: String
    @ObservedObject private var cloud = GOGCloud.shared
    @ObservedObject private var setting = GOGCloudSetting.shared
    @ObservedObject private var installer = GOGLibrary.shared
    @State private var confirmCloud = false
    @State private var confirmDevice = false

    private static func when(_ date: Date?) -> String { date?.formatted(date: .abbreviated, time: .shortened) ?? "unknown date" }
    private static func size(_ bytes: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file) }
    private static func files(_ n: Int) -> String { "\(n) file\(n == 1 ? "" : "s")" }

    var body: some View {
        let state = cloud.state(appName)
        if setting.on, installer.installed[appName] != nil, state.phase != .unsupported {
            Section {
                if !installer.signedIn {
                    Text("Sign in to GOG to sync saves.").foregroundStyle(.secondary)
                } else {
                    if installer.sessionRunning {
                        Text("Close the game to sync saves.").foregroundStyle(.secondary)
                    }
                    rows(state).disabled(installer.sessionRunning || cloud.isBusy)
                }
            } header: {
                Text("GOG cloud saves")
            } footer: {
                Text("Sync runs when Madeira starts and when this page opens. Replaced files are kept in Files › Madeira › GOG Cloud Backups. Sync now uploads newer device saves\(setting.autoUpload ? "; automatic upload is also on" : ""). If both sides changed, choose which saves to keep.")
            }
            .task { await cloud.check(appName, automatic: true) }
        }
    }

    /// The rows act from the controller only when the section is not greyed out (pad-pages).
    private var rowsOn: Bool { !(installer.sessionRunning || cloud.isBusy) }
    @ViewBuilder private func rows(_ state: GOGCloud.State) -> some View {
        switch state.phase {
        case .idle, .checking:
            HStack(spacing: 10) { ProgressView(); Text("Checking GOG's cloud…").foregroundStyle(.secondary) }
        case .downloading:
            HStack(spacing: 10) { ProgressView(); Text("Downloading saves…").foregroundStyle(.secondary) }
        case .uploading:
            HStack(spacing: 10) { ProgressView(); Text("Uploading saves…").foregroundStyle(.secondary) }
        case .failed(let message):
            Text(message).font(.callout).foregroundStyle(.orange)
            Button("Try Again") { Task { await cloud.check(appName, automatic: false) } }
                .padRow("gcloud-try-again", when: rowsOn) { Task { await cloud.check(appName, automatic: false) } }
        case .unsupported:
            EmptyView()
        case .ready:
            ready(state)
        }
    }

    @ViewBuilder private func ready(_ state: GOGCloud.State) -> some View {
        switch state.verdict {
        case .conflict:
            Label("The saves on this device and in GOG's cloud differ", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("GOG's cloud: \(Self.when(state.cloudDate)) · \(Self.files(state.cloudFiles))")
                Text("This device: \(Self.when(state.deviceDate)) · \(Self.files(state.deviceFiles)) · \(Self.size(state.deviceBytes))")
            }.font(.caption).foregroundStyle(.secondary)
            Text("Nothing is changed until you choose which to keep.").font(.caption).foregroundStyle(.secondary)
            Button("Keep GOG's saves…") { confirmCloud = true }
                .padRow("gcloud-keep-gog-s-saves", when: rowsOn) { confirmCloud = true }
                .storeAsk(confirmCloud) { confirmCloud = false }
                .confirmationDialog("Use GOG's saves on this device? The files they replace are copied to Files › Madeira › GOG Cloud Backups first.",
                                    isPresented: $confirmCloud, titleVisibility: .visible) {
                    Button("Use GOG's saves", role: .destructive) { Task { await cloud.resolve(appName, useCloud: true) } }
                    Button("Cancel", role: .cancel) {}
                }
            if state.deviceFiles > 0 {   // none here: nothing to keep
            Button("Keep this device's saves…") { confirmDevice = true }
                .padRow("gcloud-keep-this-device-s-saves", when: rowsOn) { confirmDevice = true }
                .storeAsk(confirmDevice) { confirmDevice = false }
                .confirmationDialog("Upload this device's saves over GOG's? Other devices will get them. GOG keeps no older copies, so the replaced ones are copied to Files › Madeira › GOG Cloud Backups first.",
                                    isPresented: $confirmDevice, titleVisibility: .visible) {
                    Button("Upload this device's saves", role: .destructive) { Task { await cloud.resolve(appName, useCloud: false) } }
                    Button("Cancel", role: .cancel) {}
                }
            }
        case .upload:
            Label("This device has newer saves", systemImage: "icloud.and.arrow.up").foregroundStyle(.secondary)
            summary(state)
            Button("Sync now") { Task { await cloud.syncNow(appName) } }
                .padRow("gcloud-sync-now", when: rowsOn) { Task { await cloud.syncNow(appName) } }
        case .download:
            Label("GOG's cloud has newer saves", systemImage: "icloud.and.arrow.down").foregroundStyle(.secondary)
            summary(state)
            Button("Sync now") { Task { await cloud.syncNow(appName) } }
                .padRow("gcloud-sync-now-2", when: rowsOn) { Task { await cloud.syncNow(appName) } }
        case .empty:
            Text("No saves in GOG's cloud or on this device for this game.").foregroundStyle(.secondary)
            Button("Sync now") { Task { await cloud.syncNow(appName) } }
                .padRow("gcloud-sync-now-3", when: rowsOn) { Task { await cloud.syncNow(appName) } }
        default:
            Label("In sync", systemImage: "checkmark.icloud").foregroundStyle(.secondary)
            summary(state)
            Button("Sync now") { Task { await cloud.syncNow(appName) } }
                .padRow("gcloud-sync-now-4", when: rowsOn) { Task { await cloud.syncNow(appName) } }
        }
        if let note = state.note { Text(note).font(.caption).foregroundStyle(.secondary) }
    }

    @ViewBuilder private func summary(_ state: GOGCloud.State) -> some View {
        if state.cloudFiles > 0 { LabeledContent("GOG's cloud", value: "\(Self.when(state.cloudDate)) · \(Self.files(state.cloudFiles))") }
        if state.deviceFiles > 0 { LabeledContent("This device", value: "\(Self.when(state.deviceDate)) · \(Self.files(state.deviceFiles))") }
    }
}

/// Settings › GOG: the cloud saves switches (shown while signed in).
struct GOGCloudSettingRows: View {
    @ObservedObject private var setting = GOGCloudSetting.shared
    var body: some View {
        Toggle("Sync saves with GOG", isOn: $setting.on)
        if setting.on {
            Toggle("Upload newer saves automatically", isOn: $setting.autoUpload)
        }
    }
}
