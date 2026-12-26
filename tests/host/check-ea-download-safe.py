#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""ea-download-safe: an EA update that stops half-way (Cancel, Madeira closed, a build EA took back) and a cancelled install.

Builds the real EALibrary.swift (without its launch part), EADownloader.swift and EAFormats.swift with stand-ins for iOS and
for EA's account services (tests/host/small-stores), and plays the steps of small-stores/ea.swift against builds served as
zips from 127.0.0.1. Linux only; needs swiftc.
"""
import http.server, importlib.util, io, sys, time, urllib.parse, zipfile
from pathlib import Path

HERE = Path(__file__).resolve()
spec = importlib.util.spec_from_file_location("small_stores", HERE.with_name("check-itch-download-safe.py"))
shared = importlib.util.module_from_spec(spec); sys.dont_write_bytecode = True; spec.loader.exec_module(shared)
APP = shared.APP


def build_zip(word):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:   # both builds' files have the same sizes
        for name, size in (("Game.exe", 100), ("a.dat", 9000), ("b.dat", 5000)): z.writestr(name, word.encode() + bytes(size))
    return out.getvalue()


BUILDS = {"1": build_zip("one"), "2": build_zip("two")}
AT = {b: {i.header_offset: i.filename for i in zipfile.ZipFile(io.BytesIO(d)).infolist()} for b, d in BUILDS.items()}


class EA(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    state = {"live": "1", "hold": ""}

    def log_message(self, *a): pass

    def reply(self, body, status=200):
        self.send_response(status); self.send_header("Content-Length", str(len(body))); self.end_headers()
        if self.command != "HEAD": self.wfile.write(body)

    def do_HEAD(self): self.do_GET()

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        try:
            if url.path == "/ctl": EA.state.update(urllib.parse.parse_qsl(url.query, True)); return self.reply(b"{}")
            if url.path == "/live": return self.reply(EA.state["live"].encode())
            build = url.path[7:-4]; body = BUILDS[build]
            want = self.headers.get("Range")
            if not want: return self.reply(body)
            start, end = map(int, want[6:].split("-"))
            # The table of contents is read from the same small file: only a range that starts at a file is held.
            for _ in range(1500):
                if start == 0 or not EA.state["hold"] or AT[build].get(start) != EA.state["hold"]: break
                time.sleep(0.02)
            self.reply(body[start:end + 1], 206)
        except (BrokenPipeError, ConnectionResetError, OSError): pass


def build(work):
    text = lambda n: (APP / n).read_text(encoding="utf-8")
    api = text("SwiftEA/EAAPI.swift")
    types = "import Security\n" + api[api.index("/// The signed-in account, as stored"):api.index("/// The Keychain item holding")]
    library = shared.cut(text("EALibrary.swift"), "    // MARK: Starting a game", "    // MARK: Sessions", "    private func launchEnded() {}\n\n")
    down = shared.cut(text("SwiftEA/EADownloader.swift"), "        // Some volumes answer 0 for the important-usage", "    }\n", "        return testFree\n")
    # Foundation on Linux does not tell a task's own delegate about its data; a session's own it does.
    down = shared.replace(down, "        let task = http.dataTask(with: request)\n        let (stream, continuation)", "        let (stream, continuation)")
    down = shared.replace(down, "        task.delegate = delegate\n",
                          "        let http = URLSession(configuration: http.configuration, delegate: delegate, delegateQueue: nil); defer { http.finishTasksAndInvalidate() }\n"
                          "        let task = http.dataTask(with: request)\n")
    fixed = ["-D", "FIXED"] if "func updateUnfinished" in library else []
    mod = work / "zlibmod"; mod.mkdir()
    (mod / "module.modulemap").write_text('module zlib [system] {\n header "/usr/include/zlib.h"\n link "z"\n export *\n}\n')
    fixed += ["-I", str(mod)]
    shared.swift(work, {"EATypes.swift": types, "EALibrary.swift": library, "EADownloader.swift": down, "EAFormats.swift": text("SwiftEA/EAFormats.swift")},
                 ["Stand.swift", "ea.swift"], fixed)


if __name__ == "__main__":
    page, content = [(APP / n).read_text(encoding="utf-8") for n in ("Library.swift", "ContentView.swift")]
    # The two places that start a game are SwiftUI: their text is read.
    ok = "EALibrary.shared.updateUnfinished(offer)" in page and "EALibrary.shared.updateUnfinished($0)" in content
    print(("PASS: " if ok else "FAIL: ") + "Play and shortcuts ask whether an update is unfinished (text)")
    sys.exit(1 if shared.play("ea-download-safe", EA, build, ["run", "restarted"]) or not ok else 0)
