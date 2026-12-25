"""Runs engine/host/Launch.swift on this Mac: what a session would get from the
environment, madeira.cfg and a game's own config. Used by the checks that start
with `import launch_harness`.

    h = launch_harness.Harness(tmp)            compiles it with MadeiraConfig.swift
    runs = h.run([{'env': {...}, 'cfg': 'text', 'game': 'text'}, ...])

Each step sets `env` (None: unset), writes madeira.cfg and the game's file (None:
none), prepares the launch as a session does and ends it. A run is
    launch   what the page is given (argv, env, cwd, ...), or None: refused
    during   the app's own environment while the session runs
    after    and once it has ended (Launch.clearEnvironment)
    log      the launch's lines in the log
The prefix is h.drive's parent; the app's home is a temporary folder.
"""
from pathlib import Path
import json
import os
import subprocess

ROOT = Path(__file__).resolve().parents[2]
SHIM = r'''
#include <stddef.h>
#include "%(root)s/build/madeira_redact.h"
#include "%(root)s/build/madeira_cfg.h"
// app/MadeiraAppStore/WinePrefix.m madeira_japanese_on
%(japanese)s
static int madeira_japanese_locale(void) { return madeira_japanese_on(); }
'''
MAIN = r'''
import Foundation
final class InputSettings { static let shared = InputSettings(); var diagnostics = false }
nonisolated(unsafe) var logged: [String] = []
func engineLog(_ s: String) { logged.append(s) }
struct Step: Decodable { var env: [String: String?]?, cfg: String?, game: String?, programs: [String]? }
enum GuestFiles { nonisolated(unsafe) static var programs: [String] = []   // (what the app ships: engine/host/WineSession.swift)
    static func program(_ n: String) -> URL? { programs.contains(n) ? URL(fileURLWithPath: "/" + n) : nil } }
let steps = try! JSONDecoder().decode([Step].self, from: FileHandle.standardInput.readDataToEndOfFile())
let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0], prefix = CommandLine.arguments[1]
precondition(docs.resolvingSymlinksInPath() == URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath(), "the home folder isn't the test's: \(docs.path)")
func environment() -> [String: String] { ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("__") } }
var out: [[String: Any]] = []
for s in steps {
    GuestFiles.programs = s.programs ?? []
    for (k, v) in s.env ?? [:] { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
    let cfg = docs.appendingPathComponent("madeira.cfg"), game = docs.appendingPathComponent("game.cfg")
    for (url, text) in [(cfg, s.cfg), (game, s.game)] {
        try? FileManager.default.removeItem(at: url)
        if let text { try! Data(text.utf8).write(to: url) }
    }
    if s.game != nil { setenv("MADEIRA_CFG_GAME", game.path, 1) } else { unsetenv("MADEIRA_CFG_GAME") }
    logged = []
    let l = Launch(prefix: prefix)
    let given = l.flatMap { $0.json() }.map { try! JSONSerialization.jsonObject(with: $0) }
    let during = environment()
    Launch.clearEnvironment()
    out.append(["launch": given ?? NSNull(), "during": during, "after": environment(), "log": logged])
}
print(String(decoding: try! JSONSerialization.data(withJSONObject: out), as: UTF8.self))
'''


def function(path, signature):
    """A C function of production code, from its signature to its closing brace."""
    text = (ROOT / path).read_text(encoding='utf-8')
    i = text.index(signature)
    return text[i:text.index('\n}\n', i) + 3]


def write_shim(path):
    """The C functions Launch.swift calls, as a bridging header."""
    path.write_text(SHIM % {'root': ROOT, 'japanese': function('app/MadeiraAppStore/WinePrefix.m', 'static int madeira_japanese_on(void)')})


class Harness:
    def __init__(self, tmp):
        tmp = Path(tmp).resolve()
        self.home, self.docs = tmp / 'home', tmp / 'home/Documents'
        self.prefix = self.docs / 'wine'
        self.drive = self.prefix / 'drive_c'
        self.drive.mkdir(parents=True)
        (self.prefix / 'dosdevices').mkdir()
        write_shim(tmp / 'shim.h')
        (tmp / 'main.swift').write_text(MAIN)
        self.exe = tmp / 'launch'
        subprocess.run(['swiftc', '-swift-version', '5', '-import-objc-header', str(tmp / 'shim.h'), str(tmp / 'main.swift'),
                        str(ROOT / 'engine/host/Launch.swift'), str(ROOT / 'app/Madeira/MadeiraConfig.swift'), '-o', str(self.exe)], check=True)

    def run(self, steps):
        env = {'PATH': os.environ['PATH'], 'TMPDIR': os.environ.get('TMPDIR', '/tmp'), 'HOME': str(self.home), 'CFFIXED_USER_HOME': str(self.home)}
        r = subprocess.run([str(self.exe), str(self.prefix), str(self.docs)], input=json.dumps(steps), capture_output=True, text=True, env=env)
        if r.returncode:
            raise SystemExit('FAIL: the launch harness\n' + r.stderr)
        return json.loads(r.stdout)
