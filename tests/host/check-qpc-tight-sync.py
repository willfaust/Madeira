#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_QPC_TIGHT_SYNC: an interrupted clock comparison does not move the clock for good."""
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

s = read('wine/dlls/ntdll/time.c')
s = s[s.index('static ULONGLONG qpc_relief_step('):]   # the ARM64 one, not Wine's plain one
f = func(s[:s.index('#else') if '#else' in s else None], 'BOOL WINAPI DECLSPEC_HOTPATCH RtlQueryPerformanceCounter( LARGE_INTEGER *counter )')
f = f[:f.index('    counter->QuadPart = (LONGLONG)qpc_to_ticks( c ) + qpc_offset;')] + '    counter->QuadPart = (LONGLONG)qpc_to_ticks( c ) + qpc_offset;\n    return 1;\nslow: abort();\n}\n'
f = re.sub(r'__asm__[^\n]*cntfrq_el0[^\n]*', 'f = 24000000;', f)
code = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
typedef int LONG, BOOL; typedef unsigned DWORD; typedef unsigned long long ULONGLONG; typedef long long LONGLONG; typedef wchar_t WCHAR;
typedef union { LONGLONG QuadPart; } LARGE_INTEGER;
#define WINAPI
#define DECLSPEC_HOTPATCH
#define TICKSPERSEC 10000000
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
#define RTL_CONSTANT_STRING(s) { sizeof(s) - sizeof(WCHAR), sizeof(s), s }
static int RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{
    char b[64]; const char *x; wcstombs( b, n->Buffer, 64 ); if (!(x = getenv( b ))) return 1;
    v->Buffer[0] = x[0]; v->Length = strlen( x ) * sizeof(WCHAR); return 0;
}
static int qpc_disabled; static ULONGLONG qpc_freq, qpc_last_sync, now = 1000000000, stall; static LONGLONG qpc_offset;
static ULONGLONG qpc_read_cntvct(void) { return now += 2; }
static ULONGLONG qpc_to_ticks( ULONGLONG c ) { return c * 10 / 24; }
/* the system clock runs with the counter; "stall" = the thread loses its core just before the call */
static int NtQueryPerformanceCounter( LARGE_INTEGER *c, void *f ) { now += stall; stall = 0; c->QuadPart = qpc_to_ticks( now ) + 5000; return 0; }
""" + (func(s, 'static BOOL qpc_tight_sync(void)') if 'qpc_tight_sync' in s else '') + f + r"""
static LONGLONG error_us(void) { LARGE_INTEGER c; RtlQueryPerformanceCounter( &c ); return (c.QuadPart - (LONGLONG)qpc_to_ticks( now ) - 5000) / 10; }
int main(void)
{
    LONGLONG a, b, d;
    a = error_us(); now += 24000000 * 2; stall = 240000; b = error_us(); now += 24000000 * 2; d = error_us();
    printf( "%lld %lld %lld\n", a, b, d ); return 0;
}
"""
run(code, ((None, '', '0 0 0', 'unset: a comparison interrupted for 10 ms changes nothing'),
           ('0', '', '0 4999 4999', '0: the clock is 5 ms ahead from then on, as before')), 'MADEIRA_QPC_TIGHT_SYNC')
sys.exit(bool(bad))
