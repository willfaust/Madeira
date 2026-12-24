#!/bin/bash
# GPL-3.0-or-later WITH the Madeira Converter Exception, version 1.
# metalvulkan-ios: build MetalSharp's MoltenVK (BOR1NG's MetalVulkan 14.0,
# https://github.com/metalsharp/MetalVulkan, AGPL-3.0; MoltenVK Apache-2.0)
# for iOS arm64 and stage it as app/Madeira/gl/libvulkan_metalvulkan.dylib,
# beside stock MoltenVK (gl/libMoltenVK.dylib) and KosmicKrisp. A game uses it
# only with `vulkan = metalvulkan` (and/or `gl-vulkan = metalvulkan` for Zink)
# in its own config.
#
#   build/metalvulkan-ios/build.sh mac   # a Mac with Xcode: MetalVulkan's own scripts/build-moltenvk-ios.sh
#   build/metalvulkan-ios/build.sh pc    # WSL + xtool's iOS SDK + clang: MoltenVK's CMake with cmake-ios.patch (UNPROVEN)
#
# Work folder: $MV_WORK (default ~/metalvulkan-ios-work). Needs git, cmake >= 3.21, ninja.
set -euo pipefail
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HERE="$R/build/metalvulkan-ios"
MODE="${1:?usage: build.sh mac|pc}"
W="${MV_WORK:-$HOME/metalvulkan-ios-work}"
TAG=v14.0
TAG_COMMIT=06d72111547a916240f86132bdade45bbf9bc548
OUT="$R/app/Madeira/gl"
LIC="$R/app/Madeira/licenses"
mkdir -p "$W" "$OUT" "$LIC"

if [ ! -d "$W/MetalVulkan/.git" ]; then
    git clone --filter=blob:none https://github.com/metalsharp/MetalVulkan.git "$W/MetalVulkan"
fi
git -C "$W/MetalVulkan" checkout -q "$TAG"
[ "$(git -C "$W/MetalVulkan" rev-parse HEAD)" = "$TAG_COMMIT" ] || { echo "tag $TAG moved" >&2; exit 1; }
MV="$W/MetalVulkan"
# sources/MoltenVK = upstream MoltenVK 5189f8de + patches/moltenvk/metalsharp-vkmt.diff (their script)
bash "$MV/scripts/fetch-sources.sh" moltenvk
SRC="$MV/sources/MoltenVK"

case "$MODE" in
mac)
    bash "$MV/scripts/build-moltenvk-ios.sh" --externals
    bash "$MV/scripts/build-moltenvk-ios.sh"
    BIN="$MV/artifacts/mvk-ios/dynamic/MoltenVK.xcframework/ios-arm64/MoltenVK.framework/MoltenVK"
    ;;
pc)
    SDK="${IOS_SDK:?set IOS_SDK to the iPhoneOS SDK folder of xtool}"
    CC_="${IOS_CC:-clang}"; CXX_="${IOS_CXX:-clang++}"
    # SPIRV-Cross as their fetch-sources.sh makes it: dttdrv's revision + patches/spirv-cross/metalsharp.diff
    SC="$W/SPIRV-Cross"
    if [ ! -d "$SC/.git" ]; then
        git clone --filter=blob:none https://github.com/dttdrv/SPIRV-Cross.git "$SC"
        git -C "$SC" checkout -q "$(tr -d '[:space:]' < "$SRC/ExternalRevisions/SPIRV-Cross_repo_revision")"
        git -C "$SC" apply "$MV/patches/spirv-cross/metalsharp.diff"
    fi
    git -C "$SRC" apply --check "$HERE/cmake-ios.patch" 2>/dev/null && git -C "$SRC" apply "$HERE/cmake-ios.patch"
    B="$W/build-ios"
    cmake -G Ninja -S "$SRC" -B "$B" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SDK" -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 -DCMAKE_C_COMPILER="$CC_" -DCMAKE_CXX_COMPILER="$CXX_" \
        -DCMAKE_OBJC_COMPILER="$CC_" -DCMAKE_OBJCXX_COMPILER="$CXX_" \
        -DCMAKE_C_COMPILER_TARGET=arm64-apple-ios17.0 -DCMAKE_CXX_COMPILER_TARGET=arm64-apple-ios17.0 \
        -DCMAKE_OBJC_COMPILER_TARGET=arm64-apple-ios17.0 -DCMAKE_OBJCXX_COMPILER_TARGET=arm64-apple-ios17.0 \
        -DCMAKE_FIND_ROOT_PATH="$SDK" -DCMAKE_FRAMEWORK_PATH="$SDK/System/Library/Frameworks" \
        -DMVK_USE_METAL_PRIVATE_API=OFF "-DCPM_SPIRV-Cross_SOURCE=$SC" ${MV_CMAKE_FLAGS:-}
    nice -n 19 ninja -C "$B" -j "${MV_JOBS:-4}" MoltenVK
    BIN="$(find "$B" -name 'libMoltenVK.dylib' -type f | head -1)"
    ;;
*) echo "usage: build.sh mac|pc" >&2; exit 1 ;;
esac

[ -f "$BIN" ] || { echo "no MoltenVK binary at $BIN" >&2; exit 1; }
cp "$BIN" "$OUT/libvulkan_metalvulkan.dylib"
install_name_tool -id @rpath/libvulkan_metalvulkan.dylib "$OUT/libvulkan_metalvulkan.dylib" 2>/dev/null ||
    llvm-install-name-tool -id @rpath/libvulkan_metalvulkan.dylib "$OUT/libvulkan_metalvulkan.dylib"
echo "MetalVulkan $TAG ($TAG_COMMIT), MoltenVK $(git -C "$SRC" rev-parse --short HEAD)" > "$OUT/libvulkan_metalvulkan.version"
cp "$MV/LICENSE" "$LIC/MetalVulkan-AGPL-3.0.txt"
cp "$SRC/LICENSE" "$LIC/MetalVulkan-MoltenVK-Apache-2.0.txt"
ls -l "$OUT/libvulkan_metalvulkan.dylib"
