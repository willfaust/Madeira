#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Opt-in D3D12 split-swap heap backing (madeira.cfg heap-backing = 2); no device.

Verifies in madeira-d3d12/src/pe/madeira_d3d12.c:
1. Policy region compiles cleanly (-Wall -Werror) and enforces aliasing safety:
   - heap-backing 0/1 (and unknown modes): never split-swap (default 1 unchanged)
   - heap-backing 2: flags & 0x1000 (D3D12_HEAP_FLAG_CREATE_NOT_ZEROED) or
     size > 32 MB stay on MTLHeap so transient aliasing heaps remain coherent
   - heap-backing 2: flags == 0 DEFAULT heaps <= 32 MB use split-swap (0 MTLHeap)
   - UPLOAD / READBACK heaps and zero-sized heaps never split-swap
   - placed DEFAULT buffers >= placed-buffer-swap-kb (default 256 KB, floor 64 KB,
     0 = off) without RT/DS flags route to VirtualAlloc + shared no-copy Metal storage
2. Static lifecycle and accounting checks confirm balanced counters across
   device_CreateHeap, memheap_Release, mad_create_resource_ex, res_Release, and
   mad_acct_report, and preserve the existing ml1145 / reserved-swap paths.
3. Synthetic multi-heap workload replay exercises a transient 128 MB aliasing heap
   alongside static 16 MB asset heaps and verifies wired MTLHeap reduction without
   touching the transient heap.
"""
import pathlib, shutil, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
SRC_PATH = ROOT / "madeira-d3d12/src/pe/madeira_d3d12.c"
src = SRC_PATH.read_text(encoding="utf-8")

ok = True


def check(label, cond):
    global ok
    print(("ok   " if cond else "FAIL ") + label)
    ok = ok and bool(cond)


# 1. Extract testable C policy region
marker_begin = "/* heap-backing-2-test:begin"
marker_end = "/* heap-backing-2-test:end */"
check("policy region markers exist in madeira_d3d12.c", marker_begin in src and marker_end in src)
if not ok:
    print("FAILED (missing heap-backing-2 implementation)")
    sys.exit(1)

region = src.split(marker_begin, 1)[1].split("*/", 1)[1].split(marker_end, 1)[0]

# 2. Static lifecycle and accounting checks
check("struct mad_memheap has split_swap field", "int split_swap;" in src)
check("struct mad_resource has own_placed field", "int own_placed;" in src)
check("device_CreateHeap defaults heap-backing to 1", 'mad_cfg_int_pe("heap-backing", 1)' in src)
check("device_CreateHeap checks mad_heap_uses_split_swap",
      "mad_heap_uses_split_swap(backing, desc->Properties.Type, desc->SizeInBytes, desc->Flags)" in src)
check("memheap_Release decrements g_split_swap_heaps/bytes",
      "if (h->split_swap)" in src and "InterlockedDecrement(&g_split_swap_heaps);" in src)
check("mad_create_resource_ex handles ph->split_swap placed buffer swap",
      "if (!r->buffer && ph && ph->split_swap && heap_type == D3D12_HEAP_TYPE_DEFAULT &&" in src
      and "mad_placed_buf_should_swap(info.length, (unsigned)desc->Flags, mad_placed_swap_min())" in src)
check("placed-buffer-swap cleans up on Metal refusal and increments g_plswap_*",
      "r->own_placed = 1;" in src and "g_plswap_bytes" in src and "VirtualFree(mem, 0, MEM_RELEASE);" in src)
check("res_Release decrements g_plswap_bytes/n for own_placed",
      "if (r->own_placed)" in src and "InterlockedDecrement(&g_plswap_n);" in src)
check("mad_acct_report logs heap-backing=2 telemetry",
      "[madeira-d3d12] heap-backing=2:" in src)

# 3. Compile real C policy region + unit assertions + synthetic multi-heap replay
cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
if not cc:
    print("SKIP: no host C compiler")
    sys.exit(0 if ok else 1)

harness = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
typedef uint64_t UINT64;
""" + region + r"""

int main(void) {
    /* Backing 0, 1, and unknown values must never split-swap */
    assert(mad_heap_uses_split_swap(0, 1, 16ull << 20, 0) == 0);
    assert(mad_heap_uses_split_swap(1, 1, 16ull << 20, 0) == 0);
    assert(mad_heap_uses_split_swap(3, 1, 16ull << 20, 0) == 0);

    /* Backing 2 heap classification */
    assert(mad_heap_uses_split_swap(2, 1, 16ull << 20, 0) == 1);
    assert(mad_heap_uses_split_swap(2, 1, 32ull << 20, 0) == 1);
    assert(mad_heap_uses_split_swap(2, 1, (32ull << 20) + 65536u, 0) == 0);
    assert(mad_heap_uses_split_swap(2, 1, 64ull << 20, 0) == 0);
    assert(mad_heap_uses_split_swap(2, 1, 128ull << 20, 0x1000u) == 0);
    assert(mad_heap_uses_split_swap(2, 1, 16ull << 20, 0x1000u) == 0);
    assert(mad_heap_uses_split_swap(2, 2, 16ull << 20, 0) == 0);
    assert(mad_heap_uses_split_swap(2, 3, 16ull << 20, 0) == 0);
    assert(mad_heap_uses_split_swap(2, 1, 0, 0) == 0);

    /* Threshold calculation */
    assert(mad_placed_swap_min_bytes(-1) == (256ull << 10));
    assert(mad_placed_swap_min_bytes(0) == 0);
    assert(mad_placed_swap_min_bytes(16) == (64ull << 10));
    assert(mad_placed_swap_min_bytes(64) == (64ull << 10));
    assert(mad_placed_swap_min_bytes(256) == (256ull << 10));
    assert(mad_placed_swap_min_bytes(1024) == (1024ull << 10));

    /* Placed buffer swap policy */
    UINT64 minb = mad_placed_swap_min_bytes(-1);
    assert(mad_placed_buf_should_swap(256ull << 10, 0, minb) == 1);
    assert(mad_placed_buf_should_swap(256ull << 10, 0x4u, minb) == 1);
    assert(mad_placed_buf_should_swap(256ull << 10, 0x1u, minb) == 0);
    assert(mad_placed_buf_should_swap(256ull << 10, 0x2u, minb) == 0);
    assert(mad_placed_buf_should_swap((256ull << 10) - 1, 0, minb) == 0);
    assert(mad_placed_buf_should_swap(16ull << 20, 0, 0) == 0);

    /* Synthetic workload: 1 transient 128 MB aliasing heap (0x1000) + 100 static 16 MB asset heaps */
    UINT64 stock_mheap = (128ull << 20) + 100ull * (16ull << 20);
    UINT64 s2_mheap = 0, s2_split = 0, s2_swapped = 0, s2_priv = 0;
    if (mad_heap_uses_split_swap(2, 1, 128ull << 20, 0x1000u)) s2_split += 128ull << 20;
    else s2_mheap += 128ull << 20;
    for (int i = 0; i < 100; i++) {
        if (mad_heap_uses_split_swap(2, 1, 16ull << 20, 0)) {
            s2_split += 16ull << 20;
            /* Per 16 MB asset heap: two 4 MB mesh buffers + one 64 KB constant buffer */
            for (int j = 0; j < 2; j++) {
                UINT64 sz = 4ull << 20;
                if (mad_placed_buf_should_swap(sz, 0, minb)) s2_swapped += sz;
                else s2_priv += sz;
            }
            if (mad_placed_buf_should_swap(64ull << 10, 0, minb)) s2_swapped += 64ull << 10;
            else s2_priv += 64ull << 10;
        } else {
            s2_mheap += 16ull << 20;
        }
    }
    assert(stock_mheap == (1728ull << 20));
    assert(s2_mheap == (128ull << 20));
    assert(s2_split == (1600ull << 20));
    assert(s2_swapped == (800ull << 20));
    assert(s2_priv == (6400ull << 10));
    return 0;
}
"""

with tempfile.TemporaryDirectory() as td:
    cfile = pathlib.Path(td) / "test_hb2.c"
    exe = pathlib.Path(td) / "test_hb2"
    cfile.write_text(harness, encoding="utf-8")
    subprocess.run([cc, "-Wall", "-Werror", "-O2", "-o", str(exe), str(cfile)], check=True)
    subprocess.run([str(exe)], check=True)
    check("C unit assertions and synthetic workload replay pass", True)

print("PASS: d3d12-heap-backing-2" if ok else "FAILED: d3d12-heap-backing-2")
sys.exit(0 if ok else 1)
