#!/bin/bash
# GPL-3.0-or-later WITH the Madeira Converter Exception, version 1.
# metalcl-ios: MetalCL's Windows side for x64 programs (ARM64X: native ARM64 +
# ARM64EC), as MetalCL's scripts/build-wine-module.sh builds it for arm64 Wine:
# metalcl.dll (marked as a Wine builtin, so the loader binds its unix side) and
# the opencl.dll forwarder. No i386 files: Madeira binds no 32-bit table.
#   build/metalcl-ios/build-pe.sh METALCL_SOURCE      (llvm-mingw on PATH)
set -euo pipefail
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
M="$(cd "${1:?usage: build-pe.sh METALCL_SOURCE}" && pwd)"
OUT="$R/app/Madeira/opencl/arm64ec-windows"
G="$(mktemp -d)"
mkdir -p "$OUT"
python3 -I "$M/tools/gen/gen_wine.py" --xml "$M/tools/gen/cl.xml" --icd "$M/vendor/opencl-headers/CL/cl_icd.h" \
    --out "$G" "$M"/src/core/runtime/*.mm >/dev/null
cc="arm64ec-w64-mingw32-clang -marm64x"
$cc -shared -O2 -Wall -Wno-nullability-completeness -I"$M/vendor/opencl-headers" -I"$M/include" -I"$G" -I"$M/src/wine/pe" \
    -o "$OUT/metalcl.dll" "$M/src/wine/pe/metalcl.c" "$M/src/wine/pe/direct3d.c" "$G/pe.gen.c" "$G/metalcl.def" -lntdll
printf 'int __stdcall DllMain(void *i, unsigned int r, void *p) { return 1; }\n' > "$G/opencl.c"
arm64ec-w64-mingw32-windres -O res "$M/src/wine/rc/opencl.rc" -o "$G/opencl.res"
$cc -shared -O2 -o "$OUT/opencl.dll" "$G/opencl.c" "$G/opencl.res" "$G/opencl.def" -Wl,--entry,DllMain -lkernel32
python3 -I - "$OUT/metalcl.dll" <<'PY'
import struct, sys
with open(sys.argv[1], "r+b") as f:
    h = f.read(64)
    assert h[:2] == b"MZ" and struct.unpack_from("<I", h, 60)[0] >= 96, "no room for the builtin signature"
    f.seek(64); f.write(b"Wine builtin DLL".ljust(32, b"\0"))
PY
rm -rf "$G"
ls -l "$OUT"
