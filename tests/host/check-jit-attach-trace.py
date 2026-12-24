#!/usr/bin/env python3
"""[jit-attach] LOG ONLY: when the JIT debugger came and left, and its age at the pool request.

Compiles the production struct (StikJITHelper.AttachTrace) and checks where it is called.
With --require-swift a missing swiftc fails.
"""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
jit = (root / 'app/Madeira/StikJITHelper.swift').read_text(encoding='utf-8')
library = (root / 'app/Madeira/Library.swift').read_text(encoding='utf-8')
failures = 0


def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


start = jit.index('    struct AttachTrace {')
struct = jit[start:jit.index('\n    }\n', start) + 7]
refresh = library[library.index('final class LibraryJITState'):]
refresh = refresh[refresh.index('func refresh() {'):]
require('StikJITHelper.traceAttach()' in refresh[:refresh.index('guard now != enabled')], 'the library looks at every tick')
require(jit.index('attached=\\(debuggerAttached') < jit.index('traceAttach(request: true)') < jit.index('jit_arm_trap_fallback()'),
        'the age is logged before the pool request')

swiftc = shutil.which('swiftc')
if swiftc:
    source = struct + r'''
var t = AttachTrace()
precondition(t.look(attached: false, poolTaken: false, now: 0) == nil)
precondition(t.age(now: 1) == "not attached")
precondition(t.look(attached: true, poolTaken: false, now: 10) == "the debugger is attached")
precondition(t.look(attached: true, poolTaken: false, now: 12) == nil)
precondition(t.age(now: 62.6) == "53 s after it was first seen")
precondition(t.look(attached: false, poolTaken: false, now: 100) == "the debugger left 90 s after it was first seen, no pool request made")
precondition(t.look(attached: false, poolTaken: false, now: 102) == nil)
precondition(t.look(attached: true, poolTaken: false, now: 110) != nil)
precondition(t.look(attached: false, poolTaken: true, now: 120) == nil)   // it leaves after the pool by design
print("ran")
'''
    with tempfile.TemporaryDirectory() as d:
        f = Path(d) / 'main.swift'
        f.write_text(source, encoding='utf-8')
        built = subprocess.run([swiftc, str(f), '-o', d + '/a'], capture_output=True, text=True)
        out = subprocess.run([d + '/a'], capture_output=True, text=True) if built.returncode == 0 else None
        require(out is not None and out.returncode == 0 and 'ran' in out.stdout,
                'the production struct runs' + ('' if built.returncode == 0 else ': ' + built.stderr[:600]))
elif '--require-swift' in sys.argv:
    require(False, 'swiftc not found')
else:
    print('SKIP: no swiftc')
sys.exit(1 if failures else 0)
