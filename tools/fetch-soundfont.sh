#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Puts the General MIDI sound bank (TimGM6mb.sf2, 5.7 MB, GPL-2.0-only) into app/Madeira/soundfont/, the folder the app
# carries it in, next to its licence and notice. The file is not committed. It is used only when its SHA-256 is right.
#   tools/fetch-soundfont.sh [folder]
# Fails when it cannot be had: without it the app builds, but MIDI music is silent.
set -eu
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${1:-$ROOT/app/Madeira/soundfont}/TimGM6mb.sf2"
SHA256=c5378b62028c920cb11e4803327983fee2f2cdff5dc89c708e39da417e51c854
URL=https://raw.githubusercontent.com/musescore/musescore-old/90c33ef9d87b3f5ff92efd3b07d89eb455fb1fef/mscore/share/sound/TimGM6mb.sf2

good() { [ -f "$1" ] && [ "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1")" = "$SHA256" ]; }
if good "$DEST"; then echo "soundfont: already in place"; exit 0; fi
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
curl -fsSL --retry 3 --max-time 120 -o "$TMP" "$URL"
good "$TMP" || { echo "ERROR: soundfont: wrong SHA-256 from $URL" >&2; exit 1; }
mkdir -p "$(dirname "$DEST")"
cp "$TMP" "$DEST"
chmod 644 "$DEST"
echo "soundfont: fetched, SHA-256 checked"
