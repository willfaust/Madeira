#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_D3D12_HEAP_PROPERTIES: ID3D12Resource::GetHeapProperties answers the heap a resource was made in.

Calls the function that madeira_d3d12.c puts in the resource vtable (the generated stub when it puts none), after
running the committed-resource call that records the properties.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
pe = Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe'
s = (pe / 'madeira_d3d12.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
stubs = (pe / 'madeira_d3d12_stubs.h').read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(head, must=1, s=s):
    if not must and s.count(head) != 1: return ''
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
stub = 'stub_ID3D12Resource2_GetHeapProperties'
m = re.search(r'g_res_vtbl\.GetHeapProperties = (?:\(void \*\))?(\w+);', s)
code = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STDMETHODCALLTYPE
#define S_OK 0
#define E_NOTIMPL -1
#define E_INVALIDARG -2
#define SUCCEEDED(h) ((h) >= 0)
#define d3d12_log(...) ((void)0)
#define madeira_d3d12_note_unimplemented(a, b) ((void)0)
#define D3D12_HEAP_TYPE_DEFAULT 1
#define D3D12_RESOURCE_DIMENSION_BUFFER 1
typedef int HRESULT, REFIID; typedef unsigned DWORD, UINT; typedef unsigned long long UINT64;
typedef int D3D12_HEAP_TYPE, D3D12_HEAP_FLAGS, D3D12_RESOURCE_STATES; typedef struct { int x; } D3D12_CLEAR_VALUE, ID3D12Resource2, ID3D12Device;
typedef struct { D3D12_HEAP_TYPE Type; int CPUPageProperty, MemoryPoolPreference; UINT CreationNodeMask, VisibleNodeMask; } D3D12_HEAP_PROPERTIES;
typedef struct { int Dimension; UINT64 Width; int Flags; } D3D12_RESOURCE_DESC;
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD z) { const char *e = getenv(n); if (!e) return 0; strncpy(v, e, z); return strlen(e); }
struct mad_device { int x; };
struct mad_resource { D3D12_HEAP_TYPE heap; UINT64 reserved_bytes; D3D12_HEAP_PROPERTIES hprops; D3D12_HEAP_FLAGS hflags; };
static HRESULT mad_create_resource(struct mad_device *d, D3D12_HEAP_TYPE t, const D3D12_RESOURCE_DESC *desc, REFIID r, void **out) { struct mad_resource *o = calloc(1, sizeof *o); o->heap = t; *out = o; return S_OK; }
''' + func(f'static HRESULT STDMETHODCALLTYPE {stub}(', s=stubs) + func('static int mad_heap_props_on(void) {', 0) + func('static HRESULT STDMETHODCALLTYPE res_GetHeapProperties(', 0) \
 + func('static HRESULT STDMETHODCALLTYPE device_CreateCommittedResource(ID3D12Device *This,') + r'''
static void ask(void *r) {
    D3D12_HEAP_PROPERTIES p; D3D12_HEAP_FLAGS f = 77; HRESULT hr; memset(&p, 0x55, sizeof p);
    hr = ''' + (m.group(1) if m else stub) + r'''(r, &p, &f);
    if (hr) printf("error; "); else printf("type %d page %d pool %d masks %u %u flags %d; ", p.Type, p.CPUPageProperty, p.MemoryPoolPreference, p.CreationNodeMask, p.VisibleNodeMask, f);
}
int main(void) {
    D3D12_HEAP_PROPERTIES hp = { 4, 2, 1, 0, 0 }; D3D12_RESOURCE_DESC d = { 1, 256 }; struct mad_device dev; void *r; struct mad_resource bb = { 1 }, tiled = { 1, 65536 };
    device_CreateCommittedResource((ID3D12Device *)&dev, &hp, 8, &d, 0, 0, 0, &r);
    ask(r); ask(&bb); ask(&tiled); puts(""); return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, want, what in ((None, 'type 4 page 2 pool 1 masks 1 1 flags 8; type 1 page 0 pool 0 masks 1 1 flags 0; error;', 'unset: a custom heap, a back buffer, and none for a reserved resource'),
                              ('0', 'error; error; error;', '0: always an error, as before')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_D3D12_HEAP_PROPERTIES'}
        if value: env['MADEIRA_D3D12_HEAP_PROPERTIES'] = value
        r = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=60)
        got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
sys.exit(bool(bad))
