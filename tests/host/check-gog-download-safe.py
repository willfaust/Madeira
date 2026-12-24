#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""gog-download-safe: GOG downloads that are paused, resumed, cancelled and uninstalled at awkward moments.

Builds the real GOGLibrary.swift, GOGAPI.swift (its server addresses changed, its Keychain item left out), GOGDownloader.swift
and the files they need with stand-ins for iOS (tests/host/gog-store), and plays the steps of gog-store/main.swift against a
stand-in for GOG on 127.0.0.1. Linux only; needs swiftc and zlib's header.
"""
import hashlib, http.server, json, os, shutil, subprocess, sys, tempfile, threading, time, urllib.parse, zlib
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parents[2]
APP = ROOT / "app/Madeira"
md5 = lambda b: hashlib.md5(b).hexdigest()
chunks, metas = {}, {}


def depot(build, files):
    items = []
    for name, data in files.items():
        packed = zlib.compress(data)
        chunks[md5(packed)] = (name, packed)
        items.append({"type": "DepotFile", "path": name, "md5": md5(data),
                      "chunks": [{"md5": md5(data), "size": len(data), "compressedMd5": md5(packed), "compressedSize": len(packed)}]})
    body = json.dumps({"depot": {"items": items}}).encode()
    metas[md5(body)] = body
    size = sum(map(len, files.values()))
    return {"version": 2, "baseProductId": "100", "installDirectory": "Game", "buildId": build,
            "depots": [{"productId": "100", "languages": ["*"], "manifest": md5(body), "size": size, "compressedSize": size}]}


def files(word):
    fill = lambda n: word.encode() + bytes(n)
    info = json.dumps({"playTasks": [{"isPrimary": True, "type": "FileTask", "path": "game.exe"}]}).encode()
    return {"game.exe": b"MZ " + word.encode(), "goggame-100.info": info, "a.dat": fill(6000), "b.dat": fill(7000), "z.dat": b"last" + bytes(100)}


builds = {"1": depot("1", files("one ")), "2": depot("2", files("two "))}


class GOG(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    state = {"latest": "1", "hold": "", "expire": "0", "failrenew": "0"}
    links = 0

    def log_message(self, *a): pass

    def reply(self, body, status=200):
        body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def do_GET(self):
        url = urllib.parse.urlparse(self.path); path, query, state = url.path, dict(urllib.parse.parse_qsl(url.query, True)), GOG.state
        me = f"http://127.0.0.1:{self.server.server_port}"
        try:
            if path == "/ctl": state.update(query); return self.reply({})
            if path == "/auth/token": return self.reply({"access_token": "a", "refresh_token": "r", "user_id": "7", "expires_in": 36000})
            if path == "/embed/userData.json": return self.reply({"username": "player"})
            if path == "/embed/user/data/games": return self.reply({"owned": [100]})
            if path == "/embed/account/getFilteredProducts": return self.reply({"totalPages": 1, "products": [{"id": 100, "title": "Game", "worksOn": {"Windows": True}}]})
            if path.endswith("/os/windows/builds"): return self.reply({"items": [{"build_id": state["latest"], "generation": 2, "link": f"{me}/build/{state['latest']}"}]})
            if path.startswith("/build/"): return self.reply(builds[path[7:]])
            if path.startswith("/cdn/content-system/v2/meta/"): return self.reply(metas[path.rsplit("/", 1)[1]])
            if path.endswith("/secure_link"):
                GOG.links += 1
                if state["expire"] == "2" and state["failrenew"] == "1": state["failrenew"] = "0"; return self.reply(b"", 500)
                fresh = state["expire"] == "2"
                if state["expire"] == "1": state["expire"] = "2"
                return self.reply({"urls": [{"url_format": me + "/chunk{path}?t={t}", "parameters": {"path": "", "t": "new" if fresh else "old"}}]})
            if path.startswith("/chunk/"):
                if state["expire"] == "2" and query["t"] == "old": return self.reply(b"", 403)
                name, body = chunks[path.rsplit("/", 1)[1]]
                for _ in range(1500):
                    if state["hold"] != name: break
                    time.sleep(0.02)
                return self.reply(body)
            return self.reply(b"", 404)
        except (BrokenPipeError, ConnectionResetError): pass


def build(work):
    src = work / "src"; src.mkdir()
    head = "import Foundation\nimport FoundationNetworking\n"
    text = lambda n: (APP / n).read_text(encoding="utf-8")
    api = text("SwiftGOG/GOGAPI.swift")
    a, b = api.index("/// The Keychain item: service"), api.index("actor GOGAPI {")
    api = api[:a] + api[b:]
    for real, here in (("https://auth.gog.com", "/auth"), ("https://embed.gog.com\"\n", "/embed"), ("https://content-system.gog.com", "/content"), ("https://gog-cdn-fastly.gog.com", "/cdn")):
        assert api.count('"' + real) == 1, real
        api = api.replace('"' + real + ("" if real.endswith("\n") else '"'), f'server + "{here}"' + ("\n" if real.endswith("\n") else ""))
    api = api.replace("https://gamesdb.gog.com", "\\(server)/none").replace('scheme == "https"', 'scheme?.hasPrefix("http") == true')
    shim = {"__file__": str(HERE.with_name("check-gog-cloud.py")), "__name__": "gog_cloud"}
    exec(compile(HERE.with_name("check-gog-cloud.py").read_text(encoding="utf-8").rsplit("\nmain()", 1)[0], "check-gog-cloud.py", "exec"), shim)
    hashes = shim["SHIM"].split("struct SymmetricKey")[0].replace("enum MD5 {", """struct MD5 {
        var all = Data()
        mutating func update(data: Data) { all.append(data) }
        func finalize() -> [UInt8] { Self.hash(data: all) }""") + "func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }\n"
    parts = {"GOGAPI.swift": api, "Hashes.swift": hashes}
    for n in ("GOGLibrary.swift", "SwiftGOG/GOGDownloader.swift", "SwiftGOG/GOGSetup.swift", "SwiftGOG/GOGInstallScript.swift", "SwiftGOG/Galaxy/GalaxySupport.swift"): parts[Path(n).name] = text(n)
    d = parts["GOGDownloader.swift"]   # Foundation on Linux has no important-usage estimate
    a = d.index("        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityFor"); b = d.index("    /// Whether the file on disk holds")
    parts["GOGDownloader.swift"] = d[:a] + "        return 1 << 40\n    }\n\n" + d[b:]
    for name, body in parts.items():
        for m in ("CryptoKit", "Compression", "UIKit", "Security", "Combine"): body = body.replace(f"import {m}\n", "")
        (src / name).write_text(head + body, encoding="utf-8")
    for p in (HERE.with_name("gog-store")).glob("*.swift"): shutil.copy(p, src)
    mod = work / "zlibmod"; mod.mkdir()
    (mod / "module.modulemap").write_text('module zlib [system] {\n header "/usr/include/zlib.h"\n link "z"\n export *\n}\n')
    fixed = ["-D", "FIXED"] if "func updateUnfinished" in parts["GOGLibrary.swift"] else []
    r = subprocess.run([shutil.which("swiftc") or str(Path.home() / "tools/swift/usr/bin/swiftc"), "-swift-version", "5", "-j2", "-I", str(mod), *fixed, "-o", str(work / "play")]
                       + [str(p) for p in sorted(src.glob("*.swift"))], capture_output=True, text=True)
    if r.returncode: print("\n".join(l for l in (r.stdout + r.stderr).splitlines() if "error:" in l)[:4000]); sys.exit("FAIL: the Swift sources did not compile")


def main():
    failures = 0
    def check(ok, what):
        nonlocal failures
        print(("PASS: " if ok else "FAIL: ") + what); failures += not ok
    page, content, pages = [(APP / n).read_text(encoding="utf-8") for n in ("Library.swift", "ContentView.swift", "GOGGames.swift")]
    # The two places that start a game and the page's button are SwiftUI: their text is read.
    check("GOGLibrary.shared.updateUnfinished(product)" in page and "GOGLibrary.shared.updateUnfinished($0)" in content, "Play and shortcuts ask whether an update is unfinished (text)")
    check("if gog.installed[id] == nil { uninstalled() }" in pages, "the page closes only when the game is uninstalled (text)")
    work = Path(tempfile.mkdtemp(prefix="gog-download-safe-"))
    http.server.ThreadingHTTPServer.daemon_threads = True
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), GOG)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        build(work)
        env = dict(os.environ, GOG_TEST_SERVER=f"http://127.0.0.1:{server.server_port}", GOG_TEST_ROOT=str(work / "root"), HOME=str(work / "home"), XDG_DATA_HOME=str(work / "home/data"),
                   no_proxy="127.0.0.1", NO_PROXY="127.0.0.1")
        r = subprocess.run([str(work / "play")], capture_output=True, text=True, timeout=300, env=env)
        print(r.stdout, end="")
        failures += r.stdout.count("FAIL:")
        if r.returncode or "PASS:" not in r.stdout: print("FAIL: the run ended with", r.returncode, r.stderr[-1500:]); failures += 1
    finally:
        server.shutdown(); shutil.rmtree(work, ignore_errors=True)
    print("PASS" if not failures else f"FAIL: {failures} failed")
    sys.exit(1 if failures else 0)


main()
