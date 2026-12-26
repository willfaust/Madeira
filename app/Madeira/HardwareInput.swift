import Foundation
import QuartzCore
import UIKit
import UIKit.UIGestureRecognizerSubclass
import SwiftUI
import Combine
import GameController
import ObjectiveC

// ============================================================================
// Hardware keyboard and mouse/trackpad input.
//
// Until now every event the app posted into Wine started as a finger. A
// Bluetooth or USB keyboard and mouse already produce the events Windows
// expects; this file's job is to not lose them on the way, to show the
// program's cursor, and to give the program input only while it has focus.
//
// KEYBOARD: GCKeyboard, not UIKit presses. UIKit's press pipeline is a text
// pipeline. Modifiers arrive only as `modifierFlags` on the next key, holding a
// key is re-delivered as repeated downs with no ups, and UIKeyCommand matches
// whole chords. GCKeyboard is the raw HID path: one callback per physical
// transition, modifiers as ordinary keys, no repeat.
//
// `GCKeyCode.rawValue` IS the USB HID keyboard usage ID (0x04 = 'a', 0xE1 =
// left shift). The virtual-key map below is keyed on that integer rather than
// on GCKeyCode's named constants, which are an SDK-dependent subset (F13-F24
// and most international keys have none).
//
// Scan codes and the extended-key bit are not chosen here: driver_ios.c derives
// them from the virtual key with MAPVK_VK_TO_VSC_EX and marks the navigation
// keys extended, and the wineserver synthesises the generic VK_SHIFT/
// VK_CONTROL/VK_MENU from the left/right ones. Posting VK_LSHIFT is therefore
// both more precise than VK_SHIFT and fully compatible.
// tests/host/check-hardware-input.py checks the combined HID -> VK ->
// scan code result against Wine's US layout.
//
// FOCUS: GCKeyboard and GCMouse report to the app whatever the user is doing
// in it. Input reaches the program only while it has focus:
//   * the app is active and in the foreground, the game view is on screen and
//     nothing (a sheet, an alert, a picker) is presented over it;
//   * keyboard: no other text input (a text field) is first responder. The
//     game view's own text bridge counts as the program's;
//   * mouse: the pointer is over the game view (iPad, where UIKit reports the
//     pointer's position), or the last click or tap landed on it (iPhone
//     AssistiveTouch, which reports no position), or pointer lock is on, or a
//     button that went down on the game view is still held.
// Losing focus releases everything the program was told is held (key-ups and
// button-ups are posted); a key or button pressed while the program did not
// have focus stays away from it until it is released.
//
// MOUSE: GCMouse delivers raw HID deltas (iPad, and iPhone with
// AssistiveTouch). Where GCMouse enumerates a mouse but never reports, the same
// input arrives as UIKit indirect-pointer events (hover, pointer drag, scroll,
// and button "touches"; needs UIApplicationSupportsIndirectInputEvents in
// Info.plist); `PointerFallback` feeds it into the same path. How motion
// reaches the program depends on its cursor:
//   * The program SHOWS a cursor and UIKit reports the pointer's position
//     (iPad, unlocked): the program's cursor is put where the pointer is
//     (ABSOLUTE), so the drawn cursor sits exactly under the hidden iOS
//     pointer and never drifts away from it.
//   * Otherwise (the program hides its cursor, as mouse-look does; pointer
//     lock; iPhone): device motion is posted RELATIVE. The wineserver adds it
//     to its own cursor and hands raw input exactly the delta before any
//     ClipCursor clamping, so aiming never stalls at a screen edge.
// On iPad, while the program hides its cursor and the pointer is over the game
// view, the pointer is locked (hidden and pinned, deltas keep coming at the
// screen edges); the lock is released when the program shows a cursor again.
//
// CURSOR: with no virtual desktop (a program on the game view) nothing drew a
// Windows cursor: the finger is the pointer there. While the mouse is in use,
// DirectCursorOverlay draws the program's own cursor image at Wine's cursor
// position over the game view, hidden whenever the program hides its cursor.
// driver_ios.c reports image, visibility and position through
// Winios/WiniosCursor.c. A finger on the game view hides it until the mouse
// moves again. The desktop session keeps its compositor-drawn cursor.
//
// Gamepads are NOT handled here: GamepadInput.swift owns every GCController
// and its XInput slots. The one exception is opt-in and read-only: "Right
// stick controls mouse" (`PadStickMouse`) turns a controller's right stick
// into velocity mouse motion for programs without controller support.
//
// Switches (Documents/madeira.cfg `env.NAME = value`, or the process
// environment): MADEIRA_HWINPUT=0 turns all of this off (upstream behaviour);
// MADEIRA_INPUT_FOCUS=0 gives the program input regardless of focus;
// MADEIRA_DIRECT_CURSOR=0 draws no cursor on the game view and keeps motion
// relative there; MADEIRA_POINTER_ABSOLUTE=0 keeps motion relative
// everywhere; MADEIRA_POINTER_LOCK=0 never locks the pointer;
// MADEIRA_POINTER_AUTOLOCK=0 locks it only on request (Ctrl+Alt+P or the lock
// button); a game's MADEIRA_POINTER_HIDDEN_ABSOLUTE=1 keeps motion absolute
// and the pointer unlocked while the program hides its cursor. Documents/madeira-input.json holds the settings: `sensMouse` (mouse
// gain, default 1.0), `padRightStickMouse` (default false) and
// `ignoreTouchesWithMouse` (default true; false disables the AssistiveTouch
// click filter). The driver side has MADEIRA_NAV_KEYS_E0. Log tag:
// `[hwinput]`. See docs/KEYBOARD_MOUSE.md.
// ============================================================================

// MARK: - Pure input mapping
//
// Foundation only, no UIKit or Wine symbols: the host test compiles this
// section on its own, up to the "Device glue" marker below.

/// A clipboard scalar is one queue entry. ASCII uses physical keys for games
/// that read scan codes; other text uses Windows' Unicode packet input.
struct PasteStroke {
    let scalar: UInt32
    let vk: Int32
    let shift: Bool
}

struct PasteText {
    private var scalars: String.UnicodeScalarView.Iterator
    private(set) var next: PasteStroke?

    static func interval(milliseconds: String?) -> Double {
        guard let raw = milliseconds, let value = Double(raw), value.isFinite else { return 0.01 }
        return min(100, max(1, value)) / 1000
    }

    init(_ text: String) {
        scalars = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").unicodeScalars.makeIterator()
        advance()
    }

    mutating func advance() {
        next = nil
        while let scalar = scalars.next() {
            let value = scalar.value
            // NUL, Backspace, Escape and other clipboard controls must not
            // become game commands. Tab and newline intentionally type keys.
            guard value == 9 || value == 10 || (value >= 32 && value != 127) else { continue }
            let key = Self.key(for: Character(String(scalar)))
            next = PasteStroke(scalar: value, vk: key?.0 ?? 0, shift: key?.1 ?? false)
            return
        }
    }

    static func isCommandV(_ vk: Int32, held: Set<Int32>) -> Bool {
        let commands: Set<Int32> = [0x5B, 0x5C]
        return vk == 0x56 && !held.isDisjoint(with: commands)
            && held.isSubset(of: commands.union([0x56]))
    }

    // Shared with the software keyboard. Restrict letter folding to ASCII:
    // uppercasing a non-ASCII character (e.g. ß) can produce multiple letters.
    static func key(for ch: Character) -> (Int32, Bool)? {
        guard let a = ch.asciiValue else { return nil }
        switch a {
        case 10, 13: return (0x0D, false)
        case 9: return (0x09, false)
        case 32: return (0x20, false)
        case 65...90: return (Int32(a), true)
        case 97...122: return (Int32(a - 32), false)
        case 48...57: return (Int32(a), false)
        default: break
        }
        let plain = "-=[]\\;',./`"
        let shifted = "_+{}|:\"<>?~"
        let keys: [Int32] = [0xBD, 0xBB, 0xDB, 0xDD, 0xDC, 0xBA, 0xDE, 0xBC, 0xBE, 0xBF, 0xC0]
        if let i = Array(plain).firstIndex(of: ch) { return (keys[i], false) }
        if let i = Array(shifted).firstIndex(of: ch) { return (keys[i], true) }
        if let i = Array(")!@#$%^&*(").firstIndex(of: ch) { return (Int32(0x30 + i), true) }
        return nil
    }
}

/// Each explicit paste is a complete request, even when the user taps Paste
/// again before the previous request has finished reaching the game.
struct PasteQueue {
    private var active: PasteText?
    private var pending: [PasteText] = []
    var next: PasteStroke? { active?.next }

    mutating func append(_ text: String) {
        let request = PasteText(text)
        guard request.next != nil else { return }
        if active == nil { active = request } else { pending.append(request) }
    }

    mutating func advance() {
        active?.advance()
        if active?.next == nil { active = pending.isEmpty ? nil : pending.removeFirst() }
    }

    mutating func cancel() { active = nil; pending.removeAll() }
}

enum HardwareKeyMap {
    /// Windows virtual-key code for a USB HID keyboard/keypad usage (page
    /// 0x07), or nil for a key Windows has no virtual key for. Ordered exactly
    /// as the HID table is, so a gap is visible as a gap.
    static func vk(forHIDUsage u: Int) -> Int32? {
        switch u {
        // 0x04-0x1D: a-z. HID is alphabetical, VK_A..VK_Z is 0x41..0x5A.
        case 0x04...0x1D: return Int32(0x41 + (u - 0x04))
        // 0x1E-0x26: 1-9, 0x27: 0. VK_0..VK_9 are the ASCII digits.
        case 0x1E...0x26: return Int32(0x31 + (u - 0x1E))
        case 0x27: return 0x30                       // VK_0

        case 0x28: return 0x0D                       // VK_RETURN
        case 0x29: return 0x1B                       // VK_ESCAPE
        case 0x2A: return 0x08                       // VK_BACK
        case 0x2B: return 0x09                       // VK_TAB
        case 0x2C: return 0x20                       // VK_SPACE
        case 0x2D: return 0xBD                       // VK_OEM_MINUS   -
        case 0x2E: return 0xBB                       // VK_OEM_PLUS    =
        case 0x2F: return 0xDB                       // VK_OEM_4       [
        case 0x30: return 0xDD                       // VK_OEM_6       ]
        case 0x31: return 0xDC                       // VK_OEM_5       backslash
        case 0x32: return 0xDC                       // non-US # / ~ (ISO): same VK
        case 0x33: return 0xBA                       // VK_OEM_1       ;
        case 0x34: return 0xDE                       // VK_OEM_7       '
        case 0x35: return 0xC0                       // VK_OEM_3       `
        case 0x36: return 0xBC                       // VK_OEM_COMMA   ,
        case 0x37: return 0xBE                       // VK_OEM_PERIOD  .
        case 0x38: return 0xBF                       // VK_OEM_2       /
        case 0x39: return 0x14                       // VK_CAPITAL

        // 0x3A-0x45: F1-F12 -> VK_F1 (0x70) upward.
        case 0x3A...0x45: return Int32(0x70 + (u - 0x3A))

        case 0x46: return 0x2C                       // VK_SNAPSHOT (PrintScreen)
        case 0x47: return 0x91                       // VK_SCROLL
        case 0x48: return 0x13                       // VK_PAUSE
        case 0x49: return 0x2D                       // VK_INSERT
        case 0x4A: return 0x24                       // VK_HOME
        case 0x4B: return 0x21                       // VK_PRIOR (PageUp)
        case 0x4C: return 0x2E                       // VK_DELETE (forward delete)
        case 0x4D: return 0x23                       // VK_END
        case 0x4E: return 0x22                       // VK_NEXT (PageDown)
        case 0x4F: return 0x27                       // VK_RIGHT
        case 0x50: return 0x25                       // VK_LEFT
        case 0x51: return 0x28                       // VK_DOWN
        case 0x52: return 0x26                       // VK_UP

        case 0x53: return 0x90                       // VK_NUMLOCK
        case 0x54: return 0x6F                       // VK_DIVIDE
        case 0x55: return 0x6A                       // VK_MULTIPLY
        case 0x56: return 0x6D                       // VK_SUBTRACT
        case 0x57: return 0x6B                       // VK_ADD
        // Numpad Enter. Windows tells it from the main Enter only by the E0 bit
        // on its scan code; the VK is the same. The plain VK_RETURN is what
        // every program that does not read scan codes sees anyway.
        case 0x58: return 0x0D                       // VK_RETURN (numpad)
        // 0x59-0x61: keypad 1-9 -> VK_NUMPAD1 (0x61) upward. 0x62: keypad 0.
        case 0x59...0x61: return Int32(0x61 + (u - 0x59))
        case 0x62: return 0x60                       // VK_NUMPAD0
        case 0x63: return 0x6E                       // VK_DECIMAL

        case 0x64: return 0xE2                       // VK_OEM_102 (ISO < > key)
        case 0x65: return 0x5D                       // VK_APPS (menu key)
        case 0x67: return 0x92                       // VK_OEM_NEC_EQUAL (keypad =)

        // 0x68-0x73: F13-F24 -> VK_F13 (0x7C) upward.
        case 0x68...0x73: return Int32(0x7C + (u - 0x68))

        case 0x75: return 0x2F                       // VK_HELP
        case 0x77: return 0x29                       // VK_SELECT
        // 0x74/0x76/0x78-0x7E (Execute, Menu, Stop, Again, Undo, Cut, Copy,
        // Paste, Find) are deliberately unmapped: Windows has no virtual key for
        // them, and the VKs that look close (VK_OEM_AUTO, VK_OEM_ENLW) are IME
        // keys. Inventing a mapping would send an IME key to a program.
        case 0x7F: return 0xAD                       // VK_VOLUME_MUTE
        case 0x80: return 0xAF                       // VK_VOLUME_UP
        case 0x81: return 0xAE                       // VK_VOLUME_DOWN
        case 0x85: return 0x6C                       // VK_SEPARATOR (keypad ,)

        // International / IME keys. Japanese and Korean keyboards send these
        // and a Windows program's text entry reads them.
        case 0x87: return 0xC1                       // VK_ABNT_C1 / JIS ro
        case 0x88: return 0xF2                       // VK_OEM_COPY (katakana/hiragana)
        case 0x89: return 0xDC                       // JIS yen: VK_OEM_5
        case 0x8A: return 0x1C                       // VK_CONVERT
        case 0x8B: return 0x1D                       // VK_NONCONVERT
        case 0x90: return 0x15                       // VK_HANGUL
        case 0x91: return 0x19                       // VK_HANJA

        // 0xE0-0xE7: the modifiers, as ordinary keys with LEFT/RIGHT identity.
        case 0xE0: return 0xA2                       // VK_LCONTROL
        case 0xE1: return 0xA0                       // VK_LSHIFT
        case 0xE2: return 0xA4                       // VK_LMENU
        case 0xE3: return 0x5B                       // VK_LWIN
        case 0xE4: return 0xA3                       // VK_RCONTROL
        case 0xE5: return 0xA1                       // VK_RSHIFT
        case 0xE6: return 0xA5                       // VK_RMENU
        case 0xE7: return 0x5C                       // VK_RWIN

        default: return nil
        }
    }

    /// Ctrl+Alt+P toggles pointer lock. It is the way out of the lock while
    /// the pointer cannot reach the app's own buttons, so P is swallowed
    /// (never posted to Windows); Ctrl and Alt are posted normally, because
    /// they are keys the user is genuinely holding.
    static func isPointerLockChord(_ vk: Int32, held: Set<Int32>) -> Bool {
        vk == 0x50                                              // VK_P
            && (held.contains(0xA2) || held.contains(0xA3))     // L/R control
            && (held.contains(0xA4) || held.contains(0xA5))     // L/R alt
    }
}

/// The five buttons a mouse has, and their MOUSEEVENTF_* edges. X1 and X2 share
/// one flag pair; mouseData (XBUTTON1/XBUTTON2) tells them apart.
enum MouseButton: Int, CaseIterable, Comparable {
    case left, right, middle, x1, x2

    func event(down: Bool) -> (flags: UInt32, data: UInt32) {
        switch self {
        case .left:   return (down ? 0x0002 : 0x0004, 0)
        case .right:  return (down ? 0x0008 : 0x0010, 0)
        case .middle: return (down ? 0x0020 : 0x0040, 0)
        case .x1:     return (down ? 0x0080 : 0x0100, 1)
        case .x2:     return (down ? 0x0080 : 0x0100, 2)
        }
    }

    static func < (a: MouseButton, b: MouseButton) -> Bool { a.rawValue < b.rawValue }
}

/// What has been posted DOWN and not yet UP. Callers declare the complete set
/// they want held and post the returned edges (ups first), so a lost callback
/// converges on the next one instead of leaving a key held.
struct HeldEdges<T: Hashable & Comparable> {
    private(set) var down: Set<T> = []

    mutating func update(_ want: Set<T>) -> (up: [T], down: [T]) {
        let ups = down.subtracting(want).sorted()
        let downs = want.subtracting(down).sorted()
        down = want
        return (ups, downs)
    }
}

/// Raw-reported buttons keep their authority independently of mouse movement.
enum MouseButtonSources {
    static func merge(current: Set<MouseButton>, fallback: Set<MouseButton>,
                      rawSeen: Set<MouseButton>, focused: Bool) -> Set<MouseButton> {
        guard focused else { return [] }
        return current.intersection(rawSeen).union(fallback.subtracting(rawSeen))
    }
}

/// Surface touches can also be compatibility mouse clicks. While a raw mouse
/// owns mouse-look, their position must never become a second motion stream.
struct SurfacePointerEvent: Equatable {
    let x: Int32
    let y: Int32
    let flags: UInt32
    let data: UInt32

    static func map(x: Int32, y: Int32, flags: UInt32, data: UInt32,
                    hardwareRelative: Bool) -> SurfacePointerEvent? {
        guard hardwareRelative else { return SurfacePointerEvent(x: x, y: y, flags: flags, data: data) }
        let buttonsOrWheel = flags & ~UInt32(0x8001) // remove MOVE and ABSOLUTE
        guard buttonsOrWheel != 0 else { return nil }
        return SurfacePointerEvent(x: 0, y: 0, flags: buttonsOrWheel, data: data)
    }
}

/// Callbacks and sampled state share one edge history. A held button at
/// attachment must be released before it can generate a new press.
struct RawMouseButtons<Device: Hashable> {
    private var physical: [Device: Set<MouseButton>] = [:]
    private var blocked: [Device: Set<MouseButton>] = [:]
    private var posted = HeldEdges<MouseButton>()

    mutating func attach(_ device: Device, held: Set<MouseButton>) {
        guard physical[device] == nil else { return }
        physical[device] = held
        blocked[device] = held
    }

    mutating func update(_ device: Device, button: MouseButton, down: Bool)
        -> (up: [MouseButton], down: [MouseButton]) {
        guard var held = physical[device] else { return ([], []) }
        if down { held.insert(button) } else { held.remove(button) }
        return sample(device, held: held)
    }

    mutating func sample(_ device: Device, held: Set<MouseButton>)
        -> (up: [MouseButton], down: [MouseButton]) {
        guard physical[device] != nil else { return ([], []) }
        physical[device] = held
        blocked[device] = (blocked[device] ?? []).intersection(held)
        return edges()
    }

    mutating func detach(_ device: Device) -> (up: [MouseButton], down: [MouseButton]) {
        physical.removeValue(forKey: device)
        blocked.removeValue(forKey: device)
        return edges()
    }

    mutating func resume(_ device: Device, held: Set<MouseButton>) -> (up: [MouseButton], down: [MouseButton]) {
        physical[device] = held
        blocked[device] = held
        return edges()
    }

    private mutating func edges() -> (up: [MouseButton], down: [MouseButton]) {
        var held: Set<MouseButton> = []
        for (device, buttons) in physical {
            held.formUnion(buttons.subtracting(blocked[device] ?? []))
        }
        return posted.update(held)
    }
}

/// A release follows the decision made for its press, even if another input
/// source becomes active between them.
struct TouchSequenceFilter<Identity: Hashable> {
    private var ignored: Set<Identity> = []

    mutating func admit(_ ids: Set<Identity>) { ignored.subtract(ids) }

    mutating func consume(_ id: Identity, beginning: Bool, ending: Bool, ignoreAtBegin: Bool) -> Bool {
        if beginning {
            if ignoreAtBegin { ignored.insert(id) } else { ignored.remove(id) }
        }
        let drop = ignored.contains(id)
        if ending { ignored.remove(id) }
        return drop
    }
}

/// Relative motion with the truncation remainder carried. The integer handed
/// to Wine loses a fraction on every event, and at a gain below 1.0 (or with
/// AssistiveTouch's already-scaled fractional deltas) that fraction is the
/// whole signal.
struct MotionCarry {
    private(set) var x = 0.0
    private(set) var y = 0.0

    mutating func add(_ dx: Double, _ dy: Double, gain: Double) -> (dx: Int32, dy: Int32) {
        guard dx.isFinite, dy.isFinite, gain.isFinite else { return (0, 0) }
        x += dx * gain
        y += dy * gain
        let ix = Int32(max(-30000, min(30000, x)))     // truncates toward zero
        let iy = Int32(max(-30000, min(30000, y)))
        x -= Double(ix)
        y -= Double(iy)
        return (ix, iy)
    }

    mutating func reset() { x = 0; y = 0 }
}

/// Continuous scroll (a precision wheel, a trackpad) becomes whole Windows
/// wheel notches of 120. Positive y is away from the user (MOUSEEVENTF_WHEEL
/// +120), positive x is right (MOUSEEVENTF_HWHEEL +120).
struct WheelAccumulator {
    static let wheel: UInt32 = 0x0800
    static let hwheel: UInt32 = 0x1000
    /// A burst larger than this is clamped rather than looped over.
    static let maxNotchesPerEvent = 32

    let notch: Double
    private(set) var x = 0.0
    private(set) var y = 0.0

    init(notch: Double = 1.0) { self.notch = notch }

    mutating func add(_ dx: Double, _ dy: Double) -> [(flags: UInt32, delta: Int32)] {
        guard dx.isFinite, dy.isFinite, notch > 0 else { return [] }
        var out: [(flags: UInt32, delta: Int32)] = []
        y += dy
        x += dx
        while y >= notch, out.count < Self.maxNotchesPerEvent { y -= notch; out.append((Self.wheel, 120)) }
        while y <= -notch, out.count < Self.maxNotchesPerEvent { y += notch; out.append((Self.wheel, -120)) }
        while x >= notch, out.count < Self.maxNotchesPerEvent { x -= notch; out.append((Self.hwheel, 120)) }
        while x <= -notch, out.count < Self.maxNotchesPerEvent { x += notch; out.append((Self.hwheel, -120)) }
        if out.count >= Self.maxNotchesPerEvent { x = 0; y = 0 }
        return out
    }

    mutating func reset() { x = 0; y = 0 }

    /// What is left of a slow wheel step (under one notch) becomes one notch
    /// in its direction, when it is big enough not to be sensor noise.
    mutating func flushRemainder(minimum: Double = 0.3) -> [(flags: UInt32, delta: Int32)] {
        var out: [(flags: UInt32, delta: Int32)] = []
        if abs(y) >= minimum { out.append((Self.wheel, y > 0 ? 120 : -120)) }
        if abs(x) >= minimum { out.append((Self.hwheel, x > 0 ? 120 : -120)) }
        x = 0; y = 0
        return out
    }
}

/// GCMouse's scroll pad reports the vertical wheel in its first value,
/// negative away from the user, and the horizontal wheel in its second,
/// positive to the right (SDL reads it the same way: vertical = -x,
/// horizontal = y, in SDL_uikitevents.m). Passed through unchanged, every
/// wheel turn reached Windows as MOUSEEVENTF_HWHEEL. Returns
/// WheelAccumulator's (dx, dy).
enum GCMouseWheel {
    static func axes(_ first: Double, _ second: Double) -> (dx: Double, dy: Double) {
        (second, -first)
    }
}

/// AssistiveTouch (the only pointer path iPhone has) turns a mouse CLICK into
/// a synthesised `.direct` touch at its cursor. That touch has no contact patch
/// (`majorRadius` at or near zero, where a fingertip measures roughly 10-30
/// points) and lands within milliseconds of the GCMouse button transition for
/// the same click. Either signal is enough.
enum SynthesizedTouch {
    static let fingerRadiusFloor = 1.0
    static let buttonCoincidence = 0.050

    static func looksSynthesized(direct: Bool, majorRadius: Double, secondsSinceButton: Double) -> Bool {
        direct && (majorRadius <= fingerRadiusFloor || secondsSinceButton < buttonCoincidence)
    }
}

/// iPadOS locks the pointer only for an app running in Full Screen Apps; in
/// Windowed Apps or Stage Manager it refuses the request, the hidden iPad pointer
/// wanders off the game's own arrow and reaches the screen edges, where iPadOS
/// shows its status bar and Control Center. The player is told once per game,
/// when a request has stood unanswered for `settle` seconds while the app is in
/// front.
enum LockRefusedNotice {
    static let settle = 1.5
    static let visibleFor = 10.0

    static func shouldShow(enabled: Bool, requested: Bool, locked: Bool, active: Bool,
                           shownThisGame: Bool) -> Bool {
        enabled && requested && !locked && active && !shownThisGame
    }
}

/// The drawn cursor of the desktop session follows relative motion, clamped
/// the way the wineserver clamps its own cursor.
enum DesktopCursor {
    static func advance(x: Double, y: Double, dx: Int32, dy: Int32,
                        width: Int, height: Int) -> (x: Double, y: Double) {
        let w = Double(max(width, 1)), h = Double(max(height, 1))
        return (min(max(x + Double(dx), 0), w - 1), min(max(y + Double(dy), 0), h - 1))
    }
}

/// A controller's right stick as a velocity mouse (opt-in, see `PadStickMouse`).
enum StickVelocity {
    /// Mouse counts per second at full deflection with a gain of 1.0.
    static let fullRate = 360.0
    static let deadzone = 0.15

    /// Deflection rescaled from the deadzone edge, so the first countable
    /// movement is a crawl and not a jump; unit length at most.
    static func deflect(_ x: Double, _ y: Double, deadzone: Double = deadzone) -> (x: Double, y: Double) {
        guard x.isFinite, y.isFinite else { return (0, 0) }
        let d = (x * x + y * y).squareRoot()
        guard d > deadzone else { return (0, 0) }
        let m = min((d - deadzone) / (1 - deadzone), 1.0)
        return (x / d * m, y / d * m)
    }

    /// Screen-sense motion for one frame: stick y is positive UP, the mouse's
    /// is positive DOWN. `dt` is clamped so a stalled frame cannot fling.
    static func frame(x: Double, y: Double, gain: Double, dt: Double) -> (dx: Double, dy: Double) {
        let v = deflect(x, y)
        let k = gain * fullRate * max(min(dt, 1.0 / 15.0), 1.0 / 240.0)
        return (v.x * k, -v.y * k)
    }
}


/// Keys (or buttons) the user holds, and which of them the program may see.
/// Losing focus hides everything held; a key pressed while the program does
/// not have focus stays hidden from it until it is released, even if focus
/// comes back while it is still down (the program never saw it go down).
struct FocusGate<T: Hashable> {
    private(set) var physical: Set<T> = []
    private(set) var blocked: Set<T> = []

    mutating func press(_ k: T, focused: Bool) {
        physical.insert(k)
        if !focused { blocked.insert(k) }
    }

    mutating func release(_ k: T) {
        physical.remove(k)
        blocked.remove(k)
    }

    /// Hide a held key from the program until it is released (a swallowed chord).
    mutating func block(_ k: T) {
        if physical.contains(k) { blocked.insert(k) }
    }

    mutating func focusLost() { blocked = physical }

    mutating func reset() { physical = []; blocked = [] }

    func wanted(focused: Bool) -> Set<T> { focused ? physical.subtracting(blocked) : [] }
}

/// Click to focus, for a pointer whose position the system does not report
/// (iPhone AssistiveTouch). Every tap or click in the app's window says where
/// the user is working: on the game view or elsewhere. A mouse button is routed
/// by the click that carries it; AssistiveTouch turns a click into a tap at
/// its cursor that lands within milliseconds of the button report, before or
/// after it, so a button with no tap nearby waits up to `window` for one.
struct ClickFocus {
    static let window = 0.060

    private(set) var onGame = true
    private(set) var lastTouchAt = -Double.infinity
    private(set) var lastTouchOnGame = true

    mutating func touchBegan(onGame: Bool, at t: Double) {
        guard t.isFinite else { return }
        self.onGame = onGame
        lastTouchAt = t
        lastTouchOnGame = onGame
    }

    /// Whether a button that went down at `t` belongs to the program; nil
    /// while a tap for it could still arrive (ask again after `window`).
    func route(buttonAt t: Double, now: Double) -> Bool? {
        guard t.isFinite, now.isFinite else { return onGame }
        if abs(lastTouchAt - t) <= Self.window { return lastTouchOnGame }
        if now - t < Self.window { return nil }
        return onGame
    }
}

/// How pointer motion reaches the program.
enum PointerRoute: String {
    /// The program does not have the mouse's focus: nothing is posted.
    case blocked
    /// Device motion, posted as relative moves.
    case relative
    /// The iOS pointer's position on the game view, posted as absolute moves.
    case absolute
}

enum PointerPolicy {
    /// touch-cursor: a finger in Relative mode is pointing, not turning a camera: the program reported a cursor,
    /// shows it, and has no raw mouse input or low-level mouse hook. Any reader counts here, unlike `MouseReader.readsMotion`,
    /// so a game that turns its camera never gets an arrow or a click from a tap.
    static func touchPoints(enabled: Bool, desktop: Bool, relative: Bool, reports: UInt32, shown: Bool, reader: UInt32) -> Bool {
        enabled && !desktop && relative && reports != 0 && shown && reader == 0
    }

    /// - hiddenAbsolute: MADEIRA_POINTER_HIDDEN_ABSOLUTE; a direct game that hides
    ///   the Windows cursor to draw its own still follows the pointer's position.
    /// - readsMotion: the program reads mouse motion, not the cursor's position
    ///   (`MouseReader`): its cursor counts as hidden, unless hiddenAbsolute says
    ///   it follows the pointer's position on purpose.
    static func cursorShown(desktop: Bool, directEnabled: Bool, reports: UInt32, shown: Bool,
                            routingEnabled: Bool = true, relative: Bool = false,
                            hiddenAbsolute: Bool = false, readsMotion: Bool = false) -> Bool {
        if !routingEnabled { return desktop || (directEnabled && (shown || hiddenAbsolute)) }
        if relative { return false }
        if readsMotion && !hiddenAbsolute { return false }
        if desktop { return reports == 0 || shown }
        return directEnabled && (shown || hiddenAbsolute)
    }
    /// - focused: the mouse belongs to the program right now;
    /// - hover: the system reports where the pointer is (iPad, not AssistiveTouch);
    /// - locked: pointer lock is on (motion only, no position);
    /// - cursorShown: the program shows a cursor and Relative mode is off;
    /// - absoluteAllowed: MADEIRA_POINTER_ABSOLUTE.
    static func route(focused: Bool, hover: Bool, locked: Bool, cursorShown: Bool,
                      absoluteAllowed: Bool) -> PointerRoute {
        guard focused else { return .blocked }
        return hover && !locked && cursorShown && absoluteAllowed ? .absolute : .relative
    }
}

/// How the program in front reads the mouse, as the Wine server reports it
/// (WINIOS_READER_* in WiniosCursor.h). A program that reads motion turns
/// with the mouse (mouse-look) and must get relative moves: on an iPad whose
/// pointer iPadOS does not lock (`actual=0` in the pointer lock line), the iOS
/// pointer stops at the screen edge, and so did a program that followed its
/// position, even with its Windows cursor still showing (Counter-Strike 2
/// keeps its arrow in a match).
enum MouseReader {
    /// Raw mouse input without legacy messages, or capturing it (DirectInput
    /// in exclusive mode).
    static let rawCapture: UInt32 = 0x1
    /// A low-level mouse hook. Wine's DirectInput 7 and older keeps one for
    /// any acquired mouse, exclusive or not, so a game that points with its
    /// Windows cursor in a menu has one too: it counts only for a game that
    /// opts in (MADEIRA_POINTER_RAW_LOOK=1), like `raw`.
    static let llHook: UInt32 = 0x2
    /// Any raw mouse registration. SDL keeps one only while its relative
    /// (mouse-look) mode is on, but other engines may keep one in their menus,
    /// so it counts only for a game that opts in (MADEIRA_POINTER_RAW_LOOK=1).
    static let raw: UInt32 = 0x4

    /// - enabled: MADEIRA_POINTER_READER (and the mouse-routing fixes);
    /// - rawLook: MADEIRA_POINTER_RAW_LOOK, the game's own config.
    static func readsMotion(flags: UInt32, enabled: Bool, rawLook: Bool) -> Bool {
        guard enabled else { return false }
        if flags & rawCapture != 0 { return true }
        return rawLook && flags & (raw | llHook) != 0
    }

    /// For the log line: "raw-capture+raw", or "cursor" when it reads none.
    static func describe(_ flags: UInt32) -> String {
        var parts: [String] = []
        if flags & rawCapture != 0 { parts.append("raw-capture") }
        if flags & llHook != 0 { parts.append("ll-hook") }
        if flags & raw != 0 { parts.append("raw") }
        return parts.isEmpty ? "cursor" : parts.joined(separator: "+")
    }
}

/// Pointer lock that follows the program's cursor (iPad): lock while it hides
/// its cursor and the pointer is over the game view, release when it shows one
/// or loses focus. Only a program that is live locks the pointer: its driver
/// reported within `liveWindow`. A lock whose program stopped reporting while
/// the mouse keeps moving (the program exited) is released after `staleAfter`.
enum AutoLock {
    static let hiddenDelay = 0.5
    static let liveWindow = 1.0
    static let staleAfter = 2.0
    static let moving = 0.5

    enum Action: Equatable { case lock, unlock, none }

    static func decide(locked: Bool, lockedByUs: Bool, cursorShown: Bool, hiddenFor: Double,
                       pointerOver: Bool, focused: Bool, sinceReport: Double, sinceMotion: Double) -> Action {
        if locked {
            guard lockedByUs else { return .none }
            if cursorShown || !focused { return .unlock }
            if sinceMotion < moving && sinceReport > staleAfter { return .unlock }
            return .none
        }
        if !cursorShown && hiddenFor >= hiddenDelay && pointerOver && focused
            && sinceReport <= liveWindow && sinceMotion < moving {
            return .lock
        }
        return .none
    }
}

/// A game's mouse options (Game details › Controls › Mouse). Read from the session's
/// environment, which holds madeira.cfg's value with the game's own `env.` line exported
/// over it, so the defaults here are today's behaviour and nothing changes unless the
/// player sets one. Read per use: the app sets a game's lines for each launch.
///
///   env.MADEIRA_MOUSE_SPEED = 0.1...4          touch-pad, look-zone and pointer motion, 1 = as before
///   env.MADEIRA_STICK_MOUSE_SPEED = 0.1...4    a controller stick that moves the mouse, 1 = as before
///   env.MADEIRA_MOUSE_INVERT_Y = 1             look zone, stick and pointer relative motion go the other way up
///   env.MADEIRA_MOUSE_SWAP_BUTTONS = 1         left and right swap for a real mouse and for touch clicks
struct MouseTuning: Equatable {
    static let speedRange = 0.1...4.0
    var speed = 1.0
    var stickSpeed = 1.0
    var invertY = false
    var swapButtons = false

    init() {}

    init(_ env: (String) -> String?) {
        func speedValue(_ name: String) -> Double {
            guard let s = env(name).flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }), s.isFinite else { return 1.0 }
            return min(max(s, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        }
        func flag(_ name: String) -> Bool {
            env(name).map { $0.trimmingCharacters(in: .whitespaces) == "1" } ?? false
        }
        speed = speedValue("MADEIRA_MOUSE_SPEED")
        stickSpeed = speedValue("MADEIRA_STICK_MOUSE_SPEED")
        invertY = flag("MADEIRA_MOUSE_INVERT_Y")
        swapButtons = flag("MADEIRA_MOUSE_SWAP_BUTTONS")
    }

    static var current: MouseTuning { MouseTuning { getenv($0).map { String(cString: $0) } } }

    /// Multiplies a vertical motion term: -1 when Y is inverted.
    var yFactor: Double { invertY ? -1 : 1 }

    /// A pointer event's flags with the left and right button bits exchanged
    /// (LEFTDOWN 0x2 / LEFTUP 0x4 with RIGHTDOWN 0x8 / RIGHTUP 0x10); anything else is kept.
    func swapped(_ flags: UInt32) -> UInt32 {
        guard swapButtons else { return flags }
        let left = flags & 0x6, right = flags & 0x18
        return (flags & ~0x1E) | (left << 2) | (right >> 2)
    }

    func swapped(_ b: MouseButton) -> MouseButton {
        guard swapButtons else { return b }
        switch b {
        case .left: return .right
        case .right: return .left
        default: return b
        }
    }
}

// MARK: - Device glue

final class HardwareInput: ObservableObject {
    static let shared = HardwareInput()

    // MARK: switches

    /// MADEIRA_HWINPUT=0: no keyboard/mouse bridging, no pointer recognisers,
    /// no touch filter, no drawn cursor; the app behaves as it did before this
    /// file existed.
    static let enabled = flag("MADEIRA_HWINPUT", defaultOn: true)
    /// MADEIRA_INPUT_FOCUS=0: keyboard and mouse reach the program whatever
    /// has focus (the program still gets nothing while the app is inactive:
    /// held input is released then).
    static let focusEnabled = enabled && flag("MADEIRA_INPUT_FOCUS", defaultOn: true)
    /// MADEIRA_DIRECT_CURSOR=0: no cursor is drawn on the game view, motion
    /// stays relative there and the pointer never locks by itself; the driver
    /// reports nothing.
    static let directCursorEnabled = enabled && flag("MADEIRA_DIRECT_CURSOR", defaultOn: true)
    /// MADEIRA_POINTER_ABSOLUTE=0: the program's cursor never follows the iOS
    /// pointer's position; all motion is relative.
    static let absoluteEnabled = enabled && flag("MADEIRA_POINTER_ABSOLUTE", defaultOn: true)
    /// MADEIRA_POINTER_LOCK=0: the pointer is never locked and no lock button
    /// or chord is offered.
    static let lockEnabled = enabled && flag("MADEIRA_POINTER_LOCK", defaultOn: true)
    /// MADEIRA_POINTER_AUTOLOCK=0: the pointer locks only on request, not
    /// while the program hides its cursor (see `AutoLock`).
    static let autoLockEnabled = lockEnabled && flag("MADEIRA_POINTER_AUTOLOCK", defaultOn: true)
    /// MADEIRA_POINTER_READER=0: how the program reads the mouse is ignored; a
    /// program that shows its cursor follows the pointer's position even while
    /// it reads raw or hooked mouse motion (see `MouseReader`).
    static let readerEnabled = enabled && flag("MADEIRA_POINTER_READER", defaultOn: true)
    /// MADEIRA_POINTER_LOCK_NOTICE=0: no notice when iPadOS refuses the pointer lock (see `LockRefusedNotice`).
    /// MADEIRA_LOCK_RETRY=0: do not ask iPadOS again when it drops a pointer lock we still want.
    static let lockRetryEnabled = lockEnabled && flag("MADEIRA_LOCK_RETRY", defaultOn: true)

    /// MADEIRA_WHEEL_FLUSH=0: a scroll step smaller than one notch is not rounded up to a notch.
    static let wheelFlushEnabled = flag("MADEIRA_WHEEL_FLUSH", defaultOn: true)

    /// MADEIRA_LOCK_BUTTON=0: no "Mouse lock" row in the Session panel and no "Mouse unlocked" pop-up.
    static let lockButtonEnabled = lockEnabled && flag("MADEIRA_LOCK_BUTTON", defaultOn: true)

    static let lockNoticeEnabled = lockEnabled && flag("MADEIRA_POINTER_LOCK_NOTICE", defaultOn: true)

    /// MADEIRA_MOUSE_ROUTING=0 restores the pre-PR desktop cursor routing,
    /// button callbacks, surface touches and key-window-only pointer lock.
    /// Read once from madeira.cfg (env.MADEIRA_MOUSE_ROUTING); restart to apply.
    static let mouseRoutingEnabled = flag("MADEIRA_MOUSE_ROUTING", defaultOn: true)

    /// MADEIRA_LOGI_SIDE_BUTTONS=0: the side buttons of a Logitech mouse stay as the mouse sends them; Madeira asks
    /// a Logitech mouse for the real side-button press and release over Bluetooth otherwise. Restart to apply.
    static let logiSideButtonsEnabled = mouseRoutingEnabled && flag("MADEIRA_LOGI_SIDE_BUTTONS", defaultOn: true)

    /// MADEIRA_TOUCH_AS_FINGER=1 (opt-in, off by default): a tap that looks like a
    /// synthesised AssistiveTouch / AirDroid click is NOT dropped while a mouse is
    /// active; it runs the finger path at the tap's own place instead of waiting for
    /// the mouse position (which can be stale, at the top left). Read once from
    /// madeira.cfg (env.MADEIRA_TOUCH_AS_FINGER); restart to apply. Off: unchanged.
    static let touchAsFinger = flag("MADEIRA_TOUCH_AS_FINGER", defaultOn: false)

    /// Only `0` disables a default-on switch; only `1` enables a default-off one.
    private static func flag(_ name: String, defaultOn: Bool) -> Bool {
        guard let value = MadeiraConfig.get("env.\(name)") ?? ProcessInfo.processInfo.environment[name]
        else { return defaultOn }
        return defaultOn ? value != "0" : value == "1"
    }

    /// Whether pointer lock can do anything on this device. `prefersPointerLocked`
    /// is an iPad mechanism; iPhone's on-screen cursor belongs to AssistiveTouch
    /// and ignores it. No API reports this, so the idiom is the detection.
    static var pointerLockAvailable: Bool { lockEnabled && UIDevice.current.userInterfaceIdiom != .phone }

    /// iPhone: the mouse arrives only through AssistiveTouch.
    static var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    /// The desktop session (explorer on a virtual desktop). Read per use: the
    /// app sets MADEIRA_DESKTOP for each launch.
    static var desktopMode: Bool {
        guard let v = getenv("MADEIRA_DESKTOP") else { return false }
        return v.pointee == 49  // '1'
    }

    /// MADEIRA_POINTER_HIDDEN_ABSOLUTE=1 (a game's own config): the program's
    /// cursor follows the iOS pointer's position even while it hides the Windows
    /// cursor, and the pointer never locks by itself. For a game that hides the
    /// cursor only to draw its own at the cursor position (STONKS-9800): relative
    /// HID deltas lack the iOS pointer's acceleration, so its cursor lagged the
    /// pointer and stopped short of the screen edges. Read per use: the app sets
    /// a game's env lines for each launch. Default off.
    static var hiddenCursorAbsolute: Bool {
        guard let v = getenv("MADEIRA_POINTER_HIDDEN_ABSOLUTE") else { return false }
        return String(cString: v) == "1"
    }

    /// MADEIRA_POINTER_RAW_LOOK=1 (a game's own config): while the program has
    /// raw mouse input registered at all, or a low-level mouse hook (DirectInput
    /// 7 and older), it reads motion: relative moves, its
    /// cursor is not drawn and the pointer locks as for a hidden cursor. For an
    /// SDL game that turns its relative mode on for mouse-look but leaves its
    /// Windows cursor showing (Counter-Strike 2). Read per use. Default off.
    static var rawLook: Bool {
        guard let v = getenv("MADEIRA_POINTER_RAW_LOOK") else { return false }
        return String(cString: v) == "1"
    }

    /// MADEIRA_POINTER_LOCK_ON_START=1 (a game's own config): the pointer is
    /// treated as relative from the start of the game, as if Relative mouse were
    /// on, so it locks without the game first hiding its cursor. For a game that
    /// reads mouse-look but never hides the Windows cursor and has no raw input
    /// for MADEIRA_POINTER_RAW_LOOK to see. From upstream Madeira pull request
    /// 625 by alantangok. Read per use. Default off.
    static var lockOnStart: Bool {
        guard let v = getenv("MADEIRA_POINTER_LOCK_ON_START") else { return false }
        return String(cString: v) == "1"
    }

    /// The desktop's live size in guest pixels (IOSDisplayShim): the session
    /// default until a program changes the display mode, which resizes it.
    private static func desktopSize() -> (w: Int, h: Int) {
        var w: Int32 = 0, h: Int32 = 0
        winios_screen_size(&w, &h)
        return (w > 0 ? Int(w) : 1024, h > 0 ? Int(h) : 768)
    }

    /// A program on the game view, with its cursor drawn by this file.
    private var directCursorLive: Bool { Self.directCursorEnabled && !Self.desktopMode }

    /// MADEIRA_TOUCH_CURSOR=0: in Relative pointer mode a finger draws no cursor on the game view and a tap does not
    /// click (a direct, non-Dock session). See `PointerPolicy.touchPoints`.
    static let touchCursorEnabled = mouseRoutingEnabled && directCursorEnabled && flag("MADEIRA_TOUCH_CURSOR", defaultOn: true)

    // MARK: published state

    @Published private(set) var keyboardConnected = false
    @Published private(set) var mouseConnected = false
    /// The iOS system pointer is hidden and pinned, and GCMouse deltas keep
    /// arriving at the screen edges. See `PointerLock`.
    @Published private(set) var pointerLocked = false
    /// iPhone: a mouse enumerated but nothing came out of it in 10 s. Raised
    /// once per session, dismissable, cleared the instant a delta lands.
    @Published private(set) var assistiveTouchHint = false
    /// iPad: iPadOS refused the pointer lock (`LockRefusedNotice`). Raised once
    /// per game, gone after a few seconds or as soon as the lock is granted.
    @Published private(set) var lockRefusedHint = false
    /// We want the pointer locked, the app is in front, and iPadOS still has not
    /// locked it after the automatic retries. Drives the pop-up and the panel row.
    @Published private(set) var lockDropped = false
    func setLockDropped(_ on: Bool) {
        guard Self.lockButtonEnabled, on != lockDropped else { return }
        lockDropped = on
        log("pointer lock dropped: \(on ? "shown to the player" : "cleared")")
    }
    private var lockRefusedShown = false
    private var lockRefusedGeneration = 0

    /// Which path is carrying the mouse. Pointer lock is correct for `.gcmouse`
    /// and fatal for `.uikit` (`prefersPointerLocked` is exactly the switch
    /// that tells UIKit to stop delivering pointer events).
    enum MousePath: String { case none, gcmouse, uikit }
    @Published private(set) var mousePath: MousePath = .none

    /// True while a hardware keyboard delivers raw key events. The text bridge
    /// (MetalBackedView's UIKeyInput) receives the same presses from UIKit, so
    /// it stands aside while this is true instead of typing every key twice.
    /// An explicit test session can route UIKit's synthetic typing while the
    /// library keyboard owns first responder. Raw gameplay resumes on Done.
    private var libraryTypingOwnsKeys: Bool {
        getenv("MADEIRA_XCTEST_TYPING").map { String(cString: $0) } == "1"
            && LibraryKeyboard.input?.isFirstResponder == true
    }
    var handlesTyping: Bool { Self.enabled && keyboardConnected && !libraryTypingOwnsKeys }

    // MARK: focus (main thread)

    private var appActive = true
    /// The app is active, the game view is on screen and nothing is presented
    /// over it. Read by PadStickMouse.
    private(set) var baseFocused = true
    private var keyboardFocused = true
    private var mouseFocused = true
    /// UIKit reports the pointer's position (hover): on iPad from the start,
    /// so the mouse belongs to the program only once the pointer is over the
    /// game view; on iPhone (AssistiveTouch) only if a hover ever arrives.
    /// Without it the mouse is routed by click focus.
    private var hoverSeen = false
    private var pointerOver = false
    private var clickFocus = ClickFocus()
    private var focusTimer: Timer?
    private weak var observedWindow: UIWindow?
    private var refreshing = false
    private var refreshAgain = false

    // MARK: held state (main thread)

    private var keys = FocusGate<Int32>()
    private var keysPosted = HeldEdges<Int32>()
    // Defer Command until its partner is known: Command-V must not open the
    // guest Start menu. A Command tap or another chord still reaches Windows.
    private var deferredCommands: Set<Int32> = []
    private var pasteText = PasteQueue()
    private var pasteTimer: Timer?
    private var pasteInterval = 0.01
    /// Buttons whose press went to the program and are still down.
    private var gameButtons: Set<MouseButton> = []
    private var buttonsPosted = HeldEdges<MouseButton>()
    /// iPhone: presses waiting for the tap that says where they belong.
    private var pendingButtons: [MouseButton: (at: CFTimeInterval, released: Bool)] = [:]
    private var gcButtonSeen = false
    private var buttonRouteTraceCount = 0

    // MARK: cursor and lock state (main thread)

    private var cursorState = winios_direct_cursor_state()
    private var cursorHiddenSince: CFTimeInterval = 0
    /// Mouse-reader changes logged so far (the first 40 are).
    private var readerLogCount = 0
    /// The pointer left the game view and a motion reader kept the mouse (logged once).
    private var readerKeptLogged = false
    private var lastReportAt: CFTimeInterval = 0
    /// The mouse (or the right-stick mouse) is being used; a finger on the game
    /// view clears it. The drawn cursor shows only while this is true.
    private var mouseInUse = false
    /// touch-cursor: the last thing that moved the program's cursor was a finger in Relative mode.
    private var touchCursorInUse = false
    private var touchCursorLogged = false
    private var currentRoute: PointerRoute = .relative
    /// The last absolute position posted: the drawn cursor's position on the
    /// absolute route (the driver's report would trail it).
    private var lastAbsolute: (x: Int32, y: Int32)?
    private var lockedByUs = false
    /// The user released an automatic lock: leave it off until the program's
    /// cursor next changes visibility.
    private var autoLockSuppressed = false

    // MARK: motion state (motionLock)

    /// GCMouse's delivery queue. Serial (deltas stay ordered) and
    /// `.userInteractive`, so a mouse sample never waits behind a SwiftUI
    /// re-render on the main queue. Motion is posted from here directly:
    /// `winios_pointer` pushes into a mutex-guarded ring. Buttons hop to main.
    private let mouseQueue = DispatchQueue(label: "madeira.hwinput.mouse", qos: .userInteractive)
    // Owned exclusively by mouseQueue, including timer and callback delivery.
    private var rawProfiles: [ObjectIdentifier: GCMouseInput] = [:]
    private var rawButtons = RawMouseButtons<ObjectIdentifier>()
    private var buttonPoller: DispatchSourceTimer?
    /// Real press and release of a Logitech mouse's side buttons. Reports on mouseQueue.
    private lazy var logiSideButtons = LogiSideButtons(queue: mouseQueue) { [weak self] id, held in
        guard let self else { return }
        if let held {
            self.rawButtons.attach(id, held: [])
            self.deliverRawButtons(self.rawButtons.sample(id, held: held), source: "hidpp")
        } else {
            self.deliverRawButtons(self.rawButtons.detach(id), source: "hidpp")
        }
    }
    private var rawButtonTraceCount = 0
    private var lastButtonSampleLog: CFTimeInterval = 0
    private let motionLock = NSLock()
    private var carry = MotionCarry()
    private var wheel = WheelAccumulator()
    private var scrollSeq: UInt64 = 0
    private var auxTraceCount = 0
    private var scrollRawLogged = 0
    private var lastNotchAt: CFTimeInterval = 0
    /// `currentRoute`, for the mouse queue.
    private var route: PointerRoute = .relative
    private var mouseInUseMirror = false
    /// A GCMouse delta inside this many seconds means the hand is on the mouse
    /// and a `.direct` touch is AssistiveTouch's, not a finger's.
    private static let mouseActiveWindow: CFTimeInterval = 2.0
    private var lastGCDeltaAt: CFTimeInterval = 0
    private var lastGCButtonAt: CFTimeInterval = 0
    private var gcDeltaLive = false
    private var rawSeq = 0
    private var tickDX = 0.0, tickDY = 0.0, tickWheel = 0
    private var tickerArmed = false
    private var desktopCursorSynced = false
    // Delivery statistics, reported every 10 s while diagnostics are on.
    private static let deliveryWindow: CFTimeInterval = 10.0
    private var devCount = 0
    private var devLastAt: CFTimeInterval = 0
    private var devGapSum = 0.0
    private var devGapMax = 0.0
    private var devWindowStart: CFTimeInterval = 0

    // MARK: bookkeeping (main thread)

    private var started = false
    /// GameController hands the same GCMouse back from `mice()`, `current` and
    /// the notifications; the identity set decides what is news.
    private var attachedMice = Set<ObjectIdentifier>()
    private var gcDeltaSeen = false
    private var gcButtonsSeen = Set<MouseButton>()
    private var uikitSeen = false
    private var touchClassLogged = 0
    private var touchAsFingerLogged = false
    private var touchFilter = TouchSequenceFilter<ObjectIdentifier>()
    private var surfaceButtonTraceCount = 0
    private var surfaceMotionNoted = false
    private var phoneLockNoted = false
    private var hintArmed = false
    private var ticker: Timer?
    private var tickKeys = 0

    private static let moveFlag: UInt32 = 0x0001
    private static let absoluteFlag: UInt32 = 0x8000

    private var diagnostics: Bool { InputSettings.shared.diagnostics }
    /// Either GameController stream has spoken: the UIKit fallback stands aside.
    private var gcLive: Bool { gcDeltaSeen || gcButtonSeen }

    // MARK: - lifecycle

    /// Idempotent. Called once from MadeiraApp's onAppear.
    func start() {
        guard !started else { return }
        started = true
        log("enabled=\(Self.enabled ? 1 : 0) focus=\(Self.focusEnabled ? 1 : 0) "
            + "cursor=\(Self.directCursorEnabled ? 1 : 0) absolute=\(Self.absoluteEnabled ? 1 : 0) "
            + "lock=\(Self.lockEnabled ? 1 : 0) autolock=\(Self.autoLockEnabled ? 1 : 0) "
            + "mouse-routing=\(Self.mouseRoutingEnabled ? 1 : 0) reader=\(Self.readerEnabled ? 1 : 0)")
        log("phone pointer: \(String(cString: madeira_phone_pointer_status())) lock-available=\(Self.pointerLockAvailable ? 1 : 0)")
        guard Self.enabled else { return }
        appActive = UIApplication.shared.applicationState == .active
        hoverSeen = UIDevice.current.userInterfaceIdiom != .phone
        if Self.directCursorEnabled {
            // Called on a Wine thread, at most once per main-queue turn.
            winios_direct_cursor_enable {
                DispatchQueue.main.async { HardwareInput.shared.directCursorChanged() }
            }
        }
        PadStickMouse.shared.start()

        let nc = NotificationCenter.default
        nc.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] n in
            self?.attachKeyboard(n.object as? GCKeyboard)
        }
        nc.addObserver(forName: .GCKeyboardDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.detachKeyboard()
        }
        nc.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] n in
            self?.attachMouse(n.object as? GCMouse, why: "connect")
        }
        nc.addObserver(forName: .GCMouseDidDisconnect, object: nil, queue: .main) { [weak self] n in
            self?.detachMouse(n.object as? GCMouse)
        }
        // A connected mouse that is not CURRENT is not routed to this app; the
        // moment it becomes current is the moment its handlers are worth
        // (re-)installing even though the device object did not change.
        nc.addObserver(forName: .GCMouseDidBecomeCurrent, object: nil, queue: .main) { [weak self] n in
            self?.attachMouse(n.object as? GCMouse, why: "became-current")
        }
        // The events that end a press are the ones you cannot count on: a key
        // held when the app resigns active never gets its up.
        for name in [UIApplication.willResignActiveNotification,
                     UIApplication.didEnterBackgroundNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.appActive = false
                self?.refreshFocus("app inactive")
            }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.appActive = true
            // A key let go while the app was away never sent its up: forget what was held then.
            // One that is still down stays away from the program until it is pressed again.
            if TouchPadRelease.on { self?.keys.reset() }
            if Self.lockRetryEnabled { PointerLock.appBecameActive() }
            self?.refreshFocus("app active")
        }
        // Not on memory warnings: games here run close to the memory limit and
        // get them mid-play, and a key released while still physically held
        // stays up until it is pressed again.
        // Another text input taking or giving back the keyboard, or a window
        // changing key status, changes focus at once rather than at the next poll.
        for name in [UITextField.textDidBeginEditingNotification, UITextField.textDidEndEditingNotification,
                     UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification,
                     UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshFocus("responder")
            }
        }

        // Devices attached before launch get no notification.
        inventory("startup")
        refreshFocus("start")
        // stderr becomes the session log only when Wine starts, seconds after
        // this runs; re-emit the (cheap, idempotent) inventory once it is.
        for delay in [10.0, 30.0, 90.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.inventory("t+\(Int(delay))s")
            }
        }
    }

    /// Enumerate and (re-)wire every pointing device by BOTH routes, `mice()`
    /// and `current`: they are not the same list and either can be empty.
    private func inventory(_ why: String) {
        let mice = GCMouse.mice()
        let cur = GCMouse.current
        log("inventory(\(why)): mice=\(mice.count) current=\(cur != nil) "
            + "keyboard=\(GCKeyboard.coalesced != nil) path=\(mousePath.rawValue) "
            + "gcDelta=\(gcDeltaSeen) uikit=\(uikitSeen) names=\(mice.map { $0.vendorName ?? "?" })")
        for (i, m) in mice.enumerated() { attachMouse(m, why: "\(why)/mice[\(i)]") }
        if let cur, !mice.contains(where: { $0 === cur }) { attachMouse(cur, why: "\(why)/current") }
        attachKeyboard(GCKeyboard.coalesced)
    }

    private func log(_ s: String) {
        fputs("[hwinput] \(s)\n", stderr)
    }

    /// The only place `mousePath` moves. `.gcmouse` is absorbing: once a raw
    /// HID delta has arrived, the UIKit path is redundant at best and a
    /// double count at worst.
    private func announcePath(_ p: MousePath) {
        guard p != mousePath, mousePath != .gcmouse else { return }
        mousePath = p
        log("mouse path: \(p.rawValue)")
    }

    /// Raw delta trace while diagnostics are on: all of the first 20, then
    /// 1 in 100. The first twenty tell a dead stream from an all-zero one.
    private func logRaw(_ src: String, _ dx: Double, _ dy: Double) {
        motionLock.lock(); rawSeq += 1; let n = rawSeq; motionLock.unlock()
        guard n <= 20 || n % 100 == 0 else { return }
        guard InputSettings.shared.diagnostics else { return }
        log(String(format: "raw %@ #%d dx=%.3f dy=%.3f", src, n, dx, dy))
    }

    /// Post an up for everything the program was told is held.
    private func releaseAll(_ why: String) {
        cancelPaste()
        deferredCommands.removeAll()
        let had = keysPosted.down.count + buttonsPosted.down.count
        keys.focusLost()
        pendingButtons.removeAll()
        gameButtons.removeAll()
        syncKeys()
        syncButtons()
        motionLock.lock(); carry.reset(); wheel.reset(); motionLock.unlock()
        if had > 0 { log("released \(had) held input(s) (\(why))") }
    }

    // MARK: - focus

    /// Everything that decides where input goes, re-evaluated from scratch.
    /// Cheap (a few property reads and one responder-chain walk); called on
    /// every focus-relevant event and four times a second while an input
    /// device is attached. Re-entrant calls (a lock change inside) coalesce.
    private func refreshFocus(_ why: String) {
        guard Self.enabled else { return }
        if refreshing { refreshAgain = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            evaluateFocus(why)
        } while refreshAgain
    }

    private func evaluateFocus(_ why: String) {
        installTouchObserver()
        let base = computeBaseFocus()
        let keyboard = base && !typingElsewhere() && !libraryTypingOwnsKeys
        // iPhone: the AssistiveTouch pointer's hover ends whenever it stops
        // against a screen edge, while GCMouse deltas keep coming; following
        // hover there dropped mouse-look at every edge. Clicks decide instead.
        let over = hoverSeen && !Self.isPhone ? pointerOver : clickFocus.onGame
        // iPad: a program that reads mouse motion keeps the mouse when the free
        // pointer leaves the game view (a letterbox bar, the screen edge) while
        // iPadOS refuses the lock; the hover exit blocked every delta there
        // ("pointer route: blocked" at each edge, CS2 on an iPad Pro M5).
        let mouse = base && (!Self.focusEnabled || pointerLocked || readsMotion || over || !gameButtons.isEmpty)
        if mouse && readsMotion && !over && !pointerLocked && !readerKeptLogged {
            readerKeptLogged = true
            log("mouse kept off the game view: the program reads mouse motion (\(why))")
        }
        baseFocused = base
        if base && relockPending { relockPending = false; DispatchQueue.main.async { PointerLock.relockNow() } }
        updateButtonPolling(active: Self.mouseRoutingEnabled && appActive && mouseConnected)
        if keyboard != keyboardFocused {
            keyboardFocused = keyboard
            if !keyboard { keys.focusLost(); deferredCommands.removeAll(); cancelPaste() }
            syncKeys()
            log("keyboard focus: \(keyboard ? "program" : "elsewhere") (\(why))")
        }
        if mouse != mouseFocused {
            mouseFocused = mouse
            if !mouse {
                pendingButtons.removeAll()
                gameButtons.removeAll()
                syncButtons()
                motionLock.lock(); carry.reset(); wheel.reset(); motionLock.unlock()
            }
            if diagnostics || !base { log("mouse focus: \(mouse ? "program" : "elsewhere") (\(why))") }
        }
        updateRoute()
        updateAutoLock()
        renderCursor()
        updateFocusTimer()
        // Scene roots can change without changing the desired lock value.
        if Self.mouseRoutingEnabled { PointerLock.refresh() }
    }

    /// The app is active, the game view is on screen in the foreground scene,
    /// and no sheet, alert, picker or menu controller is presented over any of
    /// the scene's windows.
    private func computeBaseFocus() -> Bool {
        guard appActive, UIApplication.shared.applicationState == .active else { return false }
        if LibraryModel.shared.enabled && LibraryModel.shared.menu { return false }
        guard Self.focusEnabled else { return true }
        guard let v = MetalBackedView.keyboardTarget, let w = v.window,
              !v.isHidden, !w.isHidden, v.alpha > 0.01 else { return false }
        if let scene = w.windowScene {
            if scene.activationState != .foregroundActive { return false }
            if scene.windows.contains(where: { $0.rootViewController?.presentedViewController != nil }) {
                return false
            }
        }
        return true
    }

    /// Another text input (a text field, a text view) is first responder. The
    /// game view's own text bridge is the program's, not "elsewhere".
    private func typingElsewhere() -> Bool {
        guard Self.focusEnabled, let fr = FirstResponder.current else { return false }
        return fr !== MetalBackedView.keyboardTarget && !(fr is LibraryKeyInput) && fr is UIKeyInput
    }

    /// Four times a second while a keyboard, mouse or controller is attached:
    /// a sheet or text field can take focus without any event reaching here.
    private func updateFocusTimer() {
        let want = Self.enabled && (keyboardConnected || mouseConnected || PadStickMouse.shared.controllerConnected)
        if want, focusTimer == nil {
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.refreshFocus("poll") }
            RunLoop.main.add(t, forMode: .common)
            focusTimer = t
        } else if !want, let t = focusTimer {
            t.invalidate()
            focusTimer = nil
        }
    }

    /// Controllers come and go through PadStickMouse; the poll follows them.
    func controllersChanged() { refreshFocus("controllers") }

    /// Every tap and click in the game view's window, for click focus.
    private func installTouchObserver() {
        guard let w = MetalBackedView.keyboardTarget?.window, w !== observedWindow else { return }
        observedWindow = w
        w.addGestureRecognizer(TouchFocusObserver())
    }

    /// TouchFocusObserver: a touch began somewhere in the game view's window.
    func touchBeganInWindow(_ t: UITouch) {
        guard Self.enabled, let game = MetalBackedView.keyboardTarget else { return }
        let onGame = t.view.map { $0.isDescendant(of: game) } ?? false
        clickFocus.touchBegan(onGame: onGame, at: CACurrentMediaTime())
        if !hoverSeen || Self.isPhone { refreshFocus(onGame ? "tap on the game view" : "tap elsewhere") }
    }

    // MARK: - keyboard

    private func attachKeyboard(_ kb: GCKeyboard?) {
        guard let kb else { return }
        guard let input = kb.keyboardInput else {
            if !keyboardConnected {
                log("keyboard connected: \(kb.vendorName ?? "keyboard") keyboardInput=NIL (no key stream)")
            }
            return
        }
        kb.handlerQueue = .main
        input.keyChangedHandler = { [weak self] _, _, code, pressed in
            self?.key(code, pressed)
        }
        if !keyboardConnected {
            keyboardConnected = true
            log("keyboard connected: \(kb.vendorName ?? "keyboard")")
            refreshFocus("keyboard connected")
        }
    }

    private func detachKeyboard() {
        cancelPaste()
        deferredCommands.removeAll()
        // A key held while the keyboard's battery dies never sends its up.
        keys.reset()
        syncKeys()
        keyboardConnected = GCKeyboard.coalesced?.keyboardInput != nil
        log("keyboard disconnected (coalesced still present=\(keyboardConnected))")
        refreshFocus("keyboard disconnected")
    }

    private func key(_ code: GCKeyCode, _ pressed: Bool) {
        tickKeys += 1
        guard let vk = HardwareKeyMap.vk(forHIDUsage: code.rawValue) else {
            // An unmapped key is a key the program did not receive; the usage
            // number names it exactly.
            if pressed { log("unmapped HID usage 0x\(String(code.rawValue, radix: 16))") }
            return
        }
        refreshFocus("key")
        let isCommand = vk == 0x5B || vk == 0x5C
        if !pressed, deferredCommands.remove(vk) != nil,
           keys.wanted(focused: keyboardFocused).contains(vk) {
            cancelPaste()
            SessionInput.key(vk, 1); SessionInput.key(vk, 0)
        }
        if pressed { keys.press(vk, focused: keyboardFocused) } else { keys.release(vk) }
        if pressed, keyboardFocused, isCommand, keys.physical.isSubset(of: [0x5B, 0x5C]) {
            deferredCommands.insert(vk)
        }
        if pressed, keyboardFocused, PasteText.isCommandV(vk, held: keys.physical) {
            // A first-responder text bridge owns UIKit's paste command. Do
            // not discard it merely because GCKeyboard is connected: UIKit
            // can consume the shortcut before the raw V callback arrives.
            for key in keys.physical { keys.block(key) }
            deferredCommands.removeAll()
            syncKeys()
            let responder = FirstResponder.current
            if responder !== MetalBackedView.keyboardTarget && !(responder is LibraryKeyInput) {
                pasteClipboard()
            }
            return
        }
        if pressed, !isCommand { cancelPaste() }
        if pressed, !isCommand, !deferredCommands.isEmpty {
            // Post the modifier BEFORE the other key, even though Windows VK
            // sort order places e.g. A before LWIN.
            let wanted = keysPosted.down.union(deferredCommands.intersection(keys.wanted(focused: keyboardFocused)))
            for command in keysPosted.update(wanted).down { SessionInput.key(postedKey(command), 1) }
            deferredCommands.removeAll()
        }
        if pressed, keyboardFocused, Self.pointerLockAvailable,
           HardwareKeyMap.isPointerLockChord(vk, held: keys.physical) {
            keys.block(vk)
            syncKeys()
            togglePointerLock(why: "Ctrl+Alt+P")
            return
        }
        syncKeys()
        startTicker()
    }

    private func syncKeys() {
        let edges = keysPosted.update(keys.wanted(focused: keyboardFocused).subtracting(deferredCommands))
        for vk in edges.up { SessionInput.key(postedKey(vk), 0) }
        for vk in edges.down { SessionInput.key(postedKey(vk), 1) }
    }

    /// Command as Control on the Wine desktop, when the setting says so (DesktopKeys). The same mapping
    /// posts a key's press and its release, so a held Command is never left down as Windows' key.
    private func postedKey(_ vk: Int32) -> Int32 {
        DesktopKeys.postedKey(vk, commandIsControl: InputSettings.shared.commandIsControl && LibraryModel.shared.activeEntry?.desktop == true)
    }

    /// Read only in response to an explicit paste gesture, never on a timer.
    func pasteClipboard() {
        guard canPaste, let text = UIPasteboard.general.string else { return }
        paste(text)
    }

    var canPaste: Bool { !LibraryModel.shared.menu && computeBaseFocus() && !typingElsewhere() }

    func paste(_ text: String) {
        guard canPaste else { return }
        deferredCommands.removeAll()
        // Held Command/Ctrl/Shift must not turn the inserted text into hotkeys.
        // Suppress held keys until release, rather than inventing another down.
        for vk in keys.physical { keys.block(vk) }
        syncKeys()
        LibraryKeyboard.input?.releaseModifiers()
        pasteText.append(text)
        guard pasteText.next != nil, pasteTimer == nil else { return }
        let interval = PasteText.interval(milliseconds: getenv("MADEIRA_PASTE_INTERVAL_MS").map { String(cString: $0) })
        pasteInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.advancePaste()
        }
        pasteTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func advancePaste() {
        guard canPaste, let stroke = pasteText.next else { cancelPaste(); return }
        // Retry the SAME scalar under queue pressure. A whole character's
        // down/up (and Shift, or a UTF-16 surrogate pair) is drained together.
        if SessionInput.text(stroke.scalar, stroke.vk, stroke.shift ? 1 : 0, Int32(pasteInterval * 1000)) != 0 {
            pasteText.advance()
            if pasteText.next == nil {
                pasteTimer?.invalidate(); pasteTimer = nil
            }
        }
    }

    func cancelPaste() {
        pasteTimer?.invalidate(); pasteTimer = nil; pasteText.cancel()
        SessionInput.cancelText()
    }

    // MARK: - mouse

    // HANDLER SIGNATURES, since a wrong one compiles and then never fires:
    //   mouseInput.mouseMovedHandler  : (GCMouseInput, Float, Float) -> Void
    //   button.valueChangedHandler    : (GCControllerButtonInput, Float, Bool) -> Void
    //   scroll.valueChangedHandler    : (GCControllerDirectionPad, Float, Float) -> Void
    // `pressedChangedHandler` and `valueChangedHandler` on a button share one
    // type, so assigning to the wrong one type-checks and changes semantics.
    private func attachMouse(_ mouse: GCMouse?, why: String) {
        guard let mouse else { return }
        let fresh = attachedMice.insert(ObjectIdentifier(mouse)).inserted
        guard let m = mouse.mouseInput else {
            if fresh {
                log("mouse connected: \(mouse.vendorName ?? "mouse") via=\(why) mouseInput=NIL "
                    + "(no GC delta stream; UIKit indirect-pointer path only)")
            }
            noteMousePresent()
            return
        }
        mouse.handlerQueue = mouseQueue
        m.mouseMovedHandler = { [weak self] _, dx, dy in
            self?.moved(Double(dx), Double(dy))
        }
        if Self.mouseRoutingEnabled {
            let device = ObjectIdentifier(mouse)
            mouseQueue.async { [weak self] in
                guard let self else { return }
                let inputs = Self.buttonInputs(m)
                self.rawProfiles[device] = m
                self.rawButtons.attach(device, held: Self.heldButtons(inputs))
                for (b, input) in inputs {
                    input.valueChangedHandler = { [weak self] _, value, pressed in
                        guard let self, self.rawProfiles[device] != nil else { return }
                        let edges = self.rawButtons.update(device, button: b, down: value > 0)
                        self.traceButton("callback", "b=\(b.rawValue) value=\(value) pressed=\(pressed)")
                        self.deliverRawButtons(edges, source: "callback")
                    }
                }
            }
        } else {
            m.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in
                self?.gcButton(.left, pressed)
            }
            m.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                self?.gcButton(.right, pressed)
            }
            m.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                self?.gcButton(.middle, pressed)
            }
            for (i, aux) in (m.auxiliaryButtons ?? []).enumerated() where i < 2 {
                let b: MouseButton = i == 0 ? .x1 : .x2
                aux.pressedChangedHandler = { [weak self] _, _, pressed in self?.gcButton(b, pressed) }
            }
        }
        m.scroll.valueChangedHandler = { [weak self] _, x, y in
            let wheel = GCMouseWheel.axes(Double(x), Double(y))
            self?.scrolled(wheel.dx, wheel.dy, flush: true)
        }
        noteMousePresent()
        if Self.logiSideButtonsEnabled, LogiSideButtons.isLogitech(mouse.vendorName) { logiSideButtons.start() }
        if fresh {
            log("mouse connected: \(mouse.vendorName ?? "mouse") via=\(why) "
                + "current=\(GCMouse.current === mouse) right=\(m.rightButton != nil) "
                + "middle=\(m.middleButton != nil) aux=\(m.auxiliaryButtons?.count ?? 0)")
        }
    }

    /// Both attach routes: a pointing device exists. Says nothing about
    /// whether it REPORTS.
    private func noteMousePresent() {
        if !mouseConnected {
            mouseConnected = true
            refreshFocus("mouse connected")
        }
        armAssistiveTouchHint()
    }

    private func detachMouse(_ mouse: GCMouse?) {
        if let mouse {
            let device = ObjectIdentifier(mouse)
            attachedMice.remove(device)
            mouseQueue.async { [weak self] in
                guard let self else { return }
                self.rawProfiles.removeValue(forKey: device)
                // Main already released posted buttons and cleared source
                // authority. Do not re-establish it with a stale queued up.
                _ = self.rawButtons.detach(device)
            }
        }
        gcButtonsSeen.removeAll()
        pendingButtons.removeAll()
        gameButtons.removeAll()
        syncButtons()
        let remaining = GCMouse.mice()
        // The UIKit path never depended on a GCMouse object; only a GC-less AND
        // UIKit-less state is "no mouse".
        mouseConnected = !remaining.isEmpty || uikitSeen
        if remaining.isEmpty {
            gcDeltaSeen = false
            gcButtonSeen = false
            attachedMice.removeAll()
            motionLock.lock(); gcDeltaLive = false; motionLock.unlock()
            if mousePath == .gcmouse { mousePath = .none; log("mouse path: none") }
            setPointerLocked(false, byUs: false, why: "mouse disconnected")
            setMouseInUse(false)
        }
        log("mouse disconnected: \(mouse?.vendorName ?? "?") (remaining=\(remaining.count) "
            + "path=\(mousePath.rawValue))")
        refreshFocus("mouse disconnected")
    }

    private static func buttonInputs(_ m: GCMouseInput) -> [(MouseButton, GCControllerButtonInput)] {
        var inputs: [(MouseButton, GCControllerButtonInput)] = [(.left, m.leftButton)]
        if let right = m.rightButton { inputs.append((.right, right)) }
        if let middle = m.middleButton { inputs.append((.middle, middle)) }
        for (i, input) in (m.auxiliaryButtons ?? []).prefix(2).enumerated() {
            inputs.append((i == 0 ? .x1 : .x2, input))
        }
        return inputs
    }

    private static func heldButtons(_ inputs: [(MouseButton, GCControllerButtonInput)]) -> Set<MouseButton> {
        Set(inputs.compactMap { $0.1.value > 0 ? $0.0 : nil })
    }

    /// Sample actual values to recover an edge whose callback was not delivered.
    /// No hold timeout: a stationary held button remains down until its value
    /// is zero. Callback delivery still preserves clicks between timer ticks.
    private func updateButtonPolling(active: Bool) {
        mouseQueue.async { [weak self] in
            guard let self else { return }
            if !active {
                self.buttonPoller?.cancel()
                self.buttonPoller = nil
            } else if self.buttonPoller == nil {
                // Do not replay a press made while polling was suspended.
                for (device, profile) in self.rawProfiles {
                    self.deliverRawButtons(self.rawButtons.resume(device, held: Self.heldButtons(Self.buttonInputs(profile))),
                                           source: "resume")
                }
                let timer = DispatchSource.makeTimerSource(queue: self.mouseQueue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
                timer.setEventHandler { [weak self] in self?.sampleMouseButtons() }
                self.buttonPoller = timer
                timer.resume()
            }
        }
    }

    private func sampleMouseButtons() {
        let now = CACurrentMediaTime()
        let report = InputSettings.shared.diagnostics && now - lastButtonSampleLog >= 10
        if report { lastButtonSampleLog = now }
        for (device, profile) in rawProfiles {
            let inputs = Self.buttonInputs(profile)
            deliverRawButtons(rawButtons.sample(device, held: Self.heldButtons(inputs)), source: "sample")
            if report {
                let values = inputs.map { "\($0.0.rawValue)=\($0.1.value)/\($0.1.isPressed)" }.joined(separator: " ")
                log("button sample: \(values)")
            }
        }
    }

    private func traceButton(_ source: String, _ detail: String) {
        // X1/X2 (mouse 4/5): stamp every edge so the log shows how long iPadOS says they were held.
        if detail.hasPrefix("b=3") || detail.hasPrefix("b=4"), auxTraceCount < 60 {
            auxTraceCount += 1
            log("aux button \(source) t=\(Int(CACurrentMediaTime() * 1000) % 100000)ms: \(detail)")
        }
        rawButtonTraceCount += 1
        if rawButtonTraceCount <= 80 || (InputSettings.shared.diagnostics && rawButtonTraceCount % 100 == 0) {
            log("button \(source) #\(rawButtonTraceCount): \(detail)")
        }
    }

    private func deliverRawButtons(_ edges: (up: [MouseButton], down: [MouseButton]), source: String) {
        for b in edges.up { traceButton(source, "b=\(b.rawValue) up"); gcButton(b, false) }
        for b in edges.down { traceButton(source, "b=\(b.rawValue) down"); gcButton(b, true) }
    }

    /// GameController reports y pointing UP, like a desk; Windows reports y
    /// pointing DOWN, like a screen. The negation is that difference. Runs on
    /// `mouseQueue`. On the absolute route the program's cursor follows the
    /// pointer's position instead, and the delta only says the mouse is in use.
    private func moved(_ dx: Double, _ dy: Double) {
        let now = CACurrentMediaTime()
        logRaw("gcmouse", dx, dy)
        noteDelivery(now)
        var first = false, wake = false
        motionLock.lock()
        let r = route
        if dx != 0 || dy != 0 {
            lastGCDeltaAt = now
            if !gcDeltaLive { gcDeltaLive = true; first = true }
            if !mouseInUseMirror { mouseInUseMirror = true; wake = true }
        }
        motionLock.unlock()
        // Post before the main hop: the delta is the thing with a deadline.
        if r == .relative { postMotion(dx, -dy) }
        if first || wake {
            let isFirst = first
            DispatchQueue.main.async { [weak self] in
                if isFirst { self?.firstGCDelta() }
                self?.setMouseInUse(true)
            }
        }
    }

    private func firstGCDelta() {
        gcDeltaSeen = true
        announcePath(.gcmouse)
        if assistiveTouchHint { assistiveTouchHint = false }
        refreshFocus("first GCMouse delta")
    }

    /// The single place a screen-down delta becomes Windows motion, shared by
    /// the GCMouse handler and the UIKit fallback so both use the same gain
    /// and the same carry. Callable from either queue.
    private func postMotion(_ dx: Double, _ dy: Double) {
        // One aligned Double read of a value only the slider writes.
        let tuning = MouseTuning.current
        let gain = InputSettings.shared.sensMouse * tuning.speed
        motionLock.lock()
        let d = carry.add(dx, dy * tuning.yFactor, gain: gain)
        motionLock.unlock()
        postRelative(d.dx, d.dy)
    }

    /// Post one integer relative move (RELATIVE: see the header comment).
    /// Also the controller right-stick mouse's exit (`PadStickMouse`), which
    /// keeps its own carry and checks focus itself. Callable from either queue.
    func postRelative(_ dx: Int32, _ dy: Int32) {
        guard Self.enabled, dx != 0 || dy != 0 else { return }
        let desktop = Self.desktopMode
        motionLock.lock()
        tickDX += Double(dx); tickDY += Double(dy)
        var syncCursor = false
        if desktop, !desktopCursorSynced { desktopCursorSynced = true; syncCursor = true }
        motionLock.unlock()
        SessionInput.pointer(dx, dy, Self.moveFlag, 0)
        if desktop { followDesktopCursor(dx, dy, sync: syncCursor) }
        bumpTicker()
    }

    /// Desktop session only: relative motion moves nothing that the drawn
    /// arrow follows (winios_pointer draws only absolute positions). Keep
    /// MetalBackedView's trackpad cursor, which is also the touch trackpad's
    /// position, in step and draw it there. The first time, one absolute move
    /// to the new position puts Wine's cursor at the same place, so the two
    /// agree from then on (until a program moves or clips its cursor itself;
    /// the next touch or absolute move re-syncs them).
    private func followDesktopCursor(_ dx: Int32, _ dy: Int32, sync: Bool) {
        DispatchQueue.main.async {
            // BCD dd2fe9c: mouse-look must not receive a second, absolute cursor move.
            guard !Self.mouseRoutingEnabled || HardwareInput.shared.cursorShownForRoute else { return }
            let cur = MetalBackedView.cursor
            let desk = Self.desktopSize()
            let p = DesktopCursor.advance(x: Double(cur.x), y: Double(cur.y), dx: dx, dy: dy,
                                          width: desk.w, height: desk.h)
            MetalBackedView.cursor = CGPoint(x: p.x, y: p.y)
            if sync && (!Self.mouseRoutingEnabled || HardwareInput.shared.cursorShownForRoute) {
                // Also draws the arrow (winios_pointer draws absolute moves).
                SessionInput.pointer(Int32(p.x), Int32(p.y), Self.moveFlag | Self.absoluteFlag, 0)
            } else {
                winios_cursor_move(Int32(p.x), Int32(p.y))
            }
        }
    }

    /// Absolute route: put the program's cursor where the iOS pointer is on
    /// the game view. Main thread.
    private func postAbsolute(_ p: CGPoint, in view: UIView) {
        guard let gameView = view as? MetalBackedView,
              p.x.isFinite, p.y.isFinite, view.bounds.width > 0, view.bounds.height > 0 else { return }
        let desktop = Self.desktopMode
        // Use the finger's mapping, including the active resolution, the
        // library's scaling mode and any fitted desktop window.
        let (x, y) = gameView.mapPoint(p)
        let s = (x: x, y: y)
        setMouseInUse(true)
        if let last = lastAbsolute, last.x == s.x, last.y == s.y { return }
        lastAbsolute = s
        if desktop {
            // The touch trackpad continues from here; the compositor's arrow
            // follows the absolute move.
            MetalBackedView.cursor = CGPoint(x: Int(s.x), y: Int(s.y))
            motionLock.lock(); desktopCursorSynced = true; motionLock.unlock()
        }
        SessionInput.pointer(s.x, s.y, Self.moveFlag | Self.absoluteFlag, 0)
        updateTracking()
        renderCursor()
    }

    /// Delivery cadence while diagnostics are on, once every 10 s from the
    /// mouse queue. `rate` near 60/s means the accessibility layer coalesces to
    /// the display; a `gap max` far above the mean is a sample that waited.
    private func noteDelivery(_ now: CFTimeInterval) {
        var line: String?
        motionLock.lock()
        if devWindowStart == 0 { devWindowStart = now }
        if devLastAt != 0 {
            let gap = now - devLastAt
            devGapSum += gap
            if gap > devGapMax { devGapMax = gap }
        }
        devLastAt = now
        devCount += 1
        let span = now - devWindowStart
        if span >= Self.deliveryWindow {
            let gaps = max(devCount - 1, 1)
            line = String(format: "delivery %.1fs: events=%d rate=%.1f/s gap mean=%.1fms max=%.1fms",
                          span, devCount, Double(devCount) / span,
                          devGapSum / Double(gaps) * 1000, devGapMax * 1000)
            devWindowStart = now; devCount = 0; devGapSum = 0; devGapMax = 0
        }
        motionLock.unlock()
        if let line, InputSettings.shared.diagnostics { log(line) }
    }

    /// GCMouse button handlers run on `mouseQueue`. The timestamp is taken
    /// here, before the hop: it is what `shouldIgnore` and click focus compare
    /// a tap against.
    private func gcButton(_ b: MouseButton, _ pressed: Bool) {
        let t = CACurrentMediaTime()
        motionLock.lock(); lastGCButtonAt = t; motionLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.buttonChanged(b, pressed, at: t)
        }
    }

    /// A press goes to the program only if it has the mouse's focus when the
    /// press happens; a release always follows its press. Main thread.
    private func buttonChanged(_ b: MouseButton, _ pressed: Bool, at t: CFTimeInterval) {
        gcButtonSeen = true
        gcButtonsSeen.insert(b)
        if pressed {
            setMouseInUse(true)
            refreshFocus("button")
            if !baseFocused {
                // nothing: the program does not have focus
            } else if !Self.focusEnabled || pointerLocked || hoverSeen {
                if mouseFocused { gameButtons.insert(b) }
            } else if let toGame = clickFocus.route(buttonAt: t, now: CACurrentMediaTime()) {
                if toGame { gameButtons.insert(b) }
            } else {
                pendingButtons[b] = (t, false)
                DispatchQueue.main.asyncAfter(deadline: .now() + ClickFocus.window) { [weak self] in
                    self?.resolvePendingButton(b)
                }
            }
        } else {
            if let p = pendingButtons[b] { pendingButtons[b] = (p.at, true) }
            gameButtons.remove(b)
        }
        syncButtons()
        buttonRouteTraceCount += 1
        if buttonRouteTraceCount <= 80 {
            log("button route: b=\(b.rawValue) down=\(pressed) base=\(baseFocused) mouse=\(mouseFocused) "
                + "locked=\(pointerLocked) posted=\(buttonsPosted.down.contains(b))")
        }
        // A drag that left the game view keeps the mouse only while held.
        if !pressed && gameButtons.isEmpty { refreshFocus("button up") }
        startTicker()
    }

    /// iPhone: the tap that carries this press has had its chance to arrive.
    private func resolvePendingButton(_ b: MouseButton) {
        guard let p = pendingButtons.removeValue(forKey: b) else { return }
        let toGame = baseFocused
            && (clickFocus.route(buttonAt: p.at, now: CACurrentMediaTime()) ?? clickFocus.onGame)
        guard toGame else { return }
        gameButtons.insert(b)
        syncButtons()
        if p.released {
            gameButtons.remove(b)
            syncButtons()
        }
    }

    private func syncButtons() {
        let tuning = MouseTuning.current
        let edges = buttonsPosted.update(Set(gameButtons.map { tuning.swapped($0) }))
        for b in edges.up { let e = b.event(down: false); SessionInput.pointer(0, 0, e.flags, e.data) }
        if !edges.down.isEmpty { postCommandForClick() }   // (hunt-command-click)
        for b in edges.down { let e = b.event(down: true); SessionInput.pointer(0, 0, e.flags, e.data) }
    }

    /// (hunt-command-click) A Command held back until its partner is known (`key`) goes down before a click too, where it
    /// works as Control. As Windows' key it stays held back: that key does nothing to a click.
    /// Off: env.MADEIRA_HUNT_COMMAND_CLICK = 0.
    private func postCommandForClick() {
        let held = deferredCommands.filter { postedKey($0) != $0 }
        guard !held.isEmpty, MadeiraConfig.flag("MADEIRA_HUNT_COMMAND_CLICK") else { return }
        let wanted = keysPosted.down.union(held.intersection(keys.wanted(focused: keyboardFocused)))
        for command in keysPosted.update(wanted).down { SessionInput.key(postedKey(command), 1) }
        deferredCommands.subtract(held)
    }

    /// Reached from the mouse queue (GCMouse scroll) and from main (UIKit,
    /// which only scrolls a view the pointer is over).
    private func scrolled(_ x: Double, _ y: Double, flush: Bool = false) {
        motionLock.lock()
        let blocked = route == .blocked
        let notches = blocked ? [] : wheel.add(x, y)
        tickWheel += notches.count
        scrollSeq &+= 1
        let seq = scrollSeq
        let left = (wheel.x != 0 || wheel.y != 0)
        let nowT = CACurrentMediaTime()
        if !notches.isEmpty { lastNotchAt = nowT }
        let quiet = nowT - lastNotchAt > 0.25
        var logN = 0
        if scrollRawLogged < 20 { scrollRawLogged += 1; logN = scrollRawLogged }
        motionLock.unlock()
        if logN > 0 { log("raw scroll #\(logN): x=\(x) y=\(y) -> \(notches.count) notch(es)") }
        for n in notches { SessionInput.pointer(0, 0, n.flags, UInt32(bitPattern: n.delta)) }
        if !notches.isEmpty { bumpTicker() }
        // A wheel step smaller than one notch used to wait for the next step,
        // so one slow click did nothing. If nothing follows, send it now.
        if Self.wheelFlushEnabled, flush, quiet, notches.isEmpty, left, !blocked {
            mouseQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.flushScroll(ifSeq: seq)
            }
        }
    }

    private func flushScroll(ifSeq seq: UInt64) {
        motionLock.lock()
        guard scrollSeq == seq, route != .blocked else { motionLock.unlock(); return }
        let notches = wheel.flushRemainder()
        tickWheel += notches.count
        motionLock.unlock()
        for n in notches { SessionInput.pointer(0, 0, n.flags, UInt32(bitPattern: n.delta)) }
        if !notches.isEmpty { bumpTicker() }
    }

    // MARK: - route, drawn cursor and automatic lock

    /// The program reads mouse motion, whatever its cursor shows (`MouseReader`).
    private var readsMotion: Bool {
        MouseReader.readsMotion(flags: cursorState.reader,
                                enabled: Self.readerEnabled && Self.mouseRoutingEnabled,
                                rawLook: Self.rawLook)
    }

    private var cursorShownForRoute: Bool {
        PointerPolicy.cursorShown(desktop: Self.desktopMode, directEnabled: Self.directCursorEnabled,
                                  reports: cursorState.reports, shown: cursorState.shown != 0,
                                  routingEnabled: Self.mouseRoutingEnabled, relative: InputSettings.shared.relative || Self.lockOnStart,
                                  hiddenAbsolute: Self.hiddenCursorAbsolute, readsMotion: readsMotion)
    }

    private func updateRoute() {
        let r = PointerPolicy.route(focused: mouseFocused, hover: hoverSeen, locked: pointerLocked,
                                    cursorShown: cursorShownForRoute, absoluteAllowed: Self.absoluteEnabled)
        if r != currentRoute {
            currentRoute = r
            if r != .absolute { lastAbsolute = nil }
            motionLock.lock(); route = r; carry.reset(); motionLock.unlock()
            if diagnostics { log("pointer route: \(r.rawValue)") }
        }
        updateTracking()
    }

    /// The driver's position reports are wanted while the drawn cursor follows
    /// Wine's cursor, and as the automatic lock's sign of a live program.
    private func updateTracking() {
        guard (Self.mouseRoutingEnabled ? Self.directCursorEnabled : directCursorLive) else { return }
        let on = (touchCursorInUse && touchPoints) || (mouseInUse && (currentRoute == .relative || lastAbsolute == nil))
        winios_direct_cursor_track(on ? 1 : 0)
    }

    private func setMouseInUse(_ on: Bool) {
        guard on != mouseInUse else { return }
        mouseInUse = on
        motionLock.lock(); mouseInUseMirror = on; motionLock.unlock()
        updateTracking()
        renderCursor()
    }

    /// The game is pointing with a cursor and a finger moves it (Relative mode).
    var touchPoints: Bool {
        PointerPolicy.touchPoints(enabled: Self.touchCursorEnabled, desktop: Self.desktopMode,
                                  relative: InputSettings.shared.relative, reports: cursorState.reports,
                                  shown: cursorState.shown != 0, reader: cursorState.reader)
    }

    /// A finger moved the program's cursor (`on`), or touched the game some other way.
    func setTouchCursor(_ on: Bool) {
        guard on != touchCursorInUse else { return }
        touchCursorInUse = on
        if on { lastAbsolute = nil }
        updateTracking()
        renderCursor()
    }

    /// PadStickMouse moved the program's cursor relatively: the drawn cursor
    /// follows Wine's position again.
    func stickMoved() {
        lastAbsolute = nil
        setMouseInUse(true)
        updateTracking()
    }

    /// WiniosCursor.c: the program changed its cursor, or Wine's cursor moved
    /// while tracked. Main thread.
    func directCursorChanged() {
        let before = cursorState
        winios_direct_cursor_get(&cursorState)
        let now = CACurrentMediaTime()
        lastReportAt = now
        if cursorState.image_serial != before.image_serial { DirectCursorOverlay.shared.loadImage() }
        let readerChanged = cursorState.reader != before.reader
        if readerChanged {
            readerLogCount += 1
            if readerLogCount <= 40 {
                log("program reads the mouse by: \(MouseReader.describe(cursorState.reader)) "
                    + "(motion=\(readsMotion ? 1 : 0) rawLook=\(Self.rawLook ? 1 : 0))")
            }
        }
        if before.reports == 0 || cursorState.shown != before.shown || readerChanged {
            if before.reports == 0 || cursorState.shown != before.shown {
                cursorHiddenSince = cursorState.shown != 0 ? 0 : now
            }
            if cursorState.shown != before.shown {
                autoLockSuppressed = false
                log("program cursor \(cursorState.shown != 0 ? "shown" : "hidden")")
            }
            refreshFocus(readerChanged ? "mouse reader" : "program cursor")
        } else {
            updateAutoLock()
            renderCursor()
        }
    }

    private func renderCursor() {
        guard directCursorLive else { return }
        // A program reading motion is turning, not pointing: its arrow (if it
        // leaves one up) is not where anything happens.
        let visible = (mouseInUse && mouseFocused && cursorState.shown != 0 && !readsMotion)
            || (touchCursorInUse && baseFocused && touchPoints)
        let pos = lastAbsolute ?? (x: cursorState.x, y: cursorState.y)
        DirectCursorOverlay.shared.render(visible: visible, x: pos.x, y: pos.y)
        if touchCursorInUse, visible, !touchCursorLogged {
            touchCursorLogged = true
            log("touch cursor: drawn at \(pos.x),\(pos.y), a tap clicks there")
        }
    }

    private func updateAutoLock() {
        guard Self.autoLockEnabled, !Self.hiddenCursorAbsolute,
              (Self.mouseRoutingEnabled ? Self.directCursorEnabled : directCursorLive),
              Self.pointerLockAvailable, mousePath == .gcmouse else {
            if pointerLocked && lockedByUs { setPointerLocked(false, byUs: true, why: "automatic lock unavailable") }
            return
        }
        let now = CACurrentMediaTime()
        motionLock.lock(); let lastDelta = lastGCDeltaAt; motionLock.unlock()
        // Adapted from BCD dd2fe9c (2026-10-27): relative mode need not report a hidden cursor.
        let relative = Self.mouseRoutingEnabled && (InputSettings.shared.relative || Self.lockOnStart)
        // A program that reads mouse motion (`MouseReader`) is captured like one
        // that hides its cursor, whatever its cursor shows.
        let motion = relative || readsMotion
        let shown = !motion && cursorState.shown != 0
        let hiddenFor = motion ? AutoLock.hiddenDelay
            : (cursorState.reports == 0 || cursorHiddenSince == 0 ? 0 : now - cursorHiddenSince)
        let sinceReport = Self.mouseRoutingEnabled && (Self.desktopMode || relative)
            ? 0 : (lastReportAt == 0 ? .infinity : now - lastReportAt)
        let action = AutoLock.decide(
            locked: pointerLocked, lockedByUs: lockedByUs, cursorShown: shown,
            hiddenFor: hiddenFor,
            pointerOver: pointerOver, focused: baseFocused,
            sinceReport: sinceReport,
            sinceMotion: lastDelta == 0 ? .infinity : now - lastDelta)
        switch action {
        case .lock where !autoLockSuppressed:
            setPointerLocked(true, byUs: true, why: relative ? "relative pointer mode"
                             : readsMotion ? "the program reads mouse motion" : "the program hides its cursor")
        case .unlock:
            setPointerLocked(false, byUs: true, why: shown ? "the program shows its cursor"
                             : baseFocused ? "the program stopped reporting" : "focus lost")
        default:
            break
        }
    }

    // MARK: - AssistiveTouch clicks that arrive as fingers

    /// True while a real mouse is in the user's hand: the GCMouse path won and
    /// a delta arrived inside the last `mouseActiveWindow` seconds.
    var mouseActive: Bool {
        guard mousePath == .gcmouse else { return false }
        motionLock.lock(); let t = lastGCDeltaAt; motionLock.unlock()
        return t != 0 && CACurrentMediaTime() - t < Self.mouseActiveWindow
    }

    /// Classify one touch and say whether the caller must drop it. Without
    /// this, AssistiveTouch's synthesised click runs the finger path: an
    /// absolute move to its cursor that snaps the program's cursor there,
    /// after which relative deltas resume from the new place (click, jump,
    /// drift back). The click itself is not lost: GCMouse already reported it.
    /// The first 30 classifications are logged with both signals.
    @discardableResult
    func shouldIgnore(_ t: UITouch, logging: Bool) -> Bool {
        guard Self.enabled else { return false }
        let radius = Double(t.majorRadius)
        motionLock.lock(); let btnAt = lastGCButtonAt; motionLock.unlock()
        let dt = btnAt == 0 ? Double.infinity : CACurrentMediaTime() - btnAt
        let synthesised = SynthesizedTouch.looksSynthesized(direct: t.type == .direct,
                                                            majorRadius: radius,
                                                            secondsSinceButton: dt)
        if logging, touchClassLogged < 30, mouseConnected {
            touchClassLogged += 1
            log(String(format: "touch classified %@ radius=%.2f dt=%@ active=%@",
                       synthesised ? "synthesized" : "finger", radius,
                       dt.isFinite ? String(format: "%.0fms", dt * 1000) : "never",
                       mouseActive ? "yes" : "no"))
        }
        let wouldDrop = synthesised && mouseActive && InputSettings.shared.ignoreTouchesWithMouse
        if Self.touchAsFinger, wouldDrop {
            if !touchAsFingerLogged {
                touchAsFingerLogged = true
                log(String(format: "touch-as-finger on (MADEIRA_TOUCH_AS_FINGER=1): synthesized taps are treated as finger taps, first radius=%.2f dt=%@",
                           radius, dt.isFinite ? String(format: "%.0fms", dt * 1000) : "never"))
            }
            return false
        }
        return wouldDrop
    }

    /// True when EVERY touch in the event is synthesised, the only case where
    /// dropping the whole callback is safe.
    func shouldIgnore(_ touches: Set<UITouch>, logging: Bool) -> Bool {
        guard !touches.isEmpty else { return false }
        var all = true
        for t in touches where !shouldIgnore(t, logging: logging) { all = false }
        return all
    }

    enum TouchPhase { case began, moved, ended, cancelled }

    /// Called first by each of MetalBackedView's touch overrides. Returns true
    /// when the touches belong to the mouse and must not reach the finger
    /// paths: an indirect-pointer touch is a mouse BUTTON (read off
    /// `UIEvent.buttonMask`), and its motion is carried by `PointerFallback`'s
    /// recognisers; a synthesised AssistiveTouch click is dropped. A real
    /// finger on the game view hides the drawn cursor: the finger is the
    /// pointer until the mouse moves again.
    func interceptTouches(_ touches: Set<UITouch>, _ event: UIEvent?, _ phase: TouchPhase) -> Bool {
        guard Self.enabled else { return false }
        if touches.contains(where: { $0.type == .indirectPointer }) {
            switch phase {
            case .moved: break
            case .cancelled: uikitButtons([])       // no mask worth reading: drop all
            case .began, .ended: pointerButtons(event, ending: phase == .ended)
            }
            return true
        }
        if !Self.mouseRoutingEnabled {
            let drop = shouldIgnore(touches, logging: phase == .began)
            if !drop, phase == .began { setMouseInUse(false) }
            return drop
        }
        var drop = !touches.isEmpty
        for touch in touches {
            let ignore = phase == .began && shouldIgnore(touch, logging: true)
            let consumed = touchFilter.consume(ObjectIdentifier(touch), beginning: phase == .began,
                                               ending: phase == .ended || phase == .cancelled, ignoreAtBegin: ignore)
            if !consumed { drop = false }
        }
        if !drop, phase == .began {
            // A mixed callback is forwarded whole by this interface. Every
            // admitted press must therefore retain its release.
            touchFilter.admit(Set(touches.map { ObjectIdentifier($0) }))
            setMouseInUse(false)
        }
        return drop
    }

    private func pointerButtons(_ event: UIEvent?, ending: Bool) {
        var mask = event?.buttonMask ?? []
        if ending {
            // A mask that still lists the button being released: if nothing
            // indirect is still down, nothing is held.
            let live = (event?.allTouches ?? []).filter {
                $0.type == .indirectPointer && $0.phase != .ended && $0.phase != .cancelled
            }
            if live.isEmpty { mask = [] }
        }
        var want: Set<MouseButton> = []
        if mask.contains(.primary) { want.insert(.left) }
        if mask.contains(.secondary) { want.insert(.right) }
        if mask.contains(UIEvent.ButtonMask.button(3)) { want.insert(.middle) }
        if mask.contains(UIEvent.ButtonMask.button(4)) { want.insert(.x1) }
        if mask.contains(UIEvent.ButtonMask.button(5)) { want.insert(.x2) }
        // UIKit's pointer-compatibility mode reports a click as a touch with an
        // empty mask. It is a left click.
        if !ending && want.isEmpty { want.insert(.left) }
        uikitButtons(want)
    }

    private func armAssistiveTouchHint() {
        guard !hintArmed, UIDevice.current.userInterfaceIdiom == .phone else { return }
        hintArmed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            guard let self, !self.gcDeltaSeen, !self.uikitSeen, self.mouseConnected else { return }
            self.assistiveTouchHint = true
            self.log("assistive-touch hint shown: mouse enumerated, no delta in 10s")
        }
    }

    func dismissAssistiveTouchHint() {
        guard assistiveTouchHint else { return }
        assistiveTouchHint = false
        log("assistive-touch hint dismissed")
    }

    /// A new game starts: its own once-per-game notices may show again.
    func gameSessionStarted() {
        lockDropped = false
        relockPending = false
        PointerLock.resetRetries()
        lockRefusedShown = false
        lockRefusedHint = false
        // The mouse's name and side button state, inside this game's own log.
        if Self.logiSideButtonsEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.inventory("game+15s") }
        }
    }

    /// PointerLock: a request has stood for `LockRefusedNotice.settle` seconds.
    func systemLockSettled(requested: Bool, locked: Bool, active: Bool) {
        if locked { dismissLockRefusedHint("the lock was granted"); return }
        guard !Self.isPhone else { return }   // iPhone has no lockable pointer (AssistiveTouch)
        guard LockRefusedNotice.shouldShow(enabled: Self.lockNoticeEnabled, requested: requested, locked: locked,
                                           active: active, shownThisGame: lockRefusedShown) else { return }
        lockRefusedShown = true
        lockRefusedHint = true
        lockRefusedGeneration += 1
        let generation = lockRefusedGeneration
        log("pointer lock refused notice shown: iPadOS did not lock the pointer (it locks only in Full Screen Apps)")
        DispatchQueue.main.asyncAfter(deadline: .now() + LockRefusedNotice.visibleFor) { [weak self] in
            guard let self, self.lockRefusedGeneration == generation else { return }
            self.dismissLockRefusedHint("timed out")
        }
    }

    func dismissLockRefusedHint(_ why: String = "dismissed") {
        guard lockRefusedHint else { return }
        lockRefusedHint = false
        log("pointer lock refused notice hidden (\(why))")
    }

    // MARK: - UIKit pointer: position (every path) and the indirect-pointer fallback
    //
    // Hover and pointer-drag positions drive the absolute route and pointer
    // focus on every path. Their deltas carry motion only on the fallback
    // path. Deltas are screen-down view points and BEST-EFFORT: an unlocked
    // iOS pointer is clamped to the screen, so at an edge the hover deltas
    // stop, and iOS has no API to warp or re-centre it. The GCMouse + pointer
    // lock path is the complete solution where the OS provides it.

    /// raw-abs-delta: the program has raw mouse input registered (MouseReader.raw / rawCapture).
    var readsRawMouse: Bool { cursorState.reader & (MouseReader.raw | MouseReader.rawCapture) != 0 }

    /// trackpad-auto-look: the program hides its cursor, as mouse look does. The touch trackpad then sends the
    /// finger's motion, not a position (Source games put the cursor back in the middle every frame and turn by
    /// how far it is from there). Asked once per touch. Off by default (a game that draws its own pointer hides
    /// Windows' too), on for Portal 2: env.MADEIRA_TRACKPAD_AUTO_LOOK = 1.
    var programLooks: Bool {
        guard Self.mouseRoutingEnabled, Self.directCursorEnabled, !Self.hiddenCursorAbsolute,
              cursorState.reports != 0, cursorState.shown == 0 else { return false }
        return MadeiraConfig.flag("MADEIRA_TRACKPAD_AUTO_LOOK", fallback: false)
    }

    /// Includes compatibility clicks reported as direct touches. Real surface
    /// touches likewise must not warp a camera already driven by the raw mouse.
    var hardwareOwnsRelativeMotion: Bool {
        Self.mouseRoutingEnabled && Self.enabled && gcDeltaSeen && currentRoute == .relative
    }

    func surfacePointerEvent(x: Int32, y: Int32, flags: UInt32, data: UInt32 = 0) -> SurfacePointerEvent? {
        let relative = hardwareOwnsRelativeMotion
        let event = SurfacePointerEvent.map(x: x, y: y, flags: flags, data: data, hardwareRelative: relative)
        if relative {
            if let event {
                surfaceButtonTraceCount += 1
                if surfaceButtonTraceCount <= 40 {
                    log(String(format: "surface button: in=0x%x out=0x%x data=%u (raw mouse owns motion)",
                               flags, event.flags, event.data))
                }
            } else if !surfaceMotionNoted {
                surfaceMotionNoted = true
                log("surface motion suppressed (raw mouse owns motion)")
            }
        }
        return event
    }

    /// Hover over the game view (`inside` false: the pointer left it).
    func pointerHovered(at p: CGPoint, in view: UIView, inside: Bool) {
        guard Self.enabled else { return }
        guard inside else {
            if pointerOver { pointerOver = false; refreshFocus("pointer left the game view") }
            return
        }
        if !hoverSeen || !pointerOver {
            hoverSeen = true
            pointerOver = true
            refreshFocus("pointer over the game view")
        }
        if currentRoute == .absolute { postAbsolute(p, in: view) }
    }

    /// A pointer drag (a button held) on the game view: hover is silent then.
    func pointerDragged(at p: CGPoint, in view: UIView) {
        guard Self.enabled, currentRoute == .absolute else { return }
        postAbsolute(p, in: view)
    }

    func uikitMoved(_ dx: CGFloat, _ dy: CGFloat, src: String) {
        guard Self.enabled, !gcLive else { return }     // the HID stream owns it
        guard dx != 0 || dy != 0 else { return }
        logRaw(src, Double(dx), Double(dy))
        noteUIKitPointer()
        setMouseInUse(true)
        guard currentRoute == .relative else { return }
        postMotion(Double(dx), Double(dy))
    }

    /// The complete set of buttons UIKit says are down, declared, not edged.
    /// These touches reach the game view only while the pointer is over it.
    func uikitButtons(_ want: Set<MouseButton>) {
        guard Self.enabled, Self.mouseRoutingEnabled || !gcLive else { return }
        // A raw movement report does not establish a source for mouse buttons.
        // Keep each raw-reported button authoritative; allow the fallback for
        // the others without dropping a raw hold or posting duplicate edges.
        let allowed = Self.mouseRoutingEnabled
            ? MouseButtonSources.merge(current: gameButtons, fallback: want,
                                       rawSeen: gcButtonsSeen, focused: baseFocused)
            : (baseFocused ? want : [])
        if !want.isEmpty { noteUIKitPointer(); setMouseInUse(true) }
        guard allowed != gameButtons else { return }
        gameButtons = allowed
        syncButtons()
        startTicker()
    }

    /// 14 points per notch, the ratio the touch trackpad's two-finger scroll uses.
    func uikitScroll(_ dxPoints: CGFloat, _ dyPoints: CGFloat) {
        guard Self.enabled, !gcLive else { return }
        guard dxPoints != 0 || dyPoints != 0 else { return }
        noteUIKitPointer()
        scrolled(Double(dxPoints) / 14.0, Double(dyPoints) / 14.0)
    }

    private func noteUIKitPointer() {
        guard !uikitSeen else { return }
        uikitSeen = true
        if assistiveTouchHint { assistiveTouchHint = false }
        noteMousePresent()
        announcePath(.uikit)
    }

    // MARK: - pointer lock

    /// The lock button and Ctrl+Alt+P. Releasing an automatic lock keeps it
    /// off until the program's cursor next changes visibility.
    /// "Lock again": the lock we want already stands in `pointerLocked`; iPadOS dropped it.
    func relockMouse() {
        guard mouseConnected, pointerLocked else { return }
        // With the Session panel open the program has no focus and no lock is wanted:
        // do it when focus returns (the panel closes).
        if baseFocused { PointerLock.relockNow() } else { relockPending = true }
    }
    private var relockPending = false

    func togglePointerLock(why: String = "toggle") {
        if pointerLocked {
            if lockedByUs { autoLockSuppressed = true }
            setPointerLocked(false, byUs: false, why: why)
        } else {
            setPointerLocked(true, byUs: false, why: why)
        }
    }

    private func setPointerLocked(_ on: Bool, byUs: Bool, why: String) {
        var want = on && mouseConnected && Self.lockEnabled
        // iPhone has no system pointer to lock (see `pointerLockAvailable`).
        // Nothing is lost: GCMouse deltas are raw HID reports and keep arriving
        // while the AssistiveTouch cursor sits against a screen edge.
        if want, !Self.pointerLockAvailable {
            if !phoneLockNoted {
                phoneLockNoted = true
                log("pointer lock: unavailable on iPhone (AssistiveTouch pointer)")
            }
            want = false
        }
        // Locking while UIKit carries the mouse would END it: the lock stops
        // UIKit pointer delivery, and this device has no GCMouse stream.
        if want, mousePath == .uikit {
            log("pointer lock refused (\(why)): path=uikit")
            want = false
        }
        guard want != pointerLocked else { return }
        if !want { setLockDropped(false) }
        pointerLocked = want
        lockedByUs = want && byUs
        PointerLock.refresh()
        log("pointer lock \(want ? "ON" : "OFF") (\(why)) path=\(mousePath.rawValue)")
        refreshFocus("pointer lock")
    }

    // MARK: - 1 Hz activity line (diagnostics only)

    /// `Timer` and `RunLoop.main` are main-thread objects; `tickerArmed` is
    /// the lock-guarded mirror the mouse queue reads.
    private func bumpTicker() {
        guard InputSettings.shared.diagnostics else { return }
        if Thread.isMainThread { startTicker(); return }
        motionLock.lock(); let armed = tickerArmed; motionLock.unlock()
        guard !armed else { return }
        DispatchQueue.main.async { [weak self] in self?.startTicker() }
    }

    private func startTicker() {
        guard ticker == nil, diagnostics else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
        motionLock.lock(); tickerArmed = true; motionLock.unlock()
    }

    private func tick() {
        motionLock.lock()
        let dx = tickDX, dy = tickDY, wheelN = tickWheel
        tickDX = 0; tickDY = 0; tickWheel = 0
        motionLock.unlock()
        let idle = tickKeys == 0 && wheelN == 0 && dx == 0 && dy == 0
            && keys.physical.isEmpty && gameButtons.isEmpty
        if idle || !diagnostics {
            // Nothing moved and nothing is held: stand down.
            ticker?.invalidate(); ticker = nil
            motionLock.lock(); tickerArmed = false; motionLock.unlock()
            return
        }
        let keyList = keysPosted.down.sorted().map { String(format: "%02x", $0) }.joined(separator: ",")
        log("keys_down=[\(keyList)] mouse_dx=\(Int(dx)) mouse_dy=\(Int(dy)) "
            + "buttons=\(gameButtons.sorted().map(\.rawValue)) wheel=\(wheelN) "
            + "lock=\(pointerLocked ? "on" : "off") path=\(mousePath.rawValue) route=\(currentRoute.rawValue) "
            + "focus=kb:\(keyboardFocused ? 1 : 0),mouse:\(mouseFocused ? 1 : 0) events=\(tickKeys)")
        tickKeys = 0
    }
}

/// UIKit has no public "current first responder". An action sent to nil goes
/// to the first responder and walks up the chain from there, so the first
/// object that receives it is the first responder (or, with none, whatever
/// UIKit starts from, which is never a text input).
private enum FirstResponder {
    static weak var found: UIResponder?

    static var current: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(UIResponder.madeiraReportFirstResponder),
                                        to: nil, from: nil, for: nil)
        return found
    }
}

extension UIResponder {
    @objc fileprivate func madeiraReportFirstResponder() {
        FirstResponder.found = self
    }
}


// ============================================================================
// POINTER LOCK.
//
// Request containment on the game's root and the app-owned overlay roots.
// SwiftUI can forward the preference to a child controller; these roots own
// the decision instead. Install per concrete hosting class, so a new root
// after scene reconstruction cannot silently lose the preference. The OS's
// resolved scene state is distinct from HardwareInput's requested state.
// ============================================================================

enum PointerLock {
    private final class WeakRoot {
        weak var controller: UIViewController?
        init(_ controller: UIViewController) { self.controller = controller }
    }
    private static var roots: [WeakRoot] = []
    private static weak var lastScene: UIWindowScene?
    private static var installedClasses = Set<ObjectIdentifier>()
    private static var lastRoots = Set<ObjectIdentifier>()
    private static var lastKeyRoot: ObjectIdentifier?
    private static var lastWanted: Bool?
    private static var observing = false
    private static var lastReport = ""

    /// Only controllers constructed by the app are registered; keyboard and
    /// other system windows must keep their own pointer-lock preferences.
    static func register(_ root: UIViewController) {
        guard HardwareInput.mouseRoutingEnabled else { return }
        include(root)
        refresh()
    }

    private static func include(_ root: UIViewController) {
        roots.removeAll { $0.controller == nil }
        if !roots.contains(where: { $0.controller === root }) { roots.append(WeakRoot(root)) }
    }

    private static var wanted: Bool {
        HardwareInput.shared.pointerLocked && HardwareInput.shared.baseFocused
    }

    /// Called on preference/focus changes and the existing focus poll. Re-ask
    /// only when the request, owned roots or key controller actually changed.
    static func refresh() {
        guard HardwareInput.mouseRoutingEnabled else { LegacyPointerLock.refresh(); return }
        DispatchQueue.main.async {
            let gameWindow = MetalBackedView.keyboardTarget?.window
            guard let scene = gameWindow?.windowScene ?? lastScene else { return }
            lastScene = scene
            if let root = gameWindow?.rootViewController { include(root) }
            let controllers = roots.compactMap(\.controller).filter {
                guard let window = $0.viewIfLoaded?.window else { return false }
                return window.windowScene === scene && !window.isHidden
            }
            let ids = Set(controllers.map { ObjectIdentifier($0) })
            let keyController = scene.windows.first(where: \.isKeyWindow)?.rootViewController
            let keyRoot = keyController.map { ObjectIdentifier($0) }
            let request = wanted
            guard ids != lastRoots || keyRoot != lastKeyRoot || request != lastWanted else { return }
            lastRoots = ids; lastKeyRoot = keyRoot; lastWanted = request
            if !observing {
                observing = true
                NotificationCenter.default.addObserver(forName: UIPointerLockState.didChangeNotification,
                                                       object: nil, queue: .main) { _ in
                    reportState("changed")
                    retryIfDropped("changed")
                    if (MetalBackedView.keyboardTarget?.window?.windowScene ?? lastScene)?.pointerLockState?.isLocked == true {
                        HardwareInput.shared.dismissLockRefusedHint("the lock was granted")
                    }
                }
            }
            for root in controllers {
                if request { install(on: root) }
                root.setNeedsUpdateOfPrefersPointerLocked()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { reportState("request") }
            if request {
                DispatchQueue.main.asyncAfter(deadline: .now() + LockRefusedNotice.settle) { settle() }
            }
        }
    }

    /// The request has had time to take. Only the lock's own answer counts:
    /// iPadOS grants or refuses it, and a refusal is what the notice is for.
    private static var retryCount = 0
    private static var lockedSince: CFTimeInterval?
    static func resetRetries() { retryCount = 0; lockedSince = nil; slowTries = 0 }

    /// iPadOS dropped a lock we still want (log: "requested=1 actual=0 ... active=true"
    /// and nothing asked again, because `refresh` skips an unchanged request).
    /// Ask again a few times, then leave it to the refused-lock notice.
    static func retryIfDropped(_ why: String) {
        guard HardwareInput.lockRetryEnabled, HardwareInput.mouseRoutingEnabled else { return }
        guard let scene = MetalBackedView.keyboardTarget?.window?.windowScene ?? lastScene else { return }
        if scene.pointerLockState?.isLocked == true {
            HardwareInput.shared.setLockDropped(false)
            // Count the tries as spent again only after the lock has held for a while.
            if lockedSince == nil {
                let stamp = CACurrentMediaTime()
                lockedSince = stamp
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    if lockedSince == stamp, scene.pointerLockState?.isLocked == true { retryCount = 0 }
                }
            }
            return
        }
        lockedSince = nil
        if !HardwareInput.shared.pointerLocked { HardwareInput.shared.setLockDropped(false); return }
        guard wanted else { return }   // panel open or app away: keep what we show
        if scene.activationState == .foregroundActive, retryCount >= 4 {
            HardwareInput.shared.setLockDropped(true)
            slowRetry()   // lock-slow-retry: keep asking quietly; the player's Esc + app switch is the same ask
            return
        }
        guard scene.activationState == .foregroundActive else { return }
        retryCount += 1
        let n = retryCount
        let delay = [0.3, 0.8, 1.6, 3.0][n - 1]
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard wanted, let scene = MetalBackedView.keyboardTarget?.window?.windowScene ?? lastScene,
                  scene.activationState == .foregroundActive, scene.pointerLockState?.isLocked != true else { return }
            for root in roots.compactMap(\.controller) where root.viewIfLoaded?.window?.windowScene === scene {
                root.setNeedsUpdateOfPrefersPointerLocked()
            }
            fputs("[hwinput] pointer lock re-requested (\(why), try \(n))\n", stderr)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { retryIfDropped("retry") }
        }
    }

    /// MADEIRA_LOCK_SLOW_RETRY=0 turns this off. After the four quick tries iPadOS may still
    /// refuse (log: "requested=1 actual=0 ... active=true", Arma 3 on iPad, 0.2.95, ~16 refusals vs
    /// 10 grants). The player got the lock back only by Esc + leaving and returning to the app, i.e.
    /// a fresh foreground activation. Ask again every 4 s (up to 30 times) while the lock is wanted
    /// and the app is in front, so the lock lands without that round trip. Unproven on device.
    private static var slowTries = 0
    private static var slowArmed = false
    private static func slowRetry() {
        guard (MadeiraConfig.gameValue("env.MADEIRA_LOCK_SLOW_RETRY").map { $0 != "0" } ?? MadeiraConfig.flag("MADEIRA_LOCK_SLOW_RETRY")), !slowArmed, slowTries < 30 else { return }
        slowArmed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            slowArmed = false
            guard wanted, let scene = MetalBackedView.keyboardTarget?.window?.windowScene ?? lastScene,
                  scene.activationState == .foregroundActive else { slowTries = 0; return }
            if scene.pointerLockState?.isLocked == true { slowTries = 0; return }
            slowTries += 1
            lastWanted = nil
            for root in roots.compactMap(\.controller) { root.setNeedsUpdateOfPrefersPointerLocked() }
            refresh()
            if slowTries <= 3 || slowTries % 10 == 0 {
                fputs("[hwinput] pointer lock slow retry \(slowTries)\n", stderr)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { retryIfDropped("slow") }
        }
    }

    /// The player pressed "Lock again": forget the retry history and ask afresh.
    static func relockNow() {
        retryCount = 0
        lastWanted = nil
        for root in roots.compactMap(\.controller) { root.setNeedsUpdateOfPrefersPointerLocked() }
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { retryIfDropped("button") }
    }

    /// The app became active again: forget what was last asked so the next refresh asks afresh.
    static func appBecameActive() {
        retryCount = 0
        lastWanted = nil
        refresh()
        // iPadOS may refuse quietly on return, with no change notification.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { retryIfDropped("app active") }
    }

    private static func settle() {
        guard let scene = MetalBackedView.keyboardTarget?.window?.windowScene ?? lastScene else { return }
        HardwareInput.shared.systemLockSettled(requested: wanted,
                                               locked: scene.pointerLockState?.isLocked == true,
                                               active: scene.activationState == .foregroundActive)
    }

    private static func install(on root: UIViewController) {
        guard let cls: AnyClass = object_getClass(root) else { return }
        guard installedClasses.insert(ObjectIdentifier(cls)).inserted else { return }
        let sel = NSSelectorFromString("prefersPointerLocked")
        let body: @convention(block) (AnyObject) -> Bool = { _ in wanted }
        let imp = imp_implementationWithBlock(body)
        if !class_addMethod(cls, sel, imp, "B@:") {
            _ = class_replaceMethod(cls, sel, imp, "B@:")
        }
        // A container's child preference otherwise supersedes its own getter.
        let childSel = NSSelectorFromString("childViewControllerForPointerLock")
        let childBody: @convention(block) (AnyObject) -> UIViewController? = { _ in nil }
        let childImp = imp_implementationWithBlock(childBody)
        if !class_addMethod(cls, childSel, childImp, "@@:") {
            _ = class_replaceMethod(cls, childSel, childImp, "@@:")
        }
        fputs("[hwinput] pointer lock owner installed on \(NSStringFromClass(cls))\n", stderr)
    }

    private static func reportState(_ why: String) {
        guard let scene = MetalBackedView.keyboardTarget?.window?.windowScene ?? lastScene else { return }
        let state = scene.pointerLockState
        let owners = roots.compactMap(\.controller).filter { $0.viewIfLoaded?.window?.windowScene === scene }
        let prefs = owners.map { $0.prefersPointerLocked ? "1" : "0" }.joined(separator: ",")
        let fullSize = scene.coordinateSpace.bounds.size == scene.screen.bounds.size
        let line = "requested=\(wanted ? 1 : 0) actual=\(state?.isLocked == true ? 1 : 0) "
            + "available=\(state != nil) active=\(scene.activationState == .foregroundActive) "
            + "fullSize=\(fullSize) owners=\(prefs) assistiveTouch=\(UIAccessibility.isAssistiveTouchRunning)"
        guard line != lastReport else { return }
        lastReport = line
        fputs("[hwinput] system pointer lock (\(why)): \(line)\n", stderr)
    }
}

extension LockRefusedNotice {
    /// Shown on the game (LibraryHUD) and in the developer layout's pointer row.
    static var text: String {
        L("Mouse leaving the game? In iPad Settings > Multitasking & Gestures, choose Full Screen Apps.")
    }
}

/// Shared with the Wine driver and desktop compositor; use the same cfg
/// precedence and startup snapshot as the Swift routing policy.
@_cdecl("winios_mouse_routing_enabled")
func winiosMouseRoutingEnabled() -> Int32 { HardwareInput.mouseRoutingEnabled ? 1 : 0 }

private enum LegacyPointerLock {
    private static var installed = false

    /// Re-ask UIKit for the preference. The root controller is re-resolved
    /// every time: a cached reference that went stale after a scene rebuild
    /// would silently stop updating it.
    static func refresh() {
        DispatchQueue.main.async {
            install()
            keyWindow()?.rootViewController?.setNeedsUpdateOfPrefersPointerLocked()
        }
    }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.phoneScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    private static func install() {
        guard !installed else { return }
        guard let root = keyWindow()?.rootViewController else {
            fputs("[hwinput] pointer lock: no key window yet (will retry)\n", stderr)
            return
        }
        guard let cls: AnyClass = object_getClass(root) else { return }
        let sel = NSSelectorFromString("prefersPointerLocked")
        let body: @convention(block) (AnyObject) -> Bool = { _ in
            HardwareInput.shared.pointerLocked
        }
        let imp = imp_implementationWithBlock(body)
        // "B@:": returns BOOL, takes self and _cmd. Add first; replace only if
        // this exact class already had one.
        if !class_addMethod(cls, sel, imp, "B@:") {
            _ = class_replaceMethod(cls, sel, imp, "B@:")
        }
        installed = true
        fputs("[hwinput] pointer lock installed on \(NSStringFromClass(cls))\n", stderr)
    }
}

/// Hides the iOS system pointer over the game surface, whether or not the lock
/// took: the program draws its own cursor at its own position.
final class PointerHider: NSObject, UIPointerInteractionDelegate {
    static let shared = PointerHider()

    func pointerInteraction(_ interaction: UIPointerInteraction,
                            styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()
    }

    /// One region, the whole surface, so the hidden style never lapses back to
    /// the system arrow between per-location regions.
    func pointerInteraction(_ interaction: UIPointerInteraction,
                            regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        guard let v = interaction.view else { return defaultRegion }
        return UIPointerRegion(rect: v.bounds)
    }
}

/// The pointer recognisers must never win an arbitration: they recognise
/// simultaneously with everything, and `cancelsTouchesInView = false` keeps raw
/// touch delivery intact, so a mouse can never steal a finger.
final class PointerGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = PointerGestureDelegate()

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool { false }
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { false }
}

/// Sees every touch that begins in the game view's window (fingers, pointer
/// clicks and AssistiveTouch's synthesised taps) and reports where it landed,
/// for click focus. It never recognises and never delays or cancels a touch.
final class TouchFocusObserver: UIGestureRecognizer {
    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = PointerGestureDelegate.shared
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for t in touches { HardwareInput.shared.touchBeganInWindow(t) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finishIfIdle(event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finishIfIdle(event) }

    /// Fail once every touch of the sequence is over, so UIKit resets it for
    /// the next one; failing earlier would hide a second finger's touch.
    private func finishIfIdle(_ event: UIEvent) {
        let live = (event.allTouches ?? []).contains { $0.phase != .ended && $0.phase != .cancelled }
        if !live { state = .failed }
    }
}

/// The mouse as UIKit sees it on the game surface. iOS splits one pointer into
/// three shapes:
///   * hover:  movement with no button down (absolute positions);
///   * drag:   movement WITH a button down (hover stops during a drag), a pan
///             restricted to `.indirectPointer`;
///   * scroll: the wheel, a pan that accepts no touch type at all.
/// Positions drive pointer focus and the absolute route on every path; the
/// deltas carry motion when GameController cannot see the mouse. Buttons are
/// indirect-pointer touches, handled by `HardwareInput.interceptTouches`. None
/// of this can touch a finger.
final class PointerFallback: NSObject {
    private static let key = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

    private var hoverLast = CGPoint.zero
    private var hoverHasLast = false
    private var panLast = CGPoint.zero
    private var scrollLast = CGPoint.zero

    /// Idempotent per view. Does nothing with MADEIRA_HWINPUT=0.
    static func install(on view: UIView) {
        guard HardwareInput.enabled else { return }
        guard objc_getAssociatedObject(view, key) == nil else { return }
        let f = PointerFallback()
        objc_setAssociatedObject(view, key, f, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        view.addInteraction(UIPointerInteraction(delegate: PointerHider.shared))

        let indirect = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        let hover = UIHoverGestureRecognizer(target: f, action: #selector(onHover(_:)))
        hover.cancelsTouchesInView = false
        hover.delegate = PointerGestureDelegate.shared
        view.addGestureRecognizer(hover)

        let drag = UIPanGestureRecognizer(target: f, action: #selector(onDrag(_:)))
        drag.allowedTouchTypes = indirect
        drag.allowedScrollTypesMask = []            // motion only; the wheel is separate
        drag.maximumNumberOfTouches = 1
        drag.cancelsTouchesInView = false
        drag.delaysTouchesBegan = false
        drag.delaysTouchesEnded = false
        drag.delegate = PointerGestureDelegate.shared
        view.addGestureRecognizer(drag)

        let scroll = UIPanGestureRecognizer(target: f, action: #selector(onScroll(_:)))
        scroll.allowedTouchTypes = []               // never a finger: scroll events only
        scroll.allowedScrollTypesMask = [.continuous, .discrete]
        scroll.cancelsTouchesInView = false
        scroll.delaysTouchesBegan = false
        scroll.delaysTouchesEnded = false
        scroll.delegate = PointerGestureDelegate.shared
        view.addGestureRecognizer(scroll)
    }

    @objc private func onHover(_ g: UIHoverGestureRecognizer) {
        guard let view = g.view else { return }
        // A hovering Apple Pencil is not a pointer.
        if #available(iOS 16.1, *), g.zOffset > 0 { return }
        let p = g.location(in: view)
        switch g.state {
        case .began:
            hoverLast = p; hoverHasLast = true
            HardwareInput.shared.pointerHovered(at: p, in: view, inside: true)
        case .changed:
            HardwareInput.shared.pointerHovered(at: p, in: view, inside: true)
            // No previous sample (re-entry, or a drag just ended): re-seed
            // instead of posting a jump.
            guard hoverHasLast else { hoverLast = p; hoverHasLast = true; return }
            let d = CGPoint(x: p.x - hoverLast.x, y: p.y - hoverLast.y)
            hoverLast = p
            HardwareInput.shared.uikitMoved(d.x, d.y, src: "hover")
        default:
            hoverHasLast = false
            HardwareInput.shared.pointerHovered(at: p, in: view, inside: false)
        }
    }

    @objc private func onDrag(_ g: UIPanGestureRecognizer) {
        guard let view = g.view else { return }
        // Translation, not location, for motion: it keeps accumulating past
        // the point where the clamped system pointer stops.
        let t = g.translation(in: view)
        switch g.state {
        case .began:
            panLast = .zero
            hoverHasLast = false
            HardwareInput.shared.pointerDragged(at: g.location(in: view), in: view)
        case .changed:
            HardwareInput.shared.pointerDragged(at: g.location(in: view), in: view)
            let d = CGPoint(x: t.x - panLast.x, y: t.y - panLast.y)
            panLast = t
            HardwareInput.shared.uikitMoved(d.x, d.y, src: "pan")
        default:
            panLast = .zero
            hoverHasLast = false
        }
    }

    @objc private func onScroll(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: g.view)
        switch g.state {
        case .changed:
            let d = CGPoint(x: t.x - scrollLast.x, y: t.y - scrollLast.y)
            scrollLast = t
            HardwareInput.shared.uikitScroll(d.x, d.y)
        default:
            scrollLast = .zero
        }
    }
}

/// The program's own cursor, drawn over the game view when it runs without a
/// virtual desktop (in the desktop session the compositor draws it). One
/// CALayer on MetalHostView, the window-level view that presents the game, so
/// it moves and scales with it; created the first time a mouse is used there.
/// The image and hotspot are the program's (driver_ios.c extracts them exactly
/// as for the desktop compositor); positions are Wine screen pixels on the
/// live guest surface that MetalBackedView.mapPoint also maps to. Main thread.
final class DirectCursorOverlay {
    static let shared = DirectCursorOverlay()

    private var layer: CALayer?
    private var image = winios_direct_cursor_state()
    private var serial: UInt32 = 0
    private var buffer = [UInt8](repeating: 0, count: Int(WINIOS_CURSOR_MAX) * Int(WINIOS_CURSOR_MAX) * 4)

    /// A new cursor image from the program (straight-alpha BGRA, as the
    /// compositor's winios_cursor_set takes it).
    func loadImage() {
        let s = buffer.withUnsafeMutableBytes { raw in
            winios_direct_cursor_copy_image(raw.baseAddress, raw.count, &image)
        }
        guard s != 0, s != serial else { return }
        serial = s
        let w = Int(image.w), h = Int(image.h)
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                | CGImageAlphaInfo.first.rawValue)
        guard let provider = CGDataProvider(data: Data(buffer[0..<(w * h * 4)]) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
                               decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ensureLayer().contents = cg
        CATransaction.commit()
    }

    func render(visible: Bool, x: Int32, y: Int32) {
        guard visible || layer != nil else { return }
        let l = ensureLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        l.isHidden = !visible
        if visible {
            let client = MetalBackedView.keyboardTarget?.pointerRect() ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
            let kx = MetalHostView.shared.bounds.width / client.width
            let ky = MetalHostView.shared.bounds.height / client.height
            let w = serial != 0 ? Int(image.w) : Self.arrowSize.w
            let h = serial != 0 ? Int(image.h) : Self.arrowSize.h
            let hx = serial != 0 ? Int(image.hot_x) : 0
            let hy = serial != 0 ? Int(image.hot_y) : 0
            l.bounds = CGRect(x: 0, y: 0, width: CGFloat(w) * kx, height: CGFloat(h) * ky)
            l.position = CGPoint(x: (CGFloat(Int(x) - hx) - client.minX) * kx,
                                 y: (CGFloat(Int(y) - hy) - client.minY) * ky)
        }
        CATransaction.commit()
    }

    private func ensureLayer() -> CALayer {
        if let l = layer { return l }
        let l = CALayer()
        l.anchorPoint = .zero
        l.zPosition = 10000
        l.magnificationFilter = .nearest
        l.isHidden = true
        l.contents = Self.arrow()
        MetalHostView.shared.layer.addSublayer(l)
        layer = l
        return l
    }

    /// Until the program's image arrives (or if it cannot be read): the same
    /// plain arrow the desktop compositor falls back to.
    private static let arrowSize = (w: 14, h: 21)
    private static func arrow() -> CGImage? {
        let r = UIGraphicsImageRenderer(size: CGSize(width: arrowSize.w, height: arrowSize.h))
        return r.image { _ in
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 0.5, y: 0.5))
            p.addLine(to: CGPoint(x: 0.5, y: 15.5))
            p.addLine(to: CGPoint(x: 4.2, y: 12.2))
            p.addLine(to: CGPoint(x: 7.0, y: 19.0))
            p.addLine(to: CGPoint(x: 9.6, y: 17.8))
            p.addLine(to: CGPoint(x: 6.8, y: 11.1))
            p.addLine(to: CGPoint(x: 11.8, y: 10.7))
            p.close()
            UIColor.white.setFill()
            p.fill()
            UIColor.black.setStroke()
            p.lineWidth = 1.0
            p.stroke()
        }.cgImage
    }
}

/// "Right stick controls mouse" (InputSettings.padRightStickMouse, default
/// OFF): a paired controller's right stick moves the mouse at a velocity, for
/// programs with no controller support of their own. A program that reads the
/// controller itself (XInput or DirectInput) already gets the right stick, and
/// feeding it to the mouse as well turns the camera twice and drags the
/// program's own cursor, hence opt-in. GamepadInput.swift keeps publishing the
/// stick to XInput either way; this only reads it. Gain: the Relative pointer
/// slider (`sensRel`), as for the fork's on-screen aim stick. It moves the
/// program's cursor only while the app is active with the game view on screen
/// and nothing presented over it.
final class PadStickMouse: ObservableObject {
    static let shared = PadStickMouse()

    /// A controller with an extended profile is attached (drives the toggle's
    /// visibility).
    @Published private(set) var controllerConnected = false

    private var profile: GCExtendedGamepad?
    private var link: CADisplayLink?
    private var carry = MotionCarry()
    private var appActive = true
    private var wanted = false
    private var started = false
    private var toggleSink: AnyCancellable?

    /// Idempotent; main thread. Nothing with MADEIRA_HWINPUT=0.
    func start() {
        guard !started, HardwareInput.enabled else { return }
        started = true
        let nc = NotificationCenter.default
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect,
                     .GCControllerDidBecomeCurrent] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshControllers()
            }
        }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.appActive = false
                self?.update()
            }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.appActive = true
            self?.refreshControllers()
        }
        // @Published publishes in willSet: take the new value from the sink.
        toggleSink = InputSettings.shared.$padRightStickMouse.sink { [weak self] on in
            DispatchQueue.main.async {
                self?.wanted = on
                self?.update()
            }
        }
        wanted = InputSettings.shared.padRightStickMouse
        refreshControllers()
    }

    /// The live profile is captured on main (re-fetching it elsewhere yielded
    /// stale axes on devices tested in the fork, see GamepadInput).
    private func refreshControllers() {
        let pads = GCController.controllers().filter { $0.extendedGamepad != nil }
        let current = GCController.current.flatMap { c in pads.contains { $0 === c } ? c : nil }
        profile = (current ?? pads.first)?.extendedGamepad
        let connected = profile != nil
        if connected != controllerConnected {
            controllerConnected = connected
            HardwareInput.shared.controllersChanged()
        }
        update()
    }

    private func update() {
        let want = appActive && wanted && profile != nil
        if want, link == nil {
            carry.reset()
            let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
            l.add(to: .main, forMode: .common)
            link = l
            fputs("[hwinput] right stick controls mouse: on\n", stderr)
        } else if !want, let l = link {
            l.invalidate()
            link = nil
            fputs("[hwinput] right stick controls mouse: off\n", stderr)
        }
    }

    @objc private func tick(_ l: CADisplayLink) {
        // Keyboard-and-mouse controller mode (PadKeyboardMouse) owns the stick:
        // moving the mouse here as well would double it.
        guard let p = profile, HardwareInput.shared.baseFocused, !GamepadInput.shared.keyboardMouseOn else { return }
        let tuning = MouseTuning.current
        let f = StickVelocity.frame(x: Double(p.rightThumbstick.xAxis.value),
                                    y: Double(p.rightThumbstick.yAxis.value),
                                    gain: InputSettings.shared.sensRel * tuning.stickSpeed,
                                    dt: l.targetTimestamp - l.timestamp)
        guard f.dx != 0 || f.dy != 0 else { return }
        let d = carry.add(f.dx, f.dy * tuning.yFactor, gain: 1)
        guard d.dx != 0 || d.dy != 0 else { return }
        HardwareInput.shared.stickMoved()
        HardwareInput.shared.postRelative(d.dx, d.dy)
    }
}


/// Keyboard, mouse and controller-as-mouse settings, in the developer layout's
/// existing pointer settings: shown under the key row while the pointer panel
/// (the cursor button) is open, and only for devices that are attached. The
/// iPhone AssistiveTouch hint shows whenever it is raised. Touch works
/// regardless of pointer lock, so the lock button here (with Ctrl+Alt+P) is
/// always a way out of it.
struct HardwareInputSettings: View {
    /// ContentView's `pointerPanel`.
    let open: Bool
    @ObservedObject private var hw = HardwareInput.shared
    @ObservedObject private var pad = PadStickMouse.shared
    @ObservedObject private var input = InputSettings.shared

    var body: some View {
        if HardwareInput.enabled && (hw.assistiveTouchHint || hw.lockRefusedHint
                                     || open && (hw.mouseConnected || pad.controllerConnected)) {
            VStack(alignment: .leading, spacing: 4) {
                if open && hw.mouseConnected {
                    HStack(spacing: 8) {
                        Image(systemName: "computermouse")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .accessibilityLabel("Mouse sensitivity")
                        Slider(value: $input.sensMouse, in: 0.10...8.0)
                        Text(String(format: "%.2f", input.sensMouse))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 38, alignment: .trailing)
                        if HardwareInput.pointerLockAvailable { lockButton }
                    }
                }
                if open && pad.controllerConnected {
                    Toggle(isOn: $input.padRightStickMouse) {
                        Label("Right stick controls mouse", systemImage: "gamecontroller")
                            .font(.system(size: 13))
                    }
                }
                if hw.assistiveTouchHint { hint }
                if hw.lockRefusedHint {
                    Text(LockRefusedNotice.text)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 4)
            .transition(.opacity)
        }
    }

    /// Three states: locked; unlocked on the raw HID path (locking is useful);
    /// unlocked on the UIKit path (locking is refused, it would stop pointer
    /// delivery). The glyph distinguishes them.
    private var lockButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            HardwareInput.shared.togglePointerLock()
        } label: {
            Image(systemName: hw.pointerLocked ? "cursorarrow.slash"
                  : hw.mousePath == .uikit ? "cursorarrow.click.badge.clock"
                  : "cursorarrow.motionlines")
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(.white.opacity(hw.pointerLocked ? 1.0 : 0.5))
                .frame(minWidth: 40, minHeight: 32)
                .background(Color.secondary.opacity(0.25))
                .cornerRadius(6)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hw.pointerLocked ? "Unlock pointer (Ctrl+Alt+P)" : "Lock pointer (Ctrl+Alt+P)")
    }

    /// The one thing the app cannot do for the user: on iPhone every pointer
    /// device is routed through AssistiveTouch.
    private var hint: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("Using a mouse? Turn on AssistiveTouch (Settings > Accessibility > Touch), then reopen Madeira.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                HardwareInput.shared.dismissAssistiveTouchHint()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
    }
}


/// Session panel row: shows whether the mouse lock was lost and lets the player
/// lock again. Own file so the settings-regroup tabs only add one call line.
/// Hidden when no mouse is connected, the lock is unavailable, or MADEIRA_LOCK_BUTTON=0.
struct MouseLockRow: View {
    @ObservedObject private var hw = HardwareInput.shared

    var body: some View {
        if HardwareInput.lockButtonEnabled && HardwareInput.pointerLockAvailable && hw.mouseConnected && hw.mousePath == .gcmouse && hw.pointerLocked {
            HStack {
                Text(L("Mouse lock"))
                if hw.lockDropped {
                    Text(L("Lost")).font(.caption).foregroundColor(.red)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Color.red.opacity(0.15), in: Capsule())
                } else if hw.pointerLocked {
                    Text(L("On")).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Button(L("Lock again")) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    HardwareInput.shared.relockMouse()
                }
            }.padRow("ss-lock", when: PadSessionMenu.on) { HardwareInput.shared.relockMouse() }
        }
    }
}

/// Pop-up on the game when the lock was lost and the automatic retries failed.
/// One tap re-locks. Fades by itself when the lock comes back.
struct MouseLockToast: View {
    @ObservedObject private var hw = HardwareInput.shared

    var body: some View {
        if HardwareInput.lockButtonEnabled && hw.lockDropped && hw.mouseConnected {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                HardwareInput.shared.relockMouse()
            } label: {
                Label(L("Mouse unlocked · Tap to lock"), systemImage: "computermouse")
                    .font(.callout)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .transition(.opacity)
        }
    }
}
