#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""dx-natives-from-game (app/Madeira/VCRedist.swift, DXNativesFromGame): a game's own DirectX cabinets are unpacked into the
folders the bridge links from. Wiring by text; the behaviour is compiled and run on cabinets made here (gcab), with small
PE files as the DLLs. Needs swiftc, clang and gcab for the second part (--require-swift fails without them)."""
from pathlib import Path
import os, re, shutil, struct, subprocess, sys, tempfile
from targets import main_source
APP = Path(__file__).resolve().parents[2] / "app/Madeira"
bad = 0
def req(ok, what):
    global bad
    print(("ok   " if ok else "FAIL ") + what); bad += not ok
red = (APP / "VCRedist.swift").read_text(encoding="utf-8")
view = main_source((APP / "ContentView.swift").read_text(encoding="utf-8"))
lists = (APP / "GameRecommendations.swift").read_text(encoding="utf-8")
req(view.count("DXNativesFromGame.prepare(") == 1 and view.index("DXNativesFromGame.prepare(") < view.index('setenv("MADEIRA_DOCK_INSTALLS_SESSION"'),
    "called once, before the session starts")
line = re.search(r"env\.MADEIRA_DX_NATIVES_FROM = (.+)", lists)
req(line is not None and "env.MADEIRA_DX_NATIVES = 1\n" in lists, "a list turns it on together with env.MADEIRA_DX_NATIVES")
swiftc, clang, gcab = (shutil.which(x) for x in ("swiftc", "clang", "gcab"))
if not (swiftc and clang and gcab):
    print("SKIP the compiled part: swiftc, clang or gcab is missing"); sys.exit(bool(bad) or "--require-swift" in sys.argv)

def pe(machine, signed=True):
    magic, dirs = (0x10B, 96) if machine == 0x14C else (0x20B, 112)
    opt = bytearray(dirs + 16 * 8)
    struct.pack_into("<H", opt, 0, magic); struct.pack_into("<I", opt, dirs - 4, 16)
    if signed: struct.pack_into("<II", opt, dirs + 4 * 8, 0x400, 16)
    dos = bytearray(0x80); dos[:2] = b"MZ"; struct.pack_into("<I", dos, 0x3C, 0x80)
    head = bytes(dos) + b"PE\0\0" + struct.pack("<HHIIIHH", machine, 0, 0, 0, 0, len(opt), 0x2102) + bytes(opt)
    return head.ljust(0x600, b"\1")

def cut(name):
    start = red.index(name); end = red.index("\n}\n", start) + 3
    return red[start:end]
with tempfile.TemporaryDirectory() as t:
    t = Path(t); dx = t / "game/redist/directx9c"; dx.mkdir(parents=True)
    def cab(name, inside, data):
        d = t / "in"; shutil.rmtree(d, ignore_errors=True); d.mkdir(); (d / inside).write_bytes(data)
        subprocess.run([gcab, "-c", "-z", "-n", str(dx / name), str(d / inside)], check=True, capture_output=True)
    cab("Aug2009_d3dx9_42_x86.cab", "d3dx9_42.dll", pe(0x14C)); cab("Aug2009_D3DCompiler_42_x86.cab", "D3DCompiler_42.dll", pe(0x14C))
    cab("Aug2009_d3dx9_42_x64.cab", "d3dx9_42.dll", pe(0x14C))                      # wrong machine inside
    cab("Aug2009_D3DCompiler_42_x64.cab", "D3DCompiler_42.dll", pe(0x8664, False))  # not signed
    cab("OCT2006_d3dx9_31_x86.cab", "d3dx9_31.dll", pe(0x14C)); (dx / "Jun2010_d3dx9_43_x86.cab").write_bytes(b"MSCF" + b"\0" * 60)
    facts = re.search(r"    static func peFacts\(.*?\n    \}\n", red, re.S)
    struct_ = re.search(r"    struct PEFacts\b.*?(?:\n    \}|\})\n", red, re.S)
    parts = [cut("enum VCRedistError"), "enum VCRedistInstaller {\n" + struct_.group(0) + facts.group(0) + "}\n", cut("enum DXNativesPin {"), cut("enum DXNativesFromGame {")]
    check = re.search(r"    static func check\(_ data: Data, name: String, arch: String\).*?\n    \}\n", red, re.S).group(0)
    wanted = re.search(r"    static func wanted\(cabinet name: String, bases:.*?\n    \}\n", red, re.S).group(0)
    body = parts[-1]; body = body[:body.index("    /// `gameConfig`:")] + "}\n"
    (t / "main.swift").write_text("import Foundation\n" + "\n".join(parts[:-1]) + "enum XAudio2Installer {\n" + check + "}\nenum DXNativesInstaller {\n" + wanted + "}\n" + body + '''
let a = CommandLine.arguments, root = URL(fileURLWithPath: a[1])
func req(_ ok: Bool, _ what: String) { print((ok ? "ok   " : "FAIL ") + what) }
let want = DXNativesFromGame.parse(a[2])
req(want?.folder == "redist/directx9c" && want?.bases == ["d3dx9_42", "d3dcompiler_42"], "the list's line is read")
for s in ["../x: d3dx9_42", "/x: d3dx9_42", "a//b: d3dx9_42", "x: kernel32", "x: d3dx9_42x", "x:", "x", "a\\\\b: d3dx9_42", ": d3dx9_42"] {
    req(DXNativesFromGame.parse(s) == nil, "refused: \\(s)")
}
func into(_ arch: String) -> URL { root.appendingPathComponent("out-" + arch) }
func have(_ arch: String) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: into(arch).path)) ?? [] }
var lines: [String] = []
func go(_ w: (folder: String, bases: [String])) -> [String] {
    lines = []; return DXNativesFromGame.place(w, game: root.appendingPathComponent("game"), into: into, have: have, log: { lines.append($0) })
}
req(go(want!) == ["x86/d3dx9_42.dll", "x86/d3dcompiler_42.dll"], "both 32-bit DLLs are placed")
req(lines.count == 2 && lines[0].contains("another architecture") && lines[1].contains("no signature"), "a wrong or unsigned 64-bit DLL is left out and logged")
req(have("x64").isEmpty && have("x86").sorted() == ["d3dcompiler_42.dll", "d3dx9_42.dll"], "names are lower case, nothing else is written")
req(go(want!).isEmpty, "a second start places nothing again")
req(go(("redist/directx9c", ["d3dx9_43"])).isEmpty && lines.count == 2, "a damaged cabinet and a missing one are logged")
req(go(("nowhere", ["d3dx9_31"])).isEmpty && lines.count == 2, "a missing folder places nothing")
''')
    subprocess.run([clang, "-c", "-I", str(APP), str(APP / "CabinetReader.c"), "-o", str(t / "cab.o")], check=True)
    r = subprocess.run([swiftc, "-swift-version", "5", "-import-objc-header", str(APP / "CabinetReader.h"), str(t / "main.swift"), str(t / "cab.o"), "-lz", "-o", str(t / "x")],
                       capture_output=True, text=True)
    req(r.returncode == 0, "compiles" + ("" if r.returncode == 0 else "\n" + r.stderr[-3000:]))
    if r.returncode == 0:
        out = subprocess.run([str(t / "x"), str(t), line.group(1)], capture_output=True, text=True)
        print(out.stdout, end=""); bad += out.stdout.count("FAIL") + (out.returncode != 0)
    placed = t / "out-x86/d3dx9_42.dll"
    req(placed.is_file() and placed.read_bytes() == pe(0x14C), "the DLL is byte for byte the one in the cabinet")
sys.exit(bool(bad))
