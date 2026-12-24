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
@PART@
int main( int argc, char **argv )
{
    static unsigned char buf[300000];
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
    assert sum(" DIFF /" in l or " DIFF " in l and l.startswith("[read-record] #") for l in lines) == 1, out
    assert "#51 " in next(l for l in lines if " DIFF " in l), out
    assert "62 same, 1 DIFF, 1 not read again" in out, out
    assert out.count("end of program") == 1 and "exit code c0000005" in out, out
    assert "FAILED READ tid=014c status=c0000005 got=0 of 4096" in out and "SHORT READ tid=014c status=00000000 got=100 of 4096" in out, out
print("PASS check-read-record")
