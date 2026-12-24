#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_CONNECT_RETRY_FD: a second connect() on a refused socket follows the new kernel socket.

The retry in wine/server/sock.c replaces sock->fd. Runs async_set_fd, cut out of
wine/server/async.c, over counted stand-in objects: the request ends up on the new fd, the old one
is freed exactly once, and setting the same fd again changes nothing. Then checks that the retry
calls it after the swap and before the request is queued.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
asy = (root / 'wine/server/async.c').read_text().replace('\r\n', '\n')
sock = (root / 'wine/server/sock.c').read_text().replace('\r\n', '\n')
a = asy.index('void async_set_fd( struct async *async, struct fd *fd )\n{')
fn = asy[a:asy.index('\n}\n', a) + 3]
prog = r'''
#include <stdlib.h>
struct fd { int refs; }; struct async { struct fd *fd; };
static struct fd *grab_object( struct fd *f ) { if (f->refs <= 0) abort(); f->refs++; return f; }
static void release_object( struct fd *f ) { if (f->refs <= 0) abort(); f->refs--; }
''' + fn + r'''
int main( void )
{
    struct fd a = { 2 }, b = { 1 }; struct async s = { &a };   /* a: sock + request, b: sock */
    release_object( &a );                                      /* drop_kernel_binding: sock lets go of a */
    async_set_fd( &s, &b );
    if (s.fd != &b || a.refs || b.refs != 2) return 1;
    async_set_fd( &s, &b );
    return s.fd != &b || b.refs != 2;
}
'''
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(prog)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    ok(subprocess.run([f'{t}/t']).returncode == 0, 'the request moves to the new fd, counts stay right')
i = sock.index('int bound = sock->bound;')
part = sock[i:sock.index('queue_async( &sock->connect_q, async );', i)]
ok(0 < part.index('drop_kernel_binding( sock, unix_fd );') < part.index('if (on) async_set_fd( async, sock->fd );') < part.index('ret = connect('),
   'the retry follows the swap before it connects again')
sys.exit(bool(bad))
