#!/bin/bash
# Builds the engine's Mac tools against FEXCore: fexserve (the translator as a
# small server, for tools/linuxrun.js), fextest (one of FEX's ASM tests, run in
# JavaScriptCore: tools/asmtests.py) and hostd (the app's side of the guest's
# files, for linuxrun.js with FEXWASM_APPFS).
#   engine/build.sh [fexserve] [fextest] [hostd]      (default: all)
set -euo pipefail
cd -P "$(dirname "$0")"
[[ $# -gt 0 ]] || set -- fexserve fextest hostd
if [[ " $* " == *" hostd "* ]]; then
  mkdir -p out
  clang -O2 -Wall -o out/hostd tools/hostd.c host/fs/host_fs.c
  [[ $# -gt 1 ]] || exit 0
fi
FEX=${FEX_DIR:-$(cd deps/FEX && pwd)}
B=$FEX/build-mac
if [[ ! -f $B/build.ninja ]]; then
  cmake -S "$FEX" -B "$B" -G Ninja -DCMAKE_BUILD_TYPE=Release -DENABLE_LTO=ON -DENABLE_ASSERTIONS=ON -DTUNE_CPU=apple-m1 \
    -DBUILD_TESTING=OFF -DBUILD_THUNKS=OFF -DBUILD_FEXCONFIG=OFF -DBUILD_FEX_LINUX_TESTS=OFF -DENABLE_FEX_ALLOCATOR=OFF \
    -DENABLE_JEMALLOC_GLIBC_ALLOC=ON -DENABLE_OFFLINE_TELEMETRY=ON -DENABLE_CLANG_THUNKS=ON >/dev/null
fi
ninja -C "$B" FEXCore FEXCore_Base JemallocLibs fmt xxhash cephes_128bit softfloat_3e >/dev/null
mkdir -p out
# The translation cache's key includes this: a different backend never reuses old units.
BUILD_ID=$( (ls translator/*.cpp translator/*.h | grep -vE '/(unitlink|translator)\.' | xargs cat; grep CACHE_FORMAT translator/translator.cpp) | shasum | cut -c1-16)
CXXFLAGS=(
  "-DFEXWASM_BUILD_ID=\"$BUILD_ID\""
  -std=gnu++20 -O2 -g -fno-exceptions -fno-strict-aliasing -fwrapv -Wall -Wno-unused-function
  -DARCHITECTURE_arm64=1 -DASSERTIONS_ENABLED=1 -DJIT_ARM64 -D_LARGEFILE64_SOURCE
  -DFEXCORE_HAS_PRESERVE_ALL_ATTR=1 '-DFEXCORE_PRESERVE_ALL_ATTR=__attribute__((preserve_all))'
  -DFEX_HAS_PRESERVE_ALL_ATTR=1 '-DFEX_PRESERVE_ALL_ATTR=__attribute__((preserve_all))'
  -I$B/FEXCore/Source -I$FEX/FEXCore/Source -I$FEX/FEXCore/Source/IncludePrivate -I$FEX/FEXCore/include
  -I$B/include -I$B/generated -I$FEX/External/fmt/include -I$FEX/External/xxhash
  -I$FEX/FEXHeaderUtils -I$FEX/CodeEmitter -I$FEX/External/unordered_dense/include
  -I$FEX/External/cephes/include -I$FEX/External/SoftFloat-3e/include -Itranslator
)
LIBS=(
  $B/FEXCore/Source/libFEXCore.a $B/FEXCore/Source/libFEXCore_Base.a $B/FEXCore/Source/libJemallocLibs.a
  $B/External/fmt/libfmt.a $B/External/xxhash/cmake_unofficial/libxxhash.a
  $B/External/cephes/libcephes_128bit.a $B/External/SoftFloat-3e/libsoftfloat_3e.a
)
for tool in "$@"; do
  [[ $tool != hostd ]] || continue
  EXTRA=(); [[ $tool == fextest ]] && EXTRA=(-framework JavaScriptCore)
  clang++ "${CXXFLAGS[@]}" -o out/$tool tools/$tool.cpp translator/*.cpp ${EXTRA[@]+"${EXTRA[@]}"} "${LIBS[@]}" -flto=thin
  # In-process JavaScriptCore only JITs with allow-jit under the hardened runtime.
  if [[ $tool == fextest ]]; then codesign -s - -f --options runtime --entitlements jit.entitlements out/$tool 2>/dev/null; fi
done
