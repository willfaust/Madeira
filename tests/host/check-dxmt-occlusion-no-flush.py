#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify 0003-dxmt-occlusion-no-flush-and-bc-stream-quiet.patch hygiene and invariants.

Checks:
1. Patch touches only src/d3d11/d3d11_context_{impl,imm,def}.cpp and is documented
   in build/dxmt-patches/README.md.
2. Applies cleanly on pinned dxmt HEAD after patches 0001..0002, gates promote_flush
   in End(OCCLUSION / OCCLUSION_PREDICATE) behind MADEIRA_D3D11_OCCLUSION_NO_FLUSH=0
   on both immediate and deferred contexts, silences zero-activity BCStreamReport
   lines, and reverts byte-for-byte in reverse order.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches_dir = root / "build/dxmt-patches"
patch_0003 = patches_dir / "0003-dxmt-occlusion-no-flush-and-bc-stream-quiet.patch"
readme_md = patches_dir / "README.md"
dxmt_dir = root / "dxmt"

failures = 0


def check(condition, label):
    global failures
    print(("PASS: " if condition else "FAIL: ") + label)
    if not condition:
        failures += 1


check(patch_0003.is_file(), "0003-dxmt-occlusion-no-flush-and-bc-stream-quiet.patch exists")
check(readme_md.is_file(), "build/dxmt-patches/README.md exists")

if readme_md.is_file():
    readme_text = readme_md.read_text(encoding="utf-8")
    check(patch_0003.name in readme_text, "README.md documents 0003 patch")
    check("MADEIRA_D3D11_OCCLUSION_NO_FLUSH = 0" in readme_text, "README.md documents MADEIRA_D3D11_OCCLUSION_NO_FLUSH = 0 kill switch")
    check("tests/host/check-dxmt-occlusion-no-flush.py" in readme_text, "README.md references this host test")

if patch_0003.is_file():
    patch_text = patch_0003.read_text(encoding="utf-8")
    touched = sorted(
        line.split(" b/")[-1]
        for line in patch_text.splitlines()
        if line.startswith("diff --git ")
    )
    expected = [
        "src/d3d11/d3d11_context_def.cpp",
        "src/d3d11/d3d11_context_imm.cpp",
        "src/d3d11/d3d11_context_impl.cpp",
    ]
    check(touched == expected, f"0003 touches only expected d3d11 context files (got {touched})")

patches = sorted(patches_dir.glob("*.patch"))
all_touched = sorted({
    line.split(" b/")[-1]
    for p in patches
    for line in p.read_text(encoding="utf-8").splitlines()
    if line.startswith("diff --git ")
})

orig_map = {}
for rel in all_touched:
    res = subprocess.run(["git", "-C", str(dxmt_dir), "show", f"HEAD:{rel}"], capture_output=True)
    if res.returncode == 0:
        orig_map[rel] = res.stdout

check(len(orig_map) == len(all_touched), f"read all {len(all_touched)} touched files from dxmt HEAD")

if len(orig_map) == len(all_touched):
    with tempfile.TemporaryDirectory(prefix="madeira-dxmt-occ-") as tmp:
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
        check(all_applied, f"all {len(patches)} dxmt patches apply cleanly in order")

        if all_applied:
            impl = (tmp_repo / "src/d3d11/d3d11_context_impl.cpp").read_text(encoding="utf-8")
            imm = (tmp_repo / "src/d3d11/d3d11_context_imm.cpp").read_text(encoding="utf-8")
            dfc = (tmp_repo / "src/d3d11/d3d11_context_def.cpp").read_text(encoding="utf-8")

            check(
                'env::getEnvVar("MADEIRA_D3D11_OCCLUSION_NO_FLUSH") != "0"' in impl,
                "MADEIRA_D3D11_OCCLUSION_NO_FLUSH kill switch defaults ON and disables on '0'",
            )
            check(
                "if (!d3d11OcclusionNoFlushEnabled())\n        promote_flush = true;" in imm,
                "immediate context End(OCCLUSION) gates promote_flush on d3d11OcclusionNoFlushEnabled()",
            )
            check(
                "if (!d3d11OcclusionNoFlushEnabled())\n        promote_flush = true;" in dfc,
                "deferred context End(OCCLUSION) gates promote_flush on d3d11OcclusionNoFlushEnabled()",
            )
            check(
                "if (total == 0 &&" in impl and "g_cp_bc_stg_fail.load(std::memory_order_relaxed) == 0)" in impl,
                "BCStreamReport skips logging when all BC/clamp/copy counters are zero",
            )

            all_reverted = True
            for p in reversed(patches):
                r = subprocess.run(["git", "-C", str(tmp_repo), "apply", "--reverse", str(p)], capture_output=True, text=True)
                if r.returncode != 0:
                    all_reverted = False
                    check(False, f"git apply --reverse {p.name} failed: {r.stderr.strip()}")
            check(all_reverted, f"all {len(patches)} dxmt patches revert cleanly in reverse order")
            if all_reverted:
                for rel in ["src/d3d11/d3d11_context_def.cpp", "src/d3d11/d3d11_context_imm.cpp", "src/d3d11/d3d11_context_impl.cpp"]:
                    check((tmp_repo / rel).read_bytes() == orig_map[rel], f"reverted {rel} matches dxmt HEAD byte-for-byte")

print(f"{'FAIL' if failures else 'PASS'}: {failures} failure(s)")
sys.exit(1 if failures else 0)
