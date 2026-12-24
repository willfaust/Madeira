#!/usr/bin/env python3
"""vmode-session-size: the size a session starts with stays in the virtual monitor's
mode list while another mode is programmed. Compiles the real list function from
build/win32u-unix/sysparams_ios.c with small stand-ins and reads the list back."""
import pathlib, re, shutil, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
src = (ROOT / "build/win32u-unix/sysparams_ios.c").read_text(encoding="utf-8", errors="replace")
cat = (ROOT / "build/tools/gen-config-catalog.py").read_text(encoding="utf-8")
fails = 0


def check(name, ok, extra=""):
    global fails
    fails += not ok
    print(("PASS " if ok else "FAIL ") + name + ((": " + extra) if extra and not ok else ""))


def cut(start, end):
    a = src.index(start)
    return src[a:src.index(end, a) + len(end)]


cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
if not cc:
    print("SKIP no C compiler")
    sys.exit(0)

table = cut("static const struct { short w, h; } ios_standard_modes[] =", "\n};\n")
helper = cut("static int ios_vmode_session_size_enabled(void)", "\n}\n") \
    if "ios_vmode_session_size_enabled(void)" in src else ""
body = cut("static BOOL ios_mode_at_index( UINT index, int *w, int *h )", "\n}\n")
prog = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef int BOOL; typedef unsigned int UINT; typedef long long INT64;
#define TRUE 1
#define FALSE 0
#define ARRAY_SIZE(x) (sizeof(x)/sizeof((x)[0]))
static int ios_screen_cur_w, ios_screen_cur_h, ios_screen_def_w, ios_screen_def_h;
static void ios_screen_size( int *w, int *h ) { *w = ios_screen_cur_w; *h = ios_screen_cur_h; }
""" + table + helper + "\n" + body + r"""
int main( int c, char **v )
{
    int w, h; UINT i;
    ios_screen_def_w = atoi(v[1]); ios_screen_def_h = atoi(v[2]);
    ios_screen_cur_w = atoi(v[3]); ios_screen_cur_h = atoi(v[4]);
    for (i = 0; i < 200 && ios_mode_at_index( i, &w, &h ); i++) printf( "%dx%d ", w, h );
    return 0;
}
"""
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / "t.c").write_text(prog)
    r = subprocess.run([cc, "-Wall", "-Werror", "-o", str(d / "t"), str(d / "t.c")], capture_output=True, text=True)
    check("the list function compiles on its own", r.returncode == 0, r.stderr[:400])
    if r.returncode:
        sys.exit(1)

    def modes(deflt, cur, switch):
        env = {} if switch is None else {"MADEIRA_VMODE_SESSION_SIZE": switch}
        out = subprocess.run([str(d / "t"), *map(str, deflt), *map(str, cur)], env=env, capture_output=True, text=True)
        return out.stdout.split()

    re0 = ((1152, 800), (1280, 720))        # Resident Evil 0, iPad, build 231 log
    off, on = modes(*re0, None), modes(*re0, "1")
    check("off: 1152x800 is gone once 1280x720 is set (the bug)", "1152x800" not in off)
    check("on: 1152x800 stays listed", on.count("1152x800") == 1, " ".join(on))
    check("on: listed last, every other index unchanged", on == off + ["1152x800"], " ".join(on))
    check("0 is the same as unset", modes(*re0, "0") == off)
    bf = modes((1408, 648), (800, 600), "1")  # Battlefront II (2005), iPhone, 209 log
    check("on: 1408x648 stays listed at 800x600", bf.count("1408x648") == 1 and bf[-1] == "1408x648", " ".join(bf))
    for deflt in ((1152, 800), (1280, 720), (1024, 768), (1408, 648)):
        check("on: nothing changes at the session size %dx%d" % deflt,
              modes(deflt, deflt, "1") == modes(deflt, deflt, None))
    std = modes((1280, 720), (800, 600), "1")
    check("on: a standard session size is not listed twice", std.count("1280x720") == 1, " ".join(std))
    check("on: no size is listed twice", all(len(m) == len(set(m)) for m in (on, bf, std)))

row = re.search(r'OVERLAY\["env\.MADEIRA_VMODE_SESSION_SIZE"\] = \{.*?\}\n', cat, re.S)
check("catalog row: off by default, on for its two games", bool(row) and '"default": "0"' in row.group(0)
      and '"testDefault": "1"' in row.group(0) and "exe:re0hd.exe steam:339340" in row.group(0)
      and "exe:BattlefrontII.exe steam:6060" in row.group(0))
print("%d failed" % fails)
sys.exit(1 if fails else 0)
