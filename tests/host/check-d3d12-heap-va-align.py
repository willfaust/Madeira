#!/usr/bin/env python3
"""d3d12-heap-va-align: the padding arithmetic of madeira_d3d12.c, and that every heap is made in one place."""
import pathlib, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
src = (root / "madeira-d3d12/src/pe/madeira_d3d12.c").read_text(encoding="utf-8")
region = src.split("/* heap-va-pad-test:begin")[1].split("*/", 1)[1].split("/* heap-va-pad-test:end */")[0]
code = "#include <stdint.h>\n#include <assert.h>\ntypedef uint64_t UINT64;\n" + region + """
int main(void) {
    UINT64 b;
    assert(mad_heap_va_align_for(0, 4u << 20) == 0 && mad_heap_va_align_for(3, 4u << 20) == 0);
    assert(mad_heap_va_align_for(1, 0) == 0 && mad_heap_va_align_for(2, 4096) == 0);
    assert(mad_heap_va_align_for(1, 65536) == 65536 && mad_heap_va_align_for(1, 4u << 20) == 65536);
    assert(mad_heap_va_align_for(2, 65536) == 65536 && mad_heap_va_align_for(2, 4u << 20) == 4u << 20);
    assert(mad_heap_va_align_for(2, 64u << 20) == 4u << 20);
    for (b = 0x1500000000; b < 0x1500000000 + (8u << 20); b += 16384) {
        assert(!((b + mad_va_pad(b, 65536)) & 65535) && mad_va_pad(b, 65536) < 65536);
        assert(!((b + mad_va_pad(b, 4u << 20)) & ((4u << 20) - 1)) && mad_va_pad(b, 4u << 20) < 4u << 20);
    }
    return 0;
}
"""
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d) / "t.c"; p.write_text(code)
    subprocess.run(["cc", "-Wall", "-Werror", "-o", d + "/t", str(p)], check=True)
    subprocess.run([d + "/t"], check=True)
assert src.count("h->mtl = MTLDevice_newPlacementHeap(") == 1 and src.count("mad_memheap_make(") == 3
assert "AtOffset(ph->mtl, &ti, poff)" not in src and "AtOffset(ph->mtl, &info, poff)" not in src
print("PASS: d3d12-heap-va-align")
