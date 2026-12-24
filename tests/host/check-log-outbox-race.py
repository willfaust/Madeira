#!/usr/bin/env python3
"""log-outbox-missing-file: an upload is never started for a log whose file another upload just deleted.

Builds the LogOutbox class as it stands in app/Madeira/LogOutbox.swift with small stand-ins for the iOS parts.
The stand-in uploadTask counts a missing file, where iOS ends the app. Uploads left over from an earlier
Madeira session finish while kick() starts the same logs, as at launch.
"""
import os, pathlib, shutil, subprocess, sys, tempfile

swiftc = shutil.which("swiftc") or os.path.expanduser("~/.local/share/swiftly/bin/swiftc")
if not os.path.exists(swiftc):
    print("SKIP: no swiftc"); sys.exit(0)
SRC = pathlib.Path(__file__).resolve().parents[2] / "app/Madeira/LogOutbox.swift"
s = SRC.read_text()
s = s[s.index("final class LogOutbox"):]
s = s[:s.index("\n}\n") + 3]

STUBS = r"""
import Foundation
#if canImport(FoundationNetworking)
import struct FoundationNetworking.URLRequest
import class FoundationNetworking.HTTPURLResponse
#endif
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T; init(wrappedValue: T) { self.wrappedValue = wrappedValue } }
var guardOn = true
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { n == "MADEIRA_LOG_OUTBOX_GUARD" ? guardOn : fallback } }
final class LogStore { static let shared = LogStore(); enum Level { case error }; func log(_ s: String, level: Level? = nil) {} }
enum GetHelp { static let key: String? = "k"; static let playerID: String? = "p" }
enum GetHelpCore { static let server = URL(string: "https://example.invalid")! }
enum BuildStamp { static let text = "test" }
enum ClaudeHelp { static func deviceLine() -> String { usleep(300); return "Device: x" } }
let autoSend = true
enum CrashReports { static let on = true }   // (outbox-switch-off)
struct NWPath { enum S { case satisfied }; var status = S.satisfied }
final class NWPathMonitor { var pathUpdateHandler: ((NWPath) -> Void)?; func start(queue: DispatchQueue) {} }
final class UIApplication { enum S { case active }; static let shared = UIApplication(); var applicationState = S.active
    static let didBecomeActiveNotification = Notification.Name("a"); static let willResignActiveNotification = Notification.Name("r") }
final class URLSessionConfiguration { static func background(withIdentifier: String) -> URLSessionConfiguration { .init() }
    static var `default`: URLSessionConfiguration { .init() }
    var sessionSendsLaunchEvents = true, isDiscretionary = false, waitsForConnectivity = true
    var timeoutIntervalForResource = 0.0, timeoutIntervalForRequest = 0.0 }
protocol URLSessionDataDelegate: AnyObject { func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data)
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) }
let countLock = NSLock(); var missing = 0, started = 0
let net = DispatchQueue(label: "net", attributes: .concurrent)
class URLSessionTask { func cancel() {}; var taskDescription: String?; var response: AnyObject?; var taskIdentifier = 0; weak var s: URLSession?
    enum State { case running, suspended, canceling, completed }; var state = State.running, countOfBytesSent: Int64 = 0   // (hunt-log-upload)
    func resume() { net.asyncAfter(deadline: .now() + .microseconds(Int.random(in: 0...3000))) { self.finish() } }
    func finish() { guard let s else { return }
        response = HTTPURLResponse(url: GetHelpCore.server, statusCode: 200, httpVersion: nil, headerFields: nil)
        s.d.urlSession(s, dataTask: self as! URLSessionDataTask, didReceive: Data("{\"ok\":true}".utf8))
        s.d.urlSession(s, task: self, didCompleteWithError: nil) } }
final class URLSessionDataTask: URLSessionTask {}
final class URLSession { let d: URLSessionDataDelegate
    init(configuration: URLSessionConfiguration, delegate: URLSessionDataDelegate, delegateQueue: OperationQueue?) { d = delegate }
    func uploadTask(with r: URLRequest, fromFile f: URL) -> URLSessionDataTask { make(FileManager.default.isReadableFile(atPath: f.path)) }
    func getAllTasks(completionHandler: ([URLSessionTask]) -> Void) {}
    func make(_ there: Bool) -> URLSessionDataTask { let t = URLSessionDataTask(); t.s = self
        countLock.lock(); started += 1; if !there { missing += 1 }; t.taskIdentifier = started; countLock.unlock(); return t } }
"""
MAIN = r"""
guardOn = CommandLine.arguments[1] == "1"
let box = LogOutbox.shared
let old = URLSession(configuration: .default, delegate: box, delegateQueue: nil)
for round in 0..<25 {
    var ids: [String] = []
    for n in 0..<12 {
        let id = "r\(round)n\(n)"; ids.append(id)
        let item = LogOutbox.Item(id: id, kind: "t", game: "", file: id + ".bin", contentType: "x", created: Date(), attempts: 0, nextTry: Date(), lastStatus: 0, truncated: false)
        try! Data("x".utf8).write(to: LogOutbox.folder.appendingPathComponent(id + ".bin"))
        try! JSONEncoder().encode(item).write(to: LogOutbox.folder.appendingPathComponent(id + ".json"))
    }
    for id in ids { let t = old.make(true); t.taskDescription = id; t.resume() }   // left running by the last session
    for _ in 0..<4 { box.kick(); usleep(700) }
    usleep(12000)
}
for i in 0..<400 { if i % 20 == 0 { box.kick() }; usleep(50000)
    if (try! FileManager.default.contentsOfDirectory(atPath: LogOutbox.folder.path)).isEmpty { break } }
let left = try! FileManager.default.contentsOfDirectory(atPath: LogOutbox.folder.path).count
print(missing, left)
"""
fail = 0
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d)
    (p / "main.swift").write_text(STUBS + s + MAIN)
    b = subprocess.run([swiftc, "-swift-version", "5", "-o", str(p / "t"), str(p / "main.swift")], capture_output=True, text=True)
    if b.returncode:
        print("FAIL does not build\n" + "\n".join(l for l in b.stderr.splitlines() if "error:" in l)[:3000]); sys.exit(1)

    def run(on):
        home = p / f"home{on}"; home.mkdir()
        o = subprocess.run([str(p / "t"), on], env={**os.environ, "HOME": str(home), "XDG_DATA_HOME": str(home)}, capture_output=True, text=True, timeout=100)
        return [int(x) for x in o.stdout.split()]
    off, on = run("0"), run("1")
    for name, ok in ((f"off: the race happens ({off[0]} uploads started on a missing file)", off[0] > 0),
                     (f"on: no upload starts on a missing file ({on[0]})", on[0] == 0),
                     (f"on: every log is sent and removed ({on[1]} files left)", on[1] == 0)):
        print(("PASS " if ok else "FAIL ") + name); fail += not ok
sys.exit(1 if fail else 0)
