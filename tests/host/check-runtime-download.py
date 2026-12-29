#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Settings > Runtimes: every download retries and carries on after a stall (app/Madeira/RuntimeDownload.swift).

Static: no part of the page has a plain URLSession download of its own any more. With swiftc: the real
RuntimeDownload.swift is compiled and run against a small local server that stalls, drops, refuses ranges, changes the
file, answers 503 and 404. The same stall is run with env.MADEIRA_RUNTIME_RESUME = 0, where it must fail."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import hashlib, random, shutil, subprocess, sys, tempfile, threading, time

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app/Madeira"
failures = 0


def req(condition, label):
    global failures
    print(("ok   " if condition else "FAIL ") + label)
    failures += not condition


for name, count in (("VCRedist.swift", 5), ("WineMono.swift", 1), ("WineGecko.swift", 1), ("ObeliskLinux.swift", 1)):
    text = (APP / name).read_text(encoding="utf-8")
    req("downloadTask(" not in text and ".download(from:" not in text, f"{name}: no plain download left")
    req(text.count("RuntimeDownload.fetch(") == count, f"{name}: {count} download(s) through RuntimeDownload")
pbx = (ROOT / "app/Madeira.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
req(pbx.count("RuntimeDownload.swift") == 6, "RuntimeDownload.swift is in the Xcode project")

BODY = random.Random(1).randbytes(6_000_000)
OTHER = random.Random(2).randbytes(6_000_000)
seen = {}      # path -> list of Range headers
stop = threading.Event()


class Server(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args): pass

    def do_GET(self):
        case, wanted = self.path.strip("/"), self.headers.get("Range")
        hits = seen.setdefault(case, [])
        hits.append(wanted)
        n = len(hits)
        body, tag = BODY, '"one"'
        if case == "missing": return self.plain(404)
        if case == "busy" and n == 1: return self.plain(503)
        if case == "changed" and n > 1: body, tag = OTHER, '"two"'
        start = 0
        if wanted and case != "norange" and self.headers.get("If-Range") == tag:
            start = int(wanted[len("bytes="):].rstrip("-"))
        self.send_response(206 if start else 200)
        if start: self.send_header("Content-Range", f"bytes {start}-{len(body) - 1}/{len(body)}")
        self.send_header("Content-Length", str(len(body) - start))
        self.send_header("ETag", tag)
        if case != "norange": self.send_header("Accept-Ranges", "bytes")
        self.end_headers()
        # How much this connection gives, and what happens then.
        give = len(body)
        if case in ("stall", "stalloff", "norange", "changed", "drop") and n == 1: give = 2_000_000
        if case == "dead": give = 2_000_000 if n == 1 else start
        if case == "steps": give = start + 1_000_000
        self.wfile.write(body[start:give]); self.wfile.flush()
        if give < len(body):
            if case not in ("drop", "steps"): stop.wait(20)
            self.close_connection = True

    def plain(self, status):
        self.send_response(status); self.send_header("Content-Length", "0"); self.end_headers()


MAIN = r'''
import Foundation
enum MadeiraConfig { static func flag(_ name: String, fallback: Bool = true) -> Bool { ProcessInfo.processInfo.environment[name] != "0" } }
@main struct Check {
    static func main() async {
        let base = CommandLine.arguments[1], name = CommandLine.arguments[2], out = URL(fileURLWithPath: CommandLine.arguments[3])
        RuntimeDownload.idleSeconds = [2, 2, 2, 2]; RuntimeDownload.pauseSeconds = [0.1, 0.1, 0.1]
        do {
            try await RuntimeDownload.fetch(URL(string: base + name)!, to: out, bytes: 6_000_000, server: "Microsoft",
                                            accept: { _ in name != "address" }, log: { print("log", $0) })
            print("DONE")
        } catch { print("ERROR " + error.localizedDescription) }
    }
}
'''
swiftc = shutil.which("swiftc")
if not swiftc:
    print("SKIP: no swiftc, the downloader was not run")
else:
    server = ThreadingHTTPServer(("127.0.0.1", 0), Server)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_port}/"
    with tempfile.TemporaryDirectory() as directory:
        here = Path(directory)
        (here / "Check.swift").write_text(MAIN)
        built = subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", "-o", str(here / "check"),
                                str(APP / "RuntimeDownload.swift"), str(here / "Check.swift")], capture_output=True, text=True)
        req(built.returncode == 0, "RuntimeDownload.swift compiles")
        print(built.stderr[-3000:] if built.returncode else "", end="")

        def start(case, off=False):
            temp = here / ("tmp-" + case); temp.mkdir(exist_ok=True)
            env = {"TMPDIR": str(temp), "PATH": "/usr/bin:/bin", "no_proxy": "127.0.0.1"}
            if off: env["MADEIRA_RUNTIME_RESUME"] = "0"
            return subprocess.Popen([str(here / "check"), base, case, str(here / (case + ".out"))], env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

        def end(process, case):
            text = process.communicate(timeout=30)[0]
            file = here / (case + ".out")
            return text, (hashlib.sha256(file.read_bytes()).digest() if file.exists() else None)

        if built.returncode == 0:
            good, other = hashlib.sha256(BODY).digest(), hashlib.sha256(OTHER).digest()
            cases = ["plain", "stall", "drop", "steps", "norange", "changed", "busy", "missing", "address", "dead"]
            running = {c: start(c) for c in cases}
            results = {c: end(p, c) for c, p in running.items()}
            for case in ("plain", "stall", "drop", "steps", "norange", "busy"):
                req("DONE" in results[case][0] and results[case][1] == good, f"{case}: the whole file arrives")
                if results[case][1] != good: print(results[case][0])
            for case in ("stall", "drop"):
                req(seen[case] == [None, "bytes=2000000-"], f"{case}: carried on at 2,000,000 bytes: {seen[case]}")
            req(len(seen["steps"]) == 6, f"steps: a server that gives 1 MB at a time still gets there ({len(seen['steps'])} connections)")
            req(results["changed"][1] == other, "changed: a new version on the server starts over, the two are never mixed")
            req("answered 404" in results["missing"][0] and len(seen["missing"]) == 1, "missing: 404 is said once, not tried again")
            req("unexpected address" in results["address"][0] and results["address"][1] is None, "address: refused before a byte is kept")
            text = results["dead"][0]
            req("keeps stopping" in text and "The first 1 of 6 MB are kept" in text and "VPN" in text and len(seen["dead"]) == 5,
                f"dead: stops after four tries without anything new ({len(seen['dead'])} connections)")
            print("     " + next((l for l in text.splitlines() if l.startswith("ERROR")), text))
            # Try Again, in a new run of the app: carries on from the kept part.
            seen["dead"] = []
            old = Server.do_GET
            def alive(self):
                self.path = "/again" if self.path == "/dead" else self.path
                old(self)
            Server.do_GET = alive
            text, digest = end(start("dead"), "dead")
            req(digest == good and seen.get("again") == ["bytes=2000000-"], f"Try Again carries on: {seen.get('again')}")
            Server.do_GET = old
            # Off: one plain download, which the same dropped connection ends.
            text, digest = end(start("drop2", off=True), "drop2")
            req("DONE" in text and digest == good, "off: a plain download still works")
            seen.pop("drop", None); (here / "drop.out").unlink(missing_ok=True)
            text, digest = end(start("drop", off=True), "drop")
            req("ERROR" in text and digest is None, "off: the same dropped connection ends it, nothing carries on (what players had)")
            print("     " + text.strip())
    stop.set(); server.shutdown()
print("FAIL" if failures else "PASS")
sys.exit(1 if failures else 0)
