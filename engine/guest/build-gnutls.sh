#!/bin/bash
# GnuTLS for the guest: Wine's secur32 (schannel: HTTPS in winhttp and
# wininet), bcrypt and crypt32 dlopen libgnutls.so.30. x86-64 Linux against
# musl, from the same pinned sources as the iOS build (build/gnutls-ios/src).
#   out/guest/src/gnutls       the builds
#   out/guest/sysroot          what they install: include/gnutls, lib/libgnutls.so*
# GMP and nettle go into libgnutls.so itself (static, position independent):
# one file for the guest to load, and nothing else needs them.
# Run build-sysroot.sh first; build-wine.sh configures Wine for GnuTLS when
# it's in the sysroot (RECONFIGURE=1 for a Wine configured without it).
#   GNUTLS_STAGE=dir   install there instead of the sysroot (to look at first)
set -euo pipefail
cd -P "$(dirname "$0")"
. ./env.sh
SRC=$ROOT/build/gnutls-ios/src
O=$G/src/gnutls
P=$O/prefix                      # GMP and nettle, for GnuTLS's build only
DEST=${GNUTLS_STAGE:-$S}
GMP=gmp-6.3.0 NETTLE=nettle-3.10.2 GNUTLS=gnutls-3.8.13
mkdir -p "$O" "$P"
(cd "$SRC" && shasum -a 256 -c SHA256SUMS >/dev/null) || { echo "the sources in $SRC don't match SHA256SUMS"; exit 1; }

# (the linker's flags in CC too: GMP tries its compiler without LDFLAGS)
X="--target=$T --sysroot=$S -resource-dir=$RD -rtlib=compiler-rt --unwindlib=libunwind -fuse-ld=lld -Wno-unused-command-line-argument"
export CC="$L/clang $X" CXX="$L/clang++ $X" CFLAGS="-O2 -fPIC" CXXFLAGS="-O2 -fPIC" LDFLAGS=
export LD=$(PATH=$L:/opt/homebrew/bin:$PATH command -v ld.lld) # (libtool must see a linker that makes ELF, or it makes no shared library)
export AR=$L/llvm-ar RANLIB=$L/llvm-ranlib STRIP=$L/llvm-strip NM=$L/llvm-nm
export CC_FOR_BUILD="$(xcrun -f clang) -isysroot $(xcrun --sdk macosx --show-sdk-path)"
# (configure must not find Homebrew's libraries, which are this Mac's)
export PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR=$P/lib/pkgconfig

run() { # log, command...: quiet, the log's end if it fails
  local log=$O/$1.log; shift
  "$@" >"$log" 2>&1 || { tail -30 "$log"; echo "failed: $*"; exit 1; }
}
unpack() { [ -d "$O/$1" ] || tar -C "$O" -xf "$SRC/$2"; cd "$O/$1"; }

if [ ! -f "$P/lib/libgmp.a" ]; then
  unpack $GMP $GMP.tar.xz
  run gmp-configure ./configure --host=$T --prefix="$P" --enable-static --disable-shared --with-pic ${GMP_FLAGS---disable-assembly}
  run gmp-make make -j"$J"
  run gmp-install make install
fi
if [ ! -f "$P/lib/libhogweed.a" ]; then
  unpack $NETTLE $NETTLE.tar.gz
  run nettle-configure ./configure --host=$T --prefix="$P" --libdir="$P/lib" --enable-static --disable-shared --enable-pic \
    --disable-documentation --disable-openssl ${NETTLE_FLAGS---disable-assembler} \
    --with-include-path="$P/include" --with-lib-path="$P/lib"
  run nettle-make make -j"$J"
  run nettle-install make install
fi
if [ ! -f "$O/$GNUTLS/lib/.libs/libgnutls.so" ]; then
  unpack $GNUTLS $GNUTLS.tar.xz
  # ChaCha20-Poly1305 first, where servers let the client choose: translated,
  # it is three times as fast as AES-GCM, whose instructions a web view has no
  # equivalent of (tests/guest/tlsbench.c). And no hand-written AES for the same
  # reason: what GnuTLS picks for this CPU is slower than nettle's C.
  python3 - lib/priority.c <<'PY'
import sys
s = open(sys.argv[1]).read()
a = "GNUTLS_CIPHER_AES_256_GCM, GNUTLS_CIPHER_CHACHA20_POLY1305,\n\tGNUTLS_CIPHER_AES_256_CCM,\n"
assert s.count(a) >= 1
s = s.replace(a, "GNUTLS_CIPHER_CHACHA20_POLY1305, GNUTLS_CIPHER_AES_256_GCM,\n\tGNUTLS_CIPHER_AES_256_CCM,\n", 1)
open(sys.argv[1], "w").write(s)
PY
  run gnutls-configure ./configure --host=$T --prefix=/usr --disable-static --enable-shared \
    --with-included-libtasn1 --with-included-unistring --without-p11-kit --without-tpm --without-tpm2 --without-idn \
    --without-brotli --without-zstd --without-zlib --disable-doc --disable-tests --disable-tools --disable-cxx --disable-libdane --disable-nls \
    --disable-guile --disable-hardware-acceleration --with-default-trust-store-file=/etc/ssl/certs/ca-certificates.crt --with-system-priority-file=/etc/gnutls/config \
    NETTLE_CFLAGS="-I$P/include" NETTLE_LIBS="-L$P/lib -lnettle" \
    HOGWEED_CFLAGS="-I$P/include" HOGWEED_LIBS="-L$P/lib -lhogweed -lnettle -lgmp" \
    GMP_CFLAGS="-I$P/include" GMP_LIBS="-L$P/lib -lgmp" # (its version script keeps GMP's and nettle's symbols inside)
  run gnutls-make make -j"$J"
fi

# The library, its headers, and nothing that says where they were built.
mkdir -p "$DEST/lib" "$DEST/include/gnutls"
cp "$O/$GNUTLS"/lib/includes/gnutls/*.h "$DEST/include/gnutls/"
real=$(readlink "$O/$GNUTLS/lib/.libs/libgnutls.so")
cp "$O/$GNUTLS/lib/.libs/$real" "$DEST/lib/$real"
"$L/llvm-strip" --strip-unneeded "$DEST/lib/$real"
ln -sf "$real" "$DEST/lib/libgnutls.so.30"
ln -sf "$real" "$DEST/lib/libgnutls.so"
ls -l "$DEST/lib/" | grep gnutls
