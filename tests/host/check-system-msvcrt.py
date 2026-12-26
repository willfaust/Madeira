#!/usr/bin/env python3
"""system-msvcrt: with the switch on, find_dll_file() looks for msvcrt.dll in system32 only. Runs the real helper."""
import pathlib, subprocess, sys, tempfile
root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2])
src = (root / "wine/dlls/ntdll/loader.c").read_text(encoding="utf-8")
a = src.index("static BOOL madeira_force_builtin_dll( const WCHAR *name )")
body = src[a:src.index("\n}\n", a) + 3]
prog = r'''
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
typedef int BOOL; typedef wchar_t WCHAR; typedef unsigned short USHORT;
#define TRUE 1
#define FALSE 0
#define ARRAY_SIZE(x) (sizeof(x)/sizeof((x)[0]))
#define ERR(...) ((void)0)
#define wcsicmp wcscasecmp
#define wcsnicmp wcsncasecmp
typedef struct { USHORT Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
static void RtlInitUnicodeString( UNICODE_STRING *s, const WCHAR *w ) { s->Buffer = (WCHAR *)w; }
static int RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{
    char name[64]; const char *r; wcstombs( name, n->Buffer, 64 );
    if (!(r = getenv( name ))) return -1;
    v->Length = mbstowcs( v->Buffer, r, 7 ) * sizeof(WCHAR); return 0;
}
''' + body + r'''
int main( int argc, char **argv )
{
    int on = atoi( argv[1] );
    assert( madeira_force_builtin_dll( L"msvcrt.dll" ) == on && madeira_force_builtin_dll( L"MSVCRT" ) == on );
    assert( !madeira_force_builtin_dll( L"msvcr71.dll" ) && !madeira_force_builtin_dll( L"binkw32.dll" ) );
    assert( madeira_force_builtin_dll( L"xinput1_3.dll" ) && madeira_force_builtin_dll( L"ucrtbase.dll" ) );
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    c = pathlib.Path(d, "t.c"); c.write_text(prog)
    subprocess.run(["cc", "-D_GNU_SOURCE", "-w", "-o", d + "/t", str(c)], check=True)
    for env, on in (({}, 0), ({"MADEIRA_SYSTEM_MSVCRT": "0"}, 0), ({"MADEIRA_SYSTEM_MSVCRT": "1"}, 1)):
        if subprocess.run([d + "/t", str(on)], env=env).returncode: sys.exit(f"FAIL: {env}")
row = '("MADEIRA_SYSTEM_MSVCRT", "1", "exe:splintercell3.exe steam:13570")'
if row not in (root / "app/Madeira/TestDefaults.swift").read_text(encoding="utf-8"): sys.exit("FAIL: not on for the game")
print("PASS: system-msvcrt")
