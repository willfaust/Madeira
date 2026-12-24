#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-clock: the device's clock was a month ahead for a while and is right again (off: env.MADEIRA_HUNT2_CLOCK = 0).

Runs the real LogOutbox class with the stand-ins of check-log-outbox-race.py, the real "is it time to ask again" part
of every refresh() of the server's lists, the weekly Discord check, and the daily tries of Wine Gecko and the runtimes.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda p: p.read_text(encoding='utf-8')
race = read(root / 'tests/host/check-log-outbox-race.py')
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def cut(text, start, end):
    a = text.index(start)
    return text[a:text.index(end, a + len(start))]


source = lambda name: read(app / (name + '.swift'))
asks = ''
names = {'KillList': 'kill-list-checked', 'RemoteRecs': 'remote-recs-checked', 'RemoteRunStatus': 'remote-run-status-checked', 'SharedConfigs': 'shared-configs-checked'}
for name, key in names.items():
    text = source(name)
    every = next(l for l in text.splitlines() if 'static let refreshEvery' in l)
    body = cut(text, f'        let last = UserDefaults.standard.double(forKey: "{key}")', '        var request = ')
    asks += f'enum {name} {{\n{every}\n    static func refresh() {{\n{body}        asked += 1\n    }}\n}}\n'
asks += 'final class Discord { static let checkedKey = "discord-checked"; var username: String? = "x"; func refresh() async { asked += 1 }\n' + cut(source('DiscordLink'), '    func renewIfDue() {', '\n    }\n') + '\n    }\n}\n'
asks += 'enum Gecko { static func tryIt() {\n' + cut(source('WineGecko'), '        let key = "wine-gecko-auto-tried"', '        install(automatic: true)') + '        asked += 1\n    } }\n'
vc = source('VCRedist')
asks += 'enum Runtimes {\n' + cut(vc, '    enum Part: String, CaseIterable { case visualCpp', '\n') + '\n' + cut(vc, '    static let retrySeconds', '\n') + '\n' + cut(vc, '    static func wanted(missing:', '\n    }\n') + '\n    }\n}\n'
ASKS = r'''
import Foundation
var asked = 0, clockOn = true
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { n == "MADEIRA_HUNT2_CLOCK" ? clockOn : fallback } }
ASKS
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
let now = Date().timeIntervalSince1970, month = 30 * 86_400.0, store = UserDefaults.standard
func asks(_ key: String, _ last: Double, _ f: () -> Void) -> Bool { asked = 0; store.set(last, forKey: key); f(); return asked == 1 }
for (name, key, f) in [("the kill list", "kill-list-checked", KillList.refresh), ("the newest recommendations", "remote-recs-checked", RemoteRecs.refresh),
                       ("the compatibility ratings", "remote-run-status-checked", RemoteRunStatus.refresh), ("the shared configs", "shared-configs-checked", SharedConfigs.refresh),
                       ("Wine Gecko", "wine-gecko-auto-tried", Gecko.tryIt)] {
    check(asks(key, now + month, f), "list-clock: \(name) is asked for again")
    check(!asks(key, now - 60, f) && asks(key, now - month, f), "\(name): not twice in a minute, and again a month later")
}
check(Runtimes.wanted(missing: [.wineMono], removed: [], tried: [.wineMono: now + month], now: now, xaudio2: true, visualCpp: true) == [.wineMono], "list-clock: a runtime is tried again")
check(Runtimes.wanted(missing: [.wineMono], removed: [], tried: [.wineMono: now - 60], now: now, xaudio2: true, visualCpp: true).isEmpty, "a runtime is not tried twice in a minute")
func discord(_ last: Double) async -> Bool { asked = 0; store.set(Date(timeIntervalSince1970: last), forKey: Discord.checkedKey); Discord().renewIfDue(); try? await Task.sleep(nanoseconds: 100_000_000); return asked == 1 }
let ahead = await discord(now + month), recent = await discord(now - 60)
check(ahead && !recent, "list-clock: the Discord link is renewed")
clockOn = false
let discordOff = await discord(now + month)
check(!asks("kill-list-checked", now + month, KillList.refresh) && !asks("wine-gecko-auto-tried", now + month, Gecko.tryIt) && !discordOff
    && Runtimes.wanted(missing: [.wineMono], removed: [], tried: [.wineMono: now + month], now: now, xaudio2: true, visualCpp: true).isEmpty, "switch at 0: as before")
'''.replace('\nASKS\n', '\n' + asks)
outbox = source('LogOutbox')
outbox = cut(outbox, 'final class LogOutbox', '\n}\n') + '\n}\n'
OUTBOX = cut(race, 'STUBS = r"""', '"""\nMAIN')[len('STUBS = r"""'):] + outbox + r'''
let box = LogOutbox.shared
func put(_ id: String, _ wait: Double) {
    let item = LogOutbox.Item(id: id, kind: "t", game: "", file: id + ".bin", contentType: "x", created: Date(), attempts: 3, nextTry: Date().addingTimeInterval(wait), lastStatus: 0, truncated: false)
    try! Data("x".utf8).write(to: LogOutbox.folder.appendingPathComponent(id + ".bin"))
    try! JSONEncoder().encode(item).write(to: LogOutbox.folder.appendingPathComponent(id + ".json"))
}
put("ahead", 30 * 86_400); put("due", -5); put("later", 3000)
box.kick()
usleep(1_500_000)
let left = try! FileManager.default.contentsOfDirectory(atPath: LogOutbox.folder.path).filter { $0.hasSuffix(".json") }.sorted()
print((left.contains("ahead.json") ? "FAIL: " : "PASS: ") + "log-clock: a log whose next try is a month away is sent now")
print((!left.contains("due.json") && left.contains("later.json") ? "PASS: " : "FAIL: ") + "a due log goes, one waiting for its normal retry waits \(left)")
'''
swiftc = shutil.which('swiftc')
if not swiftc:
    print('FAIL: no swiftc on PATH'); sys.exit(1)
with tempfile.TemporaryDirectory(prefix='hunt2-clock-') as tmp:
    tmp = Path(tmp)
    for name, text, count in (('asks', ASKS, 14), ('outbox', OUTBOX, 2)):
        d = tmp / name
        d.mkdir()
        (d / 'main.swift').write_text(text, encoding='utf-8')
        built = subprocess.run([swiftc, '-swift-version', '5', '-o', str(d / 'run'), str(d / 'main.swift')], capture_output=True, text=True)
        check(built.returncode == 0, name + ': the real code compiles' + ('' if built.returncode == 0 else '\n' + '\n'.join(l for l in built.stderr.splitlines() if 'error:' in l)[:3000]))
        if built.returncode == 0:
            run = subprocess.run([str(d / 'run')], env={**os.environ, 'HOME': str(d), 'XDG_DATA_HOME': str(d), 'CFFIXED_USER_HOME': str(d)}, capture_output=True, text=True, timeout=60)
            for line in run.stdout.splitlines():
                check(line.startswith('PASS: '), line[6:])
            check(run.returncode == 0 and run.stdout.count('\n') == count, name + ': it ran to the end ' + run.stderr[-500:])
# Structure only: the app's own signing is tried again too.
signing = (Path(__file__).resolve().parents[2] / 'app/Madeira/SigningRefresh.swift').read_text(encoding='utf-8')
check('rested = since > 6 * 3600 || (-since > 6 * 3600 && MadeiraConfig.flag("MADEIRA_HUNT2_CLOCK"))' in signing,
      'signing-clock: the automatic refresh does not wait for the wrong date (structure)')
print('FAILED' if failures else 'ALL PASS', failures)
sys.exit(1 if failures else 0)
