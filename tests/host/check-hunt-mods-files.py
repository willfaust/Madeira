#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-mods-files: Game details > Mods, eight cases (env.MADEIRA_HUNT_MODS_FILES).

Runs the real ModsCore.swift on real folders, and the real test WCPSection.swift uses to say which graphics package
a game has. Structure only: the call that puts the config lines back before each start (ContentView.swift).
"""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda name: (app / name).read_text(encoding='utf-8')
core, section, store, archive, content = map(read, ('ModsCore.swift', 'WCPSection.swift', 'WCPStore.swift', 'ModsArchive.swift', 'ContentView.swift'))
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


# What an app without the fix does at a start: nothing.
shim = '' if 'func restoreConfig()' in core else 'extension ModStore { func restoreConfig() -> Bool { false } }\n'
shim += '' if 'enum ModFilesFix' in core else 'enum ModFilesFix { static var on = false }\n'
uses = store[store.index('    static func uses('):store.index("    /// `config` with the game's line for")] if 'static func uses(' in store else ''
using = section[section.index('let using = ') + 12:]
using = using[:using.index('\n')]
shim += 'enum WCPStore {\n' + uses + '}\nstruct Package { let name: String }\nfunc using(_ config: String, key: String, p: Package) -> Bool { ' + using + ' }\n'

MAIN = r'''
import Foundation
let fm = FileManager.default
let scratch = fm.temporaryDirectory.appendingPathComponent("hunt-mods-\(getpid())", isDirectory: true)
if CommandLine.arguments.contains("off") { ModFilesFix.on = false }
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
func write(_ data: Data, _ url: URL) {
    try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! data.write(to: url)
}
func write(_ text: String, _ url: URL) { write(Data(text.utf8), url) }
func all(_ folder: URL) -> [String] { ((try? fm.subpathsOfDirectory(atPath: folder.path)) ?? []).sorted() }
final class Bench {
    let base: URL, game: URL, drive: URL
    var config = ""
    var store: ModStore!
    init(_ name: String, _ bethesda: BethesdaGame? = nil) {
        base = scratch.appendingPathComponent(name); drive = base.appendingPathComponent("drive_c"); game = drive.appendingPathComponent("Games/Game")
        write("exe", game.appendingPathComponent("Game.exe"))
        try! fm.createDirectory(at: drive.appendingPathComponent("users/mobile"), withIntermediateDirectories: true)
        store = ModStore(folder: base.appendingPathComponent("store"),
                         game: ModGame(id: name, gameFolder: game, drive: drive, program: "Game.exe", bethesda: bethesda,
                                       readConfig: { [unowned self] in self.config }, writeConfig: { [unowned self] in self.config = $0 }))
    }
    func add(_ id: String, _ files: [String], target: String = "", dlls: [String]? = nil) {
        for f in files { write("\(id) \(f)", store.folder.appendingPathComponent("\(id)/files/\(f)")) }
        try! store.add(id: id, name: id, content: "\(id)/files", target: target, kind: .plain, dlls: dlls)
        try! store.enable(id)
    }
}

// 1
do {
    let b = Bench("update", .skyrimSE)
    let list = b.drive.appendingPathComponent("users/mobile/AppData/Local/Skyrim Special Edition/plugins.txt")
    write("*Other.esp\r\n", list)
    b.add("v1", ["Foo.esp"], target: "Data"); b.add("v2", ["foo.esp"], target: "Data")
    try! b.store.remove("v1")
    let text = try! String(contentsOf: list, encoding: .utf8)
    check(text.lowercased().contains("*foo.esp") && text.contains("*Other.esp"), "old-version-removed: the new version's plugin stays in plugins.txt")
    try! b.store.remove("v2")
    check(try! String(contentsOf: list, encoding: .utf8) == "*Other.esp\r\n", "old-version-removed: it goes with the last mod that has it")
}
// 2
do {
    let b = Bench("accent", .falloutNV)
    let list = b.drive.appendingPathComponent("users/mobile/AppData/Local/FalloutNV/plugins.txt")
    let before = "FalloutNV.esm\r\nCafé.esp\r\n".data(using: .windowsCP1252)!
    write(before, list)
    b.add("m", ["New.esp"], target: "Data")
    check(try! Data(contentsOf: list) == before + Data("New.esp\r\n".utf8), "accented-list: a plugins.txt that is not UTF-8 keeps its plugins and its bytes")
    try! b.store.remove("m")
    check((try? Data(contentsOf: list)) == before, "accented-list: and is as it was once the mod is gone")
}
// 3
do {
    let b = Bench("case")
    b.add("m", ["Meshes/a.nif", "Meshes/Rocks/c.nif", "meshes/b.nif", "meshes/rocks/d.nif"])
    let made = all(b.game)
    check(made == ["Game.exe", "Meshes", "Meshes/Rocks", "Meshes/Rocks/c.nif", "Meshes/Rocks/d.nif", "Meshes/a.nif", "Meshes/b.nif"], "one-folder: Meshes and meshes of one mod become one folder")
    try! b.store.remove("m")
    check(all(b.game) == ["Game.exe"], "one-folder: and nothing is left after Remove")
}
// 4
do {
    let zip = scratch.appendingPathComponent("bep")
    write("d", zip.appendingPathComponent("BepInEx/plugins/MyMod/MyMod.dll")); write("x", zip.appendingPathComponent("BepInEx/plugins/MyMod/Data/table.json"))
    let found = ModLayout.find(in: zip)
    check(found.kind == .bepinex && found.root.lastPathComponent == "bep", "bepinex-data: a plugin with a Data folder of its own keeps its BepInEx folder")
    let own = scratch.appendingPathComponent("own")
    write("d", own.appendingPathComponent("BepInEx/plugins/a.dll")); write("x", own.appendingPathComponent("Data/a.txt"))
    check(ModLayout.find(in: own).root.lastPathComponent == "own" && ModLayout.find(in: own).kind == .gameFolder, "bepinex-data: a mod with the game's Data beside BepInEx is as before")
}
// 5
do {
    let xml = """
    <config><moduleName>M</moduleName><installSteps order="Explicit">
    <installStep name="Game"><optionalFileGroups><group name="g" type="SelectExactlyOne"><plugins order="Explicit">
    <plugin name="A"><files/><conditionFlags><flag name="v">a</flag></conditionFlags><typeDescriptor><type name="Recommended"/></typeDescriptor></plugin>
    <plugin name="B"><files/><conditionFlags><flag name="v">b</flag></conditionFlags><typeDescriptor><type name="Optional"/></typeDescriptor></plugin>
    </plugins></group></optionalFileGroups></installStep>
    <installStep name="Patches"><optionalFileGroups><group name="p" type="SelectAny"><plugins order="Explicit">
    <plugin name="PatchA"><files><file source="a.esp" destination="a.esp"/></files><typeDescriptor><dependencyType><defaultType name="NotUsable"/><patterns><pattern><dependencies><flagDependency flag="v" value="a"/></dependencies><type name="Required"/></pattern></patterns></dependencyType></typeDescriptor></plugin>
    <plugin name="PatchB"><files><file source="b.esp" destination="b.esp"/></files><typeDescriptor><dependencyType><defaultType name="NotUsable"/><patterns><pattern><dependencies><flagDependency flag="v" value="b"/></dependencies><type name="Required"/></pattern></patterns></dependencyType></typeDescriptor></plugin>
    <plugin name="Extra"><files><file source="c.esp" destination="c.esp"/></files><typeDescriptor><type name="Optional"/></typeDescriptor></plugin>
    </plugins></group></optionalFileGroups></installStep>
    </installSteps></config>
    """
    var c = FomodChoices(try! FomodConfig.parse(Data(xml.utf8)))
    c.prepare(0); c.prepare(1); c.toggle(1, 0, 2)          // page 1 as it is, page 2: Extra too
    c.toggle(0, 0, 1); c.prepare(1)                        // Back, B instead, Next
    check(c.items.map(\.source) == ["b.esp", "c.esp"], "installer-back: another choice on an earlier page brings its patch, not the first one's; own picks stay")
}
// 6
do {
    let zip = scratch.appendingPathComponent("mac")
    write("t", zip.appendingPathComponent("My Mod/textures/a.dds")); write("r", zip.appendingPathComponent("__MACOSX/My Mod/textures/._a.dds"))
    let found = ModLayout.find(in: zip)
    check(found.root.lastPathComponent == "My Mod" && found.kind == .data, "mac-zip: the mod's own folder is found beside __MACOSX")
    let b = Bench("macflat")
    b.add("m", ["a.asi", "__MACOSX/._a.asi"])
    check(all(b.game) == ["Game.exe", "a.asi"], "mac-zip: __MACOSX is not put in the game's folder")
}
// 7
do {
    let b = Bench("reset")
    b.config = "d3d11 = dxmt\n"
    b.add("wide", ["dinput8.dll"], dlls: ["dinput8"])
    let had = b.config.contains("dinput8=n,b")
    b.config = "env.MADEIRA_EC_HOOK_TRACE = 0\n"           // Reset to Recommended writes the list alone
    _ = b.store.restoreConfig()
    check(had && b.config.hasPrefix("env.MADEIRA_EC_HOOK_TRACE = 0\n") && b.config.contains("dinput8=n,b"), "after-reset: the line a mod loads through is back at the next start")
    let once = b.config
    check(!b.store.restoreConfig() && b.config == once, "after-reset: nothing is written when it is there")
    try! b.store.disable("wide")
    check(!b.config.contains("dinput8"), "after-reset: it goes when the mod is off")
    b.config = "x = 1\n"
    check(!b.store.restoreConfig() && b.config == "x = 1\n", "after-reset: a mod that is off adds nothing")
}
// 8
do {
    let config = "d3d11 = dxvk\nd3d11-package = dxvk-2.4.1\n"
    check(!using(config, key: "d3d11-package", p: Package(name: "dxvk-2.4")) && using(config, key: "d3d11-package", p: Package(name: "dxvk-2.4.1")), "package-name: dxvk-2.4 is not shown as used (or taken out) when the game uses dxvk-2.4.1")
}
try? fm.removeItem(at: scratch)
'''

compiler = shutil.which('swiftc')
if not compiler:
    print('FAIL: no swiftc on PATH'); sys.exit(1)
with tempfile.TemporaryDirectory(prefix='hunt-mods-') as directory:
    d = Path(directory)
    (d / 'main.swift').write_text(shim + MAIN, encoding='utf-8')
    built = subprocess.run([compiler, '-swift-version', '5', str(app / 'ModsCore.swift'), str(d / 'main.swift'), '-o', str(d / 'run')], capture_output=True, text=True)
    check(built.returncode == 0, 'the real ModsCore.swift compiles' + ('' if built.returncode == 0 else '\n' + built.stderr[-3000:]))
    if built.returncode == 0:
        run = subprocess.run([str(d / 'run')], capture_output=True, text=True, timeout=60)
        for line in run.stdout.splitlines():
            check(line.startswith('PASS: '), line[6:])
        check(run.returncode == 0, 'it ran to the end ' + run.stderr[-500:])
        if 'enum ModFilesFix' in core:
            off = subprocess.run([str(d / 'run'), 'off'], capture_output=True, text=True, timeout=60).stdout
            names = {line[6:].split(':')[0] for line in off.splitlines() if line.startswith('FAIL: ')}
            check(names == {'old-version-removed', 'accented-list', 'one-folder', 'bepinex-data', 'installer-back', 'mac-zip', 'after-reset'}, f'switch at 0: the old behaviour {sorted(names)}')
check('ModFilesFix.on = MadeiraConfig.flag("MADEIRA_HUNT_MODS_FILES")' in archive, 'structure only: the switch is read')
calls = content.split('BCDLaunch.applyLibrary(entry)\n')
check(len(calls) == 4 and all(c.rstrip(' ').splitlines()[-1].strip().startswith('ModInstaller.restoreConfigLines(entry)') for c in calls[:3]),
      "after-reset (structure only): both ways to start a game put the lines back before its config is read")
print('FAILED' if failures else 'ALL PASS', failures)
sys.exit(1 if failures else 0)
