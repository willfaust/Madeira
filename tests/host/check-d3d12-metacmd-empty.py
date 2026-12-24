#!/usr/bin/env python3
"""metacmd-empty: compiles the shipped function and checks both switch states."""
import pathlib, subprocess, tempfile, os
ROOT = pathlib.Path(__file__).resolve().parents[2]
SRC = (ROOT / "madeira-d3d12/src/pe/madeira_d3d12.c").read_text()
body = SRC.split("/* metacmd-empty-test:start */")[1].split("/* metacmd-empty-test:end */")[0]
assert SRC.count("g_device_vtbl.EnumerateMetaCommands ") == 1
assert SRC.index("madeira_fill_ID3D12Device10(&g_device_vtbl)") < SRC.index("g_device_vtbl.EnumerateMetaCommands ")
C = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STDMETHODCALLTYPE
typedef int HRESULT; typedef unsigned UINT, DWORD;
typedef struct { int x; } ID3D12Device10; typedef struct { int g; } D3D12_META_COMMAND_DESC;
#define S_OK 0
#define E_NOTIMPL ((HRESULT)0x80004001)
#define E_INVALIDARG ((HRESULT)0x80070057)
#define d3d12_log printf
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD len) {
    const char *e = getenv(n); if (!e) return 0;
    if (strlen(e) >= len) return strlen(e) + 1;
    strcpy(v, e); return strlen(e);
}
static HRESULT stub_ID3D12Device10_EnumerateMetaCommands(ID3D12Device10 *t, UINT *c, D3D12_META_COMMAND_DESC *d) { return E_NOTIMPL; }
""" + body + r"""
int main(int argc, char **argv) {
    int on = atoi(argv[1]); UINT n = 7; D3D12_META_COMMAND_DESC d = { 5 };
    HRESULT a = device_EnumerateMetaCommands(0, &n, 0);
    if (on ? (a != S_OK || n != 0) : (a != E_NOTIMPL || n != 7)) return 1;
    n = 1; a = device_EnumerateMetaCommands(0, &n, &d);
    if (on ? (a != S_OK || n != 0 || d.g != 5) : (a != E_NOTIMPL || n != 1)) return 2;
    if (device_EnumerateMetaCommands(0, 0, 0) != (on ? E_INVALIDARG : E_NOTIMPL)) return 3;
    return 0;
}
"""
with tempfile.TemporaryDirectory() as t:
    p = pathlib.Path(t); (p / "t.c").write_text(C)
    subprocess.run([os.environ.get("CC", "cc"), "-fsanitize=address,undefined", "-o", str(p / "t"), str(p / "t.c")], check=True)
    for val, on in ((None, 0), ("0", 0), ("1", 1), ("10", 0), ("yes", 0)):
        env = dict(os.environ); env.pop("MADEIRA_D3D12_METACMD_EMPTY", None)
        if val is not None: env["MADEIRA_D3D12_METACMD_EMPTY"] = val
        r = subprocess.run([str(p / "t"), str(on)], env=env, stdout=subprocess.DEVNULL)
        assert r.returncode == 0, (val, r.returncode)
print("PASS check-d3d12-metacmd-empty")
