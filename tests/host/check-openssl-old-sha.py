#!/usr/bin/env python3
"""openssl-old-sha: on by default, a player's own value is kept, 0 takes ours away again."""
import subprocess, tempfile
from pathlib import Path
s = (Path(__file__).resolve().parents[2] / 'app/Madeira/WineProcessBridge.m').read_text()
i = s.index('static const char shaOff[]')
block = s[s.rindex('{', 0, i):]
depth = 0
for n, c in enumerate(block):
    depth += (c == '{') - (c == '}')
    if not depth: block = block[:n + 1]; break
assert s.index('static const char shaOff[]') > s.index('[madeira-env] game %s=%s'), 'after the game lines'
C = '#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include <assert.h>\nstatic void f(void) ' + block + '''
static const char *v(void) { return getenv("OPENSSL_ia32cap"); }
int main(void) {
    f(); assert(!strcmp(v(), ":~0x20000000"));
    setenv("MADEIRA_OPENSSL_OLD_SHA", "0", 1); f(); assert(!v());
    setenv("OPENSSL_ia32cap", "0x1", 1); f(); assert(!strcmp(v(), "0x1"));
    unsetenv("MADEIRA_OPENSSL_OLD_SHA"); f(); assert(!strcmp(v(), "0x1"));
    return 0;
}'''
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 't.c').write_text(C)
    subprocess.run(['cc', '-Wall', d + '/t.c', '-o', d + '/t'], check=True)
    subprocess.run([d + '/t'], check=True, stderr=subprocess.DEVNULL)
print('PASS: openssl-old-sha')
