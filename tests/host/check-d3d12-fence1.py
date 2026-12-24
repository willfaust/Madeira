#!/usr/bin/env python3
"""d3d12-fence1: compiles the shipped functions and checks the query with the switch on and off."""
import os, pathlib, subprocess, tempfile
ROOT = pathlib.Path(__file__).resolve().parents[2]
SRC = (ROOT / "madeira-d3d12/src/pe/madeira_d3d12.c").read_text()
body = SRC.split("/* d3d12-fence1-test:start */")[1].split("/* d3d12-fence1-test:end */")[0]
assert SRC.index("madeira_fill_ID3D12Fence(&g_fence_vtbl)") < SRC.index("g_fence_vtbl1.GetCreationFlags = fence_GetCreationFlags;")
table = SRC[SRC.index("    ID3D12FenceVtbl v;\n"):].split("} g_fence_vtbl1;")[0]
assert table.count(";") == 2 and "GetCreationFlags" in table   # the new slot comes right after the ID3D12Fence table
C = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STDMETHODCALLTYPE
typedef int HRESULT; typedef unsigned DWORD; typedef int LONG; typedef int GUID; typedef const GUID *REFIID;
typedef int D3D12_FENCE_FLAGS; typedef struct { int x; } ID3D12Fence, ID3D12Fence1;
struct mad_obj { void *vtbl; LONG refs; };
#define S_OK 0
#define E_NOINTERFACE ((HRESULT)0x80004002)
#define D3D12_FENCE_FLAG_NONE 0
#define IsEqualGUID(a, b) (*(a) == *(b))
#define InterlockedIncrement(p) (++*(p))
static const GUID IID_ID3D12Fence = 1, IID_ID3D12Fence1 = 2;
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD len) {
    const char *e = getenv(n); if (!e) return 0;
    if (strlen(e) >= len) return strlen(e) + 1;
    strcpy(v, e); return strlen(e);
}
static HRESULT mad_qi(struct mad_obj *o, REFIID riid, void **out, int child) {
    if (!out) return -1;
    *out = 0; if (*riid != IID_ID3D12Fence) return E_NOINTERFACE;
    o->refs++; *out = o; return S_OK;
}
""" + body + r"""
int main(int argc, char **argv) {
    int on = atoi(argv[1]); struct mad_obj o = { 0, 1 }; void *out = &on; GUID other = 9;
    if (fence_QI((void *)&o, &IID_ID3D12Fence, &out) != S_OK || out != &o || o.refs != 2) return 1;
    HRESULT hr = fence_QI((void *)&o, &IID_ID3D12Fence1, &out);
    if (on ? (hr != S_OK || out != &o || o.refs != 3) : (hr != E_NOINTERFACE || out || o.refs != 2)) return 2;
    int refs = o.refs;
    if (fence_QI((void *)&o, &other, &out) != E_NOINTERFACE || out || o.refs != refs) return 3;
    if (fence_QI((void *)&o, &IID_ID3D12Fence1, 0) != -1 || o.refs != refs) return 4;
    return fence_GetCreationFlags((void *)&o) != D3D12_FENCE_FLAG_NONE ? 5 : 0;
}
"""
with tempfile.TemporaryDirectory() as t:
    p = pathlib.Path(t); (p / "t.c").write_text(C)
    subprocess.run([os.environ.get("CC", "cc"), "-fsanitize=address,undefined", "-o", str(p / "t"), str(p / "t.c")], check=True)
    for val, on in ((None, 0), ("0", 0), ("1", 1), ("11", 0)):
        env = dict(os.environ); env.pop("MADEIRA_D3D12_FENCE1", None)
        if val is not None: env["MADEIRA_D3D12_FENCE1"] = val
        r = subprocess.run([str(p / "t"), str(on)], env=env)
        assert r.returncode == 0, (val, r.returncode)
print("PASS check-d3d12-fence1")
