#!/usr/bin/env python3
"""vcruntime140_1.dll must not depend on a game's own vcruntime140.dll for functions it can only call as ARM64EC.

The linker leaves the exit thunk of an import stub empty (the image base) when no compiled code calls that import:
__C_specific_handler is only named by unwind data. If the import then resolves to x64 code, the stub jumps to the
"MZ" header (Fallout 76: "[wild-exec] ... in system DLL VCRUNTIME140_1.dll +0x0"). Every such import has to come from
ntdll, which a game cannot replace. Usage: check-vcruntime-own-handler.py [dll]
"""
from pathlib import Path
import struct, sys


def empty_stubs(path):
    """(dll, function) of every import whose ARM64EC call stub has the image base as its exit thunk."""
    b = Path(path).read_bytes()
    pe = struct.unpack_from("<I", b, 60)[0]
    count, opt = struct.unpack_from("<H", b, pe + 6)[0], struct.unpack_from("<H", b, pe + 20)[0]
    sections = [struct.unpack_from("<8sIIII", b, pe + 24 + opt + 40 * i) for i in range(count)]

    def off(rva):
        for _, vsize, va, rsize, raw in sections:
            if va <= rva < va + max(vsize, rsize):
                return rva - va + raw
        raise ValueError(f"rva {rva:#x} is in no section")

    def text(rva):
        o = off(rva)
        return b[o:b.index(0, o)].decode("latin1")

    imports, desc = {}, off(struct.unpack_from("<I", b, pe + 24 + 112 + 8)[0])
    while True:
        lookup, _, _, name, iat = struct.unpack_from("<5I", b, desc)
        if not name:
            break
        i = 0
        while entry := struct.unpack_from("<Q", b, off(lookup or iat) + 8 * i)[0]:
            imports[iat + 8 * i] = (text(name).lower(), f"#{entry & 0xffff}" if entry >> 63 else text(entry + 2))
            i += 1
        desc += 20

    def adrp(insn, pc):
        imm = ((insn >> 5) & 0x7ffff) << 2 | (insn >> 29) & 3
        return (pc & ~0xfff) + ((imm - (1 << 21) if imm >> 20 else imm) << 12)

    stubs, empty = 0, []
    va, rsize, raw = next(s[2:5] for s in sections if s[0].rstrip(b"\0") == b".text")
    for o in range(0, rsize - 16, 4):
        # adrp x11, slot; ldr x11, [x11, slot]; adrp x10, exit thunk; add x10, x10, exit thunk
        w = struct.unpack_from("<4I", b, raw + o)
        if (w[0] & 0x9f00001f, w[1] & 0xffc003ff, w[2] & 0x9f00001f, w[3] & 0xffc003ff) != \
                (0x9000000b, 0xf940016b, 0x9000000a, 0x9100014a):
            continue
        slot = adrp(w[0], va + o) + ((w[1] >> 10) & 0xfff) * 8
        if slot not in imports:
            continue
        stubs += 1
        if adrp(w[2], va + o + 8) + ((w[3] >> 10) & 0xfff) == 0:
            empty.append(imports[slot])
    assert stubs, "no ARM64EC import stub found: the linker's stub changed, update this check"
    return empty


if __name__ == "__main__":
    root = Path(__file__).resolve().parents[2]
    dll = Path(sys.argv[1]) if len(sys.argv) > 1 else root / "app/Madeira/arm64ec-windows/vcruntime140_1.dll"
    empty = empty_stubs(dll)
    bad = [f"{d}!{f}" for d, f in empty if d != "ntdll.dll"]
    if bad:
        sys.exit(f"FAIL: {dll.name} jumps to its own file header if a game's DLL provides: {', '.join(bad)}")
    print(f"PASS: {dll.name}: imports without an exit thunk all come from ntdll ({', '.join(f for _, f in empty) or 'none'})")
