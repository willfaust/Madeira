#!/bin/bash
# The Mac test runner's network helper: out/nethost (see nethost.c). The app
# compiles net_host.c itself and links Network.framework.
set -euo pipefail
cd -P "$(dirname "$0")"
OUT=../../out
mkdir -p "$OUT"
xcrun --sdk macosx clang -O2 -Wall -Wextra -o "$OUT/nethost" net_host.c nethost.c -framework Network
[ "${1:-}" != ios ] || xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -O2 -Wall -Wextra -c net_host.c -o "$OUT/net_host.ios.o"
