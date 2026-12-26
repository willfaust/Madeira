#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DOCK_SERVICE_LIST: the Dock finds a launcher's service where Wine writes it."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, (head, s.count(head))
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
def run(code, cases, name=None, defs=()):
    """cases: (value of the switch or None, argument, wanted output, what it shows)"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        if subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', *defs, '-o', f'{t}/t', f'{t}/t.c', '-lm']).returncode:
            return ok(False, 'the code cut from the source compiles')
        for value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            try:
                r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
                got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode} {r.stdout.strip()}'
            except subprocess.TimeoutExpired: got = 'no end in 60 s'
            ok(got == want, what if got == want else f'{what} (got {got})')

swiftc = shutil.which('swiftc')
s = read('app/Madeira/DockGameSession.swift')
if not swiftc:
    print('SKIP: swiftc not found; the parser is not run'); ok('"ControlSet001"' in s, 'the name Wine writes is in the parser')
else:
    main = r"""import Foundation
enum MadeiraConfig {
    static func parse(_ t: String) -> [String: String] { t.isEmpty ? [:] : ["env.MADEIRA_DOCK_SERVICE_LIST": t] }
    static func get(_ k: String) -> String? { nil }
    static func flag(_ n: String, fallback: Bool = true) -> Bool { getenv(n).map { String(cString: $0) != "0" } ?? fallback }
}
@main struct Main { static func main() {
    func section(_ set: String, _ name: String, _ image: String) -> String {
        "[System\\\\" + set + "\\\\Services\\\\" + name + "] 1700000000\n\"ImagePath\"=" + image + "\n\"Start\"=dword:00000002\n\"Type\"=dword:00000010\n\n" }
    let own = "str(2):\"%SystemRoot%\\\\system32\\\\winedevice.exe\"", other = "\"C:\\\\Program Files\\\\P\\\\svc.exe\""
    for set in ["ControlSet001", "CurrentControlSet"] {
        let text = section(set, "MountMgr", own) + section(set, "PublisherSvc", other) + section(set, "PublisherSvc\\\\Parameters", other)
        try! text.write(toFile: CommandLine.arguments[1] + "/system.reg", atomically: true, encoding: .utf8)
        let d = DockGameSession.decide(prefix: URL(fileURLWithPath: CommandLine.arguments[1]), gameConfig: CommandLine.arguments[2])
        print(d.services.map(\.name).joined(separator: ",") + " " + d.exported, terminator: ";")
    }
    print()
} }
"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 'T.swift').write_text(main); Path(t, 'D.swift').write_text(s)
        ok(subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', '-o', f'{t}/x', f'{t}/T.swift', f'{t}/D.swift', str(Path(__file__).resolve().parents[2] / 'app/Madeira/RegistryText.swift')]).returncode == 0, 'the parser compiles')
        for value, want, what in (('1', 'PublisherSvc 1;PublisherSvc 1;', '1: the service is found under the name Wine writes and under the link, and the service manager starts'),
                                  (None, '0;PublisherSvc 1;', 'unset: as before, only under the link name'),
                                  ('0', '0;PublisherSvc 1;', '0: as before')):
            got = subprocess.run([f'{t}/x', t, value or ''], capture_output=True, text=True, timeout=60).stdout.strip().replace('; ', ';')
            ok(got == want, f'{what} ({got})')

sys.exit(bool(bad))
