#!/usr/bin/env python3
"""hlsl-vector-types: (int)x and (uint)x of one value keep their own types in shaders compiled at run time.

Builds the wine tree's vkd3d-shader for this computer and compiles small shaders with the switch on and off. Needs gcc or clang and
the parser files a wine/build-arm64ec build makes; prints SKIP without them.
"""
from pathlib import Path
import os, re, subprocess, sys, tempfile

wine = Path(os.environ.get("WINE_SRC", Path(__file__).resolve().parents[2] / "wine"))
vk, sh = wine / "libs/vkd3d", wine / "libs/vkd3d/libs/vkd3d-shader"
gen = wine / "build-arm64ec/libs/vkd3d/libs/vkd3d-shader"
if not (gen / "hlsl.tab.c").exists():
    print("SKIP: no wine/build-arm64ec parser files")
    sys.exit(0)
if "MADEIRA_HLSL_VECTOR_TYPES" not in (sh / "hlsl_codegen.c").read_text():
    sys.exit("FAIL: hlsl_codegen.c has no type test")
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
cc = os.environ.get("CC", "cc")
with tempfile.TemporaryDirectory() as t:
    t = Path(t)
    (t / "driver.c").write_text(DRIVER)
    flags = ["-O1", "-w", "-D_GNU_SOURCE", "-DLIBVKD3D_SHADER_SOURCE", "-DWINE_NO_NAMELESS_EXTENSION", "-D__WINESRC__", "-DWINE_UNIX_LIB",
             "-DHAVE_SYNC_ADD_AND_FETCH=1", "-DHAVE_SYNC_BOOL_COMPARE_AND_SWAP=1", "-DHAVE_STRTOF_L=1"]
    flags += ["-I%s" % p for p in (gen, vk, vk / "include", vk / "include/private", sh, wine / "build-arm64ec/include", wine / "include")]
    units = sorted(sh.glob("*.c")) + sorted(gen.glob("*.c")) + [p for p in sorted((vk / "libs/vkd3d-common").glob("*.c")) if p.name != "blob.c"]
    subprocess.run([cc, *flags, *map(str, units), str(t / "driver.c"), "-o", str(t / "hlsl"), "-lm", "-lpthread"], check=True)

    def run(source, profile, switch):
        env = dict(os.environ, MADEIRA_HLSL_VECTOR_TYPES=switch)
        r = subprocess.run([str(t / "hlsl"), profile], input=source, capture_output=True, text=True, env=env)
        return r.stdout, set(re.findall(r"^\s*(ftoi|ftou|itof|utof) ", r.stdout, re.M)), r.returncode

    head, tail = "float table[8]; float4 main(float4 p:TEXCOORD0):SV_Target { ", "return float4(x, table[y], x, y); }"
    bad = 0
    for profile in ("ps_4_0", "ps_5_0"):
        for body in ("int x=(int)p.x; uint y=(uint)p.x; " + tail, "int x=(int)p.x; uint y=(uint)p.y; " + tail,
                     "uint y=(uint)p.x; int x=(int)p.x; " + tail, "uint x=(uint)p.x; int y=(int)p.x; return float4(x,y,0,1); }"):
            on, off = run(head + body, profile, "1"), run(head + body, profile, "0")
            ok = on[2] == off[2] == 0 and on[1] == {"ftoi", "ftou", "itof", "utof"} and len(off[1]) == 2
            bad += not ok
            print("ok  " if ok else "FAIL", profile, "mixed", sorted(on[1]), "off:", sorted(off[1]))
        for body in ("uint x=(uint)p.x; uint y=(uint)p.y; " + tail, "return p.xyxy * 0.5 + p.zwzw; }", "return table[(uint)p.w].xxxx; }"):
            on, off = run(head + body, profile, "1"), run(head + body, profile, "0")
            ok = on[2] == 0 and on[0] == off[0]
            bad += not ok
            print("ok  " if ok else "FAIL", profile, "same types: unchanged")
print("FAILED: hlsl-vector-types" if bad else "PASS: hlsl-vector-types")
sys.exit(1 if bad else 0)
