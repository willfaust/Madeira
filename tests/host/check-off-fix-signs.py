#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""off-fix-signs: an off switch is named in the log at the moment it would have helped, at most a few times, and not while it is on.
The real code is cut out of the sources and run on this machine with small stand-ins for what surrounds it."""
import os, re, shutil, subprocess, sys, tempfile
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import dxmt_patched

R = Path(__file__).resolve().parents[2]
CC = shutil.which('clang') or shutil.which('cc') or 'cc'
bad = []


def text(p):
    return (R / p).read_text(errors='replace')


def fn(src, head):
    """one function, from the line that starts with `head` to its closing brace in column 0"""
    m = re.search(r'^' + re.escape(head) + r'[^;{]*\{.*?^\}\n', src, re.S | re.M)
    if not m:
        raise SystemExit(f'FAIL {head} is not in the source')
    return m.group(0)


def run(name, code, env):
    with tempfile.TemporaryDirectory() as t:
        c = Path(t, 't.c')
        c.write_text(code)
        b = subprocess.run([CC, '-std=gnu11', '-w', '-o', f'{t}/t', str(c)], capture_output=True, text=True)
        if b.returncode:
            raise SystemExit(f'FAIL {name} does not compile:\n{b.stderr[:1500]}')
        e = {k: v for k, v in os.environ.items() if not k.startswith(('MADEIRA_', 'DXMT_'))}
        p = subprocess.run([f'{t}/t'], env={**e, **env}, capture_output=True, text=True, timeout=60)
        if p.returncode:
            raise SystemExit(f'FAIL {name} stopped with {p.returncode}: {p.stderr[-400:]}')
        return p.stderr


def want(name, code, key, off_lines, on='1'):
    off = [l for l in run(name, code, {}).splitlines() if '[off-fix]' in l]
    named = [l for l in off if f'(env.{key} = {on} ' in l]
    lit = [l for l in run(name, code, {key: on}).splitlines() if '[off-fix]' in l]
    if len(off) != off_lines or len(named) != off_lines or lit:
        bad.append(name)
        print(f'FAIL {name}: off {off}, on {lit}')


PRE = '''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
typedef int NTSTATUS; typedef unsigned int ULONG; typedef unsigned long ULONG_PTR; typedef unsigned long UINT_PTR; typedef unsigned long SIZE_T;
typedef unsigned char BYTE; typedef void *PVOID; typedef void *HANDLE; typedef int BOOL; typedef int LONG;
'''
v = text('build/ntdll-unix/virtual_ios.c')

want('commit guard', PRE + '''
#define PAGE_GUARD 0x100
#define VPROT_GUARD 0x10
#define VPROT_COMMITTED 0x20
#define ROUND_ADDR(addr,mask) ((void *)((UINT_PTR)(addr) & ~(UINT_PTR)(mask)))
static const UINT_PTR page_mask = 0xfff, page_size = 0x1000; static UINT_PTR host_page_mask = 0x3fff, host_page_size = 0x4000;
static BYTE vp[64]; static int asked;
static BYTE get_page_vprot( const void *p ) { asked++; return vp[(UINT_PTR)p >> 12]; }
static void set_page_vprot_bits( const void *p, size_t n, BYTE s, BYTE c ) { vp[(UINT_PTR)p >> 12] = (vp[(UINT_PTR)p >> 12] | s) & ~c; }
''' + fn(v, 'static int ios_commit_guard_clear_on') + fn(v, 'static void ios_commit_guard_sign') + fn(v, 'static void ios_commit_guard_clear( const') + '''
int main(void) {
    vp[9] = VPROT_GUARD | VPROT_COMMITTED; vp[21] = VPROT_GUARD;       /* 9: a live guard page; 21: inside a commit */
    ios_commit_guard_clear( (void *)0x8000, 0x1000, 4 );               /* beside a live guard page: nothing */
    ios_commit_guard_clear( (void *)0x15000, 0x1000, 4 );              /* its own page: nothing */
    asked = 0;
    ios_commit_guard_clear( (void *)0x1000, 0x14000, 4 );              /* large: only the pages beside it are read */
    if (asked > 6 && !getenv( "MADEIRA_COMMIT_GUARD_CLEAR" )) return 3;
    vp[11] = VPROT_GUARD;                                              /* the leftover */
    ios_commit_guard_clear( (void *)0x8000, 0x1000, PAGE_GUARD | 4 );  /* a guard commit: nothing */
    for (int i = 0; i < 9; i++) { vp[11] = VPROT_GUARD; ios_commit_guard_clear( (void *)0x8000, 0x1000, 4 ); }
    return !getenv( "MADEIRA_COMMIT_GUARD_CLEAR" ) && vp[11] != VPROT_GUARD;   /* off changes nothing */
}''', 'MADEIRA_COMMIT_GUARD_CLEAR', 4)

nt = fn(v, 'NTSTATUS WINAPI NtAllocateVirtualMemory( HANDLE')
ALLOC = PRE + '''
#define WINAPI
#define WINE_IOS 1
#define MEM_RESERVE 0x2000
#define MEM_RELEASE 0x8000
#define STATUS_CONFLICTING_ADDRESSES ((int)0xc0000018)
#define STATUS_NO_MEMORY ((int)0xc0000017)
#define STATUS_SUCCESS 0
#define NT_ERROR(s) (((unsigned)(s) >> 30) == 3)
#define NtCurrentProcess() ((HANDLE)-1)
#define IOS_WOW_WINDOW_SIZE 0x100000000ul
#define MemExtendedParameterAddressRequirements 1
typedef struct { int Type; } MEM_EXTENDED_PARAMETER;
static void *host_addr_space_limit = (void *)0x8000000000ul;
static ULONG_PTR window, next;
static ULONG_PTR ios_wow_base( void ) { return window; }
static NTSTATUS allocate_virtual_memory( void **r, SIZE_T *s, ULONG t, ULONG p, ULONG_PTR lo, ULONG_PTR hi, ULONG_PTR a, ULONG x ) { *r = (void *)(window + 0x10000); return 0; }
static NTSTATUS NtFreeVirtualMemory( HANDLE h, void **p, SIZE_T *s, ULONG t ) { return 0; }
static NTSTATUS ios_allocate_vm( HANDLE h, PVOID *r, ULONG_PTR z, SIZE_T *s, ULONG t, ULONG p )
{
    if (*r) return STATUS_CONFLICTING_ADDRESSES;
    *r = (void *)next;
    return 0;
}
''' + ''.join(fn(v, h) for h in ('static unsigned int ios_hint_storm_parse', 'static int ios_hint_storm_note', 'static unsigned int ios_hint_storm_limit')) + '''
struct ios_hint_storm_; static __thread struct ios_hint_storm ios_hint_storm_tls;
''' + ''.join(fn(v, h) for h in ('static int ios_wow_alloc_inside_on', 'static int ios_wow_outside', 'static void ios_wow_inside_sign',
                               'static int ios_wow_ex_noceiling', 'static NTSTATUS ios_wow_alloc_inside')) + nt
ALLOC = ALLOC.replace('static unsigned int ios_hint_storm_parse', 'struct ios_hint_storm { unsigned long long size; unsigned int n; };\nstatic unsigned int ios_hint_storm_parse', 1)
want('block outside the 32-bit window', ALLOC + '''
int main(void) {
    PVOID r = 0; SIZE_T s = 0x1000; MEM_EXTENDED_PARAMETER ex = { 1 };
    next = 0x7a00000000ul;
    NtAllocateVirtualMemory( NtCurrentProcess(), &r, 0x7fffffff, &s, 0x3000, 4 );                   /* a 64-bit program: nothing */
    window = 0x7000000000ul; next = window + 0x20000; r = 0;
    NtAllocateVirtualMemory( NtCurrentProcess(), &r, 0x7fffffff, &s, 0x3000, 4 );                   /* inside: nothing */
    next = 0x7a00000000ul; r = 0;
    NtAllocateVirtualMemory( NtCurrentProcess(), &r, 0, &s, 0x3000, 4 );                            /* the emulator's own: nothing */
    r = 0; NtAllocateVirtualMemory( NtCurrentProcess(), &r, 0x7fffffff, &s, 0x3000, 4 );            /* outside */
    if (!getenv( "MADEIRA_WOW_ALLOC_INSIDE" ) && r != (void *)next) return 3;                       /* off changes nothing */
    if (ios_wow_ex_noceiling( &ex, 1, 0, 0, 0 ) != !!getenv( "MADEIRA_WOW_ALLOC_INSIDE" )) return 4; /* VirtualAlloc2 */
    return 0;
}''', 'MADEIRA_WOW_ALLOC_INSIDE', 2)
STORM = ALLOC + '''
int main(void) {
    SIZE_T s = 0x2000000; PVOID r; int i, off = !getenv( "MADEIRA_HINT_STORM_N" );
    next = 0x7000000000ul;
    for (i = 0; i < 4095; i++) { r = (void *)0x70000000000ul; NtAllocateVirtualMemory( NtCurrentProcess(), &r, 0, &s, MEM_RESERVE, 4 ); }
    r = 0; NtAllocateVirtualMemory( NtCurrentProcess(), &r, 0, &s, MEM_RESERVE, 4 );                 /* one that works: counts from 0 again */
    for (i = 0; i < 9000; i++) { r = (void *)0x10000; NtAllocateVirtualMemory( NtCurrentProcess(), &r, 0, &s, MEM_RESERVE, 4 ); }   /* below the end: nothing */
    fprintf( stderr, "MARK\\n" );
    for (i = 0; i < 20000; i++) { r = (void *)0x70000000000ul; if (!NtAllocateVirtualMemory( NtCurrentProcess(), &r, 0, &s, MEM_RESERVE, 4 ) && off) return 3; }
    return 0;
}'''
want('4096 refusals in a row', STORM, 'MADEIRA_HINT_STORM_N', 1, '4096')
if '[off-fix]' in run('storm', STORM, {}).split('MARK')[0]:
    bad.append('storm'); print('FAIL the storm line comes too early')

want('empty OpenGL list', PRE + '''
#define STATUS_SUCCESS 0
#define IOS_GL_EXTENSIONS 0x1f03
struct ios_gl_get_string_params { void *teb; unsigned int name; const unsigned char *ret; };
static struct { int WowTebOffset; } teb; 
#define NtCurrentTeb() (&teb)
static NTSTATUS ios_stub_unix_call( void *a ) { return -5; }
''' + fn(v, 'static NTSTATUS ios_gl_stub_get_string') + '''
int main(void) {
    struct ios_gl_get_string_params p = { 0, 0x1f00, 0 };
    ios_gl_stub_get_string( &p );                                        /* another name: nothing */
    p.name = 0x1f03; teb.WowTebOffset = 1; ios_gl_stub_get_string( &p ); /* 32-bit: nothing */
    teb.WowTebOffset = 0;
    for (int i = 0; i < 5; i++) if ((ios_gl_stub_get_string( &p ) == 0) != !!getenv( "MADEIRA_GL_EMPTY_EXTENSIONS" )) return 3;
    return 0;
}''', 'MADEIRA_GL_EMPTY_EXTENSIONS', 2)

s = text('build/ntdll-unix/signal_arm64_ios.c')
want('processor ID register', PRE + '''
typedef uint64_t vm_address_t; typedef size_t vm_size_t; typedef struct { uint64_t __x[29], fp, lr, pc; } arm_thread_state64_t;
#define KERN_SUCCESS 0
#define mach_task_self() 0
#define __darwin_arm_thread_state64_get_pc(s) ((s).pc)
#define __darwin_arm_thread_state64_set_fp(s,v) ((s).fp = (uint64_t)(v))
#define __darwin_arm_thread_state64_set_lr_fptr(s,v) ((s).lr = (uint64_t)(v))
#define __darwin_arm_thread_state64_set_pc_fptr(s,v) ((s).pc = (uint64_t)(v))
static uint32_t code; static int reads;
static int vm_read_overwrite( int t, vm_address_t a, size_t n, vm_address_t o, vm_size_t *g ) { reads++; memcpy( (void *)o, &code, 4 ); *g = 4; return 0; }
static void ios_mrs_id_values( uint64_t (*id)[8] ) { memset( id, 0, 512 ); }
''' + fn(s, 'static int ios_emulate_mrs') + '''
int main(void) {
    arm_thread_state64_t st = { .pc = 0x1000 }; int on = !!getenv( "MADEIRA_EMULATE_MRS" ), i;
    code = 0xd4400000; if (ios_emulate_mrs( &st )) return 2;             /* hlt: nothing */
    code = 0xd5380000; if (ios_emulate_mrs( &st )) return 3;             /* MIDR (CRm 0) is not answered: nothing */
    code = 0xd5380800; if (ios_emulate_mrs( &st )) return 4;             /* CRm 8: nothing */
    code = 0xd5380600; if (ios_emulate_mrs( &st ) != on) return 5;       /* mrs x0, ID_AA64ISAR0_EL1 */
    code = 0xd5384240; if (ios_emulate_mrs( &st ) != on) return 6;       /* mrs x0, CurrentEL */
    if (!on && st.pc != 0x1000) return 7;                                /* off changes nothing */
    code = 0xd4400000; for (i = 0; i < 100000; i++) ios_emulate_mrs( &st );
    return !on && reads > 65536 ? 8 : 0;                                 /* a storm of other faults is not read for ever */
}''', 'MADEIRA_EMULATE_MRS', 2)

w = (dxmt_patched.root() / 'dxmt/src/winemetal/unix/winemetal_unix.c').read_text(errors='replace')
a = w.index('  const BOOL tex_above_limit'); b = w.index('  id<MTLTexture> ret = [device newTextureWithDescriptor:desc];', a)
want('texture above the limit', PRE + '''
#define MTLTextureTypeTextureBuffer 9
#define STATUS_SUCCESS 0
struct d { unsigned long width, height, depth, arrayLength, mipmapLevelCount, pixelFormat, usage; int textureType; };
struct i { long gpu_resource_id; int mach_port; }; struct p { long ret; };
static int make( struct d desc ) { struct i i0, *info = &i0; struct p p0, *params = &p0;
''' + w[a:b].replace('[desc release];', '') + '''
  return 1; }
int main(void) {
    int on = !!getenv( "DXMT_MTL_TEX_FAIL" );
    struct d ok = { 16384, 16384, 1, 2048, 1, 80, 1, 2 }, buf = { 268435456, 1, 1, 1, 1, 80, 1, 9 }, big = { 40000, 8, 1, 1, 1, 80, 1, 2 }, deep = { 8, 8, 4096, 1, 1, 80, 1, 7 };
    if (make( ok ) != 1 || make( buf ) != 1) return 2;
    if (make( big ) != !on || make( deep ) != !on) return 3;
    return 0;
}''', 'DXMT_MTL_TEX_FAIL', 2)

k = text('wine/libs/vkd3d/libs/vkd3d-utils/vkd3d_utils_main.c')
KW = PRE + '''
#define ARRAY_SIZE(x) (sizeof(x) / sizeof(*(x)))
#define ERR(...) fprintf( stderr, __VA_ARGS__ )
static uint32_t vkd3d_atomic_increment_u32( uint32_t *p ) { return ++*p; }
''' + fn(k, 'static void vkd3d_utils_name_sign') + 'int main(void) { vkd3d_utils_name_sign( "x.hlsl:1:1: E5000: syntax error, unexpected KW_POINTSTREAM, expecting T_NEW"); vkd3d_utils_name_sign( "E4000: syntax error, unexpected T_TEXT" ); @@; return 0; }'
want('shader name point', KW.replace('@@', 'vkd3d_utils_name_sign( "x.hlsl:9:3: E5000: syntax error, unexpected KW_POINT, expecting \';\'." )'), 'MADEIRA_HLSL_POINT_NAME', 1)
want('shader name line', KW.replace('@@', 'vkd3d_utils_name_sign( "x.hlsl:9:3: E5000: syntax error, unexpected KW_LINE.\\n" )'), 'MADEIRA_HLSL_KEYWORD_NAMES', 1)

# every line names a switch that the same source file reads, and says it with the words the rule table looks for
FILES = ['build/ntdll-unix/virtual_ios.c', 'build/ntdll-unix/signal_arm64_ios.c', 'madeira-d3d12/src/pe/madeira_d3d12.c', 'wine/dlls/d3dx9_36/texture.c',
         'wine/dlls/rpcrt4/rpc_assoc.c', 'wine/dlls/shell32/ebrowser.c', 'wine/dlls/win32u/font.c', 'wine/dlls/wintrust/softpub.c', 'wine/dlls/wow64/security.c',
         'wine/libs/vkd3d/libs/vkd3d-utils/vkd3d_utils_main.c']
got = set()
for f in FILES + ['dxmt', 'fex']:
    t = w if f == 'dxmt' else ''.join(l[1:] + '\n' for l in text('build/fex-patches/0116-off-fix-signs.patch').splitlines() if l[:1] in '+ ') if f == 'fex' else text(f)
    for m in re.finditer(r'"\[off-fix\] ((?:[^"\\]|\\.|"\s*")*)"', t):
        line = re.sub(r'"\s*"', '', m.group(1))
        key = re.search(r'\(env\.((?:MADEIRA|DXMT)_[A-Z0-9_]+|%s) = ', line)
        if not key or len(line) > 210:
            bad.append(f); print('FAIL', f, len(line), line)
        elif key.group(1) != '%s':
            got.add(key.group(1))
            if f != 'fex' and t.count(key.group(1)) < 2:
                bad.append(f); print('FAIL', f, 'does not read', key.group(1))
if len(got) != 19:
    bad.append('count'); print('FAIL switches named:', len(got), sorted(got))
print('FAIL' if bad else f'PASS off-fix-signs: {len(got) + 2} switches name themselves while they are off')
sys.exit(bool(bad))
