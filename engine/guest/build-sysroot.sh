#!/bin/bash
# The guest's toolchain and libraries: x86-64 Linux with musl, on a Mac.
#   out/guest/sysroot      musl, the Linux UAPI headers, libunwind, FreeType
#   out/guest/clang-rt     a clang resource dir: headers, compiler-rt builtins, crt objects
# Each step is skipped when its output exists. Needs Homebrew llvm, cmake and
# ninja, and the llvm-project sources (toolchains/llvm-project: tools/build/build-llvm-ios.sh fetches them).
set -euo pipefail
cd -P "$(dirname "$0")"
. ./env.sh
mkdir -p "$G/src"

# musl headers first: some compiler-rt builtins include libc headers.
if [ ! -f "$S/include/stdio.h" ]; then
  cd "$G/src"
  [ -f musl-1.2.5.tar.gz ] || curl -sSfL -o musl-1.2.5.tar.gz https://musl.libc.org/releases/musl-1.2.5.tar.gz
  [ -d musl-1.2.5 ] || tar xzf musl-1.2.5.tar.gz
  make -C musl-1.2.5 ARCH=x86_64 prefix="$S" install-headers
fi

# compiler-rt builtins and crtbegin/crtend in a resource dir of their own, so
# -rtlib=compiler-rt finds them for the musl target.
if [ ! -f "$RD/lib/x86_64-unknown-linux-musl/libclang_rt.builtins.a" ]; then
  C=$LLVM_PROJECT/compiler-rt/lib
  mkdir -p "$RD/lib/x86_64-unknown-linux-musl" "$RD/obj"
  [ -d "$RD/include" ] || cp -R "$($L/clang -print-resource-dir)/include" "$RD/include"
  CF="--target=$T --sysroot=$S -resource-dir=$RD -O2 -fPIC -fno-builtin -fvisibility=hidden -I$C/builtins"
  for c in "$C"/builtins/*.c "$C"/builtins/x86_64/*.c "$C"/builtins/x86_64/*.S; do
    b=$(basename "$c"); b=${b%.*}
    # x86_64/ overrides the generic version of the same builtin
    if [ "$(dirname "$c")" = "$C/builtins" ] && { [ -f "$C/builtins/x86_64/$b.c" ] || [ -f "$C/builtins/x86_64/$b.S" ]; }; then continue; fi
    $L/clang $CF -c "$c" -o "$RD/obj/$b.o" 2>/dev/null || true # some need a libc (e.g. emutls); none are needed
  done
  $L/llvm-ar rcs "$RD/lib/x86_64-unknown-linux-musl/libclang_rt.builtins.a" "$RD"/obj/*.o
  $L/clang --target=$T -O2 -fPIC -DCRT_HAS_INITFINI_ARRAY -DEH_USE_FRAME_REGISTRY=0 -c "$C/crt/crtbegin.c" -o "$RD/lib/x86_64-unknown-linux-musl/clang_rt.crtbegin.o"
  $L/clang --target=$T -O2 -fPIC -DCRT_HAS_INITFINI_ARRAY -c "$C/crt/crtend.c" -o "$RD/lib/x86_64-unknown-linux-musl/clang_rt.crtend.o"
fi

# musl 1.2.5, linked against those builtins.
if [ ! -f "$S/lib/libc.so" ]; then
  cd "$G/src/musl-1.2.5"
  CC="$L/clang --target=$T -fuse-ld=lld" AR=$L/llvm-ar RANLIB=$L/llvm-ranlib \
    LIBCC="$RD/lib/x86_64-unknown-linux-musl/libclang_rt.builtins.a" \
    ./configure --target=$T --prefix="$S" --syslibdir="$S/lib"
  make -j"$J"
  make install
fi

# (its loader: a link that holds wherever the sysroot is)
ln -sfn libc.so "$S/lib/ld-musl-x86_64.so.1"

# Linux UAPI headers (Wine's unix side includes linux/*.h), from Alpine.
if [ ! -f "$S/include/linux/cdrom.h" ]; then
  cd "$G/src"
  P=linux-headers-6.14.2-r0.apk
  [ -f $P ] || curl -sSfL -o $P https://dl-cdn.alpinelinux.org/alpine/v3.22/main/x86_64/$P
  mkdir -p linux-headers
  tar xzf $P -C linux-headers 2>/dev/null || true # the apk's signature members aren't regular tar data
  cp -R linux-headers/usr/include/* "$S/include/"
fi

# LLVM libunwind (ntdll.so needs _Unwind_Find_FDE and friends).
if [ ! -f "$S/lib/libunwind.a" ]; then
  U=$LLVM_PROJECT/libunwind
  O=$G/src/libunwind
  mkdir -p "$O"
  CF="--target=$T --sysroot=$S -resource-dir=$RD -O2 -fPIC -I$U/include -D_LIBUNWIND_IS_NATIVE_ONLY -D_LIBUNWIND_HIDE_SYMBOLS=0 -funwind-tables -fvisibility=hidden"
  for f in UnwindLevel1.c UnwindLevel1-gcc-ext.c Unwind-sjlj.c; do $L/clang $CF -std=c99 -c "$U/src/$f" -o "$O/${f%.*}.o"; done
  $L/clang++ $CF -std=c++17 -fno-exceptions -fno-rtti -nostdinc++ -c "$U/src/libunwind.cpp" -o "$O/libunwind.o"
  for f in UnwindRegistersRestore.S UnwindRegistersSave.S; do $L/clang $CF -c "$U/src/$f" -o "$O/${f%.*}.o"; done
  $L/llvm-ar rcs "$O/libunwind.a" "$O"/*.o
  cp "$O/libunwind.a" "$S/lib/libunwind.a"
fi

# FreeType (a shared library: Wine renders fonts with it). FREETYPE_SRC: its
# sources, 2.13; without them, fetched.
if [ ! -f "$S/lib/libfreetype.so.6" ]; then
  if [ -z "${FREETYPE_SRC:-}" ]; then
    FREETYPE_SRC=$G/src/freetype-2.13.3
    [ -d "$FREETYPE_SRC" ] || curl -sSfL https://download.savannah.gnu.org/releases/freetype/freetype-2.13.3.tar.xz | tar xJ -C "$G/src"
  fi
  F="-rtlib=compiler-rt --unwindlib=libunwind -fuse-ld=lld"
  cmake -S "$FREETYPE_SRC" -B "$G/src/freetype-build" -G Ninja -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=x86_64 -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_C_COMPILER="$L/clang" -DCMAKE_C_COMPILER_TARGET=$T -DCMAKE_SYSROOT="$S" -DCMAKE_C_FLAGS="-resource-dir=$RD" \
    -DCMAKE_SHARED_LINKER_FLAGS="$F" -DCMAKE_EXE_LINKER_FLAGS="$F" -DCMAKE_AR="$L/llvm-ar" -DCMAKE_RANLIB="$L/llvm-ranlib" \
    -DBUILD_SHARED_LIBS=ON -DFT_DISABLE_ZLIB=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON \
    -DCMAKE_INSTALL_PREFIX="$S" -DCMAKE_BUILD_TYPE=Release
  ninja -C "$G/src/freetype-build" install
fi
