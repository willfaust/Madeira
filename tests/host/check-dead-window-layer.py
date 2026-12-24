#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DEAD_WINDOW_LAYER: the picture of a window goes when its program ends.

Runs ios_drop_window_layer, cut out of build/wineserver/window_ios.c, with and without the app's
function, and checks that free_window_handle, which every destroyed window passes, calls it before
the handle can be used again.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'build/wineserver/window_ios.c').read_text().replace('\r\n', '\n')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
prog = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
typedef unsigned user_handle_t;
#ifdef APP
void winios_pDestroyWindow( void *h ) { printf( "%p", h ); }
#else
extern void winios_pDestroyWindow( void *h ) __attribute__((weak));
#endif
''' + function('static void ios_drop_window_layer( user_handle_t handle )') + 'int main(void) { ios_drop_window_layer( 0x1007e ); return 0; }\n'
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    def run(env, *f):
        subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', *f, '-o', f'{t}/t', f'{t}/t.c'], check=True)
        r = subprocess.run([f'{t}/t'], env={**os.environ, **env}, capture_output=True, text=True)
        return r.returncode, r.stdout
    ok(run({}, '-DAPP') == (0, '0x1007e'), "on: the app is told to drop the window's picture")
    ok(run({'MADEIRA_DEAD_WINDOW_LAYER': '0'}, '-DAPP') == (0, ''), 'off: it is not, as before')
    ok(run({}) == (0, ''), 'without the app part nothing is called')
f = function('void free_window_handle( struct window *win )\n{')
ok(f.index('ios_drop_window_layer( win->handle );') < f.index('free_user_handle( win->handle );'), 'called before the handle is free for a new window')
ok('winios_remove_layer(hwnd);' in (root / 'app/Madeira/Winios/Winios.m').read_text(), 'the app part removes the layer on its main queue')
sys.exit(bool(bad))
