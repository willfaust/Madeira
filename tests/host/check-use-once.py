#!/usr/bin/env python3
"""useResource once per encoder (madeira.cfg use-once, default 1); no Wine, no Metal.

A draw or dispatch reaches textures through descriptor heaps, so Metal must be
told of every viewed resource on every encoder. exec_draw and exec_dispatch
walked the list's root resources and the device's view lists again for every
draw; past the 96 entries a draw could remember, each walk also sent the
declarations again. They are now walked once per encoder and stage set, and
again after a view was added or removed; use-once = 0 walks at every draw.

This test cuts the bookkeeping (mad_view_list_add / _del, mad_use_*) and the
declaration blocks of exec_draw and exec_dispatch out of the file, compiles
them on the host against the real winemetal.h, and runs random streams: views
added (read, read + write, or write added to a read view) and removed between
draws, freed handles given out again, encoders ended and begun (some at the
address of the last one), draws that return before they are encoded, plain and
mesh stages, with and without a residency set, up to 330 views. Before every
encoded draw each resource its lists name must be declared on that encoder
with at least that usage and those stages; a draw may miss some only while the
256-command limit cuts its walk short, and the next draw goes on from there.
A steady encoder of 200 textures and 1,000 draws must send each resource once
and look up only the two heaps again.
With use-once = 0 every draw looks everything up again, as before. In the
source: exec_end forgets the encoder it ended; the catalog lists use-once, on.
The runtime part needs clang (or gcc with C23 enums).
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / "madeira-d3d12/src/pe/madeira_d3d12.c").read_text()
ok = True


def check(what, cond):
    global ok
    print(("ok   " if cond else "FAIL ") + what)
    ok &= bool(cond)


def cut(a, b, start=0):
    i = src.index(a, start)
    return src[i:src.index(b, i)]


ends = cut("static void exec_end(struct mad_exec *e) {", "\n}\n")
check("exec_end forgets the encoder it ended (a later one may get its handle)",
      "e->ud_enc = 0;" in ends and ends.index("MTLCommandEncoder_endEncoding(e->cenc)") < ends.index("e->ud_enc = 0;"))

lists = cut("static void mad_view_list_add(", "\nDEFINE_GUID(IID_IMTLDXGIDevice")
state = cut("    obj_handle_t ud_enc; unsigned ud_n, ud_committed;", "    /* madeira-bcd: GPU fault attribution")
book = cut("static volatile LONG g_es_use_skipped;", "/* madeira-bcd: skip-ps / skip-ps-cycle")
d0 = src.index("static void exec_draw(struct mad_exec *e, const struct mad_cmd *c) {")
draw_a = cut("    const UINT32 use_stages = ", "    if (e->enc_depth && (e->pso->dsso", d0)
draw_b = cut("    int ml1302_held = 0;", "    {   /* ml1088", d0)
draw_c = cut("    if (ml1302_held) {", "#undef MAD_APPEND", d0)
c0 = src.index("static void exec_dispatch(struct mad_exec *e, const struct mad_cmd *c) {")
disp_a = cut("    mad_use_begin(e, e->cenc);", "    if (c->kind == MC_DISPATCH_INDIRECT) {", c0)
disp_b = cut("    if (!ml1060_cskip) { mad_eb_flush_cur", "    e->draws++;", c0)

cat = (root / "app/Madeira/ConfigCatalog.generated.swift").read_text()
check("catalog lists use-once, on by default", re.search(r'key: "use-once".*kind: \.bool, defaultValue: "1"', cat) is not None)

harness = r'''
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdlib.h>
#include "winemetal.h"
typedef uint64_t UINT64; typedef int LONG; typedef uint32_t UINT32; typedef int SRWLOCK;
#define MADEIRA_IR_BACKEND_AIRCONV 1
#define EBF_OTHER 0
#define AcquireSRWLockExclusive(l) (++*(l))
#define ReleaseSRWLockExclusive(l) (--*(l))
#define AcquireSRWLockShared(l) (++*(l))
#define ReleaseSRWLockShared(l) (--*(l))
#define InterlockedIncrement(p) (++*(p))
#define InterlockedExchangeAdd(p, v) (*(p) += (v))
static LONG g_es_use_n;
enum { ids_on = 0 }; typedef int64_t LONG64; static UINT64 ids_p[4], ids_t0; static LONG64 g_ids_t[4], g_ids_n;   /* indirect draw split: off */
static UINT64 mad_tick(void) { return 0; }
#define InterlockedExchangeAdd64(p, v) (*(p) += (v))
#define InterlockedIncrement64(p) (++*(p))
static void mad_eb_flush_cur(int why) { (void)why; }
static void d3d12_log(const char *f, ...) { (void)f; }
static long long mad_cfg_int_pe(const char *k, long long d) { (void)k; return d; }
static int mad_grow(void **p, unsigned *cap, unsigned need, size_t sz) {
    if (need > *cap) { *cap = need * 2; *p = realloc(*p, *cap * sz); } return *p != NULL; }
struct mad_device;
struct mad_resource { obj_handle_t texture, buffer; struct mad_device *owner; unsigned srv_slot, uav_slot; };
struct mad_device { SRWLOCK list_lock; struct mad_resource **srv_res; unsigned nsrv, nsrv_cap; struct mad_resource **uav_res;
                    unsigned nuav, nuav_cap; volatile LONG view_gen; obj_handle_t resset; };
struct mad_list { struct mad_resource **used; unsigned nused; };
struct mad_heap { obj_handle_t buffer; };
struct mad_pso { int backend; };
struct mad_exec { struct mad_list *l; struct mad_heap *srv, *smp; struct mad_pso *pso; obj_handle_t renc, cenc;
                  struct { struct mad_resource *res; } vb[16]; struct mad_resource *ib;
''' + state + r'''};
''' + lists + book + r'''
#define MAD_APPEND(node) do { tail->next.ptr = (node); tail = (struct wmtcmd_base *)(node); } while (0)
/* what each handle was declared as on the open encoder: usage per stage bit */
enum { H = 4096 };
static unsigned char dec[H][32]; static long sent, missing, cut_short;
static void use(obj_handle_t h, unsigned usage, unsigned stages) { int b; sent++; for (b = 0; b < 32; b++) if (stages >> b & 1) dec[h][b] |= usage; }
static void need(obj_handle_t h, unsigned usage, unsigned stages, int limited) {
    int b; for (b = 0; b < 32; b++) if ((stages >> b & 1) && (dec[h][b] & usage) != usage) { if (limited) cut_short++; else missing++; return; } }
static void owed(struct mad_exec *e, struct mad_device *dev, unsigned stages, int compute, int limited) {
    const unsigned rd = WMTResourceUsageRead, rw = rd | WMTResourceUsageWrite; unsigned i;
    need(e->srv->buffer, rd, stages, limited); need(e->smp->buffer, rd, stages, limited);
    for (i = e->l->nused > 64 ? e->l->nused - 64 : 0; i < e->l->nused; i++) need(e->l->used[i]->buffer, compute ? rw : rd, stages, limited);
    if (dev->resset && dev->nsrv > 256) return;   /* the residency set alone holds them, as before */
    for (i = 0; i < dev->nsrv; i++) need(dev->srv_res[i]->texture, rd, stages, limited);
    for (i = 0; i < dev->nuav; i++) need(dev->uav_res[i]->texture, rw, stages, limited);
}
static void a_draw(struct mad_exec *e, struct mad_device *dev, int gsemu, int bail) {
    struct wmtcmd_render_useresource ur[256]; struct wmtcmd_render_setpso c_pso; struct wmtcmd_base *tail = (struct wmtcmd_base *)&c_pso;
    const struct wmtcmd_base *k; unsigned nur = 0, i; void *tv = NULL; static unsigned said_trunc;
    memset(&c_pso, 0, sizeof c_pso);
''' + draw_a + r'''
    if (bail) return;   /* as a draw without an index buffer */
''' + draw_b + r'''
    tail->next.ptr = NULL;
    for (k = c_pso.next.ptr; k; k = k->next.ptr) { const struct wmtcmd_render_useresource *u = (const void *)k; use(u->resource, u->usage, u->stages); }
    owed(e, dev, use_stages, 0, nur == 256);
''' + draw_c + r'''
}
static void a_dispatch(struct mad_exec *e, struct mad_device *dev) {
    struct wmtcmd_compute_useresource ur[256]; struct wmtcmd_compute_setpso c_pso; struct wmtcmd_base *tail = (struct wmtcmd_base *)&c_pso;
    const struct wmtcmd_base *k; unsigned nur = 0, i;
    memset(&c_pso, 0, sizeof c_pso);
''' + disp_a + r'''
    tail->next.ptr = NULL;
    for (k = c_pso.next.ptr; k; k = k->next.ptr) { const struct wmtcmd_compute_useresource *u = (const void *)k; use(u->resource, u->usage, 1); }
    owed(e, dev, 1, 1, nur == 256);
''' + disp_b + r'''
}
static unsigned long long seed; static unsigned rnd(unsigned n) { seed = seed * 6364136223846793005ull + 1442695040888963407ull; return (unsigned)((seed >> 33) % n); }
static struct mad_device dev; static struct mad_resource tex[400], buf[80]; static struct mad_resource *used[80];
static struct mad_list l; static struct mad_heap hs = { 1 }, hm = { 2 }; static struct mad_pso pso; static struct mad_exec e;
static obj_handle_t fresh = 100; static int kept[H];   /* Metal keeps a declared resource until the encoder's commands ran */
static void view(int i, int uav) { mad_view_list_add(&dev, uav, &tex[i]); }
static void make(int i) { unsigned h = 100; if (rnd(2)) for (; h < fresh && kept[h]; h++) ; else h = fresh; if (h >= H) { printf("handles\n"); exit(2); }
    if (h == fresh) fresh++; kept[h] = 1; memset(&tex[i], 0, sizeof tex[i]); tex[i].texture = h; tex[i].owner = &dev; }
static void drop(int i) { int b; if (tex[i].srv_slot) mad_view_list_del(&dev, 0, &tex[i]); if (tex[i].uav_slot) mad_view_list_del(&dev, 1, &tex[i]);
    for (b = 0; b < 32 && !dec[tex[i].texture][b]; b++) ; if (b == 32) kept[tex[i].texture] = 0; memset(&tex[i], 0, sizeof tex[i]); }
static void reset(int n, int nused, int resset) { int i; memset(&e, 0, sizeof e); memset(dec, 0, sizeof dec); memset(kept, 0, sizeof kept); fresh = 100;
    free(dev.srv_res); free(dev.uav_res); memset(&dev, 0, sizeof dev); dev.resset = resset; memset(tex, 0, sizeof tex);
    for (i = 0; i < 80; i++) { buf[i].buffer = 10 + i; used[i] = &buf[i]; } l.used = used; l.nused = nused;
    e.l = &l; e.srv = &hs; e.smp = &hm; e.pso = &pso; for (i = 0; i < n; i++) { make(i); view(i, 0); } }
static void encoder(int compute, int same) { static obj_handle_t next = 0x5000; int h; if (!same) next += 16; e.renc = compute ? 0 : next; e.cenc = compute ? next : 0;
    e.ud_enc = 0;   /* exec_end */
    memset(dec, 0, sizeof dec); for (h = 100; h < H; h++) kept[h] = 0; for (h = 0; h < 400; h++) if (tex[h].texture) kept[tex[h].texture] = 1; }
int main(void) {
    int s, i, k, bad = 0; long draws = 0;
    for (s = 1; s <= 600; s++) {
        seed = s; for (i = 0; i < 4; i++) rnd(2);
        reset(rnd(4) ? rnd(250) : 250 + rnd(80), rnd(2) ? rnd(8) : rnd(80), rnd(2)); encoder(0, 0); int compute = 0;
        for (k = 0; k < 150; k++, draws++) {
            if (!rnd(6)) { i = rnd(330); if (!tex[i].texture) { make(i); if (rnd(3)) view(i, 0); if (rnd(2)) view(i, 1); } else if (!tex[i].uav_slot && rnd(2)) view(i, 1); else { drop(i); if (rnd(2)) { make(i); view(i, rnd(2)); } } }
            if (!rnd(12)) encoder(compute = rnd(2), rnd(2));
            if (compute) a_dispatch(&e, &dev); else a_draw(&e, &dev, !rnd(4), !rnd(5));
        }
        if (dev.list_lock) { printf("FAIL list_lock left at %d\n", dev.list_lock); return 1; }
    }
    if (missing) { printf("FAIL %ld resources were not declared before a draw that may use them\n", missing); bad = 1; }
    printf("random streams: %ld draws, %ld declarations, %ld owed by walks the 256 limit cut short\n", draws, sent, cut_short);
    for (i = 0; i < 2; i++) {   /* draws, dispatches */
        const char *what = i ? "dispatches" : "draws"; long looked;
        reset(200, 4, 1); encoder(i, 0); sent = 0; looked = g_es_use_skipped;
        for (k = 0; k < 1000; k++) if (i) a_dispatch(&e, &dev); else a_draw(&e, &dev, 0, 0);
        looked = g_es_use_skipped - looked;
        if (sent != 206) { printf("FAIL 1000 %s with 200 textures sent %ld declarations, not 206\n", what, sent); bad = 1; }
        if (looked > 2000) { printf("FAIL 1000 %s with 200 textures looked up %ld resources again, not the 2 heaps each\n", what, looked); bad = 1; }
    }
    g_use_once = 0; reset(200, 4, 1); encoder(0, 0); sent = 0; k = (int)g_es_use_skipped; a_draw(&e, &dev, 0, 0); a_draw(&e, &dev, 0, 0); a_draw(&e, &dev, 0, 0);
    if (g_es_use_skipped - k != 2 * 96 || sent != 206 + 2 * (206 - 96)) { printf("FAIL use-once = 0 does not walk the lists at every draw\n"); bad = 1; }
    g_use_once = 1;
    reset(300, 4, 0); encoder(0, 0); cut_short = 0; for (k = 0; k < 3; k++) a_draw(&e, &dev, 0, 0); cut_short = 0; a_draw(&e, &dev, 0, 0);
    if (missing || cut_short) { printf("FAIL 300 textures without a residency set are not all declared after three draws\n"); bad = 1; }
    return bad;
}
'''
wm = root / "dxmt/src/winemetal"
cc = shutil.which("clang") or shutil.which("gcc")
if not (wm / "winemetal.h").exists() or not cc:
    print("note: no dxmt sources or no C compiler; runtime part not run")
else:
    with tempfile.TemporaryDirectory() as tmp:
        c = Path(tmp) / "t.c"
        c.write_text(harness)
        r = subprocess.run([cc, "-std=gnu2x", "-O1", "-w", "-DDXMT_NATIVE", "-I", str(wm), "-o", str(Path(tmp) / "t"), str(c)], capture_output=True, text=True)
        check("harness compiles against winemetal.h", r.returncode == 0)
        if r.returncode:
            print(r.stderr[-3000:])
        else:
            r = subprocess.run([str(Path(tmp) / "t")], capture_output=True, text=True, timeout=120)
            print(r.stdout, end="")
            check("every resource a draw may use is declared first, each once per encoder", r.returncode == 0)
sys.exit(0 if ok else 1)
