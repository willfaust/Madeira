#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Game details > Display > Graphics (app/Madeira/GraphicsPresets.swift, graphics-presets).

Source checks (every host): the file is in the app target, the picker sits in Display and
only shows for a game with a preset, the launch calls atLaunch, the off switch
env.MADEIRA_GRAPHICS_PRESETS is in the catalog, a preset owns both frame-generation switches.

Swift fixture (skipped without a compiler; --require-swift makes that a failure): GraphicsPresets.swift
with GameIniFiles.swift's model part on a temporary drive_c: only the named keys change,
encoding and line endings stay, one .madeira-orig backup, Game's own restores byte for byte,
unsafe paths are refused, off = 0 hides every preset.
"""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from targets import main_project

parser = argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
args = parser.parse_args()

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def check(cond, what):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + what)
    failures += not cond


gp = (app / 'GraphicsPresets.swift').read_text(encoding='utf-8')
lib = (app / 'Library.swift').read_text(encoding='utf-8')
project = main_project((root / 'app/Madeira.xcodeproj/project.pbxproj').read_text(encoding='utf-8'))
catalog = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')

check(sum('GraphicsPresets.swift' in line for line in project.splitlines()) == 4, 'GraphicsPresets.swift is in the app target')
check('var graphicsPreset: String?' in lib, 'LibraryEntry keeps the choice (nil = the game\'s own)')
check('GraphicsPresets.atLaunch(entry: self)' in lib, 'the launch writes the tier again and dumps the game\'s settings files')
check('if let preset = GraphicsPresets.preset(forSteamAppID: entry.steamAppID)' in lib and 'Picker("Graphics"' in lib,
      'the Graphics picker shows only for a game with a preset')
check(lib.index('Picker("Graphics"') < lib.index('Picker("MetalFX upscaling"'), 'the picker sits above MetalFX in Display')
check('"env.MADEIRA_GRAPHICS_PRESETS"' in catalog, 'catalog lists env.MADEIRA_GRAPHICS_PRESETS')
check('MadeiraConfig.get("env.MADEIRA_GRAPHICS_PRESETS") != "0"' in gp, 'off switch: env.MADEIRA_GRAPHICS_PRESETS = 0')
check('entry.frameGeneration = c.frameGeneration' in gp and 'entry.frameGeneration = nil' in gp,
      'a preset owns frame generation (never two frame generators)')
check('steamAppID: 1245620' in gp, 'Elden Ring (1245620) has a preset')

source = (app / 'GameIniFiles.swift').read_text(encoding='utf-8')
helpers = (app / 'IniSettingHelp.swift').read_text(encoding='utf-8')
model = source[:source.index('// MARK: Views')].replace('import SwiftUI\n', '').replace('import UniformTypeIdentifiers\n', '')

stubs = r'''
import Foundation
enum MadeiraConfig { static var values: [String: String] = [:]; static func get(_ k: String) -> String? { values[k] } }
final class LogStore { static let shared = LogStore(); var lines: [String] = []; func log(_ s: String) { lines.append(s) } }
struct LibraryEntry {
    var title = "Elden Ring"; var steamAppID: Int? = 1245620; var relativePath = "Games/ER/eldenring.exe"
    var metalFXUpscale: Double? = 2; var frameGeneration: Bool? = true; var resolution = "native"; var graphicsPreset: String?
}
'''
main_swift = r'''
import Foundation
let drive = URL(fileURLWithPath: CommandLine.arguments[1])
let file = "users/steamuser/AppData/Roaming/G/settings.ini"
let url = drive.appendingPathComponent(file)
let original = try! Data(contentsOf: url)
let edits = [GraphicsPresets.Edit(file: file, section: "Graphics", key: "Quality", value: "Low"),
             GraphicsPresets.Edit(file: file, section: "Graphics", key: "NewKey", value: "7"),
             GraphicsPresets.Edit(file: "../escape.ini", section: "", key: "a", value: "1"),
             GraphicsPresets.Edit(file: "/abs.ini", section: "", key: "a", value: "1"),
             GraphicsPresets.Edit(file: "x/readme.txt", section: "", key: "a", value: "1"),
             GraphicsPresets.Edit(file: file, section: "Graphics", key: "Two", value: "a\nb")]
print("safe=" + edits.map { GraphicsPresets.safe($0) ? "1" : "0" }.joined())
let r = GraphicsPresets.write(edits, drive: drive)
print("wrote=\(r.wrote)")
let after = String(decoding: try! Data(contentsOf: url), as: UTF8.self)
print("crlf=\(after.contains("Quality=Low\r\n") && !after.contains("Quality=High"))")
print("kept=\(after.contains("; keep me\r\n") && after.contains("Other=1\r\n"))")
print("added=\(after.contains("NewKey=7"))")
print("backup=\((try? Data(contentsOf: URL(fileURLWithPath: url.path + GraphicsPresets.backupSuffix))) == original)")
_ = GraphicsPresets.write([GraphicsPresets.Edit(file: file, section: "Graphics", key: "Quality", value: "Mid")], drive: drive)
print("backupOnce=\((try? Data(contentsOf: URL(fileURLWithPath: url.path + GraphicsPresets.backupSuffix))) == original)")
print("restored=\(GraphicsPresets.restore(edits, drive: drive))")
print("same=\((try? Data(contentsOf: url)) == original)")
print("missing=\(GraphicsPresets.write([GraphicsPresets.Edit(file: "nope/a.ini", section: "", key: "a", value: "1")], drive: drive).skipped.count)")
var e = LibraryEntry()
let p = GraphicsPresets.preset(forSteamAppID: 1245620)!
GraphicsPresets.apply(.faster, preset: p, entry: &e)
print("faster=\(e.metalFXUpscale.map { "\($0)" } ?? "nil"),\(e.frameGeneration.map { "\($0)" } ?? "nil")")
e.frameGeneration = true
GraphicsPresets.apply(nil, preset: p, entry: &e)
print("own=\(e.metalFXUpscale == nil && e.frameGeneration == nil)")
print("other=\(GraphicsPresets.preset(forSteamAppID: 42) == nil),\(GraphicsPresets.preset(forSteamAppID: nil) == nil)")
MadeiraConfig.values["env.MADEIRA_GRAPHICS_PRESETS"] = "0"
print("off=\(GraphicsPresets.preset(forSteamAppID: 1245620) == nil)")
e.metalFXUpscale = 2
GraphicsPresets.apply(.faster, preset: p, entry: &e)
print("offApply=\(e.metalFXUpscale == 2)")
print("logged=\(LogStore.shared.lines.contains { $0.hasPrefix("[preset] game=Elden Ring tier=faster") })")
'''

compiler = shutil.which('swiftc')
if not compiler:
    print('SKIP: Swift compiler unavailable locally; macOS CI must run this check with --require-swift')
    failures += args.require_swift
else:
    with tempfile.TemporaryDirectory(prefix='madeira-gp-') as directory:
        t = Path(directory)
        for name, text in (('GameIniFiles.swift', model), ('IniSettingHelp.swift', helpers), ('Stubs.swift', stubs),
                           ('GraphicsPresets.swift', gp), ('main.swift', main_swift)):
            (t / name).write_text(text, encoding='utf-8')
        binary = t / 'gp'
        build = subprocess.run([compiler, '-swift-version', '5'] + [str(t / n) for n in (
            'GameIniFiles.swift', 'IniSettingHelp.swift', 'Stubs.swift', 'GraphicsPresets.swift', 'main.swift')] + ['-o', str(binary)])
        check(build.returncode == 0, 'GraphicsPresets.swift compiles with GameIniFiles.swift\'s model part')
        if build.returncode == 0:
            drive = t / 'drive_c'
            ini = drive / 'users/steamuser/AppData/Roaming/G/settings.ini'
            ini.parent.mkdir(parents=True)
            (drive / 'x').mkdir()
            ini.write_bytes(b'; keep me\r\n[Graphics]\r\nQuality=High\r\nOther=1\r\n')
            run = subprocess.run([str(binary), str(drive)], capture_output=True, text=True, env={'HOME': directory})
            out = dict(line.split('=', 1) for line in run.stdout.splitlines() if '=' in line)
            check(run.returncode == 0, 'fixture runs' + ('' if run.returncode == 0 else ': ' + run.stderr[-400:]))
            check(out.get('safe') == '110000', f'only safe edits pass (no "..", no leading /, settings files only, one line): {out.get("safe")}')
            check(out.get('wrote') == '2', f'both safe keys written: {out.get("wrote")}')
            check(out.get('crlf') == 'true', 'the named key changed, CRLF kept')
            check(out.get('kept') == 'true', 'comments and other keys stay')
            check(out.get('added') == 'true', 'a key the file lacks is added (INI)')
            check(out.get('backup') == 'true' and out.get('backupOnce') == 'true', 'one .madeira-orig backup of the original, not overwritten later')
            check(out.get('restored') == '1' and out.get('same') == 'true', "Game's own restores the file byte for byte")
            check(out.get('missing') == '1', 'a file the game does not have is skipped, not created')
            check(out.get('faster') == '1.5,nil', f'Faster sets MetalFX 1.5 and clears frame generation: {out.get("faster")}')
            check(out.get('own') == 'true', "Game's own clears MetalFX and frame generation")
            check(out.get('other') == 'true,true', 'no preset for other games or games without a Steam id')
            check(out.get('off') == 'true' and out.get('offApply') == 'true', 'env.MADEIRA_GRAPHICS_PRESETS = 0: no picker, apply does nothing')
            check(out.get('logged') == 'true', '[preset] log line')

print('graphics-presets: ' + ('PASS' if not failures else f'FAIL ({failures})'))
sys.exit(1 if failures else 0)
