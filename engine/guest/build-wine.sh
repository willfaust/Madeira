#!/bin/bash
# Wine (the wine submodule) as x86-64 Linux code for the engine: ntdll.so,
# win32u.so, wineserver and the rest of the unix side, against musl, and the
# Windows DLLs, 64- and 32-bit.
#   out/guest/wine-tools     Wine's own tools, for this Mac
#   out/guest/wine-build     the cross build
#   out/guest/wine-install   what it installs, under /opt/wine
# Run build-sysroot.sh first (and build-gnutls.sh, for HTTPS). Needs Homebrew
# llvm, bison and freetype, and llvm-mingw (tools/build/setup-llvm-mingw.sh).
#   engine/guest/build-wine.sh [make target ...]
set -euo pipefail
cd -P "$(dirname "$0")"
. ./env.sh
WINE=$ROOT/engine/deps/wine
export PATH=/opt/homebrew/opt/bison/bin:$PATH

if [ ! -x "$G/wine-tools/tools/winebuild/winebuild" ]; then
  mkdir -p "$G/wine-tools"
  cd "$G/wine-tools"
  # (with the host's FreeType: sfnt2fon builds Wine's bitmap fonts)
  HF=/opt/homebrew/opt/freetype
  PATH=$L:$PATH "$WINE/configure" --enable-win64 --without-x \
    FREETYPE_CFLAGS="-I$HF/include/freetype2" FREETYPE_LIBS="-L$HF/lib -lfreetype" \
    --without-gnutls --without-unwind --without-pulse --without-sdl --without-gstreamer --without-vulkan --without-opencl --without-cups \
    --without-sane --without-krb5 --without-netapi --without-pcap --without-usb --without-v4l2 --without-wayland --disable-tests
  PATH=$L:$PATH make -j"$J" __tooldeps__
  # wrc looks for locale.nls next to the tools
  mkdir -p nls
  for f in "$WINE"/nls/*.nls; do ln -sf "$f" nls/; done
fi

mkdir -p "$G/wine-build"
cd "$G/wine-build"
export PATH=$MINGW:$PATH
if [ ! -f Makefile ] || [ -n "${RECONFIGURE:-}" ]; then
  X="--target=$T --sysroot=$S -resource-dir=$RD"
  TLS=(--without-gnutls)
  [ -f "$S/lib/libgnutls.so" ] && TLS=(--with-gnutls GNUTLS_CFLAGS="-I$S/include" GNUTLS_LIBS="-L$S/lib -lgnutls")
  # (OSS's header is found through OSSLIBDIR alone)
  mkdir -p "$G/oss"
  ln -sfn "$ROOT/engine/guest/include/oss4" "$G/oss/include"
  OSSLIBDIR="$G/oss" PKG_CONFIG_LIBDIR=/nonexistent "$WINE/configure" --host=$T --enable-win64 --enable-archs=${ARCHS:-i386,x86_64} --with-wine-tools="$G/wine-tools" \
    CC="$L/clang $X" CXX="$L/clang++ $X" LDFLAGS="-rtlib=compiler-rt --unwindlib=libunwind -fuse-ld=lld" \
    AR="$L/llvm-ar" RANLIB="$L/llvm-ranlib" STRIP="$L/llvm-strip" READELF="$L/llvm-readelf" \
    x86_64_CC=x86_64-w64-mingw32-clang i386_CC=i686-w64-mingw32-clang \
    FREETYPE_CFLAGS="-I$S/include/freetype2" FREETYPE_LIBS="-L$S/lib -lfreetype" "${TLS[@]}" \
    --without-x --without-unwind --without-pulse --without-alsa --with-oss --without-sdl --without-gstreamer \
    --without-vulkan --without-opencl --without-cups --without-sane --without-krb5 --without-netapi --without-pcap --without-usb --without-v4l2 \
    --without-wayland --without-dbus --without-fontconfig --without-gphoto --without-udev --without-capi --without-opengl \
    --without-pthread --disable-tests --disable-preloader > configure.log 2>&1 || { tail -20 configure.log; exit 1; }
fi
make -j"$J" "$@"
[ $# -eq 0 ] || exit 0
make install-lib prefix=/opt/wine DESTDIR="$G/wine-install" > install.log
# (make leaves bin/wine out: the loader is with the unix libraries)
ln -sfn ../lib/wine/x86_64-unix/wine "$G/wine-install/opt/wine/bin/wine"
