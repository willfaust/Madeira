#!/usr/bin/env python3
"""fps-windows: the session's frame rate piece by piece, so a menu at 60 does not hide a game at 30, and frames a frame
generator adds are not counted as the game's. Runs the real SessionSummary.swift on stand-ins for iOS and the engine;
needs swiftc, without it only the source is read. --require-swift fails when there is no swiftc."""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
def read(name): return (app / name).read_text().replace('\r\n', '\n')
bad = 0
def check(ok, what):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + what); bad += not ok

# The names the stand-ins below replace must be the real ones.
live, lossless, video = read('LosslessScalingLive.swift'), read('LosslessScaling.swift'), read('VideoFrames.swift')
check('extension LosslessScaling {' in live and 'static var running' in live and 'static func engineStatus() -> [String: String]' in live
      and 'enum LosslessScaling {' in lossless, 'LosslessScaling.running and engineStatus exist')
check('enum VideoFrames {' in video and 'static var running = 0' in video
      and 'int madeira_vframes_status(double *game_fps, double *made_fps, double *pair_ms, char *why, int why_size);' in read('VideoFrames.h'),
      'VideoFrames.running and madeira_vframes_status exist')

STUBS = r'''
import Foundation

enum MadeiraConfig { static var off: Set<String> = []; static func flag(_ n: String) -> Bool { !off.contains(n) } }
final class UIApplication { static let shared = UIApplication(); enum State { case active, inactive }; var applicationState: State = .active
    static let willResignActiveNotification = Notification.Name("r"); static let didBecomeActiveNotification = Notification.Name("a") }
enum LogLevel { case info, error }
final class LogStore { static let shared = LogStore(); var lines: [String] = []; func log(_ s: String, level: LogLevel = .info) { lines.append(s) } }
enum FlightRecorder { static func hangDump(started: Date, seconds: Int) {} }
nonisolated(unsafe) var fakeFrames: UInt64 = 0, fakeBusy = 0.0, fakeBufs: UInt64 = 0, fakeEco: Int32 = 0, meterOn: Int32 = -1
nonisolated(unsafe) var fakeIntervals: [UInt32] = [], fakeSince: UInt32 = 0, fakeNow: UInt64 = 1_000_000_000_000
func madeira_shown_frame_count() -> UInt64 { fakeFrames }
func madeira_frame_times_us(_ out: UnsafeMutablePointer<UInt32>, _ max: Int32, _ window: UInt32, _ since: UnsafeMutablePointer<UInt32>) -> Int32 {
    for (i, v) in fakeIntervals.enumerated() where i < Int(max) { out[i] = v }; since.pointee = fakeSince; return Int32(min(fakeIntervals.count, Int(max))) }
func madeira_gpu_meter_enable(_ on: Int32) { meterOn = on }
func madeira_gpu_meter_busy_seconds() -> Double { fakeBusy }
func madeira_gpu_meter_cmdbufs() -> UInt64 { fakeBufs }
func madeira_get_eco() -> Int32 { fakeEco }
let CLOCK_UPTIME_RAW = 0
func clock_gettime_nsec_np(_ c: Int) -> UInt64 { fakeNow }
extension ProcessInfo { enum ThermalStub: Int { case nominal = 0 }; var thermalState: ThermalStub { .nominal }; var isLowPowerModeEnabled: Bool { lowPowerStub } }
nonisolated(unsafe) var lowPowerStub = false
func madeira_gpu_total_enable(_ on: Int32) { meterOn = on }
func madeira_gpu_total_busy_seconds() -> Double { fakeBusy }
func madeira_gpu_total_cmdbufs() -> UInt64 { fakeBufs }
func winios_surface_present_count() -> UInt64 { 0 }
enum VideoFrames { nonisolated(unsafe) static var running = 0 }
nonisolated(unsafe) var vfState: Int32 = 0, vfGame = 0.0, vfMade = 0.0
func madeira_vframes_status(_ g: UnsafeMutablePointer<Double>, _ m: UnsafeMutablePointer<Double>, _ p: UnsafeMutablePointer<Double>, _ w: UnsafeMutablePointer<CChar>, _ n: Int32) -> Int32 { g.pointee = vfGame; m.pointee = vfMade; return vfState }
enum LosslessScaling { nonisolated(unsafe) static var running = false; nonisolated(unsafe) static var st: [String: String] = [:]; static func engineStatus() -> [String: String] { st } }
'''
MAIN = r'''
import Foundation
var fails = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { fails += 1 } }
typealias W = SessionSummary.Windows
func fill(_ w: inout W, _ from: Int, _ to: Int, fps: Int, ms: Double, share: Double = 1, cb: Int = 3) {
    for t in (from + 1)...to { w.add(at: t, elapsed: 1, frames: fps, ownShare: share, gpu: (Double(fps) * share * ms / 1000, Int(Double(fps) * share) * cb), memoryMB: t) }
}
// 1. the reason for this: 60 in the menu, 30 in play; the whole-run median says 60, the pieces do not
var w = W(); var t = SessionSummary.Tally()
fill(&w, 0, 90, fps: 60, ms: 7); fill(&w, 90, 150, fps: 30, ms: 25)
for i in 0..<150 { t.add(fps: i < 90 ? 60 : 30, elapsed: 1, hitches: 0, worstFrameMS: 0, sinceLastFrameMS: 0, memoryMB: 1, thermal: 0) }
check(t.percentile(perMille: 500) == 60, "the old line's median hides the play: 60")
check(w.pieces.map(\.text) == ["60/60 7.0ms 3cb 30MB", "60/60 7.0ms 3cb 60MB", "60/60 7.0ms 3cb 90MB", "30/30 25.0ms 3cb 120MB", "30/30 25.0ms 3cb 150MB"], w.line(title: "G", final: true))
// 2. made frames are taken out: 68 shown, 34 drawn
var g = W(); fill(&g, 0, 30, fps: 68, ms: 20, share: 0.5)
check(g.pieces[0].text == "34/34+34 20.0ms 3cb 30MB", "made frames: " + g.pieces[0].text)
// 3. no frames, and no GPU reading
var n = W(); n.add(at: 1, elapsed: 1, frames: 0, ownShare: 1, gpu: nil, memoryMB: 5); n.add(at: 31, elapsed: 1, frames: 40, ownShare: 1, gpu: nil, memoryMB: 6)
check(n.pieces.map(\.text) == ["-", "40/40 6MB"], "no frames is -, no reading leaves the GPU part out")
// 4. never more than 40 pieces, nothing lost: 3 hours
var l = W(); fill(&l, 0, 3 * 3600, fps: 50, ms: 10)
check(l.pieces.count <= 40 && l.length == 480 && l.pieces.map(\.seconds).reduce(0, +) == 10800 && l.pieces.allSatisfy { $0.text.hasPrefix("50/50 10.0ms 3cb") }, "3 hours: \(l.pieces.count) pieces of \(l.length) s, line \(l.line(title: "G", final: true).count) characters")
// 5. time away leaves empty pieces on the clock
var a = W(); fill(&a, 0, 30, fps: 60, ms: 5); fill(&a, 90, 120, fps: 60, ms: 5)
check(a.pieces.map(\.text)[1...2] == ["-", "-"], "time away: empty pieces")
// 6. the sampler itself, with Lossless Scaling on, then the switch off
let s = SessionSummary.shared
func run() { LogStore.shared.lines = []; s.begin(title: "Game"); fakeNow += 1_000_000_000; fakeFrames += 68; fakeBusy += 0.68; fakeBufs += 102; RunLoop.main.run(until: Date().addingTimeInterval(1.3)); s.end() }
LosslessScaling.running = true; LosslessScaling.st = ["state": "generating", "game": "34.0", "generated": "34.0"]
run(); let one = LogStore.shared.lines.first { $0.hasPrefix("[fps-windows]") } ?? "none"
check(one.hasPrefix("[fps-windows] end Game: every 30 s") && one.hasSuffix(": 34/34+34 20.0ms 3cb 777MB"), one)
let withLines = LogStore.shared.lines.filter { !$0.hasPrefix("[fps-windows]") }
MadeiraConfig.off = ["MADEIRA_FPS_WINDOWS"]; run()
check(LogStore.shared.lines == withLines && !withLines.isEmpty, "switch off: no such line, the other lines are the same")
check(SessionSummary.ownShare(game: 0, made: 0) == 1, "no figures: nothing taken out")
print(fails == 0 ? "ALL PASS" : "\(fails) FAILED"); exit(fails == 0 ? 0 : 1)
'''
swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no swiftc'); bad += '--require-swift' in sys.argv
else:
    source = read('SessionSummary.swift').replace('import UIKit\n', '')
    source, n = re.subn(r'        var info = task_vm_info_data_t\(\).*?: 0\n', '        return 777\n', source, flags=re.S)   # Apple's memory call
    check(n == 1, 'one place to stand in for')
    with tempfile.TemporaryDirectory() as t:
        d = Path(t)
        for name, text in (('stubs', STUBS), ('SessionSummary', source), ('main', MAIN)): (d / f'{name}.swift').write_text(text)
        b = subprocess.run([swiftc, '-swift-version', '5', '-o', d / 'ck', *sorted(d.glob('*.swift'))], capture_output=True, text=True)
        o = subprocess.run([d / 'ck'], capture_output=True, text=True).stdout if b.returncode == 0 else b.stderr[-3000:]
        print(o, end=''); check(b.returncode == 0 and 'ALL PASS' in o, 'the Swift side')
sys.exit(1 if bad else 0)
