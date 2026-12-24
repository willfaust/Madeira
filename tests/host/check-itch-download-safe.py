#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""itch-download-safe: itch.io and Game Jolt downloads that are paused, continued and cancelled, and a start without a connection.

Builds the real ItchLibrary.swift, ItchAPI.swift and GameJoltAPI.swift (their server addresses changed, the Keychain item
left out), ItchArchive.swift, itch_7z.c and GameJoltLibrary.swift (without its settings page) with stand-ins for iOS
(tests/host/small-stores), and plays the steps of small-stores/itch.swift against a stand-in for both stores on 127.0.0.1.
Linux only; needs swiftc, a C compiler, zlib's header and liblzma.
"""
import http.server, io, json, os, random, shutil, subprocess, sys, tempfile, threading, time, urllib.parse, zipfile
from pathlib import Path

HERE = Path(__file__).resolve()
APP = HERE.parents[2] / "app/Madeira"
SWIFTC = shutil.which("swiftc") or str(Path.home() / "tools/swift/usr/bin/swiftc")


def zipped(files, method=zipfile.ZIP_STORED):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", method) as z:
        for name, data in files.items(): z.writestr(name, data)
    return out.getvalue()


plain = zipped({"Game.exe": b"MZ game", "data.bin": random.Random(1).randbytes(4_000_000)})
inner = zipped({"Nested.exe": b"MZ nested", **{f"big{n}.bin": bytes(60_000_000) for n in range(4)}}, zipfile.ZIP_DEFLATED)
FILES = {"plain.zip": plain, "nested.zip": zipped({"README.txt": b"unpack me", "inner.zip": inner})}
UPLOADS = {1: "plain.zip", 2: "nested.zip", 3: "plain.zip"}
JOLT = {8: ("Small", "plain.zip"), 9: ("Jolt", "nested.zip")}


class Store(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    state, counts = {}, {}

    def log_message(self, *a): pass

    def reply(self, body, status=200, extra=()):
        body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        for k, v in extra: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def file(self, name):
        body, status, extra = FILES[name], 200, [("ETag", f'"{name}"')]
        Store.counts[name] = Store.counts.get(name, 0) + 1
        want = self.headers.get("Range")
        if want and self.headers.get("If-Range") == f'"{name}"':
            start = int(want[6:-1]); extra.append(("Content-Range", f"bytes {start}-{len(body) - 1}/{len(body)}")); body = body[start:]; status = 206
        self.send_response(status)
        for k, v in extra: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body))); self.end_headers()
        half = 2_200_000
        self.wfile.write(body[:half]); self.wfile.flush()
        if Store.state.get("cut") and len(body) > half: self.close_connection = True; self.connection.shutdown(2); return
        for _ in range(1500):
            if Store.state.get("hold") != "half" or len(body) <= half: break
            time.sleep(0.02)
        self.wfile.write(body[half:])

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        build = int(self.path.rsplit("/", 1)[1])
        self.reply({"payload": {"url": f"http://127.0.0.1:{self.server.server_port}/file/{JOLT[build][1]}"}})

    def do_GET(self):
        url = urllib.parse.urlparse(self.path); path, query = url.path, dict(urllib.parse.parse_qsl(url.query, True))
        try:
            if path == "/ctl":
                if "clear" in query: Store.counts.clear()
                Store.state.update(query); return self.reply({})
            if path == "/count": return self.reply(str(Store.counts.get(query["name"], 0)).encode())
            if Store.state.get("down"): return self.reply(b"", 503)
            if path == "/profile": return self.reply({"user": {"username": "player"}})
            if path == "/profile/collections": return self.reply({"collections": []})
            if path == "/profile/owned-keys":
                games = {1: "Game", 2: "Nested", 3: "Other"}
                return self.reply({"owned_keys": [{"id": 70 + n, "game_id": n, "game": {"id": n, "title": t, "platforms": {"windows": "all"}}} for n, t in games.items()]})
            if path.startswith("/games/"):
                n = int(path.split("/")[2]); name = UPLOADS[n]
                return self.reply({"uploads": [{"id": n, "filename": name, "size": len(FILES[name]), "type": "default", "platforms": {"windows": "all"}, "build_id": 1}]})
            if path.startswith("/uploads/"): return self.file(UPLOADS[int(path.split("/")[2])])
            if path.startswith("/file/"): return self.file(path[6:])
            if path.startswith("/gj/overview/"):
                n = int(path.rsplit("/", 1)[1]); title, name = JOLT[n]
                return self.reply({"payload": {"game": {"title": title}, "builds": [{"id": n, "os_windows_64": True, "type": "downloadable", "primary_file": {"filename": name, "filesize": len(FILES[name])}}]}})
            return self.reply(b"", 404)
        except (BrokenPipeError, ConnectionResetError, OSError): pass


def swift(work, parts, copies, more=()):
    """Compiles the given sources with small-stores/<copies>; ends the run when they do not compile."""
    src = work / "src"; src.mkdir()
    for name, body in parts.items():
        for m in ("CryptoKit", "UIKit", "Security", "SwiftUI"): body = body.replace(f"import {m}\n", "")
        (src / name).write_text("import Foundation\nimport FoundationNetworking\n" + body, encoding="utf-8")
    for name in copies: shutil.copy(HERE.with_name("small-stores") / name, src / ("main.swift" if name != "Stand.swift" else name))
    r = subprocess.run([SWIFTC, "-swift-version", "5", "-j2", "-o", str(work / "play"), *more] + [str(p) for p in sorted(src.glob("*.swift"))], capture_output=True, text=True)
    if r.returncode: print("\n".join(l for l in (r.stdout + r.stderr).splitlines() if "error" in l)[:4000]); sys.exit("FAIL: the Swift sources did not compile")


def cut(text, start, end, new=""):
    a = text.index(start); b = text.index(end, a)
    return text[:a] + new + text[b:]


def replace(text, old, new):
    assert text.count(old) == 1, old
    return text.replace(old, new)


def build(work):
    text = lambda n: (APP / n).read_text(encoding="utf-8")
    api = cut(text("SwiftItch/ItchAPI.swift"), "/// The Keychain item: service", "actor ItchAPI {")
    api = replace(api, 'URL(string: "https://api.itch.io")!', "URL(string: storeServer)!")
    library = cut(text("ItchLibrary.swift"), "        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityFor", "    }\n", "        return testFree\n")
    jolt = text("GameJoltLibrary.swift"); jolt = jolt[:jolt.index("/// Settings › Game Jolt: paste")]
    joltAPI = replace(text("SwiftGameJolt/GameJoltAPI.swift"), '"https://gamejolt.com/site-api/web/discover/games/"', 'storeServer + "/gj/"')
    joltAPI = joltAPI.replace('url.scheme == "https"', 'url.scheme?.hasPrefix("http") == true')
    mod = work / "mods"; (mod / "z").mkdir(parents=True); (mod / "s").mkdir()
    (mod / "z/module.modulemap").write_text('module zlib [system] {\n header "/usr/include/zlib.h"\n link "z"\n export *\n}\n')
    (mod / "s/module.modulemap").write_text(f'module sevenzip {{\n header "{APP}/SwiftItch/itch_7z.h"\n export *\n}}\n')
    cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
    subprocess.run([cc, "-O1", "-c", "-o", str(work / "itch_7z.o"), str(APP / "SwiftItch/itch_7z.c")], check=True)
    swift(work, {"ItchAPI.swift": api, "ItchLibrary.swift": library, "ItchArchive.swift": "import sevenzip\n" + text("SwiftItch/ItchArchive.swift"),
                 "GameJoltLibrary.swift": jolt, "GameJoltAPI.swift": joltAPI}, ["Stand.swift", "itch.swift"],
          ["-I", str(mod / "z"), "-I", str(mod / "s"), str(work / "itch_7z.o"), "-llzma", "-lz"])


def play(name, handler, build, runs, before=lambda run: None):
    """Builds, serves, runs the program once for every word in `runs`; counts the FAIL lines."""
    failures, work = 0, Path(tempfile.mkdtemp(prefix=name + "-"))
    http.server.ThreadingHTTPServer.daemon_threads = True
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    server.handle_error = lambda *a: None
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        build(work)
        env = dict(os.environ, STORE_TEST_SERVER=f"http://127.0.0.1:{server.server_port}", STORE_TEST_ROOT=str(work / "root"), STORE_TEST_KEY="test",
                   HOME=str(work / "home"), XDG_DATA_HOME=str(work / "home/data"), no_proxy="127.0.0.1", NO_PROXY="127.0.0.1")
        for run in runs:
            before(run)
            r = subprocess.run([str(work / "play"), run], capture_output=True, text=True, timeout=300, env=env)
            print(r.stdout, end="")
            failures += r.stdout.count("FAIL:")
            if r.returncode or "PASS:" not in r.stdout + ("PASS:" if "FAIL:" in r.stdout else ""): print("FAIL: the run ended with", r.returncode, r.stderr[-1500:]); failures += 1
    finally:
        server.shutdown(); shutil.rmtree(work, ignore_errors=True)
    print("PASS" if not failures else f"FAIL: {failures} failed")
    return failures


if __name__ == "__main__":
    def before(run): Store.state["down"] = "1" if run == "offline" else ""
    sys.exit(1 if play("itch-download-safe", Store, build, ["run", "offline", "later"], before) else 0)
