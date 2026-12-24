#!/usr/bin/env python3
"""pool-code-foreground: the folder test, the hold and the cut/merge of free code buffers in virtual_ios.c."""
import pathlib, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
src = (root / "build/ntdll-unix/virtual_ios.c").read_text(encoding="utf-8")
def region(name): return src.split("/* %s:begin" % name)[1].split("*/", 1)[1].split("/* %s:end */" % name)[0]
code = """#include <assert.h>
#include <stddef.h>
#include <string.h>
#include <time.h>
typedef unsigned short WCHAR;
struct ios_tail_carve { size_t off, size; int free; time_t freed_at; void *peb; int retired, fg; };
static int ios_tail_carve_in_low( size_t off ) { return off >= 0x40000000; }
""" + region("pool-code-policy-test") + region("pool-carve-merge-test") + """
static int in(const char *path, const char *folder) {
    WCHAR w[256]; size_t n = strlen(path), i;
    for (i = 0; i < n; i++) w[i] = (unsigned char)path[i];
    return ios_pool_path_in_folder(w, n, folder, ios_pool_game_folder_len(folder));
}
int main(void) {
    struct ios_tail_carve c[8]; unsigned n, i, mb = 1u << 20;
    assert(in("c:\\\\Games\\\\FAR CRY 3\\\\bin\\\\farcry3.exe", "C:\\\\Games\\\\Far Cry 3\\\\"));
    assert(!in("C:\\\\Games\\\\Far Cry 3 Blood Dragon\\\\a.exe", "C:\\\\Games\\\\Far Cry 3"));
    assert(!in("C:\\\\Launcher\\\\a.exe", "C:\\\\Games\\\\Far Cry 3"));
    assert(!ios_pool_game_folder_len("C:\\\\") && !ios_pool_game_folder_len("") && !ios_pool_game_folder_len(NULL));
    assert(ios_pool_fg_held(1, 1, 100, 219) && !ios_pool_fg_held(1, 1, 100, 220));
    assert(!ios_pool_fg_held(0, 1, 100, 101) && !ios_pool_fg_held(1, 0, 100, 101));
    memset(c, 0, sizeof c); n = 1; c[0].off = 0; c[0].size = 128 * mb; c[0].free = 1;
    i = ios_tail_carve_cut(c, &n, 8, 0, 16 * mb);
    assert(i == 1 && n == 2 && c[1].off == 112 * mb && c[1].size == 16 * mb && c[0].size == 112 * mb);
    c[1].free = 0; c[1].free = 1; c[1].freed_at = 5;
    i = ios_tail_carves_merge(c, &n, 1);
    assert(n == 1 && i == 0 && c[0].off == 0 && c[0].size == 128 * mb);
    i = ios_tail_carve_cut(c, &n, 1, 0, 16 * mb); assert(i == 0 && n == 1 && c[0].size == 128 * mb);   /* the table is full */
    c[1] = c[0]; c[1].off = 128 * mb; c[1].retired = 1; n = 2;
    ios_tail_carves_merge(c, &n, 0); assert(n == 2);   /* a dead process's buffer waits */
    return 0;
}
"""
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d) / "t.c"; p.write_text(code)
    subprocess.run(["cc", "-Wall", "-Werror", "-Wno-unused-function", "-o", d + "/t", str(p)], check=True)
    subprocess.run([d + "/t"], check=True)
for f in ("Library.swift", "MadeiraDock.swift", "WineProcessBridge.m"):
    assert "MADEIRA_GAME_FOLDER" in (root / "app/Madeira" / f).read_text(encoding="utf-8"), f
print("PASS: pool-code-foreground")
