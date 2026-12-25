/* The GPU's copy of shared memory (DXMT_WASM: Wine as WebAssembly).
 *
 * There a buffer's CPU-visible memory and the memory Metal's buffer has are
 * two memories, in two processes. winemetal keeps them alike with help (see
 * winemetal.h): WMTMarkDirty says which bytes the CPU wrote, and they go with
 * the next commit; WMTWatchBuffer has a buffer's pages compared at each commit;
 * WMTReadback fetches what the GPU wrote. On one memory all three do nothing,
 * and this file's bookkeeping is compiled out.
 *
 *   descriptor heaps     written by the application's threads, a few of a
 *                        million at a time: mad_gc_desc, a bit for each 64
 *                        descriptors, sent by mad_gc_flush at each commit
 *   argument rings       written while a list is replayed: mad_gc_rings, the
 *                        slots the replay took, when it ends
 *   mapped resources     written by the application whenever it likes: watched
 *                        while they are mapped
 *   READBACK heaps       written by the GPU's copies: mad_gc_gpu_wrote notes
 *                        each with its command buffer, and mad_gc_fetch brings
 *                        them over when that has completed, before any fence
 *                        says so
 */
#ifndef MADEIRA_GPU_COPY_H
#define MADEIRA_GPU_COPY_H

#ifdef DXMT_WASM

#define MAD_GC_GRAIN 64u                                         /* descriptors a bit stands for */
#define MAD_GC_GRAIN_BYTES (MAD_GC_GRAIN * sizeof(struct mad_descriptor))
struct mad_gc_heap { volatile ULONG_PTR lo, hi; volatile LONG64 *bits; UINT words; volatile LONG any; };
static struct mad_gc_heap g_gc_heap[128];
static volatile LONG g_gc_heaps;                                 /* slots used so far */
static SRWLOCK g_gc_lock = SRWLOCK_INIT;                         /* adding and removing heaps; the copies below */

/* A shader-visible heap: its descriptors are in GPU-shared memory. */
static void mad_gc_heap_add(struct mad_heap *h) {
    SIZE_T bytes = (SIZE_T)(h->count ? h->count : 1) * sizeof(struct mad_descriptor);
    UINT words = (UINT)((bytes + MAD_GC_GRAIN_BYTES * 64 - 1) / (MAD_GC_GRAIN_BYTES * 64));
    LONG i;
    if (!h->cpu) return;
    AcquireSRWLockExclusive(&g_gc_lock);
    for (i = 0; i < g_gc_heaps && g_gc_heap[i].hi; i++) {}
    if (i < (LONG)(sizeof g_gc_heap / sizeof g_gc_heap[0])) {
        struct mad_gc_heap *g = &g_gc_heap[i];
        free((void *)g->bits);
        g->bits = calloc(words, sizeof *g->bits);
        if (g->bits) {
            g->words = words; g->any = 0; g->lo = (ULONG_PTR)h->cpu;
            InterlockedExchange64((volatile LONG64 *)&g->hi, (LONG64)((ULONG_PTR)h->cpu + bytes));
            if (i == g_gc_heaps) InterlockedIncrement(&g_gc_heaps);
        } else i = -1;
    } else i = -1;
    ReleaseSRWLockExclusive(&g_gc_lock);
    if (i < 0) WMTWatchBuffer(h->buffer, 1);                     /* (no room: compared instead) */
}
static void mad_gc_heap_remove(struct mad_heap *h) {
    LONG i;
    AcquireSRWLockExclusive(&g_gc_lock);
    for (i = 0; i < g_gc_heaps; i++)
        if (g_gc_heap[i].hi && g_gc_heap[i].lo == (ULONG_PTR)h->cpu) { g_gc_heap[i].hi = 0; g_gc_heap[i].any = 0; break; }
    ReleaseSRWLockExclusive(&g_gc_lock);
}
/* n descriptors were written at p: in a shader-visible heap, or in one that
 * only the CPU reads. */
static void mad_gc_desc(const void *p, UINT n) {
    ULONG_PTR a = (ULONG_PTR)p, b;
    LONG i;
    if (!a || !n) return;
    b = a + (ULONG_PTR)n * sizeof(struct mad_descriptor) - 1;
    for (i = 0; i < g_gc_heaps; i++) {
        struct mad_gc_heap *g = &g_gc_heap[i];
        ULONG_PTR k, e;
        if (a < g->lo || a >= g->hi) continue;
        if (b >= g->hi) b = g->hi - 1;
        for (k = (a - g->lo) / MAD_GC_GRAIN_BYTES, e = (b - g->lo) / MAD_GC_GRAIN_BYTES; k <= e; k++)
            if (!((ULONG64)g->bits[k >> 6] >> (k & 63) & 1)) InterlockedOr64(&g->bits[k >> 6], (LONG64)(1ull << (k & 63)));
        if (!g->any) InterlockedExchange(&g->any, 1);
        return;
    }
}
/* Before a commit: the descriptors written since the last one. (A bit goes
 * before its bytes are read, so a later write of them sets it again.) */
static void mad_gc_flush(void) {
    LONG i;
    for (i = 0; i < g_gc_heaps; i++) {
        struct mad_gc_heap *g = &g_gc_heap[i];
        ULONG_PTR from = 0, to = 0;                              /* the run so far, in grains */
        UINT w;
        if (!g->hi || !InterlockedExchange(&g->any, 0)) continue;
        for (w = 0; w < g->words; w++) {
            ULONG64 v = g->bits[w] ? (ULONG64)InterlockedExchange64(&g->bits[w], 0) : 0;
            while (v) {
                unsigned s = (unsigned)__builtin_ctzll(v), n = ~(v >> s) ? (unsigned)__builtin_ctzll(~(v >> s)) : 64;
                ULONG_PTR at = (ULONG_PTR)w * 64 + s;
                if (at != to) {
                    if (to > from) WMTMarkDirty((const void *)(g->lo + from * MAD_GC_GRAIN_BYTES), (to - from) * MAD_GC_GRAIN_BYTES);
                    from = at;
                }
                to = at + n;
                v = s + n >= 64 ? 0 : v & ~(((1ull << n) - 1) << s);
            }
        }
        if (to > from) {
            ULONG_PTR a = g->lo + from * MAD_GC_GRAIN_BYTES, b = g->lo + to * MAD_GC_GRAIN_BYTES;
            if (b > g->hi) b = g->hi;
            if (b > a) WMTMarkDirty((const void *)a, b - a);
        }
    }
}

/* A replay has ended that took the list's argument slots from `from` on. */
static void mad_gc_rings(const struct mad_list *l, unsigned from) {
    const unsigned per = MAD_ARG_RING_BYTES / MAD_ARG_SLOT_BYTES;
    unsigned at = from, to = l->ring_used;
    while (at < to && at / per < l->nrings) {
        unsigned end = (at / per + 1) * per < to ? (at / per + 1) * per : to;
        WMTMarkDirty((const char *)l->ring_cpu[at / per] + (SIZE_T)(at % per) * MAD_ARG_SLOT_BYTES, (UINT64)(end - at) * MAD_ARG_SLOT_BYTES);
        at = end;
    }
}

/* What the GPU writes into memory the CPU can read, by command buffer. */
static struct mad_gc_copy { struct mad_resource *r; obj_handle_t cb; UINT64 off, len; } *g_gc_copy;
static unsigned g_gc_ncopy, g_gc_copy_cap;
static void mad_gc_gpu_wrote(obj_handle_t cb, struct mad_resource *r, UINT64 off, UINT64 len) {
    struct mad_gc_copy *c;
    if (!r || !r->cpu || off >= r->size) return;
    if (len > r->size - off) len = r->size - off;
    AcquireSRWLockExclusive(&g_gc_lock);
    c = g_gc_ncopy ? &g_gc_copy[g_gc_ncopy - 1] : NULL;
    if (c && c->r == r && c->cb == cb && off <= c->off + c->len && off + len >= c->off) {   /* it goes on where the last one ended */
        UINT64 end = c->off + c->len > off + len ? c->off + c->len : off + len;
        if (off < c->off) c->off = off;
        c->len = end - c->off;
    } else if (mad_grow((void **)&g_gc_copy, &g_gc_copy_cap, g_gc_ncopy + 1, sizeof *g_gc_copy)) {
        g_gc_copy[g_gc_ncopy++] = (struct mad_gc_copy){ r, cb, off, len };
        ID3D12Resource_AddRef((ID3D12Resource *)r);
    }
    ReleaseSRWLockExclusive(&g_gc_lock);
}
static int mad_gc_pending(obj_handle_t cb) {
    unsigned i; int hit = 0;
    AcquireSRWLockShared(&g_gc_lock);
    for (i = 0; i < g_gc_ncopy && !hit; i++) hit = g_gc_copy[i].cb == cb;
    ReleaseSRWLockShared(&g_gc_lock);
    return hit;
}
/* The command buffer has completed: what it wrote, for the CPU to read. */
static void mad_gc_fetch(obj_handle_t cb) {
    for (;;) {
        struct mad_gc_copy c = { 0 };
        unsigned i;
        AcquireSRWLockExclusive(&g_gc_lock);
        for (i = 0; i < g_gc_ncopy; i++)
            if (g_gc_copy[i].cb == cb) {
                c = g_gc_copy[i];
                memmove(&g_gc_copy[i], &g_gc_copy[i + 1], (g_gc_ncopy - i - 1) * sizeof c);
                g_gc_ncopy--;
                break;
            }
        ReleaseSRWLockExclusive(&g_gc_lock);
        if (!c.r) return;
        WMTReadback(c.r->buffer, c.off, (char *)c.r->cpu + c.off, c.len);
        ID3D12Resource_Release((ID3D12Resource *)c.r);
    }
}
/* A mapped resource is the application's to write until it's unmapped (a
 * READBACK heap's nobody reads). A CUSTOM heap that shaders may write too is
 * fetched when it's mapped to be read. */
static void mad_gc_mapped(struct mad_resource *r, const D3D12_RANGE *read) {
    if (r->heap == D3D12_HEAP_TYPE_READBACK) return;
    if (r->heap == D3D12_HEAP_TYPE_CUSTOM && (r->desc.Flags & D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS) &&
        !(read && read->End <= read->Begin)) {
        UINT64 a = read ? read->Begin : 0, b = read && read->End < r->size ? read->End : r->size;
        if (a < b) WMTReadback(r->buffer, a, (char *)r->cpu + a, b - a);
    }
    WMTWatchBuffer(r->buffer, 1);
}
static void mad_gc_unmapped(struct mad_resource *r) {
    if (r->heap != D3D12_HEAP_TYPE_READBACK) WMTWatchBuffer(r->buffer, 0);
}

#else /* one memory */

static inline void mad_gc_heap_add(struct mad_heap *h) { (void)h; }
static inline void mad_gc_heap_remove(struct mad_heap *h) { (void)h; }
static inline void mad_gc_desc(const void *p, UINT n) { (void)p; (void)n; }
static inline void mad_gc_flush(void) {}
static inline void mad_gc_rings(const struct mad_list *l, unsigned from) { (void)l; (void)from; }
static inline void mad_gc_gpu_wrote(obj_handle_t cb, struct mad_resource *r, UINT64 off, UINT64 len) { (void)cb; (void)r; (void)off; (void)len; }
static inline int mad_gc_pending(obj_handle_t cb) { (void)cb; return 0; }
static inline void mad_gc_fetch(obj_handle_t cb) { (void)cb; }
static inline void mad_gc_mapped(struct mad_resource *r, const D3D12_RANGE *read) { (void)r; (void)read; }
static inline void mad_gc_unmapped(struct mad_resource *r) { (void)r; }

#endif
#endif
