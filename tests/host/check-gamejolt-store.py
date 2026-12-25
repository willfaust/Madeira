#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Source checks for the Game Jolt store (docs/GAMEJOLT.md). Never contacts Game Jolt.
Not a Swift compile: that runs on the laptop or build thread."""
from pathlib import Path
import sys
from targets import main_project

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0

def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += 0 if ok else 1

api = (app / 'SwiftGameJolt/GameJoltAPI.swift').read_text()
lib = (app / 'GameJoltLibrary.swift').read_text()
proj = main_project((root / 'app/Madeira.xcodeproj/project.pbxproj').read_text())
for name, text in (('GameJoltAPI', api), ('GameJoltLibrary', lib)):
    require(text.startswith('// SPDX-License-Identifier: GPL-3.0-or-later'), name + ': licence header')
    require(proj.count(name + '.swift') >= 4, name + ': in the Xcode project (file, group, sources)')
require('SteamSignIn.flag("MADEIRA_GAMEJOLT", default: true)' in lib, 'on by default, off with env.MADEIRA_GAMEJOLT = 0')
require('key: "env.MADEIRA_GAMEJOLT"' in (app / 'ConfigCatalog.generated.swift').read_text()
        or '"env.MADEIRA_GAMEJOLT"' in (root / 'build/tools/gen-config-catalog.py').read_text(), 'settings catalog entry')
pages = (app / 'SettingsPages.swift').read_text()
require('case .gamejolt: return GameJoltLibrary.enabled' in pages and 'case .gamejolt: GameJoltSettingsSection()' in pages,
        'Settings > Game Jolt page gated by the switch')
require('timeIntervalSince(lastRequest)' in api and '600' in api, 'request spacing and cache')
require('User-Agent' in api and 'github.com/camhoc/Madeira' in api, 'User-Agent names Madeira')
require('Keychain' not in api and 'password' not in api.lower(), 'no credentials')
ids = [l.split()[0] for l in proj.splitlines() if 'GameJolt' in l and 'isa = PBX' in l]
require(len(ids) == 4 and all(proj.count(i + ' ') >= 1 for i in ids), 'Xcode ids present')
sys.exit(1 if failures else 0)
