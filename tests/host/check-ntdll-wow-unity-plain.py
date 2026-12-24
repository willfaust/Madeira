#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""wow-unity-plain: which image names count as a Mono runtime, with and without env.MADEIRA_WOW_UNITY_PLAIN = 1."""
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
cut = part(src, "static int ios_wow_image_named(", "/* Called for every image mapping: notice")
fn = part(src, "static void ios_wow_note_image(", "    if (!(w = ios_wow_live_slot_for_addr")
code = '''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned short WCHAR; typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
struct ios_wow_window { int x; };
static const char *seen;
''' + cut + fn.replace("struct ios_wow_window *w;", "") + '''    seen = what; (void)base;
}
int main( int argc, char **argv )
{
    WCHAR b[128]; UNICODE_STRING s; int i, n;
    for (i = 1; i < argc; i++)
    {
        for (n = 0; argv[i][n]; n++) b[n] = (unsigned char)argv[i][n];
        s.Buffer = b; s.Length = n * 2; seen = NULL;
        ios_wow_note_image( b, &s ); putchar( seen ? 'y' : 'n' );
    }
    return 0;
}'''
names = ("C:\\w\\libmono-2.0-x86.dll", "C:\\g\\Mono-2.0-BDWGC.dll", "C:\\g\\mono.dll", "C:\\g\\notmono.dll", "mono.dll", "x.dll")
for env, want in (({}, "ynnnnn"), ({"MADEIRA_WOW_UNITY_PLAIN": "0"}, "ynnnnn"), ({"MADEIRA_WOW_UNITY_PLAIN": "1"}, "yyynyn")):
    rc, out = run(code, env, names)
    check(f"runtimes with {env or 'the line unset'}", rc == 0 and out == want, (rc, out))

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
