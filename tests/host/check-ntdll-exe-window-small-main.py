#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""exe-window-small-main: only the named program's first mapping may take the window, at the window's own base."""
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
m = part(src, "NTSTATUS virtual_map_module( HANDLE mapping,", "\n}\n")
check("the request is set for one mapping and taken back", m.index("ios_exe_win_small_main_request = small_main") < m.index("status = virtual_map_image(") < m.index("ios_exe_win_small_main_request = 0;"))
check("a named, relocatable 64-bit program under 64 MB only", all(x in m for x in ("small_main && *small_main", "< 64u * 1024u * 1024u", "IMAGE_FILE_MACHINE_AMD64", "IMAGE_FILE_DLL | IMAGE_FILE_RELOCS_STRIPPED", "ios_image_file_is( &pe_mapping->nt_name, small_main )")))
c = part(src, "static int ios_exe_win_claim( const void *addr, size_t size )", "\n}\n")
check("the claim asks for the window's own base", "ios_exe_win_small_main_request && a == ios_exe_win_base && !ios_exe_win_resource_request" in c)

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
