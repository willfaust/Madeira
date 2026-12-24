#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_VIDEO_WINDOW_CLIP: a video window partly off the screen keeps playing.

Runs clip_video_rects, cut out of wine/dlls/quartz/vmr7_presenter.c, with rectangles of a real log (888x528 window
on a 1152x800 screen), and checks that a window wholly on the screen still takes the old way.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'wine/dlls/quartz/vmr7_presenter.c').read_text().replace('\r\n', '\n')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
prog = r'''
#include <stdio.h>
#include <stdlib.h>
typedef int LONG; typedef int BOOL; typedef struct { LONG left, top, right, bottom; } RECT;
#define TRUE 1
#define FALSE 0
static int MulDiv( int a, int b, int c ) { long long p = (long long)a * b; return (int)((p >= 0 ? p + c / 2 : p - c / 2) / c); }
''' + function('static BOOL clip_video_rects(') + r'''
int main( int c, char **v )
{
    RECT d = { atoi(v[1]), atoi(v[2]), atoi(v[3]), atoi(v[4]) }, s = { 0, 0, 1776, 1056 };
    if (!clip_video_rects( &d, &s, 1152, 800 )) { printf( "nothing" ); return 0; }
    printf( "%d,%d,%d,%d <- %d,%d,%d,%d", d.left, d.top, d.right, d.bottom, s.left, s.top, s.right, s.bottom );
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
    run = lambda *r: subprocess.run([f'{t}/t', *map(str, r)], capture_output=True, text=True).stdout
    ok(run(41, 303, 929, 831) == '41,303,929,800 <- 0,0,1776,994', 'bottom off the screen: the rest is shown, not squeezed')
    ok(run(-100, -28, 788, 500) == '0,0,788,500 <- 200,56,1776,1056', 'top left off the screen')
    ok(run(-100, -100, 1300, 900) == '0,0,1152,800 <- 127,106,1588,950', 'larger than the screen on every side')
    ok(run(0, 900, 888, 1428) == 'nothing' and run(10, 10, 10, 10) == 'nothing', 'wholly off the screen or empty: no blit')
f = function('static HRESULT WINAPI image_presenter_PresentImage(')
ok('*src_rect = NULL' in f and 'rect.bottom > (LONG)screen_desc.dwHeight' in f, 'on the screen: the same blit as before')
ok("value[0] == '0'" in function('static BOOL video_window_clip_enabled('), 'MADEIRA_VIDEO_WINDOW_CLIP = 0 turns it off')
sys.exit(bool(bad))
