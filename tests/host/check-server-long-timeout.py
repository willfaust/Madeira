#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_LONG_TIMEOUT: a very long relative wait does not end at once."""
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

s = read('wine/server/file.h')
code = r"""
#include <stdio.h>
#include <stdlib.h>
typedef long long timeout_t, abstime_t;
""" + re.search(r'#define TIMEOUT_INFINITE.*\n', read('wine/include/wine/server_protocol.h')).group() + r"""
static timeout_t monotonic_time = 123456789;
""" + func(s, 'static inline abstime_t timeout_to_abstime( timeout_t timeout )\n{') + func(s, 'static inline timeout_t abstime_to_timeout( abstime_t abstime )\n{') + r"""
int main(void)
{
    volatile timeout_t low = (timeout_t)0x8000000000000000ull;
    timeout_t left = abstime_to_timeout( timeout_to_abstime( low ) ), second = abstime_to_timeout( timeout_to_abstime( -10000000 ) );
    printf( "%s, %lld, %lld\n", left < -(1ll << 60) ? "waits" : "over at once", second, timeout_to_abstime( 5 ) ); return 0;
}
"""
run(code, ((None, '', 'waits, -10000000, 5', 'unset: the longest wait waits; one second and a fixed time stay the same'),
           ('0', '', 'over at once, -10000000, 5', '0: the longest wait is over at once, as before')), 'MADEIRA_LONG_TIMEOUT', ('-fwrapv',))
sys.exit(bool(bad))
