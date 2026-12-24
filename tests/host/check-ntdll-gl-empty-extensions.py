#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""gl-empty-extensions: the answer without an OpenGL backend, and that the call number is still glGetString's."""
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


import re
src = (root / "build/ntdll-unix/virtual_ios.c").read_text()
cut = part(src, "#define IOS_GL_UNIX_GLGETSTRING", "static unixlib_entry_t ios_stub_unix_call_table[IOS_STUB_TABLE_SIZE];")
code = '''#include <stdio.h>
#include <stdlib.h>
typedef int NTSTATUS; typedef struct { int WowTebOffset; } TEB; static TEB teb; static TEB *NtCurrentTeb( void ) { return &teb; }
#define STATUS_SUCCESS 0
static NTSTATUS ios_stub_unix_call( void *a ) { return 7; }
#define dprintf(...) ((void)0)
''' + cut + '''
int main( void )
{
    struct ios_gl_get_string_params p = { 0, 0x1f03, 0 }, q = { 0, 0x1f00, 0 }, r = p;
    int a = ios_gl_stub_get_string( &p ), b = ios_gl_stub_get_string( &q ), c;
    teb.WowTebOffset = 0x2000; c = ios_gl_stub_get_string( &r );
    printf( "%d%c %d%c %d%c", a, p.ret ? 'e' : '-', b, q.ret ? 'e' : '-', c, r.ret ? 'e' : '-' );
    return 0;
}'''
for env, want in (({}, "7- 7- 7-"), ({"MADEIRA_GL_EMPTY_EXTENSIONS": "0"}, "7- 7- 7-"), ({"MADEIRA_GL_EMPTY_EXTENSIONS": "1"}, "0e 7- 7-")):
    rc, out = run(code, env)
    check(f"extension list, vendor, 32-bit caller with {env or 'the line unset'}", rc == 0 and out == want, (rc, out))
hdr = root / "wine/dlls/opengl32/unixlib.h"
if hdr.is_file():
    names = re.findall(r"^\s*(\w+)", part(hdr.read_text(), "enum unix_funcs", "};").split("{", 1)[1], re.M)
    n = int(re.search(r"#define IOS_GL_UNIX_GLGETSTRING (\d+)", src).group(1))
    check("the number is unix_glGetString's in wine/dlls/opengl32/unixlib.h", names.index("unix_glGetString") == n, names.index("unix_glGetString"))

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
