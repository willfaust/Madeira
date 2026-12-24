#!/usr/bin/env bash
# [web-window] The Windows side under a computer's own Wine (x86-64), against the app's real server and wire.
# Needs: wine and wineserver on PATH (or WINE_BIN), swiftc, llvm-mingw (LLVM_MINGW_BIN), a display (Xvfb is started
# when DISPLAY is unset), and optionally LOADER = Microsoft's WebView2Loader.dll, put beside the program as a real
# program has it, to show that webview2loader=b picks ours.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
: "${LLVM_MINGW_BIN:?set LLVM_MINGW_BIN to the bin folder of llvm-mingw}"
[[ -n "${WINE_BIN:-}" ]] && PATH="$WINE_BIN:$PATH"
work="$(mktemp -d)"
xvfb= browser=
cleanup() { env WINEPREFIX="$work/prefix" wineserver -k 2>/dev/null || true; [[ -n "$browser" ]] && kill "$browser" 2>/dev/null; [[ -n "$xvfb" ]] && kill "$xvfb" 2>/dev/null; rm -rf "$work"; }
trap cleanup EXIT
if [[ -z "${DISPLAY:-}" ]]; then Xvfb :87 -screen 0 1000x700x24 >/dev/null 2>&1 & xvfb=$!; export DISPLAY=:87; sleep 1; fi

cxx="$LLVM_MINGW_BIN/x86_64-w64-mingw32-clang++"
mkdir -p "$work/ours/x86_64-windows" "$work/app"
"$cxx" -std=c++17 -O1 -Wall -Wno-unknown-pragmas -static -shared -s -o "$work/ours/x86_64-windows/webview2loader.dll" \
    "$here/../madeira_webview2.cpp" "$here/../madeira_webview2.def" -lws2_32 -lole32 -luser32 -lgdi32 -luuid
printf 'Wine builtin DLL\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0' | dd of="$work/ours/x86_64-windows/webview2loader.dll" bs=1 seek=64 conv=notrunc 2>/dev/null
"$cxx" -std=c++17 -O1 -Wno-unknown-pragmas -static -s -o "$work/app/program.exe" "$here/program.cpp" -lole32 -luser32 -luuid
[[ -n "${LOADER:-}" ]] && cp "$LOADER" "$work/app/WebView2Loader.dll"
mkdir -p "$work/swift" && cp "$here/browser.swift" "$work/swift/main.swift"
swiftc -o "$work/browser" "$work/swift/main.swift" "$root/app/Madeira/WebWindowCore.swift"

mkfifo "$work/in"
"$work/browser" < "$work/in" > "$work/browser.log" & browser=$!
exec 9> "$work/in"
for _ in $(seq 50); do grep -q ^KEY "$work/browser.log" && break; sleep 0.1; done
port="$(sed -n 's/^PORT //p' "$work/browser.log")" key="$(sed -n 's/^KEY //p' "$work/browser.log")"

if [[ -n "${PREFIX_TEMPLATE:-}" ]]; then cp -a "$PREFIX_TEMPLATE" "$work/prefix"; fi
w() { env -i PATH="$PATH" HOME="$work" DISPLAY="$DISPLAY" WINEPREFIX="$work/prefix" WINEDEBUG="${WINEDEBUG:--all}" WINEDLLPATH="$work/ours" "$@"; }
[[ -d "$work/prefix" ]] || w WINEDLLOVERRIDES='mscoree,mshtml=' wineboot -i >/dev/null 2>&1
failed=0
expect() { local want=$1 name=$2; shift 2; local got=0; "$@" > "$work/out" 2> "$work/err" || got=$?
    sed 's/^/    /' "$work/out"; grep web-window "$work/err" | sed 's/^/    log: /' || true
    if [[ $got == "$want" ]]; then echo "ok: $name"; else echo "FAIL: $name (exit $got, wanted $want)"; failed=1; fi; }
on=(WINEDLLOVERRIDES=webview2loader=b MADEIRA_WEB_WINDOW_PORT="$port" MADEIRA_WEB_WINDOW_KEY="$key")
expect 0 "a program's whole visit" w "${on[@]}" wine "$work/app/program.exe"
grep "GOT bounds" "$work/browser.log" | sed 's/^/    /'
grep -c "GOT close" "$work/browser.log" | sed 's/^/    closes: /'
expect 4 "a wrong key opens nothing" w "${on[@]:0:2}" MADEIRA_WEB_WINDOW_KEY=wrong wine "$work/app/program.exe"
expect 3 "no port in the environment: no WebView2, as on a computer without it" w WINEDLLOVERRIDES=webview2loader=b wine "$work/app/program.exe"
( sleep 4; kill "$browser" ) &
expect 0 "the app goes away: the program is told" w "${on[@]}" PROGRAM_WAITS=1 wine "$work/app/program.exe"
browser=
if grep -h "$key\|example.test\|session" "$work/err"; then echo "FAIL: the program's log holds page contents"; failed=1; else echo "ok: no key, address or cookie in the program's log"; fi
exit $failed
