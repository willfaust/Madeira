// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 camhawk
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  (layout-share) Game details › Controller Layouts: one game's touch controls and
//  controller settings on their own, as a small file, a line of text, or a community
//  layout other players use with one tap. Share Setup (GameSetupShare.swift) carries
//  them too, but only with the whole setup, and applying a setup replaces the game's
//  config as well; a layout touches nothing but the control fields.
//
//  A layout = the library entry fields GameSetup.controlKeys names (touchControls,
//  controls, zones, controlOpacity, controlSize, controllerMode, controllerBinds,
//  padMouseVertical, padAssist). Control positions are fractions of the screen, so a
//  layout made on an iPhone opens on an iPad too; the list shows same-device ones first.
//
//  Community layouts live on the Get Help server under their own addresses
//  (/layouts/..., worker src/layouts.ts), not in Get Help. Nothing personal is sent:
//  the fields above, the game's title and Steam id, a tag from a fixed list, phone or
//  pad, and the build. The server keeps only a salted hash of the install id Get Help
//  already uses (for one vote per device and the daily upload limit).
//
//  Switch (Documents/madeira.cfg, app-wide):
//    env.MADEIRA_LAYOUT_SHARE = 1    shows Controller Layouts on the game page (default OFF)
//  The server's own off switch: var LAYOUTS = "off" (list empty, sharing refused).
//
//  Everything above "MARK: Views" is Foundation only (host check compiles it).

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// One game's controls, as JSON values.
struct ControlLayout {
    static let format = "madeira-layout"
    static let version = 1
    static let textPrefix = "madeira-layout:1:"
    static let fileExtension = "madeiralayout"
    /// The entry fields a layout carries; the same list Apply Shared Setup's "Touch controls and controller" uses.
    static let keys: Set<String> = [
        "touchControls", "controls", "zones", "controlOpacity", "controlSize", "controllerMode",
        "controllerBinds", "padMouseVertical", "padAssist",
    ]

    var title: String
    var steamAppID: Int?
    /// "phone" or "pad": where it was made.
    var device: String
    var appVersion: String?
    var fields: [String: Any]

    enum ReadError: LocalizedError {
        case notALayout, newerVersion, empty
        var errorDescription: String? {
            switch self {
            case .notALayout: "This is not a Madeira controller layout."
            case .newerVersion: "This layout was made by a newer Madeira. Update Madeira to use it."
            case .empty: "This layout has no touch controls or controller settings."
            }
        }
    }

    /// The control fields of an entry's JSON.
    static func pick(_ entryJSON: [String: Any]) -> [String: Any] {
        entryJSON.filter { keys.contains($0.key) && !($0.value is NSNull) }
    }

    /// The target entry's JSON with its control fields replaced by `fields`: a control
    /// field the layout leaves out goes back to unset, everything else stays.
    static func merge(_ fields: [String: Any], into target: [String: Any]) -> [String: Any] {
        var out = target.filter { !keys.contains($0.key) }
        for (k, v) in fields where keys.contains(k) { out[k] = v }
        return out
    }

    // MARK: Counts (for the rows)

    var buttons: Int { (fields["controls"] as? [Any])?.count ?? 0 }
    var zones: Int { (fields["zones"] as? [Any])?.count ?? 0 }
    var hasController: Bool {
        fields["controllerMode"] != nil || !((fields["controllerBinds"] as? [String: Any])?.isEmpty ?? true) || fields["padAssist"] != nil
    }
    var isEmpty: Bool { buttons == 0 && zones == 0 && !hasController }
    static func describe(buttons: Int, zones: Int, controller: Bool) -> String {
        var parts: [String] = []
        if buttons > 0 { parts.append(buttons == 1 ? "1 button" : "\(buttons) buttons") }
        if zones > 0 { parts.append(zones == 1 ? "1 zone" : "\(zones) zones") }
        if controller { parts.append(parts.isEmpty ? "controller settings only" : "controller settings") }
        return parts.isEmpty ? "Default controls" : parts.joined(separator: ", ")
    }
    var summary: String { Self.describe(buttons: buttons, zones: zones, controller: hasController) }

    // MARK: Encoding

    var json: [String: Any] {
        var out: [String: Any] = ["format": Self.format, "version": Self.version, "title": title, "device": device, "layout": fields]
        if let steamAppID { out["steamAppID"] = steamAppID }
        if let appVersion { out["appVersion"] = appVersion }
        return out
    }

    func data() throws -> Data { try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) }

    /// One line for a chat: the prefix, then base64 JSON.
    func text() throws -> String { Self.textPrefix + (try data()).base64EncodedString() }

    init(title: String, steamAppID: Int?, device: String, appVersion: String?, fields: [String: Any]) {
        self.title = title
        self.steamAppID = steamAppID
        self.device = device
        self.appVersion = appVersion
        self.fields = Self.pick(fields)
    }

    init(data: Data) throws {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["format"] as? String == Self.format, let fields = obj["layout"] as? [String: Any] else { throw ReadError.notALayout }
        guard (obj["version"] as? Int ?? 0) <= Self.version else { throw ReadError.newerVersion }
        self.init(title: obj["title"] as? String ?? "", steamAppID: obj["steamAppID"] as? Int,
                  device: obj["device"] as? String ?? "", appVersion: obj["appVersion"] as? String, fields: fields)
        if isEmpty { throw ReadError.empty }
    }

    /// The text form, found anywhere in a pasted message.
    init(text: String) throws {
        guard let r = text.range(of: Self.textPrefix) else { throw ReadError.notALayout }
        let b64 = text[r.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=" }
        guard let d = Data(base64Encoded: String(b64)) else { throw ReadError.notALayout }
        try self.init(data: d)
    }

    var fileName: String {
        let safe = title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return (safe.isEmpty ? "Layout" : String(safe.prefix(60))) + " controls." + Self.fileExtension
    }
}

/// The server's community layouts (Get Help server, /layouts/...).
enum CommunityLayouts {
    static var enabled: Bool { ControllersTab.layoutShareOn }   // controllers-tab: explicit env.MADEIRA_LAYOUT_SHARE = 0/1 wins, else the Settings › Controllers toggle (when that page is on), else off
    static let server = URL(string: "https://madeira-get-help.camhocnote4.workers.dev")!
    static let timeout: TimeInterval = 20

    /// The fixed tags a sharer picks from (no typing, so nothing to moderate). Same list as the server's TAGS.
    static let tags: [(id: String, title: String)] = [
        ("twin-stick", "Twin stick"), ("mouse-keys", "Mouse + keys"), ("racing", "Racing"), ("point-click", "Point and click"),
        ("platformer", "Platformer"), ("controller-only", "Controller only"), ("fighting", "Fighting"), ("strategy", "Strategy"),
        ("other", "Other"),
    ]
    static func tagTitle(_ id: String) -> String { tags.first { $0.id == id }?.title ?? "Layout" }

    struct Summary: Decodable, Identifiable, Equatable {
        var id: String
        var game: String
        var tag: String
        var device: String
        var app_version: String
        var made: String
        var buttons: Int
        var zones: Int
        var pad: Bool
        var works: Int
        var fails: Int
        var uses: Int
        var title: String { "\(CommunityLayouts.tagTitle(tag)) · \(device == "pad" ? "iPad" : "iPhone")" }
        var detail: String {
            let made = ControlLayout.describe(buttons: buttons, zones: zones, controller: pad)
            if works > 0 { return "Works for \(works) player\(works == 1 ? "" : "s") · \(made)" }
            return "New · \(made)"
        }
    }

    enum Failure: LocalizedError {
        case noKey, server(String), offline
        var errorDescription: String? {
            switch self {
            case .noKey: "This build can't reach the layout server."
            case .server(let m): m
            case .offline: "Couldn't reach the layout server. Check the connection and try again."
            }
        }
    }

    /// The build's server key (the one Get Help sends), nil when the build has none.
    static var key: String? {
        guard let key = (Bundle.main.infoDictionary?["MadeiraGetHelpKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              key.count >= 16, !key.hasPrefix("$(") else { return nil }
        return key
    }
    /// The same random id Get Help uses for its limits (the server keeps only a salted hash).
    static var installID: String {
        let d = UserDefaults.standard
        if let id = d.string(forKey: "get-help-install-id"), id.count == 36 { return id }
        let id = UUID().uuidString
        d.set(id, forKey: "get-help-install-id")
        return id
    }
    static var deviceKind: String { UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone" }

    private static func send(_ request: URLRequest) async throws -> [String: Any] {
        guard let key else { throw Failure.noKey }
        var r = request
        r.setValue(key, forHTTPHeaderField: "x-madeira-key")
        r.timeoutInterval = timeout
        let data: Data
        do { (data, _) = try await URLSession.shared.data(for: r) } catch { throw Failure.offline }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.offline }
        if obj["ok"] as? Bool != true { throw Failure.server(obj["message"] as? String ?? "The layout server said no.") }
        return obj
    }
    private static func get(_ path: String, _ query: [URLQueryItem]) -> URLRequest {
        var c = URLComponents(url: server.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        c.queryItems = query
        return URLRequest(url: c.url!)
    }
    private static func post(_ path: String, _ body: [String: Any]) throws -> URLRequest {
        var r = URLRequest(url: server.appendingPathComponent(path))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        var b = body
        b["install_id"] = installID
        r.httpBody = try JSONSerialization.data(withJSONObject: b)
        return r
    }

    static func list(game: String, steamAppID: Int?) async throws -> [Summary] {
        var q = [URLQueryItem(name: "game", value: game), URLQueryItem(name: "device", value: deviceKind)]
        if let steamAppID { q.append(URLQueryItem(name: "steam", value: String(steamAppID))) }
        let obj = try await send(get("layouts/list", q))
        let raw = try JSONSerialization.data(withJSONObject: obj["layouts"] ?? [])
        return (try? JSONDecoder().decode([Summary].self, from: raw)) ?? []
    }

    static func fetch(_ s: Summary, steamAppID: Int?) async throws -> ControlLayout {
        let obj = try await send(get("layouts/get", [URLQueryItem(name: "id", value: s.id)]))
        guard let fields = obj["layout"] as? [String: Any] else { throw Failure.server("That layout is gone.") }
        let layout = ControlLayout(title: s.game, steamAppID: steamAppID, device: s.device, appVersion: s.app_version, fields: fields)
        if layout.isEmpty { throw ControlLayout.ReadError.empty }
        return layout
    }

    /// Returns the layout's id and whether it waits for review before others see it.
    static func share(_ layout: ControlLayout, tag: String, appVersion: String) async throws -> (id: String, waiting: Bool) {
        var body: [String: Any] = ["game": layout.title, "tag": tag, "device": deviceKind, "app_version": appVersion, "layout": layout.fields]
        if let s = layout.steamAppID { body["steam_app"] = s }
        let obj = try await send(try post("layouts/share", body))
        return (obj["id"] as? String ?? "", obj["waiting"] as? Bool ?? false)
    }

    static func vote(_ id: String, worked: Bool) async throws { _ = try await send(try post("layouts/vote", ["id": id, "worked": worked])) }
    static func report(_ id: String) async throws { _ = try await send(try post("layouts/report", ["id": id])) }

    // MARK: Per-game memory: the last community layout used (asked "Did it work?" once) and Undo.

    private static func k(_ what: String, _ path: String) -> String { "layout-share.\(what).\(path)" }
    static func pendingVote(_ path: String) -> (id: String, title: String)? {
        guard let a = UserDefaults.standard.array(forKey: k("vote", path)) as? [String], a.count == 2 else { return nil }
        return (a[0], a[1])
    }
    static func setPendingVote(_ v: (id: String, title: String)?, _ path: String) {
        if let v { UserDefaults.standard.set([v.id, v.title], forKey: k("vote", path)) }
        else { UserDefaults.standard.removeObject(forKey: k("vote", path)) }
    }
    static func undoData(_ path: String) -> Data? { UserDefaults.standard.data(forKey: k("undo", path)) }
    static func setUndoData(_ d: Data?, _ path: String) { UserDefaults.standard.set(d, forKey: k("undo", path)) }
}

// MARK: Views

/// (hunt-layout-undo) Undo also gives the game its saved layout back. Off: env.MADEIRA_HUNT_LAYOUT_UNDO = 0.
enum HuntLayoutUndo {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT_LAYOUT_UNDO") }
}

extension ControlLayout {
    static let contentType = UTType(filenameExtension: fileExtension, conformingTo: .json) ?? .json

    /// A game's layout as it is now.
    init(entry: LibraryEntry) throws {
        let all = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any] ?? [:]
        self.init(title: entry.title, steamAppID: entry.steamAppID, device: CommunityLayouts.deviceKind,
                  appVersion: BuildStamp.text, fields: all)
    }

    /// Puts the layout into `entry` (the caller saves it). Only the control fields change; the
    /// old ones are kept for Undo.
    func apply(to entry: inout LibraryEntry) throws {
        let target = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any] ?? [:]
        var old = Self.pick(target)
        if HuntLayoutUndo.on { old["controlLayout"] = entry.controlLayout ?? "" }   // (hunt-layout-undo) "" = none
        let before = try JSONSerialization.data(withJSONObject: old)
        var updated = try JSONDecoder().decode(LibraryEntry.self, from: JSONSerialization.data(withJSONObject: Self.merge(fields, into: target)))
        if updated.controls != nil { updated.controlLayout = nil }   // a saved layout of this device's would take the edits
        try updated.validate()
        CommunityLayouts.setUndoData(before, entry.windowsPath)
        entry = updated
        LogStore.shared.log("[layout-share] applied a \(device) layout (\(summary)) to \(entry.title)")
    }

    /// Undo: the control fields from before the last apply.
    static func undo(_ entry: inout LibraryEntry) throws {
        guard let d = CommunityLayouts.undoData(entry.windowsPath),
              let old = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        let target = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any] ?? [:]
        var updated = try JSONDecoder().decode(LibraryEntry.self, from: JSONSerialization.data(withJSONObject: merge(old, into: target)))
        updated.controlLayout = entry.controlLayout
        // (hunt-layout-undo) apply let go of the saved layout the game used; its controls come back with it.
        if HuntLayoutUndo.on, let link = old["controlLayout"] as? String { updated.controlLayout = link.isEmpty ? nil : link }
        try updated.validate()
        CommunityLayouts.setUndoData(nil, entry.windowsPath)
        CommunityLayouts.setPendingVote(nil, entry.windowsPath)
        entry = updated
        LogStore.shared.log("[layout-share] undo on \(entry.title)")
    }

    func temporaryFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("layouts", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileName)
        try data().write(to: url, options: .atomic)
        return url
    }

    static func read(file url: URL) throws -> ControlLayout {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) <= 1024 * 1024 else { throw ReadError.notALayout }
        let bytes = try Data(contentsOf: url)
        if let l = try? ControlLayout(data: bytes) { return l }
        return try ControlLayout(text: String(decoding: bytes, as: UTF8.self))
    }

    /// Button spots for the preview: (x, y, size, label), fractions of the screen.
    var previewDots: [(x: Double, y: Double, s: Double, label: String)] {
        (fields["controls"] as? [[String: Any]] ?? []).map { c in
            var label = ""
            if let a = c["action"] as? [String: Any], let kind = a.keys.first {
                let inner = (a[kind] as? [String: Any])?["_0"]
                switch kind {
                case "pad": label = inner as? String ?? ""
                case "key": label = (inner as? Int).flatMap { $0 >= 0x30 && $0 <= 0x5A ? String(Character(UnicodeScalar(UInt8($0)))) : nil } ?? "Key"
                case "mouseLeft": label = "L"
                case "mouseRight": label = "R"
                case "joystickWASD": label = "WASD"
                case "joystickArrows": label = "↑↓"
                case "keyboardToggle": label = "⌨︎"
                default: label = ""
                }
            }
            return (c["nx"] as? Double ?? 0.5, c["ny"] as? Double ?? 0.5, c["scale"] as? Double ?? 1, label)
        }
    }
    var previewZones: [(x: Double, y: Double, w: Double, h: Double)] {
        (fields["zones"] as? [[String: Any]] ?? []).map { ($0["x"] as? Double ?? 0, $0["y"] as? Double ?? 0, $0["w"] as? Double ?? 0, $0["h"] as? Double ?? 0) }
    }
}

/// A drawing of a layout on a landscape screen.
struct ControlLayoutPreview: View {
    let layout: ControlLayout
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.17))
                ForEach(Array(layout.previewZones.enumerated()), id: \.offset) { _, z in
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Color.cyan.opacity(0.8), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .frame(width: z.w * g.size.width, height: z.h * g.size.height)
                        .offset(x: z.x * g.size.width, y: z.y * g.size.height)
                }
                ForEach(Array(layout.previewDots.enumerated()), id: \.offset) { _, d in
                    let size = max(18, min(60, 30 * d.s * g.size.width / 400))
                    Circle().fill(Color.white.opacity(0.3)).overlay(Circle().stroke(Color.white.opacity(0.7), lineWidth: 1.5))
                        .overlay(Text(d.label).font(.system(size: size * 0.3, weight: .semibold)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.5))
                        .frame(width: size, height: size)
                        .position(x: d.x * g.size.width, y: d.y * g.size.height)
                }
            }
        }
        .aspectRatio(19.5 / 9, contentMode: .fit)
        .accessibilityLabel("Layout preview: \(layout.summary)")
    }
}

/// Game details › Controller Layouts.
struct ControlLayoutsView: View {
    @Binding var entry: LibraryEntry
    /// Called after the entry changed (the game page saves it).
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var community: [CommunityLayouts.Summary] = []
    @State private var loading = true
    @State private var listError: String?
    @State private var chosen: CommunityLayouts.Summary?
    @State private var sharing = false
    @State private var importing = false
    @State private var exportFile: URL?
    @State private var copied = false
    @State private var message: String?
    @State private var vote: (id: String, title: String)?
    @State private var canUndo = false

    private var mine: ControlLayout? { try? ControlLayout(entry: entry) }

    var body: some View {
        NavigationStack {
            Form {
                if let vote {
                    Section {
                        HStack {
                            Button("Yes") { answer(vote.id, true) }.buttonStyle(.bordered)
                            Button("No") { answer(vote.id, false) }.buttonStyle(.bordered)
                        }
                    } header: { Text("Did the \(vote.title) layout work?") } footer: { Text("Your answer helps the best layouts rise to the top.") }
                }
                Section {
                    Label(mine?.summary ?? "Default controls", systemImage: "gamecontroller")
                    Button("Share to Community…", systemImage: "person.2") { sharing = true }.disabled(mine?.isEmpty ?? true)
                    if let exportFile { ShareLink(item: exportFile) { Label("Export Layout File", systemImage: "square.and.arrow.up") } }
                    Button(copied ? "Copied" : "Copy as Text", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        if let text = try? mine?.text() {
                            UIPasteboard.general.string = "\(entry.title) controls for Madeira: " + text
                            copied = true
                        }
                    }.disabled(mine?.isEmpty ?? true)
                    Button("Import Layout File…", systemImage: "square.and.arrow.down") { importing = true }
                    Button("Paste from Clipboard", systemImage: "doc.on.clipboard") { use { try ControlLayout(text: UIPasteboard.general.string ?? "") } }
                    if canUndo { Button("Undo Last Layout Change", systemImage: "arrow.uturn.backward") { undo() } }
                } header: { Text("Your layout") } footer: {
                    Text("A layout is only this game's touch controls and controller settings. Your game settings stay as they are.")
                }
                Section {
                    if loading { ProgressView() }
                    else if let listError { Text(listError).foregroundStyle(.secondary) }
                    else if community.isEmpty { Text("No layouts shared for this game yet.").foregroundStyle(.secondary) }
                    ForEach(community) { s in
                        Button { chosen = s } label: {
                            HStack {
                                Image(systemName: s.device == "pad" ? "ipad.landscape" : "iphone.landscape").foregroundStyle(.tint)
                                VStack(alignment: .leading) {
                                    Text(s.title).foregroundStyle(.primary)
                                    Text(s.detail).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("Use").font(.subheadline.weight(.semibold))
                            }
                        }
                    }
                } header: { Text("Community layouts for this game") } footer: {
                    Text("Use replaces only this game's touch controls and controller settings, from the next start. Undo is above.")
                }
            }
            .navigationTitle("Controller Layouts").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await refresh() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [ControlLayout.contentType, .json, .plainText, .data]) { result in
                use { try ControlLayout.read(file: result.get()) }
            }
            .sheet(item: $chosen) { s in
                CommunityLayoutSheet(summary: s, steamAppID: entry.steamAppID) { layout in
                    use({ layout }, vote: (s.id, s.title))
                }
            }
            .sheet(isPresented: $sharing) {
                if let mine { ShareLayoutSheet(layout: mine) { await refresh() } }
            }
            .alert("Controller layout", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(message ?? "") }
        }
    }

    private func refresh() async {
        vote = CommunityLayouts.pendingVote(entry.windowsPath)
        canUndo = CommunityLayouts.undoData(entry.windowsPath) != nil
        exportFile = try? mine.flatMap { $0.isEmpty ? nil : try $0.temporaryFile() }
        do {
            community = try await CommunityLayouts.list(game: entry.title, steamAppID: entry.steamAppID)
            listError = nil
        } catch {
            listError = error.localizedDescription
        }
        loading = false
    }

    private func use(_ read: () throws -> ControlLayout, vote v: (id: String, title: String)? = nil) {
        do {
            let layout = try read()
            try layout.apply(to: &entry)
            saved()
            CommunityLayouts.setPendingVote(v, entry.windowsPath)
            message = "Layout applied to \(entry.title). It shows the next time the game starts."
            Task { await refresh() }
        } catch {
            message = error.localizedDescription
        }
    }

    private func undo() {
        do {
            try ControlLayout.undo(&entry)
            saved()
            message = "Your previous layout is back."
            Task { await refresh() }
        } catch {
            message = error.localizedDescription
        }
    }

    private func answer(_ id: String, _ worked: Bool) {
        CommunityLayouts.setPendingVote(nil, entry.windowsPath)
        vote = nil
        Task { try? await CommunityLayouts.vote(id, worked: worked) }
    }
}

/// One community layout: a drawing of it, Use, Report.
struct CommunityLayoutSheet: View {
    let summary: CommunityLayouts.Summary
    let steamAppID: Int?
    let use: (ControlLayout) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var layout: ControlLayout?
    @State private var error: String?
    @State private var reported = false

    var body: some View {
        NavigationStack {
            Form {
                if let layout {
                    Section { ControlLayoutPreview(layout: layout).listRowInsets(EdgeInsets()) }
                } else if let error {
                    Section { Text(error).foregroundStyle(.red) }
                } else {
                    Section { ProgressView() }
                }
                Section("About") {
                    LabeledContent("Made on", value: "\(summary.device == "pad" ? "iPad" : "iPhone"), \(summary.app_version)")
                    LabeledContent("Works for", value: summary.works == 1 ? "1 player" : "\(summary.works) players")
                    LabeledContent("Has", value: ControlLayout.describe(buttons: summary.buttons, zones: summary.zones, controller: summary.pad))
                }
                Section {
                    Button("Use This Layout", systemImage: "checkmark.circle") {
                        if let layout { use(layout); dismiss() }
                    }.disabled(layout == nil)
                }
                Section {
                    Button(reported ? "Reported" : "Report Layout", role: .destructive) {
                        reported = true
                        Task { try? await CommunityLayouts.report(summary.id) }
                    }.disabled(reported)
                } footer: { Text("Report a layout that is broken or not for this game.") }
            }
            .navigationTitle(summary.title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task {
                do { layout = try await CommunityLayouts.fetch(summary, steamAppID: steamAppID) }
                catch { self.error = error.localizedDescription }
            }
        }
    }
}

/// Share to Community: pick a tag (no typing), see what is sent, Share.
struct ShareLayoutSheet: View {
    let layout: ControlLayout
    let done: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var tag = CommunityLayouts.tags[0].id
    @State private var busy = false
    @State private var result: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("What kind of layout?") {
                    Picker("Kind", selection: $tag) {
                        ForEach(CommunityLayouts.tags, id: \.id) { Text($0.title).tag($0.id) }
                    }.pickerStyle(.inline).labelsHidden()
                }
                Section {
                    Label("Touch buttons and zones", systemImage: "checkmark")
                    Label("Controller settings", systemImage: "checkmark")
                    Label("Game name, iPhone or iPad, Madeira version", systemImage: "checkmark")
                } header: { Text("What gets shared") } footer: {
                    Text("Nothing else: no name, no account, no logs. Layouts are anonymous.")
                }
                if let result { Section { Text(result) } }
            }
            .navigationTitle("Share Layout").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(result == nil ? "Cancel" : "Done") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Share") {
                        busy = true
                        Task {
                            do {
                                let r = try await CommunityLayouts.share(layout, tag: tag, appVersion: BuildStamp.text)
                                result = r.waiting ? "Shared. It shows for other players once it is checked." : "Shared. Other players can use it now."
                                LogStore.shared.log("[layout-share] shared \(layout.title) layout as \(tag)")
                                await done()
                            } catch {
                                result = error.localizedDescription
                            }
                            busy = false
                        }
                    }.disabled(busy || result != nil)
                }
            }
        }
    }
}
