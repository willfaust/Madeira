#!/usr/bin/env python3
"""crt-detach-reuse: a C runtime call after DLL_THREAD_DETACH must get fresh thread data, never the freed block.
Runs the real msvcrt_free_tls_mem() and msvcrt_get_thread_data()."""
import pathlib, subprocess, sys, tempfile
root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2])
main = (root / "wine/dlls/msvcrt/main.c").read_text(encoding="utf-8")
thread = (root / "wine/dlls/msvcrt/thread.c").read_text(encoding="utf-8")
def cut(s, a):
    i = s.index(a); return s[i:s.index("\n}\n", i) + 3]
free_mem = cut(main, "static inline void msvcrt_free_tls_mem(void)")
get = cut(thread, "thread_data_t *CDECL msvcrt_get_thread_data(void)")
new = "msvcrt_init_detach_reuse" in main
init = ("static int msvcrt_detach_reuse = 1;\n" + cut(main, "static void msvcrt_init_detach_reuse(void)")) if new else "static void msvcrt_init_detach_reuse(void) {}\n"
prog = r'''
#include <assert.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned int DWORD; typedef wchar_t WCHAR; typedef void *HANDLE;
#define CDECL
#define TRUE 1
#define HEAP_ZERO_MEMORY 8
#define INVALID_HANDLE_VALUE ((HANDLE)-1)
#define LOCALE_FREE 1
#define _RT_THREAD 16
#define _MSVCR_VER 140
#define ARRAY_SIZE(x) (sizeof(x)/sizeof((x)[0]))
typedef struct { int refcount; } locinfo_t;
typedef struct { DWORD tid; HANDLE handle; int random_seed; char *efcvt_buffer, *asctime_buffer, *wasctime_buffer, *strerror_buffer,
    *wcserror_buffer, *time_buffer, *tmpnam_buffer, *wtmpnam_buffer; int locale_flags; locinfo_t *locinfo, *mbcinfo; char cached_locale[8]; void *module; } thread_data_t;
static locinfo_t loc; static struct { locinfo_t *locinfo, *mbcinfo; } locale = { &loc, &loc }, *MSVCRT_locale = &locale;
static void *slot, *dead[8]; static int ndead, frees_twice; static DWORD msvcrt_tls_index, last = 5;
static void *TlsGetValue( DWORD i ) { last = 0; return slot; }
static int TlsSetValue( DWORD i, void *p ) { slot = p; return 1; }
static HANDLE GetProcessHeap(void) { return 0; }
static void *HeapAlloc( HANDLE h, DWORD f, size_t n ) { return calloc( 1, n ); }
static int HeapFree( HANDLE h, DWORD f, void *p )
{
    int i; if (!p) return 1;
    for (i = 0; i < ndead; i++) if (dead[i] == p) { frees_twice++; return 0; }
    memset( p, 0, sizeof(thread_data_t) ); ((thread_data_t *)p)->locinfo = (void *)0x1bffffffffull; dead[ndead++] = p; return 1;
}
static DWORD GetLastError(void) { return last; }
static void SetLastError( DWORD e ) { last = e; }
static DWORD GetCurrentThreadId(void) { return 1; }
static void _amsg_exit( int i ) { abort(); }
static int msvcrt_init_core( int e ) { return 1; }
static void free_locinfo( void *p ) { }
static void free_mbcinfo( void *p ) { }
static DWORD GetEnvironmentVariableW( const WCHAR *n, WCHAR *b, DWORD l ) { const char *e = getenv( "OFF" ); if (!e) return 0; b[0] = e[0]; b[1] = 0; return 1; }
''' + init + free_mem + get + r'''
int main(void)
{
    msvcrt_init_detach_reuse();
    assert( msvcrt_get_thread_data()->locinfo == &loc );
    msvcrt_free_tls_mem();                                    /* DLL_THREAD_DETACH */
    if (msvcrt_get_thread_data()->locinfo != &loc) return 1;  /* getenv() from FEX after it */
    msvcrt_free_tls_mem();
    msvcrt_free_tls_mem();                                    /* nothing left: no double free */
    return frees_twice ? 2 : 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    c = pathlib.Path(d, "t.c"); c.write_text(prog)
    subprocess.run(["cc", "-D_GNU_SOURCE", "-w", "-o", d + "/t", str(c)], check=True)
    if subprocess.run([d + "/t"], env={}).returncode: sys.exit("FAIL: a call after thread detach reads freed thread data")
    if new and subprocess.run([d + "/t"], env={"OFF": "0"}).returncode != 1: sys.exit("FAIL: the off line does nothing")
print("PASS: crt-detach-reuse")
