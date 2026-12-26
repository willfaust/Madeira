# SPDX-License-Identifier: GPL-3.0-or-later
"""Two pixel shaders with a dynamically indexed array of their own (x0[n]): small (4 registers) and large (16)."""
import pathlib
exec((pathlib.Path(__file__).resolve().parent.parent / 'dxmt-shader-fixes/gen.py').read_text().split('# ps: udiv')[0])
def dcl_temps(n): return [tok(0x68,2),n]
def dcl_in_ps(r,m,interp=1): return [tok(0x62,3,interp<<11)]+dst(V,r,m)
def dcl_out(r,m): return [tok(0x65,3)]+dst(O,r,m)
RET=[tok(0x3e,1)]; MOV=0x36; AND=0x01; X=3
def x(sel_bits,i,comp=None):          # x0[i], or x0[r0.<comp>]
    if comp is None: return [2|sel_bits|(X<<12)|(2<<20),0,i]
    return [2|sel_bits|(X<<12)|(2<<20)|(2<<25),0]+sel(T,0,comp)
D=lambda m: m<<4
S=(1<<2)|(0xE4<<4)
def shader(n):
    c=[tok(0x6a,1)]+dcl_in_ps(0,0xf)+dcl_out(0,0xf)+dcl_temps(1)+[tok(0x69,4),0,n,4]
    c+=ins(AND,dst(T,0,0xf),src(V,0),imm(n-1,n-1,n-1,n-1))
    for i in range(n): c+=ins(MOV,x(D(0xf),i),imm(*[100*i+k for k in range(4)]))
    c+=ins(MOV,x(D(0x5),0,1),src(V,0))                 # x0[r0.y].xz = v0.xz
    c+=ins(MOV,dst(O,0,0xf),x(S,0,0))+RET              # o0 = x0[r0.x]
    return dxbc(0,c,[('A',0,0,1,0,0xf0f)],[('SV_Target',0,0,1,0,0xf)])
open('small.dxbc','wb').write(shader(4)); open('large.dxbc','wb').write(shader(16))
