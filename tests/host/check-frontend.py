#!/usr/bin/env python3
"""Library front end: launch profiles, controller navigation and the session
exit report.

1. Swift: compiles the production LibraryEntry and LibraryController
   (app/Madeira/Library.swift) and the display layout (app/Madeira/
   GuestDisplay.swift) with small stubs and checks the launch environment a
   profile exports (executable, arguments, virtual monitor size for every
   entry, both x87 precision choices, fastsync's switches only when
   Settings chose Fastsync, nothing else for the engine), the
   30 FPS fallback without DXMT's 30 FPS cap, panel refresh intent with the
   default floor, idle and maximum-refresh options, profile validation, decoding of
   library files that carry unknown or fork-written keys (display mode,
   control opacity and size), the layout and touch-mapping math of every
   Aspect & scaling mode, the pad-to-command mapping, (ml1163) a game in
   the Wine desktop or direct, .bat/.cmd targets through cmd, the working
   folder (MADEIRA_WORKDIR, exported when it differs from the folder of what
   starts; the same variable as a Steam game's "The game"), the services batch,
   the command line the details page shows, and which of them a Steam game
   takes, and (ml1172) the Resolution choices and default built from an iPad's
   and a phone's screen and the one-time reset of 1408x648 entries.
2. C: compiles the session exit hook from app/Madeira/WineProcessBridge.m and
   checks that only an NTSTATUS error of the launched program is recorded and
   that a reset clears it.
3. Source checks: ntdll reports only the launched (initial) process's exit
   status, with no image names; the maximum display-rate hold is opt-in and
   the 30 FPS cap is detected; the app wires the library into ContentView and
   GamepadInput; game details offer Resolution (ml1172: this device's
   choices, grouped, plus a saved size none of them has, and the screen shape
   for MetalFX 1.5× while a game uses it) for every entry, Aspect & scaling
   and control opacity/size, and the Desktop's page every setting a game's
   has (only program-specific sections left out); the in-game menu offers
   Aspect & scaling, opacity, size and the Touch pointer mode; a session
   saves those choices to the game; the starting screen's controls are one row
   of glyph-only buttons with VoiceOver labels; and Settings ends with Credits
   and no longer carries the drive_c note.

Run from anywhere; needs `swift` and `cc` on PATH.
"""
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
lib = (root / 'app/Madeira/Library.swift').read_text()
display = (root / 'app/Madeira/GuestDisplay.swift').read_text()
bridge = (root / 'app/Madeira/WineProcessBridge.m').read_text()
server = (root / 'build/ntdll-unix/server_ios.c').read_text()
content = (root / 'app/Madeira/ContentView.swift').read_text()
gamepad = (root / 'app/Madeira/GamepadInput.swift').read_text()
fps = (root / 'app/Madeira/FPSOverlay.swift').read_text()
settings_pages = (root / 'app/Madeira/SettingsPages.swift').read_text()
pad_assist = (root / 'app/Madeira/PadAssist.swift').read_text()
shim = (root / 'app/Madeira/IOSDisplayShim.m').read_text()
failures = []


def check(cond, what):
    print(('PASS: ' if cond else 'FAIL: ') + what)
    if not cond:
        failures.append(what)


def block(text, header):
    p = text.index(header)
    a = text.index('{', p)
    n, b = 1, a + 1
    while n:
        n += (text[b] == '{') - (text[b] == '}')
        b += 1
    return text[p:b]


swift = r'''
import Foundation
func L(_ text: String) -> String { text }   // Library.swift's lookup; English here
#if canImport(CoreGraphics)
import CoreGraphics   // CGRect.width and friends: Foundation alone no longer re-exports them on macOS (Swift 6.4)
#endif
#if os(Windows)
import ucrt
// Windows hosts: the C runtime has _putenv_s, not POSIX setenv/unsetenv.
@discardableResult func setenv(_ name: String, _ value: String, _ overwrite: Int32) -> Int32 {
    if overwrite == 0, getenv(name) != nil { return 0 }
    return _putenv_s(name, value) == 0 ? 0 : -1
}
@discardableResult func unsetenv(_ name: String) -> Int32 { _putenv_s(name, "") == 0 ? 0 : -1 }
#endif
#if canImport(Combine)
import Combine
#else
// Linux hosts: just enough of Combine for LibraryController.
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> { var wrappedValue: Value; init(wrappedValue: Value) { self.wrappedValue = wrappedValue } }
final class AnyCancellable { init() {} }
final class PassthroughSubject<Output, Failure: Error> {
    private var receivers: [(Output) -> Void] = []
    func send(_ value: Output) { receivers.forEach { $0(value) } }
    func sink(receiveValue: @escaping (Output) -> Void) -> AnyCancellable { receivers.append(receiveValue); return AnyCancellable() }
}
#endif
enum MadeiraConfig {
    static var values: [String: String] = [:]   // stands in for madeira.cfg
    static var flags: [String: Bool] = [:]
    static func flag(_ name: String, fallback: Bool = true) -> Bool { flags[name] ?? fallback }
    static func get(_ key: String) -> String? { values[key] }
    static func bool(_ key: String, default dflt: Bool = false) -> Bool { values[key].map { ["1", "on", "true", "yes"].contains($0) } ?? dflt }
    @discardableResult static func set(_ key: String, _ value: String?) -> Bool { values[key] = value; return true }
    static var game: String?   // stands in for the file MADEIRA_CFG_GAME names
    @discardableResult static func applyGame(_ text: String?) throws -> [String: String] { game = text; return [:] }
}
extension MadeiraConfig { static func parse(_ text: String) -> [String: String] { [:] } }
struct GameProfile { let windowsPath: String; var text: String { "" } }
enum TestDefaults {
    static func autoOn(name: String, value: String, exe: String, steamAppID: Int?) -> Bool { false }   // dock-web-helper
    static func applyForGame(exe: String, steamAppID: Int?) {}
    static func logFixesForGame(_ lines: [String: String]) {}
}
enum ObeliskLinuxSession { static let bundledInThisBuild = false; static let bundled = false }
enum GameEngines { static let any = false }   // (engine-switch) no engine registered here
func jit_task_map_range(_ low: UnsafeMutablePointer<UInt64>, _ high: UnsafeMutablePointer<UInt64>) -> Bool { false }
enum LogTrail {
    static var ring = ""
    static func began(_ entry: LibraryEntry, dock: Bool) {}
    static func ending(_ words: String) {}
    static func step(_ words: String) {}
    static func inGameMenu(_ open: Bool) {}
    static func clip(_ text: String, _ length: Int = 48) -> String { String(text.prefix(length)) }
    static func pressed(_ command: String, ownsMenus: Bool, before: String) {}
    static func pressedUnused(_ pressed: UInt32) {}
}
enum GameRecommendations {
''' + block((root / 'app/Madeira/GameRecommendations.swift').read_text(), '    static func isRobloxStudio(') + r'''
}
enum LogLevel { case info, error }
final class LogStore { static let shared = LogStore(); var lines: [String] = []; func log(_ s: String, level: LogLevel = .info) { lines.append(s) } }
// Big Picture's library discovery is outside this launch-profile harness.
// Trap if a case starts using it instead of silently exercising fake storage.
enum MadeiraDock {
    static var drive: URL { fatalError("Big Picture storage is not part of this harness") }
    static func steamLibraries(drive: URL) -> [String] { fatalError("Big Picture discovery is not part of this harness") }
}
enum SteamRuntimeFiles { static let relativeRoot = "Program Files (x86)/Steam" }
enum ExternalDrives { static var steamLibraries: [String] { [] } }
enum AmazonInstall { static func tag(_ id: String) -> String { id } }   // amazon-games-store: its own test is check-amazon-store.py
enum ExternalSteamLibraries {
    static func add(paths: [String], to existing: Data?) throws -> Data {
        fatalError("Big Picture library writes are not part of this harness")
    }
}
var published: (Int32, Int32) = (0, 0)
func winios_display_mode_changed(_ w: Int32, _ h: Int32) { published = (w, h) }
var vsync: Int32 = -1
func madeira_set_vsync_locked(_ mode: Int32) { vsync = mode }
enum ProMotionIntent {
    static var has30Cap = true
    static var has40Cap = true
    static var panelMaxFPS = 120
''' + '\n'.join(block(fps, header) for header in (
    '    static var holdMaximum: Bool {',
    '    static var panelFloor: Bool {',
    '    static func maxHz(for mode: Int32) -> Int {',
    '    static func supportedMode(_ mode: Int) -> Int32 {',
)) + r'''
}
struct TouchControl: Codable, Equatable { var nx = 0.5 }
enum ControlAction: Codable, Equatable, Hashable { case none }   // LibraryEntry.controllerBinds
enum GamepadInput { static let keyboardMouseAvailable = true }   // LibraryEntry's per-game DirectInput choice
struct GestureZone: Codable, Identifiable, Equatable { var id = UUID() }   // LibraryEntry.zones (GestureZones.swift)
enum ScreenEffects { static func atLaunch(_ gameLines: [String: String]) {} }   // screen-fx: its own test is check-screen-effects.py
enum VideoFrames { static var running = 0; static func atLaunch(_ gameLines: [String: String]) {} }   // video-frames: its own test is check-video-frames.py
enum LosslessScaling {   // lossless-scaling: its own test is check-lossless-scaling.py
    struct Control { var enabled = false, generated = 1, flow = 1.0, performance = true }
    static func atLaunch(_ gameLines: [String: String], linux: Bool) {}
    static var running = false
    static func ended() {}
    static func kept(_ frames: Int?) -> Int? { frames }
}
enum GraphicsPresets { static func atLaunch(entry: LibraryEntry) {} }   // graphics-presets: its own test is check-graphics-presets.py
enum GodotStart { static func arguments(_ own: String, folder: URL, program: String, line: (String) -> String?) -> String? { nil } }   // godot-vulkan-off: its own test is check-godot-vulkan-off.py
enum LibraryError: LocalizedError { case message(String) }
func env(_ name: String) -> String? { getenv(name).map { String(cString: $0) } }
'''
swift += block(lib, 'enum LaunchArgumentText {') + '\n'
swift += block(pad_assist, 'struct PadAssistSettings: Codable, Equatable, Sendable') + '\n'
swift += block(lib, 'struct LibraryEntry: Codable, Identifiable') + '\n'
swift += block(lib, 'enum SyncEngine: String, CaseIterable, Identifiable') + '\n'
swift += '\n'.join(l for l in display.splitlines() if not l.startswith('import ')) + '\n'
# (pad-follow) LibraryController asks this switch before it repeats a held direction.
swift += block((root / 'app/Madeira/PadHighlight.swift').read_text(), 'enum PadFollow {') + '\n'
swift += block(lib, 'final class LibraryController: ObservableObject, @unchecked Sendable') + '\n'
swift += r'''
setvbuf(stdout, nil, _IONBF, 0)
var failed = 0
func expect(_ cond: Bool, _ what: String) { print((cond ? "PASS: " : "FAIL: ") + what); if !cond { failed += 1 } }

// Display intent: the default keeps a 60 Hz floor; maximum refresh is opt-in.
expect(ProMotionIntent.maxHz(for: 1) == 60 && ProMotionIntent.maxHz(for: 3) == 60,
       "30 and 60 FPS caps keep the default 60 Hz panel floor")
MadeiraConfig.flags["MADEIRA_PANEL_IDLE"] = true
expect(ProMotionIntent.maxHz(for: 1) == 0 && ProMotionIntent.maxHz(for: 3) == 0,
       "panel idle opt-in releases the display link under 30 and 60 FPS caps")
MadeiraConfig.flags["MADEIRA_PROMOTE"] = true
expect(ProMotionIntent.maxHz(for: 1) == 120 && ProMotionIntent.maxHz(for: 3) == 60,
       "maximum-refresh opt-in holds 120 Hz for the 60 FPS cap, 60 Hz for the 30 FPS cap")
ProMotionIntent.panelMaxFPS = 60
expect(ProMotionIntent.maxHz(for: 1) == 60 && ProMotionIntent.maxHz(for: 3) == 60,
       "display intent stays within a 60 Hz panel's maximum")
ProMotionIntent.panelMaxFPS = 120
MadeiraConfig.flags = [:]

// Desktop entry: services in a virtual desktop of the chosen size.
var desk = LibraryEntry.desktopEntry
desk.resolution = "1280x720"
expect(desk.launchArguments == "/desktop=shell,1280x720 C:\\windows\\system32\\services.exe", "desktop arguments")
desk.configureLaunch()
expect(env("MADEIRA_EXE") == "explorer.exe" && env("MADEIRA_DESKTOP") == "1", "desktop starts explorer in desktop mode")
expect(env("MADEIRA_SCREEN_W") == "1280" && env("MADEIRA_SCREEN_H") == "720", "desktop size exported")
expect(published == (1280, 720), "desktop size published to the display shim")

// A direct game: its Windows path and arguments; no desktop state left over.
var game = LibraryEntry(title: "Game", relativePath: "Games/Some Game/bin/game.exe", bits: 32)
game.arguments = "-windowed \"-name=a b\""
game.configureLaunch()
expect(env("MADEIRA_EXE") == "C:\\Games\\Some Game\\bin\\game.exe", "direct executable path")
expect(env("MADEIRA_ARGS") == "-windowed \"-name=a b\"", "direct arguments verbatim")
expect(env("MADEIRA_DESKTOP") == "0", "direct mode explicitly disables the desktop")
// Every entry's Resolution becomes the session's virtual monitor.
expect(game.resolution == "1152x800", "ml1172: new entries default to the screen's shape at 720p's pixels (1152x800 on an 11-inch iPad)")
expect(env("MADEIRA_SCREEN_W") == "1152" && env("MADEIRA_SCREEN_H") == "800" && env("MADEIRA_SCREEN_SRC") == "knob",
       "a direct game's resolution is exported as the session default")
game.resolution = "1560x720"; game.configureLaunch()
expect(env("MADEIRA_SCREEN_W") == "1560" && env("MADEIRA_SCREEN_H") == "720" && published == (1560, 720),
       "a screen-shape resolution is exported and published")
expect((try? game.validate()) != nil, "a screen-shape resolution validates")
game.resolution = "1280x720"; game.configureLaunch()

// Foldables: on a device that has shown two screen shapes (a foldable), a new
// entry follows the screen it starts on; a single-screen device stores the size.
do {
    let suite = "madeira-frontend-check-\(UUID().uuidString)"
    ResolutionChoices.store = UserDefaults(suiteName: suite)!
    let pad = ResolutionChoices.screen
    let inner = ResolutionChoices.Screen(points: CGSize(width: 951, height: 669), pixels: CGSize(width: 2670, height: 1878))
    let outer = ResolutionChoices.Screen(points: CGSize(width: 678, height: 466), pixels: CGSize(width: 2034, height: 1398))
    // Launched folded: the outer screen is the only shape seen so far.
    ResolutionChoices.update(outer)
    expect(LibraryEntry(title: "One", relativePath: "a.exe", bits: 64).resolution == "1152x792" && !ResolutionChoices.severalScreens,
           "duo: one screen shape seen: a new entry stores the concrete default, as before")
    // Unfolded: a second shape.
    ResolutionChoices.update(inner)
    var duo = LibraryEntry(title: "Duo", relativePath: "Games/duo.exe", bits: 64)
    expect(ResolutionChoices.severalScreens && duo.resolution == ResolutionChoices.screenToken,
           "duo: a second shape seen: a new entry stores the screen token")
    duo.configureLaunch()
    expect(env("MADEIRA_SCREEN_W") == "1152" && env("MADEIRA_SCREEN_H") == "808" && published == (1152, 808) && (try? duo.validate()) != nil,
           "duo: started on the inner screen it gets the inner screen's default (1152x808)")
    ResolutionChoices.update(outer)
    duo.configureLaunch()
    expect(env("MADEIRA_SCREEN_W") == "1152" && env("MADEIRA_SCREEN_H") == "792",
           "duo: the same entry started on the outer screen gets the outer default (1152x792)")
    duo.resolution = ResolutionChoices.screen720Token; duo.configureLaunch()
    expect(env("MADEIRA_SCREEN_W") == "1152" && env("MADEIRA_SCREEN_H") == "792", "duo: the 720-line token on the outer screen, which has no 720-line size: its default")
    ResolutionChoices.update(inner); duo.configureLaunch()
    expect(env("MADEIRA_SCREEN_W") == "1152" && env("MADEIRA_SCREEN_H") == "808", "duo: and on the inner screen, whose default has 720 lines: 1152x808")
    var desk = LibraryEntry(title: "Desktop", relativePath: "", bits: 64); desk.desktop = true
    expect(desk.launchArguments.hasPrefix("/desktop=shell,1152x808 "), "duo: the Desktop entry's desktop follows the screen too")
    duo.resolution = "1280x720"; duo.configureLaunch()
    expect(env("MADEIRA_SCREEN_W") == "1280" && env("MADEIRA_SCREEN_H") == "720", "duo: a size picked on purpose stays fixed")
    ResolutionChoices.update(pad)
    UserDefaults.standard.removePersistentDomain(forName: suite)
    ResolutionChoices.store = .standard
}
game.configureLaunch()

// A Steam game: Madeira Dock sets what starts, so its profile leaves MADEIRA_EXE alone...
var steamGame = LibraryEntry(title: "Steam game", relativePath: "Program Files (x86)/Steam/steamapps/common/Some Game", bits: 0)
steamGame.steamAppID = 4242
setenv("MADEIRA_EXE", "set-by-dock", 1); setenv("MADEIRA_STEAM_APPID", "1", 1)
steamGame.configureLaunch()
expect(env("MADEIRA_EXE") == "set-by-dock" && env("MADEIRA_STEAM_APPID") == nil, "Madeira Dock (the default): the profile sets nothing that starts")
// ...and "Start with: The game" starts the game's own program, with the game's own Steam identity.
steamGame.steamStart = "game"; steamGame.steamProgram = "bin/game.exe"; steamGame.steamProgramArguments = "-dx11 \"-name=a b\""
steamGame.steamProgramFolder = "data"
expect((try? steamGame.validate()) != nil, "a direct Steam start validates")
steamGame.configureLaunch()
let steamFolder = "C:\\Program Files (x86)\\Steam\\steamapps\\common\\Some Game"
expect(env("MADEIRA_EXE") == steamFolder + "\\bin\\game.exe", "The game: its program")
expect(env("MADEIRA_ARGS") == "-dx11 \"-name=a b\"", "The game: Steam's arguments verbatim")
expect(env("MADEIRA_STEAM_APPID") == "4242" && env("MADEIRA_STEAM_APPPATH") == steamFolder,
       "The game: its own App ID and install folder for the bridge")
expect(env("MADEIRA_WORKDIR") == steamFolder + "\\data", "The game: Steam's working folder")
steamGame.steamProgramFolder = ""; steamGame.configureLaunch()
expect(env("MADEIRA_WORKDIR") == steamFolder, "working folder \"\": the install folder")
steamGame.steamProgramFolder = nil; steamGame.configureLaunch()
expect(env("MADEIRA_WORKDIR") == nil, "no working folder: the program's own (the bridge's default)")
expect(steamGame.windowsPath == steamFolder &&
       steamGame.launchRelativePath == "Program Files (x86)/Steam/steamapps/common/Some Game/bin/game.exe",
       "the entry keeps its install folder; only the launch path names the program")
steamGame.steamProgram = nil; steamGame.configureLaunch()
expect(env("MADEIRA_EXE") == steamFolder, "no program: the folder (ContentView refuses it first)")
game.configureLaunch()
expect(env("MADEIRA_STEAM_APPID") == nil && env("MADEIRA_STEAM_APPPATH") == nil && env("MADEIRA_WORKDIR") == nil,
       "any other launch clears the direct start's identity and folder")

// x87: Automatic (every saved entry) leaves the engine's default, which is reduced
// precision for 32-bit games (FEX WOW64 ml950); only an explicit choice is exported.
expect(!game.reducedX87 && game.fullX87 == nil && game.x87Precision == .automatic, "x87 precision is Automatic for new entries")
setenv("FEX_X87REDUCEDPRECISION", "1", 1)
game.applyEnvironment()
expect(env("FEX_X87REDUCEDPRECISION") == nil, "Automatic x87 exports nothing, clearing a previous game's choice")
expect(env("MADEIRA_CPU_COUNT") == nil && env("DXMT_D9_ANISO_LIMIT") == nil, "no other engine switches are exported")
expect(env("MADEIRA_FASTSYNC") == "auto" && env("MADEIRA_FASTSYNC_SEM") == nil,
       "no sync keys (Fastsync, the default): fastsync exported, semaphore waits left to madeira.cfg")
expect(LogStore.shared.lines.last == "[display-shape] resolution=1280x720 mode=fit", "the profile's display shape is logged")
// Fastsync's per-game switches: exported only when Settings chose Fastsync.
MadeiraConfig.values = ["inproc-sync": "0"]
unsetenv("MADEIRA_FASTSYNC"); unsetenv("MADEIRA_FASTSYNC_SEM"); game.applyEnvironment()
expect(env("MADEIRA_FASTSYNC") == nil && env("MADEIRA_FASTSYNC_SEM") == nil, "Wine standard sync: no fastsync switches")
MadeiraConfig.values = ["inproc-sync": "0", "env.MADEIRA_FASTSYNC": "auto"]
game.applyEnvironment()
expect(env("MADEIRA_FASTSYNC") == "auto" && env("MADEIRA_FASTSYNC_SEM") == nil,
       "Fastsync: fast synchronization on by default (the chosen mode), semaphore waits left to madeira.cfg")
game.fastSync = false; game.semaphoreFastPath = true; game.applyEnvironment()
expect(env("MADEIRA_FASTSYNC") == "0" && env("MADEIRA_FASTSYNC_SEM") == "1", "Fastsync: the game's own switches are exported")
MadeiraConfig.values = ["inproc-sync": "1", "env.MADEIRA_FASTSYNC": "auto"]
unsetenv("MADEIRA_FASTSYNC"); unsetenv("MADEIRA_FASTSYNC_SEM"); game.applyEnvironment()
expect(env("MADEIRA_FASTSYNC") == nil && env("MADEIRA_FASTSYNC_SEM") == nil, "Madsync on: the game's fastsync switches are not exported")
MadeiraConfig.values = [:]; game.fastSync = nil; game.semaphoreFastPath = nil
game.x87Precision = .reduced; game.applyEnvironment()
expect(env("FEX_X87REDUCEDPRECISION") == "1" && game.reducedX87, "reduced x87 exported when chosen")
game.x87Precision = .full; game.applyEnvironment()
expect(env("FEX_X87REDUCEDPRECISION") == "0" && !game.reducedX87 && game.fullX87 == true, "full x87 exported when chosen")
game.x87Precision = .automatic; game.applyEnvironment()
expect(env("FEX_X87REDUCEDPRECISION") == nil && game.fullX87 == nil, "back to Automatic: nothing exported")
// This game's own config lines: handed over at every launch, nil when there are none.
game.config = "fence-chain = 6"; game.applyEnvironment()
expect(MadeiraConfig.game == "fence-chain = 6", "the game's own config is applied at launch")
game.config = nil; game.applyEnvironment()
expect(MadeiraConfig.game == nil, "a game without its own config clears the previous one")
game.screenEffects = "crisp"
expect(game.gameConfigText == "screen-fx = crisp", "screen effects are the game's screen-fx line")
game.screenEffects = nil
game.videoFrames = 3
expect(game.gameConfigText == "video-frames = 3", "Smooth motion is the game's video-frames line")
game.videoFrames = nil
game.metalFXUpscale = 1.5; game.config = "metalfx-upscale = 2"; game.applyEnvironment()
expect(MadeiraConfig.game == "metalfx-upscale = 1.5\nmetalfx-upscale = 2", "MetalFX upscaling comes first, so the game's own line wins")
game.metalFXUpscale = nil; game.config = nil
// FPS limit: 30 needs DXMT's 30 FPS cap; without it a saved 30 runs as 60.
game.fpsMode = 3; game.applyEnvironment()
expect(vsync == 3, "30 FPS applied when DXMT has the cap")
ProMotionIntent.has30Cap = false; game.applyEnvironment()
expect(vsync == 1, "a saved 30 FPS runs as 60 without DXMT's 30 FPS cap")
ProMotionIntent.has30Cap = true
// 40 needs DXMT's 40 FPS cap and a 120 Hz panel; without them a saved 40 runs as 60.
game.fpsMode = 4; game.applyEnvironment()
expect(vsync == 4, "40 FPS applied when it is offered")
expect((try? game.validate()) != nil, "a 40 FPS profile validates")
ProMotionIntent.has40Cap = false; game.applyEnvironment()
expect(vsync == 1, "a saved 40 FPS runs as 60 without the 40 FPS cap")
ProMotionIntent.has40Cap = true; game.fpsMode = 1; game.applyEnvironment()
expect(vsync == 1, "60 FPS applied")
// "XInput and DirectInput": MADEIRA_DINPUT_PAD for that game's launch only; the
// next launch without the choice clears it unless madeira.cfg sets it.
game.controllerMode = "dinput"; game.applyEnvironment()
expect(env("MADEIRA_DINPUT_PAD") == "1", "the DirectInput choice exports MADEIRA_DINPUT_PAD=1")
game.controllerMode = nil; game.applyEnvironment()
expect(env("MADEIRA_DINPUT_PAD") == nil, "a game without the choice does not inherit MADEIRA_DINPUT_PAD")
game.controllerMode = "keys"; game.applyEnvironment()
expect(env("MADEIRA_DINPUT_PAD") == nil, "keyboard-and-mouse mode exports no DirectInput pad")
setenv("MADEIRA_DINPUT_PAD", "1", 1); MadeiraConfig.values["env.MADEIRA_DINPUT_PAD"] = "1"
game.controllerMode = nil; game.applyEnvironment()
expect(env("MADEIRA_DINPUT_PAD") == "1", "madeira.cfg's own MADEIRA_DINPUT_PAD is left alone")
MadeiraConfig.values["env.MADEIRA_DINPUT_PAD"] = nil; unsetenv("MADEIRA_DINPUT_PAD")
// Library files written before the controller choices decode with none.
let older = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Old","relativePath":"a/b.exe","bits":64,"arguments":"","resolution":"944x656","fpsMode":1,"reducedX87":false,"liveLogs":false,"performance":false,"touchControls":false}"#
let decodedOld = try? JSONDecoder().decode(LibraryEntry.self, from: Data(older.utf8))
expect(decodedOld?.x87Precision == .automatic, "a saved reducedX87 = false is Automatic, not full precision (the 32-bit slow path)")
expect(decodedOld != nil && decodedOld?.controllerMode == nil && decodedOld?.controllerBinds == nil && decodedOld?.padMouseVertical == nil
       && decodedOld?.launchMode == nil, "an entry without controller or ml1163 keys decodes")

// Validation.
expect((try? game.validate()) != nil, "a normal profile validates")
var bad = game; bad.arguments = "\"unbalanced"
expect((try? bad.validate()) == nil, "unbalanced quotes refused")
bad = game; bad.arguments = (0..<65).map { "a\($0)" }.joined(separator: " ")
expect((try? bad.validate()) == nil, "more than 64 arguments refused")
bad = game; bad.resolution = "10x10"
expect((try? bad.validate()) == nil, "invalid size refused")
bad = game; bad.fpsMode = 7
expect((try? bad.validate()) == nil, "invalid frame limit refused")

// ml1163: a game's launch options (desktop or direct, .bat/.cmd, working
// folder, services batch).
game.configureLaunch()
expect(env("MADEIRA_WORKDIR") == nil, "a game started directly in its own folder: the bridge's default, nothing exported")
expect(game.launchMode == nil && game.servicesScript == nil, "new entries: no ml1163 options")
var inDesk = game; inDesk.launchMode = "desktop"; inDesk.arguments = "-windowed"
inDesk.configureLaunch()
expect(env("MADEIRA_EXE") == "explorer.exe" && env("MADEIRA_DESKTOP") == "1"
       && env("MADEIRA_ARGS") == "/desktop=shell,1280x720 \"C:\\Games\\Some Game\\bin\\game.exe\" -windowed",
       "desktop mode: explorer with the quoted exe and its arguments (\(env("MADEIRA_ARGS") ?? "nil"))")
inDesk.workingDirectory = "C:\\Games\\Some Game"; inDesk.configureLaunch()
expect(env("MADEIRA_WORKDIR") == "C:\\Games\\Some Game", "a chosen working folder is exported")
// (plutonium-start) Plutonium's bootstrapper starts in the folder above bin, as its launcher starts it; a chosen folder still wins.
var pluto = LibraryEntry(title: "Plutonium", relativePath: "users/me/Plutonium/bin/plutonium-bootstrapper-win32.exe", bits: 32)
pluto.configureLaunch()
expect(env("MADEIRA_WORKDIR") == "C:\\users\\me\\Plutonium", "Plutonium's bootstrapper: the Plutonium folder (\(env("MADEIRA_WORKDIR") ?? "nil"))")
pluto.workingDirectory = "C:\\Other"; pluto.configureLaunch()
expect(env("MADEIRA_WORKDIR") == "C:\\Other", "Plutonium's bootstrapper: a chosen working folder wins")
var plutoLauncher = LibraryEntry(title: "Plutonium", relativePath: "users/me/Plutonium/bin/plutonium-launcher-win32.exe", bits: 32)
plutoLauncher.configureLaunch()
expect(env("MADEIRA_WORKDIR") == nil, "Plutonium's launcher: its own folder, as before")
var bat = LibraryEntry(title: "Run", relativePath: "Games/Tool/run game.bat", bits: 0)
bat.resolution = "1280x720"; bat.arguments = "fast"
expect(bat.isBatch && LibraryEntry(title: "C", relativePath: "a/b.CMD", bits: 0).isBatch && !game.isBatch, ".bat and .cmd are batch files")
bat.configureLaunch()
expect(env("MADEIRA_EXE") == "C:\\windows\\system32\\cmd.exe" && env("MADEIRA_ARGS") == "/c \"C:\\Games\\Tool\\run game.bat\" fast"
       && env("MADEIRA_DESKTOP") == "0" && env("MADEIRA_WORKDIR") == "C:\\Games\\Tool", "direct .bat: cmd.exe /c, in its folder")
bat.launchMode = "desktop"; bat.configureLaunch()
expect(env("MADEIRA_ARGS") == "/desktop=shell,1280x720 cmd /c \"C:\\Games\\Tool\\run game.bat\" fast", "desktop .bat: cmd /c inside the desktop")
var svc = inDesk; svc.startServices = true
let script = svc.servicesScript ?? ""
expect(script.hasPrefix("@echo off\r\n") && script.contains("start \"\" \"C:\\windows\\system32\\services.exe\"\r\n")
       && script.contains("cd /d \"C:\\Games\\Some Game\"\r\n")
       && script.hasSuffix("start \"\" \"C:\\Games\\Some Game\\bin\\game.exe\" -windowed\r\n"), "services batch: services, cd, start the game")
expect(svc.launchArguments == "/desktop=shell,1280x720 cmd /c \"C:\\madeira-games\\\(svc.id.uuidString).bat\"",
       "services: the desktop runs the batch, which carries the arguments")
var roblox = LibraryEntry(title: "Studio", relativePath: "External/RobloxStudioInstaller.exe", bits: 64)
expect(roblox.runsInDesktop && roblox.launchMode == nil && roblox.directLaunchMode == "direct" && !game.desktopByItself
       && game.directLaunchMode == nil, "roblox-studio-desktop: the Wine desktop by itself, other games as before")
roblox.launchMode = roblox.directLaunchMode
expect(!roblox.runsInDesktop, "roblox-studio-desktop: Directly is kept when the player chose it")
do {   // studio-by-hand
    let drive = FileManager.default.temporaryDirectory.appendingPathComponent("studio-by-hand-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: drive.appendingPathComponent("users/mobile/Downloads"), withIntermediateDirectories: true)
    expect(!LibraryEntry.robloxStudioOnDrive(drive), "studio-by-hand: nothing of Roblox on the drive")
    let installer = drive.appendingPathComponent("users/mobile/Downloads/RobloxStudioInstaller (1).exe")
    try! Data().write(to: installer)
    expect(LibraryEntry.robloxStudioOnDrive(drive), "studio-by-hand: the installer in Downloads")
    try! FileManager.default.removeItem(at: installer)
    try! FileManager.default.createDirectory(at: drive.appendingPathComponent("Program Files/Roblox/Versions"), withIntermediateDirectories: true)
    expect(LibraryEntry.robloxStudioOnDrive(drive), "studio-by-hand: Studio installed")
    try? FileManager.default.removeItem(at: drive)
}
var svcBat = bat; svcBat.startServices = true; svcBat.launchMode = nil
expect(svcBat.servicesScript?.hasSuffix("call \"C:\\Games\\Tool\\run game.bat\" fast\r\n") == true
       && svcBat.launchArguments == "/c \"C:\\madeira-games\\\(svcBat.id.uuidString).bat\"", "services + .bat: CALLed from the batch")
// cmd expands '%' in a batch file, and CALL expands its line once more.
var pct = svc; pct.title = "50%~ off"; pct.workingDirectory = "C:\\Games\\100% Juice"; pct.arguments = "-zoom=100%"
let pctScript = pct.servicesScript ?? ""
expect(pctScript.contains("rem Generated by Madeira (ml1163) for 50%%~ off;") && pctScript.contains("cd /d \"C:\\Games\\100%% Juice\"\r\n")
       && pctScript.hasSuffix("start \"\" \"C:\\Games\\Some Game\\bin\\game.exe\" -zoom=100%%\r\n"), "services batch: every '%' doubled")
// The details page's command line: upstream's "<program> <arguments>" for a direct
// start, else what starts the program (explorer.exe, cmd.exe, the services batch).
var direct = game; direct.arguments = "-windowed"
expect(direct.commandPreview == "game.exe -windowed", "command line, direct: the program and its arguments (\(direct.commandPreview))")
expect(inDesk.commandPreview == "explorer.exe /desktop=shell,1280x720 \"C:\\Games\\Some Game\\bin\\game.exe\" -windowed",
       "command line, Wine desktop: explorer's whole command (\(inDesk.commandPreview))")
expect(bat.commandPreview == "explorer.exe /desktop=shell,1280x720 cmd /c \"C:\\Games\\Tool\\run game.bat\" fast"
       && svcBat.commandPreview.hasPrefix("cmd.exe /c \"C:\\madeira-games\\"), "command line: a batch file through cmd")
expect(svc.commandPreview.hasSuffix(".bat\"\n(the batch starts services.exe, then game.exe -windowed)"),
       "command line, services batch: what the batch starts too (\(svc.commandPreview))")
var pctBat = svcBat; pctBat.arguments = "100%"
expect(pctBat.servicesScript?.hasSuffix("call \"C:\\Games\\Tool\\run game.bat\" 100%%%%\r\n") == true, "services + .bat: '%' doubled twice on the CALL line")
var desktopSvc = LibraryEntry.desktopEntry; desktopSvc.startServices = true; desktopSvc.launchMode = "desktop"
expect(desktopSvc.servicesScript == nil && desktopSvc.launchArguments.hasSuffix(" C:\\windows\\system32\\services.exe"),
       "the Desktop entry ignores the game launch options")
desktopSvc.configureLaunch()
expect(env("MADEIRA_WORKDIR") == nil, "the Desktop entry keeps explorer's default directory")
inDesk.workingDirectory = nil; inDesk.configureLaunch()
expect(env("MADEIRA_WORKDIR") == "C:\\Games\\Some Game\\bin", "desktop mode: the program's own folder is exported (explorer's is elsewhere)")
// ml1163's options on Steam games: "The game" takes them; a Madeira Dock start does not.
var steamDesk = steamGame; steamDesk.steamProgram = "bin/game.exe"; steamDesk.steamProgramFolder = nil; steamDesk.launchMode = "desktop"
steamDesk.configureLaunch()
expect(env("MADEIRA_EXE") == "explorer.exe" && env("MADEIRA_DESKTOP") == "1"
       && env("MADEIRA_ARGS") == "/desktop=shell,\(steamDesk.resolution) \"" + steamFolder + "\\bin\\game.exe\" -dx11 \"-name=a b\""
       && env("MADEIRA_WORKDIR") == steamFolder + "\\bin" && env("MADEIRA_STEAM_APPID") == "4242",
       "The game in the Wine desktop: its program, Steam's arguments, its folder, its identity (\(env("MADEIRA_ARGS") ?? "nil"))")
var steamDock = steamGame; steamDock.steamStart = nil; steamDock.launchMode = "desktop"; steamDock.startServices = true
steamDock.workingDirectory = "D:\\nowhere"
expect(!steamDock.usesLaunchOptions && !steamDock.runsInDesktop && steamDock.servicesScript == nil
       && (try? steamDock.validate()) != nil, "a Madeira Dock start ignores the ml1163 launch options")
bad = game; bad.launchMode = "sideways"
expect((try? bad.validate()) == nil, "an unknown launch mode is refused")
bad = game; bad.workingDirectory = "D:\\Games"
expect((try? bad.validate()) == nil, "a working folder off drive C: is refused")
bad = game; bad.workingDirectory = "C:\\madeira-no-such-folder-\(UUID().uuidString)"
expect((try? bad.validate()) == nil, "a missing working folder is refused")

// Library files: unknown keys (fields a newer or older build wrote) are ignored.
let json = """
{"id":"AF046C35-C32A-497B-92BC-0BBD14F8CB62","title":"T","relativePath":"a/b.exe","bits":64,"arguments":"",
 "resolution":"1024x768","fpsMode":3,"reducedX87":true,"fastSync":true,"liveLogs":false,"performance":false,
 "touchControls":true,"someNewerKey":42,"display":"fit","cpuCount":2}
"""
let decoded = try? JSONDecoder().decode(LibraryEntry.self, from: Data(json.utf8))
expect(decoded?.fpsMode == 3 && decoded?.reducedX87 == true && decoded?.touchControls == true,
       "decodes a file with unknown keys (including the fork's cpuCount and fastSync)")
expect(decoded?.displayMode == .fit && decoded?.controlOpacity == nil, "older files: Fit, default controls")
expect(decoded?.launchMode == nil && decoded?.workingDirectory == nil && decoded?.startServices == nil,
       "older files: no ml1163 launch options (a direct start in the program's folder)")
// Written by the fork's app: display mode, control opacity/size (anisotropy is ignored).
let fork = """
{"id":"AF046C35-C32A-497B-92BC-0BBD14F8CB63","title":"T","relativePath":"a/b.exe","bits":32,"arguments":"",
 "resolution":"1560x720","display":"aspect","fpsMode":1,"reducedX87":true,"fastSync":true,"liveLogs":false,
 "performance":false,"touchControls":false,"controlOpacity":0.4,"controlSize":1.5,"anisotropyLimit":4,"extendedModes":false}
"""
let forked = try? JSONDecoder().decode(LibraryEntry.self, from: Data(fork.utf8))
expect(forked?.displayMode == .aspect && forked?.resolution == "1560x720", "display mode and resolution decode")
expect(forked?.controlOpacity == 0.4 && forked?.controlSize == 1.5, "control opacity and size decode")
expect(forked?.controlLayout == nil, "older files: no remembered controller layout")
var picked = forked!; picked.controlLayout = "builtin.xbox"
let pickedBack = (try? JSONEncoder().encode(picked)).flatMap { try? JSONDecoder().decode(LibraryEntry.self, from: $0) }
expect(pickedBack?.controlLayout == "builtin.xbox", "a game remembers its controller layout")
var odd = forked!; odd.display = "sideways"
expect(odd.displayMode == .fit, "an unknown display mode falls back to Fit")
let saved = try? JSONEncoder().encode(forked!)
let again = saved.flatMap { try? JSONDecoder().decode(LibraryEntry.self, from: $0) }
expect(again?.display == "aspect" && again?.controlSize == 1.5, "the profile encodes its display and control choices")

// Layout: the presented rect and the touch mapping for each mode.
let guest = CGSize(width: 1280, height: 720), view = CGRect(x: 0, y: 0, width: 844, height: 390)
func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.5 }
let fit = GameSurfaceLayout.rect(guest: guest, bounds: view, mode: .fit)
expect(near(fit.height, 390) && near(fit.width, 693.3) && near(fit.minX, 75.3), "Fit letterboxes at the guest's shape")
let fill = GameSurfaceLayout.rect(guest: guest, bounds: view, mode: .fill)
expect(near(fill.width, 844) && near(fill.height, 474.75) && fill.minY < 0, "Fill covers the view and crops")
expect(GameSurfaceLayout.rect(guest: guest, bounds: view, mode: .stretch) == view, "Stretch is the view")
let drawn = CGSize(width: 1024, height: 768)
let aspect = GameSurfaceLayout.rect(guest: guest, aspect: drawn, bounds: view, mode: .aspect)
expect(near(aspect.width / aspect.height * 3, 4) && near(aspect.height, 390), "Aspect follows the drawn shape")
expect(GameSurfaceLayout.rect(guest: guest, bounds: view, mode: .aspect) == fit, "Aspect is Fit until a frame is drawn")
let centre = GameSurfaceLayout.map(point: CGPoint(x: 422, y: 195), guest: guest, bounds: view, mode: .fit)
expect(near(centre.x, 640) && near(centre.y, 360), "the centre maps to the guest's centre")
let bar = GameSurfaceLayout.map(point: CGPoint(x: 10, y: 10), guest: guest, bounds: view, mode: .fit)
expect(bar.x == 0 && near(bar.y, 18.5), "a touch in the letterbox clamps to the edge")
let corner = GameSurfaceLayout.map(point: CGPoint(x: 844, y: 390), guest: guest, bounds: view, mode: .stretch)
expect(corner.x == 1279 && corner.y == 719, "mapping clamps to the last guest pixel")
let phone = GuestDisplay.defaultMode(forLandscapeView: CGSize(width: 844, height: 390))
let tablet = GuestDisplay.defaultMode(forLandscapeView: CGSize(width: 1024, height: 768))
expect(phone.w == 1280 && phone.h == 720, "phone default mode is 1280x720")
expect(tablet.w == 1152 && tablet.h == 864, "4:3 default mode is 1152x864 (cheapest 4:3 of at least 0.9 MP)")
expect(DisplayMode.allCases.map { $0.label } == ["Fit", "Fill", "Stretch", "Aspect"], "the four Aspect & scaling choices")

// ml1172: Resolution choices from the device's screen (points: shape; pixels: native).
typealias RC = ResolutionChoices
func screenOf(_ pw: CGFloat, _ ph: CGFloat, _ nw: CGFloat, _ nh: CGFloat) -> RC.Screen {
    RC.Screen(points: CGSize(width: pw, height: ph), pixels: CGSize(width: nw, height: nh))
}
func sizes(_ g: RC.Group) -> [String] { g.choices.map(\.value) }
let ipad = screenOf(1180, 820, 2360, 1640)          // 11-inch iPad
let ipad13 = screenOf(1376, 1032, 2752, 2064)       // 13-inch iPad, 4:3
let phone16 = screenOf(956, 440, 2868, 1320)        // iPhone 16 Pro Max, 19.5:9
let ig = RC.groups(for: ipad)
expect(RC.defaultSize(for: ipad) == (1152, 800), "iPad 11: default 1152x800 (720p's pixels)")
expect(sizes(ig[0]) == ["944x656", "1152x800", "1728x1200", "2360x1640"], "iPad 11: screen-shaped choices, then native")
expect(ig[0].choices.map(\.label) == ["944×656 · light", "1152×800 · default", "1728×1200 · ≈1080p", "2360×1640 · native"],
       "iPad 11: labels name each level")
expect(ig.map(\.title) == ["This screen's shape", "16:9 widescreen · bars above and below", "4:3 classic · bars at the sides"],
       "iPad 11: group titles say how the PC shapes fit")
expect(sizes(ig[1]) == ["960x540", "1280x720", "1600x900", "1920x1080", "2560x1440"] && sizes(ig[2]) == ["640x480", "800x600", "1024x768", "1280x960"],
       "iPad 11: the 16:9 and 4:3 sizes")
expect(!RC.fills(1408, 648, screen: ipad) && RC.fills(1408, 648, screen: phone16), "1408x648 is a phone's shape, not an iPad's")
expect(RC.defaultSize(for: phone16) == (1408, 648) && sizes(RC.groups(for: phone16)[0]) == ["1168x536", "1408x648", "1568x720", "2120x976", "2868x1320"],
       "iPhone 16 Pro Max: its own shape; the default stays 1408x648, its ≈720p; 720 lines for games that need them")
expect(RC.groups(for: phone16)[0].choices[2].label == "1568×720 · 720 lines" && RC.screen720(for: phone16)! == (1568, 720)
       && RC.screen720(for: ipad) == nil && RC.screen720(for: screenOf(667, 375, 1334, 750)) == nil,
       "720 lines only where the default has fewer (a phone), in the screen's shape")
let g13 = RC.groups(for: ipad13)
expect(g13[2].title == "4:3 classic · fills this screen" && RC.defaultSize(for: ipad13).h > 0, "iPad 13: 4:3 fills the screen")
let seG = RC.groups(for: screenOf(667, 375, 1334, 750))
expect(sizes(seG[0]).contains("1280x720") && !sizes(seG[1]).contains("1280x720") && seG[1].title.hasSuffix("fills this screen"),
       "iPhone SE: 1280x720 listed once, in its own shape")
expect(sizes(seG[0]).last == "1334x750" && !sizes(seG[0]).contains("1920x1080"), "iPhone SE: nothing past native")
expect(RC.extra("1408x648", in: ig, note: "saved")?.label == "1408×648 · saved" && RC.extra("944x656", in: ig, note: "saved") == nil
       && RC.extra("junk", in: ig, note: "saved") == nil, "a saved size none of the choices has is listed once")
expect(RC.metalFX(for: ipad, in: ig)?.label == "688×480 · for MetalFX 1.5×" && RC.metalFX(for: ipad13, in: g13) == nil
       && RC.metalFX(for: phone16, in: RC.groups(for: phone16))?.value == "1040x480",
       "MetalFX 1.5×: the screen's shape at 480 lines, not repeated where 4:3 already has 640x480")

// Controller navigation.
let c = LibraryController.shared
var got: [String] = []
let sub = c.commands.sink { got.append($0) }
func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
c.configure(enabled: true, ownsInput: true)
c.sample(buttons: 0x0001, lx: 0, ly: 0); c.sample(buttons: 0, lx: 0, ly: 0)
c.sample(buttons: 0, lx: 30000, ly: 0); c.sample(buttons: 0, lx: 0, ly: 0)
c.sample(buttons: 0x1000, lx: 0, ly: 0); c.sample(buttons: 0, lx: 0, ly: 0)
pump()
expect(got == ["up", "right", "accept"], "library owns input: d-pad, stick and A navigate (\(got))")
expect(c.ownsInput, "library owns input")
got = []
c.configure(enabled: true, ownsInput: false)
c.sample(buttons: 0x0010, lx: 0, ly: 0); c.sample(buttons: 0, lx: 0, ly: 0)
c.sample(buttons: 0x0030, lx: 0, ly: 0); c.sample(buttons: 0, lx: 0, ly: 0)
pump()
expect(got == ["menu"], "in a session only Back+Start opens the menu (\(got))")
expect(!c.ownsInput, "the game owns input in a session")
got = []
c.configure(enabled: false, ownsInput: true)
c.sample(buttons: 0x1000, lx: 0, ly: 0); pump()
expect(got.isEmpty && !c.ownsInput, "developer interface: no navigation")
_ = sub
exit(failed == 0 ? 0 : 1)
'''

c_src = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
'''
start = bridge.index('static uint64_t g_launch_exit')
c_src += 'void wine_launched_process_did_exit(int status);\nvoid wine_exit_status_reset(void);\nint wine_crash_exit_status(uint32_t *status);\n'
c_src += '#include <unistd.h>\n'
c_src += bridge[start:bridge.index('/* roblox-browser-signin: Roblox')]
c_src += bridge[bridge.index('int wine_steam_run_request('):bridge.index('static char *g_prefix_path = NULL;')]
c_src += r'''
static int failed;
static void expect(int cond, const char *what) { printf("%s: %s\n", cond ? "PASS" : "FAIL", what); if (!cond) failed++; }
int main(void) {
    uint32_t status = 0;
    wine_exit_status_reset();
    expect(!wine_crash_exit_status(&status), "nothing recorded at the start of a session");
    wine_launched_process_did_exit(0);
    expect(!wine_crash_exit_status(&status), "clean exit: no report");
    wine_launched_process_did_exit(0x40010004);
    expect(!wine_crash_exit_status(&status), "an informational status is not an error");
    wine_launched_process_did_exit((int)0xC0000005);
    expect(wine_crash_exit_status(&status) && status == 0xC0000005u, "the launched program's error status is recorded");
    expect(wine_crash_exit_status(NULL), "a NULL status pointer is allowed");
    wine_exit_status_reset();
    expect(!wine_crash_exit_status(&status), "reset clears the status");
    return failed ? 1 : 0;
}
'''

with tempfile.TemporaryDirectory() as tmp:
    sp = Path(tmp) / 'frontend.swift'
    sp.write_text(swift)
    # Compile, then run: the `swift file.swift` immediate mode cannot link the
    # harness on Windows hosts.
    sexe = Path(tmp) / 'frontend'
    r = subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(sp), '-o', str(sexe)], capture_output=True, text=True)
    if not r.returncode:
        r = subprocess.run([str(sexe)], capture_output=True, text=True)
    sys.stdout.write(r.stdout)
    if r.returncode:
        sys.stdout.write(r.stderr[-4000:])
        failures.append('swift harness')
    cp = Path(tmp) / 'exit.c'
    cp.write_text(c_src)
    exe = Path(tmp) / 'exit'
    r = subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-Wno-unused-function', '-Wno-unused-variable', '-D_DEFAULT_SOURCE', '-o', str(exe), str(cp)],
                       capture_output=True, text=True)
    if r.returncode:
        sys.stdout.write(r.stderr[-4000:])
        failures.append('C harness build')
    else:
        r = subprocess.run([str(exe)], capture_output=True, text=True)
        sys.stdout.write(r.stdout)
        if r.returncode:
            failures.append('C harness')

wrapper = block(server, 'void process_exit_wrapper( int status )')
initial = wrapper[wrapper.index('    else\n    {'):]
check('wine_launched_process_did_exit( status );' in initial and wrapper.count('wine_launched_process_did_exit( status );') == 1,
      'ntdll reports only the initial (app-launched) process exit, from the no-slot branch')
check('__attribute__((weak))' in initial and 'ImagePathName' not in wrapper and 'wine_process_did_' not in server,
      'the hook is weak and gets no image name')
check('madeira_exit_is_helper' not in bridge and '.exe"' not in bridge[bridge.index('static uint64_t g_launch_exit'):bridge.index('static int g_handed_to_steam')],
      'no program-name list in the exit report')
check('MadeiraConfig.flag("MADEIRA_PROMOTE", fallback: false)' in fps,
      'holding the display at its maximum rate is opt-in (MADEIRA_PROMOTE)')
check('__attribute__((weak)) void madeira_set_display_max_fps' in shim and 'ProMotionIntent.has30Cap' in fps
      and 'ProMotionIntent.has30Cap || mode == 3' in lib, 'the 30 FPS cap is offered only with DXMT support')
check('__attribute__((weak)) int madeira_dxmt_has_40_cap(void) {\n    return 0;' in shim
      and 'madeira_dxmt_has_40_cap() != 0 && panelMaxFPS >= 120' in fps
      and 'ProMotionIntent.has40Cap || mode == 4' in lib, 'the 40 FPS cap is offered only with DXMT support and a 120 Hz panel')
check('didReceiveMemoryWarningNotification' in fps and 'private var memoryPill' in fps
      and fps.count('memoryPill\n                    thermalPill') == 2,
      'the overlay warns that iOS may end Madeira: a LOW MEM pill from 384 MB of headroom or after an iOS memory warning')
# (memory-plus-notice) Play goes through playFromLibrary, which starts the game or holds it for the notice.
check('LibraryView(play: { playFromLibrary($0) }' in content
      and 'memoryPlusHeld = entry } else { launchLibraryEntry(entry) }' in content, 'ContentView shows the library when it is the chosen interface')
check('runWineFullSequence(profile: entry)' in content and 'profile.applyEnvironment()' in content,
      'library launches use the shared launch path with the profile applied')
check('Button("Use New Interface")' in content, 'the developer interface can switch back to the library')
loop = bridge.index('for (NSString *raw in [text componentsSeparatedByCharactersInSet:')
snap = bridge.find('game_set[i] = getenv(per_launch[i]) != NULL;')
bat_add = lib[lib.index('if ["bat", "cmd"].contains(url.pathExtension.lowercased())'):]
bat_add = bat_add[:bat_add.index('let h = try FileHandle(forReadingFrom: url)')]
check('launchMode' not in bat_add, 'an added .bat/.cmd starts directly by default, like every entry (upstream has no other mode)')
check(0 <= snap < loop and 'getenv(per_launch[i])' not in bridge[loop:bridge.index('setenv(k.UTF8String, v.UTF8String, 1);', loop)],
      "ml1184: the per-launch keys a game set are noted before madeira.cfg's env lines run, so a later cfg line still wins")
# ml1184: every switch a game's page exports is one of those keys, and is cleared when the session ends.
per_launch = set(re.findall(r'"([A-Z0-9_]+)"', block(bridge, 'static const char *const per_launch[] =')))
exported = set(re.findall(r'setenv\("([A-Z0-9_]+)"', block(lib, 'func applyEnvironment()')))
ended = bridge[bridge.index('g_wine_running = 0;\n        /* ml1184'):]
ended = set(re.findall(r'unsetenv\("([A-Z0-9_]+)"\)', ended[:ended.index('stopping wineserver')]))
check(exported and exported <= per_launch and per_launch <= ended,
      "ml1184: the per-launch list holds every key applyEnvironment exports, and the session's end unsets them "
      "(missing: %s)" % sorted((exported - per_launch) | (per_launch - ended)))
check('LibraryController.shared' in gamepad and 'library.ownsInput' in gamepad,
      'player 1 pad drives the library and is neutral while the library owns input')

# The options restored from the fork's app.
detail = block(lib, 'struct LibraryDetail: View')
hud = block(lib, 'struct LibraryHUD: View')
model = block(lib, 'final class LibraryModel: ObservableObject')
check('Picker("Resolution", selection: $entry.resolution)' in detail and 'Desktop size' not in lib,
      'game details: one Resolution picker for every entry (not only the Desktop)')
check('ResolutionChoices.groups()' in detail and 'Section(group.title)' in detail and 'ResolutionChoices.extra(entry.resolution' in detail
      and 'presetResolutions' not in lib and 'MADEIRA_SCREEN_SHAPE_RESOLUTION' not in lib,
      'ml1172: game details list this device\'s Resolution choices, grouped')
check('ResolutionChoices.metalFX(in: groups)' in detail and 'entry.metalFXUpscale == 1.5 || entry.resolution == shape.value' in detail
      and 'entry.resolution != metalFX?.value' in detail,
      'game details: the MetalFX 1.5× screen shape while MetalFX 1.5× is chosen (or saved), not also as "saved"')
reset = block(model, 'private func resetPhoneResolution(')
check('resetPhoneResolution()' in block(model, 'private init()') and 'ResolutionChoices.fills(1408, 648)' in reset
      and 'madeira.ml1172.resolution-reset' in reset and 'guard persist(next, wait: true) else { return }' in reset,
      'ml1172: 1408x648 entries are reset once on a screen of another shape')
check('ResolutionChoices.groups()' in block(content, 'private var resolutionPicker') and 'DesktopResolution' not in content,
      'ml1172: the developer Resolution menu shows the same choices')
check('Picker("Aspect & scaling"' in detail and 'entry.display = $0' in detail, 'game details: Aspect & scaling')
# The Desktop's details page carries every setting a game's page does. What the Desktop
# entry leaves out names or starts one particular program: its title and cover, how it
# starts, its launch arguments, a Home Screen link, its executable. A block gated off
# for the Desktop must be one of those and hold no other control.
# The details pages are separate views now: the Library details page and the Display and Launch pages hold what the Desktop leaves out.
form_body = '\n'.join(block(detail, h) for h in ('private var displayPage: some View', 'private var launchPage: some View', 'private var libraryPage: some View'))
desktop_out = ('Section("Library details")', 'Picker("Start"', 'TextField("Launch arguments"',
               'Text("Home Screen")', 'Section("Executable")')
desktop_controls = {'Picker("Start"', 'Toggle("Start Windows services first"', 'Toggle("Also delete'}   # the last: Uninstall's two switches, inside the Executable block
hidden = []
for gate in re.finditer(r'\bif\b[^{\n]*(?:entry\.desktop != true|entry\.usesLaunchOptions)[^{\n]*\{', form_body):
    depth, end = 1, gate.end()
    while depth:
        depth += (form_body[end] == '{') - (form_body[end] == '}')
        end += 1
    gated = form_body[gate.end():end]
    controls = set(re.findall(r'\b(?:Toggle|Picker|Slider|FPSChoice|ControllerModeChoice)\("?[^",)]*"?', gated))
    controls = {c if c.endswith('"') or '"' not in c else c.rstrip('"') for c in controls}
    if not any(marker in gated for marker in desktop_out) or {c for c in controls if not any(c.startswith(a) for a in desktop_controls)}:
        hidden.append(gated.strip().splitlines()[0][:80])
check(not hidden and 'Picker("MetalFX upscaling"' in form_body,
      'Desktop details: every setting a game has, only program-specific sections left out (gated: %s)' % hidden)
check('LabeledContent("Control opacity")' in detail and 'LabeledContent("Control size")' in detail,
      'game details: control opacity and size sliders')
check('Picker("Aspect & scaling", selection: $model.displayMode)' in hud and 'MADEIRA_SESSION_TOOLS' in hud,
      'in-game menu: Aspect & scaling (MADEIRA_SESSION_TOOLS)')
check('LabeledContent("Opacity")' in hud and 'LabeledContent("Size")' in hud, 'in-game menu: control opacity and size')
check('Text("Touch").tag("touch")' in lib and 'input.touchMode = value == "touch"' in lib,
      'pointer settings: Absolute, Relative and Touch')
save = block(model, 'func saveCurrentProfile()')
check('entry.display = displayMode.rawValue' in save and 'entry.controlOpacity = opacity' in save
      and 'entry.controlSize = controls.sizeScale' in save, 'a session saves display mode, opacity and size to the game')
begin = block(model, 'func begin(_ entry: LibraryEntry')
check('displayMode = entry.displayMode' in begin and 'controls.sizeScale =' in begin and 'opacity =' in begin,
      "a session starts with the game's display mode, opacity and size")
check('GuestDisplay.configureSessionDefault(' in block(lib, 'func configureLaunch('),
      'every launch sets the virtual monitor from the Resolution')
# ml1163: a game's launch options in its details page.
check('Picker("Start"' in detail and 'entry.launchMode = $0 == "desktop"' in detail and 'entry.workingDirectory = ' in detail
      and 'Toggle("Start Windows services first"' in detail,
      'game details: start mode, working folder and services')
check('Text(entry.commandPreview)' in detail and 'lastPathComponent] + (entry.arguments' not in detail,
      'game details: the command line shows what the next start runs, launch mode included')
check('programExtensions: Set<String> = ["exe", "bat", "cmd"]' in model
      and 'LibraryModel.programExtensions.contains(' in block(lib, 'struct ExecutableBrowser: View'),
      'the executable picker and the launch check accept .bat and .cmd')
check('GameSurfaceLayout.rect(' in content and 'GameSurfaceLayout.map(' in content and 'effectiveDisplayMode()' in content
      and '* 1024 / r.width' not in content, 'the game view lays out and maps touches through GameSurfaceLayout')
check('if touchPointerMode { HardwareInput.shared.setTouchCursor(false); touchModeBegan(touches); return }' in content,
      'the game view handles the Touch pointer mode')
check('TouchControlsModel.diameter(control)' in content and 'library.opacity' in content,
      "touch controls follow the session's size and opacity")
# The Opacity slider: on iOS 26 a button's own .opacity inside the GlassEffectContainer
# left the glass as it was, so the opacity goes on the container (and the pre-26 group).
overlay = block(content, 'private func controls(_ screen: CGSize, session: Bool)')
check('let opacity = session && !m.editing ? library.opacity : 1' in overlay and '.opacity(opacity)' in overlay
      and 'TouchControlButton(control: c, screen: screen)\n        }' in overlay,
      'the Opacity slider fades the whole GlassEffectContainer, not each button inside it')
# Button style: Glass or Solid (TouchControlStyle), in the in-game menu and Settings › Appearance.
button = block(content, 'struct TouchControlButton: View')
check('@AppStorage(TouchControlStyle.key) private var style = "glass"' in button
      and button.count('solid: solid') == 8 and 'if g.solid {' in content
      and 'Picker("Button style", selection: $controlStyle)' in lib
      and 'Picker("Touch control buttons", selection: $controlStyle)' in (root / 'app/Madeira/SettingsPages.swift').read_text(),
      'Button style: every control face takes Solid; chosen in the in-game menu and Settings › Appearance')

# Owner requests: the starting screen's glyph row, Settings credits last, no drive_c note.
check(lib.count('NewLookSheetButton(id: "ln-log", title: model.launchLogs ? L("Hide Live Log") : L("Show Live Log"),') == 2
      and lib.count('symbol: "text.alignleft") { model.toggleLaunchLogs() }') == 2,
      'starting screen: the live-log control is a sheet button (NewLookSheetButton) in the start card and in the failure card')
credits = block(settings_pages, 'struct SettingsCreditsSection: View')
check(re.search(r'case \.credits:\n[^\n]*\n\s*SettingsCreditsSection\(\)\s*}\s*}', settings_pages) is not None
      and settings_pages.count('SettingsCreditsSection()') == 1 and 'header: { Text("Credits") }' in credits,
      'Settings: Credits is the last section')
for who in ('name: "Will Faust", handle: "willfaust"', 'name: "Nick", handle: "125hz"',
            'name: "Jfishin", handle: "Jfishin"', 'name: "Jesse", handle: "JesseLovelace"',
            'name: "Dan Perks", handle: "danperks"',
            'name: "bahacan16", handle: "bahacan16"',
            'name: "spitefulowl", handle: "spitefulowl"',
            'name: "meshoklv", handle: "meshoklv"',
            'name: "TheHadesc", handle: "TheHadesc"'):
    check('MadeiraCredit(' + who in credits, 'Settings credits: ' + who)
# (credits-page-2) The first five, in this order; BCD has no link because its GitHub account is gone.
top = [('Will Faust', 'willfaust'), ('Nick', '125hz'), ('camhawk', 'camhoc'), ('BCD', ''), ('BOR1NG', 'aaf2tbz')]
full_credits = (root / 'CREDITS.md').read_text()
check(re.findall(r'MadeiraCredit\(name: "([^"]+)",(?: handle: "([^"]+)",)? role: "', credits)[:5] == top,
      'Settings credits: Will Faust, Nick, camhawk, BCD, BOR1NG come first')
check(re.findall(r'^- \*\*([^*]+)\*\*(?: \(\[@([^]]+)\])?', full_credits, re.M)[:5] == top,
      'CREDITS.md: the same first five')
check('https://github.com/\\(handle)' in block(lib, 'struct MadeiraCredit: View'),
      'a credit links the GitHub account')
check('complete application folders' not in lib and 'Section("Library")' not in settings_pages,
      'Settings: the drive_c note is removed')

print('check-frontend:', 'FAIL' if failures else 'PASS')
sys.exit(1 if failures else 0)
