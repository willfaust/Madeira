#!/usr/bin/env python3
"""[jit-early-pool] The library makes the JIT pool before the app that switched on JIT stops answering.

Compiles the production section of StikJITHelper.swift and allocatePool with stand-ins for the kernel and the
debugger, runs a held pool through each kind of start, and checks that no setting allocatePool reads is missing
from the plan that is compared. With --require-swift a missing swiftc fails.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
jit = (app / 'StikJITHelper.swift').read_text(encoding='utf-8')
library = (app / 'Library.swift').read_text(encoding='utf-8')
gen = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')
failures = 0


def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def between(src, head, tail):
    start = src.index(head)
    return src[start:src.index(tail, start)]


section = between(jit, '    // MARK: jit-early-pool', '    /// The region a debugger made but did not report: exactly')
allocate = between(jit, '    static func allocatePool(', '    /// `early`: from the library')
detach = between(jit, '    static func detachDebugger() {', '\n    }\n') + '\n    }\n'
trace = between(jit, '    struct AttachTrace {', '\n    }\n') + '\n    }\n'

require('MadeiraConfig.flag("MADEIRA_JIT_EARLY_POOL", fallback: earlyAuto == .on)' in section, 'the line decides; without it only a lost late request turns it on')
require('OVERLAY["env.MADEIRA_JIT_EARLY_POOL"]' in gen, 'the catalog documents the switch')
require('noteLostRequest(early: early)' in between(jit, 'if refusal == .lost {', 'return nil'), 'a lost request is noted')
request = jit[jit.index('    private static func requestPool('):]
require(request.index('if early { return nil }') < request.index('BAD POOL: no valid placement after retries'),
        'a refused early request does not close Madeira')
require('StikJITHelper.jitFromBuiltIn = true' in (app / 'JITSetup.swift').read_text(encoding='utf-8'), 'Built-in StikJIT is told apart')
require('StikJITHelper.takePoolEarly(' in between(library, 'final class LibraryJITState', 'struct SteamMatch'), 'the library asks')
require('reason == StikJITHelper.earlyPoolMessage' in (app / 'ContentView.swift').read_text(encoding='utf-8'), 'a refused start offers Enable JIT')

# Read by the file, but no part of the pool: log only, or about the request itself.
other = {'MADEIRA_BIG_MAP', 'MADEIRA_MID_MAP', 'MADEIRA_JIT_LOST_DEBUGGER', 'MADEIRA_JIT_TRAP_FALLBACK', 'MADEIRA_JIT_ATTACH_CHECK',
         'MADEIRA_QUIET_FALSE_ERRORS', 'MADEIRA_JIT_EARLY_POOL', 'MADEIRA_POOL_OCCUPANTS', 'MADEIRA_POOL_RX_RETRY'}
other |= {'MADEIRA_BIG_PICTURE_ROOM'}   # stops or asks for a Big Picture start; the pool's own layout is env.MADEIRA_SC_PA_POOLS
read = set(re.findall(r'(?:gameValue|MadeiraConfig\.get|MadeiraConfig\.flag|getenv)\("([^"]+)"', jit))
read |= set(re.findall(r'environment\["([^"]+)"', jit))
listed = set(re.findall(r'"([^"]+)"', between(section, 'static let planKeys', 'private static func currentPlan')))
missing = {k.removeprefix('env.') for k in read} - {''} - listed - other - {'pool'}
require(not missing, 'every setting the pool depends on is compared' + (': missing ' + ', '.join(sorted(missing)) if missing else ''))

swiftc = shutil.which('swiftc')
if swiftc:
    source = r'''
import Foundation
typealias vm_address_t = UInt
typealias vm_size_t = UInt
typealias Kr = Int32
func mach_task_self() -> Int32 { 0 }
let mach_task_self_: Int32 = 0
var freed: [(UInt, UInt)] = []
func vm_deallocate(_ t: Int32, _ a: UInt, _ s: UInt) -> Kr { freed.append((a, s)); return 0 }
var attached = false, detaches = 0, requests: [(Int, Bool)] = [], refuse = false
func isDebuggerAttached() -> Bool { attached }
func jit26_detach() { precondition(attached, "a detach nobody answers"); detaches += 1; attached = false }
func jit_available_memory() -> UInt64 { 4 << 30 }
func madeira_pool_addr_probe(_ n: Int32) {}
final class LogStore { enum Level { case info, success, error }; static let shared = LogStore(); func log(_ s: String, level: Level = .info) {} }
enum MadeiraConfig {
    static var cfg: [String: String] = [:], game: [String: String] = [:]
    static func get(_ k: String) -> String? { cfg[k] }
    static func gameValue(_ k: String) -> String? { game[k] }
    static func flag(_ k: String, fallback: Bool = true) -> Bool { cfg["env." + k].map { $0 != "0" } ?? fallback }
}
enum H {
    static var poolTaken = false, contiguousOnly = false, exeWindowAutoMB = 0
    static var poolFailure: String?
    static var poolHole: (off: Int, end: Int)?, poolHole2: (off: Int, end: Int)?
    static var poolLow: (rx: Int, size: Int)?
    static let attachTraceLock = NSLock()
    static var attachTrace = AttachTrace()
    static var slotAuto = false
    static func shortMapSlotAuto() -> Bool { slotAuto }
    static func markPoolRequest(open: Bool) {}
    static func markDetach(open: Bool) {}
    static func requestPool(poolSize: Int, early: Bool) -> (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)? {
        requests.append((poolSize >> 20, early))
        if refuse { return nil }
        poolTaken = true
        poolHole = (off: 0x20000000, end: 0x21000000)
        return (rx: UnsafeMutableRawPointer(bitPattern: 0x148000000)!, rw: UnsafeMutableRawPointer(bitPattern: 0x7000000000)!, size: 0x38000000)
    }
''' + trace + section.replace('ProcessInfo.processInfo.physicalMemory', 'ram') + allocate + detach + r'''
    static var ram: UInt64 = 7644 << 20
    static func reset(attachedFor s: Double) {
        MadeiraConfig.cfg = ["env.MADEIRA_JIT_EARLY_POOL": "1"]; MadeiraConfig.game = [:]; UserDefaults.standard.removeObject(forKey: "madeira.jit-early-auto")
        poolTaken = false; contiguousOnly = false; exeWindowAutoMB = 0; earlyPool = nil; earlyPoolRefused = false
        earlyDetached = false; earlyPoolTried = false; jitFromBuiltIn = false; ram = 7644 << 20; refuse = false
        attached = true; detaches = 0; requests = []; freed = []
        attachTrace = AttachTrace(); _ = attachTrace.look(attached: true, poolTaken: false, now: Date().timeIntervalSince1970 - s)
    }
    static func tick(idle: Bool = true) { takePoolEarly(idle: idle); DispatchQueue.global(qos: .userInitiated).sync(flags: .barrier) {}; usleep(60_000) }
    static var held: Bool { earlyPool != nil }
    static func lose(after s: Double, early: Bool = false) { requestAge = s; noteLostRequest(early: early) }
    static var refused: Bool { earlyPoolRefused }
}
func never(_ why: String, _ change: () -> Void, after s: Double = 30) {
    H.reset(attachedFor: s); change(); H.tick(); precondition(requests.isEmpty && !H.held, why)
}
let nothing = {}
never("off", { MadeiraConfig.cfg = [:] })
never("too soon", nothing, after: 10)
never("too late", nothing, after: 60)
never("built in", { H.jitFromBuiltIn = true })
never("6 GB", { H.ram = 5500 << 20 })
never("no debugger", { attached = false })
never("a pool line the library cannot apply", { MadeiraConfig.cfg["env.MADEIRA_POOL_TOPUP"] = "1" })
H.reset(attachedFor: 30); H.tick(idle: false); precondition(requests.isEmpty)
H.tick(); precondition(requests.count == 1)                                  // idle later: still taken

func hold() { H.reset(attachedFor: 30); H.tick(); precondition(H.held && !H.poolTaken && detaches == 1 && requests.count == 1 && requests[0] == (896, true)) }
hold(); H.tick(); precondition(requests.count == 1)                          // once per app run
var p = H.allocatePool(poolSize: 896 << 20)                                  // the usual start
precondition(p?.size == 0x38000000 && H.poolTaken && !H.held && requests.count == 1 && freed.isEmpty)
H.detachDebugger(); precondition(detaches == 1)

hold(); MadeiraConfig.game["pool-low"] = "1"                                 // a game with its own layout, debugger gone
p = H.allocatePool(poolSize: 896 << 20)
precondition(p == nil && H.poolFailure == H.earlyPoolMessage && H.refused && requests.count == 1 && freed.isEmpty)
attached = true                                                              // JIT enabled again
p = H.allocatePool(poolSize: 896 << 20)
precondition(p != nil && !H.held && requests.count == 2 && requests[1] == (896, false))
precondition(freed.count == 3 && freed[0] == (0x7000000000, 0x38000000))     // the alias, then the pool without the stack's hole
precondition(freed[1] == (0x148000000, 0x20000000) && freed[2] == (0x169000000, 0x17000000))
H.detachDebugger(); precondition(detaches == 2)

hold(); p = H.allocatePool(poolSize: 512 << 20); precondition(p == nil)
hold(); H.slotAuto = true; p = H.allocatePool(poolSize: 896 << 20); precondition(p == nil && H.refused); H.slotAuto = false   // short-map-fex-arena
hold(); setenv("MADEIRA_LAUNCH_32BIT", "1", 1); p = H.allocatePool(poolSize: 896 << 20); precondition(p != nil && requests.count == 1); unsetenv("MADEIRA_LAUNCH_32BIT")   // a usual map
hold(); H.contiguousOnly = true; p = H.allocatePool(poolSize: 896 << 20); precondition(p == nil)
hold(); H.exeWindowAutoMB = 336; p = H.allocatePool(poolSize: 896 << 20); precondition(p == nil && H.exeWindowAutoMB == 0)
hold(); setenv("MADEIRA_POOL_STRAY_KEEP", "1", 1); p = H.allocatePool(poolSize: 896 << 20); precondition(p == nil); unsetenv("MADEIRA_POOL_STRAY_KEEP")
hold(); attached = true; _ = H.allocatePool(poolSize: 896 << 20); H.detachDebugger(); precondition(detaches == 2)   // a new debugger is let go

H.reset(attachedFor: 30); refuse = true; H.tick(); precondition(!H.held && detaches == 0 && requests.count == 1)
refuse = false; p = H.allocatePool(poolSize: 896 << 20); precondition(p != nil && requests.count == 2)
H.reset(attachedFor: 30); MadeiraConfig.cfg["pool"] = "1024"; H.tick(); precondition(requests[0] == (1024, true))
// [jit-early-auto] without a line: one lost late request turns it on for the next app runs
func auto(_ change: () -> Void = {}, lostAfter s: Double = 60) { H.reset(attachedFor: 30); MadeiraConfig.cfg = [:]; change(); H.lose(after: s) }
auto(); precondition(H.earlyAuto == .on); H.tick(); precondition(H.held && requests.count == 1)
auto(); MadeiraConfig.cfg["env.MADEIRA_JIT_EARLY_POOL"] = "0"; H.tick(); precondition(requests.isEmpty)
auto(lostAfter: 12); precondition(H.earlyAuto == .off); H.tick(); precondition(requests.isEmpty)
auto({ H.jitFromBuiltIn = true }); precondition(H.earlyAuto == .off)
auto({ H.ram = 5500 << 20 }); precondition(H.earlyAuto == .off)
auto(); H.lose(after: 30, early: true); precondition(H.earlyAuto == .gaveUp); H.lose(after: 60); H.tick(); precondition(H.earlyAuto == .gaveUp && requests.isEmpty)
auto(); H.tick(); MadeiraConfig.game["pool-low"] = "1"; _ = H.allocatePool(poolSize: 896 << 20); precondition(H.earlyAuto == .gaveUp)
H.reset(attachedFor: 30)
print("ran")
'''
    with tempfile.TemporaryDirectory() as t:
        f = Path(t) / 'main.swift'
        f.write_text(source, encoding='utf-8')
        built = subprocess.run([swiftc, '-swift-version', '5', str(f), '-o', t + '/a'], capture_output=True, text=True)
        out = subprocess.run([t + '/a'], capture_output=True, text=True) if built.returncode == 0 else None
        errors = '\n'.join(l for l in built.stderr.splitlines() if 'error:' in l)[:1500]
        require(out is not None and out.returncode == 0 and 'ran' in out.stdout,
                'the production code handles every kind of start' + (': ' + (errors or (out.stderr[:900] if out else '')) if out is None or out.returncode else ''))
elif '--require-swift' in sys.argv:
    require(False, 'swiftc not found')
else:
    print('SKIP: no swiftc')
sys.exit(1 if failures else 0)
