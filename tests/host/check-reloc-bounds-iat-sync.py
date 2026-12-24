#!/usr/bin/env python3
"""reloc-bounds-iat-sync: the DIR64 loop in the IAT sync stays inside the relocation directory.

Compiles the loop as it stands in build/ntdll-unix/virtual_ios.c and runs it on an image copy that ends at a
PROT_NONE page (a split pool's hole): a directory with no real relocations (Katawa Shoujo's exe, 0x78 bytes)
must not read on into the hole, and a normal directory must get the same fixups with the checks on and off.
"""
import pathlib, subprocess, sys, tempfile

SRC = pathlib.Path(__file__).resolve().parents[2] / "build/ntdll-unix/virtual_ios.c"
s = SRC.read_text(errors="replace")
start = s.index("if (snap_reloc_rva && snap_reloc_size && snap_reloc_delta)   /* ml-erE034: snapshot */")
end = s.index('ERR("iOS JIT IAT sync: re-applied', start)
body = s[start:end]
body = body[:body.rindex("if (dir64_count)")] + "result = dir64_count;\n}"

C = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
static int on; static int ios_reloc_bounds_on(void) { return on; }
static char *ios_jit_rx_base_global, *ios_jit_rw_base_global;
#define IMG 0x30000
#define DIR 0x1f000
int main(int argc, char **argv)
{
    int bad = atoi(argv[1]), result = -1; on = atoi(argv[2]);
    char *m = mmap(0, IMG + 0x100000, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    mprotect(m, IMG, PROT_READ | PROT_WRITE);
    ios_jit_rx_base_global = ios_jit_rw_base_global = m;
    uint64_t snap_img_base = 0x140000000ull; char *snap_jit = m; intptr_t snap_reloc_delta = 0x8006000;
    unsigned snap_reloc_rva = DIR, snap_reloc_size = bad ? 0x78 : 0x18;
    uintptr_t pe_start = 0x140000000ull, pe_end = pe_start + IMG; size_t off = 0x3000, size = 0x1000;
    unsigned *h = (unsigned *)(m + DIR); unsigned short *e = (unsigned short *)(h + 2);
    if (bad) { h[0] = 0xd5be0000u; h[1] = 0x59612807u; }
    else { h[0] = 0x3000; h[1] = 0x10; e[0] = 0xa000; e[1] = 0xa010; e[2] = 0; e[3] = 0xa020;
           h[4] = 0x4000; h[5] = 8;
           for (int i = 0; i < 3; i++) *(uint64_t *)(m + 0x3000 + 16 * i) = snap_img_base + 0x100 * i; }
    BODY
    uint64_t sum = 0; for (int i = 0; i < 0x200; i++) sum = sum * 31 + ((uint64_t *)(m + 0x3000))[i];
    printf("%d %llx\n", result, (unsigned long long)sum); return 0;
}
"""

fails = 0
def check(name, ok):
    global fails
    print(("PASS " if ok else "FAIL ") + name); fails += not ok

with tempfile.TemporaryDirectory() as d:
    c, exe = pathlib.Path(d, "t.c"), pathlib.Path(d, "t")
    c.write_text(C.replace("BODY", body))
    subprocess.run(["cc", "-O1", "-w", "-o", str(exe), str(c)], check=True)
    run = lambda *a: subprocess.run([str(exe), *map(str, a)], capture_output=True, text=True)
    off_bad, on_bad, off_ok, on_ok = run(1, 0), run(1, 1), run(0, 0), run(0, 1)
    check("off: a directory without relocations reads into the hole (the crash)", off_bad.returncode < 0)
    check("on: the same directory stops at its end", on_bad.returncode == 0)
    check("a normal directory gets its 3 fixups", on_ok.stdout.startswith("3 "))
    check("a normal directory gives the same result on and off", on_ok.stdout == off_ok.stdout and on_ok.returncode == 0)
sys.exit(1 if fails else 0)
