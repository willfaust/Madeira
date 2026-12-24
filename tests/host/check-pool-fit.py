#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(pool-fit) env.MADEIRA_POOL_FIT: a JIT pool sized to the game's own measured use (app/Madeira/JITPoolMeter.swift).

Source checks always run. With swiftc the sizing rules are run on synthetic pool lines shaped like the pool's own:
three long runs are needed, the size is head x 1.15 + tail + 176 rounded up to 64 MB with a 448 MB floor, a fitted run
that ran out / was refused a buffer / passed 90 % puts the game back on the standard pool, two such runs for good.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
meter = (root / 'app/Madeira/JITPoolMeter.swift').read_text()
view = (root / 'app/Madeira/ContentView.swift').read_text()
lib = (root / 'app/Madeira/LibraryBCD.swift').read_text()
cat = (root / 'build/tools/gen-config-catalog.py').read_text()

# Off by default; the game's own pool line, pool-low and the compact Dock pool keep their size.
assert 'MadeiraConfig.flag("MADEIRA_POOL_FIT", fallback: false)' in view
i = view.index('JITPoolFit.begin(')
assert view.index('JIT pool overridden to') < i < view.index('ml694: W^X A/B switch'), 'fit runs after the pool line is read, before the pool is made'
assert 'ownSize: poolSizeMB != 896 || poolLow, enabled: fitOn' in view
assert 'if fitOn, poolSizeMB == 896, !poolLow { poolSizeMB = fit.poolMB }' in view
# A fitted pool that ran out does not get pool-split lines written.
apply = lib[lib.index('static func apply(windowsPath: String, title: String, program: String = "") -> Bool {'):]
assert apply.index('if JITPoolFit.fittedNow {') < apply.index('GameProfile') and 'return false' in apply[apply.index('if JITPoolFit.fittedNow {'):][:400]
# The meter feeds every pool line and the warmer's line; no log call under the meter's lock.
assert 'JITPoolFit.observe(state, tick: warmer)' in meter and 'LogStore.shared' not in meter
# Catalog: off by default, on by itself only for the games it was written for.
assert '"env.MADEIRA_POOL_FIT": ("1", "risky:' in cat and 'steam:252950' in cat.split('"env.MADEIRA_POOL_FIT": (')[1].split('\n')[0]
assert 'OVERLAY.setdefault("env.MADEIRA_POOL_FIT"' in cat and '"default": "0"' in cat.split('OVERLAY.setdefault("env.MADEIRA_POOL_FIT"')[1].split('\n')[0]

checks = r'''
import Foundation
typealias F = JITPoolFit
func run(_ head: Int, _ tail: Int, _ s: Int, fitted: Bool = false, short: Bool = false) -> F.Run {
    F.Run(headMB: head, tailMB: tail, poolMB: 896, seconds: s, fitted: fitted, short: short)
}
// Rocket League's figures from player logs: 274 MB images, 160 MB code buffers.
var h = F.History(runs: [run(274, 160, 900), run(200, 144, 2000)])
if case .standard = F.choose(h, standard: 896) {} else { fatalError("two runs are not enough") }
h.runs.append(run(250, 160, 100))                       // a short visit does not count
if case .standard = F.choose(h, standard: 896) {} else { fatalError("short runs do not count") }
h.runs.append(run(260, 160, 301))
assert(F.choose(h, standard: 896) == .fit(mb: 704, headMB: 274, tailMB: 160, runs: 3), "\(F.choose(h, standard: 896))")
// A small game gets the floor; a big one keeps the standard pool.
assert(F.choose(F.History(runs: [run(60, 32, 400), run(60, 32, 400), run(60, 32, 400)]), standard: 896) == .fit(mb: 448, headMB: 60, tailMB: 32, runs: 3))
if case .standard = F.choose(F.History(runs: [run(464, 192, 400), run(464, 192, 400), run(464, 192, 400)]), standard: 896) {} else { fatalError("Detroit keeps 896") }
// One short fitted run in the kept runs: standard. Two ever: standard for good.
h.runs.append(run(274, 160, 500, fitted: true, short: true)); h.shortRuns = 1
if case .standard = F.choose(h, standard: 896) {} else { fatalError("a short run goes back to standard") }
h.runs.removeLast()
assert(F.choose(h, standard: 896) == .fit(mb: 704, headMB: 274, tailMB: 160, runs: 3))
h.shortRuns = 2
if case .standard = F.choose(h, standard: 896) {} else { fatalError("two short runs: never again") }

// The meter: head from used=/bump=/head_used=, tail from tail_resv= and the warmer's line, peaks kept.
JITPoolMeter.reset()
JITPoolMeter.note("[22:02:41.548] [OK] JIT pool: RX=0x148000000, RW=0x7000000000, size=704MB")
JITPoolMeter.note("[jit-pool] image 0x1+0x1 (a.dll) → pool 0x2 used=0x9a40000/0x2c000000 tramp+0x4000")
JITPoolMeter.note("[jit-pool] tail EC_CODE rx=0x32effc000 size=0x8000000 tail_resv=0x9004000 head_used=0x9a40000/0x2c000000")
var s = JITPoolMeter.current
assert(s.used == 0x9a40000 && s.tail == 0x9004000 && s.headPeak == 0x9a40000 && s.tailPeak == 0x9004000 && s.refused == 0)
assert(!F.ranShort(s))
JITPoolMeter.note("[pool-warmer] cycle=30 touched=100 pages (head=0x9000000 tail=0x8000000)")
s = JITPoolMeter.current
assert(s.used == 0x9000000 && s.tail == 0x8000000 && s.headPeak == 0x9a40000 && s.tailPeak == 0x9004000)
assert(JITPoolMeter.text(s) == "JIT 144/704 MB", JITPoolMeter.text(s)!)                 // the overlay still shows the head
var u = F.updated(F.started(F.History(), poolMB: 704, fitted: true, now: 1), s, seconds: 400)
assert(u.runs == [F.Run(headMB: 154, tailMB: 144, poolMB: 704, seconds: 400, fitted: true, short: false)] && u.shortRuns == 0)
JITPoolMeter.note("[jit-pool] tail CAP: refusing 0x8000000 (cap 0x4000000, tail_resv=0x9004000) so FEX halves down rev=ml480")
s = JITPoolMeter.current
assert(s.refused == 1 && F.ranShort(s))
u = F.updated(u, s, seconds: 500); u = F.updated(u, s, seconds: 600)
assert(u.runs[0].short && u.shortRuns == 1 && u.runs[0].seconds == 600, "a short run is counted once")
// A run on the standard pool is never "short" (refusals there are the pool's normal behaviour near full).
u = F.updated(F.started(F.History(), poolMB: 896, fitted: false, now: 1), s, seconds: 10)
assert(!u.runs[0].short && u.shortRuns == 0)
// 90 % full, and running out.
JITPoolMeter.reset()
JITPoolMeter.note("JIT pool: RX=0x1, RW=0x2, size=448MB")
JITPoolMeter.note("[jit-pool] tail EC_CODE rx=0x1 size=0x1000000 tail_resv=0x9000000 head_used=0x10400000/0x1c000000")
assert(F.ranShort(JITPoolMeter.current))                                              // 260 + 144 = 404 of 448
JITPoolMeter.reset()
JITPoolMeter.note("[jit-pool] EXHAUSTED (anon RWX): want=0x1000 bump=0x1000000/0x1c000000 tail_resv=0x0 freelist=0 — FAILING allocation")
assert(F.ranShort(JITPoolMeter.current))
// Only the last six runs are kept.
var k = F.History()
for i in 0..<9 { k = F.started(k, poolMB: 896, fitted: false, now: Double(i)) }
assert(k.runs.count == 6 && k.lastUse == 8)

// begin/observe against a private store: off = standard and nothing stored; on = measure, then fit.
let d = UserDefaults(suiteName: "pool-fit-test-\(ProcessInfo.processInfo.processIdentifier)")!
d.removeObject(forKey: F.storeKey); F.defaults = d
let key = F.key(windowsPath: "C:\\Games\\RL\\RocketLeague.exe", steamAppID: 252950, dock: true)
assert(key == "steam:252950|dock" && F.key(windowsPath: "C:\\A\\B.EXE", steamAppID: nil, dock: false) == "c:\\a\\b.exe")
var b = F.begin(key: key, standard: 896, ownSize: false, enabled: false)
assert(b.poolMB == 896 && b.log == nil && F.load().isEmpty && !F.fittedNow)
for n in 0..<3 {
    b = F.begin(key: key, standard: 896, ownSize: false, enabled: true, now: Date(timeIntervalSinceNow: -400))
    assert(b.poolMB == 896 && b.log!.contains("standard pool: \(n) of 3 runs") && !F.fittedNow, b.log!)
    JITPoolMeter.reset()
    JITPoolMeter.note("[jit-pool] tail EC_CODE rx=0x1 size=0x8000000 tail_resv=0xa000000 head_used=0x11200000/0x38000000")
    JITPoolMeter.note("[pool-warmer] cycle=30 touched=100 pages (head=0x11200000 tail=0xa000000)")
}
assert(F.load()[key]!.runs.map(\.headMB) == [274, 274, 274] && F.load()[key]!.runs.allSatisfy { $0.seconds >= 399 && $0.tailMB == 160 })
b = F.begin(key: key, standard: 896, ownSize: true, enabled: true)
assert(b.poolMB == 896 && b.log!.contains("its own pool size") && !F.fittedNow)
b = F.begin(key: key, standard: 896, ownSize: false, enabled: true)
assert(b.poolMB == 704 && F.fittedNow && b.log!.contains("pool 704 MB instead of 896") && b.log!.contains("env.MADEIRA_POOL_FIT = 0"), b.log!)
JITPoolMeter.reset()
JITPoolMeter.note("JIT pool: RX=0x1, RW=0x2, size=704MB")
JITPoolMeter.note("[jit-pool] EXHAUSTED (image 0x1+0x2): want=0x3060000 bump=0x2b000000/0x2c000000 tail_resv=0x0 freelist=0")
assert(F.load()[key]!.runs.last!.short && F.load()[key]!.shortRuns == 1)
b = F.begin(key: key, standard: 896, ownSize: false, enabled: true)
assert(b.poolMB == 896 && !F.fittedNow && b.log!.contains("ran short"), b.log!)
b = F.begin(key: nil, standard: 896, ownSize: false, enabled: true)
assert(b.poolMB == 896 && b.log == nil)
d.removePersistentDomain(forName: "pool-fit-test-\(ProcessInfo.processInfo.processIdentifier)")
print("PASS: pool-fit sizing rules, meter head/tail/peaks/refusals, short-run fallback, store")
'''
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
if not os.path.exists(SWIFTC) and not shutil.which(SWIFTC):
    print('PASS: pool-fit source checks (swiftc not found: sizing rules not run)')
    sys.exit(0)
with tempfile.TemporaryDirectory() as tmp:
    main = Path(tmp) / 'main.swift'
    main.write_text(checks)
    exe = Path(tmp) / 'poolfit'
    subprocess.run([SWIFTC, '-o', str(exe), str(root / 'app/Madeira/JITPoolMeter.swift'), str(main)], check=True)
    subprocess.run([str(exe)], check=True)
