#!/usr/bin/env python3
"""read-delay: the block in NtReadFile that makes an overlapped file read take 1 ms, run with usleep counted.

Python on purpose: it cuts the C block out of the source, as the other checks here do.
"""
import pathlib, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
src = (root / 'wine/dlls/ntdll/unix/file.c').read_text(errors='replace')
head = '        if (async_read && length && !apc)\n        {\n            /* read-delay'
assert src.count(head) == 1
start = src.index(head)
block = src[start:src.index('\n        }\n', start) + 11]
body = src[src.index('NTSTATUS WINAPI NtReadFile( '):]
assert body.index('if (type == FD_TYPE_FILE)') < body.index(head) < body.index('if (type == FD_TYPE_SERIAL && async_read'), 'files only'
C = r'''
#include <stdio.h>
#include <stdlib.h>
static int slept;
#define usleep(us) (slept += (us))
static void rd( int async_read, unsigned length, void *apc )
{
''' + block + r'''
}
int main(void)
{
    int k[4];
    rd( 1, 4096, 0 ); k[0] = slept; rd( 1, 4096, 0 ); k[1] = slept;
    rd( 0, 4096, 0 ); rd( 1, 0, 0 ); k[2] = slept; rd( 1, 4096, &slept ); k[3] = slept;
    printf( "%d %d %d %d\n", k[0], k[1], k[2], k[3] );
    return 0;
}
'''
with tempfile.TemporaryDirectory() as tmp:
    c, exe = pathlib.Path(tmp, 't.c'), pathlib.Path(tmp, 't')
    c.write_text(C)
    subprocess.run(['cc', '-Wall', '-o', exe, c], check=True)
    for value, want in ((None, '0 0 0 0'), ('0', '0 0 0 0'), ('1', '1000 2000 2000 2000')):
        run = subprocess.run([exe], env={'WINE_SIMULATE_ASYNC_READ': value} if value else {}, capture_output=True, text=True, check=True)
        assert run.stdout.strip() == want, (value, run.stdout)
        assert run.stderr.count('[read-delay]') == (value == '1'), run.stderr
print('read-delay: PASS')
