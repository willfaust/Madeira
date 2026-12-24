#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""xaudio2-keep-all (app/Madeira/WineProcessBridge.m, madeira_overlay_xaudio2): which leftover links are taken away when
Microsoft's XAudio2 is not installed. The test line is read out of the source and evaluated on the links a session has."""
from pathlib import Path
import re, sys
src = (Path(__file__).resolve().parents[2] / 'app/Madeira/WineProcessBridge.m').read_text(encoding='utf-8')
m = re.findall(r'BOOL ours = keep && keep\[0\] == \'(.)\' \? \[old containsString:@"([^"]+)"\] : \[old containsString:@"([^"]+)"\];', src)
assert len(m) == 1, 'the test line changed'
ch, yes, no = m[0]
def ours(keep, link): return (yes if keep[:1] == ch and keep else no) in link
wine = '/private/var/containers/Bundle/Application/X/Madeira.app/i386-windows/xaudio2_7.dll'
fx = wine.replace('xaudio2_7', 'xapofx1_5')
ms = ['/var/mobile/Containers/Data/Application/X/Documents/xaudio2-32/xaudio2_7.dll', '/var/mobile/Containers/Data/Application/X/Documents/xaudio2/xapofx1_5.dll']
bad = 0
for keep in ('', '1'):
    for what, ok in ((f"[{keep or 'unset'}] Wine's own XAudio2 stays", not ours(keep, wine) and not ours(keep, fx)),
                     (f"[{keep or 'unset'}] links into Documents/xaudio2* go", all(ours(keep, x) for x in ms))):
        print(('PASS ' if ok else 'FAIL ') + what); bad += not ok
ok = ours('0', wine) and all(ours('0', x) for x in ms)
print(('PASS ' if ok else 'FAIL ') + '[0] both go, as before'); bad += not ok
sys.exit(bool(bad))
