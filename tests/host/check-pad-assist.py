#!/usr/bin/env python3
"""Exercise gyro aim and turbo (app/Madeira/PadAssist.swift) without an iOS SDK.

Compiles the production pure section with swiftc: settings decoding, the gyro
to stick mapping (noise floor, sensitivity, anti-dead zone, inversion), the
controller and device axis frames, and turbo's press timing.
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/PadAssist.swift').read_text()
pure = source.split('// MARK: - Pure pad assist', 1)[1].split('// MARK: - Sensors', 1)[0]
macros = (root / 'app/Madeira/PadMacros.swift').read_text()
pure += macros.split('// MARK: - Pure pad macros', 1)[1].split('// MARK: - Settings rows', 1)[0]
gamepad = (root / 'app/Madeira/GamepadInput.swift').read_text()
assert 'if !PadMacroRows.enabled { settings?.macros = [] }' in gamepad and 'macroPlayer.apply(macros, raw: raw, to: &pad' in gamepad
tests = r'''
func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-6) -> Bool { abs(a - b) <= tolerance }
let ms: UInt64 = 1_000_000

// Settings: older or partial files decode with defaults; an unknown choice falls back.
let decoder = JSONDecoder()
let empty = try! decoder.decode(PadAssistSettings.self, from: Data("{}".utf8))
assert(empty == PadAssistSettings() && empty.isOff && empty.sensitivity == 1 && empty.antiDeadzone == 0.25 && empty.turboRate == 10)
let partial = try! decoder.decode(PadAssistSettings.self, from: Data(#"{"gyro":true,"when":"LT","source":"sideways","turbo":["A","RT"]}"#.utf8))
assert(partial.gyro && partial.when == .lt && partial.source == .auto && !partial.isOff)
assert(partial.turboMask == 0x1000 && !partial.swapAxes)
var full = PadAssistSettings()
full.gyro = true; full.source = .device; full.turn = .roll; full.sensitivity = 2; full.invertY = true; full.swapAxes = true; full.turbo = ["X", "LB"]
let again = try! decoder.decode(PadAssistSettings.self, from: try! JSONEncoder().encode(full))
assert(again == full && again.turboMask == 0x4100)

// Gyro to stick.
var s = PadAssistSettings()
s.gyro = true; s.antiDeadzone = 0
let still = GyroAim.stick(turn: 1.5, pitch: 1, settings: s)
assert(still.x == 0 && still.y == 0)                       // under the noise floor
var move = GyroAim.stick(turn: 150, pitch: 0, settings: s)
assert(near(move.x, 1) && near(move.y, 0))                 // full scale at sensitivity 1
move = GyroAim.stick(turn: 75, pitch: 0, settings: s)
assert(near(move.x, 0.5))
move = GyroAim.stick(turn: 600, pitch: 0, settings: s)
assert(near(move.x, 1))                                     // clamped
s.antiDeadzone = 0.25
move = GyroAim.stick(turn: 75, pitch: 0, settings: s)
assert(near(move.x, 0.625))                                 // 0.25 + 0.75 * 0.5
move = GyroAim.stick(turn: 0, pitch: 3, settings: s)
assert(move.y > 0.25 && move.y < 0.27 && move.x == 0)       // slow aim clears the game's dead zone
s.antiDeadzone = 0; s.sensitivity = 2; s.invertX = true; s.invertY = true
move = GyroAim.stick(turn: 30, pitch: -30, settings: s)
assert(near(move.x, -0.4) && near(move.y, 0.4))
s.sensitivity = 100
move = GyroAim.stick(turn: 15, pitch: 0, settings: s)
assert(near(move.x, -0.4))                                  // sensitivity capped at 4
assert(GyroAim.stick(turn: .nan, pitch: 0, settings: s).x == 0)

// Gyro to mouse: 8 pixels a degree at sensitivity 1, down is positive.
var m = PadAssistSettings()
var px = GyroAim.mouse(turn: 100, pitch: 50, dt: 0.01, settings: m)
assert(near(px.dx, 8) && near(px.dy, -4))
let quiet = GyroAim.mouse(turn: 1, pitch: 1, dt: 0.01, settings: m)
assert(quiet.dx == 0 && quiet.dy == 0)                     // under the noise floor
m.sensitivity = 2; m.invertY = true; m.antiDeadzone = 0.5
px = GyroAim.mouse(turn: -100, pitch: 50, dt: 0.01, settings: m)
assert(near(px.dx, -16) && near(px.dy, 8))                 // no anti-dead zone on the mouse
assert(GyroAim.mouse(turn: 100, pitch: 0, dt: 0, settings: m).dx == 0)
let output = try! decoder.decode(PadAssistSettings.self, from: Data(#"{"gyro":true,"output":"mouse"}"#.utf8))
assert(output.output == .mouse && PadAssistSettings().output == .auto)


// Swap aim axes, with each inversion applied to the resulting output axis.
// Both source paths converge here; the mouse uses down-positive y.
for swap in [false, true] {
    for invertX in [false, true] {
        for invertY in [false, true] {
            var a = PadAssistSettings()
            a.swapAxes = swap; a.invertX = invertX; a.invertY = invertY; a.antiDeadzone = 0
            let expectedX = (swap ? 30.0 : 60.0) * (invertX ? -1 : 1)
            let expectedY = (swap ? 60.0 : 30.0) * (invertY ? -1 : 1)
            let stick = GyroAim.stick(turn: 60, pitch: 30, settings: a)
            let mouse = GyroAim.mouse(turn: 60, pitch: 30, dt: 0.01, settings: a)
            assert(near(stick.x, expectedX / 150) && near(stick.y, expectedY / 150))
            assert(near(mouse.dx, expectedX * 0.08) && near(mouse.dy, -expectedY * 0.08))
        }
    }
}
var swapped = PadAssistSettings()
swapped.swapAxes = true; swapped.antiDeadzone = 0.25
let swappedTurn = GyroAim.stick(turn: 75, pitch: 0, settings: swapped)
let swappedPitch = GyroAim.stick(turn: 0, pitch: 75, settings: swapped)
assert(swappedTurn.x == 0 && near(swappedTurn.y, 0.625))
assert(near(swappedPitch.x, 0.625) && swappedPitch.y == 0)
assert(GyroAim.stick(turn: 1, pitch: 1, settings: swapped).x == 0)
assert(GyroAim.mouse(turn: 1, pitch: 1, dt: 0.01, settings: swapped).dy == 0)
assert(GyroAim.stick(turn: .nan, pitch: 0, settings: swapped).y == 0)
assert(GyroAim.mouse(turn: 0, pitch: .infinity, dt: 0.01, settings: swapped).dx == 0)

assert(GyroAim.add(1, to: 0) == 32767 && GyroAim.add(-1, to: 0) == -32768)
assert(GyroAim.add(0.5, to: 32767) == 32767 && GyroAim.add(-2, to: 1000) == -32768)
assert(GyroAim.add(0, to: -12345) == -12345 && GyroAim.add(0, to: 23456) == 23456)
assert(GyroAim.add(0.5, to: -16384) == 0)

// Axis frames, in degrees a second (1 rad/s = 57.2958).
let d = 180 / Double.pi
var r = GyroAim.controllerRates(x: 0, y: 0, z: 1, turn: .yaw)
assert(near(r.turn, -d) && r.pitch == 0)                   // twisting left turns left
r = GyroAim.controllerRates(x: 1, y: 2, z: 3, turn: .roll)
assert(near(r.turn, 2 * d) && near(r.pitch, d))
r = GyroAim.deviceRates(x: 1, y: 0, z: 0, orientation: 1, turn: .yaw)
assert(r.turn == 0 && near(r.pitch, d))                    // portrait: x is the horizontal axis
r = GyroAim.deviceRates(x: 1, y: 0, z: 0, orientation: 3, turn: .yaw)
assert(near(r.turn, -d) && r.pitch == 0)                   // landscape right: x is vertical
r = GyroAim.deviceRates(x: 1, y: 1, z: 0, orientation: 4, turn: .yaw)
assert(near(r.turn, d) && near(r.pitch, d))
r = GyroAim.deviceRates(x: 0, y: 0, z: 1, orientation: 3, turn: .roll)
assert(near(r.turn, -d))

// When gyro is held.
var pad = AssistPad()
assert(GyroAim.held(pad, .always) && !GyroAim.held(pad, .lt))
pad.lt = 26; assert(GyroAim.held(pad, .lt))
pad.buttons = 0x0100; assert(GyroAim.held(pad, .lb) && !GyroAim.held(pad, .rb))

// Turbo at 10 a second: 50 ms pressed, 50 ms released, starting pressed.
assert(TurboState.on(elapsed: 0, rate: 10) && TurboState.on(elapsed: 49 * ms, rate: 10))
assert(!TurboState.on(elapsed: 50 * ms, rate: 10) && TurboState.on(elapsed: 100 * ms, rate: 10))
assert(!TurboState.on(elapsed: 17 * ms, rate: 100))         // capped at 30 a second
var turbo = TurboState()
let t0: UInt64 = 5_000 * ms
pad = AssistPad(buttons: 0x1000 | 0x2000, rt: 255)
var out = pad
turbo.apply(&out, mask: 0x1000, lt: false, rt: true, rate: 10, now: t0)
assert(out.buttons == 0x3000 && out.rt == 255)              // the first press is immediate
out = pad
turbo.apply(&out, mask: 0x1000, lt: false, rt: true, rate: 10, now: t0 + 60 * ms)
assert(out.buttons == 0x2000 && out.rt == 0)                // B is not a turbo button
out = pad
turbo.apply(&out, mask: 0x1000, lt: false, rt: true, rate: 10, now: t0 + 110 * ms)
assert(out.buttons == 0x3000 && out.rt == 255)
out = AssistPad()
turbo.apply(&out, mask: 0x1000, lt: false, rt: true, rate: 10, now: t0 + 160 * ms)
assert(out == AssistPad())                                  // let go
out = pad
turbo.apply(&out, mask: 0x1000, lt: false, rt: true, rate: 10, now: t0 + 175 * ms)
assert(out.buttons == 0x3000 && out.rt == 255)              // a new press starts pressed
out = AssistPad(rt: 20)
turbo.apply(&out, mask: 0, lt: false, rt: true, rate: 10, now: t0 + 230 * ms)
assert(out.rt == 20)                                        // a light touch is not a press

// Together: gyro held on LT keeps moving while LT's turbo pulses it off.
var both = PadAssistSettings()
both.gyro = true; both.when = .lt; both.antiDeadzone = 0; both.turbo = ["LT"]
var state = TurboState()
pad = AssistPad(lt: 255, rx: 0, ry: 0)
out = pad
applyPadAssist(&out, settings: both, rates: (turn: 75, pitch: 0), turbo: &state, now: t0)
assert(out.lt == 255 && out.rx == 16384)
out = pad
applyPadAssist(&out, settings: both, rates: (turn: 75, pitch: 0), turbo: &state, now: t0 + 60 * ms)
assert(out.lt == 0 && out.rx == 16384)
out = AssistPad(ry: 1000)
applyPadAssist(&out, settings: both, rates: (turn: 75, pitch: 0), turbo: &state, now: t0 + 70 * ms)
assert(out.rx == 0 && out.ry == 1000)                       // LT not held: the stick alone
both.gyro = false
out = pad
applyPadAssist(&out, settings: both, rates: (turn: 75, pitch: 0), turbo: &state, now: t0 + 80 * ms)
assert(out.rx == 0)

// Macros (PadMacros.swift).
var ms1 = try! decoder.decode(PadAssistSettings.self, from: Data(#"{"macros":[{"button":"rb","steps":"a, a, lb+b, -, bogus, x"},{"button":"rb","steps":"y"},{"button":"lt","mode":"hold","steps":"l3"}],"macroStep":50}"#.utf8))
assert(!ms1.isOff && ms1.macros.count == 3)
assert(try! decoder.decode(PadAssistSettings.self, from: JSONEncoder().encode(ms1)) == ms1)
var lone = PadAssistSettings(); lone.macros = [PadAssistSettings.MacroSlot()]; assert(lone.isOff)
let live = PadMacro.live(ms1)
assert(live.count == 2 && live[0].trigger == .rb && live[0].mode == .once && live[1].trigger == .lt && live[1].mode == .hold)
assert(PadMacro.text(live[0].steps) == "a, a, lb+b, -, x" && live[0].total == 500)
assert(PadMacro.parse(String(repeating: "a,", count: 40)).count == 12)
var player = PadMacroPlayer()
func play(_ raw: AssistPad, _ t: UInt64) -> AssistPad { var out = raw; player.apply(live, raw: raw, to: &out, now: 1000 + t); return out }
assert(play(AssistPad(), 0) == AssistPad())
var held = AssistPad(buttons: 0x0200 | 0x0010, rx: 900)              // RB (macro) and Menu (not)
assert(play(held, 10) == AssistPad(buttons: 0x1010, rx: 900))      // A down; RB hidden; the rest untouched
assert(play(held, 70).buttons == 0x0010)                           // between presses
assert(play(held, 115).buttons == 0x1010)                          // second A
let away = AssistPad()
assert(play(away, 215).buttons == 0x2100)                          // the button is let go: the run goes on, LB+B together
assert(play(away, 315).buttons == 0)                               // the pause
assert(play(away, 415).buttons == 0x4000)                          // X
assert(play(away, 511).buttons == 0)                               // over
assert(play(away, 600).buttons == 0)
let lt = AssistPad(lt: 200)
assert(play(lt, 700) == AssistPad(buttons: 0x0040))                // hold: L3 stays down, LT hidden
assert(play(away, 800).buttons == 0x0040)
assert(play(lt, 900).buttons == 0 && play(away, 950).buttons == 0) // pressed again: up
let looped = [PadMacro(trigger: .a, mode: .repeating, steps: [[.b]], stepMillis: 50)]
player.reset()
var seen: [UInt16] = []
for t in stride(from: UInt64(0), to: 200, by: 50) { var out = AssistPad(buttons: 0x1000); player.apply(looped, raw: out, to: &out, now: 5000 + t); seen.append(out.buttons) }
assert(seen == [0x2000, 0, 0x2000, 0])
print("PASS: settings decoding, gyro stick mapping and axis frames, turbo timing, gyro mouse, macros")
'''
with tempfile.TemporaryDirectory(prefix='madeira-pad-assist-') as tmp:
    src, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    stubs = '''enum MadeiraConfig { static func flag(_ name: String, fallback: Bool = true) -> Bool { fallback } }
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ text: String) {} }
'''
    src.write_text('import Foundation\n' + stubs + pure + tests)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(src), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
