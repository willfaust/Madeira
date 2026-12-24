#!/bin/bash
# GPL-3.0-or-later WITH the Madeira Converter Exception, version 1.
# metalcl-ios: build BOR1NG's MetalCL 1.4.0 (https://github.com/metalsharp/MetalCL,
# LGPL-3.0-or-later; its PoCL-derived parts MIT) for iOS arm64 and stage:
#   app/Madeira/gl/libMetalCL.dylib, app/Madeira/gl/libMetalCLCompiler.dylib
#     (the two framework binaries; libMetalCL loads the compiler from beside itself)
#   app/Madeira/opencl/arm64ec-windows/{metalcl.dll,opencl.dll}   (build-pe.sh)
# A game uses it only with `opencl = metalcl` in its own config.
#
#   build/metalcl-ios/build.sh mac   # Mac + Xcode: MetalCL's own build-toolchain.sh, build-toolchain-ios.sh, build-ios.sh
#   build/metalcl-ios/build.sh pc    # WSL + xtool's iOS SDK + clang (UNPROVEN): LLVM 23 host + iOS libraries, then MetalCL
#
# Work folder $MCL_WORK (default ~/metalcl-ios-work), ~30 GB. Hours on the PC. Jobs $MCL_JOBS (default 4), nice 19.
set -euo pipefail
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HERE="$R/build/metalcl-ios"
MODE="${1:?usage: build.sh mac|pc}"
W="${MCL_WORK:-$HOME/metalcl-ios-work}"
TAG=v1.4.0
TAG_COMMIT=cc8252b4ffc1f1c3ba0fef6c919e38c9b364097b
OUT="$R/app/Madeira/gl"
LIC="$R/app/Madeira/licenses"
J="${MCL_JOBS:-4}"
mkdir -p "$W" "$OUT" "$LIC"
[ -d "$W/MetalCL/.git" ] || git clone --filter=blob:none https://github.com/metalsharp/MetalCL.git "$W/MetalCL"
git -C "$W/MetalCL" checkout -q "$TAG"
[ "$(git -C "$W/MetalCL" rev-parse HEAD)" = "$TAG_COMMIT" ] || { echo "tag $TAG moved" >&2; exit 1; }
M="$W/MetalCL"
. "$M/scripts/versions.sh"   # LLVM_TAG, TRANSLATOR_COMMIT, SPIRV_HEADERS_COMMIT
T="$W/toolchain-work"

case "$MODE" in
mac)
    bash "$M/scripts/build-toolchain.sh" "$T"
    bash "$M/scripts/build-toolchain-ios.sh" "$T"
    case $(uname -m) in arm64) host=arm64 ;; *) host=x86_64 ;; esac
    bash "$M/scripts/build-ios.sh" "$T/build/llvm-ios-arm64" "$T/install/llvm-$host" "$W/build-ios"
    ;;
pc)
    SDK="${IOS_SDK:?set IOS_SDK to the iPhoneOS SDK folder of xtool}"
    mkdir -p "$T/src"
    fetch() { test -d "$T/src/$1/.git" && return 0; git init -q "$T/src/$1"
              git -C "$T/src/$1" fetch -q --depth 1 "https://github.com/$2" "$3"; git -C "$T/src/$1" checkout -q FETCH_HEAD; }
    fetch llvm llvm/llvm-project "refs/tags/$LLVM_TAG"
    fetch spvtr KhronosGroup/SPIRV-LLVM-Translator "$TRANSLATOR_COMMIT"
    fetch spvh KhronosGroup/SPIRV-Headers "$SPIRV_HEADERS_COMMIT"
    LLVM_OPTS=(-DCMAKE_BUILD_TYPE=Release -DLLVM_TARGETS_TO_BUILD= -DLLVM_ENABLE_PROJECTS=clang -DLLVM_ENABLE_PIC=ON
        -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_LIBPFM=OFF
        -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_DOCS=OFF
        -DLLVM_ENABLE_BINDINGS=OFF -DCLANG_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_DOCS=OFF -DCLANG_ENABLE_STATIC_ANALYZER=OFF
        -DCLANG_ENABLE_OBJC_REWRITER=OFF -DCLANG_PLUGIN_SUPPORT=OFF -DLLVM_PARALLEL_LINK_JOBS=1)
    # 1. Host (Linux) LLVM 23 + Clang + SPIRV-LLVM-Translator: table generators and the kernel library's tools.
    HB="$T/build/llvm-host" H="$T/install/llvm-host"
    if [ ! -x "$H/bin/clang" ]; then
        cmake -G Ninja -S "$T/src/llvm/llvm" -B "$HB" -DCMAKE_INSTALL_PREFIX="$H" "${LLVM_OPTS[@]}"
        nice -n 19 ninja -C "$HB" -j "$J" install
        cp "$HB/bin/clang-tblgen" "$H/bin/"
        cmake -G Ninja -S "$T/src/spvtr" -B "$T/build/spvtr-host" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$H" \
            -DLLVM_DIR="$H/lib/cmake/llvm" -DLLVM_EXTERNAL_SPIRV_HEADERS_SOURCE_DIR="$T/src/spvh" \
            -DLLVM_SPIRV_INCLUDE_TESTS=OFF -DLLVM_SPIRV_BUILD_EXTERNAL=ON
        nice -n 19 ninja -C "$T/build/spvtr-host" -j "$J" install
    fi
    IOS=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SDK" -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0
        -DCMAKE_C_COMPILER="${IOS_CC:-clang}" -DCMAKE_CXX_COMPILER="${IOS_CXX:-clang++}" -DCMAKE_OBJCXX_COMPILER="${IOS_CXX:-clang++}"
        -DCMAKE_ASM_COMPILER="${IOS_CC:-clang}"
        -DCMAKE_C_COMPILER_TARGET=arm64-apple-ios17.0 -DCMAKE_CXX_COMPILER_TARGET=arm64-apple-ios17.0
        -DCMAKE_OBJCXX_COMPILER_TARGET=arm64-apple-ios17.0 -DCMAKE_ASM_COMPILER_TARGET=arm64-apple-ios17.0
        -DCMAKE_FIND_ROOT_PATH="$SDK" -DCMAKE_FRAMEWORK_PATH="$SDK/System/Library/Frameworks")
    # 2. iOS LLVM libraries: the same cmake lines as MetalCL's scripts/build-toolchain-ios.sh, with the host
    #    tools from step 1 (that script expects a Mac host build under build/llvm-<arch>).
    IB="$T/build/llvm-ios-arm64"
    if [ ! -f "$IB/lib/libLLVMSPIRVLib.a" ]; then
        cmake -G Ninja -S "$T/src/llvm/llvm" -B "$IB" "${LLVM_OPTS[@]}" "${IOS[@]}" \
            -DLLVM_HOST_TRIPLE=arm64-apple-ios17.0 -DLLVM_DEFAULT_TARGET_TRIPLE=arm64-apple-ios17.0 \
            -DLLVM_BUILD_TOOLS=OFF -DLLVM_BUILD_UTILS=OFF -DCLANG_BUILD_TOOLS=OFF \
            -DCMAKE_CXX_VISIBILITY_PRESET=hidden -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON \
            -DLLVM_NATIVE_TOOL_DIR="$HB/bin" -DLLVM_TABLEGEN="$HB/bin/llvm-tblgen" -DCLANG_TABLEGEN="$HB/bin/clang-tblgen"
        nice -n 19 ninja -C "$IB" -j "$J" clangCodeGen clangFrontend clangBasic clang-resource-headers LLVMPasses LLVMLinker \
            LLVMBitReader LLVMBitWriter LLVMIRReader LLVMCore LLVMSupport LLVMipo LLVMInstCombine LLVMScalarOpts \
            LLVMTransformUtils LLVMAnalysis LLVMDemangle
        cmake -G Ninja -S "$T/src/spvtr" -B "$T/build/spvtr-ios-arm64" -DCMAKE_BUILD_TYPE=Release "${IOS[@]}" \
            -DLLVM_DIR="$IB/lib/cmake/llvm" -DLLVM_EXTERNAL_SPIRV_HEADERS_SOURCE_DIR="$T/src/spvh" \
            -DLLVM_SPIRV_INCLUDE_TESTS=OFF -DLLVM_SPIRV_BUILD_EXTERNAL=ON -DCMAKE_MACOSX_BUNDLE=OFF \
            -DCMAKE_CXX_VISIBILITY_PRESET=hidden -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
        nice -n 19 ninja -C "$T/build/spvtr-ios-arm64" -j "$J" LLVMSPIRVLib
        cp "$T/build/spvtr-ios-arm64/lib/SPIRV/libLLVMSPIRVLib.a" "$IB/lib/"
        mkdir -p "$IB/include/LLVMSPIRVLib"
        for h in LLVMSPIRVLib.h LLVMSPIRVOpts.h LLVMSPIRVExtensions.inc; do cp "$T/src/spvtr/include/$h" "$IB/include/LLVMSPIRVLib/"; done
    fi
    # 3. MetalCL itself (MetalCL's scripts/build-ios.sh, with the same flags).
    cmake -G Ninja -S "$M" -B "$W/build-ios" -DCMAKE_BUILD_TYPE=Release "${IOS[@]}" \
        -DMETALCL_LLVM="$IB" -DMETALCL_LLVM_TOOLS="$H"
    nice -n 19 cmake --build "$W/build-ios" -j "$J"
    ;;
*) echo "usage: build.sh mac|pc" >&2; exit 1 ;;
esac

L="$W/build-ios/lib"
for n in MetalCL MetalCLCompiler; do
    [ -f "$L/$n.framework/$n" ] || { echo "no $L/$n.framework/$n" >&2; exit 1; }
    cp "$L/$n.framework/$n" "$OUT/lib$n.dylib"
    install_name_tool -id "@rpath/lib$n.dylib" "$OUT/lib$n.dylib" 2>/dev/null ||
        llvm-install-name-tool -id "@rpath/lib$n.dylib" "$OUT/lib$n.dylib"
done
echo "MetalCL $TAG ($TAG_COMMIT)" > "$OUT/libMetalCL.version"
cp "$HERE/LICENSE-MetalCL-LGPL-3.0.txt" "$LIC/MetalCL-LGPL-3.0.txt"
cp "$HERE/GPL-3.0.txt" "$LIC/MetalCL-GPL-3.0.txt"
cp "$HERE/LICENSE-PoCL.txt" "$LIC/MetalCL-PoCL-MIT.txt"
cp "$M/vendor/libclc/LICENSE.TXT" "$LIC/MetalCL-libclc-LICENSE.txt"
cp "$M/vendor/llvm-downgrade/LICENSE.TXT" "$LIC/MetalCL-llvm-downgrade-LICENSE.txt"
cp "$M/vendor/opencl-headers/LICENSE" "$LIC/MetalCL-OpenCL-Headers-Apache-2.0.txt"
[ -f "$T/src/llvm/llvm/LICENSE.TXT" ] && cp "$T/src/llvm/llvm/LICENSE.TXT" "$LIC/MetalCL-LLVM-Apache-2.0-with-LLVM-exception.txt"
bash "$HERE/build-pe.sh" "$M"
ls -l "$OUT/libMetalCL.dylib" "$OUT/libMetalCLCompiler.dylib"
