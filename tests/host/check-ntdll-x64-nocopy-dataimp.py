#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""x64-nocopy-dataimp: the table of images run without a pool copy, and where it is used."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
ok = True


def check(what, cond, detail=""):
    global ok
    print(("ok   " if cond else "FAIL ") + what + (("\n     " + str(detail)[:1500]) if detail and not cond else ""))
    ok = ok and bool(cond)


def part(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


def run(code, env=None, args=()):
    """Compile with warnings as errors, run, return (exit code, output)."""
    cc = shutil.which("cc") or shutil.which("clang")
    if not cc:
        sys.exit("no C compiler")
    with tempfile.TemporaryDirectory() as tmp:
        c, exe = Path(tmp) / "t.c", Path(tmp) / "t"
        c.write_text(code)
        r = subprocess.run([cc, "-std=gnu11", "-O1", "-Wall", "-Werror", "-Wno-unused-function", "-Wno-unused-variable", "-o", str(exe), str(c)], capture_output=True, text=True)
        if r.returncode:
            return 99, r.stderr
        r = subprocess.run([str(exe), *args], capture_output=True, text=True, env={**{k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}, **(env or {})})
        return r.returncode, r.stdout + r.stderr


src = (root / "build/ntdll-unix/virtual_ios.c").read_text()
cut = part(src, "#define IOS_X64_NOCOPY_MAX 128", "/* ml1244: bind an x64 importer's DATA imports")
rc, out = run('''#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
''' + cut + '''
int main( void )
{
    uintptr_t pe; size_t sz; int i;
    if (ios_x64_nocopy_find( 0x10000, 0x10008, &pe, &sz )) return 1;
    for (i = 1; i <= 200; i++) ios_x64_nocopy_note( i * 0x10000ul, 0x8000 );   /* more than fit: the rest is left out */
    if (!ios_x64_nocopy_find( 0x20010, 0x20018, &pe, &sz ) || pe != 0x20000 || sz != 0x8000) return 2;
    if (ios_x64_nocopy_find( 0x27ff8, 0x28008, &pe, &sz ) || ios_x64_nocopy_find( 129 * 0x10000ul, 129 * 0x10000ul + 8, &pe, &sz )) return 3;
    ios_x64_nocopy_forget( 0x20000 );
    if (ios_x64_nocopy_find( 0x20010, 0x20018, &pe, &sz )) return 4;
    ios_x64_nocopy_note( 0x9990000, 0x1000 );
    return ios_x64_nocopy_find( 0x9990000, 0x9990008, &pe, &sz ) ? 0 : 5;
}''')
check("noted, found by range, forgotten, slot used again", rc == 0, (rc, out))
b = part(src, "static void ios_x64_iat_bind_live_data( char *base, size_t size )", "\n}\n")
check("the binder takes an unmapped importer only with the line on", "else if (!ios_x64_nocopy_dataimp_enabled() || !ios_x64_nocopy_find( rs, re, &pe, &pe_size )) return;" in b)
check("noted at mapping and forgotten at unmapping, both only with the line on",
      src.count("if (ios_x64_nocopy_dataimp_enabled()) ios_x64_nocopy_note(") == 1 and src.count("ios_x64_nocopy_dataimp_enabled()) ios_x64_nocopy_forget(") == 1)

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
