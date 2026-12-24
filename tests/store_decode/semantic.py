import subprocess,re,struct
X=lambda i:0x10000+i*0x100; SP=0x70000
def V(i): return bytes((i*16+b+1)&255 for b in range(16))
def G(i,n): return b"\0"*n if i==31 else (X(i)&(2**(8*n)-1)).to_bytes(n,'little')
def cat(*a): return b"".join(a)
M=lambda v:v
tests=[]
def T(asm,ea,data,wb=None): tests.append((asm,ea,data,wb))
T("stp q16, q17, [x11], #32",X(11),cat(V(16),V(17)),X(11)+32)
T("stp q0, q1, [sp, #-32]!",SP-32,cat(V(0),V(1)),SP-32)
T("stp d8, d9, [sp, #64]",SP+64,cat(V(8)[:8],V(9)[:8]))
T("stp s0, s1, [x2, #8]",X(2)+8,cat(V(0)[:4],V(1)[:4]))
T("stnp q0, q1, [x3, #16]",X(3)+16,cat(V(0),V(1)))
T("stp x1, x2, [x3, #-16]!",X(3)-16,cat(G(1,8),G(2,8)),X(3)-16)
T("stp w1, wzr, [x4], #8",X(4),cat(G(1,4),G(31,4)),X(4)+8)
T("str x1, [x2, #8]",X(2)+8,G(1,8))
T("strb w1, [x2, x3]",X(2)+X(3),G(1,1))
T("strh w1, [x2, x3, lsl #1]",X(2)+X(3)*2,G(1,2))
T("str w1, [x2, w3, uxtw #2]",X(2)+X(3)*4,G(1,4))
T("str w1, [x2, w3, sxtw]",X(2)+X(3),G(1,4))
T("str q0, [x2, x3, lsl #4]",X(2)+X(3)*16,V(0))
T("str d1, [x2, #16]",X(2)+16,V(1)[:8])
T("stur q0, [x2, #-3]",X(2)-3,V(0))
T("str xzr, [x2], #8",X(2),G(31,8),X(2)+8)
T("sttr w1, [x2, #4]",X(2)+4,G(1,4))
T("str b1, [x2, #3]",X(2)+3,V(1)[:1])
T("str h1, [sp, #2]",SP+2,V(1)[:2])
T("str x1, [x2, #-8]!",X(2)-8,G(1,8),X(2)-8)
T("st1 {v0.16b, v1.16b}, [x2]",X(2),cat(V(0),V(1)))
T("st1 {v0.4s, v1.4s, v2.4s, v3.4s}, [x2], #64",X(2),cat(V(0),V(1),V(2),V(3)),X(2)+64)
T("st1 {v0.8b}, [x2], x3",X(2),V(0)[:8],X(2)+X(3))
def il(regs,esz,n):
    out=b""
    for i in range(n//esz):
        for r in regs: out+=V(r)[i*esz:(i+1)*esz]
    return out
T("st2 {v0.4s, v1.4s}, [x2]",X(2),il([0,1],4,16))
T("st3 {v0.8b, v1.8b, v2.8b}, [x2]",X(2),il([0,1,2],1,8))
T("st4 {v0.16b, v1.16b, v2.16b, v3.16b}, [x2], #64",X(2),il([0,1,2,3],1,16),X(2)+64)
T("st2 {v5.2d, v6.2d}, [x2]",X(2),il([5,6],8,16))
T("st1 {v31.2d, v0.2d}, [x2]",X(2),cat(V(31),V(0)))
T("st1 {v0.s}[2], [x2]",X(2),V(0)[8:12])
T("st1 {v0.d}[1], [x2], #8",X(2),V(0)[8:16],X(2)+8)
T("st2 {v0.b, v1.b}[5], [x2]",X(2),cat(V(0)[5:6],V(1)[5:6]))
T("st3 {v1.h, v2.h, v3.h}[3], [x2], #6",X(2),cat(V(1)[6:8],V(2)[6:8],V(3)[6:8]),X(2)+6)
T("st4 {v0.d, v1.d, v2.d, v3.d}[1], [x2], x3",X(2),cat(V(0)[8:],V(1)[8:],V(2)[8:],V(3)[8:]),X(2)+X(3))
T("st1 {v2.b}[15], [x2]",X(2),V(2)[15:16])
asm="\n".join(t[0] for t in tests)
open("t.s","w").write(asm+"\n")
subprocess.run("clang --target=aarch64-linux-gnu -c t.s -o t.o && llvm-objcopy -O binary --only-section=.text t.o t.bin",shell=True,check=True)
b=open("t.bin","rb").read(); words=struct.unpack("<%dI"%(len(b)//4),b)
assert len(words)==len(tests)
out=subprocess.run(["./harness"],input="\n".join("%08x"%w for w in words),capture_output=True,text=True).stdout.splitlines()
bad=0
for t,w,o in zip(tests,words,out):
    asm,ea,data,wb=t
    exp="%x %d %s %d %x"%(ea,len(data),data.hex(),1 if wb else 0,wb or 0)
    if o!=exp: bad+=1; print("FAIL",asm,"%08x"%w,"\n  got",o,"\n  exp",exp)
print("semantic cases",len(tests),"fail",bad)
