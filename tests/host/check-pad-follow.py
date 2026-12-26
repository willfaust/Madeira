#!/usr/bin/env python3
"""The controller in the new Library (pad-follow).

Source checks: a row scrolls to a place that is always there, not to a game its lazy stack may not have drawn, and the
button hints sit at the trailing end on a wide page. Then the real LibraryController run with stand-ins while the
main thread is slow (needs swiftc; without it that part is skipped): a held direction moves once each time the
screen is drawn, and no press is lost.
"""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
lib, home, pad = ((app / n).read_text(encoding='utf-8') for n in ('Library.swift', 'LibraryHome.swift', 'PadHighlight.swift'))
failures = 0


def check(cond, what):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + what)
    failures += not cond


check('MadeiraConfig.flag("MADEIRA_PAD_FOLLOW")' in pad, 'the switch is read, on by default')
row = home[home.index('let ids = row.games.map { Self.padID(row.id, $0) }'):home.index('.id("hm-box-" + row.id)')]
places = row[row.index('ZStack(alignment: .leading) {'):row.index('LazyHStack(')] if 'ZStack(alignment: .leading) {' in row else ''
check('ForEach(ids, id: \\.self) { Color.clear.frame(width: step, height: 1).id("place-" + $0) }' in places
      and 'let step = row.wide ? card.width : cover.width' in row
      and re.search(r'\n +HStack\(spacing: (\d+)\)', places) and 'LazyHStack(spacing: ' + re.search(r'\n +HStack\(spacing: (\d+)\)', places)[1] + ')' in row,
      'every game of a row has a place that is always there, as wide and as far apart as the games')
check('reader.scrollTo(PadFollow.on ? "place-" + id : id, anchor: .center)' in row, 'the row scrolls to that place, not to a game it may not have drawn')
chrome = lib[lib.index('struct NewLookTabChrome'):lib.index('// MARK: - New look game page')]
check('aside: PadFollow.on && tab == .library && LibraryHome.on && LibraryHome.wide(size)' in chrome
      and 'alignment: aside && pad.layerName == PadLayer.root ? .trailing : .center' in chrome,
      'the hints leave the row titles\' side free on a wide Library page')

swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no swiftc, the real code was not run')
    sys.exit(1 if failures else 0)

gate = re.search(r'enum PadFollow \{.*?\n\}\n', pad, re.S)
controller = lib[lib.index('final class LibraryController'):lib.index('enum FrontendChoice')]
STUBS = r'''
import Foundation
final class AnyCancellable {}
final class PassthroughSubject<T, E> {
    var sinks: [(T) -> Void] = []
    func send(_ v: T) { sinks.forEach { $0(v) } }
    func sink(_ f: @escaping (T) -> Void) -> AnyCancellable { sinks.append(f); return AnyCancellable() }
}
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<V> { var wrappedValue: V }
enum MadeiraConfig {
    nonisolated(unsafe) static let off = Set(CommandLine.arguments.dropFirst())
    static func flag(_ k: String) -> Bool { !off.contains(k) }
}
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()
    let lock = NSLock(); var lines: [String] = []
    func log(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
}
enum LogTrail { static func pressedUnused(_ b: UInt32) {} ; static let ring = ""; static func pressed(_ s: String, ownsMenus: Bool, before: String) {} }
'''
MAIN = r'''
var bad = 0
func expect(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
let controller = LibraryController.shared
controller.configure(enabled: true, ownsInput: true)
var moves = 0
let bag = controller.commands.sink { _ in moves += 1 }

/// The buttons each 1/60 s for `seconds`, from the controller's own thread, while main takes `draw` after each move.
func play(_ seconds: Double, draw: Double, _ buttons: @escaping @Sendable (Double) -> UInt16) -> [Int] {
    moves = 0
    let done = DispatchSemaphore(value: 0), start = Date()
    Thread.detachNewThread {
        while true {
            let t = Date().timeIntervalSince(start)
            if t >= seconds { break }
            controller.sample(buttons: buttons(t), lx: 0, ly: 0)
            Thread.sleep(forTimeInterval: 1.0 / 60)
        }
        controller.sample(buttons: 0, lx: 0, ly: 0)
        done.signal()
    }
    var passes: [Int] = [], over = false
    while true {
        let before = moves
        _ = RunLoop.main.run(mode: .default, before: Date())
        if moves > before { passes.append(moves - before); if draw > 0 { Thread.sleep(forTimeInterval: draw) } }
        else if over { return passes }
        else { over = done.wait(timeout: .now() + 0.001) == .success }
    }
}
_ = play(0.1, draw: 0) { _ in 0 }
let right: UInt16 = 8
let slow = play(2.5, draw: 0.26) { _ in right }
expect(slow.count >= 4 && slow.allSatisfy { $0 == 1 }, "a slow screen: a held direction moves once each time it is drawn \(slow)")
expect(LogStore.shared.lines.contains { $0.hasPrefix("[pad-follow] held direction: ") }, "the log counts the repeats left out")
let quick = play(1.4, draw: 0) { _ in right }
expect((9...12).contains(quick.reduce(0, +)), "a quick screen: a held direction repeats as before (\(quick.reduce(0, +)) moves in 1.4 s)")
let taps = play(0.8, draw: 0.5) { t in Int(t / 0.05) % 2 == 0 ? right : 0 }
expect(taps.reduce(0, +) == 8, "a slow screen: every separate press counts (\(taps.reduce(0, +)) of 8)")
exit(bad == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / 'main.swift'
    src.write_text(STUBS + (gate.group(0) if gate else '') + controller + MAIN, encoding='utf-8')
    built = subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', str(src), '-o', tmp + '/t'], capture_output=True, text=True)
    check(built.returncode == 0, 'the real code builds with the stand-ins')
    if built.returncode:
        print(built.stdout + built.stderr)
    else:
        ran = subprocess.run([tmp + '/t'], capture_output=True, text=True, timeout=60)
        print(ran.stdout + ran.stderr[-1500:], end='')
        check(ran.returncode == 0, 'the run above')
        old = subprocess.run([tmp + '/t', 'MADEIRA_PAD_FOLLOW'], capture_output=True, text=True, timeout=60).stdout
        check(any(l.startswith('FAIL') and 'moves once each time' in l for l in old.splitlines()), 'env.MADEIRA_PAD_FOLLOW = 0: as before')
print('check-pad-follow: ' + ('OK' if not failures else f'{failures} FAILED'))
sys.exit(1 if failures else 0)
