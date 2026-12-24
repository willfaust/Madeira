#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception, see LICENSE-EXCEPTION.md.
"""Apply the DXMT patches to a temporary checkout. No game or Apple SDK needed."""
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
dxmt = root / "dxmt"
directx = dxmt / "include/native/directx"
tests = Path(__file__).resolve().parent / "nfsw-batch"
cc = shlex.split(os.environ.get("CC", "cc"))
flags = shlex.split(os.environ.get("CFLAGS", ""))


def run(*cmd, **kwargs):
    subprocess.run(cmd, check=True, **kwargs)


if not (directx / "d3d9.h").is_file():
    sys.exit("Initialize dxmt and dxmt/include/native/directx first (recursive submodules).")

with tempfile.TemporaryDirectory() as temp:
    tmp = Path(temp)
    tree = tmp / "dxmt"
    run("git", "-C", dxmt, "worktree", "add", "-q", "--detach", tree, "HEAD")
    try:
        for patch in sorted((root / "build/dxmt-patches").glob("*.patch")):
            # A patch the pinned dxmt already holds (0001-d3d9-index-range-per-draw: its two commits moved into the pin in 0.2.188) is skipped, as apply.sh does.
            if subprocess.run(("git", "-C", str(tree), "apply", "--reverse", "--check", str(patch)), capture_output=True).returncode == 0:
                continue
            run("git", "-C", tree, "apply", patch)
        shim = tree / "src/d3d9shim"
        unix = tree / "src/d3d9/unix"
        run(sys.executable, "-B", shim / "gen_d3d9_thunks.py", "--check", "-o", tmp)
        includes = ["-I" + str(p) for p in (shim, unix, directx, tree / "include/native/windows")]
        common = cc + ["-std=c11", "-O1", "-Wall", "-Wextra", "-Werror"] + includes
        run(*common, "-c", unix / "d3d9_unix_table.c", "-o", tmp / "table.o")
        run(*common, *flags, tests / "guest_batch_test.c", tests / "native_batch_test.c",
            "-o", tmp / "batch")
        run(tmp / "batch")
        env = os.environ.copy()
        env["CFLAGS"] = shlex.join(flags + ["-I" + str(directx)])
        run(sys.executable, tests / "test-lifetime.py", tree, env=env)
    finally:
        run("git", "-C", dxmt, "worktree", "remove", "--force", tree)
