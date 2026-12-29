// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 thebcd69 (BCD)
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md. Modified for Madeira in December 2026: the names, the
// folder, Madeira's rows and words, no Vulkan part, and the older Steam versions tried when the current one does not fit.
// Portions copyright 2026 The Porthole authors: code taken from https://github.com/tylerkaska112/Porthole (commit 99ec315:
// app/Sources/Core/LosslessScaling.swift) under GPL-3.0-or-later and modified for BCD in November 2026. See THIRD-PARTY-NOTICES.md.
//
// Lossless Scaling frame generation, the part that touches Steam, the Keychain and files (the rules are in LosslessScaling.swift). It
// checks the signed-in account's licence list, downloads Lossless Scaling from Steam with that account, seals its `Lossless.dll` on this
// device, and, for a game whose own line `lossless-scaling` asks for it, writes the frame generation's shaders into the prefix for the
// length of the session (C:\ProgramData\Madeira\lsfg.bin) with the control file the engine reads (dxmt/src/d3d11/d3d11_lsfg.hpp).
// Nothing here runs for a game without that line, except removing those files if an earlier session left them.
// Off switch: env.MADEIRA_LOSSLESS = 0 (no rows, no extra frames).

import CryptoKit
import Security
import SwiftUI

/// The files and the Keychain: plain calls that any thread may make.
enum LosslessFiles {
    private static var fm: FileManager { FileManager.default }
    static var root: URL {
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LosslessScaling", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static var sealedURL: URL { root.appendingPathComponent("Lossless.dll.sealed") }
    static var receiptURL: URL { root.appendingPathComponent("license.json") }
    static var downloadURL: URL { root.appendingPathComponent("download", isDirectory: true) }
    static var prefixFolder: URL { MadeiraDock.drive.appendingPathComponent(LosslessScaling.folder, isDirectory: true) }
    static var shaderFileURL: URL { prefixFolder.appendingPathComponent(LosslessScaling.shaderFile) }
    static var controlFileURL: URL { prefixFolder.appendingPathComponent(LosslessScaling.controlFile) }
    static var statusFileURL: URL { prefixFolder.appendingPathComponent(LosslessScaling.statusFile) }

    /// A random secret that exists only on this device (Keychain, this device only, after first unlock). The keys are made from it.
    static func deviceSecret() -> SymmetricKey {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "madeira.lossless-scaling",
                                    kSecAttrAccount as String: "device"]
        var read = query; read[kSecReturnData as String] = true; read[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        if SecItemCopyMatching(read as CFDictionary, &out) == errSecSuccess, let data = out as? Data, data.count == 32 { return SymmetricKey(data: data) }
        let fresh = SymmetricKey(size: .bits256)
        var add = query
        add[kSecValueData as String] = fresh.withUnsafeBytes { Data($0) }
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemDelete(query as CFDictionary)
        SecItemAdd(add as CFDictionary, nil)
        return fresh
    }
    static func receiptKey() -> SymmetricKey { LosslessLicence.receiptKey(deviceSecret: deviceSecret()) }

    /// The signed-in account as the receipt knows it (nil: nobody is signed in).
    static var account: String? { SteamSignIn.accountName.map(LosslessLicence.account(name:)) }

    static func receipt() -> LosslessLicence.Receipt? {
        (try? Data(contentsOf: receiptURL)).flatMap { try? JSONDecoder().decode(LosslessLicence.Receipt.self, from: $0) }
    }
    static func save(_ r: LosslessLicence.Receipt) {
        if let data = try? JSONEncoder().encode(r) { try? data.write(to: receiptURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
    }
    static var installed: Bool { fm.fileExists(atPath: sealedURL.path) }
    static func status(_ receipt: LosslessLicence.Receipt?) -> LosslessLicence.Status? {
        guard let receipt else { return nil }
        return LosslessLicence.status(of: receipt, now: Date(), signedInAccount: account, key: receiptKey())
    }
    static func setup(owned: Bool? = nil) -> LosslessScaling.Setup {
        LosslessScaling.Setup(signedIn: SteamSignIn.isSignedIn, owned: owned, installed: installed, status: status(receipt()))
    }

    /// The file's bytes, only while the receipt is valid for the account in use and the file opens with this device's and account's key.
    /// Every use moves the receipt's `lastSeen` forward, which is how a clock set back is noticed.
    static func dllData() -> Data? {
        guard installed, let r = receipt(), case .valid? = status(r), let account, let sealed = try? Data(contentsOf: sealedURL),
              let file = try? LosslessLicence.open(sealed, deviceSecret: deviceSecret(), account: account) else { return nil }
        save(LosslessLicence.seen(r, now: Date(), key: receiptKey()))
        return file
    }

    static func removeSessionFiles() {
        for file in [shaderFileURL, controlFileURL, statusFileURL] { try? fm.removeItem(at: file) }
    }

    /// Writes the frame generation's shaders for the game about to start. False when the licence is not valid, the file will not open,
    /// it is a version without the shaders the passes need, or there is no C: drive yet (it is made on the very first start).
    static func prepareForGame() -> Bool {
        guard fm.fileExists(atPath: MadeiraDock.drive.path), let dll = dllData(), let box = LosslessShaders.container(from: dll) else { return false }
        try? fm.createDirectory(at: prefixFolder, withIntermediateDirectories: true)
        return (try? box.write(to: shaderFileURL, options: [.atomic])) != nil
    }

    static func write(_ control: LosslessScaling.Control, hz: Int) {
        try? fm.createDirectory(at: prefixFolder, withIntermediateDirectories: true)
        try? control.text(hz: hz).write(to: controlFileURL, atomically: true, encoding: .utf8)
    }
}

extension LosslessScaling {
    /// The app-wide switch, for the rows.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_LOSSLESS") }

    /// What the rows show: a game's own setting (0 = off), else madeira.cfg's; and what to keep for a choice: "Off" needs a line of its
    /// own (0) where madeira.cfg turns it on for every game.
    static func shown(_ own: Int?) -> Int? { own.map { generated(String($0)) } ?? generated(MadeiraConfig.get(key)) }
    static func kept(_ choice: Int?) -> Int? { choice ?? (generated(MadeiraConfig.get(key)) == nil ? nil : 0) }

    /// Frames are being added in the running game (read by ProMotionIntent and VideoFrames from any thread).
    private(set) static var running = false
    /// This session was started with the game's line on: the engine reads the control file, so the menu's changes count at once.
    private(set) static var live = false
    /// What is set for the running game.
    private(set) static var control = Control()

    /// At launch, before the game draws and before VideoFrames.atLaunch: this game's `lossless-scaling` line, else madeira.cfg's. With a
    /// valid setup the shaders and a fresh control file go into the prefix and the engine is told where they are. Without the line
    /// nothing is exported, and anything an earlier session left in the prefix is removed. `linux`: the game starts on Wine Linux,
    /// which does not draw with DXMT.
    static func atLaunch(_ gameLines: [String: String], linux: Bool) {
        ended()   // a start that died before its session could end
        LosslessFiles.removeSessionFiles()
        unsetenv("MADEIRA_LSFG_CTL")
        unsetenv("MADEIRA_LSFG_SHADERS")
        func line(_ key: String) -> String? { gameLines[key] ?? MadeiraConfig.get(key) }
        guard let added = generated(line(key)) else { return }
        let off = gameLines["env.MADEIRA_LOSSLESS"].map { ["0", "off", "no", "false"].contains($0.lowercased()) } ?? !enabled
        let why = off ? "env.MADEIRA_LOSSLESS = 0" : linux ? "the game runs on Wine Linux"
            : LosslessFiles.prepareForGame() ? nil : "it is not ready (\(LosslessFiles.setup().words))"
        if let why {
            LogStore.shared.log("[lossless] this game asks for Lossless Scaling frame generation, not used: \(why)")
            return
        }
        control = Control(enabled: true, generated: added, flow: flow(line(flowKey)), performance: line(qualityKey) != "1")
        live = true
        LosslessFiles.write(control, hz: ProMotionIntent.panelMaxFPS)
        setenv("MADEIRA_LSFG_CTL", windowsControlPath, 1)
        setenv("MADEIRA_LSFG_SHADERS", windowsShaderPath, 1)
        // One frame generator at a time: MetalFX's stays off for this session (the app's switch wins over the game's line).
        _ = madeira_fgl_set(0)
        follow()
        LogStore.shared.log("[lossless] rev=lossless-scaling-1 frame generation on for this game: \(added) added per frame, motion search 1/\(control.flow), "
            + "\(control.performance ? "lighter" : "quality") passes, screen \(ProMotionIntent.panelMaxFPS) Hz (off: env.MADEIRA_LOSSLESS = 0)")
        DispatchQueue.main.async { holdPanel() }
    }

    /// Session menu, main thread: at once.
    static func change(to next: Control) {
        guard live, next != control else { return }
        control = next
        if next.enabled, !FileManager.default.fileExists(atPath: LosslessFiles.shaderFileURL.path), !LosslessFiles.prepareForGame() { control.enabled = false }
        LosslessFiles.write(control, hz: ProMotionIntent.panelMaxFPS)
        follow()
        holdPanel()
        LogStore.shared.log("[lossless] changed in the menu: \(control.enabled ? "\(control.generated) added" : "off"), motion search 1/\(control.flow), "
            + (control.performance ? "lighter passes" : "quality passes"))
    }

    /// The frame-rate limit counts every frame shown, and the panel has room for them (ProMotionIntent.maxHz).
    private static func follow() {
        running = control.enabled
        madeira_lsfg_set_shown(control.enabled ? Int32(control.generated + 1) : 1)
    }
    private static func holdPanel() {
        if !ObeliskLinuxSession.shared.isGameSession { ProMotionIntent.apply(mode: madeira_get_vsync_locked()) }
    }

    /// What the engine said last (state, game, generated, message ...). Empty when it has said nothing.
    static func engineStatus() -> [String: String] {
        guard live, let text = try? String(contentsOf: LosslessFiles.statusFileURL, encoding: .utf8) else { return [:] }
        return parse(status: text)
    }

    /// The game is over: the shaders and the control files do not stay in the prefix.
    static func ended() {
        guard live else { return }
        live = false
        control = Control()
        follow()
        _ = madeira_fgl_set(-1)
        unsetenv("MADEIRA_LSFG_CTL")
        unsetenv("MADEIRA_LSFG_SHADERS")
        LosslessFiles.removeSessionFiles()
    }
}

/// The setup in Settings: the check of the purchase and the download, with the player's own Steam account.
@MainActor
final class LosslessSetupModel: ObservableObject {
    static let shared = LosslessSetupModel()

    @Published private(set) var busy: String?
    @Published private(set) var progress: Double?
    @Published private(set) var message: String?
    @Published private(set) var setup = LosslessFiles.setup()
    /// What Steam's licence list said at the last check; nil: not asked yet.
    private var owned: Bool?
    private let fm = FileManager.default

    func refresh() { setup = LosslessFiles.setup(owned: owned) }

    /// After the Steam library was read online: a receipt with few days left, or none, is made new when Steam still lists the purchase,
    /// so nobody has to come here every week. A "no" changes nothing here: the receipt runs out by itself, and the button says why.
    func renewIfDue() {
        guard LosslessScaling.enabled, busy == nil, LosslessFiles.installed, let old = LosslessFiles.receipt(),
              LosslessLicence.renewalDue(LosslessFiles.status(old)), let account = LosslessFiles.account else { return }
        Task {
            guard let has = try? await SteamOwnedLibrary.shared.licenceNow(appID: UInt32(LosslessLicence.appID)), LosslessFiles.account == account else { return }
            LogStore.shared.log("[lossless] weekly check: Steam \(has ? "lists" : "does not list") Lossless Scaling on this account")
            if has, LosslessFiles.installed { LosslessFiles.save(LosslessLicence.issue(account: account, now: Date(), key: LosslessFiles.receiptKey())) }
            refresh()
        }
    }

    func check() { Task { _ = await verify() } }
    func setUp() { Task { await download() } }

    /// Asks Steam, over the network, whether the signed-in account has a licence for Lossless Scaling, and writes a fresh receipt when it
    /// has. A refund or a revoked licence is noticed here: the stored file is removed.
    private func verify() async -> Bool {
        guard busy == nil else { return false }
        message = nil
        guard SteamSignIn.isSignedIn, let account = LosslessFiles.account else { refresh(); return false }
        busy = L("Checking your Steam purchase…")
        defer { busy = nil; refresh() }
        do {
            let has = try await SteamOwnedLibrary.shared.licenceNow(appID: UInt32(LosslessLicence.appID))
            // The account may have been switched while Steam was asked: that answer is not about this one.
            guard LosslessFiles.account == account else { return false }
            owned = has
            LogStore.shared.log("[lossless] Steam \(has ? "lists" : "does not list") Lossless Scaling on this account")
            if has {
                // A file sealed for another account does not open with this one: it goes, so the page offers the download again.
                if let old = LosslessFiles.receipt(), old.account != account { deleteFiles() }
                LosslessFiles.save(LosslessLicence.issue(account: account, now: Date(), key: LosslessFiles.receiptKey()))
            } else if LosslessFiles.installed || LosslessFiles.receipt() != nil {
                deleteFiles()
                message = L("This Steam account has no license for Lossless Scaling, so the stored file was removed.")
            }
            return has
        } catch {
            message = String(format: L("Checking your Steam purchase did not work: %@"), SteamSignIn.message(error))
            return false
        }
    }

    /// Downloads Lossless Scaling from Steam with the player's own account (Steam only releases the files to a licensed account), keeps
    /// only `Lossless.dll`, sealed, and deletes the rest. There is no other way to bring the file in. The current version is taken when
    /// its LSFG 3.1 shaders are the ones the passes know; if not, the older versions Steam keeps as branches.
    private func download() async {
        guard await verify(), let account = LosslessFiles.account else { return }
        busy = L("Downloading from Steam…"); progress = 0
        defer { busy = nil; progress = nil; try? fm.removeItem(at: LosslessFiles.downloadURL); refresh() }
        var spare: Data?, file: Data?, seen = false
        do {
            for branch in LosslessShaders.branches where file == nil {
                try? fm.removeItem(at: LosslessFiles.downloadURL)
                try fm.createDirectory(at: LosslessFiles.downloadURL, withIntermediateDirectories: true)
                let folder: URL?
                do {
                    folder = try await SteamOwnedLibrary.shared.downloadForApp(appID: UInt32(LosslessLicence.appID), branch: branch, steamApps: LosslessFiles.downloadURL) { [weak self] p in
                        self?.progress = p.totalBytes > 0 ? min(1, Double(p.doneBytes) / Double(p.totalBytes)) : nil
                    }
                } catch where seen {   // an older version that does not come: what the current one gave decides
                    LogStore.shared.log("[lossless] version \(branch): \(SteamOwnedLibrary.reason(error))")
                    continue
                }
                guard let folder else { continue }
                seen = true
                guard let dll = fm.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap({ $0 as? URL }).first(where: { $0.lastPathComponent.lowercased() == "lossless.dll" }),
                      let data = try? Data(contentsOf: dll), data.count > 1024 else {
                    LogStore.shared.log("[lossless] version \(branch): no Lossless.dll in it")
                    continue
                }
                let fit = LosslessShaders.fit(data)
                LogStore.shared.log("[lossless] version \(branch): Lossless.dll \(data.count) bytes, sha256 \(LosslessLicence.sha256(data).prefix(16)), LSFG 3.1 shaders: \(fit)")
                if fit == .yes { file = data } else if fit == .unsure, spare == nil { spare = data }
            }
            guard let data = file ?? spare else {
                message = L("This version of Lossless Scaling does not have the frame generation Madeira knows (LSFG 3.1).")
                return
            }
            guard LosslessFiles.account == account else { return }
            let sealed = try LosslessLicence.seal(data, deviceSecret: LosslessFiles.deviceSecret(), account: account)
            try sealed.write(to: LosslessFiles.sealedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            LogStore.shared.log("[lossless] Lossless.dll sealed on this device")
        } catch {
            message = String(format: L("Downloading Lossless Scaling did not work: %@"), SteamSignIn.message(error))
        }
    }

    private func deleteFiles() {
        for file in [LosslessFiles.sealedURL, LosslessFiles.receiptURL] { try? fm.removeItem(at: file) }
        if !LosslessScaling.live { LosslessFiles.removeSessionFiles() }
    }
    func remove() { deleteFiles(); message = nil; refresh() }
}

/// Settings › Display and Graphics › Lossless Scaling.
struct LosslessSettingsSection: View {
    @ObservedObject private var model = LosslessSetupModel.shared

    var body: some View {
        Section {
            Text(verbatim: model.busy ?? model.setup.words)
            if let progress = model.progress { ProgressView(value: progress) }
            if let message = model.message { Text(verbatim: message).font(.caption).foregroundStyle(.red) }
            if model.busy == nil {
                if model.setup.installed {
                    Button("Check my Steam purchase again", systemImage: "checkmark.seal") { model.check() }
                        .disabled(!model.setup.signedIn).padRow("dg-lossless-check") { model.check() }
                    if model.setup.usable == false {
                        Button("Set up again", systemImage: "arrow.down.circle") { model.setUp() }
                            .disabled(!model.setup.signedIn).padRow("dg-lossless-again") { model.setUp() }
                    }
                    Button("Remove from this device", systemImage: "trash", role: .destructive) { model.remove() }
                        .padRow("dg-lossless-remove") { model.remove() }
                } else {
                    Button("Check my purchase and download from Steam", systemImage: "arrow.down.circle") { model.setUp() }
                        .disabled(!model.setup.signedIn).padRow("dg-lossless-download") { model.setUp() }
                }
            }
        } header: { Text("Lossless Scaling (experimental)") } footer: {
            Text("For frame generation with your own copy of Lossless Scaling, a program sold on Steam. Madeira asks Steam whether your account owns it, downloads it with your account and keeps its file sealed on this device. The purchase is checked again every week. Then pick it for a game in Game details, under Display.")
        }
        .onAppear { model.refresh() }
    }
}

/// Game details › Display: the choice, and what it needs. `frames` is the game's own setting (nil = off).
struct LosslessGameRows: View {
    let frames: Int?
    let commit: (Int?) -> Void
    @ObservedObject private var model = LosslessSetupModel.shared

    var body: some View {
        Picker("Lossless Scaling (experimental)", selection: Binding(get: { frames }, set: { commit($0) })) { LosslessScaling.choiceRows }
            .padItem("gd-lossless", cornerRadius: 12, inset: -6) { commit(padNext(LosslessScaling.choices, after: frames)) }
            .onAppear { model.refresh() }
        if frames != nil {
            Group {
                if !model.setup.usable { Text("Set Lossless Scaling up first: Settings › Display and Graphics.").foregroundStyle(.orange) }
                Text("Your own copy of Lossless Scaling makes frames between the game's frames. It uses more graphics power and adds a little delay. For Direct3D 10, 11 and 12 games. The FPS limit counts every frame shown.")
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
        }
    }
}

extension LosslessScaling {
    static let choices: [Int?] = [nil, 1, 2, 3]
    @ViewBuilder static var choiceRows: some View {
        Text("Off").tag(Int?.none)
        Text("2× (one frame added)").tag(Int?.some(1))
        Text("3× (two frames added)").tag(Int?.some(2))
        Text("4× (three frames added)").tag(Int?.some(3))
    }
}

/// The Session menu's rows, for a game that was started with it: every change counts at once.
struct LosslessSessionRows: View {
    @State private var control = LosslessScaling.control
    /// Keeps the choice for the game's next start.
    let keep: (LosslessScaling.Control) -> Void

    private func change(_ edit: (inout LosslessScaling.Control) -> Void) {
        var next = control
        edit(&next)
        LosslessScaling.change(to: next)
        control = LosslessScaling.control
        keep(control)
    }

    var body: some View {
        let frames = Binding<Int?>(get: { control.enabled ? control.generated : nil },
                                   set: { v in change { $0.enabled = v != nil; if let v { $0.generated = v } } })
        let light = Binding(get: { control.performance }, set: { v in change { $0.performance = v } })
        let flow = Binding(get: { LosslessScaling.flowStep(control.flow) }, set: { v in change { $0.flow = v } })
        Picker("Lossless Scaling (experimental)", selection: frames) { LosslessScaling.choiceRows }
            .pickerStyle(.menu).padPicker("ss-lossless", frames, LosslessScaling.choices, when: PadSessionMenu.on)
            .onAppear { control = LosslessScaling.control }
        if control.enabled {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(verbatim: LosslessScaling.words(control: control, status: LosslessScaling.engineStatus()))
            }
            .font(.caption).foregroundStyle(.secondary)
            Toggle("Lighter passes", isOn: light).padToggle("ss-lossless-light", light, when: PadSessionMenu.on)
            Picker("Motion search detail", selection: flow) {
                Text("Full").tag(1.0)
                Text("Three quarters").tag(1.33)
                Text("Half").tag(2.0)
                Text("A quarter").tag(4.0)
            }
            .pickerStyle(.menu).padPicker("ss-lossless-flow", flow, LosslessScaling.flowSteps, when: PadSessionMenu.on)
        }
    }
}
