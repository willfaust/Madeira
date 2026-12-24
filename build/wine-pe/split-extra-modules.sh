#!/bin/bash
# extra-modules (restart batch 5): move the extra ARM64EC DLLs and programs (187 PC steps 50 and 51) out of
# app/Madeira/arm64ec-windows into app/Madeira/arm64ec-windows/extra-modules/arm64ec-windows, so the app can
# hide them with one line (env.MADEIRA_EXTRA_MODULES = 0; WineProcessBridge.m madeira_link_extra_modules).
#
# Run AFTER the step 50/51 scripts have installed their files and BEFORE the app build. Safe to run again:
# a file already moved is skipped. Never moves a name in arm64ec-base-184.txt (the 184 set). A name listed in
# extra-modules.txt but present in BOTH places stops the script (two copies would disagree).
#   --check   only report what would move; change nothing.
set -eu
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FARM="$R/app/Madeira/arm64ec-windows"
DEST="$FARM/extra-modules/arm64ec-windows"
LIST="$R/build/wine-pe/extra-modules.txt"
BASE="$R/build/wine-pe/arm64ec-base-184.txt"
CHECK=0; [ "${1:-}" = "--check" ] && CHECK=1

[ -d "$FARM" ] || { echo "split-extra-modules: no $FARM" >&2; exit 1; }
moved=0; already=0; absent=0; refused=0
[ "$CHECK" = 1 ] || mkdir -p "$DEST"
while IFS= read -r name; do
    case "$name" in ''|'#'*) continue ;; esac
    if grep -qxF "$name" "$BASE"; then
        echo "split-extra-modules: REFUSED $name (part of the 184 set)" >&2; refused=$((refused+1)); continue
    fi
    if [ -e "$FARM/$name" ] && [ -e "$DEST/$name" ]; then
        echo "split-extra-modules: $name is in both $FARM and $DEST: remove one, then run again" >&2; exit 1
    fi
    if [ -e "$FARM/$name" ]; then
        [ "$CHECK" = 1 ] || mv "$FARM/$name" "$DEST/$name"
        moved=$((moved+1))
    elif [ -e "$DEST/$name" ]; then already=$((already+1))
    else absent=$((absent+1)); fi
done < "$LIST"
# Anything else in the farm that is not in the 184 set is reported (a later fix's file, or an extra this list misses).
others=$(comm -23 <(ls "$FARM" | grep -vx 'extra-modules' | sort) <(grep -v '^#' "$BASE" | sort) || true)
verb=moved; [ "$CHECK" = 1 ] && verb="would move"
echo "split-extra-modules: $verb $moved, already split $already, not in this build $absent, refused $refused"
if [ -n "$others" ]; then
    echo "split-extra-modules: files in arm64ec-windows that are neither the 184 set nor listed extras (left in place):"
    echo "$others" | sed 's/^/    /'
fi
