#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""sbox-start: a wanted address below 4 GB is answered as taken, not as out of memory (env.MADEIRA_LOW_RESERVE_TAKEN), and
QueueUserAPC2's data-context flag is refused (env.MADEIRA_APC_CONTEXT_REFUSE). The rule is cut out of virtual_ios.c and run."""
from pathlib import Path
import shutil, subprocess, sys, tempfile

R = Path(__file__).resolve().parents[2]
src = (R / 'build/ntdll-unix/virtual_ios.c').read_text()
ok = True


def check(what, cond):
    global ok
    print(('PASS ' if cond else 'FAIL ') + what)
    ok = ok and bool(cond)


body = src[src.index('/* low-reserve-taken:begin'):src.index('/* low-reserve-taken:end */')]
fn = src[src.index('static NTSTATUS allocate_virtual_memory( void **ret', src.index('/* low-reserve-taken:end */')):]
fn = fn[:fn.index('\n}\n')]
check('allocate_virtual_memory asks once, after its lock is given back',
      fn.count('ios_low_reserve_taken( status, (ULONG_PTR)*ret, type )') == 1 and
      fn.rindex('server_leave_uninterrupted_section') < fn.index('ios_low_reserve_taken('))
harness = r'''
#include <stdio.h>
#include <stdlib.h>
typedef unsigned long ULONG_PTR;
typedef unsigned int ULONG;
#define MEM_COMMIT 0x1000
#define MEM_RESERVE 0x2000
#define STATUS_NO_MEMORY 0xc0000017
''' + body + r'''
int main(void)
{
    printf( "%d%d%d%d%d%d%d%d", ios_low_reserve_taken( 0xc0000017, 0x40000000, MEM_RESERVE ),
        ios_low_reserve_taken( 0xc0000017, 0x10000, MEM_RESERVE | MEM_COMMIT ),
        ios_low_reserve_taken( 0xc0000017, 0, MEM_RESERVE ), ios_low_reserve_taken( 0xc0000017, 1, MEM_RESERVE ),
        ios_low_reserve_taken( 0xc0000017, 0x100000000ul, MEM_RESERVE ), ios_low_reserve_taken( 0, 0x40000000, MEM_RESERVE ),
        ios_low_reserve_taken( 0xc0000018, 0x40000000, MEM_RESERVE ), ios_low_reserve_taken( 0xc0000017, 0x40000000, MEM_COMMIT ));
    return 0;
}
'''
cc = shutil.which('cc') or shutil.which('clang')
with tempfile.TemporaryDirectory() as d:
    Path(d, 't.c').write_text(harness)
    r = subprocess.run([cc, '-Wall', '-Werror', '-o', d + '/t', d + '/t.c'], capture_output=True, text=True)
    check('the rule compiles', r.returncode == 0)
    if r.returncode:
        print(r.stderr[:1500])
    else:
        run = lambda **e: subprocess.run([d + '/t'], env=e, capture_output=True, text=True).stdout
        check('only a refused reservation between 64 KB and 4 GB changes', run() == '11000000')
        check('off with 0', run(MADEIRA_LOW_RESERVE_TAKEN='0') == '00000000')
thr = (R / 'build/ntdll-unix/thread_ios.c').read_text()
thr = thr[thr.index('NTSTATUS WINAPI NtQueueApcThreadEx2('):]
thr = thr[:thr.index('\n}\n')]
check('the data-context flag is refused before the server is asked',
      0 < thr.index('MADEIRA_APC_CONTEXT_REFUSE') < thr.index('return STATUS_INVALID_PARAMETER') < thr.index('SERVER_START_REQ'))
sys.exit(not ok)
