#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_CLASS_OWN_PROCESS: GetClassInfo finds the caller's own window class.

Runs find_class, cut out of build/win32u-unix/class_ios.c, over a shared list in which a launcher and
a game both registered SysListView32 from the same module.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'build/win32u-unix/class_ios.c').read_text().replace('\r\n', '\n')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
prog = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uintptr_t UINT_PTR, ULONG_PTR; typedef void *HINSTANCE; typedef unsigned DWORD;
typedef struct { const char *s; } UNICODE_STRING;
typedef struct cls { struct cls *next; DWORD pid; const char *name; UINT_PTR inst; int proc; } CLASS;
static CLASS *class_list_head; static DWORD cur;
#define LIST_FOR_EACH_ENTRY(c, l, t, e) for (c = class_list_head; c; c = c->next)
#define GetCurrentProcessId() cur
#define user_lock() (void)0
#define user_unlock() (void)0
#define get_class_instance(c) ((c)->inst)
#define class_name_matches(c, n) (!strcmp( (c)->name, (n)->s ))
#define is_local_class(c) 1
#define TRACE(...) (void)0
static int ios_builtin_per_process_enabled(void) { return !getenv( "NO_BUILTIN" ); }
''' + function('static int ios_class_own_process(void)') + function('static CLASS *find_class( HINSTANCE module, UNICODE_STRING *name )\n{') + r'''
int main( int argc, char **argv )
{
    CLASS game = { NULL, 2, "SysListView32", 0x70000000, 200 }, launcher = { &game, 1, "SysListView32", 0x70000000, 100 };
    UNICODE_STRING n = { "SysListView32" }; CLASS *c;
    class_list_head = &launcher; cur = atoi( argv[1] );
    c = find_class( (HINSTANCE)0x70000000, &n );
    printf( "%d", c ? c->proc : 0 );
    return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for env, pid, want, what in (({}, '2', '200', 'on: the game gets its own window procedure'), ({}, '1', '100', 'on: the launcher gets its own'),
                                 ({}, '3', '0', 'on: a program that registered none finds none'),
                                 ({'MADEIRA_CLASS_OWN_PROCESS': '0'}, '2', '100', "off: the game gets the launcher's, as before"),
                                 ({'NO_BUILTIN': '1'}, '2', '100', 'MADEIRA_BUILTIN_CLASS_PER_PROCESS=0: the shared search stays')):
        got = subprocess.run([f'{t}/t', pid], env={**os.environ, **env}, capture_output=True, text=True).stdout
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL ({got}): ') + what)
reg = src[src.index('class->icon_internal = icon_internal;'):][:200]
ok = 'class->pid           = GetCurrentProcessId();' in reg; bad += not ok
print(('PASS: ' if ok else 'FAIL: ') + 'a class records the program that registered it')
sys.exit(bool(bad))
