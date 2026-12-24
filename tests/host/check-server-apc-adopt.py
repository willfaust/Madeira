#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_APC_ADOPT: a thread that waits runs the system APC another thread of its program cannot take.

Runs the helpers of wine/server/thread.c, cut out of the source, and the marking in queue_apc.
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
s = read('wine/server/thread.c')
mark = between(s, '    if (ios_apc_adopt_on() && queue == &thread->system_apc', '#endif')
code = PRE + r"""
#include "wine/list.h"
#define SELECT_INTERRUPTIBLE 2
struct process { struct list thread_list; }; struct wait { int flags; };
struct thread { struct list proc_entry, system_apc; struct process *process; struct wait *wait; int suspended; };
struct thread_apc { struct list entry; int ios_kept; };
static int is_thread_suspended( struct thread *t ) { return t->suspended; }
""" + func(s, 'static int ios_apc_adopt_on(void)') + 'static unsigned int ios_kept_apcs;\n' + func(s, 'static void ios_unkeep_apc(') + func(s, 'static void ios_adopt_kept_apc(') + r"""
static void queue_apc( struct thread *thread, struct thread_apc *apc ) { struct list *queue = &thread->system_apc;
""" + mark + r"""
    list_add_tail( queue, &apc->entry ); }
static void init( struct thread *t, struct process *p ) { memset( t, 0, sizeof(*t) ); t->process = p; list_init( &t->system_apc ); list_add_tail( &p->thread_list, &t->proc_entry ); }
int main( int c, char **v )
{
    struct process p, o; struct thread busy, waiter, other; struct wait w = { SELECT_INTERRUPTIBLE }; struct thread_apc a = {{0}}, b = {{0}};
    list_init( &p.thread_list ); list_init( &o.thread_list ); init( &busy, &p ); init( &waiter, &p ); init( &other, &o );
    other.wait = waiter.wait = &w; queue_apc( &busy, &a ); ios_adopt_kept_apc( &other ); ios_adopt_kept_apc( &waiter );
    printf( "%d %d %d ", list_count( &other.system_apc ), list_count( &waiter.system_apc ), list_count( &busy.system_apc ) );
    queue_apc( &waiter, &b ); printf( "%d %u\n", b.ios_kept, ios_kept_apcs );
    return 0;
}
"""
N = 'MADEIRA_APC_ADOPT'
run(code, ((N, '1', '', '0 1 0 0 0', '1: the waiting thread of the same program takes it, another program does not'),
           (N, None, '', '0 0 1 0 0', 'unset: it stays on its own thread, as before'), (N, '0', '', '0 0 1 0 0', '0: the same')))
sys.exit(bool(bad))
