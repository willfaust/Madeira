#!/bin/bash
# The app's half of the graphics, as static libraries of arm64 code: DXMT's
# unix side (Metal), its DXBC/DXSO shader compiler (airconv, with LLVM), the
# conversion of Direct3D 12's DXIL shaders (madeira-d3d12, with Apple's Metal
# Shader Converter), and what serves the guest's calls to them (Wine runs as
# WebAssembly in a web view: dxmt/src/winemetal/wasm).
#   engine/host/graphics/build.sh      -> engine/out/ios/libdxmt_combined.a
#                                         (with LLVM's libraries, which the
#                                         app links)
#   engine/host/graphics/build.sh mac  -> engine/out/graphics/mac, the same for
#                                         a Mac: for engine/tools/gpuhost, which
#                                         tests the guest's graphics without a
#                                         device
# Files that didn't change are not compiled again. MADEIRA_ONLY=<name> compiles
# one object only, whatever changed.
# Direct3D 11 itself, as arm64 code: build-d3d11.sh.
set -eu

BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$BUILD_DIR/../../.." && pwd)"
PLATFORM=${1:-ios}
DXMT_ROOT="$REPO_ROOT/engine/deps/dxmt" # (engine/setup.sh)
DXMT_SRC="$DXMT_ROOT/src"
D3D12="$REPO_ROOT/madeira-d3d12"
LLVM_SRC="$REPO_ROOT/toolchains/llvm-project/llvm"

case $PLATFORM in
ios)
    # (only what Apple documents: the App Store's rule)
    SDK=iphoneos TARGET="-miphoneos-version-min=18.0 -DDXMT_NO_PRIVATE_API" OUT="$REPO_ROOT/engine/out/graphics/ios"
    LLVM_BUILD="$REPO_ROOT/toolchains/llvm-ios-build"
    ;;
mac)
    # (the names that only iOS builds of winemetal_unix.c give its tables, and
    # a converter library named by MADEIRA_MSC_DYLIB)
    SDK=macosx TARGET="-mmacosx-version-min=26.0 -D__wine_unix_call_funcs=dxmt_winemetal_unix_call_funcs -D__wine_unix_call_wow64_funcs=dxmt_winemetal_unix_call_wow64_funcs -DMADEIRA_IR_HOST_TEST"
    OUT="$REPO_ROOT/engine/out/graphics/mac"
    LLVM_BUILD="$REPO_ROOT/toolchains/llvm-host-build"
    ;;
*) echo "usage: $0 [ios|mac]" >&2; exit 2 ;;
esac
SYSROOT=$(xcrun --sdk $SDK --show-sdk-path)
OBJ_DIR="$OUT/obj"
HEADERS="$OUT/shader-headers"
mkdir -p "$OBJ_DIR" "$HEADERS"

COMMON="-arch arm64 -isysroot $SYSROOT $TARGET -fblocks -O2 -DWINEMETAL_API="
INCLUDES="-I$DXMT_ROOT/include -I$DXMT_ROOT/libs -I$DXMT_SRC/winemetal -I$DXMT_SRC/airconv"
DIRECTX="-I$DXMT_ROOT/include/native/directx -I$DXMT_ROOT/include/native/windows"
AIRCONV="$INCLUDES $DIRECTX -I$HEADERS -I$LLVM_BUILD/include -I$LLVM_SRC/include
 -D_FILE_OFFSET_BITS=64 -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS"
JOBS=${JOBS:-$(sysctl -n hw.ncpu)}
CC=$(xcrun --sdk $SDK -f clang)

# compile <name> <source> <flags>: queued, run by compile_all
QUEUE=()
compile() { QUEUE+=("$1" "$2" "$3"); }
FAILED="" COMPILED=0
compile_all() {
    local i n=0 name src flags newest
    # (any header newer than an object compiles it again)
    newest=$(find "$DXMT_SRC/winemetal" "$DXMT_SRC/airconv" "$DXMT_ROOT/libs" "$D3D12/src" "$HEADERS" "$REPO_ROOT/build/madeira_cfg.h" \
        \( -name '*.h' -o -name '*.hpp' -o -name '*.inc' \) -print0 | xargs -0 ls -t | head -1)
    for ((i = 0; i < ${#QUEUE[@]}; i += 3)); do
        name=${QUEUE[i]} src=${QUEUE[i + 1]} flags=${QUEUE[i + 2]}
        if [ -n "${MADEIRA_ONLY:-}" ]; then
            [ "$name" = "$MADEIRA_ONLY" ] || continue
        elif [ -s "$OBJ_DIR/$name.o" ] && [ "$OBJ_DIR/$name.o" -nt "$src" ] && [ "$OBJ_DIR/$name.o" -nt "$newest" ] && [ "$OBJ_DIR/$name.o" -nt "$0" ]; then
            continue
        fi
        COMPILED=$((COMPILED + 1))
        # shellcheck disable=SC2086
        { "$CC" $COMMON $flags -c "$src" -o "$OBJ_DIR/$name.o" 2> "$OBJ_DIR/$name.err" || rm -f "${OBJ_DIR:?}/${name:?}.o"; } &
        n=$((n + 1))
        [ $((n % JOBS)) != 0 ] || wait
    done
    wait
    for ((i = 0; i < ${#QUEUE[@]}; i += 3)); do
        [ -s "$OBJ_DIR/${QUEUE[i]}.o" ] || FAILED="$FAILED ${QUEUE[i]}"
    done
}

echo "=== airconv shader headers"
# The shading-language version is pinned: without -std, Xcode's metal compiler
# emits the newest version its SDK knows, and a device with an older OS refuses
# the library ("This library is using language version 4.1 which is not
# supported on this OS"). The AIR target is pinned with it, as in DXMT's meson
# build. (The Mac's compiler: Xcode may have no Metal toolchain for iOS, and
# AIR is the same.)
DXMT_METAL_STD="${DXMT_METAL_STD:-metal3.1}"
for name in air_msad air_samplepos air_tessellation; do
    src="$DXMT_SRC/airconv/shaders/$name.metal" dst="$HEADERS/$name.h"
    if [ ! -s "$dst" ] || [ "$src" -nt "$dst" ]; then
        xcrun -sdk macosx metal -std="$DXMT_METAL_STD" --target=air64-apple-macos14.0 -o "$HEADERS/$name.air" -c "$src"
        xxd -n "$name" -i "$HEADERS/$name.air" "$dst"
    fi
done

OBJC="-x objective-c $INCLUDES"
CXX="-x c++ -std=c++20 -fno-exceptions -fno-rtti $AIRCONV"

# DXMT's unix side, and the guest's calls to it: requests (wmt_app.c),
# objects and folders the guest names (wmt_names.m, wmt_files.m), stand-ins for what the native engine's
# Wine gives it (wmt_host.c: all weak, for the app to override)
W="$DXMT_SRC/winemetal"
SIZES=$(python3 "$W/wasm/gen_guest.py" --sizes)
[ "$SIZES" = "$(cat "$W/wasm/wmt_sizes.h" 2>/dev/null)" ] || echo "$SIZES" > "$W/wasm/wmt_sizes.h"
compile winemetal_unix "$W/unix/winemetal_unix.c" "$OBJC"
compile cache "$W/unix/cache.c" "$OBJC"
compile wmt_app "$W/wasm/wmt_app.c" "-std=gnu11 -Wall $INCLUDES -I$D3D12/src"
compile wmt_names "$W/wasm/wmt_names.m" "-fobjc-arc -Wall"
compile wmt_files "$W/wasm/wmt_files.m" "-fobjc-arc -Wall"
compile wmt_host "$W/wasm/wmt_host.c" "-std=gnu11 -Wall"

# Direct3D 12's shaders. The conversion service, reached through winemetal's
# call 127, and what it needs: the input-layout resolver (plain C++: DXBCParser's
# signature reader has a Windows shim whose BOOL clashes with Objective-C's),
# the rewrite of AMD's 64-bit atomics on airconv's LLVM, the packed shader cache.
# msc_canary is the converter's self-test; it also has the one copy of the
# converter header's bodies (IR_PRIVATE_IMPLEMENTATION).
if ! source "$REPO_ROOT/build/madeira-d3d12/deps.sh"; then
    # Without madeira_ir_unix every D3D12 shader fails to convert (DXIL and DXBC
    # alike), so an app built past this point cannot run a D3D12 game. deps.sh
    # printed why.
    echo "=== madeira-d3d12 conversion service NOT BUILT" >&2
    exit 1
fi
# The shader caches' converter identity (madeira_ir_unix.mm, MAD_SC_BUILD):
# a hash of everything that shapes a conversion -- the service and the IR
# ABI, this script (its compiler flags), DXMT's AIR compiler and DXBC
# parser, LLVM's configuration, the converter's headers and iOS library.
# A build that changes none of them keeps the device's shader cache instead
# of converting every shader again.
converter_id_inputs() {
    local f x
    for f in "$D3D12/src/unix" "$D3D12/src/madeira_ir_abi.h" \
             "$BUILD_DIR/build.sh" "$DXMT_SRC/airconv" "$DXMT_ROOT/libs" \
             "$LLVM_BUILD/include/llvm/Config/llvm-config.h" "$MSC_INCLUDE" "$MSC_LIB_IOS"; do
        [ -e "$f" ] || { echo "absent ${f#"$REPO_ROOT"/}"; continue; }
        find "$f" -type f | LC_ALL=C sort | while read -r x; do
            echo "$(shasum -a 256 < "$x" | cut -c1-64) ${x#"$REPO_ROOT"/}"
        done
    done
}
CONVERTER_ID=$(converter_id_inputs | shasum -a 256 | cut -c1-16)
echo "=== shader cache converter identity $CONVERTER_ID"
# (a changed identity compiles the service again)
[ "$(cat "$OBJ_DIR/converter-id" 2>/dev/null)" = "$CONVERTER_ID" ] || rm -f "${OBJ_DIR:?}/madeira_ir_unix.o"
echo "$CONVERTER_ID" > "$OBJ_DIR/converter-id"
OBJCXX="-x objective-c++ -std=c++20 -fobjc-arc -I$MSC_INCLUDE"
compile msc_canary "$D3D12/tests/native/msc_canary.mm" "$OBJCXX -DIR_PRIVATE_IMPLEMENTATION"
compile madeira_ir_unix "$D3D12/src/unix/madeira_ir_unix.mm" "$OBJCXX -DMADEIRA_MSC_FRAMEWORK -I$D3D12/src $INCLUDES $DIRECTX -DMADEIRA_IR_CONVERTER_ID=\"$CONVERTER_ID\""
compile madeira_sm5_ia "$D3D12/src/unix/madeira_sm5_ia.cpp" "$CXX -I$D3D12/src"
compile madeira_ags "$D3D12/src/unix/madeira_ags.cpp" "$CXX"
compile madeira_sc_pack "$D3D12/src/unix/madeira_sc_pack.c" "-std=c11 -Wall"

# airconv (C++20, LLVM's headers) and the DXBC parser (which throws)
for cpp in airconv_context air_type air_signature air_operations dxbc_converter dxbc_converter_gs dxbc_converter_ts \
           dxbc_converter_basicblock dxbc_converter_cfg dxbc_instructions dxbc_signature metallib_writer \
           dxso_compile ffp_compile nt/air_builder nt/dxbc_converter_base transforms/lower_16bit_texread; do
    compile "$(basename $cpp)" "$DXMT_SRC/airconv/$cpp.cpp" "$CXX"
done
for cpp in BlobContainer DXBCUtils ShaderBinary; do
    compile "dxbc_$cpp" "$DXMT_ROOT/libs/DXBCParser/$cpp.cpp" "-x c++ -std=c++20 -fno-rtti $INCLUDES $DIRECTX"
done

echo "=== compiling"
compile_all
echo "$((${#QUEUE[@]} / 3)) files, $COMPILED compiled"
if [ -n "$FAILED" ]; then
    echo "Failed:$FAILED"
    for f in $FAILED; do grep -m 3 'error' "$OBJ_DIR/$f.err" 2>/dev/null || true; done
    echo "See the .err files in $OBJ_DIR/"
    exit 1
fi

# Only what this script compiles goes in (objects of an earlier version of it may be there still)
OBJECTS=()
for ((i = 0; i < ${#QUEUE[@]}; i += 3)); do OBJECTS+=("$OBJ_DIR/${QUEUE[i]}.o"); done
OUT_LIB="$OUT/libdxmt_unix.a"
xcrun -sdk $SDK libtool -static -no_warning_for_no_symbols -o "$OUT_LIB" "${OBJECTS[@]}"
echo "Built: $OUT_LIB ($(wc -c < "$OUT_LIB" | tr -d ' ') bytes)"
[ $PLATFORM = ios ] || exit 0

# The app links libdxmt_combined.a (this library merged with the LLVM archives
# airconv needs), not libdxmt_unix.a.
COMBINED="$REPO_ROOT/engine/out/ios/libdxmt_combined.a"
mkdir -p "$(dirname "$COMBINED")"
LLVM_ARCHIVES=("$LLVM_BUILD"/lib/libLLVM*.a)
[ -f "${LLVM_ARCHIVES[0]}" ] || { echo "ERROR: build the iOS LLVM libraries first (tools/build/build-llvm-ios.sh)" >&2; exit 1; }
xcrun -sdk $SDK libtool -static -no_warning_for_no_symbols -o "$COMBINED" "$OUT_LIB" "${LLVM_ARCHIVES[@]}"
echo "Built: $COMBINED ($(wc -c < "$COMBINED" | tr -d ' ') bytes)"
