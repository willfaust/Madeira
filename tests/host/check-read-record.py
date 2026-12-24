#!/usr/bin/env python3
"""read-record: the last overlapped reads of a program are kept and compared with the file when it ends (log only).
Compiles the real functions out of wine/dlls/ntdll/unix/file.c against stubs and runs them.
Run from the Madeira root: python3 tests/host/check-read-record.py"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[2]
s = (root / "wine/dlls/ntdll/unix/file.c").read_text()
term = (root / "build/ntdll-unix/process_ios.c").read_text()
part = s[s.index("#define IOS_RR_COUNT"):]
part = part[:part.index("\n#endif\nNTSTATUS WINAPI NtReadFile(")]
read = s[s.index("NTSTATUS WINAPI NtReadFile("):s.index("NTSTATUS WINAPI NtReadFileScatter(")]
assert read.index("ios_read_record_note(") < read.index("NtQueueApcThread("), "the sum is taken before the program is told"
assert "ios_read_record_dump( exit_code );" in term[term.index("NTSTATUS WINAPI NtTerminateProcess("):][:900]

MAIN = r"""#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <pthread.h>
#include <sys/param.h>
#include <sys/syscall.h>
typedef int BOOL;
#define TRUE 1
#define FALSE 0
typedef unsigned long ULONG_PTR;
#define min(a,b) ((a)<(b)?(a):(b))
#ifndef F_GETPATH            /* Linux stand-in for the Darwin call */
#define F_GETPATH 9999
static int t_fcntl( int fd, int cmd, char *out )
{ char l[64]; ssize_t n; if (cmd != F_GETPATH) return 0; snprintf( l, sizeof(l), "/proc/self/fd/%d", fd ); n = readlink( l, out, MAXPATHLEN - 1 ); if (n <= 0) return -1; out[n] = 0; return 0; }
#define fcntl t_fcntl
#endif
struct teb { void *Peb; }; static struct teb T = { (void *)1 };
static struct teb *NtCurrentTeb(void) { return &T; }
static unsigned GetCurrentThreadId(void) { return 0x14c; }
static size_t virtual_uninterrupted_read_memory( const void *a, void *b, size_t n ) { memcpy( b, a, n ); return n; }
@PART@
int main( int argc, char **argv )
{
    static unsigned char buf[300000], own[3][4096];
    char w[300];
    int i, fd = open( argv[1], O_RDONLY );
    (void)argc;
    if (argv[2][0] == '0') { printf( "%d\n", ios_read_record_on() ); return 0; }
    for (i = 0; i < 70; i++)
    {
        unsigned len = i == 69 ? 200003 : 65536 + i * 8;
        unsigned got = pread( fd, buf, len, i * 100 );
        if (i == 50) buf[12345] ^= 1;                               /* a read that went wrong */
        ios_read_record_note( fd, buf, len, got, 0, i * 100 );
    }
    ios_read_record_note( fd, buf, 4096, 0, 0xc0000005, 0 );        /* a failed one */
    ios_read_record_note( fd, buf, 4096, pread( fd, buf, 100, 0 ), 0, 0 );              /* a short one */
    for (i = 0; i < 3; i++) ios_read_record_note( fd, own[i], 4096, pread( fd, own[i], 4096, 8192 * i ), 0, 8192 * i );
    own[1][77] ^= 1;                                                /* written over after the read */
    printf( "where %d %s\n", ios_read_record_where( (unsigned long)&own[2][16], w, sizeof(w) ), w );
    printf( "nowhere %d\n", ios_read_record_where( 0, w, sizeof(w) ) );
    T.Peb = (void *)2; ios_read_record_dump( 7 );                   /* another program: prints nothing */
    T.Peb = (void *)1; ios_read_record_dump( 0xc0000005 ); ios_read_record_dump( 0 );
    return 0;
}
"""
cc = shutil.which("clang") or shutil.which("cc")
if not cc:
    print("SKIP: no C compiler"); sys.exit(0)
with tempfile.TemporaryDirectory() as d:
    d = Path(d)
    (d / "t.c").write_text(MAIN.replace("@PART@", part))
    (d / "data.xpak").write_bytes(os.urandom(400000))
    subprocess.run([cc, "-Wall", "-Wextra", "-Werror", "-o", d / "t", d / "t.c", "-lpthread"], check=True)

    def run(value, arg):
        env = {k: v for k, v in os.environ.items() if k != "MADEIRA_READ_RECORD"}
        if value is not None: env["MADEIRA_READ_RECORD"] = value
        r = subprocess.run([d / "t", d / "data.xpak", arg], env=env, capture_output=True, text=True, check=True)
        return r.stdout + r.stderr
    assert [run(v, "0").strip() for v in (None, "0", "1")] == ["0", "0", "1"], "off unless 1"
    out = run("1", "1")
    lines = out.splitlines()
    assert sum(" DIFF, " in l and l.startswith("[read-record] #") for l in lines) == 1, out
    assert "#51 " in next(l for l in lines if " DIFF, " in l), out
    assert "62 same, 1 DIFF, 1 not read again, 1 buffers changed since" in out, out
    assert "where 1 read #75+0x10 (4096 of 4096 bytes, status 00000000) = file offset 0x4010 " in out and "nowhere 0" in out, out
    tail = [l for l in lines if l.startswith("[read-record] #7") and "offset=0x" in l][-3:]
    assert [l.split(", buffer now ")[1].split(" /")[0] for l in tail] == ["same", "CHANGED from +0x4d", "same"], tail
    assert ", buffer now reused " in next(l for l in lines if l.startswith("[read-record] #51 ")), out
    assert out.count("end of program") == 1 and "exit code c0000005" in out, out
    assert "FAILED READ tid=014c status=c0000005 got=0 of 4096" in out and "SHORT READ tid=014c status=00000000 got=100 of 4096" in out, out

# The crash-time part (signal_arm64_ios.c): off unless 1, registers and stack values named, pointers followed, 2 faults only.
sig = (root / "build/ntdll-unix/signal_arm64_ios.c").read_text()
fn = sig[sig.index("static void ios_guest_reads("):]
fn = fn[:fn.index("\n}\n") + 3]
assert "ios_guest_reads( context, xrip );" in sig
MAIN2 = r"""#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/mman.h>
typedef int BOOL;
#define ERR(...) printf( __VA_ARGS__ )
typedef struct { uint64_t r[32]; } ucontext_t;
#define REGn_sig(n,c) ((c)->r[n])
static uint8_t *rd;       /* below 512 GB, as on iOS */
static int ios_guest_ctx_read( uint64_t va, void *b, size_t n ) { if (va < 0x10000 || va == 0x500000) return 0; memcpy( b, (void *)(uintptr_t)va, n ); return 1; }
static uint64_t ios_guest_ctx_image( uint64_t va, uint32_t *size ) { *size = 0x1000; return va == 0x140001000 ? 0x140000000 : 0; }
static int ios_guest_ctx_is_call( uint64_t q ) { return q == 0x140001234; }
BOOL ios_read_record_where( unsigned long long p, char *o, size_t n );
BOOL ios_read_record_where( unsigned long long p, char *o, size_t n )
{ unsigned long long b = (uintptr_t)rd; if (p < b || p >= b + 256) return 0; snprintf( o, n, "read #9+0x%llx", p - b ); return 1; }
@FN@
int main(void)
{
    static uint64_t st[0x40]; ucontext_t c; int i;
    memset( &c, 0, sizeof(c) ); 
    rd = mmap( (void *)0x200000000, 0x4000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0 );
    memset( rd, 0xab, 256 );
    c.r[23] = (uintptr_t)st; c.r[21] = (uintptr_t)rd + 8;
    st[2] = 0x140001234; st[3] = (uintptr_t)rd + 32; st[4] = 0x500000; st[5] = st[3];
    ios_guest_reads( &c, 0x1000 );                      /* not in an image: not counted */
    for (i = 0; i < 4; i++) ios_guest_reads( &c, 0x140001000 );
    return 0;
}
"""
with tempfile.TemporaryDirectory() as d:
    d = Path(d)
    (d / "g.c").write_text(MAIN2.replace("@FN@", fn))
    subprocess.run([cc, "-Wall", "-Wextra", "-Werror", "-Wno-sign-compare", "-o", d / "g", d / "g.c"], check=True)
    env = {k: v for k, v in os.environ.items() if k != "MADEIRA_READ_RECORD"}
    off = subprocess.run([d / "g"], env=env, capture_output=True, text=True, check=True).stdout
    on = subprocess.run([d / "g"], env=env | {"MADEIRA_READ_RECORD": "1"}, capture_output=True, text=True, check=True).stdout
    assert off == "", off
    assert on.count("rev=read-record-2") == 2, on
    assert on.count(" r14=") == 2 and "is in read #9+0x8\n" in on and on.count("is in read #9+0x20\n") == 4, on
    assert on.count("+0x40: ab ab ") == 2 and "[rsp+0x178]=0" in on, on      # each pointer once per fault
print("PASS check-read-record")
