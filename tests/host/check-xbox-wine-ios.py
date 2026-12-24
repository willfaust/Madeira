#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(xbox-wine-ios) An Xbox game never takes the Wine Linux route, which starts before the game is unlocked.

runsOnWineLinux, effectiveEngine and the first lines of wineLinuxBlocked are cut out of the source; the order of the two
routes in ContentView is read as text."""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
library, linux, view = ((app / n).read_text(encoding='utf-8') for n in ('Library.swift', 'ObeliskLinux.swift', 'ContentView.swift'))
line = lambda head: next((l for l in library.splitlines() if l.strip().startswith(head)), '')
blocked = linux[linux.index('@MainActor var wineLinuxBlocked: String? {'):]
blocked = blocked[blocked.index('{') + 1:blocked.index('if let appID')]
main = """import Foundation
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { ProcessInfo.processInfo.environment[n] != "0" } }
enum ObeliskLinuxSession { static let bundledInThisBuild = true }
func L(_ s: String) -> String { s }
struct E {
    var xboxProductID: String?; var engine: String?; let defaultsToWineLinux = false
""" + '\n'.join(line(h) for h in ('var runsOnWineLinux', 'var xboxNeedsWineIOS', 'var effectiveEngine')) + """
    var why: String? { """ + blocked + """ return nil }
}
let on = ProcessInfo.processInfo.environment["MADEIRA_XBOX_WINE_IOS"] != "0"
func say(_ ok: Bool, _ s: String) { print((ok ? "PASS: " : "FAIL: ") + s) }
say(E(xboxProductID: "x", engine: "linux").runsOnWineLinux == !on, on ? "an Xbox game set to Wine Linux starts on Wine iOS" : "switch at 0: as before")
say((E(xboxProductID: "x", engine: nil).why != nil) == on, on ? "its Engine row says why" : "switch at 0: no note")
say(E(xboxProductID: nil, engine: "linux").runsOnWineLinux && E(xboxProductID: nil, engine: "linux").why == nil, "other games keep Wine Linux")
"""
out = ''
with tempfile.TemporaryDirectory(prefix='xbox-wine-ios-') as folder:
    file, program = Path(folder) / 'main.swift', Path(folder) / 'run'
    file.write_text(main, encoding='utf-8')
    subprocess.run([shutil.which('swiftc') or 'swiftc', '-suppress-warnings', str(file), '-o', str(program)], check=True)
    for env in ({}, {'MADEIRA_XBOX_WINE_IOS': '0'}):
        out += subprocess.run([str(program)], check=True, capture_output=True, text=True, env=env).stdout
route = view[view.index('private func launchLibraryEntry('):]
first = route.index('startWineLinuxEntry(') < route.index('entry.xboxProductID, !xboxReady')
out += ('PASS: ' if first else 'FAIL: ') + 'the Wine Linux route still starts before the unlock (why this rule is needed)\n'
print(out, end='')
sys.exit('FAIL' in out)
