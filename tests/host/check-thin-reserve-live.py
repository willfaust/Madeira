#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_THIN_RESERVE_LIVE: thin heads start by what is reserved now, not by a lifetime total.

Cuts the switch and the head of ios_thin_reserve (up to its slot search) out of
build/ntdll-unix/virtual_ios.c and runs it over a stand-in list of views: 1 GB blocks one at a time
never turn thin with the switch on and do after eight with it off; ten at once turn thin from the
ninth either way.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text().replace('\r\n', '\n')
a = src.index('static int ios_thin_live_on(void)')
sw = src[a:src.index('\n}\n', a) + 3]
a = src.index('static BOOL ios_thin_reserve( void **ret', a)
fn = src[a:src.index('    for (r = 0; r < ios_thin_n; r++) if (!ios_thin[r].live) break;', a)]
prog = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef int BOOL; typedef size_t SIZE_T; typedef uintptr_t ULONG_PTR; typedef unsigned ULONG; typedef int NTSTATUS; typedef int sigset_t_;
#define sigset_t sigset_t_
#define TRUE 1
#define FALSE 0
#define PAGE_READWRITE 4
#define VPROT_READ 1
#define VPROT_WRITE 2
#define VPROT_EXEC 4
#define IOS_THIN_MIN_SIZE 0x40000000ULL
#define IOS_THIN_MAX_SIZE 0x80000000ULL
struct file_view { size_t size; unsigned protect; int used; } views[64];
#define WINE_RB_FOR_EACH_ENTRY(v,t,s,e) for (v = views; v < views + 64; v++) if (v->used)
#define is_view_valloc(v) 1
#define server_enter_uninterrupted_section(m,s) (void)(s)
#define server_leave_uninterrupted_section(m,s) (void)(s)
#define ROUND_SIZE(a,s,m) (((SIZE_T)(s) + (m)) & ~(ULONG_PTR)(m))
static const ULONG_PTR granularity_mask = 0xffff;
static ULONG_PTR ios_thin_after = 8ULL << 30, ios_thin_seen;
static int ios_thin_config(void) { return 1; }
''' + sw + fn + r'''
    done = TRUE;   /* would be placed thin */
out:
    server_leave_uninterrupted_section( &virtual_mutex, &sigset );
    return done;
}
int main( int argc, char **argv )
{
    int keep = atoi( argv[1] ), i; void *p; SIZE_T s = 1ULL << 30; NTSTATUS st;
    for (i = 0; i < 12; i++)
    {
        if (ios_thin_reserve( &p, &s, PAGE_READWRITE, &st )) { printf( "%d", i + 1 ); return 0; }
        views[i].size = s; views[i].protect = 3; views[i].used = 1;
        if (!keep) views[i].used = 0;
    }
    printf( "never" );
    return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for env, keep, want, what in (('1', '0', 'never', 'on: one 1 GB block at a time never turns thin'),
                                  ('1', '1', '9', 'on: the ninth block held at once is thin'),
                                  ('0', '0', '9', 'off: the old lifetime count, thin from the ninth'),
                                  ('0', '1', '9', 'off: the ninth block held at once is thin')):
        got = subprocess.run([f'{t}/t', keep], env={**os.environ, 'MADEIRA_THIN_RESERVE_LIVE': env}, capture_output=True, text=True).stdout
        ok = got == want
        bad += not ok
        print(('PASS: ' if ok else f'FAIL (first thin: {got}): ') + what)
sys.exit(bool(bad))
