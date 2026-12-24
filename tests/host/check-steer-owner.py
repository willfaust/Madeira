#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_STEER_OWNER: a big reservation is only released for a program that has ended.

Runs ios_steer_reclaim_dead and ios_steer_forget, cut out of build/ntdll-unix/virtual_ios.c, over a
stand-in NtFreeVirtualMemory. Each case has one 256 MB range whose thread has ended.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text().replace('\r\n', '\n')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
a = src.index('static struct { uint64_t base; uint64_t size; unsigned tid;')
decl = src[a:src.index('\n', a)]
prog = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef size_t SIZE_T; typedef int NTSTATUS;
#define MEM_RELEASE 0x8000
#define NtCurrentProcess() ((void *)-1)
#define IOS_STEER_MAX 256
#define dprintf(...) 0
static int dead_peb, frees;
int ios_peb_is_dead( const void *peb ) { return dead_peb; }
static int ios_tid_is_dead( unsigned tid ) { return 1; }
static NTSTATUS NtFreeVirtualMemory( void *p, void **a, SIZE_T *s, unsigned t ) { frees++; return 0; }
static unsigned ios_steer_n;
''' + decl + '\n' + function('static int ios_steer_owner_on(void)') + function('static void ios_steer_forget(') \
    + function('static uint64_t ios_steer_reclaim_dead( void )') + r'''
int main( int argc, char **argv )
{
    static int peb;
    ios_steer[0].base = 0x7400000000; ios_steer[0].size = 256 << 20; ios_steer[0].tid = 0x100;
    ios_steer[0].peb = strstr( argv[1], "main" ) ? NULL : &peb; ios_steer_n = 1;
    dead_peb = !!strstr( argv[1], "ended" );
    if (strstr( argv[1], "freed" )) ios_steer_forget( (void *)0x7400000000 );
    ios_steer_reclaim_dead();
    return frees;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for env, case, want, what in (
            ('1', 'running', 0, 'on: the thread ended, the program runs: kept'),
            ('1', 'ended', 1, 'on: the program ended: released'),
            ('1', 'ended,freed', 0, 'on: already freed by the program: not released a second time'),
            ('1', 'main', 0, 'on: no owner known: kept'),
            ('0', 'running', 1, 'off: released under the running program, as before')):
        got = subprocess.run([f'{t}/t', case], env={**os.environ, 'MADEIRA_STEER_OWNER': env}).returncode
        bad += got != want
        print(('PASS: ' if got == want else 'FAIL: ') + what)
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
ok('ios_steer_forget( view->base );' in function('static void delete_view( struct file_view *view )'), 'delete_view forgets the range')
ok('ios_steer[ios_steer_n].peb = ios_jit_current_peb();' in src, 'the owner is recorded with the range')
sys.exit(bool(bad))
