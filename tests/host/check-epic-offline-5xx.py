#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(epic-offline-5xx) An Epic game that is playable offline starts when Epic's servers are down. Never contacts Epic.

Builds the production EpicLibrary.swift with the stand-ins of check-epic-dlc.py and an
Epic that answers the sign-in code request with an error. MADEIRA_APP_SRC names another
app/Madeira to test. Needs swiftc (macOS or Linux) and python3.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = Path(os.environ.get('MADEIRA_APP_SRC') or root / 'app/Madeira')
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')

library = (app / 'EpicLibrary.swift').read_text()
for module in ('CryptoKit', 'UIKit'):
    library = library.replace(f'import {module}\n', '')
api = (app / 'SwiftEpic/EpicAPI.swift').read_text()
types = 'import Foundation\n' + api[api.index('enum EpicAPIError'):api.index('/// The Keychain item')]
formats = (app / 'SwiftEpic/EpicFormats.swift').read_text()
types += formats[formats.index('enum EpicFormatError'):formats.index('/// ', formats.index('enum EpicFormatError'))]
shared = (root / 'tests/host/check-epic-dlc.py').read_text()
stubs = shared[shared.index("stubs = r'''") + 12:]
stubs = stubs[:stubs.index("'''")]
for old, new in (('func exchangeCode() async throws -> String { "" }', 'var down: Error?; func answer(_ e: Error?) { down = e }\n    func exchangeCode() async throws -> String { if let down { throw down }; return "code7" }'),
                 ('attributes: ["FolderName": "Game"]', 'attributes: ["FolderName": "Game", "CanRunOffline": id == "item-online" ? "false" : "true"]')):
    assert stubs.count(old) == 1, old
    stubs = stubs.replace(old, new)

checks = r'''
import Foundation
nonisolated(unsafe) var failures = 0
func require(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failures += 1 } }
@main struct Checks {
    @MainActor static func main() async throws {
        let api = EpicAPI.shared, lib = EpicLibrary.shared
        for app in ["game", "online"] {
            await api.set(app, build: "1", files: ["game.exe": "x"], exe: "game.exe")
        }
        try await lib.signIn(code: "x")
        for app in ["game", "online"] {
            lib.install(app)
            for _ in 0..<500 where lib.hasActiveDownload { try? await Task.sleep(nanoseconds: 5_000_000) }
        }
        func start(_ app: String, _ error: Error?) async -> String? {
            await api.answer(error); return try? await lib.launchArguments(appName: app)
        }
        require(await start("game", nil)?.contains("-AUTH_PASSWORD=code7 ") == true, "with Epic there, the game gets its sign-in code")
        require(await start("game", URLError(.notConnectedToInternet))?.contains("-AUTH_PASSWORD= ") == true, "no connection: a game playable offline starts without a code")
        require(await start("game", EpicAPIError.http(503))?.contains("-AUTH_PASSWORD= ") == true, "Epic's servers down (503): it starts without a code too")
        require(await start("online", EpicAPIError.http(503)) == nil, "a game that is online only does not")
        require(await start("game", EpicAPIError.http(403)) == nil, "a refusal (403) is still an error")
        require(await start("game", EpicAPIError.signedOut) == nil && !lib.signedIn, "a lost sign-in still asks for a new one")
        exit(failures == 0 ? 0 : 1)
    }
}
'''

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    for name, text in (('library', library), ('types', types), ('stubs', stubs), ('checks', checks)):
        (tmp / f'{name}.swift').write_text(text)
    exe = tmp / 'checks'
    build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe)] + [str(p) for p in sorted(tmp.glob('*.swift'))], capture_output=True, text=True)
    if build.returncode:
        print('FAIL: production EpicLibrary.swift compiles on the host with stand-ins'); print(build.stderr[-5000:]); sys.exit(1)
    (tmp / 'drive').mkdir(); (tmp / 'home').mkdir()
    run = subprocess.run([str(exe), str(tmp / 'drive')], env=dict(os.environ, HOME=str(tmp / 'home'), XDG_DATA_HOME=str(tmp / 'home'), SWIFT_BACKTRACE='enable=no'), capture_output=True, text=True, timeout=100)
    sys.stdout.write(run.stdout)
    if run.returncode not in (0, 1): sys.stdout.write(run.stderr[-3000:])
    sys.exit(run.returncode)
