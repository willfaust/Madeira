#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_WOW64_BASE_CHECK, env.MADEIRA_WOW64_SEGMENTS, env.MADEIRA_WOW64_QUERY_0: addresses of 32-bit programs.

Runs functions of wine/dlls/wow64 (syscall.c, file.c, virtual.c), cut out of the source: which program a handle
names after its number was used again, the list of ReadFileScatter, and a memory query at address 0.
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
sysc, fil, vir = (read(f'wine/dlls/wow64/{f}.c') for f in ('syscall', 'file', 'virtual'))
q = between(vir, '        /* guest address 0 is the start of the window here', '        break;')
code = PRE.replace('typedef unsigned short WORD, WCHAR;', 'typedef unsigned short WORD; typedef wchar_t WCHAR;') + r"""
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
#define RTL_CONSTANT_STRING( s ) { sizeof(s) - sizeof(WCHAR), sizeof(s), (WCHAR *)s }
static NTSTATUS RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{ char b[64]; const char *r; int i; for (i = 0; n->Buffer[i]; i++) b[i] = n->Buffer[i]; b[i] = 0; if (!(r = getenv( b ))) return 1; v->Buffer[0] = r[0]; v->Length = sizeof(WCHAR); return 0; }
typedef struct { ULONG_PTR UniqueProcessId; } PROCESS_BASIC_INFORMATION; typedef void *PVOID;
typedef union { void *Buffer; ULONGLONG Alignment; } FILE_SEGMENT_ELEMENT;
enum { ProcessBasicInformation, ProcessWineIosWowGuestBase };
#define GetCurrentProcess() ((HANDLE)-1)
#define ReadPointerAcquire( p ) (*(p))
#define WritePointerRelease( p, v ) (*(p) = (v))
#define InterlockedIncrement( p ) __sync_add_and_fetch( p, 1 )
static ULONG_PTR wow_guest_base = 0x100000000, target = 40;
static NTSTATUS NtQueryInformationProcess( HANDLE h, int c, void *p, ULONG s, ULONG *r ) { *(ULONG_PTR *)p = c == ProcessBasicInformation ? target : target << 32; return 0; }
#define Wow64AllocateTemp malloc
static void *guest_ptr32( ULONG a ) { return a ? (void *)(wow_guest_base + a) : NULL; }
""" + func(sysc, 'BOOL madeira_env_not_0(') + func(sysc, 'ULONG_PTR wow_guest_base_for_process( HANDLE process )') + func(fil, 'static FILE_SEGMENT_ELEMENT *segments_32to64(') + func(vir, 'static BOOL query_guest_0(void)') + r"""
static void *query( ULONG_PTR base, void *addr ) {
""" + q + r"""
    return addr; }
int main( int c, char **v )
{
    HANDLE h = (HANDLE)0x44; FILE_SEGMENT_ELEMENT l[3] = {{0}}, *o; ULONG_PTR a, b;
    a = wow_guest_base_for_process( h ); target = 41; b = wow_guest_base_for_process( h ); printf( "%d %d ", a == 40ull << 32, b == 41ull << 32 );
    l[0].Alignment = 0x20000; l[1].Alignment = 0x7000; o = segments_32to64( l, 0x1800 );
    printf( "%d %d ", o[0].Alignment == 0x100020000, o[1].Alignment == 0x100007000 ); printf( "%d\n", query( wow_guest_base, NULL ) == (void *)wow_guest_base );
    return 0;
}
"""
run(code, (('MADEIRA_WOW64_BASE_CHECK', None, '', '1 1 1 1 1', 'unset: a handle number used again gives the new program; the list and address 0 are converted'),
           ('MADEIRA_WOW64_BASE_CHECK', '0', '', '1 0 1 1 1', 'MADEIRA_WOW64_BASE_CHECK = 0: the old program, as before'),
           ('MADEIRA_WOW64_SEGMENTS', '0', '', '1 1 0 0 1', 'MADEIRA_WOW64_SEGMENTS = 0: the list is passed on as it is, as before'),
           ('MADEIRA_WOW64_QUERY_0', '0', '', '1 1 1 1 0', 'MADEIRA_WOW64_QUERY_0 = 0: host address 0, as before')))
sys.exit(bool(bad))
