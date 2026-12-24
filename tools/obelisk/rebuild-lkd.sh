#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
# Reconstruct only native LKD from the pinned 16 Nov snapshot and companion patches.
# Usage: rebuild-lkd.sh VOILE_REPOSITORY OBELISK_IOS_REPOSITORY OUTPUT_DIRECTORY
set -euo pipefail
base=9a210e623bc38a67904b36a040304d0ae9ff72f2
voile="$(cd "${1:?voile repository}" && pwd)"
obelisk="$(cd "${2:?obelisk-ios repository}" && pwd)"
mkdir -p "${3:?output directory}"
output="$(cd "$3" && pwd)"
patches="$obelisk/voile-patches"
inputs=("$patches/sources-2026-11-16/voile-mac.patch" "$patches/lkd-ram-budget.patch"
        "$patches/lkd-fs-cache.patch" "$patches/lkd-window-budget-menu.c")
key="$(shasum -a 256 "${inputs[@]}" | shasum -a 256 | cut -d' ' -f1)"
source="$output/source"
if [[ ! -e "$source" ]]; then
    git -C "$voile" worktree add --detach "$source" "$base"
    git -C "$source" apply --exclude='fexdarwin/*' "${inputs[0]}"
    git -C "$source" apply "${inputs[1]}"
    git -C "$source" apply "${inputs[2]}"
    cp "${inputs[3]}" "$source/lkd/src/mm/window.c"
    printf '%s\n' "$key" > "$output/source.stamp"
else
    [[ -f "$output/source.stamp" && "$(cat "$output/source.stamp")" == "$key" ]] || {
        echo 'Source inputs changed or reconstruction incomplete; choose a fresh output directory.' >&2; exit 1;
    }
fi
cmake -S "$source/lkd" -B "$output/build-ios" -G Ninja \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_SYSROOT=iphoneos \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.4 \
    -DCMAKE_BUILD_TYPE=Release -DLKD_MONO_PROCESS=ON \
    "-DCMAKE_C_FLAGS=-I\"$obelisk/ios/ObeliskHello/compat\""
cmake --build "$output/build-ios" --target lkd
archive="$output/build-ios/lib/liblkd.a"
xcrun nm -gU "$archive" > "$output/symbols.txt"
rg -q '_lkd_set_ram_budget_mb' "$output/symbols.txt"
shasum -a 256 "$archive"
