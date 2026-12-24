#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_D3D12_FENCE_FLAGS: CreateFence makes a fence for D3D12_FENCE_FLAG_SHARED and the other known flags.

Runs device_CreateFence of madeira_d3d12.c, cut out of the source.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
s = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(head, must=1):
    if not must and s.count(head) != 1: return ''
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
code = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STDMETHODCALLTYPE
#define E_NOTIMPL -1
#define E_INVALIDARG -2
#define E_OUTOFMEMORY -3
#define d3d12_log(...) ((void)0)
#define mad_not_supported(...) E_NOTIMPL   /* d3d12-notimpl-names: logs the call, returns this */
#define InitializeCriticalSection(x) ((void)0)
#define InitializeConditionVariable(x) ((void)0)
typedef int HRESULT, REFIID, IID, D3D12_FENCE_FLAGS; typedef unsigned DWORD, UINT; typedef unsigned long long UINT64; typedef struct { int x; } ID3D12Device, ID3D12Fence;
#define D3D12_FENCE_FLAG_NONE 0
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD z) { const char *e = getenv(n); if (!e) return 0; strncpy(v, e, z); return strlen(e); }
struct mad_fence { void *vtbl; int refs; const IID *iid; const char *name; UINT64 value; int lock, cv; void *owner; }; static int g_fence_vtbl; static IID IID_ID3D12Fence;
static HRESULT fence_QI(ID3D12Fence *f, REFIID r, void **o) { ((struct mad_fence *)f)->refs++; *o = f; return 0; }
static void fence_Release(ID3D12Fence *f) { ((struct mad_fence *)f)->refs--; }
''' + func('static int mad_fence_flags_on(void) {', 0) + func('static HRESULT STDMETHODCALLTYPE device_CreateFence(') + r'''
int main(void) {
    int f[] = { 0, 1, 2, 4, 3, 8 }, i;
    for (i = 0; i < 6; i++) { void *o = 0; HRESULT hr = device_CreateFence(0, 9, f[i], 0, &o); printf("%s ", hr ? "refused" : ((struct mad_fence *)o)->value == 9 && ((struct mad_fence *)o)->refs == 1 ? "made" : "bad"); }
    puts(""); return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, want, what in ((None, 'made made made made made refused', 'unset: shared, cross-adapter and non-monitored fences are made, an unknown flag is refused'),
                              ('0', 'made refused refused refused refused refused', '0: only a fence without flags, as before')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_D3D12_FENCE_FLAGS'}
        if value: env['MADEIRA_D3D12_FENCE_FLAGS'] = value
        r = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=60)
        got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
sys.exit(bool(bad))
