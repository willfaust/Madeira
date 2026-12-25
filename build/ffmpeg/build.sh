#!/bin/bash
# Cross-compile a minimal, LGPL-only FFmpeg as static libraries for iOS arm64.
# Output prefix: toolchains/ffmpeg-ios/ (headers for build/ntdll-unix/build.sh),
# and the four archives copied to app/Madeira/ for the app target's link.
#
# Consumer: winegstreamer's unix side on this port,
# build/ntdll-unix/winegstreamer_unixlib_ios.c (+ wg_parser_av_ios.c), compiled
# into libntdll_unix.a. Upstream Wine implements that unix side with GStreamer,
# which does not exist on iOS.
#
#   - libavcodec: the WMA-family decoders behind the Windows WMA decoder
#     MFT/DMO (wmav1, wmav2, wmapro, wmalossless, xma1, xma2), which FAudio
#     uses for xWMA/XMA voices; MPEG-1 layer I/II/III and plain PCM decoders
#     for the wg_parser.
#   - libavcodec, soft-video (MADEIRA_WG_SOFT_VIDEO, wg_parser_av_ios.c):
#     the video decoders Apple's VideoToolbox does not have -- wmv1, wmv2,
#     wmv3 and vc1 (Windows Media Video 7/8/9 and VC-1, the usual ASF/WMV game
#     video), msmpeg4v1-v3 (older ASF files), mpeg1video and mpeg2video
#     (MPEG-1/2 system streams of older DirectShow titles) -- decoded in
#     software.
#   - libavformat: the wg_parser's demuxers -- mp3, wav and mov (MP4/MOV/M4A);
#     soft-video adds asf (ASF/WMV/WMA), mpegps (.mpg) and mpegvideo (raw
#     .m1v/.m2v) -- and the mpegaudio parser the mp3 demuxer selects, plus the
#     mpegvideo and vc1 parsers the new demuxers ask for. No protocols: the
#     parser reads through its own AVIOContext (the PE read thread's pull
#     protocol), never a URL. No muxers.
#   - libswresample, libavutil.
#
# Deliberately NO H.264, HEVC or AAC decoder or parser: those streams are
# decoded by Apple's VideoToolbox / AudioToolbox
# (build/ntdll-unix/wg_parser_apple_ios.c); mov's stsd/avcC/esds and stss
# already carry what a parser would add.
#
# LICENSING (THIRD-PARTY-NOTICES.md): configured --disable-gpl
# --disable-nonfree --disable-version3 and --disable-everything, then only the
# components above, all LGPL-2.1-or-later. Do not add a GPL, version3 or
# nonfree component here. The mov demuxer's optional zlib (compressed moov)
# stays disabled.
#
# --disable-asm: the C paths are enough for these decoders, and it keeps the
# archive identical in behaviour to the one the port was tested with.
#
# The source is the unmodified upstream release tarball, TRACKED in
# build/ffmpeg/src/ (as build/gnutls-ios/src/ tracks GnuTLS, GMP and nettle):
# it is the corresponding source of the archives the app links, and the build
# needs no network. It is checked against build/ffmpeg/src/SHA256SUMS before
# anything is extracted; a mismatch aborts. No patches are applied. The
# checksum is the one pinned when the tarball was downloaded from
# https://ffmpeg.org/releases/ffmpeg-7.1.5.tar.xz.
#
# Re-runnable: configure runs again only when the source checksum or configure arguments change
# (they are stamped into the build tree) or when --reconfigure is passed.
set -euo pipefail

BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$BUILD_DIR/../.." && pwd)"
SRC_DIR="$BUILD_DIR/src"
OBJ_DIR="$BUILD_DIR/obj"
PREFIX="$REPO_ROOT/toolchains/ffmpeg-ios"
APP_DIR="$REPO_ROOT/app/Madeira"

FFMPEG_VERSION=7.1.5
TARBALL="$SRC_DIR/ffmpeg-${FFMPEG_VERSION}.tar.xz"
BUILD="$OBJ_DIR/build-$FFMPEG_VERSION"

RECONFIGURE=0
for a in "$@"; do
    case "$a" in
        --reconfigure) RECONFIGURE=1 ;;
        *) echo "unknown option: $a" >&2; exit 2 ;;
    esac
done

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
JOBS=$(sysctl -n hw.ncpu)

# ------------------------------------------------------------------ verify
mkdir -p "$OBJ_DIR"
if [ ! -f "$TARBALL" ]; then
    echo "missing $TARBALL (it is tracked; is the checkout complete?)" >&2
    exit 1
fi
echo "=== verifying sha256 ==="
WANT=$(awk -v f="ffmpeg-${FFMPEG_VERSION}.tar.xz" '{ sub(/\r$/, "") } $2 == f { print $1 }' "$SRC_DIR/SHA256SUMS")
GOT=$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)
if [ -z "$WANT" ] || [ "$GOT" != "$WANT" ]; then
    echo "sha256 mismatch for $TARBALL" >&2
    echo "  expected ${WANT:-(no entry in $SRC_DIR/SHA256SUMS)}" >&2
    echo "  got      $GOT" >&2
    exit 1
fi
SRC="$OBJ_DIR/ffmpeg-${FFMPEG_VERSION}-${GOT}"
if [ ! -f "$SRC/.madeira-extracted" ]; then
    echo "=== extracting ffmpeg-$FFMPEG_VERSION ==="
    mkdir -p "$SRC"
    tar -C "$SRC" --strip-components=1 -xJf "$TARBALL"
    touch "$SRC/.madeira-extracted"
fi

# ------------------------------------------------------------------ configure
HOSTFLAGS="-arch arm64 -isysroot $SDK -miphoneos-version-min=17.0"
CONFIG_ARGS=(
    --prefix="$PREFIX"
    --enable-cross-compile
    --arch=aarch64
    --cpu=generic
    --target-os=darwin
    --sysroot="$SDK"
    --cc="$(xcrun -sdk iphoneos -f clang)"
    --cxx="$(xcrun -sdk iphoneos -f clang++)"
    --ar="$(xcrun -sdk iphoneos -f ar)"
    --ranlib="$(xcrun -sdk iphoneos -f ranlib)"
    --nm="$(xcrun -sdk iphoneos -f nm) -g"
    --strip="$(xcrun -sdk iphoneos -f strip)"
    "--extra-cflags=$HOSTFLAGS -fno-stack-protector -fvisibility=hidden -O2"
    "--extra-ldflags=$HOSTFLAGS"
    --disable-gpl
    --disable-nonfree
    --disable-version3
    --disable-everything
    --enable-decoder=wmav1,wmav2,wmapro,wmalossless,xma1,xma2
    --enable-decoder=mp1,mp2,mp3
    --enable-decoder=pcm_u8,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_f64le
    --enable-decoder=wmv1,wmv2,wmv3,vc1,msmpeg4v1,msmpeg4v2,msmpeg4v3,mpeg1video,mpeg2video
    --enable-demuxer=mp3,wav,mov
    --enable-demuxer=asf,mpegps,mpegvideo
    --enable-parser=mpegaudio
    --enable-parser=mpegvideo,vc1
    --disable-programs
    --disable-doc
    --disable-network
    --disable-avdevice
    --enable-avformat
    --disable-swscale
    --disable-avfilter
    --disable-postproc
    --enable-avcodec
    --enable-avutil
    --enable-swresample
    --disable-asm
    --disable-shared
    --enable-static
    --enable-pic
    --disable-iconv
    --disable-zlib
    --disable-bzlib
    --disable-lzma
    --disable-sdl2
    --disable-schannel
    --disable-securetransport
    --disable-audiotoolbox
    --disable-videotoolbox
    --disable-coreimage
    --disable-appkit
    --disable-avfoundation
    --disable-metal
    --disable-debug
)

mkdir -p "$BUILD"
STAMP="$BUILD/madeira-configure.args"
WANT_STAMP="$(printf '%s\n' "$GOT" "${CONFIG_ARGS[@]}")"
if [ $RECONFIGURE -eq 0 ] && [ -f "$BUILD/config.h" ] && [ "$(cat "$STAMP" 2>/dev/null)" != "$WANT_STAMP" ]; then
    echo "=== FFmpeg source or configure arguments changed: reconfiguring ==="
    RECONFIGURE=1
fi
if [ $RECONFIGURE -eq 1 ] || [ ! -f "$BUILD/config.h" ]; then
    echo "=== configuring ffmpeg-$FFMPEG_VERSION ==="
    cd "$BUILD"
    # A reconfigure over an old tree keeps stale objects of components that
    # are now disabled; start clean.
    [ ! -f Makefile ] || make distclean > /dev/null 2>&1
    "$SRC/configure" "${CONFIG_ARGS[@]}" > "$OBJ_DIR/configure.log" 2>&1 \
        || { echo "configure failed; see $OBJ_DIR/configure.log" >&2; exit 1; }
    printf '%s' "$WANT_STAMP" > "$STAMP"
fi

# ------------------------------------------------------------------ build
echo "=== building ==="
cd "$BUILD"
make -j"$JOBS" > "$OBJ_DIR/make.log" 2>&1 || { echo "make failed; see $OBJ_DIR/make.log" >&2; exit 1; }
make install >> "$OBJ_DIR/make.log" 2>&1

# ------------------------------------------------------------------ install
# The app target links these four from app/Madeira/ (ignored, like
# libntdll_unix.a), in dependency order avformat -> avcodec -> swresample ->
# avutil.
FFMPEG_LIBS=(libavformat libavcodec libswresample libavutil)
for lib in "${FFMPEG_LIBS[@]}"; do
    cp "$PREFIX/lib/$lib.a" "$APP_DIR/$lib.a"
done

echo
echo "=== ffmpeg $FFMPEG_VERSION installed (headers: $PREFIX/include) ==="
for lib in "${FFMPEG_LIBS[@]}"; do
    ls -la "$APP_DIR/$lib.a"
done
# FFmpeg 7.x keeps the per-component switches in config_components.h.
for kind in DECODER DEMUXER PARSER PROTOCOL MUXER; do
    printf '  %-9s %s\n' "$kind:" "$(grep "^#define CONFIG_.*_$kind 1" "$BUILD/config_components.h" \
        | sed "s/#define CONFIG_//; s/_$kind 1//" | tr 'A-Z\n' 'a-z ')"
done
