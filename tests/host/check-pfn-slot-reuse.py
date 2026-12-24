#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""The window procedure table gets the slot of an ended program back (on with env.MADEIRA_SLOT_REUSE).

Runs ios_client_procs_release and NtUserInitializeClientPfnArrays of build/win32u-unix/class_ios.c, cut out of the source.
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
s, srv = read('build/win32u-unix/class_ios.c'), read('build/ntdll-unix/server_ios.c')
code = PRE + r"""
#define NTUSER_NB_PROCS 2
#define STATUS_SUCCESS 0
typedef void *WINDOWPROC, *ntuser_client_func_ptr[1]; static struct { void *Peb; } teb;
#define NtCurrentTeb() (&teb)
#define dprintf( ... ) ((void)0)
static pthread_mutex_t winproc_lock = PTHREAD_MUTEX_INITIALIZER; static struct { void *procA, *procW; } winproc_array[2]; static HINSTANCE user32_module;
static void init_user(void) {} static void win32u_gdi_check_publish(void) {}
""" + between(s, 'struct ios_client_procs\n{', '#define IOS_MAX').replace('WINDOWPROC procs', 'struct { void *procA, *procW; } procs') + between(s, '#define IOS_MAX_CLIENT_PROCS', '\n') \
  + '\nstatic struct ios_client_procs ios_client_procs_reg[IOS_MAX_CLIENT_PROCS]; static int ios_client_procs_count;\n' + func(s, 'void ios_client_procs_release(') + func(s, 'NTSTATUS WINAPI NtUserInitializeClientPfnArrays(') + r"""
int main( int c, char **v )
{
    ntuser_client_func_ptr f[2] = {{0}}; long i; int n = 0;
    for (i = 1; i <= 200; i++) { teb.Peb = (void *)(i * 16); NtUserInitializeClientPfnArrays( f, f, f, (void *)i ); if (i > 1 && atoi( v[1] )) ios_client_procs_release( teb.Peb ); }
    for (i = 0; i < IOS_MAX_CLIENT_PROCS; i++) n += ios_client_procs_reg[i].peb == (void *)16;
    printf( "%d %d\n", ios_client_procs_count, n ); return 0;
}
"""
run(code, (('X', None, '1', '2 1', '200 programs one after another use two slots, the first keeps its own'), ('X', None, '0', '64 1', 'without the release the table fills up')))
f = func(srv, 'static void ios_exit_release_slots(')
ok = f.index('ios_slot_reuse_on()') < f.index('ios_client_procs_release( peb )')
bad += not ok; print(('PASS: ' if ok else 'FAIL: ') + 'called when a program ends, only with env.MADEIRA_SLOT_REUSE on')
sys.exit(bool(bad))
