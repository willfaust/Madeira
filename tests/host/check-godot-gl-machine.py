#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""[godot-gl-machine] a Godot 4.7+ game is told the PC is x64, so a build without ANGLE does not refuse OpenGL. Compiles the
real GodotStart out of GamepadInput.swift with swiftc and runs it on throw-away game folders (SKIP without swiftc), plus
checks of the kernelbase side. Off: env.MADEIRA_GUEST_MACHINE_X64 = 0. Run from the repo root."""
import shutil, struct, subprocess, sys, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
src = (ROOT / "app/Madeira/GamepadInput.swift").read_text()
kb = (ROOT / "wine/dlls/kernelbase/process.c").read_text()
fail = 0
def req(c, w):
    global fail
    print(("ok   " if c else "FAIL ") + w); fail += (not c)
req('L"MADEIRA_GUEST_MACHINE_X64"' in kb and "*native_machine = IMAGE_FILE_MACHINE_AMD64;" in kb, "IsWow64Process2 reads the switch")
swiftc = shutil.which("swiftc")
if not swiftc:
    if "--require-swift" in sys.argv: req(False, "swiftc needed")
    print("SKIP: no swiftc (source checks only)")
    print("PASS" if not fail else "FAILED"); sys.exit(1 if fail else 0)
a = src.index("    static func godotPackVersion(")
b = src.index("    /// ml2106: what of a game's controller output")
harness = "import Foundation\nenum GamepadInput {\n" + src[a:b] + "}\n" + r'''
enum MadeiraConfig { static var lines: [String: String] = [:]
    static func gameValue(_ k: String) -> String? { nil }
    static func get(_ k: String) -> String? { lines[k] } }
final class LogStore { static let shared = LogStore(); func log(_ s: String) { print("LOG " + s) } }
''' + src[src.index("enum GodotStart {"):] + r'''
let a = CommandLine.arguments
for l in a.dropFirst(2) { let p = l.split(separator: "=", maxSplits: 1).map(String.init); MadeiraConfig.lines[p[0]] = p[1] }
func now() -> String { ["MADEIRA_GUEST_MACHINE_X64", "MADEIRA_VULKAN_OFF_ICD"].map { (n: String) -> String in getenv(n).map { String(cString: $0) } ?? "-" }.joined() }
GodotStart.prepareSession(folder: URL(fileURLWithPath: a[1])); print("NOW " + now())
GodotStart.prepareSession(folder: nil); print("NEXT " + now())
'''
tmp = Path(tempfile.mkdtemp())
(tmp / "main.swift").write_text(harness)
r = subprocess.run([swiftc, str(tmp / "main.swift"), "-o", str(tmp / "h")], capture_output=True, text=True)
req(r.returncode == 0, "GodotStart compiles" + ("" if r.returncode == 0 else ": " + r.stderr[-1500:]))
if r.returncode == 0:
    n = 0
    def run(minor, *lines, major=4, inside=False):
        """(machine switch + Vulkan switch) in this session, then in the next game's session."""
        global n
        n += 1; d = tmp / f"f{n}"; d.mkdir()
        pack = b"GDPC" + struct.pack("<IIII", 3, major, minor, 1) + b"\0" * 64
        exe = b"MZ" + b"\1" * 500
        (d / "Game.exe").write_bytes(exe + (pack + struct.pack("<Q", len(pack)) + b"GDPC" if inside else b""))
        if not inside: (d / "Game.pck").write_bytes(pack)
        o = subprocess.run([str(tmp / "h"), str(d), *lines], capture_output=True, text=True).stdout
        return [l.split(" ", 1)[1] for l in o.splitlines() if l.startswith(("NOW ", "NEXT "))]
    req(run(7) == ["11", "--"], "Godot 4.7: told x64, gone for the next game")
    req(run(8, inside=True) == ["11", "--"], "Godot 4.8 with the pack inside the program")
    req(run(7, "vulkan=moltenvk") == ["1-", "--"], "with a Vulkan driver picked too (the OpenGL choice is the game's)")
    req(run(6) == ["-1", "--"], "Godot 4.6: not told")
    req(run(9, major=3) == ["--", "--"], "Godot 3: nothing")
    req(run(7, "env.MADEIRA_GUEST_MACHINE_X64=0") == ["-1", "--"], "a line of its own wins")
    req(run(7, "env.MADEIRA_GODOT_VULKAN_OFF=0") == ["1-", "--"], "the other Godot switch does not turn it off")
shutil.rmtree(tmp, ignore_errors=True)
print("PASS" if not fail else "FAILED"); sys.exit(1 if fail else 0)
