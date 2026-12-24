#!/usr/bin/env python3
"""arm64-tls-index-sync: a native ARM64 program's DLLs get their TLS index in the JIT-pool copy.

BeamNG.drive.arm64.exe on build 221 (player logs, 2026-12-20/21): "draco.dll" failed to initialize. Its TLS slot was
5, its pool copy still said 0, and only ARM64EC had the sync. Compiles the production switch and the production block
of alloc_tls_slot from wine/dlls/ntdll/loader.c with stubs, and checks the order around it. No Wine runs.
Usage: check-arm64-tls-sync.py [path to loader.c]
"""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
pe = Path(sys.argv[1] if len(sys.argv) > 1 else root / 'wine/dlls/ntdll/loader.c').read_text()
a = pe.index('static BOOL madeira_arm64_tls_sync(void)')
switch = pe[a:pe.index('\n}', a) + 2]
assert pe.rindex('#if defined(__aarch64__) && !defined(__arm64ec__)', 0, a) > pe.rindex('#endif', 0, a)
slot = pe[pe.index('static BOOL alloc_tls_slot('):pe.index('static void free_tls_slot(')]
ec, arm = slot.index('#ifdef __arm64ec__'), slot.index('#elif defined(__aarch64__)')
end = slot.index('#endif', arm)
assert slot.index('*(DWORD *)dir->AddressOfIndex = i;') < ec < arm < end < slot.index('tls_dirs[i] = *dir;')
block = slot[slot.index('\n', arm):end]
code = r'''
#include <assert.h>
#include <stdarg.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>
typedef int BOOL; typedef unsigned long DWORD, ULONG; typedef long NTSTATUS; typedef wchar_t WCHAR;
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
typedef struct { UNICODE_STRING BaseDllName; } LDR_DATA_TABLE_ENTRY;
typedef struct { DWORD *AddressOfIndex; } IMAGE_TLS_DIRECTORY;
struct ios_sync_pe_write_params { void *address; ULONG size, synced; };
enum { unix_ios_sync_pe_write };
static const WCHAR *env; static DWORD index_word, copy_word; static NTSTATUS fail; static int calls, logs;
static void RtlInitUnicodeString( UNICODE_STRING *s, const WCHAR *w )
{ s->Buffer = (WCHAR *)w; s->Length = s->MaximumLength = wcslen( w ) * sizeof(WCHAR); }
static NTSTATUS RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{
    assert( !e && !wcscmp( n->Buffer, L"MADEIRA_ARM64_TLS_SYNC" ) );
    if (!env) return 0xc0000100;
    v->Length = wcslen( env ) * sizeof(WCHAR);
    if (v->Length > v->MaximumLength) return 0xc0000023;
    memcpy( v->Buffer, env, v->Length );
    return 0;
}
static NTSTATUS WINE_UNIX_CALL( int code, struct ios_sync_pe_write_params *p )
{
    assert( code == unix_ios_sync_pe_write && p->address == &index_word && p->size == sizeof(DWORD) );
    calls++;
    if (fail) return fail;
    copy_word = *(DWORD *)p->address; p->synced = 1;
    return 0;
}
static const char *debugstr_w( const WCHAR *w ) { (void)w; return "draco.dll"; }
#define ERR(...) (logs++, printf( __VA_ARGS__ ))
SWITCH
int main( int argc, char **argv )
{
    WCHAR name[] = L"draco.dll", val[16];
    LDR_DATA_TABLE_ENTRY entry = { { 18, 20, name } }, *mod = &entry;
    IMAGE_TLS_DIRECTORY tls = { &index_word }, *dir = &tls;
    ULONG i = 5;
    int want = argv[2][0] == '1';
    assert( argc == 4 );
    if (strcmp( argv[1], "-" )) { mbstowcs( val, argv[1], 16 ); env = val; }
    fail = argv[3][0] == '1' ? 0xc0000001 : 0;
    index_word = i;
    { BLOCK }
    assert( calls == want && logs == want && copy_word == (want && !fail ? 5 : 0) );
    i = index_word = 30;   /* past the log cap: still synced */
    { BLOCK }
    assert( calls == 2 * want && logs == (fail ? 2 : 1) * want && copy_word == (want && !fail ? 30 : 0) );
    return 0;
}
'''.replace('SWITCH', switch).replace('BLOCK', block)
with tempfile.TemporaryDirectory() as d:
    c, exe = Path(d) / 't.c', Path(d) / 't'
    c.write_text(code)
    subprocess.run(['cc', '-std=gnu11', '-Wall', '-Werror', '-fsanitize=address,undefined', str(c), '-o', str(exe)], check=True)
    for env, want, fail in (('-', 0, 0), ('0', 0, 0), ('', 0, 0), ('10', 0, 0), ('yes please', 0, 0), ('1', 1, 0), ('1', 1, 1)):
        subprocess.run([str(exe), env, str(want), str(fail)], check=True)
print('PASS: arm64 TLS index sync: off unless 1, before tls_dirs, a failed copy only logs')
