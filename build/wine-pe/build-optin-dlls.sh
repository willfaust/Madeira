#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# bcd-optin-dlls: build stock Wine DLLs that the farm does NOT ship, and install each one as
# app/Madeira/arm64ec-windows/<name>-optin.dll. The farm links that file under its own -optin name, so no
# game sees it unless its own config lists the name: env.MADEIRA_OPTIN_DLLS = name,name (WineProcessBridge.m
# madeira_link_optin_dlls links it as <name>.dll for that session only).
#
# Idea and DLL list from BCD by thebcd69 (https://github.com/thebcd69/bcd-games, commit c3e6e1b,
# tools/build-wine-extra-dlls.sh OPTIN_WANT). Copyright 2026 thebcd69 (BCD). BCD Material: additional terms
# under GPL-3.0 section 7 apply; see LICENSE-BCD.md. Written for Madeira's build-modules.sh by camhawk,
# 2026-12-09 (BCD's script is not used; only the stock DLLs, none of BCD's Wine patches).
#
# Each name: the c0000135 that BCD testers hit with it (BCD's notes):
#   evr            Fort Solis / DRAGON BALL Sparking! ZERO style imports (brings dxva2, which we ship)
#   mfplay         Unreal WmfMedia "Failed to load mfplay.dll" (The Plucky Squire, Disney Speedstorm, Bright Memory Infinite)
#   avicap32       Football Manager 2020 fm.exe imports AVICAP32.dll
#   xpsprint       Animal Well
#   ntdsapi        Sony PsPcSdk.dll (Ghost of Tsushima)
#   bluetoothapis  bthprops.cpl's import (Dolphin)
#   gamingtcui     api-ms-win-gaming-tcui-l1-1-0 (Forza Horizon 4/5); in 187/188, but NOT in the 199/200 farm (listing Dec 11)
#   (wmvdecod and mfasfsrcsnk are left out: BCD runs them with a patched mfasfsrcsnk + its FFmpeg winedmo, not ported)
# A name the farm already ships as <name>.dll is skipped (nothing to opt into). A name with no
# wine/dlls/<name> is skipped with a note. OPTIN_NAMES="a b" overrides the list. MADEIRA_OPTIN_BUILD=0 skips all.
# Off switch on the device: env.MADEIRA_OPTIN_DLLS = 0 (or no line): the -optin files then do nothing.
set -eu
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SHIP="$R/app/Madeira/arm64ec-windows"
[ "${MADEIRA_OPTIN_BUILD:-1}" != 0 ] || { echo "build-optin-dlls: MADEIRA_OPTIN_BUILD=0, skipped"; exit 0; }
NAMES="${OPTIN_NAMES:-evr mfplay avicap32 xpsprint ntdsapi bluetoothapis gamingtcui}"

shipped() { [ -n "$(find "$SHIP" -maxdepth 1 -iname "$1.dll" 2>/dev/null)" ]; }
todo=()
for n in $NAMES; do
    if shipped "$n"; then echo "build-optin-dlls: $n.dll already ships in the farm, skipped"; continue; fi
    [ -f "$R/wine/dlls/$n/Makefile.in" ] || { echo "build-optin-dlls: no wine/dlls/$n, skipped"; continue; }
    todo+=("$n")
done
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
if [ ${#todo[@]} -eq 0 ]; then echo "build-optin-dlls: no stock DLL to build"; else
# build-modules.sh installs into DEST and checks delay imports against DEST (UNDELAY), so DEST is a scratch
# folder holding links to every shipped file: the new DLLs land there and never under their plain names in SHIP.
for f in "$SHIP"/*; do ln -s "$f" "$T/$(basename "$f")"; done
DEST="$T" "$R/build/wine-pe/build-modules.sh" "${todo[@]}"

for n in "${todo[@]}"; do
    f="$(sed -n 's/^MODULE[[:space:]]*=[[:space:]]*//p' "$R/wine/dlls/$n/Makefile.in")"
    out="$T/$f"
    [ -f "$out" ] && [ ! -L "$out" ] || { echo "build-optin-dlls: $n: no $f built" >&2; exit 1; }
    cp "$out" "$SHIP/$n-optin.dll"
    ls -l "$SHIP/$n-optin.dll"
done
# Every import of each -optin DLL must resolve in the farm (or be another -optin DLL listed with it).
if command -v llvm-readobj >/dev/null 2>&1 || [ -x "$R/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin/llvm-readobj" ]; then
    RO="$(command -v llvm-readobj || echo "$R/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin/llvm-readobj")"
    for n in "${todo[@]}"; do
        for imp in $("$RO" --coff-imports "$SHIP/$n-optin.dll" 2>/dev/null | sed -n 's/^ *Name: *//p' | tr 'A-Z' 'a-z' | sort -u); do
            shipped "${imp%.dll}" || echo "build-optin-dlls: WARNING $n-optin.dll imports $imp, which the farm does not ship"
        done
    done
fi
fi

# ---- Patched copies of DLLs the farm DOES ship (BCD's combase-optin, dxdiagn-optin) ----
# The shipped DLL never changes: the Wine file is patched by BCD's script (build/wine-pe/bcd-patches/), the
# module is rebuilt in wine/build-arm64ec, the result ships as <name>-optin.dll, and the Wine file and the
# module's objects are restored. A patch whose anchors are missing in our Wine builds nothing (logged).
#   (setupapi: BCD's lock patch is NOT used: Wine 11.22 has no devinst_table any more, devices go through
#    CM_Locate_DevNodeW, so the race it fixed is gone; checked against wine-11.22 dlls/setupapi/devinst.c)
#   combase   implicit MTA for a thread that never started COM (UE5 FAsyncLoadingThread; Meccha Chameleon)
#   dxdiagn   Initialize without DirectShow's devenum.dll (Far Cry 4, Watch Dogs hardware detection)
# OPTIN_PATCHED="combase" overrides the list; OPTIN_PATCHED= (empty) skips them.
B="$R/wine/build-arm64ec"
TC="$R/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin"
STRIP="$TC/arm64ec-w64-mingw32-strip"
JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 8)}"
PATCHED="${OPTIN_PATCHED-combase dxdiagn}"
script_for() { case "$1" in
    combase)  echo "patch-wine-combase-implicit-mta.py dlls/combase/apartment.c" ;;
    dxdiagn)  echo "patch-wine-dxdiagn-directshow.py dlls/dxdiagn/provider.c" ;;
    *) echo "" ;; esac; }
pad_image() { python3 - "$1" <<'PY'
import struct, sys
p = sys.argv[1]; d = open(p, 'rb').read()
pe = struct.unpack_from('<I', d, 0x3c)[0]
target = struct.unpack_from('<I', d, pe + 24 + 56)[0] + 0x10000   # SizeOfImage + 64 KB, as every shipped DLL has
if len(d) < target:
    open(p, 'ab').write(b'\0' * (target - len(d)))
PY
}
if [ -n "$PATCHED" ]; then
    [ -f "$B/config.status" ] || { echo "build-optin-dlls: $B is not configured (run build-modules.sh first)" >&2; exit 1; }
    [ -x "$STRIP" ] || { echo "build-optin-dlls: no $STRIP" >&2; exit 1; }
fi
for n in $PATCHED; do
    set -- $(script_for "$n")
    [ $# -eq 2 ] || { echo "build-optin-dlls: $n: no patch script known, skipped"; continue; }
    script="$R/build/wine-pe/bcd-patches/$1"; src="$2"
    shipped "$n" || { echo "build-optin-dlls: $n.dll is not in the farm, so there is no stock DLL to patch; skipped"; continue; }
    git -C "$R/wine" diff --quiet -- "$src" || { echo "build-optin-dlls: wine/$src has local changes; $n-optin.dll skipped" >&2; continue; }
    out="$B/dlls/$n/arm64ec-windows/$n.dll"; tmp="$SHIP/$n-optin.dll.tmp"
    if python3 "$script" "$R/wine"; then
        rm -f "$out" "$B/dlls/$n/arm64ec-windows/"*.o
        if make -C "$B" -j"$JOBS" "dlls/$n/arm64ec-windows/$n.dll" > "$B.$n-optin.log" 2>&1 \
           && cp "$out" "$tmp" && "$STRIP" --strip-debug "$tmp" && pad_image "$tmp"; then
            case "$n" in dxdiagn) vargs=("$tmp") ;; *) vargs=("$tmp" "$(find "$SHIP" -maxdepth 1 -iname "$n.dll" | head -1)") ;; esac
            if python3 "$script" --verify "${vargs[@]}"; then
                mv "$tmp" "$SHIP/$n-optin.dll"; ls -l "$SHIP/$n-optin.dll"
            else
                rm -f "$tmp"; echo "build-optin-dlls: WARNING $n-optin.dll failed BCD's check; not shipped"
            fi
        else
            rm -f "$tmp"; echo "build-optin-dlls: WARNING $n-optin.dll did not build (log $B.$n-optin.log)"
            grep -m 10 "error" "$B.$n-optin.log" || true
        fi
    else
        echo "build-optin-dlls: WARNING BCD's $n patch did not apply to our Wine; $n-optin.dll not built"
    fi
    git -C "$R/wine" checkout -- "$src"
    rm -f "$out" "$B/dlls/$n/arm64ec-windows/"*.o
    # The shipped <name>.dll is NOT rebuilt here; build-modules.sh / the normal Wine build makes it from the restored file.
done

# ---- msvcp-exit-thunks: second copies of the C++ runtime DLLs the farm DOES ship ----
# In the shipped msvcp DLLs the import stubs for memcpy, memmove and memset have no x64 exit thunk, so a game that brings its own
# x64 vcruntime140.dll closes at its first such call. The second copies are the same source built with MADEIRA_MSVCP_EXIT_THUNKS
# (wine/dlls/msvcp90/exception.c, shared by all seven). A game gets one only when its config lists it, for example
# env.MADEIRA_OPTIN_DLLS = msvcp140. OPTIN_THUNKS="msvcp140" overrides the list; OPTIN_THUNKS= (empty) skips them.
THUNKS="${OPTIN_THUNKS-msvcp60 msvcp80 msvcp90 msvcp100 msvcp110 msvcp120 msvcp140}"
if [ -n "$THUNKS" ]; then
    [ -f "$B/config.status" ] || { echo "build-optin-dlls: $B is not configured (run build-modules.sh first)" >&2; exit 1; }
    [ -x "$STRIP" ] || { echo "build-optin-dlls: no $STRIP" >&2; exit 1; }
    src="$R/wine/dlls/msvcp90/exception.c"
    grep -q MADEIRA_MSVCP_EXIT_THUNKS "$src" || { echo "build-optin-dlls: $src has no MADEIRA_MSVCP_EXIT_THUNKS block" >&2; exit 1; }
    keep="$(mktemp -d)"; cp -p "$src" "$keep/exception.c"
    # The first copies must be made again from the restored file, never from these objects.
    thunk_clean() { for n in $THUNKS; do rm -f "$B/dlls/$n/arm64ec-windows/$n.dll" "$B/dlls/$n/arm64ec-windows/exception.o"; done; }
    thunk_restore() { cp -p "$keep/exception.c" "$src"; rm -rf "$keep"; thunk_clean; }
    trap 'thunk_restore; rm -rf "$T"' EXIT
    { echo '#define MADEIRA_MSVCP_EXIT_THUNKS 1'; echo '#line 1'; cat "$keep/exception.c"; } > "$src"
    thunk_clean
    targets=(); for n in $THUNKS; do targets+=("dlls/$n/arm64ec-windows/$n.dll"); done
    PATH="$TC:$PATH" make -C "$B" -j"$JOBS" "${targets[@]}" > "$B.msvcp-optin.log" 2>&1 \
        || { echo "build-optin-dlls: the msvcp copies did not build (log $B.msvcp-optin.log)" >&2; grep -m 10 "error" "$B.msvcp-optin.log" >&2; exit 1; }
    for n in $THUNKS; do
        tmp="$SHIP/$n-optin.dll.tmp"
        cp "$B/dlls/$n/arm64ec-windows/$n.dll" "$tmp"
        "$STRIP" --strip-debug "$tmp"; pad_image "$tmp"
        mv "$tmp" "$SHIP/$n-optin.dll"; ls -l "$SHIP/$n-optin.dll"
    done
    thunk_restore; trap 'rm -rf "$T"' EXIT
    python3 "$R/tests/host/check-msvcp-exit-thunks.py" "$SHIP"
fi
