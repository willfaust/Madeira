#!/bin/bash
# WineMetalGL's core for iOS, from its official release, pinned by SHA-256:
#   gl/libwinemetalgl.dylib  the "wmgl" OpenGL backend of build/win32u-unix/opengl_ios.c
#   licenses/WineMetalGL-*   its licence (LGPL-3.0-or-later) and its third-party licences
# The package holds a device and a simulator build; the bundle takes the device
# one. WINEMETALGL_SDK=iphonesimulator stages the other, for a simulator build
# of the app. See docs/WINEMETALGL.md.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VERSION=4.9.1
SHA=4c0dc3de0ba9bb56774a9dfd1c0ab0ad4ae5db2b1fc284c5075510b2ffff5c20
NAME="winemetalgl-$VERSION-ios-core"
SDK="${WINEMETALGL_SDK:-iphoneos}"
ARCHIVE="$ROOT/toolchains/$NAME.tar.gz"
WORK="$ROOT/toolchains/winemetalgl"
OUT="$ROOT/app/Madeira/gl"
LICENSES="$ROOT/app/Madeira/licenses"

case "$SDK" in
  iphoneos|iphonesimulator) ;;
  *) echo "WINEMETALGL_SDK is iphoneos or iphonesimulator, not $SDK" >&2; exit 2 ;;
esac
mkdir -p "$(dirname "$ARCHIVE")"
if [ ! -f "$ARCHIVE" ]; then
    curl -fL --retry 2 \
        "https://github.com/metalsharp/WineMetalGL/releases/download/winemetalgl-$VERSION/$NAME.tar.gz" \
        -o "$ARCHIVE.part"
    mv "$ARCHIVE.part" "$ARCHIVE"
fi
printf '%s  %s\n' "$SHA" "$ARCHIVE" | shasum -a 256 -c -

rm -rf "$WORK"
mkdir -p "$WORK"
tar -xzf "$ARCHIVE" -C "$WORK" --strip-components=1
# The package lists its own files; a damaged or incomplete one stops here.
(cd "$WORK" && shasum -a 256 -c SHA256SUMS >/dev/null)

mkdir -p "$OUT" "$LICENSES"
cp "$WORK/lib/$SDK/libwinemetalgl.dylib" "$OUT/libwinemetalgl.dylib"
echo "$NAME ($SDK)" > "$OUT/libwinemetalgl.version"
rm -f "$LICENSES"/WineMetalGL-*
cp "$WORK/LICENSE" "$LICENSES/WineMetalGL-LGPL-3.0.txt"
for text in "$WORK"/LICENSES/*; do
    cp "$text" "$LICENSES/WineMetalGL-$(basename "$text")"
done
echo "WineMetalGL $VERSION ($SDK) verified and staged in $OUT"
