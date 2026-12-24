#!/bin/bash
# Build Wine's Vulkan ICD and loader (winevulkan.dll, vulkan-1.dll) for aarch64-windows
# into app/Madeira/vulkan/aarch64-windows/ (aarch64-vulkan, build 185).
#
# A native ARM64 program (PE machine 0xaa64, for example the ARM64 Java for Project
# Zomboid) runs in an aarch64 session and cannot load the ARM64EC pair in
# vulkan/arm64ec-windows/. madeira_setup_vulkan (WineProcessBridge.m) links this pair into
# system32 for an aarch64 session that asks for Vulkan. The unix side is the same
# one the app already links (build/win32u-unix/vulkan_ios.c).
#
# Own build tree wine/build-aarch64 (not build-arm64ec: adding aarch64 to that tree
# would turn its builds into ARM64X). Host tools come from wine/build-arm64ec when it
# has them (run build-modules.sh or build-ntdll.sh once first), else this tree builds them.
# Laptop build (Linux, llvm-mingw 20260421, Dec 1 2026): winevulkan.dll 786,432 bytes,
# vulkan-1.dll 524,288 bytes, both PE machine 0xaa64, after --strip-debug.
set -eu
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TC="${LLVM_MINGW:-$R/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin}"
export PATH="$TC:$PATH"
if command -v brew >/dev/null 2>&1; then
    BISON_BIN="$(brew --prefix bison 2>/dev/null)/bin"
    [ -x "$BISON_BIN/bison" ] && export PATH="$BISON_BIN:$PATH"
fi
B="$R/wine/build-aarch64"
DEST="${DEST:-$R/app/Madeira/vulkan/aarch64-windows}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 8)}"
TOOLS=()
[ -x "$R/wine/build-arm64ec/tools/winebuild/winebuild" ] && [ -x "$R/wine/build-arm64ec/tools/wrc/wrc" ] \
    && TOOLS=(--with-wine-tools="$R/wine/build-arm64ec")
if [ ! -f "$B/Makefile" ]; then
    mkdir -p "$B" && (cd "$B" && ../configure --enable-archs=aarch64 --without-x --disable-tests \
        --without-freetype --without-gnutls ${TOOLS[@]+"${TOOLS[@]}"})
fi
make -C "$B" -j"$JOBS" dlls/winevulkan/aarch64-windows/winevulkan.dll dlls/vulkan-1/aarch64-windows/vulkan-1.dll
mkdir -p "$DEST"
for f in winevulkan/aarch64-windows/winevulkan.dll vulkan-1/aarch64-windows/vulkan-1.dll; do
    "$TC/aarch64-w64-mingw32-strip" --strip-debug -o "$DEST/$(basename "$f")" "$B/dlls/$f"
done
ls -l "$DEST"/winevulkan.dll "$DEST"/vulkan-1.dll
