#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""store-update-keep: an itch.io or Game Jolt update keeps the player's saves, settings and mods. ItchKeep
(app/Madeira/SwiftItch/ItchArchive.swift) is built and run on real folders with dates as a played game has them; the
two stores' calls are read. No network."""
import os, pathlib, re, shutil, subprocess, sys, tempfile
swiftc = shutil.which("swiftc") or os.path.expanduser("~/.local/share/swiftly/bin/swiftc")
app = pathlib.Path(__file__).resolve().parents[2] / "app/Madeira"
arch = (app / "SwiftItch/ItchArchive.swift").read_text(); itch = (app / "ItchLibrary.swift").read_text(); gj = (app / "GameJoltLibrary.swift").read_text()
bad = 0
def check(what, ok):
    global bad
    print(("PASS " if ok else "FAIL ") + what); bad += not ok
for name, t in (("itch.io", itch), ("Game Jolt", gj)):
    run = t[t.index("private func run(_ id: Int) async"):]; run = run[:run.index("\n    }\n")]
    order = [run.find(x) for x in ("defer { if keep { ItchKeep.undo(target) } }", "ItchKeep.recover(target)", "ItchArchive.unpackAny(archive, to: target, keepOld: keep", "ItchProgram.find(in: target, title: title) ", "ItchKeep.finish(target", "writeInstalled()")]
    check(name + ": recover, unpack, choose the program, then bring the player's files", -1 not in (order[0], order[1], order[2], order[4], order[5]) and order[0] < order[1] < order[2] < order[4] < order[5])
    check(name + ": nothing removes the game's folder in an update", "removeItem(at: target)" not in run)
    check(name + ": a second game with the same title gets its own folder", 'taken ? plain + " (\\(id))" : plain' in run)
check("both unpackers go through replace()", arch.count("try ItchKeep.replace(destination, with: staging, keepOld: keepOld)") == 2 and "removeItem(at: destination) }" not in arch)
check("on unless env.MADEIRA_STORE_UPDATE_KEEP = 0", 'SteamSignIn.flag("MADEIRA_STORE_UPDATE_KEEP", default: true)' in itch)
if not os.path.exists(swiftc):
    print("SKIP: no swiftc"); sys.exit(bool(bad))
MAIN = r"""
let fm = FileManager.default, root = URL(fileURLWithPath: CommandLine.arguments[1]), now = Date()
func put(_ p: String, _ text: String, _ dt: Double) { let u = root.appendingPathComponent(p)
    try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try! Data(text.utf8).write(to: u)
    try! fm.setAttributes([.modificationDate: now.addingTimeInterval(dt)], ofItemAtPath: u.path) }
func get(_ p: String) -> String? { (try? Data(contentsOf: root.appendingPathComponent(p))).map { String(decoding: $0, as: UTF8.self) } }
func ok(_ c: Bool, _ s: String) { print((c ? "PASS " : "FAIL ") + s) }
func game(_ n: String, _ sub: String) {   // a build unpacked in 30 s, then played
    put("\(n)/\(sub)Game.exe", "exe1", 1); put("\(n)/\(sub)data/a.pak", "pak1", 5); put("\(n)/\(sub)data/old.rpyc", "stale", 20); put("\(n)/\(sub)settings.ini", "default", 30)
    put("\(n)/\(sub)save/slot1.sav", "progress", 5000); put("\(n)/\(sub)mods/m.pak", "mod", -9_000_000); put("\(n)/\(sub)settings.ini", "mine", 6000) }
func next(_ n: String, _ sub: String) { let s = ".\(n).unpacking/"; put(s + sub + "Game.exe", "exe2", 1); put(s + sub + "data/a.pak", "pak2", 1); put(s + sub + "settings.ini", "default2", 1) }
func staging(_ n: String) -> URL { root.appendingPathComponent(".\(n).unpacking") }
let made = now
// the rule itself
typealias F = ItchKeep.File
func at(_ p: String, _ t: Double, _ mb: Double = 0) -> F { F(path: p, date: made.addingTimeInterval(t), size: Int64(mb * 1e6)) }
ok(ItchKeep.players([at("a", 1), at("big", 900, 1000), at("b", 910), at("save", 1500), at("save2", 1501), at("mod", -500)], made: made, installed: nil).sorted() == ["mod", "save", "save2"], "no date written down: a long write is not a pause, a pause is")
ok(ItchKeep.players([at("a", 1), at("save", 65), at("b", 59)], made: made, installed: made.addingTimeInterval(60)) == ["save"], "date written down: a save 5 s later is the player's")
ok(ItchKeep.players([at("a", 1), at("b", 2)], made: made, installed: nil).isEmpty, "a game never played: nothing")
for (label, installed) in [("installed by this build", Date?.some(now.addingTimeInterval(60))), ("installed before it", nil)] {
    let n = installed == nil ? "Old" : "New", t = root.appendingPathComponent(n)
    game(n, ""); next(n, ""); try! ItchKeep.replace(t, with: staging(n), keepOld: true)
    ok(get("\(n)/save/slot1.sav") == nil && fm.fileExists(atPath: ItchKeep.aside(t).path), "\(label): the old folder waits")
    let moved = ItchKeep.finish(t, installed: installed, oldProgram: "Game.exe")
    ok(moved == 3 && get("\(n)/save/slot1.sav") == "progress" && get("\(n)/mods/m.pak") == "mod", "\(label): save and mod are in the new folder (\(moved))")
    ok(get("\(n)/Game.exe") == "exe2" && get("\(n)/data/a.pak") == "pak2" && get("\(n)/data/old.rpyc") == nil, "\(label): the build is the new one, its dropped file is gone")
    ok(get("\(n)/settings.ini") == "default2" && get("\(n)/\(ItchKeep.changedFolder)/settings.ini") == "mine", "\(label): the player's changed copy is kept aside")
    ok(try! fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".\(n)") }.isEmpty, "\(label): nothing is left beside the folder")
}
do { let t = root.appendingPathComponent("New")   // a second update, the save not touched since
    next("New", ""); try! ItchKeep.replace(t, with: staging("New"), keepOld: true)
    try! fm.setAttributes([.modificationDate: now.addingTimeInterval(-3000)], ofItemAtPath: ItchKeep.aside(t).appendingPathComponent("save/slot1.sav").path)
    ItchKeep.finish(t, installed: now.addingTimeInterval(7000), oldProgram: "Game.exe"); ok(get("New/save/slot1.sav") == "progress", "a second update keeps it again") }
do { let t = root.appendingPathComponent("Ver"); game("Ver", "Game 1.1/"); next("Ver", "Game 1.2/"); try! ItchKeep.replace(t, with: staging("Ver"), keepOld: true)
    ItchKeep.finish(t, installed: now.addingTimeInterval(60), oldProgram: "Game 1.1/Game.exe")
    ok(get("Ver/Game 1.2/save/slot1.sav") == "progress" && !fm.fileExists(atPath: t.appendingPathComponent("Game 1.1").path), "a version in the folder's name: the save goes to the new one") }
do { let t = root.appendingPathComponent("Exe"); put("Exe/Game.exe", "patched", 5000); put("Exe/tool.exe", "mod tool", 5000); put(".Exe.unpacking/New.exe", "exe2", 1); try! ItchKeep.replace(t, with: staging("Exe"), keepOld: true)
    ItchKeep.finish(t, installed: now.addingTimeInterval(60), oldProgram: "Game.exe")
    ok(try! fm.subpathsOfDirectory(atPath: t.path).filter { $0.hasSuffix(".exe") } == ["New.exe"] && get("Exe/\(ItchKeep.changedFolder)/tool.exe.old") == "mod tool", "no old program can be taken for the game") }
do { let t = root.appendingPathComponent("Fail"); game("Fail", ""); next("Fail", ""); try! ItchKeep.replace(t, with: staging("Fail"), keepOld: true); ItchKeep.undo(t)
    ok(get("Fail/Game.exe") == "exe1" && get("Fail/save/slot1.sav") == "progress", "a failed update gives the old game back")
    next("Fail", ""); try! ItchKeep.replace(t, with: staging("Fail"), keepOld: true); ItchKeep.recover(t)
    ok(get("Fail/Game.exe") == "exe1" && get("Fail/save/slot1.sav") == "progress", "closed before the new one was complete: the same")
    next("Fail", ""); try! ItchKeep.replace(t, with: staging("Fail"), keepOld: true)
    try! JSONEncoder().encode(["save/slot1.sav": "save/slot1.sav", "gone.sav": "gone.sav"]).write(to: ItchKeep.aside(t).appendingPathComponent(".madeira-keep.json")); try! fm.moveItem(at: ItchKeep.aside(t), to: ItchKeep.carrying(t))
    ItchKeep.recover(t); ok(get("Fail/Game.exe") == "exe2" && get("Fail/save/slot1.sav") == "progress", "closed while the files moved: the rest moves at the next start")
    ItchKeep.undo(t); ItchKeep.recover(t); ok(get("Fail/save/slot1.sav") == "progress", "after that nothing happens any more") }
do { let t = root.appendingPathComponent("Off"); game("Off", ""); next("Off", ""); try! ItchKeep.replace(t, with: staging("Off"), keepOld: false); ItchKeep.finish(t, installed: nil, oldProgram: nil)
    ok(get("Off/save/slot1.sav") == nil && get("Off/Game.exe") == "exe2", "0: the whole folder is replaced, as before") }
"""
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d); (p / "main.swift").write_text("import Foundation\n" + arch[arch.index("enum ItchKeep {"):] + MAIN); (p / "r").mkdir()
    b = subprocess.run([swiftc, "-swift-version", "5", "-o", str(p / "t"), str(p / "main.swift")], capture_output=True, text=True)
    if b.returncode: print("FAIL does not build\n" + "\n".join(l for l in b.stderr.splitlines() if "error:" in l)[:3000]); sys.exit(1)
    o = subprocess.run([str(p / "t"), str(p / "r")], capture_output=True, text=True, timeout=60)
    print(o.stdout + o.stderr[-1500:], end=""); bad += o.returncode != 0 or "FAIL" in o.stdout
sys.exit(bool(bad))
