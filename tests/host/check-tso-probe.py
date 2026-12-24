#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""tso-probe: off unless env.MADEIRA_TSO_PROBE = 1, once per install, and nothing but the app start calls it."""
from pathlib import Path
import re, sys

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
ok = True


def check(what, cond):
    global ok
    print(('ok   ' if cond else 'FAIL ') + what)
    ok = ok and bool(cond)


c = (app / 'MadeiraTsoProbe.c').read_text()
swift = (app / 'MadeiraApp.swift').read_text()
proj = (root / 'app/Madeira.xcodeproj/project.pbxproj').read_text()
check('off by default', 'if MadeiraConfig.flag("MADEIRA_TSO_PROBE", fallback: false) {' in swift)
check('after the kill list, at app start, off the main thread',
      swift.index('KillList.apply()') < swift.index('"MADEIRA_TSO_PROBE"') < swift.index('madeira_tso_probe(docs')
      and 'Thread.detachNewThread' in swift[swift.index('"MADEIRA_TSO_PROBE"'):swift.index('madeira_tso_probe(docs')])
run = c[c.index('int madeira_tso_probe('):]
check('the once-per-install mark is on disk before the first step',
      0 < run.index('O_CREAT | O_EXCL') < run.index('fsync(m)') < run.index('// 1. device'))
check('the old SIGSYS handler is put back', c.count('sigaction(SIGSYS, &sa, &old)') == 1 and c.count('sigaction(SIGSYS, &old, NULL)') == 1)
check('both threads of the test turn it off again', c.count('if (lt.compat) lt.compat(0);') == 2)
ids = re.findall(r'(\w+) /\* MadeiraTsoProbe\.c(?: in Sources)? \*/ = \{', proj)
check('in the app target once', len(ids) == 2 and len(set(ids)) == 2 and proj.count(ids[0] + ' /*') == 2)
check('in the bridging header', '#include "MadeiraTsoProbe.h"' in (app / 'Madeira-Bridging-Header.h').read_text())
others = [p.name for p in app.iterdir() if p.suffix in ('.c', '.m', '.swift', '.h') and p.name not in
          ('MadeiraTsoProbe.c', 'MadeiraTsoProbe.h', 'MadeiraApp.swift') and b'madeira_tso_probe' in p.read_bytes()]
check('nothing else calls it' + (': ' + ', '.join(others) if others else ''), not others)
gen = (root / 'build/tools/gen-config-catalog.py').read_text()
check('the catalog has it, off', re.search(r"OVERLAY\['env.MADEIRA_TSO_PROBE'\] = .*'default': '0'", gen))
sys.exit(0 if ok else 1)
