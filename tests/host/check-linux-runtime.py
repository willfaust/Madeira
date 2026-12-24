#!/usr/bin/env python3
"""Unpacks a Voile archive with app/Madeira/LinuxRuntimeInstaller.swift on the Mac and compares
the result with tar's: same files, modes and link targets under linux/root, linux/windows.

    tests/host/check-linux-runtime.py voile-v26.3.0-26.tar.xz
"""
import os, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
archive = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    main = tmp / "main.swift"
    main.write_text('import Foundation\nlet a = CommandLine.arguments\n'
                    'let r = try LinuxRuntimeInstaller.unpack(tarXZ: URL(fileURLWithPath: a[1]), into: URL(fileURLWithPath: a[2]))\n'
                    'print(r.files, r.links)\n')
    subprocess.run(["xcrun", "swiftc", "-O", "-o", tmp / "rt", ROOT / "app/Madeira/LinuxRuntimeInstaller.swift", main], check=True)
    subprocess.run([tmp / "rt", archive, tmp / "out"], check=True)
    subprocess.run(["tar", "-xJf", archive, "-C", tmp], check=True)
    src = next(tmp.glob("voile-*"))
    def listing(base):
        out = {}
        for d, dirs, files in os.walk(base):
            for n in files + [x for x in dirs if os.path.islink(os.path.join(d, x))]:
                p = Path(d) / n
                rel = str(p.relative_to(base))
                out[rel] = ("l", os.readlink(p)) if p.is_symlink() else ("f", p.stat().st_size, p.stat().st_mode & 0o777)
        return out
    for part, ref in (("root", src / "linux/root"), ("windows", src / "linux/windows"), ("wine", src / "linux/wine")):
        a, b = listing(ref), listing(tmp / "out" / part)
        if a != b:
            print(f"FAIL {part}: {len(set(a) ^ set(b))} entries differ, {sum(a[k] != b[k] for k in set(a) & set(b))} changed")
            sys.exit(1)
    # (linux-steam-start) Valve's client files come along too.
    for part, ref in (("steam/linux64/steamclient.so", "linux/steam/linux64/steamclient.so"), ("steam/steamclient.dll", "steam/steamclient.dll"),
                      ("steam/steamclient64.dll", "steam/steamclient64.dll")):
        assert (tmp / "out" / part).read_bytes() == (src / ref).read_bytes(), part
    assert (src / "runtime.json").read_bytes() == (tmp / "out/runtime.json").read_bytes()
    print("PASS: Voile archive unpacked like tar (files, modes, links)")
