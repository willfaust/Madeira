import struct,sys
def tok(op,n,ex=0): return op|ex|((n)<<24)
F=lambda f: struct.unpack('<I',struct.pack('<f',f))[0]
def reg(t,i,sel,idx=1): return [2|sel|(t<<12)|(idx<<20),i]          # 4-component
def dst(t,i,m): return reg(t,i,m<<4)
def src(t,i,sw=0xE4): return reg(t,i,(1<<2)|(sw<<4))
def sel(t,i,c): return reg(t,i,(2<<2)|(c<<4))
def imm(*v): return [2|(1<<2)|(0xE4<<4)|(4<<12)]+list(v)
def ins(op,*o,ex=0):
    b=[x for p in o for x in p]; return [tok(op,1+len(b),ex)]+b
def sig(es):  # name,idx,sysval,type,reg,mask
    out=struct.pack('<II',len(es),8); off=8+24*len(es); names=b''
    for n,i,sv,ty,r,m in es:
        out+=struct.pack('<IIIIII',off+len(names),i,sv,ty,r,m); names+=n.encode()+b'\0'
    while len(names)%4: names+=b'\0'
    return out+names
def dxbc(ptype,code,isg,osg,extra=[]):
    sh=[ptype<<16|0x50,len(code)+2]+code
    ch=[(b'ISGN',sig(isg)),(b'OSGN',sig(osg)),(b'SHEX',struct.pack('<%dI'%len(sh),*sh))]+extra
    pos=32+4*len(ch); offs=[];body=b''
    for n,d in ch: offs.append(pos+len(body)); body+=n+struct.pack('<I',len(d))+d
    return b'DXBC'+b'\0'*16+struct.pack('<III',1,pos+len(body),len(ch))+struct.pack('<%dI'%len(ch),*offs)+body
T,V,O=0,1,2
# ps: udiv r0.y, r0.z, (100,100,100,100), (7,7,7,7) with v0 as uint
def dcl_temps(n): return [tok(0x68,2),n]
def dcl_in_ps(r,m,interp=1): return [tok(0x62,3,interp<<11)]+dst(V,r,m)
def dcl_out(r,m): return [tok(0x65,3)]+dst(O,r,m)
RET=[tok(0x3e,1)]
UDIV=0x4e; MOV=0x36; CALLC=0x05; LABEL=0x2c; ITOF=0x2b;UTOF=0x56
isg=[('A',0,0,1,0,0xf0f)]; osg=[('SV_Target',0,0,3,0,0xf)]
code=[tok(0x6a,1)]+dcl_in_ps(0,0xf)+dcl_out(0,0xf)+dcl_temps(1)+ins(UDIV,dst(T,0,2),dst(T,0,4),src(V,0,0x00),src(V,0,0x55))+ins(MOV,dst(O,0,0xf),src(T,0,0x99|0))+RET
open('udiv.dxbc','wb').write(dxbc(0,code,isg,osg))
lab=[1|(10<<12)|(1<<20),0]   # label operand: type LABEL=10? 1 component, 1D index
lab=[(10<<12)|(1<<20),0]
code=[tok(0x6a,1)]+dcl_in_ps(0,0xf)+dcl_out(0,0xf)+dcl_temps(1)+ins(MOV,dst(T,0,0xf),imm(0,0,0,0))+ins(CALLC,sel(V,0,0),lab,ex=1<<18)+ins(MOV,dst(O,0,0xf),src(T,0))+RET+ins(LABEL,lab)+ins(MOV,dst(T,0,0xf),imm(F(1),F(1),F(1),F(1)))+RET
open('callc.dxbc','wb').write(dxbc(0,code,isg,osg))
# vs: clip distances 0 and 1 sharing o1
SIV=0x67
def dcl_siv(r,m,n): return [tok(SIV,4)]+dst(O,r,m)+[n]
code=[tok(0x6a,1)]+[tok(0x5f,3)]+dst(V,0,0xf)+dcl_siv(0,0xf,1)+dcl_siv(1,3,2)+dcl_siv(1,0xc,2)+ins(MOV,dst(O,0,0xf),src(V,0))+ins(MOV,dst(O,1,0xf),src(V,0))+RET
open('clip.dxbc','wb').write(dxbc(1,code,[('P',0,0,3,0,0xf0f)],[('SV_Position',0,1,3,0,0xf),('SV_ClipDistance',0,2,3,1,0xc03),('SV_ClipDistance',1,2,3,1,0x30c)]))
