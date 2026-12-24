#!/usr/bin/env python3
"""[jit-lost-debugger] A pool request whose debugger has left keeps Madeira open and offers Enable JIT.

Compiles the production decisions (StikJITHelper.poolRefusal / unreportedRegion) and checks where they sit.
With --require-swift a missing swiftc fails.
"""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
jit = (app / 'StikJITHelper.swift').read_text(encoding='utf-8')
view = (app / 'ContentView.swift').read_text(encoding='utf-8')
trail = (app / 'LogTrail.swift').read_text(encoding='utf-8')
gen = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')
failures = 0


def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def body(src, head):
    start = src.index(head)
    return src[start:src.index('\n    }\n', start) + 7]


require('MadeiraConfig.flag("MADEIRA_JIT_LOST_DEBUGGER", fallback: true)' in jit, 'on unless the line says 0')
require('OVERLAY["env.MADEIRA_JIT_LOST_DEBUGGER"]' in gen, 'the catalog documents the switch')
lost = jit.index('if refusal == .lost {')
require(lost < jit.index('return nil', lost) < jit.index('BAD POOL: no valid placement after retries'),
        'a lost debugger returns before the 10 second exit is armed')
require('attachedNow: requestUnanswered && debuggerAttached && lostDebuggerCheck && debuggerStays()' in jit, 'the debugger is looked up again after the request')
require('debuggerAttached && (!lostDebuggerCheck || debuggerStays())' in jit, 'pool-rx-retry does not ask a debugger that left')
a, b, c = (view.index(x) for x in ('markPoolRequest(open: true)', 'StikJITHelper.allocatePool(', 'markPoolRequest(open: false)'))
require(a < b < c, 'the mark is set before the request and gone after it')
require('reason == StikJITHelper.lostDebuggerMessage' in view, 'the start failure offers Enable JIT')
report = body(trail, '    private static func reportLastRun() {')
require(report.index('takePoolStall()') < report.index('Session.markerURL'), 'an old mark is taken even without a last run')
require('if !poolStall { AutoTune.lastRunKilled' in report, 'auto-tune does not change settings for a stalled start')

swiftc = shutil.which('swiftc')
if swiftc:
    source = '\n'.join(['enum H {', '    enum PoolRefusal: Equatable { case neverAttached, lost, answeredZero, placement }',
                        body(jit, '    static func poolRefusal('), body(jit, '    static func unreportedRegion('), '}']) + r'''
func r(_ u: Bool, _ b: Bool, _ n: Bool, _ c: Bool = true) -> H.PoolRefusal { H.poolRefusal(unanswered: u, attachedBefore: b, attachedNow: n, check: c) }
precondition(r(true, true, false) == .lost)               // 0.2.230: attached=1 at the request, 0 after it
precondition(r(true, true, false, false) == .answeredZero) // the off line
precondition(r(true, true, true) == .answeredZero)        // still there, it refused
precondition(r(true, false, false) == .neverAttached)
precondition(r(false, true, false) == .placement)
let size: UInt = 880 << 20
precondition(H.unreportedRegion(size: size, freeBefore: [0x170000000], mapped: [(0x170000000, size)]) == 0x170000000)
precondition(H.unreportedRegion(size: size, freeBefore: [0x170000000], mapped: [(0x170000000, 0x4000)]) == nil)      // someone else's
precondition(H.unreportedRegion(size: size, freeBefore: [0x170000000], mapped: [(0x1b0000000, size)]) == nil)        // was not free there
precondition(H.unreportedRegion(size: size, freeBefore: [], mapped: [(0x170000000, size)]) == nil)
precondition(H.unreportedRegion(size: size, freeBefore: [1, 2], mapped: [(1, size), (2, size)]) == nil)              // two: not sure
print("ran")
'''
    with tempfile.TemporaryDirectory() as t:
        f = Path(t) / 'main.swift'; f.write_text(source, encoding='utf-8')
        built = subprocess.run([swiftc, str(f), '-o', t + '/a'], capture_output=True, text=True)
        out = subprocess.run([t + '/a'], capture_output=True, text=True) if built.returncode == 0 else None
        require(out is not None and out.returncode == 0 and 'ran' in out.stdout, 'the production decisions run' + ('' if built.returncode == 0 else ': ' + built.stderr[:600]))
elif '--require-swift' in sys.argv:
    require(False, 'swiftc not found')
else:
    print('SKIP: no swiftc')
sys.exit(1 if failures else 0)
