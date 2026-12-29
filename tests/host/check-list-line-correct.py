#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(list-line-correct) A wrong line an earlier version of a recommended list wrote is put right in a player's config.

SpaceEngine 0.3.23 (iPad15,7): "[recommended-merge] SpaceEngine: spaceengine#3 nothing missing" while the config still had
version 2's seed line, so "[game-cfg-seed] app=314650 not written: none of config/main-user.cfg, config/main-def.cfg exists".

Source checks run everywhere. The Swift fixture compiles the pure functions of the real RecommendedMerge.swift.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


lists = (app / 'GameRecommendations.swift').read_text(encoding='utf-8')
merge = (app / 'RecommendedMerge.swift').read_text(encoding='utf-8')
space = lists[lists.index('static let spaceEngine = GameRecommendation('):]
space = space[:space.index('\n\n')]
wrong = re.findall(r'"([^"\n]+)"', space[space.index('wrongLines: ['):]) if 'wrongLines: [' in space else []
config = space[space.index('config: """') + 11:]
config = '\n'.join(line.strip() for line in config[:config.index('"""')].strip().splitlines())
check(len(wrong) == 1 and wrong[0] not in config.splitlines() and 'version: 4' in space,
      "SpaceEngine names version 2's seed line as wrong, does not use it itself, and has a new version so the merge runs again")
body = merge[merge.index('    static func merge('):]
check(0 < body.find('correcting(rec.wrongLines') < body.find('let existing = file.text'),
      'the merge corrects the file before it looks for missing lines')

compiler = shutil.which('swiftc')
if 'static func correcting(' not in merge:
    check(False, 'RecommendedMerge has correcting()')
elif not compiler:
    print('SKIP: Swift compiler unavailable')
else:
    start = merge.index('    static func key(of line')
    pure = merge[start:merge.index('    // MARK: - What Madeira remembers')]
    pure = pure[:pure.index('    /// (drg-tight-memory)')] + pure[pure.index('    /// (list-line-correct)'):]
    main = '''import Foundation
enum RecommendedMerge { static let marker = "# Added by Madeira: recommended settings"
%s
}
let list = #"""
%s
"""#
let wrong = [#"%s"#]
func run(_ text: String) -> String { let r = RecommendedMerge.correcting(wrong, recommended: list, in: text); return "\\(r.lines.count)|" + r.text.replacingOccurrences(of: "\\n", with: "~N~") }
let seed = list.split(separator: "\\n").map(String.init).first { $0.hasPrefix("env.MADEIRA_GAME_CFG_SEED") }!
let player = "# mine\\nenv.X = 5\\n" + wrong[0] + "\\nswap-mb = 1\\n"
print(run(player) == "1|" + ("# mine\\nenv.X = 5\\n" + seed + "\\nswap-mb = 1\\n").replacingOccurrences(of: "\\n", with: "~N~"))
print(run(player.replacingOccurrences(of: "SEED = ", with: "SEED=")).hasPrefix("1|"))
print(run(player.replacingOccurrences(of: "1024", with: "512")).hasPrefix("0|"))
print(run("#" + wrong[0]).hasPrefix("0|"))
print(run(list).hasPrefix("0|") && RecommendedMerge.correcting([], recommended: list, in: player).text == player)
print(RecommendedMerge.missing(existing: player, ownLines: nil, recommended: seed, declined: []).isEmpty)
''' % (pure, config, wrong[0] if wrong else 'none')
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / 'main.swift').write_text(main)
        built = subprocess.run([compiler, '-swift-version', '5', f'{d}/main.swift', '-o', f'{d}/t'], capture_output=True, text=True)
        if built.returncode:
            print(built.stderr[:3000])
        out = subprocess.run([f'{d}/t'], capture_output=True, text=True).stdout.split() if not built.returncode else []
    for i, label in enumerate(["the wrong line is replaced in place and the player's other lines stay as they are",
                               'a different spacing around = is still our line',
                               "a changed value is the player's own and stays", 'a commented-out line stays',
                               'the new list and an empty table change nothing',
                               'without the correction the merge finds nothing missing (the bug)']):
        check(i < len(out) and out[i] == 'true', label)
print('FAIL' if failures else 'PASS')
sys.exit(1 if failures else 0)
