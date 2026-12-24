#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""msvcp-exit-thunks: in the second copies of our ARM64EC msvcp DLLs (msvcp*-optin.dll) no import stub names the image base as
its exit thunk, and the DLLs every game gets are not touched.

The DLLs exist after build/wine-pe/build-optin-dlls.sh; without them only the sources are checked. Another folder can be
given as the argument.
"""
from pathlib import Path
import struct, sys

folder = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[2] / "app/Madeira/arm64ec-windows"
NAMES = ["msvcp%d-optin.dll" % v for v in (60, 80, 90, 100, 110, 120, 140)]


class PE:
    def __init__(s,d):
        s.d=d; e=struct.unpack_from('<I',d,60)[0]; s.machine=struct.unpack_from('<H',d,e+4)[0]; n=struct.unpack_from('<H',d,e+6)[0]; o=struct.unpack_from('<H',d,e+20)[0]
        s.opt=e+24; s.pp=struct.unpack_from('<H',d,s.opt)[0]==0x20b; s.base=struct.unpack_from('<Q',d,s.opt+24)[0]
        k=struct.unpack_from('<I',d,s.opt+108)[0]; s.dd=[struct.unpack_from('<II',d,s.opt+112+8*i) for i in range(k)]
        s.sec=[struct.unpack_from('<IIII',d,s.opt+o+40*i+8) for i in range(n)]
        s.x=[struct.unpack_from('<I',d,s.opt+o+40*i+36)[0]&0x20000000 for i in range(n)]
    def off(s,r):
        for vs,va,rs,ro in s.sec:
            if va<=r<va+max(vs,rs) and r-va<rs: return ro+r-va
        return None
def adrp(pc,i):
    p=((i>>5)&0x7ffff)*4+((i>>29)&3); p-=(p>>20)<<21
    return (pc&~4095)+p*4096
def names(pe):
    st,sz=pe.dd[1]; out={}
    if not st: return out
    r=st
    while True:
        o=pe.off(r)
        if o is None: break
        l,_,_,nm,f=struct.unpack_from('<5I',pe.d,o)
        if not f: break
        dn=pe.d[pe.off(nm):pe.off(nm)+64].split(b'\0')[0].decode('latin1'); k=0
        while True:
            q=struct.unpack_from('<Q',pe.d,pe.off((l or f)+k))[0]
            if not q: break
            if not q>>63: out[f+k]=(dn,pe.d[pe.off(q)+2:pe.off(q)+130].split(b'\0')[0].decode('latin1'))
            k+=8
        r+=20
    return out


root = Path(__file__).resolve().parents[2]
bad = seen = 0
source = (root / "wine/dlls/msvcp90/exception.c").read_text()
script = (root / "build/wine-pe/build-optin-dlls.sh").read_text()
for what, good in (
    ("the shared source adds nothing unless MADEIRA_MSVCP_EXIT_THUNKS is defined",
     "#if defined(__arm64ec__) && defined(__clang__) && defined(MADEIRA_MSVCP_EXIT_THUNKS)" in source and "define MADEIRA_MSVCP_EXIT_THUNKS" not in source),
    ("only build-optin-dlls.sh defines it, and puts the source back",
     "echo '#define MADEIRA_MSVCP_EXIT_THUNKS 1'" in script and "trap 'thunk_restore" in script),
    ("the copies are installed as msvcp*-optin.dll", 'mv "$tmp" "$SHIP/$n-optin.dll"' in script),
):
    bad += not good
    print("ok  " if good else "FAIL", what)
for name in NAMES:
    path = folder / name
    if not path.exists():
        continue
    seen += 1
    d = path.read_bytes()
    pe = PE(d)
    imports, missing = names(pe), []
    for (vs, va, rs, ro), x in zip(pe.sec, pe.x):
        for o in range(ro, ro + rs - 32, 4) if x else ():
            w = struct.unpack_from("<8I", d, o)
            if w[0] & 0x9f00001f != 0x90000010 or w[1] & 0xffc003ff != 0xf9400210 or w[2] != 0xd61f0200 or w[5] & 0x9f00001f != 0x9000000a \
                    or w[6] & 0xffc003ff != 0x9100014a:
                continue
            pc = pe.base + va + o - ro
            if adrp(pc + 20, w[5]) + ((w[6] >> 10) & 4095) == pe.base:
                missing.append(imports.get(adrp(pc + 12, w[3]) + ((w[4] >> 10) & 4095) * 8 - pe.base, ("?", "?"))[1])
    bad += bool(missing)
    print("FAIL" if missing else "ok  ", name, "no exit thunk for: " + ", ".join(sorted(set(missing))) if missing else "")
if not seen:
    print("SKIP: no msvcp*-optin.dll in", folder)
print("FAILED: msvcp-exit-thunks" if bad else "PASS: msvcp-exit-thunks")
sys.exit(1 if bad else 0)
