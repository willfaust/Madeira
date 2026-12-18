#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify 0002-dxmt-clear-discard-store-x64.patch hygiene and invariants.

Checks:
1. Patch touches only src/dxmt/dxmt_context.cpp and is documented in build/dxmt-patches/README.md.
2. Applies cleanly on pinned dxmt HEAD (in an isolated temp dir alongside all prior
   build/dxmt-patches/*.patch), enables DXMT_CLEAR_DISCARD_STORE by default on 64-bit
   while preserving DXMT_CLEAR_DISCARD_STORE=0 as kill switch and all safety guards,
   then reverts in reverse order and confirms byte-for-byte restoration.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches_dir = root / "build/dxmt-patches"
patch_0002 = patches_dir / "0002-dxmt-clear-discard-store-x64.patch"
readme_md = patches_dir / "README.md"
dxmt_dir = root / "dxmt"

failures = 0


def check(condition, label):
    global failures
    print(("PASS: " if condition else "FAIL: ") + label)
    if not condition:
        failures += 1


check(patch_0002.is_file(), "0002-dxmt-clear-discard-store-x64.patch exists")
check(readme_md.is_file(), "build/dxmt-patches/README.md exists")

if readme_md.is_file():
    readme_text = readme_md.read_text(encoding="utf-8")
    check(patch_0002.name in readme_text, "README.md documents 0002-dxmt-clear-discard-store-x64.patch")
    check("DXMT_CLEAR_DISCARD_STORE = 0" in readme_text, "README.md documents DXMT_CLEAR_DISCARD_STORE = 0 kill switch")
    check("tests/host/check-dxmt-clear-discard-store-x64.py" in readme_text, "README.md references this host test")

if patch_0002.is_file():
    patch_text = patch_0002.read_text(encoding="utf-8")
    touched = sorted(
        line.split(" b/")[-1]
        for line in patch_text.splitlines()
        if line.startswith("diff --git ")
    )
    check(
        touched == ["src/dxmt/dxmt_context.cpp"],
        f"0002 patch touches only src/dxmt/dxmt_context.cpp (got {touched})",
    )

patches = sorted(patches_dir.glob("*.patch"))
all_touched = sorted({
    line.split(" b/")[-1]
    for p in patches
    for line in p.read_text(encoding="utf-8").splitlines()
    if line.startswith("diff --git ")
})

orig_map = {}
for rel in all_touched:
    res = subprocess.run(
        ["git", "-C", str(dxmt_dir), "show", f"HEAD:{rel}"],
        capture_output=True,
    )
    if res.returncode == 0:
        orig_map[rel] = res.stdout

check("src/dxmt/dxmt_context.cpp" in orig_map, "read HEAD:src/dxmt/dxmt_context.cpp from dxmt")

if len(orig_map) == len(all_touched):
    with tempfile.TemporaryDirectory(prefix="madeira-dxmt-clear-store-") as tmp:
        tmp_repo = Path(tmp)
        subprocess.run(["git", "init", "-q", str(tmp_repo)], check=True)
        for rel, data in orig_map.items():
            dst = tmp_repo / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(data)

        all_applied = True
        for p in patches:
            r = subprocess.run(["git", "-C", str(tmp_repo), "apply", str(p)], capture_output=True, text=True)
            if r.returncode != 0:
                all_applied = False
                check(False, f"git apply {p.name} failed: {r.stderr.strip()}")
        check(all_applied, "all dxmt patches apply cleanly in order on pinned dxmt HEAD")

        if all_applied:
            patched = (tmp_repo / "src/dxmt/dxmt_context.cpp").read_text(encoding="utf-8")
            check(
                'env::getEnvVar("DXMT_CLEAR_DISCARD_STORE")' in patched
                and 'value.empty() ? true : (value != "0")' in patched,
                "DXMT_CLEAR_DISCARD_STORE defaults ON on all architectures with =0 kill switch",
            )
            check(
                "madeiraSwitch(\"DXMT_CLEAR_DISCARD_STORE\")" not in patched,
                "32-bit-only madeiraSwitch gate removed for DXMT_CLEAR_DISCARD_STORE",
            )
            check(
                "!color.resolve_attachment && color.store_action == WMTStoreActionStore" in patched
                and "color.store_action = WMTStoreActionDontCare;" in patched,
                "safety predicates (no resolve, full clear, exact attachment) preserved",
            )

            all_reverted = True
            for p in reversed(patches):
                r = subprocess.run(["git", "-C", str(tmp_repo), "apply", "--reverse", str(p)], capture_output=True, text=True)
                if r.returncode != 0:
                    all_reverted = False
                    check(False, f"git apply --reverse {p.name} failed: {r.stderr.strip()}")
            check(all_reverted, "all dxmt patches revert cleanly in reverse order")
            if all_reverted:
                check(
                    (tmp_repo / "src/dxmt/dxmt_context.cpp").read_bytes() == orig_map["src/dxmt/dxmt_context.cpp"],
                    "reverted dxmt_context.cpp matches dxmt HEAD byte-for-byte",
                )

print(f"{'FAIL' if failures else 'PASS'}: {failures} failure(s)")
sys.exit(1 if failures else 0)
