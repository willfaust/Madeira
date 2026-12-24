// SPDX-License-Identifier: GPL-3.0-or-later
// (engine-switch) A game can start through an engine that is neither Wine iOS nor Wine Linux: an engine
// that registers itself here (a jitless engine first). With no engine registered, nothing in Madeira
// changes: no new row, no new choice, no new log line. Off: env.MADEIRA_ENGINE_SWITCH = 0 in madeira.cfg.
//
// How an engine joins (ENGINE-CONTRACT.md in the fix folder has the long form):
//   1. a class that conforms to OutsideGameEngine (below), in the app target or a framework linked into it;
//   2. one line at app start, before the library shows: GameEngines.register(MyEngine())
//      (MadeiraApp.init, behind the build flag that links the engine);
//   3. nothing else: the Engine picker, Play, the starting screen, input, quit and the log follow from that.
import Foundation
#if canImport(UIKit)
import UIKit
import Combine
#endif

// MARK: engine-switch core (tests/host/check-engine-switch.py compiles from this line to "MARK: engine-switch session")

/// What Madeira has to know about an engine before it starts a game on it.
struct GameEngineInfo: Equatable {
    /// Stored in LibraryEntry.engine. Lowercase letters, digits and "-"; never "auto", "ios" or "linux".
    let id: String
    /// Shown in the Engine picker and written in the log ("Engine in this run: ...").
    let name: String
    /// false: Play never asks for JIT, and the engine must not make executable memory at run time.
    let needsJIT: Bool
    /// The programs it runs: [64], or [32, 64].
    let bits: Set<Int>
    /// true: it keeps its own Windows folders, so saves and settings from Wine iOS are not there.
    let ownPrefix: Bool
    /// true: Madeira has to restart between this engine and another one.
    let restartToSwitch: Bool
    /// One short sentence under the picker, in plain words ("Runs without JIT. Slower than Wine iOS.").
    let note: String

    init(id: String, name: String, needsJIT: Bool = false, bits: Set<Int> = [64], ownPrefix: Bool = true,
         restartToSwitch: Bool = true, note: String = "") {
        self.id = id; self.name = name; self.needsJIT = needsJIT; self.bits = bits
        self.ownPrefix = ownPrefix; self.restartToSwitch = restartToSwitch; self.note = note
    }
}

/// What an engine is given to start one game. Every path is a real file or folder in the app's container
/// (or on a drive the player opened); the engine reads the game in place, nothing is copied for it.
struct EngineStartRequest {
    /// Stable per game: "steam-620", "epic-Sugar", "gog-...", "custom-<uuid>". Use it to name caches.
    let key: String
    let title: String
    /// "steam", "epic", "gog", "itch", "ea", "amazon", or nil for a game added by hand.
    let store: String?
    let steamAppID: Int?
    /// The .exe to start.
    let program: URL
    /// The folder the program starts in (its own folder).
    let workingFolder: URL
    /// The same program as Wine iOS names it: "C:\Games\X\x.exe".
    let windowsPath: String
    /// The game's Launch arguments, split on spaces with "double quotes" kept together.
    let arguments: [String]
    /// The game's own config lines and madeira.cfg's, "env.NAME" and plain keys, the game's winning.
    let config: [String: String]
    let width: Int
    let height: Int
    /// 32 or 64.
    let bits: Int
    /// Wine iOS's C: drive (Documents/wine/drive_c). Read it freely; write to it only if info.ownPrefix is false.
    let driveC: URL
    /// The engine's own folder for this game: Documents/engines/<engine id>/<key>. Made before start.
    let home: URL
}

/// What the engine tells Madeira while a game runs. Any thread.
protocol EngineSessionHost: AnyObject {
    /// One line for Madeira's log, without a tag: Madeira writes "[engine <id>] " in front.
    func engineLog(_ line: String)
    /// The words on the starting screen ("Translating the game...").
    func engineStatus(_ words: String)
    /// The game's first picture is on screen: the starting screen goes away.
    func engineFirstFrame()
    /// The game ended. `problem` is shown to the player as it is, so plain words; nil for a normal end.
    func engineEnded(exitCode: Int32?, problem: String?)
}

/// An engine beside the Wine ones. One game at a time. Madeira calls every method on the main thread.
protocol OutsideGameEngine: AnyObject {
    var info: GameEngineInfo { get }
    /// Why this engine cannot start this game, in plain words for the player, or nil. Must be quick and
    /// start nothing: the Engine picker and Play both ask.
    func blocked(_ request: EngineStartRequest) -> String?
    /// Start the game and return at once. Everything after goes through `host`. A start that cannot
    /// even begin calls host.engineEnded(exitCode: nil, problem: "...").
    func start(_ request: EngineStartRequest, host: EngineSessionHost)
    /// The player chose Quit: ask the game to close. Madeira waits for engineEnded.
    func requestStop()
    /// 20 s after requestStop with no engineEnded: stop now, whatever it takes short of ending the app.
    /// Return false if the engine cannot, and Madeira ends the app as it does for the Wine engines.
    func forceStop() -> Bool

    // Input, in Windows terms, the same values Wine iOS is given (SessionInput.swift).
    /// A Windows virtual-key code going down or up.
    func key(_ vk: Int32, down: Bool)
    /// A pointer event in game pixels (0...width-1, 0...height-1); `flags` and `data` as winios_pointer takes them.
    func pointer(x: Int32, y: Int32, flags: UInt32, data: UInt32)
    /// Typed text, one Unicode scalar at a time.
    func text(_ scalar: UInt32)
    /// One controller's state (XInput layout), or connected == false when it leaves. Slots 0...3.
    func pad(slot: Int, state: EnginePadState)
}

/// A controller as XInput shows it.
struct EnginePadState: Equatable {
    var connected = false
    var buttons: UInt16 = 0          // XINPUT_GAMEPAD_* bits
    var leftTrigger: UInt8 = 0, rightTrigger: UInt8 = 0
    var lx: Int16 = 0, ly: Int16 = 0, rx: Int16 = 0, ry: Int16 = 0
}

/// The engines that registered themselves, and the rules for choosing one.
enum GameEngines {
    /// The ids Madeira's own engines and the picker use.
    static let reserved: Set<String> = ["auto", "ios", "linux"]
    private static let lock = NSLock()
    nonisolated(unsafe) private static var engines: [OutsideGameEngine] = []
    /// Test hook and the off line: tests set it; the app reads env.MADEIRA_ENGINE_SWITCH once.
    nonisolated(unsafe) static var switchOn: Bool = GameEnginesSwitch.read()

    /// Adds an engine. Returns false, and adds nothing, for an id that is reserved, malformed or taken.
    @discardableResult static func register(_ engine: OutsideGameEngine) -> Bool {
        let id = engine.info.id
        let wellFormed = !id.isEmpty && id.count <= 24 && id.allSatisfy { ($0.isLowercase && $0.isASCII && $0.isLetter) || ($0.isASCII && $0.isNumber) || $0 == "-" }
        lock.lock(); defer { lock.unlock() }
        guard wellFormed, !reserved.contains(id), !engines.contains(where: { $0.info.id == id }) else { return false }
        engines.append(engine)
        return true
    }
    /// Tests only.
    static func removeAll() { lock.lock(); engines.removeAll(); lock.unlock() }

    /// The registered engines in the order they registered; none with the switch off.
    static var all: [OutsideGameEngine] {
        guard switchOn else { return [] }
        lock.lock(); defer { lock.unlock() }
        return engines
    }
    static var any: Bool { !all.isEmpty }
    static func engine(_ id: String?) -> OutsideGameEngine? {
        guard let id else { return nil }
        return all.first { $0.info.id == id }
    }
    /// The name of a registered engine, or nil (the caller names Wine iOS and Wine Linux itself).
    static func name(_ id: String) -> String? { engine(id)?.info.name }

    /// Whether this build has the Wine iOS engine. A build made without the JIT engines (compile flag
    /// MADEIRA_NO_WINE_IOS, for a store that allows no JIT) has only the registered engines.
    static var wineIOSInThisBuild: Bool {
        #if MADEIRA_NO_WINE_IOS
        return false
        #else
        return true
        #endif
    }
    /// The engine Automatic uses when it is not one of the Wine ones: none while Wine iOS is in the build
    /// (a registered engine is then the player's own pick only), the first registered engine otherwise.
    static var automatic: OutsideGameEngine? { wineIOSInThisBuild ? nil : all.first }

    /// Splits Launch arguments on spaces, keeping "double quoted" parts together (quotes removed).
    static func split(arguments: String) -> [String] {
        var out: [String] = [], current = "", quoted = false, had = false
        for ch in arguments {
            if ch == "\"" { quoted.toggle(); had = true }
            else if ch == " " && !quoted { if had || !current.isEmpty { out.append(current) }; current = ""; had = false }
            else { current.append(ch) }
        }
        if had || !current.isEmpty { out.append(current) }
        return out
    }
}

extension LibraryEntry {
    /// The registered engine this game starts on, or nil (it starts on Wine iOS or Wine Linux, as before).
    /// A stored choice for an engine this build does not have is kept and ignored, like Wine Linux's.
    var outsideEngine: OutsideGameEngine? {
        guard desktop != true, bigPicture != true else { return nil }
        if engineBy != "madeira", let picked = GameEngines.engine(engine) { return picked }
        // A build without Wine iOS: every game runs on Automatic's engine, whatever an older build stored.
        return GameEngines.automatic
    }
    /// The picker's value for this game: "auto", "ios", "linux" or a registered engine's id. A stored id
    /// that no engine in this build answers to shows as Automatic.
    var shownEngineChoice: String {
        guard let picked = pickedEngine else { return "auto" }
        if picked == "ios" || picked == "linux" { return picked }
        return GameEngines.engine(picked) != nil ? picked : "auto"
    }
    /// The key an engine names this game's own folder by.
    var engineKey: String {
        if let steamAppID { return "steam-\(steamAppID)" }
        if let epicAppName { return "epic-" + epicAppName }
        if let eaOfferID { return "ea-" + eaOfferID }
        return wineLinuxCustomKey
    }
    var engineStore: String? {
        if steamAppID != nil { return "steam" }
        if epicAppName != nil { return "epic" }
        if gogProductID != nil { return "gog" }
        if itchGameID != nil { return "itch" }
        if eaOfferID != nil { return "ea" }
        if amazonProductID != nil { return "amazon" }
        return nil
    }
    /// What Madeira itself knows stops a registered engine from starting this game, before the engine is asked.
    func outsideEngineBlockedByMadeira(_ info: GameEngineInfo) -> String? {
        if isBatch { return L("This entry starts a batch file, which only Wine iOS runs.") }
        if !info.bits.contains(bits) {
            return bits == 32 ? L("This is a 32-bit game, and this engine runs 64-bit games only.")
                              : L("This is a 64-bit game, and this engine runs 32-bit games only.")
        }
        return nil
    }
    /// "Jitless, picked by the player." for the log line "Engine in this run: ...", or nil when the game
    /// runs on a Wine engine (engineWords in ObeliskLinux.swift then writes the line, unchanged).
    var outsideEngineWords: String? {
        guard let engine = outsideEngine else { return nil }
        return engine.info.name + ", " + (pickedEngine == engine.info.id ? "picked by the player" : "chosen by Automatic") + "."
    }
}

// MARK: engine-switch session

#if canImport(UIKit)
enum GameEnginesSwitch {
    static func read() -> Bool { MadeiraConfig.flag("MADEIRA_ENGINE_SWITCH", fallback: true) }
}

/// Where a registered engine puts its picture: Madeira's game view, the same one Wine iOS draws in.
/// An engine that draws with Metal uses `metalLayer`; one that brings its own view (a web view) adds
/// it to `view` and removes it when the game ends. Size and rotation are Madeira's: the view is resized
/// to the screen and the engine's picture is `width` x `height` game pixels inside it.
protocol EngineDisplayUser: AnyObject {
    func attach(view: UIView, metalLayer: CAMetalLayer)
    func detach()
}

/// One game on a registered engine: builds the request, wires input, and tells the library what happens.
final class OutsideEngineSession: ObservableObject, EngineSessionHost {
    static let shared = OutsideEngineSession()
    @Published private(set) var running = false
    /// The starting screen's words.
    @Published private(set) var status = ""
    /// LibraryModel.poll reads it to drop the starting screen.
    private(set) var firstFrame = false
    private(set) var engine: OutsideGameEngine?
    private var stopAsked: Date?

    /// The request Madeira would hand this engine for this game.
    static func request(for entry: LibraryEntry, engine: OutsideGameEngine) -> EngineStartRequest {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let driveC = documents.appendingPathComponent("wine/drive_c", isDirectory: true)
        let program = driveC.appendingPathComponent(entry.launchRelativePath)
        let size = ResolutionChoices.effective(entry.resolution).split(separator: "x").compactMap { Int($0) }
        var config = MadeiraConfig.all()
        for (key, value) in MadeiraConfig.parse((entry.gameConfigText ?? "") + "\n" + GameProfile(windowsPath: entry.windowsPath).text) { config[key] = value }
        let key = entry.engineKey
        return EngineStartRequest(
            key: key, title: entry.title, store: entry.engineStore, steamAppID: entry.steamAppID,
            program: program, workingFolder: program.deletingLastPathComponent(), windowsPath: entry.windowsPath,
            arguments: GameEngines.split(arguments: entry.arguments), config: config,
            width: size.count == 2 ? size[0] : 1280, height: size.count == 2 ? size[1] : 720, bits: entry.bits,
            driveC: driveC,
            home: documents.appendingPathComponent("engines/\(engine.info.id)/\(key)", isDirectory: true))
    }
    /// Why this engine cannot start this game (Madeira's own reasons first, then the engine's), or nil.
    static func blocked(_ entry: LibraryEntry, engine: OutsideGameEngine) -> String? {
        entry.outsideEngineBlockedByMadeira(engine.info) ?? engine.blocked(request(for: entry, engine: engine))
    }

    /// Starts the game. Main thread. A problem is returned for the caller to show; nil means it began.
    @MainActor func start(_ entry: LibraryEntry, on engine: OutsideGameEngine) -> String? {
        guard !running else { return L("Another game is still running.") }
        if let why = Self.blocked(entry, engine: engine) { return why }
        let request = Self.request(for: entry, engine: engine)
        guard FileManager.default.fileExists(atPath: request.program.path) else {
            return L("The game's program is not where the library has it. Refresh the library and try again.")
        }
        try? FileManager.default.createDirectory(at: request.home, withIntermediateDirectories: true)
        self.engine = engine
        running = true; firstFrame = false; stopAsked = nil
        status = L("Starting your game…")
        LogStore.shared.log("[engine-switch] rev=1 play \(entry.title) engine=\(engine.info.id) jit=\(engine.info.needsJIT ? 1 : 0) "
                            + "bits=\(request.bits) size=\(request.width)x\(request.height) store=\(request.store ?? "-"); off: env.MADEIRA_ENGINE_SWITCH = 0")
        LibraryModel.shared.begin(entry)
        SessionInput.install(
            key: { [weak engine] vk, down in DispatchQueue.main.async { engine?.key(vk, down: down != 0) } },
            pointer: { [weak engine] x, y, flags, data in DispatchQueue.main.async { engine?.pointer(x: x, y: y, flags: flags, data: data) } },
            text: { [weak engine] scalar, _, _ in DispatchQueue.main.async { engine?.text(scalar) } },
            cancel: nil)
        GamepadInput.shared.beginPadSession()
        GamepadInput.shared.setLinuxOutput { [weak engine] slot, state in
            let pad = EnginePadState(connected: (state?.connected ?? 0) != 0, buttons: UInt16(truncatingIfNeeded: state?.buttons ?? 0),
                                     leftTrigger: UInt8(truncatingIfNeeded: state?.left_trigger ?? 0), rightTrigger: UInt8(truncatingIfNeeded: state?.right_trigger ?? 0),
                                     lx: Int16(truncatingIfNeeded: state?.lx ?? 0), ly: Int16(truncatingIfNeeded: state?.ly ?? 0),
                                     rx: Int16(truncatingIfNeeded: state?.rx ?? 0), ry: Int16(truncatingIfNeeded: state?.ry ?? 0))
            DispatchQueue.main.async { engine?.pad(slot: Int(slot), state: pad) }
        }
        UIApplication.shared.isIdleTimerDisabled = true
        (engine as? EngineDisplayUser)?.attach(view: MetalHostView.shared, metalLayer: MetalHostView.shared.metalLayer)
        engine.start(request, host: self)
        return nil
    }

    /// The player chose Quit.
    func requestStop() {
        guard running, let engine else { return }
        stopAsked = Date()
        engine.requestStop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.running, self.stopAsked != nil else { return }
            if engine.forceStop() {
                LogStore.shared.log("[engine-switch] the game did not end 20 s after the stop request: the engine stopped it")
                self.engineEnded(exitCode: nil, problem: nil)
            } else {
                LogStore.shared.log("[engine-switch] the game did not end 20 s after the stop request: exiting Madeira")
                exit(0)
            }
        }
    }

    // EngineSessionHost, any thread.
    func engineLog(_ line: String) {
        let id = engine?.info.id ?? "?"
        LogStore.shared.log("[engine \(id)] " + line)
    }
    func engineStatus(_ words: String) {
        DispatchQueue.main.async {
            guard self.running else { return }
            self.status = words
            if LibraryModel.shared.launching { LibraryModel.shared.sessionMessage = words }
        }
    }
    func engineFirstFrame() {
        DispatchQueue.main.async { if self.running { self.firstFrame = true } }
    }
    func engineEnded(exitCode: Int32?, problem: String?) {
        DispatchQueue.main.async {
            guard self.running else { return }
            let id = self.engine?.info.id ?? "?"
            LogStore.shared.log("[engine-switch] ended engine=\(id) exit=\(exitCode.map(String.init) ?? "-") shown=\(self.firstFrame ? 1 : 0)"
                                + (problem.map { " problem=" + $0 } ?? ""))
            (self.engine as? EngineDisplayUser)?.detach()
            SessionInput.install(key: nil, pointer: nil, text: nil, cancel: nil)
            GamepadInput.shared.setLinuxOutput(nil)
            UIApplication.shared.isIdleTimerDisabled = false
            let started = self.firstFrame
            self.running = false; self.engine = nil; self.stopAsked = nil
            if !started, let problem { LibraryModel.shared.launchFailed(problem) }
            else {
                LibraryModel.shared.finishOutsideEngineSession()
                if let problem { LibraryModel.shared.error = problem }
            }
        }
    }
}
#endif
