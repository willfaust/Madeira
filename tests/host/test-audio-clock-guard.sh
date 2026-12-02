#!/bin/sh
# Host test for build/ntdll-unix/audio_clock_guard.h -- the arithmetic behind the
# audio clock and the ring. These are the three places where a uint64 wrap used
# to turn an impossible ordering into a plausible-looking number:
#
#   the mixer    read frames the writer had not produced yet  -> audio backtracked
#   padding      reported the ring as FULL                    -> client stalled
#   GetPosition  could step backwards between two clocks      -> engine rewound
#
# Compiled and run on the host; the header has no Apple or Wine dependency.
set -eu
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CC="${CC:-/usr/bin/clang}"
SRC="$R/tests/host/test-audio-clock-guard.c"
BIN="${TMPDIR:-/tmp}/madeira-audio-clock-guard"
"$CC" -std=c11 -Wall -Wextra -Werror -O2 -o "$BIN" "$SRC"
"$BIN"
