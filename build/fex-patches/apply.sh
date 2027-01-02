#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
#
# Applies Madeira's own FEX changes (build/fex-patches/*.patch, in order) to the
# FEX checkout before build/fex-arm64ec/build.sh and build/fex-wow64/build.sh
# build it. The FEX submodule and its repository are not changed: the patches
# only touch the working tree, and a patch already applied is skipped, so both
# build scripts can call this. `apply.sh --revert` takes them out again.
# `apply.sh --check` changes nothing: it lists, for every patch, whether it is
# applied, and exits 1 when any is not (build/fex-patches/check-fex-patches-applied.sh uses it).
# These patches are Madeira's, not FEX-Emu's: see build/fex-patches/README.md.
#
# Loud by design (R-F5): "already applied" is only ever printed for a patch whose
# reverse really applies (git apply --reverse --check), and a patch that neither
# reverse-checks nor applies stops the script with exit 1 and git's own reason.
# After a normal run every patch is checked once more, from the top down.
set -eu
set -o pipefail
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
F="$R/FEX"
shopt -s nullglob
patches=("$R"/build/fex-patches/*.patch)
# Nothing to do without patches (and bash 3.2 under set -u rejects "${patches[@]}" when empty).
[ ${#patches[@]} -gt 0 ] || exit 0
mode=apply
case "${1:-}" in
    "") ;;
    --revert) mode=revert ;;
    --check) mode=check ;;
    *) echo "usage: apply.sh [--revert | --check]" >&2; exit 2 ;;
esac
# The .madeira-patches pin includes 0001 through 0124, except changes to rpmalloc
# (a submodule of FEX). Apply any rpmalloc hunks here, then apply/check/revert
# only the patches on top of the pin. An unmarked checkout still needs the full stack.
if [ -f "$F/.madeira-patches" ]; then
    if [ "$mode" = apply ]; then
        for p in "${patches[@]}"; do
            grep -q '^+++ b/External/rpmalloc/' "$p" || continue
            part=(-p3 --include='rpmalloc/*' "$p")
            if git -C "$F/External/rpmalloc" apply --reverse --check "${part[@]}" 2>/dev/null; then
                echo "fex-patches: rpmalloc part of $(basename "$p") already applied"
            else
                git -C "$F/External/rpmalloc" apply "${part[@]}"
                echo "fex-patches: applied the rpmalloc part of $(basename "$p")"
            fi
        done
    fi
    filtered=()
    for p in "${patches[@]}"; do
        if [[ ${p##*/} < 0125- ]]; then continue; fi
        filtered+=("$p")
    done
    if [ ${#filtered[@]} -eq 0 ]; then
        echo "fex-patches: in the pinned commit"
        exit 0
    fi
    patches=("${filtered[@]}")
fi
fexhash() { git -C "$F" rev-parse --short HEAD 2>/dev/null || echo unknown; }
fail() { echo "fex-patches: $1 (FEX $(fexhash))" >&2; exit 1; }
if [ "$mode" = revert ]; then
    for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
        p="${patches[$i]}"
        if git -C "$F" apply --reverse --check "$p" 2>/dev/null; then
            git -C "$F" apply --reverse "$p"
            echo "fex-patches: reverted $(basename "$p")"
        else
            echo "fex-patches: $(basename "$p") is not applied, nothing to revert"
        fi
    done
    exit 0
fi
# A later patch can change lines an earlier one touched (0005 is written against the tree with 0001-0004
# applied), so a single earlier patch cannot be tested on its own once a later one is in. ml-er2: each
# patch is still tested, not assumed from its number: the files the patches touch are copied to a scratch
# directory, and from the highest patch down, a patch whose reverse applies there is applied (and is then
# reversed in the scratch copy, so the one below it is tested against the tree as it was written for). A
# patch that is not applied must then apply on the real tree, or the build stops.
scratch=""
trap '[ -z "$scratch" ] || rm -rf "$scratch"' EXIT
make_scratch() {   # a copy of the files the patches touch, as they are in the FEX tree now
    [ -z "$scratch" ] || rm -rf "$scratch"
    scratch="$(mktemp -d)"
    git -C "$scratch" init -q
    local p f
    for p in "${patches[@]}"; do
        git -C "$scratch" apply --numstat "$p" | cut -f3- || fail "$(basename "$p") is not a readable patch"
    done | sort -u > "$scratch/.files"
    while IFS= read -r f; do
        if [ -f "$F/$f" ]; then mkdir -p "$scratch/$(dirname "$f")"; cp "$F/$f" "$scratch/$f"; fi
    done < "$scratch/.files"
}
make_scratch
applied=()
for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
    applied[$i]=0
    if git -C "$scratch" apply --reverse --check "${patches[$i]}" 2>/dev/null; then
        git -C "$scratch" apply --reverse "${patches[$i]}"
        applied[$i]=1
    fi
done
if [ "$mode" = check ]; then
    bad=0
    for ((i = 0; i < ${#patches[@]}; i++)); do
        p="${patches[$i]}"
        if [ "${applied[$i]}" = 1 ]; then echo "fex-patches: $(basename "$p") already applied"
        else echo "fex-patches: $(basename "$p") NOT APPLIED"; bad=$((bad + 1)); fi
    done
    [ $bad = 0 ] || { echo "fex-patches: $bad of ${#patches[@]} patches are not applied (FEX $(fexhash))" >&2; exit 1; }
    exit 0
fi
for ((i = 0; i < ${#patches[@]}; i++)); do
    p="${patches[$i]}"
    if [ "${applied[$i]}" = 1 ]; then
        echo "fex-patches: $(basename "$p") already applied"
    elif why=$(git -C "$F" apply --check "$p" 2>&1); then
        git -C "$F" apply "$p"
        echo "fex-patches: applied $(basename "$p")"
    else
        echo "$why" | head -5 | sed 's/^/    /' >&2
        fail "$(basename "$p") is not applied and does not apply"
    fi
done
# Verify the result: every patch must reverse-apply, from the top down, on a fresh copy of the tree as it is now.
make_scratch
for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
    git -C "$scratch" apply --reverse --check "${patches[$i]}" 2>/dev/null || fail "after applying, $(basename "${patches[$i]}") does not reverse-apply: the tree is not the sum of the patches"
    git -C "$scratch" apply --reverse "${patches[$i]}"
done
echo "fex-patches: all ${#patches[@]} patches verified"
