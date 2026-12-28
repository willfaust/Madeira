#!/usr/bin/env python3
"""reg-system32-view: system32's i386 reg.exe shows the 64-bit registry, syswow64's keeps the 32-bit one."""
import os, re, sys
R = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
s = open(os.path.join(R, "wine/programs/reg/reg.c")).read()
m = open(os.path.join(R, "app/Madeira/WineProcessBridge.m")).read()
f = []
def check(ok, what):
    print(("PASS " if ok else "FAIL ") + what)
    if not ok: f.append(what)
check('"reg.exe"' in m[m.find("x86Tools[] ="):][:700], "the app still links the i386 reg.exe into system32")
check("K32GetMappedFileNameW(" in s and r'L"\\system32\\reg.exe"' in s, "the mapped file decides")
check(len(r"\system32\reg.exe") == 17 and "len > 17 && !wcsicmp(file + len - 17," in s, "the name's length is right")
check('L"MADEIRA_REG_SYSTEM32_VIEW"' in s, "the off switch is there")
i = s.find("argvW = add_system32_view(")
check(0 < i < s.find("if (op == REG_ADD)") and "op != REG_IMPORT" in s[i-40:i], "added before the operations, import left out")
sys.exit(1 if f else 0)
