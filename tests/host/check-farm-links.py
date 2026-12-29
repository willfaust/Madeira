#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The DLL farm links WineProcessBridge.m makes at every start keep a link that is already right
(farm-links-keep, from domainus's Madeira fork).

Compiles the shipped madeira_farm_link_is and tries it on a right link, a link to another bundle, a
link whose text is a prefix or an extension of the wanted one, a dangling right link, a real file, a
folder and nothing. Then checks that the three farm passes go through madeira_farm_link and that
the switch turns it off.
"""
from pathlib import Path
import os, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'app/Madeira/WineProcessBridge.m').read_text()
bad = 0


def check(ok, what):
    global bad
    print(('ok   ' if ok else 'FAIL ') + what)
    bad += not ok


def cut(start):
    i = src.index(start)
    return src[i:src.index('\n}\n', i) + 3]


is_right, link = cut('static int madeira_farm_link_is('), cut('static BOOL madeira_farm_link(')
check(src.count('madeira_farm_link(fm, ') == 3, 'system32, sysx64/sysaa64 and syswow64 use it')
check('madeira_cfg_off_word(getenv("MADEIRA_FARM_KEEP"))' in link, 'env.MADEIRA_FARM_KEEP = 0 makes every link again')
check(link.index('return YES') < link.index('removeItemAtPath') < link.index('createSymbolicLinkAtPath'),
      'anything that is not the right link is removed first')
check(src.index('static int madeira_cfg_off_word(') < src.index('static BOOL madeira_farm_link('), 'the helper it calls is above it')
with tempfile.TemporaryDirectory() as tmp:
    t = Path(tmp)
    (t / 'l.c').write_text('#include <limits.h>\n#include <string.h>\n#include <unistd.h>\n' + is_right +
                           '\nint main(int c, char **v) { return c == 3 && madeira_farm_link_is(v[1], v[2]) ? 10 : 20; }\n')
    subprocess.run([os.environ.get('CC', 'cc'), '-Wall', '-Wextra', '-Werror', '-o', str(t / 'l'), str(t / 'l.c')], check=True)
    want = str(t / 'new.app/i386-windows/a.dll')
    os.makedirs(t / 'new.app/i386-windows'); Path(want).write_text('x')
    made = {'right': want, 'old-bundle': str(t / 'old.app/i386-windows/a.dll'), 'shorter': want[:-1], 'longer': want + 'x'}
    for name, target in made.items():
        os.symlink(target, t / name)
    (t / 'file').write_text('x'); (t / 'folder').mkdir()
    for name in [*made, 'file', 'folder', 'absent']:
        got = subprocess.run([str(t / 'l'), str(t / name), want]).returncode
        check(got == (10 if name == 'right' else 20), f'{name}: ' + ('kept' if name == 'right' else 'made again'))
    os.remove(want)
    check(subprocess.run([str(t / 'l'), str(t / 'right'), want]).returncode == 10, 'only the text of the link counts')
print('FAILED' if bad else 'PASS')
sys.exit(bad != 0)
