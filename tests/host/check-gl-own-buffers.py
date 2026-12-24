#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_GL_BUFFER_OWNER: a program that lets go of OpenGL frees only its own mapped buffers.

Runs process_detach of wine/dlls/opengl32/unix_wgl.c, cut out of the source.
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
s = read('wine/dlls/opengl32/unix_wgl.c')
f = func(s, 'NTSTATUS process_detach( void *args )')
code = PRE + r"""
#include <stddef.h>
#define CONTAINING_RECORD( p, t, f ) ((t *)((char *)(p) - offsetof( t, f )))
#include "wine/rbtree.h"
#define STATUS_SUCCESS 0
struct buffer { struct rb_entry entry; UINT name; HANDLE owner; }; struct opengl_funcs { int x; }; static struct { struct { HANDLE UniqueProcess; } ClientId; } teb;
#define NtCurrentTeb() (&teb)
static int compare_buffer_name( const void *k, const struct rb_entry *e ) { return (int)(long)k - (int)RB_ENTRY_VALUE( e, struct buffer, entry )->name; }
struct vk_device { struct rb_entry entry; void *vk_device; void (*p_vkDestroyDevice)( void *, void * ); };
static struct { struct rb_tree map; void *vk_instance; void (*p_vkDestroyInstance)( void *, void * ); struct rb_tree vk_devices; struct rb_tree devices; } buffers = { .map = { compare_buffer_name } };
static pthread_mutex_t wgl_lock = PTHREAD_MUTEX_INITIALIZER; static int freed;
static void free_buffer( const struct opengl_funcs *f, struct buffer *b ) { freed++; free( b ); }
""" + f[:f.index('#endif\n') + 7] + r"""
    RB_FOR_EACH_ENTRY_DESTRUCTOR( buffer, next, &buffers.map, struct buffer, entry ) free_buffer( NULL, buffer );
    return STATUS_SUCCESS;
}
int main( int c, char **v )
{
    long i; int left = 0; struct buffer *b;
    for (i = 1; i <= 6; i++) { b = calloc( 1, sizeof(*b) ); b->name = i; b->owner = (HANDLE)(i & 1 ? 8l : 12l); rb_put( &buffers.map, (void *)i, &b->entry ); }
    teb.ClientId.UniqueProcess = (HANDLE)8; process_detach( NULL ); printf( "%d ", freed );
    if (freed == 3) { RB_FOR_EACH_ENTRY( b, &buffers.map, struct buffer, entry ) left += b->owner == (HANDLE)12; }
    printf( "%d\n", left ); return 0;
}
"""
N = 'MADEIRA_GL_BUFFER_OWNER'
run(code, ((N, None, '', '3 3', "unset: its own three, the other program's stay in a sound tree"), (N, '1', '', '3 3', '1: the same'), (N, '0', '', '6 0', '0: all of them, as before')))
sys.exit(bool(bad))
