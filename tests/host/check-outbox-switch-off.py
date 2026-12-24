#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""outbox-switch-off: with Settings > Logs > Send crash reports off, the outbox deletes what it saved by itself and
sends only what the player sent with a tap. Builds the LogOutbox class as it stands, with the stand-ins of
check-log-outbox-race.py; every upload started is counted by kind."""
import os, pathlib, re, shutil, subprocess, sys, tempfile
swiftc = shutil.which("swiftc") or os.path.expanduser("~/.local/share/swiftly/bin/swiftc")
if not os.path.exists(swiftc):
    print("SKIP: no swiftc"); sys.exit(0)
here = pathlib.Path(__file__).resolve().parent; app = here.parents[1] / "app/Madeira"
s = (app / "LogOutbox.swift").read_text(); s = s[s.index("final class LogOutbox"):]; s = s[:s.index("\n}\n") + 3]
stubs = re.search(r'STUBS = r"""(.*?)"""', (here / "check-log-outbox-race.py").read_text(), re.S)[1]
def swap(a, b):
    global stubs
    assert stubs.count(a) == 1, a
    stubs = stubs.replace(a, b)
swap("static let on = true }   // (outbox-switch-off)", "static var on = true }\nvar fixOn = true, cancelled = 0, sent = [String]()")
swap('n == "MADEIRA_LOG_OUTBOX_GUARD" ? guardOn : fallback', 'n == "MADEIRA_LOG_OUTBOX_SWITCH_OFF" ? fixOn : fallback')
swap("func getAllTasks(completionHandler: ([URLSessionTask]) -> Void) {}", "var tasks = [URLSessionTask]()\n    func getAllTasks(completionHandler: ([URLSessionTask]) -> Void) { completionHandler(tasks) }")
swap("func cancel() {}", "func cancel() { cancelled += 1 }")
swap("make(FileManager.default.isReadableFile(atPath: f.path)) }", "countLock.lock(); sent.append(f.lastPathComponent); countLock.unlock(); return make(true) }")
main = r"""
CrashReports.on = CommandLine.arguments[1] == "1"; fixOn = CommandLine.arguments[2] == "1"
let box = LogOutbox.shared
for kind in ["crash-report", "auto-logs", "run-logs", "run-logs-killed", "app-log", "help-report", "help-zip", "share-logs"] {
    let item = LogOutbox.Item(id: kind, kind: kind, game: "", file: kind + ".bin", contentType: "x", created: Date(), attempts: 0, nextTry: Date(), lastStatus: 0, truncated: false)
    try! Data("x".utf8).write(to: LogOutbox.folder.appendingPathComponent(kind + ".bin"))
    try! JSONEncoder().encode(item).write(to: LogOutbox.folder.appendingPathComponent(kind + ".json"))
}
box.kick()
for _ in 0..<100 { usleep(20000); if try! FileManager.default.contentsOfDirectory(atPath: LogOutbox.folder.path).isEmpty { break } }
usleep(50000)
print(sent.count, sent.sorted().joined(separator: ","), try! FileManager.default.contentsOfDirectory(atPath: LogOutbox.folder.path).count)
"""
bad = 0
def check(what, ok):
    global bad
    print(("PASS " if ok else "FAIL ") + what); bad += not ok
kinds = set(re.findall(r'(?:enqueue|sendRun)\(kind: "([a-z-]+)"', "".join(p.read_text() for p in app.glob("*.swift"))))
tapped = {"help-report", "help-zip", "share-logs"}
auto = set(re.search(r"automaticKinds: Set<String> = \[(.*?)\]", s)[1].replace('"', "").split(", "))
check("every kind the app saves is known: " + ", ".join(sorted(kinds)), kinds == tapped | auto)
c = (app / "CrashReports.swift").read_text(); stop = c[c.index("static func stop()"):]; stop = stop[:stop.index("\n    }")]
check("turning the switch off empties the outbox at once", "LogOutbox.shared.kick()" in stop)
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d); (p / "main.swift").write_text(stubs + s + main)
    b = subprocess.run([swiftc, "-swift-version", "5", "-o", str(p / "t"), str(p / "main.swift")], capture_output=True, text=True)
    if b.returncode:
        print("FAIL does not build\n" + "\n".join(l for l in b.stderr.splitlines() if "error:" in l)[:3000]); sys.exit(1)
    for on, fix, n, what in (("1", "1", 8, "switch on: all eight go"), ("0", "1", 3, "switch off: only the three the player sent go, nothing is left"), ("0", "0", 8, "switch off, env = 0: all go, as before")):
        home = p / (on + fix); home.mkdir()
        o = subprocess.run([str(p / "t"), on, fix], env={**os.environ, "HOME": str(home), "XDG_DATA_HOME": str(home)}, capture_output=True, text=True, timeout=60).stdout.split()
        names = {x[:-4] for x in o[1].split(",")}
        check(what, int(o[0]) == n and o[2] == "0" and (n != 3 or names == tapped))
sys.exit(bool(bad))
