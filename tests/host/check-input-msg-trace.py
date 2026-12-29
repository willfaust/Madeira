#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""input-msg-trace: build/win32u-unix/input_msg_trace.h names the right messages and stays small, and message_ios.c calls
it where a message is taken, dropped or sent. Log only. Run from anywhere."""
import os, pathlib, shutil, subprocess, sys, tempfile

root = pathlib.Path(__file__).resolve().parents[2]
source = (root / 'build/win32u-unix/message_ios.c').read_text(errors='surrogateescape')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


CODE = r'''
#include <stdio.h>
#include "input_msg_trace.h"
int main(void)
{
    unsigned int moves = 0, lines = 0, n = 0, i;
    for (i = 0; i < 1000; i++) n += imt_wanted( 0x200, &moves, &lines );
    printf( "%u ", n );                                                     /* 6 first, then 50, 100 ... 950 */
    printf( "%d %d ", imt_wanted( 0x201, &moves, &lines ), imt_wanted( 0x0f, &moves, &lines ) );
    for (i = 0; i < 1000; i++) imt_wanted( 0x202, &moves, &lines );
    printf( "%u %d %s\n", lines, imt_wanted( 0x7, &moves, &lines ), imt_name( 0x7 ) );
}
'''
with tempfile.TemporaryDirectory() as t:
    c, exe = pathlib.Path(t, 'a.c'), pathlib.Path(t, 'a')
    c.write_text(CODE)
    compiler = os.environ.get('CC') or shutil.which('clang') or shutil.which('gcc') or sys.exit('no C compiler')
    subprocess.run([compiler, '-Wall', '-Werror', '-I', str(root / 'build/win32u-unix'), str(c), '-o', str(exe)], check=True)
    out = subprocess.run([str(exe)], capture_output=True, text=True).stdout.strip()
check(out == '25 1 0 240 0 WM_SETFOCUS', f'moves are thinned, clicks are not, at most 240 lines ({out})')


def body(start):
    a = source.index(start)
    return source[a:source.index('\n}\n', a)]


for start, call in (('static LRESULT call_window_proc( HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam,\n', '"sent"'),
                    ('static BOOL process_hardware_message( MSG *msg,', '"dropped"'),
                    ('BOOL WINAPI NtUserPeekMessage( MSG *msg_out,', '"got"'), ('BOOL WINAPI NtUserGetMessage( MSG *msg,', '"got"')):
    check(f'ios_input_msg_trace( {call}' in body(start), f'{call} is logged in {start.split("(")[0].split()[-1]}')
check("e && e[0] == '1'" in body('static void ios_input_msg_trace('), 'off unless env.MADEIRA_INPUT_MSG_TRACE = 1')
check('msg <= WM_KEYLAST) wparam = lparam = 0;' in body('static void ios_input_msg_trace('), 'the log never says which key')
rows = (root / 'app/Madeira/TestDefaults.swift').read_text()
check('("MADEIRA_INPUT_MSG_TRACE", "1", "exe:Peeping%20Dorm%20Manager.exe")' in rows, 'on for one game only')
sys.exit(1 if failures else 0)
