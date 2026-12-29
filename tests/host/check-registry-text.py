#!/usr/bin/env python3
"""Reading a few sections of Wine's system.reg (app/Madeira/RegistryText.swift). Compiles the production
readers (SteamCloudPaths.profileName, DockGameSession.decide, the installer records) and compares each
with the same production parser given the whole file: generated registries with repeated sections, names
that begin other names, escaped quotes, other case, CRLF, cut ends and invalid UTF-8, and a missing file.
The text that reaches the parsers must be the wanted sections only, never the whole file, unless
env.MADEIRA_REG_SECTIONS = 0 asks for it. From domainus's Madeira fork (f568ddf).
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
cloud, installers, session = ((app / name).read_text(encoding='utf-8') for name in
                                   ('SteamCloud.swift', 'DockInstallers.swift', 'DockGameSession.swift'))
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition: failures += 1


def function(source, start):
    text = source[source.index('    static func ' + start):]
    return text[:text.index('\n    }\n') + 7]


def line(source, start):
    text = source[source.index('    static func ' + start):]
    return text[:text.index('\n') + 1]


profile = function(cloud, 'profileName(prefix: URL)')
decide = function(session, 'decide(prefix: URL')
prepare = function(installers, 'prepare(_ game: DockGame')
reads = prepare[prepare.index('        let headers = '):prepare.index('        let items = ')]
for label, source in [('profileName', profile), ('decide', decide), ('prepare', reads)]:
    require('RegistryText.sections(' in source and 'String(contentsOf' not in source and 'Data(contentsOf' not in source,
            f'{label} reads the registry through RegistryText')
require((root / 'app/Madeira.xcodeproj/project.pbxproj').read_text().count('RegistryText.swift') == 6, 'the project compiles RegistryText.swift')
text = (app / 'RegistryText.swift').read_text(encoding='utf-8')
require('mapped' not in text.replace('not mapped', '').lower(), 'the registry is read, not mapped (wineserver truncates a linked file in place)')

run_type = installers[installers.index('struct SteamInstallRun'):]
run_type = run_type[:run_type.index('\n}\n') + 3]
production = ('import Foundation\n' + run_type
              + 'enum SteamInstallScripts {\n' + line(installers, 'escape(') + function(installers, 'keys(_ run') + '}\n'
              + 'struct SteamInstallProcess { let run: SteamInstallRun }\n'
              + 'enum DockInstallScripts {\n' + function(installers, 'recorded(') + '}\n'
              + 'func records(_ found: [SteamInstallProcess], prefix: URL) -> [SteamInstallRun.Hive: String] {\n' + reads + '        return registry\n}\n'
              + 'enum SteamCloudPaths {\n' + profile + '}\n'
              # The same function on the whole file, as it was before RegistryText.
              + 'enum Whole {\n' + profile.replace('RegistryText.sections(', 'Whole.sections(')
              + '''    static func sections(of file: URL, startingWith: [String]) -> String? {
        (try? Data(contentsOf: file)).flatMap { String(data: $0, encoding: .utf8) }
    }
}
enum MadeiraConfig {
    static func parse(_ text: String) -> [String: String] { [:] }
    static func get(_ key: String) -> String? { nil }
    nonisolated(unsafe) static var whole = false
    static func flag(_ name: String, fallback: Bool = true) -> Bool { name == "MADEIRA_REG_SECTIONS" && whole ? false : fallback }
}
''')
checks = r'''
import Foundation

var failures = 0
func expect(_ ok: Bool, _ text: String) { if !ok { print("FAIL: " + text); failures += 1 } }
struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return (state >> 29) ^ state }
}
let fm = FileManager.default
let prefix = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let system = prefix.appendingPathComponent("system.reg")

let runs = [("DXSetup", #"Software\Valve\Steam\Apps\CommonRedist\DirectX\Jun2010"#, SteamInstallRun.Hive.machine),
            (#"a "quoted" name"#, #"Software\Valve\Steam\Apps\CommonRedist\.NET\4.8"#, .machine),
            ("x64", #"Software\Valve\Steam\Apps\CommonRedist\vcredist\2019"#, .machine),
            ("Été", #"Software\Éditeur\Jeu"#, .machine), ("user", #"Software\Publisher"#, .user)]
    .map { SteamInstallRun(name: $0.0, hive: $0.2, key: $0.1, value: 1) }
let found = runs.map { SteamInstallProcess(run: $0) }

/// Every reader against its parser on the whole file. Returns the results.
@discardableResult func compare(_ bytes: Data?, _ what: String) -> (profile: String?, services: [String], values: [UInt32?]) {
    for name in ["system.reg", "user.reg"] {
        let file = prefix.appendingPathComponent(name)
        try? fm.removeItem(at: file)
        if let bytes { try! bytes.write(to: file) }
    }
    let whole = Whole.sections(of: system, startingWith: []) ?? ""
    let name = SteamCloudPaths.profileName(prefix: prefix)
    expect(name == Whole.profileName(prefix: prefix), "\(what): profileName \(name ?? "nil")")
    let services = DockGameSession.decide(prefix: prefix, gameConfig: nil).services
    expect(services == DockGameSession.foreignAutoStartServices(systemReg: whole), "\(what): services \(services)")
    let text = records(found, prefix: prefix)
    let values = runs.map { DockInstallScripts.recorded($0, in: text[$0.hive]!) }
    expect(values == runs.map { DockInstallScripts.recorded($0, in: whole) }, "\(what): installer records \(values)")
    return (name, services.map(\.name), values)
}

let profiles = #"[Software\\Microsoft\\Windows NT\\CurrentVersion\\ProfileList"#
func headers(_ run: SteamInstallRun) -> [String] { SteamInstallScripts.keys(run).map { "[" + SteamInstallScripts.escape($0) } }
let names = [profiles, profiles + #"\\S-1-5-18"#, profiles + #"\\S-1-5-21-0-0-0-1000"#, profiles + #"\\S-1-5-21-7-7-7-1001"#,
             profiles.replacingOccurrences(of: #"Software\\"#, with: #"Software\\Wow6432Node\\"#) + #"\\S-1-5-21-3"#,
             #"[System\\CurrentControlSet\\Services"#, #"[System\\CurrentControlSet\\Services\\Launcher"#,
             #"[System\\CurrentControlSet\\Services\\Launcher\\Parameters"#, #"[System\\CurrentControlSet\\ServicesOther\\Not"#,
             #"[System\\ControlSet001\\Services\\Hidden"#, #"[Software\\Classes\\.txt"#, #"[Software\\Classes\\a\[b\]"#]
    + runs.flatMap(headers) + runs.flatMap(headers).map { $0 + "2" } + runs.flatMap(headers).map { $0 + #"\\Sub"# }
let values = [#""ProfileImagePath"="C:\\users\\mythic""#, #""ProfileImagePath"=str(2):"%SystemDrive%\\Users\\someone""#, #""Flags"=dword:00000000"#,
              #""Start"=dword:00000002"#, #""Type"=dword:00000010"#, #""ImagePath"="C:\\Program Files\\Launcher\\svc.exe""#,
              #""ImagePath"=str(2):"%SystemRoot%\\x.exe""#, #""DXSetup"=dword:00000001"#, #""dxsetup2"=dword:00000009"#, #""X64"=dword:00000003"#,
              #""a \"quoted\" name"=dword:00000002"#, #""Été"=dword:00000001"#, #""user"=dword:00000001"#,
              #""Text"="[Software\\Fake]""#, "\"Data\"=hex:01,02,\\\n  03,04", "#time=1dcd350be5d5f3c", ""]

// The plain case first, with known answers, so that two equal wrong answers cannot pass.
let plain = "WINE REGISTRY Version 2\n;; All keys relative to REGISTRY\\\\Machine\n\n#arch=win64\n\n"
    + names.map { $0 + "] 1776969665\n" + values.filter { !$0.contains("SystemRoot") }.joined(separator: "\n") + "\n" }.joined(separator: "\n")
let answer = compare(Data(plain.utf8), "plain")
expect(answer.profile == "mythic" && answer.services == ["Launcher"] && answer.values == [1, 2, 3, 1, 1], "known answers: \(answer)")
let part = RegistryText.sections(of: system, startingWith: [#"[system\\currentcontrolset\\services\\"#])!
expect(part.hasPrefix(#"[System\\CurrentControlSet\\Services\\Launcher]"#) && part.components(separatedBy: "\n[").count == 2 && part.utf8.count < plain.utf8.count / 10,
       "only the matching sections are returned")
expect(RegistryText.sections(of: system, startingWith: ["[None"]) == "" && RegistryText.sections(of: system, startingWith: []) == "", "no match is an empty text")
// A key with a non-ASCII name is searched by the part before it, so it may bring other sections along.
let ascii = found.filter { $0.run.key.utf8.allSatisfy { $0 < 0x80 } }
expect(records(ascii, prefix: prefix).values.allSatisfy { !$0.contains("Classes") && !$0.contains("ProfileList") }, "the installer records leave the other sections out")
let invalid = Data(plain.utf8) + [0xff, 0xfe, 0x0a]
expect(compare(invalid, "invalid UTF-8").profile == nil, "a file that is not UTF-8 names no profile")
expect(compare(nil, "missing file").profile == nil && RegistryText.sections(of: system, startingWith: ["["]) == nil, "a missing file names no profile")
compare(Data(), "empty file")
compare(Data((profiles + #"\\S-1-5-21-0] 1"# + "\n" + values[0]).utf8), "a section at the first byte, no final newline")

var random = Seeded(state: 20261225)
for round in 0..<400 {
    let newline = round % 4 == 0 ? "\r\n" : "\n"
    var text = round % 5 == 0 ? "" : "WINE REGISTRY Version 2" + newline
    for _ in 0..<Int.random(in: 0...25, using: &random) {
        var name = names.randomElement(using: &random)!
        if Int.random(in: 0..<3, using: &random) == 0 { name = Bool.random(using: &random) ? name.uppercased() : name.lowercased() }
        text += name + "] 1776969665" + newline
        for _ in 0..<Int.random(in: 0...7, using: &random) { text += values.randomElement(using: &random)!.replacingOccurrences(of: "\n", with: newline) + newline }
        if Bool.random(using: &random) { text += newline }
    }
    var bytes = Data(text.utf8)
    if round % 3 == 0 { bytes = bytes.prefix(Int.random(in: 0...bytes.count, using: &random)) }
    if round % 7 == 0, !bytes.isEmpty { bytes[bytes.startIndex + Int.random(in: 0..<bytes.count, using: &random)] = 0xc3 }
    compare(bytes, "round \(round)")
    if failures > 5 { break }
}

MadeiraConfig.whole = true
expect(RegistryText.sections(of: system, startingWith: ["[None"]) == Whole.sections(of: system, startingWith: []), "MADEIRA_REG_SECTIONS = 0 gives the whole file")
if failures > 0 { exit(1) }
print("PASS: every reader agrees with its parser on the whole file (400 generated registries)")
'''
with tempfile.TemporaryDirectory(prefix='madeira-registry-text-') as tmp:
    tmp = Path(tmp)
    (tmp / 'production.swift').write_text(production, encoding='utf-8')
    (tmp / 'main.swift').write_text(checks, encoding='utf-8')
    build = subprocess.run([SWIFTC, '-swift-version', '5', '-sanitize=address', '-o', str(tmp / 'check'), str(tmp / 'production.swift'),
                            str(tmp / 'main.swift'), str(app / 'RegistryText.swift'), str(app / 'DockGameSession.swift')])
    require(build.returncode == 0, 'the production readers compile on the host')
    if build.returncode == 0:
        (tmp / 'prefix').mkdir()
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DOCK_GAME_SCM'}
        run = subprocess.run([str(tmp / 'check'), str(tmp / 'prefix')], env=dict(env, ASAN_OPTIONS='detect_leaks=0'), timeout=120)
        require(run.returncode == 0, 'the compiled checks pass under AddressSanitizer')
if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: all registry text checks')
