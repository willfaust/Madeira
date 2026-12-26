// SPDX-License-Identifier: GPL-3.0-only
// Portions copyright 2026 thebcd69 (BCD), https://github.com/thebcd69/bcd-games (GPL-3.0-only), modified for Madeira on 2026-12-23.
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
//
// Screen effects: the running game's effects (ScreenEffectsEngine.m) and the rows that change them, in
// Game details › Display and in the Session menu, where a change shows at once.
// Off switch: env.MADEIRA_SCREEN_FX = 0 (no rows, no effects).

import SwiftUI
import UniformTypeIdentifiers

extension ScreenEffects {
    /// The app-wide switch, for the rows.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_SCREEN_FX") }
    /// (hunt-screen-effects) env.MADEIRA_HUNT_SCREEN_EFFECTS = 0: "Off" and a color table added again as before.
    static var huntFixes: Bool { MadeiraConfig.flag("MADEIRA_HUNT_SCREEN_EFFECTS") }
    /// (hunt-screen-effects) What a game without a line of its own uses: madeira.cfg's effects.
    static var appWide: String? { huntFixes ? MadeiraConfig.get(key) : nil }
    /// (hunt-screen-effects) The line to keep: "Off" needs one of its own where madeira.cfg turns effects on for every game.
    static func kept(_ c: Config) -> String? { c.text ?? (Config(appWide).isOn ? Look.off.rawValue : nil) }

    /// The effects the running game started with or was given since; what the Session menu shows.
    private(set) static var current: String?

    static var folder: URL { URL.applicationSupportDirectory.appendingPathComponent("ScreenEffects", isDirectory: true) }
    static func tables() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter(isTableName)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    /// Keeps a copy of a picked .cube file, after reading it once to see that it works.
    static func addTable(_ source: URL) throws -> String {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let size = try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int ?? 0
        guard size > 0, size <= Table.maxBytes else { throw TableError.tooLarge }
        let data = try Data(contentsOf: source)
        _ = try Table(data)
        let name = tableName(for: source.lastPathComponent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
        if huntFixes { rewritten = name }   // (hunt-screen-effects) the file behind the name in use may have changed
        return name
    }
    static func deleteTable(_ name: String) {
        guard isTableName(name) else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
    }

    /// At launch: this game's `screen-fx` line, else madeira.cfg's. A game's own
    /// `env.MADEIRA_SCREEN_FX = 0` counts too.
    static func atLaunch(_ gameLines: [String: String]) {
        let off = gameLines["env.MADEIRA_SCREEN_FX"].map { ["0", "off", "no", "false"].contains($0.lowercased()) } ?? !enabled
        let config = off ? Config() : Config(gameLines[key] ?? MadeiraConfig.get("screen-fx"))
        apply(config)
        if let text = config.text { LogStore.shared.log("[screen-fx] this game starts with \(text) (off: env.MADEIRA_SCREEN_FX = 0)") }
    }
    static func ended() {
        current = nil; loadedTable = ""
        loads.sync { wanted = "" }
        madeira_sfx_reset()
    }

    private static let loads = DispatchQueue(label: "madeira.screen-fx", qos: .userInitiated)
    private static var wanted = ""        // on `loads`: the table the last apply asked for
    private static var loadedTable = ""   // main thread
    private static var rewritten = ""     // main thread, (hunt-screen-effects): a table file written since it was last loaded

    /// Main thread. The numbers count at once; a color table is read off the main thread and follows.
    static func apply(_ config: Config) {
        current = config.text
        var p = MadeiraScreenEffectsParams()
        p.sharpen = Float(config.sharpen) / 100
        p.vibrance = Float(config.vibrance) / 100
        p.contrast = Float(config.contrast) / 100
        p.brightness = Float(config.brightness) / 100
        p.gamma = Float(config.gamma) / 100
        p.vignette = Float(config.vignette) / 100
        p.bloom = Float(config.bloom) / 100
        p.crt = Float(config.crt) / 100
        p.lut_strength = Float(config.tableStrength) / 100
        p.fxaa = config.fxaa ? 1 : 0
        madeira_sfx_set_params(&p)
        guard config.table != loadedTable || (!config.table.isEmpty && config.table == rewritten) else { return }
        rewritten = ""
        loadedTable = config.table
        let name = config.table, file = folder.appendingPathComponent(name)
        loads.sync { wanted = name }
        if name.isEmpty { madeira_sfx_set_lut(0, nil, nil, nil); return }
        loads.async {
            do {
                let table = try Table(Data(contentsOf: file))
                guard wanted == name else { return }
                madeira_sfx_set_lut(Int32(table.size), table.rgba, table.low, table.high)
            } catch {
                guard wanted == name else { return }
                madeira_sfx_set_lut(0, nil, nil, nil)
                LogStore.shared.log("[screen-fx] the color table \(name) could not be read: \(error.localizedDescription)", level: .error)
            }
        }
    }
}

/// The look, the sliders and the color tables. `text` is the game's `screen-fx` value (nil = off).
struct ScreenEffectsRows: View {
    let text: String?
    /// The Session menu: every change shows on the running game while a slider moves.
    var live = false
    let commit: (String?) -> Void

    @State private var draft: ScreenEffects.Config?   // while a slider moves
    @State private var tables: [String] = []
    @State private var picking = false
    @State private var problem: String?

    @State private var stored = 0   // drawn again after a change that `text` does not show

    private var config: ScreenEffects.Config { draft ?? ScreenEffects.Config(live && stored >= 0 ? ScreenEffects.current : text ?? ScreenEffects.appWide) }
    private func store(_ c: ScreenEffects.Config) {
        draft = nil; stored += 1
        if live { ScreenEffects.apply(c) }
        commit(ScreenEffects.kept(c))
    }

    var body: some View {
        picker
        if config.isOn {
            Text("Uses 4 to 15 MB of memory and a little of the graphics chip. For Direct3D games; OpenGL and Vulkan games stay as they are.")
                .font(.caption).foregroundStyle(.secondary)
        }
        DisclosureGroup("Adjust the effects") {
            ForEach(ScreenEffects.dials, id: \.name) { slider($0) }
            Toggle("Smooth edges (FXAA)", isOn: Binding(get: { config.fxaa }, set: { var c = config; c.fxaa = $0; store(c) }))
            Picker("Color table", selection: Binding(get: { config.table }, set: { var c = config; c.table = $0; store(c) })) {
                Text("None").tag("")
                ForEach(tables, id: \.self) { Text(verbatim: String($0.dropLast(5))).tag($0) }
                if !config.table.isEmpty && !tables.contains(config.table) { Text(verbatim: config.table).tag(config.table) }
            }
            if !config.table.isEmpty { slider(ScreenEffects.tableDial) }
            Button("Add a color table (.cube)…", systemImage: "square.and.arrow.down") { problem = nil; picking = true }
                .fileImporter(isPresented: $picking, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data, .data]) { result in
                    do {
                        let name = try ScreenEffects.addTable(try result.get())
                        tables = ScreenEffects.tables()
                        var c = config; c.table = name; store(c)
                    } catch { problem = error.localizedDescription }
                }
            if !config.table.isEmpty {
                Button("Delete this color table", systemImage: "trash", role: .destructive) {
                    ScreenEffects.deleteTable(config.table)
                    tables = ScreenEffects.tables()
                    var c = config; c.table = ""; store(c)
                }
            }
            if let problem { Text(verbatim: problem).font(.caption).foregroundStyle(.orange) }
        }
        .onAppear { tables = ScreenEffects.tables() }
        .onDisappear { if let c = draft { store(c) } }
    }

    @ViewBuilder private var picker: some View {
        let looks = ScreenEffects.Look.allCases
        let row = Picker("Screen effects", selection: Binding(get: { config.look?.rawValue ?? "" }, set: { v in
            if let look = ScreenEffects.Look(rawValue: v) { store(look.config) }
        })) {
            ForEach(looks, id: \.rawValue) { Text(verbatim: $0.title).tag($0.rawValue) }
            if config.look == nil { Text("Your own mix").tag("") }
        }
        if live {
            row.pickerStyle(.menu).padRow("ss-screenfx", when: PadSessionMenu.on) {
                store((ScreenEffects.Look(rawValue: padNext(looks.map(\.rawValue), after: config.look?.rawValue ?? "")) ?? .off).config)
            }
        }
        else {
            row.padItem("gd-screenfx", cornerRadius: 12, inset: -6) {
                store((ScreenEffects.Look(rawValue: padNext(looks.map(\.rawValue), after: config.look?.rawValue ?? "")) ?? .off).config)
            }
        }
    }

    private func slider(_ dial: ScreenEffects.Dial) -> some View {
        let value = config[keyPath: dial.path]
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(verbatim: dial.title)
                Spacer()
                Text(verbatim: dial.name == "gamma" ? String(format: "%.2f", Double(value) / 100) : "\(value)").foregroundStyle(.secondary).monospacedDigit()
            }.font(.subheadline)
            Slider(value: Binding(get: { Double(value) }, set: { v in
                var c = config
                c[keyPath: dial.path] = Int(v.rounded())
                draft = c
                if live { ScreenEffects.apply(c) }
            }), in: Double(dial.range.lowerBound)...Double(dial.range.upperBound)) { moving in
                if !moving, let c = draft { store(c) }
            }
            .accessibilityLabel(Text(verbatim: dial.title))
        }
    }
}
