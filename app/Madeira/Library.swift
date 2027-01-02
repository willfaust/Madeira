import GameController
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import Darwin
import CoreImage
import ImageIO
import Combine
import Metal

/// A text that is built in code (a note, a picker title, a status or an error) in the
/// device's language, from Localizable.xcstrings; English when the catalog lacks it.
/// Texts written straight into Text("...")/Button("...") are looked up by SwiftUI already.
func L(_ text: String) -> String {
    Bundle.main.localizedString(forKey: text, value: text, table: "Localizable")
}

extension View {
    /// VoiceOver name for an icon-only control: what it does, not what it looks like.
    /// env.MADEIRA_VOICEOVER_LABELS = 0 in madeira.cfg makes this a no-op (the old behaviour).
    @ViewBuilder func iconLabel(_ text: String) -> some View {
        if MadeiraConfig.flag("MADEIRA_VOICEOVER_LABELS") { self.accessibilityLabel(L(text)) } else { self }
    }
}

// ============================================================================
// Library front end.
//
// A game library in front of the existing launch path: entries are Windows
// executables inside the prefix's drive_c, each with its own launch profile
// (arguments, resolution and scaling, frame limit, x87 precision, on-screen
// controls). Play starts the same runWineFullSequence the developer interface
// uses; the session runs full screen with a small in-game menu.
//
// The developer interface stays available: Settings › Interface switches back
// to it (FrontendChoice), and it has a "Use New Interface" button to return.
// Every switch below is read with MadeiraConfig.flag, so `env.NAME = 0` in
// madeira.cfg turns it off.
// ============================================================================

/// Thermal state, Low Power Mode, screen capture, battery and brightness every
/// 10 s while a session runs: the device conditions that explain a slow run in
/// a log (447: the CPU was held at 1.31/1.70 GHz from the start of play with
/// thermal=nominal; charging and screen recording also draw from the power
/// budget). MADEIRA_DEVICE_STATS=0 turns the line off.
enum DeviceLoadDiagnostics {
    private static var lastReport = 0.0
    private static var timer: Timer?
    /// Opt-in (env.MADEIRA_DEVICE_STATS = 1): a line every 10 s during every
    /// session is a diagnostic, so it is off by default.
    static func start() {
        guard timer == nil, MadeiraConfig.flag("MADEIRA_DEVICE_STATS", fallback: false) else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let value = Timer(timeInterval: 10, repeats: true) { _ in report() }
        timer = value
        RunLoop.main.add(value, forMode: .common)
    }
    static func report() {
        guard wine_process_is_running() != 0 else { return }
        let now = CACurrentMediaTime()
        guard now - lastReport >= 10 else { return }
        lastReport = now
        let process = ProcessInfo.processInfo
        let thermal = thermalName(process.thermalState)
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }   // the HUD turns it off when it closes
        let level = device.batteryLevel < 0 ? "?" : String(Int((device.batteryLevel * 100).rounded()))
        let battery: String
        switch device.batteryState {
        case .charging: battery = "charging"
        case .full: battery = "full"
        case .unplugged: battery = "unplugged"
        default: battery = "unknown"
        }
        fputs("[device-load] thermal=\(thermal) low-power=\(process.isLowPowerModeEnabled ? 1 : 0) capture=\(UIScreen.main.isCaptured ? 1 : 0) "
              + "battery=\(level)% \(battery) brightness=\(String(format: "%.2f", UIScreen.main.brightness))\n", stderr)
    }
    static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}

/// (compat-report) The report format pinned in the Madeira Discord's #game-compatibility forum
/// (Device, iOS version, Madeira version, DRM (yes/no), Results), filled in for one game.
/// Results stays empty for the player. The text is English on purpose: the server is English only.
enum CompatReport {
    /// The Copy Compat Report button on a game's Advanced page (copies the Discord report format). 0 hides it.
    static let enabled = MadeiraConfig.flag("MADEIRA_COMPAT_REPORT")

    /// The model identifier (iPad16,9, iPhone17,1), the same one the logs show.
    static var device: String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }

    /// "Yes (Steam)" for a store with DRM, "No (GOG)" for a DRM-free one, "" when Madeira can't tell.
    static func drm(_ entry: LibraryEntry) -> String {
        if entry.steamAppID != nil { return "Yes (Steam)" }
        if entry.epicAppName != nil { return "Yes (Epic Games)" }
        if entry.eaOfferID != nil { return "Yes (EA app)" }
        if entry.gogProductID != nil { return "No (GOG)" }
        if entry.itchGameID != nil { return "No (itch.io)" }
        return ""
    }

    static func text(for entry: LibraryEntry) -> String {
        format(title: entry.title, device: device,
               system: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
               build: BuildStamp.text, drm: drm(entry))
    }

    static func format(title: String, device: String, system: String, build: String, drm: String) -> String {
        """
        \(title)
        - Device: \(device)
        - iOS version: \(system)
        - Madeira version: \(build)
        - DRM (yes/no): \(drm)
        - Results:
        """
    }
}

/// Which build is installed, shown in light grey in the developer interface, and
/// logged once at start ([build]). A build that
/// writes `MadeiraBuild` into Info.plist (a round tag and build time) shows that, with its build number;
/// other builds show the bundle version. MADEIRA_BUILD_LABEL=0 hides the label
/// (the log line stays).
enum BuildStamp {
    static let text: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let build = info["CFBundleVersion"] as? String ?? "?"
        if let stamp = info["MadeiraBuild"] as? String, !stamp.isEmpty { return AutoTuneCore.numbered(stamp, build: build) }
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        return "v\(version) (\(build))"
    }()
    static let visible = MadeiraConfig.flag("MADEIRA_BUILD_LABEL")
}

/// Controller navigation of the library, fed by GamepadInput's sampler (player
/// 1's physical pad) so there is no second timer. While the library owns input
/// (no session, or the in-game menu is open) GamepadInput publishes a neutral
/// pad to Windows. D-pad or left stick moves the focus, A opens, B goes back,
/// Y adds a game, a shoulder switches tabs, X plays (the new look's highlight,
/// PadHighlight.swift); in a session Back+Start opens the menu. A held direction
/// repeats (0.35 s, then every 0.1 s); the triggers page up and down and View
/// is search. MADEIRA_FRONTEND_CONTROLLER=0 turns navigation off.
final class LibraryController: ObservableObject, @unchecked Sendable {
    static let shared = LibraryController()
    @Published var connected = false
    let commands = PassthroughSubject<String, Never>()
    private let lock = NSLock()
    private var enabled = false
    private var owns = false
    private var last: UInt32 = 0
    private var announced = false
    /// Controllers already named in the log ("[menu-pad] connected <name>").
    private var named = Set<String>()
    /// The held direction and when it next repeats.
    private var heldDirection: UInt32 = 0
    /// The directions the left stick is pushed in now (with its in/out gap).
    private var stick: UInt32 = 0
    private var repeatAt = Date.distantFuture
    /// (pad-follow) Commands sent to the main thread and not run yet, and the repeats left out meanwhile.
    private var waiting = 0
    private var skipped = 0
    private let allowed = MadeiraConfig.flag("MADEIRA_FRONTEND_CONTROLLER")
    var ownsInput: Bool { lock.lock(); defer { lock.unlock() }; return enabled && owns }
    func configure(enabled: Bool, ownsInput: Bool) {
        lock.lock()
        let before = self.enabled && owns
        self.enabled = enabled && allowed; owns = ownsInput
        let after = self.enabled && owns
        lock.unlock()
        // (log only) While Madeira's menus own the pad the game gets one at rest (GamepadInput), so "the controls
        // don't work" needs to say whose the pad was.
        if before != after { LogStore.shared.log("[pad-owner] the controller goes to \(after ? "Madeira's menus" : "the game")") }
    }
    /// One sample of player 1's pad, in XInput button bits and stick units.
    /// `lt`/`rt`: the triggers (0-255), page up and down past half way. `name`: the
    /// controller's name, logged once per controller.
    func sample(buttons raw: UInt16, lx: Int16, ly: Int16, lt: UInt8 = 0, rt: UInt8 = 0, name: String? = nil, now: Date = Date()) {
        lock.lock()
        guard enabled else { lock.unlock(); return }
        var buttons = UInt32(raw)
        if owns {
            // Stick past half way (the dead zone) counts as the D-pad. Once in, it stays in until
            // the stick is back under a third: a stick resting near half way no longer flickers
            // in and out and moves two or three rows for one push (the maintainer, Test 6 log: one down
            // went st-steam -> st-epic -> st-itch in 12 ms).
            let held = stick
            func past(_ value: Int16, _ sign: Int32, _ mask: UInt32) -> Bool {
                Int32(value) * sign > (held & mask != 0 ? 10000 : 16000)
            }
            var pushed: UInt32 = 0
            if past(lx, -1, 4) { pushed |= 4 }; if past(lx, 1, 8) { pushed |= 8 }
            if past(ly, 1, 1) { pushed |= 1 }; if past(ly, -1, 2) { pushed |= 2 }
            stick = pushed
            buttons |= pushed
            if lt > 128 { buttons |= 0x10000 }; if rt > 128 { buttons |= 0x20000 }
        }
        var pressed = buttons & ~last; last = buttons
        // A held direction repeats, so a long row or list is crossed without tapping.
        let direction = buttons & 0xF
        var left = 0
        if !owns || direction == 0 || direction.nonzeroBitCount > 1 {
            heldDirection = 0; repeatAt = .distantFuture
            left = skipped; skipped = 0
        } else if direction != heldDirection || pressed & 0xF != 0 {
            heldDirection = direction; repeatAt = now.addingTimeInterval(0.35)
        } else if now >= repeatAt {
            repeatAt = now.addingTimeInterval(0.1)
            // (pad-follow) The screen is still busy with the last move: repeats sent now would all run at
            // once when it is done, and the highlight would jump past games. A new press always counts.
            if waiting > 0, PadFollow.on { skipped += 1 } else { pressed |= direction }
        }
        let own = owns, announce = !announced; announced = true
        var newName: String?
        if let name, !name.isEmpty, !named.contains(name) { named.insert(name); newName = name }
        lock.unlock()
        if left > 0 { LogStore.shared.log("[pad-follow] held direction: \(left) repeat(s) left out, the screen was busy") }
        if announce { DispatchQueue.main.async { self.connected = true; fputs("[frontend-controller] navigation active\n", stderr) } }
        if let newName { fputs("[menu-pad] connected \(newName)\n", stderr) }
        var command: String?
        // Reserve the Back+Start chord in gameplay, leaving ordinary Start intact.
        if !own, buttons & 0x30 == 0x30, pressed & 0x30 != 0 { command = "menu" }
        if own {
            let names: [(UInt32, String)] = [(1, "up"), (2, "down"), (4, "left"), (8, "right"), (0x1000, "accept"), (0x2000, "back"),
                                             (0x8000, "add"), (0x4000, "play"), (0x10, "menu"), (0x20, "search"), (0x100, "previous"), (0x200, "next"),
                                             (0x10000, "pageUp"), (0x20000, "pageDown")]
            for (mask, name) in names where pressed & mask != 0 { command = name; break }
            if command == nil, pressed != 0 { LogTrail.pressedUnused(pressed) }
        }
        if let command {
            lock.lock(); waiting += 1; lock.unlock()
            DispatchQueue.main.async {
                defer { self.lock.lock(); self.waiting -= 1; self.lock.unlock() }
                // madeira-log-trail: the press, and where the ring was before and after it.
                let before = MainActor.assumeIsolated { LogTrail.ring }
                self.commands.send(command)
                MainActor.assumeIsolated { LogTrail.pressed(command, ownsMenus: own, before: before) }
            }
        }
    }
}

/// Which interface Madeira starts with: the library (the default) or the
/// developer interface. The choice is made in either interface, stored in
/// UserDefaults and read once per run, so a change applies at the next start.
/// Without a stored choice, MADEIRA_FRONTEND=0/1 in madeira.cfg (env.) or in
/// madeira-env.txt decides; MADEIRA_FRONTEND_DEFAULT_NEW=0 makes the developer
/// interface the default.
enum FrontendChoice {
    static let key = "madeiraFrontend"
    static let startup: (useNew: Bool, source: String) = {
        if let stored = UserDefaults.standard.string(forKey: key), ["new", "old"].contains(stored) {
            return (stored == "new", "setting")
        }
        if let configured = MadeiraConfig.get("env.MADEIRA_FRONTEND") { return (configured != "0", "config") }
        if let value = getenv("MADEIRA_FRONTEND").map({ String(cString: $0) }) { return (value != "0", "environment") }
        return (MadeiraConfig.flag("MADEIRA_FRONTEND_DEFAULT_NEW"), "default")
    }()
    /// The interface the next start uses.
    static var preferNew: Bool {
        guard let stored = UserDefaults.standard.string(forKey: key), ["new", "old"].contains(stored) else { return startup.useNew }
        return stored == "new"
    }
    static func choose(new useNew: Bool) {
        UserDefaults.standard.set(useNew ? "new" : "old", forKey: key)
        LogStore.shared.log("[frontend] next-start choice=\(useNew ? "library" : "developer") source=setting")
    }
    private static var logged = false
    static func logStartup() {
        guard !logged else { return }
        logged = true
        LogStore.shared.log("[frontend] choice=\(startup.useNew ? "library" : "developer") source=\(startup.source)")
    }
}

/// One game in the library and its launch profile, stored in
/// Documents/madeira-library.json (version 1). New fields must be optional so
/// older files keep decoding; unknown keys are ignored.
struct LibraryEntry: Codable, Identifiable {
    var id = UUID()
    var title: String
    /// The executable, relative to drive_c ("Games/Foo/foo.exe").
    var relativePath: String
    /// 32 or 64 from the PE header, 0 when unknown.
    var bits: Int
    /// A user-chosen cover in Documents/madeira-art/.
    var coverFile: String?
    /// The Steam store app this game was matched to (Game details › Find on
    /// Steam). Only its public artwork is used: the library cover and the
    /// starting screen's background, when no cover file is chosen.
    var steamID: Int?
    var arguments = ""
    /// The virtual monitor's size ("WxH"): the session default a game renders
    /// for (GuestDisplay.configureSessionDefault), and the Desktop entry's
    /// desktop size. ml1172: new entries default to this screen's shape at
    /// 1280x720's pixel count (ResolutionChoices: 1408x648 on a 19.5:9 iPhone,
    /// as before, and 1152x800 on an 11-inch iPad, where a fixed 1408x648 left bars).
    /// Foldables: on a device that has shown two screen shapes (a foldable) it is
    /// ResolutionChoices.screenToken, resolved for the screen the game starts on.
    var resolution = ResolutionChoices.newEntryValue
    /// How the monitor is scaled to the screen (DisplayMode raw value; nil = Fit).
    var display: String?
    /// FPS limit: 1 = 60, 3 = 30, 4 = 40, 0 = display maximum, 2 = uncapped (madeira_set_vsync_locked).
    var fpsMode = 1
    /// FEX's X87ReducedPrecision for this game: true exports 1 (reduced, fast).
    /// false leaves the engine's default unless `fullX87` asks for full precision:
    /// the 32-bit (WOW64) module runs reduced by default (ml950: full precision
    /// cost Fallout: New Vegas 20-50 % of its CPU and about half its frame rate),
    /// the 64-bit one full. Saved entries all carry false, so "false" has to mean
    /// the engine's default, not "full": exporting 0 for it (upstream #461) put
    /// every 32-bit game on the slow path.
    var reducedX87 = false
    /// Full 80-bit x87 for this game (exports 0), chosen on the Compatibility page;
    /// nil = the engine's default. Ignored when reducedX87 is on.
    var fullX87: Bool?

    /// The Compatibility page's x87 choice over reducedX87 and fullX87.
    enum X87Precision: String, CaseIterable { case automatic, reduced, full }
    var x87Precision: X87Precision {
        get { reducedX87 ? .reduced : (fullX87 == true ? .full : .automatic) }
        set {
            reducedX87 = newValue == .reduced
            fullX87 = newValue == .full ? true : nil
        }
    }
    var liveLogs = false
    var performance = false
    var touchControls = false
    /// nil preserves the original environment/overlay policy; explicit choices override it.
    var touchMouse: Bool?
    var touchMouseEnabled: Bool? {
        get { touchMouse }
        set { touchMouse = newValue }
    }
    var controls: [TouchControl]?
    /// The named layout (TouchControlPresets.swift) `controls` came from, so the
    /// Session menu shows it and an edit is written back to it; nil for controls
    /// no layout holds. Older files have none.
    var controlLayout: String?
    /// The game's gesture zones (GestureZones.swift), kept with its controls. Older files have none.
    var zones: [GestureZone]?
    var lastPlayed: Date?
    var graphicsAPI: String?
    /// (dx-pill) The DirectX DLLs Wine loaded in this game's last run that loaded any ("DX9",
    /// "DDraw + DX9"), from that run's log (DirectXPill.swift); nil before its first run.
    var loadedDirectX: String?
    var folderBytes: Int64?
    var metadataChecked: Date?
    var metadataRevision: Int?
    var overlayFields: [String]?
    /// The Wine desktop (explorer and services in a virtual desktop).
    var desktop: Bool?
    /// ml2021: Valve's client in Big Picture, inside the Wine desktop (the library's
    /// Big Picture button; C:\big-picture.bat, written at every launch).
    var bigPicture: Bool?
    /// Touch controls' opacity (0.15...1, nil = 0.7) and overall size (0.5...2,
    /// nil = 1) in this game's sessions.
    var controlOpacity: Double?
    var controlSize: Double?
    /// A saved switch takes precedence over the original Touch 14 config line.
    /// Older entries without either use sliding by default.
    var touchSlide: Bool?
    var slideBetweenButtons: Bool {
        get {
            if let touchSlide { return touchSlide }
            if let line = ownLine("env.MADEIRA_TOUCH_SLIDE") {
                return !["0", "off", "no", "false"].contains(line.lowercased())
            }
            return MadeiraConfig.flag("MADEIRA_TOUCH_SLIDE", fallback: true)
        }
        set { touchSlide = newValue }
    }
    /// (landscape-on-start) "on": this game's sessions switch the phone to landscape;
    /// "off": never; nil: the app-wide setting (GameOrientation).
    var landscape: String?
    // ml1163: how a game starts. All optional, so older library files decode and
    // entries that never set them start as before.
    /// "desktop": the program runs inside the Wine desktop, as explorer.exe's
    /// first child (explorer.exe /desktop=shell,<resolution> "<exe>" args), so
    /// every window shows. nil or "direct": the program is Wine's first process,
    /// with no desktop; only its small windows (launchers, message boxes) are
    /// drawn over the game.
    var launchMode: String?
    /// The working directory, a C:\ path (exported as MADEIRA_WORKDIR); nil or
    /// empty = the program's own folder (Steam's for "The game").
    var workingDirectory: String?
    /// Start services.exe (the SCM, and through it rpcss: out-of-process COM,
    /// which Steam-style launchers need) before the program, from a generated
    /// C:\madeira-games\<id>.bat (servicesScript).
    var startServices: Bool?
    /// How a physical controller reaches this game: nil, the game's own support
    /// (XInput, as before); "dinput", XInput and a DirectInput joystick of the same
    /// pad (for games older than XInput; a game reading both APIs sees two
    /// controllers); "keys", keyboard and mouse (PadKeyboardMouse: the pad
    /// presses keys and moves the mouse, the game sees no controller). For games
    /// without controller support. Optional, so older files decode.
    var controllerMode: String?
    /// Keyboard-and-mouse mode: what each controller input does in this game
    /// (PadBindings.buttonNames plus "LS"/"RS" → key, mouse button, key stick or
    /// .none), on top of the layout's bindings and the built-in template. Only
    /// inputs the player changed are stored. Optional, so older files decode.
    var controllerBinds: [String: ControlAction]?
    /// Keyboard-and-mouse mode: vertical speed of the right-stick mouse relative
    /// to horizontal (PadBindings.mouseVertical); nil = 1.
    var padMouseVertical: Double?
    /// Gyro aim and turbo for player 1 (PadAssist.swift); nil = both off.
    /// Optional, so older files decode.
    var padAssist: PadAssistSettings?
    /// Processors reported to Windows code in this game's sessions
    /// (MADEIRA_CPU_COUNT, ntdll); nil = automatic.
    var cpuCount: Int?
    /// D3D9 anisotropic filtering limit (DXMT_D9_ANISO_LIMIT: 1, 2, 4 or 8);
    /// nil = the application's own choice.
    var anisotropyLimit: Int?
    /// "Report an NVIDIA GPU": DXGI names NVIDIA as the vendor (GeForce RTX
    /// 3060, 10DE:2544), DXMT's NVAPI answers, and win32u registers the same
    /// display adapter, for games that refuse a GPU without a known vendor's
    /// driver. nil = off.
    var reportNVIDIA: Bool?
    /// A Steam game (SteamGames.swift): Madeira Dock starts it by this App ID
    /// through Valve's client, with Steam's default launch option.
    /// `relativePath` is then its install folder, relative to drive_c.
    var steamAppID: Int?
    /// How a Steam game starts (Game details › Steam › Start with): nil is Madeira
    /// Dock, the default; "game" is the game's own program in Wine, without Steam
    /// (SteamDirectStart).
    var steamStart: String?
    /// "The game": the program, relative to the install folder ("bin/game.exe"), its
    /// arguments, and its working folder (relative to the install folder; nil: the
    /// program's own folder, "": the install folder), from Steam's launch configuration
    /// for the app ("steam"), the Program picker ("choice") or the folder's only
    /// program ("only").
    var steamProgram: String?
    var steamProgramArguments: String?
    var steamProgramFolder: String?
    var steamProgramSource: String?
    /// The install folder, build and picked program a Steam game's `bits` and
    /// `graphicsAPI` were read for, and whether Steam's launch configuration was
    /// cached (LibraryModel.refreshSteamMetadata); any change reads them again.
    var steamMetadataInstall: String?
    /// A GOG game (GOGLibrary.swift): its product id. `relativePath` is then its
    /// program inside C:\GOG Games, from the build's goggame-<id>.info.
    var gogProductID: String?
    /// An itch.io game (ItchLibrary.swift): its game id. `relativePath` is then its
    /// program inside C:\itch.
    var itchGameID: Int?
    /// An Epic Games game (EpicLibrary.swift): its app name. `relativePath` is then
    /// its program inside C:\Program Files\Epic Games, and each start adds Epic's
    /// sign-in arguments (EpicLibrary.launchArguments) for that launch only.
    var epicAppName: String?
    /// An EA app game (EALibrary.swift): its offer id. `relativePath` is then its
    /// program inside C:\Program Files\EA Games, and each start first gets the game's
    /// licence, the EA app's environment and Madeira's stand-in for the EA app's
    /// local service (EALibrary.prepareLaunch).
    var eaOfferID: String?
    /// An Xbox / Xodus game (XboxLibrary.swift): its Microsoft Store product id.
    /// `relativePath` is then its program inside C:\XboxGames.
    var xboxProductID: String?
    /// An Amazon Games game (AmazonLibrary.swift): its product id. `relativePath` is then
    /// its program inside C:\Amazon; it starts like a program added by hand.
    var amazonProductID: String?
    /// An Epic game with an official way to start without anti-cheat
    /// (epicAntiCheatOffProgram): nil or true starts that program.
    /// The anti-cheat cannot run in Wine on iOS, so on is the default.
    var epicAntiCheatOff: Bool?
    /// Games with an official way to start without Easy Anti-Cheat (offline modes
    /// only), as the program to start instead of the one Epic names. Rocket League:
    /// its Launcher.exe with -noeac ("No Easy Anti Cheat") starts RocketLeague.exe
    /// with Epic's arguments and nothing else. Madeira starts that program itself,
    /// which leaves out the launcher's .NET runtime: it crashed in Wine Mono once
    /// the game had quit, so the session never ended cleanly.
    static let epicAntiCheatOffProgram: [String: String] = ["Sugar": "RocketLeague.exe"]
    /// (hunt2-page-save) The same game of a store, whatever the entry's id.
    func isSameStoreGame(as other: LibraryEntry) -> Bool {
        func same<T: Equatable>(_ field: KeyPath<LibraryEntry, T?>) -> Bool {
            self[keyPath: field] != nil && self[keyPath: field] == other[keyPath: field]
        }
        return same(\.steamAppID) || same(\.gogProductID) || same(\.itchGameID) || same(\.epicAppName)
            || same(\.eaOfferID) || same(\.amazonProductID) || same(\.xboxProductID)
    }
    /// (epic-program-1) Per game, off by default: `env.MADEIRA_EPIC_PROGRAM = FalloutNV.exe` in an Epic
    /// game's own config starts that program (a file name, or a path below the folder of the program
    /// Epic names, with no "..") instead of Epic's. Fallout: New Vegas (Epic, Dec 19 scan, build 216,
    /// iPhone14,2): Epic names Launcher.exe, which starts FalloutNVLauncher.exe as a second, 32-bit
    /// program; that one stopped in 15 s with 0xC00000FD ("[illegal-insn] c000001d ... words ...
    /// 48c48b48 55205889" = an ARM64EC fast-forward sequence run as ARM64, then "[rtcs-where] ...
    /// DIFFERENT ntdll instance from init"). Steam's FNV starts FalloutNV.exe and works. Unset, empty
    /// or a name that fails the checks below: Epic's program, as before.
    static func epicProgramOverride(_ config: String?) -> String? {
        guard let config else { return nil }
        var value: String?
        // (hunt2-config-lines) "\r\n" is one Character: a config with Windows line ends was one long line here.
        for raw in config.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            if line[..<eq].trimmingCharacters(in: .whitespaces) == "env.MADEIRA_EPIC_PROGRAM" {
                value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        guard var program = value, !program.isEmpty else { return nil }
        program = program.replacingOccurrences(of: "\\", with: "/")
        guard program.lowercased().hasSuffix(".exe"), !program.hasPrefix("/"), !program.contains(":"),
              !program.split(separator: "/").contains("..") else {
            fputs("[epic-program] rev=epic-program-1 ignored env.MADEIRA_EPIC_PROGRAM=\(program): not a .exe below the game's folder\n", stderr)
            return nil
        }
        return program
    }
    /// The engine this game runs on (ADR-0036 in obelisk-ios): nil or "ios" is Wine iOS,
    /// "linux" is Wine Linux (ObeliskLinux.swift: LKD + FEX + Linux Wine, wsd, DXMT native),
    /// offered only in builds that bundle it. One engine per app run. Optional, so older files decode.
    var engine: String?
    /// (engine-choice) Who set `engine`: "player" (the Engine picker or an alert's button) or "madeira"
    /// (linux-auto-windows moved the game to Wine iOS). nil with an `engine`: an older Madeira stored it.
    var engineBy: String?
    /// env.MADEIRA_ENGINE_CHOICE = 0 in madeira.cfg: no Automatic, and the Engine picker only where it was
    /// before (Epic, EA and hand-added games with Easy Anti-Cheat files, and Rocket League).
    static let engineChoiceOn = MadeiraConfig.flag("MADEIRA_ENGINE_CHOICE", fallback: true)
    /// Only in a build that bundles the engine: a game set to Wine Linux, opened in a build without it,
    /// runs on Wine iOS (the Engine picker that could set it back is hidden there). The setting is kept.
    var runsOnWineLinux: Bool { effectiveEngine == "linux" && ObeliskLinuxSession.bundledInThisBuild && !xboxNeedsWineIOS }
    /// (xbox-wine-ios) An Xbox game is unlocked with the player's licence only on its way to Wine iOS; Wine Linux got the
    /// program still locked, so it could not start. Off: env.MADEIRA_XBOX_WINE_IOS = 0.
    var xboxNeedsWineIOS: Bool { xboxProductID != nil && MadeiraConfig.flag("MADEIRA_XBOX_WINE_IOS") }
    /// (linux-default) Epic games that start on Wine Linux unless their Engine choice says Wine iOS:
    /// Rocket League ("Sugar"), the game players used it for. env.MADEIRA_LINUX_DEFAULT = 0 in
    /// madeira.cfg: no game starts on Wine Linux by itself.
    static let wineLinuxDefaultEpicApps: Set<String> = ["Sugar"]
    /// (engine-choice) The same for Steam games, by App ID: Helldivers 2 and Back 4 Blood, whose Easy Anti-Cheat
    /// cannot run on Wine iOS at all (linux-steam-start-2).
    static let wineLinuxDefaultSteamApps: Set<Int> = MadeiraConfig.flag("MADEIRA_LINUX_STEAM", fallback: true) ? [553850, 924970] : []
    var defaultsToWineLinux: Bool {
        guard ObeliskLinuxSession.bundledInThisBuild,
              epicAppName.map(Self.wineLinuxDefaultEpicApps.contains) ?? steamAppID.map(Self.wineLinuxDefaultSteamApps.contains) ?? false else { return false }
        return MadeiraConfig.flag("MADEIRA_LINUX_DEFAULT", fallback: true)
    }
    /// The engine a start uses: the stored choice, else this game's default. `engine` stays nil for the default.
    var effectiveEngine: String { engine ?? (defaultsToWineLinux ? "linux" : "ios") }
    var defaultEngine: String { defaultsToWineLinux ? "linux" : "ios" }
    /// (eac-linux-toggle) Easy Anti-Cheat files in the game's folder: the Engine choice is offered only
    /// for such games (and for one already set to Wine Linux, or Rocket League), off by default.
    /// Proton does the same: its EAC runtime is switched on only for games that ship EAC files.
    /// env.MADEIRA_EAC_LINUX_SUGGEST = 0: the Engine choice is offered for every game, as before.
    /// (engine-choice) Read only with env.MADEIRA_ENGINE_CHOICE = 0; otherwise every game has the choice.
    static let eacMarkers: Set<String> = ["easyanticheat", "easyanticheat_x64.dll", "easyanticheat_x86.dll", "easyanticheat_eos.dll",
                                          "easyanticheat_launcher.exe", "easyanticheat_eos_setup.exe", "easyanticheat_setup.exe"]
    private nonisolated(unsafe) static var eacScanCache: [String: Bool] = [:]
    var hasEasyAntiCheatFiles: Bool {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        var folder = documents.appendingPathComponent("wine/drive_c").appendingPathComponent(relativePath)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) else { return false }
        if !isDirectory.boolValue { folder.deleteLastPathComponent() }
        if let known = Self.eacScanCache[folder.path] { return known }
        // The folder and the next one down (Unreal keeps EAC beside Binaries/Win64 or in the game root).
        func scan(_ url: URL, depth: Int) -> Bool {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return false }
            if names.contains(where: { Self.eacMarkers.contains($0.lowercased()) }) { return true }
            guard depth > 0 else { return false }
            return names.prefix(200).contains { scan(url.appendingPathComponent($0), depth: depth - 1) }
        }
        let found = scan(folder, depth: 2)
        // (engine-choice) "Not found" is not kept: a page opened while the game was still downloading hid
        // the files until Madeira was reopened. The Engine rows and the log ask once per page or start.
        if found || !Self.engineChoiceOn { Self.eacScanCache[folder.path] = found }
        return found
    }
    /// Whether this game's page offers the Engine choice (a build that bundles Wine Linux only).
    var showsEngineChoice: Bool {
        // (engine-switch) also in a build without Wine Linux, once another engine has registered itself.
        guard ObeliskLinuxSession.bundledInThisBuild || (Self.engineChoiceOn && GameEngines.any) else { return false }
        if Self.engineChoiceOn { return desktop != true && bigPicture != true && !isBatch }
        guard MadeiraConfig.flag("MADEIRA_EAC_LINUX_SUGGEST", fallback: true) else { return true }
        if engine == "linux" { return true }
        if let app = epicAppName, Self.wineLinuxEpicProgram[app] != nil { return true }
        return hasEasyAntiCheatFiles
    }
    /// Wine Linux starts the game with its anti-cheat: the program that starts Easy Anti-Cheat
    /// (validated on iPhone by ObeliskHello, 16 Nov 2026), never epicAntiCheatOffProgram.
    /// Other Epic games start the program Epic names.
    static let wineLinuxEpicProgram: [String: String] = ["Sugar": "Binaries/Win64/RocketLeague_EAC.exe"]
    /// A game added by hand (no store): it may run under Wine Linux too (local test build).
    var isAddedByHand: Bool {
        desktop != true && steamAppID == nil && epicAppName == nil && gogProductID == nil
            && itchGameID == nil && eaOfferID == nil && amazonProductID == nil && !isBatch
    }
    /// The Linux prefix key of a game added by hand, or from GOG, itch.io or Amazon (ObeliskLinuxSession.gameHome).
    var wineLinuxCustomKey: String {
        if let gogProductID { return "gog-" + gogProductID }
        if let itchGameID { return "itch-\(itchGameID)" }
        if let amazonProductID { return "amazon-" + AmazonInstall.tag(amazonProductID) }
        return "custom-" + id.uuidString
    }
    /// A game added by hand, split for Wine Linux: the game's top folder under drive_c
    /// (mounted read-only at /opt/game) and the program inside it. The top folder is the
    /// first folder under C:\, or the second one under Program Files, Games, GOG Games, itch, Amazon or users.
    var wineLinuxCustomFolderAndProgram: (folder: String, program: String)? {
        let parts = relativePath.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        let nested = ["program files", "program files (x86)", "games", "gog games", "itch", "amazon", "users"].contains(parts[0].lowercased())
        let depth = nested && parts.count >= 3 ? 2 : 1
        return (parts[..<depth].joined(separator: "/"), parts[depth...].joined(separator: "/"))
    }
    /// Fastsync's per-game switches, used only while Settings › Sync engine is
    /// Fastsync: "Fast synchronization" (nil = on; off gives this game Wine's
    /// standard sync) and "Fast semaphore waits" (nil = off). Optional, so older
    /// library files decode; the fork's files carry the same keys.
    var fastSync: Bool?
    var semaphoreFastPath: Bool?
    /// This game's own lines in madeira.cfg's syntax (Game details › This game's
    /// config). At launch a key set here wins over madeira.cfg, env.NAME lines are
    /// exported after madeira.cfg's and dxmt options are added to its own
    /// (MadeiraConfig.applyGame). nil: none.
    var config: String?
    /// AVX and AVX2 for this game (FEX's 128-bit AVX emulation, MADEIRA_FEX_AVX);
    /// nil = off, FEX's iOS default.
    var avx: Bool?
    /// Experimental MetalFX frame interpolation between the game's frames
    /// (DXMT's present path, MADEIRA_FRAMEGEN); nil = off.
    var frameGeneration: Bool?
    /// MetalFX spatial upscaling factor (Display › MetalFX upscaling: 1.5 or 2;
    /// nil = off), passed on as this game's `metalfx-upscale` line.
    var metalFXUpscale: Double?
    /// Display › Screen effects (ScreenEffects.swift), passed on as this game's `screen-fx` line; nil = off.
    var screenEffects: String?
    /// Display › Smooth motion (VideoFrames.swift): 1 or 3 pictures between two frames, passed on as this game's
    /// `video-frames` line; nil = off. Never together with frameGeneration.
    var videoFrames: Int?
    /// Display › Lossless Scaling (LosslessScaling.swift): 1 to 3 frames added between two of the game's, passed on as this game's
    /// `lossless-scaling` line; nil = off. Never together with frameGeneration or videoFrames. The other two are the Session
    /// menu's: the motion search's divisor (nil = 1) and the quality passes (nil = the lighter ones).
    var losslessScaling: Int?
    var losslessFlow: Double?
    var losslessQuality: Bool?
    /// Game details › Display › Graphics: "recommended" or "faster" (GraphicsPresets); nil = the game's own.
    var graphicsPreset: String?
    /// ml1298: a reservation of 64 GB or more that the address space cannot hold
    /// is served with a real 16 GB part (ntdll's ios_oversize_reserve), passed on
    /// as this game's `oversize-reserve` line; nil = off, such a reservation fails.
    var largeReservations: Bool?
    /// Controls › Mouse (MouseTuning), passed on as this game's env lines; nil = as before.
    /// Speed multipliers (0.1...4) for touch-pad, look-zone and pointer motion, and for a
    /// stick that moves the mouse; Invert Y; swapped left and right buttons.
    var mouseSpeed: Double?
    var stickMouseSpeed: Double?
    var mouseInvertY: Bool?
    var mouseSwapButtons: Bool?
    /// Whether any Controls › Mouse setting is set.
    var hasMouseSettings: Bool { mouseSpeed != nil || stickMouseSpeed != nil || mouseInvertY == true || mouseSwapButtons == true }

    /// What MadeiraConfig.applyGame writes for this game: the lines its pickers
    /// stand for, then its own config, which wins where both set a key.
    var gameConfigText: String? {
        var lines: [String] = []
        if let metalFXUpscale { lines.append("metalfx-upscale = \(metalFXUpscale)") }
        if let screenEffects { lines.append("screen-fx = \(screenEffects)") }
        if let videoFrames { lines.append("video-frames = \(videoFrames)") }
        if let losslessScaling {
            lines.append("lossless-scaling = \(losslessScaling)")
            if let losslessFlow { lines.append("lossless-flow = \(losslessFlow)") }
            if losslessQuality == true { lines.append("lossless-quality = 1") }
        }
        if largeReservations == true { lines.append("oversize-reserve = 1") }
        if let mouseSpeed { lines.append("env.MADEIRA_MOUSE_SPEED = \(mouseSpeed)") }
        if let stickMouseSpeed { lines.append("env.MADEIRA_STICK_MOUSE_SPEED = \(stickMouseSpeed)") }
        if mouseInvertY == true { lines.append("env.MADEIRA_MOUSE_INVERT_Y = 1") }
        if mouseSwapButtons == true { lines.append("env.MADEIRA_MOUSE_SWAP_BUTTONS = 1") }
        if let config, !config.isEmpty { lines.append(config) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// This game's own line for `key`, or nil: the entry's lines, then its settings file, whose lines
    /// win (the order of MadeiraConfig.applyGame). For choices made before applyGame has run.
    func ownLine(_ key: String) -> String? {
        MadeiraConfig.parse((gameConfigText ?? "") + "\n" + GameProfile(windowsPath: windowsPath).text)[key]
    }
    /// (game-line-first) `env.NAME` for a choice made while the start is prepared: this game's own line,
    /// else madeira.cfg's. These choices read madeira.cfg only, so a game's own line did nothing.
    private func startSwitch(_ name: String) -> String? {
        let own = MadeiraConfig.flag("MADEIRA_GAME_LINE_FIRST", fallback: false) ? ownLine("env." + name).flatMap { $0.isEmpty ? nil : $0 } : nil
        return own ?? MadeiraConfig.get("env." + name)
    }

    var displayMode: DisplayMode { display.flatMap(DisplayMode.init(rawValue:)) ?? .fit }

    /// The Resolution this entry starts with: its own or Settings', and never narrower than 16:9 for a game whose list has
    /// env.MADEIRA_WIDE_MONITOR = 1 (re9-wide-monitor); 720: a 16:9 size of at least 720 lines (ow2-screen). Off: env.MADEIRA_WIDE_MONITOR = 0 in the game's own settings.
    var launchResolution: String {
        let size = ResolutionChoices.effective(resolution)
        let wide = ownLine("env.MADEIRA_WIDE_MONITOR") ?? MadeiraConfig.get("env.MADEIRA_WIDE_MONITOR")
        guard desktop != true, wide == "1" || wide == "720" else { return size }
        return ResolutionChoices.atLeastWidescreen(size, minLines: wide == "720" ? 720 : 0)
    }

    var launchArguments: String {
        if desktop == true { return "/desktop=shell,\(launchResolution) C:\\windows\\system32\\services.exe" }
        return launchCommand.args
    }

    /// ml1163: a .bat or .cmd target runs through cmd.exe. For "The game" (a Steam
    /// game started as its own program) the target is that program.
    var isBatch: Bool {
        let path = launchRelativePath.lowercased()
        return path.hasSuffix(".bat") || path.hasSuffix(".cmd")
    }
    /// ml1163's launch options apply to what the library starts itself: a game you
    /// added, or a Steam game's "The game". A Steam game started through Madeira
    /// Dock has Dock's own desktop and command (ContentView.startDock).
    var usesLaunchOptions: Bool { desktop != true && (steamAppID == nil || startsSteamGameDirectly) }
    /// ml1163: a game (not the Desktop entry) started inside the Wine desktop.
    var runsInDesktop: Bool { usesLaunchOptions && (launchMode == "desktop" || (launchMode == nil && desktopByItself)) }
    /// (roblox-studio-desktop) Roblox Studio and its installer start in the Wine desktop unless the player chose
    /// Directly. Studio draws its tool bar, start page and 3D view in separate Direct3D windows; a direct session has
    /// one screen layer that every swapchain presents into (IOSDisplayShim.m), the Wine desktop has one per window.
    /// The installer's 32-bit WebView2 setup and Wine's own services also need that kind of session: in the 216
    /// player log the first died at once with c00000fd and the second was refused. Off: env.MADEIRA_ROBLOX_DESKTOP = 0.
    var desktopByItself: Bool {
        guard steamAppID == nil, epicAppName == nil,
              GameRecommendations.isRobloxStudio(relativePath) else { return false }
        return MadeiraConfig.flag("MADEIRA_ROBLOX_DESKTOP")
    }
    /// What the Start picker stores for Directly: nothing, or "direct" where the Wine desktop is the default.
    var directLaunchMode: String? { desktopByItself ? "direct" : nil }
    /// The program's own arguments: Steam's launch configuration for "The game",
    /// else the entry's Launch arguments; an Epic game's sign-in arguments come first
    /// while its launch is being prepared.
    var programArguments: String {
        var own = startsSteamGameDirectly ? (steamProgramArguments ?? "") : arguments
        // (steam-direct-user-args) "The game" ignored the Launch arguments field, so a program
        // that needs its own arguments (tModLoader: dotnet.exe tModLoader.dll -nosteam) started
        // with none. The field's text now follows Steam's. Off: env.MADEIRA_STEAM_DIRECT_USER_ARGS = 0.
        if startsSteamGameDirectly, MadeiraConfig.flag("MADEIRA_STEAM_DIRECT_USER_ARGS") {
            let mine = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
            if !mine.isEmpty { own = own.isEmpty ? mine : own + " " + mine }
        }
        // unity-system-allocator: on a small address map Unity's own allocator runs out of room.
        if unityUsesSystemAllocator.on, !own.lowercased().contains("-systemallocator") {
            own = own.isEmpty ? "-systemallocator" : own + " -systemallocator"
        }
        // chromium-lean: an NW.js game draws from its main process instead of a GPU process of its own.
        if chromiumLean, !own.lowercased().contains("--in-process-gpu") {
            own = own.isEmpty ? "--in-process-gpu" : own + " --in-process-gpu"
        }
        // godot-vulkan-off: Godot 4.0-4.3 has no way back from "no Vulkan"; its own argument picks OpenGL.
        if !isBatch, desktop != true, let exe = Self.hostURL(ofWindowsPath: launchWindowsPath),
           let text = GodotStart.arguments(own, folder: exe.deletingLastPathComponent(), program: exe.lastPathComponent,
                                           line: { ownLine($0) ?? MadeiraConfig.get($0) }) { own = text }
        guard epicAppName != nil, let transient = Self.transientArguments(for: id), !transient.isEmpty else { return own }
        return own.isEmpty ? transient : transient + " " + own
    }

    /// unity-system-allocator (build 229): a Unity player keeps each of its heaps in a 256 MB region that it
    /// reserves as 511 MB (0x1ffff000) and never gives back: working runs on a 512 GB map hold 17-18 of them,
    /// about 9 GB of address space. A map that ends at 0x458000000 (17.4 GB, no extended VA) has about
    /// 5 GB left after the system libraries, the FEX arena and the JIT pool, so the 3rd to 5th region finds
    /// no gap (NO GAP FITS size=0x20000000, c0000017) and UnityPlayer.dll writes to address 0 (Unity issue
    /// 14288). Unity's own -systemallocator argument makes it allocate through malloc instead; Husk PR 193
    /// measured 16 regions (4 GB) -> 4 (1 GB) at the same memory use. A launch argument only: no game file
    /// changes. On by itself for Cozy Grove, Touhou Fumo Racing, Sex Empire, PeepingHG2 and Muck on a map that ends below 512 GB, and for
    /// CarX Drift Racing Online and Make Way on every map;
    /// a game's own env.MADEIRA_UNITY_SYSTEM_ALLOCATOR = 1 turns it on for another Unity game (any map), = 0 off.
    /// unity-short-map (build 231): the 454 GB map (no extended VA, ends 0x7180000000) runs out as well: Sex
    /// Empire on 221 got four regions, then NO GAP FITS size=0x20010000 (largest gap 73-164 MB in five runs).
    var unityUsesSystemAllocator: (on: Bool, note: String) {
        guard !isBatch, !hasServicesScript, desktop != true,   // not servicesScript == nil: that reads programArguments, which reads this
              let url = Self.hostURL(ofWindowsPath: launchWindowsPath)
        else { return (false, "") }
        return Self.unitySystemAllocator(exe: url, own: ownLine(Self.unityAllocatorKey))
    }
    static let unityAllocatorKey = "env.MADEIRA_UNITY_SYSTEM_ALLOCATOR"
    /// unity-dock-allocator: Steam starts a Dock game itself, and the entry's path is the game's folder, so
    /// programArguments never applied (Muck on 231: the line was set, "launch-user-arguments-bytes=0"). This is the
    /// same choice for a Dock start: `program` is the program of Steam's launch entry, or the one picked in "Steam starts",
    /// relative to `folder`. Without one, the "<name>_Data" folder beside UnityPlayer.dll names it.
    static func dockArguments(_ arguments: String, folder: URL, program: String?, own: String?) -> (text: String, note: String?) {
        var exe = program.map { folder.appendingPathComponent($0.replacingOccurrences(of: "\\", with: "/")) }
        if exe == nil {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
            exe = names.first { $0.hasSuffix("_Data") && names.contains(String($0.dropLast(5)) + ".exe") }
                .map { folder.appendingPathComponent(String($0.dropLast(5)) + ".exe") }
        }
        guard let exe, !arguments.lowercased().contains("-systemallocator") else { return (arguments, nil) }
        let choice = unitySystemAllocator(exe: exe, own: own)
        guard choice.on else { return (arguments, nil) }
        return (arguments.isEmpty ? "-systemallocator" : arguments + " -systemallocator",
                "\(exe.lastPathComponent) starts with -systemallocator: \(choice.note)")
    }
    private static func unitySystemAllocator(exe url: URL, own: String?) -> (on: Bool, note: String) {
        guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent("UnityPlayer.dll").path)
        else { return (false, "") }
        let key = unityAllocatorKey
        let own = own ?? MadeiraConfig.get(key)
        if let own = own?.trimmingCharacters(in: .whitespaces).lowercased(), !own.isEmpty {
            let on = !["0", "off", "no", "false"].contains(own)
            return (on, "\(key) = \(own) (this game's config)")
        }
        let exe = url.lastPathComponent.lowercased()
        // The 512 GB map runs out as well: 17 regions (8.7 GB) leave no 25 MB hole for Steam's own library
        // (CarX on 221: "SteamAPI_Init(): Sys_LoadModule failed to load ... steamclient64.dll", c0000017;
        // Make Way on 225: the same refusal after 15 regions). These two get the argument on every map.
        if ["drift racing online.exe", "make way.exe"].contains(exe) {
            return (true, "Unity's heaps leave no room for steamclient64.dll")
        }
        // PeepingHG2 on 224 (iPhone17,3, map ends 0x7180000000): NO GAP FITS size=0x20010000 (largest gap 509 MB),
        // then the write to 0 in UnityPlayer.dll, over and over until the stack is gone (0xC00000FD).
        // Muck on 231 (iPhone14,2, map ends 0x458000000): two regions, then NO GAP FITS size=0x20010000 (largest gap 390 MB)
        // and the write to 0 in UnityPlayer.dll.
        // Hollow Knight: Silksong on 236 (iPhone19,4 via Dock, map ends 0x7180000000, Dec 24): the same NO GAP FITS size=0x20010000,
        // the write to 0 in UnityPlayer.dll and hollow knight silksong.exe status=0xc00000fd after 1.74 s (auto log 1EDF5FF6).
        // Dec 25 (0.3.0 to 0.3.6, maps ending 0x7180000000): NO GAP FITS size=0x20010000 and no picture in every log of Hollow Knight
        // (0409561C), Vampire Crawlers (738B3EC7), Fishing Planet (8A20E130), Burgie's Cozy Kitchen (250294AE), Shroom and Gloom
        // (65C09AE2), 60 Seconds! Reatomized (D30B962E) and Kerbal Space Program (2552E27C).
        // unity-short-map-2, Dec 25 (0.3.3 and 0.3.6): "[mmap-tag] ml1025 #1 ALL 5 TAGS FAILED size=0x20010000" in every Get Help report
        // with a short map of Schedule I (4c5aba6c), Supermarket Together (777641d5), Cursed Words (9cd1aeb6), Gamble With Your Friends
        // (6595cbea) and Vapor Trails (map ends 0x458000000).
        // unity-short-map-3, Dec 26: the same refusal and the write to 0 in UnityPlayer.dll, no picture, in Kindergarten 2 (66C950F9),
        // Citizen Sleeper 2 (AC70A282), Bread and Fred (3494D8CD), DEATH NOTE Killer Within (FE408F28), FINAL FANTASY VI (10FC9186),
        // FNAF Online Multiplayer (8D4FAEA0) and Thief Simulator (EE2CA039). unity-region-fit halves what each region takes as well.
        guard ["cozygrove.exe", "touhoufumoracing.exe", "sex empire - episode 1.exe", "peepinghg2.exe", "muck.exe",
               "hollow knight silksong.exe", "hollow_knight.exe", "vampire crawlers.exe", "fishingplanet.exe",
               "burgies cozy kitchen.exe", "shroom and gloom.exe", "60secondsreatomized.exe", "ksp_x64.exe",
               "schedule i.exe", "supermarket together.exe", "cursed words.exe", "gamble with your friends.exe", "vapor trails.exe",
               "kindergarten2.exe", "citizen sleeper 2.exe", "bread&fred.exe", "death note killer within.exe",
               "final fantasy vi.exe", "fnaf online multiplayer.exe", "thief.exe"].contains(exe) else { return (false, "") }
        var low: UInt64 = 0, high: UInt64 = 0
        guard jit_task_map_range(&low, &high), high > 0, high < 0x8000000000 else { return (false, "") }
        return (true, String(format: "address map ends at 0x%llx", high))
    }
    /// chromium-lean (Dec 22 2026): env.MADEIRA_CHROMIUM_LEAN = 1 in the game's own config, for an NW.js game (nw.dll
    /// beside its program). Each Chromium process fills the JIT pool with its own copies of the system DLLs (48-62 MB
    /// each in Tunnel Escape's 0.2.221 log), so the game runs with fewer of them: --in-process-gpu here, and no crash
    /// reporter (process_ios.c, chromium_lean_refuses). MADEIRA_CHILD_ARGS cannot add the argument: the library starts
    /// the program itself, not through another Windows program. No game file changes. Off by default.
    var chromiumLean: Bool {
        guard !isBatch, desktop != true,
              let url = Self.hostURL(ofWindowsPath: launchWindowsPath),
              FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent("nw.dll").path)
        else { return false }
        let key = "env.MADEIRA_CHROMIUM_LEAN"
        let own = MadeiraConfig.parse((gameConfigText ?? "") + "\n" + GameProfile(windowsPath: windowsPath).text)[key]
        return own?.trimmingCharacters(in: .whitespaces) == "1"
    }
    /// Arguments for the launch being prepared only (an Epic game's one-use sign-in
    /// code): never part of the saved entry. ContentView sets them before the launch;
    /// applyEnvironment clears them once the bridge's command is exported.
    private static let transientLock = NSLock()
    private static var transient: [UUID: String] = [:]
    static func setTransientArguments(_ arguments: String?, for id: UUID) {
        transientLock.lock(); defer { transientLock.unlock() }
        transient[id] = arguments
    }
    static func transientArguments(for id: UUID) -> String? {
        transientLock.lock(); defer { transientLock.unlock() }
        return transient[id]
    }
    /// A GOG game's redistributable installers still to run in this prefix: batch lines
    /// (GOGSetup.batchLines) that the services batch runs before the program. ContentView
    /// sets them (or nil) at every start of a GOG game; never part of the saved entry.
    private static var gogSetup: [UUID: String] = [:]
    static func setGOGSetup(_ lines: String?, for id: UUID) {
        transientLock.lock(); defer { transientLock.unlock() }
        gogSetup[id] = lines
    }
    static func gogSetup(for id: UUID) -> String? {
        transientLock.lock(); defer { transientLock.unlock() }
        return gogSetup[id]
    }
    /// ml1163: the directory the program starts in (MADEIRA_WORKDIR): the chosen
    /// working folder, else Steam's for "The game", else the program's own folder.
    /// A desktop-mode game inherits explorer's directory and a .bat runs as
    /// cmd.exe, whose own folder is system32, so configureLaunch exports it
    /// whenever what starts lives elsewhere.
    var launchDirectory: String {
        let chosen = (workingDirectory ?? "").trimmingCharacters(in: .whitespaces)
        if !chosen.isEmpty { return chosen }
        return steamWorkingWindowsPath ?? Self.plutoniumFolder(of: launchWindowsPath) ?? Self.folder(of: launchWindowsPath)
    }
    /// (plutonium-start) Plutonium's bootstrapper lives in Plutonium\bin but looks for games\iw5mp.exe from the folder it is
    /// started in. Plutonium's own launcher starts it in the Plutonium folder; started by itself it began in bin and stopped with
    /// "Unable to load binary into memory" (executable "...\Plutonium\bin\games\iw5mp.exe" not found!). nil for any other program.
    static func plutoniumFolder(of windowsPath: String) -> String? {
        let path = windowsPath.lowercased()
        guard path.hasSuffix("\\bin\\plutonium-bootstrapper-win32.exe") else { return nil }
        return folder(of: folder(of: windowsPath))
    }
    /// C:\a\b\x.exe -> C:\a\b (C:\ for a file in the root).
    static func folder(of windowsPath: String) -> String {
        guard let i = windowsPath.lastIndex(of: "\\") else { return "C:\\" }
        let dir = String(windowsPath[..<i])
        return dir.count <= 2 ? dir + "\\" : dir
    }
    /// drive_c on the host. LibraryModel.drive is the same folder; this struct
    /// stands alone so the host tests can compile it.
    static var hostDrive: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("wine/drive_c", isDirectory: true)
    }
    /// C:\a\b -> <prefix>/drive_c/a/b; nil for another drive or a ".." element.
    static func hostURL(ofWindowsPath path: String) -> URL? {
        let p = path.trimmingCharacters(in: .whitespaces)
        guard p.count >= 3, p.prefix(3).uppercased() == "C:\\" else { return nil }
        let parts = p.dropFirst(3).split(separator: "\\").map(String.init)
        guard !parts.contains("..") else { return nil }
        return parts.reduce(hostDrive) { $0.appendingPathComponent($1) }
    }
    /// ml1163: where startServices writes its batch file, one per entry.
    var servicesScriptPath: String { "C:\\madeira-games\\\(id.uuidString).bat" }
    /// ml1163: the services batch, CRLF. services.exe is STARTed; then a .bat is
    /// CALLed so it runs in this console, and an exe is STARTed so cmd exits and
    /// its console closes straight away (the pattern of Steam's batch). nil
    /// unless startServices.
    /// The condition servicesScript starts with, without building the script (unityUsesSystemAllocator asks it from programArguments).
    var hasServicesScript: Bool {
        let setup = (Self.gogSetup(for: id) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return usesLaunchOptions && (startServices == true || !setup.isEmpty)
    }
    var servicesScript: String? {
        let setup = (Self.gogSetup(for: id) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard usesLaunchOptions, startServices == true || !setup.isEmpty else { return nil }
        func quoted(_ s: String) -> String { "\"\(s)\"" }
        // Text put into the batch keeps one line each (a line break in the arguments
        // or the title would start another command), and its '%' is doubled once per
        // expansion: cmd expands '%' in a batch file, so C:\Games\100% Juice became
        // C:\Games\100 Juice and "%~" in a title was a syntax error that stopped the
        // whole batch; CALL expands its line a second time.
        func batchText(_ s: String, expansions: Int = 1) -> String {
            var text = s.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            for _ in 0..<expansions { text = text.replacingOccurrences(of: "%", with: "%%") }
            return text
        }
        let expansions = isBatch ? 2 : 1   // the program's line: CALL for a .bat
        let extra = batchText(programArguments.trimmingCharacters(in: .whitespaces), expansions: expansions)
        // cmd.exe reads a batch file in the OEM code page, so other letters than ASCII arrive wrong. It already
        // starts in launchDirectory (configureLaunch, MADEIRA_WORKDIR): a program there goes by its file name.
        let byName = MadeiraConfig.flag("MADEIRA_APP_ODDS_236") && !launchWindowsPath.allSatisfy(\.isASCII) && Self.folder(of: launchWindowsPath) == launchDirectory
        let program = byName ? String(launchWindowsPath[launchWindowsPath.index(after: launchWindowsPath.lastIndex(of: "\\")!)...]) : launchWindowsPath
        let target = quoted(batchText(program, expansions: expansions))
        let run = isBatch ? "call \(target)" : "start \"\" \(target)"
        let lines: [String] = [
            "@echo off",
            "rem Generated by Madeira (ml1163) for \(batchText(title)); rewritten at every launch.",
            "start \"\" \"C:\\windows\\system32\\services.exe\"",
        ] + (setup.isEmpty ? [] : [setup]) + [   // a GOG game's installers (GOGSetup), already batch text
            byName ? "rem Started in the program's folder." : "cd /d \(quoted(batchText(launchDirectory)))",
            extra.isEmpty ? run : run + " " + extra,
        ]
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// ml1163: what a game starts (the Desktop entry keeps its own command
    /// above). MADEIRA_ARGS goes through
    /// WineProcessBridge's quote-aware tokenizer; Wine re-quotes an argument
    /// with spaces.
    ///   Wine desktop: explorer.exe /desktop=shell,WxH "<exe>" args, or cmd /c "x.bat" args
    ///   direct:       the exe with its arguments, or cmd.exe /c "x.bat" args
    /// With startServices the target is the services batch, which carries the
    /// arguments itself. The exe is launchWindowsPath: "The game"'s program for
    /// a Steam game started as its own program.
    private var launchCommand: (exe: String, args: String) { launchCommand(parent: nil) }
    /// ml2320: with `parent` (a program, never with a batch) the program starts as its child:
    /// "<parent>" "<program>" args, in the Wine desktop or directly.
    private func launchCommand(parent: String?) -> (exe: String, args: String) {
        func quoted(_ s: String) -> String { "\"\(s)\"" }
        var path = launchWindowsPath
        var extra = programArguments.trimmingCharacters(in: .whitespaces)
        var batch = isBatch
        if servicesScript != nil { path = servicesScriptPath; extra = ""; batch = true }
        func withExtra(_ s: String) -> String { extra.isEmpty ? s : s + " " + extra }
        let parent = batch ? nil : parent
        if runsInDesktop {
            let program = parent.map { quoted($0) + " " + quoted(path) } ?? quoted(path)
            return ("explorer.exe", "/desktop=shell,\(launchResolution) " + withExtra(batch ? "cmd /c \(quoted(path))" : program))
        }
        if batch { return ("C:\\windows\\system32\\cmd.exe", withExtra("/c \(quoted(path))")) }
        if let parent { return (parent, withExtra(quoted(path))) }
        return (path, programArguments)   // upstream's direct launch, arguments verbatim
    }
    /// ml2320: an Epic game's x64 program starts as the child of a process with the Epic client's
    /// name (build/epic-parent), as it does under the Epic client on Windows. A publisher's launcher
    /// that did not find that process treated the Epic copy as not owned and offered it for sale.
    /// nil for any other entry, a batch, a 32-bit program, a build without the program, or with
    /// env.MADEIRA_EPIC_LAUNCHER_PARENT=0.
    var epicParent: String? {
        guard epicAppName != nil, !isBatch, servicesScript == nil,
              startSwitch("MADEIRA_EPIC_LAUNCHER_PARENT") != "0",
              Bundle.main.url(forResource: "EpicGamesLauncher", withExtension: "exe", subdirectory: "arm64ec-windows") != nil,
              let url = Self.hostURL(ofWindowsPath: launchWindowsPath), Self.peMachine(url) == 0x8664 else { return nil }
        return "C:\\windows\\system32\\EpicGamesLauncher.exe"
    }
    /// The PE machine of an executable (0x14c: 32-bit x86, 0x8664: x64), nil when unreadable.
    static func peMachine(_ url: URL) -> Int? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let dos = try? h.read(upToCount: 64), dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else { return nil }
        let offset = (0..<4).reduce(UInt64(0)) { $0 | (UInt64(dos[60 + $1]) << ($1 * 8)) }
        guard offset >= 64, offset < 16 * 1024 * 1024, (try? h.seek(toOffset: offset)) != nil,
              let pe = try? h.read(upToCount: 6), pe.count == 6, Array(pe.prefix(4)) == [0x50, 0x45, 0, 0] else { return nil }
        return Int(pe[4]) | Int(pe[5]) << 8
    }
    /// The details page's "command that runs" line: the program's file name and
    /// its arguments, as upstream shows a direct start; ml1163: what starts it
    /// otherwise (explorer.exe or cmd.exe with its whole command), and with the
    /// services batch also what that batch starts.
    var commandPreview: String {
        func name(_ path: String) -> String { path.split(separator: "\\").last.map(String.init) ?? path }
        let command = launchCommand
        let program = ([name(launchWindowsPath)] + (programArguments.isEmpty ? [] : [programArguments])).joined(separator: " ")
        if command.exe == launchWindowsPath { return program }
        let line = name(command.exe) + " " + command.args
        return servicesScript == nil ? line : line + "\n(the batch starts services.exe, then " + program + ")"
    }

    /// A Steam game that starts as its own program ("Start with: The game").
    var startsSteamGameDirectly: Bool { steamAppID != nil && steamStart == "game" }
    /// What a launch starts, relative to drive_c: "The game"'s program inside the
    /// install folder, else `relativePath`.
    var launchRelativePath: String {
        if epicAppName != nil, let program = Self.epicProgramOverride((config ?? "") + "\n" + GameProfile(windowsPath: windowsPath).text) {
            // (epic-program-1) The game's own config names the program to start instead of the one
            // Epic names, from the same folder. See epicProgramOverride.
            let folder = relativePath.split(separator: "/").dropLast().joined(separator: "/")
            return folder.isEmpty ? program : folder + "/" + program
        }
        if let app = epicAppName, epicAntiCheatOff != false, let program = Self.epicAntiCheatOffProgram[app] {
            // The program next to the one Epic names (Rocket League: Launcher.exe -> RocketLeague.exe).
            let folder = relativePath.split(separator: "/").dropLast().joined(separator: "/")
            return folder.isEmpty ? program : folder + "/" + program
        }
        guard startsSteamGameDirectly, let program = steamProgram, !program.isEmpty else { return relativePath }
        return relativePath + "/" + program
    }
    /// (jit-pool-auto-launcher) The program a launch starts, for the launcher check; "" for a Steam game started
    /// through Madeira Dock, where launchRelativePath is only the install folder (its name says nothing).
    var jitPoolAutoProgram: String { steamAppID != nil && !startsSteamGameDirectly ? "" : launchRelativePath }
    /// (pool-code-foreground) The folder of the program being played: a Steam game's install folder, else the folder of what the entry
    /// starts; nil for the Desktop entry. virtual_ios.c ios_pool_fg_class reads it.
    var gameFolder: String? {
        if desktop == true { return nil }
        return steamAppID != nil ? windowsPath : Self.folder(of: launchWindowsPath)
    }
    var launchWindowsPath: String { "C:\\" + launchRelativePath.replacingOccurrences(of: "/", with: "\\") }
    /// "The game"'s working folder as a Windows path, or nil for the program's own folder.
    var steamWorkingWindowsPath: String? {
        guard startsSteamGameDirectly, let folder = steamProgramFolder else { return nil }
        return "C:\\" + (folder.isEmpty ? relativePath : relativePath + "/" + folder).replacingOccurrences(of: "/", with: "\\")
    }

    static let desktopID = UUID(uuidString: "AF046C35-C32A-497B-92BC-0BBD14F8CB61")!
    static var desktopEntry: LibraryEntry {
        var entry = LibraryEntry(title: "Desktop", relativePath: "windows/system32/explorer.exe", bits: 64)
        entry.id = desktopID; entry.desktop = true; entry.graphicsAPI = "Wine desktop"
        return entry
    }

    // MARK: ml2021 Big Picture

    static let bigPictureID = UUID(uuidString: "5A0B2C44-9C1E-4D0F-8F2A-7B3E6D1C9A10")!
    /// Valve's client in Big Picture (its gamepad UI) inside the Wine desktop, as a
    /// desktop-mode batch: C:\big-picture.bat starts services.exe and then steam.exe
    /// -bigpicture with the Chromium switches the Steam test launch proved
    /// (ContentView.prepareSteamLaunch). Its recommended list (GameRecommendations
    /// .steamBigPicture) carries the launcher-chain memory lines a 64-bit Chromium
    /// host needs and the swap tier with the donor pool.
    static var bigPictureEntry: LibraryEntry {
        var entry = LibraryEntry(title: "Big Picture", relativePath: "big-picture.bat", bits: 64)
        entry.id = bigPictureID; entry.bigPicture = true; entry.graphicsAPI = "Steam"; entry.launchMode = "desktop"
        return entry
    }
    /// Madeira Dock's Steam folder inside the prefix (Windows path, Unix path), when its
    /// steam.exe is there. Its component set is PINNED (SteamRuntime: steamclient64.dll must be
    /// the build the Dock host supports), so the client UI must never run from it: steam.exe
    /// would complete the install from Valve's CDN and replace the pinned build.
    static var dockSteamFolder: (windows: String, unix: String)? {
        let fm = FileManager.default
        guard let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let prefix = documents.appendingPathComponent("wine").path
        let candidates = [
            ("C:\\Program Files (x86)\\Steam", "\(prefix)/drive_c/Program Files (x86)/Steam"),
            ("C:\\Program Files\\Steam", "\(prefix)/drive_c/Program Files/Steam"),
        ]
        return candidates.first { fm.fileExists(atPath: "\($0.1)/steam.exe") }
    }
    /// Big Picture's own Steam folder: Valve's client completes itself there on the first
    /// run (steam.exe is Valve's bootstrapper: it fetches the client's packages, the web
    /// helper included, from Valve's CDN into its own folder), leaving the Dock's pinned
    /// install alone.
    static var bigPictureFolder: (windows: String, unix: String)? {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let prefix = documents.appendingPathComponent("wine").path
        return ("C:\\Program Files\\Steam Big Picture", "\(prefix)/drive_c/Program Files/Steam Big Picture")
    }
    /// ml2260: the Big Picture button (Stores tab, beside Windows Desktop) and its library card.
    /// Off by default until device-tested; Settings > Appearance > "Steam Big Picture" (UserDefaults key bigPictureShown)
    /// takes both away. The old compile flag MADEIRA_BIG_PICTURE_UI is no longer needed.
    static let bigPictureKey = "bigPictureShown"
    static var bigPictureShown: Bool {
        UserDefaults.standard.object(forKey: bigPictureKey) as? Bool ?? false
    }
    /// Whether the library lists this entry: a Big Picture entry only while Big Picture is shown.
    var listedInLibrary: Bool { bigPicture != true || Self.bigPictureShown }
    /// The Big Picture entry to open: the saved one if the library has it, else the built-in.
    @MainActor static func bigPictureTarget(in entries: [LibraryEntry]) -> LibraryEntry {
        entries.first(where: { $0.bigPicture == true }) ?? .bigPictureEntry
    }
    /// The button is offered when Big Picture's folder has a client, or the Dock's steam.exe
    /// can seed one.
    static var steamClientInstalled: Bool {
        let fm = FileManager.default
        if let bp = bigPictureFolder, fm.fileExists(atPath: "\(bp.unix)/steam.exe") { return true }
        return dockSteamFolder != nil
    }
    /// Writes C:\big-picture.bat for this launch, seeding Big Picture's folder with the
    /// Dock's steam.exe when it has none yet. False, having logged why, when there is no client.
    @discardableResult
    static func writeBigPictureBatch() -> Bool {
        let fm = FileManager.default
        guard let folder = bigPictureFolder,
              let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        if !fm.fileExists(atPath: "\(folder.unix)/steam.exe") {
            guard let dock = dockSteamFolder else {
                LogStore.shared.log("[big-picture] no Steam client to start from: prepare Madeira Dock's Steam components first", level: .error)
                return false
            }
            do {
                try fm.createDirectory(atPath: folder.unix, withIntermediateDirectories: true)
                try fm.copyItem(atPath: "\(dock.unix)/steam.exe", toPath: "\(folder.unix)/steam.exe")
                LogStore.shared.log("[big-picture] seeded \(folder.windows) with the Dock's steam.exe; Valve's client completes itself there on this first run (a download from Valve's CDN)")
            } catch {
                LogStore.shared.log("[big-picture] could not seed \(folder.windows): \(error.localizedDescription)", level: .error)
                return false
            }
        }
        // ml2210: once the 32-bit client and its web helper (bin/cef/cef.win7) are in place,
        // the bootstrapper neither updates itself nor the client, so a later run cannot move
        // it to the 64-bit client, whose CEF pools do not fit the address space.
        // env.MADEIRA_BIG_PICTURE_PIN = 0 lets it update as before.
        let pinned = MadeiraConfig.flag("MADEIRA_BIG_PICTURE_PIN", fallback: true)
            && fm.fileExists(atPath: "\(folder.unix)/bin/cef/cef.win7/steamwebhelper.exe")
        if pinned { LogStore.shared.log("[big-picture] ml2210 the installed 32-bit client is kept: no bootstrap update this run") }
        // ml2230: env.MADEIRA_BIG_PICTURE_GPU = 1 lets the web helper draw with the GPU (Chromium's
        // ANGLE on the 32-bit D3D11); off by default, software drawing as before.
        let gpu = MadeiraConfig.flag("MADEIRA_BIG_PICTURE_GPU", fallback: false)
        if gpu { LogStore.shared.log("[big-picture] ml2230 the web helper may use the GPU (env.MADEIRA_BIG_PICTURE_GPU = 1)") }
        listMadeiraLibraries(in: folder)
        let bat = [
            "@echo off",
            "rem Generated by Madeira (ml2021) for Big Picture; rewritten at every launch.",
            "start \"\" \"C:\\windows\\system32\\services.exe\"",
            "cd /d \"\(folder.windows)\"",
            "\"\(folder.windows)\\steam.exe\" -bigpicture -no-cef-sandbox" + (gpu ? "" : " -cef-disable-gpu") + " -console -nocrashmonitor"
                + (pinned ? " -nobootstrapperupdate -skipinitialbootstrap" : "")
                + " -cef-disable-features=SegmentationPlatform,OptimizationTargetPrediction,OptimizationHints",
        ].joined(separator: "\r\n") + "\r\n"
        let path = documents.appendingPathComponent("wine/drive_c/big-picture.bat").path
        do {
            try bat.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            LogStore.shared.log("[big-picture] could not write big-picture.bat: \(error.localizedDescription)", level: .error)
            return false
        }
        LogStore.shared.log("[big-picture] steam.exe -bigpicture from \(folder.windows) in the Wine desktop")
        return true
    }

    /// ml2230: Big Picture's client lists the games Madeira installed. Its libraryfolders.vdf
    /// (config/, the one Valve's client reads, and its steamapps/ copy) gets Madeira's Steam
    /// library (the Dock client's folder, where downloads go) and the libraries on connected
    /// drives, added beside the client's own entries, never replacing one. The records there
    /// are the client's own format (AppManifestWriter). env.MADEIRA_BIG_PICTURE_LIBRARIES = 0
    /// leaves the files alone.
    private static func listMadeiraLibraries(in folder: (windows: String, unix: String)) {
        guard MadeiraConfig.flag("MADEIRA_BIG_PICTURE_LIBRARIES", fallback: true) else { return }   // 0: Big Picture's client lists only its own library
        let fm = FileManager.default
        let own = "Program Files/Steam Big Picture"
        // ml2240: every library Madeira's Steam list reads (MadeiraDock.steamLibraries), not
        // only the client's own folder and the external drives: the other C: libraries its
        // libraryfolders.vdf names were left out. MADEIRA_BIG_PICTURE_DOCK_LIBRARIES=0 restores.
        let found = MadeiraConfig.flag("MADEIRA_BIG_PICTURE_DOCK_LIBRARIES", fallback: true)
            ? MadeiraDock.steamLibraries(drive: MadeiraDock.drive)
            : [SteamRuntimeFiles.relativeRoot + "/steamapps"] + ExternalDrives.steamLibraries
        var libraries = [own]
        for library in found.prefix(32) where library.hasSuffix("/steamapps") {
            let root = String(library.dropLast("/steamapps".count))
            guard !libraries.contains(where: { $0.caseInsensitiveCompare(root) == .orderedSame }) else { continue }
            libraries.append(root)
            let manifests = ((try? fm.contentsOfDirectory(atPath: MadeiraDock.drive.appendingPathComponent(library).path)) ?? [])
                .filter { $0.hasPrefix("appmanifest_") && $0.hasSuffix(".acf") }
            LogStore.shared.log("[big-picture] ml2240 library C:\\\(root.replacingOccurrences(of: "/", with: "\\")): \(manifests.count) install record(s)")
        }
        var added = 0
        for sub in ["config", "steamapps"] {
            let vdf = URL(fileURLWithPath: "\(folder.unix)/\(sub)/libraryfolders.vdf")
            do {
                let existing: Data?
                do { existing = try Data(contentsOf: vdf) }
                catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { existing = nil }
                let data = try ExternalSteamLibraries.add(paths: libraries, to: existing)
                guard data != existing else { continue }
                try fm.createDirectory(at: vdf.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: vdf, options: .atomic)
                added += 1
            } catch {
                LogStore.shared.log("[big-picture] \(sub)/libraryfolders.vdf was kept: \(error.localizedDescription)")
            }
        }
        LogStore.shared.log("[big-picture] ml2230 Madeira's Steam libraries listed for Big Picture: \(libraries.count - 1) (\(added) file(s) updated)")
    }

    var windowsPath: String { "C:\\" + relativePath.replacingOccurrences(of: "/", with: "\\") }

    /// The vsync mode to apply: a saved 30 or 40 FPS limit runs as 60 when it is
    /// not offered (DXMT without that cap would present uncapped).
    var effectiveFPSMode: Int32 { ProMotionIntent.supportedMode(fpsMode) }

    func validate() throws {
        let size = launchResolution.split(separator: "x").compactMap { Int($0) }
        guard size.count == 2, (320...4096).contains(size[0]), (240...4096).contains(size[1]),
              (0...4).contains(fpsMode), !arguments.contains("\0"), !windowsPath.contains("\0"),
              !launchArguments.contains("\0"), !launchWindowsPath.contains("\0"),
              launchWindowsPath.utf8.count < 1024, (steamWorkingWindowsPath?.utf8.count ?? 0) < 512 else {
            throw LibraryError.message("The saved launch profile contains invalid display or argument values.")
        }
        guard LaunchArgumentText.valid(launchArguments) else {
            throw LibraryError.message("Use balanced double quotes, no control characters, and at most 64 launch arguments in 4 KB.")
        }
        // build/madeira_cfg.h reads at most 64 KB of a file.
        guard (config?.utf8.count ?? 0) < 60_000, config?.contains("\0") != true else {
            throw LibraryError.message("This game's config is too long.")
        }
        // ml1163: the launch options.
        guard launchMode == nil || launchMode == "desktop" || launchMode == "direct" else {
            throw LibraryError.message("The saved launch profile contains an invalid launch mode.")
        }
        if usesLaunchOptions, let chosen = workingDirectory?.trimmingCharacters(in: .whitespaces), !chosen.isEmpty {
            // WineProcessBridge maps MADEIRA_WORKDIR onto drive_c (C:\ only), and the
            // services batch quotes it, so only an existing C:\ folder without
            // quotes is accepted.
            var isFolder: ObjCBool = false
            guard !chosen.contains("\""), !chosen.contains("\0"), chosen.utf8.count < 500,
                  let url = Self.hostURL(ofWindowsPath: chosen),
                  FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
                throw LibraryError.message("The working folder must be an existing folder on drive C:, such as C:\\Games\\Some Game.")
            }
        }
        // validate() is the last step of a launch that can refuse it
        // (ContentView.launchLibraryEntry), so the services batch is written
        // here: a batch that cannot be written stops the launch with a message.
        if let script = servicesScript {
            guard let url = Self.hostURL(ofWindowsPath: servicesScriptPath) else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try script.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                throw LibraryError.message("Could not write \(servicesScriptPath): \(error.localizedDescription)")
            }
        }
    }

    /// delphi-x87: true when the program is a 32-bit Delphi build, found by Delphi's System.Move
    /// loop (fild qword [eax], [eax+8], [eax+16], [eax+24]: DF 28 DF 68 08 DF 68 10 DF 68 18) in
    /// the first 24 MB of the file. With FEX's reduced x87 (the 32-bit default) fild/fistp of a
    /// 64-bit chunk goes through a double and low bits change, so copied strings come out
    /// garbled (BD2StarterSetup.exe: "Hile not fpund", D:\windows\systdm32\thell320dll.dll).
    /// Off with env.MADEIRA_DELPHI_X87 = 0 in madeira.cfg or the game's config; a game's own x87 choice or
    /// env.FEX_X87REDUCEDPRECISION line still wins over this.
    private func delphiNeedsFullX87() -> Bool {
        guard !isBatch, servicesScript == nil, startSwitch("MADEIRA_DELPHI_X87") != "0",
              let url = Self.hostURL(ofWindowsPath: launchWindowsPath), Self.peMachine(url) == 0x14c,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let signature = Data([0xDF, 0x28, 0xDF, 0x68, 0x08, 0xDF, 0x68, 0x10, 0xDF, 0x68, 0x18])
        let chunkSize = 4 << 20, limit = 24 << 20
        var carry = Data()
        var total = 0
        while total < limit, let part = try? handle.read(upToCount: chunkSize), !part.isEmpty {
            total += part.count
            let window = carry + part
            if window.range(of: signature) != nil {
                LogStore.shared.log("[delphi-x87] \(url.lastPathComponent) is a 32-bit Delphi program: full x87 for it (env.MADEIRA_DELPHI_X87 = 0 turns this off)")
                return true
            }
            carry = Data(window.suffix(signature.count - 1))
        }
        return false
    }

    /// unity-vdcfg: a Unity player (UnityPlayer.dll beside the program) asks QueryDisplayConfig for the
    /// monitor; without env.MADEIRA_VDCFG_PATH = 1 the virtual monitor has no path, Unity finds no
    /// monitor and makes a 1x1 window, so the game shows a white screen with sound (Brown Dust II:
    /// RenderTexture.Create failed ... width & height must be larger than 0, window 9x35; fixed on the
    /// iPad with that one line). Exported only when nothing chose it: madeira.cfg's own line, a
    /// game's own line and env.MADEIRA_UNITY_VDCFG = 0 all win.
    private func unityNeedsVdcfgPath() -> Bool {
        guard !isBatch, servicesScript == nil,
              startSwitch("MADEIRA_UNITY_VDCFG") != "0",
              MadeiraConfig.get("env.MADEIRA_VDCFG_PATH") == nil,
              let url = Self.hostURL(ofWindowsPath: launchWindowsPath) else { return false }
        let player = url.deletingLastPathComponent().appendingPathComponent("UnityPlayer.dll")
        guard FileManager.default.fileExists(atPath: player.path) else { return false }
        LogStore.shared.log("[unity-vdcfg] \(url.lastPathComponent) is a Unity player: env.MADEIRA_VDCFG_PATH = 1 for it (env.MADEIRA_UNITY_VDCFG = 0 turns this off)")
        return true
    }

    /// (dock-web-helper) Whether this start will ask Dock for Valve's web helper: the game's own line, madeira.cfg's, else
    /// the games the switch turns on for by itself (TestDefaults, as applyEnvironment does below).
    var wantsSteamWebHelper: Bool {
        if let line = ownLine("env.MADEIRA_DOCK_WEB_HELPER") ?? MadeiraConfig.get("env.MADEIRA_DOCK_WEB_HELPER") { return line == "1" }
        return TestDefaults.autoOn(name: "MADEIRA_DOCK_WEB_HELPER", value: "1", exe: steamProgram ?? relativePath, steamAppID: steamAppID)
    }

    /// (studio-by-hand) The Desktop card's session has no program of its own, so a program opened by hand in it gets none
    /// of the fixes written for it. Roblox Studio stops at its own allocator check without them (190 log, HardAssert), and
    /// its installer died four times that way (0.2.235 iPad log, Dec 23, TaskDialogIndirect). When Studio or its installer
    /// is on this C: drive, the Desktop session starts with Studio's fixes. Off: env.MADEIRA_ROBLOX_DESKTOP = 0.
    var fixesProgram: String {
        guard desktop == true, MadeiraConfig.flag("MADEIRA_ROBLOX_DESKTOP"), Self.robloxStudioOnDrive(Self.hostDrive) else { return relativePath }
        LogStore.shared.log("[studio-by-hand] Roblox Studio is on drive C: this Desktop session gets its fixes (env.MADEIRA_ROBLOX_DESKTOP = 0 turns this off)")
        return "RobloxStudioBeta.exe"
    }
    /// The places a player or the installer puts it: C:\ itself, the user's Desktop and Downloads, and Roblox's own folders.
    static func robloxStudioOnDrive(_ drive: URL) -> Bool {
        let fm = FileManager.default, user = "users/mobile/"
        for folder in ["Program Files/Roblox/Versions", "Program Files (x86)/Roblox/Versions", user + "AppData/Local/Roblox/Versions"]
        where fm.fileExists(atPath: drive.appendingPathComponent(folder).path) { return true }
        return ["", user + "Desktop", user + "Downloads"].contains { folder in
            let url = folder.isEmpty ? drive : drive.appendingPathComponent(folder)
            return ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).contains { GameRecommendations.isRobloxStudio($0) }
        }
    }

    /// Runs on the launch worker, before the JIT pool is taken.
    func applyEnvironment() {
        configureLaunch()
        // (test-defaults, job L change) test builds: this game's own traces ON, the previous game's off again.
        TestDefaults.applyForGame(exe: fixesProgram, steamAppID: steamAppID)   // studio-by-hand: the Desktop card
        // MADEIRA_ARGS now holds an Epic game's sign-in code; nothing else needs it.
        Self.setTransientArguments(nil, for: id)
        // x87: exported only when chosen. Automatic leaves FEX's own default (reduced
        // for 32-bit games, full for 64-bit) and any madeira.cfg line, and clears a
        // previous game's choice.
        switch x87Precision {
        case .reduced: setenv("FEX_X87REDUCEDPRECISION", "1", 1)
        case .full: setenv("FEX_X87REDUCEDPRECISION", "0", 1)
        case .automatic:
            unsetenv("FEX_X87REDUCEDPRECISION")   // madeira.cfg's line, if any, comes later (WineProcessBridge per_launch)
            // delphi-x87: a 32-bit Delphi program copies memory with fild/fistp qword, which
            // reduced precision rounds through a double and corrupts. Full x87 for that program only.
            if delphiNeedsFullX87() { setenv("FEX_X87REDUCEDPRECISION", "0", 1) }
        }
        // unity-vdcfg: set or unset, so one game's choice never stays for the next session.
        if unityNeedsVdcfgPath() { setenv("MADEIRA_VDCFG_PATH", "1", 1) } else { unsetenv("MADEIRA_VDCFG_PATH") }
        // unity-system-allocator: the argument itself is added in programArguments; this only logs it.
        let unityAlloc = unityUsesSystemAllocator
        if unityAlloc.on {
            LogStore.shared.log("[unity-system-allocator] \(Self.hostURL(ofWindowsPath: launchWindowsPath)?.lastPathComponent ?? "game") starts with -systemallocator: \(unityAlloc.note) (off: env.MADEIRA_UNITY_SYSTEM_ALLOCATOR = 0)")
        }
        if chromiumLean {
            LogStore.shared.log("[chromium-lean] NW.js game starts with --in-process-gpu and without its crash reporter (off: env.MADEIRA_CHROMIUM_LEAN = 0)")
        }
        // Exported only when chosen: unset keeps the engine's own default (and any
        // madeira.cfg setting), as before these choices existed.
        // Unset otherwise, so a previous game's choice (a launch that died before the
        // session-end unset) never beats madeira.cfg for this one.
        if let cpuCount, (1..<64).contains(cpuCount) { setenv("MADEIRA_CPU_COUNT", String(cpuCount), 1) }
        else { unsetenv("MADEIRA_CPU_COUNT") }
        // "dinput": the host pad also as a DirectInput joystick (wine/dlls/dinput/joystick_ios.c,
        // off by default because a game reading both APIs would see two controllers).
        // Exported only for that choice, and it wins over madeira.cfg's MADEIRA_DINPUT_PAD
        // (ml1240: in ml1184's per-launch list, unset when the session ends); the cfg's
        // own value still applies to the other choices.
        if GamepadInput.keyboardMouseAvailable, controllerMode == "dinput" { setenv("MADEIRA_DINPUT_PAD", "1", 1) }
        else if MadeiraConfig.get("env.MADEIRA_DINPUT_PAD") == nil { unsetenv("MADEIRA_DINPUT_PAD") }
        if let anisotropyLimit, [1, 2, 4, 8].contains(anisotropyLimit) { setenv("DXMT_D9_ANISO_LIMIT", String(anisotropyLimit), 1) }
        else { unsetenv("DXMT_D9_ANISO_LIMIT") }
        // Set or unset, so a previous session's choice never stays.
        if avx == true { setenv("MADEIRA_FEX_AVX", "1", 1) } else { unsetenv("MADEIRA_FEX_AVX") }
        if frameGeneration == true { setenv("MADEIRA_FRAMEGEN", "1", 1) } else { unsetenv("MADEIRA_FRAMEGEN") }
        GraphicsPresets.atLaunch(entry: self)
        // "Report an NVIDIA GPU": DXMT's vendor extension (DXGI vendor 10DE,
        // NVAPI), with DXGI's output carrying user32's monitor and mode list so
        // the game finds its monitor on the adapter. The device id goes into
        // DXMT_CONFIG (ContentView); win32u reads DXMT_ENABLE_NVEXT for the
        // registry adapter. Set or unset, so one game's choice never leaks into
        // the next session; when set, it wins over madeira.cfg's lines for the
        // same keys (ml1184's per-launch list in WineProcessBridge.m).
        if reportNVIDIA == true {
            setenv("DXMT_ENABLE_NVEXT", "1", 1)
            setenv("DXMT_WSI_MONITOR_IDENTITY", "1", 1)
            setenv("DXMT_WSI_MODE_TABLE", "1", 1)
        } else {
            unsetenv("DXMT_ENABLE_NVEXT")
            unsetenv("DXMT_WSI_MONITOR_IDENTITY")
            unsetenv("DXMT_WSI_MODE_TABLE")
        }
        // Fastsync's per-game switches, only when Settings chose Fastsync; with Madsync
        // (the default) or Wine's standard sync nothing is exported here.
        if SyncEngine.current == .fastsync {
            let mode = MadeiraConfig.get("env.MADEIRA_FASTSYNC") ?? "auto"
            setenv("MADEIRA_FASTSYNC", fastSync == false ? "0" : mode, 1)
            // Only a game's own choice; otherwise madeira.cfg's env.MADEIRA_FASTSYNC_SEM applies.
            if let sem = semaphoreFastPath { setenv("MADEIRA_FASTSYNC_SEM", sem ? "1" : "0", 1) }
            else { unsetenv("MADEIRA_FASTSYNC_SEM") }
        }
        madeira_set_vsync_locked(effectiveFPSMode)
        // report-hz: the rate this session holds the panel at; win32u reports it to Windows programs only with env.MADEIRA_REPORT_HZ = 1.
        setenv("MADEIRA_SESSION_HZ", String([1, 3].contains(effectiveFPSMode) ? 60 : max(60, ProMotionIntent.panelMaxFPS)), 1)
        // This game's own lines; a launch without any unsets the previous game's.
        var gameLines: [String: String] = [:]
        do {
            let pairs = try MadeiraConfig.applyGame(gameConfigText)
            gameLines = pairs
            if !pairs.isEmpty {
                LogStore.shared.log("[game-cfg] " + pairs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
            }
        } catch {
            LogStore.shared.log("[game-cfg] this game's config could not be written: \(error.localizedDescription)")
        }
        ScreenEffects.atLaunch(gameLines)
        LosslessScaling.atLaunch(gameLines, linux: runsOnWineLinux)   // before Smooth motion, which stays off beside it
        VideoFrames.atLaunch(gameLines)
        TestDefaults.logFixesForGame(gameLines)   // [fixes] in this game's own log
        fputs("[frontend] launch profile applied\n", stderr)
        if usesLaunchOptions {
            fputs("[library] ml1163 start=\(runsInDesktop ? "desktop" : "direct") batch=\(isBatch ? 1 : 0) services=\(servicesScript != nil ? 1 : 0) cwd=\(launchDirectory)\n", stderr)
        }
        LogStore.shared.log("[display-shape] resolution=\(launchResolution) mode=\(displayMode.rawValue)"
            + (launchResolution != resolution ? " stored=\(resolution)" : ""))
    }

    /// What the bridge starts. Set on the main thread before the session begins.
    func configureLaunch() {
        // "The game"'s identity and the launch's working folder, for this launch only
        // (the bridge reads and clears them); every other launch starts without them.
        unsetenv("MADEIRA_STEAM_APPID"); unsetenv("MADEIRA_STEAM_APPPATH"); unsetenv("MADEIRA_WORKDIR"); unsetenv("MADEIRA_NO_STEAM_IDENTITY")
        // (pool-code-foreground) The folder of the program being played; a Dock start publishes its game's in MadeiraDock.configure.
        if let gameFolder { setenv("MADEIRA_GAME_FOLDER", gameFolder, 1) } else { unsetenv("MADEIRA_GAME_FOLDER") }
        if steamAppID != nil {
            // A Steam game through Madeira Dock: Dock has set what starts (ContentView.startDock);
            // the virtual monitor follows this entry's Resolution, as below. "The game" starts
            // its own program below, like any library game.
            if !startsSteamGameDirectly {
                GuestDisplay.configureSessionDefault(view: CGSize(width: 1280, height: 720), knob: launchResolution)
                return
            }
        }
        if bigPicture == true { Self.writeBigPictureBatch() }   // ml2021: the batch the desktop-mode launch runs
        let parent = desktop == true ? nil : epicParent
        let command = desktop == true ? (exe: "explorer.exe", args: launchArguments) : launchCommand(parent: parent)
        if parent != nil { fputs("[epic-parent] ml2320 the game starts as EpicGamesLauncher.exe's child\n", stderr) }
        setenv("MADEIRA_EXE", command.exe, 1)
        setenv("MADEIRA_ARGS", LaunchArgumentText.plain(command.args), 1)
        // Export both choices: unsetting Directly lets a global env.MADEIRA_DESKTOP=1
        // turn the desktop back on when the bridge applies madeira.cfg.
        setenv("MADEIRA_DESKTOP", desktop == true || runsInDesktop ? "1" : "0", 1)
        if startsSteamGameDirectly, let steamAppID {
            // The game's own Steam identity (SteamAppId, SteamGameId, SteamAppPath = its install
            // folder) instead of the bridge's fixed one.
            setenv("MADEIRA_STEAM_APPID", String(steamAppID), 1)
            setenv("MADEIRA_STEAM_APPPATH", windowsPath, 1)
        }
        // ml2310: a game from another store is not a Steam game. With the bridge's fixed Steam
        // identity its launcher took its Steam path and failed; env.MADEIRA_STORE_STEAM_IDENTITY=1
        // publishes it as before.
        if epicAppName != nil, startSwitch("MADEIRA_STORE_STEAM_IDENTITY") != "1" {
            setenv("MADEIRA_NO_STEAM_IDENTITY", "1", 1)
        }
        // (steam-fixed-identity) A game's own config can switch the fixed identity off too: its Steam
        // wrapper otherwise sees another title's app ID (Thumper's) and quits (Seasons after Fall).
        if !startsSteamGameDirectly, startSwitch("MADEIRA_STEAM_FIXED_IDENTITY") == "0" {
            setenv("MADEIRA_NO_STEAM_IDENTITY", "1", 1)
            LogStore.shared.log("[steam-env] this game's config: no fixed Steam identity (env.MADEIRA_STEAM_FIXED_IDENTITY = 0)")
        }
        // ml1163: a game starts in launchDirectory (a chosen folder, Steam's for "The game",
        // else the program's own). It is exported when the bridge's default, the folder of
        // what it starts, differs: explorer.exe (desktop mode) and cmd.exe (a .bat, the
        // services batch) live elsewhere. The Desktop entry keeps explorer's default.
        // (hunt-game-start) explorer.exe has no folder in its name, which reads as C:\, and the bridge has no default for a
        // program directly on C:\: a game there started in the wrong folder.
        if desktop != true, launchDirectory != Self.folder(of: command.exe) || MadeiraConfig.flag("MADEIRA_HUNT_GAME_START") && launchDirectory == "C:\\" {
            setenv("MADEIRA_WORKDIR", launchDirectory, 1)
        }
        // Every session's virtual monitor takes this entry's Resolution
        // (MADEIRA_SCREEN_W/H, source "knob"); for the Desktop entry it is the
        // same size as its /desktop= argument.
        GuestDisplay.configureSessionDefault(view: CGSize(width: 1280, height: 720), knob: launchResolution)
    }
}

/// Writes madeira-library.json off the main thread (encoding the whole library on main cost a frame per save, and a Steam refresh
/// saves once per game). Snapshots coalesce (only the newest is written), and the app finishes the last write before it suspends.
final class LibraryFileWriter: @unchecked Sendable {
    static let shared = LibraryFileWriter()
    private struct Document: Codable { var version: Int; var entries: [LibraryEntry] }
    private let queue = DispatchQueue(label: "madeira.library-writer", qos: .utility)
    private let lock = NSLock()
    private var latest: (entries: [LibraryEntry], file: URL, failed: (Error) -> Void)?

    private nonisolated(unsafe) static var created = false
    private static let createdLock = NSLock()

    /// Waits for a queued write to land, so a direct write after it is never overtaken by an older snapshot. Does nothing, and creates
    /// nothing, when the writer was never used.
    static func drain() {
        createdLock.lock(); let used = created; createdLock.unlock()
        if used { shared.queue.sync {} }
    }

    private init() {
        Self.createdLock.lock(); Self.created = true; Self.createdLock.unlock()
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [queue] _ in
            queue.sync {}   // returns once the queued write has finished
        }
    }

    static func encode(_ entries: [LibraryEntry], to file: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Document(version: 1, entries: entries)).write(to: file, options: .atomic)
    }

    func writeNow(_ entries: [LibraryEntry], to file: URL) throws {
        try queue.sync {
            lock.lock(); latest = nil; lock.unlock()   // this snapshot is newer than any waiting one
            try Self.encode(entries, to: file)
        }
    }

    func write(_ entries: [LibraryEntry], to file: URL, failed: @escaping @MainActor (Error) -> Void) {
        lock.lock()
        let idle = latest == nil
        latest = (entries, file, { error in DispatchQueue.main.async { MainActor.assumeIsolated { failed(error) } } })
        lock.unlock()
        guard idle else { return }   // the queued drain takes the newest
        queue.async { [self] in
            lock.lock(); let job = latest; latest = nil; lock.unlock()
            guard let job else { return }
            do { try Self.encode(job.entries, to: job.file) } catch { job.failed(error) }
        }
    }
}

/// What one change of the library document was, for the readers that can do less than a full rebuild.
/// `metadata`: only facts the app read about installed files (size, bits, graphics API) changed, on `ids`.
/// `edit`: anything else (the user's own change, an import, a removal).
struct LibraryPublication {
    enum Kind { case edit, metadata }
    var revision: Int
    var kind: Kind
    var ids: Set<UUID>
}

final class LibraryModel: ObservableObject {
    static let shared = LibraryModel()
    static let documents: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    /// drive_c with its symlinks resolved. Resolving stats every path component, and the new grid reads this for each card
    /// that appears, so with it on the answer is kept once the folder exists (until then each read looks again). With it
    /// off every read resolves, as it always did.
    static var drive: URL {
        driveLock.lock(); defer { driveLock.unlock() }
        let keeps = LibraryGridArm.enabled
        if keeps, let resolvedDrive { return resolvedDrive }
        let folder = documents.appendingPathComponent("wine/drive_c", isDirectory: true).resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        if keeps, FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue { resolvedDrive = folder }
        return folder
    }
    private nonisolated(unsafe) static var resolvedDrive: URL?
    private static let driveLock = NSLock()
    @Published var enabled = false
    @Published var entries: [LibraryEntry] = [] { didSet { steamPositions = nil } }
    /// Where each Steam game's first entry is in `entries`; made again at the first question after a change.
    private var steamPositions: [Int: Int]?
    func entry(steamAppID: Int) -> LibraryEntry? {
        let positions = steamPositions ?? Dictionary(entries.enumerated().compactMap { i, e in e.steamAppID.map { ($0, i) } },
                                                     uniquingKeysWith: { first, _ in first })
        steamPositions = positions
        return positions[steamAppID].map { entries[$0] }
    }
    /// The library document's change counter and the last changes (newest last). `persist` is the only writer.
    private(set) var revision = 0
    private var publicationLog: [LibraryPublication] = []
    /// What changed after `revision`, oldest first; nil when the log no longer reaches back that far.
    func publications(since revision: Int) -> [LibraryPublication]? {
        if revision == self.revision { return [] }
        guard let first = publicationLog.first, first.revision <= revision + 1 else { return nil }
        return publicationLog.filter { $0.revision > revision }
    }
    private func record(_ kind: LibraryPublication.Kind, _ ids: Set<UUID>) {
        revision += 1
        publicationLog.append(LibraryPublication(revision: revision, kind: kind, ids: ids))
        if publicationLog.count > 32 { publicationLog.removeFirst(publicationLog.count - 32) }
    }
    @Published var current: UUID?
    @Published var activeEntry: LibraryEntry?
    @Published var menu = false { didSet { if menu != oldValue { LogTrail.inGameMenu(menu) } } }
    @Published var performance = false
    @Published var liveLogs = false
    /// Live session override. nil keeps the original environment/overlay policy.
    @Published var touchMouseEnabled: Bool? = nil {
        didSet {
            if touchMouseEnabled != oldValue {
                MainActor.assumeIsolated { MetalBackedView.cancelTouchMouseGestures() }
            }
        }
    }
    @Published var fpsMode = 1
    /// The session's controller mode (LibraryEntry.controllerMode): "keys" or nil.
    @Published var controllerMode: String? {
        didSet { if oldValue != controllerMode { applyControllerMode() } }
    }
    /// The session's binds table (LibraryEntry.controllerBinds); a change rebuilds
    /// the driver's bindings at once, so the binds page is live.
    @Published var controllerBinds: [String: ControlAction] = [:] {
        didSet { if oldValue != controllerBinds { applyControllerMode() } }
    }
    /// The session's right-stick mouse vertical speed (LibraryEntry.padMouseVertical).
    @Published var padMouseVertical: Double = 1 {
        didSet { if oldValue != padMouseVertical { applyControllerMode() } }
    }
    /// The session's gyro aim and turbo (LibraryEntry.padAssist); the pad sampler takes a change at once.
    @Published var padAssist: PadAssistSettings? {
        didSet { if oldValue != padAssist { GamepadInput.shared.setPadAssist(current == nil ? nil : padAssist) } }
    }
    /// The session's touch-control opacity (the entry's Control opacity).
    @Published var opacity = 0.7
    /// The session's Aspect & scaling; MetalBackedView lays the game out with it.
    @Published var displayMode = DisplayMode.fit {
        didSet { if displayMode != oldValue { MetalBackedView.refreshDisplayMode(reason: "mode-toggle") } }
    }
    @Published var error: String? { didSet { if error != nil { preparing = nil } } }
    /// A JIT failure with a home: the Settings › JIT row, or the top banner while that page is not
    /// open (JITSetup.swift). env.MADEIRA_JIT_ERROR_ROW = 0 raises the generic alert instead.
    @Published var jitFailure: JITFailure? { didSet { if jitFailure != nil { preparing = nil } } }
    /// Settings › JIT is on screen (its row shows the failure, so no banner).
    @Published var jitRowVisible = false
    /// Runs Enable JIT again (set by ContentView when it reports a failure).
    var retryJIT: (() -> Void)?
    @Published var sessionMessage = ""
    /// (pause-game) The in-game menu's Pause: the game stands still at its next picture, sound and all, until Resume.
    @Published private(set) var paused = false
    /// Off: env.MADEIRA_PAUSE_GAME = 0. Not for Wine Linux and other engines, which show their pictures themselves.
    var canPause: Bool {
        MadeiraConfig.flag("MADEIRA_PAUSE_GAME") && !launching && activeEntry?.runsOnWineLinux != true
            && !OutsideEngineSession.shared.running
    }
    func setPaused(_ on: Bool) {
        guard on != paused else { return }
        paused = on
        madeira_game_pause_set(on ? 1 : 0); madeira_audio_set_paused(on ? 1 : 0)
        let words = L("Paused. Open the menu to resume.")
        if on { sessionMessage = words } else if sessionMessage == words { sessionMessage = "" }
        LogStore.shared.log("[pause-game] \(on ? "paused" : "resumed")")
        guard on else { return }
        // A game that shows its pictures another way (OpenGL) never waits: say so instead of leaving it silent.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.paused, madeira_game_pause_waiting() == 0 else { return }
            self.setPaused(false)
            let no = L("This game can't be paused.")
            LogStore.shared.log("[pause-game] no picture waited in 2 s: this game can't be paused")
            self.sessionMessage = no
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                if self?.sessionMessage == no { self?.sessionMessage = "" }
            }
        }
    }
    private var smallPoolNoted = false
    private var noInputHinted = false   // (no-input-hint) once per session
    /// The session's JIT pool ran out and was checked (JITPoolAuto); the game whose config got the lines.
    private var poolAutoChecked = false
    private var poolAutoTitle: String?
    /// Quit game was asked for and the program is still running after `forceCloseAfter`
    /// seconds: a frozen program never handles Alt+F4, so the menu offers to close Madeira.
    @Published var forceCloseOffered = false
    static let forceCloseAfter: TimeInterval = 10
    /// quit-force: seconds after Quit game at which a program that still runs ends the app run.
    static let quitForceExitAfter: TimeInterval = 30
    /// A Dock session whose game ended: Madeira Dock shut Valve's client down, and
    /// explorer's desktop is asked to close so the session returns to the library.
    /// Close Madeira is offered if the session is still up `forceCloseAfter` seconds later.
    @Published var dockGameEnded = false
    private var dockGameEndedAt: Date?
    /// [dock-game-alive-grace] The game window's present count and when it last moved.
    private var dockShownFrames: UInt64 = 0
    private var dockShownMovedAt = Date()
    private var dockGraceLogged = false
    /// [dock-game-alive-grace] v2: the host reported result 0 while the game was still starting (launcher handoff).
    private var dockEndedWhileStarting = false
    private var quitRequestedAt: Date?
    @Published var launching = false
    @Published var overlayFields = ["FPS", "Frame time", "RAM", "Battery"]
    private var launchPresent: UInt64 = 0
    private var launchSurface: UInt64 = 0
    private var launchStarted = Date()
    /// Read by the starting screen for its elapsed-time line.
    var launchStartedAt: Date { launchStarted }
    @Published var launchSlow = false
    @Published var launchLogs = false
    /// (dx-pill) madeira-log.txt's size when this run began: the DirectX scan reads from here.
    private var dxLogStart: UInt64 = 0
    private var launchDismissLogged = false
    var menuButtonRect = CGRect.zero
    var performanceRect = CGRect.zero
    /// The in-game menu and the starting screen take every touch.
    var blocksGameplayTouch: Bool { preparing != nil || (current != nil && (menu || launching)) }
    private var timer: Timer?
    private var sawProcess = false
    // Why a session ended by itself (not Quit): the program the app launched
    // exited with a Windows error (wine_crash_exit_status, WineProcessBridge.m).
    // MADEIRA_EXIT_REPORT=0 returns to the library without a message.
    private var quitRequested = false
    private func exitReport() -> String? {
        guard !quitRequested, MadeiraConfig.flag("MADEIRA_EXIT_REPORT") else { return nil }
        var status: UInt32 = 0
        guard wine_crash_exit_status(&status) != 0 else { return nil }
        LogStore.shared.log("[exit-report] status=0x\(String(status, radix: 16))")
        let code = "0x\(String(status, radix: 16, uppercase: true))"
        // Plain words next to the code (CrashWords, LogSummary.swift); off: env.MADEIRA_CRASH_WORDS = 0.
        if let plain = CrashWords.plain(status), let name = CrashWords.name(status) {
            return "The game stopped with Windows error \(code) (\(name)).\n\n\(plain)\n\nExport the diagnostic log to report it."
        }
        let kind = status == 0xC0000005 ? " (memory access violation)" : status == 0xC0000017 ? " (out of memory)" : ""
        return "The game stopped with Windows error \(code)\(kind). Export the diagnostic log to report it."
    }
    /// A game in a Madeira Dock session asked Steam to start another game (steam://run/<App ID>;
    /// ntdll refused steam.exe and reported it, WineProcessBridge.m): the next app run starts that
    /// game (NextSteamApp), since a second session cannot start in this one. Black Ops II's
    /// campaign does this when the player chooses Zombies.
    private func steamRunRequest() -> String? {
        var appID: UInt32 = 0
        guard !quitRequested, wine_steam_run_request(&appID) != 0 else { return nil }
        let id = Int(appID)
        let name = entries.first { $0.steamAppID == id }?.title
            ?? MadeiraDock.games(drive: MadeiraDock.drive).first { $0.id == id }?.name
        LogStore.shared.log("[dock-steam-run] the game asked Steam to start app \(id)\(name == nil ? ", which is not installed" : "")")
        guard let name else { return nil }
        NextSteamApp.set(id)
        return "The game asked to start \(name). Madeira runs one game per app session: close Madeira and open it again, and \(name) starts by itself."
    }
    /// The program the library started ended while a steam.exe it started still ran,
    /// outside a Madeira Dock session: the game only runs when Steam starts it
    /// (SteamAPI_RestartAppIfNecessary). Slay the Spire 2 on "Start with: The game" does
    /// this. env.MADEIRA_STEAM_NEEDED_HINT = 0 leaves the old quiet return to the library.
    private func steamNeededHint() -> SteamNeededHint? {
        guard !quitRequested, MadeiraConfig.flag("MADEIRA_STEAM_NEEDED_HINT"), wine_handed_to_steam() != 0,
              let entry = activeEntry, entry.desktop != true,
              entry.steamAppID == nil || entry.startsSteamGameDirectly else { return nil }
        LogStore.shared.log("[steam-needed] \(entry.title) handed itself to Steam; hint shown")
        if entry.startsSteamGameDirectly {
            return SteamNeededHint(id: entry.id, message: L("This game only runs when Steam starts it. Switch it to Madeira Dock, then start it again."),
                                   canSwitch: true)
        }
        return SteamNeededHint(id: entry.id, message: L("This game only runs when Steam starts it. Start it from your Steam games in the library instead of as its own program."),
                               canSwitch: false)
    }
    /// (steam-not-found-hint) A Steam game that asked for Steam and did not get it, read from this run's log once the
    /// game ends (LogSummary.steamMiss): on "Start with: The game" no Steam runs, so the alert offers Madeira Dock.
    /// Shown once per game and reason, because many games play on without Steam. env.MADEIRA_STEAM_MISS_HINT = 0 turns it off.
    private var steamMissHints: Bool { MadeiraConfig.flag("MADEIRA_STEAM_MISS_HINT") }
    private func noteSteamMiss(_ entry: LibraryEntry, from offset: UInt64) {
        guard entry.steamAppID != nil, entry.desktop != true else { return }
        let url = LogStore.shared.logURL
        let direct = entry.startsSteamGameDirectly, id = entry.id, title = entry.title
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let miss = LogSummary.steamMiss(in: url, from: offset) else { return }
            let newestClient = SteamRuntimeFiles.installedBuild(drive: MadeiraDock.drive) == SteamRuntimeFiles.newest   // (dock-client-need)
            DispatchQueue.main.async {
                guard let self else { return }
                let reason: String, message: String
                switch miss {
                case .notRunning where direct:
                    reason = "direct"
                    message = L("This game looked for Steam and didn't find it, because it starts without Madeira Dock. If it closed or didn't work, switch it to Madeira Dock, then start it again.")
                case .tooOld(let name):
                    reason = name
                    message = newestClient || !SteamRuntimeFiles.choiceEnabled
                        ? L("This game needs a newer Steam client than the one Madeira is using, so it can't connect to Steam.")
                        : L("This game needs a newer Steam client than the one Madeira is using. In Settings › Steam › Madeira Dock, choose Nov 2026 under Steam client and tap Switch, then start the game again.")
                default:
                    LogStore.shared.log("[steam-miss] \(title): Steam not found in a Madeira Dock session")
                    return
                }
                let key = "steamMissHint.\(id.uuidString).\(reason)"
                LogStore.shared.log("[steam-miss] \(title): \(reason)\(UserDefaults.standard.bool(forKey: key) ? "" : "; hint shown")")
                guard !UserDefaults.standard.bool(forKey: key), self.steamNeeded == nil, self.error == nil else { return }
                UserDefaults.standard.set(true, forKey: key)
                self.steamNeeded = SteamNeededHint(id: id, message: message, canSwitch: direct && reason == "direct")
            }
        }
    }
    /// The alert's "Use Madeira Dock": the Steam game starts through Madeira Dock again.
    func useMadeiraDock(_ id: UUID) {
        guard var entry = entries.first(where: { $0.id == id }), entry.startsSteamGameDirectly else { return }
        entry.steamStart = nil
        save(entry)
        if GamePageSave.on { changedOutsidePage(id) }   // (hunt2-page-save) an open page of the game shows it, and does not save the old one back
        LogStore.shared.log("[steam-needed] \(entry.title): Start with set back to Madeira Dock")
    }
    private var readOnly = false
    /// Games moved since Madeira started (GameMover): the old and the new place, by entry.
    var movedPaths: [UUID: (from: String, to: String)] = [:]
    private var metadataInFlight = Set<UUID>()
    /// Entries whose scan result waits for the scroll to end (a card that reappears meanwhile does not scan again).
    private var metadataPending = Set<UUID>()
    private var steamMetadataInFlight = Set<Int>()
    private var savedControls: [TouchControl] = []
    private var savedLayout: String?
    private var savedZones: [GestureZone] = []
    private var savedVisible = true
    private var savedSize = 1.0
    private var savedSlide = true
    /// The session's first frame makes the drawable's shape known (Aspect).
    private var laidOutAfterFirstPresent = false
    private struct Document: Codable { var version: Int; var entries: [LibraryEntry] }
    private var file: URL { Self.documents.appendingPathComponent("madeira-library.json") }

    private init() {
        refreshFlag()
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                let doc = try JSONDecoder().decode(Document.self, from: Data(contentsOf: file))
                guard doc.version == 1 else { throw LibraryError.message("This library uses a newer format.") }
                entries = doc.entries
            } catch {
                readOnly = true
                self.error = "Library could not be opened. The original file was preserved. " + error.localizedDescription
            }
        }
        resetPhoneResolution()
        followScreenDefaults()
        // A foldable's second screen shape can first appear while the app runs.
        _ = NotificationCenter.default.addObserver(forName: ResolutionChoices.screenChanged, object: nil, queue: .main) { _ in
            LibraryModel.shared.followScreenDefaults()
        }
        applyRecommendations()
    }

    /// madeira-bcd: games already in the library get Madeira's recommended settings
    /// when they are due (GameRecommendationsApply.swift); the entries' own fields
    /// are saved here.
    private func applyRecommendations() {
        guard !readOnly else { return }
        var next = entries
        var changed = false
        for i in next.indices {
            if GameRecommendations.prepare(&next[i]) { changed = true }
        }
        if changed { persist(next) }
    }

    /// ml1172: every new entry used to get 1408x648, a 19.5:9 phone's shape.
    /// On a screen of another shape (an iPad: a third of it black in Fit)
    /// those entries are reset once to this device's default. Nothing tells a
    /// deliberate 1408x648 from the old default, so a game set to it on purpose
    /// is reset too; on a 19.5:9 iPhone nothing changes.
    private func resetPhoneResolution() {
        let key = "madeira.ml1172.resolution-reset"
        guard !readOnly, !UserDefaults.standard.bool(forKey: key) else { return }
        let phone = "1408x648"
        let reset = ResolutionChoices.fills(1408, 648) ? 0 : entries.filter { $0.resolution == phone }.count
        if reset > 0 {
            var next = entries
            for i in next.indices where next[i].resolution == phone { next[i].resolution = ResolutionChoices.defaultValue }
            guard persist(next, wait: true) else { return }   // try again at the next start
        }
        UserDefaults.standard.set(true, forKey: key)
        LogStore.shared.log("[library] ml1172 resolution default \(ResolutionChoices.defaultValue); \(reset) entries reset from \(phone)")
    }

    /// Foldables: once this device has shown a second screen shape (a
    /// foldable), entries still on the default (or the 720-line size) of a shape
    /// it has shown take the token instead, once, so they start screen-shaped on
    /// either screen. A device with one screen never meets the condition. A size
    /// chosen on purpose that equals such a default converts too; nothing tells
    /// them apart (as with ml1172).
    private func followScreenDefaults() {
        let key = "madeira.resolution.follow-screen"
        guard !readOnly, ResolutionChoices.severalScreens, !UserDefaults.standard.bool(forKey: key) else { return }
        let tokens = ResolutionChoices.followTokens(for: ResolutionChoices.seenScreens)
        var next = entries, converted = 0
        for i in next.indices {
            if let token = tokens[next[i].resolution] { next[i].resolution = token; converted += 1 }
        }
        if converted > 0 { guard persist(next, wait: true) else { return } }   // try again at the next change or start
        UserDefaults.standard.set(true, forKey: key)
        LogStore.shared.log("[library] resolution follows the screen: \(converted) entries converted"
            + " (shapes \(ResolutionChoices.seenScreens.map(ResolutionChoices.encode).joined(separator: " ")))")
    }

    func refreshFlag() {
        guard current == nil, wine_process_is_running() == 0 else { return }
        // Fixed for the whole run (FrontendChoice); a change applies at the next start.
        let allowed = FrontendChoice.startup.useNew
        if enabled != allowed { fputs("[frontend] library enabled=\(allowed ? 1 : 0)\n", stderr) }
        enabled = allowed
        LibraryController.shared.configure(enabled: allowed, ownsInput: allowed)
    }

    func save(_ entry: LibraryEntry, metadata: Bool = false) {
        guard !readOnly else { error = "The library file could not be read. Preserve or repair it before making changes."; return }
        var next = entries
        var entry = entry
        // A page opened before the game was moved still holds the old place, whose files are gone.
        if let move = movedPaths[entry.id], entry.relativePath == move.from { entry.relativePath = move.to }
        // madeira-bcd: a game seen for the first time gets Madeira's recommended settings
        // (GameRecommendationsApply.swift): a finished Steam download, a new or saved entry.
        let isNew = !next.contains { $0.id == entry.id || (entry.steamAppID != nil && $0.steamAppID == entry.steamAppID) }
        // (hunt2-page-save) Not new either: a store's download made the entry while the game's page, with an entry of its own, was open.
        if GamePageSave.on, isNew, let made = next.first(where: { $0.isSameStoreGame(as: entry) }) {
            if entry.coverFile == nil { entry.coverFile = made.coverFile }
            GameRecommendations.prepare(&entry)
        } else {
            GameRecommendations.prepare(&entry, new: isNew)
        }
        // A Steam game has one entry: a details page opened before its card first saved
        // one (refreshSteamMetadata) updates that entry.
        if let i = next.firstIndex(where: { $0.id == entry.id }) ??
            next.firstIndex(where: { entry.steamAppID != nil && $0.steamAppID == entry.steamAppID }) ??
            next.firstIndex(where: { entry.gogProductID != nil && $0.gogProductID == entry.gogProductID }) ??
            next.firstIndex(where: { entry.itchGameID != nil && $0.itchGameID == entry.itchGameID }) ??
            next.firstIndex(where: { entry.epicAppName != nil && $0.epicAppName == entry.epicAppName }) ??
            next.firstIndex(where: { entry.eaOfferID != nil && $0.eaOfferID == entry.eaOfferID }) ??
            next.firstIndex(where: { entry.amazonProductID != nil && $0.amazonProductID == entry.amazonProductID }) ??
            next.firstIndex(where: { entry.xboxProductID != nil && $0.xboxProductID == entry.xboxProductID }) {
            // A copy of the game taken before it was last started (a game page left open, a
            // list's snapshot) must not take the time it was played back: the newer time stays.
            if let stored = next[i].lastPlayed, stored > (entry.lastPlayed ?? .distantPast) {
                LogStore.shared.log("[library] \(entry.title): an older copy was saved; its last-played time stays \(stored.ISO8601Format())")
                entry.lastPlayed = stored
            }
            // (dx-pill) Only the end of a run (noteDirectX) changes it: a copy taken before the run keeps the newer value.
            entry.loadedDirectX = next[i].loadedDirectX
            // A details sheet may predate an asynchronous metadata refresh.
            if (next[i].metadataChecked ?? .distantPast) > (entry.metadataChecked ?? .distantPast) {
                entry.folderBytes = next[i].folderBytes; entry.graphicsAPI = next[i].graphicsAPI
                entry.bits = next[i].bits; entry.steamMetadataInstall = next[i].steamMetadataInstall
                entry.metadataChecked = next[i].metadataChecked
                entry.metadataRevision = next[i].metadataRevision
            }
            next[i] = entry
        } else { next.append(entry) }
        persist(next, metadata: metadata ? [entry.id] : nil)
    }
    /// Counts the changes of an entry made outside its page (GamePageFollow); called right before `save`.
    private(set) var outsideChanges: [UUID: Int] = [:]
    func changedOutsidePage(_ id: UUID) { outsideChanges[id, default: 0] += 1 }
    func remove(_ id: UUID) {
        if !readOnly, let gone = entries.first(where: { $0.id == id }) { StoreArt.keepCover(of: gone) }   // [store-art]
        persist(entries.filter { $0.id != id })
    }
    /// A Steam game's library entry, which holds its per-game settings
    /// (SteamGames.swift). A game without one gets a new entry made from what
    /// Steam installed; it is saved when its details page closes or it is
    /// played. An existing entry follows the install folder Steam records.
    func steamEntry(_ game: DockGame, title: String? = nil) -> LibraryEntry {
        let folder = game.library + "/common/" + game.installDir
        if var entry = entries.first(where: { $0.steamAppID == game.id }) {
            entry.relativePath = folder
            return entry
        }
        var entry = LibraryEntry(title: title ?? game.name, relativePath: folder, bits: 0)
        entry.steamAppID = game.id
        entry.folderBytes = SteamInstallFiles.sizeOnDisk(appID: game.id, steamApps: Self.drive.appendingPathComponent(game.library, isDirectory: true))
        return entry
    }
    /// A Steam download finished (SteamOwnedLibrary): the game gets its library
    /// entry, or an existing one keeps its title, artwork and settings.
    func upsertSteam(_ game: DockGame, title: String) {
        guard !readOnly else { return }
        var entry = steamEntry(game, title: title)
        entry.folderBytes = SteamInstallFiles.sizeOnDisk(appID: game.id, steamApps: Self.drive.appendingPathComponent(game.library, isDirectory: true)) ?? entry.folderBytes
        save(entry)
    }
    /// A Steam game was uninstalled: its entry goes with its files.
    func removeSteam(appID: Int) {
        steamMetadataWaiting[appID] = nil
        guard entries.contains(where: { $0.steamAppID == appID }) else { return }
        persist(entries.filter { $0.steamAppID != appID })
    }
    /// A store's cover art as a JPEG of at most 1200 pixels, or nil.
    static func storeCover(_ url: URL) async -> Data? {
        guard url.scheme == "https", let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 20_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                             kCGImageSourceThumbnailMaxPixelSize: 1200,
                                                                             kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85)
    }
    /// (store-cover-kept) Writes the cover a store sent and returns its file name. A cover the player picked while it was on
    /// its way has the same file name, so it is not written over: nil. Off: env.MADEIRA_STORE_COVER_KEPT = 0.
    @MainActor
    func placeStoreCover(_ jpeg: Data, for id: UUID, asked: Date) -> String? {
        let dir = Self.documents.appendingPathComponent("madeira-art", isDirectory: true)
        let name = id.uuidString + ".jpg", file = dir.appendingPathComponent(name)
        if MadeiraConfig.flag("MADEIRA_STORE_COVER_KEPT") {
            // The game's page stores the entry a moment after the file, so the file's own date counts too.
            let written = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            if entries.first(where: { $0.id == id })?.coverFile != nil || written.map({ $0 >= asked.addingTimeInterval(-1) }) == true { return nil }
        }
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
              (try? jpeg.write(to: file, options: .atomic)) != nil else { return nil }
        return name
    }
    /// (hunt-library-save) The last step of a store's finished download. `entry` was copied from `stored` before the program was
    /// read and the cover fetched (up to a minute), and saving that copy took back every setting changed meanwhile, or put back a
    /// game uninstalled meanwhile. Only what the download changed goes onto the entry as it is now.
    @MainActor
    func saveDownloaded(_ entry: LibraryEntry, copied stored: LibraryEntry?, same: (LibraryEntry) -> Bool, installed: Bool) {
        var entry = entry
        entry.metadataChecked = nil
        guard LibrarySaveFresh.on else { save(entry); return }
        guard installed else {
            LogStore.shared.log("[library] \(entry.title): uninstalled while its entry was being made; not added again"); return
        }
        guard var now = entries.first(where: { $0.id == (stored ?? entry).id }) ?? entries.first(where: same) else {
            if stored == nil { save(entry) }   // else: taken out of the library meanwhile
            return
        }
        // Its page made the entry meanwhile: the same comparison, against an entry nothing was set on.
        let before = stored ?? LibraryEntry(title: now.title, relativePath: now.relativePath, bits: 0)
        func take<T: Equatable>(_ field: WritableKeyPath<LibraryEntry, T>, always: Bool = false) {
            if entry[keyPath: field] != before[keyPath: field], always || now[keyPath: field] == before[keyPath: field] {
                now[keyPath: field] = entry[keyPath: field]
            }
        }
        // The files' own facts, then what a player can set too: a change made meanwhile stays.
        take(\.relativePath, always: true); take(\.folderBytes, always: true); take(\.bits, always: true); take(\.graphicsAPI, always: true)
        take(\.arguments); take(\.workingDirectory); take(\.launchMode); take(\.startServices); take(\.coverFile)
        // Read again at the next look. (Without its date, save() would take the old files' size and graphics API for the newer ones.)
        now.metadataRevision = nil
        save(now)
    }
    /// A GOG download finished (GOGLibrary): the game gets its library entry, or an
    /// existing one follows the new build's program and keeps its title, artwork and
    /// settings. Arguments and working folder follow GOG's play task unless the player
    /// changed them. A new entry gets GOG's cover art as its cover image.
    @MainActor
    func upsertGOG(_ game: GOGInstalledGame, previous: GOGInstalledGame?, cover: URL?) async {
        guard !readOnly else { return }
        let existing = entries.first { $0.gogProductID == game.productID }
        var entry = existing ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.gogProductID = game.productID
        let before = entry.windowsPath
        entry.relativePath = game.programPath
        LibraryPrefs.follow(from: before, to: entry.windowsPath)
        entry.folderBytes = game.installBytes
        if existing == nil || entry.arguments == (previous?.arguments ?? "") { entry.arguments = game.arguments }
        if existing == nil || entry.workingDirectory == previous?.workingWindowsPath { entry.workingDirectory = game.workingWindowsPath }
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        let asked = Date()   // (store-cover-kept)
        if entry.coverFile == nil, let cover, let jpeg = await Self.storeCover(cover) {
            if let name = placeStoreCover(jpeg, for: entry.id, asked: asked) { entry.coverFile = name }
        }
        saveDownloaded(entry, copied: existing, same: { $0.gogProductID == game.productID },
                       installed: GOGLibrary.shared.installed[game.productID] != nil)
    }
    /// A GOG game was uninstalled: its entry goes with its files.
    func removeGOG(productID: String) {
        guard entries.contains(where: { $0.gogProductID == productID }) else { return }
        persist(entries.filter { $0.gogProductID != productID })
    }
    /// An itch.io download finished (ItchLibrary): the game gets its library entry, or an
    /// existing one follows the new program and keeps its title, artwork and settings.
    /// A new entry gets itch.io's cover art as its cover image. While its program is an
    /// installer (ItchSetup), the entry starts in the Wine desktop with Windows services
    /// first; once the installer has installed the game, it starts directly again.
    @MainActor
    func upsertItch(_ game: ItchInstalledGame, cover: URL?, setupFinished: Bool = false) async {
        guard !readOnly else { return }
        let existing = entries.first { $0.itchGameID == game.gameID }
        var entry = existing ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.itchGameID = game.gameID
        let before = entry.windowsPath
        entry.relativePath = game.programPath
        if game.setup == nil, !setupFinished { LibraryPrefs.follow(from: before, to: entry.windowsPath) }   // not to or from an installer's path
        if game.setup != nil {
            entry.launchMode = "desktop"; entry.startServices = true
        } else if setupFinished {
            entry.launchMode = nil; entry.startServices = nil
        }
        entry.folderBytes = game.installBytes
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        let asked = Date()   // (store-cover-kept)
        if entry.coverFile == nil, let cover, let jpeg = await Self.storeCover(cover) {
            if let name = placeStoreCover(jpeg, for: entry.id, asked: asked) { entry.coverFile = name }
        }
        saveDownloaded(entry, copied: existing, same: { $0.itchGameID == game.gameID },
                       installed: ItchLibrary.shared.installed[game.gameID] != nil)
    }
    /// An itch.io game was uninstalled: its entry goes with its files.
    func removeItch(gameID: Int) {
        guard entries.contains(where: { $0.itchGameID == gameID }) else { return }
        persist(entries.filter { $0.itchGameID != gameID })
    }
    /// A Game Jolt download finished (GameJoltLibrary): the game gets a library entry (it is
    /// listed under Other games), found again by its program. A new entry gets the game's cover.
    @MainActor
    func upsertGameJolt(title: String, programPath: String, previous: String? = nil, installBytes: Int64, cover: URL?) async {
        guard !readOnly else { return }
        // An update often has another program path (the version in a folder's name): the game's own entry follows it.
        let existing = entries.first { $0.relativePath == programPath } ?? previous.flatMap { old in entries.first { $0.relativePath == old } }
        var entry = existing ?? LibraryEntry(title: title, relativePath: programPath, bits: 0)
        let before = entry.windowsPath
        entry.relativePath = programPath
        LibraryPrefs.follow(from: before, to: entry.windowsPath)
        entry.folderBytes = installBytes
        let program = Self.drive.appendingPathComponent(programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        let asked = Date()   // (store-cover-kept)
        if entry.coverFile == nil, let cover, let jpeg = await Self.storeCover(cover) {
            if let name = placeStoreCover(jpeg, for: entry.id, asked: asked) { entry.coverFile = name }
        }
        saveDownloaded(entry, copied: existing, same: { $0.relativePath == programPath },
                       installed: GameJoltLibrary.shared.installed.values.contains { $0.programPath == programPath })
    }
    /// A Game Jolt game was uninstalled: its entry goes with its files.
    func removeGameJolt(programPath: String) {
        guard entries.contains(where: { $0.relativePath == programPath }) else { return }
        persist(entries.filter { $0.relativePath != programPath })
    }
    /// An EA download finished (EALibrary): the game gets its library entry, or an
    /// existing one follows the new build's program and keeps its title, artwork and
    /// settings. Arguments follow the build's manifest unless the player changed them.
    /// A new entry gets EA's cover art as its cover image.
    @MainActor
    func upsertEA(_ game: EAInstalledGame, previous: EAInstalledGame?, cover: URL?) async {
        guard !readOnly else { return }
        let existing = entries.first { $0.eaOfferID == game.offerID }
        var entry = existing ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.eaOfferID = game.offerID
        let before = entry.windowsPath
        entry.relativePath = game.programPath
        LibraryPrefs.follow(from: before, to: entry.windowsPath)
        entry.folderBytes = game.installBytes
        if existing == nil || entry.arguments == (previous?.arguments ?? "") { entry.arguments = game.arguments }
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        let asked = Date()   // (store-cover-kept)
        if entry.coverFile == nil, let cover, let jpeg = await Self.storeCover(cover) {
            if let name = placeStoreCover(jpeg, for: entry.id, asked: asked) { entry.coverFile = name }
        }
        saveDownloaded(entry, copied: existing, same: { $0.eaOfferID == game.offerID },
                       installed: EALibrary.shared.installed[game.offerID] != nil)
    }
    /// An EA game was uninstalled: its entry goes with its files.
    func removeEA(offerID: String) {
        guard entries.contains(where: { $0.eaOfferID == offerID }) else { return }
        persist(entries.filter { $0.eaOfferID != offerID })
    }
    /// An Amazon download finished (AmazonLibrary): the game gets its library entry, or an
    /// existing one follows the new build's program and keeps its title, artwork and
    /// settings. Arguments and working folder follow the game's fuel.json unless the player
    /// changed them. A new entry gets Amazon's cover art as its cover image.
    @MainActor
    func upsertAmazon(_ game: AmazonInstalledGame, previous: AmazonInstalledGame?, cover: URL?) async {
        guard !readOnly else { return }
        let existing = entries.first { $0.amazonProductID == game.productID }
        var entry = existing ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.amazonProductID = game.productID
        let before = entry.windowsPath
        entry.relativePath = game.programPath
        LibraryPrefs.follow(from: before, to: entry.windowsPath)
        entry.folderBytes = game.installBytes
        if existing == nil || entry.arguments == (previous?.arguments ?? "") { entry.arguments = game.arguments }
        if existing == nil || entry.workingDirectory == previous?.workingWindowsPath { entry.workingDirectory = game.workingWindowsPath }
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        let asked = Date()   // (store-cover-kept)
        if entry.coverFile == nil, let cover, let jpeg = await Self.storeCover(cover) {
            if let name = placeStoreCover(jpeg, for: entry.id, asked: asked) { entry.coverFile = name }
        }
        saveDownloaded(entry, copied: existing, same: { $0.amazonProductID == game.productID },
                       installed: AmazonLibrary.shared.installed[game.productID] != nil)
    }
    /// The library starts a program in this drive folder (an Amazon game added by hand): its files stay.
    func hasProgram(under folder: String) -> Bool {
        entries.contains { $0.relativePath.lowercased().hasPrefix(folder.lowercased() + "/") }
    }
    /// An Amazon game was uninstalled: its entry goes with its files.
    func removeAmazon(productID: String) {
        guard entries.contains(where: { $0.amazonProductID == productID }) else { return }
        persist(entries.filter { $0.amazonProductID != productID })
    }
    /// An Epic download finished (EpicLibrary): the game gets its library entry, or an
    /// existing one follows the new build's program and keeps its title, artwork and
    /// settings. A new entry gets Epic's cover art as its cover image.
    @MainActor
    func upsertEpic(_ game: EpicInstalledGame, cover: URL?) async {
        guard !readOnly else { return }
        let existing = entries.first { $0.epicAppName == game.appName }
        var entry = existing ?? LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.epicAppName = game.appName
        let before = entry.windowsPath
        entry.relativePath = game.programPath
        LibraryPrefs.follow(from: before, to: entry.windowsPath)
        entry.folderBytes = game.installBytes
        let program = Self.drive.appendingPathComponent(game.programPath)
        if let inspected = await Task.detached(priority: .utility, operation: { try? LibraryModel.inspect(program) }).value {
            entry.bits = inspected.bits
            entry.graphicsAPI = inspected.graphicsAPI ?? entry.graphicsAPI
        }
        let asked = Date()   // (store-cover-kept)
        if entry.coverFile == nil, let cover, let jpeg = await Self.epicCover(cover) {
            if let name = placeStoreCover(jpeg, for: entry.id, asked: asked) { entry.coverFile = name }
        }
        saveDownloaded(entry, copied: existing, same: { $0.epicAppName == game.appName },
                       installed: EpicLibrary.shared.installed[game.appName] != nil)
    }
    /// Epic's cover art as a JPEG of at most 1200 pixels, or nil.
    private static func epicCover(_ url: URL) async -> Data? {
        guard url.scheme == "https", let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 20_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                             kCGImageSourceThumbnailMaxPixelSize: 1200,
                                                                             kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85)
    }
    /// An Epic game was uninstalled: its entry goes with its files.
    func removeEpic(appName: String) {
        guard entries.contains(where: { $0.epicAppName == appName }) else { return }
        persist(entries.filter { $0.epicAppName != appName })
    }
    /// Publishes `next` and writes it. The write (encoding the whole library and replacing the file) happens off the
    /// main thread, newest snapshot wins; `wait` writes before returning and reports whether it worked (start-up).
    @discardableResult
    private func persist(_ next: [LibraryEntry], wait: Bool = false, metadata: Set<UUID>? = nil) -> Bool {
        guard !readOnly else { return false }
        // The background writer and the change log belong to the new grid; with it off, the library is written as it always was.
        if !LibraryGridArm.enabled {
            LibraryFileWriter.drain()   // a snapshot queued while the setting was on lands before this one
            do {
                try LibraryFileWriter.encode(next, to: file)
                entries = next
                return true
            } catch { self.error = "Could not save the library: " + error.localizedDescription; return false }
        }
        if wait {
            do { try LibraryFileWriter.shared.writeNow(next, to: file) } catch {
                self.error = "Could not save the library: " + error.localizedDescription; return false
            }
            record(metadata == nil ? .edit : .metadata, metadata ?? [])
            entries = next
            return true
        }
        record(metadata == nil ? .edit : .metadata, metadata ?? [])
        entries = next
        LibraryFileWriter.shared.write(next, to: file) { [weak self] error in
            self?.error = "Could not save the library: " + error.localizedDescription
        }
        return true
    }

    /// Install size and graphics API, at most once a day per entry.
    @MainActor
    func refreshMetadata(_ id: UUID) async {
        let revision = 12
        guard !metadataInFlight.contains(id), !metadataPending.contains(id), let entry = entries.first(where: { $0.id == id }), entry.desktop != true,
              entry.metadataRevision != revision || Date().timeIntervalSince(entry.metadataChecked ?? .distantPast) > 86400,
              let url = try? Self.executable(entry.relativePath) else { return }
        metadataInFlight.insert(id)
        defer { metadataInFlight.remove(id) }
        let result = await LibraryMetadataScanner.shared.scan(url, drive: Self.drive)
        guard !Task.isCancelled, var updated = entries.first(where: { $0.id == id }) else { return }
        updated.folderBytes = result.bytes
        if let api = result.api { updated.graphicsAPI = api }
        updated.metadataChecked = Date(); updated.metadataRevision = revision
        if LibraryGridArm.enabled {
            let facts = updated
            metadataPending.insert(id)
            // Only the facts read are applied, onto the entry as it is when the grid is still: its settings may have changed meanwhile.
            DeferredMainWork.shared.whenScrollIdle("metadata.\(id)") { [weak self] in
                self?.metadataPending.remove(id)
                guard let self, var current = self.entries.first(where: { $0.id == id }) else { return }
                current.folderBytes = facts.folderBytes; current.graphicsAPI = facts.graphicsAPI
                current.metadataChecked = facts.metadataChecked; current.metadataRevision = facts.metadataRevision
                self.save(current, metadata: true)
            }
        } else { save(updated) }
        fputs("[library-metadata] install scan api=\(updated.graphicsAPI ?? "unknown") bytes=\(result.bytes ?? -1)\n", stderr)
    }

    /// An installed Steam game's library pills (SteamGames.swift): 32-bit or 64-bit and
    /// the graphics API of the program "Start with: The game" would start
    /// (SteamDirectStart.program), and the install size from Steam's install record.
    /// Read off the main thread once per install folder, build and picked program
    /// (again when Steam's launch configuration arrives, or after a day while no
    /// program is known) and kept on the game's entry.
    @MainActor
    func refreshSteamMetadata(_ game: DockGame, title: String) async {
        let revision = 1
        guard !readOnly, game.installed, !steamMetadataInFlight.contains(game.id) else { return }
        steamMetadataInFlight.insert(game.id)
        defer { steamMetadataInFlight.remove(game.id) }
        let drive = Self.drive
        let folder = game.library + "/common/" + game.installDir
        let root = drive.appendingPathComponent(folder, isDirectory: true)
        let steamApps = drive.appendingPathComponent(game.library, isDirectory: true)
        let record = await Task.detached(priority: .utility) {
            (build: SteamInstallFiles.buildID(appID: game.id, steamApps: steamApps),
             size: SteamInstallFiles.sizeOnDisk(appID: game.id, steamApps: steamApps))
        }.value
        let stored = steamMetadataWaiting[game.id] ?? entries.first { $0.steamAppID == game.id }
        let picked = stored?.steamProgramSource == "choice" ? stored?.steamProgram : nil
        let known = SteamOwnedLibrary.shared.game(game.id)?.launches != nil
        let install = "\(folder)#\(record.build ?? 0)#\(picked ?? "")#\(known ? 1 : 0)"
        if let stored, stored.steamMetadataInstall == install, stored.metadataRevision == revision,
           stored.bits != 0 || Date().timeIntervalSince(stored.metadataChecked ?? .distantPast) < 86400 { return }
        // Steam's launch configuration is asked for only when no picked program is installed.
        let kept = await Task.detached(priority: .utility) { picked.flatMap { SteamDirectStart.onDisk($0, in: root, directory: false) } }.value
        let options = kept == nil ? await SteamOwnedLibrary.shared.launchOptions(appID: game.id) : nil
        let program = await Task.detached(priority: .utility) { () -> (url: URL, bits: Int, api: String?)? in
            guard let path = SteamDirectStart.program(picked: kept, options: options, installFolder: root),
                  let inspected = try? LibraryModel.inspect(root.appendingPathComponent(path)) else { return nil }
            return (root.appendingPathComponent(path), inspected.bits, inspected.graphicsAPI)
        }.value
        var api = program?.api
        if let program, let scanned = await LibraryMetadataScanner.shared.scan(program.url, drive: drive, countBytes: false).api { api = scanned }
        guard !Task.isCancelled else { return }
        var updated = steamMetadataWaiting[game.id] ?? entries.first { $0.steamAppID == game.id } ?? LibraryEntry(title: title, relativePath: folder, bits: 0)
        updated.steamAppID = game.id
        updated.relativePath = folder
        updated.bits = program?.bits ?? 0
        updated.graphicsAPI = api
        updated.folderBytes = record.size ?? updated.folderBytes
        updated.steamMetadataInstall = install
        updated.metadataChecked = Date(); updated.metadataRevision = revision
        landSteamMetadata(updated)
        LogStore.shared.log("[steam-games] metadata app=\(game.id) bits=\(updated.bits) api=\(api ?? "unknown")")
    }

    /// Steam metadata results not applied yet, by App ID. A result waits for a short beat (so a launch's results land as one update)
    /// and for the grid to stop scrolling (DeferredMainWork.whenScrollIdle), because applying one republishes the library and
    /// rebuilds the page. Each is the full entry the refresh computed, so a later refresh of the same game reads it as the stored one.
    private var steamMetadataWaiting: [Int: LibraryEntry] = [:]
    private var steamMetadataFlushScheduled = false

    private func landSteamMetadata(_ updated: LibraryEntry) {
        guard LibraryGridArm.enabled, let id = updated.steamAppID else { save(updated); return }
        steamMetadataWaiting[id] = updated
        guard !steamMetadataFlushScheduled else { return }
        steamMetadataFlushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            DeferredMainWork.shared.whenScrollIdle("steam-metadata") { self?.applySteamMetadata() }
        }
    }

    /// Every waiting result, applied as ONE update and one write. Only the metadata fields are taken, onto the
    /// entry as it is now: the game's settings may have changed in the details page while the result waited.
    private func applySteamMetadata() {
        steamMetadataFlushScheduled = false
        let waiting = steamMetadataWaiting; steamMetadataWaiting = [:]
        guard !waiting.isEmpty else { return }
        guard !readOnly else { return }
        var next = entries
        var changed = Set<UUID>()
        for (id, result) in waiting {
            // save() prepares Madeira's recommended settings (madeira-bcd) for a game seen for the first time and
            // for an existing entry; this path writes the library directly, so it asks for them too.
            guard let i = next.firstIndex(where: { $0.steamAppID == id }) else {
                var fresh = result
                GameRecommendations.prepare(&fresh, new: true)
                next.append(fresh); changed.insert(fresh.id); continue
            }
            GameRecommendations.prepare(&next[i])
            if (next[i].metadataChecked ?? .distantPast) > (result.metadataChecked ?? .distantPast) { continue }
            next[i].relativePath = result.relativePath
            next[i].bits = result.bits; next[i].graphicsAPI = result.graphicsAPI; next[i].folderBytes = result.folderBytes
            next[i].steamMetadataInstall = result.steamMetadataInstall
            next[i].metadataChecked = result.metadataChecked; next[i].metadataRevision = result.metadataRevision
            changed.insert(next[i].id)
        }
        persist(next, metadata: changed)
    }

    /// What an entry can start: an executable, or (ml1163) a batch file run through cmd.exe.
    static let programExtensions: Set<String> = ["exe", "bat", "cmd"]
    /// The path relative to drive_c that reaches `url`, or nil when it is
    /// outside drive_c. Files on an external drive are reached through
    /// drive_c/External/<name> (ExternalDrives.swift).
    static func relativeToDrive(_ url: URL) -> String? {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if path.hasPrefix(drive.path + "/") { return String(path.dropFirst(drive.path.count + 1)) }
        for root in ExternalDrives.shared.roots {
            if path == root.path { return "External/" + root.name }
            if path.hasPrefix(root.path + "/") {
                return "External/" + root.name + "/" + path.dropFirst(root.path.count + 1)
            }
        }
        return nil
    }
    static func executable(_ relative: String) throws -> URL {
        let url = drive.appendingPathComponent(relative).resolvingSymlinksInPath().standardizedFileURL
        guard relativeToDrive(url) != nil, programExtensions.contains(url.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: url.path) else {
            // (play-drive-message) A game on a drive that did not open, or a program file that is
            // gone, got the words for a wrong file type. Say what is wrong.
            // env.MADEIRA_PLAY_DRIVE_MESSAGE = 0 keeps the old words for every case.
            if MadeiraConfig.flag("MADEIRA_PLAY_DRIVE_MESSAGE"),
               programExtensions.contains((relative as NSString).pathExtension.lowercased()) {
                if let name = ExternalDrives.driveName(library: relative), !ExternalDrives.isConnected(name) {
                    throw LibraryError.message(String(format: L("%@ isn't connected, or Madeira couldn't open it. Connect it, then close Madeira and open it again."), name))
                }
                if relativeToDrive(url) != nil {
                    throw LibraryError.message(String(format: L("%@ wasn't found. It may have been moved or deleted."), (relative as NSString).lastPathComponent))
                }
            }
            throw LibraryError.message(L("Choose an executable (.exe, .bat or .cmd) inside drive_c."))
        }
        return url
    }
    static func inspect(_ url: URL) throws -> LibraryEntry {
        guard let relative = relativeToDrive(url) else {
            throw LibraryError.message(L("The executable must be inside drive_c or an external drive."))
        }
        if ["bat", "cmd"].contains(url.pathExtension.lowercased()) {
            // ml1163: a batch file has no PE header. Like every entry it starts
            // directly by default, as upstream starts every game; the details page
            // warns that Wine then stops when cmd.exe, its first process, exits.
            return LibraryEntry(title: url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " "),
                                relativePath: relative, bits: 0)
        }
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        let dos = try h.read(upToCount: 64) ?? Data()
        guard dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else { throw LibraryError.message(L("This is not a Windows executable.")) }
        let offset = (0..<4).reduce(UInt64(0)) { $0 | (UInt64(dos[60 + $1]) << ($1 * 8)) }
        guard offset >= 64, offset < 16 * 1024 * 1024 else { throw LibraryError.message(L("Invalid executable header.")) }
        try h.seek(toOffset: offset)
        let pe = try h.read(upToCount: 6) ?? Data()
        guard pe.count == 6, Array(pe.prefix(4)) == [0x50, 0x45, 0, 0] else { throw LibraryError.message(L("Missing PE header.")) }
        let machine = Int(pe[4]) | Int(pe[5]) << 8
        // (arm64-library-entries) A native ARM64 Windows program (machine 0xaa64) is accepted: the launcher already
        // routes it to the aarch64-windows set from its PE header (WineProcessBridge.m). First use: the ARM64 Java
        // for Zomboid. env.MADEIRA_ALLOW_ARM64_ENTRIES = 0 refuses it again, as in 0.2.181.
        let arm64Entry = machine == 0xaa64 && MadeiraConfig.flag("MADEIRA_ALLOW_ARM64_ENTRIES")
        if arm64Entry { LogStore.shared.log("[library] ARM64 executable accepted: \(relative)") }
        guard machine == 0x14c || machine == 0x8664 || arm64Entry else { throw LibraryError.message(L("Only x86 and x64 executables are supported.")) }
        let name = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
        var entry = LibraryEntry(title: name, relativePath: relative, bits: machine == 0x14c ? 32 : 64)
        entry.graphicsAPI = graphicsImports(url)
        entry.coverFile = StoreArt.keptCover(entry)   // [store-art] a store's app added again: the picture chosen for it before
        return entry
    }

    // Read the PE import directory, rather than guessing from the executable's name.
    static func apiNames(_ imports: [String]) -> Set<String> {
        var levels = Set<String>()
        for name in imports {
            switch name {
            case "ddraw.dll": levels.insert("DirectDraw")
            case "d3d8.dll": levels.insert("D3D8")
            case "d3d9.dll": levels.insert("D3D9")
            case "d3d10.dll", "d3d10_1.dll": levels.insert("D3D10")
            case "d3d11.dll": levels.insert("D3D11")
            case "d3d12.dll": levels.insert("D3D12")
            case "opengl32.dll": levels.insert("OpenGL")
            case "vulkan-1.dll": levels.insert("Vulkan")
            default: break
            }
        }
        return levels
    }
    static func graphicsImports(_ url: URL) -> String? {
        let levels = apiNames(importNames(url))
        return levels.isEmpty ? nil : levels.sorted().joined(separator: " / ")
    }
    static func importNames(_ url: URL) -> [String] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        func read(_ offset: UInt64, _ count: Int) -> Data {
            do { try h.seek(toOffset: offset); return try h.read(upToCount: count) ?? Data() } catch { return Data() }
        }
        func u32(_ data: Data, _ offset: Int) -> UInt32 {
            guard offset >= 0, offset + 4 <= data.count else { return 0 }
            return (0..<4).reduce(0) { $0 | UInt32(data[offset + $1]) << ($1 * 8) }
        }
        let dos = read(0, 64); guard dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else { return [] }
        let base = UInt64(u32(dos, 60)); guard base < 16 * 1024 * 1024 else { return [] }
        let header = read(base, 264); guard header.count == 264, u32(header, 0) == 0x4550 else { return [] }
        let sections = Int(header[6]) | Int(header[7]) << 8
        let optSize = Int(header[20]) | Int(header[21]) << 8
        guard sections <= 96, optSize >= 120 else { return [] }
        let pe64 = header[24] == 0x0b && header[25] == 2
        guard header[24] == 0x0b, header[25] == 1 || pe64 else { return [] }
        let imports = u32(header, pe64 ? 144 : 128)
        let delayed = optSize >= (pe64 ? 224 : 208) ? u32(header, pe64 ? 240 : 224) : 0
        let table = read(base + 24 + UInt64(optSize), sections * 40)
        func fileOffset(_ rva: UInt32) -> UInt64? {
            guard table.count == sections * 40 else { return nil }
            for index in 0..<sections {
                let i = index * 40, va = u32(table, index * 40 + 12), size = u32(table, index * 40 + 16)
                if rva >= va, rva - va < size { return UInt64(u32(table, i + 20)) + UInt64(rva - va) }
            }
            return nil
        }
        var names: [String] = []
        for (rva, stride, nameField) in [(imports, 20, 12), (delayed, 32, 4)] {
            guard rva != 0, let start = fileOffset(rva) else { continue }
            for i in 0..<256 {
                let descriptor = read(start + UInt64(i * stride), stride)
                guard descriptor.count == stride else { break }
                var nameRVA = u32(descriptor, nameField); if nameRVA == 0 { break }
                if stride == 32 && u32(descriptor, 0) & 1 == 0 {
                    let imageBase = u32(header, 52)
                    guard !pe64, nameRVA >= imageBase else { continue }
                    nameRVA -= imageBase
                }
                guard let offset = fileOffset(nameRVA) else { continue }
                let data = read(offset, 128)
                let name = String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self).lowercased()
                names.append(name)
            }
        }
        return names
    }

    // MARK: session

    /// Wine sessions started in this app run. A second one cannot start in the
    /// same process: the wineserver's permanent objects from the first session
    /// are still there and init_registry aborts on "\Registry". Madeira asks for
    /// a restart instead. MADEIRA_ONE_SESSION_PER_RUN=0 lets the launch go ahead.
    static var sessionsThisRun = 0
    static let restartMessage = L("Restart Madeira to start another game: swipe Madeira away in the app switcher, then open it again.")
    @Published var restartNotice: String? { didSet { if restartNotice != nil { preparing = nil } } }
    /// A session of one-time installs (DockInstallers.installsOnly) has ended its batch and
    /// its registry is on disk (MadeiraDockModel.watchReport): the starting screen shows Close
    /// Madeira beside the live log, so the restart it asks for does not depend on the alert.
    @Published var installsRestartReady = false
    /// A Steam game started without Madeira Dock handed itself to Steam and quit
    /// (wine_handed_to_steam, WineProcessBridge.m): the alert says to start it through
    /// Madeira Dock, and offers to switch a Steam game's Start with back to it.
    struct SteamNeededHint: Identifiable, Equatable {
        let id: UUID          // the library entry
        let message: String
        let canSwitch: Bool   // a Steam game on "Start with: The game"
    }
    @Published var steamNeeded: SteamNeededHint? { didSet { if steamNeeded != nil { preparing = nil } } }
    /// The JIT pool ran out while the starting screen was up (JITPoolAuto): the start has
    /// failed, so the starting screen says so in plain words at once and offers Close
    /// Madeira, which keeps the game (NextLibraryGame) so the next app run starts it.
    @Published var poolRestartNote: String?
    /// The starting screen's heading for poolRestartNote when it is not "Not enough memory" (short-map-notice).
    var poolRestartHeadline: String?
    private var shortMapChecked = false
    private var poolRestartEntry: UUID?
    /// CS_DEBUGGED is set but no debugger is attached (JIT was enabled outside
    /// Madeira): the text of the alert that offers Madeira's own Enable JIT.
    @Published var jitNotice: String? { didSet { if jitNotice != nil { preparing = nil } } }
    /// Play is enabling JIT before starting this entry (ContentView.jitReadyForLaunch):
    /// its Play button reads Starting JIT, with a spinner, until JIT is on or fails.
    @Published var startingJIT: UUID?
    /// A Play still enabling JIT or getting its start ready: the starting screen is up
    /// for it before the session begins (LibraryHUD), so the press goes straight to it.
    @Published var preparing: LibraryEntry?
    private var preparingSince = Date()
    /// The starting screen is up: a session starting, or a Play getting ready.
    var startingScreen: Bool { launching || preparing != nil }
    var startingEntry: LibraryEntry? { launching ? activeEntry : preparing }
    /// (pad-rumble-ask) The Library is up: no game starting or running, and none of its own questions open.
    var quietForAsking: Bool {
        let idle = enabled && current == nil && !startingScreen && startingJIT == nil
        let asked = jitNotice != nil || restartNotice != nil || steamNeeded != nil || cloudNotice != nil
        return idle && !asked
    }
    /// When the starting screen went up, for its elapsed-time line.
    var startingSince: Date { launching ? launchStarted : preparingSince }
    /// The game whose Play was held by the one-session rule. The alert's Close Madeira
    /// keeps it (NextLibraryGame), and the next app run starts it by itself, so the
    /// player does not have to find it and press Play again after reopening Madeira.
    /// Set only by holdForRestart; the alert's Later clears it (Close Madeira exits).
    var restartEntry: UUID?
    /// (self-reopen) The alert offers Reopen Madeira: the held game starts without the player opening Madeira again.
    var restartReopens = false
    /// Play was held because a session already ran in this app run: the Restart Madeira
    /// alert, naming the game that starts by itself once Madeira is open again.
    @MainActor
    func holdForRestart(_ entry: LibraryEntry?) {
        restartReopens = entry != nil && MadeiraReopen.offered
        guard let entry else { restartNotice = Self.restartMessage; return }
        restartNotice = restartReopens
            ? String(format: L("Madeira starts one game each time it is opened. Tap Reopen Madeira: it closes, opens again, and %@ starts by itself."), entry.title)
            : MadeiraConfig.flag("MADEIRA_SWIPE_AWAY")
            ? String(format: L("Swipe Madeira away in the app switcher, then open it again. %@ starts by itself."), entry.title)
            : String(format: L("Madeira starts one game each time it is opened. Tap Close Madeira, then open Madeira again: %@ starts by itself."), entry.title)
        restartEntry = entry.id
    }
    /// (self-reopen) The alert's Reopen Madeira: the next app run starts the held game. When Madeira cannot open
    /// itself again, the alert comes back with what the player has to do.
    @MainActor
    func reopenForHeldGame() {
        guard let id = restartEntry else { return }
        restartNotice = nil
        MadeiraReopen.run(ready: {
            NextLibraryGame.set(id)
            LogStore.shared.log("[session-once] the next app run starts the held game")
        }, instead: { [self] in holdForRestart(entries.first { $0.id == id }) })
    }
    /// Games asked once in this app run ([fixed-base-check]): a second Play starts them anyway.
    private static var fixedBaseAsked: Set<UUID> = []
    /// [fixed-base-check] True when the start is held: a program of the game can load only at an address that is
    /// taken in this app run, and opening Madeira again can free it. The game then starts by itself in the next
    /// app run. At most once per game and app run, and 3 app runs in a row within 30 minutes; after that it starts as before.
    @MainActor
    func holdForFixedBase(_ entry: LibraryEntry, programs: [StikJITHelper.FixedBaseProgram], dock: Bool) -> Bool {
        guard MadeiraConfig.flag("MADEIRA_FIXED_BASE_CHECK") else { return false }   // default on; 0: off
        let key = "madeira.fixedBaseHolds"
        for program in programs {
            let range = String(format: "[0x%lx,0x%lx)", program.base, program.end)
            switch StikJITHelper.fixedBaseVerdict(program, dock: dock) {
            case .free:
                LogStore.shared.log("[fixed-base-check] \(program.exe) can load only at \(range): free in this app run")
            case .never(let at):
                LogStore.shared.log(String(format: "[fixed-base-check] %@ can load only at %@, which reaches the main thread's stack at 0x%lx: opening Madeira again does not help; starting anyway",
                                           program.exe, range, at), level: .error)
            case .reopen(let at):
                let now = Date().timeIntervalSince1970
                let saved = UserDefaults.standard.dictionary(forKey: key)
                let recent = saved?["id"] as? String == entry.id.uuidString && now - (saved?["at"] as? Double ?? 0) < 30 * 60
                let held = recent ? (saved?["n"] as? Int ?? 0) : 0
                let what = String(format: "[fixed-base-check] %@ can load only at %@, taken at 0x%lx in this app run", program.exe, range, at)
                guard !Self.fixedBaseAsked.contains(entry.id), held < 3 else {
                    LogStore.shared.log("\(what); starting anyway (held \(held) time(s) already)", level: .error)
                    _ = NextLibraryGame.take()   // it starts now, not by itself next time
                    return false
                }
                Self.fixedBaseAsked.insert(entry.id)
                UserDefaults.standard.set(["id": entry.id.uuidString, "n": held + 1, "at": now], forKey: key)
                LogStore.shared.log("\(what); start held, Madeira has to be opened again (env.MADEIRA_FIXED_BASE_CHECK = 1 in madeira.cfg turns this on, 0 off)", level: .error)
                holdForRestart(entry)
                if !restartReopens { restartNotice = String(format: MadeiraConfig.flag("MADEIRA_SWIPE_AWAY")
                    ? L("%@ needs a place in memory that is taken this time. Swipe Madeira away in the app switcher, then open it again: that usually frees it, and %@ starts by itself.")
                    : L("%@ needs a place in memory that is taken this time. Tap Close Madeira, then open it again: that usually frees it, and %@ starts by itself."), entry.title, entry.title) }
                return true
            }
        }
        return false
    }
    func prepare(_ entry: LibraryEntry) {
        guard MadeiraConfig.flag("MADEIRA_LAUNCH_EARLY"), current == nil else { return }   // 0: Play keeps the Game details page up until the session begins
        let since = Date()
        preparingSince = since; preparing = entry
        // The starting screen draws in the controls window (LibraryHUD), which otherwise
        // only comes up with the session's game view.
        TouchControlsHost.attach()
        let id = entry.id
        // A start that neither begins nor reports an error lets the screen go.
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
            // (hunt-game-start) Not the screen of a later start of the same game. Off: env.MADEIRA_HUNT_GAME_START = 0.
            if let self, self.preparing?.id == id, self.current == nil, self.preparingSince == since || !MadeiraConfig.flag("MADEIRA_HUNT_GAME_START") { self.preparing = nil }
        }
    }
    /// A Steam game's saves may not be the latest (SteamOwnedLibrary.cloudHold):
    /// the alert Play shows before starting it.
    struct CloudNotice: Equatable {
        enum Kind { case syncing, unchecked, conflict }
        var appID: Int
        var kind: Kind
        var title: String
        var message: String
    }
    @Published var cloudNotice: CloudNotice? { didSet { if cloudNotice != nil { preparing = nil } } }
    /// Starts the game the notice is about again.
    var cloudRetry: (() -> Void)?
    /// The game (App ID) allowed to start once without the check ("Launch anyway").
    var cloudBypass: Int?
    /// The entry whose details page the library should open (the notice's "Choose").
    @Published var showDetail: UUID?

    /// `remember: false` runs a session that is not a library entry (a Madeira
    /// Dock start): it is neither added to the library nor stamped as played.
    /// `dock`: the game a Madeira Dock start launches (DockStartScreen).
    func begin(_ entry: LibraryEntry, remember: Bool = true, dock: DockGame? = nil) {
        setPaused(false)   // (pause-game)
        wine_exit_status_reset(); RespawnGuard.reset()
        LogTrail.began(entry, dock: dock != nil)
        JITPoolMeter.reset(); smallPoolNoted = false; noInputHinted = false; poolAutoChecked = false; poolAutoTitle = nil; poolRestartNote = nil; poolRestartHeadline = nil; shortMapChecked = false; poolRestartEntry = nil
        quitRequested = false
 quitRequestedAt = nil; forceCloseOffered = false; dockGameEnded = false; dockGameEndedAt = nil; installsRestartReady = false
 dockGraceLogged = false; dockEndedWhileStarting = false; dockShownFrames = madeira_shown_frame_count(); dockShownMovedAt = .distantPast   // [dock-game-alive-grace] per session
        LibraryController.shared.configure(enabled: enabled, ownsInput: false)
        SharedHolds.reset()   // (hunt2-shared-holds)
        Self.sessionsThisRun += 1
        launchPresent = madeira_frame_count(); launchStarted = Date(); launchSlow = false; launchLogs = entry.liveLogs
        launchSurface = winios_surface_present_count()
        MetalBackedView.presentCountAtLaunch = launchPresent; laidOutAfterFirstPresent = false
        preparing = nil; launching = true; overlayFields = entry.overlayFields ?? ["FPS", "Frame time", "RAM", "Battery"]
        displayMode = entry.displayMode
        MainActor.assumeIsolated { InteractionFrameRate.shared.end() }   // a game owns the panel's rate (ProMotionIntent)
        // (library-home) The covers and wide art leave memory as the game starts; they stay on disk.
        if LibraryGridArm.enabled || LibraryHome.on { NotificationCenter.default.post(name: LibraryGridArm.releaseMemory, object: nil) }
        MainActor.assumeIsolated { MetalBackedView.cancelTouchMouseGestures() }
        activeEntry = entry; current = entry.id; menu = false; performance = entry.performance; liveLogs = entry.liveLogs
        touchMouseEnabled = entry.touchMouseEnabled
        if DirectXPill.enabled || steamMissHints { dxLogStart = DirectXPill.logSize() }   // (dx-pill) this run's lines start here
        MainActor.assumeIsolated { GameOrientation.gameStarted(perGame: entry.landscape) }   // (landscape-on-start)
        LogStore.shared.setDisplayActive(entry.liveLogs)
        fpsMode = entry.fpsMode; sessionMessage = "Starting…"
        opacity = min(max(entry.controlOpacity ?? 0.7, 0.15), 1)
        let controls = TouchControlsModel.shared
        savedControls = controls.controls; savedVisible = controls.visible; savedSize = controls.sizeScale
        savedSlide = controls.slideBetweenButtons
        savedLayout = controls.layoutID
        let zones = GestureZonesModel.shared
        savedZones = zones.zones
        TouchControlsModel.holdsGameLayout = MadeiraConfig.flag("MADEIRA_SHARED_LAYOUT_KEEP")   // (shared-layout-keep) from here to finish()
        if ControlPresetsModel.managerEnabled, let id = entry.controlLayout, !ControlPresetStore.isBuiltIn(id),
           let layout = ControlPresetsModel.shared.store.preset(id) {
            // (layout-manager) A game on a custom layout starts with the layout as it is now, so an
            // edit made in another game or on the Touch Layouts page reaches this one too.
            controls.controls = ControlPresetStore.layout(of: layout, screen: ControlPresetsModel.currentScreen())
            zones.selected = nil
            zones.zones = ControlPresetStore.zones(of: layout)
            controls.layoutID = layout.id
            fputs("[controls-layout] game follows custom layout controls=\(controls.controls.count)\n", stderr)
        } else if let profile = entry.controls {
            controls.controls = profile
            // A game saved before zones existed takes its layout's zones, if any.
            zones.selected = nil
            zones.zones = entry.zones
                ?? ControlPresetsModel.shared.store.preset(entry.controlLayout ?? "").map(ControlPresetStore.zones(of:))
                ?? []
            // The game's controls come with the layout they were loaded from (if that
            // layout still exists), so a later edit is not written to another game's.
            if ControlPresetsModel.enabled {
                controls.layoutID = ControlPresetsModel.shared.store.resolvedID(entry.controlLayout)
            }
        }
        controls.visible = entry.touchControls
        controls.sizeScale = min(max(entry.controlSize ?? 1, 0.5), 2)
        controls.slideBetweenButtons = entry.slideBetweenButtons
        controllerBinds = GamepadInput.keyboardMouseAvailable ? (entry.controllerBinds ?? [:]) : [:]
        padMouseVertical = GamepadInput.keyboardMouseAvailable ? (entry.padMouseVertical ?? 1) : 1
        controllerMode = GamepadInput.keyboardMouseAvailable ? entry.controllerMode : nil
        applyControllerMode()
        padAssist = entry.padAssist
        GamepadInput.shared.setPadAssist(padAssist)
        MetalHostView.shared.isHidden = false
        if entry.runsOnWineLinux || OutsideEngineSession.shared.running { ProMotionIntent.shared.setActive(true) }   // (engine-switch)
        else { ProMotionIntent.apply(mode: entry.effectiveFPSMode); ThermalPacing.shared.begin() }
        SessionSummary.shared.begin(title: entry.title)   // (session-summary) one line on how the session ran
        if remember { var played = entry; played.lastPlayed = Date(); save(played) }
        // In the log, so a Library that shows another game first can be traced (the maintainer, Nov 10).
        if remember {
            let stored = entries.first { $0.id == entry.id || (entry.steamAppID != nil && $0.steamAppID == entry.steamAppID) }?.lastPlayed
            LogStore.shared.log("[library] played: \(entry.title) stamped; stored=\(stored?.ISO8601Format() ?? "none")")
        } else {
            LogStore.shared.log("[library] played: \(entry.title) is a session without a library entry; no last-played time")
        }
        launchDismissLogged = false
        DockStartScreen.shared.begin(dock, at: launchStarted)
        sawProcess = false
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
    }
    private func poll() {
        // (engine-switch) a game on a registered engine: its own first-frame call ends the starting screen.
        if OutsideEngineSession.shared.running {
            if launching && OutsideEngineSession.shared.firstFrame {
                showGameView(reason: "engine-first-frame")
                sessionMessage = ""
            }
            else if launching && Date().timeIntervalSince(launchStarted) > 30 { launchSlow = true }
            return
        }
        if activeEntry?.runsOnWineLinux == true {
            let linux = ObeliskLinuxSession.shared
            if launching && linux.gameReady {
                linux.confirmFirstFrame()
                showGameView(reason: "linux-confirmed-present")
                sessionMessage = ""
            }
            else if launching && Date().timeIntervalSince(launchStarted) > 30 { launchSlow = true }
            return
        }
        let dockStart = DockStartScreen.shared
        if dockStart.active {
            // A Dock start: the desktop's own frames (explorer, the host's console window)
            // do not end this starting screen; the game's window does (DockStartScreen).
            dockStart.poll(self, rendered: madeira_frame_count() >= launchPresent + 3)
        }
        if dockStart.holding {
            if launching && !launchSlow && Date().timeIntervalSince(launchStarted) > 30 { launchSlow = true }
        } else if launching {
            if madeira_frame_count() >= launchPresent + 3 {
                showGameView(reason: "present")
            } else if winios_surface_present_count() > launchSurface {
                showGameView(reason: "surface")
            } else if Date().timeIntervalSince(launchStarted) > 30 { launchSlow = true }
        }
        // iPadOS gave the JIT pool less room than asked at launch. Without pool-split that is
        // nearly every start (896 MB asked, 560-630 MB given, the main thread's stack splits the
        // band), and most games never need more, so the banner only alarmed players. Off by
        // default: a start that really runs out says "Not enough memory" (poolRestartNote).
        // env.MADEIRA_JIT_SMALL_NOTICE = 1 brings the banner back.
        if !smallPoolNoted, !launching, current != nil, JITPoolMeter.current.shrunk,
           MadeiraConfig.flag("MADEIRA_JIT_SMALL_NOTICE", fallback: false) {
            smallPoolNoted = true
            let words = "JIT memory is small this time (\(JITPoolMeter.current.sizeMB.map { "\($0) MB" } ?? "smaller than usual")). " +
                "Big games may stop loading; closing and reopening Madeira can give more."
            sessionMessage = words
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                if self?.sessionMessage == words { self?.sessionMessage = "" }
            }
        }
        // no-input-hint: the game has drawn for 45 s, nothing is there to play it with and the screen was never touched:
        // say once where the touch controls are. Off: env.MADEIRA_NO_INPUT_HINT = 0. The idea is from BCD
        // (thebcd69/bcd-games); written for Madeira 2026-12-24.
        if !noInputHinted, !launching, !menu, current != nil, sessionMessage.isEmpty, activeEntry?.desktop != true,
           Date().timeIntervalSince(launchStarted) > 45, madeira_frame_count() > launchPresent + 60 {
            if GCController.controllers().isEmpty, GCKeyboard.coalesced == nil, GCMouse.current == nil,
               !TouchControlsModel.shared.visible, MetalBackedView.lastTouchDown < launchStarted,
               MadeiraConfig.flag("MADEIRA_NO_INPUT_HINT") {
                let words = L("No controller is connected. Open the menu and turn on Touch controls.")
                sessionMessage = words
                LogStore.shared.log("[no-input-hint] shown: no controller, keyboard, mouse or touch controls, and no touch yet")
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                    if self?.sessionMessage == words { self?.sessionMessage = "" }
                }
            }
            noInputHinted = true
        }
        // The JIT pool ran out: a library game gets the bigger-pool lines for its next start.
        if !poolAutoChecked, JITPoolMeter.current.exhausted > 0 {
            poolAutoChecked = true
            if let entry = activeEntry, entry.desktop != true, entries.contains(where: { $0.id == entry.id }) {
                let added = JITPoolAuto.apply(windowsPath: entry.windowsPath, title: entry.title, program: entry.jitPoolAutoProgram)
                if added { AutoTune.startTrial(rule: "jit-pool-auto", windowsPath: entry.windowsPath, title: entry.title) }   // (auto-fix)
                // Still on the starting screen: the game's program or a DLL found no room, so
                // the start has failed. Say so now with Close Madeira, instead of a screen that
                // waits on (Steam's code 45 comes ~10 s later) and an alert only after the session.
                if startingScreen, MadeiraConfig.flag("MADEIRA_JIT_POOL_NOTICE_NOW") {
                    poolRestartEntry = entry.id
                    poolRestartNote = JITPoolAuto.startMessage(entry.title, added: added)
                    LogStore.shared.log("[jit-pool-auto] \(entry.title): the starting screen says so now and offers Close Madeira (\(added ? "lines added" : "no lines added"))")
                } else if added { poolAutoTitle = entry.title }
            }
        }
        // short-map-notice: iOS gave this run a shorter address map than the usual 512 GB (454 GB on an
        // iPhone19,4 in Nov 2026) and the start has failed. Big games (Slay the Spire 2, Tetris Effect,
        // Mina the Hollower) failed on every launch in that state and ran when it was 512 GB again.
        // Say so with Close Madeira, instead of a bare Dock code. env.MADEIRA_SHORT_MAP_NOTICE = 0 turns it off.
        if !shortMapChecked, startingScreen, poolRestartNote == nil, DockStartScreen.shared.failure != nil,
           MadeiraConfig.flag("MADEIRA_SHORT_MAP_NOTICE", fallback: true), let gb = ShortMap.gigabytes,
           let entry = activeEntry, entry.desktop != true, entries.contains(where: { $0.id == entry.id }) {
            shortMapChecked = true
            poolRestartEntry = entry.id
            poolRestartHeadline = ShortMap.headline
            poolRestartNote = ShortMap.message(entry.title, gigabytes: gb)
            LogStore.shared.log("[short-map] \(entry.title): the start failed on a \(gb) GB address map; the starting screen says so and offers Close Madeira")
        }
        if wine_process_is_running() != 0 {
            sawProcess = true
            if sessionMessage == "Starting…" { sessionMessage = "" }
        } else if sawProcess && wineserver_is_running() == 0 { finish() }
        if current != nil, !forceCloseOffered, let asked = quitRequestedAt,
           Date().timeIntervalSince(asked) > Self.forceCloseAfter {
            forceCloseOffered = true
            sessionMessage = L("The game did not close. Open the menu to force-close Madeira.")
            fputs("[frontend] still running \(Int(Self.forceCloseAfter)) s after the close request; force close offered\n", stderr)
        }
        // [dock-game-alive-grace] A launcher game (Cyberpunk 2077's redprelauncher.exe) can leave Steam's game list
        // before its real exe registers; the host then reports result 0 while the game still runs and draws.
        // Keep the session while the game window presented a frame in the last 10 s. Off: env.MADEIRA_DOCK_GAME_ALIVE_GRACE = 0.
        let shown = madeira_shown_frame_count()
        if shown != dockShownFrames || paused { dockShownFrames = shown; dockShownMovedAt = Date() }
        // v2: both logged failures (184, Dec 2 11:24 and 16:03) had "host-ended result=0 starting=1" and "0 s with frames":
        // the game window showed but had not presented yet. If the host ended while the game was still starting,
        // wait 120 s from the window showing / the last frame instead of 10 s. A game that really exits ends the
        // session through the wineserver check above.
        if launching, !dockEndedWhileStarting, current != nil, DockStartScreen.shared.active,
           MainActor.assumeIsolated({ MadeiraDock.pollReport().result }) == 0 { dockEndedWhileStarting = true }
        let graceSeconds: TimeInterval = dockEndedWhileStarting ? 120 : 10
        let gameStillDrawing = MadeiraConfig.flag("MADEIRA_DOCK_GAME_ALIVE_GRACE") && Date().timeIntervalSince(dockShownMovedAt) < graceSeconds
        if gameStillDrawing, current != nil, dockGameEndedAt == nil, !launching, DockStartScreen.shared.active,
           MainActor.assumeIsolated({ MadeiraDock.pollReport().result }) == 0, !dockGraceLogged {
            dockGraceLogged = true
            fputs("[dock-game-alive-grace] the host reported result 0 (while starting: \(dockEndedWhileStarting)) but the game window is up; keeping the session for up to \(Int(graceSeconds)) s without a frame (off: env.MADEIRA_DOCK_GAME_ALIVE_GRACE = 0)\n", stderr)
        }
        if !gameStillDrawing, current != nil, dockGameEndedAt == nil, !launching, DockStartScreen.shared.active,
           MainActor.assumeIsolated({ MadeiraDock.pollReport().result }) == 0 {
            dockGameEndedAt = Date()
            sessionMessage = L("The game has closed. Returning to the library…")
            winios_close_desktop()
            fputs("[frontend] the Dock game ended and Steam shut down; closing the desktop\n", stderr)
        }
        if current != nil, !dockGameEnded, let ended = dockGameEndedAt, Date().timeIntervalSince(ended) > Self.forceCloseAfter {
            dockGameEnded = true; forceCloseOffered = true; menu = true
            sessionMessage = L("The game has closed.")
            fputs("[frontend] the desktop is still up \(Int(Self.forceCloseAfter)) s after the Dock game ended; Close Madeira offered\n", stderr)
        }
        // The first frame gives Aspect and Fill height the drawable's shape.
        if current != nil, !laidOutAfterFirstPresent, madeira_frame_count() != MetalBackedView.presentCountAtLaunch {
            laidOutAfterFirstPresent = true
            MetalBackedView.refreshDisplayMode(reason: "first-present")
        }
    }
    /// `reason`: what stopped the launch, when the caller knows (the JIT pool's failure).
    /// `offerJIT`: the launch failed because no debugger is attached, so the alert
    /// offers Enable JIT instead of only reporting.
    func launchFailed(_ reason: String? = nil, offerJIT: Bool = false) {
        guard current != nil && !sawProcess else { return }
        LogTrail.ending("the start failed" + (reason.map { ": " + LogTrail.clip($0, 100) } ?? ""))
        let entry = activeEntry
        // Neither the wineserver nor Wine started: Play may try again in this app run once JIT is on.
        if StartStopClean.on, offerJIT { Self.sessionsThisRun = max(0, Self.sessionsThisRun - 1) }
        finish()
        if offerJIT, let reason { jitNotice = reason }
        else {
            let words = reason ?? L("The session could not start. Check the diagnostic log and JIT status.")
            if !getHelpInstead(words, entry: entry) { error = words }
        }
    }
    /// (get-help-auto) A launch error opens Get Help by itself (GetHelpView.swift) instead of the
    /// library's OK alert, with the error's words in the report. False when Get Help or its
    /// offer is off, or the game is not known: the alert shows as before.
    private func getHelpInstead(_ words: String, entry: LibraryEntry?) -> Bool {
        guard let entry else { return false }
        return GetHelpCenter.launchError(title: entry.title, windowsPath: entry.windowsPath, error: words, onStartScreen: false)
    }
    /// Both flags change in one transaction without animation: the animated
    /// removal of a scrolling view with live content could leave the starting
    /// screen up (and unresponsive) while the game was already presenting.
    func showGameView(reason: String = "button") {
        if launching && !launchDismissLogged {
            launchDismissLogged = true
            fputs("[launch-view] dismissed reason=\(reason) logs=\(launchLogs ? 1 : 0)\n", stderr)
            // The step also comes from LogTrail.see reading the line above back from the log
            // file, which missed it in some runs (FlatOut 2, FlatOut, Portal 2; Nov 17).
            // Recording it here needs no log read; step() ignores a name it already has.
            // env.MADEIRA_SHOWN_STEP_DIRECT = 0 goes back to the log read alone.
            // Only where a frame or the game's window made the screen go (a button, show-desktop or a
            // Steam window means the player revealed it, which proves no picture).
            if ["present", "surface", "game-window"].contains(reason), MadeiraConfig.flag("MADEIRA_SHOWN_STEP_DIRECT") { LogTrail.step("game shown (\(reason))") }
        }
        LogStore.shared.setDisplayActive(liveLogs)
        // (hunt2-session-screen) Show Game View on Wine Linux: the loading stage's words end with the starting screen.
        if Hunt2SessionScreen.on, launching, activeEntry?.runsOnWineLinux == true { sessionMessage = "" }
        var transaction = Transaction(); transaction.disablesAnimations = true
        dockShownMovedAt = Date()   // [dock-game-alive-grace] v2: the window showing counts as a sign of life
        withTransaction(transaction) { launchLogs = false; launching = false }
    }
    func toggleLaunchLogs() {
        launchLogs.toggle()
        LogStore.shared.setDisplayActive(launching ? launchLogs : liveLogs)
        fputs("[startup-log] visible=\(launchLogs ? 1 : 0)\n", stderr)
    }

    /// Hand the session's mode to the pad sampler. In keyboard-and-mouse mode the
    /// bindings follow the touch layout on screen, so they are rebuilt when the
    /// controls change (TouchControlsModel.controls, observed below).
    func applyControllerMode() {
        guard GamepadInput.keyboardMouseAvailable else { return }
        if current != nil, controllerMode == "keys" {
            GamepadInput.shared.setKeyboardMouse(PadBindings.build(controls: TouchControlsModel.shared.controls, binds: controllerBinds, mouseVertical: padMouseVertical))
            if controlsSink == nil {
                controlsSink = TouchControlsModel.shared.$controls.sink { [weak self] controls in
                    guard let self, self.controllerMode == "keys", self.current != nil else { return }
                    GamepadInput.shared.setKeyboardMouse(PadBindings.build(controls: controls, binds: self.controllerBinds, mouseVertical: self.padMouseVertical))
                }
            }
        } else {
            controlsSink = nil
            GamepadInput.shared.setKeyboardMouse(nil)
        }
    }
    private var controlsSink: AnyCancellable?

    func setFPS(_ mode: Int) {
        if activeEntry?.runsOnWineLinux == true {
            let words = "Live frame pacing is not connected to Wine Linux yet."
            sessionMessage = words
            // (hunt2-session-screen) Nothing else takes it off the game's picture.
            if Hunt2SessionScreen.on {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    if self?.sessionMessage == words { self?.sessionMessage = "" }
                }
            }
            return
        }
        fpsMode = mode
        ThermalPacing.shared.userChose()
        let applied = ProMotionIntent.supportedMode(mode)
        madeira_set_vsync_locked(applied)
        ProMotionIntent.apply(mode: applied)
        saveCurrentProfile()
    }
    /// Session menu › Screen effects: already on the picture, kept for the game's next start.
    func setScreenEffects(_ text: String?) {
        guard let id = current, var entry = entries.first(where: { $0.id == id }), entry.screenEffects != text else { return }
        entry.screenEffects = text
        save(entry)
    }
    /// Session menu › Smooth motion: counts at once, kept for the game's next start.
    func setVideoFrames(_ pictures: Int) {
        VideoFrames.change(to: pictures)
        guard let id = current, var entry = entries.first(where: { $0.id == id }) else { return }
        entry.videoFrames = VideoFrames.kept(pictures)   // (hunt-screen-effects)
        save(entry)
    }
    /// Session menu › Lossless Scaling: counts at once, kept for the game's next start.
    func keepLossless(_ control: LosslessScaling.Control) {
        guard let id = current, var entry = entries.first(where: { $0.id == id }) else { return }
        entry.losslessScaling = LosslessScaling.kept(control.enabled ? control.generated : nil)
        entry.losslessFlow = control.flow == 1 ? nil : control.flow
        entry.losslessQuality = control.performance ? nil : true
        save(entry)
    }
    func showMenu() {
        LibraryKeyboard.hide(); LibraryKeyBar.hide()
        LibraryController.shared.configure(enabled: enabled, ownsInput: true)
        menu = true
    }
    /// Close Madeira on the starting screen of a finished session of one-time installs: the
    /// same exit as the Restart Madeira alert's Close Madeira (ContentView).
    /// Close Madeira on the starting screen after the JIT pool ran out: the pool is set up
    /// once per app run, so the game's new lines (or a bigger pool) need a fresh run, and
    /// that run starts the game by itself (NextLibraryGame, as the Restart Madeira alert does).
    @MainActor
    func closeForPoolRestart() {
        if let id = poolRestartEntry { NextLibraryGame.set(id) }
        LogStore.shared.log("[jit-pool-auto] closed by the user for a restart; the next app run starts the game")
        MadeiraReopen.run { exit(0) }
    }
    @MainActor
    func closeForInstallsRestart() {
        LogStore.shared.log("[session-once] closed by the user for a restart (one-time installs finished)")
        MadeiraReopen.run { exit(0) }
    }
    func requestQuit() {
        setPaused(false)   // (pause-game) a held game could not close
        if OutsideEngineSession.shared.running {   // (engine-switch)
            quitRequested = true; quitRequestedAt = Date(); menu = false
            OutsideEngineSession.shared.requestStop()
            sessionMessage = L("Close requested. Waiting for the game…")
            return
        }
        if activeEntry?.runsOnWineLinux == true {
            quitRequested = true; quitRequestedAt = Date(); menu = false
            ObeliskLinuxSession.shared.requestGameStop()
            sessionMessage = L("Close requested. Waiting for Wine Linux…")
            return
        }
        LibraryKeyboard.hide(); LibraryKeyBar.hide()
        quitRequested = true
        if quitRequestedAt == nil { quitRequestedAt = Date() }
        // Ask the application to close (Alt+F4) through the normal input queue,
        // so it can save; the surface stays up until the native session ends.
        SessionInput.key(0x12, 1); SessionInput.key(0x73, 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            SessionInput.key(0x73, 0); SessionInput.key(0x12, 0)
        }
        sessionMessage = L("Close requested. Confirm any in-game exit dialog.")
        menu = false
        fputs("[frontend] graceful close requested\n", stderr)
    }
    /// Stop on the starting screen, while the start runs or once the Dock stopped: back to
    /// the library at once. The game is asked to close (Alt+F4) and the Wine desktop is
    /// closed, as after a Dock game ends, and the screen does not wait for that: a start
    /// may have no window to take the close, and a second game needs Madeira reopened
    /// anyway (sessionsThisRun), which Play then says.
    func stopStartToLibrary() {
        LogStore.shared.log("[frontend] Stop on the starting screen: closing the game, back to the library")
        LogTrail.ending("Stop on the starting screen")
        let dock = DockStartScreen.shared.active
        // (hunt2-session-close) As Quit game: a game with no window yet never gets the close request above, and went on
        // behind the library with its sound, for good.
        if Hunt2SessionClose.on { _ = madeira_audio_background(0, 1, 1) }
        requestQuit()
        winios_close_desktop()
        finish()
        // The Wine desktop's view sits on the app window above the library; Wine is still
        // closing, so the ended-session hide (which waits for Wine) would leave it up.
        MainActor.assumeIsolated { EndedSessionSurface.hide(reason: "stopped", whileClosing: true) }   // a button action: main thread
        if Hunt2SessionClose.on { closeBehind(dock: dock, asked: "Stop") }
    }
    /// Quit game in the in-game menu: back to the library at once, as Stop does, so the
    /// player never waits on a screen that looks frozen. The game gets the close request
    /// (Alt+F4) and closes behind the library; the desktop closes once a Dock game and
    /// Steam have ended, as before, or `forceCloseAfter` seconds after Quit at the latest.
    func quitToLibrary() {
        LogStore.shared.log("[frontend] Quit game: back to the library; the game closes behind it")
        LogTrail.ending("Quit game")
        let dock = DockStartScreen.shared.active
        // Quit is silent at once: the game's sound stops now (endpoint muted and halted),
        // while the game keeps its grace period below to save and close.
        _ = madeira_audio_background(0, 1, 1)
        requestQuit()
        finish()
        MainActor.assumeIsolated { EndedSessionSurface.hide(reason: "quit", whileClosing: true) }   // a button action: main thread
        closeBehind(dock: dock, asked: "Quit game")
    }
    /// The rest of Quit game (and of Stop), behind the library: until the program is gone, or Madeira closes with it.
    private func closeBehind(dock: Bool, asked button: String) {
        wine_session_end_asked()   // launcher-wait-auto: no waiting for a launcher's programs after Quit or Stop
        let asked = Date()
        var desktopClosing = false
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            MainActor.assumeIsolated {
                // The game is gone: lift the Quit mute so the next game has sound.
                if wine_process_is_running() == 0 && wineserver_is_running() == 0 { timer.invalidate(); _ = madeira_audio_background(0, 0, 0); return }
                // (hunt2-session-close) env.MADEIRA_ONE_SESSION_PER_RUN = 0: the next game is on, and it has sound.
                if Hunt2SessionClose.on, self.current != nil { timer.invalidate(); _ = madeira_audio_background(0, 0, 0); return }
                guard !desktopClosing else { return }
                let ended = dock && MadeiraDock.pollReport().result == 0
                let late = Date().timeIntervalSince(asked) > Self.forceCloseAfter
                guard ended || late else { return }
                winios_close_desktop()
                wine_session_quit_asked()   // quit-ends-children
                // (hunt2-session-close) The sound stays off until the program is gone (above): one that was slow to close was heard again here.
                if Hunt2SessionClose.on { desktopClosing = true }
                else { timer.invalidate(); _ = madeira_audio_background(0, 0, 0) }   // lift the Quit mute for the next game
                LogStore.shared.log("[frontend] \(button): closing the desktop behind the library (\(ended ? "the Dock game ended" : "\(Int(Self.forceCloseAfter)) s after it"))")
            }
        }
        // quit-force: a game that ignores the close request (or waits on an in-game "quit?" box
        // that the library now hides) keeps Wine running for ever, its sound and CPU with it, and
        // the only way out was closing Madeira by hand (Brown Dust II, Nov 29: "Wine still running
        // 90 s after the library came back"). Wine runs inside this app, so there is no process to
        // kill: the same exit as the force-close menu item follows `quitForceExitAfter` seconds after
        // Quit, if the program still runs. Not for Dock/Steam sessions (they end by themselves).
        // env.MADEIRA_QUIT_FORCE_EXIT = 0 (madeira.cfg or the game's config) turns it off.
        let quitForceOff = (MadeiraConfig.gameValue("env.MADEIRA_QUIT_FORCE_EXIT") ?? MadeiraConfig.get("env.MADEIRA_QUIT_FORCE_EXIT")) == "0"
        if !dock, !quitForceOff {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.quitForceExitAfter) {
                guard wine_process_is_running() != 0, !Hunt2SessionClose.on || self.current == nil else { return }   // (hunt2-session-close) not the next game
                LogStore.shared.log("[quit-force] the program still runs \(Int(Self.quitForceExitAfter)) s after \(button); closing Madeira (env.MADEIRA_QUIT_FORCE_EXIT = 0 turns this off)", level: .error)
                exit(0)
            }
        }
    }
    /// Change just this game's preference, including a running session, without restarting it.
    func setTouchMouseEnabled(_ enabled: Bool?, for id: UUID) {
        guard var entry = entries.first(where: { $0.id == id }) else { return }
        if current == id { touchMouseEnabled = enabled }
        entry.touchMouseEnabled = enabled
        save(entry)
    }

    func saveCurrentProfile() {
        let controls = TouchControlsModel.shared
        if let id = current, var entry = entries.first(where: { $0.id == id }) {
            entry.controls = controls.controls
            entry.zones = GestureZonesModel.shared.zones
            if ControlPresetsModel.enabled { entry.controlLayout = controls.layoutID }
            entry.touchControls = controls.visible
            entry.touchMouseEnabled = touchMouseEnabled
            entry.fpsMode = fpsMode; entry.performance = performance
            entry.overlayFields = overlayFields
            entry.controlOpacity = opacity; entry.controlSize = controls.sizeScale
            if entry.slideBetweenButtons != controls.slideBetweenButtons {
                entry.slideBetweenButtons = controls.slideBetweenButtons
            }
            if GamepadInput.keyboardMouseAvailable { entry.controllerMode = controllerMode }
            if GamepadInput.keyboardMouseAvailable { entry.controllerBinds = controllerBinds.isEmpty ? nil : controllerBinds }
            if GamepadInput.keyboardMouseAvailable { entry.padMouseVertical = padMouseVertical == 1 ? nil : padMouseVertical }
            entry.padAssist = padAssist
            // The in-game Aspect & scaling choice sticks to the game. MADEIRA_SESSION_TOOLS=0
            // hides that picker and leaves the stored choice alone.
            if MadeiraConfig.flag("MADEIRA_SESSION_TOOLS") { entry.display = displayMode.rawValue }
            save(entry)
        }
    }
    /// (dx-pill) Reads this run's part of madeira-log.txt off the main thread and keeps what loaded on the
    /// game's entry. A run in which no DirectX DLL loaded keeps the old value; a session that is not a
    /// library entry (a Madeira Dock start) keeps nothing.
    private func noteDirectX(_ id: UUID, from offset: UInt64) {
        let url = LogStore.shared.logURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let found = DirectXPill.scan(url, from: offset) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                var next = self.entries
                guard let i = next.firstIndex(where: { $0.id == id }), next[i].loadedDirectX != found else { return }
                next[i].loadedDirectX = found
                if self.persist(next, metadata: [id]) { LogStore.shared.log("[dx-pill] \(next[i].title): \(found) loaded this run") }
            }
        }
    }

    func finishLinuxSession() {
        guard activeEntry?.runsOnWineLinux == true else { return }
        finish()
    }
    /// (engine-switch) OutsideEngineSession calls it when a game on a registered engine has ended.
    func finishOutsideEngineSession() {
        guard current != nil else { return }
        finish()
    }
    private func finish() {
        setPaused(false)   // (pause-game)
        MainActor.assumeIsolated { MetalBackedView.cancelTouchMouseGestures() }
        MainActor.assumeIsolated { TouchControlsHost.cancelSlides() }
        MainActor.assumeIsolated { GamepadInput.shared.endPadSession() }   // (pad-home-share)
        if let note = RespawnGuard.finish(activeEntry) { error = note }   // respawn-guard
        else if sawProcess, let next = steamRunRequest() { restartNotice = next }
        else if let title = poolAutoTitle { error = JITPoolAuto.message(title) }
        else if sawProcess, let hint = steamNeededHint() { steamNeeded = hint }
        else if sawProcess, let report = exitReport() { if !getHelpInstead(report, entry: activeEntry) { error = report } }
        poolAutoTitle = nil; poolRestartNote = nil; poolRestartHeadline = nil; poolRestartEntry = nil
        timer?.invalidate(); timer = nil
        if MadeiraConfig.flag("MADEIRA_PAD_OUTPUT_END") { madeira_pad_output_session_end() }   // ml2108: a crashed game leaves the pad rumbling
        // (hunt2-layout-editor) An editor still open ends first: an edited built-in layout is the game's own from here on.
        if Hunt2LayoutEditor.on { TouchControlsModel.shared.editing = false }
        saveCurrentProfile()
        if DirectXPill.enabled, let id = current { noteDirectX(id, from: dxLogStart) }   // (dx-pill)
        if sawProcess, steamMissHints, let entry = activeEntry { noteSteamMiss(entry, from: dxLogStart) }
        controllerMode = nil
        controllerBinds = [:]
        padMouseVertical = 1
        padAssist = nil
        GamepadInput.shared.setPadAssist(nil)
        let controls = TouchControlsModel.shared
        controls.editing = false; controls.selected = nil
        TouchControlsModel.holdsGameLayout = false   // (shared-layout-keep) what follows is the player's own again
        controls.controls = savedControls; controls.visible = savedVisible; controls.sizeScale = savedSize
        controls.slideBetweenButtons = savedSlide
        GestureZonesModel.shared.selected = nil; GestureZonesModel.shared.zones = savedZones
        if ControlPresetsModel.enabled { controls.layoutID = savedLayout }
        MadeiraConfig.endGame()   // (game-line-first) its own lines stop counting
        ScreenEffects.ended()
        VideoFrames.ended()
        LosslessScaling.ended()
        current = nil; activeEntry = nil; menu = false; sessionMessage = ""
        touchMouseEnabled = nil
        quitRequestedAt = nil; forceCloseOffered = false; dockGameEnded = false; dockGameEndedAt = nil
        dockGraceLogged = false; dockEndedWhileStarting = false; dockShownFrames = madeira_shown_frame_count(); dockShownMovedAt = .distantPast   // [dock-game-alive-grace] per session
        displayMode = .fit
        MainActor.assumeIsolated { GameOrientation.gameEnded() }   // (landscape-on-start)
        LogStore.shared.setDisplayActive(true)
        launching = false; launchLogs = false; LibraryKeyboard.hide(); LibraryKeyBar.hide()
        DockStartScreen.shared.finish()
        LibraryController.shared.configure(enabled: enabled, ownsInput: enabled)
        MetalHostView.shared.isHidden = true
        ProMotionIntent.shared.setActive(false)
        ThermalPacing.shared.end()
        SessionSummary.shared.end()   // (session-summary) the final line
        fputs("[frontend] returned to library\n", stderr)
        // madeira-log-trail: the end line, once Wine is done (LogTrail.swift).
        if Thread.isMainThread { MainActor.assumeIsolated { LogTrail.backInLibrary() } }
        else { DispatchQueue.main.async { MainActor.assumeIsolated { LogTrail.backInLibrary() } } }
        LogSummary.writeLater(from: LogStore.shared.logURL, source: "madeira-log.txt (this session)")
    }
}

enum LibraryError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

// Serialized off the main actor. Cancellation follows the card's SwiftUI task,
// so entering a session stops directory work instead of competing with it.
private actor LibraryMetadataScanner {
    static let shared = LibraryMetadataScanner()
    // Dynamic imports do not appear in the PE import table. Look only for
    // terminated DLL names in bounded reads; these indicate supported APIs,
    // not which backend an application selects at runtime.
    private func dynamicAPIs(_ file: URL, budget: inout Int) -> Set<String> {
        guard budget > 0, let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        guard let signature = try? handle.read(upToCount: 2), signature == Data([0x4d, 0x5a]) else { return [] }
        let length = (try? handle.seekToEnd()) ?? 0
        let window = min(budget, 4 * 1024 * 1024)
        var result = Set<String>()
        let names = ["ddraw.dll", "d3d8.dll", "d3d9.dll", "d3d10.dll", "d3d10_1.dll", "d3d11.dll", "d3d12.dll", "opengl32.dll", "vulkan-1.dll"]
        for offset in [UInt64(0), length > UInt64(window) ? length - UInt64(window) : 0] {
            guard budget > 0, !Task.isCancelled else { break }
            try? handle.seek(toOffset: offset)
            guard let bytes = try? handle.read(upToCount: min(window, budget)) else { break }
            budget -= bytes.count
            let folded = Data(bytes.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 })
            for name in names {
                let ascii = Data((name + "\0").utf8)
                let wide = Data((name + "\0").utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] })
                if folded.range(of: ascii) != nil || folded.range(of: wide) != nil {
                    result.formUnion(LibraryModel.apiNames([name]))
                }
            }
            if length <= UInt64(window) { break }
        }
        return result
    }
    /// `countBytes: false` skips the size walk (a Steam game's size is its install record's).
    func scan(_ executable: URL, drive: URL, countBytes: Bool = true) -> (bytes: Int64?, api: String?) {
        let folder = executable.deletingLastPathComponent()
        guard folder.path.hasPrefix(drive.path + "/"), !Task.isCancelled else { return (nil, nil) }
        let manager = FileManager.default
        // Executables commonly live below the installation root. Only ascend
        // conventional binary directories, never an arbitrary library parent.
        var installation = folder
        let binaryFolders: Set<String> = ["bin", "binaries", "win32", "win64", "x86", "x64", "release"]
        for _ in 0..<4 {
            guard binaryFolders.contains(installation.lastPathComponent.lowercased()) else { break }
            let parent = installation.deletingLastPathComponent()
            guard parent.path.hasPrefix(drive.path + "/"),
                  !["program files", "program files (x86)", "games", "common", "steamapps"].contains(parent.lastPathComponent.lowercased()) else { break }
            installation = parent
        }
        var complete = true
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let walker = countBytes ? manager.enumerator(at: installation, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in complete = false; return true }) : nil
        var bytes: Int64 = 0
        var files = 0
        while let file = walker?.nextObject() as? URL {
            if Task.isCancelled { return (nil, nil) }
            files += 1
            if files > 200_000 { complete = false; break }
            guard let values = try? file.resourceValues(forKeys: keys) else { complete = false; continue }
            if values.isSymbolicLink == true { walker?.skipDescendants(); continue }
            if values.isRegularFile == true { bytes += Int64(values.fileSize ?? 0) }
        }
        // Engines often import graphics through a local DLL. Follow only their
        // actual import graph, case-insensitively, never every DLL in drive_c.
        let siblings = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var local: [String: URL] = [:]
        for file in siblings where file.pathExtension.lowercased() == "dll" {
            if file.resolvingSymlinksInPath().path.hasPrefix(drive.path + "/") { local[file.lastPathComponent.lowercased()] = file }
        }
        var budget = 32 * 1024 * 1024
        var pending = [executable], visited = Set<String>(), apis = Set<String>()
        // A launcher may start a sibling executable rather than import its engine.
        // Restrict fallback to the same installation directory and a small count.
        if LibraryModel.graphicsImports(executable) == nil {
            pending.insert(contentsOf: siblings.filter {
                $0.pathExtension.lowercased() == "exe" && $0 != executable &&
                $0.resolvingSymlinksInPath().path.hasPrefix(drive.path + "/")
            }.sorted { $0.path < $1.path }.prefix(8), at: 0)
        }
        while let file = pending.popLast(), visited.count < 64, !Task.isCancelled {
            if !visited.insert(file.path).inserted { continue }
            let imports = LibraryModel.importNames(file)
            apis.formUnion(LibraryModel.apiNames(imports))
            apis.formUnion(dynamicAPIs(file, budget: &budget))
            for name in imports { if let dependency = local[name], !visited.contains(dependency.path) { pending.append(dependency) } }
        }
        return (complete && walker != nil ? bytes : nil, apis.isEmpty ? nil : apis.sorted().joined(separator: "/"))
    }
}

enum LibraryRendererBadge {
    static let apis = ["D3D12", "D3D11", "D3D10", "D3D9", "D3D8", "Vulkan", "OpenGL", "DirectDraw"]

    /// The badge names an API only when the game's files name exactly one. The
    /// scan finds every renderer a game ships, not the one it runs: an engine
    /// with D3D9 and D3D10 renderers would otherwise be labelled D3D10.
    static func compact(_ detected: String?) -> String? {
        guard let detected else { return nil }
        // "D3D10/D3D9" from the metadata scan, "D3D10 / D3D9" from inspect.
        let values = Set(detected.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) })
        let known = apis.filter(values.contains)
        if known.count == 1 { return known[0] }
        return known.isEmpty && !detected.contains("/") ? detected : nil   // e.g. "Wine desktop"
    }

    /// What a card's pill reads for a detected API: Direct3D as "DX" and DirectDraw as "DDraw", so the
    /// pills stay short on small cards. Display only: the stored value and `compact` keep the scan's names.
    static func display(_ api: String) -> String { displayNames[api] ?? api }
    private static let displayNames = [
        "D3D12": "DX12", "D3D11": "DX11", "D3D10": "DX10", "D3D9": "DX9", "D3D8": "DX8", "DirectDraw": "DDraw",
    ]
}

/// Whether JIT is available (the debugger is attached), checked every 2 s like
/// LibraryStatus. Shared by the title's bolt and the Enable JIT buttons, which
/// are disabled once it is.
final class LibraryJITState: ObservableObject {
    static let shared = LibraryJITState()
    @Published private(set) var enabled = StikJITHelper.ready
    private var timer: Timer?
    private init() {
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)   // keeps ticking while a list scrolls
        self.timer = timer
    }
    func refresh() {
        StikJITHelper.traceAttach()   // [jit-attach] log only
        // [jit-early-pool] off unless env.MADEIRA_JIT_EARLY_POOL = 1
        MainActor.assumeIsolated {
            StikJITHelper.takePoolEarly(idle: UIApplication.shared.applicationState == .active
                && LibraryModel.shared.current == nil && LibraryModel.shared.preparing == nil && LibraryModel.shared.startingJIT == nil
                && LibraryModel.sessionsThisRun == 0 && wine_process_is_running() == 0
                && !ObeliskLinuxSession.shared.running && !ObeliskLinuxSession.shared.requiresRestart
                && !NewLookDownloads.shared.rows.contains { $0.active })
        }
        let now = StikJITHelper.ready
        // JIT came on some other way (StikDebug's own list, say): an old failure no longer applies.
        if now { Task { @MainActor in if LibraryModel.shared.jitFailure != nil { LibraryModel.shared.jitFailure = nil } } }
        guard now != enabled else { return }
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .default) { enabled = now }
    }
}

struct SteamMatch: Decodable, Identifiable {
    let id: Int
    let name: String
    let tiny_image: String?
}

/// The public Steam store: title search and store artwork for an app ID. No
/// account, credentials, or private library access.
enum SteamCatalog {
    static func search(_ text: String) async throws -> [SteamMatch] {
        var url = URLComponents(string: "https://store.steampowered.com/api/storesearch/")!
        url.queryItems = [URLQueryItem(name: "term", value: text), URLQueryItem(name: "l", value: "english"), URLQueryItem(name: "cc", value: "US")]
        var request = URLRequest(url: url.url!); request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count < 2_000_000 else {
            throw LibraryError.message("Steam search is unavailable. You can still edit the title and artwork manually.")
        }
        struct Results: Decodable { var items: [SteamMatch] }
        return Array(try JSONDecoder().decode(Results.self, from: data).items.prefix(30))
    }
    static func cover(_ id: Int) -> URL? { URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(id)/library_600x900.jpg") }
    static func hero(_ id: Int) -> URL? { URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(id)/library_hero.jpg") }
}

struct LibraryArtwork: View {
    let entry: LibraryEntry
    var backdrop = false
    var body: some View {
        // A card's cover from the cache (LibraryCoverCache.swift): the cover file was decoded at full size on the main thread
        // every time the card drew. The backdrop (Game details) stays as it was.
        if !backdrop, LibraryCachedArtwork.enabled, let source = LibraryCoverCache.Source.entry(entry) {
            LibraryCachedArtwork(source: source, glyph: entry.desktop == true ? "desktopcomputer" : "gamecontroller.fill")
        } else {
            plain
        }
    }
    private var plain: some View {
        GeometryReader { geometry in
        ZStack {
            Color(uiColor: .secondarySystemFill)
            Image(systemName: entry.desktop == true ? "desktopcomputer" : "gamecontroller.fill").font(.largeTitle).foregroundStyle(.secondary)
            if let name = entry.coverFile,
               let image = UIImage(contentsOfFile: LibraryModel.documents.appendingPathComponent("madeira-art/" + URL(fileURLWithPath: name).lastPathComponent).path) {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center).clipped()
            } else if let id = entry.steamID ?? entry.steamAppID {   // a store match, else the Steam game itself
                AsyncImage(url: backdrop ? SteamCatalog.hero(id) : SteamCatalog.cover(id)) { image in
                    image.resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center).clipped()
                } placeholder: { Color.clear }
            } else if let file = StoreArt.cover(entry), let image = UIImage(contentsOfFile: file.path) {   // [store-art]
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center).clipped()
            }
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
        .clipped().accessibilityHidden(true)
        }
    }
}

private struct LibraryStoreTitleShownKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// Whether a store section draws its own title (LibrarySectionHeader). NewLookStorePage
    /// turns it off: its page already has the store's name as its title.
    var libraryStoreTitleShown: Bool {
        get { self[LibraryStoreTitleShownKey.self] }
        set { self[LibraryStoreTitleShownKey.self] = newValue }
    }
}

private struct LibraryCardPressedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Whether the library card this view is in is being pressed (LibraryCardButtonStyle).
    var libraryCardPressed: Bool {
        get { self[LibraryCardPressedKey.self] }
        set { self[LibraryCardPressedKey.self] = newValue }
    }
}

/// The grid cards' button style: no highlight of its own; the card's artwork shows the
/// press (LibraryCardArtworkPress) and its ambient light closes around it.
struct LibraryCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.environment(\.libraryCardPressed, configuration.isPressed)
    }
}

/// The store sections' sheets, shared by the section that asks for one and the page that presents
/// it (GOGSheets, ItchSheets, EpicSheets, EASheets, AmazonSheets), and by Search, which opens a store game's sheet.
@MainActor final class LibraryStoreSheets: ObservableObject {
    static let shared = LibraryStoreSheets()
    struct Game<ID: Hashable>: Identifiable { let id: ID }
    @Published var gogGame: Game<String>?
    @Published var gogSignIn = false
    @Published var itchGame: Game<Int>?
    @Published var itchSignIn = false
    @Published var itchFind = false
    @Published var epicGame: Game<String>?
    @Published var epicSignIn = false
    @Published var eaGame: Game<String>?
    @Published var eaSignIn = false
    @Published var amazonGame: Game<String>?
    @Published var amazonSignIn = false
    @Published var xboxGame: Game<String>?
    @Published var xboxSignIn = false
    /// A Steam game's sheet to open from Search: the Steam section opens it (its sheet is its own).
    @Published var steamGame: Game<Int>?
}

/// The zoomable grid ("New library grid") is gone. The library's save and cover code still asks
/// this before taking the paths that were made for it; the answer is always no, so that code
/// runs as it did with the setting off (its default).
enum LibraryGridArm {
    static var enabled: Bool { false }
    static let releaseMemory = Notification.Name("madeiraLibraryGridReleaseMemory")
}

extension View {
    /// A library card's button style: a grid card shows its press on its artwork
    /// (LibraryCardButtonStyle); a list row keeps the plain style.
    /// `pad`: the card's id for the controller's highlight (PadHighlight.swift), on a store's page.
    @ViewBuilder func libraryCardButtonStyle(grid: Bool, pad: String? = nil) -> some View {
        if let pad, PadHighlight.enabled { buttonStyle(PadCardStyle(id: pad, grid: grid)) }
        else if grid { buttonStyle(LibraryCardButtonStyle()) } else { buttonStyle(.plain) }
    }
}

/// A grid card's artwork: shrinks while its card is pressed and springs back on release.
struct LibraryCardArtworkPress: ViewModifier {
    static let pressedScale: CGFloat = 0.94
    @Environment(\.libraryCardPressed) private var pressed
    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed ? Self.pressedScale : 1)
            .animation(pressed ? .spring(response: 0.26, dampingFraction: 0.86) : .spring(response: 0.42, dampingFraction: 0.58),
                       value: pressed)
    }
}

struct LibraryBadges: View {
    let entry: LibraryEntry
    /// A state pill after the format pills (a Steam game's "Update").
    var note: String? = nil
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { format; size }
            VStack(alignment: .leading, spacing: 4) { format; size }
        }
    }
    private var format: some View {
        HStack(spacing: 4) {
            ForEach(Self.formatTexts(entry, note: note), id: \.self) { badge($0) }
        }
    }
    @ViewBuilder private var size: some View {
        if let text = Self.sizeText(entry) { badge(text) }
    }
    /// The format pills' texts, in order (also the zoomable grid's measured labels). No bitness or graphics API pills: both were
    /// read from the program before it ran and were often wrong.
    static func formatTexts(_ entry: LibraryEntry, note: String?) -> [String] {
        var texts: [String] = []
        if entry.isBatch { texts.append("Batch") }   // ml1163
        if DirectXPill.enabled, let dx = entry.loadedDirectX { texts.append(dx) }   // (dx-pill) what the last run loaded
        if let note { texts.append(note) }
        // (works-now) A Get Help report from this player that "Does it work now?" has not closed.
        if GetHelp.enabled, let report = GetHelp.reported[entry.windowsPath], !report.asked { texts.append(L("Works now?")) }
        return texts
    }
    static func sizeText(_ entry: LibraryEntry) -> String? {
        entry.folderBytes.map { String(format: $0 < 1_000_000_000 ? "%.2f GB" : "%.1f GB", Double($0) / 1_000_000_000) }
    }
    private func badge(_ text: String) -> some View {
        Text(L(text)).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 5).padding(.vertical, 4)
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

extension DirectXPill {
    /// (dx-pill) The DirectX pill on game cards: the Direct3D/DirectDraw DLLs Wine loaded in the game's last run, read from that run's log when it ends. On by default; 0 hides the pill and skips the scan. Read at app start.
    static let enabled = MadeiraConfig.flag("MADEIRA_DX_PILL")
    /// madeira-log.txt's size now (0 when it cannot be read).
    static func logSize() -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: LogStore.shared.logURL.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }
}

/// A section title with a count; with `collapsed` set, tapping the title
/// collapses or expands the section (the state is the caller's, persisted).
struct LibrarySectionHeader<Trailing: View>: View {
    let title: String
    var count: Int?
    var collapsed: Binding<Bool>? = nil
    @ViewBuilder var trailing: Trailing
    /// False on a store's own page, where the store's name is already the page's title
    /// (NewLookStorePage): only what sits beside the title is kept.
    @Environment(\.libraryStoreTitleShown) private var titleShown
    var body: some View {
        // A section that folds keeps its title: it is the only way to open it again.
        if !titleShown && collapsed == nil {
            // One row, so Steam's spinner and Workshop stay side by side.
            HStack(spacing: 12) { trailing }.frame(maxWidth: .infinity, alignment: .trailing)
        } else if let collapsed {
            HStack(alignment: .firstTextBaseline) {
                Button {
                    // At once (the maintainer, Nov 7: "Yes, instant").
                    var instant = Transaction(); instant.disablesAnimations = true
                    withTransaction(instant) { collapsed.wrappedValue.toggle() }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(title).font(.title2.bold())
                        if let count, count > 0 { Text("\(count)").font(.subheadline).foregroundStyle(.secondary) }
                        Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(collapsed.wrappedValue ? 0 : 90))
                    }.contentShape(Rectangle()).frame(minHeight: 44)
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityValue(collapsed.wrappedValue ? "Collapsed" : "Expanded")
                Spacer()
                trailing
            }
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title2.bold())
                if let count, count > 0 { Text("\(count)").font(.subheadline).foregroundStyle(.secondary) }
                Spacer()
                trailing
            }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
        }
    }
}

/// A section's cards or rows in the library's layout ("cards", "compact",
/// "list" or "compactList"): every section of the library page uses it.
struct LibraryCells<Item: Identifiable, Cell: View>: View {
    let items: [Item]
    let layout: String
    let width: CGFloat
    @ViewBuilder let cell: (_ item: Item, _ list: Bool, _ dense: Bool) -> Cell
    /// (store-grid-match) The Library grid's own settings: Games per row and Cover size.
    @AppStorage(GridLibrary.perRowKey) private var perRow = 0
    @AppStorage(NewLook.coverWidthKey) private var coverWidth: Double = 104
    var body: some View {
        if layout == "list" || layout == "compactList" {
            let dense = layout == "compactList"
            LazyVStack(spacing: dense ? 4 : 8) { ForEach(items) { item in cell(item, true, dense) } }
        } else if StoreGridMatch.on, layout == "cards" {
            // (store-grid-match) A store's covers per row and gaps are the Library grid's
            // (GridLibrary.columns, FluxGridPage.grid): Games per row and Cover size change both
            // (the maintainer, Nov 22: "the library change for about per row should also effect stores").
            // An iPad window narrower than a phone sideways (Slide Over, Split View, Stage Manager)
            // counts as a phone, and no card is narrower than 90 pt there, so a narrow window or the
            // console split's stage never squeezes six cards in (second review, Nov 22).
            let screen = UIScreen.main.bounds.size
            let pad = UIDevice.current.userInterfaceIdiom == .pad
            let wanted = GridLibrary.columns(perRow: perRow, coverStep: NewLook.coverStep(coverWidth),
                                             pad: pad && width >= 600, sideways: screen.width > screen.height)
            let count = pad ? max(2, min(wanted, Int((width + 12) / (90 + 12)))) : wanted
            let spacing: CGFloat = count >= 6 ? 12 : 16
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .top), count: count),
                      alignment: .leading, spacing: spacing) {
                ForEach(items) { item in cell(item, false, false) }
            }
        } else {
            let compact = layout == "compact"
            let width = max(1, min(self.width, 1100) - 32)
            let count = max(1, Int((width + 12) / (compact ? 110 : 154)))
            let cardWidth = min(compact ? 115.0 : 164.0, (width - CGFloat(count - 1) * 12) / CGFloat(count))
            // The width the cards leave goes into the gaps (up to 34 pt), so the grid
            // nearly spans the margins and each card's ambient light keeps to its own space.
            let gap = count > 1 ? max(12, min(34, (width - CGFloat(count) * cardWidth) / CGFloat(count - 1))) : 12
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(cardWidth), spacing: gap, alignment: .top), count: count), alignment: .center, spacing: 18) {
                ForEach(items) { item in cell(item, false, false) }
            }.frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

/// (store-grid-match) Stores' cover grids follow the Library grid's covers per row and size.
/// env.MADEIRA_STORE_GRID_MATCH = 0: as before (up to 164 pt cards on a page up to 1100 pt wide).
enum StoreGridMatch {
    static let on = GridLibrary.enabled && MadeiraConfig.flag("MADEIRA_STORE_GRID_MATCH")
}

// MARK: - Group by rules (Foundation only; tests/host/check-library-groups.py compiles this part)

// MARK: - Group by view

struct LibraryView: View {
    @ObservedObject private var model = LibraryModel.shared
    var play: (LibraryEntry) -> Void
    var enableJIT: () -> Void
    @ObservedObject private var jitState = LibraryJITState.shared
    /// Madeira Dock's start, for Settings › Steam (Onboarding.swift).
    var startDock: (DockGame, Bool) -> Void = { _, _ in }
    /// First-run setup (Onboarding.swift).
    @ObservedObject private var onboarding = OnboardingModel.shared
    @ObservedObject private var jit = JITCoordinator.shared
    /// The library's error is a JIT connection problem with a fix to offer.
    private var jitProblem: JITCoordinator.ConnectionProblem? {
        jit.connectionProblem.flatMap { model.error == $0.message ? $0 : nil }
    }
    @State private var browser = false
    @State private var selected: LibraryEntry?
    @ObservedObject private var controller = LibraryController.shared
    @ObservedObject private var input = InputSettings.shared
    @State private var lookTab: NewLookTab = .library
    @State private var lookSearch = ""
    /// The tab Search was opened from: B on Search goes back there.
    @State private var lookBefore: NewLookTab = .library
    /// Each tab's own page stack (Apple's tab bar, one NavigationStack per tab): a store's page
    /// and a Settings page are pushed inside their tab, so Back and the edge swipe work, the tab
    /// bar stays, and every tab keeps its own place (ux-review-0044 #1, #2).
    @State private var libraryPath = NavigationPath()
    @State private var storesPath = NavigationPath()
    @State private var downloadsPath = NavigationPath()
    @State private var settingsPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    /// The games whose pages are pushed in the tabs, by id (a store's game may not be in the
    /// library's list yet: its page is a new entry until it is saved).
    @State private var lookGames: [UUID: LibraryEntry] = [:]
    /// Tapping the open tab: back to its first page, then to the top (each tap counts up).
    @State private var lookTop: [NewLookTab: Int] = [:]
    /// A store's game picked in Search: its sheet opens once the store's page is up (no timer).
    @State private var lookPendingGame: NewLookSearch.StoreGame?
    /// (list-direct-install) The store sheet the Store list or Search shows over itself (NewLookStoreSheetHost).
    @State private var lookListSheet: NewLookSearch.StoreGame?
    @State private var lookSearchSheet: NewLookSearch.StoreGame?
    /// The Downloads tab's % badge.
    @ObservedObject private var lookDownloads = NewLookDownloads.shared
    // The Library and the stores follow Steam's games and sign-in (SteamGames.swift).
    @ObservedObject private var steamGames = SteamGamesModel.shared
    @ObservedObject private var steamLibrary = SteamOwnedLibrary.shared
    var body: some View {
        // Apple's tab bar with a page stack in every tab (newLookBody, below).
        newLookBody
        // On the tab view, not inside one tab's page: an alert attached to the Library
        // page cannot present while Settings is showing, so an error raised there (its
        // Enable JIT, for one) waited until the Library tab came back.
        .alert(jitProblem == nil ? PlainWords.alertTitle(for: model.error) : L("Couldn't Enable JIT"),
               isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            if let jitProblem { jitConnectionActions(jitProblem, retry: enableJIT) { model.error = nil } }
            Button("OK", role: .cancel) { model.error = nil }
        } message: { Text(jitProblem == nil ? PlainWords.plain(model.error ?? "") : (model.error ?? "")) }
        // Signing that runs out: the refresh, and the offer when it could not run (SigningRefresh.swift).
        .modifier(SigningRefreshOffer())
        // A JIT failure that has no row on screen: a banner at the top, not an alert.
        .overlay(alignment: .top) {
            if let failure = model.jitFailure, !model.jitRowVisible { JITFailureBanner(failure: failure) }
        }
        // (get-help) After a game stopped by itself: "<game> Stopped. Get Help?" (GetHelpView.swift).
        .modifier(GetHelpOffer(play: play))
        // (shared-configs) "Madeira used shared settings for <game>": Keep or Undo (SharedConfigs.swift).
        .modifier(SharedConfigsNotice())
        .modifier(RecommendedMergeNotice())   // (recommended-merge)
        // A setup opened from Files, a chat or a madeira://setup link (GameSetupShare.swift).
        .modifier(GameSetupInboxPresenter())
        .fullScreenCover(isPresented: $onboarding.presented) { OnboardingView() }
        .onAppear {
            // An ended desktop session's surface never stays over the library.
            EndedSessionSurface.install(); EndedSessionSurface.hide(reason: "library-appeared")
            // First-run setup opens once on a new install.
            onboarding.presentIfNeeded()
        }
        .onAppear {
            LogStore.shared.log("[library-sections] native-steam=\(SteamOwnedLibrary.enabled ? 1 : 0) sections=\(SteamGamesSection.shown ? 1 : 0)")
        }
    }
    /// The Display and Memory and sync settings pages.
    static var runtimeSettingsShown: Bool { MadeiraConfig.flag("MADEIRA_RUNTIME_SETTINGS") }
}

/// The library's sheet (Add a game) and the things that put a game's page away: a session,
/// an error or a notice taking over. A game's page itself is pushed inside its tab
/// (LibraryView.lookOpenGame), which watches `selected`.
private struct LibrarySheets: ViewModifier {
    @ObservedObject var model: LibraryModel
    @Binding var browser: Bool
    @Binding var selected: LibraryEntry?
    @ObservedObject var jit: JITCoordinator
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $browser) {
                NavigationStack { ExecutableBrowser(folder: LibraryModel.drive) { entry in
                    // madeira-bcd: the page shows the entry as stored, with its recommended settings.
                    model.save(entry); browser = false; selected = model.entries.first { $0.id == entry.id } ?? entry
                } }
                // A sheet is its own hosting view: without this, iOS 18 lets the controller also move
                // the system's own focus and press buttons on it, besides Madeira's commands.
                .modifier(ClaimGamepadEvents())
                .logScreen("add a game")
            }
            .onChange(of: model.current) { _, current in if current != nil { selected = nil } }
            .onChange(of: model.error) { _, error in if error != nil { selected = nil } }
            .onChange(of: model.jitFailure) { _, failure in if failure != nil { selected = nil } }
            .onChange(of: model.restartNotice) { _, notice in if notice != nil { selected = nil } }
            .onChange(of: model.jitNotice) { _, notice in if notice != nil { selected = nil } }
            .onChange(of: model.cloudNotice) { _, notice in if notice != nil { selected = nil } }
            .onChange(of: jit.showSetup) { _, show in if show { selected = nil } }
            .onChange(of: model.showDetail) { _, id in
                guard let id else { return }
                model.showDetail = nil
                selected = model.entries.first { $0.id == id }
            }
    }
}

struct ExecutableBrowser: View {
    let folder: URL
    var select: (LibraryEntry) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var files: [URL] = []
    @State private var error: String?
    var body: some View {
        List {
            // [battle-net] Get or add Battle.net, at the top of drive_c's list.
            if BattleNet.enabled, folder.standardizedFileURL == LibraryModel.drive.standardizedFileURL {
                BattleNetAddRow(select: select)
            }
            // (game-import) Copy a game's folder or .zip from Files.
            if GameImports.on, folder.standardizedFileURL == LibraryModel.drive.standardizedFileURL { GameImportRow(select: select) }
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(files, id: \.path) { file in
                if file.hasDirectoryPath {
                    NavigationLink { ExecutableBrowser(folder: file, select: select) } label: { Label(file.lastPathComponent, systemImage: "folder") }
                } else {
                    Button { do { select(try BattleNet.inspectPicked(file)) } catch { self.error = error.localizedDescription } } label: {
                        Label(file.lastPathComponent, systemImage: file.pathExtension.lowercased() == "exe" ? "app.dashed" : "terminal")
                    }
                }
            }
            if files.isEmpty && error == nil { Text("No executables here. Copy files into Madeira/wine/drive_c using Files.").foregroundStyle(.secondary) }
        }.navigationTitle(folder.lastPathComponent)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        .task {
            do {
                // ml1163: .bat and .cmd files are listed too (they run through cmd.exe).
                // (browser-link-open) A drive added in Settings is a symlink here, and this call does not follow one: it fails
                // with "The file ... couldn't be opened" (ENOTDIR). List what the link points at; relativeToDrive below still
                // keeps links that leave the known folders out. env.MADEIRA_BROWSER_FOLLOW_LINKS = 0: the link itself, as before.
                let listed = MadeiraConfig.flag("MADEIRA_BROWSER_FOLLOW_LINKS") ? folder.resolvingSymlinksInPath() : folder
                files = try FileManager.default.contentsOfDirectory(at: listed, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
                    // External drives are linked in as symlinks: list them as folders.
                    .map { url in
                        let isDir = (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        return URL(fileURLWithPath: url.path, isDirectory: isDir == true)
                    }
                    .filter { ($0.hasDirectoryPath || LibraryModel.programExtensions.contains($0.pathExtension.lowercased())) && LibraryModel.relativeToDrive($0) != nil }
                    .sorted { if $0.hasDirectoryPath != $1.hasDirectoryPath { return $0.hasDirectoryPath }; return $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            } catch {
                self.error = error.localizedDescription
                let e = error as NSError, cause = e.userInfo[NSUnderlyingErrorKey] as? NSError
                LogStore.shared.log("[browser-link-open] \(folder.lastPathComponent) not opened: \(e.domain) \(e.code)"
                                    + (cause.map { ", \($0.domain) \($0.code)" } ?? ""))
            }
        }
    }
}

struct LibraryDetail: View {
    @State internal var entry: LibraryEntry
    var play: (LibraryEntry) -> Void
    /// The page is pushed inside a tab's page stack, like any iPhone page (ux-review-0044 #1):
    /// its own pages (Display, Controls...) are pushed on that stack too.
    let stack: LibraryDetailStack
    /// The console look (FluxScreens.swift): the game's art behind the page, and on a wide page
    /// the name and Play in a pane of their own beside the settings.
    @AppStorage(FluxLook.key) private var consoleLook = true
    /// Goes up when this page replaces the game's cover file (FluxGameBackdrop reads it again).
    @State private var artRevision = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject private var model = LibraryModel.shared
    @State private var importCover = false
    /// Bumped when ResolutionChoices.screen changes (a foldable folds), so the Resolution picker rebuilds.
    @State private var screenRevision = 0
    /// madeira-bcd: this game's own switches as the fork stores them (reloadBCD).
    @State private var bcd = BCDGameValues()
    @State private var findCover = false
    @State private var remove = false
    /// (storage-screen) The Remove row's switches. Both switches start off.
    @State private var removeFiles = false
    @State private var removeSaves = false
    /// madeira-bcd: Madeira's recommended settings for this game, nil for none
    /// (GameRecommendations.swift), and the question before Reset to Recommended.
    @State private var recommended: GameRecommendation?
    @State private var confirmReset = false
    /// (game-page-fix) The game page's own Reset to Recommended question, and the words under its buttons.
    @State private var confirmResetQuick = false
    @State private var quickFixNote = ""
    /// (game-page-a) Goes up when the Fixes page or the "Madeira fixed something" card changed auto-fix's state.
    @State private var fixBump = 0
    @State private var confirmResetFixes = false
    /// (compat-report) "Copied" on the button for 2 s after a tap.
    @State private var compatCopied = false
    /// (debug-logging) "Copied" on Copy debug info for 2 s after a tap (test bundle only).
    @State private var debugCopied = false
    /// (get-help) The Get Help sheet (GetHelpView.swift).
    @State private var getHelp = false
    /// (run-badge-grid) "Why this rating" (RunStatus.swift).
    @State private var runWhy = false
    /// (stock-apple-stage3) Settings › Appearance › Game art behind pages (RunStatus.swift StockArtBackdrop).
    @AppStorage(StockApple.artKey) private var artSetting = true
    /// (library-home) The art on top, the settings in a panel (LibraryHome.swift); off: the page before it.
    @AppStorage(LibraryHome.key) private var libraryHome = true
    @State private var homeScroll = LibraryHomeScroll()
    @State private var storeInfo: LibraryStoreInfo?
    @ObservedObject private var pins = LibraryPins.shared
    @State private var leaving = false
    /// (hunt2-held-start) Play left this page open once (it waits, or was held): what changes from then on is saved at once.
    @State private var heldStart = false
    /// (hunt2-page-save) The stored entry as this page last had it (GamePageSave.mark).
    @State private var pageBase: Data?
    @State private var error: String?
    /// (will-it-run) The card under Play, and Play's "Play anyway?" (RunStatus.swift WillItRun).
    @State private var willItRun: [WillItRun.Item] = []
    @State private var playAnyway: String?
    @State private var playAnywayOK = false
    @State private var copiedLink = false
    /// Advanced › This game's config opened by the controller (pad-pages).
    @State private var padConfigOpen = false
    /// Share Setup and Apply Shared Setup (GameSetupShare.swift).
    @State private var shareSetup = false
    @State private var askSetupSource = false
    @State private var importSetup = false
    @State private var setupToApply: GameSetupInbox.Pending?
    @State private var setupError: String?
    /// (layout-share) Controller Layouts (LayoutShare.swift), shown with env.MADEIRA_LAYOUT_SHARE = 1.
    @State private var layoutsOpen = false
    /// Where Play is on screen: the starting screen grows out of it (LaunchCurtain).
    @State private var playFrame: CGRect = .zero
    /// Settings › Sync engine, read when the details open: the fastsync switches
    /// below only apply while it is Fastsync.
    @State private var syncEngine = SyncEngine.current
    /// madeira-bcd: one storage for a game's own options -- where the fork keeps
    /// them and BCDLaunch exports them at every launch (library, Madeira Dock,
    /// Home Screen shortcuts): AVX, NVIDIA and Wine's C++ runtime in LibraryPrefs,
    /// the game's config lines in its GameProfiles.swift file. This page's
    /// controls read and write them; the entry fields upstream keeps for the
    /// same options (avx, reportNVIDIA, config) are moved into them once.
    /// (debug-logging) The level read from this game's config; setting one rewrites only the lines it manages.
    private var debugLevel: Binding<DebugLogging.Level> {
        Binding(get: { DebugLogging.level(of: bcd.configText) }, set: { level in
            let text = DebugLogging.apply(level, to: bcd.configText)
            bcd.configText = text
            GameProfile(windowsPath: entry.windowsPath).text = text
            LogStore.shared.log("[debug-log] level \(level.title) for \(entry.title)")
        })
    }
    /// (crash-debug-row) Every build but the test one: the Crash level's lines on or off in this game's own config.
    private var crashDebug: Binding<Bool> {
        Binding(get: { DebugLogging.level(of: bcd.configText) == .crash }, set: { on in
            // Read the file fresh (Mods writes it directly), not the page's copy.
            let text = DebugLogging.apply(on ? .crash : .off, to: GameProfile(windowsPath: entry.windowsPath).text)
            bcd.configText = text
            GameProfile(windowsPath: entry.windowsPath).text = text
            let own = text.split(whereSeparator: \.isNewline).filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("env.WINEDEBUG") }.count > (on ? 1 : 0)
            LogStore.shared.log("[debug-log] crash debug \(on ? "on" : "off") for \(entry.title)" + (own ? " (this game's own WINEDEBUG line is overridden while on)" : ""))
        })
    }
    private func reloadBCD() {
        bcd = BCDGameValues(windowsPath: entry.windowsPath)
        bcd.unityIL2CPP = BCDLaunch.isUnityIL2CPP(entry)
    }
    /// (hunt2-page-save) With nothing changed here, the page takes the stored entry over (the game's page in another tab may
    /// have changed it). True when nothing on the page waits to be saved.
    @discardableResult private func followStored() -> Bool {
        guard GamePageSave.on else { return false }
        let stored = model.entries.first { $0.id == entry.id }
        guard let base = pageBase else {
            pageBase = GamePageSave.mark(stored ?? entry)
            return pageBase != nil && pageBase == GamePageSave.mark(entry)
        }
        guard base == GamePageSave.mark(entry) else { return false }
        if let stored, let now = GamePageSave.mark(stored), now != base { entry = stored; pageBase = now; reloadBCD() }
        return true
    }
    /// (hunt2-page-save) Saves the page's entry when it closes; not when nothing changed on it.
    private func savePage() {
        guard GamePageSave.on else { model.save(entry); return }
        if followStored(), model.entries.contains(where: { $0.id == entry.id }) { return }
        model.save(entry); pageBase = GamePageSave.mark(entry)
    }
    /// (hunt2-page-save) One of the game's own pages closed, or Madeira left the front (iOS closes it there without a word):
    /// what was changed is saved now, not only when the game page itself closes.
    private func keepChanges() {
        guard GamePageSave.on, !leaving, model.current != entry.id, pageBase != nil, pageBase != GamePageSave.mark(entry) else { return }
        savePage()
    }
    private func migrateEntryOptions() {
        let path = entry.windowsPath
        let file = GameProfile(windowsPath: path)
        var moved: [String] = []
        if entry.avx == true { LibraryPrefs.setAVX(true, for: path); moved.append("avx") }
        if entry.reportNVIDIA == true { LibraryPrefs.setNvidia(true, for: path); moved.append("nvidia") }
        if let config = entry.config, !config.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // The entry's lines first, the file's after: a key both set keeps the file's value.
            let old = file.text
            file.text = config + (config.hasSuffix("\n") ? "" : "\n") + old
            moved.append("config")
        }
        guard !moved.isEmpty else { return }
        entry.avx = nil; entry.reportNVIDIA = nil; entry.config = nil
        model.save(entry)
        LogStore.shared.log("[compat] \(entry.title): moved \(moved.joined(separator: ",")) into the game's own settings")
    }
    /// madeira-bcd: a game seen for the first time gets Madeira's recommended settings,
    /// which this page then shows (GameRecommendationsApply.swift).
    private func prepareRecommendation() {
        recommended = GameRecommendations.recommendation(for: entry)
        // A copy the library has not stored (a Steam game's first page) is a new entry.
        let isNew = !model.entries.contains { $0.id == entry.id }
        if GameRecommendations.prepare(&entry, new: isNew) { model.save(entry) }
    }
    /// Reset to Recommended: the recommendation's config and switches, written at once.
    private func resetToRecommended() {
        recommended = GameRecommendations.reset(&entry)
        model.save(entry)
        reloadBCD()
    }
    /// Apply Shared Setup: reads the setup, then shows what it holds before applying.
    private func readSetup(_ read: () throws -> GameSetup) {
        do { setupToApply = GameSetupInbox.Pending(setup: try read()) }
        catch { setupError = error.localizedDescription }
    }
    /// "None", or how many keys this game's own config sets.
    static func configSummary(_ config: String?) -> String {
        let count = MadeiraConfig.parse(config ?? "").count
        return count == 0 ? "None" : count == 1 ? "1 setting" : "\(count) settings"
    }
    private func start() {
        guard !leaving else { return }
        followStored()   // (hunt2-page-save)
        // (will-it-run) A game that did not open when tested: ask once on this visit to the page.
        if !playAnywayOK, let question = WillItRun.playAnywayQuestion(entry) {
            LogStore.shared.log("[will-it-run] play anyway asked: \(entry.title)")
            playAnyway = question; return
        }
        // A Steam game starts through Madeira Dock (ContentView.launchLibraryEntry)
        // once its files are complete and Dock can sign in; "The game" once its
        // program is chosen (no client or sign-in involved).
        // A GOG game starts once its files are complete (GOGLibrary).
        if let product = entry.gogProductID {
            if GOGLibrary.shared.downloads[product] != nil || GOGLibrary.shared.updateUnfinished(product) {
                error = L("This game's download has not finished. Resume it and wait for it to complete before playing."); return
            }
            if GOGLibrary.shared.installed[product] == nil {
                error = L("This GOG game is no longer installed. Install it again from the GOG section."); return
            }
        }
        // An itch.io game starts once its files are complete (ItchLibrary).
        if let game = entry.itchGameID {
            if ItchLibrary.shared.downloads[game] != nil {
                error = L("This game's download has not finished. Resume it and wait for it to complete before playing."); return
            }
            if ItchLibrary.shared.installed[game] == nil {
                error = L("This itch.io game is no longer installed. Install it again from the itch.io section."); return
            }
        }
        // An EA game starts once its files are complete and the account is signed in
        // (EALibrary.prepareLaunch gets its licence and the EA app's environment).
        if let offer = entry.eaOfferID {
            if EALibrary.shared.downloads[offer] != nil || EALibrary.shared.updateUnfinished(offer) {
                error = "This game's download has not finished. Resume it and wait for it to complete before playing."; return
            }
            if EALibrary.shared.installed[offer] == nil {
                error = "This EA game is no longer installed. Install it again from the EA app section."; return
            }
            if !EALibrary.shared.signedIn {
                error = "Sign in to EA in Settings › EA app first. An EA game needs the sign-in to get its licence and start."; return
            }
        }
        // An Amazon game starts once its files are complete; it needs no sign-in (AmazonLibrary).
        if let product = entry.amazonProductID {
            if AmazonLibrary.shared.downloads[product] != nil {
                error = L("This game's download has not finished. Resume it and wait for it to complete before playing."); return
            }
            if AmazonLibrary.shared.installed[product] == nil {
                error = L("This Amazon game is no longer installed. Install it again from the Amazon Games section."); return
            }
        }
        // An Epic game starts once its files are complete (EpicLibrary).
        if let app = entry.epicAppName {
            if EpicLibrary.shared.downloads[app] != nil || EpicLibrary.shared.updateUnfinished(app) {
                error = L("This game's download has not finished. Resume it and wait for it to complete before playing."); return
            }
            if EpicLibrary.shared.installed[app] == nil {
                error = L("Epic Games no longer lists this game as installed. Install it again from the Epic Games section."); return
            }
        }
        if let appID = entry.steamAppID {
            // The journal is still there after Madeira was closed during the update; `downloads` is not.
            if SteamOwnedLibrary.shared.downloads[appID] != nil || StoreDownloadSafe.on && SteamOwnedLibrary.shared.hasPartialDownload(appID) {
                error = L("This game's update has not finished. Resume it and wait for it to complete before playing."); return
            }
            let installed = SteamGamesModel.shared.games.first { $0.id == appID }?.installed ?? false
            if entry.startsSteamGameDirectly {
                if let blocker = SteamDirectStart.blocker(installed: installed, program: entry.steamProgram) { error = blocker; return }
            } else if let blocker = SteamGamesRules.blocker(installed: installed, client: MadeiraDock.clientInstalled, signedIn: SteamSignIn.isSignedIn) {
                error = blocker; return
            }
        }
        leaving = true
        let steamCover = entry.coverFile == nil ? entry.steamAppID : nil
        LaunchCurtain.shared.begin(from: playFrame, appID: steamCover, artwork: steamCover.flatMap { id in
            SteamGamesRules.artwork(appID: id) { SteamOwnedLibrary.shared.game($0) }.first
        })
        model.prepare(entry)
        let profile = entry
        // Give the pressed state a display turn before saving and handing off.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            model.save(profile); play(profile)
        }
    }
    /// A Steam game without a chosen cover shows Steam's store artwork.
    @ViewBuilder private func artwork(backdrop: Bool) -> some View {
        if let appID = entry.steamAppID, entry.coverFile == nil {
            SteamGameArtwork(appID: appID)
        } else {
            LibraryArtwork(entry: entry, backdrop: backdrop)
        }
    }
    /// The pages the details page links to (iOS Settings style), each with its own Form.
    enum Page: Hashable {
        case display, controls, launch, compatibility, steam, cloud, achievements, gog, itch, library, iniFiles, advanced
        var title: String {
            switch self {
            case .display: return "Display"
            case .controls: return "Controls"
            case .launch: return "Launch"
            case .compatibility: return LibraryDetail.pageA ? "Fixes" : "Compatibility"
            case .steam: return "Steam"
            case .cloud: return "Steam Cloud"
            case .workshop: return "Steam Workshop"
            case .binds: return "Controller binds"
            case .epic: return "Epic Games"
            case .ea: return "EA app"
            case .amazon: return "Amazon Games"
            case .xbox: return "Xbox"
            case .assist: return "Gyro aim, turbo & macros"
            case .mouse: return "Mouse"
            case .gog: return "GOG"
            case .itch: return "itch.io"
            case .achievements: return "Achievements"
            case .library: return "Library details"
            case .iniFiles: return "Settings files"
            case .mods: return "Mods"
            case .advanced: return "Advanced"
            }
        }
        var symbol: String {
            switch self {
            case .display: return "display"
            case .controls: return "gamecontroller"
            case .launch: return "terminal"
            case .compatibility: return LibraryDetail.pageA ? "bandage" : "cpu"
            case .steam: return "shippingbox"
            case .cloud: return "icloud"
            case .workshop: return "square.stack.3d.up"
            case .binds: return "keyboard"
            case .epic: return "shippingbox"
            case .ea: return "shippingbox"
            case .amazon: return "bag"
            case .xbox: return "xbox.logo"
            case .assist: return "gyroscope"
            case .mouse: return "computermouse"
            case .gog: return "bag"
            case .itch: return "bag"
            case .achievements: return "trophy"
            case .library: return "info.circle"
            case .iniFiles: return "doc.text"
            case .mods: return "puzzlepiece.extension"
            case .advanced: return "wrench.and.screwdriver"
            }
        }
        /// The new look's second line under the page's row, saying what is in it (the mock-up's
        /// game page; the maintainer, Nov 9: follow the mock-up).
        var blurb: String {
            switch self {
            case .display: return L("Resolution, screen shape and upscaling.")
            case .controls: return L("Controller mode, binds and the touch buttons.")
            case .launch: return L("How the game starts.")
            case .compatibility: return LibraryDetail.pageA ? L("Madeira sets these for you. Change one only if you see its problem.") : L("Fixes for games that crash or won't start.")
            case .steam, .gog, .itch, .epic, .ea, .amazon, .xbox: return L("This game in its store.")
            case .cloud: return L("Saves kept in Steam Cloud.")
            case .workshop: return L("Steam Workshop items for this game.")
            case .achievements: return L("Your achievements in this game.")
            case .binds: return L("What each controller button presses.")
            case .assist: return L("Gyro aiming, turbo buttons and macros.")
            case .mouse: return L("Mouse speed, invert Y and swapped buttons.")
            case .library: return L("Cover art, and removing it from the library.")
            case .iniFiles: return L("The game's .ini and .cfg files.")
            case .mods: return L("Mods for this game.")
            case .advanced: return LibraryDetail.pageA ? L("How it starts, config file, logs, sharing and game files.") : L("Logs, sharing its setup, and reset.")
            }
        }
        /// A Steam game's Steam Workshop items (SteamWorkshop.swift).
        case workshop
        /// Controls › Controller binds and Gyro aim & turbo, pages of their own so they open
        /// at once like the others (open(_:)).
        case binds, assist
        /// Controls › Mouse: speed, invert Y and swapped buttons (MouseTuning).
        case mouse
        /// An Epic, EA or Amazon game's store page (repair, version, cloud saves, uninstall): on the
        /// details page itself before the rebuild, a page like Steam's, GOG's and itch.io's now.
        case epic, ea, amazon, xbox
        /// The game's mods (ModsView.swift), above Advanced.
        case mods
    }
    /// The row to come back to when one of this page's own pages closes.
    @State private var lookReturn: String?
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var steamGames = SteamGamesModel.shared
    @State private var confirmSteamUninstall = false
    /// A Steam game Madeira downloaded and that is not updating: Uninstall shows (as
    /// SteamUninstallSection decides on the store page).
    private var steamUninstallable: DockGame? {
        guard let appID = entry.steamAppID, appID != 0, steam.downloads[appID] == nil,
              let installed = steamGames.games.first(where: { $0.id == appID }),
              SteamInstallPaths.isManaged(library: installed.library) else { return nil }
        return installed
    }
    /// Opens one of the game's own pages (Display, Controls...).
    private func open(_ page: Page) {
        // Pushed, this page goes off screen under its own page (its layer closes): back, the
        // highlight returns to the row that opened it, not to Play.
        lookReturn = "gp-page-\(page)"
        stack.push(page)
    }
    /// A row that opens `page` (open(_:)): its icon, title, summary and a chevron, like a
    /// NavigationLink's row.
    private func pageRow(_ item: Page, icon: Bool = true) -> some View {
        Button { open(item) } label: { pageRowLabel(item, icon: icon) }
    }
    /// A page row's look: icon, title, summary and chevron.
    private func pageRowLabel(_ item: Page, icon: Bool = true) -> some View {
        Group {
            HStack(spacing: 8) {
                Group {
                    if icon {
                        Label { Text(LocalizedStringKey(item.title)).foregroundStyle(Color.primary) } icon: { Image(systemName: item.symbol).foregroundStyle(Color.accentColor) }
                    } else {
                        Text(LocalizedStringKey(item.title)).foregroundStyle(Color.primary)
                    }
                }
                Spacer(minLength: 8)
                // Colors by name: see NewLookLinkRow.
                if let value = summary(item) { Text(value).lineLimit(1).foregroundStyle(Color.secondary) }
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Color(uiColor: .tertiaryLabel))
            }
            .contentShape(Rectangle())
        }
    }
    /// The rows of the details page, in groups. The Desktop entry has no launch options
    /// or library details; a Steam game has its Steam pages.
    private var pageGroups: [[Page]] {
        let launch = entry.usesLaunchOptions || entry.desktop != true
        let steam: [Page] = entry.steamAppID == nil ? (entry.gogProductID != nil ? [.gog] : entry.itchGameID != nil ? [.itch]
                                                      : entry.epicAppName != nil ? [.epic] : entry.eaOfferID != nil ? [.ea] : entry.amazonProductID != nil ? [.amazon] : entry.xboxProductID != nil ? [.xbox] : [])
            : (SteamOwnedLibrary.cloudEnabled ? [.steam, .cloud, .achievements] : [.steam, .achievements])
                + (SteamOwnedLibrary.workshopEnabled && Self.showsWorkshop(entry.steamAppID) ? [.workshop] : [])
        // (game-page-a) the maintainer's pick A, Dec 11: Display, Controls, Fixes; Launch, Library details and Settings
        // files move into Advanced (advancedPageA). env.MADEIRA_GAME_PAGE_A = 0: the groups as before.
        if Self.pageA {
            let more: [Page] = entry.desktop == true ? [.advanced] : [.mods, .advanced]
            return [[.display, .controls, .compatibility], steam, more].filter { !$0.isEmpty }
        }
        let tuning: [Page] = launch ? [.display, .controls, .launch, .compatibility] : [.display, .controls, .compatibility]
        let more: [Page] = entry.desktop == true ? [.advanced] : [.library, .iniFiles, .mods, .advanced]
        return [tuning, steam, more].filter { !$0.isEmpty }
    }
    /// Steam Workshop is offered unless Steam says the game has none
    /// (SteamOwnedGame.workshop; unknown in older caches).
    @MainActor private static func showsWorkshop(_ appID: Int?) -> Bool {
        guard let appID else { return false }
        return SteamOwnedLibrary.shared.game(appID)?.workshop != false
    }
    /// The value a page's row shows, when one setting sums it up.
    private func summary(_ page: Page) -> String? {
        switch page {
        case .display: return entry.metalFXUpscale.map { "\(ResolutionChoices.resolve(entry.resolution)) · MetalFX \($0 == 2 ? "2" : "1.5")×" } ?? ResolutionChoices.resolve(entry.resolution)
        case .controls: return entry.controllerMode == "keys" ? "Keyboard and mouse" : entry.controllerMode == "dinput" ? "XInput and DirectInput" : nil
        case .launch where LibraryEntry.engineChoiceOn && entry.outsideEngine != nil: return entry.outsideEngine?.info.name   // (engine-switch)
        case .launch where LibraryEntry.engineChoiceOn && entry.runsOnWineLinux: return "Wine Linux"   // (engine-choice)
        case .launch: return entry.usesLaunchOptions ? (entry.runsInDesktop ? L("Wine desktop") : L("Directly")) : nil
        case .steam: return entry.startsSteamGameDirectly ? "The game" : "Madeira Dock"
        case .advanced: return Self.pageA ? nil : Self.configSummary(bcd.configText)   // madeira-bcd: the game's own config file
        case .compatibility: return Self.pageA ? (newFixesSummary ?? fixesOnSummary) : nil   // (game-page-a) "2 on"; (fix-toggles) "2 new"
        case .iniFiles:
            let count = GameIniFiles.files(entry.windowsPath).count
            return count == 0 ? nil : count == 1 ? "1 file" : "\(count) files"
        default: return nil
        }
    }

    @ViewBuilder private func page(_ page: Page) -> some View {
        ScrollViewReader { reader in
        Form {
            Group {
            switch page {
            case .display: displayPage
            case .controls: controlsPage
            case .launch: launchPage
            case .compatibility: if Self.pageA { fixesPage } else { compatibilityPage }
            case .steam: steamPage
            case .cloud: if let appID = entry.steamAppID { SteamCloudSection(appID: appID) }
            case .workshop:
                if let appID = entry.steamAppID, appID > 0, appID <= Int(UInt32.max) {
                    SteamWorkshopSections(appID: UInt32(appID), title: entry.title)
                }
            case .gog:
                GOGEntrySection(entry: $entry) { leaving = true; closePage() }
                if let id = entry.gogProductID { GOGCloudSection(appName: id) }
            case .itch: ItchEntrySection(entry: $entry) { leaving = true; closePage() }
            case .achievements: if let appID = entry.steamAppID { SteamAchievementsSection(appID: appID) }
            case .library: libraryPage
            case .iniFiles: GameIniFilesSection(windowsPath: entry.windowsPath, gameFolder: iniGameFolder)
            case .mods: ModsPage(game: modGame)
            case .advanced:
                if Self.pageA { advancedPageATop }
                advancedPage
            case .epic:
                if let appName = entry.epicAppName {
                    EpicEntrySection(entry: $entry) { leaving = true; closePage() }
                    EpicCloudSection(appName: appName)
                }
            case .ea: EAEntrySection(entry: $entry) { leaving = true; closePage() }
            case .amazon: AmazonEntrySection(entry: $entry) { leaving = true; closePage() }
            case .xbox: XboxEntrySection(entry: $entry) { leaving = true; closePage() }
            case .binds:
                // These pages are several Sections: a .toolbar on them is added once per Section and
                // per row, so the bar showed 5 to 7 Resets (the maintainer, 0.2.83; Apple forums thread 762965,
                // "Duplicate bar buttons appear when .toolbar is applied to a Group View"). With
                // PageToolbarOnce the Reset is on the Form below, once.
                if PageToolbarOnce.on {
                    ControllerBindsPage(binds: $entry.controllerBinds, mouseVertical: $entry.padMouseVertical)
                } else {
                    ControllerBindsPage(binds: $entry.controllerBinds, mouseVertical: $entry.padMouseVertical)
                        .toolbar { resetButton(.binds) }
                }
            case .assist:
                if PageToolbarOnce.on {
                    PadAssistPage(settings: $entry.padAssist)
                } else {
                    PadAssistPage(settings: $entry.padAssist).toolbar { resetButton(.assist) }
                }
            case .mouse:
                if PageToolbarOnce.on {
                    MouseSettingsPage(speed: $entry.mouseSpeed, stickSpeed: $entry.stickMouseSpeed,
                                      invertY: $entry.mouseInvertY, swapButtons: $entry.mouseSwapButtons)
                } else {
                    MouseSettingsPage(speed: $entry.mouseSpeed, stickSpeed: $entry.stickMouseSpeed,
                                      invertY: $entry.mouseInvertY, swapButtons: $entry.mouseSwapButtons)
                        .toolbar { resetButton(.mouse) }
                }
            }
            }
            .listRowBackground(homeLook ? LibraryHome.row : nil)
        }
        .modifier(LibraryHomeSubpage(on: homeLook, entry: entry))
        .toolbar {
            if PageToolbarOnce.on, page == .binds || page == .assist || page == .mouse { resetButton(page) }
        }
        // (hunt-pad-popups) The questions and pickers of this page's rows: B closes them, and nothing behind them acts.
        .background { NewLookPopupLayer(shown: HuntPadPopups.on && pageAsks) { closePageAsks() } }
        // (new-look) The page follows the highlight, and is its own layer: the highlight starts on
        // its first row, B goes back to the game page and the highlight returns to that row.
        .padScrollFollow(reader)
        .padLayer("game-\(page)", back: { lookBack() }, page: true)
        // Rows with a NavigationLink (Settings files, Workshop) open through here (pad-pages).
        .modifier(PadPushHost())

        // Advanced › This game's config, opened by the controller (pad-pages; a navigationDestination
        // inside the Form's rows would be ignored).
        .navigationDestination(isPresented: page == .advanced ? $padConfigOpen : .constant(false)) { configEditor }
        }
        .navigationTitle(LocalizedStringKey(page.title)).navigationBarTitleDisplayMode(.inline)
        .padNoSystemFocus()
        // (hunt2-page-save) The game page under this one closed, and saved, when this one was pushed over it. (Leaving Madeira: GamePageFollow.)
        .onAppear { followStored() }
        .onDisappear { keepChanges() }
    }

    /// The Reset button of Controller binds, Gyro aim & turbo and Mouse: what it clears and when it
    /// has nothing to clear.
    @ViewBuilder private func resetButton(_ page: Page) -> some View {
        switch page {
        case .binds:
            Button("Reset") { entry.controllerBinds = nil; entry.padMouseVertical = nil }
                .disabled(entry.controllerBinds == nil && entry.padMouseVertical == nil)
        case .assist:
            Button("Reset") { entry.padAssist = nil }.disabled(entry.padAssist == nil)
        case .mouse:
            Button("Reset") {
                entry.mouseSpeed = nil; entry.stickMouseSpeed = nil
                entry.mouseInvertY = nil; entry.mouseSwapButtons = nil
            }.disabled(!entry.hasMouseSettings)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var displayPage: some View {

        Section {
            // The Windows screen the game renders for (and the Desktop's size).
            // ml1172: this device's choices (ResolutionChoices), grouped.
            let groups = ResolutionChoices.groups()
            let metalFX = ResolutionChoices.metalFX(in: groups)
            Picker("Resolution", selection: $entry.resolution) {
                // Foldables: on a foldable, the default that follows the screen the game starts on.
                if ResolutionChoices.severalScreens || entry.resolution == ResolutionChoices.screenToken {
                    Text("Default for this screen (\(ResolutionChoices.resolve(ResolutionChoices.screenToken).replacingOccurrences(of: "x", with: "×")))")
                        .tag(ResolutionChoices.screenToken)
                }
                if entry.resolution == ResolutionChoices.screen720Token {
                    Text("720 lines on this screen (\(ResolutionChoices.resolve(ResolutionChoices.screen720Token).replacingOccurrences(of: "x", with: "×")))")
                        .tag(ResolutionChoices.screen720Token)
                }
                ForEach(groups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.choices, id: \.value) { Text(ResolutionChoices.gameLabel($0)).tag($0.value) }
                    }
                }
                // The screen's shape at 480 lines, which MetalFX 1.5× brings to 720.
                if let shape = metalFX, entry.metalFXUpscale == 1.5 || entry.resolution == shape.value {
                    Text(shape.label).tag(shape.value)
                }
                // A size none of them has, so the picker never shows a blank choice.
                if entry.resolution != metalFX?.value, let saved = ResolutionChoices.extra(entry.resolution, in: groups, note: "saved") {
                    Text(saved.label).tag(entry.resolution)
                }
            }
            .id(screenRevision)
            .onReceive(NotificationCenter.default.publisher(for: ResolutionChoices.screenChanged).receive(on: RunLoop.main)) { _ in
                screenRevision &+= 1
            }
            // (new-look) The controller: A steps to the next choice (the maintainer, Nov 9: nothing worked in here).
            .padItem("gd-resolution", cornerRadius: 12, inset: -6) { entry.resolution = padNext(groups.flatMap { $0.choices.map(\.value) }, after: entry.resolution) }
            Picker("Aspect & scaling", selection: Binding(get: { entry.displayMode.rawValue }, set: { entry.display = $0 })) {
                ForEach(DisplayMode.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            .padItem("gd-aspect", cornerRadius: 12, inset: -6) { entry.display = padNext(DisplayMode.allCases.map(\.rawValue), after: entry.displayMode.rawValue) }
            if GameOrientation.enabled {
                // (landscape-on-start) The phone turns to landscape when this game starts.
                Picker("Landscape on start", selection: Binding(get: { entry.landscape ?? "app" }, set: { entry.landscape = $0 == "app" ? nil : $0 })) {
                    Text("Use the app setting").tag("app")
                    Text("On").tag("on")
                    Text("Off").tag("off")
                }
                .padItem("gd-landscape", cornerRadius: 12, inset: -6) { let next = padNext(["app", "on", "off"], after: entry.landscape ?? "app"); entry.landscape = next == "app" ? nil : next }
            }
            // Every setting here is the Desktop's too: its programs present through
            // the same path, and its launch applies them like a game's
            // (applyEnvironment, gameConfigText). check-frontend holds the parity.
            if let preset = GraphicsPresets.preset(forSteamAppID: entry.steamAppID) {
                Picker("Graphics", selection: Binding(get: { entry.graphicsPreset ?? "own" }, set: { v in
                    entry.graphicsPreset = v == "own" ? nil : v
                    GraphicsPresets.apply(GraphicsPresets.Tier(rawValue: v), preset: preset, entry: &entry)
                })) {
                    Text("Game's own").tag("own")
                    ForEach(GraphicsPresets.Tier.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                }
                .padItem("gd-graphics", cornerRadius: 12, inset: -6) {
                    let v = padNext(["own"] + GraphicsPresets.Tier.allCases.map(\.rawValue), after: entry.graphicsPreset ?? "own")
                    entry.graphicsPreset = v == "own" ? nil : v
                    GraphicsPresets.apply(GraphicsPresets.Tier(rawValue: v), preset: preset, entry: &entry)
                }
                if let t = entry.graphicsPreset.flatMap(GraphicsPresets.Tier.init(rawValue:)), let line = preset.blurb[t] {
                    Text(line).font(.caption).foregroundStyle(.secondary)
                }
            }
            Picker("MetalFX upscaling", selection: $entry.metalFXUpscale) {
                Text("Off").tag(Double?.none)
                Text("1.5×").tag(Double?.some(1.5))
                Text("2×").tag(Double?.some(2))
            }
            .padItem("gd-metalfx", cornerRadius: 12, inset: -6) { entry.metalFXUpscale = padNext([nil, 1.5, 2] as [Double?], after: entry.metalFXUpscale) }
            Toggle("Frame generation (experimental)", isOn: Binding(get: { entry.frameGeneration ?? false }, set: { entry.frameGeneration = $0 ? true : nil; if $0 { entry.losslessScaling = LosslessScaling.kept(nil); entry.videoFrames = nil } }))
                .padItem("gd-framegen", cornerRadius: 12, inset: -6) { entry.frameGeneration = entry.frameGeneration == true ? nil : true; if entry.frameGeneration == true { entry.losslessScaling = LosslessScaling.kept(nil); entry.videoFrames = nil } }
            if entry.frameGeneration == true {
                Text("Adds a generated frame between real ones. More latency; the FPS limit is ignored.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if VideoFrames.enabled {
                // (hunt-screen-effects) madeira.cfg's own setting shows, and Off stays off
                VideoFramesRows(pictures: entry.frameGeneration == true ? entry.videoFrames ?? 0 : VideoFrames.shown(entry.videoFrames)) { entry.videoFrames = VideoFrames.kept($0); if $0 > 0 { entry.losslessScaling = LosslessScaling.kept(nil) }; if $0 > 0 { entry.frameGeneration = nil } }
            }
            if LosslessScaling.enabled && !entry.runsOnWineLinux {
                LosslessGameRows(frames: LosslessScaling.shown(entry.losslessScaling)) {
                    entry.losslessScaling = LosslessScaling.kept($0)
                    if $0 != nil { entry.frameGeneration = nil; entry.videoFrames = VideoFrames.kept(0) }
                }
            }
            if ScreenEffects.enabled { ScreenEffectsRows(text: entry.screenEffects) { entry.screenEffects = $0 } }
            metalAPIRows
        } header: { Text("Display") } footer: {
            Text("MetalFX renders at the resolution above and upscales it (Direct3D 11 and 12).")
        }
    }

    // MARK: metal-api-menu: MetalVulkan and MetalCL, this game's own choices

    /// metal-api-menu: BOR1NG's MetalVulkan 14.0 and MetalCL 1.4.0 cores (metalvulkan-ios, metalcl-ios) as choices
    /// for this game only: `vulkan = metalvulkan` and `opencl = metalcl` in its own config (GameProfiles.swift),
    /// which madeira_cfg_get reads over madeira.cfg. Each row shows only when this build has the files, or the
    /// game's config already names them. On by default: env.MADEIRA_METAL_API_MENU = 0 in madeira.cfg hides both (0 in this game's config hides them).
    static let metalAPIMenuOn = MadeiraConfig.flag("MADEIRA_METAL_API_MENU")
    static let hasMetalVulkan = GraphicsSettings.bundled("gl/libvulkan_metalvulkan.dylib")
    /// The four files WineProcessBridge.m's madeira_setup_metalcl needs before it turns OpenCL on.
    static let hasMetalCL = ["gl/libMetalCL.dylib", "gl/libMetalCLCompiler.dylib",
                             "opencl/arm64ec-windows/opencl.dll", "opencl/arm64ec-windows/metalcl.dll"].allSatisfy { GraphicsSettings.bundled($0) }

    /// `text` with every `key = ...` line taken out and, for a non-empty value, `key = value` added at the end.
    /// Comments and every other line stay.
    static func metalAPILine(_ key: String, _ value: String, in text: String) -> String {
        var lines = text.components(separatedBy: "\n").filter { raw in
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { return true }
            return t[..<eq].trimmingCharacters(in: .whitespaces) != key
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        if !value.isEmpty { lines.append("\(key) = \(value)") }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    private var metalAPIMenuShown: Bool {
        guard Self.metalAPIMenuOn else { return false }
        let own = MadeiraConfig.parse(bcd.configText)["env.MADEIRA_METAL_API_MENU"]?.trimmingCharacters(in: .whitespaces).lowercased()
        return !["0", "off", "no", "false"].contains(own ?? "")
    }

    /// This game's own value for `key` ("" when its config has no line), and a setter that rewrites only that line.
    private func metalAPIValue(_ key: String) -> Binding<String> {
        Binding(get: { MadeiraConfig.parse(bcd.configText)[key]?.trimmingCharacters(in: .whitespaces) ?? "" }, set: { value in
            // Read the file fresh (Mods writes it directly), not the page's copy.
            let text = Self.metalAPILine(key, value, in: GameProfile(windowsPath: entry.windowsPath).text)
            bcd.configText = text
            GameProfile(windowsPath: entry.windowsPath).text = text
            LogStore.shared.log("[metal-api-menu] \(entry.title): \(value.isEmpty ? "\(key) line taken out" : "\(key) = \(value)") in this game's config")
        })
    }

    @ViewBuilder private var metalAPIRows: some View {
        let vulkan = metalAPIValue("vulkan"), opencl = metalAPIValue("opencl")
        if (metalAPIMenuShown && Self.hasMetalVulkan) || vulkan.wrappedValue == "metalvulkan" {
            let choices: [(String, String)] = [("", L("Automatic")), ("moltenvk", "MoltenVK")]
                + (GraphicsSettings.hasKosmicKrisp || vulkan.wrappedValue == "kosmickrisp" ? [("kosmickrisp", "KosmicKrisp")] : [])
                + [("metalvulkan", "MetalVulkan")]
            Picker(L("Vulkan driver"), selection: vulkan) {
                ForEach(choices, id: \.0) { Text($0.1).tag($0.0) }
                if !choices.contains(where: { $0.0 == vulkan.wrappedValue }) {
                    Text(["off", "0"].contains(vulkan.wrappedValue) ? L("Off") : L("Custom library")).tag(vulkan.wrappedValue)
                }
            }
            .padItem("gd-vulkan", cornerRadius: 12, inset: -6) { vulkan.wrappedValue = padNext(choices.map(\.0), after: vulkan.wrappedValue) }
            switch vulkan.wrappedValue {
            case "": Text(L("Automatic: this game uses the Vulkan driver chosen in Settings › Display and Graphics.")).font(.caption).foregroundStyle(.secondary)
            case "moltenvk": Text(L("64-bit games get Vulkan through MoltenVK, the driver the Zink OpenGL backend also uses.")).font(.caption).foregroundStyle(.secondary)
            case "kosmickrisp": Text(L("Experimental: 64-bit games get Vulkan through Mesa's KosmicKrisp driver. Needs iOS 26 and an A14 chip or newer.")).font(.caption).foregroundStyle(.secondary)
            case "metalvulkan": Text(L("BOR1NG's MoltenVK with ray tracing. New, not tested on devices yet.")).font(.caption).foregroundStyle(.secondary)
            default: EmptyView()
            }
            if vulkan.wrappedValue == "metalvulkan" && !Self.hasMetalVulkan {
                Text(L("MetalVulkan is not in this build (no gl/libvulkan_metalvulkan.dylib), so games get MoltenVK.")).font(.caption).foregroundStyle(.orange)
            }
        }
        if (metalAPIMenuShown && Self.hasMetalCL) || !opencl.wrappedValue.isEmpty {
            let choices: [(String, String)] = [("", L("Off")), ("metalcl", "MetalCL")]
            Picker("OpenCL" as String, selection: opencl) {
                ForEach(choices, id: \.0) { Text($0.1).tag($0.0) }
                if !choices.contains(where: { $0.0 == opencl.wrappedValue }) { Text(opencl.wrappedValue).tag(opencl.wrappedValue) }
            }
            .padItem("gd-opencl", cornerRadius: 12, inset: -6) { opencl.wrappedValue = padNext(choices.map(\.0), after: opencl.wrappedValue) }
            switch opencl.wrappedValue {
            case "": Text(L("Off: games find no OpenCL.")).font(.caption).foregroundStyle(.secondary)
            case "metalcl": Text(L("For x64 games that use OpenCL. New, not tested on devices yet.")).font(.caption).foregroundStyle(.secondary)
            default: Text(L("A value Madeira does not know; games find no OpenCL.")).font(.caption).foregroundStyle(.secondary)
            }
            if opencl.wrappedValue == "metalcl" && !Self.hasMetalCL {
                Text(L("MetalCL is not in this build, so OpenCL stays off.")).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var touchMouseBinding: Binding<Bool?> {
        Binding(get: {
            model.current == entry.id ? model.touchMouseEnabled : entry.touchMouseEnabled
        }, set: { enabled in
            entry.touchMouseEnabled = enabled
            model.setTouchMouseEnabled(enabled, for: entry.id)
        })
    }

    @ViewBuilder private var controlsPage: some View {
        Section("On screen") {
            if GamepadInput.keyboardMouseAvailable {
                ControllerModeChoice(mode: $entry.controllerMode)
                    .padItem("gc-mode", cornerRadius: 12, inset: -6) { entry.controllerMode = padNext([nil, "dinput", "keys"] as [String?], after: entry.controllerMode) }
                if entry.controllerMode == "dinput" {
                    Text("For older games that read the pad through DirectInput.").font(.caption).foregroundStyle(.secondary)
                }
                if entry.controllerMode == "keys" {
                    Text("The pad acts as keyboard and mouse. Change keys in Controller binds.").font(.caption).foregroundStyle(.secondary)
                    pageRow(.binds, icon: false)
                        .padItem("gc-binds", cornerRadius: 12, inset: -6, opens: true) { open(.binds) }
                }
            }
            if GamepadInput.enabled {
                pageRow(.assist, icon: false)
                    .padItem("gc-assist", cornerRadius: 12, inset: -6, opens: true) { open(.assist) }
            }
            pageRow(.mouse, icon: false)
                .padItem("gc-mouse", cornerRadius: 12, inset: -6, opens: true) { open(.mouse) }
            LabeledContent("Control opacity") {
                Slider(value: Binding(get: { entry.controlOpacity ?? 0.7 }, set: { entry.controlOpacity = $0 }), in: 0.15...1)
            }
            .padItem("gc-opacity", cornerRadius: 12, inset: -6, adjust: { by in
                // Left and right: 5% a press, held repeats (pad-pages; only read with PadDpadRows on).
                entry.controlOpacity = min(1, max(0.15, (((entry.controlOpacity ?? 0.7) + Double(by) * 0.05) * 20).rounded() / 20))
            }) {
                entry.controlOpacity = padNext([0.25, 0.4, 0.55, 0.7, 0.85, 1.0], after: ((entry.controlOpacity ?? 0.7) * 20).rounded() / 20)
            }
            LabeledContent("Control size") {
                Slider(value: Binding(get: { entry.controlSize ?? 1 }, set: { entry.controlSize = $0 }), in: 0.5...2)
            }
            .padItem("gc-size", cornerRadius: 12, inset: -6, adjust: { by in
                entry.controlSize = min(2, max(0.5, (((entry.controlSize ?? 1) + Double(by) * 0.05) * 20).rounded() / 20))
            }) {
                entry.controlSize = padNext([0.75, 1.0, 1.25, 1.5, 2.0], after: ((entry.controlSize ?? 1) * 4).rounded() / 4)
            }
            Toggle("Slide between buttons", isOn: $entry.slideBetweenButtons)
                .padToggle("gc-slide", $entry.slideBetweenButtons)
            Picker("Touchscreen mouse", selection: touchMouseBinding) {
                Text("Automatic").tag(nil as Bool?)
                Text("On").tag(true as Bool?)
                Text("Off").tag(false as Bool?)
            }
                .padPicker("gc-touch-mouse", touchMouseBinding, [nil, true, false] as [Bool?])
            Text("Automatic keeps the existing touch settings. On and Off override them immediately.").font(.caption).foregroundStyle(.secondary)
            Text("Edit buttons from the in-game menu.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var launchPage: some View {
        // (engine-choice) Every game has the Engine choice here; env.MADEIRA_ENGINE_CHOICE = 0 goes back to the old rows.
        if LibraryEntry.engineChoiceOn {
            if entry.showsEngineChoice {
                Section { EngineChoiceRows(entry: $entry, padID: "gl-engine") } header: { Text("Engine") }
            }
        } else if entry.showsEngineChoice, entry.isAddedByHand {
            Section {
                Picker("Engine", selection: Binding(get: { entry.engine ?? "ios" }, set: {
                    entry.engine = $0 == "ios" ? nil : $0; model.save(entry)
                })) {
                    Text("Wine iOS").tag("ios")
                    Text("Wine Linux").tag("linux")
                }
                if entry.runsOnWineLinux { LinuxPrefixResetRow(key: entry.wineLinuxCustomKey) }
            } header: { Text("Engine") } footer: {
                Text(entry.runsOnWineLinux
                     ? "Wine Linux (test): the game's folder under C:\\ is mounted read-only in a Linux environment with its own new Linux prefix. Start options below are not used. Madeira has to restart before switching engines."
                     : "Wine iOS is Madeira's own engine.")
            }
        }
        // ml1163: how the program starts. Not for the Desktop entry, nor for a Steam
        // game started through Madeira Dock, whose desktop and command are Dock's:
        // there these choices would do nothing.
        if entry.usesLaunchOptions {
            Section {
                Picker("Start", selection: Binding(get: { entry.runsInDesktop ? "desktop" : "direct" }, set: {
                    entry.launchMode = $0 == "desktop" ? "desktop" : entry.directLaunchMode
                })) {
                    Text("Directly").tag("direct")
                    Text("In the Wine desktop").tag("desktop")
                }
                .padItem("gl-start", cornerRadius: 12, inset: -6) { entry.launchMode = entry.runsInDesktop ? entry.directLaunchMode : "desktop" }
                TextField("Working folder (default: the program's folder)", text: Binding(get: { entry.workingDirectory ?? "" }, set: {
                    entry.workingDirectory = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0
                })).autocorrectionDisabled().textInputAutocapitalization(.never).font(.body.monospaced())
                Toggle("Start Windows services first", isOn: Binding(get: { entry.startServices == true }, set: {
                    entry.startServices = $0 ? true : nil
                }))
                .padItem("gl-services", cornerRadius: 12, inset: -6) { entry.startServices = entry.startServices == true ? nil : true }
            } header: { Text("Launch") } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("The working folder is a C:\\ path. Services are for launchers that need them.")
                    if !entry.runsInDesktop && (entry.isBatch || entry.startServices == true) {
                        // Wine stops with its first process (the ml1163 open risk).
                        Text("A batch file that exits closes the game. Start it in the Wine desktop.")
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        // A Steam game starts with Steam's own launch option through Madeira Dock.
        if entry.desktop != true {
            Section {
                TextField("Launch arguments", text: $entry.arguments.plainLaunchArguments, axis: .vertical)
                    .font(.body.monospaced()).lineLimit(1...4)
                    .autocorrectionDisabled().textInputAutocapitalization(.never).smartPunctuationOff()
                    // Saved as it changes: this page is pushed on the game page, which saves only when it
                    // goes away (and not at all after a Play, `leaving`), so cleared arguments came back.
                    .onChange(of: entry.arguments) { _, _ in model.save(entry) }
                LaunchFlagChips(arguments: $entry.arguments)
                // [battle-net] Battle.net: one button per Blizzard game.
                if BattleNet.enabled, BattleNet.isBattleNet(entry) { BattleNetGameChips(arguments: $entry.arguments) }
                // What the next start runs (ml1163: in the Wine desktop, a batch file or
                // the services batch, what starts the program).
                Text(entry.commandPreview)
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            } header: { Text("Launch arguments") } footer: {
                Text(entry.steamAppID == nil ? L("Passed on every start. Above: the full command.") : L("Steam adds these to the selected launch option on every start."))
            }
        }
    }

    @ViewBuilder private var compatibilityPage: some View {
        if SteamService.offered(entry.steamAppID), entry.desktop != true { SteamServiceSection(windowsPath: entry.windowsPath, title: entry.title) }
        Section {
            Picker(selection: $entry.x87Precision) {
                Text("Automatic").tag(LibraryEntry.X87Precision.automatic)
                Text("Reduced (faster)").tag(LibraryEntry.X87Precision.reduced)
                Text("Full (accurate)").tag(LibraryEntry.X87Precision.full)
            } label: {
                compatLabel(L("x87 precision"), L("Automatic is fast for 32-bit games and accurate for 64-bit ones. Full can halve a 32-bit game's frame rate."))
            }
            .padItem("gx-x87", cornerRadius: 12, inset: -6) { entry.x87Precision = padNext(LibraryEntry.X87Precision.allCases, after: entry.x87Precision) }
            Toggle(isOn: Binding(get: { entry.largeReservations ?? false }, set: { entry.largeReservations = $0 ? true : nil })) {
                compatLabel(L("Large memory reservations"), L("For requests of 64 GB or more. Backs up to 16 GB by default."))
            }
            .padItem("gx-large", cornerRadius: 12, inset: -6) { entry.largeReservations = entry.largeReservations == true ? nil : true }
            // madeira-bcd: AVX, NVIDIA and Wine's C++ runtime are LibraryPrefs, which
            // BCDLaunch exports at every launch (reloadBCD / migrateEntryOptions).
            Toggle(isOn: Binding(get: { bcd.avx }, set: { on in bcd.avx = on; LibraryPrefs.setAVX(on, for: entry.windowsPath) })) {
                compatLabel(L("AVX and AVX2"), L("For games that quit with c000001d"))
            }
            .padItem("gx-avx", cornerRadius: 12, inset: -6) { let on = !bcd.avx; bcd.avx = on; LibraryPrefs.setAVX(on, for: entry.windowsPath) }
            // Exported for this game only when chosen (applyEnvironment).
            Picker("CPU cores reported", selection: Binding(get: { entry.cpuCount ?? 0 }, set: { entry.cpuCount = $0 == 0 ? nil : $0 })) {
                Text("Automatic").tag(0)
                ForEach([1, 2, 4, 6], id: \.self) { Text("\($0)").tag($0) }
            }
            .padItem("gx-cpus", cornerRadius: 12, inset: -6) { let n = padNext([0, 1, 2, 4, 6], after: entry.cpuCount ?? 0); entry.cpuCount = n == 0 ? nil : n }
            // Hidden: an old build's switch the D3D9 path no longer needs. A game that has a limit still exports it, and
            // keeps the picker so it can go back to Application default.
            if entry.anisotropyLimit != nil {
                Picker("D3D9 anisotropic filtering", selection: Binding(get: { entry.anisotropyLimit ?? 0 }, set: { entry.anisotropyLimit = $0 == 0 ? nil : $0 })) {
                    Text("Application default").tag(0)
                    ForEach([1, 2, 4, 8], id: \.self) { Text("Up to \($0)×").tag($0) }
                }
                .padItem("gx-aniso", cornerRadius: 12, inset: -6) { let n = padNext([0, 1, 2, 4, 8], after: entry.anisotropyLimit ?? 0); entry.anisotropyLimit = n == 0 ? nil : n }
            }
            // GPUCards.swift: a chosen card replaces the two NVIDIA switches below.
            Picker(selection: Binding(get: { bcd.gpuCard }, set: { id in bcd.gpuCard = id; LibraryPrefs.setGPUCard(id, for: entry.windowsPath) })) {
                Text("Automatic").tag("")
                ForEach(GPUCards.all, id: \.id) { Text($0.title).tag($0.id) }
            } label: {
                compatLabel("Graphics card the game sees", "For games that refuse this GPU or only run on cards they know")
            }
            .padItem("gx-gpu", cornerRadius: 12, inset: -6) {
                let id = padNext([""] + GPUCards.all.map(\.id), after: bcd.gpuCard); bcd.gpuCard = id; LibraryPrefs.setGPUCard(id, for: entry.windowsPath)
            }
            Group {
                Toggle(isOn: Binding(get: { bcd.nvidia }, set: { on in bcd.nvidia = on; LibraryPrefs.setNvidia(on, for: entry.windowsPath) })) {
                    compatLabel("Report an NVIDIA GPU", "For \"no graphics card\" errors")
                }
                .padItem("gx-nvidia", cornerRadius: 12, when: GPUCards.card(bcd.gpuCard) == nil, inset: -6) {
                    let on = !bcd.nvidia; bcd.nvidia = on; LibraryPrefs.setNvidia(on, for: entry.windowsPath)
                }
                Toggle(isOn: Binding(get: { bcd.olderNvidia }, set: { on in bcd.olderNvidia = on; LibraryPrefs.setOlderNvidia(on, for: entry.windowsPath) })) {
                    compatLabel("Older NVIDIA card (Direct3D 9)", "For older games that crash with this GPU, like Fallout 3 and New Vegas")
                }
                .padItem("gx-oldnvidia", cornerRadius: 12, when: GPUCards.card(bcd.gpuCard) == nil, inset: -6) {
                    let on = !bcd.olderNvidia; bcd.olderNvidia = on; LibraryPrefs.setOlderNvidia(on, for: entry.windowsPath)
                }
            }
            .disabled(GPUCards.card(bcd.gpuCard) != nil)
            Toggle(isOn: Binding(get: { bcd.wineVCRT }, set: { on in bcd.wineVCRT = on; LibraryPrefs.setWineVCRT(on, for: entry.windowsPath) })) {
                compatLabel(L("Wine's C++ runtime"), L("Instead of the game's msvcp/vcruntime"))
            }
            .padItem("gx-vcrt", cornerRadius: 12, inset: -6) { let on = !bcd.wineVCRT; bcd.wineVCRT = on; LibraryPrefs.setWineVCRT(on, for: entry.windowsPath) }
            // Windows language (LibraryPrefs.GameLocale, BCDLaunch.applyGameLocale, WineProcessBridge.m).
            Picker(selection: Binding(get: { bcd.gameLocale }, set: { v in bcd.gameLocale = v; LibraryPrefs.setGameLocale(v, for: entry.windowsPath) })) {
                Text("Automatic").tag(LibraryPrefs.GameLocale?.none)
                ForEach(LibraryPrefs.GameLocale.allCases, id: \.self) { Text(verbatim: $0.name).tag(Optional($0)) }
            } label: {
                compatLabel(L("Windows language"), L("For Japanese and Chinese games whose text shows as squares or gibberish or overlaps, or that do not start"))
            }
            .padItem("gx-locale", cornerRadius: 12, inset: -6) {
                let v = padNext(LibraryPrefs.GameLocale.choices, after: bcd.gameLocale); bcd.gameLocale = v; LibraryPrefs.setGameLocale(v, for: entry.windowsPath)
            }
            // madeira-bcd: MADEIRA_REAL_SUSPEND for this game (BCDLaunch.realSuspend).
            Picker(selection: Binding(get: { bcd.realSuspend.map { $0 ? 1 : 2 } ?? 0 },
                                      set: { v in bcd.realSuspend = v == 0 ? nil : v == 1; LibraryPrefs.setRealSuspend(bcd.realSuspend, for: entry.windowsPath) })) {
                Text("Automatic").tag(0)
                Text("On").tag(1)
                Text("Off").tag(2)
            } label: {
                compatLabel(L("Pause threads fully"), L("For Unity games that crash while loading, like Megabonk. Can make other games freeze"))
            }
            .padItem("gx-suspend", cornerRadius: 12, inset: -6) {
                let v = padNext([0, 1, 2], after: bcd.realSuspend.map { $0 ? 1 : 2 } ?? 0)
                bcd.realSuspend = v == 0 ? nil : v == 1; LibraryPrefs.setRealSuspend(bcd.realSuspend, for: entry.windowsPath)
            }
            // Fastsync-only switches: shown for every game, usable only while
            // Settings › Sync engine is Fastsync.
            Group {
                Toggle("Fast synchronization", isOn: Binding(get: { entry.fastSync ?? true }, set: { entry.fastSync = $0 }))
                    .padItem("gx-fastsync", cornerRadius: 12, when: syncEngine == .fastsync, inset: -6) { entry.fastSync = !(entry.fastSync ?? true) }
                Toggle("Fast semaphore waits (experimental)",
                       isOn: Binding(get: { entry.semaphoreFastPath ?? false }, set: { entry.semaphoreFastPath = $0 }))
                    .padItem("gx-semaphore", cornerRadius: 12, when: syncEngine == .fastsync, inset: -6) { entry.semaphoreFastPath = !(entry.semaphoreFastPath ?? false) }
            }
            .disabled(syncEngine != .fastsync)
            if syncEngine != .fastsync {
                Text("Choose Fastsync in Settings › Memory & sync to use these.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text("Compatibility & performance") } footer: {
            Text("Applies at the next launch.")
        }
    }
    // MARK: (game-page-a) the maintainer's pick A, Dec 11 2026 (app-redesign/game-page-autofix)

    /// One short list: Display, Controls, Fixes, the store, Mods, Advanced. Compatibility becomes Fixes, each switch
    /// named by the problem it fixes; Launch, Library details and Settings files are rows in Advanced; under Play,
    /// "Madeira fixed something" with Undo when auto-fix changed the game by itself (AutoTune.selfNote).
    /// env.MADEIRA_GAME_PAGE_A = 0: the page as in build 201.
    static let pageA = MadeiraConfig.flag("MADEIRA_GAME_PAGE_A")

    /// Fixes' row value: how many of its switches are on, and the auto-fix lines when there are any.
    private var fixesOnSummary: String? {
        let n = [bcd.avx, bcd.nvidia, bcd.olderNvidia, bcd.wineVCRT, bcd.gameLocale != nil, bcd.realSuspend == true,
                 entry.largeReservations == true, !AutoTune.addedLines(entry.windowsPath).isEmpty].filter { $0 }.count
        return n == 0 ? nil : String(format: L("%d on"), n)
    }

    /// The problem first, in the player's words; the setting's own name under it.
    private func fixLabel(_ problem: String, _ setting: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(problem)
            Text(setting).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Under Play: what auto-fix changed by itself, with Undo, and whether Madeira has a setup of its own for this game.
    @ViewBuilder var gamePageACard: some View {
        let _ = fixBump
        newFixesCard
        if entry.desktop != true, let rule = AutoTune.selfNote(entry.windowsPath) {
            VStack(alignment: .leading, spacing: 8) {
                Label(L("Madeira fixed something"), systemImage: "wand.and.stars").font(.headline)
                Text(rule.reason + " " + L("Madeira changed this game's settings for the next start, and keeps the change only if it helps."))
                    .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button { undoSelfFix() } label: { Text(L("Undo")).frame(maxWidth: .infinity) }
                        .padItem("gp-autofix-undo", cornerRadius: 12, inset: -4) { undoSelfFix() }
                    Button { AutoTune.clearSelfNote(entry.windowsPath); fixBump += 1 } label: { Text(L("OK")).frame(maxWidth: .infinity) }
                        .padItem("gp-autofix-ok", cornerRadius: 12, inset: -4) { AutoTune.clearSelfNote(entry.windowsPath); fixBump += 1 }
                }
                .buttonStyle(.bordered)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading).newLookCard()
        }
        if entry.desktop != true, let rec = recommended, rec.id != GameRecommendations.standard.id {
            Label(L("Set up by Madeira for this game"), systemImage: "checkmark.seal.fill")
                .font(.footnote.weight(.semibold)).foregroundStyle(.green)
        }
    }
    // MARK: (fix-toggles) the maintainer, Dec 19 2026: new per-game fixes as plain-words switches (GameFixToggles.swift)

    /// The fixes written for this game that this build has. env.MADEIRA_FIX_TOGGLES = 0: none.
    private var newFixes: [GameFixToggles.Fix] {
        guard GameFixToggles.enabled, entry.desktop != true else { return [] }
        return GameFixToggles.fixes(title: entry.title, exe: entry.launchRelativePath, steamAppID: entry.steamAppID)
    }
    /// Fixes' row value while some are new: "2 new".
    private var newFixesSummary: String? {
        let n = GameFixToggles.unseen(newFixes, windowsPath: entry.windowsPath).count
        return n == 0 ? nil : String(format: L("%d new"), n)
    }
    /// Under Play: the game has fixes the player hasn't looked at yet. Opening Fixes hides it.
    @ViewBuilder private var newFixesCard: some View {
        let fresh = GameFixToggles.unseen(newFixes, windowsPath: entry.windowsPath)
        if !fresh.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label(fresh.count == 1 ? L("1 new fix for this game") : String(format: L("%d new fixes for this game"), fresh.count),
                      systemImage: "sparkles").font(.headline)
                Text(String(format: L("Made for problems players had with %@. Try one if the game doesn't start or crashes."), entry.title))
                    .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button { open(.compatibility) } label: { Text(L("See fixes")).frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .padItem("gp-newfix-see", cornerRadius: 12, inset: -4) { open(.compatibility) }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading).newLookCard()
        }
    }
    /// One new fix's switch: the problem, what it does, the build it came in, and "Testing" until it is proven.
    private func newFixLabel(_ fix: GameFixToggles.Fix) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L(fix.title))
            Text(L(fix.note)).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(String(format: L("Added in build %d"), fix.build)).foregroundStyle(Color.accentColor)
                if !fix.proven { Text(L("Testing")).foregroundStyle(.orange) }
            }
            .font(.caption2.weight(.semibold))
        }
    }
    private func setNewFix(_ on: Bool, _ fix: GameFixToggles.Fix) {
        GameFixToggles.set(on, fix, windowsPath: entry.windowsPath, title: entry.title)
        reloadBCD()
        fixBump += 1
    }
    /// Fixes' first section. Shown only when this build has a fix written for this game.
    @ViewBuilder private var newFixesSection: some View {
        let fixes = newFixes
        if !fixes.isEmpty {
            Section {
                ForEach(fixes) { fix in
                    let on = GameFixToggles.isOn(fix, in: GameProfile(windowsPath: entry.windowsPath).text)
                    Toggle(isOn: Binding(get: { on }, set: { setNewFix($0, fix) })) { newFixLabel(fix) }
                        .padItem("gx-newfix-\(fix.id)", cornerRadius: 12, inset: -6) { setNewFix(!on, fix) }
                }
            } header: { Text(L("New fixes for this game")) } footer: {
                Text(L(GetHelp.reportButton ? "Turn on one at a time, then press Play. Turn it off to undo. If it doesn't help, tap Report after the next start." : "Turn on one at a time, then press Play. Turn it off to undo. If it doesn't help, tap Get Help after the next start."))
            }
            .onAppear {
                GameFixToggles.markSeen(fixes, windowsPath: entry.windowsPath)
                fixBump += 1
            }
        }
    }

    private func undoSelfFix() {
        AutoTune.undoAutoFix(windowsPath: entry.windowsPath, title: entry.title)
        reloadBCD()
        fixBump += 1
    }

    /// Advanced's first rows: the pages that left the main list (Launch, Library details, Settings files).
    @ViewBuilder private var advancedPageATop: some View {
        let launch = entry.usesLaunchOptions || entry.desktop != true
        let moved: [Page] = (launch ? [.launch] : []) + (entry.desktop == true ? [] : [.library, .iniFiles])
        if !moved.isEmpty {
            Section {
                ForEach(moved, id: \.self) { item in
                    NewLookLinkRow(id: "ga-page-\(item)", title: L(item.title), note: item.blurb, value: summary(item),
                                   action: { open(item) }) {
                        NewLookBadge(symbol: item.symbol, color: Self.lookColor(item))
                    }
                }
            } header: { Text(L("How it starts and its files")) }
        }
    }

    /// Fixes (was Compatibility): automatic fixes first, then each switch named by the problem it is for, then the
    /// performance and hardware choices, then Reset. Same storage and bindings as compatibilityPage.
    @ViewBuilder private var fixesPage: some View {
        let _ = fixBump
        newFixesSection
        if SteamService.offered(entry.steamAppID), entry.desktop != true { SteamServiceSection(windowsPath: entry.windowsPath, title: entry.title) }
        if AutoTune.enabled, AutoTune.selfOn, entry.desktop != true {
            Section {
                Toggle(isOn: Binding(get: { AutoTune.selfEnabled(entry.windowsPath) },
                                     set: { on in AutoTune.setSelfEnabled(on, entry.windowsPath); fixBump += 1 })) {
                    fixLabel(L("Fix this game automatically"),
                             L("When the game fails the same way twice, Madeira tries the fix it knows for that at the next start, and keeps it only if it helped."))
                }
                .padItem("gx-autoself", cornerRadius: 12, inset: -6) {
                    AutoTune.setSelfEnabled(!AutoTune.selfEnabled(entry.windowsPath), entry.windowsPath); fixBump += 1
                }
            }
        }
        if GetHelp.enabled, AutoTune.enabled, MadeiraConfig.flag("MADEIRA_AUTO_FIX_BUTTON"), entry.desktop != true {
            AutoFixSection(windowsPath: entry.windowsPath, title: entry.title) { reloadBCD(); fixBump += 1 }
        }
        Section {
            Toggle(isOn: Binding(get: { bcd.avx }, set: { on in bcd.avx = on; LibraryPrefs.setAVX(on, for: entry.windowsPath) })) {
                fixLabel(L("Closes with error c000001d"), L("AVX and AVX2"))
            }
            .padItem("gx-avx", cornerRadius: 12, inset: -6) { let on = !bcd.avx; bcd.avx = on; LibraryPrefs.setAVX(on, for: entry.windowsPath) }
            Group {
                Toggle(isOn: Binding(get: { bcd.nvidia }, set: { on in bcd.nvidia = on; LibraryPrefs.setNvidia(on, for: entry.windowsPath) })) {
                    fixLabel(L("Says there is no graphics card"), L("Report an NVIDIA GPU"))
                }
                .padItem("gx-nvidia", cornerRadius: 12, when: GPUCards.card(bcd.gpuCard) == nil, inset: -6) {
                    let on = !bcd.nvidia; bcd.nvidia = on; LibraryPrefs.setNvidia(on, for: entry.windowsPath)
                }
                Toggle(isOn: Binding(get: { bcd.olderNvidia }, set: { on in bcd.olderNvidia = on; LibraryPrefs.setOlderNvidia(on, for: entry.windowsPath) })) {
                    fixLabel(L("An older DirectX 9 game crashes, like Fallout 3"), L("Older NVIDIA card (Direct3D 9)"))
                }
                .padItem("gx-oldnvidia", cornerRadius: 12, when: GPUCards.card(bcd.gpuCard) == nil, inset: -6) {
                    let on = !bcd.olderNvidia; bcd.olderNvidia = on; LibraryPrefs.setOlderNvidia(on, for: entry.windowsPath)
                }
            }
            .disabled(GPUCards.card(bcd.gpuCard) != nil)
            Toggle(isOn: Binding(get: { bcd.wineVCRT }, set: { on in bcd.wineVCRT = on; LibraryPrefs.setWineVCRT(on, for: entry.windowsPath) })) {
                fixLabel(L("Error about msvcp or the C++ runtime"), L("Wine's C++ runtime"))
            }
            .padItem("gx-vcrt", cornerRadius: 12, inset: -6) { let on = !bcd.wineVCRT; bcd.wineVCRT = on; LibraryPrefs.setWineVCRT(on, for: entry.windowsPath) }
            Picker(selection: Binding(get: { bcd.gameLocale }, set: { v in bcd.gameLocale = v; LibraryPrefs.setGameLocale(v, for: entry.windowsPath) })) {
                Text("Automatic").tag(LibraryPrefs.GameLocale?.none)
                ForEach(LibraryPrefs.GameLocale.allCases, id: \.self) { Text(verbatim: $0.name).tag(Optional($0)) }
            } label: {
                fixLabel(L("Text shows as squares or gibberish, or overlaps"), L("Windows language"))
            }
            .padItem("gx-locale", cornerRadius: 12, inset: -6) {
                let v = padNext(LibraryPrefs.GameLocale.choices, after: bcd.gameLocale); bcd.gameLocale = v; LibraryPrefs.setGameLocale(v, for: entry.windowsPath)
            }
            Picker(selection: Binding(get: { bcd.realSuspend.map { $0 ? 1 : 2 } ?? 0 },
                                      set: { v in bcd.realSuspend = v == 0 ? nil : v == 1; LibraryPrefs.setRealSuspend(bcd.realSuspend, for: entry.windowsPath) })) {
                Text("Automatic").tag(0)
                Text("On").tag(1)
                Text("Off").tag(2)
            } label: {
                fixLabel(L("A Unity game crashes while loading"), L("Pause threads fully. Can make other games freeze"))
            }
            .padItem("gx-suspend", cornerRadius: 12, inset: -6) {
                let v = padNext([0, 1, 2], after: bcd.realSuspend.map { $0 ? 1 : 2 } ?? 0)
                bcd.realSuspend = v == 0 ? nil : v == 1; LibraryPrefs.setRealSuspend(bcd.realSuspend, for: entry.windowsPath)
            }
            Toggle(isOn: Binding(get: { entry.largeReservations ?? false }, set: { entry.largeReservations = $0 ? true : nil })) {
                fixLabel(L("Crashes asking for a lot of memory (64 GB or more)"), L("Large memory reservations"))
            }
            .padItem("gx-large", cornerRadius: 12, inset: -6) { entry.largeReservations = entry.largeReservations == true ? nil : true }
        } header: { Text(L("Turn on only if you see this")) } footer: {
            Text(L("Madeira already set this game up. Each switch applies at the next start."))
        }
        Section {
            Picker(selection: $entry.x87Precision) {
                Text("Automatic").tag(LibraryEntry.X87Precision.automatic)
                Text("Reduced (faster)").tag(LibraryEntry.X87Precision.reduced)
                Text("Full (accurate)").tag(LibraryEntry.X87Precision.full)
            } label: {
                compatLabel(L("x87 precision"), L("Automatic is fast for 32-bit games and accurate for 64-bit ones. Full can halve a 32-bit game's frame rate."))
            }
            .padItem("gx-x87", cornerRadius: 12, inset: -6) { entry.x87Precision = padNext(LibraryEntry.X87Precision.allCases, after: entry.x87Precision) }
            Picker("CPU cores reported", selection: Binding(get: { entry.cpuCount ?? 0 }, set: { entry.cpuCount = $0 == 0 ? nil : $0 })) {
                Text("Automatic").tag(0)
                ForEach([1, 2, 4, 6], id: \.self) { Text("\($0)").tag($0) }
            }
            .padItem("gx-cpus", cornerRadius: 12, inset: -6) { let n = padNext([0, 1, 2, 4, 6], after: entry.cpuCount ?? 0); entry.cpuCount = n == 0 ? nil : n }
            Picker(selection: Binding(get: { bcd.gpuCard }, set: { id in bcd.gpuCard = id; LibraryPrefs.setGPUCard(id, for: entry.windowsPath) })) {
                Text("Automatic").tag("")
                ForEach(GPUCards.all, id: \.id) { Text($0.title).tag($0.id) }
            } label: {
                compatLabel("Graphics card the game sees", "For games that refuse this GPU or only run on cards they know")
            }
            .padItem("gx-gpu", cornerRadius: 12, inset: -6) {
                let id = padNext([""] + GPUCards.all.map(\.id), after: bcd.gpuCard); bcd.gpuCard = id; LibraryPrefs.setGPUCard(id, for: entry.windowsPath)
            }
            if entry.anisotropyLimit != nil {
                Picker("D3D9 anisotropic filtering", selection: Binding(get: { entry.anisotropyLimit ?? 0 }, set: { entry.anisotropyLimit = $0 == 0 ? nil : $0 })) {
                    Text("Application default").tag(0)
                    ForEach([1, 2, 4, 8], id: \.self) { Text("Up to \($0)×").tag($0) }
                }
                .padItem("gx-aniso", cornerRadius: 12, inset: -6) { let n = padNext([0, 1, 2, 4, 8], after: entry.anisotropyLimit ?? 0); entry.anisotropyLimit = n == 0 ? nil : n }
            }
            Group {
                Toggle("Fast synchronization", isOn: Binding(get: { entry.fastSync ?? true }, set: { entry.fastSync = $0 }))
                    .padItem("gx-fastsync", cornerRadius: 12, when: syncEngine == .fastsync, inset: -6) { entry.fastSync = !(entry.fastSync ?? true) }
                Toggle("Fast semaphore waits (experimental)",
                       isOn: Binding(get: { entry.semaphoreFastPath ?? false }, set: { entry.semaphoreFastPath = $0 }))
                    .padItem("gx-semaphore", cornerRadius: 12, when: syncEngine == .fastsync, inset: -6) { entry.semaphoreFastPath = !(entry.semaphoreFastPath ?? false) }
            }
            .disabled(syncEngine != .fastsync)
        } header: { Text(L("Performance and hardware")) } footer: {
            if syncEngine != .fastsync { Text("Choose Fastsync in Settings › Memory & sync to use these.") }
        }
        Section {
            Button(L("Reset to Madeira's setup"), systemImage: "arrow.counterclockwise") { confirmResetFixes = true }
                .padItem("gx-reset", cornerRadius: 12, inset: -6) { confirmResetFixes = true }
                .confirmationDialog(GameRecommendations.question(recommended, desktop: entry.desktop == true),
                                    isPresented: $confirmResetFixes, titleVisibility: .visible) {
                    Button("Reset", role: .destructive) { resetToRecommended(); fixBump += 1 }
                }
        } footer: {
            Text(GameRecommendations.note(recommended, desktop: entry.desktop == true))
        }
    }

    private func compatLabel(_ title: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var steamPage: some View {
        // A Steam game's start, update, repair and Uninstall (SteamGames.swift).
        if entry.steamAppID != nil {
            SteamEntrySection(entry: $entry) { leaving = true; closePage() }
            Section {
                Text(entry.launchWindowsPath).font(.caption.monospaced()).textSelection(.enabled)
                if entry.startsSteamGameDirectly, !entry.launchArguments.isEmpty {
                    Text(entry.launchArguments).font(.caption.monospaced()).textSelection(.enabled)
                }
            } header: { Text("Executable") }
            if model.entries.contains(where: { $0.id == entry.id }), BatchMove.movable(entry) { GameMoveSection(entry: $entry) }
        }
    }

    /// (remove-dialog-here, Nov 25 2026) Remove from library sits on the game's Library details page,
    /// which is pushed over the game page, but its question was attached to the game page under it.
    /// SwiftUI shows a confirmation dialog only from a view on screen, so nothing came up: the maintainer,
    /// iPhone 0.2.101 (horizon-launcher), about 20 taps on the row, 22:21:56 to 22:22:10, and no
    /// question and no removal. The question now hangs off the button itself, as Apply Shared Setup's
    /// and Reset to Recommended's already do. env.MADEIRA_REMOVE_DIALOG_HERE = 0: as 0.2.101.
    static let removeHere = MadeiraConfig.flag("MADEIRA_REMOVE_DIALOG_HERE")
    /// Localized as before (a LocalizedStringKey, as the literal was).
    static var removeQuestion: LocalizedStringKey { "Remove this library entry? Your executable and saves stay in drive_c." }
    private var removeButton: some View {
        Button("Remove", role: .destructive) {
            LogStore.shared.log("[library] removed \(entry.title) from the library")
            // (storage-screen) The switches under the Remove row: the program's folder and/or its saves go first.
            // Nothing is removed from the library if that fails (a game is running, the folder is locked).
            if removeFilesShown && (removeFiles || removeSaves) {
                let files = removeFiles, saves = removeSaves, gone = entry
                Task { @MainActor in
                    if let why = await StorageModel.shared.removeProgramFiles(gone, files: files, saves: saves) { error = why; return }
                    leaving = true; model.remove(entry.id); closePage()
                }
            } else {
                leaving = true; model.remove(entry.id); closePage()
            }
        }
    }
    /// (storage-screen) The two switches show for a program added by hand (no store record behind it).
    private var removeFilesShown: Bool {
        StorageUsage.removeFilesEnabled && entry.steamAppID == nil && entry.gogProductID == nil && entry.itchGameID == nil && entry.epicAppName == nil && entry.eaOfferID == nil
            && entry.amazonProductID == nil && StorageModel.xboxKey(entry) == nil && StorageModel.gameJoltKey(entry) == nil
    }

    @ViewBuilder private var libraryPage: some View {
        if entry.desktop != true { Section("Library details") {
            TextField("Title", text: $entry.title)
            Button("Find on Steam", systemImage: "magnifyingglass") { findCover = true }
                .padItem("gb-find", cornerRadius: 12, inset: -6) { findCover = true }
            Button("Choose cover image", systemImage: "photo") { importCover = true }
                .padItem("gb-cover", cornerRadius: 12, inset: -6) { importCover = true }
            if StoreArt.launcher(entry) != nil {
                // [store-art] A store's app: back from a chosen picture, or a Steam match, to the store's own.
                if entry.coverFile != nil || entry.steamID != nil {
                    Button(L("Use Store Picture")) { entry.coverFile = nil; entry.steamID = nil }
                        .padItem("gb-art", cornerRadius: 12, inset: -6) { entry.coverFile = nil; entry.steamID = nil }
                }
            } else if entry.coverFile != nil {
                Button((entry.steamAppID ?? entry.steamID) != nil ? L("Use Steam artwork") : L("Remove cover image")) { entry.coverFile = nil }
                    .padItem("gb-art", cornerRadius: 12, inset: -6) { entry.coverFile = nil }
            }
        } }
        // A link that starts this game from a Home Screen icon (SavesAndShortcuts.swift).
        if entry.desktop != true {
            Section {
                Button {
                    UIPasteboard.general.string = ShortcutRouter.link(for: entry.windowsPath)
                    copiedLink = true
                } label: {
                    Label(copiedLink ? L("Link copied") : L("Copy Home Screen shortcut link"),
                          systemImage: copiedLink ? "checkmark" : "link")
                }
                .padRow("gb-home-link") {
                    UIPasteboard.general.string = ShortcutRouter.link(for: entry.windowsPath)
                    copiedLink = true
                }
            } header: { Text("Home Screen") } footer: {
                Text("Shortcuts › Open URLs › paste › Add to Home Screen.")
            }
        }
        if entry.steamAppID == nil && entry.desktop != true {
            Section("Executable") { Text(entry.windowsPath).font(.caption.monospaced()).textSelection(.enabled) }
            if model.entries.contains(where: { $0.id == entry.id }), BatchMove.movable(entry) { GameMoveSection(entry: $entry) }
            // Hidden only while the game's store page shows its own Uninstall (same condition as EpicEntrySection,
            // GOGEntrySection, ItchEntrySection, EAEntrySection, AmazonEntrySection: installed record, no download running); this button did
            // nothing there (cause unproven). A stale or missing record, or a manual game, keeps the button.
            // MADEIRA_HIDE_STORE_REMOVE=0 shows it for all.
            let storeUninstall: Bool = {
                if let app = entry.epicAppName { return EpicLibrary.shared.installed[app] != nil && EpicLibrary.shared.downloads[app] == nil }
                if let id = entry.gogProductID { return GOGLibrary.shared.installed[id] != nil && GOGLibrary.shared.downloads[id] == nil }
                if let id = entry.itchGameID { return ItchLibrary.shared.installed[id] != nil && ItchLibrary.shared.downloads[id] == nil }
                if let id = entry.eaOfferID { return EALibrary.shared.installed[id] != nil && EALibrary.shared.downloads[id] == nil }
                if let id = entry.amazonProductID { return AmazonLibrary.shared.installed[id] != nil && AmazonLibrary.shared.downloads[id] == nil }
                return false
            }()
            if !(storeUninstall && MadeiraConfig.flag("MADEIRA_HIDE_STORE_REMOVE")) {
                Section {
                    if removeFilesShown {
                        Toggle("Also delete the program's folder", isOn: $removeFiles).padToggle("gb-remove-files", $removeFiles)
                        Toggle("Also delete saves and settings", isOn: $removeSaves).padToggle("gb-remove-saves", $removeSaves)
                    }
                    Button("Remove from library", role: .destructive) { remove = true }.padItem("gb-remove", cornerRadius: 12, inset: -6) { remove = true }
                        // (remove-dialog-here) The question hangs off the button, on this page.
                        .confirmationDialog(Self.removeQuestion, isPresented: Self.removeHere ? $remove : .constant(false), titleVisibility: .visible) {
                            removeButton
                        }
                        .background { NewLookPopupLayer(shown: HuntPadPopups.on && remove) { remove = false } }   // (hunt-pad-popups)
                } footer: {
                    if removeFilesShown { Text("Off: only the library entry goes, and your files and saves stay in drive_c. A folder shared with another game is never deleted.") }
                }
            }
        }
        if let error { Section { Text(error).foregroundStyle(.red) } }
    }

    /// (copy-settings-real) What Copy Settings puts on the clipboard: the game's own config
    /// file (the lines Advanced › This game's config edits), its launch arguments and its
    /// switches. Before, it copied `entry.config`, which migrateEntryOptions empties the first
    /// time the page opens, so it nearly always copied "# Default configuration".
    /// env.MADEIRA_COPY_SETTINGS_REAL = 0: the old copy.
    private var copiedSettings: String {
        guard MadeiraConfig.flag("MADEIRA_COPY_SETTINGS_REAL") else {
            let configText = entry.config ?? ""
            return configText.isEmpty ? "# Default configuration" : configText
        }
        var lines = ["# \(entry.title) settings (\(BuildStamp.text))"]
        let arguments = entry.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        if !arguments.isEmpty { lines.append("# Launch arguments: \(arguments)") }
        var switches: [String] = []
        if bcd.avx { switches.append("AVX") }
        // A chosen card replaces both NVIDIA switches (the page ignores them then).
        if bcd.gpuCard.isEmpty, bcd.nvidia { switches.append("Report an NVIDIA GPU") }
        if bcd.gpuCard.isEmpty, bcd.olderNvidia { switches.append("Older NVIDIA card") }
        if !bcd.gpuCard.isEmpty { switches.append("Graphics card: \(bcd.gpuCard)") }
        if bcd.wineVCRT { switches.append("Wine's C++ runtime") }
        if let locale = bcd.gameLocale { switches.append("Windows language: \(locale.rawValue)") }
        if !switches.isEmpty { lines.append("# Switches on: " + switches.joined(separator: ", ")) }
        let config = bcd.configText.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append(config.isEmpty ? "# No config lines of its own" : config)
        return lines.joined(separator: "\n") + "\n"
    }

    /// (find-on-steam-keep-name) Find on Steam takes Steam's name only while the title is still the
    /// one Madeira made from the program's file name (or empty): a name the player typed stays.
    /// env.MADEIRA_FIND_STEAM_KEEP_NAME = 0 always takes Steam's name, as before.
    private var renamesFromSteam: Bool {
        guard MadeiraConfig.flag("MADEIRA_FIND_STEAM_KEEP_NAME") else { return true }
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let made = URL(fileURLWithPath: entry.relativePath).deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_", with: " ")
        return title.isEmpty || title.caseInsensitiveCompare(made) == .orderedSame
    }

    /// The game's folder under drive_c, where Settings files looks for .ini files.
    private var iniGameFolder: String {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: LibraryModel.drive.appendingPathComponent(entry.relativePath).path, isDirectory: &isDirectory)
        return GameIniFiles.gameFolder(relativePath: entry.relativePath, isDirectory: exists && isDirectory.boolValue)
    }

    /// What Mods (ModsView.swift) works on: the game's folder, its program, drive_c (for
    /// plugins.txt and Fallout.ini) and the game's own config (the BepInEx line).
    private var modGame: ModGame {
        let folder = iniGameFolder
        let launch = entry.launchRelativePath
        let program = !folder.isEmpty && launch.hasPrefix(folder + "/") ? String(launch.dropFirst(folder.count + 1)) : nil
        let gameFolder = folder.isEmpty ? LibraryModel.drive : LibraryModel.drive.appendingPathComponent(folder, isDirectory: true)
        let windowsPath = entry.windowsPath
        return ModGame(id: entry.id.uuidString, gameFolder: gameFolder, drive: LibraryModel.drive, program: program,
                       bethesda: BethesdaGame.detect(steamAppID: entry.steamAppID, program: program.map { ($0 as NSString).lastPathComponent },
                                                     gameFolder: gameFolder),
                       readConfig: { GameProfile(windowsPath: windowsPath).text },
                       writeConfig: { GameProfile(windowsPath: windowsPath).text = $0 },
                       steamAppID: entry.runsOnWineLinux ? nil : entry.steamAppID, screen: ResolutionChoices.effective(entry.resolution))
    }

    /// Advanced › This game's config: the editor, for the row's link and for the controller.
    private var configEditor: some View {
        LibraryGameConfigEditor(text: Binding(get: { bcd.configText }, set: { text in
            bcd.configText = text
            GameProfile(windowsPath: entry.windowsPath).text = text
        }), rowFill: homeLook ? LibraryHome.row : nil)
        .modifier(LibraryHomeSubpage(on: homeLook, entry: entry))
        .onDisappear { reloadBCD() }
        .padSettingsSubpage()
    }

    @ViewBuilder private var advancedPage: some View {

        Section {
            Toggle("Live logs", isOn: $entry.liveLogs)
                .padItem("ga-live", cornerRadius: 12, inset: -6) { entry.liveLogs.toggle() }
            // madeira-bcd: this game's config is its own GameProfiles.swift file
            // (Application Support/GameConfigs/<hash>.cfg), the file every launch of
            // the game exports as MADEIRA_CFG_GAME. Lines an entry saved in upstream's
            // `config` field are moved into it when the page opens (migrateEntryOptions).
            NavigationLink {
                configEditor
            } label: {
                LabeledContent("This game's config", value: Self.configSummary(bcd.configText))
            }
            // A and D-pad right open it (pad-pages): pushed through padConfigOpen (Form root).
            .padRow("ga-config", opens: true) { padConfigOpen = true }
        } header: { Text("Advanced") } footer: {
            Text("Per-game madeira.cfg lines; they override the global file.")
        }
        // (debug-logging) Test bundle only (com.willfaust.madeora.test): a level that writes plain logging lines into
        // this game's own config and takes exactly those lines out again; Copy debug info puts the game, build, level
        // and config on the clipboard. Not shown in a release build. English only, like the other developer rows.
        if DebugLogging.available {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: "Debug logging")
                    Picker(selection: debugLevel) {
                        ForEach(DebugLogging.Level.allCases) { Text(verbatim: $0.title).tag($0) }
                    } label: { Text(verbatim: "Debug logging") }
                        .pickerStyle(.segmented).labelsHidden()
                    Text(verbatim: debugLevel.wrappedValue.summary).font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    UIPasteboard.general.string = DebugLogging.debugInfo(title: entry.title, windowsPath: entry.windowsPath, recommended: recommended?.fileText)
                    LogStore.shared.log("[debug-log] debug info copied for \(entry.title)")
                    debugCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { debugCopied = false }
                } label: {
                    Label { Text(verbatim: debugCopied ? "Copied" : "Copy debug info") }
                        icon: { Image(systemName: debugCopied ? "checkmark" : "doc.on.clipboard") }
                }
                DebugShareGameLogsButton(entry: entry)
                DebugResetButton(entry: entry) { reloadBCD() }
            } footer: {
                Text(verbatim: "Test build only. A level adds plain env lines to This game's config (never madeira.cfg); changing it or choosing Off removes exactly those lines. Applies at the next start. Copy debug info copies the game, build, level, how this config differs from Madeira's Recommended settings, and the config. Share this game's logs zips only this game's last run and its config. Reset to clean state removes the Debug logging lines and the lines Get Help added.")
            }
        }
        // (crash-debug-row) Every other build: one switch, Crash debug, for this game only. It writes the same
        // lines as the test build's "Crash" level (DebugLogging.Level.crash) and Off takes them out again.
        if !DebugLogging.available {
            Section {
                Toggle(isOn: crashDebug) { Text(verbatim: "Crash debug") }
                    .padItem("ga-crash-debug", cornerRadius: 12, inset: -6) { crashDebug.wrappedValue.toggle() }
            } footer: {
                Text(verbatim: "For a game that crashes: turn this on, start the game and play until it crashes, then tap Share Logs below and send that file. While it is on, the log also lists the files the game loads and the errors it hits, so the game can run slower and the log gets bigger. Turn it off when you are done. Takes effect the next time you start the game.")
            }
        }
        // (get-help) While lines Get Help added are in this game's config (GetHelpView.swift).
        if GetHelp.enabled {
            GetHelpUndoSection(windowsPath: entry.windowsPath, title: entry.title) { reloadBCD() }
            if AutoTune.enabled && MadeiraConfig.flag("MADEIRA_AUTO_FIX_BUTTON"), !Self.pageA {
                AutoFixSection(windowsPath: entry.windowsPath, title: entry.title) { reloadBCD() }   // (auto-fix; game-page-a: on Fixes)
            }
            if GetHelp.key != nil { GetHelpWorksSection(entry: entry) }
        }
        // (compat-report) Discord: a one-tap copy of #game-compatibility's report format. Here and not in
        // Game details' last group, which stays short with Uninstall on its own. env.MADEIRA_COMPAT_REPORT = 0 hides it.
        if CompatReport.enabled {
            Section {
                Button {
                    UIPasteboard.general.string = CompatReport.text(for: entry)
                    LogStore.shared.log("[compat-report] copied for \(entry.title)")
                    compatCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { compatCopied = false }
                } label: {
                    if compatCopied {
                        Label("Copied", systemImage: "checkmark")
                    } else {
                        Label("Copy Compat Report", systemImage: "doc.on.clipboard")
                    }
                }
                .padRow("ga-compat-report") {
                    UIPasteboard.general.string = CompatReport.text(for: entry)
                    LogStore.shared.log("[compat-report] copied for \(entry.title)")
                    compatCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { compatCopied = false }
                }
            } footer: {
                Text("Copies this device, iOS version, Madeira version and the game's store in the format the Madeira Discord's game-compatibility posts use. Fill in Results before posting.")
            }
        }
        // (game-actions-advanced) madeira-bcd: the setup, help and reset actions, for every entry, the Desktop too
        // (GameRecommendationsApply.swift). Moved here from Game details with Copy Compat Report, so Game details
        // ends with Uninstall on its own.
        Section {
            Button("Share Setup", systemImage: "square.and.arrow.up") { model.save(entry); shareSetup = true }
                .padItem("ga-share", cornerRadius: 12, inset: -6) { model.save(entry); shareSetup = true }
            Button("Apply Shared Setup", systemImage: "square.and.arrow.down") { askSetupSource = true }
                .padItem("ga-apply", cornerRadius: 12, inset: -6) { askSetupSource = true }
                .confirmationDialog("Apply a shared setup", isPresented: $askSetupSource, titleVisibility: .visible) {
                    Button("Choose a File") { importSetup = true }
                    Button("Paste from Clipboard") { readSetup { try GameSetup(text: UIPasteboard.general.string ?? "") } }
                }
                .presents(PresentOnce.on) { setupImporter($0) }
            if CommunityLayouts.enabled {
                Button("Controller Layouts", systemImage: "gamecontroller") { model.save(entry); layoutsOpen = true }
            }
            Button("Copy Settings", systemImage: "doc.on.doc") { UIPasteboard.general.string = copiedSettings }
            .padRow("ga-copy-settings") { UIPasteboard.general.string = copiedSettings }
            // (get-help) Get Help from Claude is in the Get Help sheet's "Still stuck?" now (GetHelpView.swift),
            // so the game page has one help button (the maintainer, Nov 7). Settings › Diagnostics keeps its own.
            // LogsView.swift (get-help-auto): one scrubbed "<game> log.txt", Get Help's short report.
            ShareLogsButton(entry: entry)
            Button("Reset to Recommended", systemImage: "arrow.counterclockwise") { confirmReset = true }
                .padItem("ga-reset", cornerRadius: 12, inset: -6) { confirmReset = true }
                .confirmationDialog(GameRecommendations.question(recommended, desktop: entry.desktop == true),
                                    isPresented: $confirmReset, titleVisibility: .visible) {
                    Button("Reset", role: .destructive) { resetToRecommended() }
                }
        } footer: {
            Text(GameRecommendations.note(recommended, desktop: entry.desktop == true))
        }
        .presents(!PresentOnce.on) { setupImporter($0) }
    }

    /// The Files picker of Apply Shared Setup, on that row (PresentOnce).
    private func setupImporter(_ row: some View) -> some View {
        row.fileImporter(isPresented: $importSetup,
                      allowedContentTypes: [GameSetup.contentType, .json, .plainText, .data]) { result in
            readSetup { try GameSetup.read(file: try result.get()) }
        }
    }

    var body: some View {
        newLookPage
            .navigationTitle(entry.title).navigationBarTitleDisplayMode(.inline)
            .padNoSystemFocus()
            .navigationDestination(for: Page.self) { item in page(item) }
            .task {
                if entry.graphicsAPI == nil, entry.desktop != true, let url = try? LibraryModel.executable(entry.relativePath) { entry.graphicsAPI = LibraryModel.graphicsImports(url) }
            }
            // Play's checks read the installed games and Dock's client state, which the
            // Steam page refreshed when it was on this page.
            .onAppear { if entry.steamAppID != nil { MadeiraDockModel.shared.refresh(); SteamGamesModel.shared.refresh() } }
            // madeira-bcd: the game's own switches and config file, and its recommended settings.
            .onAppear {
                let same = followStored()   // (hunt2-page-save)
                migrateEntryOptions()
                prepareRecommendation()
                reloadBCD()
                if same { pageBase = GamePageSave.mark(entry) }   // what the two above changed is saved
            }
        // The controller: the page is a layer of its tab; B goes back, X is Play (PadHighlight.swift).
        .padLayer("game", start: lookReturn ?? "gp-play", back: { lookBack() }, play: { start() }, page: true)
        // (run-badge-grid) Y on the page: "Why this rating".
        .padLayerAlt(RunBadge.enabled && entry.desktop != true ? { runWhy = true } : nil)
        // (stock-apple-stage3) "Why this rating" is a page pushed over this one (env.MADEIRA_WHY_PAGE = 0: the sheet).
        .sheet(isPresented: StockApple.whyPage ? .constant(false) : $runWhy) { RunStatusWhySheet(entry: entry) }
        .navigationDestination(isPresented: StockApple.whyPage ? $runWhy : .constant(false)) { RunStatusWhyPage(entry: entry, overArt: homeLook) }
        // (run-badge-grid) A Library cover's context menu asked for "Why this rating" or Get Help:
        // shown once the page has finished sliding in (a sheet asked for mid-push can be dropped),
        // and the request is cleared only then.
        .task(id: entry.id) {
            guard RunBadge.autoWhy == entry.id || RunBadge.autoHelp == entry.id else { return }
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            if RunBadge.autoWhy == entry.id { RunBadge.autoWhy = nil; if RunBadge.enabled { runWhy = true } }
            if RunBadge.autoHelp == entry.id { RunBadge.autoHelp = nil; if GetHelp.enabled { getHelp = true } }
        }
        .sheet(isPresented: $shareSetup) { GameSetupShareSheet(entry: entry).huntPadSheet() }   // (hunt-pad-popups)
        .sheet(isPresented: $layoutsOpen) { ControlLayoutsView(entry: $entry) { model.save(entry) }.huntPadSheet() }
        // (get-help) Apply writes the game's config: the page reads it again when the sheet goes.
        .getHelpSheet($getHelp, entry: entry) { reloadBCD() }
        .sheet(item: $setupToApply) { pending in
            GameSetupApplySheet(setup: pending.setup, gameTitle: entry.title,
                                otherGame: pending.setup.match(steamAppID: entry.steamAppID, program: GameSetup.programName(entry)) == 0) { controls, ini in
                do {
                    try pending.setup.apply(to: &entry, controls: controls, iniFiles: ini)
                    model.save(entry)
                    reloadBCD()
                } catch {
                    setupError = "This setup could not be applied: \(error.localizedDescription)"
                }
            }
            .huntPadSheet()
        }
        .alert("Shared setup", isPresented: Binding(get: { setupError != nil }, set: { if !$0 { setupError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(setupError ?? "") }
        .sheet(isPresented: $findCover) { SteamSearchView(query: entry.title) { match in
            entry.steamID = match.id
            if renamesFromSteam { entry.title = match.name }
            entry.coverFile = nil
        }.huntPadSheet() }
        .fileImporter(isPresented: $importCover, allowedContentTypes: [.image]) { result in
            do {
                let url = try result.get(); let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                let attrs = try url.resourceValues(forKeys: [.fileSizeKey])
                guard (attrs.fileSize ?? Int.max) <= 20_000_000 else { throw LibraryError.message(L("Choose an image smaller than 20 MB.")) }
                let data = try Data(contentsOf: url)
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1200, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary),
                      let jpeg = UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85) else { throw LibraryError.message(L("This image could not be opened.")) }
                let dir = LibraryModel.documents.appendingPathComponent("madeira-art", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let name = entry.id.uuidString + ".jpg"; try jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)
                LibraryCoverCache.Source.coverFileChanged(named: name); entry.coverFile = name; artRevision += 1
            } catch { self.error = error.localizedDescription }
        }
        .modifier(GamePageFollow(id: entry.id, model: model, replaced: {
            if let stored = model.entries.first(where: { $0.id == entry.id }) { entry = stored; pageBase = GamePageSave.mark(stored); reloadBCD() }
        }, removed: { leaving = true; closePage() }, left: { keepChanges() }))
        .confirmationDialog(Self.removeQuestion, isPresented: Self.removeHere ? .constant(false) : $remove, titleVisibility: .visible) {
            removeButton
        }
        // Not when this game's own session took the page away: its start saved the entry (LibraryModel.begin).
        .onChange(of: storedPath) { old, new in takeStoreUpdate(from: old, to: new) }
        .onDisappear { if !leaving, !GamePageCurrent.on || model.current != entry.id { savePage() } }
    }

    /// An update can end while this page is open and give the game another program, arguments or way to start
    /// (LibraryModel.upsertGOG and the other stores'). The page saves its own copy when it closes, so it takes them over.
    private var storedPath: String? { model.entries.first { $0.id == entry.id }?.relativePath }
    private func takeStoreUpdate(from old: String?, to new: String?) {
        guard GamePageCurrent.on, let new, new != old, entry.relativePath == old, let stored = model.entries.first(where: { $0.id == entry.id }) else { return }
        entry.relativePath = new
        entry.arguments = stored.arguments; entry.workingDirectory = stored.workingDirectory
        entry.launchMode = stored.launchMode; entry.startServices = stored.startServices
        // (hunt-odds) What the new files are too: closing the page wrote the old build's size, 32/64-bit and graphics API back.
        if MadeiraConfig.flag("MADEIRA_HUNT_ODDS") { entry.folderBytes = stored.folderBytes; entry.bits = stored.bits; entry.graphicsAPI = stored.graphicsAPI }
        reloadBCD()
    }
}

/// (start-stop-clean) Stop, a second Play and a failed JIT start end cleanly. Off: env.MADEIRA_START_STOP_CLEAN = 0.
enum StartStopClean {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_START_STOP_CLEAN") }
}

/// (hunt-library-save) A finished store download keeps the settings changed meanwhile. Off: env.MADEIRA_HUNT_LIBRARY_SAVE = 0.
enum LibrarySaveFresh {
    static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT_LIBRARY_SAVE") }
}

/// (hunt2-session-screen) What the screens show while a session runs. Off: env.MADEIRA_HUNT2_SESSION_SCREEN = 0.
enum Hunt2SessionScreen {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT2_SESSION_SCREEN") }
}

/// (hunt2-session-close) Stop and Quit game leave nothing running or heard behind the library. Off: env.MADEIRA_HUNT2_SESSION_CLOSE = 0.
enum Hunt2SessionClose {
    static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT2_SESSION_CLOSE") }
}

/// (hunt2-held-start) A start that waited uses the game's settings as they are by then. Off: env.MADEIRA_HUNT2_HELD_START = 0.
enum Hunt2HeldStart {
    static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT2_HELD_START") }
    /// What the page's copy holds, to see a change of it.
    static func stamp(_ entry: LibraryEntry) -> Data? {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(entry)
    }
}

/// (hunt-launch-end) A start that ends before its session leaves nothing behind. Off: env.MADEIRA_HUNT_LAUNCH_END = 0.
enum HuntLaunchEnd {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT_LAUNCH_END") }
}

/// (game-page-current) Off: env.MADEIRA_GAME_PAGE_CURRENT = 0.
enum GamePageCurrent {
    static var on: Bool { MadeiraConfig.flag("MADEIRA_GAME_PAGE_CURRENT") }
}

/// (hunt2-page-save) What is changed on a game's page is saved when Madeira leaves the front and when one of its pages
/// closes, and a page nothing was changed on saves nothing over newer settings. Off: env.MADEIRA_HUNT2_PAGE_SAVE = 0.
enum GamePageSave {
    static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT2_PAGE_SAVE") }
    /// An entry's saved form, to tell whether it changed.
    static func mark(_ entry: LibraryEntry) -> Data? {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(entry)
    }
}

/// A game page keeps its own copy of the entry. When the stored one is replaced elsewhere (a shared setup opened from
/// a link, Reset All) the page takes it over, and when the game leaves the library the page closes: before, the page
/// saved its old copy over the change, or put the removed game back.
struct GamePageFollow: ViewModifier {
    let id: UUID
    @ObservedObject var model: LibraryModel
    let replaced: () -> Void
    let removed: () -> Void
    /// (hunt2-page-save) Madeira left the front.
    let left: () -> Void
    func body(content: Content) -> some View {
        content
            .onChange(of: model.outsideChanges[id]) { _, _ in if GamePageCurrent.on { replaced() } }
            .onChange(of: model.entries.contains(where: { $0.id == id })) { was, now in if GamePageCurrent.on, was && !now { removed() } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in left() }
    }
}

/// (page-fresh-entry) A game page that SwiftUI builds again starts from the stored entry, not from the copy taken
/// when it was pushed (LibraryView.lookGameEntry). env.MADEIRA_PAGE_FRESH_ENTRY = 0: as before.
enum PageFreshEntry {
    static let on = MadeiraConfig.flag("MADEIRA_PAGE_FRESH_ENTRY")
}

/// How a game's page moves on its tab's page stack (LibraryView.lookRoute).
struct LibraryDetailStack {
    /// One of the game page's own pages (Display, Controls...), pushed over it.
    let push: (LibraryDetail.Page) -> Void
    /// The top page off the stack (Back, B).
    let back: () -> Void
    /// The game page and any of its pages off the stack (uninstalled, removed).
    let close: () -> Void
}

/// (dock-client-service) The game's "Steam's online service" toggle. Turning it on asks first: No, or closing the
/// question any other way, leaves it off, because nothing is stored before Yes. Turning it off asks nothing.
struct SteamServiceSection: View {
    let windowsPath: String
    let title: String
    @State private var on: Bool
    @State private var asking = false

    init(windowsPath: String, title: String) {
        self.windowsPath = windowsPath
        self.title = title
        _on = State(initialValue: LibraryPrefs.steamService(windowsPath))
    }

    private func store(_ value: Bool) {
        LibraryPrefs.setSteamService(value, for: windowsPath)
        on = value
        LogStore.shared.log("[steam-service] \(title): turned \(value ? "on, warning confirmed" : "off") by the player")
    }
    /// A tap or the controller's A: off to on only asks.
    private func request(_ wanted: Bool) {
        if wanted { asking = true } else { store(false) }
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { on }, set: { request($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Steam's online service"))
                    Text(L("May help with online matches. Not proven.")).font(.caption).foregroundStyle(.secondary)
                }
            }
            // A new identity when the question opens or closes: the switch is drawn from `on` again, so No shows it off.
            .id("steam-service-\(on)-\(asking)")
            .padItem("gx-steam-service", cornerRadius: 12, inset: -6) { request(!on) }
            .alert(L("Are you sure?"), isPresented: $asking) {
                Button(L("Yes, Turn On"), role: .destructive) { store(true) }
                Button(L("No"), role: .cancel) {}
            } message: {
                Text(L("Valve's anti-cheat (VAC) may run on your Steam account. Madeira has not been tested with it, and your account could be banned. A VAC ban is permanent."))
            }
        } header: { Text(L("Online play")) } footer: {
            Text(L("Warning: this can let Valve's anti-cheat (VAC) run on your Steam account. Madeira has not been tested with it. A VAC ban is permanent. Off by default."))
        }
    }
}

/// madeira-bcd: a game's own options as the fork stores them (LibraryDetail):
/// LibraryPrefs' switches and the GameProfiles.swift file's lines.
struct BCDGameValues {
    var avx = false, nvidia = false, olderNvidia = false, wineVCRT = false
    var gameLocale: LibraryPrefs.GameLocale? = nil
    var gpuCard = ""
    var realSuspend: Bool? = nil, unityIL2CPP = false
    var configText = ""
    init() {}
    init(windowsPath: String) {
        avx = LibraryPrefs.avx(windowsPath)
        nvidia = LibraryPrefs.nvidia(windowsPath)
        olderNvidia = LibraryPrefs.olderNvidia(windowsPath)
        gpuCard = LibraryPrefs.gpuCard(windowsPath) ?? ""
        wineVCRT = LibraryPrefs.wineVCRT(windowsPath)
        gameLocale = LibraryPrefs.gameLocale(windowsPath)
        realSuspend = LibraryPrefs.realSuspend(windowsPath)
        configText = GameProfile(windowsPath: windowsPath).text
    }
}

/// Game details › This game's config: the game's own lines in madeira.cfg's
/// syntax, applied at its next start. madeira-bcd: LibraryDetail binds it to the
/// game's GameProfiles.swift file (Application Support/GameConfigs), which every
/// launch exports as MADEIRA_CFG_GAME (BCDLaunch, MadeiraConfig.applyGame).
struct LibraryGameConfigEditor: View {
    @Binding var text: String
    /// (library-home) Behind its row on the art; nil: the system's card.
    var rowFill: Color? = nil
    var body: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .padNoHintsRoom()
                    .font(.caption.monospaced()).frame(minHeight: 260)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .smartPunctuationOff()   // typed -- and " stay as typed, as in Launch arguments
            } footer: {
                Text("One key = value per line, as in madeira.cfg; lines starting with # are comments. Examples: fence-chain = 6, dxmt = d3d11.mipClampBC=1, env.FEX_MULTIBLOCK = 1.")
            }
            .listRowBackground(rowFill)
        }
        .navigationTitle("This game's config").navigationBarTitleDisplayMode(.inline)
    }
}

/// (hunt-page-state) A page shows how things are now: Find on Steam's newest search, a download's running step,
/// covers that open after a pinch that was called off. Off: env.MADEIRA_HUNT_PAGE_STATE = 0.
enum HuntPageState {
    nonisolated static var on: Bool { MadeiraConfig.flag("MADEIRA_HUNT_PAGE_STATE") }
}

/// Game details › Find on Steam: searches the public store by title; choosing
/// a result gives the entry that app's name and store artwork.
struct SteamSearchView: View {
    @State internal var query: String
    var select: (SteamMatch) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var results: [SteamMatch] = []
    @State private var error: String?
    @State private var loading = false
    @State private var submitted = ""
    var body: some View {
        NavigationStack {
            List {
                if loading { ProgressView("Searching Steam…") }
                if let error { Text(error).foregroundStyle(.secondary) }
                ForEach(results) { match in
                    Button { select(match); dismiss() } label: {
                        HStack {
                            AsyncImage(url: URL(string: match.tiny_image ?? "")) { $0.resizable().scaledToFit() } placeholder: { Image(systemName: "gamecontroller") }.frame(width: 70, height: 40)
                            Text(match.name).foregroundStyle(.primary)
                        }
                    }
                }
            }.navigationTitle("Find on Steam")
            .searchable(text: $query, prompt: "Title").onSubmit(of: .search) { submitted = query }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { submitted = query }
            .task(id: submitted) {
                guard !submitted.trimmingCharacters(in: .whitespaces).isEmpty else {
                    if HuntPageState.on { loading = false }   // (hunt-page-state) the search it replaced leaves this to us
                    return
                }
                loading = true; error = nil
                do { let found = try await SteamCatalog.search(submitted); try Task.checkCancellation(); results = found; if found.isEmpty { error = L("No matches. Try a different title.") } }
                catch is CancellationError { return }
                // (hunt-page-state) Another title was searched: URLSession ends the old request with URLError.cancelled.
                catch { if HuntPageState.on, Task.isCancelled { return }; self.error = error.localizedDescription }
                loading = false
            }
        }
    }
}

/// Game details › Controls › Mouse. Each setting is one of the game's env lines
/// (MouseTuning); a row left at its default is not stored, so the game behaves as before.
struct MouseSettingsPage: View {
    @Binding var speed: Double?
    @Binding var stickSpeed: Double?
    @Binding var invertY: Bool?
    @Binding var swapButtons: Bool?

    var body: some View {
        Section {
            speedRow("Mouse speed", $speed, id: "mouse-speed")
            let invert = Binding(get: { invertY ?? false }, set: { invertY = $0 ? true : nil })
            Toggle("Invert Y", isOn: invert).padToggle("mouse-invert-y", invert)
            let swap = Binding(get: { swapButtons ?? false }, set: { swapButtons = $0 ? true : nil })
            Toggle("Swap left and right buttons", isOn: swap).padToggle("mouse-swap", swap)
        } footer: {
            Text("Mouse speed scales touch pad, look zone and pointer motion. Invert Y flips look zones, a stick that moves the mouse, and pointer motion. Swapped buttons apply to a real mouse and to touch clicks. Changes apply the next time the game starts.")
        }
        Section {
            speedRow("Stick speed", $stickSpeed, id: "mouse-stick-speed")
        } header: { Text("Stick as mouse") } footer: {
            Text("A controller stick that moves the mouse (keyboard and mouse mode, or Right stick controls mouse).")
        }
    }

    private func speedRow(_ title: String, _ value: Binding<Double?>, id: String) -> some View {
        let slider = Binding(get: { value.wrappedValue ?? 1 }, set: { value.wrappedValue = abs($0 - 1) < 0.01 ? nil : $0 })
        return LabeledContent(title) {
            HStack {
                Slider(value: slider, in: 0.25...3, step: 0.05)
                Text("\(Int(((value.wrappedValue ?? 1) * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            }
        }
        // Left and right: 5% a press, as the slider's own step (pad-pages).
        .padRange(id, slider, in: 0.25...3, step: 0.05)
    }

}

/// Keyboard-and-mouse mode: one row per controller input with a menu of what it
/// does, saved to the game. Used as a page of the Session menu (live: the driver
/// takes each change at once) and as a sheet from Game details. Rows the player
/// has not changed show the layout's or the template's action and are not stored.
struct ControllerBindsPage: View {
    @Binding var binds: [String: ControlAction]?
    /// Vertical speed of the right-stick mouse, 1 = as horizontal; nil = 1.
    @Binding var mouseVertical: Double?
    /// The active layout's own bindings, so an unchanged row shows what really
    /// happens in this session; Game details passes none.
    var controls: [TouchControl] = []

    @State private var importingLayout = false
    @State private var importNote: String?

    private static let groups: [(String, [String])] = [
        ("Sticks", ["LS", "RS"]),
        ("Face", ["A", "B", "X", "Y"]),
        ("Bumpers & triggers", ["LB", "RB", "LT", "RT"]),
        ("D-pad", ["D↑", "D↓", "D←", "D→"]),
        ("System", ["Menu", "View", "L3", "R3"]),
    ]

    var body: some View {
        ForEach(Self.groups, id: \.0) { group in
            Section(group.0) {
                ForEach(group.1, id: \.self) { name in row(name) }
            }
        }
        if effective("RS").stickKeys == nil {
            Section("Right stick as mouse") {
                let vertical = Binding(get: { mouseVertical ?? 1 }, set: { mouseVertical = abs($0 - 1) < 0.01 ? nil : $0 })
                LabeledContent("Vertical speed") {
                    HStack {
                        Slider(value: vertical, in: 0.25...1.5, step: 0.05)
                        Text("\(Int(((mouseVertical ?? 1) * 100).rounded()))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                    }
                }
                .padRange("bind-vertical-speed", vertical, in: 0.25...1.5, step: 0.05)
                Text("Relative to horizontal. Games scale the camera's pitch and yaw differently from a mouse; lower this if the view climbs faster than it turns.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if SteamLayoutImport.on {
            Section {
                Button("Import Steam layout…") { importingLayout = true }
                    .presents(PresentOnce.on) { layoutImporter($0) }
                if let importNote { Text(importNote).font(.caption).foregroundStyle(.secondary) }
                Text("Choose a Steam Input layout file (.vdf). Keys, mouse buttons, the D-pad and a WASD or arrow-key stick are taken over; gyro, touch pads and action layers are skipped. This replaces the bindings above; inputs the layout leaves out keep the defaults.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .presents(!PresentOnce.on) { layoutImporter($0) }
        }
        Section {
            Button("Reset all to defaults", role: .destructive) { reset() }
                .disabled(!changed)
                .padRow("bind-reset", when: changed) { reset() }
            Text("Defaults: left stick WASD, right stick mouse, RT and LT click, D-pad arrows, A Space, B Ctrl, X E, Y R, LB Q, RB F, L3 Shift, R3 C, Start Esc, Select Tab. A touch control's own controller binding (control editor) applies when a row is at its default.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The Files picker of Import Steam layout, on that row (PresentOnce).
    private func layoutImporter(_ row: some View) -> some View {
        row.fileImporter(isPresented: $importingLayout, allowedContentTypes: [.item]) { result in
            importNote = importLayout(result)
        }
    }

    /// steam-layout-import: reads the chosen file and replaces the binds table; the line it returns is shown under the button.
    private func importLayout(_ result: Result<URL, Error>) -> String {
        guard let url = try? result.get() else { return "No file chosen." }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count < 2_000_000 else { return "That file could not be read." }
        guard let layout = SteamLayoutImport.convert(String(decoding: data, as: UTF8.self)) else {
            return "That is not a Steam Input layout (no controller_mappings block or no preset with bindings)."
        }
        if layout.binds.isEmpty { return SteamLayoutImport.summary(layout) + " Nothing changed." }
        binds = layout.binds
        return SteamLayoutImport.summary(layout)
    }

    /// Anything to reset: a bound row or a vertical speed other than 1.
    var changed: Bool { !(binds ?? [:]).isEmpty || mouseVertical != nil }
    func reset() { binds = nil; mouseVertical = nil }

    /// What the input does in this session: the table's entry, else the layout's, else the template's.
    private func effective(_ name: String) -> ControlAction {
        let fromLayout = PadBindings.build(controls: controls)
        return binds?[name] ?? (name == "LS" ? fromLayout.leftStick : name == "RS" ? fromLayout.rightStick : fromLayout.buttons[name] ?? .none)
    }

    /// What A and left/right step through on a row (pad-pages): the controller cannot open the
    /// row's menu, so it gets the common choices; the rest stay in the menu, by touch.
    private static func padChoices(_ name: String) -> [ControlAction] {
        if name == "LS" || name == "RS" { return [.none, .joystickWASD, .joystickArrows] }
        let keys: [Int32] = [0x20, 0x0D, 0x1B, 0x09, 0x10, 0x11, 0x12, 0x45, 0x52, 0x51, 0x46, 0x43, 0x56, 0x47, 0x5A, 0x58,
                             0x31, 0x32, 0x33, 0x34, 0x26, 0x28, 0x25, 0x27]
        return [.mouseLeft, .mouseRight, .mouseMiddle, .scrollUp, .scrollDown] + keys.map { ControlAction.key($0) } + [.keyboardToggle, .none]
    }

    private func row(_ name: String) -> some View {
        let effective = effective(name)
        let changed = binds?[name] != nil
        let choice = Binding<ControlAction>(get: { effective }, set: { action in
            var table = binds ?? [:]
            table[name] = action
            binds = table
        })
        return LabeledContent(PadBindings.displayName(name)) {

            Menu {
                if name == "LS" || name == "RS" {
                    pick(name, name == "RS" ? "Mouse" : "Nothing", .none)
                    pick(name, "WASD", .joystickWASD)
                    pick(name, "Arrow keys", .joystickArrows)
                } else {
                    pick(name, "Left click", .mouseLeft)
                    pick(name, "Right click", .mouseRight)
                    pick(name, "Middle click", .mouseMiddle)
                    pick(name, "Scroll up", .scrollUp)
                    pick(name, "Scroll down", .scrollDown)
                    Menu("Letters") { ForEach(0x41...0x5A, id: \.self) { vk in pick(name, String(UnicodeScalar(UInt8(vk))), .key(Int32(vk))) } }
                    Menu("Numbers") { ForEach(0x30...0x39, id: \.self) { vk in pick(name, String(UnicodeScalar(UInt8(vk))), .key(Int32(vk))) } }
                    Menu("Function keys") { ForEach(0...11, id: \.self) { i in pick(name, "F\(i + 1)", .key(Int32(0x70 + i))) } }
                    Menu("Modifiers & editing") {
                        pick(name, "Escape", .key(0x1B)); pick(name, "Tab", .key(0x09)); pick(name, "Shift", .key(0x10))
                        pick(name, "Ctrl", .key(0x11)); pick(name, "Alt", .key(0x12)); pick(name, "Space", .key(0x20))
                        pick(name, "Enter", .key(0x0D)); pick(name, "Backspace", .key(0x08)); pick(name, "Caps Lock", .key(0x14))
                    }
                    Menu("Navigation") {
                        pick(name, "↑", .key(0x26)); pick(name, "↓", .key(0x28)); pick(name, "←", .key(0x25)); pick(name, "→", .key(0x27))
                        pick(name, "Insert", .key(0x2D)); pick(name, "Delete", .key(0x2E)); pick(name, "Home", .key(0x24))
                        pick(name, "End", .key(0x23)); pick(name, "Page Up", .key(0x21)); pick(name, "Page Down", .key(0x22))
                    }
                    Menu("Symbols") {
                        pick(name, "-", .key(0xBD)); pick(name, "=", .key(0xBB)); pick(name, "[", .key(0xDB)); pick(name, "]", .key(0xDD))
                        pick(name, "\\", .key(0xDC)); pick(name, ";", .key(0xBA)); pick(name, "'", .key(0xDE)); pick(name, ",", .key(0xBC))
                        pick(name, ".", .key(0xBE)); pick(name, "/", .key(0xBF)); pick(name, "`", .key(0xC0))
                    }
                    Menu("Numpad") {
                        ForEach(0...9, id: \.self) { i in pick(name, "Numpad \(i)", .key(Int32(0x60 + i))) }
                        pick(name, "Numpad *", .key(0x6A)); pick(name, "Numpad +", .key(0x6B)); pick(name, "Numpad −", .key(0x6D))
                        pick(name, "Numpad .", .key(0x6E)); pick(name, "Numpad /", .key(0x6F))
                    }
                    pick(name, "Show keyboard", .keyboardToggle)
                    pick(name, "Nothing", .none)
                }
                if changed {
                    Divider()
                    Button("Default") { binds?[name] = nil; if binds?.isEmpty == true { binds = nil } }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(Self.describe(effective, input: name))
                        .foregroundStyle(changed ? .primary : .secondary)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padPicker("bind-\(name)", choice, Self.padChoices(name))
    }

    private func pick(_ name: String, _ title: String, _ action: ControlAction) -> some View {
        Button(title) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            var table = binds ?? [:]
            table[name] = action
            binds = table
        }
    }

    /// Row text for an action, in the words the menu uses.
    static func describe(_ action: ControlAction, input: String) -> String {
        switch action {
        case .none:            return input == "RS" ? "Mouse" : "Nothing"
        case .mouseLeft:       return "Left click"
        case .mouseRight:      return "Right click"
        case .mouseMiddle:     return "Middle click"
        case .scrollUp:        return "Scroll up"
        case .scrollDown:      return "Scroll down"
        case .joystickWASD:    return "WASD"
        case .joystickArrows:  return "Arrow keys"
        case .keyboardToggle:  return "Show keyboard"
        case .pad(let n):      return n
        case .key(let vk):     return keyName(vk)
        }
    }
    static func keyName(_ vk: Int32) -> String {
        switch vk {
        case 0x20: return "Space"
        case 0x0D: return "Enter"
        case 0x09: return "Tab"
        case 0x1B: return "Escape"
        case 0x10: return "Shift"
        case 0x11: return "Ctrl"
        case 0x12: return "Alt"
        case 0x08: return "Backspace"
        case 0x14: return "Caps Lock"
        case 0x2D: return "Insert"
        case 0x2E: return "Delete"
        case 0x24: return "Home"
        case 0x23: return "End"
        case 0x21: return "Page Up"
        case 0x22: return "Page Down"
        case 0x70...0x7B: return "F\(vk - 0x6F)"
        case 0x60...0x69: return "Numpad \(vk - 0x60)"
        case 0x6A: return "Numpad *"
        case 0x6B: return "Numpad +"
        case 0x6D: return "Numpad −"
        case 0x6E: return "Numpad ."
        case 0x6F: return "Numpad /"
        default:   return ControlAction.keyLabel(vk)
        }
    }
}

/// Game details: whether a Steam game that Valve's client starts (Madeira Dock)
/// can start without a connection (DockOffline.Mark). Steam's offline sign-in
/// belongs to the account: once Valve's client has reported that it can sign the
/// account in offline, every installed game can start that way, and the client
/// answers the license question from the list it cached. Only a game whose
/// per-user program Steam prepares on its first start still needs that one start
/// online. Tapping the line explains it; an offline start is always Steam's
/// decision at that moment.
struct DockOfflineMark: View {
    let appID: Int
    var font: Font = .caption.weight(.medium)
    @State private var explain = false
    /// The game's install record lists per-user executables (read once; it scans the library).
    @State private var preparedOnline = false
    var body: some View {
        let mark = DockOffline.mark(appID, preparedOnline: preparedOnline)
        let ready: Bool = { if case .ready = mark { return true } else { return false } }()
        Button { explain = true } label: {
            // Not a Label: inside a Form row a Label takes the list's wide icon column,
            // which leaves the text far from its symbol.
            HStack(spacing: 5) {
                Image(systemName: ready ? "checkmark.circle.fill" : "wifi.exclamationmark")
                Text(Self.line(mark))
            }
            .font(font)
            .foregroundStyle(ready ? Color.green : Color.secondary)
        }
        .buttonStyle(.plain)
        .task { preparedOnline = MadeiraDock.games(drive: MadeiraDock.drive).first { $0.id == appID }?.customExecutables ?? false }
        .alert(ready ? L("Can be played offline") : L("Not ready for offline play yet"), isPresented: $explain) {
            Button("OK", role: .cancel) {}
        } message: { Text(Self.explanation(mark)) }
    }
    static func line(_ mark: DockOffline.Mark) -> String {
        switch mark {
        case .ready: return L("Can be played offline")
        case .needsFirstStart: return L("Start once online to play offline")
        case .needsOnline: return L("Start a game online to play offline")
        }
    }
    static func explanation(_ mark: DockOffline.Mark) -> String {
        switch mark {
        case .ready(let saved):
            return "Steam signed in online on this device on \(saved.formatted(date: .abbreviated, time: .omitted)) and can now sign this account in without a connection. With no internet, Madeira asks Steam to start the game offline; Steam checks its saved sign-in and its saved list of your licenses each time. Its offline sign-in expires after a while, so start a game online now and then. A game that needs its own servers still needs them."
        case .needsFirstStart:
            return "Steam can sign this account in offline, but it prepares this game's program for your account the first time it starts, and that needs a connection. Start this game once while you are online."
        case .needsOnline:
            return "Steam has not saved an offline sign-in on this device yet. Start any Steam game once while you are online; after that, installed games can start without a connection."
        }
    }
}

/// Game details and the Session menu: how a physical controller reaches the game.
struct ControllerModeChoice: View {
    @Binding var mode: String?
    var body: some View {
        LabeledContent("Controller") {
            Picker("Controller", selection: Binding(get: { mode ?? "" }, set: { mode = $0.isEmpty ? nil : $0 })) {
                Text("Game's own support").tag("")
                Text("XInput and DirectInput").tag("dinput")
                Text("Keyboard and mouse").tag("keys")
            }.pickerStyle(.menu).labelsHidden()
        }
    }
}

/// Game details › Launch arguments: one chip per common flag, highlighted when
/// the arguments contain it; a tap adds or removes it. -dx9 to -dx12 exclude each
/// other, as do -windowed and -fullscreen. Quoted arguments are kept whole.
struct LaunchFlagChips: View {
    @Binding var arguments: String
    static let flags = ["-dx11", "-dx12", "-dx10", "-dx9", "-windowed", "-fullscreen", "-nosplash"]

    /// The arguments split at unquoted spaces and tabs, quotes kept.
    static func tokens(_ text: String) -> [String] {
        var out: [String] = [], current = "", quoted = false
        for character in text {
            if character == "\"" { quoted.toggle() }
            if !quoted && (character == " " || character == "\t") {
                if !current.isEmpty { out.append(current); current = "" }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
    static func contains(_ text: String, _ flag: String) -> Bool {
        tokens(text).contains { $0.caseInsensitiveCompare(flag) == .orderedSame }
    }
    static func toggled(_ text: String, _ flag: String) -> String {
        var parts = tokens(text)
        if contains(text, flag) {
            parts.removeAll { $0.caseInsensitiveCompare(flag) == .orderedSame }
        } else {
            let renderers = ["-dx9", "-dx10", "-dx11", "-dx12"]
            if renderers.contains(flag) { parts.removeAll { renderers.contains($0.lowercased()) } }
            if flag == "-windowed" { parts.removeAll { $0.lowercased() == "-fullscreen" } }
            if flag == "-fullscreen" { parts.removeAll { $0.lowercased() == "-windowed" } }
            parts.append(flag)
        }
        return parts.joined(separator: " ")
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Self.flags, id: \.self) { flag in
                    let on = Self.contains(arguments, flag)
                    Button(flag) { arguments = Self.toggled(arguments, flag) }
                        .buttonStyle(.bordered).tint(on ? Color.accentColor : Color.gray)
                        .font(.caption.monospaced())
                        .accessibilityValue(on ? L("On") : L("Off"))
                }
            }
        }
        .padNoHintsRoom()
    }
}

struct FPSChoice: View {
    @Binding var mode: Int
    /// The Session menu's small picker: no label of its own, the menu draws one above it.
    var compact = false
    var body: some View {
        if compact { picker.labelsHidden().pickerStyle(.menu).padding(.leading, -8) }
        else { HStack { Text("FPS limit"); Spacer(); picker.labelsHidden().pickerStyle(.menu) } }
    }
    private var picker: some View {
        Picker("FPS limit", selection: $mode) {
            // 30 needs DXMT's 30 FPS cap (ProMotionIntent.has30Cap); a saved 30 stays selectable.
            if ProMotionIntent.has30Cap || mode == 3 { Text("30 FPS").tag(3) }
            // 40 needs DXMT's 40 FPS cap and a 120 Hz panel (ProMotionIntent.has40Cap).
            if ProMotionIntent.has40Cap || mode == 4 { Text("40 FPS").tag(4) }
            Text("60 FPS").tag(1); Text("Display maximum").tag(0); Text("Uncapped").tag(2)
        }
    }
    /// The choices in the menu's order; A on the controller steps to the next one (Game details).
    static func order(current: Int) -> [Int] {
        (ProMotionIntent.has30Cap || current == 3 ? [3] : []) + (ProMotionIntent.has40Cap || current == 4 ? [4] : []) + [1, 0, 2]
    }
    static func next(after current: Int) -> Int {
        let choices = order(current: current)
        return choices[((choices.firstIndex(of: current) ?? -1) + 1) % choices.count]
    }
}

/// Holding the display at its maximum refresh rate in the 60 FPS limit
/// (madeira.cfg env.MADEIRA_PROMOTE = 1, off by default; see ProMotionIntent).
/// Applies from the next session start or FPS limit change.
struct DisplayRateSettings: View {
    @State private var hold = ProMotionIntent.holdMaximum

    var body: some View {
        Section {
            let holdBinding = Binding(get: { hold }, set: { on in
                hold = on
                MadeiraConfig.set("env.MADEIRA_PROMOTE", on ? "1" : nil)
                LogStore.shared.log("[runtime-settings] promote=\(on ? 1 : 0)")
            })
            Toggle("Hold the display at its maximum rate", isOn: holdBinding)
                .padToggle("dg-promote", holdBinding)
        } header: { Text("Display") } footer: {
            Text("Off by default. On a 120 Hz display, keeps the panel at 120 Hz during a game's 60 FPS limit so a frame that misses one refresh waits 8 ms instead of 17 ms. Uses more power.")
        }
    }
}

/// One row of Settings › Credits: a person, their GitHub account (nil shows no link) and what they did.
struct MadeiraCredit: View {
    let name: String
    var handle: String? = nil
    let role: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(name).font(.body.weight(.semibold))
                if let handle, let url = URL(string: "https://github.com/\(handle)") {
                    Link("@\(handle)", destination: url).font(.subheadline)
                }
            }
            Text(role).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Settings › Memory & sync: the JIT pool (madeira.cfg pool), the video memory
/// budget (vram-mb), the file-backed swap tier (swap-mb, off by default, and
/// env.MADEIRA_SWAP_COVERAGE, which allocations it backs) and the in-process sync
/// engine (SyncEngine: fastsync by default, madsync or Wine's own). All are read when Madeira starts,
/// so changes apply after a restart. "All settings" opens every other option.
/// MADEIRA_RUNTIME_SETTINGS=0 hides this section.
/// A sheet opened from Settings; LibraryView presents it from the Form itself.
enum SettingsSheet: String, Identifiable {
    case allSettings, steamSignIn, gogSignIn, epicSignIn, eaSignIn, amazonSignIn, xboxSignIn, dock
    /// (storage-screen) The confirm sheet of Settings > Storage (StorageManager.swift).
    case storageDelete
    var id: String { rawValue }
}

/// The in-process synchronisation engine, one per session. Fastsync is the default:
/// madeira.cfg with neither inproc-sync nor env.MADEIRA_FASTSYNC, for which the app
/// exports MADEIRA_FASTSYNC=auto (WineProcessBridge.m). Madsync is inproc-sync = 1;
/// Wine standard sync is inproc-sync = 0 without a fastsync value, as it was written
/// while madsync was the default. Mirrors madeira_cfg_sync_engine (build/madeira_cfg.h).
/// Wine reads both once per app run, and never runs fastsync while madsync is on.
enum SyncEngine: String, CaseIterable, Identifiable {
    case madsync, fastsync, wine
    var id: String { rawValue }
    var label: String {
        switch self {
        case .madsync: return "Madsync"
        case .fastsync: return L("Fastsync (default)")
        case .wine: return L("Wine standard sync")
        }
    }
    /// The MADEIRA_FASTSYNC values Wine treats as "fastsync on" (sync.c, event.c).
    static let fastsyncValues: Set<String> = ["1", "on", "yes", "auto", "cells"]
    static var current: SyncEngine {
        let inproc = MadeiraConfig.get("inproc-sync")
        if inproc != nil && MadeiraConfig.bool("inproc-sync", default: false) { return .madsync }
        if let fast = MadeiraConfig.get("env.MADEIRA_FASTSYNC") { return fastsyncValues.contains(fast) ? .fastsync : .wine }
        return inproc == nil ? .fastsync : .wine
    }
    static func apply(_ engine: SyncEngine) {
        switch engine {
        case .madsync: MadeiraConfig.set("inproc-sync", "1"); MadeiraConfig.set("env.MADEIRA_FASTSYNC", nil)
        case .fastsync: MadeiraConfig.set("inproc-sync", nil); MadeiraConfig.set("env.MADEIRA_FASTSYNC", nil)
        case .wine: MadeiraConfig.set("inproc-sync", "0"); MadeiraConfig.set("env.MADEIRA_FASTSYNC", nil)
        }
    }
}

/// Runs the extension memory experiment (MemoryHostTest.m): whether memory
/// created by the MadeiraMemoryHost extension stays off Madeira's footprint.
/// Results in Documents/memhost-test.txt and the log.
struct MemoryHostTestRow: View {
    @State private var running = false
    @State private var last = ""
    private func test() {
        running = true
        last = "Starting…"
        MadeiraMemoryHostTest({ line in
            LogStore.shared.log("[memhost] \(line)")
            DispatchQueue.main.async { last = line }
        }, {
            DispatchQueue.main.async { running = false }
        })
    }
    var body: some View {
        Button(action: test) {
            Label(running ? "Testing extension memory…" : "Test extension memory", systemImage: "memorychip")
        }
        .disabled(running)
        .padRow("mem-host-test", when: !running, press: { test() })

        if !last.isEmpty {
            Text(last).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct RuntimeMemorySyncSettings: View {
    /// Opens a Settings sheet (LibraryView owns the presentation).
    var open: (SettingsSheet) -> Void = { _ in }
    /// Bumped when a Settings sheet closes, so the rows re-read madeira.cfg.
    var refresh = 0
    /// The keys this section and Settings › Display and Graphics own; All settings and the Settings
    /// search leave them out.
    static let featuredKeys: Set<String> = Set(["pool", "vram-mb", "swap-mb", "env.MADEIRA_SWAP_COVERAGE", "donor-pool-mb", "swap-wow64",
                                                "inproc-sync", "env.MADEIRA_FASTSYNC", "eco"]).union(GraphicsSettings.featuredKeys)
    // ml1241: 256 (the launch's lower bound) for the pool, 512 and 1024 for video memory
    // (winemetal accepts vram-mb >= 256), at the user's request.
    static let poolChoices = [0, 256, 512, 640, 768, 1024, 1152]          // 0 = the standard 896 MB
    static let vramChoices = [0, 512, 1024, 1536, 2048, 3072, 4096, 4352, 4608, 5120, 6144]   // 0 = automatic
    static let swapChoices = [0, 1024, 2048, 3072, 4096]
    static let donorPoolChoices = [0, 2048, 4096, 6144]   // ml1150: the donor pool, 512 MB regions
    /// The stored value "" (no key) and "classic" are the same rules, unless
    /// madeira.cfg has swap-mode = 2 (then no key means broad, ml1257).
    static let coverageChoices: [(String, String)] = [
        ("", L("Large allocations (8 MB+)")), ("blocks", L("All allocations of 1 MB+")), ("wide", L("1 MB+ and overflow")),
        ("broad", L("Whole reservations 4 MB+ (broad)")),
    ]
    @State private var poolMB = Self.intKey("pool")
    @State private var vramMB = Self.intKey("vram-mb")
    @State private var swapMB = Self.intKey("swap-mb")
    @State private var donorPoolMB = Self.intKey("donor-pool-mb")
    @State private var coverage = Self.currentCoverage()
    @State private var wow64 = MadeiraConfig.get("swap-wow64") ?? ""
    static let wow64Choices: [(String, String)] = [
        ("", "Donor RAM only"), ("1", "Donor RAM, then the swap file"), ("2", "Never tiered (RAM only)"),
    ]
    @State private var engine = SyncEngine.current
    @State private var eco = MadeiraConfig.bool("eco", default: false)
    @State private var changed = false

    /// The configured value in MB, shown as itself even when it is not one of the choices.
    static func intKey(_ key: String) -> Int { Int(MadeiraConfig.get(key) ?? "") ?? 0 }
    static func currentCoverage() -> String {
        let v = (MadeiraConfig.get("env.MADEIRA_SWAP_COVERAGE") ?? "").lowercased()
        if v.isEmpty { return swapModeBroad ? "broad" : "" }
        return v == "classic" ? "" : v
    }
    /// ml1257: madeira.cfg swap-mode = 2 selects broad coverage when
    /// env.MADEIRA_SWAP_COVERAGE is unset (virtual_ios.c ios_swap_config).
    static var swapModeBroad: Bool { (Int(MadeiraConfig.get("swap-mode") ?? "") ?? 1) >= 2 }
    /// (donor-alone) ml2200: donor-pool-mb without swap-mb starts the donor pool on its own
    /// (WineProcessBridge.m, virtual_ios.c ios_swap_init) unless madeira.cfg has donor-only = 0.
    /// So the Donor pool picker is open with the swap tier off, and the pickers that shape the
    /// tier are open while either stage is on.
    static var donorAlone: Bool { (Int(MadeiraConfig.get("donor-only") ?? "") ?? 1) != 0 }
    private var tierOn: Bool { swapMB > 0 || (donorPoolMB > 0 && Self.donorAlone) }
    static func gb(_ mb: Int) -> String {
        String(format: "%g GB", Double(mb) / 1024)   // 1.5, 4, 4.25 ...
    }

    private func mbPicker(_ title: String, key: String, value: Binding<Int>, choices: [Int],
                          zero: String, label: @escaping (Int) -> String, enabled: Bool = true) -> some View {
        let selection = Binding(get: { value.wrappedValue }, set: { mb in
            value.wrappedValue = mb; changed = true
            MadeiraConfig.set(key, mb > 0 ? String(mb) : nil)
            LogStore.shared.log("[runtime-settings] \(key)=\(mb)")
        })
        return Picker(title, selection: selection) {
            ForEach(choices, id: \.self) { mb in Text(mb == 0 ? zero : label(mb)).tag(mb) }
            if !choices.contains(value.wrappedValue) { Text("\(value.wrappedValue) MB").tag(value.wrappedValue) }
        }
        .padPicker("mem-\(key)", selection, choices, when: enabled)
    }

    var body: some View {
        Section {
            mbPicker(L("JIT pool"), key: "pool", value: $poolMB, choices: Self.poolChoices,
                     zero: L("Default (896 MB)"), label: { "\($0) MB" })
            mbPicker(L("Video memory"), key: "vram-mb", value: $vramMB, choices: Self.vramChoices,
                     zero: L("Automatic"), label: Self.gb)
            mbPicker(L("Swap tier"), key: "swap-mb", value: $swapMB, choices: Self.swapChoices,
                     zero: L("Off"), label: Self.gb)
            let coverageBinding = Binding(get: { coverage }, set: { mode in
                coverage = mode; changed = true
                // With swap-mode = 2 no key means broad, so classic is written out.
                MadeiraConfig.set("env.MADEIRA_SWAP_COVERAGE", mode.isEmpty ? (Self.swapModeBroad ? "classic" : nil) : mode)
                LogStore.shared.log("[runtime-settings] swap-coverage=\(mode.isEmpty ? "classic" : mode)")
            })
            Picker("Swap coverage", selection: coverageBinding) {
                ForEach(Self.coverageChoices, id: \.0) { Text($0.1).tag($0.0) }
                if !Self.coverageChoices.contains(where: { $0.0 == coverage }) { Text(coverage).tag(coverage) }
            }
            .disabled(!tierOn)
            // A greyed-out row is no item (settings-pad-rows), as it takes no tap.
            .padPicker("mem-swap-coverage", coverageBinding, Self.coverageChoices.map { $0.0 }, when: tierOn)
            mbPicker("Donor pool", key: "donor-pool-mb", value: $donorPoolMB, choices: Self.donorPoolChoices,
                     zero: "Off", label: Self.gb, enabled: !(swapMB == 0 && !Self.donorAlone))
                .disabled(swapMB == 0 && !Self.donorAlone)
            // ml2021: a 32-bit program's memory takes donor RAM but never the swap file unless asked
            // (madeira.cfg swap-wow64, virtual_ios.c ios_swap_wow64_policy).
            let wow64Binding = Binding(get: { wow64 }, set: { choice in
                wow64 = choice; changed = true
                MadeiraConfig.set("swap-wow64", choice.isEmpty ? nil : choice)
                LogStore.shared.log("[runtime-settings] swap-wow64=\(choice.isEmpty ? "donor" : choice)")
            })
            Picker("32-bit programs", selection: wow64Binding) {
                ForEach(Self.wow64Choices, id: \.0) { Text($0.1).tag($0.0) }
                if !Self.wow64Choices.contains(where: { $0.0 == wow64 }) { Text(wow64).tag(wow64) }
            }
            .disabled(!tierOn)
            .padPicker("mem-swap-wow64", wow64Binding, Self.wow64Choices.map { $0.0 }, when: tierOn)
            let engineBinding = Binding(get: { engine }, set: { choice in
                engine = choice; changed = true
                SyncEngine.apply(choice)
                LogStore.shared.log("[runtime-settings] sync-engine=\(choice.rawValue)")
            })
            Picker("Sync engine", selection: engineBinding) {
                ForEach(SyncEngine.allCases) { Text($0.label).tag($0) }
            }
            .padPicker("mem-sync-engine", engineBinding, Array(SyncEngine.allCases))
            let ecoBinding = Binding(get: { eco }, set: { on in
                eco = on; changed = true
                MadeiraConfig.set("eco", on ? "1" : nil)
                LogStore.shared.log("[runtime-settings] eco=\(on ? 1 : 0)")
            })
            Toggle("Eco mode", isOn: ecoBinding)
                .padToggle("mem-eco", ecoBinding)
            Button { open(.allSettings) } label: {
                Label("All settings (\(ConfigCatalog.generated.count - Self.featuredKeys.count) more)", systemImage: "slider.horizontal.3")
            }
            .padRow("mem-all-settings") { open(.allSettings) }
            MemoryHostTestRow()
        } header: { Text("Memory & sync") } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("JIT pool is the memory reserved at launch for translated x86 code (256 to 1152 MB; below 512 MB, large games can run out of room for it).")
                Text("Video memory is how much graphics memory games are told they have. Automatic sizes it from the memory free at launch. Too high can get Madeira closed for using too much memory; too low makes games keep reloading textures.")
                Text("Swap tier moves game data to a file on this device's storage when memory runs short, up to the chosen size, at some speed cost. Coverage decides which allocations it moves: large ones only (8 MB and up, the default), every allocation of 1 MB and up, or those plus allocations that overflow the game's address range. Broad backs every new reservation of 4 MB and up (madeira.cfg swap-min-mb moves the floor) as it is made, so the small commits games make inside it are covered too, and the swap tier size limits the storage it uses. Wider coverage saves more memory but can slow a game down.")
                Text("Donor pool gives the swap tier RAM that does not count against Madeira's memory limit: memory donated by Madeira's helper extension, which creates it, hands it over and exits, used before the swap file while the phone has memory to spare. It stops taking more when iOS reports memory pressure. Experimental. It works without the swap tier too: then no swap file is made, and memory the pool can't cover stays normal app memory.")
                Text("Sync engine: Fastsync (the default) handles events and semaphores in-process; its per-game options are in each game's details. Madsync is the older in-process engine. Wine standard sync uses neither. Only one engine runs at a time.")
                Text("Eco mode starts every game with its threads at a low priority, which saves power but makes games run slower. Off by default. It is meant for loading screens: Eco mode in the in-game menu turns it on and off while a game runs.")
                if changed { Text("Restart Madeira (close it from the app switcher) for these changes to apply.").foregroundStyle(.orange) }
            }
        }
        .onChange(of: refresh) { _, _ in
            poolMB = Self.intKey("pool"); vramMB = Self.intKey("vram-mb"); swapMB = Self.intKey("swap-mb"); donorPoolMB = Self.intKey("donor-pool-mb")
            coverage = Self.currentCoverage(); wow64 = MadeiraConfig.get("swap-wow64") ?? ""; engine = SyncEngine.current
            eco = MadeiraConfig.bool("eco", default: false)
        }
    }
}

struct LibraryPointerSettings: View {
    @ObservedObject private var input = InputSettings.shared
    /// The Session menu's More page: shorter notes.
    var compact = false
    /// Absolute, Relative or Touch; `touchMode` and `relative` stay mutually exclusive.
    private var mode: Binding<String> {
        Binding(get: { input.touchMode ? "touch" : (input.relative ? "relative" : "absolute") }, set: { value in
            input.touchMode = value == "touch"; input.relative = value == "relative"
            fputs("[frontend-pointer] mode=\(value)\n", stderr)
        })
    }
    var body: some View {
        Picker("Pointer mode", selection: mode) {
            Text("Absolute").tag("absolute"); Text("Relative").tag("relative"); Text("Touch").tag("touch")
        }.pickerStyle(.segmented)
        .padPicker("ptr-mode", mode, ["absolute", "relative", "touch"], when: !compact || PadSessionMenu.on)
        if compact {
            let note = input.touchMode ? L("Tap to position and click. Hold and move to drag. Two fingers: right click or scroll.")
                : (input.relative ? L("Drag for mouse-look. Tap to click.") : L("Drag like a trackpad, tap to click."))
            // A Bluetooth or USB mouse does nothing on iPhone until AssistiveTouch is on.
            Text(UIDevice.current.userInterfaceIdiom == .phone ? note + " " + L("Mouse users: turn on AssistiveTouch.") : note)
                .font(.caption).foregroundStyle(.secondary)
        } else {
        Text(input.touchMode ? L("Tap the screen to position and click. Hold and move to drag. Two fingers: right click or scroll.")
             : (input.relative ? L("Drag to send relative mouse movement for mouse-look. Tap to click.") : L("Drag the pointer like a trackpad. Tap to click.")))
            .font(.caption).foregroundStyle(.secondary)
        // A Bluetooth or USB mouse does nothing on iPhone until AssistiveTouch
        // is on (iOS routes pointer devices only through it); nothing says so.
        if UIDevice.current.userInterfaceIdiom == .phone {
            Text("Using a mouse? Turn on AssistiveTouch (Settings > Accessibility > Touch), then reopen Madeira.")
                .font(.caption).foregroundStyle(.secondary)
        }
        }
        LabeledContent("Touch sensitivity") {
            Slider(value: input.relative ? $input.sensRel : $input.sensAbs, in: 0.1...8)
        }
        // A steps the sensitivity up through a few values, then back to the lowest.
        .padSlider("ptr-sensitivity", input.relative ? $input.sensRel : $input.sensAbs, [0.25, 0.5, 1, 1.5, 2, 3, 4, 6, 8], when: !compact || PadSessionMenu.on)
        Toggle("Command works as Control", isOn: $input.commandIsControl)
            .padToggle("ptr-command-control", $input.commandIsControl, when: !compact || PadSessionMenu.on)

        Text(compact ? L("Command-C copies, Command-Z undoes.")
             : L("On the Wine desktop, a keyboard's Command key does what Control does in Windows programs: Command-C copies, Command-Z undoes. A tap of Command alone still opens the Start menu."))
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// Settings › Display and Graphics: the Direct3D 9, 11 and 12 routes and the Vulkan driver as plain
/// controls for madeira.cfg d3d9, d3d11, d3d12 and vulkan (read at each session start by
/// ContentView.swift and WineProcessBridge.m; docs/BUILDING.md 6b, 6c and 6d). Default
/// removes the key. The rows show the global file only: a game's own config lines
/// still win for that game. While the section is shown All settings leaves these
/// keys out (RuntimeMemorySyncSettings.featuredKeys); MADEIRA_GRAPHICS_SETTINGS=0
/// hides the section and puts them back in All settings.
struct GraphicsSettings: View {
    static let shown = MadeiraConfig.flag("MADEIRA_GRAPHICS_SETTINGS")   // 0: no Settings › Graphics section; d3d9, d3d11, d3d12 and vulkan are back in All settings
    static let keys: Set<String> = ["d3d9", "d3d11", "d3d12", "vulkan"]
    static let glBackendKey = "gl-backend"
    /// The keys All settings and the Settings search leave to this section.
    static var featuredKeys: Set<String> { shown ? (glPickerShown ? keys.union([glBackendKey]) : keys) : [] }
    /// wmgl-complete: the OpenGL picker below, from BOR1NG's (aaf2tbz) camhoc/Madeira PR 8.
    /// env.MADEIRA_GL_PICKER = 0 hides it, and gl-backend is back in All settings.
    static let glPickerShown = MadeiraConfig.flag("MADEIRA_GL_PICKER")
    /// Bumped when a Settings sheet closes, so the rows re-read madeira.cfg.
    var refresh = 0

    static let d3d9Choices: [(String, String)] = [
        ("", L("DXMT (default)")), ("native", L("DXMT native frontend (32-bit)")), ("wined3d", L("Wine wined3d on OpenGL (Zink)")),
    ]
    static let d3d11Choices: [(String, String)] = [("", L("DXMT (default)")), ("dxvk", L("DXVK on Vulkan (experimental)"))]
    static let d3d12Choices: [(String, String)] = [("", L("madeira-d3d12 (default)")), ("vkd3d", "vkd3d-proton on Vulkan")]
    static let vulkanChoices: [(String, String)] = [("", L("Automatic")), ("moltenvk", "MoltenVK"), ("kosmickrisp", "KosmicKrisp")]
    /// gl-backend: only the backends this build has are offered, and OpenGL ES always.
    static var glChoices: [(String, String)] {
        var choices: [(String, String)] = [("", L("Automatic"))]
        if hasZink { choices.append(("zink", L("Zink on MoltenVK"))) }
        if hasWineMetalGL { choices.append(("wmgl", L("WineMetalGL on Metal (experimental)"))) }
        choices.append(("gles", "OpenGL ES"))
        return choices
    }

    static func bundled(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent(path).path)
    }
    /// gl/libvulkan_kosmickrisp.dylib (docs/KOSMICKRISP.md); without it vulkan = kosmickrisp keeps Vulkan off.
    static let hasKosmicKrisp = bundled("gl/libvulkan_kosmickrisp.dylib")
    /// vkd3d-proton's DLLs are git-ignored build products (build/vkd3d-proton/build.sh).
    static let hasVkd3d = bundled("vulkan/arm64ec-windows/d3d12.dll") && bundled("vulkan/arm64ec-windows/d3d12core.dll")
    /// DXVK's DLLs are git-ignored build products too (build/dxvk/build.sh, docs/DXVK.md).
    static let hasDxvk = ["d3d11", "d3d10core", "dxgi"].allSatisfy { bundled("vulkan/arm64ec-windows/dxvk-\($0).dll") }
    /// The Zink OpenGL backend's library; without it the default backend is OpenGL ES, where wined3d finds no context.
    static let hasZink = bundled("gl/libOSMesa.dylib")
    /// WineMetalGL's library, the other desktop OpenGL backend (gl-backend = wmgl, docs/WINEMETALGL.md).
    static let hasWineMetalGL = bundled("gl/libwinemetalgl.dylib")
    /// KosmicKrisp takes the first Metal 4 device: iOS 26 with an A14 or newer.
    static let metal4: Bool = {
        #if targetEnvironment(simulator)
        return false
        #else
        if #available(iOS 26.0, *) { return MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false }
        return false
        #endif
    }()

    /// The stored value, trimmed and lowercased, "" when unset; d3d9 "emulated" is the default.
    static func current(_ key: String) -> String {
        let v = (MadeiraConfig.get(key) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return key == "d3d9" && v == "emulated" ? "" : v
    }
    static var resetKeys: Set<String> { glPickerShown ? keys.union([glBackendKey]) : keys }
    static var anySet: Bool { resetKeys.contains { MadeiraConfig.get($0) != nil } }

    @State private var d3d9 = Self.current("d3d9")
    @State private var d3d11 = Self.current("d3d11")
    @State private var d3d12 = Self.current("d3d12")
    @State private var vulkan = Self.current("vulkan")
    @State private var gl = Self.current(Self.glBackendKey)
    @State private var anySet = Self.anySet

    private func reload() {
        d3d9 = Self.current("d3d9"); d3d11 = Self.current("d3d11"); d3d12 = Self.current("d3d12")
        vulkan = Self.current("vulkan")
        gl = Self.current(Self.glBackendKey)
        anySet = Self.anySet
    }

    private func write(_ key: String, _ value: String?) {
        MadeiraConfig.set(key, value)
        anySet = Self.anySet
        LogStore.shared.log("[graphics-settings] \(key)=\(value ?? "(default)")")
    }

    /// A menu picker over `choices`; a stored value that is not one of them stays selectable as itself.
    private func choicePicker(_ title: String, key: String, value: Binding<String>, choices: [(String, String)],
                              other: (String) -> String = { "Other (\($0))" }) -> some View {
        Picker(title, selection: Binding(get: { value.wrappedValue }, set: { choice in
            value.wrappedValue = choice
            write(key, choice.isEmpty ? nil : choice)
        })) {
            ForEach(choices, id: \.0) { Text($0.1).tag($0.0) }
            if !choices.contains(where: { $0.0 == value.wrappedValue }) { Text(other(value.wrappedValue)).tag(value.wrappedValue) }
        }
        // A steps to the next choice (settings-pad-rows); a value not in `choices` steps to the first.
        .padRow("gfx-\(key)", when: !choices.isEmpty) {
            let choice = padNext(choices.map { $0.0 }, after: value.wrappedValue)
            value.wrappedValue = choice
            write(key, choice.isEmpty ? nil : choice)
        }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Text(text).font(.caption).foregroundStyle(warning ? Color.orange : Color.secondary)
    }

    private var d3d9Note: String {
        switch d3d9 {
        case "": return L("DXMT draws Direct3D 9 on Metal; 32-bit games run its frontend through the x86 translator.")
        case "native": return L("32-bit games run DXMT's Direct3D 9 frontend as native ARM64 code; 64-bit games are unchanged.")
        case "wined3d": return L("Experimental: 32- and 64-bit games use Wine's own Direct3D 9 on OpenGL, which needs the Zink OpenGL backend.")
        default: return L("A value Madeira does not know; Direct3D 9 games use DXMT.")
        }
    }
    private var d3d11Note: String {
        switch d3d11 {
        case "": return L("DXMT draws Direct3D 10 and 11 on Metal.")
        case "dxvk": return L("Experimental, 64-bit games only: Direct3D 10/11 and DXGI run through DXVK on Vulkan (MoltenVK unless a Vulkan driver is chosen below). Direct3D 12 then uses vkd3d-proton.")
        default: return L("A value Madeira does not know; Direct3D 10/11 games use DXMT.")
        }
    }
    private var d3d12Note: String {
        switch d3d12 {
        case "" where d3d11 == "dxvk": return L("With DXVK chosen above, Direct3D 12 games use vkd3d-proton on Vulkan: DXVK's DXGI shows only Vulkan devices.")
        case "": return L("Direct3D 12 games run on madeira-d3d12, Madeira's own Direct3D 12 on Metal.")
        case "vkd3d": return L("Experimental, 64-bit games only: Direct3D 12 runs through vkd3d-proton on Vulkan (MoltenVK unless a Vulkan driver is chosen below).")
        default: return L("A developer value; Direct3D 12 games run on madeira-d3d12.")
        }
    }
    private var vulkanNote: String {
        switch vulkan {
        case "": return L("Off, so games find no Vulkan, unless DXVK or vkd3d-proton is chosen above, which turns on MoltenVK.")
        case "moltenvk": return L("64-bit games get Vulkan through MoltenVK, the driver the Zink OpenGL backend also uses.")
        case "kosmickrisp": return L("Experimental: 64-bit games get Vulkan through Mesa's KosmicKrisp driver. Needs iOS 26 and an A14 chip or newer.")
        case "off", "0": return L("Off: games find no Vulkan, and DXVK and vkd3d-proton are not used even when chosen above.")
        default: return L("A Vulkan library named by path in madeira.cfg.")
        }
    }

    private var glNote: String {
        switch gl {
        case "": return Self.hasZink ? L("OpenGL games use Zink: desktop OpenGL from Mesa, on Vulkan through MoltenVK.")
                                     : L("This build has no Zink OpenGL backend, so OpenGL games get OpenGL ES.")
        case "zink": return L("OpenGL games use Zink: desktop OpenGL from Mesa, on Vulkan through MoltenVK.")
        case "wmgl": return L("Experimental: OpenGL games use WineMetalGL, desktop OpenGL 4.6 on Metal with no Vulkan layer.")
        case "gles": return L("OpenGL games get Apple's OpenGL ES 3.0; games that need desktop OpenGL do not start.")
        default: return L("A value Madeira does not know; OpenGL games get OpenGL ES.")
        }
    }

    var body: some View {
        Section {
            choicePicker(L("Direct3D 9"), key: "d3d9", value: $d3d9, choices: Self.d3d9Choices)
            note(d3d9Note)
            if d3d9 == "wined3d" {
                let backend = gl
                let desktopGL = backend == "wmgl" ? Self.hasWineMetalGL : Self.hasZink && (backend.isEmpty || backend == "zink")
                if !desktopGL {
                    note(backend == "wmgl" ? "madeira.cfg sets gl-backend = wmgl, but this build has no gl/libwinemetalgl.dylib, so wined3d cannot start."
                         : Self.hasZink ? "madeira.cfg sets gl-backend = \(backend); wined3d needs gl-backend = zink or wmgl."
                                        : L("This build has no Zink OpenGL backend (gl/ folder), so wined3d cannot start."), warning: true)
                }
            }

            choicePicker(L("Direct3D 10/11"), key: "d3d11", value: $d3d11,
                         choices: Self.hasDxvk || d3d11 == "dxvk" ? Self.d3d11Choices : Array(Self.d3d11Choices.prefix(1)))
            note(d3d11Note)
            if !Self.hasDxvk { note(L("DXVK is not in this build."), warning: d3d11 == "dxvk") }
            // dxvk-needs-driver (WineProcessBridge.m madeira_dxvk_lacks_driver)
            if d3d11 == "dxvk" && ["", "moltenvk", "static", "1"].contains(vulkan.lowercased()) {
                note(L("DXVK can't use MoltenVK, so games keep DXMT. Choose another Vulkan driver below to use DXVK."), warning: true)
            }
            if d3d11 == "dxvk" && !d3d12.isEmpty && d3d12 != "vkd3d" {
                note("Direct3D 12 is set to \(d3d12); with DXVK only vkd3d-proton can show Direct3D 12 games.", warning: true)
            }

            choicePicker(L("Direct3D 12"), key: "d3d12", value: $d3d12,
                         choices: Self.hasVkd3d || d3d12 == "vkd3d" ? Self.d3d12Choices : Array(Self.d3d12Choices.prefix(1)))
            note(d3d12Note)
            if !Self.hasVkd3d { note(L("vkd3d-proton is not in this build."), warning: d3d12 == "vkd3d") }

            choicePicker(L("Vulkan driver"), key: "vulkan", value: $vulkan,
                         choices: Self.hasKosmicKrisp || vulkan == "kosmickrisp" ? Self.vulkanChoices : Array(Self.vulkanChoices.prefix(2)),
                         other: { $0 == "off" || $0 == "0" ? L("Off") : L("Custom library") })
            note(vulkanNote)
            if !Self.hasKosmicKrisp {
                note(L("KosmicKrisp is not in this build (no gl/libvulkan_kosmickrisp.dylib)."), warning: vulkan == "kosmickrisp")
            } else if !Self.metal4 {
                note(L("This device has no Metal 4 GPU, so KosmicKrisp cannot start on it."), warning: vulkan == "kosmickrisp")
            }

            if Self.glPickerShown {
                choicePicker("OpenGL", key: Self.glBackendKey, value: $gl, choices: Self.glChoices)
                note(glNote)
                if gl == "wmgl" && !Self.hasWineMetalGL {
                    note(L("WineMetalGL is not in this build (no gl/libwinemetalgl.dylib), so OpenGL games get OpenGL ES."), warning: true)
                } else if gl == "zink" && !Self.hasZink {
                    note(L("Zink is not in this build (no gl/libOSMesa.dylib), so OpenGL games get OpenGL ES."), warning: true)
                }
            }

            Button("Reset to defaults") {
                for key in Self.resetKeys.sorted() { MadeiraConfig.set(key, nil) }
                LogStore.shared.log(Self.glPickerShown ? "[graphics-settings] reset: d3d9, d3d11, d3d12, vulkan and gl-backend removed"
                                                       : "[graphics-settings] reset: d3d9, d3d11, d3d12 and vulkan removed")
                reload()
            }
            .disabled(!anySet)
            .padRow("gfx-reset", when: anySet) {
                for key in Self.resetKeys.sorted() { MadeiraConfig.set(key, nil) }
                LogStore.shared.log(Self.glPickerShown ? "[graphics-settings] reset: d3d9, d3d11, d3d12, vulkan and gl-backend removed"
                                                       : "[graphics-settings] reset: d3d9, d3d11, d3d12 and vulkan removed")
                reload()
            }

        } header: { Text("Graphics") } footer: {
            Text(Self.glPickerShown ? "These write d3d9 / d3d11 / d3d12 / vulkan / gl-backend into madeira.cfg; changes apply at the next session start. Per-game overrides go in the game's custom config lines (Advanced › This game's config)." : "These write d3d9 / d3d11 / d3d12 / vulkan into madeira.cfg; changes apply at the next session start. Per-game overrides go in the game's custom config lines (Advanced › This game's config).")
        }
        .onChange(of: refresh) { _, _ in reload() }
    }
}

struct LibraryPillGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        if reduceTransparency { content.background(Color(uiColor: .secondarySystemBackground), in: Capsule()) }
        // (stock-apple) No interactive press glow: it is the suspected source of the smeared blobs (StockApple).
        else if #available(iOS 26, *) { content.glassEffect(StockApple.on ? .regular : .regular.interactive(), in: Capsule()) }
        else { content.background(.regularMaterial, in: Capsule()) }
    }
}

/// The in-game menu's panel: the system material, so the game shows through it
/// blurred (owner, 2026-10-28: the solid panel). The solid panel as before with
/// Reduce Transparency, or MADEIRA_MENU_BLUR=0.
struct SessionMenuBackground: ViewModifier {
    static let blur = MadeiraConfig.flag("MADEIRA_MENU_BLUR")   // 0: the in-game menu's solid panel, as before 2026-10-28
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28)
        if Self.blur && !reduceTransparency { content.background(.regularMaterial, in: shape) }
        else { content.background(Color(uiColor: .secondarySystemBackground), in: shape) }
    }
}

/// The performance overlay's look (OverlayStyle), under its figures in the in-game menu.
struct OverlayStyleSettings: View {
    @AppStorage(OverlayStyle.layoutKey) private var layout = "grid"
    @AppStorage(OverlayStyle.scaleKey) private var scale = 1.0
    @AppStorage(OverlayStyle.backgroundKey) private var background = "glass"
    @AppStorage(OverlayStyle.opacityKey) private var opacity = 1.0
    @AppStorage(OverlayStyle.labelsKey) private var labels = true
    @AppStorage(OverlayStyle.coloursKey) private var colours = false
    @AppStorage(OverlayStyle.refreshKey) private var refresh = 1.0
    @AppStorage(OverlayStyle.graphSecondsKey) private var graphSeconds = 4.0
    var body: some View {
        Group {
            Picker("Layout", selection: $layout) {
                ForEach(OverlayStyle.layouts, id: \.id) { Text($0.name).tag($0.id) }
            }.pickerStyle(.segmented)
            .padPicker("ss-ov-layout", $layout, OverlayStyle.layouts.map(\.id), when: PadSessionMenu.on)
            LabeledContent("Size") { Slider(value: $scale, in: 0.6...1.8, step: 0.05) }
                .padRange("ss-ov-size", $scale, in: 0.6...1.8, step: 0.05, when: PadSessionMenu.on)
            LabeledContent("Opacity") { Slider(value: $opacity, in: 0.3...1) }
                .padRange("ss-ov-opacity", $opacity, in: 0.3...1, step: 0.05, when: PadSessionMenu.on)
            LabeledContent("Background") {
                Picker("Background", selection: $background) {
                    ForEach(OverlayStyle.backgrounds, id: \.id) { Text($0.name).tag($0.id) }
                }.pickerStyle(.segmented).frame(maxWidth: 220)
            }.padPicker("ss-ov-back", $background, OverlayStyle.backgrounds.map(\.id), when: PadSessionMenu.on)
            Toggle("Labels", isOn: $labels).padToggle("ss-ov-labels", $labels, when: PadSessionMenu.on)
            Toggle("Colour by frame rate", isOn: $colours).padToggle("ss-ov-colours", $colours, when: PadSessionMenu.on)
            LabeledContent("Updates") {
                Picker("Updates", selection: $refresh) {
                    Text("0.5 s").tag(0.5); Text("1 s").tag(1.0); Text("2 s").tag(2.0)
                }.pickerStyle(.segmented).frame(maxWidth: 220)
            }.padPicker("ss-ov-updates", $refresh, [0.5, 1, 2], when: PadSessionMenu.on)
            LabeledContent("Graph span") {
                Picker("Graph span", selection: $graphSeconds) {
                    Text("2 s").tag(2.0); Text("4 s").tag(4.0); Text("8 s").tag(8.0)
                }.pickerStyle(.segmented).frame(maxWidth: 220)
            }.padPicker("ss-ov-span", $graphSeconds, [2.0, 4, 8], when: PadSessionMenu.on)
            Text("1% lows = slowest 1% of frames, last 10 s.")
                .font(.caption).foregroundStyle(.secondary)
            let reset: () -> Void = {
                layout = "grid"; scale = 1; background = "glass"; opacity = 1; labels = true; colours = false; refresh = 1; graphSeconds = 4
            }
            Button("Reset overlay style") { reset() }.font(.subheadline).padRow("ss-ov-reset", when: PadSessionMenu.on, press: reset)
        }.font(.subheadline)
    }
}

// Keep drag state in this small view. Global translation remains stable while
// the view moves; local coordinates feed its own movement back in.
struct LibraryFloatingItem: View {
    let isMenu: Bool
    let viewport: CGSize
    let insets: EdgeInsets
    @ObservedObject private var model = LibraryModel.shared
    @AppStorage private var nx: Double
    @AppStorage private var ny: Double
    @GestureState private var drag = CGSize.zero
    @State private var measured = CGSize(width: 48, height: 48)
    @State private var faded = false
    @State private var touched = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isMenu: Bool, viewport: CGSize, insets: EdgeInsets) {
        self.isMenu = isMenu; self.viewport = viewport; self.insets = insets
        _nx = AppStorage(wrappedValue: isMenu ? 0.92 : 0.25, isMenu ? "madeiraLibraryMenuX" : "madeiraLibraryMetricsX")
        _ny = AppStorage(wrappedValue: isMenu ? 0.12 : 0.08, isMenu ? "madeiraLibraryMenuY" : "madeiraLibraryMetricsY")
    }
    private func position(_ translation: CGSize) -> CGPoint {
        let left = insets.leading + measured.width / 2 + 8
        let top = insets.top + measured.height / 2 + 8
        return CGPoint(x: min(max(left, viewport.width * nx + translation.width), max(left, viewport.width - insets.trailing - measured.width / 2 - 8)),
                       y: min(max(top, viewport.height * ny + translation.height), max(top, viewport.height - insets.bottom - measured.height / 2 - 8)))
    }
    private func record(_ rect: CGRect) {
        if isMenu { model.menuButtonRect = rect } else { model.performanceRect = rect }
    }
    var body: some View {
        let center = position(drag)
        let rect = CGRect(x: center.x - measured.width / 2, y: center.y - measured.height / 2, width: measured.width, height: measured.height)
        Group {
            if isMenu {
                Button { touched += 1; model.showMenu() } label: {
                    Image(systemName: "line.3.horizontal").font(.title3.weight(.semibold)).frame(width: 48, height: 48)
                }.buttonStyle(.plain).modifier(LibraryPillGlass())
                    .opacity(faded && drag == .zero && !model.menu ? 0.3 : 1)
                    .accessibilityLabel(L("Game menu")).accessibilityHint(L("Drag to move"))
            } else { LibraryMetrics().accessibilityHint(L("Drag to move")) }
        }
        // The overlay's cells have fixed widths, so it takes its own size. A frame with a
        // maxWidth takes all the width it is offered: the overlay measured the screen's width,
        // and the drag could only centre it (the Column layout showed it most).
        .frame(maxWidth: isMenu ? 48 : nil)
        .fixedSize(horizontal: !isMenu, vertical: true)
        .background(GeometryReader { proxy in
            Color.clear.onAppear { measured = proxy.size }.onChange(of: proxy.size) { _, size in measured = size }
        })
        .contentShape(Rectangle())
        .highPriorityGesture(DragGesture(minimumDistance: 6, coordinateSpace: .global).updating($drag) { value, state, transaction in
            transaction.animation = nil; state = value.translation
        }.onEnded { value in
            let end = position(value.translation)
            withTransaction(Transaction(animation: nil)) {
                nx = end.x / max(1, viewport.width); ny = end.y / max(1, viewport.height); touched += 1
            }
        })
        .position(center)
        .onAppear { record(rect) }.onChange(of: rect) { _, value in record(value) }
        .onDisappear { record(.zero) }
        .task(id: touched) {
            guard isMenu else { return }
            faded = false
            do { try await Task.sleep(for: .seconds(3)); withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.5)) { faded = true } } catch { }
        }
    }
}

/// Everything the library draws over a running session: the starting screen,
/// the menu button, the performance overlay, live logs and the in-game menu.
/// It lives in TouchControlsOverlay's window, which is above the game surface.
struct LibraryHUD: View {
    /// Top offset for the overlays pinned to the top edge. This HUD ignores the
    /// safe area, and with the game view in portrait its reported top inset can
    /// be zero while the status bar is showing; the larger of the reported inset
    /// and the visible status bar's height is used.
    private func topInset(_ geo: GeometryProxy) -> CGFloat {
        max(geo.safeAreaInsets.top, Self.barReadLate ? statusBarHeight : Self.statusBarNow())
    }
    /// (hud-bar-late) The bar's height is read outside view updates: statusBarFrame first applies a pending
    /// status bar change, which lays the library's window out, and inside `body` that is a SwiftUI update
    /// within an update, which can stop the app as a game starts. From yabdelsa2862-lab/EmuPC aca7175b
    /// (Madeira based, GPL-3.0). env.MADEIRA_HUD_BAR_LATE = 0 in madeira.cfg reads it in `body` as before.
    private static let barReadLate = MadeiraConfig.flag("MADEIRA_HUD_BAR_LATE")
    @State private var statusBarHeight: CGFloat = 0
    private static func statusBarNow() -> CGFloat {
        UIApplication.shared.phoneScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.statusBarManager?.statusBarFrame.height ?? 0
    }
    @MainActor private func readStatusBar() async {
        guard Self.barReadLate else { return }
        // Twice: right after the update, and when the bar's own change has settled.
        for delay in [0, 600] {
            try? await Task.sleep(for: .milliseconds(delay))
            if Task.isCancelled { return }
            let bar = Self.statusBarNow()
            if bar != statusBarHeight { statusBarHeight = bar }
        }
    }
    @ObservedObject private var model = LibraryModel.shared
    @ObservedObject private var controls = TouchControlsModel.shared
    /// The once-per-game "iPadOS refused the pointer lock" notice.
    @ObservedObject private var hw = HardwareInput.shared
    @AppStorage(TouchControlStyle.key) private var controlStyle = "glass"
    /// A Madeira Dock start: its status, failure and Show desktop (DockStartScreen).
    @ObservedObject private var dockStart = DockStartScreen.shared
    private let sessionTools = MadeiraConfig.flag("MADEIRA_SESSION_TOOLS")
    /// The in-game menu's Diagnostics (frame capture, GPU sync), for testing: off
    /// unless madeira.cfg sets env.MADEIRA_SESSION_DIAGNOSTICS = 1. A capture
    /// writes render-target pixels to Documents/capture, which Files shows.
    private let sessionDiagnostics = MadeiraConfig.flag("MADEIRA_SESSION_DIAGNOSTICS", fallback: false)
    /// The in-game Session menu has three tabs (Controls, Display, Power) with their settings in place.
    /// MADEIRA_SESSION_TABS=0 brings back the one page with its three sub-pages (Touch button look,
    /// Overlay settings, Mouse, keyboard & battery).
    private let sessionTabs = MadeiraConfig.flag("MADEIRA_SESSION_TABS")
    /// The tab on show, and the two overlay groups that open in place (session-tabs).
    @State private var sessionTab = SessionTab.controls
    @State private var videoFramesChoice = VideoFrames.running
    @State private var overlayShowsOpen = false
    @State private var overlayLookOpen = false
    /// The developer overlay's ECO and F pills, which a library session does not
    /// show; read again each time the menu opens.
    @State private var eco = madeira_get_eco() != 0
    @State private var fenceMode = FPSOverlayFenceMode.current
    @State private var captureRefused = false   // capture-dx12-note
    @State private var launchVisible = false
    /// The starting screen came up under the Play button's flood (LaunchCurtain): the
    /// cover's frame it gathers into, and whether it has landed there.
    @State private var curtained = false
    @State private var coverFrame: CGRect = .zero
    @State private var coverLanded = true
    /// The artwork the launch flood carried (cover and backdrop), shown here as well.
    @ObservedObject private var curtain = LaunchCurtain.shared
    /// The Session menu's Controller binds page (keyboard-and-mouse mode).
    @State private var bindsPage = false
    @State private var assistPage = false
    /// The Session menu's sub-page: "touch", "overlay" or "more"; nil is the main page.
    @State private var sessionSub: String?
    /// Content height of each Session page ("" is the main page), so the card fits the page shown.
    @State private var sessionHeights: [String: CGFloat] = [:]
    @State private var sessionLastHeight: CGFloat?
    @State private var sessionSliding = false
    @State private var sessionHeaderH: CGFloat = 64
    /// The Session menu's Friends page (Madeira Dock sessions).
    @State private var friendsPage = false
    /// (get-help-froze) The Get Help sheet opened from the Session menu while the game runs.
    @State private var frozeHelp = false
    /// The status shown on the Friends page; Offline never reaches here (friends are off for that session).
    @State private var steamStatus = SteamOnlineStatus.current
    @ObservedObject private var dockFriends = DockFriends.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if model.startingScreen, let entry = model.startingEntry {
                    // An opaque base first, so the desktop never shows through while the
                    // backdrop fades in; the backdrop settles from a slight zoom and the
                    // screen's parts arrive one after another (LaunchEntrance).
                    Color.black.ignoresSafeArea().opacity(curtained || launchVisible ? 1 : 0)
                        .animation(.easeOut(duration: 0.12), value: launchVisible)
                        .opacity(curtain.hidesStartingScreen ? 0 : 1)
                    // (classic-start) The game's wide artwork, dimmed. Off: the Madeira island, or with
                    // stock-apple-stage4 Apple's plain grouped background.
                    Group {
                        if ClassicStart.on { ClassicStartBackdrop(entry: entry, steamID: classicSteamID(entry)) } else { StockStartBackground() }
                    }
                        .scaleEffect(launchVisible || reduceMotion ? 1 : 1.12)
                        .ignoresSafeArea()
                        .opacity(launchVisible ? 1 : 0)
                        .animation(reduceMotion ? .easeOut(duration: 0.15) : .easeOut(duration: 1.1), value: launchVisible)
                        .opacity(curtain.hidesStartingScreen ? 0 : 1)
                    // Hidden while the flood is still growing over the details page; drawn
                    // (and measured) all the same.
                    Group {
                        if ClassicStart.on { classicLaunch(entry, geometry: geo) } else { newLookLaunch(entry, geometry: geo) }
                    }
                        .opacity(curtain.hidesStartingScreen ? 0 : 1)
                }
                if !model.startingScreen && model.performance { LibraryFloatingItem(isMenu: false, viewport: geo.size, insets: geo.safeAreaInsets) }
                if model.liveLogs && !model.startingScreen { LibraryLiveLogs().frame(maxWidth: 550, maxHeight: 140).padding(.top, topInset(geo) + 60).padding(.horizontal, 12).allowsHitTesting(false) }
                if !model.sessionMessage.isEmpty && !model.startingScreen { Text(model.sessionMessage).font(.caption).padding(10).background(.regularMaterial, in: Capsule()).frame(maxWidth: .infinity).padding(.top, topInset(geo) + 12).allowsHitTesting(false) }
                if !model.startingScreen && !model.menu { MouseLockToast().frame(maxWidth: .infinity).padding(.top, topInset(geo) + (model.sessionMessage.isEmpty ? 12 : 56)).animation(.easeInOut, value: hw.lockDropped) }
                // (heat-hold, power-notice) The heat and Low Power Mode / Eco mode notices (FPSOverlay.swift, ThermalPacing).
                if !model.startingScreen && !model.menu {
                    HeatPowerToast(maxWidth: min(480, geo.size.width - 60)).frame(maxWidth: .infinity)
                        .padding(.top, topInset(geo) + (model.sessionMessage.isEmpty ? 12 : 56) + (hw.lockDropped || hw.lockRefusedHint ? 56 : 0))
                }
                // iPadOS refused the pointer lock (HardwareInput.swift, LockRefusedNotice): once per game.
                if hw.lockRefusedHint && !hw.lockDropped && !model.startingScreen && !model.menu {
                    // Two lines at most widths: a rounded box, not a capsule. The text's width is
                    // capped before the box is drawn, so the box wraps it.
                    Text(LockRefusedNotice.text).font(.caption).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: min(480, geo.size.width - 60))
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .frame(maxWidth: .infinity)
                        .padding(.top, topInset(geo) + (model.sessionMessage.isEmpty ? 12 : 56))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
                if !model.startingScreen { LibraryFloatingItem(isMenu: true, viewport: geo.size, insets: geo.safeAreaInsets) }
                if model.menu {
                    Color.black.opacity(SessionMenuBackground.blur ? 0.3 : 0.5).ignoresSafeArea().onTapGesture { model.menu = false }.transition(.opacity)
                    (bindsPage ? AnyView(bindsMenu) : assistPage ? AnyView(assistMenu) : friendsPage ? AnyView(friendsMenu) : AnyView(menu))
                        .frame(width: min(460, geo.size.width - 32), height: sessionCardHeight(min(650, geo.size.height - geo.safeAreaInsets.top - geo.safeAreaInsets.bottom - 24)))
                        .modifier(SessionMenuBackground())
                        .clipShape(RoundedRectangle(cornerRadius: 28))
                        .overlay(RoundedRectangle(cornerRadius: 28).stroke(.white.opacity(0.15)))
                        .shadow(color: .black.opacity(0.6), radius: 30, y: 12)
                        .modifier(SessionMenuPad(on: sessionTabs))
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: model.menu)
            .task(id: "\(geo.size) \(model.startingScreen) \(model.menu)") { await readStatusBar() }
            .onAppear {
                // Under the Play button's flood (LaunchCurtain): once laid out, hand the
                // cover's frame over and let the flood gather into it. Otherwise the
                // parts arrive in turn (LaunchEntrance).
                if model.startingScreen, LaunchCurtain.shared.covering {
                    curtained = true; coverLanded = false
                    // Drawn at once, without its own entrance: the flood is the entrance,
                    // and it runs on Core Animation while this thread starts the session.
                    var now = Transaction(); now.disablesAnimations = true
                    withTransaction(now) { launchVisible = true }
                    // The cover it lands on (classicLaunch, newLookLaunch): the same corner and shadow.
                    let style = ClassicStart.on ? ClassicStart.coverStyle(wide: geo.size.width > geo.size.height) : LaunchCurtain.CoverStyle(corner: NewLook.coverRadius, shadowOpacity: 0.5, shadowRadius: 14,
                                                         shadowOffset: CGSize(width: 0, height: 8))
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(160))
                        LaunchCurtain.shared.handOff(to: coverFrame, style: style, landed: { coverLanded = true })
                    }
                } else {
                    withAnimation(.easeOut(duration: reduceMotion ? 0.15 : 0.35)) { launchVisible = true }
                }
            }
            .preferredColorScheme(.dark)
        }.ignoresSafeArea()
        .onAppear {
            model.saveCurrentProfile()
            if model.startingScreen, !model.menu {
                LibraryController.shared.configure(enabled: model.enabled, ownsInput: true)
            }
        }
        // (get-help-auto) Get Help over the starting screen: by itself a second after "Madeira Dock
        // stopped", or from its Get Help button; closing it goes back to the library.
        .modifier(GetHelpStartScreen())
        // (new-look) The new look's starting screen takes the controller (Stop, Get Help, the live
        // log) until the game shows; then the pad is the game's again.
        .onChange(of: model.startingScreen) { _, starting in
            if ClassicStart.on, !starting { LaunchCurtain.shared.dropArt() }   // (classic-start) the game's memory
            guard !model.menu else { return }
            LibraryController.shared.configure(enabled: model.enabled, ownsInput: starting)
            LogStore.shared.log("[pad-highlight] starting screen \(starting ? "takes" : "gives back") the controller")
        }
        // (pad-start-screen) The session's start gave the pad to the game while this screen stays up
        // (preparing, then launching: startingScreen never changed): take it back.
        .onChange(of: model.launching) { _, launching in
            guard PadStartScreen.on, launching, !model.menu, !LibraryController.shared.ownsInput else { return }
            LibraryController.shared.configure(enabled: model.enabled, ownsInput: true)
            LogStore.shared.log("[pad-highlight] starting screen keeps the controller")
        }
        .onDisappear { if ClassicStart.on, !model.startingScreen { LaunchCurtain.shared.dropArt() } }
        .sheet(isPresented: $frozeHelp) {
            if let entry = model.activeEntry {
                GetHelpSheet(target: GetHelpTarget(title: entry.title, windowsPath: entry.windowsPath, reason: "player", live: true))
                    .modifier(ClaimGamepadEvents())
                    .padLayer("get-help", back: nil)   // its own layer, as from the game's page
                    .logScreen("get help (stuck): \(entry.title)")
            }
        }
        .onChange(of: model.menu) { _, open in
            LibraryController.shared.configure(enabled: model.enabled, ownsInput: open || model.startingScreen)
            if !open { bindsPage = false; assistPage = false; friendsPage = false; sessionSub = nil }
            if open { dockFriends.refresh() }
            if !open { model.saveCurrentProfile() }
            if open { eco = madeira_get_eco() != 0; fenceMode = FPSOverlayFenceMode.current }
        }
        .onReceive(LibraryController.shared.commands) { command in
            // (pad-session-menu) Get Help over the menu has the controller: B closes it, not the menu under it.
            if PadSessionMenu.on, frozeHelp { return }
            if command == "menu" {
                if model.menu { model.menu = false } else {
                    model.showMenu()
                    // Opened by the controller: the highlight shows at once, on the menu's layer (it opens with the next layout).
                    if PadSessionMenu.on, sessionTabs { DispatchQueue.main.async { if LibraryModel.shared.menu { PadHighlight.shared.show() } } }
                }
            }
            // (pad-session-menu) B on Controller binds, Gyro aim or Friends goes back to the menu.
            else if command == "back", model.menu, PadSessionMenu.on, bindsPage || assistPage || friendsPage {
                bindsPage = false; assistPage = false; friendsPage = false
            }
            else if command == "back", model.menu { model.menu = false }
            // LB / RB switch the Session menu's tabs (session-tabs), on the tabs page only.
            else if model.menu, sessionTabs, !(bindsPage || assistPage || friendsPage), command == "previous" || command == "next" {
                let all = SessionTab.allCases
                if let i = all.firstIndex(of: sessionTab), all.indices.contains(i + (command == "next" ? 1 : -1)) {
                    sessionTab = all[i + (command == "next" ? 1 : -1)]
                    if PadSessionMenu.on { PadHighlight.shared.move(toAny: ["ss-tabs"]) }   // the old tab's row is gone
                }
            }
        }
        // (pad-session-menu) A page opened from the menu: its first row; back in the menu: the row that opened it.
        .onChange(of: bindsPage) { _, open in sessionPadPage(open, "ss-binds") }
        .onChange(of: assistPage) { _, open in sessionPadPage(open, "ss-assist") }
        .onChange(of: friendsPage) { _, open in sessionPadPage(open, "ss-friends") }
    }
    /// (pad-session-menu) The highlight moves once the page that came in is laid out.
    private func sessionPadPage(_ open: Bool, _ row: String) {
        guard PadSessionMenu.on, sessionTabs, model.menu else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            MainActor.assumeIsolated {
                guard LibraryModel.shared.menu else { return }
                PadHighlight.shared.move(toAny: open ? [] : [row, "ss-tabs"])
            }
        }
    }
    /// The starting screen's cover: a Dock start shows the game's
    /// Steam artwork by App ID, any other session its library artwork. A Steam game
    /// without its own cover shows Steam's while it gets ready too, and the cover the
    /// launch flood carried when there is one (the same pixels it lands on).
    private func launchSteamID(_ entry: LibraryEntry) -> Int? {
        dockStart.appID ?? (entry.coverFile == nil ? entry.steamAppID : nil)
    }
    @ViewBuilder private func launchCover(_ entry: LibraryEntry) -> some View {
        if let image = curtain.cover(for: launchSteamID(entry)) {
            Image(uiImage: image).resizable().scaledToFill()
        } else if let appID = launchSteamID(entry) { SteamGameArtwork(appID: appID) } else { LibraryArtwork(entry: entry) }
    }
    /// What the start is doing before the Dock reports (or for a game without Dock).
    private var launchIdleStatus: String {
        if OutsideEngineSession.shared.running { return OutsideEngineSession.shared.status }   // (engine-switch)
        if model.activeEntry?.runsOnWineLinux == true { return ObeliskLinuxSession.shared.loadingDescription }
        if let entry = model.preparing { return model.startingJIT == entry.id ? L("Enabling JIT…") : L("Getting ready…") }
        return model.launchSlow ? L("Still starting…") : L("Starting your game…")
    }

    /// What the Dock start is doing (DockStartStatus), read once a second.
    private var dockStatus: String {
        MainActor.assumeIsolated {
            let progress = DockInstallers.poll(drive: MadeiraDock.drive)
            // The host starts at once, or after this start's one-time installs finished.
            let hostDue = DockInstallers.finishedAt ?? model.launchStartedAt
            return DockStartStatus.text(MadeiraDock.pollReport().fields, installers: DockInstallers.script != nil,
                                        installerProgress: progress, installsFinished: DockInstallers.finishedAt != nil,
                                        waited: Date().timeIntervalSince(hostDue),
                                        restartHint: DockInstallers.installsOnly
                                            ? (model.installsRestartReady ? DockInstallers.closeWords : DockInstallers.closingWords) : nil,
                                        stuckWords: MadeiraConfig.flag("MADEIRA_STEAM_STUCK_WORDS", fallback: true))
        }
    }

    /// Gyro aim and turbo, as a page of the Session menu; each change reaches the
    /// pad at once (model.padAssist) and is saved to the game.
    private var assistMenu: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Session", systemImage: "chevron.left") { assistPage = false }.buttonStyle(.borderless)
                Spacer()
                Text("Gyro aim, turbo & macros").font(.headline)
                Spacer()
                Button("Reset") { model.padAssist = nil; model.saveCurrentProfile() }
                    .buttonStyle(.borderless).disabled(model.padAssist == nil)
                Button("Done") { model.menu = false }.buttonStyle(.bordered)
            }.padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 8)
            Form {
                PadAssistPage(settings: Binding(get: { model.padAssist }, set: { model.padAssist = $0; model.saveCurrentProfile() }))
            }.scrollContentBackground(.hidden).modifier(PadSettingsForm(on: PadSessionMenu.on))
        }
    }

    /// Controller binds, as a page of the Session menu: a Form, so the rows read
    /// like Game details; the driver takes each change at once (model.controllerBinds).
    private var bindsMenu: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Session", systemImage: "chevron.left") { bindsPage = false }.buttonStyle(.borderless)
                Spacer()
                Text("Controller binds").font(.headline)
                Spacer()
                Button("Reset") { model.controllerBinds = [:]; model.padMouseVertical = 1; model.saveCurrentProfile() }
                    .buttonStyle(.borderless).disabled(model.controllerBinds.isEmpty && model.padMouseVertical == 1)
                Button("Done") { model.menu = false }.buttonStyle(.bordered)
            }.padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 8)
            Form {
                ControllerBindsPage(binds: Binding(get: { model.controllerBinds.isEmpty ? nil : model.controllerBinds },
                                                   set: { model.controllerBinds = $0 ?? [:]; model.saveCurrentProfile() }),
                                    mouseVertical: Binding(get: { model.padMouseVertical == 1 ? nil : model.padMouseVertical },
                                                           set: { model.padMouseVertical = $0 ?? 1; model.saveCurrentProfile() }),
                                    controls: controls.controls)
            }.scrollContentBackground(.hidden).modifier(PadSettingsForm(on: PadSessionMenu.on))
        }
    }

    /// Friends from the running Madeira Dock session: Join a friend's lobby in
    /// this game, or Invite a friend (to this player's lobby when in one).
    private var friendsMenu: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Session", systemImage: "chevron.left") { friendsPage = false }.buttonStyle(.borderless)
                Spacer()
                Text("Friends").font(.headline)
                Spacer()
                Button("Done") { model.menu = false }.buttonStyle(.bordered)
            }.padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 8)
            Picker("Status", selection: Binding(get: { steamStatus }, set: { steamStatus = $0; dockFriends.setStatus($0) })) {
                ForEach(SteamOnlineStatus.allCases.filter { $0 != .offline }) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .padPicker("ss-status", Binding(get: { steamStatus }, set: { steamStatus = $0; dockFriends.setStatus($0) }), SteamOnlineStatus.allCases.filter { $0 != .offline },
                       when: PadSessionMenu.on && dockFriends.pending == nil && dockFriends.available)
            .padding(.horizontal, 22).padding(.bottom, 8)
            .disabled(dockFriends.pending != nil || !dockFriends.available)
            if dockFriends.friends.isEmpty {
                Spacer()
                Group {
                    if dockFriends.available { Text("No friends yet") } else { Text("Friends are available while the game runs") }
                }
                .foregroundStyle(.secondary)
                Spacer()
            } else {
                List(dockFriends.friends, id: \.steamID) { friend in
                    DockFriendRow(friend: friend, model: dockFriends)
                }.scrollContentBackground(.hidden).modifier(PadSettingsForm(on: PadSessionMenu.on))
            }
        }
        .task {
            while !Task.isCancelled {
                dockFriends.refresh()
                try? await Task.sleep(for: .seconds(dockFriends.pending == nil ? 3 : 0.5))
            }
        }
    }

    /// The Session menu is a main page and three sub-pages (Touch look, Overlay style, More).
    /// Controller binds, Gyro aim & turbo and Friends stay pages of their own.
    @ViewBuilder private var menu: some View {
        if sessionTabs { sessionTabsMenu } else { classicMenu }
    }

    private var classicMenu: some View {
        ZStack {
            if let sub = sessionSub {
                // Each page is flattened to one layer, so the slide moves two bitmaps (no per-row
                // blending against the other page) and nothing fades: a pure move, one shared glass.
                sessionSubPage(sub)
                    .compositingGroup()
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
            } else {
                sessionMain
                    .compositingGroup()
                    .transition(reduceMotion ? .identity : .move(edge: .leading))
            }
        }
        .clipped()
    }

    /// The push/pop slide of the Session menu's sub-pages (iOS navigation style); none under Reduce Motion.
    private var sessionSlide: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.3) }

    private func goSession(_ sub: String?) {
        withAnimation(sessionSlide) { sessionSub = sub }
        // Height refinements that arrive mid-slide (lazy rows settling) snap instead of starting a second animation.
        sessionSliding = true
        Task { @MainActor in try? await Task.sleep(for: .milliseconds(350)); sessionSliding = false }
    }

    /// Reports a Session page's content height so the card can fit it (iOS 18+; older systems keep the full height).
    /// No Session page gets a card shorter than this: a lazy list can report a near-zero content height
    /// before its rows exist, and a card that small shows only the header and slides off.
    private static let sessionCardFloor: CGFloat = 220

    @ViewBuilder private func fitsSessionCard<V: View>(_ key: String, extra: CGFloat = 0, _ view: V) -> some View {
        if #available(iOS 18.0, *) {
            view.onScrollGeometryChange(for: CGFloat.self, of: { $0.contentSize.height + $0.contentInsets.top + $0.contentInsets.bottom + extra + (extra > 0 ? 12 : 0) }) { _, h in
                // A reading under the floor is a lazy list that has not built its rows yet: ignore it
                // (the card keeps the last good height, or the full height when there is none).
                guard h >= Self.sessionCardFloor else { return }
                // Only the page on show reports (the page sliding out must not overwrite the height),
                // and a change under half a point is noise.
                guard key == sessionPageKey, abs(h - (sessionHeights[key] ?? -1)) > 0.5 else { return }
                if sessionSliding && sessionHeights[key] != nil {
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { sessionHeights[key] = h; sessionLastHeight = h }
                } else {
                    withAnimation(sessionSlide) { sessionHeights[key] = h; sessionLastHeight = h }
                }
            }
        } else {
            view
        }
    }

    /// The card's height: the Session page's content, up to `limit`; the full `limit` until it is known.
    private func sessionCardHeight(_ limit: CGFloat) -> CGFloat {
        guard !(bindsPage || assistPage || friendsPage) else { return limit }
        guard let h = sessionHeights[sessionPageKey] ?? sessionLastHeight else { return limit }
        return min(limit, max(h, Self.sessionCardFloor))
    }

    /// The key of the Session page on show in `sessionHeights`: the tab (session-tabs), or the
    /// classic layout's sub-page ("" is its main page).
    private var sessionPageKey: String { sessionTabs ? "tab:" + sessionTab.rawValue : (sessionSub ?? "") }

    private var controllerTitle: String {
        switch model.controllerMode {
        case "dinput": return L("XInput / DInput")
        case "keys": return L("Keyboard & mouse")
        default: return L("Game's own")
        }
    }

    /// FPS limit and Aspect, as two small pickers side by side.
    private func pickerBox<Content: View>(_ title: String, @ViewBuilder _ picker: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringKey(title)).font(.caption).foregroundStyle(.secondary)
            picker()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14))
    }

    private func sessionRow(_ title: String, subtitle: String? = nil, symbol: String? = nil, color: Color = .gray, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(color, in: RoundedRectangle(cornerRadius: 7))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(LocalizedStringKey(title))
                    if let subtitle { Text(LocalizedStringKey(subtitle)).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 9).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var sessionMain: some View {
        fitsSessionCard("", sessionMainScroll)
    }

    private var sessionMainScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack { Label("Session", systemImage: "gamecontroller.fill").font(.title2.bold()); Spacer(); Button("Done") { model.menu = false }.buttonStyle(.bordered) }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    Button { controls.visible.toggle() } label: {
                        SessionTileLabel(title: "Touch controls", symbol: "hand.tap", on: controls.visible)
                    }.buttonStyle(.plain)
                    Button { controls.visible = true; controls.editing = true; model.menu = false } label: {
                        SessionTileLabel(title: "Edit controls", symbol: "slider.horizontal.3")
                    }.buttonStyle(.plain)
                    Button { model.menu = false; LibraryKeyboard.show() } label: {
                        SessionTileLabel(title: "Keyboard", symbol: "keyboard")
                    }.buttonStyle(.plain)
                    if DesktopKeys.barEnabled {
                        Button { model.menu = false; LibraryKeyBar.toggle() } label: {
                            SessionTileLabel(title: "Key bar", symbol: "keyboard.badge.ellipsis", on: LibraryKeyBar.visible)
                        }.buttonStyle(.plain)
                    }
                    if GamepadInput.keyboardMouseAvailable {
                        Menu {
                            Picker("Controller", selection: Binding(get: { model.controllerMode ?? "" },
                                                                    set: { model.controllerMode = $0.isEmpty ? nil : $0; model.saveCurrentProfile() })) {
                                Text("Game's own support").tag("")
                                Text("XInput and DirectInput").tag("dinput")
                                Text("Keyboard and mouse").tag("keys")
                            }
                            if model.controllerMode == "keys" {
                                Button("Controller binds", systemImage: "gamecontroller") { bindsPage = true }
                            }
                        } label: {
                            SessionTileLabel(title: "Controller", symbol: "gamecontroller", subtitle: controllerTitle)
                        }.buttonStyle(.plain)
                    }
                    if GamepadInput.enabled {
                        Button { assistPage = true } label: {
                            SessionTileLabel(title: "Gyro aim, turbo & macros", symbol: "gyroscope")
                        }.buttonStyle(.plain)
                    }
                    Button { model.performance.toggle() } label: {
                        SessionTileLabel(title: "Performance overlay", symbol: "speedometer", on: model.performance)
                    }.buttonStyle(.plain)
                    if model.canPause || model.paused {
                        Button { model.setPaused(!model.paused); if model.paused { model.menu = false } } label: {
                            SessionTileLabel(title: model.paused ? "Resume" : "Pause", symbol: model.paused ? "play.fill" : "pause.fill", on: model.paused)
                        }.buttonStyle(.plain)
                    }
                    if GameScreenshot.enabled {
                        Button { model.menu = false; GameScreenshot.take() } label: {
                            SessionTileLabel(title: "Screenshot", symbol: "camera")
                        }.buttonStyle(.plain)
                    }
                    MagnifierRow(tile: true)
                }
                // The named layouts (Xbox controller, custom ones) live here in a session: this
                // menu replaces the overlay's top bar, where the same menu sits outside the library.
                if controls.visible && ControlPresetsModel.enabled {
                    ControlLayoutMenu(style: .card, onEdit: { controls.visible = true; controls.editing = true; model.menu = false }) { openedEditor in
                        model.saveCurrentProfile()
                        if openedEditor { model.menu = false }
                    }
                }
                HeatHoldRow()   // (heat-hold) shown only while a hold is on
                HStack(spacing: 10) {
                    pickerBox("FPS limit") { FPSChoice(mode: Binding(get: { model.fpsMode }, set: { model.setFPS($0) }), compact: true) }
                    // Saved to the game with the rest of the session's profile.
                    // MADEIRA_SESSION_TOOLS=0 hides it.
                    if sessionTools {
                        pickerBox("Aspect & scaling") {
                            Picker("Aspect & scaling", selection: $model.displayMode) {
                                ForEach(DisplayMode.allCases, id: \.self) { mode in Label(mode.label, systemImage: mode.symbol).tag(mode) }
                            }.pickerStyle(.menu).labelsHidden().padding(.leading, -8)
                        }
                    }
                }
                VStack(spacing: 0) {
                    sessionRow("Touch button look", subtitle: "Size, see-through, glass or solid", symbol: "hand.tap.fill", color: .blue) { goSession("touch") }
                    Divider().padding(.leading, 56)
                    sessionRow("Overlay settings", subtitle: "Which stats, position, size, colours", symbol: "chart.bar.fill", color: .green) { goSession("overlay") }
                    Divider().padding(.leading, 56)
                    sessionRow("Mouse, keyboard & battery", subtitle: "Pointer mode, Command key, Eco mode", symbol: "gearshape.fill", color: .gray) { goSession("more") }
                    if dockFriends.available {
                        Divider().padding(.leading, 14)
                        sessionRow("Friends") { steamStatus = SteamOnlineStatus.current; friendsPage = true }
                    }
                }.background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14))
                frozeRow
                // Red label and symbol; the menu's .primary style would otherwise win.
                let quit = Button(role: .destructive) { model.quitToLibrary() } label: {
                    VStack(spacing: 2) {
                        Label("Quit game", systemImage: "stop.circle").foregroundStyle(.red)
                        Text("unsaved is lost").font(.caption2).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).tint(.red)
                if let appID = model.activeEntry?.steamAppID, SteamOwnedLibrary.cloudQuitEnabled {
                    SteamCloudQuitRow(appID: appID, beside: AnyView(quit))
                    .buttonStyle(.borderless)
                } else {
                    quit
                }
                if model.dockGameEnded {
                    Button {
                        LogStore.shared.log("[frontend] closing Madeira after the Dock game ended")
                        MadeiraReopen.run { exit(0) }
                    } label: {
                        Label(MadeiraReopen.closeTitle, systemImage: "checkmark.circle")
                    }
                    Text("The game and Steam have closed, and Steam has saved. Madeira runs one game each time it is opened: open it again to play.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.forceCloseOffered {
                    Button(role: .destructive) {
                        LogStore.shared.log("[frontend] force close: the program ignored the close request; closing Madeira", level: .error)
                        exit(0)
                    } label: {
                        Label("Force close Madeira", systemImage: "xmark.octagon").foregroundStyle(.red)
                    }.tint(.red)
                    Text("The game did not respond to Quit game. This closes Madeira at once: unsaved progress, and settings the game changed in this session, are lost.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
                .foregroundStyle(.primary)
        }
        .scrollIndicators(.visible)
    }

    /// Touch look, Overlay style and More: Forms under a Back header, like the other pages.
    private func sessionSubPage(_ sub: String) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button("Session", systemImage: "chevron.left") { goSession(nil) }.buttonStyle(.borderless)
                Spacer()
                Text(sub == "touch" ? "Touch button look" : sub == "overlay" ? "Overlay settings" : "Mouse, keyboard & battery").font(.headline)
                Spacer()
                Button("Done") { model.menu = false }.buttonStyle(.bordered)
            }.padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 8)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sessionHeaderH = $0 }
            fitsSessionCard(sub, extra: sessionHeaderH, Form {
                Group {
                    if sub == "touch" { touchLookRows } else if sub == "overlay" { overlayRows } else { moreRows }
                }.listRowBackground(sessionFill)
            }.scrollContentBackground(.hidden).contentMargins(.top, 0, for: .scrollContent).scrollIndicators(.visible))
        }
    }

    /// The same light, translucent fill the main page's tiles and rows use.
    private var sessionFill: Color { Color(uiColor: .tertiarySystemFill) }

    @ViewBuilder private var touchLookRows: some View {
        Section {
            LabeledContent("Opacity") { Slider(value: $model.opacity, in: 0.15...1) }
            Toggle("Slide between buttons", isOn: $controls.slideBetweenButtons)
                .padToggle("ss-slide", $controls.slideBetweenButtons, when: PadSessionMenu.on)
            TouchAutoHidePicker()
            LabeledContent("Size") { Slider(value: $controls.sizeScale, in: 0.5...2) }
            // Glass or an opaque disc (TouchControlStyle); the same choice as Settings › Appearance.
            LabeledContent("Button style") {
                Picker("Button style", selection: $controlStyle) {
                    ForEach(TouchControlStyle.styles, id: \.id) { Text($0.name).tag($0.id) }
                }.pickerStyle(.segmented).frame(maxWidth: 220)
            }
        }
    }

    @ViewBuilder private var overlayRows: some View {
        Section("Show") {
            Toggle("Performance overlay", isOn: $model.performance)
            ForEach(OverlayStyle.fields, id: \.self) { field in
                Toggle(field, isOn: Binding(get: { model.overlayFields.contains(field) }, set: { on in
                    model.overlayFields.removeAll { $0 == field }; if on { model.overlayFields.append(field) }
                })).font(.subheadline).disabled(!model.performance)
            }
        }
        Section("Look") {
            OverlayStyleSettings()
        }
    }

    /// Eco mode and its note: the classic More page and the Power tab show the same section.
    @ViewBuilder private var ecoSection: some View {
        Section("CPU") {
            // ml1133's ECO switch, live: the same as the developer overlay's ECO pill.
            let ecoOn = Binding(get: { eco }, set: { on in eco = on; madeira_set_eco(on ? 1 : 0) })
            Toggle("Eco mode", isOn: ecoOn).padToggle("ss-eco", ecoOn, when: PadSessionMenu.on)
            Text("Cooler and slower. Handy while loading.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var touchMousePicker: some View {
        let enabled = Binding(get: { model.touchMouseEnabled }, set: { value in
            guard let id = model.current else { return }
            model.setTouchMouseEnabled(value, for: id)
        })
        return Picker("Touchscreen mouse", selection: enabled) {
            Text("Automatic").tag(nil as Bool?)
            Text("On").tag(true as Bool?)
            Text("Off").tag(false as Bool?)
        }
            .padPicker("ss-touch-mouse", enabled, [nil, true, false] as [Bool?], when: PadSessionMenu.on)
    }

    @ViewBuilder private var moreRows: some View {
        ecoSection
        if GamepadInput.keyboardMouseAvailable && model.controllerMode == "dinput" {
            Section {
                // ml1240: the DirectInput device exists only from the launch on.
                Text("XInput and DirectInput applies to the next launch.").font(.caption).foregroundStyle(.secondary)
            }
        }
        Section("Mouse & pointer") {
            touchMousePicker
            LibraryPointerSettings(compact: true)
        }
        videoFramesSection
        screenEffectsSection
        // The developer overlay's CAP and F pills (FPSOverlay), for library
        // sessions: only with MADEIRA_SESSION_DIAGNOSTICS=1 (and not with
        // MADEIRA_SESSION_TOOLS=0).
        if sessionTools && sessionDiagnostics { diagnosticsSection }
    }

    /// Smooth motion on the running game, next to the effects. Not while MetalFX frame generation runs.
    @ViewBuilder private var videoFramesSection: some View {
        // One frame generator per session: a game that was started with Lossless Scaling shows its rows instead.
        if LosslessScaling.live {
            Section { LosslessSessionRows { model.keepLossless($0) } }
        } else if VideoFrames.enabled && model.activeEntry?.runsOnWineLinux != true && !OutsideEngineSession.shared.running && model.activeEntry?.frameGeneration != true {
            Section { VideoFramesRows(pictures: videoFramesChoice, live: true) { videoFramesChoice = $0; model.setVideoFrames($0) } }
                .onAppear { videoFramesChoice = VideoFrames.running }
        }
    }

    /// Screen effects on the running game: the classic More page and the Display tab show the same section.
    @ViewBuilder private var screenEffectsSection: some View {
        if ScreenEffects.enabled && model.activeEntry?.runsOnWineLinux != true && !OutsideEngineSession.shared.running {
            Section { ScreenEffectsRows(text: ScreenEffects.current, live: true) { model.setScreenEffects($0) } }
        }
    }

    /// Diagnostics (frame capture, GPU sync): the classic More page, and the bottom of the Display tab.
    @ViewBuilder private var diagnosticsSection: some View {
        Section("Diagnostics") {
            if CaptureTool.shown {
                Button("Capture the next frame", systemImage: "camera.viewfinder") {
                    // capture-dx12-note: a Vulkan or OpenGL game can't be captured. Say so here instead of closing the menu for nothing.
                    captureRefused = MadeiraConfig.flag("MADEIRA_CAPTURE_DX12_NOTE") && madeira_capture_ready() == 0
                    if captureRefused {
                        LogStore.shared.log("[capture] not taken: no Direct3D 9-12 frame in the last 5 s")
                        return
                    }
                    model.menu = false
                    // After the menu has gone, so the frame shows what the player saw.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        madeira_capture_request(1)
                        LogStore.shared.log("[capture] frame capture requested from the in-game menu")
                    }
                }
                if captureRefused {
                    Label("Nothing was captured. This works only while a DirectX 9, 10, 11 or 12 game is drawing.", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
            LabeledContent("GPU sync") {
                Picker("GPU sync", selection: Binding(get: { fenceMode }, set: { mode in
                    fenceMode = mode; FPSOverlayFenceMode.current = mode
                    madeira_set_fence_mode(Int32(mode == 0 ? 7 : mode))
                })) {
                    Text("F1").tag(1); Text("F6").tag(6); Text("F5").tag(5); Text("F0").tag(0)
                }.pickerStyle(.segmented).frame(maxWidth: 220)
            }
            Text((CaptureTool.shown ? "Capture writes pictures of the next frame's render passes to Documents/capture. " : "") + "GPU sync, for Direct3D 12 games only: F1 makes every pass wait for the one before (the default), F6 waits only where the game's barriers ask, F5 makes render passes wait at the fragment stage, F0 has no sync at all (expect flicker; for tests).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Session tabs (session-tabs)

    /// Header, the Controls / Display / Power picker, and the chosen tab's settings in place; Upload
    /// saves, Quit game and the Dock-ended blocks follow the settings on every tab.
    private var sessionTabsMenu: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack {
                    Label("Session", systemImage: "gamecontroller.fill").font(.title2.bold()); Spacer()
                    Button("Done") { model.menu = false }.buttonStyle(.bordered)
                        .padItem("ss-done", cornerRadius: 12, when: PadSessionMenu.on) { model.menu = false }
                }
                Picker("Session section", selection: $sessionTab) {
                    ForEach(SessionTab.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
                .padPicker("ss-tabs", $sessionTab, SessionTab.allCases, when: PadSessionMenu.on)
            }.padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 8)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sessionHeaderH = $0 }
            fitsSessionCard(sessionPageKey, extra: sessionHeaderH, Form {
                Group { sessionTabRows }.listRowBackground(sessionFill)
                sessionPinnedRows
            }.scrollContentBackground(.hidden).contentMargins(.top, 0, for: .scrollContent).scrollIndicators(.visible)
                .modifier(PadSettingsForm(on: PadSessionMenu.on)))
        }
        .foregroundStyle(.primary)
    }

    @ViewBuilder private var sessionTabRows: some View {
        switch sessionTab {
        case .controls: tabControlsRows
        case .display: tabDisplayRows
        case .power: ecoSection
        }
    }

    @ViewBuilder private var tabControlsRows: some View {
        Section("Touch buttons") {
            Toggle("Show touch buttons", isOn: $controls.visible).padToggle("ss-touch", $controls.visible, when: PadSessionMenu.on)
            // The named layouts (Xbox controller, custom ones), as on the classic main page.
            if controls.visible && ControlPresetsModel.enabled {
                ControlLayoutMenu(style: .card, onEdit: { controls.visible = true; controls.editing = true; model.menu = false }) { openedEditor in
                    model.saveCurrentProfile()
                    if openedEditor { model.menu = false }
                }
            }
            LabeledContent("Size") { Slider(value: $controls.sizeScale, in: 0.5...2) }
                .padRange("ss-size", $controls.sizeScale, in: 0.5...2, step: 0.1, when: PadSessionMenu.on)
            LabeledContent("Opacity") { Slider(value: $model.opacity, in: 0.15...1) }
                .padRange("ss-opacity", $model.opacity, in: 0.15...1, step: 0.05, when: PadSessionMenu.on)
            Toggle("Slide between buttons", isOn: $controls.slideBetweenButtons)
                .padToggle("ss-slide", $controls.slideBetweenButtons, when: PadSessionMenu.on)
            TouchAutoHidePicker()
            // Glass or an opaque disc (TouchControlStyle); the same choice as Settings › Appearance.
            LabeledContent("Button style") {
                Picker("Button style", selection: $controlStyle) {
                    ForEach(TouchControlStyle.styles, id: \.id) { Text($0.name).tag($0.id) }
                }.pickerStyle(.segmented).frame(maxWidth: 220)
            }.padPicker("ss-style", $controlStyle, TouchControlStyle.styles.map(\.id), when: PadSessionMenu.on)
            let edit: () -> Void = { controls.visible = true; controls.editing = true; model.menu = false }
            Button("Edit Layout…", systemImage: "slider.horizontal.3", action: edit).padRow("ss-edit", when: PadSessionMenu.on, press: edit)
        }
        if GamepadInput.keyboardMouseAvailable || GamepadInput.enabled {
            Section("Controller") {
                if GamepadInput.keyboardMouseAvailable {
                    let mode = Binding(get: { model.controllerMode ?? "" },
                                       set: { model.controllerMode = $0.isEmpty ? nil : $0; model.saveCurrentProfile() })
                    Picker("Controller", selection: mode) {
                        Text("Game's own support").tag("")
                        Text("XInput and DirectInput").tag("dinput")
                        Text("Keyboard and mouse").tag("keys")
                    }.padPicker("ss-mode", mode, ["", "dinput", "keys"], when: PadSessionMenu.on)
                    if model.controllerMode == "keys" {
                        Button("Controller binds", systemImage: "gamecontroller") { bindsPage = true }
                            .padRow("ss-binds", when: PadSessionMenu.on, opens: true) { bindsPage = true }
                    }
                    if model.controllerMode == "dinput" {
                        // ml1240: the DirectInput device exists only from the launch on.
                        Text("XInput and DirectInput applies to the next launch.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if GamepadInput.enabled {
                    Button { assistPage = true } label: {
                        HStack {
                            Label("Gyro aim, turbo & macros", systemImage: "gyroscope")
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).padRow("ss-assist", when: PadSessionMenu.on, opens: true) { assistPage = true }
                }
            }
        }
        Section("Mouse & keyboard") {
            touchMousePicker
            LibraryPointerSettings(compact: true)
            MouseLockRow()
            Button("Show Keyboard", systemImage: "keyboard") { model.menu = false; LibraryKeyboard.show() }
                .padRow("ss-keyboard", when: PadSessionMenu.on) { model.menu = false; LibraryKeyboard.show() }
            if DesktopKeys.barEnabled {
                Button("Key Bar", systemImage: "keyboard.badge.ellipsis") { model.menu = false; LibraryKeyBar.toggle() }
                    .padRow("ss-keybar", when: PadSessionMenu.on) { model.menu = false; LibraryKeyBar.toggle() }
            }
        }
    }

    @ViewBuilder private var tabDisplayRows: some View {
        Section {
            let fps = Binding(get: { model.fpsMode }, set: { model.setFPS($0) })
            FPSChoice(mode: fps).padPicker("ss-fps", fps, FPSChoice.order(current: model.fpsMode), when: PadSessionMenu.on)
            HeatHoldRow()   // (heat-hold) shown only while a hold is on
            // Saved to the game with the rest of the session's profile.
            // MADEIRA_SESSION_TOOLS=0 hides it.
            if sessionTools {
                Picker("Aspect & scaling", selection: $model.displayMode) {
                    ForEach(DisplayMode.allCases, id: \.self) { mode in Label(mode.label, systemImage: mode.symbol).tag(mode) }
                }.pickerStyle(.menu)
                .padPicker("ss-aspect", $model.displayMode, Array(DisplayMode.allCases), when: PadSessionMenu.on)
            }
            MagnifierRow()
        }
        if model.canPause || model.paused {
            let pause: () -> Void = { model.setPaused(!model.paused); if model.paused { model.menu = false } }
            Button(model.paused ? "Resume" : "Pause", systemImage: model.paused ? "play.fill" : "pause.fill", action: pause)
                .padRow("ss-pause", when: PadSessionMenu.on, press: pause)
        }
        if GameScreenshot.enabled {
            let shot: () -> Void = { model.menu = false; GameScreenshot.take() }
            Button("Screenshot", systemImage: "camera", action: shot).padRow("ss-shot", when: PadSessionMenu.on, press: shot)
        }
        videoFramesSection
        screenEffectsSection
        Section("Performance overlay") {
            Toggle("Show overlay", isOn: $model.performance).padToggle("ss-overlay", $model.performance, when: PadSessionMenu.on)
            DisclosureGroup(isExpanded: $overlayShowsOpen) {
                ForEach(OverlayStyle.fields, id: \.self) { field in
                    let shown = Binding(get: { model.overlayFields.contains(field) }, set: { on in
                        model.overlayFields.removeAll { $0 == field }; if on { model.overlayFields.append(field) }
                    })
                    Toggle(field, isOn: shown).font(.subheadline).disabled(!model.performance)
                        .padToggle("ss-field-\(field)", shown, when: PadSessionMenu.on && model.performance)
                }
            } label: { Text("What it shows").padToggle("ss-shows", $overlayShowsOpen, when: PadSessionMenu.on) }
            DisclosureGroup(isExpanded: $overlayLookOpen) {
                OverlayStyleSettings()
            } label: { Text("Look").padToggle("ss-look", $overlayLookOpen, when: PadSessionMenu.on) }
        }
        if sessionTools && sessionDiagnostics { diagnosticsSection }
    }

    /// (get-help-froze) "Game stuck? Get Help", above Quit game in both Session menus: Get Help reads the log so far,
    /// which is the useful log for a freeze. Off: env.MADEIRA_GET_HELP_FROZE_ROW = 0.
    @ViewBuilder private var frozeRow: some View {
        if GetHelp.enabled && GetHelp.frozeRow, let entry = model.activeEntry {
            Button {
                LogStore.shared.log("[get-help] froze: opened from the Session menu while \(entry.title) runs")
                frozeHelp = true
            } label: {
                VStack(spacing: 2) {
                    Label(L(GetHelp.reportButton ? "Game stuck? Report" : "Game stuck? Get Help"), systemImage: "lifepreserver")
                    Text("reads the log so far").font(.caption2).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity)
            }.buttonStyle(.bordered)
            .padItem("ss-help", cornerRadius: 12, when: PadSessionMenu.on && sessionTabs) {
                LogStore.shared.log("[get-help] froze: opened from the Session menu while \(entry.title) runs")
                frozeHelp = true
            }
        }
    }

    /// Friends, Upload saves / Quit game and the Dock-ended blocks: the same rows as the classic
    /// main page, under every tab.
    @ViewBuilder private var sessionPinnedRows: some View {
        if dockFriends.available {
            Section {
                sessionRow("Friends") { steamStatus = SteamOnlineStatus.current; friendsPage = true }
                    .padRow("ss-friends", when: PadSessionMenu.on, opens: true) { steamStatus = SteamOnlineStatus.current; friendsPage = true }
            }.listRowBackground(sessionFill).listRowInsets(EdgeInsets())
        }
        Section {
            frozeRow
            // Red label and symbol; the menu's .primary style would otherwise win.
            let quit = Button(role: .destructive) { model.quitToLibrary() } label: {
                VStack(spacing: 2) {
                    Label("Quit game", systemImage: "stop.circle").foregroundStyle(.red)
                    Text("unsaved is lost").font(.caption2).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity)
            }.buttonStyle(.bordered).tint(.red)
            .padItem("ss-quit", cornerRadius: 12, when: PadSessionMenu.on) { model.quitToLibrary() }
            if let appID = model.activeEntry?.steamAppID, SteamOwnedLibrary.cloudQuitEnabled {
                SteamCloudQuitRow(appID: appID, beside: AnyView(quit))
                    .buttonStyle(.borderless)
            } else {
                quit
            }
            if model.dockGameEnded {
                let close: () -> Void = {
                    LogStore.shared.log("[frontend] closing Madeira after the Dock game ended")
                    MadeiraReopen.run { exit(0) }
                }
                Button(action: close) {
                    Label(MadeiraReopen.closeTitle, systemImage: "checkmark.circle")
                }.buttonStyle(.borderless).padRow("ss-close", when: PadSessionMenu.on, press: close)
                Text("The game and Steam have closed, and Steam has saved. Madeira runs one game each time it is opened: open it again to play.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.forceCloseOffered {
                let force: () -> Void = {
                    LogStore.shared.log("[frontend] force close: the program ignored the close request; closing Madeira", level: .error)
                    exit(0)
                }
                Button(role: .destructive, action: force) {
                    Label("Force close Madeira", systemImage: "xmark.octagon").foregroundStyle(.red)
                }.tint(.red).buttonStyle(.borderless).padRow("ss-force", when: PadSessionMenu.on, press: force)
                Text("The game did not respond to Quit game. This closes Madeira at once: unsaved progress, and settings the game changed in this session, are lost.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.listRowBackground(Color.clear)
    }
}

/// (pad-session-menu) The Session menu's card as a layer of the controller's highlight, starting on its tabs.
/// B and LB / RB are the overlay's own (LibrarySessionOverlay).
struct SessionMenuPad: ViewModifier {
    let on: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if PadSessionMenu.on, on { content.padLayer(PadSessionMenu.layer, start: "ss-tabs", back: nil) } else { content }
    }
}

/// The Session menu's tabs (session-tabs).
enum SessionTab: String, CaseIterable, Identifiable {
    case controls, display, power
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .controls: "Controls"
        case .display: "Display"
        case .power: "Power"
        }
    }
}

/// One tile of the Session menu's main page: filled with the accent colour while on.
struct SessionTileLabel: View {
    let title: String
    let symbol: String
    var subtitle: String? = nil
    var on = false
    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.title3.weight(.semibold))
            Text(LocalizedStringKey(title)).font(.caption.weight(.medium)).multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
            if let subtitle { Text(subtitle).font(.caption2).opacity(0.7).lineLimit(1) }
        }
        .foregroundStyle(on ? Color.white : Color.primary)
        .frame(maxWidth: .infinity, minHeight: 76)
        .padding(.horizontal, 4)
        .background(on ? Color.accentColor : Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 16))
        .animation(UIAccessibility.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.15), value: on)
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .accessibilityValue(on ? L("On") : "")
    }
}

struct LibraryLiveLogs: View {
    @ObservedObject private var logs = LogStore.shared
    var body: some View {
        // Rows are coalesced by signature; insertion order isn't recency.
        // Show the latest updates so a repeating wait still looks live.
        GeometryReader { geo in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(logs.entries.sorted { $0.lastTimestamp < $1.lastTimestamp }.suffix(200))) {
                        Text($0.lastRaw).font(.system(size: 9, design: .monospaced)).lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: max(0, geo.size.height - 16), alignment: .topLeading)
            }.defaultScrollAnchor(.bottom).padding(8)
        }.background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10)).foregroundStyle(.white)
            .accessibilityLabel(L("Live diagnostic log"))
    }
}

/// The performance overlay's look, the same in every game (owner, 2026-10-28): its
/// layout, size, background, opacity, labels, colours and how often the figures
/// change. Which figures it shows stays per game (LibraryEntry.overlayFields).
enum OverlayStyle {
    static let layoutKey = "madeiraOverlayLayout", scaleKey = "madeiraOverlayScale"
    static let backgroundKey = "madeiraOverlayBackground", opacityKey = "madeiraOverlayOpacity"
    static let labelsKey = "madeiraOverlayLabels", coloursKey = "madeiraOverlayColours"
    static let refreshKey = "madeiraOverlayRefresh", graphSecondsKey = "madeiraOverlayGraphSeconds"
    /// "grid": up to five cells a row (as first made); "row": one long row; "column": one figure a line.
    static let layouts: [(id: String, name: String)] = [("grid", "Grid"), ("row", "One row"), ("column", "Column")]
    static let backgrounds: [(id: String, name: String)] = [("glass", "Glass"), ("dark", "Dark"), ("clear", "None")]
    /// The figures the overlay can show, in the order of the menu's switches.
    static let fields = ["FPS", "Frame time", "1% lows", "0.1% lows", "Frame graph", "CPU", "GPU", "RAM", "JIT memory", "Swap & donor", "Battery", "Thermal"]
}

/// Frame times from the present path (madeira_frame_times_us, Winios.m) and the
/// figures made from them: the 1% low is the frame rate of the slowest 1% of
/// frames (their mean frame time), the 1% high that of the fastest 1%.
enum FrameTimes {
    static func read(windowMs: UInt32, max: Int = 2048) -> (intervals: [Double], sinceLast: Double) {
        if ObeliskLinuxSession.shared.isGameSession { return ObeliskLinuxSession.shared.frameTimes(windowMs: windowMs, capacity: max) }
        var buffer = [UInt32](repeating: 0, count: max)
        var since: UInt32 = 0
        let n = Int(madeira_frame_times_us(&buffer, Int32(max), windowMs, &since))
        return (buffer.prefix(n).map { Double($0) / 1000 }, Double(since) / 1000)
    }
    /// (1% low, 1% high) in frames a second, nil without enough frames.
    static func onePercent(_ ms: [Double]) -> (low: Double, high: Double)? {
        guard ms.count >= 10 else { return nil }
        let sorted = ms.sorted(), k = max(1, sorted.count / 100)
        let slow = sorted.suffix(k).reduce(0, +) / Double(k), fast = sorted.prefix(k).reduce(0, +) / Double(k)
        guard slow > 0, fast > 0 else { return nil }
        return (1000 / slow, 1000 / fast)
    }
    /// The 0.1% low in frames a second: the slowest 0.1% of frames (at least the
    /// slowest one), nil without enough frames.
    static func pointOnePercentLow(_ ms: [Double]) -> Double? {
        guard ms.count >= 10 else { return nil }
        let k = max(1, ms.count / 1000), slow = ms.sorted().suffix(k).reduce(0, +) / Double(k)
        return slow > 0 ? 1000 / slow : nil
    }
    /// The frame time to show: the mean of the frames presented in the last
    /// `windowMs`, or the time since the last present when that is longer (a stall
    /// still going on). nil when nothing has presented.
    static func current(windowMs: UInt32) -> Double? {
        let (ms, since) = read(windowMs: windowMs, max: 512)
        let mean = ms.isEmpty ? 0 : ms.reduce(0, +) / Double(ms.count)
        let value = max(mean, since > mean ? since : 0,
                        ObeliskLinuxSession.shared.isGameSession ? ObeliskLinuxSession.shared.recentMaxFrameMs : 0)
        return value > 0 ? value : nil
    }
}

/// The frame-time graph: each frame a step as wide as it lasted and as high as its
/// time, newest on the right, so a stall is a plateau as long as the stall; the
/// frame still being made grows at the right edge. Drawn ten times a second.
struct FrameTimeGraph: View {
    let width: CGFloat
    let height: CGFloat
    let scale: CGFloat
    let seconds: Double
    let colours: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let (ms, since) = FrameTimes.read(windowMs: UInt32(seconds * 1000), max: 1024)
            let sorted = ms.sorted()
            let median = sorted.isEmpty ? 16.7 : sorted[sorted.count / 2]
            let p99 = sorted.isEmpty ? 16.7 : sorted[min(sorted.count - 1, sorted.count * 99 / 100)]
            // The frame still being made, once it is clearly late.
            let pending = since > max(50, median * 2) ? since : 0
            let top = [33.3, 50, 66.7, 100, 200, 500, 1000, 2000, 5000].first(where: { $0 >= max(p99, pending) * 1.15 }) ?? 5000
            ZStack(alignment: .topTrailing) {
                Canvas { context, size in
                    let w = size.width, h = size.height
                    func y(_ v: Double) -> CGFloat { h - CGFloat(min(v, top) / top) * (h - 1) }
                    for guide in [16.7, 33.3] where guide < top {
                        var line = Path(); line.move(to: CGPoint(x: 0, y: y(guide))); line.addLine(to: CGPoint(x: w, y: y(guide)))
                        context.stroke(line, with: .color(.primary.opacity(0.18)), style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                    }
                    // Right edge = now; walk back from the newest frame.
                    var steps: [(x0: CGFloat, x1: CGFloat, v: Double)] = []
                    var end = since
                    if pending > 0 { steps.append((w - CGFloat(pending / 1000 / seconds) * w, w, pending)) }
                    for v in ms.reversed() {
                        let x1 = w - CGFloat(end / 1000 / seconds) * w, x0 = w - CGFloat((end + v) / 1000 / seconds) * w
                        if x1 < 0 { break }
                        steps.append((max(0, x0), x1, v)); end += v
                    }
                    guard !steps.isEmpty else { return }
                    var outline = Path(), fill = Path()
                    let ordered = steps.reversed()
                    fill.move(to: CGPoint(x: ordered.first!.x0, y: h))
                    for (i, s) in ordered.enumerated() {
                        if i == 0 { outline.move(to: CGPoint(x: s.x0, y: y(s.v))) } else { outline.addLine(to: CGPoint(x: s.x0, y: y(s.v))) }
                        outline.addLine(to: CGPoint(x: s.x1, y: y(s.v)))
                        fill.addLine(to: CGPoint(x: s.x0, y: y(s.v))); fill.addLine(to: CGPoint(x: s.x1, y: y(s.v)))
                    }
                    fill.addLine(to: CGPoint(x: ordered.last!.x1, y: h)); fill.closeSubpath()
                    context.fill(fill, with: .color(.primary.opacity(0.12)))
                    context.stroke(outline, with: .color(.primary.opacity(0.85)), lineWidth: max(1, scale))
                    // Spikes: frames over twice the median, marked in orange (red over 100 ms) with colours on.
                    if colours {
                        for s in steps where s.v > max(median * 2, 25) {
                            var spike = Path(); spike.move(to: CGPoint(x: s.x0, y: y(s.v))); spike.addLine(to: CGPoint(x: s.x1, y: y(s.v)))
                            spike.move(to: CGPoint(x: s.x0, y: y(s.v))); spike.addLine(to: CGPoint(x: s.x0, y: h))
                            context.stroke(spike, with: .color(s.v > 100 ? .red : .orange), lineWidth: max(1.5, scale * 1.5))
                        }
                    }
                }
                Text(top >= 1000 ? String(format: "%.0f s", top / 1000) : String(format: "%.0f ms", top))
                    .font(.system(size: 8 * scale, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary).padding(.trailing, 2)
            }
            .frame(width: width, height: height)
        }
        .accessibilityHidden(true)
    }
}

struct LibraryMetrics: View {
    @ObservedObject private var model = LibraryModel.shared
    @AppStorage(OverlayStyle.layoutKey) private var layout = "grid"
    @AppStorage(OverlayStyle.scaleKey) private var scale = 1.0
    @AppStorage(OverlayStyle.backgroundKey) private var background = "glass"
    @AppStorage(OverlayStyle.opacityKey) private var opacity = 1.0
    @AppStorage(OverlayStyle.labelsKey) private var labels = true
    @AppStorage(OverlayStyle.coloursKey) private var colours = false
    @AppStorage(OverlayStyle.refreshKey) private var refresh = 1.0
    @AppStorage(OverlayStyle.graphSecondsKey) private var graphSeconds = 4.0
    @State private var lastCount: UInt64 = 0
    @State private var lastTime = Date()
    @State private var tick = 0
    @State private var fps = 0.0
    @State private var onePercent: (low: Double, high: Double)?
    @State private var pointOneLow: Double?
    /// Measured from the present path, like the graph (1000 / FPS hid the slow frames).
    @State private var frameMs: Double?
    @State private var memory = 0
    /// Used and total MB of the JIT pool ("374/560"), or FULL once code did not fit (JITPoolMeter).
    @State private var jitMemory = "–"
    @State private var battery = -1
    /// iOS lowers clocks from .serious on, so a frame rate that sags after a few
    /// minutes can be told apart from one the game or the runtime caused.
    @State private var thermal = ProcessInfo.processInfo.thermalState
    @State private var cpuMeter = CPUMeter()
    @State private var cpu: (total: Double, top: Double)?
    @State private var lastGPUBusy = 0.0
    @State private var lastGPUBuffers: UInt64 = 0
    @State private var gpu = -1.0
    @State private var gpuFrameMs = 0.0
    /// (gpu-meter-vk-on) Seconds and frames since the GPU meter last moved.
    @State private var gpuWait = 0.0
    @State private var gpuWaitFrames = 0
    /// ml2021: the swap tier's figures (madeira_swap_overlay_stats): MB backed by the
    /// swap file, MB served from the donor pool, the pool's registered size, and the
    /// takes its free-RAM guard refused.
    @State private var swapFileMB = 0
    /// swap-disk-overlay: MB the swap file really occupies on storage (madeira_swap_disk_mb).
    /// Shown as "SWAP"; swapFileMB (address space backed by the file) as "SWAP A/S".
    /// Off line env.MADEIRA_SWAP_DISK_OVERLAY = 0 shows the old single "SWAP" figure.
    @State private var swapDiskMB = 0
    private static let swapDiskOverlay = MadeiraConfig.flag("MADEIRA_SWAP_DISK_OVERLAY")
    @State private var donatedMB = 0
    @State private var donorPoolMB = 0
    @State private var donorGuarded = 0
    /// Half-second ticks; the figures change every `refresh` seconds (0.5, 1 or 2).
    private let ticks = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
    /// ml2021: one cell per figure. A fixed width per cell (the widest value it can show)
    /// keeps the pill from shifting as digits change; monospaced digits keep the value
    /// still within the cell. Label above, value below, hairlines between cells, the
    /// system material behind: no gradients, no custom colours beyond the thermal dot
    /// (and, with Colours on, the frame-rate figures).
    struct Cell: Identifiable {
        let id: String
        let label: String
        let value: String
        let width: CGFloat
        var dot: Color? = nil
        var tint: Color? = nil
    }
    private var s: CGFloat { CGFloat(min(max(scale, 0.5), 2)) }
    private func speed(_ rate: Double) -> Color? {
        guard colours, rate > 0 else { return nil }
        return rate >= 45 ? .green : rate >= 25 ? .yellow : .red
    }
    private var cells: [Cell] {
        var result: [Cell] = []
        if model.overlayFields.contains("FPS") {
            result.append(Cell(id: "fps", label: "FPS", value: String(format: "%.0f", fps), width: 44, tint: speed(fps)))
        }
        if model.overlayFields.contains("Frame time") {
            result.append(Cell(id: "ms", label: "MS", value: frameMs.map { String(format: $0 >= 100 ? "%.0f" : "%.1f", $0) } ?? "–", width: 52))
        }
        if model.overlayFields.contains("1% lows") {
            result.append(Cell(id: "low", label: "1% LOW", value: onePercent.map { String(format: "%.0f", $0.low) } ?? "–", width: 52,
                               tint: onePercent.flatMap { speed($0.low) }))
            result.append(Cell(id: "high", label: "1% HIGH", value: onePercent.map { String(format: "%.0f", $0.high) } ?? "–", width: 54))
        }
        if model.overlayFields.contains("0.1% lows") {
            result.append(Cell(id: "low01", label: "0.1% LOW", value: pointOneLow.map { String(format: "%.0f", $0) } ?? "–", width: 60,
                               tint: pointOneLow.flatMap { speed($0) }))
        }
        if model.overlayFields.contains("CPU") {
            result.append(Cell(id: "cpu", label: "CPU", value: cpu.map { String(format: "%.0f%%", $0.total) } ?? "–", width: 50))
            result.append(Cell(id: "top", label: "TOP", value: cpu.map { String(format: "%.0f%%", $0.top) } ?? "–", width: 50))
        }
        if model.overlayFields.contains("GPU") && !ObeliskLinuxSession.shared.isGameSession {
            result.append(Cell(id: "gpu", label: "GPU", value: gpu < 0 ? "n/a" : String(format: "%.0f%%", gpu), width: 50))   // n/a, not a dash: a dash read as "GPU not used"
            result.append(Cell(id: "gpums", label: "GPU MS", value: gpu < 0 || gpuFrameMs <= 0 ? "n/a" : String(format: "%.1f", gpuFrameMs), width: 56))
        }
        if model.overlayFields.contains("RAM") { result.append(Cell(id: "ram", label: "MB", value: "\(memory)", width: 54)) }
        if model.overlayFields.contains("JIT memory") { result.append(Cell(id: "jit", label: "JIT MB", value: jitMemory, width: 78)) }
        if model.overlayFields.contains("Swap & donor") && !ObeliskLinuxSession.shared.isGameSession {
            if donorPoolMB > 0 { result.append(Cell(id: "donor", label: "DONOR", value: "\(donatedMB)", width: 54)) }
            if Self.swapDiskOverlay {
                result.append(Cell(id: "swap", label: "SWAP", value: "\(swapDiskMB)", width: 54))
                result.append(Cell(id: "swapas", label: "SWAP A/S", value: "\(swapFileMB)", width: 62))
            } else {
                result.append(Cell(id: "swap", label: "SWAP", value: "\(swapFileMB)", width: 54))
            }
        }
        if model.overlayFields.contains("Battery"), battery >= 0 { result.append(Cell(id: "bat", label: "BAT", value: "\(battery)%", width: 50)) }
        if model.overlayFields.contains("Thermal") {
            let (word, dot): (String, Color) = {
                switch thermal {
                case .nominal: return ("Cool", .green)
                case .fair: return ("Warm", .yellow)
                case .serious: return ("Hot", .orange)
                case .critical: return ("Critical", .red)
                @unknown default: return ("–", .gray)
                }
            }()
            result.append(Cell(id: "temp", label: "TEMP", value: word, width: 62, dot: dot))
        }
        return result
    }
    private func value(_ c: Cell) -> some View {
        HStack(spacing: 4 * s) {
            if let dot = c.dot { Circle().fill(dot).frame(width: 6 * s, height: 6 * s) }
            Text(c.value).font(.system(size: 13 * s, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(c.tint ?? .primary)
        }
    }
    private func label(_ c: Cell) -> some View {
        Text(c.label).font(.system(size: 9 * s, weight: .medium, design: .rounded)).tracking(0.6 * s).foregroundStyle(.secondary)
    }
    private func cell(_ c: Cell) -> some View {
        VStack(spacing: 1 * s) {
            if labels { label(c) }
            value(c)
        }
        .frame(width: c.width * s)
    }
    private func row(_ cells: [Cell]) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.element.id) { index, c in
                if index > 0 { Rectangle().fill(.primary.opacity(0.12)).frame(width: 1, height: (labels ? 20 : 14) * s) }
                cell(c)
            }
        }
    }
    /// The width a row of these cells takes (cells and hairlines).
    private func width(_ cells: [Cell]) -> CGFloat {
        cells.reduce(0) { $0 + $1.width * s } + CGFloat(max(0, cells.count - 1))
    }
    private func graph(width: CGFloat, height: CGFloat) -> some View {
        FrameTimeGraph(width: width, height: height, scale: s, seconds: min(max(graphSeconds, 1), 10), colours: colours)
    }
    @ViewBuilder private var content: some View {
        let all = cells
        let showGraph = model.overlayFields.contains("Frame graph")
        switch layout {
        case "row":
            HStack(spacing: 0) {
                row(all)
                if showGraph {
                    if !all.isEmpty { Rectangle().fill(.primary.opacity(0.12)).frame(width: 1, height: (labels ? 20 : 14) * s).padding(.trailing, 4 * s) }
                    graph(width: 120 * s, height: (labels ? 26 : 18) * s)
                }
            }
        case "column":
            VStack(alignment: .leading, spacing: 3 * s) {
                ForEach(all) { c in
                    HStack(spacing: 8 * s) {
                        if labels { label(c) }
                        Spacer(minLength: 0)
                        value(c)
                    }
                    .frame(width: 112 * s)
                }
                if showGraph { graph(width: 112 * s, height: 34 * s) }
            }
            .padding(.horizontal, 2 * s)
        default:
            // Up to five cells on a row; more wrap onto a second row so the pill stays under the
            // viewport's width instead of truncating.
            let split = all.count > 5 ? (all.count + 1) / 2 : all.count
            let first = Array(all.prefix(split)), second = Array(all.suffix(from: split))
            VStack(spacing: 6 * s) {
                if !first.isEmpty { row(first) }
                if !second.isEmpty { row(second) }
                if showGraph { graph(width: max(width(first), width(second), 150 * s), height: 34 * s) }
            }
        }
    }
    @ViewBuilder private func backdrop<V: View>(_ v: V) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12 * s, style: .continuous)
        switch background {
        case "dark":
            v.background(Color.black.opacity(0.55), in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
                .environment(\.colorScheme, .dark)
        case "clear":
            v.shadow(color: .black.opacity(0.9), radius: 1.5).environment(\.colorScheme, .dark)
        default:
            v.background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
    }
    var body: some View {
        backdrop(content.padding(.horizontal, 6 * s).padding(.vertical, 6 * s))
        .opacity(min(max(opacity, 0.2), 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(parts.joined(separator: ", "))
            .onAppear {
                lastCount = ObeliskLinuxSession.sessionShownFrames(); lastTime = Date(); UIDevice.current.isBatteryMonitoringEnabled = true
                applyGPUMeter()
            }
            .onDisappear { UIDevice.current.isBatteryMonitoringEnabled = false; madeira_gpu_total_enable(SessionSummary.gpuMeterWanted ? 1 : 0) }   // (summary-speed) the session summary may still read it
            .onChange(of: model.overlayFields) { _, _ in applyGPUMeter() }
            .onReceive(ticks) { now in
                tick += 1
                guard tick % max(1, Int((refresh / 0.5).rounded())) == 0 else { return }
                let count = ObeliskLinuxSession.sessionShownFrames(); let dt = now.timeIntervalSince(lastTime)
                let frames = count >= lastCount ? count - lastCount : 0
                fps = Double(frames) / max(0.001, dt); lastCount = count; lastTime = now
                // Over the last ten seconds, so a stall stays in the figure for a while.
                if model.overlayFields.contains("1% lows") { onePercent = FrameTimes.onePercent(FrameTimes.read(windowMs: 10_000).intervals) }
                // 0.1% needs more frames: thirty seconds (the ring holds 2048).
                if model.overlayFields.contains("0.1% lows") { pointOneLow = FrameTimes.pointOnePercentLow(FrameTimes.read(windowMs: 30_000).intervals) }
                if model.overlayFields.contains("Frame time") { frameMs = FrameTimes.current(windowMs: UInt32(max(0.5, refresh) * 1000)) }
                var info = task_vm_info_data_t(); var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
                let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size) } }
                if result == KERN_SUCCESS { memory = Int(info.phys_footprint / 1048576) }
                battery = UIDevice.current.batteryLevel < 0 ? -1 : Int(UIDevice.current.batteryLevel * 100)
                let state = ProcessInfo.processInfo.thermalState
                if state != thermal {
                    LogStore.shared.log("[thermal] \(DeviceLoadDiagnostics.thermalName(thermal)) -> \(DeviceLoadDiagnostics.thermalName(state)) at \(String(format: "%.0f", fps)) FPS")
                    thermal = state
                }
                if model.overlayFields.contains("CPU") { cpu = cpuMeter.sample() }
                if model.overlayFields.contains("JIT memory") {
                    let pool = JITPoolMeter.current
                    // "JIT 374/560 MB (small)" -> "374/560"
                    let words = (JITPoolMeter.text(pool) ?? "").split(separator: " ")
                    jitMemory = pool.exhausted > 0 ? "FULL" : words.count > 1 ? String(words[1]) : "–"
                }
                if model.overlayFields.contains("Swap & donor") && !ObeliskLinuxSession.shared.isGameSession {
                    var file: UInt64 = 0, donated: UInt64 = 0, pool: UInt64 = 0, guarded: UInt64 = 0
                    madeira_swap_overlay_stats(&file, &donated, &pool, &guarded)
                    swapFileMB = Int(file); donatedMB = Int(donated); donorPoolMB = Int(pool); donorGuarded = Int(guarded)
                    if Self.swapDiskOverlay { swapDiskMB = Int(madeira_swap_disk_mb()) }
                }
                if model.overlayFields.contains("GPU") && !ObeliskLinuxSession.shared.isGameSession {
                    let busy = madeira_gpu_total_busy_seconds(), buffers = madeira_gpu_total_cmdbufs()
                    let used = max(0, busy - lastGPUBusy)
                    // A slow game can finish no GPU work within one refresh: the last figure stays until
                    // the meter moves (the average since then), and reads n/a after 5 s without any.
                    let waited = gpuWait + dt, shown = gpuWaitFrames + Int(frames)
                    if buffers > lastGPUBuffers {
                        gpu = min(100, used / max(0.001, waited) * 100)
                        gpuFrameMs = shown > 0 ? used * 1000 / Double(shown) : 0
                    } else if waited > 5 { gpu = -1 }
                    let restart = buffers > lastGPUBuffers || waited > 5
                    gpuWait = restart ? 0 : waited; gpuWaitFrames = restart ? 0 : shown
                    lastGPUBusy = busy; lastGPUBuffers = buffers
                }
            }
    }
    /// ml1174: command buffers get a GPU-time handler only while GPU is shown.
    private func applyGPUMeter() {
        // (summary-speed) on as well while the session summary reads it
        madeira_gpu_total_enable((model.overlayFields.contains("GPU") && !ObeliskLinuxSession.shared.isGameSession) || SessionSummary.gpuMeterWanted ? 1 : 0)
        lastGPUBusy = madeira_gpu_total_busy_seconds(); lastGPUBuffers = madeira_gpu_total_cmdbufs(); gpu = -1
        gpuWait = 0; gpuWaitFrames = 0
    }
    private var parts: [String] {
        var result: [String] = []
        if model.overlayFields.contains("FPS") { result.append(String(format: "%.0f FPS", fps)) }
        if model.overlayFields.contains("Frame time") { result.append(frameMs.map { String(format: "%.1f ms", $0) } ?? "— ms") }
        if model.overlayFields.contains("1% lows") {
            result.append(onePercent.map { String(format: "1%% low %.0f, 1%% high %.0f FPS", $0.low, $0.high) } ?? "1% lows —")
        }
        if model.overlayFields.contains("0.1% lows") { result.append(pointOneLow.map { String(format: "0.1%% low %.0f FPS", $0) } ?? "0.1% low —") }
        if model.overlayFields.contains("CPU") {
            result.append(cpu.map { String(format: "CPU %.0f%% (top %.0f%%)", $0.total, $0.top) } ?? "CPU —")
        }
        if model.overlayFields.contains("GPU") && !ObeliskLinuxSession.shared.isGameSession {
            if gpu < 0 { result.append("GPU can't be read") }
            else if gpuFrameMs > 0 { result.append(String(format: "GPU %.0f%% (%.1f ms)", gpu, gpuFrameMs)) }
            else { result.append(String(format: "GPU %.0f%%", gpu)) }
        }
        if model.overlayFields.contains("RAM") { result.append("\(memory) MB") }
        // The memory games' code runs from; "FULL" once a DLL did not fit (JITPoolMeter).
        if model.overlayFields.contains("JIT memory") { result.append(JITPoolMeter.text(JITPoolMeter.current) ?? "JIT —") }
        if model.overlayFields.contains("Swap & donor") && !ObeliskLinuxSession.shared.isGameSession {
            // RAM above is the app's own footprint; donated memory is billed to the
            // extension's ledger, so it is shown beside it rather than added to it.
            if donorPoolMB > 0 {
                result.append(donorGuarded > 0 ? "Donated \(donatedMB)/\(donorPoolMB) MB (\(donorGuarded) guarded)"
                                               : "Donated \(donatedMB)/\(donorPoolMB) MB")
            }
            result.append(Self.swapDiskOverlay ? "Swap \(swapDiskMB) MB (A/S \(swapFileMB) MB)" : "Swap \(swapFileMB) MB")
        }
        if model.overlayFields.contains("Battery"), battery >= 0 { result.append("\(battery)%") }
        if model.overlayFields.contains("Thermal") {
            switch thermal {
            case .nominal: result.append("Cool")
            case .fair: result.append("Warm")
            case .serious: result.append("Hot")
            case .critical: result.append("Critical")
            @unknown default: break
            }
        }
        return result
    }
}

/// ml1174: CPU load for the performance overlay, from the process's thread
/// times. `total` is the CPU time since the previous sample as a share of all
/// cores; `top` is the busiest thread's share of one core, which shows a game
/// held back by one thread while the total stays low.
final class CPUMeter {
    private var last: [UInt64: Double] = [:]
    private var lastWall = 0.0
    private let cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))

    /// nil on the first call, and when the threads cannot be read.
    func sample() -> (total: Double, top: Double)? {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                          vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        let wall = CACurrentMediaTime()
        var now: [UInt64: Double] = [:]
        var sum = 0.0, top = 0.0
        for i in 0..<Int(count) {
            let thread = list[i]
            defer { mach_port_deallocate(mach_task_self_, thread) }
            var ident = thread_identifier_info_data_t()
            var identCount = mach_msg_type_number_t(MemoryLayout<thread_identifier_info_data_t>.size / MemoryLayout<natural_t>.size)
            var basic = thread_basic_info_data_t()
            var basicCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
            let identResult = withUnsafeMutablePointer(to: &ident) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(identCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &identCount)
                }
            }
            let basicResult = withUnsafeMutablePointer(to: &basic) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &basicCount)
                }
            }
            guard identResult == KERN_SUCCESS, basicResult == KERN_SUCCESS else { continue }
            let seconds = Double(basic.user_time.seconds + basic.system_time.seconds)
                + Double(basic.user_time.microseconds + basic.system_time.microseconds) / 1e6
            now[ident.thread_id] = seconds
            if let before = last[ident.thread_id] {
                let used = max(0, seconds - before)
                sum += used; top = max(top, used)
            }
        }
        let interval = wall - lastWall
        let first = last.isEmpty
        last = now; lastWall = wall
        guard !first, interval > 0 else { return nil }
        return (min(100, sum / interval / cores * 100), min(100, top / interval * 100))
    }
}

// A key window is required for UIKit text input; the rendering placeholder lives
// beneath separate presentation and control windows and cannot reliably own it.
enum LibraryKeyboard {
    static var window: UIWindow?
    static weak var previous: UIWindow?
    static var input: LibraryKeyInput?
    static func show() {
        // MADEIRA_FRONTEND_KEYBOARD=0: the game view's own keyboard instead.
        if !MadeiraConfig.flag("MADEIRA_FRONTEND_KEYBOARD") { MetalBackedView.toggleKeyboard(); return }
        guard window == nil, let scene = UIApplication.shared.phoneScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) else { return }
        previous = scene.windows.first(where: { $0.isKeyWindow })
        let w = LibraryKeyboardWindow(windowScene: scene)
        w.windowLevel = .normal + 102; w.backgroundColor = .clear
        let controller = UIViewController(); controller.view.backgroundColor = .clear
        w.rootViewController = controller
        let v = LibraryKeyInput(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        controller.view.addSubview(v); input = v; window = w
        w.makeKeyAndVisible(); v.becomeFirstResponder()
        fputs("[frontend-keyboard] key-window input activated\n", stderr)
    }
    static func hide() {
        HardwareInput.shared.cancelPaste()
        if window != nil { fputs("[frontend-keyboard] key-window input deactivated\n", stderr) }
        input?.releaseModifiers(); input?.resignFirstResponder(); window?.isHidden = true
        window = nil; input = nil; previous?.makeKey(); previous = nil
    }
}
final class LibraryKeyboardWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}
final class LibraryKeyInput: UIView, UIKeyInput {
    override var keyCommands: [UIKeyCommand]? {
        let command = UIKeyCommand(input: "v", modifierFlags: .command, action: #selector(paste(_:)))
        command.wantsPriorityOverSystemBehavior = true
        return [command]
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return HardwareInput.shared.canPaste && UIPasteboard.general.hasStrings }
        return super.canPerformAction(action, withSender: sender)
    }
    override func paste(_ sender: Any?) {
        HardwareInput.shared.pasteClipboard()
    }

    var hasText: Bool { true }
    override var canBecomeFirstResponder: Bool { true }
    private var held = Set<Int32>()
    private weak var accessoryRow: UIStackView?
    var keyboardType: UIKeyboardType { get { .asciiCapable } set {} }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    private lazy var accessoryBar = makeAccessoryBar()
    override var inputAccessoryView: UIView? { accessoryBar }
    private func makeAccessoryBar() -> UIView {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 650, height: 52)); scroll.backgroundColor = .secondarySystemBackground
        let row = UIStackView(); row.axis = .horizontal; row.spacing = 5
        accessoryRow = row
        for (title, key) in DesktopKeys.accessory {
            let button = UIButton(type: .system); button.configuration = .tinted(); button.setTitle(title, for: .normal)
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
            button.addAction(UIAction { [weak self, weak button] _ in
                guard let self else { return }
                if key == -1 { HardwareInput.shared.pasteClipboard(); return }
                HardwareInput.shared.cancelPaste()
                let vk = key
                if key == 0 { LibraryKeyboard.hide() }
                else if DesktopKeys.modifiers.contains(key) {
                    if self.held.contains(vk) { self.held.remove(vk); SessionInput.key(vk, 0) }
                    else { self.held.insert(vk); SessionInput.key(vk, 1) }
                    button?.isSelected = self.held.contains(vk)
                } else if let chord = DesktopKeys.chord(vk) {
                    for (code, down) in DesktopKeys.chordEvents(chord, held: self.held) { HuntSessionKeys.post(code, Int32(down)) }   // (hunt-session-keys)
                } else { self.press(vk) }
            }, for: .touchUpInside)
            row.addArrangedSubview(button)
        }
        scroll.addSubview(row); row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8), row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8), row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4), row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -4), row.heightAnchor.constraint(equalToConstant: 44)])
        return scroll
    }
    private func press(_ vk: Int32) { SessionInput.key(vk, 1); SessionInput.key(vk, 0) }
    func insertText(_ text: String) {
        if HardwareInput.shared.handlesTyping { return }
        HardwareInput.shared.cancelPaste()
        for ch in text {
            guard let (vk, shift) = MetalBackedView.vkForChar(ch) else { continue }
            let temporary = shift && !held.contains(0x10)
            if temporary { SessionInput.key(0x10, 1) }; press(vk); if temporary { SessionInput.key(0x10, 0) }
        }
    }
    func deleteBackward() {
        if !HardwareInput.shared.handlesTyping { HardwareInput.shared.cancelPaste(); press(0x08) }
    }
    func releaseModifiers() {
        for key in held { SessionInput.key(key, 0) }
        held.removeAll()
        for case let button as UIButton in accessoryRow?.arrangedSubviews ?? [] { button.isSelected = false }
    }
}

/// A desktop session (the Desktop entry) draws through Winios's compositor view,
/// a plain UIView the native side adds straight onto the app window, above the
/// SwiftUI root view, and never hides. The game view (MetalHostView) is hidden
/// when a session ends; the compositor was not, so the ended session's frozen
/// desktop covered the library. The library hides that view when the session
/// ends and shows it again when the next one begins. [library-surface] logs
/// both. MADEIRA_LIBRARY_HIDE_ENDED_DESKTOP=0 leaves it alone.
enum EndedSessionSurface {
    private static var watch: AnyCancellable?
    private static var hiddenByUs = false

    @MainActor static func install() {
        guard watch == nil else { return }
        watch = LibraryModel.shared.$current.receive(on: DispatchQueue.main).sink { current in
            MainActor.assumeIsolated {
                if current == nil { hide(reason: "session-ended") } else { show() }
            }
        }
    }

    /// `whileClosing`: Stop or Quit game went back to the library while Wine is still
    /// closing the session behind it, so the desktop is hidden without waiting for Wine.
    @MainActor static func hide(reason: String, whileClosing: Bool = false) {
        guard MadeiraConfig.flag("MADEIRA_LIBRARY_HIDE_ENDED_DESKTOP"), LibraryModel.shared.enabled,
              LibraryModel.shared.current == nil, whileClosing || wine_process_is_running() == 0 else { return }
        guard winios_compositor_set_hidden(1) != 0 else {
            // A session stopped before its desktop drew has no view yet; it may still
            // attach while Wine closes, so look again until Wine has gone.
            if whileClosing, wine_process_is_running() != 0 || wineserver_is_running() != 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    MainActor.assumeIsolated { hide(reason: reason, whileClosing: true) }
                }
            }
            return
        }
        hiddenByUs = true
        LogStore.shared.log("[library-surface] hid ended desktop reason=\(reason)")
    }

    @MainActor static func show() {
        guard hiddenByUs else { return }
        hiddenByUs = false
        _ = winios_compositor_set_hidden(0)
        LogStore.shared.log("[library-surface] desktop shown for the new session")
    }
}

// MARK: - Starting screen motion

/// The starting screen's staged entrance: each part fades in from a small offset
/// and scale, 70 ms after the one before it. Reduce Motion only fades.
struct LaunchEntrance: ViewModifier {
    var visible: Bool
    var step: Int
    var rise = CGSize(width: 0, height: 12)
    var scale: CGFloat = 1
    /// Under the launch flood: in place at once, never moving (the flood measures the
    /// cover's frame and lands on it).
    var still = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let settled = visible || reduceMotion || still
        content.opacity(visible || still ? 1 : 0)
            .scaleEffect(settled ? 1 : scale)
            .offset(settled ? .zero : rise)
            .animation(still ? nil : reduceMotion ? .easeOut(duration: 0.2)
                                    : .spring(response: 0.62, dampingFraction: 0.84).delay(0.08 + Double(step) * 0.07),
                       value: visible)
    }
}

/// A rounded rectangle moving from one frame to another as `progress` goes 0 → 1
/// (a spring may carry it past 1). `blob` rounds it towards a pill mid-flight.
private struct LaunchFloodShape: Shape {
    var from: CGRect
    var to: CGRect
    var fromCorner: CGFloat
    var toCorner: CGFloat
    var blob: Bool
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func path(in _: CGRect) -> Path {
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * progress }
        let r = CGRect(x: mix(from.minX, to.minX), y: mix(from.minY, to.minY),
                       width: max(1, mix(from.width, to.width)), height: max(1, mix(from.height, to.height)))
        var corner = fromCorner + (toCorner - fromCorner) * min(max(progress, 0), 1)
        if blob {
            let swell = max(0, sin(.pi * min(max(progress, 0), 1)))
            corner += (min(r.width, r.height) * 0.42 - corner) * swell
        }
        return Path(roundedRect: r, cornerRadius: min(corner, min(r.width, r.height) / 2), style: .continuous)
    }
}

/// Play → starting screen, after DroidDeck's launch flood, in a window of its own above
/// every other one, driven by Core Animation so that the app's main thread (busy
/// starting the session) cannot make it stutter.
///
/// The press puts the starting screen up at once (LibraryModel.prepare), fully drawn
/// and without its own entrance, underneath this window. Here the button's colour grows
/// out of the button and fills the screen, darkening at once; then it gathers into the
/// cover's frame with the cover art and the cover's shadow coming in, while the
/// backdrop (the same hero image the starting screen shows) fades in and settles from a
/// slight zoom around it. Once both have landed the window dissolves onto the starting
/// screen, which shows the same pixels, so only its text and buttons fade in. When no
/// start follows the press it shrinks back into the button. MADEIRA_LAUNCH_FLOOD=0
/// turns it off; Reduce Motion skips it.
@MainActor final class LaunchCurtain: ObservableObject {
    static let shared = LaunchCurtain()
    private static let ink = UIColor(white: 0.06, alpha: 1)
    private var window: UIWindow?
    private var holder: UIView?      // the flood's frame and the cover's shadow
    private var flood: UIView?       // its colour, corners and the cover art
    private var spinner: UIView?
    private var heroView: UIImageView?
    private var origin: CGRect = .zero
    private var started = Date()
    private var gatherStarted = Date()
    /// The artwork the flood carries, for the starting screen too (the same pixels, so
    /// the hand-over changes nothing and waits for no download).
    @Published private(set) var coverImage: UIImage?
    @Published private(set) var heroImage: UIImage?
    private var imageAppID: Int?
    /// (classic-start) The wide artwork could not be had (no such picture, no network).
    @Published private var heroMissed = false
    private var watch: Task<Void, Never>?
    private let enabled = MadeiraConfig.flag("MADEIRA_LAUNCH_FLOOD")   // 0: the starting screen fades in without growing out of the Play button

    /// The flood is up and has not been handed a cover yet.
    private(set) var covering = false
    /// The flood has not filled the screen yet: the starting screen under it stays hidden.
    @Published private(set) var hidesStartingScreen = false
    private var gather: UIViewPropertyAnimator?
    /// Where the starting screen's cover is now: its layout can still move while the
    /// flood gathers (status lines arriving), and the flood lands where it ends up.
    private var latestTarget: CGRect = .zero
    func track(_ frame: CGRect) {
        guard window != nil else { return }
        latestTarget = frame
        // Mid-gather, a move blends into the running animation (UIKit animations of the
        // same property are additive), so the flood bends to the new frame instead of
        // landing and then correcting.
        if let gather, gather.isRunning, let h = holder {
            let left = max(0.15, Double(1 - gather.fractionComplete) * gather.duration)
            UIViewPropertyAnimator(duration: left, dampingRatio: 1) { h.frame = frame }.startAnimation()
        }
    }

    func cover(for appID: Int?) -> UIImage? { appID != nil && appID == imageAppID ? coverImage : nil }
    func hero(for appID: Int?) -> UIImage? { appID != nil && appID == imageAppID ? heroImage : nil }
    /// (classic-start) This game's wide artwork is still on its way here.
    func awaitsHero(for appID: Int?) -> Bool { appID != nil && appID == imageAppID && heroImage == nil && !heroMissed }
    /// (classic-start) This game's wide artwork was asked for and there is none.
    func missedHero(for appID: Int?) -> Bool { appID != nil && appID == imageAppID && heroMissed }
    /// (classic-start) The starting screen is gone: let its artwork go, so none of it stays in memory beside the game.
    func dropArt() { imageAppID = nil; coverImage = nil; heroImage = nil; heroMissed = false }

    private func fetch(_ url: URL?, into keyPath: ReferenceWritableKeyPath<LaunchCurtain, UIImage?>, appID: Int) {
        guard let url else { return }
        Task { [weak self] in
            let img = (try? await URLSession.shared.data(from: url)).flatMap { UIImage(data: $0.0) }
            guard let self, self.imageAppID == appID else { return }
            guard let img else {
                if keyPath == \LaunchCurtain.heroImage { self.heroMissed = true }
                return
            }
            self[keyPath: keyPath] = img
            if keyPath == \LaunchCurtain.heroImage, let hv = self.heroView, hv.image == nil { hv.image = img }
        }
    }

    func begin(from frame: CGRect, appID: Int?, artwork: URL?) {
        guard enabled, !UIAccessibility.isReduceMotionEnabled, window == nil, !frame.isEmpty,
              let scene = UIApplication.shared.phoneScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else { return }
        let w = UIWindow(windowScene: scene)
        w.frame = scene.coordinateSpace.bounds
        w.windowLevel = .normal + 150; w.backgroundColor = .clear
        let root = UIViewController(); root.view.backgroundColor = .clear
        w.rootViewController = root; w.isHidden = false   // never made key
        let h = UIView(frame: frame)
        h.layer.shadowColor = UIColor.black.cgColor; h.layer.shadowOpacity = 0
        let v = UIView(frame: h.bounds)
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.backgroundColor = .tintColor
        v.layer.cornerCurve = .continuous; v.clipsToBounds = true
        h.addSubview(v); root.view.addSubview(h)
        window = w; holder = h; flood = v; origin = frame; started = Date(); covering = true; latestTarget = .zero
        hidesStartingScreen = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.hidesStartingScreen = false }
        if let appID, appID != imageAppID {
            imageAppID = appID; coverImage = nil; heroImage = nil; heroMissed = false
            fetch(artwork, into: \.coverImage, appID: appID)
            fetch(SteamLaunchBackdrop.hero(appID), into: \.heroImage, appID: appID)
        } else if appID == nil {
            imageAppID = nil; coverImage = nil; heroImage = nil
        }
        let full = w.bounds.insetBy(dx: -2, dy: -2)
        let blob = CAKeyframeAnimation(keyPath: "cornerRadius")
        blob.values = [14, 56, 0]; blob.keyTimes = [0, 0.4, 1]; blob.duration = 0.5
        blob.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        v.layer.cornerRadius = 0
        v.layer.add(blob, forKey: "blob")
        UIViewPropertyAnimator(duration: 0.55, dampingRatio: 0.8) { h.frame = full }.startAnimation()
        UIViewPropertyAnimator(duration: 0.2, curve: .easeOut) { v.backgroundColor = Self.ink }.startAnimation()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.covering, let root = self.window?.rootViewController?.view else { return }
            let s = Surprises.launchSpinner()   // Surprises.swift
            s.center = CGPoint(x: root.bounds.midX, y: root.bounds.midY); s.alpha = 0
            root.addSubview(s); self.spinner = s
            UIView.animate(withDuration: 0.3) { s.alpha = 1 }
        }
        watch = Task { [weak self] in await self?.watchStart() }
        fputs("[launch-curtain] flood from \(Int(frame.midX)),\(Int(frame.midY))\n", stderr)
    }

    /// How the starting screen draws its cover, for the flood to land looking the same.
    struct CoverStyle {
        var corner: CGFloat
        var shadowOpacity: Float
        var shadowRadius: CGFloat
        var shadowOffset: CGSize
    }

    /// The starting screen is laid out: once the flood has filled the screen, gather into
    /// its cover. `landed` runs when the flood sits on the cover, before the dissolve.
    func handOff(to cover: CGRect, style: CoverStyle, landed: @escaping () -> Void) {
        guard covering, let v = flood, let h = holder, let root = window?.rootViewController?.view else { landed(); return }
        covering = false
        let wait = max(0, 0.55 - Date().timeIntervalSince(started))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.gatherStarted = Date()
            if let s = self.spinner { UIView.animate(withDuration: 0.15) { s.alpha = 0 } }
            // The backdrop, under the flood: black, the hero image settling from a slight
            // zoom, and the starting screen's dimming over it.
            let back = UIView(frame: root.bounds); back.backgroundColor = .black
            let hv = UIImageView(image: self.heroImage)
            hv.frame = back.bounds; hv.contentMode = .scaleAspectFill; hv.clipsToBounds = true
            hv.alpha = 0; hv.transform = CGAffineTransform(scaleX: 1.12, y: 1.12)
            let dim = UIView(frame: back.bounds); dim.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            back.addSubview(hv); back.addSubview(dim)
            root.insertSubview(back, belowSubview: h)
            self.heroView = hv
            UIView.animate(withDuration: 0.6, delay: 0.05, options: [.curveEaseOut]) { hv.alpha = 1 }
            UIView.animate(withDuration: 1.0, delay: 0, options: [.curveEaseOut]) { hv.transform = .identity }

            let screen = root.bounds
            let target = cover.isEmpty ? CGRect(x: screen.midX - 60, y: screen.midY - 90, width: 120, height: 180) : cover
            var art: UIImageView?
            if let image = self.coverImage {
                let iv = UIImageView(image: image)
                iv.contentMode = .scaleAspectFill; iv.frame = v.bounds; iv.alpha = 0
                iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                v.addSubview(iv); art = iv
            }
            // The cover's shadow comes in as the flood nears the cover.
            h.layer.shadowRadius = style.shadowRadius; h.layer.shadowOffset = style.shadowOffset
            h.layer.shadowOpacity = style.shadowOpacity
            let shadow = CABasicAnimation(keyPath: "shadowOpacity")
            shadow.fromValue = 0; shadow.toValue = style.shadowOpacity
            shadow.beginTime = CACurrentMediaTime() + 0.3; shadow.duration = 0.32
            shadow.fillMode = .backwards
            h.layer.add(shadow, forKey: "shadow")
            let gather = UIViewPropertyAnimator(duration: 0.62, controlPoint1: CGPoint(x: 0.6, y: 0), controlPoint2: CGPoint(x: 0.15, y: 1)) {
                h.frame = target; v.layer.cornerRadius = style.corner
            }
            gather.addCompletion { [weak self] _ in guard let self else { return }; self.gather = nil; self.settle(on: self.latestTarget.isEmpty ? target : self.latestTarget, landed: landed) }
            self.gather = gather
            gather.startAnimation()
            // The art comes in over the second half, once the flood is near the cover's size.
            if let art { UIView.animate(withDuration: 0.22, delay: 0.3, options: [.curveEaseOut]) { art.alpha = 1 } }
        }
    }

    /// The gather reached `target`. If the cover moved meanwhile, follow it; then let the
    /// backdrop finish settling and dissolve onto the starting screen.
    private func settle(on target: CGRect, landed: @escaping () -> Void) {
        guard let h = holder else { landed(); close(); return }
        let now = latestTarget
        let at = h.layer.presentation()?.frame ?? h.frame
        let moved = !now.isEmpty && (abs(now.midX - at.midX) > 1 || abs(now.midY - at.midY) > 1
                                     || abs(now.width - at.width) > 1 || abs(now.height - at.height) > 1)
        if moved {
            let follow = UIViewPropertyAnimator(duration: 0.3, curve: .easeOut) { h.frame = now }
            follow.addCompletion { [weak self] _ in self?.settle(on: now, landed: landed) }
            follow.startAnimation()
            return
        }
        landed()
        let rest = max(0.05, 1.0 - Date().timeIntervalSince(gatherStarted))
        DispatchQueue.main.asyncAfter(deadline: .now() + rest) { [weak self] in
            UIView.animate(withDuration: 0.32, delay: 0, options: [.curveEaseInOut]) { self?.window?.alpha = 0 }
                completion: { _ in self?.close() }
        }
    }

    private func retract() {
        guard covering, let v = flood, let h = holder else { return }
        covering = false
        if let s = spinner { UIView.animate(withDuration: 0.15) { s.alpha = 0 } }
        let back = UIViewPropertyAnimator(duration: 0.45, dampingRatio: 1) { [origin] in
            h.frame = origin; v.layer.cornerRadius = 14; v.backgroundColor = .tintColor
        }
        back.addCompletion { [weak self] _ in
            UIView.animate(withDuration: 0.15) { self?.window?.alpha = 0 } completion: { _ in self?.close() }
        }
        back.startAnimation()
    }

    private func close() {
        watch?.cancel(); watch = nil
        window?.isHidden = true; window = nil; holder = nil; flood = nil; spinner = nil; heroView = nil; covering = false
        gather = nil; hidesStartingScreen = false
    }

    /// No start after the press: retract. A start whose starting screen never hands over:
    /// gather to the middle and fade.
    private func watchStart() async {
        let model = LibraryModel.shared
        while !Task.isCancelled, covering {
            try? await Task.sleep(for: .milliseconds(200))
            guard covering else { return }
            let t = Date().timeIntervalSince(started)
            if model.cloudNotice != nil || model.error != nil { retract(); return }
            if !model.startingScreen && model.current == nil && model.startingJIT == nil && t > 2.5 { retract(); return }
            if t > 4 { handOff(to: .zero, style: CoverStyle(corner: 14, shadowOpacity: 0, shadowRadius: 0, shadowOffset: .zero), landed: {}); return }
        }
    }
}

// MARK: - Launch arguments are command lines, not prose

/// iOS Smart Punctuation turns `--` into an em dash and straight quotes into
/// curly ones, which breaks flags such as `--rendering-driver opengl3` and
/// quoted paths.
enum LaunchArgumentText {
    static func valid(_ text: String) -> Bool {
        guard text.utf8.count < 4096 else { return false }
        var quoted = false, inToken = false, tokens = 0, slashes = 0
        for byte in text.utf8 {
            if (byte < 32 && byte != 9) || byte == 127 { return false }
            if byte == 34 && slashes % 2 == 0 { quoted.toggle() }
            if !quoted && (byte == 32 || byte == 9) { inToken = false }
            else if !inToken { tokens += 1; inToken = true }
            slashes = byte == 92 ? slashes + 1 : 0
        }
        return !quoted && tokens <= 64
    }

    static func plain(_ s: String) -> String {
        var out = s
        for (from, to) in [("\u{2014}", "--"), ("\u{2013}", "--"), ("\u{2212}", "-"),
                           ("\u{201C}", "\""), ("\u{201D}", "\""), ("\u{201E}", "\""),
                           ("\u{2018}", "'"), ("\u{2019}", "'")] {
            out = out.replacingOccurrences(of: from, with: to)
        }
        return out
    }
}

extension Binding where Value == String {
    var plainLaunchArguments: Binding<String> {
        Binding(get: { LaunchArgumentText.plain(wrappedValue) },
                set: { wrappedValue = LaunchArgumentText.plain($0) })
    }
}

/// Finds the UIKit text view behind a SwiftUI TextField and turns off smart
/// dashes and quotes on it (SwiftUI has no modifier for these traits).
private struct SmartPunctuationOff: UIViewRepresentable {
    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }
        func apply() {
            var node: UIView? = superview
            for _ in 0..<4 {
                guard let n = node else { break }
                if Self.disable(in: n) { return }
                node = n.superview
            }
        }
        static func disable(in view: UIView) -> Bool {
            if let t = view as? UITextView {
                t.smartDashesType = .no; t.smartQuotesType = .no; t.smartInsertDeleteType = .no
                return true
            }
            if let t = view as? UITextField {
                t.smartDashesType = .no; t.smartQuotesType = .no; t.smartInsertDeleteType = .no
                return true
            }
            return view.subviews.contains { disable(in: $0) }
        }
    }
    func makeUIView(context: Context) -> Probe { let p = Probe(); p.isUserInteractionEnabled = false; return p }
    func updateUIView(_ uiView: Probe, context: Context) { DispatchQueue.main.async { uiView.apply() } }
}

extension View {
    func smartPunctuationOff() -> some View {
        background(SmartPunctuationOff().frame(width: 0, height: 0))
    }
}

// MARK: - New look (NewLook.swift)

extension LibraryView {
    /// The new look: Apple's own tab bar (TabView; the maintainer, Nov 9: "Switch to Apple's own tab
    /// bar") with a page stack in every tab. The tab bar floats at the bottom on an iPhone and
    /// at the top on an iPad, as the system places it. Re-tapping a tab goes back to its first page.
    var newLookBody: some View {
        lookTabView
        // An iPhone on its side: a tap just beside Back, in the strip by the camera, goes back too
        // (NewLookBackStrip watches the window's taps; it draws nothing).
        .background { NewLookBackStrip().frame(width: 0, height: 0).accessibilityHidden(true) }
        // (library-home) The sidebar over an upright iPhone, above the tab bar too.
        .overlay { if LibraryHome.allowed { LibraryHomeDrawer(tab: { lookPick($0) }, open: { selected = $0 }) } }
        .modifier(LibrarySheets(model: model, browser: $browser, selected: $selected, jit: jit))
        // A game's page: every way of opening one (a cover, the banner, Search, a store's game,
        // Add a game) sets `selected`; in the new look it is pushed on the open tab instead.
        .onChange(of: selected?.id) { _, id in
            guard id != nil, let entry = selected else { return }
            selected = nil
            lookOpenGame(entry)
        }
        // The Photos and Files pickers a store's Change Icon opens.
        .modifier(NewLookOverlays())
        .onChange(of: lookTab) { old, new in
            if new == .search { lookBefore = old }
            PadHighlight.shared.enterPage(String(describing: new))
        }
        .onAppear {
            let pad = PadHighlight.shared
            pad.start()
            pad.tabs = { by in lookPick(lookTab.step(by)) }
            pad.search = { lookPick(.search) }
            // B with nothing over the tab: Search goes back where it came from (the maintainer, Nov 9).
            // (A pushed page is a layer of its own: its B goes back a page.)
            pad.rootBack = {
                if lookTab == .search { lookPick(lookBefore) }
                // (library-home) From a store or Recently added, back to the Library's first page.
                else if lookTab == .library, LibraryHome.on, LibraryHomeModel.shared.section != .home { LibraryHomeModel.shared.section = .home }
            }
            pad.enterPage(String(describing: lookTab))
        }
    }

    /// The open tab. A tap on the tab that is open comes here too (the setter runs with the
    /// same tab): back to its first page, then to the top.
    private var lookSelection: Binding<NewLookTab> {
        Binding(get: { lookTab }, set: { new in
            if new == lookTab { lookReselect(new) } else { lookTab = new }
        })
    }

    /// Apple's tab bar. From iOS 18 Search is the system's search tab (on iOS 26 its own
    /// circle beside the bar, which turns into the search field, as in Apple's apps).
    @ViewBuilder private var lookTabView: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: lookSelection) {
                Tab(NewLookTab.library.title, systemImage: NewLookTab.library.symbol, value: NewLookTab.library) { lookStack(.library) }
                Tab(NewLookTab.stores.title, systemImage: NewLookTab.stores.symbol, value: NewLookTab.stores) { lookStack(.stores) }
                Tab(NewLookTab.downloads.title, systemImage: NewLookTab.downloads.symbol, value: NewLookTab.downloads) { lookStack(.downloads) }
                    .badge(lookDownloads.badge.map { Text(verbatim: $0) })
                Tab(NewLookTab.settings.title, systemImage: NewLookTab.settings.symbol, value: NewLookTab.settings) { lookStack(.settings) }
                Tab(value: NewLookTab.search, role: .search) { lookStack(.search) }
            }
        } else {
            TabView(selection: lookSelection) {
                ForEach(NewLookTab.allCases, id: \.self) { item in
                    lookStack(item)
                        .tabItem { Label(item.title, systemImage: item.symbol) }
                        .badge(item == .downloads ? lookDownloads.badge.map { Text(verbatim: $0) } : nil)
                        .tag(item)
                }
            }
        }
    }

    /// One tab: its own page stack, its first page, and the controller's hints above the bar.
    @ViewBuilder private func lookStack(_ item: NewLookTab) -> some View {
        Group {
            switch item {
            case .library:
                NavigationStack(path: $libraryPath) {
                    // The console look's rail and stage, or the grid (FluxLook.swift); each sets the page's title.
                    FluxLibraryRoot(title: item.title, enableJIT: enableJIT, open: { selected = $0 }, play: { lookPlay($0) },
                                    refresh: { await SteamGamesSection.refresh() }, top: lookTop[.library, default: 0],
                                    add: { browser = true }, tab: { lookPick($0) }) {
                        NewLookScrollPage(refresh: { await SteamGamesSection.refresh() }, top: lookTop[.library, default: 0]) { width in
                            NewLookLibraryPage(width: width, enableJIT: enableJIT,
                                               open: { selected = $0 }, play: { lookPlay($0) },
                                               add: { browser = true }, stores: { lookTab = .stores })
                        }
                    }
                    // Add a Game: Apple's "+" in the bar (an action on this screen: Apple rulebook 8.1, 8.23).
                    .toolbar {
                        if LibrarySelect.enabled && StorageUsage.deleteEnabled {
                            ToolbarItem(placement: .topBarTrailing) { LibrarySelectButton() }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { browser = true } label: { Label(L("Add a Game"), systemImage: "plus") }
                        }
                    }
                    .navigationDestination(for: NewLookRoute.self) { lookRoute($0) }
                }
            case .stores:
                NavigationStack(path: $storesPath) {
                    if StockApple.storeList {
                        // (stock-apple-stage3) One list of every store's games; Accounts pushes the store pages.
                        StockStoreListPage(top: lookTop[.stores, default: 0], open: { selected = $0 },
                                           install: { game in
                                               if StoreListDirect.enabled { lookListSheet = game; return }
                                               lookPendingGame = game; storesPath.append(NewLookRoute.store(game.store))
                                           },
                                           accounts: { storesPath.append(NewLookRoute.accounts) },
                                           desktop: { selected = model.entries.first(where: { $0.desktop == true }) ?? .desktopEntry },
                                           bigPicture: { selected = LibraryEntry.bigPictureTarget(in: model.entries) })
                            .modifier(NewLookStoreSheetHost(game: $lookListSheet, open: { selected = $0 }))
                            .modifier(NewLookTabRoot(title: item.title))
                            .navigationDestination(for: NewLookRoute.self) { lookRoute($0) }
                    } else {
                    // The console look's rail of stores beside the picked store's page, or the list
                    // (FluxScreens.swift); each sets the page's title.
                    FluxStoresRoot(title: item.title, top: lookTop[.stores, default: 0], open: { selected = $0 }, add: { browser = true },
                                   desktop: { selected = model.entries.first(where: { $0.desktop == true }) ?? .desktopEntry },
                              bigPicture: { selected = LibraryEntry.bigPictureTarget(in: model.entries) }) {
                        NewLookStoresPage(top: lookTop[.stores, default: 0],
                                          open: { storesPath.append(NewLookRoute.store($0)) },
                                          desktop: { selected = model.entries.first(where: { $0.desktop == true }) ?? .desktopEntry },
                              bigPicture: { selected = LibraryEntry.bigPictureTarget(in: model.entries) })
                    }
                        .navigationDestination(for: NewLookRoute.self) { lookRoute($0) }
                    }
                }
            case .downloads:
                NavigationStack(path: $downloadsPath) {
                    NewLookDownloadsPage(top: lookTop[.downloads, default: 0], stores: { lookTab = .stores })
                        .modifier(NewLookTabRoot(title: item.title))
                        .navigationDestination(for: NewLookRoute.self) { lookRoute($0) }
                }
            case .settings:
                NavigationStack(path: $settingsPath) {
                    // The console look's rail of Settings pages beside the picked page, or the list
                    // (FluxScreens.swift); each sets the page's title.
                    FluxSettingsRoot(title: item.title, top: lookTop[.settings, default: 0], enableJIT: enableJIT,
                                     startDock: startDock) {
                        NewLookSettingsList(top: lookTop[.settings, default: 0], enableJIT: enableJIT,
                                            open: { settingsPath.append(NewLookRoute.settings($0)) })
                    }
                        .navigationDestination(for: NewLookRoute.self) { lookRoute($0) }
                }
            case .search:
                // A result opens inside the Search tab (as in the App Store), and Back or a swipe
                // returns to the results. The field is Apple's own (.searchable), always shown
                // under the title (the maintainer, Test 6: it hid until you pulled the page down).
                NavigationStack(path: $searchPath) {
                    NewLookSearchPage(text: $lookSearch, top: lookTop[.search, default: 0], open: { selected = $0 },
                                      store: { searchPath.append(NewLookRoute.store($0)) },
                                      storeGame: { game in
                                          if StoreListDirect.enabled { lookSearchSheet = game; return }
                                          lookPendingGame = game; searchPath.append(NewLookRoute.store(game.store))
                                      },
                                      setting: { searchPath.append(NewLookRoute.settings($0)) })
                        .modifier(NewLookStoreSheetHost(game: $lookSearchSheet, open: { selected = $0 }))
                        .modifier(NewLookTabRoot(title: item.title))
                        .searchable(text: $lookSearch, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(L("Games, stores and settings")))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .navigationDestination(for: NewLookRoute.self) { lookRoute($0) }
                }
            }
        }
        .modifier(NewLookTabChrome(tab: item))
        .padFocusHold()
    }

    /// A tab, from the controller (LB/RB, Y) or a button on a page.
    private func lookPick(_ item: NewLookTab) {
        guard item != lookTab else { return }
        lookTab = item
    }

    /// The open tab tapped again, as on every iPhone app: a pushed page goes back to the tab's
    /// first page; on the first page it scrolls to the top (Search also empties its field).
    private func lookReselect(_ item: NewLookTab) {
        let path = lookPath(item)
        if !path.wrappedValue.isEmpty { path.wrappedValue = NavigationPath(); return }
        lookTop[item, default: 0] += 1
        if item == .search { lookSearch = "" }
    }

    /// A tab's page stack.
    private func lookPath(_ item: NewLookTab) -> Binding<NavigationPath> {
        switch item {
        case .library: $libraryPath
        case .stores: $storesPath
        case .downloads: $downloadsPath
        case .settings: $settingsPath
        case .search: $searchPath
        }
    }

    /// A game's page, pushed on the open tab's stack like any iPhone page (ux-review-0044 #1):
    /// Back, the edge swipe and B take it off; the tab bar stays. Opened by X on a cover it comes
    /// without the slide, so Play is in place when the game starts (LibraryDetail.autoPlayIfAsked).
    private func lookOpenGame(_ entry: LibraryEntry) {
        // The stored entry, not the copy a list holds: the Library's list is rebuilt only when
        // its order or covers change (NewLookGames), so its copies can hold settings from before
        // the last change, and the page would show them and save them back.
        // The folder is the list's: a store's game follows where the store now has it.
        var entry = entry
        if var stored = model.entries.first(where: { $0.id == entry.id }) {
            stored.relativePath = entry.relativePath
            entry = stored
        }
        lookGames[entry.id] = entry
        let tab = lookTab
        let path = lookPath(tab)
        let route = NewLookRoute.game(entry.id, tab: tab, depth: path.wrappedValue.count)
        if NewLook.autoPlay == entry.id {
            var instant = Transaction(); instant.disablesAnimations = true
            withTransaction(instant) { path.wrappedValue.append(route) }
        } else {
            path.wrappedValue.append(route)
        }
        LogStore.shared.log("[new-look] game page pushed: \(entry.title) on \(String(describing: tab))")
    }

    /// The moves a pushed game page makes on its own tab's stack (LibraryDetail.stack). The tab
    /// and the depth come with the page (NewLookRoute.game), never from the tab open now.
    private func lookGameStack(tab: NewLookTab, depth: Int) -> LibraryDetailStack {
        LibraryDetailStack(
            push: { page in lookPath(tab).wrappedValue.append(page) },
            back: { let path = lookPath(tab); if !path.wrappedValue.isEmpty { path.wrappedValue.removeLast() } },
            close: {
                // The game's page and everything over it.
                let path = lookPath(tab)
                let over = path.wrappedValue.count - depth
                if over > 0 { path.wrappedValue.removeLast(over) }
            })
    }

    /// X on a cover, or Play in its options: its page opens and starts it (all of Play's checks run there).
    private func lookPlay(_ entry: LibraryEntry) {
        NewLook.autoPlay = entry.id
        selected = entry
    }

    /// A page pushed inside a tab.
    @ViewBuilder private func lookRoute(_ route: NewLookRoute) -> some View {
        switch route {
        case .store(let store):
            // Pull down refreshes the stores' lists (the Steam page says "Pull down to load your Steam library").
            NewLookScrollPage(refresh: { await SteamGamesSection.refresh() }, maxWidth: StoreGridMatch.on ? .infinity : 1100) { width in
                NewLookStorePage(store: store, width: width, open: { selected = $0 }, add: { browser = true },
                                 shown: { lookOpenPending(store) })
            }
            .navigationTitle(store.name)
            .navigationBarTitleDisplayMode(.large)
        case .settings(let page):
            SettingsPageView(page: page, startDock: startDock)
        case .accounts:
            // (stock-apple-stage3) The Stores page as it was (every store, signed in or not, and the
            // Windows desktop), pushed from the Store list's Accounts button.
            NewLookStoresPage(open: { storesPath.append(NewLookRoute.store($0)) },
                              desktop: { selected = model.entries.first(where: { $0.desktop == true }) ?? .desktopEntry },
                              bigPicture: { selected = LibraryEntry.bigPictureTarget(in: model.entries) })
                .navigationTitle(L("Accounts"))
                .navigationBarTitleDisplayMode(.large)
                .modifier(StockAccountsLayer())
        case .game(let id, let tab, let depth):
            if let entry = lookGameEntry(id) {
                LibraryDetail(entry: entry, play: { play($0) }, stack: lookGameStack(tab: tab, depth: depth))
                    // PadHighlight owns the pad: the system's focus must not also press rows.
                    .modifier(ClaimGamepadEvents())
                    .logScreen("game page: \(entry.title)")
            }
        }
    }

    /// (page-fresh-entry) The entry a pushed game page starts from. The page keeps its own copy (@State), and SwiftUI
    /// can build the page a second time while it is on the stack (the maintainer's iPhone, 0.2.201, Dec 11: "open game
    /// page" again 2 ms after "close game page (now the game)", closed 20 ms later). That second page started from
    /// `lookGames`, the copy taken when the page was first pushed, and saved it when it closed
    /// ("[library] ... an older copy was saved"), so settings changed on the page since (Launch arguments) were
    /// overwritten with the old ones. Now it starts from the stored entry, as lookOpenGame does; only the folder is
    /// the list's. A game the library has not stored yet still uses the list's copy.
    /// env.MADEIRA_PAGE_FRESH_ENTRY = 0: the list's copy first, as before.
    private func lookGameEntry(_ id: UUID) -> LibraryEntry? {
        let listed = lookGames[id]
        guard PageFreshEntry.on, var stored = model.entries.first(where: { $0.id == id }) else {
            return listed ?? model.entries.first(where: { $0.id == id })
        }
        if let listed { stored.relativePath = listed.relativePath }
        return stored
    }

    /// The store game picked in Search: its store's own sheet, now that the store's page is up.
    private func lookOpenPending(_ store: NewLookStore) {
        guard let game = lookPendingGame, game.store == store else { return }
        lookPendingGame = nil
        NewLookSearch.openSheet(game)
    }
}

/// (library-home) The game page's checks as it opens, and "Play anyway?" (as LibraryDetail.lookHero has them).
private struct HomeGameChecks: ViewModifier {
    let refresh: () async -> Void
    let id: UUID
    @Binding var question: String?
    let playAnyway: () -> Void
    func body(content: Content) -> some View {
        content
            .task(id: id) { await refresh() }
            .alert(L("Play anyway?"), isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } })) {
                Button(L("Play Anyway"), action: playAnyway)
                Button(L("Cancel"), role: .cancel) {}
            } message: { Text(question ?? "") }
            .background { NewLookPopupLayer(shown: HuntPadPopups.on && question != nil) { question = nil } }   // (hunt-pad-popups)
    }
}

/// A page pushed inside a new-look tab (each tab has its own NavigationStack).
enum NewLookRoute: Hashable {
    case store(NewLookStore)
    case settings(SettingsPages.Page)
    /// (stock-apple-stage3) The stores' own pages, under the Store list.
    case accounts
    /// A game's page: the tab it is on and how many pages were under it when it opened.
    case game(UUID, tab: NewLookTab, depth: Int)
}

/// (stock-apple-stage3) Accounts is a pushed page: its own controller layer, B goes back to the list.
struct StockAccountsLayer: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View {
        content.modifier(FluxPageLayer(name: "accounts", embedded: false, back: { dismiss() }))
    }
}

/// A tab's first page: Apple's large title, which shrinks into the bar as the page scrolls.
struct NewLookTabRoot: ViewModifier {
    let title: String
    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.large)
    }
}

/// Every tab's stack: the controller's button hints above the tab bar while the highlight shows.
struct NewLookTabChrome: ViewModifier {
    let tab: NewLookTab
    /// The hints' height while they show, 0 while they are hidden (NewLookPadFix.hintsFit).
    @State private var hints: CGFloat = 0
    /// (pad-follow) The tab's page, for where the hints go.
    @State private var size = CGSize.zero
    /// (pad-tidy) The on-screen keyboard is up: the hints would lie over the last row above it.
    @State private var typing = false
    func body(content: Content) -> some View {
        page(content)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                guard PadTidy.on, let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                // Not for the short bar a hardware keyboard shows.
                typing = end.height > 150 && end.minY < UIScreen.main.bounds.height - 150
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in typing = false }
    }
    @ViewBuilder private func page(_ content: Content) -> some View {
        if NewLookPadFix.hintsFit {
            // In 0.2.70 the hints were a safe-area inset, but the pages did not move for it: on his
            // phone the hints covered Play and Game Page and the rows under them. Here they float over
            // the page, and every list in the tab gets that much room at its end; the Library's
            // stage reads it to lift its buttons (FluxHomePage).
            let room = hints > 0 ? hints + 8 : 0
            content
                .contentMargins(.bottom, room, for: .scrollContent)
                .environment(\.newLookHintsInset, room)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
                .overlay(alignment: .bottom) {
                    NewLookPadHints(tab: tab, height: $hints, typing: typing, aside: PadFollow.on && tab == .library && LibraryHome.on && LibraryHome.wide(size))
                }
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) { NewLookPadHints(tab: tab, typing: typing) }
        }
    }
}

/// The controller's buttons for the open screen, while the highlight shows.
struct NewLookPadHints: View {
    let tab: NewLookTab
    /// Told the hints' height, and 0 when they hide (NewLookTabChrome).
    var height: Binding<CGFloat>? = nil
    /// (pad-tidy) Hidden while the on-screen keyboard is up.
    var typing = false
    /// (pad-follow) The new Library on a wide page: the hints sit at the trailing end, clear of the
    /// rows' titles, which start at the leading one.
    var aside = false
    @ObservedObject private var pad = PadHighlight.shared
    /// The console look's Library (FluxLook.swift): A on a rail cover plays, Menu opens its page.
    @AppStorage(FluxLook.key) private var consoleLook = true
    var body: some View {
        if pad.shown, !typing {
            let library: [(String, String)] = FluxLook.allowed && consoleLook
                ? (PressToPlay.enabled
                   // (run-badge-grid) the grid: A plays, Y edits, X changes the store filter.
                   // (B does nothing on the Library's first page, so the mockup's "B Back" is LB RB here.)
                   // (stock-apple) Y opens the game's page: say so (the maintainer, Nov 22: "no option to get to game page").
                   ? [("A", L("Play")), ("Y", StockApple.on ? L("Game Page") : L("Edit")), ("X", L("Filter")), ("LB RB", L("Tabs"))]
                   : [("A", L("Play")), ("Menu", L("Game Page")), ("Y", L("Search")), ("LB RB", L("Tabs"))])
                : [("A", L("Select")), ("X", L("Play")), ("Y", L("Search")), ("LB RB", L("Tabs"))]
            NewLookHints(items: pad.layerName == PadLayer.root
                         ? (tab == .library ? library
                            : tab == .search ? [("A", L("Select")), ("B", L("Back")), ("LB RB", L("Tabs"))]
                                            : [("A", L("Select")), ("Y", L("Search")), ("LB RB", L("Tabs"))])
                         // (run-badge-grid) a game's page: Y is "Why this rating".
                         : pad.layerName == "game" && RunBadge.enabled && pad.top.alt != nil
                           ? [("A", L("Select")), ("Y", L("Why this rating")), ("B", L("Back"))]
                           : [("A", L("Select")), ("B", L("Back"))])
                .padding(.bottom, 8)
                .padding(.trailing, aside ? 16 : 0)
                .frame(maxWidth: .infinity, alignment: aside && pad.layerName == PadLayer.root ? .trailing : .center)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { new in
                    if let height, height.wrappedValue != new { height.wrappedValue = new }
                }
                .onDisappear { height?.wrappedValue = 0 }
        }
    }
}

// MARK: - New look game page

extension LibraryDetail {
    /// B on the game page: back a page, else close it (not while one of its sheets is up).
    fileprivate func lookBack() {
        guard !getHelp, !leaving, !findCover, !importCover, !remove, !confirmReset, !confirmResetQuick, !confirmSteamUninstall else { return }
        // B takes the top page off the tab's stack (this page, or one of its pages over it).
        savePage()
        stack.back()
    }

    /// (hunt-pad-popups) A question, a file picker or an error over one of the game's own pages.
    fileprivate var pageAsks: Bool {
        askSetupSource || importSetup || importCover || confirmReset || confirmResetFixes || setupError != nil
    }
    fileprivate func closePageAsks() {
        askSetupSource = false; importSetup = false; importCover = false
        confirmReset = false; confirmResetFixes = false; setupError = nil
    }

    /// Closes the game page: off the tab's stack, with any of its pages over it.
    func closePage() { stack.close() }

    /// The game's page, Apple's grouped list: the cover, the name and Play at the top (the
    /// page's one prominent button: Apple rulebook 9.3); the game's settings in groups; Get Help;
    /// Uninstall last.
    var newLookPage: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 600
            // (stock-apple) The game page is Apple's plain grouped list: no art behind it, no split.
            let flux = FluxLook.allowed && consoleLook && !StockApple.on
            if homeLook {
                homePage(geo)
            } else if flux, geo.size.width >= FluxLook.splitWidth, !typeSize.isAccessibilitySize {
                // The console look on a wide page: the name and Play stay put on the leading side
                // (the art behind the page stands in for the cover), the settings scroll beside them.
                HStack(spacing: 0) {
                    ScrollViewReader { reader in
                        ScrollView {
                            lookHero(wide: false, cover: false)
                                .padding(.horizontal, 20).padding(.vertical, 16)
                                .id("pad-top")
                        }
                        .padScrollFollow(reader, toTop: ["gp-play"])
                    }
                    .frame(width: FluxLook.rowRailWidth(geo.size.width))
                    ScrollViewReader { reader in
                        List {
                            lookSettings
                            lookHelp
                        }
                        .listStyle(.insetGrouped)
                        .scrollContentBackground(.hidden)
                        .padScrollFollow(reader)
                    }
                }
                .background { FluxGameBackdrop(entry: entry, revision: artRevision) }
            } else {
                ScrollViewReader { reader in
                    List {
                        Section {
                            lookHero(wide: wide)
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.clear)
                                // The page's very top: the highlight on Play scrolls up to it, cover and all.
                                .id("pad-top")
                        }
                        lookSettings
                        lookHelp
                    }
                    .listStyle(.insetGrouped)
                    .modifier(FluxGameList(on: flux, entry: entry, revision: artRevision))
                    // (stock-apple-stage3) The game's own art behind the header, fading to black.
                    .modifier(StockGameArt(on: !flux && StockApple.on && StockArt.shows(artSetting), entry: entry, height: wide ? 480 : 420))
                    .padScrollFollow(reader, toTop: ["gp-play"])
                }
            }
        }
        // X on a cover: start once Play is laid out, where it ends up (the starting screen grows
        // out of it). The page opens without the slide then (LibraryView.lookOpenGame), so Play's
        // first place on screen is its last; no timer (ux-review-0044 #4).
        .onAppear { if playFrame != .zero { autoPlayIfAsked() } }
        .onChange(of: playFrame) { old, new in if old == .zero, new != .zero { autoPlayIfAsked() } }
        // Play was held or failed before a session began (JIT, Steam Cloud, a drive that is not there...): the page
        // is still open, so Play works again and what is changed on it is saved again.
        .onChange(of: model.preparing?.id) { old, new in
            guard GamePageCurrent.on, leaving, old == entry.id, new == nil, model.current == nil else { return }
            // Play may have moved the game to another engine (linux-auto-windows).
            if let stored = model.entries.first(where: { $0.id == entry.id }) { entry.engine = stored.engine }
            leaving = false
            if Hunt2HeldStart.on { heldStart = true }
        }
        .onChange(of: heldStart ? Hunt2HeldStart.stamp(entry) : nil) { old, _ in
            if old != nil, heldStart, !leaving, model.current == nil { savePage() }   // (hunt2-held-start)
        }
    }

    // MARK: (library-home) The game page over its art

    fileprivate var homeLook: Bool { LibraryHome.allowed && libraryHome && consoleLook }

    /// The art on top (or behind, on a wide page), its name, what it is, Play and Get Help; its
    /// settings in a panel under them, or beside them on a wide page.
    @ViewBuilder private func homePage(_ geo: GeometryProxy) -> some View {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let wide = LibraryHome.wide(geo.size) && !typeSize.isAccessibilitySize
        let whole = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
        let rest = geo.frame(in: .global).minY
        Group {
            if wide {
                HStack(spacing: pad ? 32 : 20) {
                    ScrollViewReader { reader in
                        ScrollView(.vertical, showsIndicators: false) {
                            homeHero(pad: pad, wide: true)
                                .frame(maxWidth: 560, minHeight: geo.size.height - 24, alignment: .bottomLeading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.bottom, 24)
                                .id("pad-top")
                        }
                        .padScrollFollow(reader, toTop: ["gp-play"])
                    }
                    ScrollViewReader { reader in
                        List { homeSettings }
                            .listStyle(.insetGrouped)
                            .scrollContentBackground(.hidden)
                            .contentMargins(.horizontal, 12, for: .scrollContent)
                            .padScrollFollow(reader)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: NewLook.sheetRadius, style: .continuous))
                    .modifier(LibraryHomePanel(shape: RoundedRectangle(cornerRadius: NewLook.sheetRadius, style: .continuous)))
                    .frame(width: min(420, geo.size.width * 0.44))
                    .padding(.vertical, 8)
                }
                .padding(.leading, pad ? 28 : 8).padding(.trailing, pad ? 20 : 0)
                .background { LibraryHomeBackdrop(entry: entry, height: whole, scroll: .still) }
            } else {
                ScrollViewReader { reader in
                    List {
                        Section {
                            homeHero(pad: pad, wide: false, bar: rest)
                                .padding(.top, 72)
                                // The art and the panel behind the list move with it.
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { homeScroll.follow($0, rest: rest) }
                                // Back from a page over this one: nothing moved, so nothing above fires.
                                .onAppear { homeScroll.back() }
                                .onDisappear { homeScroll.y = -whole; homeScroll.panel = -48 }
                                // (library-home-2) The row's own settings come LAST. In 0.3.11 the lines above
                                // came after them, and the list drew its grey card over the art.
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .id("pad-top")
                        }
                        homeSettings
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .contentMargins(.top, 0, for: .scrollContent)
                    .padScrollFollow(reader, toTop: ["gp-play"])
                }
                .background { LibraryHomeBackdrop(entry: entry, height: 430, scroll: homeScroll, panel: true) }
            }
        }
        .modifier(StockArtScheme(on: true))
        // The game's name is on the page, over its art.
        .toolbar { ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) } }
        .toolbar { if entry.desktop != true { homeBar } }
        .toolbar(.hidden, for: .tabBar)
        .task(id: entry.steamID ?? entry.steamAppID) { storeInfo = await LibraryStoreInfo.load(entry) }
    }

    /// Pin, and the page's less used actions.
    @ToolbarContentBuilder private var homeBar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            let id = LibraryPins.id(entry)
            Button { pins.toggle(id) } label: {
                Label(pins.pinned(id) ? L("Unpin") : L("Pin"), systemImage: pins.pinned(id) ? "pin.fill" : "pin")
            }
            Menu {
                if RunBadge.enabled { Button { runWhy = true } label: { Label(L("Why this rating"), systemImage: "checkmark.seal") } }
                Button { shareSetup = true } label: { Label(L("Share Setup"), systemImage: "square.and.arrow.up") }
            } label: { Label(L("More"), systemImage: "ellipsis") }
        }
    }

    @ViewBuilder private var homeSettings: some View {
        Group { lookSettings; lookHelp }
            .listRowBackground(LibraryHome.row)
    }

    /// Fix this game, among the settings (the same action as Advanced's).
    @ViewBuilder private var homeFixRow: some View {
        if GetHelp.enabled, AutoTune.enabled, MadeiraConfig.flag("MADEIRA_AUTO_FIX_BUTTON"), entry.desktop != true {
            NewLookLinkRow(id: "gp-fix", title: L("Fix this game"), note: quickFixNote, action: { quickFix() }) {
                NewLookBadge(symbol: "wrench.and.screwdriver", color: .orange)
            }
        }
    }

    /// `bar`: where the bar with Back ends, for a page whose top scrolls under it.
    private func homeHero(pad: Bool, wide: Bool, bar: CGFloat? = nil) -> some View {
        let playing = model.startingJIT == entry.id
        let played: String? = {
            if let appID = entry.steamAppID, let summary = steam.playtime[appID]?.with(own: entry.lastPlayed).summary { return summary }
            return entry.lastPlayed.map { String(format: L("Played %@"), $0.formatted(.relative(presentation: .named))) }
        }()
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .bottom, spacing: 16) {
                // No wide art: the cover stands beside the name.
                if LibraryCoverCache.Source.hero(entry) == nil, entry.desktop != true {
                    artwork(backdrop: false).frame(width: 92, height: 138)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                LibraryHomeLogo(entry: entry, size: pad ? CGSize(width: 320, height: 170) : wide ? CGSize(width: 200, height: 84) : CGSize(width: 210, height: 108))
            }
            // Gone before it is under Back.
            .visualEffect { view, place in
                let above: CGFloat = place.frame(in: .global).minY - (bar ?? -1000)
                return view.opacity(Double(min(1, max(0, (above + 40) / 60))))
            }
            if let text = storeInfo?.text, !text.isEmpty {
                Text(text).font(pad ? .body : .subheadline).foregroundStyle(.white.opacity(0.92)).lineLimit(wide && !pad ? 3 : 5)
                    .shadow(color: .black.opacity(0.5), radius: 4)
            }
            LibraryHomeFlow {
                // (run-badge-grid) "Does it run?"; a tap or Y opens "Why this rating".
                if RunBadge.enabled, entry.desktop != true { RunStatusPill(entry: entry, plain: true) { runWhy = true } }
                if let played { LibraryHomeFact(symbol: "clock", text: played) }
                if let released = storeInfo?.released { LibraryHomeFact(symbol: "calendar", text: released) }
                if storeInfo?.controller == true { LibraryHomeFact(symbol: "gamecontroller", text: L("Controller")) }
            }
            HStack(spacing: 12) {
                Button(action: start) {
                    HStack(spacing: 8) {
                        if playing { ProgressView().tint(.white); Text("Starting JIT").fontWeight(.semibold) }
                        else { Image(systemName: "play.fill"); Text("Play").fontWeight(.semibold) }
                    }
                    .frame(maxWidth: .infinity)
                }
                .modifier(LookPlayStyle(overArt: true))
                .disabled(leaving)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { playFrame = $0 }
                .padItem("gp-play", capsule: true) { start() }
                .onReceive(NotificationCenter.default.publisher(for: AutoTune.configChanged)) { n in
                    if (n.object as? String) == entry.windowsPath { reloadBCD() }
                }
                if GetHelp.enabled {
                    LibraryHomePill(id: "gp-help", title: GetHelp.buttonTitle, symbol: "lifepreserver") { getHelp = true }
                }
            }
            lookUnderPlay.environment(\.newLookOverArt, true)
        }
        .padding(.bottom, 16)
        .modifier(HomeGameChecks(refresh: { await refreshWillItRun() }, id: entry.id, question: $playAnyway) {
            LogStore.shared.log("[will-it-run] play anyway: \(entry.title)")
            playAnywayOK = true; playAnyway = nil; start()
        })
    }

    /// Under Play: what auto-fix changed, why the game did not start, a running update, what can stop it.
    @ViewBuilder private var lookUnderPlay: some View {
        VStack(alignment: .leading, spacing: 8) {
            if Self.pageA { gamePageACard.labelStyle(LibraryHomeLabel()) }
            if DockOffline.enabled, let appID = entry.steamAppID, !entry.startsSteamGameDirectly {
                DockOfflineMark(appID: appID, font: .footnote.weight(.semibold))
            }
        }
        if let error {
            Label { Text(error).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading).newLookCard()
        }
        if let appID = entry.steamAppID, let download = steam.downloads[appID] { SteamDownloadStatus(download: download).padding(16).newLookCard() }
        if WillItRun.enabled, !willItRun.isEmpty { WillItRunCard(items: willItRun) }
    }

    /// (game-page-fix) "Fix this game" and "Reset to Recommended" right under Play, same wording and same actions as in
    /// Advanced (which keeps its own copies). env.MADEIRA_GAME_PAGE_FIX = 0 takes the row off the page.
    @ViewBuilder var gamePageFixRow: some View {
        if MadeiraConfig.flag("MADEIRA_GAME_PAGE_FIX") {
            HStack(spacing: 10) {
                // Same switches as Advanced's Fix this game (GetHelp.enabled, auto-tune, MADEIRA_AUTO_FIX_BUTTON); not for desktop entries.
                if GetHelp.enabled, AutoTune.enabled, MadeiraConfig.flag("MADEIRA_AUTO_FIX_BUTTON"), entry.desktop != true {
                    Button { quickFix() } label: {
                        Label("Fix this game", systemImage: "wrench.and.screwdriver").lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity)
                    }
                    .padItem("gp-fix", cornerRadius: 12, inset: -4) { quickFix() }
                }
                // Reset to Recommended: shown for every entry, as in Advanced.
                Button { confirmResetQuick = true } label: {
                    Label("Reset to Recommended", systemImage: "arrow.counterclockwise").lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity)
                }
                .padItem("gp-reset", cornerRadius: 12, inset: -4) { confirmResetQuick = true }
            }
            .buttonStyle(.bordered)
            .confirmationDialog(GameRecommendations.question(recommended, desktop: entry.desktop == true),
                                isPresented: $confirmResetQuick, titleVisibility: .visible) {
                Button("Reset", role: .destructive) { quickFixNote = ""; resetToRecommended() }
            }
            .background { NewLookPopupLayer(shown: HuntPadPopups.on && confirmResetQuick) { confirmResetQuick = false } }   // (hunt-pad-popups)
            if !quickFixNote.isEmpty { Text(quickFixNote).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func quickFix() {
        switch AutoTune.fixThisGame(windowsPath: entry.windowsPath, title: entry.title) {
        case .applied(let lines):
            quickFixNote = String(format: L("Added to this game: %@. Start it again to try it."), lines.joined(separator: "; "))
            reloadBCD()
        case .trying:
            quickFixNote = L("A fix is already being tried. Play the game once and Madeira will check it.")
        case .nothing:
            quickFixNote = GetHelp.reportButton ? L("Madeira has no known fix to try for this game yet. Report (below) sends the team what happened.") : L("Madeira has no known fix to try for this game yet. Get Help (below) can look at it.")
        }
    }

    /// Starts the game when the page was opened by X on its cover (NewLook.autoPlay).
    private func autoPlayIfAsked() {
        guard NewLook.autoPlay == entry.id else { return }
        NewLook.autoPlay = nil
        start()
    }

    /// Cover, name, where it is from and when it was played, and Play (the only filled button).
    /// `cover` false: without the cover (the console look's wide page has the art behind it).
    private func lookHero(wide: Bool, cover: Bool = true) -> some View {
        let playing = model.startingJIT == entry.id
        let info: String = {
            var parts: [String] = []
            if entry.steamAppID != nil { parts.append("Steam") }
            else if entry.epicAppName != nil { parts.append("Epic Games") }
            else if entry.gogProductID != nil { parts.append("GOG") }
            else if entry.itchGameID != nil { parts.append("itch.io") }
            else if entry.eaOfferID != nil { parts.append("EA app") }
            else if entry.amazonProductID != nil { parts.append("Amazon Games") }
            if let appID = entry.steamAppID, let summary = SteamOwnedLibrary.shared.playtime[appID]?.with(own: entry.lastPlayed).summary { parts.append(summary) }
            else if let played = entry.lastPlayed { parts.append(String(format: L("Played %@"), played.formatted(.relative(presentation: .named)))) }
            return parts.joined(separator: " · ")
        }()
        let playButton = Button(action: start) {
            HStack(spacing: 8) {
                if playing {
                    ProgressView().tint(.white)
                    Text("Starting JIT").fontWeight(.semibold)
                } else {
                    Image(systemName: "play.fill"); Text("Play").fontWeight(.semibold)
                }
            }
            .frame(maxWidth: .infinity)
        }
        // Apple's prominent button (the one filled button on the page).
        .modifier(LookPlayStyle())
        .disabled(leaving)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { playFrame = $0 }
        .padItem("gp-play", capsule: true) { start() }
        // What sits under Play reaches the row's bottom corners, and the list clips a row to its
        // rounded shape: the offline line's symbol lost its lower left half there (Test 9, on his
        // phone). Anything under Play stays clear of the corners.
        let offlineLine = DockOffline.enabled && entry.steamAppID != nil && !entry.startsSteamGameDirectly
        let underPlay = offlineLine || error != nil || entry.steamAppID.map { steam.downloads[$0] != nil } == true
            || (WillItRun.enabled && !willItRun.isEmpty)
        return VStack(alignment: .leading, spacing: 16) {
            if wide {
                HStack(alignment: .bottom, spacing: 16) {
                    artwork(backdrop: false).frame(width: 170, height: 255)
                        .clipShape(RoundedRectangle(cornerRadius: NewLook.coverRadius, style: .continuous))
                    VStack(alignment: .leading, spacing: 12) {
                        Text(entry.title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                        if RunBadge.enabled, entry.desktop != true, !StockApple.stage2 { RunStatusPill(entry: entry) { runWhy = true } }
                        if !info.isEmpty { Text(info).font(.subheadline).foregroundStyle(.secondary) }
                        LibraryBadges(entry: entry)
                        playButton.frame(maxWidth: 360)
                            .onReceive(NotificationCenter.default.publisher(for: AutoTune.configChanged)) { n in
                                if (n.object as? String) == entry.windowsPath { reloadBCD() }
                            }
                        if Self.pageA { gamePageACard.frame(maxWidth: 360) } else { gamePageFixRow.frame(maxWidth: 360) }
                    }
                }
            } else {
                if cover {
                    artwork(backdrop: false).frame(width: 140, height: 210)
                        .clipShape(RoundedRectangle(cornerRadius: NewLook.coverRadius, style: .continuous))
                }
                Text(entry.title).font(cover ? Font.largeTitle.bold() : Font.title.bold()).accessibilityAddTraits(.isHeader)
                // (run-badge-grid) "Does it run?" under the name; a tap or Y opens "Why this rating".
                if RunBadge.enabled, entry.desktop != true, !StockApple.stage2 { RunStatusPill(entry: entry) { runWhy = true } }
                if !info.isEmpty { Text(info).font(.subheadline).foregroundStyle(.secondary) }
                LibraryBadges(entry: entry)
                playButton
                    .onReceive(NotificationCenter.default.publisher(for: AutoTune.configChanged)) { n in
                        if (n.object as? String) == entry.windowsPath { reloadBCD() }
                    }
                if Self.pageA { gamePageACard } else { gamePageFixRow }
            }
            // A game Valve's client starts (Madeira Dock): can it start without a connection?
            if DockOffline.enabled, let appID = entry.steamAppID, !entry.startsSteamGameDirectly {
                DockOfflineMark(appID: appID)
            }
            // Why Play did not start it, in place and in words beside a warning sign, and text
            // you can copy into a report (Apple rulebook 4.2, 9.49, 10.19, 16.25).
            if let error {
                Label {
                    Text(error).textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading).newLookCard()
            }
            // A running update blocks Play: its progress shows here too.
            if let appID = entry.steamAppID, let download = steam.downloads[appID] {
                SteamDownloadStatus(download: download).padding(16).newLookCard()
            }
            // (will-it-run) What can stop or spoil this game, before the wait of a start.
            if WillItRun.enabled, !willItRun.isEmpty { WillItRunCard(items: willItRun) }
        }
        .padding(.bottom, underPlay ? 18 : 0)
        .task(id: entry.id) { await refreshWillItRun() }
        .alert(L("Play anyway?"), isPresented: Binding(get: { playAnyway != nil }, set: { if !$0 { playAnyway = nil } })) {
            Button(L("Play Anyway")) {
                LogStore.shared.log("[will-it-run] play anyway: \(entry.title)")
                playAnywayOK = true; playAnyway = nil; start()
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(playAnyway ?? "") }
        .background { NewLookPopupLayer(shown: HuntPadPopups.on && playAnyway != nil) { playAnyway = nil } }   // (hunt-pad-popups)
    }

    /// (will-it-run) Reads the game's folder for anti-cheat and the free space off the main thread,
    /// then puts the card's lines together.
    private func refreshWillItRun() async {
        guard WillItRun.enabled, entry.desktop != true else { willItRun = []; return }
        VCRedistModel.shared.refresh()
        let folderPath = iniGameFolder
        let folder = folderPath.isEmpty ? nil : LibraryModel.drive.appendingPathComponent(folderPath)
        let documents = LibraryModel.documents
        let (antiCheat, free) = await Task.detached(priority: .utility) { () -> (String?, Int64?) in
            (folder.flatMap(WillItRun.antiCheat(in:)), ItchLibrary.freeSpace(at: documents))
        }.value
        let items = WillItRun.items(entry, antiCheat: antiCheat, freeBytes: free)
        if items != willItRun {
            willItRun = items
            if !items.isEmpty { LogStore.shared.log("[will-it-run] \(entry.title): " + items.map(\.id).joined(separator: ",")) }
        }
    }

    /// The settings: the quick switches, then each group of pages.
    @ViewBuilder private var lookSettings: some View {
        // (stock-apple stage 2) "Does it run?" as the page's first row, as a list row of Apple's own
        // (the stage 1 mockup the maintainer approved): the tier's symbol and word, its device, and Retest
        // suggested. It opens "Why this rating", a sheet, so no chevron (Apple rulebook 9.29).
        // (library-home) There it is one of the facts under the game's name.
        if StockApple.stage2, RunBadge.enabled, entry.desktop != true, !homeLook {
            Section { runStatusRow }
        }
        // What you change while playing sits on the game's own page (Apple rulebook 11.24).
        Section {
            HStack(spacing: 12) {
                NewLookBadge(symbol: "speedometer", color: .indigo)
                FPSChoice(mode: $entry.fpsMode)
            }
            // (stock-apple) D-pad left / right step the FPS choice, as on Settings' pickers (the maintainer, Nov 22:
            // "sliding toggles on dpad"); 0.2.84 left these three rows out of PadDpadRows.
            .padItem("gp-fps", cornerRadius: 12, inset: -6,
                     adjust: StockApple.on ? { by in entry.fpsMode = padStep(FPSChoice.order(current: entry.fpsMode), from: entry.fpsMode, by: by) } : nil) {
                entry.fpsMode = FPSChoice.next(after: entry.fpsMode)
            }
            Toggle(isOn: $entry.performance) {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "chart.bar.xaxis", color: .teal)
                    lookLabel(L("Performance overlay"), L("Frame rate and memory over the game."))
                }
            }
            .padItem("gp-overlay", cornerRadius: 12, inset: -6, adjust: StockApple.on ? { by in if entry.performance != (by > 0) { entry.performance = by > 0 } } : nil) { entry.performance.toggle() }
            Toggle(isOn: $entry.touchControls) {
                HStack(spacing: 12) {
                    NewLookBadge(symbol: "hand.tap", color: .purple)
                    lookLabel(L("Touch controls"), L("Buttons on the screen while you play."))
                }
            }
            .padItem("gp-touch", cornerRadius: 12, inset: -6, adjust: StockApple.on ? { by in if entry.touchControls != (by > 0) { entry.touchControls = by > 0 } } : nil) { entry.touchControls.toggle() }
            // (layout-manager) env.MADEIRA_LAYOUT_MANAGER = 1: pick and manage touch layouts here, outside the game.
            if ControlPresetsModel.managerEnabled {
                GameTouchLayoutRow(entry: $entry) { model.save(entry) }
            }
            if homeLook { homeFixRow }
        } header: {
            if homeLook { Text(L("Game settings")).font(.title3.bold()).foregroundStyle(Color.primary).textCase(nil) } else { Text(L("While playing")) }
        }
        ForEach(Array(pageGroups.enumerated()), id: \.offset) { _, group in
            Section {
                ForEach(group, id: \.self) { item in
                    NewLookLinkRow(id: "gp-page-\(item)", title: L(item.title), note: item.blurb, value: summary(item),
                                   action: { open(item) }) {
                        NewLookBadge(symbol: item.symbol, color: Self.lookColor(item))
                    }
                }
            } header: {
                if let title = lookGroupTitle(group) { Text(title) }
            }
        }
    }

    /// (stock-apple stage 2) The rating row: A or a tap opens "Why this rating" (Y does too, as before).
    private var runStatusRow: some View {
        let status = RunStatusStore.status(entry)
        return Button { runWhy = true } label: {
            HStack(spacing: 12) {
                NewLookBadge(symbol: status.tier.symbol, color: status.tier.color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.tier.word).foregroundStyle(Color.primary)
                    if let result = status.result, result.device != "unknown" {
                        Text(L(result.device)).font(.subheadline).foregroundStyle(Color.secondary)
                    }
                }
                Spacer(minLength: 8)
                if status.retest {
                    Label(L("Retest suggested"), systemImage: RunTier.retestSymbol)
                        .labelStyle(.titleAndIcon).font(.subheadline).foregroundStyle(Color.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(L("Shows why this game has this rating"))
        .padItem("gp-run-status", cornerRadius: 12, inset: -6) { runWhy = true }
    }

    /// Get Help, and Uninstall at the very bottom (a destructive choice goes last: Apple rulebook 9.21).
    @ViewBuilder private var lookHelp: some View {
        // (library-home) There Get Help is beside Play.
        if GetHelp.enabled, !homeLook {
            Section {
                // Opens a sheet, so no chevron (a chevron means "go deeper": Apple rulebook 9.29).
                Button { getHelp = true } label: {
                    HStack(spacing: 12) {
                        NewLookBadge(symbol: "lifepreserver", color: .red)
                        lookLabel(GetHelp.buttonTitle, L(GetHelp.reportButton ? "Sends the team what happened and the log." : "Looks at what happened and tells you what to try."), strong: PlainWords.on)
                    }
                    .contentShape(Rectangle())
                }
                .padItem("gp-help", cornerRadius: 12, inset: -6) { getHelp = true }
            } header: { Text(L("Help")) }
        }
        if steamUninstallable != nil {
            Section {
                Button(role: .destructive) { confirmSteamUninstall = true } label: {
                    Text(String(format: L("Uninstall %@"), entry.title))
                }
                .padItem("gp-uninstall", cornerRadius: 12, inset: -6) { confirmSteamUninstall = true }
                .confirmationDialog("Uninstall \(entry.title)? Its downloaded files are deleted from where it is installed. Saves stored elsewhere are kept.",
                                    isPresented: $confirmSteamUninstall, titleVisibility: .visible) {
                    Button("Uninstall", role: .destructive) {
                        if let installed = steamUninstallable { steam.uninstall(installed) }
                        leaving = true; closePage()
                    }
                }
                .background { NewLookPopupLayer(shown: confirmSteamUninstall) { confirmSteamUninstall = false } }
            }
        }
    }

    /// A row's name and, under it, what it does.
    private func lookLabel(_ title: String, _ detail: String, strong: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(.primary)
            // (get-help-tidy) `strong`: a darker caption, easier to read than the system's secondary grey.
            Text(detail).font(.footnote).foregroundStyle(strong ? Color.primary.opacity(0.75) : Color.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func lookGroupTitle(_ group: [Page]) -> String? {
        if group.contains(.display) { return Self.pageA ? L("Settings") : L("Display and controls") }
        if group.contains(.advanced) { return L("Game files") }
        switch group.first {
        case .steam?, .cloud?, .achievements?, .workshop?: return "Steam"
        case .gog?: return "GOG"
        case .itch?: return "itch.io"
        case .epic?: return "Epic Games"
        case .ea?: return "EA app"
        case .amazon?: return "Amazon Games"
        case .xbox?: return "Xbox"
        default: return nil
        }
    }

    private static func lookColor(_ page: Page) -> Color {
        switch page {
        case .display: return .blue
        case .controls, .binds, .assist, .mouse: return .purple
        case .launch: return Color(uiColor: .systemGray)
        case .compatibility: return Self.pageA ? .green : .orange
        case .steam, .cloud, .achievements, .workshop: return Color(red: 0.17, green: 0.36, blue: 0.58)
        case .gog: return Color(red: 0.18, green: 0.48, blue: 0.54)
        case .itch: return Color(red: 0.72, green: 0.26, blue: 0.23)
        case .epic: return Color(red: 0.29, green: 0.29, blue: 0.32)
        case .ea: return Color(red: 0.69, green: 0.45, blue: 0.16)
        case .amazon: return Color(red: 0.13, green: 0.45, blue: 0.62)
        case .xbox: return Color(red: 0.06, green: 0.49, blue: 0.06)
        case .library, .iniFiles, .mods, .advanced: return Color(uiColor: .systemGray)
        }
    }
}

// MARK: - New look: the starting screen

/// (stock-apple-stage4) The starting screen's cards: Apple's grouped-list cell color, not frosted
/// glass. Off (env.MADEIRA_STOCK_APPLE_4 = 0): ultra thin (the steps) or regular (a failure) material, as in 0.2.99.
struct StockStartCard: ViewModifier {
    let thin: Bool
    @Environment(\.startGlass) private var glass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: NewLook.cardRadius, style: .continuous)
        if glass, !reduceTransparency {
            // (start-glass) Over the game's artwork: Apple's Liquid Glass on iOS 26, its blur before that.
            if #available(iOS 26.0, *) {
                content.glassEffect(.regular, in: shape)
            } else {
                content.background(.ultraThinMaterial, in: shape)
                    .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            }
        } else if StockApple.stage4 {
            content.background(Color(uiColor: .secondarySystemGroupedBackground), in: shape)
        } else if thin {
            content.background(.ultraThinMaterial, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

/// (stock-apple-stage4) Behind the starting screen: Apple's grouped background; off, the Madeira island.
struct StockStartBackground: View {
    var body: some View {
        // Dark like the screen over it (newLookLaunch sets dark and white text), also in light mode.
        if StockApple.stage4 { Color(uiColor: .systemGroupedBackground).environment(\.colorScheme, .dark) } else { NewLookBackground() }
    }
}

/// The starting screen's controller layer, the same for both looks.
private struct StartScreenPad: ViewModifier {
    let failed: Bool
    func body(content: Content) -> some View {
        content
        .padLayer("start", start: failed ? "ln-help" : PadStartScreen.first, back: {
            // B never stops by itself: it shows Stop, and A on it stops (the maintainer's "asks first").
            let pad = PadHighlight.shared
            pad.show()
            let stopped = DockStartScreen.shared.failure != nil || LibraryModel.shared.poolRestartNote != nil
            pad.move(toAny: stopped ? ["ln-close", "ln-restart", "ln-help"] : ["ln-stop"])
        })
        .onChange(of: failed) { _, now in
            // The start stopped: the highlight goes to Get Help (or Close when Get Help is off).
            // Its buttons are laid out on the next pass.
            if now { DispatchQueue.main.async { PadHighlight.shared.move(toAny: ["ln-help", "ln-restart", "ln-close"]) } }
        }
    }
}

extension LibraryHUD {
    /// (new-look) The starting screen: the Madeira island behind it (LibraryHUD's body), the
    /// cover and "Starting <game>", one tile per step of the start, and Stop. A start that
    /// stopped says why in a card with a warning sign, with Get Help first. The controller's highlight starts
    /// on Stop (or Get Help once it failed); B only moves it to Stop, A on Stop stops.
    func newLookLaunch(_ entry: LibraryEntry, geometry geo: GeometryProxy) -> some View {
        let available = max(0, geo.size.height - geo.safeAreaInsets.top - geo.safeAreaInsets.bottom)
        let wide = geo.size.width > geo.size.height && geo.size.width >= 700
        let failed = dockStart.failure != nil || model.poolRestartNote != nil
        let showLogs = model.launchLogs
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 16) {
                    launchCover(entry).frame(width: wide ? 96 : 72, height: wide ? 144 : 108)
                        .clipShape(RoundedRectangle(cornerRadius: NewLook.coverRadius, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: NewLook.coverRadius, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.5), radius: 14, y: 8)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { coverFrame = $0; LaunchCurtain.shared.track($0) }
                        .opacity(coverLanded ? 1 : 0)
                        .modifier(LaunchEntrance(visible: launchVisible, step: 0, rise: CGSize(width: 0, height: 20), scale: 0.88, still: curtained))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(format: L("Starting %@"), entry.title)).font(.title2.bold())
                            .lineLimit(2).minimumScaleFactor(0.7)
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text("\(Int(context.date.timeIntervalSince(model.startingSince)))s")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .modifier(LaunchEntrance(visible: launchVisible, step: 1, rise: CGSize(width: 0, height: 14), still: curtained))
                    Spacer(minLength: 0)
                }
                // The steps, read again once a second (the Dock's report has no change signal).
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if StockApple.stage4 {
                        // (stock-apple-stage4) The steps as rows of one grouped list section.
                        let steps = lookSteps(entry)
                        VStack(spacing: 0) {
                            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                                NewLookStepTile(step: step, plain: true)
                                    .padding(.horizontal, 16).padding(.vertical, 11)
                                    .frame(minHeight: 52)
                                if index < steps.count - 1 { Divider().padding(.leading, 60) }
                            }
                        }
                    } else {
                        VStack(spacing: 8) {
                            ForEach(lookSteps(entry)) { NewLookStepTile(step: $0) }
                        }
                    }
                }
                .padding(StockApple.stage4 ? 0 : 6)   // step tiles (16) 6 pt inside the card (22): concentric
                .modifier(StockStartCard(thin: true))
                .modifier(LaunchEntrance(visible: launchVisible, step: 2, still: curtained))
                if failed { lookFailure(entry) } else { lookControls }
                if showLogs {
                    LibraryLiveLogs().frame(height: min(170, available * 0.3))
                        .clipShape(RoundedRectangle(cornerRadius: NewLook.coverRadius, style: .continuous))
                }
            }
            .padding(20)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
            .frame(minHeight: available)
            .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.86), value: failed)
        }
        .frame(width: geo.size.width, height: available)
        .padding(.top, geo.safeAreaInsets.top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .modifier(StartScreenPad(failed: failed))
    }

    /// Stop, the live log, Show desktop, Close Madeira and Show game view, as the old screen had.
    @ViewBuilder fileprivate var lookControls: some View {
        VStack(spacing: 12) {
            if model.current != nil {
                NewLookSheetButton(id: "ln-stop", title: L("Stop"), symbol: "stop.fill") { model.stopStartToLibrary() }
            }
            if model.installsRestartReady {
                NewLookSheetButton(id: "ln-restart", title: L("Close Madeira"), symbol: "arrow.clockwise", filled: true) {
                    model.closeForInstallsRestart()
                }
            }
            HStack(spacing: 12) {
                NewLookSheetButton(id: "ln-log", title: model.launchLogs ? L("Hide Live Log") : L("Show Live Log"),
                                   symbol: "text.alignleft") { model.toggleLaunchLogs() }
                if dockStart.holding {
                    NewLookSheetButton(id: "ln-desktop", title: L("Show Desktop"), symbol: "macwindow") { dockStart.showDesktop(model) }
                        .accessibilityHint(L("Shows the Windows desktop"))
                }
            }
            if model.launchSlow && !dockStart.holding {
                NewLookSheetButton(id: "ln-view", title: L("Show Game View"), symbol: "eye") { model.showGameView(reason: "button") }
            }
        }
        .modifier(LaunchEntrance(visible: launchVisible, step: 3, still: curtained))
    }

    /// Why the start stopped: the Dock's words or "Not enough memory" beside a warning sign, in
    /// text you can copy (Apple rulebook 4.2, 9.49), then Get Help (filled), Close Madeira when
    /// a fresh run is needed, and Close back to the library.
    fileprivate func lookFailure(_ entry: LibraryEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let note = model.poolRestartNote {
                Label(model.poolRestartHeadline ?? JITPoolAuto.startHeadline, systemImage: "exclamationmark.triangle.fill").font(.headline)
                Text(note).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else if let failure = dockStart.failure {
                Label(PlainWords.on ? L("The game launcher stopped") : "Madeira Dock stopped", systemImage: "exclamationmark.triangle.fill").font(.headline)
                Text(PlainWords.plain(failure)).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let original = PlainWords.details(failure) { PlainDetails(original: original) }
            }
            VStack(spacing: 12) {
                // (get-help-auto) The sheet also opens by itself a second after the Dock stopped.
                if dockStart.failure != nil && GetHelp.enabled {
                    NewLookSheetButton(id: "ln-help", title: GetHelp.buttonTitle, symbol: "lifepreserver", filled: true) {
                        GetHelpCenter.shared.openOnStartScreen(entry, error: dockStart.failure)
                    }
                }
                if model.installsRestartReady {
                    NewLookSheetButton(id: "ln-restart", title: L("Close Madeira"), symbol: "arrow.clockwise") { model.closeForInstallsRestart() }
                } else if model.poolRestartNote != nil {
                    NewLookSheetButton(id: "ln-restart", title: L("Close Madeira"), symbol: "arrow.clockwise",
                                       filled: !(dockStart.failure != nil && GetHelp.enabled)) { model.closeForPoolRestart() }
                }
                HStack(spacing: 12) {
                    if model.current != nil {
                        NewLookSheetButton(id: "ln-close", title: L("Close"), symbol: nil) { model.stopStartToLibrary() }
                    }
                    NewLookSheetButton(id: "ln-log", title: model.launchLogs ? L("Hide Live Log") : L("Show Live Log"),
                                       symbol: "text.alignleft") { model.toggleLaunchLogs() }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(StockStartCard(thin: false))
    }

    /// The start's steps from what Madeira knows: getting ready (JIT), then for a Madeira Dock
    /// (Steam) start the one-time installs, Steam and the game; for any other game the game.
    /// Steam's step is done once the Dock reports the game's launch accepted (launch-client-error 0).
    fileprivate func lookSteps(_ entry: LibraryEntry) -> [NewLookStep] {
        MainActor.assumeIsolated {
            var steps: [NewLookStep] = []
            let ready = model.current != nil && model.preparing == nil
            steps.append(NewLookStep(id: "ready", title: L("Get ready"), detail: ready ? nil : launchIdleStatus,
                                     symbol: "bolt.fill", state: ready ? .done : .active))
            let open = String(format: L("Open %@"), entry.title)
            if dockStart.active || dockStart.failure != nil {
                let fields = MadeiraDock.pollReport().fields
                let setupDone = DockInstallers.script == nil || DockInstallers.finishedAt != nil
                if DockInstallers.script != nil {
                    steps.append(NewLookStep(id: "setup", title: L("First-time setup"),
                                             detail: ready && !setupDone ? DockInstallers.note : nil, symbol: "wrench.and.screwdriver.fill",
                                             state: setupDone ? .done : ready ? .active : .waiting))
                }
                let launched = fields["launch-client-error"] == "0"
                let steam: NewLookStep.State = dockStart.failure != nil ? .failed : launched ? .done : ready && setupDone ? .active : .waiting
                steps.append(NewLookStep(id: "steam", title: L("Start Steam"), detail: steam == .active ? dockStatus : nil,
                                         symbol: "cloud.fill", state: steam))
                steps.append(NewLookStep(id: "game", title: open, detail: launched && dockStart.failure == nil ? L("Waiting for its window…") : nil,
                                         symbol: "play.fill", state: launched && dockStart.failure == nil ? .active : .waiting))
            } else {
                steps.append(NewLookStep(id: "game", title: open, detail: ready ? launchIdleStatus : nil,
                                         symbol: "play.fill", state: ready ? .active : .waiting))
            }
            // Not enough memory: the step that was running is the one that stopped.
            if model.poolRestartNote != nil, let i = steps.lastIndex(where: { $0.state == .active }) { steps[i].state = .failed }
            return steps
        }
    }
}

// MARK: - The classic starting screen (classic-start)

/// (classic-start) The starting screen as it was before the new look: the game's cover, its title and what
/// the start is doing, over the game's own wide artwork. Everything the step list's screen can do stays:
/// Stop, the live log, Show Desktop, Close Madeira, Show Game View, the failure card with Get Help, and
/// the controller. Read once.
enum ClassicStart {
    static let on = MadeiraConfig.flag("MADEIRA_CLASSIC_START")   // 0: the starting screen is the list of steps on a plain background

    /// (start-glass) A stopped start's card is glass, with the artwork showing through.
    static let glass = MadeiraConfig.flag("MADEIRA_START_GLASS")   // 0: the card of a start that stopped is solid grey

    /// How the cover is drawn, for the launch flood to land looking the same (LaunchCurtain).
    @MainActor static func coverStyle(wide: Bool) -> LaunchCurtain.CoverStyle {
        LaunchCurtain.CoverStyle(corner: corner(wide: wide), shadowOpacity: 0.55, shadowRadius: 15, shadowOffset: CGSize(width: 0, height: 14))
    }
    static func corner(wide: Bool) -> CGFloat { wide ? 20 : 16 }

    /// The cover's height in the room there is; its width is two thirds of it.
    static func coverHeight(available: CGFloat, wide: Bool, busy: Bool) -> CGFloat {
        wide ? min(max(available * (busy ? 0.6 : 0.68), 150), 470) : min(max(available * (busy ? 0.2 : 0.28), 135), 340)
    }

    /// The picture behind the start: the wide artwork, else the cover, blurred (it would show its
    /// title twice). nil: the game has neither. Decoded off the main thread, no larger than it is used.
    nonisolated static func picture(hero: URL?, resident: UIImage?, file: URL?, covers: [URL]) async -> UIImage? {
        if let hero, let data = await fetch(hero), let wide = LibraryCoverCache.downsample(data: data, pixelWidth: 1240) { return wide }
        if let resident, let soft = blurred(resident) { return soft }
        if let file, let cover = LibraryCoverCache.downsample(url: file, pixelWidth: 240), let soft = blurred(cover) { return soft }
        for url in covers {
            if Task.isCancelled { return nil }
            if let data = await fetch(url), let cover = LibraryCoverCache.downsample(data: data, pixelWidth: 240), let soft = blurred(cover) { return soft }
        }
        return nil
    }

    nonisolated private static func fetch(_ url: URL) async -> Data? {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    /// Blurred once into a picture 240 pixels wide, so nothing is blurred while the game starts.
    nonisolated private static func blurred(_ image: UIImage) -> UIImage? {
        guard let source = image.cgImage, source.width > 0 else { return nil }
        let scale = min(1, 240 / CGFloat(source.width))
        let small = CIImage(cgImage: source).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let soft = small.clampedToExtent().applyingGaussianBlur(sigma: 9)
        return CIContext(options: [.cacheIntermediates: false]).createCGImage(soft, from: small.extent.integral).map { UIImage(cgImage: $0) }
    }
}

/// (classic-start) Behind the classic starting screen: the game's artwork under the dimming the launch flood
/// uses too. A game with no picture at all, and the Wine desktop, keep the plain background. The picture is
/// this view's own, so it goes with the starting screen, before the game needs the memory.
struct ClassicStartBackdrop: View {
    let entry: LibraryEntry
    let steamID: Int?
    @ObservedObject private var curtain = LaunchCurtain.shared
    @State private var picture: UIImage?
    @State private var none = false

    var body: some View {
        let waits = curtain.awaitsHero(for: steamID)
        ZStack {
            if none { StockStartBackground() } else { Color.black }
            if let image = curtain.hero(for: steamID) ?? picture {
                GeometryReader { geo in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                }
                .overlay(Color.black.opacity(0.65))
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        // The launch flood is usually fetching the wide artwork already: wait for it, and look
        // further only when it has none.
        .task(id: "\(steamID ?? 0) \(waits)") {
            guard !waits, picture == nil, curtain.hero(for: steamID) == nil else { return }
            guard entry.desktop != true else { none = true; return }
            let cover = LibraryCoverCache.Source.entry(entry) ?? steamID.map { LibraryCoverCache.Source.steam($0) }
            let hero = curtain.missedHero(for: steamID) ? nil : steamID.flatMap { SteamLaunchBackdrop.hero($0) }
            let found = await ClassicStart.picture(hero: hero, resident: cover.flatMap { LibraryCoverCache.shared.bestResident($0.key, near: 240) },
                                                   file: cover?.file, covers: cover?.urls ?? [])
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.5)) { picture = found }
            none = found == nil
        }
    }
}

extension LibraryHUD {
    /// The Steam app whose wide artwork stands behind the start: the game itself, else its store match.
    func classicSteamID(_ entry: LibraryEntry) -> Int? { dockStart.appID ?? entry.steamAppID ?? entry.steamID }

    @ViewBuilder func classicLaunch(_ entry: LibraryEntry, geometry geo: GeometryProxy) -> some View {
        let available = max(0, geo.size.height - geo.safeAreaInsets.top - geo.safeAreaInsets.bottom)
        let wide = geo.size.width > geo.size.height
        let failed = dockStart.failure != nil || model.poolRestartNote != nil
        let coverHeight = ClassicStart.coverHeight(available: available, wide: wide, busy: failed || model.launchLogs)
        Group {
            if wide {
                // On its side: the cover large at the left, the words and buttons beside it. They scroll
                // when they need more room than a phone has (a stopped start, the live log).
                HStack(alignment: .center, spacing: max(28, geo.size.width * 0.045)) {
                    classicCover(entry, height: coverHeight, wide: true)
                    ScrollView {
                        classicWords(entry, wide: true, short: available < 440, failed: failed, available: available)
                            .frame(maxWidth: 520, alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 12)
                            .frame(minHeight: available)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                .padding(.leading, max(geo.safeAreaInsets.leading + 28, geo.size.width * 0.09))
                .padding(.trailing, geo.safeAreaInsets.trailing + 24)
            } else {
                ScrollView {
                    VStack(spacing: 20) {
                        classicCover(entry, height: coverHeight, wide: false)
                        classicWords(entry, wide: false, short: false, failed: failed, available: available)
                    }
                    .frame(maxWidth: 520)
                    .padding(20)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: available)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.86), value: failed)
        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.86), value: model.launchLogs)
        .frame(width: geo.size.width, height: available)
        .padding(.top, geo.safeAreaInsets.top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .modifier(StartScreenPad(failed: failed))
    }

    private func classicCover(_ entry: LibraryEntry, height: CGFloat, wide: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: ClassicStart.corner(wide: wide), style: .continuous)
        return launchCover(entry).frame(width: height * 2 / 3, height: height)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.55), radius: 15, y: 14)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { coverFrame = $0; LaunchCurtain.shared.track($0) }
            .opacity(coverLanded ? 1 : 0)
            .modifier(LaunchEntrance(visible: launchVisible, step: 0, rise: wide ? CGSize(width: -36, height: 0) : CGSize(width: 0, height: 26),
                                     scale: 0.86, still: curtained))
    }

    /// The title, what the start is doing with the seconds under it, and the buttons; or why it stopped.
    @ViewBuilder private func classicWords(_ entry: LibraryEntry, wide: Bool, short: Bool, failed: Bool, available: CGFloat) -> some View {
        let rise = wide ? CGSize(width: 22, height: 0) : CGSize(width: 0, height: 14)
        VStack(alignment: wide ? .leading : .center, spacing: short ? 10 : 14) {
            Text(entry.title).font(.system(size: wide ? (short ? 28 : 38) : 28, weight: .bold))
                .multilineTextAlignment(wide ? .leading : .center)
                .lineLimit(2).minimumScaleFactor(0.6)
                .modifier(LaunchEntrance(visible: launchVisible, step: 1, rise: rise, still: curtained))
            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(alignment: wide ? .leading : .center, spacing: 6) {
                    if !failed {
                        let status = dockStart.active ? dockStatus : launchIdleStatus
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small).tint(.white)
                            Text(status).font(.subheadline).foregroundStyle(.white.opacity(0.78))
                                .fixedSize(horizontal: false, vertical: true)
                                .contentTransition(.opacity).animation(.easeInOut(duration: 0.3), value: status)
                        }
                        if dockStart.active, let note = DockInstallers.note {
                            Text(note).font(.caption).foregroundStyle(.white.opacity(0.6))
                                .multilineTextAlignment(wide ? .leading : .center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("\(Int(context.date.timeIntervalSince(model.startingSince)))s")
                        .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.5))
                }
            }
            .modifier(LaunchEntrance(visible: launchVisible, step: 2, rise: rise, still: curtained))
            if failed {
                lookFailure(entry).environment(\.startGlass, ClassicStart.glass)
            } else {
                classicControls.modifier(LaunchEntrance(visible: launchVisible, step: 3, rise: rise, still: curtained))
            }
            if model.launchLogs {
                LibraryLiveLogs().frame(height: min(170, available * 0.3))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .transition(.opacity)
            }
        }
    }

    /// The running start's buttons (lookControls), as one row of round ones; VoiceOver says their names.
    @ViewBuilder private var classicControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if model.current != nil {
                    classicButton("ln-stop", L("Stop"), "stop.fill") { model.stopStartToLibrary() }
                }
                if model.installsRestartReady {
                    classicButton("ln-restart", L("Close Madeira"), "arrow.clockwise") { model.closeForInstallsRestart() }
                }
                classicButton("ln-log", model.launchLogs ? L("Hide Live Log") : L("Show Live Log"), "text.alignleft", on: model.launchLogs) {
                    model.toggleLaunchLogs()
                }
                if dockStart.holding {
                    classicButton("ln-desktop", L("Show Desktop"), "macwindow") { dockStart.showDesktop(model) }
                        .accessibilityHint(L("Shows the Windows desktop"))
                }
            }
            if model.launchSlow && !dockStart.holding {
                NewLookSheetButton(id: "ln-view", title: L("Show Game View"), symbol: "eye") { model.showGameView(reason: "button") }
                    .frame(maxWidth: 280)
            }
        }
    }

    private func classicButton(_ id: String, _ label: String, _ symbol: String, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 19, weight: .semibold))
                .frame(width: 46, height: 46)
                .background(Circle().fill(Color.white.opacity(on ? 0.32 : 0.16)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).foregroundStyle(.white)
        .accessibilityLabel(label)
        .padItem(id, capsule: true, press: action)
    }
}
