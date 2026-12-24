#!/bin/sh
# Host test for build/ntdll-unix/audio_clock_guard.h (Upstream Madeira #655, TimmyTurner51).
set -eu
R="$(cd "$(dirname "$0")/../.." && pwd)"
CC="${CC:-/usr/bin/clang}"
SRC="$R/tests/host/test-audio-clock-guard.c"
BIN="${TMPDIR:-/tmp}/madeira-audio-clock-guard"
"$CC" -std=c11 -Wall -Wextra -Werror -O2 -o "$BIN" "$SRC"
"$BIN"
