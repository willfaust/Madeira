#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_LINUX_START_TIDY: every file made for one Wine Linux start is deleted after it."""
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

s = read('app/Madeira/ObeliskLinux.swift')
a = s.index('    static func removeGameArguments()'); body = s[a:s.index('\n    }\n', a) + 7]
listing = re.search(r'    static let startFiles = .*\n', s)
swift = """import Foundation
import Glibc
enum MadeiraConfig { static func flag(_ n: String) -> Bool { getenv(n).map { String(cString: $0) != "0" } ?? true } }
enum X {
    static let linuxSupport = URL(fileURLWithPath: CommandLine.arguments[1])
    static func gameHome(_ k: String) -> URL { linuxSupport.appendingPathComponent("games/" + k, isDirectory: true) }
""" + (listing.group() if listing else '') + body + '}\nX.removeGameArguments()\n'
written = ['.obelisk-args', '.obelisk-steam-auth', '.obelisk-steam', '.obelisk-env', '.obelisk-ea.reg']
ok(all(f'"{n}"' in s for n in written + ['.obelisk-ea-license']), 'these are the files a start writes')
app = read('app/Madeira/MadeiraApp.swift')
ok('if MadeiraConfig.flag("MADEIRA_LINUX_START_TIDY") { ObeliskLinuxSession.removeGameArguments() }' in app, 'the app also cleans up once when it opens')
swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: swiftc not found; the clean-up is not run'); ok(listing is not None and '.obelisk-env' in listing.group(), 'the list holds the environment file')
else:
    with tempfile.TemporaryDirectory() as t:
        Path(t, 'main.swift').write_text(swift)
        ok(subprocess.run([swiftc, '-swift-version', '5', '-o', f'{t}/x', f'{t}/main.swift']).returncode == 0, 'the clean-up compiles')
        for value, want, what in ((None, ['prefix.etat'], 'unset: only what is no start file stays'),
                                  ('0', sorted(written[2:] + ['.obelisk-ea-license', 'prefix.etat']), '0: as before')):
            home = Path(t, 'w' + (value or ''), 'games', 'g1'); (home / '.obelisk-ea-license').mkdir(parents=True)
            for n in written + ['prefix.etat', '.obelisk-ea-license/x.dlf']: (home / n).write_text('x')
            env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_LINUX_START_TIDY'}
            if value: env['MADEIRA_LINUX_START_TIDY'] = value
            subprocess.run([f'{t}/x', str(home.parents[1])], env=env, timeout=60)
            left = sorted(os.listdir(home)); ok(left == want, f'{what} ({left})')

sys.exit(bool(bad))
