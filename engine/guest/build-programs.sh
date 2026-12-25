#!/bin/bash
# Madeira's own Windows programs as the web engine needs them: x86-64, in
# out/guest/programs (stage-root.py puts them into every prefix's system32).
#   dockhost.exe                  Madeira Dock's host (build/madeira-dock)
#   EpicGamesLauncher.exe         the parent process Epic's games expect (build/epic-parent)
#   madeira-galaxy-service.exe    the client that GOG's games expect (build/gog-galaxy-service)
set -euo pipefail
cd -P "$(dirname "$0")"
. ./env.sh
P=$G/programs
mkdir -p "$P"
DOCK_OUT="$P" "$ROOT/build/madeira-dock/build.sh"
DEST="$P" bash "$ROOT/build/epic-parent/build.sh"
"$MINGW/x86_64-w64-mingw32-clang" -Os -municode -static -s -Wl,--no-insert-timestamp "$ROOT/build/gog-galaxy-service/main.c" -ladvapi32 \
  -o "$P/madeira-galaxy-service.exe"
ls "$P"
