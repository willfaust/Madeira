#!/usr/bin/env python3
"""pc-header-pool: RtlPcToFileHeader must find the image of a JIT pool address.

Compiles the function (and its helpers) out of wine/dlls/ntdll/loader.c with stubs for the loader list
and the pool map, then replays CloverPit's throw: a Wine library's ThrowInfo at a pool address."""
import pathlib, re, subprocess, sys, tempfile

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2])
src = (root / "wine/dlls/ntdll/loader.c").read_text(encoding="utf-8", errors="replace")
end = src.index("PVOID WINAPI RtlPcToFileHeader(")
end = src.index("\n}\n", end) + 3
start = src.index(" * RtlAddFunctionTable (xcl's Xbox titles)")
start = src.rindex("#ifndef __i386__", 0, start)
body = src[start:end]

stub = r'''
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
typedef int32_t LONG; typedef int BOOL; typedef void *PVOID; typedef uintptr_t ULONG_PTR; typedef wchar_t WCHAR;
typedef struct { unsigned short Length, MaximumLength; const WCHAR *Buffer; } CUS;
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
typedef struct { PVOID DllBase; } LDR_DATA_TABLE_ENTRY;
#define WINAPI
#define RTL_CONSTANT_STRING(s) { sizeof(s) - sizeof(WCHAR), sizeof(s), (WCHAR *)s }
static int hits_logged, depth;
#define ERR(...) (hits_logged++, printf( __VA_ARGS__ ))
static int loader_section;
static void RtlEnterCriticalSection( int *s ) { depth++; }
static void RtlLeaveCriticalSection( int *s ) { depth--; }
static LONG InterlockedCompareExchange( LONG *p, LONG v, LONG c ) { LONG o = *p; if (o == c) *p = v; return o; }
static LONG InterlockedIncrement( LONG *p ) { return ++*p; }
static int RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{
    char name[64]; const char *s; size_t i;
    for (i = 0; i < n->Length / sizeof(WCHAR); i++) name[i] = (char)n->Buffer[i];
    name[i] = 0;
    if (!(s = getenv( name ))) return -1;
    for (i = 0; s[i] && i < 3; i++) v->Buffer[i] = s[i];
    v->Length = i * sizeof(WCHAR);
    return 0;
}
/* CloverPit, log C04A33EE: concrt140.dll at 0x73fdd50000 (the pool address is made up). */
#define PE_BASE 0x73fdd50000ull
#define POOL    0x15fed4000ull
#define SIZE    0xa0000ull
static LDR_DATA_TABLE_ENTRY concrt = { (void *)PE_BASE };
static int LdrFindEntryForAddress( const void *a, LDR_DATA_TABLE_ENTRY **m )
{
    uintptr_t p = (uintptr_t)a;
    if (p >= PE_BASE && p < PE_BASE + SIZE) { *m = &concrt; return 0; }
    return 0x8000001a;
}
void *xlate_ios_jit_rev( void *a )
{
    uintptr_t p = (uintptr_t)a;
    return (p >= POOL && p < POOL + SIZE) ? (void *)(p - POOL + PE_BASE) : a;
}
ULONG_PTR madeira_dyntable_image_base( ULONG_PTR pc ) { return pc == 0x64914 ? 0x7000000000ull : 0; }
'''
main = r'''
int main( int argc, char **argv )
{
    int on = argc < 2; void *b; int bad = 0;
#define T(pc, want) do { void *r = RtlPcToFileHeader( (void *)(uintptr_t)(pc), &b ); \
        if (r != (void *)(uintptr_t)(want) || b != r) { printf( "FAIL %#llx -> %p want %#llx\n", (unsigned long long)(pc), r, (unsigned long long)(want) ); bad = 1; } } while (0)
    T( POOL + 0x152d0, on ? PE_BASE : 0 );    /* the ThrowInfo as the library passes it */
    if (on && (uintptr_t)b + 0x152c4 != PE_BASE + 0x152c4) bad = 1;
    T( PE_BASE + 0x152d0, PE_BASE );          /* a game's own throw: as before */
    T( 0, 0 );
    T( 0x140001000ull, 0 );                   /* in no image: still nothing */
    T( 0x64914, 0x7000000000ull );            /* pc-header-dyntable keeps working */
    if (depth) { printf( "FAIL lock depth %d\n", depth ); bad = 1; }
    return bad;
}
'''
with tempfile.TemporaryDirectory() as d:
    c = pathlib.Path(d, "t.c"); exe = pathlib.Path(d, "t")
    c.write_text(stub + body + main)
    cc = subprocess.run(["cc", "-D__aarch64__", "-Wno-everything", "-o", str(exe), str(c)], capture_output=True, text=True)
    if cc.returncode: cc = subprocess.run(["cc", "-D__aarch64__", "-w", "-fno-builtin", "-o", str(exe), str(c)], capture_output=True, text=True)
    if cc.returncode: sys.exit("FAIL: compile\n" + cc.stderr[-3000:])
    for args, env in (([], {}), (["off"], {"MADEIRA_PC_HEADER_POOL": "0"})):
        r = subprocess.run([str(exe), *args], env=env, capture_output=True, text=True)
        print(r.stdout, end="")
        if r.returncode: sys.exit("FAIL: pc-header-pool " + ("off" if args else "on"))
print("PASS: pc-header-pool")
