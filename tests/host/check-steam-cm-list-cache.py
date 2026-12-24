#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host check for (steam-cm-list-cache): Steam's known servers are used when its directory fails.

Builds the production CMServerList.swift with the directory's address pointed at a server on
this machine that answers, sends rubbish, never answers, or is not there. Never contacts Steam.
The one hour a list stays fresh and the request's time limit are shortened to a second.
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time

root = Path(__file__).resolve().parents[2]
core = root / 'app/Madeira/SwiftSteam/Core'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


LIST = json.dumps({'response': {'serverlist': [{'endpoint': 'cm1.example:443'}, {'endpoint': 'cm2.example:27019'}]}}).encode()


class Directory(BaseHTTPRequestHandler):
    def do_GET(self):
        mode = self.path.split('/')[1].split('?')[0]
        if mode == 'silent':
            time.sleep(6)
            return
        self.send_response(503 if mode == 'down' else 200)
        self.end_headers()
        self.wfile.write(LIST if mode == 'ok' else b'<html>Sign in to this Wi-Fi</html>')

    def log_message(self, *args):
        pass


server = ThreadingHTTPServer(('127.0.0.1', 0), Directory)
server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f'http://127.0.0.1:{server.server_port}'

servers = (core / 'CMServerList.swift').read_text()
url = '"https://api.steampowered.com/ISteamDirectory/GetCMListForConnect/v1/?cellid=0&cmtype=websockets"'
require(servers.count(url) == 1, "the directory's address is where this check expects it")
servers = servers.replace(url, 'directoryURL').replace('import Foundation', 'import Foundation\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif', 1)
servers = servers.replace('staleInterval: TimeInterval = 3600', 'staleInterval: TimeInterval = 1').replace('timeoutInterval = 15', 'timeoutInterval = 1')

checks = r'''
import Foundation
enum SteamLog { static func trace(_ m: @autoclosure () -> String) {}; static func event(_ m: String) {} }
nonisolated(unsafe) var directoryURL = ""
var failures = 0
@MainActor func require(_ condition: Bool, _ label: String) {
    if condition { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 }
}
@main struct Checks {
    @MainActor static func main() async throws {
        let base = CommandLine.arguments[1]
        func ask(_ list: CMServerList) async -> String {
            do { return try await list.getServer().endpoint } catch { return "error" }
        }
        directoryURL = "http://127.0.0.1:1/"
        var got = await ask(CMServerList())
        require(got == "error", "no directory and no known servers: an error (\(got))")

        directoryURL = base + "/ok"
        let list = CMServerList()
        got = await ask(list)
        require(got == "cm1.example:443", "the directory's list is used (\(got))")
        for (name, address) in [("is not reachable", "http://127.0.0.1:1/"), ("sends a Wi-Fi sign-in page", base + "/rubbish"),
                                ("answers 503", base + "/down"), ("never answers", base + "/silent")] {
            directoryURL = base + "/ok"
            let running = CMServerList()
            _ = await ask(running)
            try await Task.sleep(nanoseconds: 1_200_000_000)   // the list is no longer fresh
            directoryURL = address
            let start = Date()
            got = await ask(running)
            require(got.hasPrefix("cm"), "the directory \(name) later on: the known servers serve (\(got))")
            got = await ask(CMServerList())                     // Madeira started again
            require(got.hasPrefix("cm"), "the directory \(name) at the start: last time's servers serve (\(got))")
            require(Date().timeIntervalSince(start) < 5, "and without a long wait")
        }
        directoryURL = base + "/ok"
        try await Task.sleep(nanoseconds: 1_200_000_000)
        got = await ask(list)
        require(got == "cm1.example:443", "the directory is used again when it answers (\(got))")
        if failures > 0 { exit(1) }
    }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    (tmp / 'servers.swift').write_text(servers)
    (tmp / 'checks.swift').write_text(checks)
    exe = tmp / 'swift-checks'
    build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe), str(tmp / 'servers.swift'),
                            str(tmp / 'checks.swift'), str(core / 'SteamError.swift')], capture_output=True, text=True)
    require(build.returncode == 0, 'the production server list compiles on the host')
    if build.returncode:
        sys.stdout.write(build.stderr[-6000:])
    else:
        env = {k: v for k, v in os.environ.items() if not k.lower().endswith('_proxy')}
        env.update(SWIFT_BACKTRACE='enable=no', HOME=str(tmp), CFFIXED_USER_HOME=str(tmp))
        run = subprocess.run([str(exe), base], env=env, capture_output=True, text=True, timeout=120)
        sys.stdout.write(run.stdout)
        if run.returncode:
            sys.stdout.write(run.stderr[-3000:])
        require(run.returncode == 0, 'Swift checks exit cleanly')

if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: all Steam server list host checks')
