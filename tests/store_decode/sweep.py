import random,subprocess,re,struct,os
random.seed(7)
N=200000
cands=[]
for _ in range(N):
    w=random.getrandbits(32)
    cls=random.choice([0x0C000000,0x0D000000,0x28000000,0x38000000,0x08000000,0x18000000,None])
    if cls is not None:
        w=(w&0xC0FFFFFF)|cls
        if cls in (0x28000000,0x38000000) and random.random()<.5: w|=1<<26
    cands.append(w)
open("c.bin","wb").write(b"".join(struct.pack("<I",w) for w in cands))
subprocess.run("llvm-objcopy -I binary -O elf64-littleaarch64 --rename-section .data=.text,code,alloc,load,readonly c.bin c.o",shell=True,check=True)
out=subprocess.run(["llvm-objdump","-d","--triple=aarch64","--mattr=+all","--no-show-raw-insn","c.o"],capture_output=True,text=True).stdout
lines={}
for l in out.splitlines():
    m=re.match(r"\s*([0-9a-f]+):\s*(.*)",l)
    if m: lines[int(m.group(1),16)//4]=m.group(2).strip()
open("cands.txt","w").write("\n".join("%08x"%w for w in cands)+"\n")
acc=subprocess.run(["./classify"],stdin=open("cands.txt"),capture_output=True,text=True).stdout.split()
isst=re.compile(r"^(str|strb|strh|stur|sturb|sturh|sttr|sttrb|sttrh|stp|stnp|st1|st2|st3|st4)\s")
bad=0;nst=0
for i,w in enumerate(cands):
    l=lines.get(i,"<none>"); exp=bool(isst.match(l)); nst+=exp
    if exp!=(acc[i]=="1"):
        bad+=1
        if bad<=25: print("MISMATCH %08x dec=%s asm=%s"%(w,acc[i],l))
print("total",N,"stores per llvm",nst,"mismatch",bad)
