#!/bin/bash
# The app links two Rust static libraries, libmadeira_rppairing.a and libmadeira_xodus.a. Each one carries
# its own copy of the Rust standard library, so the link fails on names both define (first seen:
# "duplicate symbol: rust_eh_personality" and "std::panicking::EMPTY_PANIC" with ld64.lld).
# This gives libmadeira_xodus.a's copies of the shared names a private suffix. Each library then keeps
# using its own copy, as before; only the names change. The madeira_xodus_* entry points are never renamed.
# rust_eh_personality, the function Rust's unwind tables point to, is made weak instead of renamed, so the
# link keeps one copy for both libraries (the same toolchain builds both). Apple's linker encodes at most
# three such functions per binary, and the app already has C++'s, Objective-C's and Rust's; with a renamed
# fourth it stops: "Too many personality routines for compact unwind to encode".
# Uses the llvm-nm/llvm-objcopy that ship with the Rust toolchain (llvm-tools), so they read the
# library's LLVM version.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="${1:-$REPO_ROOT/app/Madeira/libmadeira_xodus.a}"
OTHER="${2:-$REPO_ROOT/app/Madeira/libmadeira_rppairing.a}"
[[ -s "$OTHER" ]] || { echo "dedupe-std: $OTHER missing, nothing to do"; exit 0; }
TOOLS="$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | sed -n 's/^host: //p')/bin"
[[ -x "$TOOLS/llvm-objcopy" ]] || rustup component add llvm-tools
MAP="$(mktemp)"; trap 'rm -f "$MAP"' EXIT
comm -12 <("$TOOLS/llvm-nm" -g --defined-only -j "$OTHER" 2>/dev/null | sort -u) \
         <("$TOOLS/llvm-nm" -g --defined-only -j "$LIB" 2>/dev/null | sort -u) |
    grep -v -e '^_madeira_' -e '^_rust_eh_personality$' -e '^$' | awk '{print $1" "$1"$madeira_xodus"}' > "$MAP" || true
echo "dedupe-std: renaming $(wc -l < "$MAP") names in $(basename "$LIB")"
[[ -s "$MAP" ]] && "$TOOLS/llvm-objcopy" --redefine-syms="$MAP" "$LIB"
"$TOOLS/llvm-objcopy" --weaken-symbol=_rust_eh_personality "$LIB"
left=$(comm -12 <("$TOOLS/llvm-nm" -g --defined-only -j "$OTHER" 2>/dev/null | sort -u) <("$TOOLS/llvm-nm" -g --defined-only -j "$LIB" 2>/dev/null | sort -u) | grep -c . || true)
# Besides _rust_eh_personality, names left in both are in LLVM bitcode members (compiler_builtins), which objcopy cannot rename; the app link
# loads one copy of each of those, so they do not clash (the link is the check).
echo "dedupe-std: names left in both (rust_eh_personality and bitcode members, not renamed): $left"
