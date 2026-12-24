#!/usr/bin/env bash
# [web-window] Build Madeira's own webview2loader.dll for x64 (ARM64EC) and 32-bit programs into app/Madeira/webwindow/,
# a bundle folder of its own: nothing looks in it unless env.MADEIRA_WEB_WINDOW = 1 (WineProcessBridge.m).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${ROOT:-$(cd "$here/../.." && pwd)}"
bin="${LLVM_MINGW_BIN:-$(find "$root/toolchains" -maxdepth 2 -type d -path '*/llvm-mingw-*/bin' 2>/dev/null | head -n 1 || true)}"
out="${1:-$root/app/Madeira/webwindow}"
[[ -x "$bin/arm64ec-w64-mingw32-clang++" ]] || { echo "webwindow: llvm-mingw not found; run tools/build/setup-llvm-mingw.sh first" >&2; exit 1; }
for pair in arm64ec:arm64ec-windows i686:i386-windows; do
    cc="$bin/${pair%%:*}-w64-mingw32-clang++"
    dll="$out/${pair#*:}/webview2loader.dll"
    mkdir -p "$(dirname "$dll")"
    "$cc" -std=c++17 -O2 -Wall -Wno-unknown-pragmas -static -shared -s -o "$dll" \
        "$here/madeira_webview2.cpp" "$here/madeira_webview2.def" -lws2_32 -lole32 -luser32 -lgdi32 -luuid
    # Wine takes a DLL as its own ("builtin") by this text in the DOS stub.
    printf 'Wine builtin DLL\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0' | dd of="$dll" bs=1 seek=64 conv=notrunc 2>/dev/null
    names="$("$bin/llvm-readobj" --coff-exports "$dll" | sed -n 's/^ *Name: //p' | grep -c 'WebView2\|CompareBrowserVersions' || true)"
    [[ "$names" -ge 5 ]] || { echo "webwindow: $dll exports $names of the 5 loader functions" >&2; exit 1; }
    echo "-> ${dll#"$root"/}"
done
