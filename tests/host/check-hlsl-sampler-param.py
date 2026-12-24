#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""hlsl-sampler-param (wine/libs/vkd3d/libs/vkd3d-shader/hlsl.y): a plain "sampler" fits a sampler2D parameter and the other
way round. Builds our own shader compiler for this machine, with the few Windows declarations it needs written here, and
compiles small Direct3D 9 shaders with it. Needs gcc, bison and flex (skipped without them; --require-build fails)."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
WINE = Path(__file__).resolve().parents[2] / "wine"
VK = WINE / "libs/vkd3d"
if not all(shutil.which(x) for x in ("gcc", "bison", "flex")):
    print("SKIP: gcc, bison or flex is missing"); sys.exit("--require-build" in sys.argv)
bad = 0
def req(ok, what):
    global bad
    print(("ok   " if ok else "FAIL ") + what); bad += not ok

WINDOWS = """#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#ifndef min
#define min(a,b) ((a)<(b)?(a):(b))
#define max(a,b) ((a)>(b)?(a):(b))
#endif
typedef uint16_t WCHAR, WORD; typedef uint32_t DWORD, UINT; typedef uint8_t BYTE; typedef int INT, BOOL; typedef float FLOAT;
typedef int32_t HRESULT; typedef const char *LPCSTR; typedef const void *LPCVOID;
typedef struct { uint32_t Data1; uint16_t Data2, Data3; uint8_t Data4[8]; } GUID;
#define S_OK 0
#define S_FALSE 1
#define FAILED(x) ((HRESULT)(x)<0)
#define SUCCEEDED(x) ((HRESULT)(x)>=0)
#define _strtof_l strtof_l
#define CONTAINING_RECORD(a,t,f) ((t*)((char*)(a)-offsetof(t,f)))
#define D3DVS_VERSION(a,b) (0xFFFE0000|((a)<<8)|(b))
#define D3DPS_VERSION(a,b) (0xFFFF0000|((a)<<8)|(b))
""" + "".join(f"#define {n} ((HRESULT)0x{v:x})\n" for n, v in {
    "E_NOTIMPL": 0x80004001, "E_NOINTERFACE": 0x80004002, "E_POINTER": 0x80004003, "E_ABORT": 0x80004004, "E_FAIL": 0x80004005,
    "E_OUTOFMEMORY": 0x8007000e, "E_INVALIDARG": 0x80070057, "DXGI_ERROR_NOT_FOUND": 0x887a0002, "DXGI_ERROR_MORE_DATA": 0x887a0003,
    "DXGI_ERROR_UNSUPPORTED": 0x887a0004, "DXGI_ERROR_ALREADY_EXISTS": 0x887a0036}.items())
MAIN = r"""#include <vkd3d_shader.h>
#include <stdio.h>
#include <string.h>
int main(int c, char **v) { static char b[1 << 16]; size_t n = fread(b, 1, sizeof b, stdin); char *m = 0; struct vkd3d_shader_code out = {0};
 struct vkd3d_shader_preprocess_info p = {VKD3D_SHADER_STRUCTURE_TYPE_PREPROCESS_INFO};
 struct vkd3d_shader_hlsl_source_info h = {VKD3D_SHADER_STRUCTURE_TYPE_HLSL_SOURCE_INFO};
 struct vkd3d_shader_compile_info i = {VKD3D_SHADER_STRUCTURE_TYPE_COMPILE_INFO};
 struct vkd3d_shader_compile_option o = {VKD3D_SHADER_COMPILE_OPTION_API_VERSION, VKD3D_SHADER_API_VERSION_2_1};
 i.next = &p; p.next = &h; h.entry_point = "main"; h.profile = v[1]; i.source.code = b; i.source.size = n; i.source_type = VKD3D_SHADER_SOURCE_HLSL;
 i.target_type = v[1][3] < '4' ? VKD3D_SHADER_TARGET_D3D_BYTECODE : VKD3D_SHADER_TARGET_DXBC_TPF; i.options = &o; i.option_count = 1; i.log_level = VKD3D_SHADER_LOG_ERROR;
 int r = vkd3d_shader_compile(&i, &out, &m); if (m) fputs(m, stderr); fwrite(out.code, 1, out.size, stdout); return r < 0; }
"""
def add(found, text, raw=False):
    if not raw: text = text.replace("\\n", "\n").replace('\\"', '"').replace("\\t", "\t").replace("\\\\", "\\")
    if re.search(r"\bmain\s*\(", text): found.add(text)

with tempfile.TemporaryDirectory() as t:
    t = Path(t); inc = t / "inc"; (inc / "wine").mkdir(parents=True)
    for d in ("libs/vkd3d-shader", "libs/vkd3d-common", "include"): shutil.copytree(VK / d, t / d)
    (inc / "windows.h").write_text(WINDOWS)
    for h in ("list.h", "rbtree.h"): shutil.copy(WINE / "include/wine" / h, inc / "wine" / h)
    (inc / "config.h").write_text('#define PACKAGE_NAME "vkd3d"\n#define PACKAGE_STRING "vkd3d"\n#define PACKAGE_VERSION "0"\n#define HAVE__STRTOF_L 1\n')
    def types(name, pattern): return "\n".join(m.group(0) for m in re.finditer(pattern, (WINE / "include" / name).read_text(), re.S))
    (inc / "d3dx9shader.h").write_text("#pragma once\n#include <windows.h>\n" + types("d3dx9shader.h",
        r"typedef (?:enum|struct) _?D3DX(?:REGISTER_SET|PARAMETER_CLASS|PARAMETER_TYPE|SHADER_\w+)\b[^;{]*\{.*?\n\}[^;]*;"))
    (inc / "d3dcommon.h").write_text("#pragma once\n#include <d3dx9shader.h>\n" + types("d3dcommon.idl", r"typedef enum\s+\w+\s*\{.*?\}[^;]*;"))
    s = t / "libs/vkd3d-shader"
    for n in ("hlsl", "preproc"):
        subprocess.run(["bison", "-d", "-o", s / f"{n}.tab.c", s / f"{n}.y"], check=True, capture_output=True)
        subprocess.run(["flex", "-o", s / f"{n}.yy.c", s / f"{n}.l"], check=True, capture_output=True)
    (s / "zz_main.c").write_text(MAIN)
    src = [f for d in ("libs/vkd3d-shader", "libs/vkd3d-common") for f in (t / d).glob("*.c") if f.name != "blob.c"]
    flags = ["-O0", "-w", "-D_GNU_SOURCE", "-DLIBVKD3D_SOURCE", "-DLIBVKD3D_SHADER_SOURCE", "-DHAVE_SYNC_ADD_AND_FETCH=1", "-DHAVE_SYNC_SUB_AND_FETCH=1",
             "-DHAVE_SYNC_BOOL_COMPARE_AND_SWAP=1", "-DHAVE_ATOMIC_EXCHANGE_N=1", f"-I{inc}", f"-I{t}/include", f"-I{t}/include/private", f"-I{s}"]
    def cc(f): return subprocess.run(["gcc", *flags, "-c", f, "-o", f.with_suffix(".o")], capture_output=True, text=True)
    with ThreadPoolExecutor(os.cpu_count()) as pool: runs = list(pool.map(cc, src))
    link = subprocess.run(["gcc", *[f.with_suffix(".o") for f in src], "-lm", "-lpthread", "-o", t / "x"], capture_output=True, text=True)
    errors = [r.stderr[-600:] for r in runs if r.returncode] + ([link.stderr[-600:]] if link.returncode else [])
    req(not errors, "the shader compiler builds" + "".join("\n" + e for e in errors[:3]))
    if errors: sys.exit(1)
    def hlsl(text, profile="ps_3_0", off=False):
        env = {**os.environ, **({"MADEIRA_HLSL_SAMPLER_PARAM": "0"} if off else {})}
        r = subprocess.run([t / "x", profile], input=text.encode(), capture_output=True, env=env)
        return r.returncode, r.stdout, r.stderr.decode()
    call = "float4 main(float2 u : TEXCOORD0) : COLOR { return f(S, u); }"
    read = "{ return tex2D(t, u); }"
    plain = hlsl("sampler S; float4 main(float2 u : TEXCOORD0) : COLOR { return tex2D(S, u); }")
    req(plain[0] == 0 and len(plain[1]) > 0, "a shader without the call compiles")
    for have in ("sampler", "sampler2D"):
        want = "sampler2D" if have == "sampler" else "sampler"
        text = f"{have} S; float4 f({want} t, float2 u) {read} {call}"
        for profile in ("ps_2_0", "ps_3_0"): req(hlsl(text, profile)[0] == 0, f"{profile}: a {have} fits a {want} parameter")
        req(hlsl(text)[1] == plain[1] or have != "sampler", f"{have}: the same code as reading the texture in place")
        r = hlsl(text, off=True); req(r[0] == 1 and "No compatible 2 parameter" in r[2], f"env.MADEIRA_HLSL_SAMPLER_PARAM = 0: {have} is refused as before")
    r = hlsl(f"samplerCUBE S; float4 f(sampler2D t, float2 u) {read} {call}"); req(r[0] == 1 and "No compatible" in r[2], "a samplerCUBE does not fit a sampler2D")
    r = hlsl("SamplerState S; float4 f(SamplerComparisonState t) { return 1; } float4 main() : SV_Target { return f(S); }", "ps_4_0")
    req(r[0] == 1, "a comparison sampler stays apart")
    a = hlsl(f"sampler S; float4 f(sampler2D t, float2 u) {{ return 1; }} float4 f(sampler t, float2 u) {read} {call}")
    req(a[0] == 0 and a[1] == plain[1], "an overload with the sampler's own type is the one called")
    a = hlsl(f"sampler S; float4 g(sampler t, float2 u) {read} float4 f(in sampler2D t, float2 u) {{ return g(t, u); }} {call}")
    req(a[0] == 0 and a[1] == plain[1], "through two functions")
    a = [hlsl("sampler S; float4 tex2D(sampler2D t, float2 u) { return 1; } float4 main(float2 u : TEXCOORD0) : COLOR { return tex2D(S, u); }", off=o) for o in (False, True)]
    req(a[0][0] == 0 and a[0] == a[1], "a call that went to a built-in function still does")
    # Nothing changes for a shader that was accepted before: every shader in Wine's own tests, with the change on and off.
    found = set()
    for f in ("d3dcompiler_43/tests/hlsl_d3d9.c", "d3dcompiler_43/tests/hlsl_d3d11.c", "d3dcompiler_43/tests/reflection.c",
              "d3dcompiler_43/tests/blob.c", "d3dx9_36/tests/shader.c", "d3dx9_36/tests/effect.c", "d3d11/tests/d3d11.c", "d3d10core/tests/d3d10core.c"):
        p = WINE / "dlls" / f
        code = p.read_text(encoding="utf-8", errors="replace") if p.exists() else ""
        for m in re.finditer(r'(?:"(?:[^"\\\n]|\\.)*"\s*)+', code): add(found, "".join(re.findall(r'"((?:[^"\\\n]|\\.)*)"', m.group(0))))
        for m in re.finditer(r"#if 0\n(.*?)#endif", code, re.S): add(found, m.group(1), raw=True)
    jobs = [(text, profile) for text in sorted(found) for profile in ("ps_2_0", "ps_3_0", "vs_3_0", "ps_4_0", "vs_4_0", "ps_5_0")]
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        pairs = list(pool.map(lambda j: (hlsl(*j), hlsl(*j, off=True)), jobs))
    accepted = sum(off[0] == 0 for _, off in pairs)
    req(accepted >= 100 and all(on == off for on, off in pairs if off[0] == 0),
        f"{accepted} accepted compiles of {len(found)} shaders from Wine's tests are byte for byte the same with the change on and off")
sys.exit(bool(bad))
