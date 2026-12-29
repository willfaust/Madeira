import Foundation
// GameController supports background handler queues but lacks Sendable annotations.
@preconcurrency import GameController
import UIKit
import SwiftUI

/// ml1930: physical and touch controller snapshots share the same serial publisher.
/// Slot/profile/timer state belongs exclusively to `queue`. The app lifecycle
/// and observer registration belong to the main actor. Guest readers use the
/// C snapshot lock; no Swift objects cross into Wine.
final class GamepadInput: @unchecked Sendable {
    static let shared = GamepadInput()
    @MainActor static let enabled: Bool = {
        let value = MadeiraConfig.get("env.MADEIRA_XINPUT")
            ?? ProcessInfo.processInfo.environment["MADEIRA_XINPUT"]
        return value != "0"
    }()

    @MainActor static let touchEnabled: Bool = {
        let value = MadeiraConfig.get("env.MADEIRA_TOUCH_XINPUT")
            ?? ProcessInfo.processInfo.environment["MADEIRA_TOUCH_XINPUT"]
        return enabled && value != "0"
    }()

    @MainActor func configureTouch(controls: Set<UUID>, acceptingInput: Bool = true) {
        let allowed = Self.touchEnabled ? controls : []
        queue.async { [self] in
            let wasConnected = touchState.connected, wasAccepting = touchState.acceptingInput
            touchState.configure(allowed, acceptingInput: acceptingInput)
            if wasConnected != touchState.connected || wasAccepting != touchState.acceptingInput {
                LogStore.shared.log("[touch-xinput] connected=\(touchState.connected ? 1 : 0) accepting=\(acceptingInput ? 1 : 0) controls=\(allowed.count)")
            }
            updateTimer()   // touch play with gyro aim or turbo needs the poll (PadAssist)
            sample()
        }
    }

    /// Publish player 1 before the game looks (MADEIRA_PAD_EARLY_SLOT; default ON for a paired pad, see below).
    ///
    /// Some input layers enumerate XInput once at startup and only rescan on a
    /// device-arrival broadcast, which this port does not deliver. Touch slot 0
    /// connects only once the landscape overlay shows its controller mappings,
    /// and a paired controller may not have reported an extended profile yet,
    /// so such a game never sees a pad. When the session will have a controller
    /// source (touch controller mappings shown, or a controller paired), slot 0
    /// is connected at rest from the start; live input takes it over. The
    /// reservation lasts until the process exits (one Wine session per run),
    /// so player 1 then shows as connected for the whole session even while no
    /// controller is in use. That is why it is opt-in: without the switch,
    /// slot 0 connects only when a real source appears, as before.
    ///
    /// early-pad-default (Nov 19): with the switch UNSET, a controller that is
    /// already paired when the game starts reserves slot 0 too (touch alone
    /// still needs the switch). A paired pad is about to be used, so "player 1
    /// connected from the start" is the truth, and games that scan once
    /// (Sonic Generations: "first state query index=0: not connected", the pad
    /// connected ~20 s later) then see it. env.MADEIRA_PAD_EARLY_SLOT = 0 turns
    /// it off; = 1 keeps the old opt-in (touch or paired). Skipped when player 1
    /// left XInput for a HID pad this session (hid/dualsense/generic, pad-auto).
    @MainActor func reserveSessionSlot(touchControls: Bool) {
        guard Self.enabled else { return }
        let setting = MadeiraConfig.gameValue("env.MADEIRA_PAD_EARLY_SLOT")
            ?? MadeiraConfig.get("env.MADEIRA_PAD_EARLY_SLOT")
            ?? ProcessInfo.processInfo.environment["MADEIRA_PAD_EARLY_SLOT"]
        if setting == "0" { return }
        let optedIn = setting == "1"
        // sdl-pad-xinput: an SDL game looks for pads at start; touch controls count as one from then on.
        // pad-xinput-hid: Unity's older input looks once, at start, too.
        let sdlTouch = Self.sessionIsSDLOnXInput || Self.sessionIsXInputHID
        let touch = (optedIn || sdlTouch) && touchControls && Self.touchEnabled
        let paired = GCController.controllers().contains { $0.extendedGamepad != nil }
        guard touch || paired else { return }
        let why = optedIn ? "switch" : paired ? "paired-default" : "sdl-touch"
        queue.async { [self] in
            // A HID session took player 1 off XInput: a reserved XInput slot would be a second pad.
            if !optedIn, hidActive, !hidKeepsXInput {
                LogStore.shared.log("[xinput] ml1990 slot=0 not reserved: player 1 is a HID pad this session")
                return
            }
            // Keyboard-and-mouse mode keeps the pad off XInput; a reserved slot would show a pad at rest.
            if !optedIn, keyboardMouse != nil {
                LogStore.shared.log("[xinput] ml1990 slot=0 not reserved: controller is in keyboard-and-mouse mode")
                return
            }
            touchState.reserved = true; sample()
            LogStore.shared.log("[xinput] ml1990 slot=0 reserved for the session touch=\(touch ? 1 : 0) paired=\(paired ? 1 : 0) why=\(why) (env.MADEIRA_PAD_EARLY_SLOT = 0 turns this off)")
        }
    }

    /// ml2100: how player 1 reaches Windows, `env.MADEIRA_PAD_MODE` from
    /// madeira.cfg, else the process environment. Unset or "xinput": the XInput
    /// path above, unchanged (the default). "hid": player 1 becomes a HID game
    /// controller served by the wineserver (build/wineserver/hidpad_ios.c) -- a
    /// DualSense when the pad is a PlayStation one, a generic HID gamepad
    /// otherwise -- and leaves XInput. "dualsense" / "generic" force that
    /// identity. "xinput-hid" (pad-xinput-hid): player 1 stays an XInput pad and
    /// Windows also lists the HID device an XInput pad has there, for games that
    /// look for it first. Read once, at session start (beginPadSession): the device
    /// exists before the game enumerates, so a change applies at the next start.
    /// The game's own lines come first (MadeiraConfig.gameValue), so a game's
    /// config or its recommended settings choose its mode.
    static let padModeKey = "env.MADEIRA_PAD_MODE"
    static func configuredPadMode() -> (value: String, source: String) {
        if let v = MadeiraConfig.gameValue(padModeKey) { return (v.lowercased(), "game") }
        if let v = MadeiraConfig.get(padModeKey), !v.isEmpty { return (v.lowercased(), "cfg") }
        if let v = ProcessInfo.processInfo.environment["MADEIRA_PAD_MODE"], !v.isEmpty { return (v.lowercased(), "env") }
        // Nothing chosen: automatic (padAuto), unless env.MADEIRA_PAD_AUTO = 0 keeps XInput.
        return (padAutoEnabled() ? "auto" : "xinput", "default")
    }

    /// pad-auto: env.MADEIRA_PAD_AUTO = 0 (the game's own line, madeira.cfg or the process
    /// environment) turns the automatic Controller API off: nothing chosen is then XInput, as before.
    static func padAutoEnabled() -> Bool {
        for v in [MadeiraConfig.gameValue("env.MADEIRA_PAD_AUTO"), MadeiraConfig.get("env.MADEIRA_PAD_AUTO"),
                  ProcessInfo.processInfo.environment["MADEIRA_PAD_AUTO"]] {
            if let v, !v.isEmpty { return !["0", "off", "false", "no"].contains(v.lowercased()) }
        }
        return true
    }

    /// sdl-pad-xinput: env.MADEIRA_PAD_AUTO_SDL_HID = 1 (the game's own line, madeira.cfg or the process
    /// environment) gives a game with SDL2.dll / SDL3.dll the generic HID gamepad again, as before.
    static func padAutoSDLHID() -> Bool {
        (MadeiraConfig.gameValue("env.MADEIRA_PAD_AUTO_SDL_HID")
            ?? MadeiraConfig.get("env.MADEIRA_PAD_AUTO_SDL_HID")
            ?? ProcessInfo.processInfo.environment["MADEIRA_PAD_AUTO_SDL_HID"]) == "1"
    }

    /// sdl-pad-xinput: this session's automatic choice was XInput for an SDL game; reserveSessionSlot then
    /// also reserves slot 0 for touch controls, so SDL's first scan finds the pad. Main actor only.
    @MainActor private static var sessionIsSDLOnXInput = false
    /// pad-xinput-hid: this session's XInput pad also has its HID device ("xinput-hid"). Main actor only.
    @MainActor private static var sessionIsXInputHID = false

    /// pad-auto: the install folder of the game this session starts (a library entry's folder, never
    /// a folder that holds several games); set by ContentView before beginPadSession, nil when none.
    static var sessionGameFolder: URL?

    /// pad-auto: the folder of a library entry's launch, the way [exe-window-auto] finds it.
    static func gameFolder(relativePath: String, startsDirectly: Bool, drive: URL) -> URL? {
        let parts = relativePath.split(separator: "/").map(String.init)
        let rel = (!startsDirectly && (parts.last?.lowercased().hasSuffix(".exe") ?? false))
            ? parts.dropLast().joined(separator: "/") : relativePath
        let top = (rel.split(separator: "/").last.map(String.init) ?? "").lowercased()
        if rel.isEmpty || ["common", "steamapps", "steam", "program files", "program files (x86)", "games", "windows", "system32", "syswow64"].contains(top) { return nil }
        return drive.appendingPathComponent(rel, isDirectory: true)
    }

    /// pad-auto: whether a game folder wants player 1 as a generic HID gamepad, and why (for the log).
    /// A leading "!" means XInput, with the reason after it; nil: nothing found, XInput.
    /// Godot 4 gets the generic HID gamepad: a .pck next to the program, or the pack appended to an .exe,
    /// whose pack format version is 2 or more (Godot 3: 1). It wins over every other file.
    /// SDL2.dll / SDL3.dll (case-insensitive, up to three folders down) means XInput: SDL's GameController
    /// API only takes a pad it has a mapping for. It has one for every XInput pad and none for the generic
    /// HID gamepad (1209:4D47), so such a game saw no controller (Stardew Valley, build 216). The whole folder
    /// is read before deciding, so the order the files are listed in doesn't matter. `sdlHID` (padAutoSDLHID)
    /// is the old choice: generic HID, except next to FNA.dll or MonoGame.Framework.dll.
    static func autoPadReason(folder: URL, sdlHID: Bool = false) -> String? {
        let fm = FileManager.default
        var godot: String?
        var sdl: String?
        var seen = 0
        var denied: String?
        func scan(_ dir: URL, _ depth: Int) {
            guard godot == nil, depth <= 3, seen < 4000,
                  let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
            for name in names {
                seen += 1
                if seen > 4000 { return }
                let lower = name.lowercased()
                if lower == "fna.dll" || lower == "monogame.framework.dll" { denied = name }
                let url = dir.appendingPathComponent(name)
                if lower == "sdl2.dll" || lower == "sdl3.dll" { sdl = "\(name) in the game folder"; continue }
                if depth == 0, lower.hasSuffix(".pck"), godotPackVersion(url, appended: false).map({ $0 >= 2 }) == true {
                    godot = "Godot 4 game (\(name))"; return
                }
                if depth == 0, lower.hasSuffix(".exe"), godotPackVersion(url, appended: true).map({ $0 >= 2 }) == true {
                    godot = "Godot 4 game (\(name) with its pack inside)"; return
                }
                var isDir: ObjCBool = false
                if depth < 3, fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { scan(url, depth + 1) }
                if godot != nil { return }
            }
        }
        scan(folder, 0)
        if let godot { return godot }
        guard let sdl else { return nil }
        if let denied { return "!\(sdl) with \(denied): FNA/MonoGame games keep XInput" }
        return sdlHID ? sdl : "!\(sdl): SDL has a mapping for an XInput pad and none for the generic one (env.MADEIRA_PAD_AUTO_SDL_HID = 1 goes back)"
    }

    /// The Godot pack format version of a .pck file, or of the pack appended to an executable (its last
    /// 12 bytes: the pack size, then "GDPC"); nil when it is not a Godot pack. `field` picks another number of the
    /// pack's head: 8 the engine's major version, 12 its minor version (godot-vulkan-off).
    /// `section` also looks where Godot itself looks first (godot-signed-pack): the program's PE section named "pck".
    /// A signed program has its certificate behind the pack, so its last 12 bytes are not the pack's.
    static func godotPackVersion(_ url: URL, appended: Bool, field: Int = 4, section: Bool = false) -> UInt32? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        func u32(_ d: Data, _ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(d[d.startIndex + at + $1]) << (8 * UInt32($1)) } }
        var start: UInt64 = 0
        /// Godot's OS_Windows::get_embedded_pck_offset: the file offset of the "pck" section.
        func sectionStart() -> UInt64? {
            func bytes(_ at: UInt64, _ n: Int) -> Data? {
                guard (try? h.seek(toOffset: at)) != nil, let d = try? h.read(upToCount: n), d.count == n else { return nil }
                return d
            }
            guard let dos = bytes(0, 64), dos.starts(with: [0x4D, 0x5A]) else { return nil }
            let pe = UInt64(u32(dos, 60))
            guard let head = bytes(pe, 24), u32(head, 0) == 0x4550 else { return nil }
            let count = Int(u32(head, 4) >> 16), table = pe + 24 + UInt64(u32(head, 20) & 0xFFFF)
            guard count > 0, count <= 96, let rows = bytes(table, count * 40) else { return nil }
            for i in 0..<count where rows.dropFirst(i * 40).starts(with: [0x70, 0x63, 0x6B, 0]) {
                return UInt64(u32(rows, i * 40 + 20))
            }
            return nil
        }
        if appended, section, let at = sectionStart(), at > 0 {
            start = at
        } else if appended {
            guard let size = try? h.seekToEnd(), size > 12, (try? h.seek(toOffset: size - 12)) != nil,
                  let tail = try? h.read(upToCount: 12), tail.count == 12, u32(tail, 8) == 0x4350_4447 else { return nil }
            let packSize = (0..<8).reduce(UInt64(0)) { $0 | UInt64(tail[tail.startIndex + $1]) << (8 * UInt64($1)) }
            guard packSize > 0, packSize <= size - 12 else { return nil }
            start = size - 12 - packSize
        }
        guard (try? h.seek(toOffset: start)) != nil, let head = try? h.read(upToCount: 16), head.count >= field + 4,
              u32(head, 0) == 0x4350_4447 else { return nil }
        return u32(head, field)
    }

    /// ml2106: what of a game's controller output reaches the physical pad
    /// (app/Madeira/PadOutput.m): XInputSetState rumble on any XInput pad, and
    /// the virtual DualSense's output reports (rumble, adaptive triggers,
    /// lightbar, player LEDs) on player 1's pad. `env.MADEIRA_PAD_OUTPUT`:
    /// unset or 1 both, 0 none, hid only the DualSense's, xinput only XInput rumble.
    /// The game's own lines come first, as for the pad mode.
    static func configuredPadOutput() -> (xinput: Bool, hid: Bool, value: String) {
        let value = (MadeiraConfig.gameValue("env.MADEIRA_PAD_OUTPUT")
            ?? MadeiraConfig.get("env.MADEIRA_PAD_OUTPUT")
            ?? ProcessInfo.processInfo.environment["MADEIRA_PAD_OUTPUT"]
            ?? "1").lowercased()
        switch value {
        case "0", "off", "none": return (false, false, value)
        case "hid", "dualsense": return (false, true, value)
        case "xinput": return (true, false, value)
        default: return (true, true, value)
        }
    }

    /// ml2100: decide this session's controller path. Called once, before the
    /// wineserver starts (ContentView.runWineFullSequence): the wineserver and
    /// the first Wine process read MADEIRA_HIDPAD to create the device and its
    /// registry entries. In XInput mode it only unsets that and logs.
    /// pad-home-share: iOS keeps a controller's Home and Create/Share buttons for its own gestures (the Games overlay,
    /// screenshots, recordings) and hands them on late. With env.MADEIRA_PAD_SYSTEM_GESTURES = 1 they reach the game at
    /// once while it runs. Off by default: iOS's own gestures are then away until the game ends.
    /// The idea is from BCD (thebcd69/bcd-games); written for Madeira 2026-12-24.
    private static func systemButtons(_ controllers: [GCController], toGame: Bool) {
        for pad in controllers.compactMap(\.extendedGamepad) {
            for button in [pad.buttonHome, pad.buttonOptions].compactMap({ $0 }) {
                button.preferredSystemGestureState = toGame ? .alwaysReceive : .enabled
            }
        }
    }
    @MainActor private var systemButtonsTaken = false
    @MainActor private func takeSystemButtons() {
        guard (MadeiraConfig.gameValue("env.MADEIRA_PAD_SYSTEM_GESTURES") ?? MadeiraConfig.get("env.MADEIRA_PAD_SYSTEM_GESTURES")) == "1"
        else { return }
        if !systemButtonsTaken { LogStore.shared.log("[pad-home-share] Home and Create/Share go to the game while it runs") }
        systemButtonsTaken = true
        Self.systemButtons(GCController.controllers(), toGame: true)
    }
    /// The game has ended (LibraryModel.finish): iOS gets its gestures back.
    @MainActor func endPadSession() {
        guard systemButtonsTaken else { return }
        systemButtonsTaken = false
        Self.systemButtons(GCController.controllers(), toGame: false)
        LogStore.shared.log("[pad-home-share] Home and Create/Share are iOS's again")
    }
    /// A controller that joins while the game runs.
    @MainActor func padJoined() { if systemButtonsTaken { Self.systemButtons(GCController.controllers(), toGame: true) } }

    @MainActor func beginPadSession() {
        takeSystemButtons()
        Self.sessionIsSDLOnXInput = false
        Self.sessionIsXInputHID = false
        if ObeliskLinuxSession.shared.isGameSession {
            queue.async { [self] in hidActive = false; hidKeepsXInput = false }
            beginPadOutput(xinput: false, hid: false, value: "linux")
            return
        }
        var mode = Self.configuredPadMode()
        let output = Self.configuredPadOutput()
        // pad-auto: nothing chosen (or "auto"): a Godot 4 game gets a generic HID gamepad, every other
        // game (SDL ones too since sdl-pad-xinput) XInput. The game's own line, an explicit
        // xinput and env.MADEIRA_PAD_AUTO = 0 never reach here as "auto".
        if mode.value == "auto" {
            let folder = Self.sessionGameFolder
            let reason = folder.flatMap { Self.autoPadReason(folder: $0, sdlHID: Self.padAutoSDLHID()) }
            if let why = reason, !why.hasPrefix("!") {
                LogStore.shared.log("[pad-auto] picked generic HID: \(why) (env.MADEIRA_PAD_MODE = xinput or env.MADEIRA_PAD_AUTO = 0 keeps XInput)")
                mode = ("generic", "auto")
            } else {
                let denyWhy = reason.map { String($0.dropFirst()) }
                Self.sessionIsSDLOnXInput = reason != nil && !Self.padAutoSDLHID()
                LogStore.shared.log("[pad-auto] picked XInput: \(folder == nil ? "no single game folder for this launch" : denyWhy ?? "no SDL2.dll/SDL3.dll and not a Godot 4 game") (env.MADEIRA_PAD_AUTO = 0 turns this off)")
                mode = ("xinput", "auto")
            }
        }
        unsetenv("MADEIRA_HIDPAD"); unsetenv("MADEIRA_HIDPAD_NAME")
        // An earlier session in this app run may have taken player 1 off XInput.
        queue.async { [self] in hidActive = false; hidKeepsXInput = false }
        // pad-xinput-hid: XInput as always, plus the HID device ("IG_" in its path) Windows shows for such a pad.
        if mode.value == "xinput-hid", Self.enabled {
            setenv("MADEIRA_HIDPAD", "xinput-hid", 1)
            Self.sessionIsXInputHID = true
            queue.async { [self] in hidActive = true; hidKeepsXInput = true; sample() }
            LogStore.shared.log("[hid-pad] ml2100 session mode=xinput-hid source=\(mode.source) kind=xinput-hid xinput-slot0=kept (env.MADEIRA_PAD_MODE = xinput: no HID device)")
            beginPadOutput(xinput: output.xinput, hid: false, value: output.value)
            return
        }
        guard ["hid", "dualsense", "generic"].contains(mode.value) else {
            LogStore.shared.log("[hid-pad] ml2100 session mode=xinput source=\(mode.source)")
            beginPadOutput(xinput: output.xinput && Self.enabled, hid: false, value: output.value)
            return
        }
        guard Self.enabled else {
            LogStore.shared.log("[hid-pad] ml2100 session mode=\(mode.value) ignored: MADEIRA_XINPUT=0 turns every controller off")
            beginPadOutput(xinput: false, hid: false, value: output.value)
            return
        }
        // Player 1 is the first paired extended gamepad, as refreshControllers assigns slots.
        let first = GCController.controllers().first { $0.extendedGamepad != nil }
        let sony = first?.extendedGamepad is GCDualSenseGamepad || first?.extendedGamepad is GCDualShockGamepad
        // "hid" is there for the DualSense identity. Any other pad became a generic HID
        // gamepad off XInput, which an XInput game sees only if it also enumerates
        // DirectInput (logs 2026-10-26 23:33/23:36: a GameSir pad, no controller in game
        // in two of three runs). Such a pad stays on XInput; "generic" still forces it.
        if mode.value == "hid", first != nil, !sony, !Self.optIn("MADEIRA_HIDPAD_AUTO_GENERIC") {
            LogStore.shared.log("[hid-pad] ml2100 session mode=hid source=\(mode.source) pad=\(first?.productCategory ?? "none") "
                                + "is not a PlayStation pad: XInput (env.MADEIRA_HIDPAD_AUTO_GENERIC=1 makes it a generic HID gamepad)")
            beginPadOutput(xinput: output.xinput, hid: false, value: output.value)
            return
        }
        let kind: String
        switch mode.value {
        case "dualsense", "generic": kind = mode.value
        // No pad yet: a DualSense, the identity this mode exists for.
        default: kind = first == nil || sony ? "dualsense" : "generic"
        }
        setenv("MADEIRA_HIDPAD", kind, 1)
        if kind == "generic", let name = first?.vendorName { setenv("MADEIRA_HIDPAD_NAME", name, 1) }
        let keepXInput = Self.optIn("MADEIRA_HIDPAD_XINPUT")
        queue.async { [self] in hidActive = true; hidKeepsXInput = keepXInput; sample() }
        LogStore.shared.log("[hid-pad] ml2100 session mode=\(mode.value) source=\(mode.source) kind=\(kind) "
                            + "pad=\(first?.productCategory ?? "none") xinput-slot0=\(keepXInput ? "kept" : "off")")
        // Only the DualSense identity has output reports (the generic pad has none).
        beginPadOutput(xinput: output.xinput, hid: output.hid && kind == "dualsense", value: output.value)
    }

    /// ml2106: arm PadOutput.m for this session. Before the wineserver starts,
    /// so XInputGetCapabilities already reports motors when rumble is on.
    @MainActor private func beginPadOutput(xinput: Bool, hid: Bool, value: String) {
        madeira_pad_output_configure(xinput ? 1 : 0, hid ? 1 : 0)
        LogStore.shared.log("[hidpad-out] ml2106 session env.MADEIRA_PAD_OUTPUT=\(value) "
                            + "xinput-rumble=\(xinput ? 1 : 0) dualsense-output=\(hid ? 1 : 0)")
    }

    /// Documents/madeira.cfg `env.NAME`, else the process environment; only "0" disables.
    static func flag(_ name: String) -> Bool {
        (MadeiraConfig.get("env.\(name)") ?? ProcessInfo.processInfo.environment[name]) != "0"
    }

    /// nintendo-position (Nov 21): XInput by position for Nintendo pads (Switch Pro,
    /// Joy-Con). env.MADEIRA_PAD_NINTENDO_POSITION = 0 keeps Apple's label mapping.
    static let nintendoPositionOn: Bool = flag("MADEIRA_PAD_NINTENDO_POSITION")
    /// Answer per productCategory string, kept on `queue` (sample() is the only caller).
    private static var nintendoByCategory = [String: Bool]()
    /// pad-face-swap (Nov 26): env.MADEIRA_PAD_FACE_SWAP = 1 swaps A/B and X/Y for
    /// EVERY pad (a pad whose A/B come out flipped, e.g. GameSir X5 Lite); = 0 never
    /// swaps (even Switch Pro). Unset or anything else: the automatic rule below.
    private static let faceSwapForce: Bool? = {
        switch MadeiraConfig.get("env.MADEIRA_PAD_FACE_SWAP") ?? ProcessInfo.processInfo.environment["MADEIRA_PAD_FACE_SWAP"] {
        case "1": LogStore.shared.log("[xinput] face-swap forced ON (env.MADEIRA_PAD_FACE_SWAP = 1)"); return true
        case "0": LogStore.shared.log("[xinput] face-swap forced OFF (env.MADEIRA_PAD_FACE_SWAP = 0)"); return false
        default: return nil
        }
    }()
    static func nintendoPosition(_ controller: GCController?) -> Bool {
        if let force = faceSwapForce { return force } // pad-face-swap override wins
        guard nintendoPositionOn, let category = controller?.productCategory else { return false }
        if let known = nintendoByCategory[category] { return known }
        // Switch Pro (and third-party pads in Switch mode) and the Joy-Con pair only:
        // a single Joy-Con is held sideways and is left on Apple's mapping until tested.
        let c = category.lowercased()
        let nintendo = c.contains("switch pro") || c.contains("joy-con (l/r)")
        nintendoByCategory[category] = nintendo
        if nintendo {
            LogStore.shared.log("[xinput] nintendo-position pad=\(category): A/B and X/Y sent by position (env.MADEIRA_PAD_NINTENDO_POSITION = 0 keeps labels)")
        }
        return nintendo
    }
    /// XInput A 0x1000 <-> B 0x2000, X 0x4000 <-> Y 0x8000.
    static func swapFaceButtons(_ b: UInt16) -> UInt16 {
        let rest = b & ~UInt16(0xF000)
        return rest | ((b & 0x1000) << 1) | ((b & 0x2000) >> 1) | ((b & 0x4000) << 1) | ((b & 0x8000) >> 1)
    }

    /// The same sources, for behaviour that is off by default: only "1" enables.
    static func optIn(_ name: String) -> Bool {
        (MadeiraConfig.get("env.\(name)") ?? ProcessInfo.processInfo.environment[name]) == "1"
    }

    /// touch-pad-min-hold: seconds a tap on a touch controller button lasts at least
    /// (env.MADEIRA_TOUCH_PAD_MIN_HOLD_MS; 0 = off). Read per tap, so a game's own line counts.
    static var touchMinimumHold: Double {
        TouchPadAction.minimumHold(MadeiraConfig.gameValue("env.MADEIRA_TOUCH_PAD_MIN_HOLD_MS")
            ?? MadeiraConfig.get("env.MADEIRA_TOUCH_PAD_MIN_HOLD_MS")
            ?? ProcessInfo.processInfo.environment["MADEIRA_TOUCH_PAD_MIN_HOLD_MS"])
    }

    /// `after`: seconds to wait before applying it (a quick tap's release). Every press has its own
    /// owner, so a late release never lets go of a newer press; clearing the holds makes it a no-op.
    @MainActor func touch(owner: UUID, control: UUID, value: GamepadSample?, after: Double = 0) {
        guard Self.touchEnabled else { return }
        // Everything without a wait keeps the queue's plain order: a release never overtakes a press.
        if after > 0 {
            queue.asyncAfter(deadline: .now() + after) { [self] in applyTouch(owner, control, value) }
        } else {
            queue.async { [self] in applyTouch(owner, control, value) }
        }
    }

    /// On `queue`.
    private func applyTouch(_ owner: UUID, _ control: UUID, _ value: GamepadSample?) {
        guard active || value == nil else { return }
        touchState.update(owner: owner, control: control, value: value)
        sample()
    }

    /// Keyboard-and-mouse mode (PadKeyboardMouse): nil keeps XInput. Set on the
    /// main actor by the library for its session; read on `queue`.
    private var keyboardMouse: PadBindings?

    /// Availability of the mode. 0 removes the per-game choice; the physical pad then always feeds XInput.
    static let keyboardMouseAvailable: Bool = flag("MADEIRA_XINPUT") && flag("MADEIRA_PAD_KBM")

    /// ml2170: XInputGetBatteryInformation and XINPUT_CAPS_WIRELESS from each
    /// pad's GCDeviceBattery (win32u op 4). 0: nothing is published and XInput
    /// reports an unknown battery, as before.
    static let batteryEnabled: Bool = flag("MADEIRA_XINPUT_BATTERY")  // 0: XInput keeps reporting an unknown battery (no GCDeviceBattery level, no wireless flag)

    /// ml2170: GameController's battery as XInput reports one. Charging or full
    /// means a cable is in, which Windows shows as a wired pad (wired, full). On
    /// its battery the level is bucketed at 5/20/70 % (SDL's reverse mapping).
    /// No battery object or an unknown state: type unknown at full, so a game
    /// does not warn about a battery level nobody can read.
    static func xinputBattery(level: Float?, state: GCDeviceBattery.State?) -> (type: UInt8, level: UInt8) {
        switch state {
        case .charging?, .full?:
            return (UInt8(WINIOS_BATTERY_TYPE_WIRED), UInt8(WINIOS_BATTERY_LEVEL_FULL))
        case .discharging?:
            let fraction = level.map { $0.isFinite ? max(0, min(1, $0)) : 1 } ?? 1
            let bucket = fraction <= 0.05 ? WINIOS_BATTERY_LEVEL_EMPTY
                : fraction <= 0.20 ? WINIOS_BATTERY_LEVEL_LOW
                : fraction <= 0.70 ? WINIOS_BATTERY_LEVEL_MEDIUM : WINIOS_BATTERY_LEVEL_FULL
            return (UInt8(WINIOS_BATTERY_TYPE_NIMH), UInt8(bucket))
        default:
            return (UInt8(WINIOS_BATTERY_TYPE_UNKNOWN), UInt8(WINIOS_BATTERY_LEVEL_FULL))
        }
    }

    /// Whether keyboard-and-mouse mode is on. Main thread: PadStickMouse ("Right
    /// stick controls mouse") stands down while it is, since this mode moves the
    /// mouse (or drives keys) with the same stick.
    private(set) var keyboardMouseOn = false

    /// Translate player 1's physical pad into keys and mouse (`bindings`) instead
    /// of publishing it to XInput; nil restores XInput. Touch controls keep
    /// feeding XInput either way. Main thread.
    func setKeyboardMouse(_ bindings: PadBindings?) {
        guard Self.keyboardMouseAvailable else { return }
        keyboardMouseOn = bindings != nil
        queue.async { [self] in
            let was = keyboardMouse != nil
            if keyboardMouse != nil && bindings == nil { PadKeyboardMouse.shared.releaseAll("mode off") }
            keyboardMouse = bindings
            if was != (bindings != nil) {
                LogStore.shared.log("[pad-kbm] physical controller as keyboard and mouse: \(bindings != nil ? "on" : "off")")
            }
            sample()
        }
    }

    /// Gyro aim and turbo for player 1 (PadAssist.swift): the session's game's
    /// choices, nil when off. Main thread (LibraryModel), read on `queue`.
    func setPadAssist(_ settings: PadAssistSettings?) {
        let live = MainActor.assumeIsolated { () -> PadAssistSettings? in
            var settings = settings
            if !PadMacroRows.enabled { settings?.macros = [] }   // (pad-macros)
            let live = Self.enabled ? settings.flatMap { $0.isOff ? nil : $0 } : nil
            let gyro = live?.gyro == true
            controllerGyro = gyro && live?.source != .device
            PadAssistSensors.setControllerGyro(controllerGyro)
            PadAssistSensors.shared.setDeviceGyro(gyro && live?.source != .controller)
            return live
        }
        queue.async { [self] in
            if assist != live {
                let gyroText = live.map { $0.gyro ? "\($0.source.rawValue)/\($0.when.rawValue)/\($0.turn.rawValue)/\($0.output.rawValue)" : "off" } ?? "off"
                let turbo = live.map { $0.turbo.joined(separator: "+") } ?? ""
                LogStore.shared.log("[pad-assist] gyro=\(gyroText) sensitivity=\(live?.sensitivity ?? 0) "
                                    + "anti-dead-zone=\(live?.antiDeadzone ?? 0) turbo=\(turbo.isEmpty ? "off" : turbo) rate=\(live?.turboRate ?? 0)")
                if let live, !live.macros.isEmpty {
                    LogStore.shared.log("[pad-macro] step=\(live.macroStep) ms " + PadMacro.live(live).map { "\($0.trigger.rawValue)/\($0.mode.rawValue): \(PadMacro.text($0.steps))" }.joined(separator: "; "))
                }
            }
            assist = live
            macros = live.map(PadMacro.live) ?? []
            macroPlayer.reset()
            turboState.reset()
            updateTimer()
            sample()
        }
    }
    /// Gyro aim reads the controller's gyro: a pad that connects mid-session has its sensors switched on too.
    @MainActor private var controllerGyro = false
    private var assist: PadAssistSettings?
    private var turboState = TurboState()
    /// (pad-macros) The game's macros and where each run is (queue).
    private var macros: [PadMacro] = []
    private var macroPlayer = PadMacroPlayer()

    /// Gyro aim's rotation in the player's view, from the source the game's choices allow (queue).
    private func gyroRates(_ assist: PadAssistSettings) -> (turn: Double, pitch: Double)? {
        if assist.source != .device, let motion = controllers[0]?.motion, motion.hasRotationRate {
            let r = motion.rotationRate
            return GyroAim.controllerRates(x: r.x, y: r.y, z: r.z, turn: assist.turn)
        }
        return assist.source != .controller ? PadAssistSensors.shared.rates(turn: assist.turn) : nil
    }

    /// Player 1's sample through gyro aim and turbo (queue). `mouse`: gyro aim
    /// moves the mouse instead of the right stick.
    private func applyAssist(_ state: inout winios_gamepad, mouse: Bool) {
        guard let assist else { return }
        var pad = AssistPad(buttons: state.buttons, lt: state.left_trigger, rt: state.right_trigger, rx: state.rx, ry: state.ry)
        if mouse && assist.gyro {
            gyroToMouse(assist, held: GyroAim.held(pad, assist.when))
        }
        var stickOnly = assist
        if mouse { stickOnly.gyro = false }
        let rates = stickOnly.gyro ? gyroRates(assist) : nil
        let raw = pad
        applyPadAssist(&pad, settings: stickOnly, rates: rates, turbo: &turboState, now: DispatchTime.now().uptimeNanoseconds)
        if !macros.isEmpty { macroPlayer.apply(macros, raw: raw, to: &pad, now: DispatchTime.now().uptimeNanoseconds / 1_000_000) }
        state.buttons = pad.buttons
        state.left_trigger = pad.lt; state.right_trigger = pad.rt
        state.rx = pad.rx; state.ry = pad.ry
    }

    /// Whether gyro aim moves the mouse for this sample of player 1: chosen, or
    /// automatic while the game sees no controller from the pad.
    private func gyroMouse(physical: Bool, touch: Bool) -> Bool {
        guard let assist, assist.gyro else { return false }
        switch assist.output {
        case .mouse: return true
        case .stick: return false
        case .auto: return keyboardMouse != nil || (!physical && !touch)
        }
    }

    private var gyroMouseCarry = MotionCarry()
    private var gyroMouseAt: UInt64 = 0
    private var gyroMouseMoving = false

    /// Gyro aim as relative mouse motion, by the time since the last sample (queue).
    private func gyroToMouse(_ assist: PadAssistSettings, held: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        let dt = gyroMouseAt == 0 ? 0 : min(Double(now &- gyroMouseAt) / 1e9, 1.0 / 15)
        gyroMouseAt = now
        guard held, HardwareInput.shared.baseFocused, !LibraryController.shared.ownsInput,
              let rates = gyroRates(assist) else {
            gyroMouseCarry.reset(); gyroMouseMoving = false
            return
        }
        let m = GyroAim.mouse(turn: rates.turn, pitch: rates.pitch, dt: dt, settings: assist)
        let d = gyroMouseCarry.add(m.dx, m.dy, gain: 1)
        guard d.dx != 0 || d.dy != 0 else { return }
        if !gyroMouseMoving {
            gyroMouseMoving = true
            DispatchQueue.main.async { HardwareInput.shared.stickMoved() }
        }
        HardwareInput.shared.postRelative(d.dx, d.dy)
    }

    private let queue = DispatchQueue(label: "madeira.gamepad", qos: .userInteractive)
    private var controllers = [GCController?](repeating: nil, count: 4)
    private var profiles = [GCExtendedGamepad?](repeating: nil, count: 4)
    private var timer: DispatchSourceTimer?
    private var active = false
    /// ml2100: player 1 goes to the HID controller (beginPadSession); queue-owned.
    private var hidActive = false
    /// MADEIRA_HIDPAD_XINPUT=1: player 1 stays an XInput pad as well.
    private var hidKeepsXInput = false
    private var hidBattery: (level: UInt8, charging: UInt8) = (UInt8(WINIOS_HIDPAD_BATTERY_UNKNOWN), 0)
    private var hidBatteryCountdown = 0
    /// ml2170: when each XInput slot's battery is read next (uptime ns); 0 = at once.
    private var batteryNextRead = [UInt64](repeating: 0, count: 4)
    private var batteryLogs = 0
    /// ml2172: uptime (ns) at which each slot's controller joined; 0 = empty.
    private var joinedAt = [UInt64](repeating: 0, count: 4)
    /// ml2172: player 1 back to slot 0 after a reconnect GameController reported
    /// as a new controller before the old one left (see refreshControllers).
    static let slot0Reconnect: Bool = flag("MADEIRA_XINPUT_SLOT0_RECONNECT")  // 0: a reconnected player 1 stays in the slot it landed in (slot 0 left empty)
    /// ml2190: every 2 s (and on each refresh) a controller whose extendedGamepad is no
    /// longer the profile its slot reads gets the live one; the old object can keep
    /// reporting buttons with its axes frozen at rest (device log 107: buttons and
    /// triggers reached the game, the sticks never left zero).
    static let profileCheck: Bool = flag("MADEIRA_XINPUT_PROFILE_CHECK")  // 0: a slot keeps the profile its controller had when it joined
    /// ml2200 (pad-active-sync): the poll's own "app is active" flag (`active`) is set at start from
    /// applicationState and then only by the resign/become-active notifications. A start while the app is
    /// still inactive, with the become-active notification already gone, leaves it false for good: every
    /// pad read is then zero, in the menus and in the game, while the pad shows as connected (Matrix,
    /// 0.2.100 and 0.2.101, iPad17,1, iPadOS 27.2: pad connected, no press ever reached Madeira; UNPROVEN
    /// as his cause). Each refresh (connect, disconnect, the 2 s check) now reads applicationState again
    /// and fixes a flag that is wrong, with a log line. env.MADEIRA_XINPUT_ACTIVE_SYNC = 0: as before.
    static let activeSync: Bool = flag("MADEIRA_XINPUT_ACTIVE_SYNC")
    /// ml2190: the first 8 times each slot's sticks leave rest, with GameController's raw values.
    private static var stickDiagLeft = [8, 8, 8, 8]
    private static var stickDiagLive = [false, false, false, false]
    private var touchState = TouchGamepadState()
    /// Player 1's buttons that were down while the library had the pad: the game sees each again after it is let go.
    private var menuHeld: UInt16 = 0
    @MainActor private var observers: [NSObjectProtocol] = []
    @MainActor private var started = false
    @MainActor private var profileTimer: Timer?

    @MainActor func start() {
        guard !started else { return }
        started = true
        LogStore.shared.log("[xinput] ml1920 physical controllers enabled=\(Self.enabled ? 1 : 0)")
        LogStore.shared.log("[touch-xinput] ml1930 enabled=\(Self.touchEnabled ? 1 : 0)")
        guard Self.enabled else { return }
        let center = NotificationCenter.default
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshControllers() }
            })
        }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.setActive(false)
            })
        }
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshControllers() }
            self?.setActive(true)
        })
        refreshControllers()
        setActive(UIApplication.shared.applicationState == .active)
        if Self.profileCheck {
            profileTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshControllers() }
            }
        }
    }

    /// Slot i reads `profile`; its changes sample at once (queue-owned).
    private func attach(_ profile: GCExtendedGamepad, slot i: Int) {
        profiles[i]?.valueChangedHandler = nil
        profiles[i] = profile
        profile.valueChangedHandler = { [weak self] _, _ in
            // Explicit queue hop also serializes callbacks already in flight
            // when a controller is disconnected or the app resigns active.
            self?.queue.async { [weak self] in self?.sample() }
        }
    }

    /// ml2200: see activeSync. The queue owns `active`; the check and the fix both run there.
    @MainActor private func syncActive(_ why: String) {
        guard Self.activeSync else { return }
        let appActive = UIApplication.shared.applicationState == .active
        queue.async { [self] in
            guard active != appActive else { return }
            active = appActive
            madeira_pad_output_set_active(appActive ? 1 : 0)   // rumble and triggers follow, as setActive does
            LogStore.shared.log("[xinput] ml2200 the app is \(appActive ? "active" : "not active") but the pad poll had it \(appActive ? "off" : "on"): synced (\(why); env.MADEIRA_XINPUT_ACTIVE_SYNC = 0 turns this off)")
            if !appActive {
                touchState.clear()
                if keyboardMouse != nil { PadKeyboardMouse.shared.releaseAll("inactive") }
            }
            updateTimer()
            sample()
        }
    }

    @MainActor private func refreshControllers() {
        padJoined()   // (pad-home-share)
        syncActive("refresh")
        // Capture the live profile on main. Re-fetching extendedGamepad on the
        // polling queue yielded stale axes on devices tested in the fork.
        if controllerGyro { PadAssistSensors.setControllerGyro(true) }
        let lightsOn = ControllersTab.playerLightsOn
        let live = GCController.controllers().compactMap { controller -> (GCController, GCExtendedGamepad)? in
            guard let profile = controller.extendedGamepad else { return nil }
            controller.handlerQueue = queue
            return (controller, profile)
        }
        queue.async { [self] in
            let now = DispatchTime.now().uptimeNanoseconds
            var slot0Freed = false
            for i in controllers.indices {
                guard let old = controllers[i], !live.contains(where: { $0.0 === old }) else { continue }
                profiles[i]?.valueChangedHandler = nil
                controllers[i] = nil
                profiles[i] = nil
                joinedAt[i] = 0
                if i == 0 { slot0Freed = true }
                // ml2106: a game's "motors off" for a pad that left is dropped (the
                // slot reads disconnected), so the slot's motors end here.
                winios_gamepad_set_vibration(Int32(i), 0, 0)
                clearBattery(i)
                fputs("[xinput] ml1920 slot=\(i) disconnected\n", stderr)
            }
            for (controller, profile) in live {
                if Self.profileCheck, let i = controllers.firstIndex(where: { $0 === controller }) {
                    if profiles[i] !== profile {
                        attach(profile, slot: i)
                        LogStore.shared.log("[xinput] ml2190 slot=\(i) controller has a new input profile: the slot reads the live one")
                    }
                    continue
                }
                guard !controllers.contains(where: { $0 === controller }),
                      let i = controllers.firstIndex(where: { $0 == nil }) else { continue }
                controllers[i] = controller
                joinedAt[i] = now
                // A pad joining a slot starts still, before sample() publishes it,
                // rather than replaying the level the slot had before.
                winios_gamepad_set_vibration(Int32(i), 0, 0)
                batteryNextRead[i] = 0   // ml2170: the new pad's battery at the next sample
                attach(profile, slot: i)
                fputs("[xinput] ml1920 slot=\(i) connected\n", stderr)
            }
            // ml2172: GameController can report a reconnecting pad as a new
            // controller before the old object leaves. The new one then lands in
            // slot 1 while slot 0 is still taken, slot 0 empties a moment later,
            // and a game that reads only player 1 sees nothing. When slot 0 has
            // just emptied and exactly one controller joined another slot in the
            // last 5 s, that controller becomes player 1 again. A second player's
            // pad that has been there longer keeps its slot.
            if slot0Freed, controllers[0] == nil, Self.slot0Reconnect {
                let recent = (1..<controllers.count).filter {
                    controllers[$0] != nil && joinedAt[$0] != 0 && now - joinedAt[$0] < 5_000_000_000
                }
                if recent.count == 1, let j = recent.first {
                    controllers[0] = controllers[j]; profiles[0] = profiles[j]; joinedAt[0] = joinedAt[j]
                    controllers[j] = nil; profiles[j] = nil; joinedAt[j] = 0
                    winios_gamepad_set_vibration(Int32(j), 0, 0)
                    winios_gamepad_set_vibration(0, 0, 0)
                    publish(Int32(j), nil)
                    clearBattery(j)
                    batteryNextRead[0] = 0
                    LogStore.shared.log("[xinput] ml2172 slot=\(j) moved to slot 0: player 1 reconnected as a new controller")
                }
            }
            // ml2106: the pad in each slot is where that slot's rumble plays
            // (and slot 0's the DualSense output); unchanged slots are no-ops.
            for i in controllers.indices { madeira_pad_output_set_slot(Int32(i), controllers[i]) }
            applyPlayerLights(lightsOn)   // controllers-tab: off unless env.MADEIRA_CONTROLLERS_TAB = 1
            updateTimer()
            sample()
        }
    }

    private func setActive(_ value: Bool) {
        // ml2106: motors stop and adaptive triggers go off while the app is
        // inactive; the game's last state comes back with it.
        madeira_pad_output_set_active(value ? 1 : 0)
        queue.async { [self] in
            active = value
            if !value {
                touchState.clear()
                if keyboardMouse != nil { PadKeyboardMouse.shared.releaseAll("inactive") }
            }
            updateTimer()
            sample()
        }
    }

    private func updateTimer() {
        // Touch play with gyro aim (the device's gyro) or turbo is polled as a pad is.
        // So is gyro aim moving the mouse with no controller at all.
        let mouseGyro = assist.map { $0.gyro && $0.output != .stick } ?? false
        let needed = active && (profiles.contains(where: { $0 != nil }) || (assist != nil && (touchState.connected || mouseGyro)))
        if !needed { timer?.cancel(); timer = nil; return }
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
        source.setEventHandler { [weak self] in self?.sample() }
        timer = source
        source.resume()
    }

    /// ml2180: per-slot diagnostic budget (first 16 rest/input transitions) and last state.
    private static var diagLeft = [16, 16, 16, 16]
    private static var diagLive = [false, false, false, false]
    // XInput leaves dead zones to the game. Preserve the complete signed range.
    static func axis(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        let clamped = max(-1, min(1, value))
        return Int16((clamped * (clamped < 0 ? 32768 : 32767)).rounded())
    }
    static func trigger(_ value: Float) -> UInt8 {
        guard value.isFinite else { return 0 }
        return UInt8((max(0, min(1, value)) * 255).rounded())
    }

    private var linuxOutput: ((Int32, winios_gamepad?) -> Void)?
    @MainActor func setLinuxOutput(_ output: ((Int32, winios_gamepad?) -> Void)?) {
        queue.async { [self] in
            if output == nil, let old = linuxOutput { for i in 0..<4 { old(Int32(i), nil) } }
            linuxOutput = output
            if output != nil { hidActive = false; hidKeepsXInput = false }
            sample()
        }
    }
    private func publish(_ slot: Int32, _ state: UnsafePointer<winios_gamepad>?) {
        if let linuxOutput { linuxOutput(slot, state?.pointee) }
        else { winios_gamepad_set_state(slot, state) }
    }

    private func sample() {
        for i in profiles.indices {
            let pad = profiles[i]
            let touchConnected = i == 0 && touchState.connected
            // Player 1's pad went away mid-press: nothing feeds the driver now, so
            // release the keys and buttons it holds.
            if i == 0, pad == nil, keyboardMouse != nil, PadKeyboardMouse.shared.holding {
                PadKeyboardMouse.shared.releaseAll("controller disconnected")
            }
            let hid = i == 0 && hidActive
            guard pad != nil || touchConnected else {
                // No controller for the game: gyro aim can still move the mouse
                // (with nothing to hold, only "Always" does).
                if i == 0, active, let assist, gyroMouse(physical: false, touch: false) {
                    gyroToMouse(assist, held: GyroAim.heldWithoutPad(assist.when))
                }
                publish(Int32(i), nil)
                clearBattery(i)
                if hid { winios_hidpad_set_state(nil) }
                continue
            }
            var state = winios_gamepad()
            state.connected = 1
            // Gyro aim and turbo apply once to player 1: before the keyboard-and-mouse
            // feed, else after the touch merge; never while the library owns input.
            var assisted = i != 0 || !active
            // ml2100: the pad whose HID-only inputs (touchpad click) this sample
            // carries; nil while the app is inactive or the library owns input.
            var hidLive: GCExtendedGamepad?
            // Keep the connected identity, but release all controls while the
            // app is inactive. A delayed callback cannot republish a held key.
            if active, let pad {
                hidLive = hid ? pad : nil
                let buttons: [(GCControllerButtonInput?, UInt16)] = [
                    (pad.dpad.up, 0x0001), (pad.dpad.down, 0x0002),
                    (pad.dpad.left, 0x0004), (pad.dpad.right, 0x0008),
                    (pad.buttonMenu, 0x0010), (pad.buttonOptions, 0x0020),
                    (pad.leftThumbstickButton, 0x0040), (pad.rightThumbstickButton, 0x0080),
                    (pad.leftShoulder, 0x0100), (pad.rightShoulder, 0x0200),
                    (pad.buttonHome, 0x0400), (pad.buttonA, 0x1000),
                    (pad.buttonB, 0x2000), (pad.buttonX, 0x4000), (pad.buttonY, 0x8000)
                ]
                for (button, mask) in buttons where button?.isPressed == true { state.buttons |= mask }
                // nintendo-position: Apple names a Nintendo pad's face buttons by their
                // label (buttonA = the right "A"), Windows games expect XInput A at the
                // bottom. Swap A/B and X/Y for the game; Madeira's menus keep labels.
                let labelButtons = state.buttons
                if Self.nintendoPosition(pad.controller) { state.buttons = Self.swapFaceButtons(state.buttons) }
                state.left_trigger = Self.trigger(pad.leftTrigger.value)
                state.right_trigger = Self.trigger(pad.rightTrigger.value)
                state.lx = Self.axis(pad.leftThumbstick.xAxis.value)
                state.ly = Self.axis(pad.leftThumbstick.yAxis.value)
                state.rx = Self.axis(pad.rightThumbstick.xAxis.value)
                state.ry = Self.axis(pad.rightThumbstick.yAxis.value)
                if Self.stickDiagLeft[i] > 0 {
                    let moved = abs(Int(state.lx)) > 7849 || abs(Int(state.ly)) > 7849
                        || abs(Int(state.rx)) > 8689 || abs(Int(state.ry)) > 8689
                    if moved != Self.stickDiagLive[i] {
                        Self.stickDiagLive[i] = moved
                        if moved {
                            Self.stickDiagLeft[i] -= 1
                            LogStore.shared.log("[xinput] ml2190 app slot=\(i) sticks: left \(pad.leftThumbstick.xAxis.value),\(pad.leftThumbstick.yAxis.value) right \(pad.rightThumbstick.xAxis.value),\(pad.rightThumbstick.yAxis.value)")
                        }
                    }
                }
                // The library front end navigates with player 1's pad (Library.swift).
                // While it owns input (no session, or its menu is open) the game
                // sees a connected pad at rest.
                if i == 0 {
                    let library = LibraryController.shared
                    library.sample(buttons: labelButtons, lx: state.lx, ly: state.ly, lt: state.left_trigger, rt: state.right_trigger,
                                   name: pad.controller?.vendorName)
                    let libraryOwns = library.ownsInput
                    if libraryOwns { menuHeld = TouchPadRelease.on ? state.buttons : 0 }
                    else { menuHeld &= state.buttons; state.buttons &= ~menuHeld }
                    if libraryOwns {
                        state = winios_gamepad()
                        state.connected = 1
                        hidLive = nil
                        assisted = true
                        if keyboardMouse != nil { PadKeyboardMouse.shared.releaseAll("library menu") }
                    } else if let kbm = keyboardMouse {
                        applyAssist(&state, mouse: gyroMouse(physical: true, touch: touchConnected))
                        assisted = true
                        // Keyboard-and-mouse mode: the pad becomes keys and mouse
                        // motion; XInput sees no physical player 1 (touch may still
                        // connect it below). The HID controller, when on, likewise
                        // stays but gets none of the physical pad's input.
                        PadKeyboardMouse.shared.feed(buttons: state.buttons, lt: state.left_trigger, rt: state.right_trigger,
                                                     lx: state.lx, ly: state.ly, rx: state.rx, ry: state.ry,
                                                     bindings: kbm, focused: HardwareInput.shared.baseFocused)
                        hidLive = nil
                        guard touchConnected else {
                            publish(Int32(i), nil)
                            if hid { winios_hidpad_set_state(nil) }
                            continue
                        }
                        state = winios_gamepad()
                        state.connected = 1
                    }
                }
            }
            if active && touchConnected {
                let physical = GamepadSample(buttons: state.buttons,
                    lt: state.left_trigger, rt: state.right_trigger,
                    lx: state.lx, ly: state.ly, rx: state.rx, ry: state.ry)
                let merged = GamepadSample.merge(physical: physical, touch: touchState.sample)
                state.buttons = merged.buttons
                state.left_trigger = merged.lt; state.right_trigger = merged.rt
                state.lx = merged.lx; state.ly = merged.ly; state.rx = merged.rx; state.ry = merged.ry
            }
            if !assisted && !LibraryController.shared.ownsInput {
                applyAssist(&state, mouse: gyroMouse(physical: pad != nil, touch: touchConnected))
            }
            if hid {
                publishHID(state, live: hidLive, pad: pad)
                // One controller, one API: player 1 is not also an XInput pad,
                // as a DualSense on Windows is not (MADEIRA_HIDPAD_XINPUT=1 keeps both).
                if !hidKeepsXInput {
                    publish(Int32(i), nil)
                    continue
                }
            }
            // ml2180: evidence for "the pad is detected but nothing happens": the
            // first transitions between rest and input per slot, as published to
            // win32u (the driver logs what the program reads, ml2180 there).
            if Self.diagLeft[i] > 0 {
                let live = state.buttons != 0 || state.left_trigger != 0 || state.right_trigger != 0
                    || abs(Int(state.lx)) > 7849 || abs(Int(state.ly)) > 7849
                    || abs(Int(state.rx)) > 8689 || abs(Int(state.ry)) > 8689
                if live != Self.diagLive[i] {
                    Self.diagLive[i] = live
                    Self.diagLeft[i] -= 1
                    let kind = live ? "input" : "rest"
                    let owns = i == 0 ? LibraryController.shared.ownsInput : false
                    LogStore.shared.log("[xinput] ml2180 app slot=\(i) \(kind): buttons=0x\(String(state.buttons, radix: 16)) lt=\(state.left_trigger) rt=\(state.right_trigger) lx=\(state.lx) ly=\(state.ly) rx=\(state.rx) ry=\(state.ry) physical=\(pad != nil) active=\(active) libraryOwns=\(owns) kbm=\(keyboardMouse != nil) hid=\(hid)")
                }
            }
            publishBattery(i, pad: pad)
            publish(Int32(i), &state)
        }
    }

    /// ml2170: slot i's XInput battery, read from GameController at most once a
    /// second (queue). A physical pad reports its GCDeviceBattery; the touch
    /// controller alone has no battery to run down and reads as wired and full.
    private func publishBattery(_ i: Int, pad: GCExtendedGamepad?) {
        guard Self.batteryEnabled else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= batteryNextRead[i] else { return }
        batteryNextRead[i] = now + 1_000_000_000
        var value = winios_gamepad_battery()
        value.valid = 1
        if let pad {
            let battery = pad.controller?.battery
            let mapped = Self.xinputBattery(level: battery?.batteryLevel, state: battery?.batteryState)
            value.type = mapped.type
            value.level = mapped.level
        } else {
            value.type = UInt8(WINIOS_BATTERY_TYPE_WIRED)
            value.level = UInt8(WINIOS_BATTERY_LEVEL_FULL)
        }
        if winios_gamepad_set_battery(Int32(i), &value) != 0 && batteryLogs < 32 {
            batteryLogs += 1
            LogStore.shared.log("[xinput] ml2170 slot=\(i) battery type=\(value.type) level=\(value.level)")
        }
    }

    /// ml2170: the slot has no pad, so its battery is withdrawn (op 4 answers 0).
    private func clearBattery(_ i: Int) {
        guard batteryNextRead[i] != 0 else { return }
        batteryNextRead[i] = 0
        _ = winios_gamepad_set_battery(Int32(i), nil)
    }

    /// ml2100: player 1 as the HID controller reports it: the XInput sample above
    /// (touch merge and library ownership included) plus what only a HID report
    /// carries. L2/R2's digital bits follow the merged analogue value, so touch
    /// triggers set them too. The battery is read once a second.
    private func publishHID(_ state: winios_gamepad, live: GCExtendedGamepad?, pad: GCExtendedGamepad?) {
        var hid = winios_hidpad()
        hid.connected = 1
        hid.buttons = UInt32(state.buttons)
        hid.lx = state.lx; hid.ly = state.ly; hid.rx = state.rx; hid.ry = state.ry
        hid.left_trigger = state.left_trigger; hid.right_trigger = state.right_trigger
        if state.left_trigger > 25 { hid.buttons |= WINIOS_HIDPAD_L2 }
        if state.right_trigger > 25 { hid.buttons |= WINIOS_HIDPAD_R2 }
        if let live {
            let touchpad = (live as? GCDualSenseGamepad)?.touchpadButton ?? (live as? GCDualShockGamepad)?.touchpadButton
            if touchpad?.isPressed == true { hid.buttons |= WINIOS_HIDPAD_TOUCHPAD }
        }
        if hidBatteryCountdown <= 0 {
            hidBatteryCountdown = 250
            if let battery = pad?.controller?.battery {
                let fraction = battery.batteryLevel.isFinite ? battery.batteryLevel : 0
                let level = UInt8(max(0, min(100, (fraction * 100).rounded())))
                let charging: UInt8 = battery.batteryState == .charging ? 1 : battery.batteryState == .full ? 2 : 0
                hidBattery = battery.batteryState == .unknown ? (UInt8(WINIOS_HIDPAD_BATTERY_UNKNOWN), 0) : (level, charging)
            } else {
                hidBattery = (UInt8(WINIOS_HIDPAD_BATTERY_UNKNOWN), 0)
            }
        }
        hidBatteryCountdown -= 1
        hid.battery = hidBattery.level
        hid.charging = hidBattery.charging
        winios_hidpad_set_state(&hid)
    }
}

/// iOS 18 otherwise routes stick input into UIKit/SwiftUI focus navigation.
struct ClaimGamepadEvents: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), GamepadInput.enabled {
            content.handlesGameControllerEvents(matching: .gamepad)
        } else { content }
    }
}

enum GamepadEventClaim {
    @MainActor static func install(on view: UIView) {
        guard GamepadInput.enabled else { return }
        if #available(iOS 18.0, *) {
            guard !view.interactions.contains(where: { $0 is GCEventInteraction }) else { return }
            let interaction = GCEventInteraction()
            interaction.handledEventTypes = .gamepad
            view.addInteraction(interaction)
        }
    }
}

// controllers-tab (Dec 17 2026): what Settings › Controllers reads and changes.
// Everything here runs on `queue`, which owns the slots; results come back on main.
// With env.MADEIRA_CONTROLLERS_TAB unset, nothing calls these and
// applyPlayerLights is given false, so it does nothing.
extension GamepadInput {
    /// The controller in each XInput slot 0-3, delivered on main.
    func slotControllers(_ done: @escaping @MainActor ([GCController?]) -> Void) {
        queue.async { [self] in
            let list = controllers
            DispatchQueue.main.async { MainActor.assumeIsolated { done(list) } }
        }
    }

    /// Swaps two slots (either may be empty): the game sees player a's pad as
    /// player b and the other way round, from the next sample on. Lasts until
    /// a pad disconnects (refreshControllers keeps the slots it finds).
    @MainActor func swapSlots(_ a: Int, _ b: Int, done: @escaping @MainActor ([GCController?]) -> Void) {
        let lightsOn = ControllersTab.playerLightsOn
        queue.async { [self] in
            guard a != b, controllers.indices.contains(a), controllers.indices.contains(b) else {
                let list = controllers
                DispatchQueue.main.async { MainActor.assumeIsolated { done(list) } }
                return
            }
            controllers.swapAt(a, b); profiles.swapAt(a, b); joinedAt.swapAt(a, b)
            for i in [a, b] {
                // Each slot starts still on its new pad: no carried-over motors,
                // presses or battery; sample() republishes what is held now.
                winios_gamepad_set_vibration(Int32(i), 0, 0)
                winios_gamepad_set_state(Int32(i), nil)
                clearBattery(i)
                batteryNextRead[i] = 0
                madeira_pad_output_set_slot(Int32(i), controllers[i])
            }
            LogStore.shared.log("[controllers-tab] swapped slot=\(a) and slot=\(b)")
            applyPlayerLights(lightsOn)
            updateTimer()
            sample()
            let list = controllers
            DispatchQueue.main.async { MainActor.assumeIsolated { done(list) } }
        }
    }

    /// The Player lights toggle changed.
    @MainActor func applyPlayerLightsNow() {
        let on = ControllersTab.playerLightsOn
        queue.async { [self] in applyPlayerLights(on, force: true) }
    }

    /// Queue-owned. Each pad shows its slot as its player number. Slot 0 is
    /// left to PadOutput while the HID controller is on (the game's own
    /// player LEDs go there). Off: only a forced call (the toggle) clears them.
    fileprivate func applyPlayerLights(_ on: Bool, force: Bool = false) {
        guard on || force else { return }
        let wanted: [(GCController, GCControllerPlayerIndex)] = controllers.indices.compactMap { i in
            guard let c = controllers[i], !(i == 0 && hidActive) else { return nil }
            return (c, on ? GCControllerPlayerIndex(rawValue: i) ?? .indexUnset : .indexUnset)
        }
        guard !wanted.isEmpty else { return }
        DispatchQueue.main.async {
            for (c, index) in wanted where c.playerIndex != index { c.playerIndex = index }
        }
    }
}

/// godot-vulkan-off (Dec 25 2026): a Godot 4 game starts on OpenGL when this session has no Vulkan.
/// Godot 4 asks vulkan-1.dll for Vulkan first. With Vulkan off the loader hands out NULL and the game jumps to it
/// ("find_forwarded_export module not found for forward 'winevulkan.vkGetInstanceProcAddr'", then "[wild-exec] ...
/// target=0000000000000000"). Two parts, both only for a Godot 4 pack and only while Vulkan is off:
///  1. env.MADEIRA_VULKAN_OFF_ICD = 1 for the session (vulkan-off-icd), so the loader answers "no driver". Godot 4.4
///     and newer then go to OpenGL by themselves (rendering_device/fallback_to_opengl3).
///  2. Godot 4.0 to 4.3 have no such fallback and end with "all display drivers failed", so they also get their own
///     start argument --rendering-driver opengl3. A game that already draws with OpenGL keeps the same driver.
/// A game's own env.MADEIRA_VULKAN_OFF_ICD line, its own --rendering-... argument and a Vulkan driver picked for it win.
/// Off: env.MADEIRA_GODOT_VULKAN_OFF = 0.
enum GodotStart {
    static let key = "env.MADEIRA_GODOT_VULKAN_OFF"
    private static var exported = false

    /// The Godot 4 engine version ("minor" of 4.minor) of a game folder's pack; nil when there is none.
    static func minor(folder: URL, program: String? = nil, nested: Bool = false) -> Int? {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        // godot-signed-pack (Dec 27 2026): env.MADEIRA_GODOT_SIGNED_PACK = 0 goes back to reading only the file's end and
        // only the top folder.
        let more = !["0", "off", "no", "false"].contains((MadeiraConfig.gameValue("env.MADEIRA_GODOT_SIGNED_PACK")
            ?? MadeiraConfig.get("env.MADEIRA_GODOT_SIGNED_PACK") ?? "").trimmingCharacters(in: .whitespaces).lowercased())
        func read(_ name: String, _ appended: Bool) -> Int? {
            let url = folder.appendingPathComponent(name)
            guard GamepadInput.godotPackVersion(url, appended: appended, field: 8, section: more) == 4 else { return nil }
            return GamepadInput.godotPackVersion(url, appended: appended, field: 12, section: more).map(Int.init)
        }
        // Godot's order for a program: the pack inside it, then <program>.pck. A folder may hold several games.
        if let program {
            if let v = read(program, true) { return v }
            let pack = (program as NSString).deletingPathExtension.lowercased() + ".pck"
            return names.first { $0.lowercased() == pack }.flatMap { read($0, false) }
        }
        for name in names where name.lowercased().hasSuffix(".pck") { if let v = read(name, false) { return v } }
        for name in names where name.lowercased().hasSuffix(".exe") { if let v = read(name, true) { return v } }
        // Some games sit one folder down (Buckshot Roulette: "Buckshot Roulette_windows").
        guard more, !nested else { return nil }
        for name in names.prefix(200) {
            let sub = folder.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue else { continue }
            if let v = minor(folder: sub, nested: true) { return v }
        }
        return nil
    }

    /// Whether these config lines leave the session without Vulkan (WineProcessBridge.m, madeira_vulkan_library).
    static func vulkanOff(_ line: (String) -> String?) -> Bool {
        func value(_ key: String) -> String { (line(key) ?? "").trimmingCharacters(in: .whitespaces).lowercased() }
        let vulkan = value("vulkan")
        if !vulkan.isEmpty { return vulkan == "off" || vulkan == "0" }
        return value("d3d12") != "vkd3d" && value("d3d11") != "dxvk"
    }

    /// The start arguments with Godot 4.0-4.3's OpenGL choice in front (behind a lone "--" Godot would not read it).
    static func arguments(_ own: String, folder: URL, program: String, line: (String) -> String?) -> String? {
        guard !["0", "off", "no", "false"].contains((line(key) ?? "").trimmingCharacters(in: .whitespaces).lowercased()),
              !own.lowercased().contains("--rendering-"), vulkanOff(line),
              let minor = minor(folder: folder, program: program), minor < 4 else { return nil }
        return own.isEmpty ? "--rendering-driver opengl3" : "--rendering-driver opengl3 " + own
    }

    /// godot-gl-machine (Dec 25 2026): Godot 4.7 and newer, built without ANGLE, refuse OpenGL on an ARM64 PC before they
    /// try it: display_server_windows.cpp asks IsWow64Process2, reads 0xAA64 and ends with "Could not initialize OpenGL."
    /// (REC, FFR and Cafe Seduction, 0.3.4 and 0.3.6). Their code is x64 and Madeira has desktop OpenGL, so they are told
    /// AMD64, as on the PC they were built for. A build with ANGLE never uses the answer under Wine; Vulkan and Direct3D 12
    /// are not touched. The game's own or madeira.cfg's env.MADEIRA_GUEST_MACHINE_X64 line wins (0 turns this off).
    private static var exportedMachine = false
    private static func prepareMachine(folder: URL?, line: (String) -> String?) {
        let name = "MADEIRA_GUEST_MACHINE_X64"
        if exportedMachine { unsetenv(name); exportedMachine = false }
        guard let folder, line("env." + name) == nil, let minor = minor(folder: folder), minor >= 7 else { return }
        setenv(name, "1", 1)
        exportedMachine = true
        LogStore.shared.log("[godot-gl-machine] Godot 4.\(minor) game: it is told the PC is x64, so it does not refuse OpenGL (env.\(name) = 0 turns this off)")
    }

    /// Before Wine starts (ContentView.runWineFullSequence), beside beginPadSession.
    static func prepareSession(folder: URL?) {
        let name = "MADEIRA_VULKAN_OFF_ICD"
        if exported { unsetenv(name); exported = false }
        let line = { (key: String) in MadeiraConfig.gameValue(key) ?? MadeiraConfig.get(key) }
        prepareMachine(folder: folder, line: line)
        guard let folder, !["0", "off", "no", "false"].contains((line(key) ?? "").lowercased()),
              line("env." + name) == nil, vulkanOff(line),
              let minor = minor(folder: folder) else { return }
        setenv(name, "1", 1)
        exported = true
        LogStore.shared.log("[godot-vulkan-off] Godot 4.\(minor) game and Vulkan is off: it is told there is no Vulkan driver and "
                            + (minor < 4 ? "starts with --rendering-driver opengl3" : "goes to OpenGL by itself") + " (\(key) = 0 turns this off)")
    }
}
