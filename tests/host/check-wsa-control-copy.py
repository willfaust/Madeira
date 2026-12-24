#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_WSA_CONTROL_COPY: a 32-bit game's buffer for packet details is not written past its end."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, (head, s.count(head))
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
def run(code, cases, name=None, defs=()):
    """cases: (value of the switch or None, argument, wanted output, what it shows)"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        if subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', *defs, '-o', f'{t}/t', f'{t}/t.c', '-lm']).returncode:
            return ok(False, 'the code cut from the source compiles')
        for value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            try:
                r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
                got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode} {r.stdout.strip()}'
            except subprocess.TimeoutExpired: got = 'no end in 60 s'
            ok(got == want, what if got == want else f'{what} (got {got})')

s = read('wine/dlls/ntdll/unix/socket.c')
i = s.index('struct cmsghdr_32'); i = s.rindex('\n', 0, i) + 1
types = s[i:s.index('};', i) + 3]
align = re.search(r'static[^\n]*cmsg_align_32\([^\n]*\n\{.*?\n\}\n', s, re.S).group()
code = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned ULONG, UINT; typedef int INT; typedef size_t SIZE_T;
#define FIXME(...) ((void)0)
#define TRACE(...) ((void)0)
typedef struct { ULONG len; char *buf; } WSABUF; struct afd_wsabuf_32 { ULONG len; char *buf; };
typedef struct { SIZE_T cmsg_len; INT cmsg_level, cmsg_type; } WSACMSGHDR;
#define WSA_CMSG_ALIGN(len) (((len) + sizeof(SIZE_T) - 1) & ~(sizeof(SIZE_T) - 1))
#define afd_guest_ptr(p) (p)
""" + types + align + (func(s, 'static int wsa_control_copy_exact(void)\n{') if 'wsa_control_copy_exact(void)' in s else '') + func(s, 'static int wow64_translate_control( const WSABUF *control64, struct afd_wsabuf_32 *control32 )\n{') + r"""
int main(void)
{
    _Alignas(8) char in[64], out[64]; WSACMSGHDR *h = (void *)in; WSABUF from = { 24, in }; struct afd_wsabuf_32 to; int i, r, n, room[] = { 64, 20 };
    for (n = 0; n < 2; n++)       /* one IP_PKTINFO: 8 bytes, needs 12 + 8 = 20 bytes */
    {
        memset( in, 0x11, sizeof(in) ); memset( out, 0x55, sizeof(out) ); h->cmsg_len = 24; h->cmsg_level = 0; h->cmsg_type = 19;
        to.len = room[n]; to.buf = out; r = wow64_translate_control( &from, &to );
        for (i = 63; i >= 0 && out[i] == 0x55; i--);
        printf( "%s, %u long, %d written; ", r ? "taken" : "refused", to.len, i + 1 );
    }
    printf( "\n" ); return 0;
}
"""
run(code, ((None, '', 'taken, 20 long, 20 written; taken, 20 long, 20 written;', 'unset: 20 bytes for one message, also into a buffer of exactly 20'),
           ('0', '', 'taken, 20 long, 36 written; refused, 0 long, 0 written;', '0: 16 bytes too many, and a refusal, as before')), 'MADEIRA_WSA_CONTROL_COPY')
sys.exit(bool(bad))
