#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""d3d12-append-align (madeira-d3d12/src/pe/madeira_d3d12.c): the changed code cut out of the source and run on this host under
ASan/UBSan with stand-ins for Metal and Windows, switch on and off. No GPU, no Wine."""
from pathlib import Path
import re, subprocess, sys, tempfile
src = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(encoding='utf-8')
bad = 0
def check(what, ok):
    global bad
    print(('PASS ' if ok else 'FAIL ') + what); bad += not ok
def func(name):
    m = re.findall(r'^static [^\n;]*\b%s\([^;{]*\) \{\n.*?^\}\n' % name, src, re.S | re.M)
    assert len(m) == 1, name
    return m[0]
def run(code, env=''):
    with tempfile.TemporaryDirectory() as t:
        c = Path(t) / 't.c'; c.write_text(code)
        p = subprocess.run(['clang', '-g', '-w', '-fsanitize=address,undefined', '-fno-sanitize-recover=all', '-o', t + '/t', str(c), '-lm'], capture_output=True, text=True)
        if p.returncode: print(p.stderr[:3000]); return None
        r = subprocess.run([t + '/t', env], capture_output=True, text=True, timeout=60)
        if r.returncode: print(r.stdout[-1000:], r.stderr[-3000:]); return None
        return r.stdout.split()
PRE = '''#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
typedef unsigned UINT, DWORD; typedef uint64_t UINT64; typedef int32_t LONG; typedef int64_t LONG64; typedef uint8_t UINT8; typedef uint16_t UINT16; typedef int HRESULT; typedef int BOOL; typedef uint64_t obj_handle_t;
#define STDMETHODCALLTYPE
#define WINAPI
#define S_OK 0
#define E_FAIL (-1)
#define E_INVALIDARG (-2)
#define E_OUTOFMEMORY (-3)
#define E_NOTIMPL (-4)
#define InterlockedIncrement(p) __sync_add_and_fetch(p, 1)
#define InterlockedDecrement(p) __sync_sub_and_fetch(p, 1)
#define InterlockedExchangeAdd(p, v) __sync_fetch_and_add(p, v)
#define d3d12_log(...) ((void)0)
static const char *g_env = "";
static DWORD GetEnvironmentVariableA(const char *k, char *v, DWORD n) { size_t l = strlen(g_env); (void)k; if (!l) return 0; strcpy(v, g_env); return (DWORD)l; }
'''

line = [l for l in src.splitlines() if 'mad_append_offset(running[slot], bytes)' in l]
check('the DXIL input layout asks it, once', len(line) == 1 and 'D3D12_APPEND_ALIGNED_ELEMENT' in line[0])
code = PRE + func('mad_append_align_on') + func('mad_append_offset') + r"""
int main(int c, char **v) {
    UINT e, k; const UINT sz[] = { 0, 1, 2, 4, 8, 12, 16 }; int on; g_env = v[1]; on = strcmp(v[1], "0") != 0;
    for (e = 0; e < 300; e++) for (k = 0; k < 7; k++) {
        UINT a = on ? (sz[k] ? (sz[k] > 4 ? 4 : sz[k]) : 1) : 4, want = e;
        while (want % a) want++;
        assert(mad_append_offset(e, sz[k]) == want);
    }
    printf("%u\n", mad_append_offset(2, 2)); return 0;
}
"""
for env, want, what in (('', '2', 'unset: R8G8 after R8G8 is at 2'), ('1', '2', '1: the same'), ('0', '4', '0: at 4, as before')):
    check(what, run(code, env) == [want])
sys.exit(bool(bad))
