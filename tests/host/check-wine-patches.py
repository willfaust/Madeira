#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify build/wine-patches hygiene and 0001-winegstreamer-software-video-output.patch.

Checks (idempotently, without modifying the wine/ working tree):
1. build/wine-patches/apply.sh has SPDX/Copyright/Converter Exception headers
   and valid shell syntax, and build/wine-patches/README.md documents every
   tracked Wine patch, the MADEIRA_MF_D3D_VIDEO=1 kill switch, and this test.
2. 0001-winegstreamer-software-video-output.patch touches only
   dlls/winegstreamer/video_decoder.c.
3. Reads wine HEAD:dlls/winegstreamer/video_decoder.c into a temporary git
   directory, applies all build/wine-patches/*.patch in order, verifies the
   patched invariants (MADEIRA_MF_D3D_VIDEO kill switch, (16, 32) software
   sample allocator pool, MF_SA_D3D*_AWARE gating, D3D manager refusal,
   in-place caller-supplied samples->pSample handling, and preserving
   MFT_OUTPUT_STREAM_PROVIDES_SAMPLES in h264_decoder_create), then reverts
   in reverse order and confirms byte-for-byte restoration.
4. docs/MEDIA.md documents MADEIRA_MF_D3D_VIDEO.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches_dir = root / "build/wine-patches"
apply_sh = patches_dir / "apply.sh"
readme_md = patches_dir / "README.md"
patch_0001 = patches_dir / "0001-winegstreamer-software-video-output.patch"
media_doc = root / "docs/MEDIA.md"
wine_dir = root / "wine"

failures = 0


def check(condition, label):
    global failures
    print(("PASS: " if condition else "FAIL: ") + label)
    if not condition:
        failures += 1


patches = sorted(patches_dir.glob("*.patch"))
check(len(patches) >= 1 and patch_0001 in patches, "0001-winegstreamer-software-video-output.patch exists")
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
    check("MADEIRA_MF_D3D_VIDEO=1" in readme_text, "README.md documents MADEIRA_MF_D3D_VIDEO=1 kill switch")
    check("tests/host/check-wine-patches.py" in readme_text, "README.md references tests/host/check-wine-patches.py")

if media_doc.is_file():
    media_text = media_doc.read_text(encoding="utf-8")
    check("MADEIRA_MF_D3D_VIDEO" in media_text, "docs/MEDIA.md documents MADEIRA_MF_D3D_VIDEO")

if patch_0001.is_file():
    patch_text = patch_0001.read_text(encoding="utf-8")
    touched = sorted(
        line.split(" b/")[-1]
        for line in patch_text.splitlines()
        if line.startswith("diff --git ")
    )
    check(
        touched == ["dlls/winegstreamer/video_decoder.c"],
        f"0001 patch touches only dlls/winegstreamer/video_decoder.c (got {touched})",
    )

# Apply and revert against pinned wine HEAD in an isolated temporary directory
# so this test is idempotent regardless of wine/ working tree state.
orig_res = subprocess.run(
    ["git", "-C", str(wine_dir), "show", "HEAD:dlls/winegstreamer/video_decoder.c"],
    capture_output=True,
)
check(orig_res.returncode == 0 and len(orig_res.stdout) > 1000, "read HEAD:dlls/winegstreamer/video_decoder.c from wine")

if orig_res.returncode == 0:
    orig_bytes = orig_res.stdout
    with tempfile.TemporaryDirectory(prefix="madeira-wine-patches-") as tmp:
        tmp_repo = Path(tmp)
        subprocess.run(["git", "init", "-q", str(tmp_repo)], check=True)
        target = tmp_repo / "dlls/winegstreamer/video_decoder.c"
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(orig_bytes)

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
            patched = target.read_text(encoding="utf-8")
            check("BOOL software_output;" in patched, "struct video_decoder defines software_output")
            check('GetEnvironmentVariableA("MADEIRA_MF_D3D_VIDEO"' in patched, "MADEIRA_MF_D3D_VIDEO kill switch present")
            check(
                "DWORD initial_samples = decoder->software_output ? 16 : 10;" in patched
                and "DWORD max_samples = decoder->software_output ? 32 : 10;" in patched
                and "initial_samples, max_samples, decoder->attributes, decoder->output_type" in patched,
                "init_allocator enlarges software_output sample pool to (16, 32)",
            )
            check(
                "if (decoder->software_output && param)" in patched
                and "if (param || decoder->software_output)" in patched,
                "MFT_MESSAGE_SET_D3D_MANAGER refuses D3D manager and preserves PROVIDES_SAMPLES in software mode",
            )
            check(
                "IMFAttributes_SetUINT32(decoder->attributes, &MF_SA_D3D_AWARE, !decoder->software_output)" in patched
                and "IMFAttributes_SetUINT32(decoder->attributes, &MF_SA_D3D11_AWARE, !decoder->software_output)" in patched,
                "MF_SA_D3D_AWARE and MF_SA_D3D11_AWARE track !decoder->software_output",
            )
            check(
                "allocate_output = (decoder->output_info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES)" in patched
                and "&& (!decoder->software_output || !samples->pSample);" in patched
                and patched.count("if (allocate_output)") == 2,
                "ProcessOutput honors caller-supplied samples->pSample in software mode without leaking/overwriting",
            )
            check(
                "decoder->output_info.dwFlags |= MFT_OUTPUT_STREAM_WHOLE_SAMPLES | MFT_OUTPUT_STREAM_SINGLE_SAMPLE_PER_BUFFER" in patched,
                "h264_decoder_create preserves MFT_OUTPUT_STREAM_PROVIDES_SAMPLES via |=",
            )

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
                check(target.read_bytes() == orig_bytes, "reverted video_decoder.c matches wine HEAD byte-for-byte")

print(f"{'FAIL' if failures else 'PASS'}: {failures} failure(s)")
sys.exit(1 if failures else 0)
