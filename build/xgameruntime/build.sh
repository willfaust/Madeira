#!/usr/bin/env bash
# Cross-compile xgameruntime.dll (https://github.com/xodus-gaming/xgameruntime)
# with llvm-mingw for Wine and stage it into app/Madeira/arm64ec-windows/.
set -euo pipefail

BUILD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${ROOT:-$(cd "$BUILD_DIR/../.." && pwd)}"
SRC_DIR="$BUILD_DIR/src"
OBJ_DIR="$BUILD_DIR/obj"
OUT_DIR="$ROOT/app/Madeira/arm64ec-windows"

LLVM_MINGW="$(find "$ROOT/toolchains" -maxdepth 1 -type d -name 'llvm-mingw-*' 2>/dev/null | head -n 1 || true)"
if [[ -z "$LLVM_MINGW" ]]; then
    echo "llvm-mingw not found under $ROOT/toolchains; run tools/build/setup-llvm-mingw.sh first" >&2
    exit 1
fi

if [[ ! -f "$SRC_DIR/CMakeLists.txt" ]]; then
    rm -rf "$SRC_DIR"
    git clone --depth 1 https://github.com/xodus-gaming/xgameruntime.git "$SRC_DIR"
fi

mkdir -p "$OBJ_DIR" "$OUT_DIR"

cmake -S "$SRC_DIR" -B "$OBJ_DIR" -G Ninja \
    -DCMAKE_SYSTEM_NAME=Windows \
    -DCMAKE_SYSTEM_PROCESSOR=x86_64 \
    -DCMAKE_C_COMPILER="$LLVM_MINGW/bin/x86_64-w64-mingw32-clang" \
    -DCMAKE_CXX_COMPILER="$LLVM_MINGW/bin/x86_64-w64-mingw32-clang++" \
    -DCMAKE_RC_COMPILER="$LLVM_MINGW/bin/x86_64-w64-mingw32-windres" \
    -DWIDL="$LLVM_MINGW/bin/x86_64-w64-mingw32-widl" \
    -DCMAKE_C_STANDARD=23 \
    -DCMAKE_C_FLAGS="-std=gnu23" \
    -DENABLE_TESTS=OFF \
    -DCMAKE_BUILD_TYPE=Release

cmake --build "$OBJ_DIR" --target xgameruntime

DLL_PATH="$(find "$OBJ_DIR" -name 'xgameruntime.dll' | head -n 1 || true)"
if [[ -z "$DLL_PATH" ]]; then
    echo "ERROR: xgameruntime.dll was not produced in $OBJ_DIR" >&2
    exit 1
fi

cp "$DLL_PATH" "$OUT_DIR/xgameruntime.dll"
echo "-> app/Madeira/arm64ec-windows/xgameruntime.dll"
