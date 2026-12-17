#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify build/wine-patches hygiene and apply/revert round-trip on pinned wine HEAD.

Checks (idempotently, without modifying the wine/ working tree):
1. build/wine-patches/apply.sh has SPDX/Copyright/Converter Exception headers
   and valid shell syntax, and build/wine-patches/README.md documents every
   tracked Wine patch and this test.
2. Reads every file touched by build/wine-patches/*.patch from pinned wine HEAD
   into a temporary git directory, applies all patches in filename order, then
   reverts them in reverse order and confirms byte-for-byte restoration.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches_dir = root / "build/wine-patches"
apply_sh = patches_dir / "apply.sh"
readme_md = patches_dir / "README.md"
patch_0001 = patches_dir / "0001-ntdll-futex-zero-waiter-fastpath.patch"
wine_dir = root / "wine"

failures = 0


def check(condition, label):
    global failures
    print(("PASS: " if condition else "FAIL: ") + label)
    if not condition:
        failures += 1


def wine_git_show(rel):
    if (wine_dir / ".git").exists():
        return subprocess.run(
            ["git", "-C", str(wine_dir), "show", f"HEAD:{rel}"],
            capture_output=True,
        )
    common = subprocess.check_output(
        ["git", "-C", str(root), "rev-parse", "--git-common-dir"], text=True
    ).strip()
    wine_pin = subprocess.check_output(
        ["git", "-C", str(root), "rev-parse", "HEAD:wine"], text=True
    ).strip()
    mod_git = Path(common) / "modules/wine"
    return subprocess.run(
        ["git", "-C", str(mod_git), "show", f"{wine_pin}:{rel}"],
        capture_output=True,
    )


patches = sorted(patches_dir.glob("*.patch"))
check(len(patches) >= 1 and patch_0001 in patches, "0001-ntdll-futex-zero-waiter-fastpath.patch exists")
check(apply_sh.is_file(), "build/wine-patches/apply.sh exists")
check(readme_md.is_file(), "build/wine-patches/README.md exists")

if apply_sh.is_file():
    apply_text = apply_sh.read_text(encoding="utf-8")
    check("SPDX-License-Identifier: GPL-3.0-or-later" in apply_text, "apply.sh carries SPDX header")
    check("Copyright 2026" in apply_text, "apply.sh carries Copyright 2026 header")
    check("Madeira Converter Exception: see LICENSE-EXCEPTION.md" in apply_text, "apply.sh carries Converter Exception")
    check("build/wine-patches/README.md" in apply_text, "apply.sh references build/wine-patches/README.md")
    sh_syntax = subprocess.run(["bash", "-n", str(apply_sh)], capture_output=True, text=True)
    check(sh_syntax.returncode == 0, "apply.sh passes bash -n syntax check")

if readme_md.is_file():
    readme_text = readme_md.read_text(encoding="utf-8")
    for p in patches:
        check(p.name in readme_text, f"README.md documents {p.name}")
    check("tests/host/check-wine-patches.py" in readme_text, "README.md references tests/host/check-wine-patches.py")

all_touched = sorted({
    line.split(" b/")[-1]
    for p in patches
    for line in p.read_text(encoding="utf-8").splitlines()
    if line.startswith("diff --git ")
})
orig_map = {}
for rel in all_touched:
    res = wine_git_show(rel)
    check(res.returncode == 0 and len(res.stdout) > 1000, f"read HEAD:{rel} from wine")
    if res.returncode == 0:
        orig_map[rel] = res.stdout

if all_touched and len(orig_map) == len(all_touched):
    with tempfile.TemporaryDirectory(prefix="madeira-wine-patches-") as tmp:
        tmp_repo = Path(tmp)
        subprocess.run(["git", "init", "-q", str(tmp_repo)], check=True)
        for rel, data in orig_map.items():
            dst = tmp_repo / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(data)

        all_applied = True
        for p in patches:
            r = subprocess.run(["git", "-C", str(tmp_repo), "apply", str(p)], capture_output=True, text=True)
            ok = r.returncode == 0
            check(ok, f"git apply {p.name} succeeds cleanly on pinned wine HEAD")
            if not ok:
                all_applied = False
                if r.stderr:
                    print(r.stderr.strip())

        if all_applied:
            all_reverted = True
            for p in reversed(patches):
                r = subprocess.run(["git", "-C", str(tmp_repo), "apply", "--reverse", str(p)], capture_output=True, text=True)
                ok = r.returncode == 0
                check(ok, f"git apply --reverse {p.name} succeeds cleanly")
                if not ok:
                    all_reverted = False
                    if r.stderr:
                        print(r.stderr.strip())
            if all_reverted:
                for rel, data in orig_map.items():
                    check((tmp_repo / rel).read_bytes() == data, f"reverted {rel} matches wine HEAD byte-for-byte")

print(f"{'FAIL' if failures else 'PASS'}: {failures} failure(s)")
sys.exit(1 if failures else 0)
