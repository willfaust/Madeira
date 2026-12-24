#!/usr/bin/env python3
"""(pool-topup) env.MADEIRA_POOL_TOPUP: a split JIT pool that came out short takes the free runs that were left over.

Replays recorded player launches (free runs from their "ml1036: free holes" line, region A from their "[pool-split]"
lines) through the production takeSecondRegion, takeLowRegion and the pool-topup block of allocatePool, against a model
of the address map with a first-fit debugger. Off must give the logged pool. Text checks always run; the model needs swiftc.
"""
from pathlib import Path
import os, shutil, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
swift = (root / 'app/Madeira/StikJITHelper.swift').read_text()
cat = (root / 'build/tools/gen-config-catalog.py').read_text()


def func(sig):
    start = swift.index(sig)
    return swift[start:swift.index('\n    }\n', start) + 7]


assert 'environment["MADEIRA_POOL_TOPUP"]) == "1"' in swift, 'off unless the value is 1'
assert 'let topup = poolTopupOn && !contiguousOnly' in swift, 'never for a Wine Linux session'
row = cat.split('"env.MADEIRA_POOL_TOPUP": (')[1].split('\n')[0]
assert 'steam:' in row and 'steam:1091500' not in row, 'per game; Cyberpunk 2077 has its own pool-low'
assert '"default": "0"' in cat.split('OVERLAY.setdefault("env.MADEIRA_POOL_TOPUP"')[1].split('\n')[0]
view = (root / 'app/Madeira/ContentView.swift').read_text()
assert view.index('unsetenv("WINE_IOS_JIT_TAIL_REGION")') < view.index('[pool-final] rev=pool-topup-1')
print('PASS: off by default, per game, never for Wine Linux; [pool-final] says the real size')

swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc') or '/root/.local/share/swiftly/bin/swiftc'
if not Path(swiftc).exists():
    raise SystemExit('SKIP: the model needs swiftc')

props = swift[swift.index('    private static var poolLowOn: Bool {'):swift.index('    /// madeira-bcd split pool: the second debugger region.')]
start = swift.index('        var topupNoB = false')
block = swift[start:swift.index('        // Region C is taken and its alias failed', start)]
source = r'''
import Foundation
typealias vm_address_t = UInt
typealias vm_size_t = UInt
typealias kern_return_t = Int32
let KERN_SUCCESS: kern_return_t = 0, VM_PROT_NONE: Int32 = 0, mach_task_self_: UInt32 = 0
final class LogStore { enum Level { case info, error, success }
    static let shared = LogStore(); var lines: [String] = []
    func log(_ s: String, level: Level = .info) { lines.append(s) } }
enum MadeiraConfig { static var cfg: [String: String] = [:]
    static func early(_ n: String, old: String?) -> String? { old }   // (early-config-lines) the real one: check-early-config-lines.py
    static func gameValue(_ k: String) -> String? { cfg[k] }
    static func get(_ k: String) -> String? { nil } }
enum Map {
    static var taken: [(base: UInt, end: UInt)] = []
    static var refuse = 0      // the debugger answers 0 to the next N requests
    static func only(free: [(UInt, UInt)]) {
        taken = []; refuse = 0
        var at: UInt = 0x100000000
        for (b, n) in free.sorted(by: { $0.0 < $1.0 }) { if b > at { taken.append((at, b)) }; at = b + n }
        if at < 0x7000000000 { taken.append((at, 0x7000000000)) }
    }
    static func runs(_ lo: UInt, _ hi: UInt) -> [(base: UInt, size: UInt)] {
        var out: [(base: UInt, size: UInt)] = [], at = lo
        for t in taken.sorted(by: { $0.base < $1.base }) where t.end > lo && t.base < hi {
            if t.base > at { out.append((at, t.base - at)) }
            at = max(at, t.end)
        }
        if at < hi { out.append((at, hi - at)) }
        return out
    }
}
func vm_allocate(_ t: UInt32, _ a: inout UInt, _ n: UInt, _ f: Int32) -> kern_return_t {
    let lo = a, hi = a + n
    if Map.taken.contains(where: { $0.base < hi && $0.end > lo }) { return 3 }
    Map.taken.append((lo, hi)); return 0
}
@discardableResult func vm_deallocate(_ t: UInt32, _ a: UInt, _ n: UInt) -> kern_return_t {
    Map.taken.removeAll { $0.base == a && $0.end == a + n }; return 0
}
func vm_protect(_ t: UInt32, _ a: UInt, _ n: UInt, _ m: Int32, _ p: Int32) -> kern_return_t { 0 }
func jit26_prepare_region(_ p: UnsafeMutableRawPointer?, _ n: Int) -> UnsafeMutableRawPointer? {
    if Map.refuse > 0 { Map.refuse -= 1; return nil }
    let r = Map.runs(0x100000000, 0x180000000).first { $0.size >= UInt(n) }?.base ?? 0x7000000000
    Map.taken.append((r, r + UInt(n))); return UnsafeMutableRawPointer(bitPattern: r)
}
extension UInt { init(bitPattern p: UnsafeMutableRawPointer) { self = UInt(bitPattern: Optional(p)) } }

enum H {
    typealias Region = (base: vm_address_t, size: vm_address_t)
    static var poolMid: Region? = nil
    static let contiguousOnly = false
    private static func freeRuns(_ lo: vm_address_t, _ hi: vm_address_t, minSize: vm_address_t)
        -> [(base: vm_address_t, size: vm_address_t)] { Map.runs(lo, hi).filter { $0.size >= minSize } }
''' + func('private static func poolRunSize(') + props + func('private static func takeSecondRegion(') \
    + func('private static func takeLowRegion(') + r'''
    /// allocatePool from region A on: the pool-pair call, the pool-low / pool-topup block, the split's own call for B.
    static func launch(a: Region, asked: Int, windowMB: UInt, pair: Bool) -> (b: Region?, m: Region?, c: Region?) {
        let rxAddrV = a.base, poolSize = Int(a.size), requestedPoolSize = asked, pageFit = false, splitValue = "1"
        let exeWinBase: vm_address_t = 0x140000000, exeWinSize: vm_address_t = windowMB << 20
        LogStore.shared.lines = []; poolMid = nil; strayLow = nil
        let topup = poolTopupOn && !contiguousOnly
        var pairSecond: Region? = nil
        if pair { pairSecond = takeSecondRegion(above: rxAddrV + a.size, want: asked - poolSize, pageFit: pageFit,
                                                exeWindow: (exeWinBase, exeWinSize)) }
        var lowRegion: Region? = nil
''' + block + r'''
        var b = pairSecond
        if topupNoB && lowRegion != nil { } else if b == nil {
            b = takeSecondRegion(above: rxAddrV + a.size, want: asked - poolSize, pageFit: pageFit, exeWindow: (exeWinBase, exeWinSize))
        }
        return (b, poolMid, lowRegion)
    }
}
let MB: UInt = 1 << 20
func on(_ v: String?) { if let v { setenv("MADEIRA_POOL_TOPUP", v, 1) } else { unsetenv("MADEIRA_POOL_TOPUP") } }
// name, asked, window MB, region A (base, MB), logged pool MB, free runs (base, MB), at least this much with the switch on
typealias Launch = (name: String, asked: Int, win: UInt, a: (UInt, UInt), logged: UInt, runs: [(UInt, UInt)], least: UInt)
let launches: [Launch] = [
@@LAUNCHES@@
]
for l in launches {
    func go(_ refuse: Int = 0) -> (b: H.Region?, m: H.Region?, c: H.Region?) {
        Map.only(free: l.runs.map { ($0.0, $0.1 * MB) })
        var at = l.a.0
        precondition(vm_allocate(0, &at, l.a.1 * MB, 0) == 0, "\(l.name): region A fits its run")
        Map.refuse = refuse
        return H.launch(a: (l.a.0, l.a.1 * MB), asked: l.asked << 20, windowMB: l.win, pair: true)
    }
    func total(_ r: (b: H.Region?, m: H.Region?, c: H.Region?)) -> UInt { l.a.1 + ((r.b?.size ?? 0) + (r.m?.size ?? 0) + (r.c?.size ?? 0)) / MB }
    MadeiraConfig.cfg = [:]
    for v in [nil, "0"] as [String?] {
        on(v); let r = go()
        precondition(total(r) == l.logged && r.m == nil && r.c == nil, "\(l.name): off gives \(total(r)), logged \(l.logged)")
        precondition(!LogStore.shared.lines.contains { $0.contains("pool-topup") })
    }
    on("1")
    let r = go(), t = total(r)
    precondition(t >= l.least && t <= UInt(l.asked), "\(l.name): on gives \(t)")
    let winEnd = 0x140000000 + l.win * MB
    if let c = r.c { precondition(c.base >= 0x119000000 && c.base + c.size <= 0x140000000, "\(l.name): C below the window") }
    if let m = r.m { precondition(m.base >= l.a.0 + l.a.1 * MB && m.base + m.size <= r.b!.base, "\(l.name): M between A and B") }
    precondition(l.a.0 >= winEnd)
    // Explicit 0 lines win over the switch.
    MadeiraConfig.cfg = ["pool-low": "0", "pool-mid": "0"]
    precondition(total(go()) == l.logged, "\(l.name): pool-low = 0 and pool-mid = 0")
    // The debugger refuses B twice: C may stand in, the total stays within what was asked for.
    MadeiraConfig.cfg = [:]
    precondition(total(go(2)) <= UInt(l.asked), "\(l.name): refused B")
    print("PASS: \(l.name): \(l.logged) MB as logged, \(t) MB of \(l.asked) with the switch on (between \((r.m?.size ?? 0) / MB), below \((r.c?.size ?? 0) / MB))")
}
precondition(H.topupMissing(asked: 896 << 20, have: 832 << 20) == 0)
precondition(H.topupMissing(asked: 896 << 20, have: 800 << 20) == 96 << 20)
'''
# From players' logs (Dec 2026); the last number is what the switch must give at least. Persona 3 Reload: no run is long enough.
launches = '''
    ("Demon Slayer -Kimetsu no Yai 216", 1152, 528, (0x161000000, 224), 464, [(0x129800000, 360), (0x161000000, 235), (0x170320000, 252)], 600),
    ("Persona 3 Reload 216", 896, 368, (0x157000000, 352), 592, [(0x11db48000, 69), (0x134800000, 184), (0x157000000, 358), (0x170010000, 255)], 592),
    ("PRAGMATA 221", 896, 384, (0x158000000, 336), 576, [(0x129400000, 364), (0x158000000, 348), (0x1707b0000, 248)], 768),
    ("Dead Space 225", 896, 432, (0x15b000000, 256), 560, [(0x129c2c000, 355), (0x15b000000, 260), (0x16cd94000, 306)], 768),
    ("Shin Megami Tensei V 225", 896, 352, (0x156000000, 336), 640, [(0x130c00000, 244), (0x156000000, 347), (0x16c400000, 316)], 736),
    ("Sonic Racing 216", 896, 336, (0x155000000, 384), 640, [(0x12f400000, 268), (0x155000000, 386), (0x16f970000, 262)], 736),
    ("Dead Space 221", 896, 432, (0x15b000000, 288), 544, [(0x12781c000, 391), (0x15b000000, 296), (0x16f250000, 269)], 768),
    ("Need for Speed Heat  216", 896, 416, (0x15a000000, 304), 560, [(0x132234000, 221), (0x15a000000, 305), (0x16fac8000, 261)], 624),
    ("Spelunky 2 221", 896, 128, (0x148000000, 368), 608, [(0x1206ec000, 505), (0x148000000, 381), (0x165400000, 164), (0x170790000, 248)], 880),
    ("TUNNEL ESCAPE - Fates Entwin 221", 896, 128, (0x148000000, 624), 768, [(0x127230000, 129), (0x12f800000, 264), (0x148000000, 625), (0x16fe9c000, 145)], 880),
    ("Football Manager 27 216", 896, 128, (0x148000000, 272), 544, [(0x12e5a0000, 282), (0x148000000, 285), (0x15dbb0000, 251), (0x16e010000, 287)], 880),
    ("SONIC X SHADOW GENERATIONS 221", 896, 384, (0x158000000, 368), 624, [(0x121368000, 169), (0x135800000, 168), (0x158000000, 371), (0x16ffc0000, 256)], 768),
    ("fut12go 216", 896, 128, (0x148000000, 272), 544, [(0x121910000, 486), (0x148000000, 285), (0x15d400000, 286), (0x16fb6c000, 260)], 880),
    ("Sonic Racing 216", 896, 336, (0x155000000, 384), 656, [(0x130800000, 248), (0x155000000, 391), (0x16e044000, 287)], 736),
    ("Dawn of Defiance 216", 896, 128, (0x148000000, 272), 512, [(0x1240f0000, 447), (0x148000000, 285), (0x162c00000, 202), (0x17020c000, 253)], 880),
    ("Dawn of Defiance 216", 896, 128, (0x14f000000, 480), 752, [(0x121e74000, 449), (0x14f000000, 488), (0x16e064000, 287)], 880),
    ("Dome Keeper 216", 896, 128, (0x148000000, 272), 592, [(0x1275c4000, 394), (0x148000000, 285), (0x160bb4000, 162), (0x16b6b0000, 329)], 880),
    ("Sonic Racing 216", 896, 336, (0x155000000, 416), 624, [(0x12e000000, 288), (0x155000000, 423), (0x172048000, 223)], 736),
    ("Sonic Racing 216", 896, 336, (0x155000000, 416), 624, [(0x127000000, 400), (0x155000000, 427), (0x1722fc000, 221)], 736),
    ("Sonic Racing 216", 896, 336, (0x155000000, 416), 656, [(0x12f800000, 264), (0x155000000, 424), (0x17005c000, 255)], 736),
    ("Sonic Racing 216", 896, 336, (0x155000000, 384), 624, [(0x12f618000, 265), (0x155000000, 396), (0x170338000, 252)], 736),
    ("Sonic Racing 216", 896, 336, (0x155000000, 352), 624, [(0x129758000, 261), (0x155000000, 364), (0x16e530000, 282)], 736),
    ("fut12go 216", 896, 128, (0x148000000, 304), 624, [(0x120cb8000, 499), (0x148000000, 317), (0x15f800000, 184), (0x16b7c4000, 328)], 880),
'''
with tempfile.TemporaryDirectory() as d:
    s, exe = Path(d, 'm.swift'), Path(d, 'm')
    s.write_text(source.replace('@@LAUNCHES@@', launches))
    subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', '-o', exe, s], check=True)
    subprocess.run([exe], check=True)
print('pool-topup: all checks passed')
