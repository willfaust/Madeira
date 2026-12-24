#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_HUNT_SCREEN_EFFECTS: a color table added again under its name, and "Off" for one game.

Compiles ScreenEffects.swift as it is, with ScreenEffectsUI.swift's own ScreenEffects part, the rows' `config` and `store`,
VideoFrames' settings part and the Library's own lines, over a small MadeiraConfig and a recorder for the engine
(needs swiftc).
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
bad = 0


def ok(c, what):
    global bad
    bad += not c
    print(('PASS: ' if c else 'FAIL: ') + what)


def block(s, head):
    a = s.index(head); e = s.index('{', a) + 1; n = 1
    while n: n += (s[e] == '{') - (s[e] == '}'); e += 1
    return s[a:e] + '\n'


ui, video, lib = ((app / n).read_text(encoding='utf-8') for n in ('ScreenEffectsUI.swift', 'VideoFrames.swift', 'Library.swift'))
swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no swiftc'); sys.exit(0)
rows = block(ui, 'struct ScreenEffectsRows: View')
config = next(l for l in rows.splitlines() if 'private var config: ScreenEffects.Config' in l)
frames = block(video, 'enum VideoFrames')
kept = frames[frames.index('/// (hunt-screen-effects)'):frames.index('/// What the running game uses')] if '(hunt-screen-effects)' in frames else ''
menu = re.search(r'\n        (entry\.videoFrames = [^\n]*)', block(lib, 'func setVideoFrames(_ pictures: Int)'))[1]
details = re.search(r'VideoFramesRows\(pictures: (.*?)\) \{ (entry\.videoFrames = .*?);? if ', lib)
lines = block(lib, 'var gameConfigText: String?')
lines = '\n'.join(l for l in lines.splitlines() if 'screen-fx' in l or 'video-frames' in l)

main = '''import Foundation
extension URL { static var applicationSupportDirectory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("support-\\(getpid())") }
    func startAccessingSecurityScopedResource() -> Bool { false }; func stopAccessingSecurityScopedResource() {} }
func L(_ s: String) -> String { s }
final class LogStore { enum Level { case error }; static let shared = LogStore(); func log(_ s: String, level: Level? = nil) {} }
enum MadeiraConfig { static var cfg: [String: String] = [:]
    static func get(_ k: String) -> String? { cfg[k] }
    static func flag(_ n: String, fallback: Bool = true) -> Bool { cfg["env." + n].map { $0 != "0" } ?? fallback } }
struct MadeiraScreenEffectsParams { var sharpen: Float = 0, vibrance: Float = 0, contrast: Float = 0, brightness: Float = 0, gamma: Float = 0,
    vignette: Float = 0, bloom: Float = 0, crt: Float = 0, lut_strength: Float = 0, fxaa: Float = 0 }
func madeira_sfx_set_params(_ p: UnsafePointer<MadeiraScreenEffectsParams>) {}
func madeira_sfx_reset() { engine = -1 }
var engine = -1, loads_ = 0   // the red of the engine's first table entry
func madeira_sfx_set_lut(_ n: Int32, _ d: [UInt8]?, _ lo: [Float]?, _ hi: [Float]?) { engine = d.map { Int($0[0]) } ?? -1; loads_ += 1 }
''' + block(ui, 'extension ScreenEffects') + '''
struct Rows {
    let text: String?; var live = false; let commit: (String?) -> Void
    final class Box { var draft: ScreenEffects.Config?; var stored = 0 }
    let box = Box()
    var draft: ScreenEffects.Config? { get { box.draft } nonmutating set { box.draft = newValue } }
    var stored: Int { get { box.stored } nonmutating set { box.stored = newValue } }
''' + config.replace('private ', '') + '\n' + block(rows, 'private func store(_ c: ScreenEffects.Config)').replace('private ', '') + '''}
enum VideoFrames {
    static let key = "video-frames"
''' + block(frames, 'static func pictures(_ line: String?) -> Int') + kept + '''}
struct Entry { var screenEffects: String?; var videoFrames: Int?; var frameGeneration: Bool?
    /// The lines the launch reads: `key = value`.
    var gameLines: [String: String] { var lines: [String] = []
''' + lines + '''
        return Dictionary(uniqueKeysWithValues: lines.map { l in let p = l.components(separatedBy: " = "); return (p[0], p[1]) }) } }
func details(_ entry: Entry) -> Int { ''' + details[1] + ''' }
func pick(_ entry: inout Entry, _ choice: Int) { ''' + details[2].replace('$0', 'choice') + ''' }
func menu(_ entry: inout Entry, _ pictures: Int) { ''' + menu + '''
}
func nextStart(_ e: Entry) -> String { ScreenEffects.atLaunch(e.gameLines); return ScreenEffects.current ?? "off" }
func nextFrames(_ e: Entry) -> Int { VideoFrames.pictures(e.gameLines[VideoFrames.key] ?? MadeiraConfig.get(VideoFrames.key)) }
func cube(_ v: String) -> Data { Data(("LUT_3D_SIZE 2\\n" + String(repeating: v + " 0 0\\n", count: 8)).utf8) }
func settle() { Thread.sleep(forTimeInterval: 0.2) }
@main struct Main { static func main() throws {
    let fix = CommandLine.arguments[1] == "on"
    func cfg(_ d: [String: String]) { MadeiraConfig.cfg = d; if !fix { MadeiraConfig.cfg["env.MADEIRA_HUNT_SCREEN_EFFECTS"] = "0" } }
    // table: the running game uses Warm.cube; the player adds a changed Warm.cube in the Session menu
    cfg([:])
    let pick1 = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "/Warm.cube")
    try FileManager.default.createDirectory(at: pick1.deletingLastPathComponent(), withIntermediateDirectories: true)
    let rows = Rows(text: nil, live: true) { _ in }
    func add(_ v: String) throws { try cube(v).write(to: pick1); let n = try ScreenEffects.addTable(pick1); var c = rows.config; c.table = n; rows.store(c); settle() }
    try add("0.2"); print("first", engine)
    try add("0.8"); print("again", engine)
    let n = loads_; var c = rows.config; c.contrast = 10; rows.store(c); settle(); print("slider-loads", loads_ - n)
    c.table = ""; rows.store(c); settle(); print("none", engine)
    ScreenEffects.ended()
    // off: madeira.cfg turns an effect on for every game, the player picks Off for this one
    for live in [true, false] {
        cfg(["screen-fx": "crisp"]); var e = Entry(); print("before", nextStart(e))
        let r = Rows(text: e.screenEffects, live: live) { e.screenEffects = $0 }
        print("shown", r.config.text ?? "off")
        r.store(ScreenEffects.Look.off.config); print("off", nextStart(e))
        let s = Rows(text: e.screenEffects, live: false) { e.screenEffects = $0 }; print("reads", s.config.text ?? "off")
        s.store(ScreenEffects.Look.vivid.config); print("vivid", nextStart(e))
    }
    cfg([:]); var plain: String? = "x"; Rows(text: "crisp") { plain = $0 }.store(.init()); print("plain", plain ?? "nil")
    // smooth motion: the same for video-frames
    cfg(["video-frames": "3"]); var v = Entry(); print("frames-shown", details(v))
    menu(&v, 0); print("frames-menu", nextFrames(v)); v = Entry(); pick(&v, 0); print("frames-details", nextFrames(v))
    menu(&v, 1); print("frames-one", nextFrames(v))
    cfg([:]); menu(&v, 0); print("frames-plain", v.videoFrames ?? -1)
} }
'''


def run(t, how):
    out = {}
    r = subprocess.run([str(t / 'fx'), how], capture_output=True, text=True, check=True, env={'HOME': str(t / how), 'TMPDIR': str(t)})
    for l in r.stdout.splitlines(): out.setdefault(l.split()[0], []).append(l.split()[1])
    return out


with tempfile.TemporaryDirectory(prefix='hunt-screen-effects-') as d:
    t = Path(d)
    (t / 'main.swift').write_text(main, encoding='utf-8')
    subprocess.run([swiftc, '-swift-version', '5', '-parse-as-library', '-suppress-warnings', '-module-name', 'fx', str(t / 'main.swift'), str(app / 'ScreenEffects.swift'), '-o', str(t / 'fx')], check=True)
    on, off = run(t, 'on'), run(t, 'off')
ok(on['first'] == ['51'], 'table-again: a color table that is added shows at once')
ok(on['again'] == ['204'], f"table-again: the same file name with other colors shows the new colors ({on['again'][0]}, was 51)")
ok(on['slider-loads'] == ['0'] and on['none'] == ['-1'], 'table-again: a slider does not read it again, and None takes it away')
ok(on['before'] == ['crisp'] * 2 and on['off'] == ['off'] * 2, f"off-kept: Off in the Session menu and in Game details is off at the next start ({on['off']})")
ok(on['shown'][1] == 'crisp' and on['reads'] == ['off'] * 2 and on['vivid'] == ['vivid'] * 2, f"off-kept: Game details shows what the game really uses ({on['shown'][1]})")
ok(on['plain'] == ['nil'], "off-kept: without an app-wide effect, Off stays 'no line'")
ok(on['frames-menu'] == ['0'] and on['frames-details'] == ['0'], f"frames-off-kept: Smooth motion Off is off at the next start (menu {on['frames-menu'][0]}, details {on['frames-details'][0]})")
ok(on['frames-shown'] == ['3'] and on['frames-one'] == ['1'] and on['frames-plain'] == ['-1'], f"frames-off-kept: details shows the app-wide choice ({on['frames-shown'][0]})")
ok(off['again'] == ['51'] and off['off'] == ['crisp'] * 2 and off['frames-menu'] == ['3'], 'the switch off is as before')
sys.exit(bool(bad))
