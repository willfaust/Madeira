#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""(test-defaults) Rule 3 (Dec 9): in internal test builds only log-only / inert switches are ON for every game; the rest
start ON only for their own games; public builds keep the normal defaults.

Source checks (every host): TestDefaults.apply runs right after KillList.apply in MadeiraApp.init; ConfigOption has a
testDefault with a default of "" (so the catalog compiles either way); the generator renders it; every catalog
testDefault is an env. on/off switch with a digit value; WineProcessBridge's per_launch names match TestDefaults.perLaunch;
the stamp script exists; the build-notes generator runs.
Swift fixture (skipped without swiftc; --require-swift makes that a failure): TestDefaults.swift with ConfigOption's
struct: stamp 0 / absent = nothing set (public defaults); stamp 1 = switches set; an explicit madeira.cfg line wins;
the kill list's "0" stays (overwrite 0); env.MADEIRA_TEST_DEFAULTS = 0 = nothing; per-launch and plumbing names refused.
"""
from pathlib import Path
import argparse, importlib.util, os, re, shutil, subprocess, sys, tempfile

ap = argparse.ArgumentParser(); ap.add_argument('--require-swift', action='store_true'); args = ap.parse_args()
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
fails = 0
def check(ok, what):
    global fails
    print(('PASS: ' if ok else 'FAIL: ') + what); fails += not ok

td = (app / 'TestDefaults.swift').read_text(encoding='utf-8')
cc = (app / 'ConfigCatalog.swift').read_text(encoding='utf-8')
ma = (app / 'MadeiraApp.swift').read_text(encoding='utf-8')
wb = (app / 'WineProcessBridge.m').read_text(encoding='utf-8')
pbx = (root / 'app/Madeira.xcodeproj/project.pbxproj').read_text(encoding='utf-8')
gen_src = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')

check(sum('TestDefaults.swift' in l for l in pbx.splitlines()) == 4, 'TestDefaults.swift is in the app target')
i = ma.index('KillList.apply()'); j = ma.index('TestDefaults.apply()')
check(i < j and 'StikJITHelper' not in ma[i:j], 'TestDefaults.apply runs right after KillList.apply, before anything else')
check('let testDefault: String' in cc and 'testDefault: String = ""' in cc, 'ConfigOption.testDefault, default "" (stale catalog still compiles)')
check("testDefault: {swift_str(o[\"testDefault\"])}" in gen_src, 'generator renders testDefault')
check('TestDefaults.logFixes()' in ma and ma.index('TestDefaults.apply()') < ma.index('TestDefaults.logFixes()'),
      '[fixes] line logged once at app start, after the test defaults (job N part B)')
lib = (app / 'Library.swift').read_text(encoding='utf-8')
ae = lib[lib.index('func applyEnvironment() {'):]
check(ae.index('TestDefaults.applyForGame(exe: fixesProgram, steamAppID: steamAppID)') < ae.index('setTransientArguments'),
      'per-game traces set at the start of each launch (applyEnvironment)')
check('let testGames: String' in cc and 'testGames: String = "")' in cc, 'ConfigOption.testGames, default ""')
check('setenv($0, $1, 0)' in td, 'set with overwrite = 0 (kill list and config lines win)')

spec = importlib.util.spec_from_file_location('gencat', root / 'build/tools/gen-config-catalog.py')
gen = importlib.util.module_from_spec(spec); spec.loader.exec_module(gen)
tds = {k: v for k, v in gen.OVERLAY.items() if v.get('testDefault')}
bad = [k for k, v in tds.items() if not (k.startswith('env.') and re.fullmatch(r'[A-Za-z0-9._-]{1,16}', str(v['testDefault'])))]
check(len(tds) > 0 and not bad, f'{len(tds)} catalog testDefaults, all env. options with a short plain value' + (f': bad {bad}' if bad else ''))
traces = [k for k, v in tds.items() if v.get('testRisk') == 'safe' and k in (
    'env.DXMT_D11_TEX_TRACE', 'env.MADEIRA_NEEDLE_SCAN', 'env.MADEIRA_INT2D_LOG', 'env.MADEIRA_FFS_WALK_TRACE',
    'env.MADEIRA_GUEST_REGMEM', 'env.MADEIRA_IMAGE_PATCH_TRACE', 'env.MADEIRA_ILLEGAL_OWNER', 'env.MADEIRA_VA_OCCUPANT_TRACE')]   # batch 3 (202)
nog = [k for k in traces if not re.fullmatch(r'(?:(?:exe:[A-Za-z0-9_.-]+\.exe|steam:\d+)[ ,]?)+', tds[k].get('testGames', ''))]
check(len(traces) == 8 and not nog, 'job L change: every trace starts ON only for its games (exe:/steam: list)' + (f': {nog}' if nog else ''))
never = {'env.MADEIRA_JIT_ALIAS_RELEASE', 'env.MADEIRA_FEX_DECODE_PAST_CALL'}
check(not (never & set(tds)), 'no rule-15 bypass has a test default')
inv = root / 'docs/test-defaults-inventory.tsv'
inv_rows = [l.split('\t') for l in inv.read_text(encoding='utf-8').splitlines()[1:]] if inv.exists() else []
miss = [r[0] for r in inv_rows if len(r) > 2 and r[1] == 'OFF' and r[2] in ('fix', 'diag') and r[0] not in tds and len(r) < 8]
check(inv.exists() and not miss, 'inventory: every default-off fix/diag is ON in test builds or has a reason it is not' + (f': {miss}' if miss else ''))
risky = [k for k, v in tds.items() if v.get('testRisk', '').startswith('risky') and len(v['testRisk']) < 12]
check(not risky, 'every ON-risky test default says why')
every = sorted(k for k, v in tds.items() if not v.get('testGames'))
check(every == ['env.MADEIRA_LOG_OUTBOX'],   # batch 3 (202): no new row for every game
      f'rule 3: only the log-only / inert switches are ON for every game: {every}')
def on_for(key, exe='', appid=None):
    toks = tds.get(key, {}).get('testGames', '').split()
    return any((t.startswith('exe:') and t[4:].lower() == exe.lower()) or (t.startswith('steam:') and int(t[6:]) == appid) for t in toks)
pg = [k for k, v in tds.items() if v.get('testGames')]
wrong = [k for k in pg if on_for(k, 'PlanetCrafter.exe', 1284190)]
check(not wrong, f'rule 3: a game in no list reads OFF for every per-game switch: {wrong}')
check('env.MADEIRA_X64_API_BODIES' not in tds, 'x64-api-bodies: no test default at all (Overwatch 2 own config only; 194 regression)')
check(on_for('env.MADEIRA_GUEST_REGMEM', 're9.exe') and on_for('env.MADEIRA_D3D12_NEW_OPTIONS', '', 3764200)
      and on_for('env.MADEIRA_WINSXS_X64_COMCTL', '', 3764200) and on_for('env.MADEIRA_WINSXS_X64_COMCTL', 'hoi4.exe')
      and on_for('env.MADEIRA_INT2D_LOG', 'BlackOps3.exe') and on_for('env.MADEIRA_FFS_WALK_TRACE', 'Overwatch.exe')
      and on_for('env.MADEIRA_ILLEGAL_OWNER', 'RobloxStudioBeta.exe') and on_for('env.MADEIRA_VA_OCCUPANT_TRACE', '', 284160),
      'batch 3 (202): per-game rows for RE Requiem, HOI4, BO3, Overwatch 2, Roblox Studio, BeamNG')
for _k in ('MADEIRA_EMULATE_MRS', 'MADEIRA_CEF_REAP_BIG', 'MADEIRA_INT2D_LOG', 'MADEIRA_KK_SHAPE_PROBE', 'MADEIRA_GL_TRAP_MISSING',
           'MADEIRA_FAULT_ADDR_LOG', 'MADEIRA_APC_KEEP_INPROC', 'MADEIRA_GNUTLS_NO_CHACHA20', 'MADEIRA_EC_NATIVE_NOWRITE',
           'MADEIRA_TLS_ALERT_TRACE', 'MADEIRA_IMAGE_TAIL_PAGE', 'MADEIRA_GUEST_REGMEM', 'MADEIRA_D3D12_NEW_OPTIONS'):
    check(gen.OVERLAY.get('env.' + _k, {}).get('default') == '0', f'batch 3 (202): env.{_k} is OFF by default in the catalog')
badtok = [(k, t) for k in pg for t in tds[k]['testGames'].split() if not re.fullmatch(r'exe:[^ ,]+\.exe|steam:[0-9]+|dir:[^ ,]+/[^ ,]+', t)]
check(not badtok, f'every per-game token is exe:<name>.exe, steam:<id> or dir:<folder>/<folder>: {badtok}')

m = re.search(r'per_launch\[\] = \{(.*?)\};', wb, re.S)
names = set(re.findall(r'"([A-Z0-9_]+)"', m.group(1))) if m else set()
pl = set(re.findall(r'"([A-Z0-9_]+)"', td[td.index('static let perLaunch'):td.index('static let never')]))
check(names and names == pl, 'TestDefaults.perLaunch = WineProcessBridge per_launch' + ('' if names == pl else f': diff {sorted(names ^ pl)}'))
clash = sorted(k[4:] for k in tds if k[4:] in pl)
check(not clash, 'no test default on a per-launch name' + (f': {clash}' if clash else ''))

# roblox-installer-handoff: a player opens RobloxStudioInstaller.exe, which starts Studio and exits; that session needs Studio's fixes
# and must go on with Studio.
_rb = 'RobloxStudioInstaller.exe'
check(all(on_for('env.' + k, e) for k in ('MADEIRA_UCRT_ATTACH_ORDER', 'MADEIRA_UCRT_GIVE_ALLOC', 'MADEIRA_DESKTOP_ZORDER', 'MADEIRA_WINSXS_AMD64_COMCTL', 'MADEIRA_ILLEGAL_OWNER', 'MADEIRA_IMAGE_PATCH_TRACE') for e in (_rb, 'RobloxStudioBeta.exe')),
      'roblox-installer-handoff: per-game rows cover the installer and Studio')
_mg = {m[0]: (m[1], m[2].split()) for m in re.findall(r'\("(MADEIRA_[A-Z0-9_]+)", "([^"]*)", "([^"]*)"\)', td[td.index('static let moreGames'):td.index('static func autoWanted')])}
_wc = _mg.get('MADEIRA_WAIT_CHILDREN', ('', []))   # one row per name (first wins): shared with unity-short-map (exe:EOSBootstrapper.exe)
_dx = _mg.get('MADEIRA_D3D12_DXBC_SLOTS', ('', []))
check(_dx[0] == '1' and {'exe:DWORIGINS.exe', 'steam:2384580'} <= set(_dx[1]),
      'dxbc-slots: Dynasty Warriors: Origins matches its program and Steam app id')
check(_wc[0] == '1' and [g for g in _wc[1] if 'roblox' in g.lower()] == ['exe:' + _rb],
      'roblox-installer-handoff: of Roblox\'s programs only the installer keeps the session for its child')
check('exe:EOSBootstrapper.exe' in _wc[1], 'unity-short-map: Epic\'s starter keeps the session for its child (same MADEIRA_WAIT_CHILDREN row)')
check(all('exe:' + _rb in _mg.get(k, ('', []))[1] for k in ('MADEIRA_ICMP_CTX_FIX', 'MADEIRA_GUEST_LOG_LIMIT')) and 'MADEIRA_GUEST_LOG' not in _mg,
      'roblox-installer-handoff: network fix and longer error log in the installer session; every log line never for players')
check(all('key: "env.' + k + '"' in (app / 'ConfigCatalog.generated.swift').read_text(encoding='utf-8') for k in _mg),
      'every moreGames switch is in the catalog (autoWanted skips one that is not)')

stamp = root / 'build/tools/set-test-build-stamp.sh'
check(stamp.exists() and os.access(stamp, os.X_OK), 'stamp script build/tools/set-test-build-stamp.sh')
with tempfile.TemporaryDirectory() as d:
    import plistlib
    p = Path(d) / 'Info.plist'; p.write_bytes(plistlib.dumps({'CFBundleIdentifier': 'x'}, fmt=plistlib.FMT_BINARY))
    env = dict(os.environ, PATH='/usr/bin:/bin')
    r1 = subprocess.run(['bash', str(stamp), str(p), '1'], capture_output=True, text=True, env=env)
    v1 = plistlib.loads(p.read_bytes()).get('MadeiraTestBuild')
    r0 = subprocess.run(['bash', str(stamp), str(p), '0'], capture_output=True, text=True, env=env)
    v0 = plistlib.loads(p.read_bytes()).get('MadeiraTestBuild')
    rb = subprocess.run(['bash', str(stamp), str(p), '2'], capture_output=True, text=True, env=env)
    check(r1.returncode == 0 and v1 == '1' and r0.returncode == 0 and v0 == '0' and rb.returncode != 0 and
          p.read_bytes().startswith(b'bplist'), 'stamp script writes 1 / 0, refuses 2, keeps a binary plist binary')

notes = root / 'build/tools/build-notes-fixes.py'
if notes.exists():
    r = subprocess.run([sys.executable, str(notes), '--steps', str(root / 'build/tools/test-defaults-sample-steps.tsv')]
                       if (root / 'build/tools/test-defaults-sample-steps.tsv').exists() else [sys.executable, str(notes)],
                       capture_output=True, text=True)
    check(r.returncode == 0 and 'test build' in r.stdout.lower(), 'build-notes generator runs')
else:
    check(False, 'build-notes generator build/tools/build-notes-fixes.py exists')

struct = cc[cc.index('struct ConfigOption: Identifiable {'):cc.index('enum ConfigCatalog {')]
stubs = r'''
import Foundation
enum MadeiraConfig {
    static var cfg: [String: String] = [:]
    static func get(_ k: String) -> String? { cfg[k] }
    static func flag(_ name: String, fallback: Bool = true) -> Bool {
        if let v = cfg["env." + name] { return !["0", "off", "no", "false"].contains(v.lowercased()) }
        return getenv(name).map { !["0", "off", "no", "false"].contains(String(cString: $0).lowercased()) } ?? fallback
    }
}
enum ConfigCatalog { static let generated: [ConfigOption] = [] }
// (fix-lines-to-log) stand-in: Madeira's log, written to stderr here so the existing stderr checks still see the lines.
final class LogStore { static let shared = LogStore()
    func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) } }
'''
main = r'''
import Foundation
let opts = [
    ConfigOption(key: "env.MADEIRA_TD_A", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1"),
    ConfigOption(key: "env.MADEIRA_TD_B", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1"),
    ConfigOption(key: "env.MADEIRA_TD_KILLED", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1"),
    ConfigOption(key: "env.MADEIRA_TD_THREE", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "3"),
    ConfigOption(key: "env.MADEIRA_TD_NONE", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: []),
    ConfigOption(key: "env.MADEIRA_FASTSYNC", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1"),
    ConfigOption(key: "env.MADEIRA_TEST_DEFAULTS", title: "", kind: .bool, defaultValue: "1", category: "", note: "", choices: [], sources: [], testDefault: "0"),
    ConfigOption(key: "env.MADEIRA_TD_TEXT", title: "", kind: .text, defaultValue: "", category: "", note: "", choices: [], sources: [], testDefault: "1"),
    ConfigOption(key: "plain-key", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1"),
    ConfigOption(key: "env.MADEIRA_TD_WORD", title: "", kind: .text, defaultValue: "", category: "", note: "", choices: [], sources: [], testDefault: "stub"),
    ConfigOption(key: "env.MADEIRA_TD_TRACE", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1", testGames: "exe:Game.exe steam:42"),
    ConfigOption(key: "env.MADEIRA_TD_BAD", title: "", kind: .text, defaultValue: "", category: "", note: "", choices: [], sources: [], testDefault: "a b;c"),
]
func run(_ label: String, info: [String: Any]?, cfg: [String: String], killed: Bool) {
    for k in ["MADEIRA_TD_A", "MADEIRA_TD_B", "MADEIRA_TD_KILLED", "MADEIRA_TD_THREE", "MADEIRA_TD_NONE", "MADEIRA_FASTSYNC",
              "MADEIRA_TEST_DEFAULTS", "MADEIRA_TD_TEXT", "MADEIRA_TD_WORD", "MADEIRA_TD_BAD"] { unsetenv(k) }
    MadeiraConfig.cfg = cfg
    if killed { setenv("MADEIRA_TD_KILLED", "0", 0) }
    TestDefaults.apply(isTest: TestDefaults.isTestStamp(info), enabled: MadeiraConfig.flag("MADEIRA_TEST_DEFAULTS"), options: opts)
    func g(_ k: String) -> String { getenv(k).map { String(cString: $0) } ?? "-" }
    print("\(label)=" + ["MADEIRA_TD_A", "MADEIRA_TD_B", "MADEIRA_TD_KILLED", "MADEIRA_TD_THREE", "MADEIRA_TD_NONE",
                          "MADEIRA_FASTSYNC", "MADEIRA_TEST_DEFAULTS", "MADEIRA_TD_TEXT", "MADEIRA_TD_WORD", "MADEIRA_TD_BAD"].map(g).joined(separator: ","))
}
run("absent", info: nil, cfg: [:], killed: false)
run("public", info: ["MadeiraTestBuild": "0"], cfg: [:], killed: false)
run("test", info: ["MadeiraTestBuild": "1"], cfg: [:], killed: false)
print("flagB=\(MadeiraConfig.flag("MADEIRA_TD_A", fallback: false))")
func gt() -> String { getenv("MADEIRA_TD_TRACE").map { String(cString: $0) } ?? "-" }
print("traceAtStart=\(gt())")
TestDefaults.applyForGame(exe: "Games/X/GAME.EXE", steamAppID: nil, isTest: true, enabled: true, options: opts); let t1 = gt()
TestDefaults.applyForGame(exe: "Games/Y/other.exe", steamAppID: nil, isTest: true, enabled: true, options: opts); let t2 = gt()
TestDefaults.applyForGame(exe: "steam.exe", steamAppID: 42, isTest: true, enabled: true, options: opts); let t3 = gt()
TestDefaults.applyForGame(exe: "Game.exe", steamAppID: nil, isTest: false, enabled: true, options: opts); let t4 = gt()
setenv("MADEIRA_TD_TRACE", "0", 1)   // the kill list or a session's own value: never replaced, never removed
TestDefaults.applyForGame(exe: "Game.exe", steamAppID: nil, isTest: true, enabled: true, options: opts); let t5 = gt()
TestDefaults.applyForGame(exe: "other.exe", steamAppID: nil, isTest: true, enabled: true, options: opts); let t6 = gt()
unsetenv("MADEIRA_TD_TRACE"); MadeiraConfig.cfg = ["env.MADEIRA_TD_TRACE": "0"]
TestDefaults.applyForGame(exe: "Game.exe", steamAppID: nil, isTest: true, enabled: true, options: opts); let t7 = gt()
MadeiraConfig.cfg = [:]
print("pergame=\([t1, t2, t3, t4, t5, t6, t7].joined(separator: ","))")
let fx = [
    ConfigOption(key: "env.MADEIRA_F_ON", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1"),
    ConfigOption(key: "env.MADEIRA_F_OFF", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1"),
    ConfigOption(key: "env.MADEIRA_F_TR", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1", testGames: "exe:a.exe"),
    ConfigOption(key: "env.MADEIRA_F_NOTFIX", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: []),
]
let cur: [String: String] = ["MADEIRA_F_ON": "1"]
print("fixesTest=" + TestDefaults.fixesLine(build: "191", isTest: true, enabled: true, options: fx, cfgLine: { $0 == "env.MADEIRA_F_OFF" ? "0" : nil }, current: { cur[$0] }))
print("fixesPub=" + TestDefaults.fixesLine(build: "191", isTest: false, enabled: true, options: fx, cfgLine: { _ in nil }, current: { _ in nil }))
print("fixesGame=" + TestDefaults.fixesLine(build: "191", isTest: true, enabled: true, options: fx, cfgLine: { _ in nil }, current: { _ in nil }, atLaunch: true))
run("testnum", info: ["MadeiraTestBuild": NSNumber(value: 1)], cfg: [:], killed: false)
run("explicit", info: ["MadeiraTestBuild": "1"], cfg: ["env.MADEIRA_TD_B": "0"], killed: true)
run("off", info: ["MadeiraTestBuild": "1"], cfg: ["env.MADEIRA_TEST_DEFAULTS": "0"], killed: false)

// (game-fixes-auto)
let ao = [
    ConfigOption(key: "env.MADEIRA_AF_FIX", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1", testGames: "exe:Game.exe steam:42"),
    ConfigOption(key: "env.MADEIRA_AF_TRACE", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1", testGames: "exe:Game.exe"),
    ConfigOption(key: "env.MADEIRA_HIDE_WINE_EXPORTS", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1", testGames: "exe:Game.exe"),
    ConfigOption(key: "env.MADEIRA_AARCH64_D3DCOMPILER", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: [], testDefault: "1"),
    ConfigOption(key: "env.MADEIRA_SYSTEM_DPI_96", title: "", kind: .bool, defaultValue: "0", category: "", note: "", choices: [], sources: []),
]
let an = ["MADEIRA_AF_FIX", "MADEIRA_AF_TRACE", "MADEIRA_HIDE_WINE_EXPORTS", "MADEIRA_AARCH64_D3DCOMPILER", "MADEIRA_SYSTEM_DPI_96", "MADEIRA_CS2_VOLATILE_STRIP"]
func ga() -> String { an.map { getenv($0).map { String(cString: $0) } ?? "-" }.joined(separator: "/") }
for k in an { unsetenv(k) }
MadeiraConfig.cfg = [:]
TestDefaults.apply(isTest: false, enabled: true, options: ao)          // public app start: publicOff "0"s
let a0 = ga()
TestDefaults.applyForGame(exe: "Games/X/game.exe", steamAppID: nil, isTest: false, enabled: true, options: ao); let a1 = ga()
TestDefaults.applyForGame(exe: "other.exe", steamAppID: nil, isTest: false, enabled: true, options: ao); let a2 = ga()
TestDefaults.applyForGame(exe: "BeamNG.drive.x64.exe", steamAppID: nil, isTest: false, enabled: true, options: ao); let a3 = ga()
TestDefaults.applyForGame(exe: "portal2.exe", steamAppID: nil, isTest: false, enabled: true, options: ao); let a4 = ga()
TestDefaults.applyForGame(exe: "x.exe", steamAppID: 42, isTest: false, enabled: true, auto: false, options: ao); let a5 = ga()
MadeiraConfig.cfg = ["env.MADEIRA_AF_FIX": "0"]
TestDefaults.applyForGame(exe: "Game.exe", steamAppID: nil, isTest: false, enabled: true, options: ao); let a6 = ga()
MadeiraConfig.cfg = [:]
TestDefaults.applyForGame(exe: "other.exe", steamAppID: nil, isTest: false, enabled: true, options: ao)
setenv("MADEIRA_AF_FIX", "0", 1)    // kill list's "0": stays for its game
TestDefaults.applyForGame(exe: "Game.exe", steamAppID: nil, isTest: false, enabled: true, options: ao); let a7 = ga()
unsetenv("MADEIRA_AF_FIX")
TestDefaults.applyForGame(exe: "Game.exe", steamAppID: nil, isTest: true, enabled: true, options: ao); let a8 = ga()
TestDefaults.applyForGame(exe: "BeamNG.drive.x64.exe", steamAppID: nil, isTest: true, enabled: false, options: ao); let a9 = ga()
print("auto=" + [a0, a1, a2, a3, a4, a5, a6, a7, a8, a9].joined(separator: ","))
print("autoNames=" + TestDefaults.autoWanted(ao).map(\.name).joined(separator: " "))
print("autoOn=\(TestDefaults.autoOn(name: "MADEIRA_AF_FIX", value: "1", exe: "", steamAppID: 42, auto: true, options: ao)),\(TestDefaults.autoOn(name: "MADEIRA_AF_FIX", value: "1", exe: "", steamAppID: 42, auto: false, options: ao)),\(TestDefaults.autoOn(name: "MADEIRA_AF_TRACE", value: "1", exe: "Game.exe", steamAppID: nil, auto: true, options: ao))")
// roblox-installer-handoff
let rk = ["MADEIRA_UCRT_ATTACH_ORDER", "MADEIRA_ICMP_CTX_FIX", "MADEIRA_WAIT_CHILDREN", "MADEIRA_GUEST_LOG", "MADEIRA_GUEST_LOG_LIMIT"]
let ro = rk.map { ConfigOption(key: "env." + $0, title: "", kind: .text, defaultValue: "", category: "", note: "", choices: [], sources: [],
                               testDefault: $0 == rk[0] ? "1" : $0 == rk[3] ? "all" : "", testGames: $0 == rk[0] || $0 == rk[3] ? "exe:RobloxStudioBeta.exe exe:RobloxStudioInstaller.exe" : "") }
func gr() -> String { rk.map { getenv($0).map { String(cString: $0) } ?? "-" }.joined(separator: "/") }
var rs: [String] = []
TestDefaults.applyForGame(exe: "C:/x/RobloxStudioInstaller.exe", steamAppID: nil, isTest: false, enabled: true, auto: true, options: ro); rs.append(gr())
TestDefaults.applyForGame(exe: "RobloxStudioBeta.exe", steamAppID: nil, isTest: false, enabled: true, auto: true, options: ro); rs.append(gr())
TestDefaults.applyForGame(exe: "other.exe", steamAppID: nil, isTest: false, enabled: true, auto: true, options: ro); rs.append(gr())
MadeiraConfig.cfg = ["env.MADEIRA_WAIT_CHILDREN": "0"]
TestDefaults.applyForGame(exe: "RobloxStudioInstaller.exe", steamAppID: nil, isTest: false, enabled: true, auto: true, options: ro); rs.append(gr())
MadeiraConfig.cfg = [:]
TestDefaults.applyForGame(exe: "RobloxStudioInstaller.exe", steamAppID: nil, isTest: false, enabled: true, auto: false, options: ro); rs.append(gr())
TestDefaults.applyForGame(exe: "RobloxStudioInstaller.exe", steamAppID: nil, isTest: true, enabled: true, auto: true, options: ro); rs.append(gr())
print("roblox=" + rs.joined(separator: ","))
// mcd2-xbox-launcher: the library entry of the 0.2.235 report, its other spellings, and the games that must stay out
let dg = "exe:AoE3DE_s.exe dir:XboxGames/Minecraft%20Dungeons%20II"
print("dir=" + ["XboxGames/Minecraft Dungeons II/Dungeons.exe", #"C:\XboxGames\Minecraft Dungeons II\Dungeons.exe"#, "xboxgames/minecraft dungeons ii/Content/x.exe",
                "XboxGames/Minecraft Dungeons/Dungeons.exe", "XboxGames/Minecraft Dungeons III/Dungeons.exe", "Steam/Minecraft Dungeons II/Dungeons.exe", "Dungeons.exe"]
    .map { TestDefaults.matches(dg, exe: $0, steamAppID: nil) ? "1" : "0" }.joined())
print("fixesAuto=" + TestDefaults.fixesLine(build: "223", isTest: false, enabled: true, options: ao, cfgLine: { _ in nil }, current: { _ in nil }, auto: true))
'''
swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no Swift compiler (fixture)'); fails += args.require_swift
else:
    with tempfile.TemporaryDirectory(prefix='madeira-td-') as d:
        t = Path(d)
        (t / 'Option.swift').write_text('import Foundation\n' + struct)
        (t / 'Stubs.swift').write_text(stubs); (t / 'TestDefaults.swift').write_text(td); (t / 'main.swift').write_text(main)
        r = subprocess.run([swiftc, '-swift-version', '5'] + [str(t / n) for n in ('Option.swift', 'Stubs.swift', 'TestDefaults.swift', 'main.swift')]
                           + ['-o', str(t / 'td')], capture_output=True, text=True)
        check(r.returncode == 0, 'fixture compiles' + ('' if r.returncode == 0 else ': ' + r.stderr[-600:]))
        if r.returncode == 0:
            run = subprocess.run([str(t / 'td')], capture_output=True, text=True, env={'PATH': '/usr/bin:/bin'})
            out = dict(l.split('=', 1) for l in run.stdout.splitlines() if '=' in l)
            # order: A, B, KILLED, THREE, NONE, FASTSYNC(per launch), TEST_DEFAULTS(plumbing), TEXT(text kind), WORD(stub), BAD(unsafe value)
            check(out.get('absent') == '-,-,-,-,-,-,-,-,-,-' and out.get('public') == '-,-,-,-,-,-,-,-,-,-',
                  f'public build (stamp 0 or no key): nothing set: {out.get("absent")} / {out.get("public")}')
            check(out.get('test') == '1,1,1,3,-,-,-,1,stub,-' and out.get('testnum') == out.get('test'),
                  f'test build: options set (values 3 and stub kept); per-launch, plumbing, unsafe value refused: {out.get("test")}')
            check(out.get('explicit') == '1,-,0,3,-,-,-,1,stub,-',
                  f'explicit madeira.cfg = 0 wins (env left alone), kill list "0" stays: {out.get("explicit")}')
            check(out.get('off') == '-,-,-,-,-,-,-,-,-,-', f'env.MADEIRA_TEST_DEFAULTS = 0: nothing set: {out.get("off")}')
            check(out.get('fixesGame', '').startswith('[fixes] build 191 stamp=1: 0 on, 3 off') and 'MADEIRA_F_TR' in out.get('fixesGame', ''),
                  f'[fixes] at a launch: a per-game switch that is not set counts as off: {out.get("fixesGame")}')
            check(out.get('flagB') == 'true', 'MadeiraConfig.flag(fallback: false) reads the test default from the environment')
            check(out.get('traceAtStart') == '-', 'a per-game trace is not set at app start')
            check(out.get('pergame') == '1,-,1,-,0,0,-',
                  f'per-game trace: on for its exe (any case) or Steam id, off again for the next game, never in a public build, '
                  f'never over or under a value it did not set, a madeira.cfg line wins: {out.get("pergame")}')
            check(out.get('fixesTest') == '[fixes] build 191 stamp=1: 2 on, 1 off; off: MADEIRA_F_OFF (1 of the on are per-game traces)',
                  f'[fixes] line, test build: {out.get("fixesTest")}')
            check(out.get('fixesPub') == '[fixes] build 191 stamp=0: 0 on, 3 off; off: MADEIRA_F_OFF, MADEIRA_F_ON, MADEIRA_F_TR',
                  f'[fixes] line, public build: {out.get("fixesPub")}')
            # (game-fixes-auto) order: AF_FIX, AF_TRACE, HIDE_WINE_EXPORTS, AARCH64_D3DCOMPILER (publicOff), SYSTEM_DPI_96 (moreGames), CS2_VOLATILE_STRIP (not in catalog here)
            check(out.get('auto') == ','.join([
                '-/-/-/0/-/0',      # public app start: only the publicOff "0"
                '1/-/-/0/-/0',      # public, its game (any case): the fix ON; trace and test-only diagnosis not
                '-/-/-/0/-/0',      # next game: off again
                '-/-/-/1/-/0',      # BeamNG: the public "0" gives way to its own fix (moreGames)
                '-/-/-/0/1/0',      # Portal 2: moreGames row ON; BeamNG's back to the public "0"
                '-/-/-/0/-/0',      # env.MADEIRA_GAME_FIXES_AUTO = 0: nothing
                '-/-/-/0/-/0',      # madeira.cfg env.MADEIRA_AF_FIX = 0 wins
                '0/-/-/0/-/0',      # kill list "0" stays
                '1/1/1/0/-/0',      # test build: test defaults as before (traces too), no double set
                '-/-/-/0/-/0']),    # test build with test defaults off: the "0" is not this file's, stays
                  f'game-fixes-auto: fixes ON for their own games in every build, traces never, config / kill list win: {out.get("auto")}')
            check(out.get('autoNames') == 'MADEIRA_AF_FIX MADEIRA_SYSTEM_DPI_96 MADEIRA_AARCH64_D3DCOMPILER',
                  f'game-fixes-auto: list = per-game rows minus traces and diagnosis, plus moreGames the catalog knows: {out.get("autoNames")}')
            check(out.get('autoOn') == 'true,false,false', f'game-fixes-auto: autoOn (game page hides those switches): {out.get("autoOn")}')
            check(out.get('fixesAuto') == '[fixes] build 223 stamp=0: 1 on, 3 off; off: MADEIRA_AARCH64_D3DCOMPILER, MADEIRA_AF_TRACE, MADEIRA_HIDE_WINE_EXPORTS (1 of the on are per-game traces)',
                  f'[fixes] line, public build with game-fixes-auto: {out.get("fixesAuto")}')
            check(out.get('dir') == '1110000', f'mcd2-xbox-launcher: dir: token matches only that folder: {out.get("dir")}')
            check(out.get('roblox') == '1/1/1/-/2000,1/1/-/-/2000,-/-/-/-/-,1/1/-/-/2000,-/-/-/-/-,1/1/1/all/2000',
                  f'roblox-installer-handoff: installer, Studio, another game, config 0, auto off, test build: {out.get("roblox")}')
            check('[game-fixes-auto] for this game ON: MADEIRA_AF_FIX=1' in run.stderr, '[game-fixes-auto] log line')
            check('[test-defaults] public build' in run.stderr and '[test-defaults] test build: 6 queued fixes ON' in run.stderr,
                  '[test-defaults] log lines')

print('test-defaults: ' + ('PASS' if not fails else f'FAIL ({fails})'))
sys.exit(1 if fails else 0)
