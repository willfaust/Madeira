#!/bin/bash
# The guest's side of the graphics: Windows DLLs (x86-64) that end in unix
# calls, and winemetal.so, which sends those calls to the app (where DXMT's
# native half runs them on Metal: engine/host/graphics).
#   out/guest/graphics/x86_64-windows   DXMT's d3d9, d3d10core, d3d11, dxgi and
#                                       winemetal; Madeira's d3d12, d3d12core
#   out/guest/graphics/i386-windows     DXMT's for 32-bit programs
#   out/guest/graphics/x86_64-unix      winemetal.so
#   out/guest/graphics/stream           the d3d11.dll that streams Direct3D 11
#                                       calls to the app instead of running
#                                       DXMT's Direct3D 11 in the guest
#   out/guest/graphics/tests            test programs, which read pixels back
# Run build-wine.sh first (its import libraries and winebuild). Needs meson and
# ninja, llvm-mingw, and Xcode's Metal compiler for DXMT's embedded shaders.
#   engine/guest/build-graphics.sh [dxmt|i386|unix|stream|d3d12|tests ...]   (default: all)
set -euo pipefail
cd -P "$(dirname "$0")"
. ./env.sh
D=$ROOT/engine/deps/dxmt
O=$G/graphics
B=$G/graphics-build
W=${WINE_BUILD:-$G/wine-build}
WB=$W/tools/winebuild/winebuild
[ -x "$WB" ] || WB=$G/wine-tools/tools/winebuild/winebuild # (Wine is cross-built: its tools are the Mac's)
PE=$O/x86_64-windows
CC=$MINGW/x86_64-w64-mingw32-clang
mkdir -p "$PE" "$O/x86_64-unix" "$O/stream" "$O/tests" "$B"
export PATH=$PATH:$MINGW:$(dirname "$WB")

# into place, stripped; "builtin" marks it as Wine's own, so that a program's
# folder and WINEDLLOVERRIDES are treated as for Wine's DLLs
put() { # from to [builtin]
  "$MINGW/x86_64-w64-mingw32-strip" -o "$2" "$1"
  if [ "${3:-}" = builtin ]; then "$WB" --builtin "$2"; fi
  echo "  $(basename "$2"): $(wc -c < "$2" | tr -d ' ') bytes"
}

build_dxmt() {
  echo "=== DXMT's Windows DLLs"
  if [ ! -f "$B/dxmt/build.ninja" ]; then
    meson setup "$B/dxmt" "$D" --cross-file "$D/build-win64-wasm.txt" -Dwine_build_path="$W" -Dpe_only=true --buildtype=release > "$B/dxmt-setup.log" || { tail -20 "$B/dxmt-setup.log"; exit 1; }
  fi
  ninja -C "$B/dxmt" -j "$J" > "$B/dxmt.log" || { grep -m 20 -A 5 "error\|FAILED" "$B/dxmt.log"; exit 1; }
  local f
  for f in d3d9/d3d9 d3d10/d3d10core d3d11/d3d11 dxgi/dxgi winemetal/winemetal; do
    put "$B/dxmt/src/$f.dll" "$PE/$(basename $f).dll" builtin
  done
}

# the same for 32-bit programs (Direct3D 12 is 64-bit only)
build_i386() {
  echo "=== DXMT's 32-bit Windows DLLs"
  if [ ! -f "$B/dxmt-i386/build.ninja" ]; then
    meson setup "$B/dxmt-i386" "$D" --cross-file "$D/build-win32-wasm.txt" -Dwine_build_path="$W" -Dpe_only=true --buildtype=release > "$B/dxmt-i386-setup.log" || { tail -20 "$B/dxmt-i386-setup.log"; exit 1; }
  fi
  ninja -C "$B/dxmt-i386" -j "$J" > "$B/dxmt-i386.log" || { grep -m 20 -A 5 "error\|FAILED" "$B/dxmt-i386.log"; exit 1; }
  mkdir -p "$O/i386-windows"
  local f
  for f in d3d9/d3d9 d3d10/d3d10core d3d11/d3d11 dxgi/dxgi winemetal/winemetal; do
    put "$B/dxmt-i386/src/$f.dll" "$O/i386-windows/$(basename $f).dll" builtin
  done
}

build_unix() {
  echo "=== winemetal.so"
  "$D/src/winemetal/wasm/build_guest.sh" "$O/x86_64-unix/winemetal.so"
}

build_stream() {
  echo "=== the Direct3D 11 stream's d3d11.dll"
  (cd "$D" && "$CC++" -std=c++20 -O2 -fblocks -DNOMINMAX -D_WIN32_WINNT=0xa00 -DDXMT_IOS=1 -DDXMT_WASM=1 -DNDEBUG -Wno-microsoft-exception-spec -Wno-dangling-else -Wno-macro-redefined -Wno-invalid-offsetof \
    -Iinclude -Ilibs -Isrc/util -Isrc/dxgi -Isrc/winemetal -Isrc/dxmt -shared -static -Wl,--file-alignment=4096 -o "$B/d3d11-stream.dll" \
    src/d3d11/remote/d3d_guest.cpp src/d3d11/d3d11.def \
    "$B/dxmt/src/util/libutil.a" "$B/dxmt/src/dxgi/dxgi.dll.a" "$B/dxmt/src/winemetal/winemetal.dll.a" -luser32)
  put "$B/d3d11-stream.dll" "$O/stream/d3d11.dll"
}

# Madeira's Direct3D 12 (madeira-d3d12), with the GPU's memory apart from the
# guest's (src/pe/madeira_gpu_copy.h). madeira_d3d12.dll is the same
# library by its own name, which the tests load.
build_d3d12() {
  echo "=== Direct3D 12"
  local src=$ROOT/madeira-d3d12/src/pe o=$B/d3d12 f extra=()
  mkdir -p "$o"
  python3 "$src/gen_vtables.py" "$MINGW/../generic-w64-mingw32/include/d3d12.h" "$o/madeira_d3d12_stubs.h" > /dev/null
  cmp -s "$o/madeira_d3d12_stubs.h" "$src/madeira_d3d12_stubs.h" || { echo "Direct3D 12's stubs differ from the pinned headers' (gen_vtables.py): regenerate and review" >&2; exit 1; }
  # the shader cache's converter identity: what engine/host/graphics/build.sh says the conversion service is
  [ -f "$ROOT/engine/out/graphics/ios/obj/converter-id" ] && extra+=(-DMAD_SC_CONVERTER_ID="\"$(cat "$ROOT/engine/out/graphics/ios/obj/converter-id")\"")
  # the helper kernels, for every OS the app runs on (AIR as DXMT's shaders have it)
  xcrun -sdk macosx metal -std=metal3.0 --target=air64-apple-macos14.0 -o "$o/mad_kernels.metallib" "$src/mad_kernels.metal"
  (cd "$o" && xxd -i mad_kernels.metallib > mad_kernels_metallib.h)
  extra+=(-DMAD_HAVE_KERNELS -I"$o")
  for f in "$src/mad_bcn.cpp" "$D/src/dxmt/dxmt_bcn.cpp"; do
    "$CC++" -c -O2 -std=c++17 -fno-exceptions -fno-rtti -I"$D/src/dxmt" -o "$o/$(basename "$f" .cpp).o" "$f"
  done
  "$CC" -shared -O2 -Wall -DDXMT_WASM=1 "${extra[@]}" -Wl,--file-alignment=4096 -o "$o/d3d12.dll" \
    "$src/madeira_d3d12.c" "$o/mad_bcn.o" "$o/dxmt_bcn.o" "$src/d3d12.def" -I"$src" -I"$ROOT/madeira-d3d12/src" -I"$D/src/winemetal" \
    "$B/dxmt/src/winemetal/winemetal.dll.a" -luuid -lole32
  # the Agility SDK's half: D3D12SDKVersion, and forwarders to d3d12.dll
  "$CC" -shared -O2 -Wall -Wl,--file-alignment=4096 -o "$o/d3d12core.dll" "$src/d3d12core.c" "$src/d3d12core.def"
  put "$o/d3d12.dll" "$PE/d3d12.dll" builtin
  put "$o/d3d12core.dll" "$PE/d3d12core.dll" builtin
  put "$o/d3d12.dll" "$O/tests/madeira_d3d12.dll"
}

build_tests() {
  echo "=== test programs"
  local t=$ROOT/madeira-d3d12/tests/windows
  "$CC" -O2 -Wall -o "$O/tests/d3d12-m2-x64.exe" "$t/m2_abi.c" -luuid -lole32
  "$CC" -O2 -Wall -o "$O/tests/d3d12-vfetch-x64.exe" "$t/vfetch_test.c" -I"$t" -luuid -lole32
  "$CC" -O2 -Wall -mwindows -o "$O/tests/d3d12-cube-x64.exe" "$t/cube_window.c" -I"$t" -luuid -lole32
  "$CC" -O2 -Wall -o "$O/tests/d3d9-check-x64.exe" "$ROOT/engine/tests/guest/d3d9-check.c" -ld3d9 -luser32
  "$MINGW/i686-w64-mingw32-clang" -O2 -Wall -o "$O/tests/d3d9-check-x86.exe" "$ROOT/engine/tests/guest/d3d9-check.c" -ld3d9 -luser32
  ls "$O/tests" | tr '\n' ' '; echo
}

[ $# -gt 0 ] || set -- dxmt i386 unix stream d3d12 tests
for step; do "build_$step"; done
