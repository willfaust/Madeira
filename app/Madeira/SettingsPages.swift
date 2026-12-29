// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import CoreHaptics

// Settings in pages: the Settings tab (NewLookSettingsList) lists a few groups of rows, and
// each row opens a page (SettingsPageView) with its sections. The Search tab finds a page by
// its name or what it is for.

enum SettingsPages {
    enum Page: Hashable, CaseIterable {
        case steam, gog, itch, gamejolt, epic, ea, amazon, xbox, runtimes, displayGraphics, memory, pointer, controllers, jit, signing, storage, saves, drives,
             appearance, advanced, logs, credits, compatibility

        var title: String {
            switch self {
            case .steam: return "Steam and Dock"
            case .gog: return "GOG"
            case .itch: return "itch.io"
            case .gamejolt: return "Game Jolt"
            case .epic: return "Epic Games"
            case .ea: return "EA app"
            case .amazon: return "Amazon Games"
            case .xbox: return "Xbox"
            case .runtimes: return "Runtimes"
            case .displayGraphics: return "Display and Graphics"
            case .memory: return "Memory and sync"
            case .pointer: return "Pointer and touch"
            case .controllers: return "Controllers"
            case .jit: return "JIT"
            case .signing: return "Signing"
            case .storage: return "Storage"
            case .saves: return "Saves and backups"
            case .drives: return "External drives"
            case .appearance: return "Appearance"
            case .advanced: return "Advanced"
            case .logs: return "Logs"
            case .credits: return "Credits"
            case .compatibility: return "Game compatibility"
            }
        }

        var symbol: String {
            switch self {
            case .steam: return "shippingbox"
            case .gog: return "bag"
            case .itch: return "arrow.down.app"
            case .gamejolt: return "link.badge.plus"
            case .epic: return "gamecontroller"
            case .ea: return "arrow.down.circle"
            case .amazon: return "bag.badge.plus"
            case .xbox: return "xbox.logo"
            case .runtimes: return "puzzlepiece.extension"
            case .displayGraphics: return "display"
            case .memory: return "memorychip"
            case .pointer: return "cursorarrow"
            case .controllers: return "gamecontroller.fill"
            case .jit: return "bolt"
            case .signing: return "signature"
            case .storage: return "internaldrive"
            case .saves: return "externaldrive.badge.timemachine"
            case .drives: return "externaldrive"
            case .appearance: return "paintpalette"
            case .advanced: return "wrench.and.screwdriver"
            case .logs: return "doc.text.magnifyingglass"
            case .credits: return "heart"
            case .compatibility: return "checklist"
            }
        }

        /// The page's name in ids (the controller's highlight, Search).
        var key: String { String(describing: self) }

        /// The colour of the page's icon square.
        var color: Color {
            func rgb(_ value: Int) -> Color { Color(red: Double(value >> 16) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255) }
            switch self {
            case .steam: return rgb(0x2b5d93)
            case .gog: return rgb(0x2f7a8a)
            case .itch: return rgb(0xb8433b)
            case .gamejolt: return rgb(0x2f7f6f)
            case .epic: return rgb(0x4a4b52)
            case .ea: return rgb(0xb0732a)
            case .amazon: return rgb(0x1f729e)
            case .xbox: return rgb(0x107c10)
            case .runtimes: return rgb(0x6a5acd)
            case .displayGraphics: return rgb(0x2e8b57)
            case .memory: return rgb(0xc0574a)
            case .pointer: return rgb(0x5a5f6b)
            case .controllers: return rgb(0x3b6ea5)
            case .jit: return rgb(0xe0a000)
            case .signing: return rgb(0x3a8fb7)
            case .saves: return rgb(0x4b8f5a)
            case .storage, .drives, .advanced, .logs: return rgb(0x6b6f78)
            case .appearance: return rgb(0x4a8cff)
            case .credits: return rgb(0xc2415a)
            case .compatibility: return rgb(0x3f8f4f)
            }
        }

        /// One line saying what the page is for (Search shows it under the page's name).
        var blurb: String {
            switch self {
            case .steam: return L("Sign in to Steam and start games with Madeira Dock.")
            case .gog: return L("Sign in to GOG to install your GOG games.")
            case .itch: return L("Sign in to itch.io to install your itch.io games.")
            case .gamejolt: return L("Add a Game Jolt game by its link and download its Windows build.")
            case .epic: return L("Sign in to Epic Games to install your Epic games.")
            case .ea: return L("Sign in to the EA app to install your EA games.")
            case .amazon: return L("Sign in to Amazon Games to install your Amazon games.")
            case .xbox: return L("Sign in to Xbox to install your Xbox & Game Pass PC games.")
            case .runtimes: return L("The extra Windows parts some games need to start.")
            case .displayGraphics: return L("How games are drawn, and their frame rate on this screen.")
            case .memory: return L("How games use this device's memory.")
            case .pointer: return L("The mouse pointer and touch in games.")
            case .controllers: return L("The controllers that are connected, which player each is, and community controller layouts.")
            case .jit: return L("JIT lets games run fast. Madeira needs it to play.")
            case .signing: return L("When this copy of Madeira needs signing again.")
            case .storage: return L("See what is using space, and delete games and leftovers.")
            case .saves: return L("Back up your game saves and bring them back.")
            case .drives: return L("Keep games on an external drive.")
            case .appearance: return L("The size of the Library's covers, and the touch buttons in games.")
            case .advanced: return L("Logs, help and every option, for when something goes wrong.")
            case .logs: return L("What Madeira and your games wrote while running.")
            case .credits: return L("The people and projects Madeira is built on.")
            case .compatibility: return L("How games ran when they were tested, and on which build.")
            }
        }

        // A page shows when its sections would: the same switches.
        @MainActor var shown: Bool {
            switch self {
            case .steam: return SteamSettingsSection.shown
            case .gog: return GOGLibrary.enabled
            case .itch: return ItchLibrary.enabled
            case .gamejolt: return GameJoltLibrary.enabled
            case .epic: return EpicLibrary.enabled
            case .ea: return EALibrary.enabled
            case .amazon: return AmazonLibrary.enabled
            case .xbox: return XboxLibrary.enabled
            case .controllers: return ControllersTab.enabled   // controllers-tab, env.MADEIRA_CONTROLLERS_TAB = 1
            case .signing: return SigningRefresh.enabled
            case .storage: return StorageUsage.enabled
            // One page for both (display-graphics): it shows when either part would.
            case .displayGraphics: return true   // the In games section (touch buttons, landscape) is always there
            case .memory: return LibraryView.runtimeSettingsShown
            case .compatibility: return CompatibilityPage.shown   // compat-page, env.MADEIRA_COMPAT_PAGE = 0
            default: return true
            }
        }
    }

    /// The Settings tab's rows, in short groups, games first. Signing in to a store is also on
    /// the Stores tab, so the stores come lower down.
    static let groups: [(String?, [Page])] = [
        ("Games", [.compatibility, .displayGraphics, .memory, .pointer, .controllers, .runtimes]),
        ("Storage", [.storage, .saves, .drives]),
        ("This device", [.jit, .signing]),
        ("Stores", [.steam, .gog, .itch, .gamejolt, .epic, .ea, .amazon, .xbox]),
        ("Look", [.appearance]),
        ("Help", [.logs, .advanced]),
        ("About", [.credits]),
    ]
}

/// One page. Its sheets hang off its own Form, never off a page the navigation has covered.
struct SettingsPageView: View {
    let page: SettingsPages.Page
    var startDock: (DockGame, Bool) -> Void
    /// The page is the stage beside the console look's rail of pages (FluxScreens.swift), not a pushed page.
    var embedded = false
    @State private var sheet: SettingsSheet?
    @State private var refresh = 0
    @ObservedObject private var input = InputSettings.shared
    @AppStorage(NewLook.zoomHapticsKey) private var zoomHaptics = true
    /// Appearance › Console look (FluxLook.swift).
    @AppStorage(FluxLook.key) private var consoleLook = true
    @AppStorage(LibraryHome.key) private var libraryHome = true
    @AppStorage(LibraryEntry.bigPictureKey) private var bigPictureShown = false   // ml2260
    @AppStorage(NewLook.coverWidthKey) private var coverWidth: Double = 104
    @AppStorage(StockApple.artKey) private var artBehind = true
    @AppStorage(TouchControlStyle.key) private var controlStyle = "glass"
    @AppStorage(GameOrientation.key) private var landscapeOnStart = false
    @State private var developerUI = !FrontendChoice.preferNew
    @State private var restartNotice = false
    /// Advanced › Logs and Test Run, opened by A on their rows (settings-pad-rows).
    @State private var padLogs = false
    @State private var padTestRun = false
    /// A log opened by A on Logs, and on Advanced › Logs (LogsSection.padOpen).
    @State private var padLog: LogFiles.Item?
    @State private var padDeepLog: LogFiles.Item?

    var body: some View {
        Form { content }
            .presents(PresentOnce.on && page == .drives) { $0.batchMoveDialogs() }
            .overlay { if page == .credits, CreditsHearts.enabled { CreditsHearts() } }   // CreditsHearts.swift
            // A controller walks the rows with Madeira's highlight, which the page follows (settings-pad-rows).
            .modifier(PadSettingsForm())
            .navigationTitle(page.title).navigationBarTitleDisplayMode(.inline)
            // B goes back.
            .modifier(NewLookSettingsChrome(embedded: embedded))
            .navigationDestination(isPresented: $padLogs) { deepLogs }
            .navigationDestination(item: $padLog) { LogViewer(item: $0).padSettingsSubpage() }
            .navigationDestination(isPresented: $padTestRun) { AutoTestSettingsView().padSettingsSubpage() }
            .alert("Restart Madeira", isPresented: $restartNotice) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Close Madeira from the app switcher and open it again to switch interfaces.")
            }
            .sheet(item: $sheet, onDismiss: { refresh += 1 }) { sheet in
                Group {
                    switch sheet {
                    case .allSettings: AllSettingsView()
                    case .steamSignIn: SteamSignInView()
                    case .gogSignIn: GOGSignInView()
                    case .epicSignIn: EpicSignInView()
                    case .eaSignIn: EASignInView()
                    case .amazonSignIn: AmazonSignInView()
                    case .xboxSignIn: XboxSignInView()
                    case .dock: MadeiraDockView(start: startDock)
                    case .storageDelete: StorageConfirmSheet()
                    }
                }
                // A controller's B closes it.
                .padSheet()
                .logScreen("Settings sheet: \(String(describing: sheet))")
            }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .steam: SteamSettingsSection(open: { sheet = $0 })
        case .gog: GOGSettingsSection(open: { sheet = $0 })
        case .itch: ItchSettingsSection()
        case .gamejolt: GameJoltSettingsSection()   // (gamejolt-library) off: env.MADEIRA_GAMEJOLT = 0
        case .epic: EpicSettingsSection(open: { sheet = $0 })
        case .ea: EASettingsSection(open: { sheet = $0 })
        case .amazon: AmazonSettingsSection(open: { sheet = $0 })
        case .xbox: XboxSettingsSection(open: { sheet = $0 })
        case .runtimes:
            if ObeliskLinuxSession.bundled { ObeliskLinuxSettingsSection() }
            WineMonoSettingsSection()
            if DotNet10Model.enabled { DotNet10SettingsSection() }
            if VCRedistModel.enabled { VCRedistSettingsSection() }
            XAudio2SettingsSection()
            if DXNativesModel.rowEnabled { DXNativesSettingsSection() }   // (dx-natives) env.MADEIRA_DX_NATIVES_ROW = 0 hides it
            if PhysXModel.rowEnabled { PhysXSettingsSection() }   // (physx-parts) env.MADEIRA_PHYSX_ROW = 1
            WineGeckoSettingsSection()
        case .displayGraphics:
            // The Direct3D and Vulkan pickers first, then the display rate, then In games (moved from Appearance).
            if GraphicsSettings.shown { GraphicsSettings(refresh: refresh) }
            DefaultResolutionSection()
            if LibraryView.runtimeSettingsShown { DisplayRateSettings() }
            if LosslessScaling.enabled { LosslessSettingsSection() }   // LosslessScalingLive.swift (lossless-scaling)
        Section {
            Picker("Touch control buttons", selection: $controlStyle) {
                ForEach(TouchControlStyle.styles, id: \.id) { Text($0.name).tag($0.id) }
            }
            .padPicker("dg-touch-style", $controlStyle, TouchControlStyle.styles.map { $0.id })
            if GameOrientation.enabled { Toggle("Landscape when a game starts", isOn: $landscapeOnStart).padToggle("dg-landscape", $landscapeOnStart) }
        } header: { Text("In games") } footer: {
            Text("Glass is the system's Liquid Glass. Solid draws each button as a plain opaque disc; a game's Opacity slider still fades them. Landscape turns the phone sideways when a game starts, even with the rotation lock on, and back to free rotation when it ends; a game's Display settings can override it.")
        }
        case .memory: RuntimeMemorySyncSettings(open: { sheet = $0 }, refresh: refresh)
        case .pointer:
            Section("Pointer") { LibraryPointerSettings() }
            if PadRumbleSetting.shown { PadRumbleSetting() }
        case .controllers: ControllersSettingsPage()
        case .jit: JITSettingsSection()
        case .signing: SigningSettingsSection()
        case .storage: StorageSection(open: { sheet = $0 })      // StorageManager.swift (storage-screen)
        case .saves: SavesSection()
        case .drives: ExternalDrivesSection()
        case .appearance: appearance
        case .advanced:
            Section {
                Toggle("Extended logging", isOn: $input.diagnostics).padToggle("adv-diagnostics", $input.diagnostics)
                // GetHelpView.swift: the scrubbed report as one .txt for the Madeira Discord (the maintainer, Nov 8).
                DiscordLogButton(entry: nil, row: true)
                NavigationLink { deepLogs } label: {
                    Label("Logs", systemImage: "doc.text.magnifyingglass")      // LogsView.swift
                }
                .padRow("adv-logs") { padLogs = true }
                // (auto-test) Hidden unless env.MADEIRA_AUTO_TEST = 1 (AutoTest.swift).
                if AutoTest.enabled {
                    NavigationLink { AutoTestSettingsView().padSettingsSubpage() } label: { Label("Test Run", systemImage: "checklist") }
                        .padRow("adv-test-run") { padTestRun = true }
                }
            } header: { Text("Diagnostics") } footer: {
                Text("Save copy for Discord makes one text file (up to 5 MB) with the last game's log and your settings, with personal details taken out. Post it in the Madeira Discord.")
            }
            BulkGameActionsSection()      // BulkGameActions.swift (bulk-actions)
            Section {
                Button("All settings") { sheet = .allSettings }.padRow("adv-all-settings") { sheet = .allSettings }
            } footer: {
                Text("Every option Madeira reads from madeira.cfg, by subsystem.")
            }
        case .logs: LogsSection(padOpen: PadSettingsRows.on ? $padLog : nil)
        case .compatibility: CompatibilitySection()      // CompatibilityPage.swift (compat-page)
        case .credits:
            if !AppVersionInfo.inSettings { AppVersionSection() }     // VersionLine.swift (version-line); now on Settings' first page
            SettingsCreditsSection()
        }
    }

    /// Advanced › Logs: the Logs page's rows, one page deeper.
    private var deepLogs: some View {
        Form { LogsSection(padOpen: PadSettingsRows.on ? $padDeepLog : nil) }
            .navigationTitle("Logs")
            .navigationDestination(item: $padDeepLog) { LogViewer(item: $0).padSettingsSubpage() }
            .padSettingsSubpage()
    }

    @ViewBuilder private var appearance: some View {
        // The Library as a rail of covers and the picked game over the whole page (FluxLook.swift).
        // env.MADEIRA_FLUX_LOOK = 0 takes the look and this row away.
        // ml2260: the Stores tab's Steam Big Picture row; off by default (experimental).
        Section {
            Toggle("Steam Big Picture", isOn: $bigPictureShown)
                .padItem("ap-big-picture", cornerRadius: 12) { bigPictureShown.toggle() }
        } footer: {
            Text("Shows Steam Big Picture on the Stores tab, next to Windows Desktop. It runs Valve's Steam client in a Wine window. Experimental: it can be slow or hang.")
        }
        if FluxLook.allowed {
            Section {
                Toggle("Console look", isOn: $consoleLook)
                    .padItem("ap-console-look", cornerRadius: 12) { consoleLook.toggle() }
            } footer: {
                Text("The Library shows a rail of covers, and the game you pick fills the screen. On a wide screen, Stores, Downloads and Settings show a rail beside the page, and a game's page shows its art behind it. Turn it off for the pages as they were.")
            }
        }
        // (library-home) env.MADEIRA_LIBRARY_HOME = 0 takes the look and this row away.
        if LibraryHome.allowed, consoleLook {
            Section {
                Toggle(L("New Library look"), isOn: $libraryHome).padToggle("ap-library-home", $libraryHome)
            } footer: {
                Text(L("The game you played last at the top, rows of games under it, and a sidebar with your stores. Turn it off for the grid of covers and the game page as they were."))
            }
        }
        Section {
            // The Library's covers; a pinch on them changes it too. A on it steps to the next size.
            Picker("Cover size", selection: Binding(get: { NewLook.coverStep(coverWidth) },
                                                    set: { coverWidth = NewLook.coverWidths[$0] })) {
                Text("Small").tag(0)
                Text("Medium").tag(1)
                Text("Large").tag(2)
            }
            .padItem("ap-cover-size", cornerRadius: 12) { coverWidth = NewLook.coverWidths[(NewLook.coverStep(coverWidth) + 1) % 3] }
            // (run-badge-grid) Games per row, Run marks on covers, Run mark size (RunStatus.swift).
            RunGridAppearanceRows()
            // (stock-apple-stage3) The game's Steam art behind the Library and its page (RunStatus.swift StockArtBackdrop).
            if StockApple.artHeader {
                Toggle(L("Game art behind pages"), isOn: $artBehind).padToggle("ap-art-behind", $artBehind)
            }
            Toggle("Zoom haptics", isOn: $zoomHaptics).padToggle("ap-zoom-haptics", $zoomHaptics)
        } header: { Text(StockApple.stage3 ? L("Library and Store") : L("Library")) } footer: {
            if GridLibrary.enabled, FluxLook.allowed, consoleLook {
                Text(PressToPlay.enabled
                     ? "Pressing a game starts it. Hold it (or press Y) to edit. With Games per row on Automatic, Cover size picks how many fit across."
                     : "With Games per row on Automatic, Cover size picks how many fit across.")
            } else {
                Text("Pinch the Library's covers to change how many fit across. Zoom haptics click as the pinch crosses a size.")
            }
        }
        Section {
            Toggle("Use developer interface", isOn: Binding(get: { developerUI }, set: { on in
                developerUI = on; FrontendChoice.choose(new: !on); restartNotice = true
            }))
            .padRow("ap-developer-ui") { developerUI.toggle(); FrontendChoice.choose(new: !developerUI); restartNotice = true }
        } header: { Text("Interface") } footer: {
            Text("The developer interface is Madeira's original diagnostic screen. The change applies after Madeira restarts.")
        }
    }
}

/// The credits.
/// The global Resolution: every game still on the default Resolution (and the Desktop
/// entry, and Dock sessions) uses it; a game with its own Resolution keeps that.
struct DefaultResolutionSection: View {
    @State private var tick = 0

    var body: some View {
        let _ = tick
        let groups = ResolutionChoices.groups()
        let current = ResolutionChoices.globalValue ?? ResolutionChoices.defaultValue
        let custom = ResolutionChoices.extra(current, in: groups, note: "madeira.cfg")
        Section {
            Picker("Resolution", selection: Binding(get: { current }, set: { v in
                _ = MadeiraConfig.set("desktop-size", v)
                tick += 1
            })) {
                ForEach(groups, id: \.title) { group in
                    Section(group.title) { ForEach(group.choices, id: \.value) { Text($0.label).tag($0.value) } }
                }
                if let custom { Text(custom.label).tag(current) }
            }
            .padRow("dg-resolution", when: !groups.isEmpty) {
                let values = groups.flatMap { $0.choices.map(\.value) }
                _ = MadeiraConfig.set("desktop-size", padNext(values, after: current))
                tick += 1
            }
        } footer: {
            Text("Used by every game that has not been given its own Resolution in its Display settings, including games added later. Applies at the next launch.")
        }
    }
}

struct SettingsCreditsSection: View {
    var body: some View {
        Section {
            MadeiraCredit(name: "Will Faust", handle: "willfaust", role: "Created Madeira")
            MadeiraCredit(name: "Nick", handle: "125hz", role: "32-bit game support, the game library and Madeira Dock")
            MadeiraCredit(name: "camhawk", handle: "camhoc", role: "Leads Madeira's development: every release and nightly build, game fixes, testing, Get Help, the stores and mod support")
            // (credits-page-2) No link: BCD's GitHub account is gone.
            MadeiraCredit(name: "BCD", role: "Game fixes, engine work and per-game settings from the BCD project")
            MadeiraCredit(name: "BOR1NG", handle: "aaf2tbz", role: "OpenGL, Vulkan and OpenCL on Metal, plus Wine and FEX fixes (experimental projects)")
            MadeiraCredit(name: "Jfishin", handle: "Jfishin", role: "The original native Steam sign-in, library and downloads")
            MadeiraCredit(name: "Jesse", handle: "JesseLovelace", role: "Steam Cloud saves, faster game launches, and fixes that let more games run")
            MadeiraCredit(name: "Dan Perks", handle: "danperks", role: "In-app JIT without StikDebug, and pairing without a computer")
            MadeiraCredit(name: "bahacan16", handle: "bahacan16", role: "Direct3D 12 and game fixes")
            MadeiraCredit(name: "spitefulowl", handle: "spitefulowl", role: "Wine and FEX runtime fixes, DXMT texture and memory fixes, audio, the swap tier, and library launch options")
            MadeiraCredit(name: "meshoklv", handle: "meshoklv", role: "Controller fixes for games that ship their own XInput or need focus, touch taps that stay off the mouse, and a crash-guard fix")
            MadeiraCredit(name: "TheHadesc", handle: "TheHadesc", role: "Madeira Dock starts for games whose Steam launch entries do not start at zero, and a touch gamepad that survives the in-game keyboard")
            MadeiraCredit(name: "Twenty", handle: "User-8753102", role: "Wine Linux: the Obelisk Linux engine (LKD, FEX and Linux Wine) in Madeira, so games such as Rocket League run with Easy Anti-Cheat in its Linux mode")
            MadeiraCredit(name: "Zagrios", handle: "Zagrios", role: "Voile and voile-lkd, the Linux runtime that Wine Linux downloads and runs on")
            MadeiraCredit(name: "Adventures", handle: "Blue7366", role: "Xbox Live library, Xodus integration, and Xbox GDK fixes")
        } header: { Text("Credits") } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("Madeira is built on Wine, FEX-Emu, DXMT by Feifan He (3Shain) with the Direct3D 9 frontend by David Acevedo (dacevedo12), rpmalloc by Mattias Jansson, StikDebug, StikJIT and idevice. Thank you to everyone who contributes to these projects.")
            }
        }
        Section {
            if let url = URL(string: "https://ko-fi.com/camhoc") {
                Link(destination: url) {
                    Label("Support on Ko-fi", systemImage: "cup.and.saucer")
                }
            }
        } footer: {
            Text("If Madeira got your game running, a coffee helps keep the fixes coming. It pays for the Get Help server and Claude.")
        }
    }
}

/// pad-rumble-auto: where player 1's rumble plays when a controller is connected (PadOutput.m). The choice of the iPhone
/// and its config line are from sinesterrr's fork (github.com/sinesterrr/Madeira). An iPad has no motor and no row.
struct PadRumbleSetting: View {
    static var shown: Bool { CHHapticEngine.capabilitiesForHardware().supportsHaptics }
    private static let key = "env.MADEIRA_FORCE_PHONE_RUMBLE"
    /// "" is automatic: no line in madeira.cfg.
    @State private var choice = MadeiraConfig.get(Self.key) ?? ""

    var body: some View {
        Section {
            Picker("Rumble with a controller", selection: $choice) {
                Text("Automatic").tag(""); Text("Controller").tag("0"); Text("iPhone").tag("1")
            }
            .padPicker("ptr-pad-rumble", $choice, ["", "0", "1"])
            .onChange(of: choice) { _, new in
                MadeiraConfig.set(Self.key, new.isEmpty ? nil : new)
                // A start only adds lines to the environment, so the last game's answer would stay for the next one.
                unsetenv("MADEIRA_FORCE_PHONE_RUMBLE")
            }
            if choice.isEmpty, MadeiraConfig.flag("MADEIRA_PAD_RUMBLE_ASK") {
                Button("Test the Controller's Rumble") { PadRumbleAsk.shared.again() }     // pad-rumble-ask
                    .padRow("ptr-pad-rumble-test") { PadRumbleAsk.shared.again() }
            }
        } header: { Text("Controller rumble") } footer: {
            Text("Automatic uses the controller, or the iPhone when the controller is known not to rumble. Madeira asks once for each controller; the test asks again. Takes effect the next time a game starts.")
        }
    }
}
