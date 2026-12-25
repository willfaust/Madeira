#!/bin/bash
# Builds tests/guest: the Linux programs (musl, static) and the Windows ones
# (*-x64, seh, keytest, paged*win...: those that include windows.h; *32.c for
# i386) into out/guest/test, which tools/linuxrun.js mounts as /test.
#   node --experimental-wasm-jspi engine/tools/linuxrun.js /test/ntstress 2000
#   ... linuxrun.js /opt/wine/bin/wine 'Z:\test\wow32.exe'
set -euo pipefail
cd -P "$(dirname "$0")/.."
G=${MADEIRA_GUEST_OUT:-$PWD/out/guest}
MINGW=${MINGW:-$(cd .. && pwd)/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin}
S=$G/sysroot; L=$S/lib; mkdir -p "$G/test"
for f in tests/guest/*.c; do
  n=$(basename "${f%.c}")
  if grep -q "windows.h" "$f" && [[ $n == *32 ]]; then
    CC32=$MINGW/i686-w64-mingw32-clang
    [ -x "$CC32" ] && "$CC32" -O2 -o "$G/test/$n.exe" "$f" -luser32 -lgdi32 2>/dev/null || echo "not built: $n"
    [ $n != mem32 ] || "$CC32" -O2 -Wl,--large-address-aware -o "$G/test/mem32laa.exe" "$f" 2>/dev/null || echo "not built: mem32laa"
  elif grep -q "windows.h" "$f"; then
    [ -x "$MINGW/x86_64-w64-mingw32-clang" ] && "$MINGW/x86_64-w64-mingw32-clang" -O2 -o "$G/test/$n.exe" "$f" -luser32 -lgdi32 -lntdll -lsynchronization -lwinmm -lopengl32 -lws2_32 -liphlpapi -lwinhttp -ldnsapi -ldinput8 -ldxguid -lole32 -lruntimeobject -ld3d9 -luuid 2>/dev/null || echo "not built: $n"
  elif grep -q "gnutls.h" "$f"; then # (guest/build-gnutls.sh's, found in the guest's /lib)
    [ ! -f "$L/libgnutls.so" ] || clang --target=x86_64-linux-musl --sysroot="$S" -pie -O2 -fuse-ld=lld --rtlib=compiler-rt -resource-dir="$G/clang-rt" -nostartfiles \
      "$L/Scrt1.o" "$L/crti.o" "$f" "$L/crtn.o" -L"$L" -lgnutls -Wl,-dynamic-linker,/lib/ld-musl-x86_64.so.1 -o "$G/test/$n" 2>/dev/null || echo "not built: $n"
  else
    clang --target=x86_64-linux-musl --sysroot="$S" -static -O2 -fuse-ld=lld --rtlib=compiler-rt -resource-dir="$G/clang-rt" -nostartfiles \
      "$L/crt1.o" "$L/crti.o" "$f" "$L/crtn.o" -o "$G/test/$n" 2>/dev/null || echo "not built: $n"
  fi
done
ls "$G/test" | tr '\n' ' '
