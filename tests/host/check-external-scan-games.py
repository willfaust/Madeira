#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""external-scan-games: Find games on an external drive lists games whose program or folder is named like a helper's.
ExternalGameScan is cut out of ExternalDrives.swift and scans a temporary folder. No network."""
from pathlib import Path
import shutil, subprocess, sys, tempfile

text = (Path(__file__).resolve().parents[2] / 'app/Madeira/ExternalDrives.swift').read_text(encoding='utf-8')
scan = text[text.index('enum ExternalGameScan {'):text.index('/// Lists the games found on one external folder')]
MAIN = 'import Foundation\nenum GameMover { static func gameFolder(_ path: String) -> String { path } }\nenum MadeiraConfig { static func flag(_ n: String) -> Bool { CommandLine.arguments.count < 3 } }\n' + scan + r'''
let root = URL(fileURLWithPath: CommandLine.arguments[1])
print(ExternalGameScan.scan(root).map { String($0.path.dropFirst(root.path.count + 1)) }.sorted().joined(separator: "\n"))
'''
games = ['Crash 4/CrashBandicoot4.exe', 'N Sane/CrashBandicootNSaneTrilogy.exe', 'Demo/Windows/Demo.exe', 'Plain/plain.exe']
helpers = ['Plain/CrashReportClient.exe', 'Plain/UnityCrashHandler64.exe', 'Plain/crashpad_handler.exe', 'Plain/crash_reporter.exe', 'Plain/CrashSender1403.exe', 'Plain/crash.exe',
           'Plain/setup.exe', 'Plain/unins000.exe', 'PC/Windows/notepad.exe', 'PC/Windows/System32/cmd.exe', 'Plain/_CommonRedist/vc.exe']
helpers.remove('Plain/UnityCrashHandler64.exe')   # listed before and after: only names that begin with a helper's are left out
failed = 0
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp); drive = tmp / 'drive'; (tmp / 'main.swift').write_text(MAIN, encoding='utf-8')
    for name in games + helpers: (drive / name).parent.mkdir(parents=True, exist_ok=True); (drive / name).write_text('MZ')
    built = subprocess.run([shutil.which('swiftc'), '-swift-version', '5', str(tmp / 'main.swift'), '-o', str(tmp / 'scan')], capture_output=True, text=True)
    if built.returncode: print('FAIL: the scan compiles\n' + built.stderr[-3000:]); sys.exit(1)
    def check(ok, what):
        global failed
        print(('PASS: ' if ok else 'FAIL: ') + what); failed += not ok
    found = subprocess.run([str(tmp / 'scan'), str(drive)], capture_output=True, text=True).stdout.split('\n')
    for name in games: check(name in found, f'{name} is listed')
    check(not set(helpers) & set(found), 'helpers and a real Windows folder are not: ' + ', '.join(sorted(set(helpers) & set(found))))
    if 'MADEIRA_EXTERNAL_SCAN_GAMES' in scan:
        off = subprocess.run([str(tmp / 'scan'), str(drive), 'off'], capture_output=True, text=True).stdout.split()
        check(off == ['Plain/plain.exe'], 'switched off: as before')
print('check-external-scan-games: ' + ('FAILED' if failed else 'PASS')); sys.exit(bool(failed))
