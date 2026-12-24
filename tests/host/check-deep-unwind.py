#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DEEP_UNWIND: the search for an exception handler goes as deep as the stack."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, (head, s.count(head))
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
def run(code, cases, name=None, defs=()):
    """cases: (value of the switch or None, argument, wanted output, what it shows)"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        if subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', *defs, '-o', f'{t}/t', f'{t}/t.c', '-lm']).returncode:
            return ok(False, 'the code cut from the source compiles')
        for value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            try:
                r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
                got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode} {r.stdout.strip()}'
            except subprocess.TimeoutExpired: got = 'no end in 60 s'
            ok(got == want, what if got == want else f'{what} (got {got})')

s = read('wine/dlls/ntdll/signal_arm64ec.c')
begin, seh = func(s, 'static void ec_stack_window_begin( ULONG_PTR rsp )'), s
budget = re.search(r'    ec_win\.budget = [^\n]*;\n    if \(ec_win\.budget < 256\)[^\n]*\n', begin).group(0)
limit = re.search(r'\+\+walk_steps > (.*)\)\n', s).group(1)
code = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
typedef int LONG, BOOL; typedef unsigned ULONG; typedef uintptr_t ULONG_PTR; typedef wchar_t WCHAR;
#define TRUE 1
#define FALSE 0
#define min(a, b) ((a) < (b) ? (a) : (b))
#define max(a, b) ((a) > (b) ? (a) : (b))
#define ERR(...) ((void)0)
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
static void RtlInitUnicodeString( UNICODE_STRING *s, const WCHAR *w ) { s->Buffer = (WCHAR *)w; }
static int RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{
    char b[64]; const char *x; wcstombs( b, n->Buffer, 64 ); if (!(x = getenv( b ))) return 1;
    v->Buffer[0] = x[0]; v->Length = strlen( x ) * sizeof(WCHAR); return 0;
}
static struct { ULONG_PTR lo, hi, emu_lo, emu_hi, last_frame, last_pc; ULONG budget, steps, repeats; BOOL on_emu; } ec_win;
""" + (func(s, 'static ULONG ec_max_frames( ULONG_PTR stack_size )') if 'ec_max_frames(' in s else '') + \
 func(s, 'static const char *ec_stack_window_step( ULONG_PTR frame, ULONG_PTR pc )') + r"""
/* a recursion that filled the stack with frames of one size; the handler is in the last (outermost) one */
static const char *walk( ULONG_PTR hi, unsigned frame_size, int same )
{
    ULONG_PTR base = 0x10000000, frame; unsigned walk_steps = 0;
    memset( &ec_win, 0, sizeof(ec_win) ); hi += base; ec_win.lo = base; ec_win.hi = hi;
""" + budget + r"""
    for (frame = base + 0x4000; frame + frame_size < hi; frame += same ? 0 : frame_size)
    {
        if (++walk_steps > """ + limit + r""") return "ended";
        if (ec_stack_window_step( frame, 0x1000 )) return "ended";
    }
    return "found";
}
int main(void)
{
    printf( "%s %s %s %s\n", walk( 0x100000, 48, 0 ), walk( 0x800000, 48, 0 ), walk( 0x800000, 160, 0 ), walk( 0x800000, 48, 1 ) ); return 0;
}
"""
run(code, ((None, '', 'found found found ended', 'unset: the handler above a full 8 MB stack of small frames is found; a walk that makes no progress still ends'),
           ('0', '', 'found ended found ended', '0: the search ends after 65536 frames, as before')), 'MADEIRA_DEEP_UNWIND')
sys.exit(bool(bad))
