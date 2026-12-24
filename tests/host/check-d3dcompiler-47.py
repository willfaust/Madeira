#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""d3dcompiler-47 (app/Madeira/WineProcessBridge.m, madeira_overlay_d3dcompiler47): wiring, the off path,
and the pure-C file check compiled with the host compiler against fake files."""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile, struct
ROOT = Path(__file__).resolve().parents[2]
b = (ROOT / "app/Madeira/WineProcessBridge.m").read_text()
cat = (ROOT / "app/Madeira/ConfigCatalog.generated.swift").read_text()
fail = 0
def req(c, w):
    global fail
    print(("ok   " if c else "FAIL ") + w); fail += (not c)
req(b.count("madeira_overlay_d3dcompiler47(fm, prefix, YES)") == 1, "x86 call wired once (syswow64 side)")
req(b.count("if (use_arm64ec) madeira_overlay_d3dcompiler47(fm, prefix, NO)") == 1, "x64 call wired once (arm64ec only)")
req(b.find("madeira_overlay_dxnatives(fm, prefix, YES)") < b.find("madeira_overlay_d3dcompiler47(fm, prefix, YES)"), "runs after dx-natives (its link wins for d3dcompiler_47)")
req("e && e[0] == '1' && e[1] == '\\0'" in b.split("madeira_overlay_d3dcompiler47(NSFileManager")[1][:600], "on only for exactly 1")
req('key: "env.MADEIRA_D3DCOMPILER_47"' in cat and 'key: "env.MADEIRA_D3DCOMPILER_47_FROM"' in cat, "both keys in the catalog")
req("download" not in b.split("madeira_overlay_d3dcompiler47(NSFileManager")[1].split("\n}\n")[0].lower().replace("nothing is downloaded", ""), "no download in the overlay")
m = re.search(r"BEGIN-PURE-C.*?\*/\n(.*?)/\* \(d3dcompiler-47\) END-PURE-C", b, re.S)
req(m is not None, "pure-C block present")
cc = shutil.which("gcc") or shutil.which("clang")
if m and cc:
    t = Path(tempfile.mkdtemp())
    (t / "t.c").write_text("#include <stdio.h>\n#include <string.h>\n" + m.group(1) + r'''
int main(int c, char **v) { (void)c; return madeira_d3dc47_usable(v[1], (unsigned short)strtol(v[2], 0, 16)) ? 0 : 1; }
'''.replace("int main", "#include <stdlib.h>\nint main"))
    r = subprocess.run([cc, "-Wall", "-Wextra", "-Werror", "-o", str(t / "t"), str(t / "t.c")], capture_output=True, text=True)
    req(r.returncode == 0, "pure-C block compiles with -Wall -Wextra -Werror" + ("" if r.returncode == 0 else ": " + r.stderr[:300]))
    def pe(machine, size=2 << 20, tag=b""):
        d = bytearray(size); d[0:2] = b"MZ"; d[0x3c:0x40] = struct.pack("<I", 0x80)
        d[0x40:0x40 + len(tag)] = tag; d[0x80:0x86] = b"PE\0\0" + struct.pack("<H", machine); return bytes(d)
    cases = [("x64 ok", pe(0x8664), "8664", 0), ("x86 ok", pe(0x14c), "14c", 0),
             ("wrong machine", pe(0x14c), "8664", 1), ("too small", pe(0x8664, 4096), "8664", 1),
             ("wine builtin", pe(0x8664, tag=b"Wine builtin DLL"), "8664", 1),
             ("wine placeholder", pe(0x8664, tag=b"Wine placeholder DLL"), "8664", 1),
             ("not PE", b"\0" * (2 << 20), "8664", 1)]
    if r.returncode == 0:
        for name, data, m_, want in cases:
            f = t / "d.dll"; f.write_bytes(data)
            got = subprocess.run([str(t / "t"), str(f), m_]).returncode
            req(got == want, f"file check: {name}")
        req(subprocess.run([str(t / "t"), str(t / "missing.dll"), "8664"]).returncode == 1, "file check: missing file")
else:
    print("skip compiled part (no compiler)")
sys.exit(1 if fail else 0)
