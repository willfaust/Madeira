#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""hunt-odds: small repairs in the app.

size    a game page left open during a store update keeps the new files' size, 32/64-bit and graphics API
        (off: env.MADEIRA_HUNT_ODDS = 0)
insert  the Insert key reaches a game on the Wine Linux engine (repair, no switch)
appid   Deadlock's list is under Deadlock's Steam App ID, 1422450 (repair, no switch)
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not SWIFTC:
    print('SKIP: no Swift compiler'); sys.exit(0)


def cut(name, start, end):
    text = (app / name).read_text(encoding='utf-8')
    i = text.index(start)
    return text[i:text.index(end, i) + len(end)]


take = cut('Library.swift', '    private func takeStoreUpdate(', '\n    }\n').replace('private func', 'func')
keys = cut('ObeliskLinux.swift', '    private static func macKey(', '\n    }\n').replace('private static', 'static')
keymap = cut('ObeliskLinuxDisplay.swift', 'enum ObeliskKeyMap', '\n}\n')
title = re.search(r'SteamTitle\(appIDs: \[(\d+)\], folders: \["deadlock"\]', (app / 'GameRecommendations.swift').read_text(encoding='utf-8')).group(1)
swift = '''import Foundation
enum Hunt2LinuxKeys { static let on = true }   // (hunt2-linux-keys)
enum MadeiraConfig { static func flag(_ name: String, fallback: Bool = true) -> Bool { ProcessInfo.processInfo.environment[name].map { $0 != "0" } ?? fallback } }
enum GamePageCurrent { static let on = true }
struct Entry { var id = 1, relativePath = "old.exe", arguments = "", bits = 32; var workingDirectory: String?, launchMode: String?, startServices: Bool?
    var folderBytes: Int64? = 100, graphicsAPI: String? = "Direct3D 9" }
final class Model { var entries: [Entry] = [] }
final class Page { var entry = Entry(); let model = Model(); func reloadBCD() {}
''' + take + '''}
enum Keys {
''' + keys + '''}
''' + keymap + '''
let page = Page()
page.model.entries = [Entry(relativePath: "new.exe", bits: 64, folderBytes: 900, graphicsAPI: "Direct3D 12")]
page.takeStoreUpdate(from: "old.exe", to: "new.exe")
print("size", page.entry.relativePath, page.entry.bits, page.entry.folderBytes ?? 0, page.entry.graphicsAPI ?? "")
print("insert", Keys.macKey(0x2d) == ObeliskKeyMap.key(forHIDUsage: 0x49) && Keys.macKey(0x2d) != nil)
'''
failures = 0


def check(ok, name):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + name)
    failures += not ok


with tempfile.TemporaryDirectory() as tmp:
    main, exe = Path(tmp, 'main.swift'), Path(tmp, 'check')
    main.write_text(swift, encoding='utf-8')
    built = subprocess.run([SWIFTC, '-swift-version', '5', '-suppress-warnings', '-o', str(exe), str(main)], capture_output=True, text=True)
    if built.returncode:
        print(built.stderr); print('FAIL: the production code compiles with the stand-ins'); sys.exit(1)
    run = lambda env: subprocess.run([str(exe)], capture_output=True, text=True, timeout=30, env=env).stdout.splitlines()
    on, off = run({}), run({'MADEIRA_HUNT_ODDS': '0'})
    check(on[0] == 'size new.exe 64 900 Direct3D 12', 'size: an open game page takes the update\'s size, bits and API: ' + on[0])
    check(off[0] == 'size new.exe 32 100 Direct3D 9', 'size: the off line keeps the old behaviour')
    check(on[1] == 'insert true', 'insert: the Insert key has the code the keyboard path uses')
check(title == '1422450', 'appid: Deadlock\'s list is under 1422450 (it is ' + title + ')')
print('ALL PASS' if not failures else f'{failures} FAILURE(S)')
sys.exit(1 if failures else 0)
