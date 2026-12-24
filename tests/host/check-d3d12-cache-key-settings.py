#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""d3d12-cache-key-settings (madeira-d3d12/src/pe/madeira_d3d12.c): the changed code cut out of the source and run on this host under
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

a = src.index('            snprintf(g_sc_rt, sizeof g_sc_rt, "vsps-fill'); key = src[a:src.index('            /* The build directory is the converter', a)]
code = PRE + r"""
#undef assert
#define assert(x) do { if (!(x)) { fprintf(stderr, "line %d\n", __LINE__); exit(1); } } while (0)
static const char *S[8]; static int nS;   /* the settings of this run: name=value */
static const char *look(const char *k) { int i; for (i = 0; i < nS; i++) { size_t l = strlen(k); if (!strncmp(S[i], k, l) && S[i][l] == '=') return S[i] + l + 1; } return NULL; }
#define GetEnvironmentVariableA env_a
static DWORD env_a(const char *k, char *v, DWORD n) { const char *s; if (!strcmp(k, "MADEIRA_D3D12_CACHE_KEY_SETTINGS")) { if (!g_env[0]) return 0; strcpy(v, g_env); return strlen(v); } s = look(k); if (!s) return 0; strcpy(v, s); return strlen(v); }
static long long mad_cfg_int_pe(const char *k, long long d) { const char *s = look(k); return s ? atoll(s) : d; }
static int mad_dxbc_slots_pe(void) { const char *s = look("MADEIRA_D3D12_DXBC_SLOTS"); return (s && s[0] == '1'); }   /* build 236: off unless 1 */
static char """ + re.search(r'g_sc_rt\[\d+\]', src)[0] + ';' + func('mad_sc_key_settings_on') + func('mad_env_is_1') + func('mad_env_is_0') + func('mad_sc_key_settings') + r"""
static const char *key(const char *a, const char *b, const char *c, const char *d, const char *e) { static char out[16][128]; static int at; int nobc = 0, agsrt = 0; char *o = out[at++ & 15];
    const char *q[5] = { a, b, c, d, e }; nS = 0; for (int i = 0; i < 5; i++) if (q[i]) S[nS++] = q[i];
    memset(g_sc_rt, 0, sizeof g_sc_rt);
""" + key + r"""
    assert(strlen(g_sc_rt) < sizeof g_sc_rt - 1); strcpy(o, g_sc_rt); return o; }
int main(int c, char **v) {
    const char *none, *k; int on; g_env = v[1]; on = strcmp(v[1], "0") != 0;
    none = key(0, 0, 0, 0, 0); assert(!strcmp(none, "vsps-fill 1, no-bounds-check 0, ags-roundtrip 0, msc 11111"));   /* the identity before: caches kept */
    assert(!strcmp(none, key("dxil-dual-source=0", "ags-rewrite=1", "MADEIRA_MSC_403=0", 0, 0)));
    k = key("dxil-dual-source=1", 0, 0, 0, 0); assert(!strcmp(none, k) == !on);
    assert(!strcmp(k, key("MADEIRA_DXIL_DUAL_SOURCE=1", 0, 0, 0, 0)));          /* the same setting, the same cache */
    assert(!strcmp(none, key("MADEIRA_DXIL_DUAL_SOURCE=1", "dxil-dual-source=0", 0, 0, 0)));   /* the cfg line wins, as in the converter */
    assert(!strcmp(none, key("MADEIRA_MSC_403=1", 0, 0, 0, 0)) == !on); assert(!strcmp(none, key("MADEIRA_D3D12_DXBC_SLOTS=1", 0, 0, 0, 0)) == !on); assert(!strcmp(none, key("MADEIRA_D3D12_DXBC_SLOTS=0", 0, 0, 0, 0)));
    assert(!strcmp(none, key("ags-rewrite=0", 0, 0, 0, 0)) == !on);
    k = key("dxil-dual-source=1", "MADEIRA_MSC_403=1", "MADEIRA_D3D12_DXBC_SLOTS=1", "ags-rewrite=0", "dxbc-register-spaces=1");   /* all of them fit */
    if (on) assert(strstr(k, ",ds,m403,slot1,ags0"));
    puts("ok"); return 0;
}
"""
for env, what in (('', 'unset: each setting has its own cache, none keeps the old one'), ('1', '1: the same'), ('0', '0: one cache, as before')):
    check(what, run(code, env) == ['ok'])
sys.exit(bool(bad))
