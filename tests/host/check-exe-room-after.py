#!/usr/bin/env python3
"""[exe-room-after]: the window at 0x140000000 leaves room behind an exe that puts code next to itself.

Compiles the production folder walk (StikJITHelper.fixedBaseWindowWalk) and runs it on made-up exe files with the sizes
from Fallout 76's logs (0.3.4, iPhone17,1). Without the table the walk answers "no wider window needed" and this fails.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
jit = (root / 'app/Madeira/StikJITHelper.swift').read_text(encoding='utf-8').replace('\r\n', '\n')

def body(head):
    at = jit.index(head)
    return jit[at:jit.index('\n    }\n', at) + 7]

swiftc = shutil.which('swiftc')
if not swiftc:
    if '--require-swift' in sys.argv: sys.exit('FAIL: swiftc is needed')
    print('SKIP: no swiftc'); sys.exit(0)
table = re.search(r'    static let roomAfterExe: .*\n', jit)
source = 'import Foundation\n' + '\n'.join([
    'enum H {', table.group(0) if table else '',
    '    struct FixedBaseProgram: Equatable, Sendable { var exe: String; var base: UInt; var end: UInt }',
    body('    static func fixedBaseWindowWalk('), body('    static func peImage64('), '}']) + r'''
func put<T: FixedWidthInteger>(_ b: inout [UInt8], _ x: T, _ o: Int) { withUnsafeBytes(of: x.littleEndian) { for (i, y) in $0.enumerated() { b[o + i] = y } } }
func walk(_ name: String, size: UInt32, chars: UInt16 = 0x23) -> (mb: Int?, end: UInt?) {
    let dir = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var b = [UInt8](repeating: 0, count: 4096)
    b[0] = 0x4d; b[1] = 0x5a; put(&b, UInt32(0x80), 0x3c); put(&b, UInt32(0x4550), 0x80); put(&b, chars, 0x80 + 22)
    let o = 0x80 + 24
    put(&b, UInt16(0x20b), o); put(&b, UInt64(0x140000000), o + 24); put(&b, size, o + 56)
    if chars & 1 == 0 { put(&b, UInt32(0x100), o + 112 + 44) }
    try! Data(b).write(to: dir.appendingPathComponent(name))
    let r = H.fixedBaseWindowWalk(in: dir, limited: true)
    return (r.need?.mb, r.main?.end)
}
func check(_ ok: Bool, _ what: String) { print(ok ? "ok" : "FAIL", what); if !ok { exit(1) } }
let game = walk("Fallout76.exe", size: 0x74c6000)
check(game.mb == 176, "Fallout 76 gets a 176 MB window, not 128 (got \(String(describing: game.mb)))")
let end = 0x140000000 + UInt(game.mb!) << 20
// The log's first two requests: hint=0x1484c9000 and 0x1494ca000, size=0x1001000.
check(0x1484c9000 + 0x1001000 <= end && 0x1494ca000 + 0x1001000 <= end, "both of the game's first requests end inside it")
check(end <= 0x16c000000, "the window ends below the main thread's stack")
check(game.end == 0x1474c6000, "the program itself is still measured at its own size")
check(walk("FALLOUT76.EXE", size: 0x74c6000).mb == 176, "the name in any case")
check(walk("Other.exe", size: 0x74c6000).mb == nil, "another exe of the same size keeps the 128 MB window")
check(walk("Other.exe", size: 0x14d49000).mb == 336, "a big exe (METAPHOR) is measured as before")
// 0.3.19's log: "map_image_view size=0x74c6000 base=0x140000000 ... charact=0x22". The real exe keeps its relocations.
let real = walk("Fallout76.exe", size: 0x74c6000, chars: 0x22)
check(real.mb == 176, "the real exe, relocations kept, gets 176 MB (got \(String(describing: real.mb)))")
check(real.end == nil, "it is still not called a program that can load at one address only")
check(walk("Other.exe", size: 0x14d49000, chars: 0x22).mb == nil, "another exe that can load anywhere changes nothing")
// 0.3.23's log of the Xbox app copy: "map_image_view size=0x769a000 base=0x140000000 ... charact=0x22", then
// "[alloc-fail] ml814 #1 ... hint=0x14869d000 size=0x1001000".
let xbox = walk("Project76_GamePass.exe", size: 0x769a000, chars: 0x22)
check(xbox.mb == 176, "the Xbox app copy's exe gets 176 MB (got \(String(describing: xbox.mb)))")
check(0x14869d000 + 0x1001000 <= 0x140000000 + (UInt64(xbox.mb ?? 128) << 20), "its first 16 MB request fits in the window")
'''
with tempfile.TemporaryDirectory() as tmp:
    f = os.path.join(tmp, 'main.swift'); Path(f).write_text(source)
    ok = subprocess.run([swiftc, f, '-o', tmp + '/t']).returncode == 0 and subprocess.run([tmp + '/t', tmp]).returncode == 0
print('PASS' if ok else 'FAIL')
sys.exit(0 if ok else 1)
