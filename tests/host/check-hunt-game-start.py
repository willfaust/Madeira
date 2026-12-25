#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""What Play sets up reaches the game (Library.swift, LibraryBCD.swift, ContentView.swift, WineProcessBridge.m).

The real functions are cut out of the sources and run with small stand-ins; the bridge's block is compiled as C.

A6  the 45 second limit of a start that ended took away the starting screen of a later start of the same game.
A7  the Desktop's Windows language, Older NVIDIA card and Pause threads fully switches did nothing.
A8  a game directly on C:\\ (or with C:\\ as its working folder) did not start in C:\\.
off env.MADEIRA_HUNT_GAME_START = 0 behaves as before.
"""
from pathlib import Path
import subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
library, bcd, prefs, view, bridge = ((app / n).read_text(encoding='utf-8') for n in
    ['Library.swift', 'LibraryBCD.swift', 'LibraryPrefs.swift', 'ContentView.swift', 'WineProcessBridge.m'])


def block(text, header, optional=False):
    if optional and header not in text:
        return ''
    start = text.index(header)
    brace = text.index('{', start)
    end, depth = brace + 1, 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end] + '\n'


swift = (app / 'GPUCards.swift').read_text(encoding='utf-8') + '''
enum MadeiraConfig {
    static func flag(_ name: String, fallback: Bool = true) -> Bool { ProcessInfo.processInfo.environment[name].map { $0 != "0" } ?? fallback }
    static func gameValue(_ key: String) -> String? { nil }
    static func get(_ key: String) -> String? { nil }
}
struct LogStore { enum Level { case error }; static let shared = LogStore(); func log(_ text: String, level: Level = .error) {} }
let defaults = UserDefaults(suiteName: "madeira.test." + UUID().uuidString)!
enum SteamService { static func apply(windowsPath: String, steamAppID: Int?) {} }   // (dock-client-service)
enum GameMover { static let keepsSettings = true }
enum GameIniFiles { static let listKey = "ini" }
struct GameProfile { var windowsPath: String; var url: URL? { nil }; var hasSettings: Bool { false } }
struct Metal { var name: String { "Apple" } }
func MTLCreateSystemDefaultDevice() -> Metal? { Metal() }
struct LibraryEntry {
    var id = UUID()
    var title = "Game"
    var windowsPath: String
    var desktop: Bool? = nil
    var steamAppID: Int? = nil
    var launchDirectory = ""
    static func hostURL(ofWindowsPath path: String) -> URL? { nil }
''' + block(library, '    static func folder(of windowsPath: String) -> String {') + '''
    func exportFolder(starts exe: String) {
        let command = (exe: exe, args: "")
        unsetenv("MADEIRA_WORKDIR")
        ''' + block(library, '        if desktop != true, launchDirectory != Self.folder(of: command.exe)') + '''    }
}
enum LateQueue { static let main = Later() }
final class Later: @unchecked Sendable { var work: [() -> Void] = []; func asyncAfter(deadline: DispatchTime, execute: @escaping () -> Void) { work.append(execute) } }
enum TouchControlsHost { static func attach() {} }
final class LibraryModel: @unchecked Sendable {
    static let drive = FileManager.default.temporaryDirectory
    var current: UUID?, preparing: LibraryEntry?, preparingSince = Date()
''' + block(library, '    func prepare(_ entry: LibraryEntry)').replace('DispatchQueue.main', 'LateQueue.main') + '''}
''' \
    + block(prefs, 'enum LibraryPrefs {').replace('UserDefaults.standard', 'defaults') \
    + block(bcd, 'enum D3D9Identity {') + 'enum BCDLaunch {\n' \
    + ''.join(block(bcd, h) for h in ['    static func applyExtras(', '    static func applyGameLocale(', '    static func applyLibrary(', '    static func realSuspend(']) + '''
    static func applyVCRTArm64(_ entry: LibraryEntry?) {}
    static func isUnityIL2CPP(_ entry: LibraryEntry) -> Bool { false }
}
enum ContentView {
''' + block(view, '    static func reassertBCDSwitches(') + r'''}
func say(_ name: String, _ ok: Bool) { print("\(ok ? "PASS" : "FAIL") \(name)") }
func env(_ name: String) -> String { getenv(name).map { String(cString: $0) } ?? "" }

let model = LibraryModel(), game = LibraryEntry(windowsPath: "C:\\Games\\G\\g.exe")
model.prepare(game); model.preparing = nil   // the first start failed
Thread.sleep(forTimeInterval: 0.01)
model.prepare(game)
LateQueue.main.work[0]()
say("A6 a later start of the same game keeps its starting screen", model.preparing != nil)
LateQueue.main.work[1]()
say("   a start that leads nowhere still lets the screen go", model.preparing == nil)

let desktop = LibraryEntry(windowsPath: "C:\\windows\\explorer.exe", desktop: true)
func start(_ entry: LibraryEntry) { BCDLaunch.applyLibrary(entry); ContentView.reassertBCDSwitches(entry) }
start(desktop)
say("   the Desktop without switches gets none", env("MADEIRA_GAME_LOCALE").isEmpty && env("MADEIRA_DXMT_EXTRA").isEmpty && BCDLaunch.realSuspend(desktop) == nil)
LibraryPrefs.setGameLocale(.japanese, for: desktop.windowsPath)
LibraryPrefs.setOlderNvidia(true, for: desktop.windowsPath)
LibraryPrefs.setRealSuspend(true, for: desktop.windowsPath)
start(desktop)
say("A7 the Desktop's Windows language is set", env("MADEIRA_GAME_LOCALE") == "ja")
say("A7 the Desktop's older NVIDIA card is there", env("MADEIRA_DXMT_EXTRA") == D3D9Identity.olderNvidia.options.joined(separator: ";"))
say("A7 the Desktop's Pause threads fully is on", BCDLaunch.realSuspend(desktop)?.value == "1")
LibraryPrefs.setNvidia(true, for: desktop.windowsPath)
start(desktop)
say("A7 both NVIDIA switches together", env("MADEIRA_DXMT_EXTRA").contains("dxgi.customDeviceId=2544") && env("MADEIRA_DXMT_EXTRA").contains("d3d9.customDeviceId=0292"))
let card = GPUCards.all.first { $0.vendor != GPUCards.appleVendor }!
LibraryPrefs.setGPUCard(card.id, for: desktop.windowsPath)
start(desktop)
say("   a chosen card replaces them", env("MADEIRA_DXMT_EXTRA") == GPUCards.dxmtOptions(card, metalName: "Apple").joined(separator: ";"))
start(game)
say("   the next game starts without them", env("MADEIRA_GAME_LOCALE").isEmpty && env("MADEIRA_DXMT_EXTRA").isEmpty && BCDLaunch.realSuspend(game) == nil)

var top = LibraryEntry(windowsPath: "C:\\g.exe"); top.launchDirectory = "C:\\"
top.exportFolder(starts: "explorer.exe")
say("A8 a game on C:\\ in the Wine desktop names its folder", env("MADEIRA_WORKDIR") == "C:\\")
top.exportFolder(starts: "C:\\g.exe")
say("A8 a game on C:\\ started directly names its folder", env("MADEIRA_WORKDIR") == "C:\\")
var usual = game; usual.launchDirectory = "C:\\Games\\G"
usual.exportFolder(starts: "C:\\Games\\G\\g.exe")
say("   a game in its own folder is left to the bridge", env("MADEIRA_WORKDIR").isEmpty)
usual.exportFolder(starts: "explorer.exe")
say("   and named in the Wine desktop", env("MADEIRA_WORKDIR") == "C:\\Games\\G")
'''

first = bridge.index('        const char *launch_workdir = getenv("MADEIRA_WORKDIR");')
last = bridge.index("        } else if (strchr(madeira_exe, '\\\\')", first)
native = r'''#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static const char *g_prefix_path;
static void start(const char *folder) {
    unsetenv("MADEIRA_INITIAL_CWD"); unsetenv("PWD");
    if (folder) setenv("MADEIRA_WORKDIR", folder, 1); else unsetenv("MADEIRA_WORKDIR");
''' + bridge[first:last] + r'''        }
}
static void say(const char *name, const char *folder, const char *want, const char *unix_want) {
    char want_unix[1024], got[1024] = "";
    start(folder);
    const char *cwd = getenv("MADEIRA_INITIAL_CWD");
    snprintf(want_unix, sizeof want_unix, "%s/drive_c%s", g_prefix_path, unix_want);
    int ok = want ? cwd && !strcmp(cwd, want) && getcwd(got, sizeof got) && !strcmp(got, want_unix) : !cwd;
    printf("%s %s\n", ok ? "PASS" : "FAIL", name);
}
int main(int argc, char **argv) {
    g_prefix_path = argv[1];
    say("A8 the bridge starts a game in C:\\ itself", "C:\\", "C:\\", "");
    say("   and in a folder", "C:\\Games", "C:\\Games\\", "/Games");
    say("   and in a folder typed with a backslash", "C:\\Games\\", "C:\\Games\\", "/Games");
    say("   another drive is refused", "D:\\Games", NULL, "");
    return 0;
}
'''

with tempfile.TemporaryDirectory(prefix='hunt-game-start-') as folder:
    folder = Path(folder).resolve()
    (folder / 'main.swift').write_text(swift, encoding='utf-8')
    (folder / 'main.c').write_text(native, encoding='utf-8')
    (folder / 'drive_c/Games').mkdir(parents=True)
    subprocess.run(['swiftc', '-swift-version', '5', '-suppress-warnings', str(folder / 'main.swift'), '-o', str(folder / 'run')], check=True)
    subprocess.run(['cc', '-w', str(folder / 'main.c'), '-o', str(folder / 'native')], check=True)
    run = lambda env=None: subprocess.run([str(folder / 'run')], check=True, capture_output=True, text=True, env=env).stdout
    out = run() + subprocess.run([str(folder / 'native'), str(folder)], check=True, capture_output=True, text=True).stdout
    print(out, end='')
    failed = 'FAIL' in out
    off = run({'MADEIRA_HUNT_GAME_START': '0'})
    same = off.count('FAIL A6') == 1 and off.count('FAIL A7') == 4 and off.count('FAIL A8') == 2 and 'FAIL    ' not in off
    print(('PASS' if same else 'FAIL') + ' off: the switch brings the old behaviour back')
    failed |= not same
print('FAIL' if failed else 'PASS')
sys.exit(1 if failed else 0)
