#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""kill-reap: who is asked for before the program dies, and what is never torn down."""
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


src = (root / "build/ntdll-unix/process_ios.c").read_text()
f = part(src, "    /* kill-reap. ", "    return ret;\n}")
order = ["if (handle && handle != NtCurrentProcess())", "reap[0] == '1' && !reap[1]", "reap_peb = pbi.PebBaseAddress;", "SERVER_START_REQ( terminate_process )", "SERVER_END_REQ;",
         "if (reap_peb && !ret && !self && reap_peb != NtCurrentTeb()->Peb)", "if (!ios_exe_win_owned_by( reap_peb ) && ios_end_child_process_async(", "    if (self)\n"]
pos = [f.find(x) for x in order]
check("asked before the kill, only with the line on; torn down after a successful one; never the fixed-base program", -1 not in pos and pos == sorted(pos), pos)

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
