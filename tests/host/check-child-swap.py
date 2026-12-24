#!/usr/bin/env python3
"""child-exe-swap: env.MADEIRA_CHILD_SWAP starts another program of the same game.

BeamNG.drive 0.40.6 / 0.41 on build 221 (player logs, 2026-12-20/21): the game's 32-bit launcher starts
BinArm64\\BeamNG.drive.arm64.exe, while the game's settings (MADEIRA_CHILD_ARGS, MADEIRA_CEF_PA_EXES) name
Bin64\\BeamNG.drive.x64.exe. Compiles the production helpers from build/ntdll-unix/process_ios.c, runs the
production block of NtCreateUserProcess against a stub file system, and checks where it sits. No Wine runs.
Needs python3 and a C compiler (AddressSanitizer/UBSan).
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'build/ntdll-unix/process_ios.c').read_text()


def function(text, signature):
    start = text.index(signature)
    return text[start:text.index('\n}', start) + 2] + '\n'


create = function(source, 'NTSTATUS WINAPI NtCreateUserProcess(')
start = create.index('    /* child-exe-swap: env.MADEIRA_CHILD_SWAP')
block = create[start:create.index('    /* madeira-bcd: env.MADEIRA_CHILD_ARGS -- see child_extra_args. */')]
assert start < create.index('getenv( "MADEIRA_CHILD_ARGS" )') < create.index('InitializeObjectAttributes( &attr, &path')
assert create.index('case PS_ATTRIBUTE_MACHINE_TYPE:') < start

code = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
typedef unsigned short WCHAR, USHORT;
typedef int NTSTATUS;
typedef struct { USHORT Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
typedef struct { UNICODE_STRING ImagePathName, CommandLine; } RTL_USER_PROCESS_PARAMETERS;
typedef struct { int x; } FILE_BASIC_INFORMATION;
typedef struct { UNICODE_STRING *name; } OBJECT_ATTRIBUTES;
#define OBJ_CASE_INSENSITIVE 0x40
#define STATUS_NO_MEMORY ((NTSTATUS)0xc0000017)
#define InitializeObjectAttributes(a,n,f,r,s) ((a)->name = (n))
#define dprintf(fd, ...) (logged++, printf( __VA_ARGS__ ))
static int logged, exists;
static char asked[256];
static NTSTATUS NtQueryAttributesFile( const OBJECT_ATTRIBUTES *attr, FILE_BASIC_INFORMATION *info )
{
    int i;
    info->x = 0;
    for (i = 0; i < attr->name->Length / 2; i++) asked[i] = (char)attr->name->Buffer[i];
    asked[i] = 0;
    assert( !attr->name->Buffer[i] );
    return exists ? 0 : (NTSTATUS)0xc0000034;
}
'''
for name in ('static int child_swap_spec(', 'static int child_swap_find(', 'static WCHAR *child_swap_replace('):
    code += function(source, name)
code += r'''
static USHORT run( RTL_USER_PROCESS_PARAMETERS *params, UNICODE_STRING *nt, USHORT machine )
{
    UNICODE_STRING path = *nt;
BLOCK
    *nt = path;
    return machine;
}
static UNICODE_STRING u( const char *s )   /* exact size, no NUL: a read past the end is an ASan error */
{
    UNICODE_STRING r;
    int i, n = (int)strlen( s );
    r.Buffer = malloc( n * 2 + !n );
    for (i = 0; i < n; i++) r.Buffer[i] = (unsigned char)s[i];
    r.Length = r.MaximumLength = n * 2;
    return r;
}
static int eq( UNICODE_STRING a, const char *s )
{
    int i, n = (int)strlen( s );
    if (a.Length != n * 2) return 0;
    for (i = 0; i < n; i++) if (a.Buffer[i] != (unsigned char)s[i]) return 0;
    return 1;
}
#define G "C:\\External\\BeamNG.drive\\"
#define ARM "BinArm64\\BeamNG.drive.arm64.exe"
#define X64 "Bin64\\BeamNG.drive.x64.exe"
#define ARGS " --supportLaunchTokenId=1 -gfx d3d12 -gfxfallback"
static void check( const char *spec, int file, const char *img, const char *cl, const char *want_img, const char *want_cl, int logs, USHORT want_machine )
{
    RTL_USER_PROCESS_PARAMETERS p = { u( img ), u( cl ) };
    char nt[256], want_nt[256];
    UNICODE_STRING path;
    USHORT m;

    snprintf( nt, sizeof(nt), "\\??\\%s", img );
    snprintf( want_nt, sizeof(want_nt), "\\??\\%s", want_img );
    path = u( nt );
    if (spec) setenv( "MADEIRA_CHILD_SWAP", spec, 1 ); else unsetenv( "MADEIRA_CHILD_SWAP" );
    exists = file; logged = 0; asked[0] = 0;
    m = run( &p, &path, 0xaa64 );
    assert( eq( p.ImagePathName, want_img ) && eq( p.CommandLine, want_cl ) && eq( path, want_nt ) );
    assert( logged == logs && m == want_machine );
    if (logs && file) assert( !strcmp( asked, want_nt ) );
}
int main(void)
{
    const char *on = ARM " > " X64;
    const char *cl = "\"" G ARM "\"" ARGS;

    check( on, 1, G ARM, cl, G X64, "\"" G X64 "\"" ARGS, 1, 0 );
    check( "  " ARM ">" X64 "  ", 1, G ARM, cl, G X64, "\"" G X64 "\"" ARGS, 1, 0 );
    check( "BinArm64/BeamNG.drive.arm64.exe > Bin64/BeamNG.drive.x64.exe", 1, G ARM, cl, G X64, "\"" G X64 "\"" ARGS, 1, 0 );   /* as in the game's list */
    check( on, 1, G "binarm64\\beamng.DRIVE.arm64.EXE", "BinArm64/BeamNG.drive.arm64.exe -x", G X64, X64 " -x", 1, 0 );
    check( on, 1, G ARM, "game -x", G X64, "game -x", 1, 0 );        /* a command line without the program's path */
    check( on, 1, G ARM, "", G X64, "", 1, 0 );
    check( on, 0, G ARM, cl, G ARM, cl, 1, 0xaa64 );                 /* no x64 program: the ARM64 one starts */
    /* off, malformed, or another program: nothing changes, nothing is logged */
    check( NULL, 1, G ARM, cl, G ARM, cl, 0, 0xaa64 );
    check( "0", 1, G ARM, cl, G ARM, cl, 0, 0xaa64 );
    check( "", 1, G ARM, cl, G ARM, cl, 0, 0xaa64 );
    check( ARM " >", 1, G ARM, cl, G ARM, cl, 0, 0xaa64 );
    check( "> " X64, 1, G ARM, cl, G ARM, cl, 0, 0xaa64 );
    check( "a > b > c", 1, G "a", "a", G "a", "a", 0, 0xaa64 );
    check( on, 1, G X64, "\"" G X64 "\"" ARGS, G X64, "\"" G X64 "\"" ARGS, 0, 0xaa64 );
    check( on, 1, G "BeamNG.drive.exe", "x", G "BeamNG.drive.exe", "x", 0, 0xaa64 );
    check( on, 1, "C:\\MyBinArm64\\BeamNG.drive.arm64.exe", "x", "C:\\MyBinArm64\\BeamNG.drive.arm64.exe", "x", 0, 0xaa64 );
    check( on, 1, G ARM ".bak", "x", G ARM ".bak", "x", 0, 0xaa64 );
    check( on, 1, "a", "b", "a", "b", 0, 0xaa64 );
    puts( "PASS: child-swap" );
    return 0;
}
'''.replace('BLOCK', block)
lists = (root / 'app/Madeira/GameRecommendations.swift').read_text()
assert lists.count('env.MADEIRA_CHILD_SWAP = BinArm64/BeamNG.drive.arm64.exe > Bin64/BeamNG.drive.x64.exe\n') == 1
with tempfile.TemporaryDirectory() as d:
    c, exe = Path(d) / 'swap.c', Path(d) / 'swap'
    c.write_text(code)
    subprocess.run([os.environ.get('CC', 'cc'), '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Wno-sign-compare',
                    '-fsanitize=address,undefined', '-g', str(c), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True, env=dict(os.environ, ASAN_OPTIONS='detect_leaks=0'))
