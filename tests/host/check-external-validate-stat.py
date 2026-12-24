#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""external-validate-stat: the launch drive check uses stat()/lstat(), not URL resource values (CoreServices' MountInfo
lock; 190 watchdog kill with a stuck exFAT drive). Source checks on every host; with a Swift compiler, a fixture runs the
same stat/lstat mode tests on a directory, a regular file, a symlink and a missing path (Glibc on Linux, Darwin on macOS)."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
ed = (root / 'app/Madeira/ExternalDrives.swift').read_text(encoding='utf-8')
es = (root / 'app/Madeira/ExternalStorage.swift').read_text(encoding='utf-8')
cat = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')
fails = 0
def check(ok, what):
    global fails
    print(('PASS: ' if ok else 'FAIL: ') + what); fails += not ok

check('static var statValidate: Bool { MadeiraConfig.flag("MADEIRA_EXTERNAL_STAT_VALIDATE") }' in ed,
      'switch read through MadeiraConfig.flag (fallback true = default on)')
v = ed[ed.index('private static func validateRoot('):]; v = v[:v.index('\n    }\n')]
check('if statValidate || forceStat {' in v and 'stat(root.path, &info) == 0' in v and '== S_IFDIR' in v, 'validateRoot: stat + directory test when on')
check(v.index('stat(root.path') < v.index('checkResourceIsReachable'), 'validateRoot: the URL calls only in the off branch')
f = es[es.index('static func verify(_ id: String, root: URL, useStat: Bool = true)'):]; f = f[:f.index('\n    }\n')]
check('useStat: Bool = true' in f and 'if useStat {' in f and 'lstat(url.path, &info) == 0' in f and '== S_IFREG' in f, 'identity verify: lstat + regular file when on')
check('verify(identity, root: root, useStat: statValidate || forceStat)' in ed, 'validateRoot passes the switch to identity verify')
check('guard regular, !symlink, size <= 128' in f, 'identity verify: same symlink/size/content rules both ways')
check('"env.MADEIRA_EXTERNAL_STAT_VALIDATE"' in cat and '"default": "1"' in cat[cat.index('"env.MADEIRA_EXTERNAL_STAT_VALIDATE"'):][:400],
      'catalog: env.MADEIRA_EXTERNAL_STAT_VALIDATE, default 1')

swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no Swift compiler (fixture)')
else:
    with tempfile.TemporaryDirectory(prefix='madeira-evs-') as d:
        d = Path(d)
        (d / 'dir').mkdir(); (d / 'file').write_text('x' * 40); os.symlink(d / 'file', d / 'link')
        src = d / 'main.swift'
        src.write_text('''#if canImport(Darwin)
import Darwin
typealias Sys = Darwin
#else
import Glibc
#endif
func isDir(_ p: String) -> Bool { var i = stat(); return stat(p, &i) == 0 && (i.st_mode & S_IFMT) == S_IFDIR }
func regularSize(_ p: String) -> Int? { var i = stat(); guard lstat(p, &i) == 0, (i.st_mode & S_IFMT) == S_IFREG else { return nil }; return Int(i.st_size) }
let b = CommandLine.arguments[1]
print("dir=\\(isDir(b + "/dir")),\\(isDir(b + "/file")),\\(isDir(b + "/none"))")
print("reg=\\(regularSize(b + "/file").map { "\\($0)" } ?? "nil"),\\(regularSize(b + "/link") == nil),\\(regularSize(b + "/dir") == nil),\\(regularSize(b + "/none") == nil)")
''')
        r = subprocess.run([swiftc, str(src), '-o', str(d / 'evs')], capture_output=True, text=True)
        check(r.returncode == 0, 'fixture compiles' + ('' if r.returncode == 0 else ': ' + r.stderr[-300:]))
        if r.returncode == 0:
            out = subprocess.run([str(d / 'evs'), str(d)], capture_output=True, text=True).stdout
            check('dir=true,false,false' in out, 'stat: directory yes, file no, missing no')
            check('reg=40,true,true,true' in out, 'lstat: file is regular (size 40); symlink, directory, missing are refused')

print('external-validate-stat: ' + ('PASS' if not fails else f'FAIL ({fails})'))
sys.exit(1 if fails else 0)
