#!/usr/bin/env python3
"""(manifest-keep) A Steam install record that cannot be read keeps the game's last good entry. The production
Swift (MadeiraDock.swift: DockGame, ManifestKeep, the record scan) compiled and run on the host, synthetic records."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app' / 'Madeira'
SWIFTC = shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
dock = (app / 'MadeiraDock.swift').read_text()


def cut(start, end):
    a = dock.index(start)
    return dock[a:dock.index(end, a)]


body = (cut('/// A game Steam\'s client has installed', '/// Madeira Dock: a small headless host')
        + 'enum MadeiraDock {\n    static func steamLibraries(drive: URL) -> [String] { ["lib/steamapps"] }\n'
        + cut('    static func validAppID', '    /// The client\'s own library, the libraries on C:') + '}\n')

main = r'''
import Foundation
enum SteamSignIn {
    static func flag(_ name: String, default fallback: Bool) -> Bool { getenv(name).map { String(cString: $0) != "0" } ?? fallback }
}
final class LogStore { static let shared = LogStore(); var lines: [String] = []; func log(_ s: String) { lines.append(s) } }
enum ExternalDrives { static var steamLibraries: [String] { [] } }

var failures = 0
func require(_ ok: Bool, _ label: String) { if ok { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 } }
func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }

let drive = URL(fileURLWithPath: CommandLine.arguments[1])
let apps = drive.appendingPathComponent("lib/steamapps")
try! FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
func record(_ id: Int) -> URL { apps.appendingPathComponent("appmanifest_\(id).acf") }
func write(_ id: Int, as holds: Int? = nil) {
    let n = holds ?? id
    try! Data("\"AppState\" { \"appid\" \"\(n)\" \"name\" \"G\(n)\" \"installdir\" \"d\(n)\" \"StateFlags\" \"4\" }".utf8).write(to: record(id))
}
func scan() -> [DockGame] { let g = MadeiraDock.games(drive: drive); drain(); return g }
func said(_ text: String) -> Bool { LogStore.shared.lines.contains { $0.contains(text) } }

setenv("MADEIRA_MANIFEST_KEEP", "1", 1)
for id in [10, 20, 30] { write(id) }
require(scan().map(\.id) == [10, 20, 30] && !ManifestKeep.takeRetry(), "three good records, no retry asked")

try! Data([0, 0, 0, 0]).write(to: record(20))
var games = scan()
require(games.map(\.id) == [10, 20, 30] && games[1].needsRepair == true && games[1].installed, "garbled record: entry kept, needs repair")
require(ManifestKeep.isBroken(20) && !ManifestKeep.isBroken(10), "only the garbled app refuses installs")
require(said("appmanifest_20.acf: NUL bytes (garbled); last good entry kept"), "the skip is logged with its reason")
require(ManifestKeep.takeRetry(), "one more read is asked for")
_ = scan()
require(!ManifestKeep.takeRetry() && LogStore.shared.lines.filter { $0.contains("appmanifest_20") }.count == 1, "retry once, logged once")

try! Data("\"AppState\" { \"appid\" \"30\"".utf8).write(to: record(30))
games = scan()
require(games.count == 3 && games[2].needsRepair == true && said("appmanifest_30.acf: ends early (EOF)"), "cut-off record kept")

write(30, as: 10)
games = scan()
require(games.map(\.id) == [10, 20, 30] && games[0].needsRepair != true && said("holds the record of appid 10"), "another app's record in the file: not a duplicate")

write(20); write(30)
games = scan()
require(games.allSatisfy { $0.needsRepair != true } && !ManifestKeep.isBroken(20), "readable again: repaired")

try! FileManager.default.removeItem(at: record(20))
require(scan().map(\.id) == [10, 30] && said("record file gone: C:/lib/steamapps/appmanifest_20.acf"), "a removed record is dropped and logged")

try! Data("junk".utf8).write(to: record(40))
require(scan().map(\.id) == [10, 30] && ManifestKeep.isBroken(40) && said("appmanifest_40.acf: missing {; no last good entry"), "never read: not listed, install still refused")

setenv("MADEIRA_MANIFEST_KEEP", "0", 1)
try! Data([0]).write(to: record(10))
require(scan().map(\.id) == [30] && !ManifestKeep.isBroken(10) && !ManifestKeep.isBroken(40), "off: dropped as before, nothing refused")

exit(failures == 0 ? 0 : 1)
'''

with tempfile.TemporaryDirectory(prefix='madeira-manifest-keep-') as tmp:
    tmp = Path(tmp)
    (tmp / 'dock.swift').write_text('import Foundation\n#if canImport(Glibc)\nimport Glibc\n#endif\n' + body)
    (tmp / 'main.swift').write_text(main)
    exe = tmp / 'check'
    build = subprocess.run([SWIFTC, '-swift-version', '5', '-o', str(exe), str(tmp / 'main.swift'), str(tmp / 'dock.swift'),
                            str(app / 'SteamKeyValues.swift')])
    if build.returncode:
        print('FAIL: the production scan compiles on the host')
        sys.exit(1)
    sys.exit(subprocess.run([str(exe), str(tmp / 'drive')], env=dict(os.environ, HOME=str(tmp), XDG_CONFIG_HOME=str(tmp))).returncode)
