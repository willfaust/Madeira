#!/bin/bash
# Build DXMT winemetal unix side + airconv + dxbc_parser as iOS-aarch64
# static library, for linking into Madeira.app.
#
# Produces: libdxmt_unix.a
set -eu

BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$BUILD_DIR/../.." && pwd)"
DXMT_SRC="$REPO_ROOT/dxmt/src"
DXMT_ROOT="$REPO_ROOT/dxmt"
# This repository's DXMT changes (build/dxmt-patches/README.md) go in first.
bash "$REPO_ROOT/build/dxmt-patches/apply.sh"
LLVM_SRC="$REPO_ROOT/toolchains/llvm-project/llvm"
LLVM_BUILD="$REPO_ROOT/toolchains/llvm-ios-build"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
OBJ_DIR="$BUILD_DIR/obj"
OUT_LIB="$BUILD_DIR/libdxmt_unix.a"

mkdir -p "$OBJ_DIR"
# ml-er1: the archives take every obj/*.o, so a full build starts from an empty
# obj/ (no object of a removed source, or of the D3D12 service when it is not
# built, is archived again). MADEIRA_ONLY=<name> recompiles one object on top
# of the previous build's objects, so it keeps them.
if [ -z "${MADEIRA_ONLY:-}" ]; then
    rm -f "$OBJ_DIR"/*.o "$OBJ_DIR"/*.err
fi

COMMON_FLAGS="-arch arm64 -isysroot $SDK -miphoneos-version-min=18.0 -fblocks -O2"
INCLUDES="-I$DXMT_ROOT/include -I$DXMT_ROOT/libs -I$DXMT_SRC/winemetal -I$DXMT_SRC/airconv"
INCLUDES_DIRECTX="-I$DXMT_ROOT/include/native/directx -I$DXMT_ROOT/include/native/windows"
INCLUDES_SHADERS="-I$BUILD_DIR/shader-headers"
LLVM_INCLUDES="-I$LLVM_BUILD/include -I$LLVM_SRC/include"
AIRCONV_DEFS="-D_FILE_OFFSET_BITS=64 -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS"
CXX_FLAGS="-std=c++20 -fno-exceptions -fno-rtti"

# MADEIRA (WOW64_DESIGN.md section 8, `dxmt_madeira_native`): the D3D9
# frontend and its DXMT substrate, compiled as NATIVE iOS-arm64 code into this
# same archive.  Nothing about that code needs to be x86 (section 8 premise),
# and natively the winemetal PE->unix boundary disappears: nativemetal's
# wineunixlib.h turns WINE_UNIX_CALL into a table-indirect call, which on this
# target is a plain function call into the objects built above instead of a
# JIT exit (section 8.2(a)).
#
# -I ordering matters: src/nativemetal must come BEFORE src/winemetal so that
# `#include <wineunixlib.h>` picks up the 13-line native one rather than the
# ntdll-private PE one.  The table it names is renamed on iOS
# (winemetal_unix.c:5084), so point it at the real symbol on the command line
# rather than editing either file.
MADEIRA_DEFS="-DDXMT_NATIVE=1 -DDXMT_MADEIRA=1 -DDXMT_IOS=1 -DDXMT_PAGE_SIZE=4096 -DNOMINMAX"
MADEIRA_INCLUDES="-I$DXMT_SRC/nativemetal -I$DXMT_ROOT/include -I$DXMT_ROOT/libs \
 -I$DXMT_SRC/winemetal -I$DXMT_SRC/airconv -I$DXMT_SRC/util -I$DXMT_SRC/dxmt \
 -I$DXMT_SRC/d3d9 -I$DXMT_SRC/d3d9/unix -I$DXMT_SRC/d3d9shim"
# The frontend throws (MTLD3DError) and the imported code uses dynamic_cast,
# so it needs the two flags the rest of this archive is built without.
MADEIRA_CXX_FLAGS="-std=c++20 -fexceptions -frtti"
# The same suppressions dxmt/meson.build:48-62 applies to every DXMT
# target; -Wno-extern-c-compat is the one that matters here (the imported
# d3d11.h declares `struct CD3D11_DEFAULT {}`, which is size 0 in C and 1 in
# C++).
MADEIRA_WARNINGS="-Wno-unused-parameter -Wno-missing-field-initializers \
 -Wno-missing-braces -Wno-extern-c-compat -Wno-unused-const-variable \
 -Wno-unused-private-field -Wno-microsoft-exception-spec"

SUCCEEDED=0
FAILED=0
FAILED_FILES=""

compile_objc() {
    local src=$1 name=$2
    # MADEIRA_ONLY=<name>: recompile one object only.
    if [ -n "${MADEIRA_ONLY:-}" ] && [ "$name" != "$MADEIRA_ONLY" ]; then return 0; fi
    printf "  %-40s " "$name"
    if xcrun -sdk iphoneos clang $COMMON_FLAGS -x objective-c $INCLUDES \
        -c "$src" -o "$OBJ_DIR/$name.o" 2>"$OBJ_DIR/$name.err"; then
        echo "OK"; SUCCEEDED=$((SUCCEEDED+1))
    else
        echo "FAILED"; FAILED=$((FAILED+1)); FAILED_FILES="$FAILED_FILES $name"
    fi
}

compile_c() {
    local src=$1 name=$2 extra="${3:-}"
    # MADEIRA_ONLY=<name>: recompile one object only.
    if [ -n "${MADEIRA_ONLY:-}" ] && [ "$name" != "$MADEIRA_ONLY" ]; then return 0; fi
    printf "  %-40s " "$name"
    if xcrun -sdk iphoneos clang $COMMON_FLAGS -std=c11 -Wall $extra \
        -c "$src" -o "$OBJ_DIR/$name.o" 2>"$OBJ_DIR/$name.err"; then
        echo "OK"; SUCCEEDED=$((SUCCEEDED+1))
    else
        echo "FAILED"; FAILED=$((FAILED+1)); FAILED_FILES="$FAILED_FILES $name"
    fi
}

compile_cxx() {
    local src=$1 name=$2 extra="${3:-}"
    # MADEIRA_ONLY=<name>: recompile one object only.
    if [ -n "${MADEIRA_ONLY:-}" ] && [ "$name" != "$MADEIRA_ONLY" ]; then return 0; fi
    printf "  %-40s " "$name"
    if xcrun -sdk iphoneos clang++ $COMMON_FLAGS $CXX_FLAGS $INCLUDES $INCLUDES_DIRECTX $INCLUDES_SHADERS $LLVM_INCLUDES $AIRCONV_DEFS $extra \
        -c "$src" -o "$OBJ_DIR/$name.o" 2>"$OBJ_DIR/$name.err"; then
        echo "OK"; SUCCEEDED=$((SUCCEEDED+1))
    else
        echo "FAILED"; FAILED=$((FAILED+1)); FAILED_FILES="$FAILED_FILES $name"
    fi
}

# MADEIRA: the native D3D9 frontend and its substrate (section 8.10 step 1).
compile_madeira_cxx() {
    local src=$1 name=$2 extra="${3:-}"
    if [ -n "${MADEIRA_ONLY:-}" ] && [ "$name" != "$MADEIRA_ONLY" ]; then return 0; fi
    printf "  %-40s " "$name"
    if xcrun -sdk iphoneos clang++ $COMMON_FLAGS $MADEIRA_CXX_FLAGS $MADEIRA_WARNINGS \
        $MADEIRA_INCLUDES $INCLUDES_DIRECTX $INCLUDES_SHADERS $MADEIRA_DEFS $extra \
        -c "$src" -o "$OBJ_DIR/$name.o" 2>"$OBJ_DIR/$name.err"; then
        echo "OK"; SUCCEEDED=$((SUCCEEDED+1))
    else
        echo "FAILED"; FAILED=$((FAILED+1)); FAILED_FILES="$FAILED_FILES $name"
    fi
}

compile_madeira_c() {
    local src=$1 name=$2 extra="${3:-}"
    if [ -n "${MADEIRA_ONLY:-}" ] && [ "$name" != "$MADEIRA_ONLY" ]; then return 0; fi
    printf "  %-40s " "$name"
    if xcrun -sdk iphoneos clang $COMMON_FLAGS -std=c11 $MADEIRA_WARNINGS \
        $MADEIRA_INCLUDES $INCLUDES_DIRECTX $INCLUDES_SHADERS $MADEIRA_DEFS $extra \
        -c "$src" -o "$OBJ_DIR/$name.o" 2>"$OBJ_DIR/$name.err"; then
        echo "OK"; SUCCEEDED=$((SUCCEEDED+1))
    else
        echo "FAILED"; FAILED=$((FAILED+1)); FAILED_FILES="$FAILED_FILES $name"
    fi
}

# ---- madeira-d3d12 M1 canary (optional) -------------------------------------
# Compiled into this library so the app can run the shader-converter gate
# in-process. Guarded: the converter package is a locally supplied dependency
# and the DXMT build must not start failing when it is absent.
compile_objcxx_arc() {
    local src=$1 name=$2 extra="${3:-}"
    # MADEIRA_ONLY=<name>: recompile one object only.
    if [ -n "${MADEIRA_ONLY:-}" ] && [ "$name" != "$MADEIRA_ONLY" ]; then return 0; fi
    printf "  %-40s " "$name"
    if xcrun -sdk iphoneos clang++ $COMMON_FLAGS -std=c++20 -fobjc-arc -x objective-c++ $extra \
        -c "$src" -o "$OBJ_DIR/$name.o" 2>"$OBJ_DIR/$name.err"; then
        echo "OK"; SUCCEEDED=$((SUCCEEDED+1))
    else
        echo "FAILED"; FAILED=$((FAILED+1)); FAILED_FILES="$FAILED_FILES $name"
    fi
}
if [[ -f "$BUILD_DIR/../madeira-d3d12/deps.sh" ]] && \
   source "$BUILD_DIR/../madeira-d3d12/deps.sh"; then
    echo "=== madeira-d3d12 canary (Objective-C++, Metal Shader Converter) ==="
    compile_objcxx_arc "$REPO_ROOT/madeira-d3d12/tests/native/msc_canary.mm" \
                       msc_canary "-DIR_PRIVATE_IMPLEMENTATION -I$MSC_INCLUDE"
    # The shader caches' converter identity (madeira_ir_unix.mm, MAD_SC_BUILD):
    # a hash of everything that shapes a conversion -- the service and the IR
    # ABI, this script (its compiler flags), DXMT's AIR compiler and DXBC
    # parser, LLVM's configuration, the converter's headers and iOS library.
    # A build that changes none of them keeps the device's shader cache instead
    # of converting every shader again.
    converter_id_inputs() {
        local f x
        for f in "$REPO_ROOT/madeira-d3d12/src/unix" "$REPO_ROOT/madeira-d3d12/src/madeira_ir_abi.h" \
                 "$BUILD_DIR/build.sh" "$DXMT_SRC/airconv" "$DXMT_ROOT/libs" \
                 "$LLVM_BUILD/include/llvm/Config/llvm-config.h" "$MSC_INCLUDE" "$MSC_LIB_IOS"; do
            [ -e "$f" ] || { echo "absent ${f#"$REPO_ROOT"/}"; continue; }
            find "$f" -type f | LC_ALL=C sort | while read -r x; do
                echo "$(shasum -a 256 < "$x" | cut -c1-64) ${x#"$REPO_ROOT"/}"
            done
        done
    }
    CONVERTER_ID=$(converter_id_inputs | shasum -a 256 | cut -c1-16)
    echo "  shader cache converter identity $CONVERTER_ID"
    # The runtime conversion service reached from the D3D12 runtime through
    # winemetal's unix call. Deliberately NOT defining IR_PRIVATE_IMPLEMENTATION
    # here: the converter's runtime header emits its bind points and helper
    # bodies only where that macro is set, and defining it in a second
    # translation unit gives duplicate symbols. The canary owns the one copy.
    # ml1008: also needs airconv_public.h -- shader-model-5.x DXBC goes to the
    # in-tree AIR compiler, which is linked into this same archive, so the shim
    # includes the compiler's real header rather than restating its structs.
    compile_objcxx_arc "$REPO_ROOT/madeira-d3d12/src/unix/madeira_ir_unix.mm" \
                       madeira_ir_unix "-I$MSC_INCLUDE -I$REPO_ROOT/madeira-d3d12/src $INCLUDES $INCLUDES_DIRECTX -DMADEIRA_IR_CONVERTER_ID=\"$CONVERTER_ID\""
    # ml1011: the input-layout resolver, plain C++ because DXBCParser's signature
    # reader includes a Windows shim whose BOOL clashes with Objective-C's.
    compile_cxx "$REPO_ROOT/madeira-d3d12/src/unix/madeira_sm5_ia.cpp" \
                madeira_sm5_ia "-I$REPO_ROOT/madeira-d3d12/src"
    # ml1149: AMD AGS 64-bit atomics -> native SM6.6 atomics, a DXIL rewrite on
    # the LLVM 15 that airconv already links (bitcode reader + writer).
    compile_cxx "$REPO_ROOT/madeira-d3d12/src/unix/madeira_ags.cpp" madeira_ags
    # madeira-bcd: the packed shader cache (madeira.cfg d3d12-shader-pack),
    # plain C so tests/host/check-shader-pack.py builds and runs it on Linux.
    compile_c "$REPO_ROOT/madeira-d3d12/src/unix/madeira_sc_pack.c" madeira_sc_pack
else
    # Without madeira_ir_unix every D3D12 shader fails to convert (DXIL and DXBC
    # alike), so an app built past this point cannot run a D3D12 game. deps.sh
    # printed why; stop unless the caller explicitly accepts that.
    echo "=== madeira-d3d12 conversion service NOT BUILT: D3D12 games will not work ===" >&2
    if [ "${MADEIRA_ALLOW_NO_D3D12:-0}" != "1" ]; then
        echo "    Fix the error above, or set MADEIRA_ALLOW_NO_D3D12=1 to build without D3D12." >&2
        exit 1
    fi
fi

echo "=== winemetal unix (Objective-C) ==="
compile_objc "$DXMT_SRC/winemetal/unix/winemetal_unix.c" winemetal_unix
compile_objc "$DXMT_SRC/winemetal/unix/cache.c"          cache

echo "=== airconv shader headers ==="
DXMT_METAL_STD="${DXMT_METAL_STD:-metal3.1}"
mkdir -p "$BUILD_DIR/shader-headers"
for name in air_msad air_samplepos air_tessellation; do
    src="$DXMT_SRC/airconv/shaders/$name.metal"
    dst="$BUILD_DIR/shader-headers/$name.h"
    if [ ! -f "$dst" ] || [ "$src" -nt "$dst" ] || [ "$0" -nt "$dst" ]; then
        xcrun -sdk macosx metal -std="$DXMT_METAL_STD" --target=air64-apple-macos14.0 \
            -o "$BUILD_DIR/shader-headers/$name.air" -c "$src"
        xxd -n "$name" -i "$BUILD_DIR/shader-headers/$name.air" "$dst"
    fi
done

echo "=== airconv (C++ 20, needs LLVM headers) ==="
for cpp in airconv_context.cpp air_type.cpp air_signature.cpp air_operations.cpp \
           dxbc_converter.cpp dxbc_converter_gs.cpp dxbc_converter_ts.cpp \
           dxbc_converter_basicblock.cpp dxbc_converter_cfg.cpp \
           dxbc_instructions.cpp dxbc_signature.cpp metallib_writer.cpp \
           dxbc_binding_sm50.cpp dxbc_binding_rootsig.cpp \
           dxil_converter.cpp dxil_metadata.cpp dxil_metadata_reader.cpp \
           dxso_compile.cpp ffp_compile.cpp; do
    name=$(basename "$cpp" .cpp)
    compile_cxx "$DXMT_SRC/airconv/$cpp" "$name"
done
compile_cxx "$DXMT_SRC/airconv/nt/air_builder.cpp" air_builder
compile_cxx "$DXMT_SRC/airconv/nt/dxbc_converter_base.cpp" dxbc_converter_base
compile_cxx "$DXMT_SRC/airconv/nt/dxbc_io_helper.cpp" dxbc_io_helper
compile_cxx "$DXMT_SRC/airconv/nt/dxil_converter_base.cpp" dxil_converter_base
compile_cxx "$DXMT_SRC/airconv/nt/air_vertex_puller.cpp" air_vertex_puller
compile_cxx "$DXMT_SRC/airconv/transforms/lower_16bit_texread.cpp" lower_16bit_texread
compile_cxx "$DXMT_SRC/airconv/transforms/simdgroup_implicit_membarrier.cpp" simdgroup_implicit_membarrier

echo "=== DXBCParser (uses exceptions — override) ==="
for cpp in BlobContainer.cpp DXBCUtils.cpp ShaderBinary.cpp; do
    name=dxbc_$(basename "$cpp" .cpp)
    if [ -n "${MADEIRA_ONLY:-}" ] && [ "$name" != "$MADEIRA_ONLY" ]; then continue; fi
    # ShaderBinary uses `throw`, so we can't use -fno-exceptions from CXX_FLAGS.
    printf "  %-40s " "$name"
    if xcrun -sdk iphoneos clang++ $COMMON_FLAGS -std=c++20 -fno-rtti \
            $INCLUDES $INCLUDES_DIRECTX $AIRCONV_DEFS \
            -c "$DXMT_ROOT/libs/DXBCParser/$cpp" -o "$OBJ_DIR/$name.o" 2>"$OBJ_DIR/$name.err"; then
        echo "OK"; SUCCEEDED=$((SUCCEEDED+1))
    else
        echo "FAILED"; FAILED=$((FAILED+1)); FAILED_FILES="$FAILED_FILES $name"
    fi
done

echo "=== MADEIRA: dxmt_madeira_native -- generated headers ==="
# meson produces version.h with vcs_tag (meson.build:176-180); dxmt_info.cpp
# is the only consumer.  Same content, same `git describe --always`.
mkdir -p "$BUILD_DIR/shader-headers"
sed "s/@VCS_TAG@/$(git -C "$DXMT_ROOT" describe --always 2>/dev/null || echo unknown)/" \
    "$DXMT_ROOT/version.h.in" > "$BUILD_DIR/shader-headers/version.h"
echo "  version.h                                OK"

echo "=== MADEIRA: dxmt_madeira_native -- internal command library ==="
# dxmt_command.cpp embeds the compiled metallib as a C array; meson does this
# with the metalir/metallib/xxd generator chain (src/dxmt/meson.build:24-32).
# Same chain, same symbol names (xxd -n dxmt_command gives dxmt_command /
# dxmt_command_len, which is what dxmt_command.cpp:16 expects).
# The shading-language version is pinned. Without -std, Xcode's metal compiler
# emits the newest version its SDK knows, and a device whose OS is older refuses
# the library at load: "This library is using language version 4.1 which is not
# supported on this OS" (a device on iOS 26.1 running a build from a macOS 27
# toolchain). The library then does not exist, no Direct3D device can be
# created, and every game that needs one fails to start. dxmt_command.metal
# needs nothing past Metal 3.1 (iOS 17), the same version the Windows Metal
# tools used for the committed header. The AIR target is pinned with it, as in
# DXMT's meson build (the container format must also be one the OS reads). The
# script's own timestamp is part of
# the cache check so that a flag change here regenerates the header.
DXMT_METAL_STD="${DXMT_METAL_STD:-metal3.1}"
if [ ! -f "$BUILD_DIR/shader-headers/dxmt_command.h" ] \
   || [ "$DXMT_SRC/dxmt/dxmt_command.metal" -nt "$BUILD_DIR/shader-headers/dxmt_command.h" ] \
   || [ "$0" -nt "$BUILD_DIR/shader-headers/dxmt_command.h" ]; then
    mkdir -p "$BUILD_DIR/shader-headers"
    (cd "$BUILD_DIR/shader-headers" \
     && xcrun -sdk macosx metal -std="$DXMT_METAL_STD" --target=air64-apple-macos14.0 \
          -o dxmt_command.air -c "$DXMT_SRC/dxmt/dxmt_command.metal" \
     && xcrun -sdk macosx metallib -o dxmt_command.metallib dxmt_command.air \
     && xxd -n dxmt_command -i dxmt_command.metallib dxmt_command.h)
    echo "  dxmt_command.h                           OK (-std=$DXMT_METAL_STD)"
else
    echo "  dxmt_command.h                           CACHED"
fi

echo "=== MADEIRA: dxmt_madeira_native -- util ==="
# MADEIRA (WOW64_DESIGN.md, ml1070): util_futex.cpp carries dxmt::futex's
# backend selection and the one line that names it.  On this (Darwin) target
# it selects std::atomic wait/notify, which is already __ulock_wait -- but the
# selection is a runtime branch so that both halves compile the same code, and
# a runtime branch still needs the object.
for cpp in util_env.cpp util_string.cpp util_bloom.cpp util_futex.cpp util_md5.cpp thread.cpp \
           com/com_guid.cpp com/com_private_data.cpp config/config.cpp log/log.cpp \
           sha1/sha1_util.cpp \
           wsi_monitor_headless.cpp wsi_window_madeira.cpp wsi_platform_madeira.cpp; do
    name=$(basename "$cpp" .cpp)
    compile_madeira_cxx "$DXMT_SRC/util/$cpp" "$name"
done
compile_madeira_c "$DXMT_SRC/util/sha1/sha1.c" sha1

echo "=== MADEIRA: dxmt_madeira_native -- winemetal thunks (now direct calls) ==="
# The PE-side thunk bodies, compiled natively: WINE_UNIX_CALL resolves through
# nativemetal/wineunixlib.h to the table winemetal_unix.c already defines in
# this archive.  airconv_thunks.c is deliberately NOT built -- its SM50*/DXSO*
# bodies are thunks for the same functions airconv_context.cpp and
# dxso_compile.cpp define natively above, so building both would be a
# duplicate-symbol error and the native definitions are the real ones.
compile_madeira_c "$DXMT_SRC/winemetal/winemetal_thunks.c" winemetal_thunks \
    "-D__wine_unix_call_funcs=dxmt_winemetal_unix_call_funcs"
compile_madeira_c "$DXMT_SRC/winemetal/wmt_api_census.c" wmt_api_census

echo "=== MADEIRA: dxmt_madeira_native -- dxmt ==="
for cpp in dxmt_format.cpp dxmt_names.cpp dxmt_command_queue.cpp dxmt_command.cpp \
           dxmt_capture.cpp dxmt_info.cpp dxmt_device.cpp dxmt_buffer.cpp \
           dxmt_texture.cpp dxmt_context.cpp dxmt_dynamic.cpp dxmt_staging.cpp \
           dxmt_hud_state.cpp dxmt_allocation.cpp dxmt_presenter.cpp dxmt_sampler.cpp \
           dxmt_resource_initializer.cpp dxmt_mem_census.cpp dxmt_bcn.cpp \
           dxmt_shader_cache.cpp dxmt_scaler.cpp dxmt_subresource.cpp \
           dxmt_deptrack.cpp dxmt_counter.cpp dxmt_fence.cpp dxmt_keyed_mutex.cpp; do
    name=$(basename "$cpp" .cpp)
    compile_madeira_cxx "$DXMT_SRC/dxmt/$cpp" "$name"
done

echo "=== MADEIRA: dxmt_madeira_native -- d3d9 frontend ==="
for cpp in d3d9.cpp d3d9_buffer.cpp d3d9_census.cpp d3d9_clear_quad.cpp \
           d3d9_cube_texture.cpp d3d9_device.cpp d3d9_format.cpp d3d9_fvf.cpp \
           d3d9_interface.cpp d3d9_mem.cpp d3d9_query.cpp d3d9_shader.cpp \
           d3d9_shader_scan.cpp d3d9_state_block.cpp d3d9_state_defaults.cpp \
           d3d9_surface.cpp d3d9_swapchain.cpp d3d9_texture.cpp d3d9_validation.cpp \
           d3d9_vertex_declaration.cpp d3d9_volume.cpp d3d9_volume_texture.cpp; do
    name=$(basename "$cpp" .cpp)
    compile_madeira_cxx "$DXMT_SRC/d3d9/$cpp" "$name"
done

echo "=== MADEIRA: dxmt_madeira_native -- d3d9 unix boundary ==="
# d3d9_unix.c and d3d9_unix_table.c are GENERATED by
# src/d3d9shim/gen_d3d9_thunks.py -- regenerate, do not edit.
compile_madeira_c "$DXMT_SRC/d3d9/unix/d3d9_unix.c" d3d9_unix
compile_madeira_c "$DXMT_SRC/d3d9/unix/d3d9_unix_table.c" d3d9_unix_table
compile_madeira_cxx "$DXMT_SRC/d3d9/unix/d3d9_native_glue.cpp" d3d9_native_glue

echo ""
echo "Results: $SUCCEEDED succeeded, $FAILED failed"
if [ -n "$FAILED_FILES" ]; then
    echo "Failed:$FAILED_FILES"
    for name in $FAILED_FILES; do
        echo "=== $name compiler diagnostics ===" >&2
        cat "$OBJ_DIR/$name.err" >&2
    done
    exit 1
fi

echo ""
echo "=== Archiving libdxmt_unix.a ==="
# ml-er1: `ar rcs` into an existing archive keeps members it is not given; a
# fresh archive does not. The old member list drives the in-place path below.
OLD_MEMBERS=""
if [ -f "$OUT_LIB" ]; then OLD_MEMBERS=$(xcrun -sdk iphoneos ar t "$OUT_LIB" | grep '\.o$' || true); fi
rm -f "$OUT_LIB"
xcrun -sdk iphoneos ar rcs "$OUT_LIB" "$OBJ_DIR"/*.o
echo "Built: $OUT_LIB ($(wc -c < "$OUT_LIB" | tr -d ' ') bytes)"

# The app links libdxmt_combined.a (this unix side merged with the LLVM archives
# airconv needs), NOT libdxmt_unix.a. Refreshing only the latter is how a change
# here reaches nothing: the app would keep linking the previous objects and the
# build would look clean.
# ml-er1: when the LLVM archives are here, build it fresh every time (as for a
# first build), so no old member survives. Without them, update it in place as
# before, but first delete our members that this build no longer has.
COMBINED="$BUILD_DIR/libdxmt_combined.a"
LLVM_ARCHIVES=("$LLVM_BUILD"/lib/libLLVM*.a)
if [ -f "$COMBINED" ] && [ -f "${LLVM_ARCHIVES[0]}" ]; then
    echo "=== Rebuilding libdxmt_combined.a ==="
    rm -f "$COMBINED"
    xcrun -sdk iphoneos libtool -static -o "$COMBINED" "$OUT_LIB" "${LLVM_ARCHIVES[@]}"
    echo "Rebuilt: $COMBINED ($(wc -c < "$COMBINED" | tr -d ' ') bytes)"
    APP_COPY="$REPO_ROOT/app/Madeira/libdxmt_combined.a"
    if [ -f "$APP_COPY" ]; then cp "$COMBINED" "$APP_COPY"; echo "Staged: $APP_COPY"; fi
elif [ -f "$COMBINED" ]; then
    echo "=== Refreshing libdxmt_combined.a (no LLVM archives here) ==="
    for m in $OLD_MEMBERS; do
        [ -f "$OBJ_DIR/$m" ] || xcrun -sdk iphoneos ar d "$COMBINED" "$m" 2>/dev/null || true
    done
    xcrun -sdk iphoneos ar r "$COMBINED" "$OBJ_DIR"/*.o
    xcrun -sdk iphoneos ranlib "$COMBINED"
    echo "Refreshed: $COMBINED ($(wc -c < "$COMBINED" | tr -d ' ') bytes)"
    APP_COPY="$REPO_ROOT/app/Madeira/libdxmt_combined.a"
    if [ -f "$APP_COPY" ]; then cp "$COMBINED" "$APP_COPY"; echo "Staged: $APP_COPY"; fi
else
    echo "=== Creating libdxmt_combined.a ==="
    [ -f "${LLVM_ARCHIVES[0]}" ] || { echo "ERROR: build the iOS LLVM libraries first"; exit 1; }
    xcrun -sdk iphoneos libtool -static -o "$COMBINED" "$OUT_LIB" "${LLVM_ARCHIVES[@]}"
    cp "$COMBINED" "$REPO_ROOT/app/Madeira/libdxmt_combined.a"
fi
