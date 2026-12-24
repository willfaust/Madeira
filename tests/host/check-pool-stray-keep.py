#!/usr/bin/env python3
"""(pool-stray-keep) env.MADEIRA_POOL_STRAY_KEEP: a pool region B that lands below the executable window becomes region C.

Cyberpunk 2077 on 0.2.229 (iPhone, four player launches): "[pool-split] the second region landed at 0x124c8c000, not in the
run at 0x16ffac000 -- released (kr=0)" and 10 ms later "[pool-low] free runs below the window: 0x134ce0000+179MB ... no
region C": the released range is still taken. Compiles the production takeSecondRegion, takeLowRegion, freeRuns' callers
and strayFitsLow against a model of the address map (first-fit debugger, permanent executable ranges, a thread that maps
into a run between the census and the plug) with the logged addresses. Text checks always run; the model needs swiftc.
"""
from pathlib import Path
import os, shutil, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
swift = (root / 'app/Madeira/StikJITHelper.swift').read_text()
cat = (root / 'build/tools/gen-config-catalog.py').read_text()


def func(sig):
    start = swift.index(sig)
    return swift[start:swift.index('\n    }\n', start) + 7]


assert 'environment["MADEIRA_POOL_STRAY_KEEP"]) == "1"' in swift, 'off unless the value is 1'
assert swift.count('keepStray: poolStrayKeepOn && poolLowOn && !pairBelow)') == 1, 'only the pool-pair call, only with pool-low'
assert swift.index('strayLow = nil  // pool-stray-keep') < swift.index('pairSecond = takeSecondRegion(') \
    < swift.index('lowRegion = takeLowRegion('), 'reset, B, then region C'
assert '} else if pairSingle > poolSize && !(pairBelow && got == pa.base) {' in swift.split('if strayLow != nil {', 1)[1][:300], 'no single-region request on top of a kept region'
row = cat.split('"env.MADEIRA_POOL_STRAY_KEEP": (')[1].split('\n')[0]
assert 'steam:1091500' in row and 'exe:Cyberpunk2077.exe' in row
assert '"default": "0"' in cat.split('OVERLAY.setdefault("env.MADEIRA_POOL_STRAY_KEEP"')[1].split('\n')[0]
print('PASS: off by default, on for Cyberpunk 2077, only with pool-low, reset at every pool request')

swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc') or '/root/.local/share/swiftly/bin/swiftc'
if not Path(swiftc).exists():
    raise SystemExit('SKIP: the model needs swiftc')

props = swift[swift.index('    private static var poolLowOn: Bool {'):swift.index('    /// madeira-bcd split pool: the second debugger region.')]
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

/// The address map: taken ranges; `permanent` ones (prepared by the debugger) stay taken when released.
enum Map {
    static var taken: [(base: UInt, end: UInt, permanent: Bool)] = []
    static var refusePlugs = 0              // the next N fixed requests of 200 MB or more meet a thread's new mapping
    static var racer: (() -> Void)? = nil
    static func reset(_ r: [(UInt, UInt)]) { taken = r.map { ($0.0, $0.1, false) }; refusePlugs = 0; racer = nil }
    static func free(_ a: UInt, _ n: UInt) -> Bool { !taken.contains { $0.base < a + n && $0.end > a } }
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
    if n >= 200 << 20 && Map.refusePlugs > 0 { Map.refusePlugs -= 1; Map.racer?() }
    guard Map.free(a, n) else { return 3 }
    Map.taken.append((a, a + n, false)); return 0
}
@discardableResult func vm_deallocate(_ t: UInt32, _ a: UInt, _ n: UInt) -> kern_return_t {
    Map.taken.removeAll { !$0.permanent && $0.base >= a && $0.end <= a + n }; return 0
}
func vm_protect(_ t: UInt32, _ a: UInt, _ n: UInt, _ m: Int32, _ p: Int32) -> kern_return_t { 0 }
func jit26_prepare_region(_ p: UnsafeMutableRawPointer?, _ n: Int) -> UnsafeMutableRawPointer? {
    let r = Map.runs(0x100000000, 0x180000000).first { $0.size >= UInt(n) }?.base ?? 0x7000000000
    Map.taken.append((r, r + UInt(n), true)); return UnsafeMutableRawPointer(bitPattern: r)
}
extension UInt { init(bitPattern p: UnsafeMutableRawPointer) { self = UInt(bitPattern: Optional(p)) } }

enum H {
    static var poolMid: (base: vm_address_t, size: vm_address_t)? = nil
    private static func freeRuns(_ lo: vm_address_t, _ hi: vm_address_t, minSize: vm_address_t)
        -> [(base: vm_address_t, size: vm_address_t)] { Map.runs(lo, hi).filter { $0.size >= minSize } }
''' + func('private static func poolRunSize(') + props + func('private static func takeSecondRegion(') \
    + func('private static func takeLowRegion(') + r'''
    static let window: (base: UInt, size: UInt) = (0x140000000, 128 << 20)
    /// pool-pair's B, region C, then the later try for B, in allocatePool's order.
    static func launch(aEnd: UInt, want: Int) -> (b: (base: UInt, size: UInt)?, c: (base: UInt, size: UInt)?) {
        poolMid = nil; strayLow = nil; LogStore.shared.lines = []
        var b = takeSecondRegion(above: aEnd, want: want, pageFit: true, exeWindow: window,
                                 keepStray: poolStrayKeepOn && poolLowOn)
        let c = poolLowOn ? takeLowRegion(poolRx: 0x148000000, exeWindow: window, pageFit: true) : nil
        if b == nil { b = takeSecondRegion(above: aEnd, want: want, pageFit: true, exeWindow: window) }
        precondition(strayLow == nil)
        return (b, c)
    }
}
let MB: UInt = 1 << 20
func on(_ v: String?) { if let v { setenv("MADEIRA_POOL_STRAY_KEEP", v, 1) } else { unsetenv("MADEIRA_POOL_STRAY_KEEP") } }
MadeiraConfig.cfg = ["pool-low": "1"]
// (name, first run below the window, its end, A's end, B's run). A thread maps up to the logged landing address.
let launches: [(String, UInt, UInt, UInt, UInt)] = [
    ("b80a34b9", 0x124c8c000, 0x140000000, 0x16f000000, 0x16ffac000),
    ("e989f9cb", 0x12bfa8000, 0x140000000, 0x16b000000, 0x16bfd4000),
    ("ebb81c37", 0x129400000, 0x139bb4000, 0x16f0bc000, 0x16f84c000),
    ("f095f087", 0x12a658000, 0x140000000, 0x15fd00000, 0x16b614000)]
for (name, low, lowEnd, aEnd, bRun) in launches {
    func setUp(refuse: Int) {
        let before = low - 0x100000
        Map.reset([(0x100000000, before), (lowEnd, 0x140000000), (0x140000000, 0x148000000), (0x148000000, aEnd), (aEnd, bRun)]
                  .filter { $0.0 < $0.1 })
        Map.refusePlugs = refuse
        var at = before
        Map.racer = { Map.taken.append((at, at + 0x100000, false)); at += 0x100000 }
    }
    let bSize = 0x180000000 - bRun
    // As shipped: the plug is refused once, B lands low, the range is lost and there is no region C.
    for v in [nil, "0"] as [String?] {
        on(v); setUp(refuse: 1)
        let r = H.launch(aEnd: aEnd, want: 896 << 20)
        precondition(LogStore.shared.lines.contains { $0.contains(String(format: "landed at 0x%lx, not in the run at 0x%lx", low, bRun)) }, name)
        precondition(r.b?.base == bRun && r.b?.size == bSize && r.c == nil, "\(name): off = the logged result")
        precondition(!LogStore.shared.lines.contains { $0.contains("pool-stray-keep") })
    }
    // On, the plug refused once: the second round closes the run, B lands right, region C is taken as usual.
    on("1"); setUp(refuse: 1)
    var r = H.launch(aEnd: aEnd, want: 896 << 20)
    precondition(r.b?.base == bRun && r.b?.size == bSize, name)
    precondition(LogStore.shared.lines.contains { $0.contains("1 more round(s), 0 left") }, name)
    if lowEnd - low >= 192 * MB { precondition(r.c != nil && r.c!.base + r.c!.size <= 0x140000000 && r.c!.size >= 64 * MB, name) }
    // On, the plugs refused every time: B lands low and is region C; the later try still gets B.
    setUp(refuse: 1000); Map.racer = nil
    let plain = Map.taken
    Map.racer = { Map.taken.append((low + 32 * MB, low + 32 * MB + 0x4000, false)) }
    Map.taken = plain
    // the racer's page goes away again before the debugger looks (a short-lived mapping)
    r = { Map.shortLived = true; defer { Map.shortLived = false }; return H.launch(aEnd: aEnd, want: 896 << 20) }()
    precondition(r.b?.base == bRun && r.b?.size == bSize, name)
    precondition(r.c != nil && r.c!.size == bSize && r.c!.base + bSize <= 0x140000000, "\(name): B kept as region C")
    precondition(LogStore.shared.lines.contains { $0.contains("kept for region C") })
    print("PASS: \(name): off = no region C as logged; on = B in its run, region C \(r.c!.size >> 20) MB")
}
// Without pool-low nothing is kept.
MadeiraConfig.cfg = [:]; on("1")
precondition(H.strayFitsLow(base: 0x124c8c000, size: 0x10054000, floor: 0x119000000, window: 0x140000000, pool: 0x148000000))
precondition(!H.strayFitsLow(base: 0x7000000000, size: 256 * MB, floor: 0x119000000, window: 0x140000000, pool: 0x148000000))
precondition(!H.strayFitsLow(base: 0x118000000, size: 256 * MB, floor: 0x119000000, window: 0x140000000, pool: 0x148000000))
precondition(!H.strayFitsLow(base: 0x138000000, size: 256 * MB, floor: 0x119000000, window: 0x140000000, pool: 0x148000000))
precondition(!H.strayFitsLow(base: 0x124c8c000, size: 63 * MB, floor: 0x119000000, window: 0x140000000, pool: 0x148000000))
precondition(!H.strayFitsLow(base: 0x124c8c000, size: 256 * MB, floor: 0x119000000, window: 0x140000000, pool: 0x120000000))
print("PASS: a region in the guest window, under the floor, across the window, too small or above the pool is never region C")
'''
# a short-lived mapping: refuses the plug, gone when the debugger allocates
source = source.replace('static var refusePlugs = 0 ', 'static var shortLived = false\n    static var refusePlugs = 0 ')
source = source.replace('Map.racer?() }\n    guard Map.free(a, n) else { return 3 }',
                        'Map.racer?() }\n    guard Map.free(a, n) else {\n        if Map.shortLived { Map.taken.removeAll { $0.end - $0.base == 0x4000 } }\n        return 3 }')
with tempfile.TemporaryDirectory() as tmp:
    f = Path(tmp) / 'main.swift'
    f.write_text(source)
    subprocess.run([swiftc, '-swift-version', '5', '-o', tmp + '/t', str(f)], check=True)
    subprocess.run([tmp + '/t'], check=True)
