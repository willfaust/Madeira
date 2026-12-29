#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""[godot-vulkan-off] a Godot 4 game starts on OpenGL while Vulkan is off. Compiles the real GodotStart and
godotPackVersion out of GamepadInput.swift with swiftc and runs them on throw-away game folders (SKIP without
swiftc), plus source checks. Off: env.MADEIRA_GODOT_VULKAN_OFF = 0. Run from the repo root."""
import shutil, struct, subprocess, sys, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
src = (ROOT / "app/Madeira/GamepadInput.swift").read_text()
cv = (ROOT / "app/Madeira/ContentView.swift").read_text()
lib = (ROOT / "app/Madeira/Library.swift").read_text()
fail = 0
def req(c, w):
    global fail
    print(("ok   " if c else "FAIL ") + w); fail += (not c)
req(cv.index("GamepadInput.sessionGameFolder =") < cv.index("GodotStart.prepareSession(folder: GamepadInput.sessionGameFolder)"), "the session switch is set after the game folder is known")
req("arguments: dockText)" in cv and "GodotStart.arguments(dockText" in cv, "a Dock start gets the argument")
req("GodotStart.arguments(own" in lib, "a direct start gets the argument")
cat = (ROOT / "app/Madeira/ConfigCatalog.generated.swift").read_text()
req('key: "env.MADEIRA_GODOT_VULKAN_OFF"' in cat, "the off switch is in the catalog")
swiftc = shutil.which("swiftc")
if not swiftc:
    if "--require-swift" in sys.argv: req(False, "swiftc needed")
    print("SKIP: no swiftc (source checks only)")
    print("PASS" if not fail else "FAILED"); sys.exit(1 if fail else 0)
a = src.index("    static func godotPackVersion(")
b = src.index("    /// ml2106: what of a game's controller output")
start = src[src.index("enum GodotStart {"):]
harness = "import Foundation\nenum GamepadInput {\n" + src[a:b] + "}\n" + r'''
enum MadeiraConfig { static var lines: [String: String] = [:]
    static func gameValue(_ k: String) -> String? { nil }
    static func get(_ k: String) -> String? { lines[k] } }
final class LogStore { static let shared = LogStore(); func log(_ s: String) { print("LOG " + s) } }
''' + start + r'''
let a = CommandLine.arguments
for l in a.dropFirst(4) { let p = l.split(separator: "=", maxSplits: 1).map(String.init); MadeiraConfig.lines[p[0]] = p[1] }
let d = URL(fileURLWithPath: a[1])
print("ARGS " + (GodotStart.arguments(a[3], folder: d, program: a[2]) { MadeiraConfig.get($0) } ?? "same"))
GodotStart.prepareSession(folder: d)
print("ICD " + (getenv("MADEIRA_VULKAN_OFF_ICD").map { String(cString: $0) } ?? "unset"))
GodotStart.prepareSession(folder: nil)
print("NEXT " + (getenv("MADEIRA_VULKAN_OFF_ICD").map { String(cString: $0) } ?? "unset"))
'''
tmp = Path(tempfile.mkdtemp())
(tmp / "main.swift").write_text(harness)
r = subprocess.run([swiftc, str(tmp / "main.swift"), "-o", str(tmp / "h")], capture_output=True, text=True)
req(r.returncode == 0, "GodotStart compiles" + ("" if r.returncode == 0 else ": " + r.stderr[-1500:]))
if r.returncode == 0:
    pack = lambda fmt, major, minor: b"GDPC" + struct.pack("<IIII", fmt, major, minor, 1) + b"\0" * 64
    n = 0
    def run(files, *lines, own=""):
        global n
        n += 1; d = tmp / f"f{n}"; d.mkdir()
        for name, data in files.items(): (d / name).parent.mkdir(parents=True, exist_ok=True); (d / name).write_bytes(data)
        o = subprocess.run([str(tmp / "h"), str(d), "Game.exe", own, *lines], capture_output=True, text=True).stdout
        g = lambda k: next((l[len(k) + 1:] for l in o.splitlines() if l.startswith(k + " ")), None)
        return g("ARGS"), g("ICD"), g("NEXT")
    inside = lambda p: b"MZ" + b"\1" * 500 + p + struct.pack("<Q", len(p)) + b"GDPC"
    GL = "--rendering-driver opengl3"
    g42 = {"Game.exe": b"MZ" + b"\0" * 99, "Game.pck": pack(2, 4, 2)}
    g46 = {"Game.exe": inside(pack(3, 4, 6))}
    req(run(g42) == (GL, "1", "unset"), "Godot 4.2 (.pck): argument + no-driver answer, gone for the next game")
    req(run({"Game.exe": inside(pack(2, 4, 3))}) == (GL, "1", "unset"), "Godot 4.3 with the pack inside the program")
    req(run(g46) == ("same", "1", "unset"), "Godot 4.6: no-driver answer only")
    req(run({"Game.exe": b"MZ", "Game.pck": pack(1, 3, 5)}) == ("same", "unset", "unset"), "Godot 3: nothing")
    req(run({"Game.exe": b"MZ" + b"\0" * 99}) == ("same", "unset", "unset"), "not Godot: nothing")
    req(run(g42, own="--foo -- bar")[0] == GL + " --foo -- bar", "in front of the player's own arguments")
    req(run(g42, own="--rendering-method mobile")[0] == "same", "the player's own rendering choice wins")
    req(run(g42, "vulkan=moltenvk") == ("same", "unset", "unset"), "a Vulkan driver is picked: nothing")
    req(run(g42, "d3d12=vkd3d") == ("same", "unset", "unset"), "Direct3D 12 through Vulkan: nothing")
    req(run(g42, "vulkan=off") == (GL, "1", "unset"), "vulkan = off")
    req(run(g42, "env.MADEIRA_GODOT_VULKAN_OFF=0") == ("same", "unset", "unset"), "off switch")
    # godot-signed-pack: the pack in the program's "pck" section with a certificate behind it, and a game one folder down.
    def signed(p):
        table = b"".join(n.ljust(8, b"\0") + b"\0" * 12 + struct.pack("<I", o) + b"\0" * 16 for n, o in ((b".text", 512), (b"pck", 1024)))
        head = (b"MZ" + b"\0" * 58 + struct.pack("<I", 64) + b"PE\0\0" + struct.pack("<HHIIIHH", 0x8664, 2, 0, 0, 0, 240, 0x22) + b"\0" * 240 + table)
        return head.ljust(1024, b"\0") + p + struct.pack("<Q", len(p)) + b"GDPC" + b"\x30\x82" * 300
    s46 = {"Game.exe": signed(pack(3, 4, 6))}
    sub = {"Game_windows/Game.exe": inside(pack(3, 4, 6)), "readme.txt": b"x"}
    OLD = "env.MADEIRA_GODOT_SIGNED_PACK=0"
    req(run(s46) == ("same", "1", "unset"), "Godot 4.6 in a signed program: no-driver answer")
    req(run({"Game.exe": signed(pack(2, 4, 2))}) == (GL, "1", "unset"), "Godot 4.2 in a signed program: argument too")
    req(run(sub) == ("same", "1", "unset"), "the game one folder down")
    req(run({"a/b/Game.pck": pack(2, 4, 2)}) == ("same", "unset", "unset"), "two folders down: not looked at")
    req(run(s46, OLD)[1] == "unset" and run(sub, OLD)[1] == "unset", "env.MADEIRA_GODOT_SIGNED_PACK = 0: as before")
    req(run({"Game.exe": signed(b"X" * 80)})[1] == "unset", "a pck section that holds something else: nothing")
    req(run({"Game.exe": signed(pack(3, 4, 6))[:300]})[1] == "unset", "a cut short program: nothing")
    req(run(g42, "env.MADEIRA_VULKAN_OFF_ICD=0")[1] == "unset", "the game's own env.MADEIRA_VULKAN_OFF_ICD line wins")
shutil.rmtree(tmp, ignore_errors=True)
print("PASS" if not fail else "FAILED"); sys.exit(1 if fail else 0)
