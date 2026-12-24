#!/usr/bin/env python3
"""short-map-hold-walk-2: the 4 GB hold is recognised without a second config line.

Compiles ios_short_map_hold_intact as it stands in virtual_ios.c against a mock mach_vm_region that reports
the hold the way iOS does: 32 PROT_NONE entries of 128 MB.
"""
import os, pathlib, subprocess, sys, tempfile

SRC = pathlib.Path(__file__).resolve().parents[2] / "build/ntdll-unix/virtual_ios.c"
s = SRC.read_text(errors="replace")
a = s.index("static int ios_short_map_hold_intact( ULONG_PTR base )")
func = s[a:s.index("\n}\n", a) + 3]

C = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
typedef uintptr_t ULONG_PTR; typedef uint64_t mach_vm_address_t, mach_vm_size_t; typedef unsigned mach_msg_type_number_t, mach_port_t;
typedef struct { int protection, max_protection; } vm_region_basic_info_data_64_t; typedef int *vm_region_info_t;
#define dprintf(...) ((void)0)
#define VM_REGION_BASIC_INFO_COUNT_64 9
#define VM_REGION_BASIC_INFO_64 9
#define MACH_PORT_NULL 0
#define KERN_SUCCESS 0
#define VM_PROT_NONE 0
#define IOS_WOW_WINDOW_SIZE 0x100000000ull
#define BASE 0x7000000000ull
#define CHUNK 0x8000000ull
static int mach_task_self(void) { return 0; }
static int mode;   /* 0: whole hold, 1: a gap, 2: a live page */
static int mach_vm_region(int t, mach_vm_address_t *a, mach_vm_size_t *size, int f, vm_region_info_t i, unsigned *c, mach_port_t *o)
{
    uint64_t n = (*a - BASE) / CHUNK;
    if (mode == 1 && n == 5) n = 6;
    *a = BASE + n * CHUNK; *size = CHUNK; i[0] = (mode == 2 && n == 9) ? 3 : 0; i[1] = 7;
    return 0;
}
FUNC
int main(int argc, char **argv) { mode = atoi(argv[1]); printf("%d", ios_short_map_hold_intact(BASE)); return 0; }
"""
fail = 0
with tempfile.TemporaryDirectory() as d:
    src, exe = os.path.join(d, "t.c"), os.path.join(d, "t")
    pathlib.Path(src).write_text(C.replace("FUNC", func))
    subprocess.run(["cc", "-Wall", "-Wno-unused-variable", src, "-o", exe], check=True)

    def run(name, mode, value, want):
        global fail
        env = {k: v for k, v in os.environ.items() if k != "MADEIRA_SHORT_MAP_HOLD_WALK"}
        if value is not None: env["MADEIRA_SHORT_MAP_HOLD_WALK"] = value
        ok = subprocess.run([exe, str(mode)], env=env, capture_output=True, text=True).stdout == want
        print(("PASS " if ok else "FAIL ") + name)
        fail += not ok

    run("no second line: the whole hold is taken", 0, None, "1")
    run("= 1: the whole hold is taken", 0, "1", "1")
    run("= 0: the old test refuses it", 0, "0", "0")
    run("a gap is refused", 1, None, "0")
    run("a live page is refused", 2, None, "0")
sys.exit(1 if fail else 0)
