#!/bin/bash
# The web engine's own Wine, FEX and DXMT, in engine/deps: each a commit that
# anyone can fetch, with the changes in engine/patches on top, a commit a patch.
# (The submodules of these names are the JIT engine's.)
#   engine/setup.sh [wine] [FEX] [dxmt]     fetch and patch (default: all; what's there and current stays)
#   engine/setup.sh save wine|FEX|dxmt      your commits in engine/deps/<name>, back into engine/patches
# WINE_URL, FEX_URL, DXMT_URL: fetch from there instead (a local clone, say).
set -euo pipefail
cd -P "$(dirname "$0")"
DEPS=$PWD/deps PATCHES=$PWD/patches

pin() { # name -> URL and BASE
  case $1 in
  wine) URL=${WINE_URL:-https://gitlab.winehq.org/wine/wine.git} BASE=cc893ef9cb17b994bfd1f1a1f7355be55e615623 ;; # (Wine 11.4)
  FEX) URL=${FEX_URL:-https://github.com/willfaust/FEX.git} BASE=0f8edf8f6383ae8085e0ffac511c789cdae97514 ;;
  dxmt) URL=${DXMT_URL:-https://github.com/willfaust/dxmt.git} BASE=3d62913b75fb8b21ad6494f9d9f9853b19d9a014 ;;
  *) echo "usage: $0 [wine] [FEX] [dxmt] | save wine|FEX|dxmt" >&2; exit 2 ;;
  esac
}
stamp() { (echo "$BASE"; cat "$PATCHES/$1"/*.patch) | shasum | cut -c1-40; }

if [ "${1:-}" = save ]; then
  pin "${2:-}"
  D=$DEPS/$2 P=$PATCHES/$2 n=0
  [ -z "$(git -C "$D" status --porcelain --ignore-submodules | grep -v '^??')" ] || { echo "$D has changes that aren't committed" >&2; exit 1; }
  OLD=$PWD/out/old-patches/$2-$(date +%Y%m%d-%H%M%S) # (the patches so far: kept there)
  mkdir -p "$OLD"
  for f in "$P"/*.patch; do [ ! -e "$f" ] || mv "$f" "$OLD/"; done
  for c in $(git -C "$D" rev-list --reverse "$BASE"..HEAD); do
    n=$((n + 1))
    f=$P/$(printf %04d $n)-$(git -C "$D" log -1 --format=%f "$c" | cut -c1-60).patch
    { git -C "$D" log -1 --format=%B "$c" | grep -v '^Claude-Session:' | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}'; echo ---; git -C "$D" diff --binary --full-index "$c^" "$c"; } > "$f"
  done
  stamp "$2" > "$D/.git/madeira-patches"
  echo "$2: $n patches"
  exit
fi

[ $# -gt 0 ] || set -- wine FEX dxmt
for name; do
  pin "$name"
  D=$DEPS/$name
  if [ -f "$D/.git/madeira-patches" ] && [ "$(cat "$D/.git/madeira-patches")" = "$(stamp "$name")" ]; then echo "$name: ready"; continue; fi
  if [ -d "$D/.git" ]; then # (the patches changed since: only over what they made)
    [ -z "$(git -C "$D" status --porcelain --ignore-submodules | grep -v '^??')" ] && [ "$(git -C "$D" rev-parse HEAD)" = "$(cat "$D/.git/madeira-head" 2>/dev/null)" ] ||
      { echo "$D has work of yours: engine/setup.sh save $name, or move it away" >&2; exit 1; }
  else
    mkdir -p "$D"
    git -C "$D" init -q
  fi
  echo "$name: fetching $BASE"
  git -C "$D" cat-file -e "$BASE^{commit}" 2>/dev/null || git -C "$D" fetch -q --depth 1 "$URL" "$BASE"
  git -C "$D" checkout -q -f --detach "$BASE"
  for p in "$PATCHES/$name"/*.patch; do
    git -C "$D" apply --index --whitespace=nowarn "$p"
    sed '/^---$/,$d' "$p" | GIT_AUTHOR_NAME=Madeira GIT_AUTHOR_EMAIL=madeira@localhost GIT_COMMITTER_NAME=Madeira GIT_COMMITTER_EMAIL=madeira@localhost git -C "$D" commit -q --no-verify --no-gpg-sign -F -
  done
  git -C "$D" rev-parse HEAD > "$D/.git/madeira-head"
  case $name in # (what a build needs of its submodules)
  FEX) git -C "$D" submodule update -q --init --depth 1 External/{drm-headers,fmt,jemalloc_glibc,range-v3,rpmalloc,tracy,unordered_dense,vixl,xxhash,zydis} Source/Common/cpp-optparse ;;
  dxmt) git -C "$D" submodule update -q --init --depth 1 include/native/directx ;;
  esac
  stamp "$name" > "$D/.git/madeira-patches"
  echo "$name: ready, $(ls "$PATCHES/$name"/*.patch | wc -l | tr -d ' ') patches"
done
