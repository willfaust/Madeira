#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
"""Run disposable, offline Linux-engine probes. Never reads account stores."""
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time


def run_probe(engine, root, wine, dxmt, output, name, command, timeout):
    # Each invocation gets a new process and prefix: LKD cannot restart in-process.
    folder = output / name
    folder.mkdir()
    home = folder / "home"
    home.mkdir(mode=0o700)
    log = folder / "engine.log"
    with tempfile.TemporaryDirectory(prefix="md-ob-") as short:
        for path in (root, wine, home, Path(short)):
            if any(c in str(path) for c in ";:"):
                raise ValueError("A bind path contains a reserved separator")
        # Allowlist the host environment. In particular, never inherit any store
        # token or launch arguments from a previous development session.
        env = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR") if k in os.environ}
        env.update(FEXDARWIN_ROOT_RO="1", OBH_GUEST_ENV="LANG=C;LC_ALL=C",
                   OBH_WSD=short, OBH_DXMT=str(dxmt),
                   FEXDARWIN_BIND=f"/opt/wine={wine}:ro;/home/user={home};/tmp={short}")
        shell = ("export HOME=/home/user USER=user LOGNAME=user WINEARCH=win64 "
                 "WINEPREFIX=/home/user/prefix WINEDLLOVERRIDES='mscoree,mshtml=;winemenubuilder.exe=d'; "
                 + command)
        started = time.monotonic()
        with (folder / "host.log").open("wb") as stream:
            process = subprocess.Popen([str(engine), str(root), str(log), "0", "/bin/sh", "-c", shell],
                                       env=env, stdout=stream, stderr=stream, start_new_session=True)
            timed_out = False
            try:
                status = process.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
                os.killpg(process.pid, signal.SIGKILL)
                status = process.wait()
        text = log.read_text(errors="replace") if log.exists() else ""
        expected = "wine-" if name == "wine-version" else "Microsoft Windows"
        return {"name": name, "exit_code": status, "timeout": timed_out,
                "elapsed_seconds": round(time.monotonic() - started, 2),
                "expected_output_found": expected in text,
                "passed": status == 0 and not timed_out and expected in text}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", required=True, type=Path)
    parser.add_argument("--root", required=True, type=Path)
    parser.add_argument("--wine", required=True, type=Path)
    parser.add_argument("--dxmt", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--timeout", type=int, default=90)
    args = parser.parse_args()
    engine, root, wine = (p.resolve() for p in (args.engine, args.root, args.wine))
    for path in (engine, args.dxmt, root / "usr/bin/dash", wine / "bin/wine", wine / "bin/wineserver"):
        if not path.is_file():
            parser.error(f"Missing input: {path}")
    # Refuse existing output, so neither old prefixes nor previous results change.
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False, mode=0o700)
    results = []
    for name, command in (
        ("wine-version", "/opt/wine/bin/wine --version"),
        ("wine-cmd", "/opt/wine/bin/wine cmd /c ver; rc=$?; /opt/wine/bin/wineserver -k; exit $rc"),
    ):
        result = run_probe(engine, root, wine, args.dxmt.resolve(), output, name, command, args.timeout)
        results.append(result)
        print(json.dumps(result), flush=True)
    report = {"platform": "macOS host; not an iOS validation", "accounts_tested": False,
              "rendering_tested": False, "input_tested": False, "probes": results}
    (output / "results.json").write_text(json.dumps(report, indent=2) + "\n")
    return 0 if all(r["passed"] for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
