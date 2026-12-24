#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Add a Game opens a drive added in Settings (a symlink in drive_c/External).

Runs the shipped listing code of ExecutableBrowser and LibraryModel.relativeToDrive on
temporary folders. Apple's contentsOfDirectory(at:) fails with ENOTDIR on a symlink;
Linux Foundation follows it, so a stand-in gives the listing Apple's behaviour.
Needs swiftc on PATH.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
library = (root / 'app/Madeira/Library.swift').read_text()
catalog = (root / 'build/tools/gen-config-catalog.py').read_text()
assert '"env.MADEIRA_BROWSER_FOLLOW_LINKS"' in catalog, 'catalog entry'


def block(text, start):
    brace = text.index('{', start)
    depth, end = 1, brace + 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end]


method = block(library, library.index('    static func relativeToDrive('))
browser = block(library, library.index('struct ExecutableBrowser: View'))
task = block(browser, browser.index('.task {'))
listing = block(task, task.index('do {'))[len('do {'):-1]
assert 'contentsOfDirectory(at: listed' in listing
listing = listing.replace('FileManager.default.contentsOfDirectory(at:', 'appleContents(at:')

source = r"""
import Foundation
struct ExternalRoot { let name: String; let path: String }
final class ExternalDrives { static let shared = ExternalDrives(); var roots: [ExternalRoot] = [] }
enum MadeiraConfig { static var on = true; static func flag(_ name: String) -> Bool { on } }
struct LibraryModel {
    static let programExtensions: Set<String> = ["exe", "bat", "cmd"]
    static var drive: URL { URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath().standardizedFileURL }
""" + method + r"""
}
func appleContents(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options: FileManager.DirectoryEnumerationOptions) throws -> [URL] {
    var info = stat()
    if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
        throw NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 20)])
    }
    return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: options)
}
func list(_ folder: URL) throws -> [URL] {
    var files: [URL] = []
""" + listing + r"""
    return files
}
let fm = FileManager.default
let base = LibraryModel.drive.deletingLastPathComponent()
let picked = base.appendingPathComponent("phone/Downloads", isDirectory: true)
let outside = base.appendingPathComponent("outside", isDirectory: true)
let links = LibraryModel.drive.appendingPathComponent("External", isDirectory: true)
for folder in [picked.appendingPathComponent("Game/bin"), outside, links, LibraryModel.drive.appendingPathComponent("users/mobile/Desktop")] {
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
}
for file in ["setup.exe", "notes.txt", "Game/game.exe", "Game/bin/tool.bat"] { try Data().write(to: picked.appendingPathComponent(file)) }
try Data().write(to: outside.appendingPathComponent("other.exe"))
try fm.createSymbolicLink(at: links.appendingPathComponent("Downloads"), withDestinationURL: picked)
try fm.createSymbolicLink(at: picked.appendingPathComponent("escape"), withDestinationURL: outside)
try fm.createSymbolicLink(at: links.appendingPathComponent("Gone"), withDestinationURL: base.appendingPathComponent("unplugged"))
ExternalDrives.shared.roots = [ExternalRoot(name: "Downloads", path: picked.resolvingSymlinksInPath().path)]
var failed = 0
func expect(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failed += 1 } }
let top = try list(links)
expect(top.map(\.lastPathComponent) == ["Downloads"] && top[0].hasDirectoryPath, "the added drive is listed as a folder")
let inside = try list(top[0])
expect(inside.map(\.lastPathComponent) == ["Game", "setup.exe"], "it opens: folder first, program, no other files, no link that leaves it")
let game = try list(inside[0])
expect(game.map(\.lastPathComponent) == ["bin", "game.exe"], "a folder on it opens")
expect(LibraryModel.relativeToDrive(game[1]) == "External/Downloads/Game/game.exe", "its program keeps the drive's own path")
expect((try? list(LibraryModel.drive.appendingPathComponent("users/mobile"))).map { $0.map(\.lastPathComponent) } == ["Desktop"], "ordinary folders are unchanged")
expect((try? list(links.appendingPathComponent("Gone"))) == nil, "a drive that is gone still gives an error")
MadeiraConfig.on = false
do { _ = try list(top[0]); expect(false, "switch off gives the old error") }
catch { expect((error as NSError).code == 256, "switch off gives the old error (256)") }
exit(failed == 0 ? 0 : 1)
"""

with tempfile.TemporaryDirectory(prefix='madeira-browser-link-') as tmp:
    folder = Path(tmp).resolve()
    (folder / 'main.swift').write_text(source)
    subprocess.run(['swiftc', '-o', str(folder / 'check'), str(folder / 'main.swift')], check=True)
    subprocess.run([str(folder / 'check'), str(folder / 'drive_c')], check=True)
print('check-browser-link-open: PASS')
