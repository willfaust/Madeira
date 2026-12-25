#!/bin/bash
# out/gpuhost: the app's half of the graphics for a Mac (gpuhost.m), to test
# the guest's with tools/linuxrun.js:
#   node -r engine/tools/gpuhost/preload.js --experimental-wasm-jspi \
#     engine/tools/linuxrun.js [options] /opt/wine/bin/wine program.exe
set -euo pipefail
cd -P "$(dirname "$0")"
R=$(cd ../../.. && pwd)
"$R/engine/host/graphics/build.sh" mac
D3D11=(-Wl,-U,_d3d_app_serve)
if [ "${1:-}" != nod3d11 ]; then "$R/engine/host/graphics/build-d3d11.sh" mac; D3D11=("$R/engine/out/graphics/mac-d3d11/libdxmt_d3d11.a"); fi
X=(-arch arm64 -mmacosx-version-min=26.0 -O2)
OBJ=$R/engine/out/graphics/mac/obj/gpuhost.o
xcrun -sdk macosx clang "${X[@]}" -Wall -Wno-format -fobjc-arc -DWINEMETAL_API= -I"$R/engine/deps/dxmt/src/winemetal/wasm" -I"$R/engine/deps/dxmt/src/winemetal" -c gpuhost.m -o "$OBJ"
xcrun -sdk macosx clang++ "${X[@]}" "$OBJ" \
  "${D3D11[@]}" "$R/engine/out/graphics/mac/libdxmt_unix.a" "$R"/toolchains/llvm-host-build/lib/libLLVM*.a \
  -framework AppKit -framework Metal -framework MetalFX -framework QuartzCore -framework IOSurface -framework ColorSync -framework ImageIO \
  -lsqlite3 -lz -lncurses -Wl,-export_dynamic -Wl,-dead_strip -o "$R/engine/out/gpuhost"
ls -la "$R/engine/out/gpuhost" | awk '{print $5, $9}'
