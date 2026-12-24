#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""d3d12-initial-pso (madeira-d3d12/src/pe/madeira_d3d12.c): the changed code cut out of the source and run on this host under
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

code = PRE + r"""
typedef int D3D12_COMMAND_LIST_TYPE; enum { D3D12_COMMAND_LIST_TYPE_DIRECT, D3D12_COMMAND_LIST_TYPE_BUNDLE, D3D12_COMMAND_LIST_TYPE_COMPUTE, D3D12_COMMAND_LIST_TYPE_COPY };
typedef struct ID3D12GraphicsCommandList ID3D12GraphicsCommandList; typedef struct ID3D12PipelineState ID3D12PipelineState; typedef struct ID3D12CommandAllocator ID3D12CommandAllocator;
typedef struct ID3D12Device ID3D12Device; typedef int REFIID; enum mad_ck { MC_PSO };
struct mad_pso { int x; }; struct mad_cmd { enum mad_ck kind; union { struct mad_pso *pso; } u; };
struct mad_alloc { LONG recording, refs; UINT64 generation; int type; };
struct mad_list { void *vtbl; LONG refs; const void *iid; const char *name; struct mad_device *device; int type, closed, inflight; struct mad_alloc *alloc; UINT64 recorded_generation;
  unsigned ncmds, nused, ncdata; void *rec_rs[2], *rec_heap; int rec_tab[2], lat_va[2], lat_data[2]; int rp_nres, rp_flags, rp_open; struct mad_cmd cmds[8]; };
static int g_list_vtbl, IID_ID3D12GraphicsCommandList, g_oom;
static int mad_list_type_ok(int t) { return t != 1; }
static int mad_record_type_ok(int t, const char *who) { (void)who; return mad_list_type_ok(t); }
static void mad_list_wait_idle(struct mad_list *l) {} static void mad_list_rings_rewind(struct mad_list *l) {} static void mad_list_fillown_drop(struct mad_list *l) {}
static void ID3D12CommandAllocator_Release(ID3D12CommandAllocator *a) { ((struct mad_alloc *)a)->refs--; } static void ID3D12CommandAllocator_AddRef(ID3D12CommandAllocator *a) { ((struct mad_alloc *)a)->refs++; }
static struct mad_cmd *mad_list_push(struct mad_list *l, enum mad_ck k) { if (g_oom) return NULL; l->cmds[l->ncmds].kind = k; return &l->cmds[l->ncmds++]; }
static HRESULT list_QI(ID3D12GraphicsCommandList *l, REFIID r, void **out) { ((struct mad_list *)l)->refs++; *out = l; return S_OK; }
static void list_Release(ID3D12GraphicsCommandList *l) { ((struct mad_list *)l)->refs--; }
""" + func('mad_initial_pso_on') + func('mad_list_initial_pso') + func('list_Reset') + func('device_CreateCommandList') + r"""
int main(int c, char **v) {
    struct mad_alloc a = {0}; struct mad_pso p = {1}, q = {2}; struct mad_list *l = NULL; int on; g_env = v[1]; on = strcmp(v[1], "0") != 0;
    assert(device_CreateCommandList(NULL, 0, 0, (void *)&a, (void *)&p, 0, (void **)&l) == S_OK);
    assert(l->ncmds == (unsigned)on && (!on || l->cmds[0].u.pso == &p));
    assert(list_Reset((void *)l, (void *)&a, (void *)&q) == E_FAIL && l->ncmds == (unsigned)on);   /* still recording */
    l->closed = 1; assert(list_Reset((void *)l, (void *)&a, (void *)&q) == S_OK && l->ncmds == (unsigned)on && (!on || l->cmds[0].u.pso == &q));
    l->closed = 1; assert(list_Reset((void *)l, (void *)&a, NULL) == S_OK && l->ncmds == 0);
    l->closed = 1; l->type = D3D12_COMMAND_LIST_TYPE_COPY; assert(list_Reset((void *)l, (void *)&a, (void *)&q) == S_OK && l->ncmds == 0);
    puts("ok"); free(l); return 0;
}
"""
for env, what in (('', 'unset: Reset and CreateCommandList record the pipeline state'), ('1', '1: the same'), ('0', '0: ignored, as before')):
    check(what, run(code, env) == ['ok'])
sys.exit(bool(bad))
