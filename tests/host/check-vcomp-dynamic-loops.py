#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_VCOMP_DYNAMIC: OpenMP loops with a 64-bit counter work, and "dynamic" loops are shared evenly."""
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

s = read('wine/dlls/vcomp/main.c')
specs = [read(f'wine/dlls/vcomp{n}/vcomp{n}.spec') for n in ('', 90, 100, 110, 120, 140)]
ok(all(re.search(r'^@ cdecl _vcomp_for_dynamic_init_i8\(long int64 int64 int64 int64\)', t, re.M) and re.search(r'^@ cdecl _vcomp_for_dynamic_next_i8\(ptr ptr\)', t, re.M) for t in specs), 'every vcomp DLL exports the 64-bit loop functions')
wide = '_vcomp_for_dynamic_init_i8(' in s
code = r"""
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#define CDECL
#define TRACE(...) ((void)0)
#define FIXME(...) ((void)0)
#define TRUE 1
#define FALSE 0
#define min(a, b) ((a) < (b) ? (a) : (b))
#define wine_dbgstr_longlong(x) ""
typedef unsigned long long ULONG64; typedef long long LONG64; typedef unsigned DWORD; typedef int BOOL; typedef void *HANDLE, *HMODULE; typedef int CONDITION_VARIABLE, RTL_CRITICAL_SECTION, LONG;
struct list { struct list *a, *b; };
static int vcomp_section; static void EnterCriticalSection( void *c ) {} static void LeaveCriticalSection( void *c ) {}
static DWORD GetEnvironmentVariableA( const char *n, char *v, DWORD c ) { const char *e = getenv( n ); return e ? snprintf( v, c, "%s", e ) : 0; }
""" + between(s, '#define VCOMP_DYNAMIC_FLAGS_STATIC', 'struct vcomp_thread_data\n') + between(s, 'struct vcomp_thread_data\n', 'extern void CDECL _vcomp_fork_call_wrapper') + r"""
static struct vcomp_thread_data td[4], *cur; static struct vcomp_thread_data *vcomp_init_thread_data(void) { return cur; }
""" + between(s, '/* The 64-bit loops' if 'dynamic_as_chunked' in s else 'void CDECL _vcomp_for_dynamic_init(', 'int CDECL omp_in_parallel(void)') + r"""
int main(void)
{
    struct vcomp_team_data team = { 0 }; struct vcomp_task_data task = { 0 }; unsigned b, e, i, n, most; unsigned long long sum;
    team.num_threads = 4;
    for (i = 0; i < 4; i++) { td[i].team = &team; td[i].task = &task; td[i].thread_num = i; cur = td + i; _vcomp_for_dynamic_init( 0x62, 0, 999, 1, 10 ); }
    for (n = most = 0, sum = 0;; n++) { cur = td + n % 4; if (!_vcomp_for_dynamic_next( &b, &e )) break; if (e - b + 1 > most) most = e - b + 1; sum += e - b + 1; }
    printf( "%u pieces, largest %u, %llu steps", n, most, sum );
#ifdef WIDE
    {
        ULONG64 x, y, first = 0x100000000ull;
        for (i = 0; i < 4; i++) { cur = td + i; _vcomp_for_dynamic_init_i8( 0x42, first, first + 999, 1, 100 ); }
        for (n = 0, sum = 0;; n++) { cur = td + n % 4; if (!_vcomp_for_dynamic_next_i8( &x, &y )) break; if (x < first) sum = 1u << 30; sum += y - x + 1; }
        printf( "; 64-bit: %u pieces, %llu steps", n, sum );
    }
#endif
    printf( "\n" ); return 0;
}
"""
run(code, ((None, '', '100 pieces, largest 10, 1000 steps; 64-bit: 10 pieces, 1000 steps', 'unset: a dynamic loop comes in the pieces asked for, and a loop above 4 billion works'),
           ('0', '', '15 pieces, largest 250, 1000 steps; 64-bit: 10 pieces, 1000 steps', '0: a dynamic loop starts with a quarter for one thread, as before')), 'MADEIRA_VCOMP_DYNAMIC', ('-DWIDE',) if wide else ())
sys.exit(bool(bad))
