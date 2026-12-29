#!/usr/bin/env python3
"""fps-count-moltenvk: compiles the counting code of WiniosGL.m as C and plays presents through it.
Usage: check-fps-count-moltenvk.py [repo] (needs a C compiler, $CC or cc)."""
import os, pathlib, re, subprocess, sys, tempfile
repo = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2])
gl = (repo / "app/Madeira/Winios/WiniosGL.m").read_text()
code = gl[gl.index("static _Atomic uint64_t vk_present_count;"):gl.index("uint64_t madeira_frame_count(void)")]
surf = (repo / "build/win32u-unix/vulkan_surface_ios.c").read_text()
present = re.search(r"static void ios_vulkan_surface_present\(.*?\n\}\n", surf, re.S).group(0)
src = r'''
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static int marks;
static void madeira_frame_mark(const void *l) { (void)l; marks++; }
static void madeira_game_pause_gate(void) { }
''' + code + r'''
typedef void *HDC;
struct client_surface { int x; };
struct ios_vulkan_client_surface { struct client_surface client; void *layer; };
''' + present + r'''
int main(int argc, char **argv) {
    struct ios_vulkan_client_surface vk = { {0}, &vk }, gl = { {0}, NULL };
    int n = atoi(argv[2]);
    if (!strcmp(argv[1], "moltenvk")) for (int i = 0; i < n; i++) ios_vulkan_surface_present(&vk.client, 0);
    else if (!strcmp(argv[1], "gl")) for (int i = 0; i < n; i++) ios_vulkan_surface_present(&gl.client, 0);
    else if (!strcmp(argv[1], "kk")) for (int i = 0; i < n; i++) { madeira_vk_frame_presented(&vk); ios_vulkan_surface_present(&vk.client, 0); }
    else if (!strcmp(argv[1], "kk-late")) for (int i = 0; i < n; i++) { ios_vulkan_surface_present(&vk.client, 0); if (i % 5 == 4) for (int k = 0; k < 5; k++) madeira_vk_frame_presented(&vk); }
    else { for (int i = 0; i < 500; i++) { madeira_vk_frame_presented(&vk); ios_vulkan_surface_present(&vk.client, 0); }
           atomic_store(&vk_present_count, 0); for (int i = 0; i < n; i++) ios_vulkan_surface_present(&vk.client, 0); }
    (void)argc; printf("%llu %d\n", (unsigned long long)vk_present_count, marks);
}
'''
bad = 0
def check(name, args, ok, env=None):
    global bad
    n = int(subprocess.run([exe, *args], env={**os.environ, **(env or {})}, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, text=True).stdout.split()[0])
    good = ok(n); bad += not good; print("ok  " if good else "FAIL", name, n)
with tempfile.TemporaryDirectory() as d:
    c = pathlib.Path(d) / "t.c"; c.write_text(src); exe = d + "/t"
    subprocess.run([os.environ.get("CC", "cc"), "-Wall", "-Werror", "-Wno-unknown-attributes", "-Wno-tautological-pointer-compare", "-Wno-pointer-bool-conversion", "-Wno-address", "-o", exe, str(c)], check=True)
    check("MoltenVK: every frame counted", ["moltenvk", "1000"], lambda n: n == 1000)
    check("KosmicKrisp: no frame counted twice", ["kk", "1000"], lambda n: n == 1000)
    check("KosmicKrisp reporting late: at most the first few twice", ["kk-late", "1000"], lambda n: 1000 <= n <= 1005)
    check("MoltenVK game after a KosmicKrisp game: at most a second lost", ["after", "1000"], lambda n: 900 <= n <= 1000)
    check("an OpenGL window adds nothing", ["gl", "1000"], lambda n: n == 0)
    check("off with MADEIRA_FPS_COUNT_VK = 0", ["moltenvk", "1000"], lambda n: n == 0, {"MADEIRA_FPS_COUNT_VK": "0"})
print("FAILED" if bad else "PASS"); sys.exit(bool(bad))
