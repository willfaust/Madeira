#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""hlsl-reversebits: a shader that calls reversebits() compiles at run time, and the answer is right.

Builds the wine tree's vkd3d-shader for this computer (gcc or clang, bison, flex, Wine's generated headers; prints SKIP without them) and compiles small
shaders. Without the fix they stop with E5005 "Function "reversebits" is not defined" (Funkin, 236)."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

wine = Path(os.environ.get("WINE_SRC", Path(__file__).resolve().parents[2] / "wine"))
vk, sh = wine / "libs/vkd3d", wine / "libs/vkd3d/libs/vkd3d-shader"
cc = os.environ.get("CC", "cc")
idl = next((p for p in (wine / "build-arm64ec/include", Path("/usr/include/wine/wine/windows")) if (p / "objidlbase.h").exists()), None)
if not idl:
    print("SKIP: no headers made from Wine's .idl files (wine/build-arm64ec, or Debian's libwine-dev)")
    sys.exit(0)
if not all(shutil.which(p) for p in (cc, "bison", "flex")):
    print("SKIP: needs a C compiler, bison and flex")
    sys.exit(0)
DRIVER = r"""#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "vkd3d_shader.h"
int main(int c,char**v){ static char b[65536]; size_t n=fread(b,1,sizeof b,stdin); char*m=0; int r;
 struct vkd3d_shader_hlsl_source_info h={VKD3D_SHADER_STRUCTURE_TYPE_HLSL_SOURCE_INFO}; struct vkd3d_shader_compile_info i={VKD3D_SHADER_STRUCTURE_TYPE_COMPILE_INFO,&h};
 struct vkd3d_shader_code o={0},t={0}; h.entry_point="main"; h.profile=v[1]; i.source.code=b; i.source.size=n; i.source_type=VKD3D_SHADER_SOURCE_HLSL; i.target_type=VKD3D_SHADER_TARGET_DXBC_TPF; i.log_level=VKD3D_SHADER_LOG_INFO;
 r=vkd3d_shader_compile(&i,&o,&m); if(r<0){printf("FAIL %d %s\n",r,m?m:""); return 1;}
 i.next=0; i.source=o; i.source_type=VKD3D_SHADER_SOURCE_DXBC_TPF; i.target_type=VKD3D_SHADER_TARGET_D3D_ASM;
 r=vkd3d_shader_compile(&i,&t,&m); if(r<0){printf("ASMFAIL %d\n",r);return 1;} fwrite(t.code,1,t.size,stdout); return 0;}
"""
with tempfile.TemporaryDirectory() as t:
    t = Path(t)
    (t / "driver.c").write_text(DRIVER)
    (t / "config.h").write_text('#define PACKAGE_VERSION "test"\n')
    for name in ("hlsl", "preproc"):
        subprocess.run(["bison", "-d", "-o", str(t / f"{name}.tab.c"), str(sh / f"{name}.y")], check=True, stderr=subprocess.DEVNULL)
        subprocess.run(["flex", "-o", str(t / f"{name}.yy.c"), str(sh / f"{name}.l")], check=True)
    flags = ["-O1", "-w", "-D_GNU_SOURCE", "-DLIBVKD3D_SHADER_SOURCE", "-DWINE_NO_NAMELESS_EXTENSION", "-D__WINESRC__", "-DWINE_UNIX_LIB",
             "-DHAVE_SYNC_ADD_AND_FETCH=1", "-DHAVE_SYNC_BOOL_COMPARE_AND_SWAP=1", "-DHAVE_STRTOF_L=1", "-DDXGI_ERROR_ALREADY_EXISTS=0x887a0036"]
    flags += ["-I%s" % p for p in (t, vk, vk / "include", vk / "include/private", sh, idl, wine / "include")]
    units = sorted(sh.glob("*.c")) + sorted(t.glob("*.c")) + [p for p in sorted((vk / "libs/vkd3d-common").glob("*.c")) if p.name != "blob.c"]

    def build(unit):
        obj = t / (unit.name + ".o")
        subprocess.run([cc, *flags, "-c", str(unit), "-o", str(obj)], check=True)
        return str(obj)

    with ThreadPoolExecutor(os.cpu_count()) as pool:
        objects = list(pool.map(build, units))
    subprocess.run([cc, *objects, "-o", str(t / "hlsl"), "-lm", "-lpthread"], check=True)

    def run(source, profile, **env):
        r = subprocess.run([str(t / "hlsl"), profile], input=source, capture_output=True, text=True, env=dict(os.environ, **env))
        return r.returncode, r.stdout

    bad = 0
    def req(ok, what, out=""):
        global bad
        bad += not ok
        print(("ok   " if ok else "FAIL ") + what + ("" if ok else ": " + out.strip()[:300]))

    # The instructions of one shader, run here on whole numbers: reversebits() of a value the compiler cannot know.
    M = 0xffffffff
    def interpret(asm, value):
        regs = {"v0": [value] * 4}
        def read(word, i):
            if word.startswith("l("):
                n = [x.strip() for x in word[2:-1].split(",")]
                return int(n[i if len(n) > 1 else 0], 0) & M
            reg, _, swizzle = word.partition(".")
            swizzle = swizzle or "xyzw"
            return regs[reg]["xyzw".index(swizzle[i if len(swizzle) == 4 else 0])]
        for line in asm.splitlines():
            m = re.match(r"\s*(ushr|ishl|and|or|mov|bfrev|ubfe|bfi)\s+(.*)", line)
            if not m: continue
            words = [w.strip() for w in re.findall(r"l\([^)]*\)|[^,\s]+", m[2])]
            dst, _, mask = words[0].partition(".")
            new = {}
            for c in mask or "xyzw":
                a = [read(w, "xyzw".index(c)) for w in words[1:]]
                new[c] = {"ushr": lambda: a[0] >> (a[1] & 31), "ishl": lambda: a[0] << (a[1] & 31) & M, "and": lambda: a[0] & a[1],
                          "or": lambda: a[0] | a[1], "mov": lambda: a[0]}[m[1]]()
            for c, v in new.items(): regs.setdefault(dst, [0] * 4)["xyzw".index(c)] = v
        return regs["o0"][0]

    for profile in ("ps_4_0", "ps_5_0"):
        code, out = run("uint4 main(nointerpolation uint4 v : A) : SV_Target { return reversebits(v); }", profile)
        want = lambda v: int(f"{v:032b}"[::-1], 2)
        values = (0, 1, 2, 0x80000000, 0x12345678, 0xdeadbeef, M)
        req(code == 0 and all(interpret(out, v) == want(v) for v in values), f"{profile}: reversebits gives the mirrored bits", out)
    for body in ("int", "uint", "uint2", "int3"):
        code, out = run(f"float4 main(uint i : SV_VertexID) : SV_Position {{ {body} a = i; {body} b = reversebits(a); return b.x * 2.3e-10; }}", "vs_5_0")
        req(code == 0, f"vs_5_0: {body} argument compiles", out)
    code, out = run("uint4 main(uint4 v : A) : SV_Target { return reversebits(v); }", "ps_5_0", MADEIRA_HLSL_REVERSEBITS="0")
    req(code and "is not defined" in out, "off switch: the old answer", out)
    code, out = run("float4 main(float4 p : A) : SV_Target { return p * 2; }", "ps_5_0")
    req(code == 0 and "ushr" not in out, "a shader without it is unchanged", out)
print("FAILED: hlsl-reversebits" if bad else "PASS: hlsl-reversebits")
sys.exit(1 if bad else 0)
