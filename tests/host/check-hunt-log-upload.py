#!/usr/bin/env python3
"""hunt-log-upload: a saved log is uploaded once, also when Madeira was closed on the way, and the crash reports switch is obeyed.

Builds the LogOutbox class as it stands with the stand-ins of check-log-outbox-race.py (a URLSession that hands over the uploads
an earlier Madeira left running), and CrashReports.start and stop with small stand-ins:
  E6  uploads left running by an earlier Madeira, at the next start
  E7  two uploads with the same task number, one in each session
  E8  Send crash reports switched on and off again within four seconds
"""
import os, pathlib, re, shutil, subprocess, sys, tempfile

swiftc = shutil.which("swiftc") or os.path.expanduser("~/sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc")
if not os.path.exists(swiftc):
    print("SKIP: no swiftc"); sys.exit(0)
here = pathlib.Path(__file__).resolve().parent
app = here.parents[1] / "app/Madeira"
s = (app / "LogOutbox.swift").read_text()
s = s[s.index("final class LogOutbox"):]
s = s[:s.index("\n}\n") + 3]
crash = (app / "CrashReports.swift").read_text()


def func(text, start):
    i = text.index(start)
    return text[i:text.index("\n    }\n", i) + 7]


stubs = re.search(r'STUBS = r"""(.*?)"""', (here / "check-log-outbox-race.py").read_text(), re.S)[1]
stubs = stubs[:stubs.index("let countLock")] + r"""
var onScreen = true
let net = DispatchQueue(label: "net")
class URLSessionTask { var taskDescription: String?; var response: AnyObject?; var taskIdentifier = 0; weak var s: URLSession?
    enum State { case running, suspended, canceling, completed }; var state = State.running; var countOfBytesSent: Int64 = 0
    var body = "{\"ok\":true}"
    func resume() {}
    func cancel() { state = .completed; net.async { self.end(NSError(domain: "x", code: -999)) } }
    func answer() { s!.d.urlSession(s!, dataTask: self as! URLSessionDataTask, didReceive: Data(body.utf8)) }
    func end(_ error: Error? = nil) { state = .completed
        if error == nil { response = HTTPURLResponse(url: GetHelpCore.server, statusCode: 200, httpVersion: nil, headerFields: nil) }
        s!.d.urlSession(s!, task: self, didCompleteWithError: error) } }
final class URLSessionDataTask: URLSessionTask {}
var sessions: [URLSession] = [], leftover: [URLSessionDataTask] = []
final class URLSession { let d: URLSessionDataDelegate; var tasks: [URLSessionDataTask] = []; let background: Bool
    init(configuration: URLSessionConfiguration, delegate: URLSessionDataDelegate, delegateQueue: OperationQueue?) {
        d = delegate; background = configuration.waitsForConnectivity; sessions.append(self)
        if background { tasks = leftover; for t in leftover { t.s = self } } }
    func uploadTask(with r: URLRequest, fromFile f: URL) -> URLSessionDataTask { let t = URLSessionDataTask(); t.s = self
        tasks.append(t); t.taskIdentifier = tasks.count; return t }
    func getAllTasks(completionHandler: @escaping ([URLSessionTask]) -> Void) { net.asyncAfter(deadline: .now() + 0.1) { completionHandler(self.tasks.filter { $0.state != .completed }) } } }
var switchOn = true
"""
s = s.replace("private var onScreen = false", "var onScreen = false")

MAIN = r"""
enum LibraryDirs {}
// (launch-logs) what keeps a log for the next start
enum KeptLogs { struct Note {}; static func dropAll() {}; static func keep(kind: String, device: String) -> Note? { nil } }
enum LaunchLogs { static func whenShown(_ work: @escaping () -> Void) { work() } }
extension LogOutbox { static func sendKept() {} }
final class Metrics { static let shared = Metrics(); func add(_ s: Int) {}; func remove(_ s: Int) {}; let pastDiagnosticPayloads: [Int] = [] }
typealias MXMetricManager = Metrics
enum SwitchedReports {
    static var on = true, subscribed = false, scanned = false
    static let subscriber = 0, started = Date(), queue = DispatchQueue(label: "crash"), folder = LogOutbox.folder.appendingPathComponent("none")
    struct Info { var appVersion = "", playerID = "", build = "", bundle = "", device = "", os = "" }
    static var info = Info()
    static var appLogAsked = false, keptAppLog: KeptLogs.Note?
    static var did: [String] = []
    static func resendPending() { did.append("resend") }
    static func scanPreviousRun() { did.append("scan") }
    static func handle(_ p: [Int]) {}
    @@START@@
    @@STOP@@
}
enum CompatReport { static let device = "x" }
struct UIDevice { static let current = UIDevice(); let systemName = "iOS", systemVersion = "27" }

func say(_ ok: Bool, _ name: String, _ got: Any = "") { print((ok ? "PASS " : "FAIL ") + name + (ok ? "" : "  got: \(got)")) }
func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func put(_ id: String) {
    let item = LogOutbox.Item(id: id, kind: "share-logs", game: "", file: id + ".bin", contentType: "x", created: Date(), attempts: 0, nextTry: Date(), lastStatus: 0, truncated: false)
    try! Data("x".utf8).write(to: LogOutbox.folder.appendingPathComponent(id + ".bin"))
    try! JSONEncoder().encode(item).write(to: LogOutbox.folder.appendingPathComponent(id + ".json"))
}
func there(_ id: String) -> Bool { FileManager.default.fileExists(atPath: LogOutbox.folder.appendingPathComponent(id + ".json").path) }
func running(_ id: String) -> Int { sessions.flatMap(\.tasks).filter { $0.taskDescription == id && $0.state != .completed }.count }

let box = LogOutbox.shared
for id in ["moving", "waiting", "new"] { put(id) }
for (n, id) in ["moving", "waiting"].enumerated() { let t = URLSessionDataTask(); t.taskDescription = id; t.taskIdentifier = n + 1; leftover.append(t) }
leftover[0].countOfBytesSent = 5
box.start()
wait(0.6)
box.kick(); wait(0.2)
say(running("moving") == 1, "E6 an upload that is on its way is not started again", running("moving"))
say(running("waiting") == 1, "E6 an upload that had sent nothing runs once", running("waiting"))
say(running("new") == 1, "kept: a log nobody sends yet is sent", running("new"))
say(["moving", "waiting", "new"].allSatisfy(there), "kept: no log is lost before the server has it")
net.sync { for t in sessions.flatMap(\.tasks) where t.state != .completed { t.answer(); t.end() } }
wait(0.3)
say(!["moving", "waiting", "new"].contains(where: there), "kept: every log is done once the server has it")

// One upload in each session, both the session's first of this start: the same number.
for t in sessions.flatMap(\.tasks) { t.state = .completed }
for x in sessions { x.tasks = [] }
box.onScreen = true; put("front"); box.kick(); wait(0.2)
box.onScreen = false; put("back"); box.kick(); wait(0.2)
let two = sessions.flatMap(\.tasks).filter { $0.state != .completed }
say(two.count == 2 && Set(two.map(\.taskIdentifier)).count == 1, "kept: two uploads, one number", two.map(\.taskIdentifier))
net.sync { for t in two { t.answer() }; for t in two { t.end() } }
wait(0.2)
say(!there("front") && !there("back"), "E7 both stored logs count as stored", [there("front"), there("back")])

MainActor.assumeIsolated { SwitchedReports.on = true; SwitchedReports.start(); SwitchedReports.on = false; SwitchedReports.stop() }
wait(4.4)
say(SwitchedReports.did.isEmpty, "E8 nothing runs after the switch went off again", SwitchedReports.did)
SwitchedReports.did = []
MainActor.assumeIsolated { SwitchedReports.on = true; SwitchedReports.start() }
wait(4.4)
say(SwitchedReports.did == ["resend", "scan"], "kept: with the switch on the reports go", SwitchedReports.did)
exit(0)
"""
code = stubs + s + MAIN.replace("@@START@@", func(crash, "    @MainActor static func start()")).replace("@@STOP@@", func(crash, "    @MainActor static func stop()"))
code = code.replace('n == "MADEIRA_LOG_OUTBOX_GUARD" ? guardOn : fallback', 'ProcessInfo.processInfo.environment[n].map { $0 != "0" } ?? fallback')
with tempfile.TemporaryDirectory() as tmp:
    pathlib.Path(tmp, "main.swift").write_text(code)
    built = subprocess.run([swiftc, "-swift-version", "5", "-o", tmp + "/t", tmp + "/main.swift"], capture_output=True, text=True)
    if built.returncode:
        print("\n".join(l for l in built.stderr.splitlines() if "error:" in l)[:4000]); print("FAIL: did not compile"); sys.exit(1)
    result = subprocess.run([tmp + "/t"], env={**os.environ, "HOME": tmp, "XDG_DATA_HOME": tmp}, capture_output=True, text=True, timeout=60)
print(result.stdout, end="")
bad, good = result.stdout.count("FAIL "), result.stdout.count("PASS ")
print(f"hunt-log-upload: {good} passed, {bad} failed")
if result.returncode: print(result.stderr[-2000:], result.returncode)
sys.exit(1 if bad or result.returncode or good + bad != 9 else 0)
