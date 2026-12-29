#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
#
# (dock-start-helper) Build start_helper.c as a small x86-64 GUI program without a C runtime and write it, as base64,
# into app/Madeira/DockStartProgram.swift (between the start-helper marks). Only needed after start_helper.c changes:
# the result is part of the Swift file, so an app build needs no extra step.
# LLVM_MINGW=<dir with x86_64-w64-mingw32-clang> overrides the toolchain. OUT=<file> also keeps the .exe.
# --check: build, change nothing, and fail when the Swift file holds another program (same toolchain version needed).
set -eu
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$DIR/../.." && pwd)"
MINGW="${LLVM_MINGW:-$REPO_ROOT/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin}"
CC="$MINGW/x86_64-w64-mingw32-clang"
[ -x "$CC" ] || { echo "missing cross compiler: $CC (set LLVM_MINGW)" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
"$CC" -std=c11 -Os -Wall -Wextra -Werror -ffreestanding -fno-builtin -fno-stack-protector -mno-stack-arg-probe \
    -nostdlib -mwindows -Wl,--entry=start -Wl,--strip-all -Wl,--no-insert-timestamp \
    -o "$TMP/start-helper.exe" "$DIR/start_helper.c" -lkernel32
[ -z "${OUT:-}" ] || cp "$TMP/start-helper.exe" "$OUT"

python3 -I - "$TMP/start-helper.exe" "$REPO_ROOT/app/Madeira/DockStartProgram.swift" "${1:-}" <<'PY'
import base64, re, sys
exe, swift, mode = open(sys.argv[1], 'rb').read(), sys.argv[2], sys.argv[3]
text = open(swift, encoding='utf-8').read()
code = base64.b64encode(exe).decode()
rows = '\n'.join('        ' + code[i:i + 116] for i in range(0, len(code), 116))
new, count = re.subn(r'(// start-helper begin\n.*?"""\n).*?(\n        """.*?// start-helper end)',
                     lambda m: m.group(1) + rows + m.group(2), text, flags=re.S)
if count != 1: sys.exit('start-helper marks not found in ' + swift)
if mode == '--check':
    sys.exit(0 if new == text else 'DockStartProgram.swift holds another program than start_helper.c builds')
open(swift, 'w', encoding='utf-8').write(new)
print(f'start-helper.exe: {len(exe)} bytes -> {swift}')
PY
