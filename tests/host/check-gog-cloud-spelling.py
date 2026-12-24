#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""gog-cloud-spelling: a save whose name differs only in case here and in GOG's cloud is one save, as on Windows.

Runs the real GOGCloudSaves.swift, built with the stand-in service and driver of check-gog-cloud.py, through what a player
does: get the PC's saves, play, sync, play on the PC, open Madeira. No network but 127.0.0.1. Needs swiftc and zlib's header.
"""
import gzip, http.server, shutil, subprocess, sys, tempfile, threading
from pathlib import Path

HERE = Path(__file__).resolve()
base = {"__file__": str(HERE.with_name("check-gog-cloud.py")), "__name__": "gog_cloud"}
exec(compile(HERE.with_name("check-gog-cloud.py").read_text(encoding="utf-8").rsplit("\nmain()", 1)[0], "check-gog-cloud.py", "exec"), base)
Cloud, put = base["Cloud"], base["put"]
failures = 0


def check(ok, what):
    global failures
    print(("PASS: " if ok else "FAIL: ") + what)
    failures += not ok


work = Path(tempfile.mkdtemp(prefix="gog-cloud-spelling-"))
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Cloud)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    base["build"](work)
    dev, back, record = work / "device", work / "backup", work / "record.json"

    def run(what):
        r = subprocess.run([str(work / "driver"), what, str(server.server_port), str(dev), str(back), str(record)], capture_output=True, text=True, timeout=60)
        return r.returncode, r.stdout.strip()

    def cloud(name): return gzip.decompress(Cloud.objects[name][0]) if name in Cloud.objects else None

    (dev / "profile").mkdir(parents=True)      # the game made its folder at its first start, in lower case
    put("saves/Profile/slot1.sav", b"from the PC")
    check(run("look") == (0, "download"), "the PC's save comes down")
    run("download")
    check((dev / "profile/slot1.sav").read_bytes() == b"from the PC" and not (dev / "Profile").exists(), "into the folder that is there")
    check(run("look") == (0, "inSync"), "in sync afterwards")
    (dev / "profile/slot1.sav").write_bytes(b"played on here")
    check(run("look") == (0, "upload"), "played here: upload")
    run("upload")
    check(cloud("saves/Profile/slot1.sav") == b"played on here", "the new save replaces the cloud's own copy")
    check(sorted(Cloud.objects) == ["saves/Profile/slot1.sav"], "GOG has the save once, not in two spellings")
    check(run("look") == (0, "inSync"), "in sync afterwards")
    put("saves/Profile/slot2.sav", b"a second save from the PC")
    check(run("look") == (0, "download"), "the PC adds a save: download")
    run("download")
    check((dev / "profile/slot1.sav").read_bytes() == b"played on here", "the newer save here is not replaced by the old one")
    check((dev / "profile/slot2.sav").read_bytes() == b"a second save from the PC", "the PC's new save is here")

    # What build 236 left: both spellings in the cloud, and its record of them.
    shutil.rmtree(dev); (dev / "profile").mkdir(parents=True); record.unlink(); Cloud.objects.clear()
    put("saves/profile/slot1.sav", b"new"); put("saves/Profile/slot1.sav", b"old")
    rows = {"saves/profile/slot1.sav": "2026-12-05T10:00:00+00:00", "saves/Profile/slot1.sav": "2026-12-01T10:00:00+00:00"}
    import json
    real = Cloud.do_GET
    def listed(self):
        if self.key() != "": return real(self)
        self.reply(200, json.dumps([{"name": n, "hash": o[1], "last_modified": rows[n]} for n, o in Cloud.objects.items()]).encode(), [("Content-Type", "application/json")])
    Cloud.do_GET = listed
    run("download")
    check((dev / "profile/slot1.sav").read_bytes() == b"new", "two spellings in the cloud: the newest one comes down")
finally:
    server.shutdown(); shutil.rmtree(work, ignore_errors=True)
print("PASS" if not failures else f"FAIL: {failures} failed")
sys.exit(1 if failures else 0)
