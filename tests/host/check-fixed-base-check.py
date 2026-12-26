#!/usr/bin/env python3
"""[fixed-base-check] Play asks to reopen Madeira when a game's one possible address is taken in this app run.

Compiles the production PE reader and verdict (StikJITHelper.peImage64 / fixedBaseVerdict) and runs them on the
address maps of player logs; checks the switch and where the check sits. With --require-swift a missing swiftc fails.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
jit = (root / 'app/Madeira/StikJITHelper.swift').read_text(encoding='utf-8')
lib = (root / 'app/Madeira/Library.swift').read_text(encoding='utf-8')
view = (root / 'app/Madeira/ContentView.swift').read_text(encoding='utf-8')
gen = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')
failures = 0


def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def body(src, head, indent='    '):
    start = src.index(head)
    return src[start:src.index('\n' + indent + '}\n', start) + len(indent) + 3]


hold = body(lib, '    func holdForFixedBase(')
require('guard MadeiraConfig.flag("MADEIRA_FIXED_BASE_CHECK") else { return false }' in hold, 'on unless 0 (a 0 starts the game without looking)')
require(hold.index('fixedBaseAsked.contains') < hold.index('holdForRestart(entry)') and 'held < 3' in hold,
        'one question per app run, three app runs in a row')
require('OVERLAY["env.MADEIRA_FIXED_BASE_CHECK"]' in gen, 'the catalog documents the switch')
dock = view.index('library.holdForFixedBase(profile')
require(view.index('fixedBaseWindowWalk(in: installFolder') < dock < view.index('await SteamOwnedLibrary.shared.prepareDock()'),
        'a Dock start is held before the Steam sign-in is handed over')
start = view.index('private func startLibraryEntry(')
direct = view.index('library.holdForFixedBase(entry', start)
require(start < direct < view.index('prepareLaunch(entry)', start), 'a direct start is held before any store sign-in')

epic = view.index('StikJITHelper.epicFixedBase = entry.epicParent == nil ? nil : program', start)
require(epic < direct, "[epic-exe-window] every direct start sets or clears the Epic game's program first")
require('MadeiraConfig.flag("MADEIRA_EPIC_EXE_WINDOW", fallback: true)' in body(jit, '    private static func epicBehindHelper(') and
        'OVERLAY["env.MADEIRA_EPIC_EXE_WINDOW"]' in gen, '[epic-exe-window] on unless 0, and in the catalog')

swiftc = shutil.which('swiftc')
if swiftc:
    source = '\n'.join([
        'enum H {',
        '    struct FixedBaseProgram: Equatable, Sendable { var exe: String; var base: UInt; var end: UInt }',
        '    enum FixedBaseVerdict: Equatable { case free, reopen(at: UInt), never(at: UInt) }',
        body(jit, '    static func peImage64('),
        body(jit, '    static func fixedBaseVerdict(_ program: FixedBaseProgram, mapped:'),
        body(jit, '    static func shortExeWindow('),
        body(jit, '    static func epicWindowFits('),
        '}']) + r'''
typealias R = (base: UInt, size: UInt, tag: UInt32)
func v(_ end: UInt, _ m: [R], held: Bool, dock: Bool = true) -> H.FixedBaseVerdict {
    H.fixedBaseVerdict(.init(exe: "x.exe", base: 0x140000000, end: end), mapped: m, windowHeld: held, dock: dock)
}
let stack: R = (0x16f5b4000, 0x4000, 30)
// Skyrim SE 225 (DEFE0A56): 4 MB heap blocks at the address itself.
precondition(v(0x140484000, [(0x140000000, 0x400000, 2), (0x140400000, 0x400000, 2), stack], held: false) == .reopen(at: 0x140000000))
// Hard Reset Redux 221 (a866a430): the heap starts above the program, but the hold is lost and dockhost.exe gets there first.
precondition(v(0x142000000, [(0x147d00000, 0x4000, 1)], held: false) == .reopen(at: 0x140000000))
precondition(v(0x142000000, [(0x147d00000, 0x4000, 1)], held: false, dock: false) == .free)
// FF Resonance 216: 400 MB needed; the run that failed, then the run that drew frames.
precondition(v(0x158576000, [(0x153d00000, 0x4000, 1)], held: true) == .reopen(at: 0x153d00000))
precondition(v(0x158576000, [stack], held: true) == .free)
// Civilization VII: reaches the main thread's stack in every app run.
precondition(v(0x177fdb000, [(0x153d00000, 0x4000, 1), (0x16fbc8000, 0x4000, 30)], held: true) == .never(at: 0x16fbc8000))
precondition(v(0x140484000, [(0x140484000, 0x4000, 1)], held: true) == .free)   // right after the program

// [epic-exe-window] Alan Wake Remastered 0.3.6: heap at 0x145d00000, the game ends at 0x140f65000.
func fits(_ end: UInt, _ at: UInt, base: UInt = 0x140000000) -> Bool {
    H.epicWindowFits(.init(exe: "g.exe", base: base, end: end), end: 0x148000000, occupantFound: true, occupant: at)
}
precondition(fits(0x140f65000, 0x145d00000))
precondition(!fits(0x146000000, 0x145d00000))              // reaches the heap
precondition(!fits(0x140f65000, 0x140000000))              // taken at the base
precondition(!fits(0x142000000, 0x145d00000, base: 0x141000000))
precondition(fits(0x145d00000, 0x145d00000))

func pe(magic: UInt16 = 0x20b, base: UInt64, size: UInt32, chars: UInt16, reloc: UInt32) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 4096)
    func put<T: FixedWidthInteger>(_ x: T, _ o: Int) { withUnsafeBytes(of: x.littleEndian) { for (i, y) in $0.enumerated() { b[o + i] = y } } }
    b[0] = 0x4d; b[1] = 0x5a; put(UInt32(0x80), 0x3c); put(UInt32(0x4550), 0x80)
    put(chars, 0x80 + 22); let o = 0x80 + 24
    put(magic, o); put(base, o + 24); put(size, o + 56); put(reloc, o + 112 + 44)
    return b
}
let fixed = H.peImage64(pe(base: 0x140000000, size: 0x2544000, chars: 0x23, reloc: 0))!   // YakuzaKiwami_R.exe
precondition(fixed.fixed && fixed.base == 0x140000000 && fixed.end == 0x142544000)
precondition(H.peImage64(pe(base: 0x140000000, size: 0x70000, chars: 0x22, reloc: 0x100))!.fixed == false)   // dockhost.exe
precondition(H.peImage64(pe(base: 0x140000000, size: 0x70000, chars: 0x22, reloc: 0))!.fixed)
precondition(H.peImage64(pe(magic: 0x10b, base: 0x400000, size: 0x70000, chars: 0x23, reloc: 0)) == nil)
precondition(H.peImage64(pe(base: .max, size: 2, chars: 0x23, reloc: 0)) == nil)
precondition(H.peImage64([0x4d, 0x5a]) == nil && H.peImage64([]) == nil)
'''
    with tempfile.TemporaryDirectory() as tmp:
        f = os.path.join(tmp, 'main.swift')
        Path(f).write_text(source)
        ok = subprocess.run([swiftc, f, '-o', tmp + '/t']).returncode == 0 and subprocess.run([tmp + '/t']).returncode == 0
    require(ok, 'the verdict on the address maps of player logs, and the PE reader')
elif '--require-swift' in sys.argv:
    require(False, 'swiftc is needed')
else:
    print('SKIP: no swiftc')
sys.exit(1 if failures else 0)
