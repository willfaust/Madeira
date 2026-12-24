#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_LAZY_PH_SPLIT: a lazy placeholder can be split at a multiple of 16 MB.

Runs ios_lazy_ph_cover and the call NtFreeVirtualMemory makes before a split, both cut out of
build/ntdll-unix/virtual_ios.c, over a stand-in map_view. The split needs a reserved byte after the
piece (free_pages_preserve_placeholder refuses a piece as big as its view), unless the piece ends at
the end of the placeholder.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text().replace('\r\n', '\n')
def function(head):
    a = src.index(head); return src[a:src.index('\n}\n', a) + 3]
step = re.search(r'#define IOS_LAZY_PH_STEP.*', src).group(0)
a = src.index('else if (type == (MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER) && size)')
call = src[src.index('{', a):src.index('#endif', a)].rsplit('}', 1)[0]
prog = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef int BOOL;
#define TRUE 1
#define FALSE 0
#define MEM_RESERVE 0
#define VPROT_PLACEHOLDER 1
#define VPROT_FREE_PLACEHOLDER 2
#define dprintf(...) 0
struct file_view { void *base; size_t size; unsigned protect; } one;
struct ios_lazy_ph { char *base, *end, *backed; };
static struct file_view *find_view( const void *a, size_t s ) { return &one; }
static int map_view( struct file_view **v, void *b, size_t s, int a, int p, int c, int d, int e ) { static struct file_view n; n.base = b; n.size = s; *v = &n; return 0; }
static void coalesce_placeholders( struct file_view *v, void *b, size_t s ) { v->size = s; }
''' + step + '\n' + function('static BOOL ios_lazy_ph_cover(') + r'''
int main( int argc, char **argv )
{
    size_t mb = 1 << 20, size = strtoul( argv[1], NULL, 0 ) * mb, whole = strtoul( argv[2], NULL, 0 ) * mb;
    struct ios_lazy_ph l, *ios_lazy = &l; char *base = (char *)0x7000000000;
    l.base = base; l.end = base + whole; l.backed = base + 16 * mb;
    one.base = base; one.size = 16 * mb; one.protect = 3;
''' + call + r'''
    return size < one.size || size == whole ? 0 : 1;   /* 1: "the piece is the whole view", refused */
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for env, n, w, want in (('1', 24, 64, 0), ('1', 32, 64, 0), ('1', 64, 128, 0), ('1', 256, 512, 0), ('1', 64, 64, 0),
                            ('0', 24, 64, 0), ('0', 32, 64, 1), ('0', 256, 512, 1)):
        got = subprocess.run([f'{t}/t', str(n), str(w)], env={**os.environ, 'MADEIRA_LAZY_PH_SPLIT': env}).returncode
        bad += got != want
        print(('PASS: ' if got == want else 'FAIL: ') + f'switch {env}: split {n} of {w} MB ' + ('refused, as before' if want else 'works'))
sys.exit(bool(bad))
