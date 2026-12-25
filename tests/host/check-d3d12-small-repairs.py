#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Four Direct3D 12 repairs: env.MADEIRA_D3D12_CLEAR_OWN_VALUES, _MULTIWAIT_ONCE, _STEP_RATE_0, _RP_SLOTS.

Runs mad_list_fill_pattern16, the wait for several fences and the target loop of list_BeginRenderPass of
madeira_d3d12.c, cut out of the source.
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
s = read('madeira-d3d12/src/pe/madeira_d3d12.c')
rp = func(s, 'static void STDMETHODCALLTYPE list_BeginRenderPass(ID3D12GraphicsCommandList *Th')
loop = rp[rp.index('        if (!mad_rp_slots_on())'):]; loop = loop[:loop.index('else h[i].ptr = 0;\n        }\n') + len('else h[i].ptr = 0;\n        }\n')]
base = PRE + r"""
#define d3d12_log(...) ((void)0)
#define WMTMarkDirty(p, n) ((void)0)
#define InterlockedExchange( p, v ) __sync_lock_test_and_set( p, v )
#define InterlockedDecrement( p ) __sync_sub_and_fetch( p, 1 )
#define InterlockedIncrement( p ) __sync_add_and_fetch( p, 1 )
"""
S = ('mad_clear_own_on', 'mad_multiwait_once_on', 'mad_rp_slots_on')
sw = lambda n: func(s, f'static int {n}(void) {{')
code = base + r"""
#define MAD_FILLPAT_BYTES 64
#define WMTResourceStorageModeShared 0
typedef unsigned long obj_handle_t; typedef ULONGLONG UINT64;
struct WMTBufferInfo { UINT64 length; int options; struct { void *ptr; } memory; };
struct mad_device { obj_handle_t mtl_device; }; static int made, gone, room = 2;
struct mad_list { struct mad_device *device; struct { UINT32 value[4]; obj_handle_t buf; } *fillown; unsigned nfillown, fillown_cap; };
static obj_handle_t mad_fill_pattern16( struct mad_device *d, const UINT32 v[4] ) { return room-- > 0 ? 100 : 0; }
static int mad_grow( void **p, unsigned *cap, unsigned n, size_t sz ) { if (n > *cap) { *p = realloc( *p, (*cap = n * 2) * sz ); } return 1; }
static obj_handle_t MTLDevice_newBuffer( obj_handle_t d, struct WMTBufferInfo *b ) { b->memory.ptr = malloc( b->length ); return ++made; }
static void NSObject_release( obj_handle_t o ) { gone++; }
""" + func(s, 'static void mad_list_fillown_drop(') + sw(S[0]) + func(s, 'static obj_handle_t mad_list_fill_pattern16(') + r"""
int main( int c, char **v )
{
    struct mad_device d = {1}; struct mad_list l = { &d }; UINT32 i; int ok = 0;
    for (i = 0; i < 10; i++) { UINT32 p[4] = { i % 5, 1, 2, 3 }; ok += !!mad_list_fill_pattern16( &l, p ); }
    mad_list_fillown_drop( &l ); printf( "%d %d %d\n", ok, made, gone ); return 0;
}
"""
N = 'MADEIRA_D3D12_CLEAR_OWN_VALUES'
run(code, ((N, None, '', '10 5 5', 'clear values, unset: every clear gets its value; equal ones share a buffer, all released'), (N, '0', '', '2 0 0', 'clear values, 0: only those the device has room for, as before')))
code = base + r"""
typedef int HRESULT; typedef struct { int x; } D3D12_CPU; typedef struct { long ptr; } H;
static int mad_rp_binds( UINT t, UINT f, int d ) { return t != 3; }
""" + sw(S[2]) + r"""
int main( int c, char **v )
{
    struct { struct { int Type; } BeginningAccess; H cpuDescriptor; } rts[3] = { {{1},{11}}, {{3},{12}}, {{1},{13}} }; H h[8] = {{0}}; UINT i, nb = 0, f = 0;
    for (i = 0; i < 3; i++) {
""" + loop + r"""
    }
    printf( "%u: %ld %ld %ld\n", nb, h[0].ptr, h[1].ptr, h[2].ptr ); return 0;
}
"""
N = 'MADEIRA_D3D12_RP_SLOTS'
run(code, ((N, None, '', '3: 11 0 13', 'render pass, unset: the third target stays in slot 2'), (N, '0', '', '2: 11 13 0', 'render pass, 0: it moves down, as before')))
code = base + r"""
typedef int HRESULT; typedef struct { int done; } ID3D12Fence; typedef struct { int x; } ID3D12Device10; typedef int D3D12_MULTIPLE_FENCE_WAIT_FLAGS; typedef ULONGLONG UINT64;
#define STDMETHODCALLTYPE
#define S_OK 0
#define E_INVALIDARG -1
#define E_OUTOFMEMORY -2
#define E_FAIL -3
#define FAILED( h ) ((h) < 0)
#define INFINITE 0xffffffffu
#define D3D12_MULTIPLE_FENCE_WAIT_FLAG_ANY 1
struct ev { pthread_mutex_t m; pthread_cond_t c; int set, count; };
static HANDLE CreateEventA( void *a, int m, int s, void *n ) { struct ev *e = calloc( 1, sizeof(*e) ); pthread_mutex_init( &e->m, NULL ); pthread_cond_init( &e->c, NULL ); return e; }
static void SetEvent( HANDLE h ) { struct ev *e = h; pthread_mutex_lock( &e->m ); e->set = 1; e->count++; pthread_cond_broadcast( &e->c ); pthread_mutex_unlock( &e->m ); }
static void WaitForSingleObject( HANDLE h, DWORD t ) { struct ev *e = h; pthread_mutex_lock( &e->m ); while (!e->set) pthread_cond_wait( &e->c, &e->m ); pthread_mutex_unlock( &e->m ); }
static int own_closed; static void CloseHandle( HANDLE h ) { if (h != (HANDLE)1) own_closed++; }
static pthread_t th[8]; static int nth;
static HANDLE CreateThread( void *a, int s, DWORD (*p)( void * ), void *arg, int f, void *i ) { pthread_create( &th[nth++], NULL, (void *(*)( void * ))p, arg ); return (HANDLE)1; }
static HRESULT fence_SetEventOnCompletion( ID3D12Fence *f, UINT64 v, HANDLE e ) { if (e) SetEvent( e ); else while (!__atomic_load_n( &f->done, __ATOMIC_ACQUIRE )) usleep( 100 ); return 0; }
#define ID3D12Fence_SetEventOnCompletion fence_SetEventOnCompletion
#define ID3D12Fence_AddRef( f ) ((void)0)
#define ID3D12Fence_Release( f ) ((void)0)
""" + sw(S[1]) + between(s, 'struct mad_multiwait {', '\nstatic HRESULT STDMETHODCALLTYPE device_SetEventOnMultiple') + '\n' + func(s, 'static HRESULT STDMETHODCALLTYPE device_SetEventOnMultiple') + r"""
int main( int c, char **v )
{
    ID3D12Fence f[3] = {{1},{1},{1}}, *p[3] = { &f[0], &f[1], &f[2] }; UINT64 val[3] = {1,1,1}; struct ev *e = CreateEventA( 0, 0, 0, 0 ); HRESULT hr; int i;
    device_SetEventOnMultipleFenceCompletion( 0, p, val, 3, D3D12_MULTIPLE_FENCE_WAIT_FLAG_ANY, e ); WaitForSingleObject( e, 0 ); for (i = 0; i < nth; i++) pthread_join( th[i], NULL ); nth = 0;
    printf( "%d ", e->count ); hr = device_SetEventOnMultipleFenceCompletion( 0, p, val, 3, D3D12_MULTIPLE_FENCE_WAIT_FLAG_ANY, NULL );
    for (i = 0; i < nth; i++) pthread_join( th[i], NULL ); printf( "%d %d\n", hr, own_closed ); return 0;
}
"""
N = 'MADEIRA_D3D12_MULTIWAIT_ONCE'
run(code, ((N, None, '', '1 0 1', 'fences, unset: any of three signals once; without an event the call waits and closes its own'), (N, '0', '', '3 -1 0', 'fences, 0: three signals, and no event is an error, as before')))
code = base + r"""
#define MAD_ARG_SLOT_BYTES 1088u
#define MAD_ARG_RING_BYTES (60 * 1088)
#define MADEIRA_IR_PARAM_CONSTANTS 1
#define MADEIRA_IR_AIR_CBV 2
typedef ULONGLONG UINT64;
struct mad_rootsig { UINT nparams; struct { int type; } params[4]; }; struct madeira_ir_air_range { int type; }; struct mad_list { unsigned ring_used; }; struct mad_exec { struct mad_list *l; };
""" + func(s, 'static int mad_env_is_0(const char *name) {') + func(s, 'static void mad_ring_keep_together(') + r"""
int main( int c, char **v )
{
    struct mad_rootsig rs = { 2, { {0}, {1} } }, plain = { 1, { {0} } }; struct madeira_ir_air_range r[2] = { {2}, {3} }; unsigned at, split = 0, moved = 0;
    for (at = 0; at < 60; at++)
    {
        struct mad_list l = { at }; struct mad_exec e = { &l };
        mad_ring_keep_together( &e, &rs, 20, 1, 2, r );   /* the constant table, the other table, one set of constants */
        split += l.ring_used / 60 != (l.ring_used + 2) / 60;
        l.ring_used = at; mad_ring_keep_together( &e, &plain, 20, 1, 2, r ); moved += l.ring_used != at;
    }
    printf( "%u %u\n", split, moved ); return 0;
}
"""
N = 'MADEIRA_D3D12_CONST_CHUNK'
run(code, ((N, None, '', '0 0', 'constants, unset: never split from their draw; other draws are untouched'), (N, '0', '', '2 0', 'constants, 0: split at 2 of 60 positions, as before')))
sys.exit(bool(bad))
