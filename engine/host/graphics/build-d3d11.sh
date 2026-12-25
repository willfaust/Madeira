#!/bin/bash
# Direct3D 11 in the app: DXMT's d3d11, dxgi, d3d10 and what's under them, as
# arm64 code, and the receiver of the guest's calls (dxmt/src/d3d11/remote:
# its d3d11.dll streams them, engine/guest/build-graphics.sh's stream).
#   engine/host/graphics/build-d3d11.sh        -> engine/out/ios/libdxmt_d3d11.a
#   engine/host/graphics/build-d3d11.sh mac    -> engine/out/graphics/mac-d3d11 (engine/tools/gpuhost)
# Metal itself (winemetal's unix side, airconv) is build.sh's
# libdxmt_combined.a; the app links this library before that one.
# Files that didn't change are not compiled again.
set -eu
BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$BUILD_DIR/../../.." && pwd)"
D="$REPO_ROOT/engine/deps/dxmt" # (engine/setup.sh)
P=${1:-ios}
O="$REPO_ROOT/engine/out/graphics/$P-d3d11"
case $P in
ios) SDK=iphoneos TARGET="-miphoneos-version-min=18.0 -DDXMT_IOS=1" ;;
mac) SDK=macosx TARGET="-mmacosx-version-min=26.0 -DDXMT_IOS=1" ;; # (DXMT_IOS: shared storage only, on Apple's GPUs both are right)
*) echo "usage: $0 [ios|mac]" >&2; exit 2 ;;
esac
mkdir -p "$O/obj" "$O/gen"
SYSROOT=$(xcrun --sdk $SDK --show-sdk-path)
CC=$(xcrun --sdk $SDK -f clang)
JOBS=${JOBS:-$(sysctl -n hw.ncpu)}
cd "$D"

# DXMT's own shaders, embedded (see build.sh for the pinned versions)
if [ ! -s "$O/gen/dxmt_command.h" ] || [ src/dxmt/dxmt_command.metal -nt "$O/gen/dxmt_command.h" ]; then
    (cd "$O/gen" && xcrun -sdk macosx metal -std="${DXMT_METAL_STD:-metal3.1}" --target=air64-apple-macos14.0 -o dxmt_command.air -c "$D/src/dxmt/dxmt_command.metal" &&
        xcrun -sdk macosx metallib -o dxmt_command.metallib dxmt_command.air && xxd -n dxmt_command -i dxmt_command.metallib dxmt_command.h)
fi
VERSION=$(sed "s/@VCS_TAG@/$(git describe --always 2>/dev/null || echo unknown)/" version.h.in)
[ "$VERSION" = "$(cat "$O/gen/version.h" 2>/dev/null)" ] || echo "$VERSION" > "$O/gen/version.h"

FLAGS="-arch arm64 -isysroot $SYSROOT $TARGET -O2 -fblocks -fvisibility=hidden -DNDEBUG -DDXMT_NATIVE=1 -DDXMT_PAGE_SIZE=16384
 -D__wine_unix_call_funcs=dxmt_winemetal_unix_call_funcs -DNOMINMAX -D_WIN32_WINNT=0xa00 -Wno-everything
 -Iinclude -Ilibs -Iinclude/native/windows -Iinclude/native/directx -Isrc/util -Isrc/dxmt -Isrc/dxgi -Isrc/d3d11 -Isrc/nativemetal -Isrc/winemetal -Isrc/airconv -I$O/gen"
SOURCES=(src/util/{util_env,util_string,util_bloom,util_futex,thread,com/com_guid,com/com_private_data,config/config,log/log,sha1/sha1_util,wsi_monitor_headless,wsi_window_headless,wsi_platform_darwin}.cpp
    src/util/sha1/sha1.c
    src/dxmt/dxmt_{format,names,command_queue,command,capture,info,device,buffer,texture,context,dynamic,staging,hud_state,allocation,presenter,sampler,resource_initializer,mem_census,bcn,shader_cache}.cpp
    src/dxgi/dxgi{_adapter,_factory,_output,_options,}.cpp
    src/winemetal/winemetal_thunks.c
    src/d3d11/d3d11{_class_linkage,_device,_input_layout,_inspection,_query,_shader,_state_object,_swapchain,_texture,_buffer,,_resource_helper,_resource_view_helper,_texture_device,_texture_linear,_texture_dynamic,_resource_staging,_pipeline,_pipeline_gs,_pipeline_ts,_enumerable,_pipeline_cache,_context_imm,_context_def,_multithread,_fence}.cpp
    src/d3d11/dxmt_resource_binding.cpp
    src/d3d11/remote/d3d_app.cpp
    src/d3d10/d3d10_{buffer,device,state_object,texture,util,view}.cpp)

NEWEST=$(find src include libs "$O/gen" \( -name '*.h' -o -name '*.hpp' -o -name '*.inl' \) -print0 | xargs -0 ls -t | head -1)
OBJECTS=() N=0
for f in "${SOURCES[@]}"; do
    o="$O/obj/${f//\//_}.o"
    OBJECTS+=("$o")
    [ -s "$o" ] && [ "$o" -nt "$f" ] && [ "$o" -nt "$NEWEST" ] && [ "$o" -nt "$BUILD_DIR/build-d3d11.sh" ] && continue
    case $f in *.c) STD=-std=gnu11 ;; *) STD=-std=c++20 ;; esac
    N=$((N + 1))
    # shellcheck disable=SC2086
    { "$CC" $FLAGS $STD -c "$f" -o "$o" 2> "$o.err" || rm -f "${o:?}"; } &
    [ $((N % JOBS)) != 0 ] || wait
done
wait
FAILED=0
for f in "${SOURCES[@]}"; do
    o="$O/obj/${f//\//_}.o"
    if [ ! -s "$o" ]; then FAILED=$((FAILED + 1)); echo "$f: $(grep -m 1 'error:' "$o.err" | sed 's/.*error: //')"; fi
done
echo "$P: ${#SOURCES[@]} files, $N compiled, $FAILED failed"
[ $FAILED = 0 ] || exit 1
xcrun -sdk $SDK libtool -static -no_warning_for_no_symbols -o "$O/libdxmt_d3d11.a" "${OBJECTS[@]}"
echo "Built: $O/libdxmt_d3d11.a ($(wc -c < "$O/libdxmt_d3d11.a" | tr -d ' ') bytes)"
if [ $P = ios ]; then mkdir -p "$REPO_ROOT/engine/out/ios"; cp "$O/libdxmt_d3d11.a" "$REPO_ROOT/engine/out/ios/"; fi
