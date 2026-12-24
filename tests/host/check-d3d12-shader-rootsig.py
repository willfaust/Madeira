#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_D3D12_SHADER_ROOTSIG: a pipeline without a root signature uses the one inside its shaders.

Runs device_CreateGraphicsPipelineState and device_CreateComputePipelineState of madeira_d3d12.c, cut out of the source,
on madeira-d3d12/shaders/canary_ps.dxil, whose bytecode carries a root signature (RTS0), and on a copy without it.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
s = (root / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(head, must=1):
    if not must and s.count(head) != 1: return ''
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
blob = (root / 'madeira-d3d12/shaders/canary_ps.dxil').read_bytes()
assert blob.count(b'RTS0') == 1
arr = lambda n, b: f'static const unsigned char {n}[] = {{{",".join(map(str, b))}}};\n'
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STDMETHODCALLTYPE
#define FAILED(h) ((h) < 0)
#define E_INVALIDARG -1
typedef int HRESULT, LONG, REFIID; typedef unsigned DWORD, UINT, UINT32, ULONG; typedef unsigned long SIZE_T; typedef long long LONG64; typedef struct { int x; } ID3D12Device; typedef struct { int refs; SIZE_T len; } ID3D12RootSignature;
static int IID_ID3D12RootSignature_, made, gone;
#define IID_ID3D12RootSignature IID_ID3D12RootSignature_
#undef REFIID
#define REFIID const int *
typedef struct { const void *pShaderBytecode; SIZE_T BytecodeLength; } D3D12_SHADER_BYTECODE;
typedef struct { ID3D12RootSignature *pRootSignature; D3D12_SHADER_BYTECODE VS, PS, DS, HS, GS; int other; } D3D12_GRAPHICS_PIPELINE_STATE_DESC;
typedef struct { ID3D12RootSignature *pRootSignature; D3D12_SHADER_BYTECODE CS; int other; } D3D12_COMPUTE_PIPELINE_STATE_DESC;
#define d3d12_log(...) ((void)0)
#define InterlockedIncrement(p) (++*(p))
#define InterlockedExchangeAdd64(p, v) (*(p) += (v))
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD z) { const char *e = getenv(n); if (!e) return 0; strncpy(v, e, z); return strlen(e); }
static LONG64 g_pt_gfx, g_pt_cs; static LONG g_pn_gfx, g_pn_cs; static LONG64 mad_qpc(void) { return 0; } static void mad_pso_time_report(const char *w) { }
''' + func('static UINT32 rs_rd(') + func('static const unsigned char *rs_find_chunk(') + r'''
static HRESULT device_CreateRootSignature(ID3D12Device *T, UINT node, const void *b, SIZE_T n, REFIID r, void **o) { ID3D12RootSignature *x = calloc(1, sizeof *x); x->refs = 1; x->len = n; *o = x; made++; return 0; }
static ULONG rootsig_Release(ID3D12RootSignature *r) { if (!--r->refs) gone++; return r->refs; }
''' + func('static int mad_shader_rootsig_on(void) {', 0) + func('static ID3D12RootSignature *mad_shader_rootsig(', 0) + r'''
static HRESULT device_CreateGraphicsPipelineState_impl(ID3D12Device *T, const D3D12_GRAPHICS_PIPELINE_STATE_DESC *d, REFIID r, void **o) { printf("%s", !d->pRootSignature ? "none " : d->pRootSignature->refs == 1 && d->other == 5 && d->VS.pShaderBytecode ? "found " : "bad "); return 0; }
static HRESULT device_CreateComputePipelineState_impl(ID3D12Device *T, const D3D12_COMPUTE_PIPELINE_STATE_DESC *d, REFIID r, void **o) { printf("%s", !d->pRootSignature ? "none " : d->pRootSignature->len == 1 ? "given " : d->pRootSignature->refs == 1 && d->other == 5 ? "found " : "bad "); return 0; }
''' + arr('with', blob) + arr('without', blob.replace(b'RTS0', b'XXXX'))
def wrap(name):
    head = f'static HRESULT STDMETHODCALLTYPE {name}('
    return func(head)
code += wrap('device_CreateGraphicsPipelineState') + wrap('device_CreateComputePipelineState') + r'''
int main(void) {
    D3D12_GRAPHICS_PIPELINE_STATE_DESC g = { 0, { without, sizeof without }, { with, sizeof with } }; D3D12_COMPUTE_PIPELINE_STATE_DESC c = { 0, { with, sizeof with } };
    ID3D12RootSignature mine = { 1, 1 }; g.other = c.other = 5;
    device_CreateGraphicsPipelineState(0, &g, 0, 0); device_CreateComputePipelineState(0, &c, 0, 0);
    c.CS.pShaderBytecode = without; device_CreateComputePipelineState(0, &c, 0, 0);      /* no root signature anywhere: as before */
    c.CS.pShaderBytecode = with; c.pRootSignature = &mine; device_CreateComputePipelineState(0, &c, 0, 0);   /* the game's own wins */
    printf("kept %d\n", made - gone); return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, want, what in ((None, 'found found none given kept 0', "unset: the shaders' own root signature, for draws and for dispatches"),
                              ('0', 'none none none given kept 0', '0: the shaders are converted without one, as before')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_D3D12_SHADER_ROOTSIG'}
        if value: env['MADEIRA_D3D12_SHADER_ROOTSIG'] = value
        r = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=60)
        got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
sys.exit(bool(bad))
