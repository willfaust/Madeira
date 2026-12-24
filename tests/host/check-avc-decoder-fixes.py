#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Film decoder repairs: env.MADEIRA_WG_AVC_SIZE, env.MADEIRA_WG_AAC_TIME, env.MADEIRA_WG_AVC_REFUSE.

Runs functions of build/ntdll-unix/wg_transform_avc_ios.c, cut out of the source: the size of the avcC box, the
replacement of a picture parameter set with the same id, and when input is refused.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function (or block) that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def run(code, cases):
    """cases: (switch, value or None, argument, wanted output, what it shows)"""
    global bad
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', '-I', str(root / 'wine/include'), '-o', f'{t}/t', f'{t}/t.c'], check=True)
        for name, value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
            got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
            bad += got != want
            print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
PRE = r'''
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#define WINE_IOS 1
#define WINAPI
#define TRUE 1
#define FALSE 0
#define ARRAY_SIZE(x) (sizeof(x) / sizeof((x)[0]))
#define ERR(...) ((void)0)
#define WARN(...) ((void)0)
#define TRACE(...) ((void)0)
typedef int BOOL, LONG, NTSTATUS; typedef unsigned UINT, DWORD, ULONG, UINT32; typedef unsigned char BYTE; typedef unsigned short WORD, WCHAR;
typedef long long INT64, LONGLONG; typedef unsigned long long ULONGLONG, ULONG64; typedef uintptr_t UINT_PTR, ULONG_PTR, SIZE_T; typedef void *HANDLE, *HKEY, *HINSTANCE;
static DWORD GetEnvironmentVariableA( const char *n, char *v, DWORD s ) { const char *e = getenv( n ); if (!e) return 0; strncpy( v, e, s ); return strlen( e ); }
'''
s = read('build/ntdll-unix/wg_transform_avc_ios.c')
code = PRE + r"""
#define AVC_MAX_PPS 32
#define AVC_MAX_READY 64
#define min( a, b ) ((a) < (b) ? (a) : (b))
enum { AVC_KIND_VIDEO, AVC_KIND_AUDIO };
struct avc_transform { int kind; struct { UINT32 input_queue_length; } attrs; BYTE *sps; UINT32 sps_size; BYTE *pps[AVC_MAX_PPS]; UINT32 pps_size[AVC_MAX_PPS], pps_count, ready_count, pcm_len, pcm_pos; BOOL params_dirty, params_changed; void *fmt, *session; };
static size_t asked; static void *count_malloc( size_t n ) { asked = n; return malloc( n + 16 ); }
""" + func(s, 'static int avc_size_changes_on(void)') + func(s, 'static int avc_refuse_on(void)') + func(s, 'static UINT avc_pps_id(') + func(s, 'static void avc_note_pps(') + func(s, 'static BOOL avc_accepts_input(') \
  + func(s, 'static BYTE *avc_build_avcc(').replace('malloc(', 'count_malloc(') + r"""
int main( int c, char **v )
{
    static const BYTE sps[] = { 0x67, 66, 0, 30, 1, 2, 3 }, p0[] = { 0x68, 0xce, 0x3c, 0x80 }, p0b[] = { 0x68, 0xce, 0x38, 0x80 }, p1[] = { 0x68, 0x4b, 0x3c }, p7[] = { 0x68, 0x11, 0x3c };
    struct avc_transform t = {0}; UINT32 n = 0; int i, full;
    t.sps = malloc( sizeof(sps) ); memcpy( t.sps, sps, t.sps_size = sizeof(sps) ); t.attrs.input_queue_length = 15;
    avc_note_pps( &t, p0, 4 ); avc_note_pps( &t, p1, 3 ); avc_note_pps( &t, p0, 4 ); avc_note_pps( &t, p0b, 4 );
    avc_build_avcc( &t, &n );
    for (full = 0; full < 40; full++) { t.ready_count = full; if (!avc_accepts_input( &t )) break; }
    printf( "ids %u %u %u, sets %u, box %d, refused at %d\n", avc_pps_id( p0, 4 ), avc_pps_id( p1, 3 ), avc_pps_id( p7, 3 ), t.pps_count, n == asked, full );
    return 0;
}
"""
A, R = 'MADEIRA_WG_AVC_SIZE', 'MADEIRA_WG_AVC_REFUSE'
run(code, ((A, None, '', 'ids 0 1 7, sets 2, box 1, refused at 40', 'unset: a changed parameter set replaces the one with its id; the box is as large as what is written'),
           (A, '0', '', 'ids 0 1 7, sets 3, box 1, refused at 40', 'MADEIRA_WG_AVC_SIZE = 0: it is added, as before'),
           (R, '1', '', 'ids 0 1 7, sets 2, box 1, refused at 16', 'MADEIRA_WG_AVC_REFUSE = 1: refused once 16 pictures wait')))
sys.exit(bool(bad))
