#!/usr/bin/env python3
"""reserved-swap (madeira.cfg d3d12-reserved-swap = 1); no device.

madeira-d3d12/src/pe/madeira_d3d12.c: with d3d12-tiled-resources = 1, reserved
buffers of 4 MB or more get file-backed storage and a DEFAULT heap gets its
Metal memory at the first placement. This test

  * checks statically that the key defaults to 0 and needs d3d12-tiled-resources,
    that only mad_create_reserved asks for the storage, and that the old
    default-buffer-swap condition is unchanged;
  * cuts mad_memheap_back and the tile count out of the source, runs them on the
    host with stand-ins and checks the heap life cycle and the counts.

The runtime part is skipped when no host C compiler is found.
"""
import pathlib, shutil, subprocess, sys, tempfile

R = pathlib.Path(__file__).resolve().parents[2]
SRC = (R / "madeira-d3d12/src/pe/madeira_d3d12.c").read_text()
ok = True


def check(what, cond):
    global ok
    print(("ok   " if cond else "FAIL ") + what)
    ok = ok and bool(cond)


def cut(start):
    i = SRC.index(start)
    depth = 0
    for k in range(SRC.index("{", i), len(SRC)):
        depth += {"{": 1, "}": -1}.get(SRC[k], 0)
        if depth == 0:
            return SRC[i:k + 1]
    raise SystemExit("unbalanced " + start)


on = cut("static int mad_reserved_swap_on(void) {")
check("d3d12-reserved-swap defaults to 0", 'mad_cfg_int_pe("d3d12-reserved-swap", 0) > 0' in on)
check("does nothing without d3d12-tiled-resources", "v = v && mad_tiled_on();" in on)
check("only mad_create_reserved creates with reserved = 1",
      SRC.count("mad_create_resource_ex(d, D3D12_HEAP_TYPE_DEFAULT, desc, riid, out, NULL, 0, 1);") == 1 and
      "return mad_create_resource_ex(d, heap_type, desc, riid, out, ph, poff, 0);" in SRC and
      SRC.count("mad_create_resource_ex(") == 4)
flat = " ".join(SRC.split())
check("the storage: a reserved buffer of 4 MB or more, or default-buffer-swap exactly as before",
      "if (!r->buffer && !ph && heap_type == D3D12_HEAP_TYPE_DEFAULT && ((reserved && info.length >= MAD_RESERVED_SWAP_MIN && "
      "mad_reserved_swap_on()) || /* reserved-swap-1 */ (mad_defswap_mode() && info.length >= g_defswap_min && "
      "!(desc->Flags & (D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET | D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL)) && "
      "(mad_defswap_mode() >= 2 || !(desc->Flags & D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS)) && "
      "mad_defswap_room(info.length)))) {" in flat)
create = cut("static HRESULT STDMETHODCALLTYPE device_CreateHeap(ID3D12Device *This")
check("a heap waits for its first placement only with the key; without it the old code runs",
      "desc->SizeInBytes && mad_reserved_swap_on()) {" in create and "h->lazy = 1;" in create and
      "} else if (backing && desc->Properties.Type == D3D12_HEAP_TYPE_DEFAULT && desc->SizeInBytes) {" in create)
ex = cut("static HRESULT mad_create_resource_ex(struct mad_device *d, D3D12_HEAP_TYPE heap_type,\n"
         "                                      const D3D12_RESOURCE_DESC *desc, REFIID riid, void **out,\n"
         "                                      struct mad_memheap *ph, UINT64 poff, int reserved) {")
check("the heap is backed before anything reads ph->mtl",
      0 < ex.index("mad_memheap_back(d, ph);") < ex.index("ph->mtl"))

cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
if not cc:
    print("SKIP: no host C compiler")
    sys.exit(0 if ok else 1)
update = cut("static void STDMETHODCALLTYPE queue_UpdateTileMappings(ID3D12CommandQueue *This")
i = update.index("if (mad_reserved_swap_on()) {")
count = update[i:update.index("n = InterlockedIncrement(&g_tile_updates);")]
C = r'''
#include <stdio.h>
#include <stdlib.h>
typedef unsigned int UINT; typedef unsigned long long UINT64; typedef long long LONG64; typedef int LONG; typedef int SRWLOCK; typedef unsigned long long obj_handle_t;
#define WMTResourceStorageModePrivate 0
enum { D3D12_TILE_RANGE_FLAG_NONE = 0, D3D12_TILE_RANGE_FLAG_NULL = 1, D3D12_TILE_RANGE_FLAG_SKIP = 2, D3D12_TILE_RANGE_FLAG_REUSE_SINGLE_TILE = 4 };
struct mad_device { obj_handle_t mtl_device; };
struct mad_memheap { struct { UINT64 SizeInBytes; } desc; obj_handle_t mtl; LONG lazy; SRWLOCK pl_lock; unsigned serial; };
static LONG g_lazy_heaps; static LONG64 g_lazy_heap_bytes, g_mheap_bytes, g_tiles_mapped, g_tiles_unmapped;
static int made, resident, held, refuse;
static void AcquireSRWLockExclusive(SRWLOCK *l) { if (*l) abort(); *l = 1; held++; }
static void ReleaseSRWLockExclusive(SRWLOCK *l) { if (!*l) abort(); *l = 0; held--; }
static LONG InterlockedIncrement(LONG *p) { return ++*p; }
static LONG InterlockedDecrement(LONG *p) { return --*p; }
static LONG InterlockedExchange(LONG *p, LONG v) { LONG o = *p; *p = v; return o; }
static LONG64 InterlockedExchangeAdd64(LONG64 *p, LONG64 v) { LONG64 o = *p; *p += v; return o; }
static obj_handle_t MTLDevice_newPlacementHeap(obj_handle_t d, UINT64 n, int o) { (void)d; (void)n; (void)o; made++; return refuse ? 0 : 77; }
static void mad_resident(struct mad_device *d, obj_handle_t h) { (void)d; if (h != 77) abort(); resident++; }
#define d3d12_log(...) ((void)0)
static int mad_reserved_swap_on(void) { return 1; }
/* d3d12-heap-va-align off: the heap is made as large as the application asked */
static void mad_memheap_make(struct mad_device *d, struct mad_memheap *h) {
    h->mtl = MTLDevice_newPlacementHeap(d->mtl_device, h->desc.SizeInBytes, WMTResourceStorageModePrivate);
    if (h->mtl) { mad_resident(d, h->mtl); InterlockedExchangeAdd64(&g_mheap_bytes, (LONG64)h->desc.SizeInBytes); }
}
@BACK@
static void tiles(UINT nrange, const UINT *rflags, const UINT *counts) {
    @COUNT@
}
#define T(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); return 1; } } while (0)
int main(void) {
    struct mad_device d = { 1 };
    struct mad_memheap h = { { 16ull << 20 }, 0, 1, 0, 7 };
    UINT f[4] = { 0, 1, 2, 4 }, n[4] = { 10, 20, 30, 40 };
    g_lazy_heaps = 1; g_lazy_heap_bytes = 16ll << 20;
    mad_memheap_back(&d, &h);
    T(made == 1 && resident == 1 && h.mtl == 77 && !h.lazy && !held);
    T(!g_lazy_heaps && !g_lazy_heap_bytes && g_mheap_bytes == 16ll << 20);
    mad_memheap_back(&d, &h);   /* a second thread that waited for the lock */
    T(made == 1 && resident == 1 && g_mheap_bytes == 16ll << 20);
    h.mtl = 0; h.lazy = 1; g_lazy_heaps = 1; g_lazy_heap_bytes = 16ll << 20; refuse = 1;
    mad_memheap_back(&d, &h);   /* refused: once, and nothing is counted as backed */
    T(made == 2 && resident == 1 && !h.mtl && !h.lazy && !g_lazy_heaps && !g_lazy_heap_bytes && g_mheap_bytes == 16ll << 20);
    tiles(4, f, n);
    T(g_tiles_mapped == 11 && g_tiles_unmapped == 20);
    tiles(3, NULL, NULL);       /* no flags: mapped; no counts: one tile a range */
    T(g_tiles_mapped == 14 && g_tiles_unmapped == 20);
    puts("ok   heap life cycle and tile counts");
    return 0;
}
'''.replace("@BACK@", cut("static void mad_memheap_back(struct mad_device *d, struct mad_memheap *h) {")).replace("@COUNT@", count)
with tempfile.TemporaryDirectory() as t:
    c = pathlib.Path(t) / "t.c"
    c.write_text(C)
    subprocess.run([cc, "-w", "-o", str(c.with_suffix("")), str(c)], check=True)
    ok = subprocess.run([str(c.with_suffix(""))]).returncode == 0 and ok
print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
