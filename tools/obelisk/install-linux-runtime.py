#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
"""Copy, by cable, what Madeira's Wine Linux engine needs besides the game (ADR-0036 in obelisk-ios):
Obelisk's Debian rootfs and, for one game, a Linux Wine prefix. Adapted from obelisk-ios
tools/ios/install-rocket-league.py (ObeliskHello).

Each copy has a state file: "en cours" first, then "complète" only once the number of files and their
sizes match between the Mac and the iPhone. Madeira refuses a Wine Linux launch until both read
"complète". An interrupted copy is redone by running this script again. The game itself is installed
by Madeira (Epic) and is not copied.

    install-linux-runtime.py --root DIR [--prefix DIR --game-key Sugar] [--device UDID] [--bundle ID]
                             [--only root|prefix]

--root   a Linux rootfs (e.g. the runtime-obelisk-linux/root of the 16 Nov archive)
--prefix a Linux Wine prefix (e.g. Obelisk's Prefixes/<game>-Windows-linux/prefix)

Game logs that repeat the Windows command line (and so a one-use Epic code) are left out of the copy.
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

DEFAULT_BUNDLE = "com.obelisk.madeira.integration"
BASE = "Library/Application Support/ObeliskLinux"


def devicectl(*args, json_out=False):
    cmd = ["xcrun", "devicectl", *args]
    if not json_out:
        subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL)
        return None
    with tempfile.NamedTemporaryFile(suffix=".json") as out:
        subprocess.run(cmd + ["--json-output", out.name], check=True, stdout=subprocess.DEVNULL)
        return json.load(open(out.name))


def first_iphone():
    data = devicectl("list", "devices", json_out=True)
    for d in data["result"]["devices"]:
        props = d.get("hardwareProperties", {})
        if props.get("platform") == "iOS" and props.get("reality") == "physical" and \
                d.get("connectionProperties", {}).get("tunnelState") != "unavailable":
            return d["identifier"]
    raise SystemExit("No iPhone connected.")


class Target:
    def __init__(self, device, bundle):
        self.device, self.bundle = device, bundle

    def copy_to(self, source, remote):
        devicectl("device", "copy", "to", "--device", self.device, "--domain-type", "appDataContainer",
                  "--domain-identifier", self.bundle, "--source", str(source), "--destination", remote)

    def write_state(self, remote, text):
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / "etat"
            f.write_text(text + "\n")
            self.copy_to(f, remote)

    def inventory(self, remote):
        data = devicectl("device", "info", "files", "--device", self.device, "--domain-type", "appDataContainer",
                         "--domain-identifier", self.bundle, "--subdirectory", remote, json_out=True)
        files = {}
        for entry in data["result"]["files"]:
            res = entry.get("resources", {})
            if res.get("isDirectory") and not res.get("isSymbolicLink"):
                continue
            files[entry["relativePath"]] = None if res.get("isSymbolicLink") else entry["metadata"]["size"]
        prefix = remote.rstrip("/") + "/"
        return {k[len(prefix):] if k.startswith(prefix) else k: v for k, v in files.items()}


def local_inventory(root):
    files = {}
    for dirpath, dirnames, filenames in os.walk(root):
        for name in filenames + [d for d in dirnames if os.path.islink(os.path.join(dirpath, d))]:
            p = Path(dirpath) / name
            files[str(p.relative_to(root))] = None if p.is_symlink() else p.stat().st_size
    return files


def strip_links(root):
    # devicectl refuses links whose target holds ".." (Debian rootfs, Wine's dosdevices): the copy goes
    # without links and Madeira makes them again from .obelisk-liens (path TAB target per line).
    lines = []
    for dirpath, dirnames, filenames in os.walk(root):
        for name in filenames + dirnames:
            p = Path(dirpath) / name
            if p.is_symlink():
                target = os.readlink(p)
                rel = str(p.relative_to(root))
                if "\t" in rel + target or "\n" in rel + target:
                    raise SystemExit(f"Unexpected link: {rel}")
                lines.append(f"{rel}\t{target}")
                p.unlink()
        dirnames[:] = [d for d in dirnames if not (Path(dirpath) / d).is_symlink() and (Path(dirpath) / d).exists()]
    (Path(root) / ".obelisk-liens").write_text("\n".join(sorted(lines)) + "\n")
    print(f"{len(lines)} links left out of the copy, made again by Madeira.", flush=True)


def copy(target, name, source, remote, state):
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S")
    target.write_state(state, f"en cours {stamp}")
    print(f"{name}: copying {source} to {remote}…", flush=True)
    target.copy_to(source, remote)
    want = local_inventory(source)
    got = target.inventory(remote)
    missing = [k for k in want if k not in got]
    wrong = [k for k, size in want.items() if size is not None and isinstance(got.get(k), int) and got[k] != size]
    if missing or wrong:
        print(f"{name}: check failed, {len(missing)} missing, {len(wrong)} of another size "
              f"(e.g. {(missing + wrong)[:3]}). State left \"en cours\": run this script again.", flush=True)
        return False
    total = sum(v for v in want.values() if v is not None)
    target.write_state(state, f"complète {stamp} {len(want)} entrées {total} octets")
    print(f"{name}: complete, {len(want)} entries, {total / 2**20:.0f} MiB checked.", flush=True)
    return True


def staged(source, tmp, logs):
    dest = Path(tmp) / Path(source).name
    subprocess.run(["cp", "-cR", str(source), str(dest)], check=True)
    removed = 0
    for pattern in logs:
        for log in dest.glob(pattern):
            log.unlink()
            removed += 1
    if logs:
        print(f"{removed} logs left out of the copy.", flush=True)
    strip_links(dest)
    return dest


# Logs that repeat the game's Windows command line, so a one-use Epic code.
PREFIX_LOGS = ("drive_c/users/*/Documents/My Games/Rocket League/TAGame/Logs/*.log",
               "drive_c/users/*/AppData/Roaming/EasyAntiCheat/*/*/anticheatlauncher*.log")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--device")
    ap.add_argument("--bundle", default=DEFAULT_BUNDLE)
    ap.add_argument("--root", type=Path)
    ap.add_argument("--prefix", type=Path)
    ap.add_argument("--game-key", default="Sugar", help="Epic app name of the game (Rocket League: Sugar)")
    ap.add_argument("--only", choices=("root", "prefix"))
    opts = ap.parse_args()
    if opts.only in (None, "root") and not (opts.root and (opts.root / "usr").is_dir()):
        ap.error("--root must name a Linux rootfs")
    if opts.only in (None, "prefix") and not (opts.prefix and (opts.prefix / "system.reg").is_file()):
        ap.error("--prefix must name a Wine prefix")
    if "/" in opts.game_key or opts.game_key.startswith("."):
        ap.error("invalid --game-key")
    target = Target(opts.device or first_iphone(), opts.bundle)
    ok = True
    if opts.only in (None, "root"):
        with tempfile.TemporaryDirectory(prefix="obelisk-root-", dir=opts.root.parent) as tmp:
            ok &= copy(target, "root", staged(opts.root, tmp, ()), f"{BASE}/runtime/root", f"{BASE}/runtime/root.etat")
        windows = opts.root.parent / "windows"
        if ok and windows.is_dir():
            # Neptune's guest frontends matching this runtime; Madeira puts them in each prefix at launch.
            target.copy_to(windows, f"{BASE}/runtime/windows")
            print(f"Neptune frontends copied ({', '.join(sorted(os.listdir(windows)))}).", flush=True)
        version = opts.root.parent / "runtime.json"
        if ok and version.is_file():
            target.copy_to(version, f"{BASE}/runtime/runtime.json")
            print(f"runtime.json copied ({json.load(open(version)).get('version', '?')}).", flush=True)
    if opts.only in (None, "prefix"):
        home = f"{BASE}/games/{opts.game_key}"
        with tempfile.TemporaryDirectory(prefix="obelisk-prefix-") as tmp:
            ok &= copy(target, "prefix", staged(opts.prefix, tmp, PREFIX_LOGS), f"{home}/prefix", f"{home}/prefix.etat")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
