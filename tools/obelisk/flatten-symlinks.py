#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Idea and logic: MrBouza (bouza), PR #1 on github.com/User-8753102/madeira-linux ("stage-guest: replace Wine symlinks
# with real files"), GPL-3.0-or-later. Wine Linux engine by @twentyrru. See THIRD-PARTY-NOTICES.md.
"""Replace every symlink under the staged guest folder with a real file or folder.

Re-signers (SideStore, KravaSigner) that unzip an IPA without link support write each symlink as a text file
holding its target, so the guest shell ran wine/bin/wine as a script and stopped with
"../lib/wine/x86_64-unix/wine: not found" (127): Wine never started. Called by bundle-core.sh after the guest
files are copied into the app. env.MADEIRA_OBELISK_KEEP_SYMLINKS = 1 skips it (build-time switch).
"""
import shutil
import sys
from pathlib import Path

WINE_LAUNCHER = '#!/bin/sh\nexec "${0%/*}/../lib/wine/x86_64-unix/wine" "$@"\n'
root = Path(sys.argv[1]).resolve()
count = 0
for path in sorted(root.rglob("*"), key=lambda p: len(p.parts), reverse=True):
    if not path.is_symlink():
        continue
    target = path.resolve()
    if not target.is_relative_to(root) or not target.exists():
        raise SystemExit(f"Guest symlink leaves the runtime or is broken: {path.relative_to(root)}")
    path.unlink()
    if path.relative_to(root) == Path("wine/bin/wine"):
        # Run the loader from its own folder, as the link did, so Wine finds its libraries.
        path.write_text(WINE_LAUNCHER)
        path.chmod(0o755)
    elif target.is_dir():
        shutil.copytree(target, path, symlinks=False)
    else:
        shutil.copy2(target, path)
    count += 1
print(f"flatten-symlinks: {count} link(s) replaced under {root}")
