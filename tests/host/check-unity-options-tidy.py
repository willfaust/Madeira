#!/usr/bin/env python3
"""unity-options-tidy (the maintainer, Dec 12 2026: "unity settings looks bad"): text checks on UnityPlayerPrefs.swift.
Off: env.MADEIRA_UNITY_OPTIONS_TIDY = 0 (the page as in build 201)."""
import sys
from pathlib import Path
root = Path(__file__).resolve().parents[2]
u = (root / 'app/Madeira/UnityPlayerPrefs.swift').read_text()
bad = 0
def check(ok, t):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + t); bad += not ok
check('static let tidy = MadeiraConfig.flag("MADEIRA_UNITY_OPTIONS_TIDY")' in u, 'env.MADEIRA_UNITY_OPTIONS_TIDY, default on')
check('if !values.isEmpty, Self.tidy {\n                tidySections\n            } else if !values.isEmpty {' in u, 'old section kept when the switch is off')
check('@ViewBuilder private func row(_ value: UnityPlayerPrefs.Value)' in u, 'old row kept')
r = u[u.index('@ViewBuilder private func tidyRow('):]; r = r[:r.index('@ViewBuilder private func row(')]
check('LabeledContent' not in r and 'HStack(alignment: .center' in r and '.frame(width: 96)' in r, 'one row style: name left, value right, same line')
check('.focused($focused, equals: value.id)' in r and 'edits[value.id]' in r, 'same editing and focus as before')
check('Button { info = value }' in r, 'info button kept')
a = u[u.index('static func isAdvanced('):]; a = a[:a.index('private static let moreNames')]
for w in ['hasSuffix(" default")', 'contains("refreshrate")', 'hasPrefix("unity.")']:
    check(w in a, 'Advanced holds: ' + w)
check('DisclosureGroup(isExpanded: $showAdvanced)' in u, 'Advanced is folded by default')
check('return base + " (game\'s default)"' in u and '"screenmanager native refreshrate numerator": "Refresh rate"' in u, 'plain names for the Default and refresh-rate values')
check('content.contentMargins(.bottom, 110, for: .scrollContent)' in u and '.modifier(UnityTidyBottomRoom())' in u, 'room above the tab bar')
catp = root / 'build/tools/gen-config-catalog.py'
if catp.exists(): check('"env.MADEIRA_UNITY_OPTIONS_TIDY": {' in catp.read_text(), 'catalog entry')
else: print('SKIP: build/tools/gen-config-catalog.py not in this tree')
print('FAILED' if bad else 'OK'); sys.exit(1 if bad else 0)
