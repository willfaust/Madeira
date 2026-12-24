#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# icu-data: puts Wine's ICU data file (wine/nls/icudtl.dat, 31 MB, Unicode licence, about 12 MB in the IPA) into
# app/Madeira/nls/, the folder that WINEDATADIR\nls points at. wine/libs/icucommon/putil.cpp looks for it there.
# Without it icu.dll loads but every ICU call that needs data fails, and 32-bit .NET 6 and newer ends the program with
# exit code 3 ("Could not load ICU data"). The copy is not committed; run this before the app is built.
#   tools/stage-icu-data.sh [folder]
set -eu
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/wine/nls/icudtl.dat"
DEST="${1:-$ROOT/app/Madeira/nls}/icudtl.dat"
[ -s "$SRC" ] || { echo "ERROR: icu-data: $SRC is missing; check out the wine submodule" >&2; exit 1; }
if [ -f "$DEST" ] && cmp -s "$SRC" "$DEST"; then echo "icu-data: already in place"; exit 0; fi
mkdir -p "$(dirname "$DEST")"
cp "$SRC" "$DEST"
chmod 644 "$DEST"
echo "icu-data: staged"
