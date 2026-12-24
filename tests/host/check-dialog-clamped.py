#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DIALOG_CLAMPED: a start window placed at the limit of a window position comes to the centre.

Runs ios_dialog_onscreen_target and its switch, cut out of build/win32u-unix/driver_ios.c, with the rectangles of
real logs, and checks that win32u logs the numbers a program asked for before it clamps them.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'build/win32u-unix/driver_ios.c').read_text().replace('\r\n', '\n')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
prog = '#include <stdio.h>\n#include <stdlib.h>\n' + function('static int ios_dialog_clamped_enabled(void)') + \
    function('static int ios_dialog_onscreen_target(') + r'''
int main( int c, char **v )
{
    int x = -1, y = -1, r = ios_dialog_onscreen_target( atoi(v[1]), atoi(v[2]), atoi(v[3]), atoi(v[4]), 0, 0, 1152, 800, &x, &y );
    printf( "%d %d %d", r, x, y );
    return 0;
}
'''
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-Wall', '-Werror', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    def run(rect, **env):
        return subprocess.run([f'{t}/t', *map(str, rect)], env={**os.environ, **env}, capture_output=True, text=True).stdout
    unity = (32767, 32767, 33237, 33205)
    no = '0 -1 -1'
    ok(run(unity) == '1 341 181', "Unity's start window at {32767,32767} goes to the centre")
    ok(run(unity, MADEIRA_DIALOG_CLAMPED='0') == no, 'off: it stays where it is, as before')
    ok(run((-32768, 32767, -32298, 33205)) == '1 341 181', 'the other end of the range counts too')
    ok(run((-32000, -32000, -31530, -31562)) == no, 'a minimised window (-32000) is left alone')
    ok(run((-10000, -10000, -9530, -9562)) == no, 'a window parked off the screen is left alone')
    ok(run((32767, 100, 33237, 538)) == no, 'only one axis at the limit is left alone')
    ok(run((341, 181, 811, 619)) == no, 'a window on the screen is left alone')
    ok(run((32767, 32767, 33943, 33559)) == no, 'a window as large as the screen (a game window) is left alone')
    ok(run((-127, -43, 128, 43)) == '1 448 357', 'partly off the screen: centred, as before')
w = (root / 'wine/dlls/win32u/window.c').read_text().replace('\r\n', '\n')
ok(0 < w.index('[pos-clamp]') < w.index('if (winpos->x < -32768) winpos->x = -32768;', w.index('[pos-clamp]')),
   'the asked numbers are logged before the clamp')
sys.exit(bool(bad))
