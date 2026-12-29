#!/usr/bin/env python3
"""DXBC argument tables are built again only when an input changed (madeira.cfg
table-reuse, default 1); no Wine, no Metal.

This test cuts the view map, mad_air_resolve and the table builders out of
madeira_d3d12.c, compiles them on the host next to a copy of the builder from
before table-reuse, and runs random replays: root signatures with tables, root
constants, root CBVs, stage visibility and static samplers; pipelines whose
ranges are typed buffers, textures (array or not), raw buffers, UAV counters,
null or unresolvable descriptors; and between two draws any of: another
pipeline, root signature or heap, a root argument or one root constant changed,
a descriptor rewritten in the bound heap, a texture destroyed and its view id
given to another, a new replay of the list with its ring memory overwritten.
After every draw the bound tables must hold what the old builder makes, byte for
byte (a root constant's pointer: the constants behind it, in the ring chunk of
the table), and must be skipped exactly when it skips. With nothing changed no
table may be built again, and a moved constant buffer must leave the argument
table alone. table-reuse = 0 builds every time; 2 finds no difference.
The runtime part needs clang (or gcc with C23 enums).
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (Path(sys.argv[1]) if len(sys.argv) > 1 else root / "madeira-d3d12/src/pe/madeira_d3d12.c").read_text()
ok = True


def check(what, cond):
    global ok
    print(("ok   " if cond else "FAIL ") + what)
    ok &= bool(cond)


def cut(a, b, start=0):
    i = src.index(a, start)
    return src[i:src.index(b, i)]


rsig = cut("struct mad_rootsig {", "#define MAD_SCBV_MAX_EXT")
check("each root signature gets its own uid when it is created", src.count("r->uid = InterlockedIncrement64(&uids);") == 1
      and src.count("struct mad_rootsig *r = calloc(") == 1 and "LONG64 uid;" in rsig)
rel = cut("free(p->ps_air);", "free(p);")
check("a pipeline frees its plans, a queue its kept tables",
      "free(p->air_plan[0]); free(p->air_plan[1]);" in rel and "free(q->air_keep);" in cut("static ULONG STDMETHODCALLTYPE queue_Release(", "\n}\n"))
ex = cut("static void mad_exec_list(struct mad_queue *q, struct mad_list *l, obj_handle_t cb) {", "    for (i = 0; i < l->ncmds; i++) {")
check("every replay starts without kept tables", "memset(&e, 0, sizeof e);" in ex and "keep" not in ex)
cat = (root / "app/Madeira/ConfigCatalog.generated.swift").read_text()
check("catalog lists table-reuse, on by default", re.search(r'key: "table-reuse".*defaultValue: "1"', cat) is not None)

vmap = cut("#define MAD_VREC_TOMB", "/* Grow a per-resource view array")
lists = cut("static void mad_view_list_add(", "\nDEFINE_GUID(IID_IMTLDXGIDevice")
ring = cut("static int exec_ring_take_z(struct mad_exec *e, unsigned n, size_t zero_bytes, obj_handle_t *buf, UINT64 *off, void **cpu, UINT64 *gpu) {", "static int exec_ring_take(")
find = cut("static struct mad_resource *mad_texture_of_view(struct mad_device *d, UINT64 id, int *xv) {", "/* -----")
frm = cut("struct mad_air_from {", "static int mad_air_resolve(")
air = cut("#define MAD_DESC_TYPEDBUF", "#define MAD_AIR_VB_TABLE_INDEX")
build = cut("/* TABLE REUSE (madeira.cfg table-reuse", "/* ml1083: one tessellation stage's tables. */")

harness = r'''
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdarg.h>
#include "winemetal.h"
#include "madeira_ir_abi.h"
typedef uint64_t UINT64; typedef int64_t LONG64; typedef int LONG; typedef uint32_t UINT32, UINT; typedef uint16_t UINT16; typedef uint8_t UINT8;
typedef int SRWLOCK, CRITICAL_SECTION;
#define AcquireSRWLockExclusive(l) (++*(l))
#define ReleaseSRWLockExclusive(l) (--*(l))
#define AcquireSRWLockShared(l) (++*(l))
#define ReleaseSRWLockShared(l) (--*(l))
#define EnterCriticalSection(l) (++*(l))
#define LeaveCriticalSection(l) (--*(l))
#define InterlockedIncrement(p) (++*(p))
#define InterlockedCompareExchangePointer(p, n, o) __sync_val_compare_and_swap(p, (void *)(o), (void *)(n))
#define MAD_ROOT_PARAM_MAX 32
#define MAD_ARG_RING_BYTES (64u * 1024u)
#define MAD_ARG_SLOT_BYTES 1088u
#define D3D12_RESOURCE_DIMENSION_TEXTURE2D 3
#define D3D12_RESOURCE_DIMENSION_TEXTURE1D 2
typedef uint32_t DWORD; static DWORD GetEnvironmentVariableA(const char *n, char *b, DWORD c) { (void)n; (void)b; (void)c; return 0; }
static int mad_env_is_0(const char *n) { (void)n; return 0; }
#define RS_TABLES 0
static LONG g_vis_fallback, g_null_cbv_bound; static int g_dump_tables, g_replay_split; static long skipped_why;
static UINT64 mad_tick(void) { return 1; } static void mad_rs_step(int b, UINT64 *t) { (void)b; (void)t; }
static void mad_skip_why(const char *w) { (void)w; skipped_why++; }
static char last_log[512];
static void d3d12_log(const char *f, ...) { va_list a; va_start(a, f); vsnprintf(last_log, sizeof last_log, f, a); va_end(a); if (strstr(last_log, "differs")) printf("%s", last_log); }
static int cfg_reuse = 1; static long long mad_cfg_int_pe(const char *k, long long d) { return strcmp(k, "table-reuse") ? d : cfg_reuse; }
static int mad_grow(void **p, unsigned *cap, unsigned need, size_t sz) { if (need > *cap) { *cap = need * 2; *p = realloc(*p, *cap * sz); } return *p != NULL; }
struct mad_descriptor { UINT64 gpu_va, texture_view_id, metadata; };
struct mad_heap { struct mad_descriptor *cpu; UINT64 gpu_address; UINT count; };
struct mad_device;
struct mad_resource { obj_handle_t texture, buffer; struct mad_device *owner; unsigned srv_slot, uav_slot; UINT64 gpu_resource_id;
    struct { UINT type, lvl0, nlvl, sl0, nsl, pf, swz; UINT64 id; } *xview; unsigned nxview; UINT64 size; int tex_type, tex_pf; UINT tex_mips, tex_layers, width, height;
    const char *name; struct { int Dimension; } desc; };
struct mad_device { SRWLOCK list_lock; struct mad_resource **srv_res; unsigned nsrv, nsrv_cap; struct mad_resource **uav_res; unsigned nuav, nuav_cap;
    volatile LONG view_gen; CRITICAL_SECTION view_lock; struct mad_viewrec { UINT64 id; UINT32 a, b; UINT64 flat; } *vmap;
    unsigned vmap_cap, vmap_used, vmap_live; volatile LONG vmap_gen; UINT64 null_gpu; };
struct mad_list { obj_handle_t *rings; void **ring_cpu; UINT64 *ring_gpu; unsigned nrings, ring_used; };
struct mad_air_keep; struct mad_air_plan; struct mad_skinx { int tab_on; };
struct mad_queue { struct mad_device *device; struct mad_air_keep *air_keep; };
struct ID3D12RootSignatureVtbl; typedef struct ID3D12RootSignatureVtbl ID3D12RootSignatureVtbl; typedef int IID;
''' + rsig + r'''
struct mad_pso { int is_compute; UINT cb_bind, arg_bind, arg_qwords, nair; struct madeira_ir_air_range *air;
    UINT ps_cb_bind, ps_arg_bind, ps_arg_qwords, ps_nair; struct madeira_ir_air_range *ps_air; struct mad_air_plan *volatile air_plan[2]; char vs_name[8]; };
struct mad_exec { struct mad_queue *q; struct mad_list *l; struct mad_heap *srv, *smp; struct mad_air_keep *keep; struct mad_skinx *sk; };
static long toks; static void mad_skin_tok(struct mad_exec *e, const struct madeira_ir_air_range *r, const struct mad_descriptor *d, UINT64 x) { toks++; }
static UINT64 ctr_of[4]; static UINT64 mad_uavctr_get(UINT64 va) { return ctr_of[va >> 8 & 3]; }
static long taken;   /* ring slots taken = tables and constants built */
enum { CHUNKS = 64, QW = 200 };
static struct mad_resource root_buf = { .size = 0x100000 };   /* every root SRV/UAV address is in this one buffer */
static struct mad_resource *mad_resolve_address(struct mad_device *d, UINT64 a, UINT64 *off) { (void)d; *off = a & 0xffff; return &root_buf; }
static int mad_list_ring_grow(struct mad_exec *e) { struct mad_list *l = e->l; unsigned n = l->nrings; if (n == CHUNKS) { printf("ring\n"); exit(2); }
    l->rings[n] = 0x1000 + n; l->ring_cpu[n] = malloc(MAD_ARG_RING_BYTES); l->ring_gpu[n] = 0x700000000000ull + (UINT64)(n * 3) * MAD_ARG_RING_BYTES; l->nrings++; return 1; }
static UINT64 mad_texture_view_id(struct mad_device *d, struct mad_resource *r, enum WMTTextureType want, UINT lvl0, UINT nlvl, UINT sl0, UINT nsl, enum WMTPixelFormat pf, UINT swz);
''' + vmap + lists + find + ring + frm + air + build + r'''
static UINT64 next_id = 1000; static UINT64 freed[64]; static unsigned nfreed;
static unsigned long long seed; static unsigned rnd(unsigned n) { seed = seed * 6364136223846793005ull + 1442695040888963407ull; return (unsigned)((seed >> 33) % n); }
static UINT64 new_id(void) { if (nfreed && rnd(4)) { unsigned i = rnd(nfreed); UINT64 v = freed[i]; freed[i] = freed[--nfreed]; return v; } return next_id++; }
static UINT64 mad_texture_view_id(struct mad_device *d, struct mad_resource *r, enum WMTTextureType want, UINT lvl0, UINT nlvl, UINT sl0, UINT nsl, enum WMTPixelFormat pf, UINT swz) {
    unsigned k; for (k = 0; k < r->nxview; k++) if (r->xview[k].type == (UINT)want && r->xview[k].lvl0 == lvl0 && r->xview[k].sl0 == sl0) return r->xview[k].id;
    r->xview = realloc(r->xview, (k + 1) * sizeof *r->xview); memset(&r->xview[k], 0, sizeof r->xview[k]); r->xview[k].type = want; r->xview[k].lvl0 = lvl0; r->xview[k].nlvl = nlvl; r->xview[k].sl0 = sl0; r->xview[k].nsl = nsl;
    r->xview[k].id = new_id(); r->nxview = k + 1; mad_vmap_put_locked(d, r->xview[k].id, nsl ? nsl : 1, 0); return r->xview[k].id; }

/* ---- the builder as it was before table-reuse ---- */
static int ref_resolve(struct mad_exec *e, const struct mad_rootsig *rs, const UINT64 *root, const UINT32 (*consts)[64], const struct madeira_ir_air_range *rg,
                       unsigned vis_mask, struct mad_descriptor *desc, UINT64 *direct_va, const UINT32 **words) {
    UINT want_range = rg->type == 0 ? MADEIRA_IR_RANGE_CBV : rg->type == 1 ? MADEIRA_IR_RANGE_SAMPLER : rg->type == 2 ? MADEIRA_IR_RANGE_SRV : MADEIRA_IR_RANGE_UAV;
    UINT want_param = rg->type == 0 ? MADEIRA_IR_PARAM_CBV : rg->type == 2 ? MADEIRA_IR_PARAM_SRV : rg->type == 3 ? MADEIRA_IR_PARAM_UAV : ~0u; unsigned i, j;
    *direct_va = 0; memset(desc, 0, sizeof *desc); if (!rs) return 0;
    for (i = 0; i < rs->nparams && i < MAD_ROOT_PARAM_MAX; i++) {
        const struct madeira_ir_root_param *pp = &rs->params[i];
        if (pp->visibility < 32 && !((1u << pp->visibility) & vis_mask)) continue;
        if (pp->type == MADEIRA_IR_PARAM_TABLE) {
            unsigned running = 0;
            for (j = 0; j < pp->num_ranges; j++) {
                unsigned ri = pp->first_range + j; const struct madeira_ir_root_range *rr; UINT64 slot; struct mad_heap *h; UINT ro;
                if (ri >= rs->nranges) break;
                rr = &rs->ranges[ri]; ro = rr->table_offset == 0xffffffffu ? running : rr->table_offset;
                if (rr->num_descriptors != ~0u) running = ro + rr->num_descriptors;
                if (rr->range_type != want_range || rr->register_space != rg->space || rg->lower_bound < rr->base_register) continue;
                if (rr->num_descriptors != ~0u && rg->lower_bound >= rr->base_register + rr->num_descriptors) continue;
                if (!root[i]) return 0;
                h = rg->type == MADEIRA_IR_AIR_SAMPLER ? e->smp : e->srv; if (!h || !h->cpu || !h->gpu_address) return 0;
                slot = root[i] + (UINT64)(ro + (rg->lower_bound - rr->base_register)) * sizeof(struct mad_descriptor);
                if (slot < h->gpu_address || (slot - h->gpu_address) % sizeof(struct mad_descriptor) || (slot - h->gpu_address) / sizeof(struct mad_descriptor) >= h->count) return 0;
                *desc = h->cpu[(slot - h->gpu_address) / sizeof(struct mad_descriptor)]; return 1;
            }
            continue;
        }
        if (pp->type == MADEIRA_IR_PARAM_CONSTANTS) {
            if (rg->type != MADEIRA_IR_AIR_CBV || pp->shader_register != rg->lower_bound || pp->register_space != rg->space) continue;
            *direct_va = 1; *words = consts[i]; return 1;   /* compared as contents */
        }
        if (pp->type == want_param) {
            if (pp->shader_register != rg->lower_bound || pp->register_space != rg->space) continue;
            if (!root[i] || rg->type != MADEIRA_IR_AIR_CBV) return 0;
            *direct_va = root[i]; return 1;
        }
    }
    if (rg->type == MADEIRA_IR_AIR_SAMPLER)
        for (i = 0; i < rs->nsamplers && i < 32; i++)
            if (rs->samplers[i].shader_register == rg->lower_bound && rs->samplers[i].register_space == rg->space &&
                (rs->samplers[i].visibility >= 32 || ((1u << rs->samplers[i].visibility) & vis_mask))) {
                if (rs->stab_cpu && rs->stab_cpu[i].gpu_va) { *desc = rs->stab_cpu[i]; return 1; } return 0; }
    return 0;
}
static int ref_build(struct mad_exec *e, const struct mad_rootsig *rs, const UINT64 *root, const UINT32 (*consts)[64], UINT nair, const struct madeira_ir_air_range *airv,
                     unsigned vis, UINT64 *cb, UINT64 *arg, int cb_on, int arg_on, const UINT32 *words[2][QW] /* by table and word */) {
    struct mad_device *d = e->q->device; unsigned k;
    for (k = 0; k < nair; k++) {
        const struct madeira_ir_air_range *rg = &airv[k]; struct mad_descriptor de; UINT64 direct = 0, *tab = rg->cb_table ? cb : arg; UINT off = rg->ptr_offset; const UINT32 *w = NULL;
        if (!(rg->cb_table ? cb_on : arg_on)) return 0;
        if (!ref_resolve(e, rs, root, consts, rg, vis, &de, &direct, &w) && (vis == ~0u || !ref_resolve(e, rs, root, consts, rg, ~0u, &de, &direct, &w))) return 0;
        if (w) { words[rg->cb_table][off] = w; tab[off] = 0; continue; }
        if (rg->type == MADEIRA_IR_AIR_CBV) { tab[off] = direct ? direct : de.gpu_va; if (!tab[off]) tab[off] = d->null_gpu; continue; }
        if (rg->type == MADEIRA_IR_AIR_SAMPLER) { tab[off] = de.gpu_va; tab[off + 1] = de.texture_view_id ? de.texture_view_id : de.gpu_va; tab[off + 2] = de.metadata & 0xffffffffull; continue; }
        if (rg->flags & MADEIRA_IR_AIR_F_BUFFER) { tab[off] = de.gpu_va; tab[off + 1] = de.metadata & 0xffffffffull; }
        else if (rg->flags & MADEIRA_IR_AIR_F_TEXTURE) {
            if (de.metadata & MAD_DESC_TYPEDBUF) { UINT32 c = 0, f = 0; if (!mad_vmap_get(d, de.texture_view_id, &c, &f)) return 0; tab[off] = de.texture_view_id; tab[off + 1] = ((UINT64)c << 32) | f; }
            else { UINT64 vid = de.texture_view_id; if (!(rg->flags & MADEIRA_IR_AIR_F_TEXTURE_ARRAY)) vid = mad_air_flat_view(d, vid); tab[off] = vid; tab[off + 1] = ((UINT64)mad_air_array_len(d, vid) << 32) | (de.metadata & 0xffffffffull); }
        } else return 0;
        if (rg->flags & MADEIRA_IR_AIR_F_UAV_COUNTER) tab[off + 2] = (rg->flags & MADEIRA_IR_AIR_F_BUFFER) ? mad_uavctr_get(de.gpu_va) : 0;
    }
    return 1;
}
/* ---- */
enum { NRS = 5, NPSO = 10, ND = 96, NT = 40 };
static struct mad_device dev; static struct mad_queue q = { &dev }; static struct mad_list l; static struct mad_exec e;
static struct mad_rootsig *rs[NRS]; static struct mad_pso *pso[NPSO]; static struct mad_heap heap[4]; static struct mad_resource tex[NT];
static UINT64 rootv[MAD_ROOT_PARAM_MAX]; static UINT32 consts[MAD_ROOT_PARAM_MAX][64]; static UINT64 typed[8];
static struct mad_descriptor stab[4] = { { 0x51 }, { 0x52, 0x53, 7 }, { 0 }, { 0x54 } }; static LONG64 uids;
static void mk_tex(int i) { struct mad_resource *t = &tex[i]; memset(t, 0, sizeof *t); t->owner = &dev; t->texture = 1; t->name = "t"; t->desc.Dimension = 3; t->tex_mips = 4;
    t->tex_layers = 1 + rnd(5); t->tex_type = rnd(4) ? WMTTextureType2DArray : rnd(2) ? WMTTextureTypeCube : WMTTextureType2DMultisampleArray; t->gpu_resource_id = new_id();
    if (rnd(5)) mad_vmap_put_locked(&dev, t->gpu_resource_id, t->tex_layers, 0); if (rnd(8)) mad_view_list_add(&dev, 0, t); }
static void rm_tex(int i) { struct mad_resource *t = &tex[i]; unsigned k; if (t->srv_slot) mad_view_list_del(&dev, 0, t);
    for (k = 0; k < t->nxview; k++) { mad_vmap_del_locked(&dev, t->xview[k].id); if (nfreed < 64) freed[nfreed++] = t->xview[k].id; }
    mad_vmap_del_locked(&dev, t->gpu_resource_id); if (nfreed < 64) freed[nfreed++] = t->gpu_resource_id; free(t->xview); }
static struct mad_descriptor rnd_desc(void) { struct mad_descriptor x = { 0 }; int i = rnd(NT); struct mad_resource *t = &tex[i];
    switch (rnd(8)) { case 0: break; case 1: case 2: x.gpu_va = 0x10000 + rnd(64) * 256; x.metadata = rnd(5000); break;
    case 3: x.texture_view_id = typed[rnd(60) ? rnd(6) : 7]; x.metadata = MAD_DESC_TYPEDBUF; break;
    default: x.texture_view_id = t->nxview && rnd(2) ? t->xview[rnd(t->nxview)].id : t->gpu_resource_id; x.metadata = rnd(3); x.gpu_va = rnd(3) ? 0 : 0x9000; } return x; }
static struct mad_rootsig *mk_rs(const struct mad_rootsig *like) { struct mad_rootsig *r; unsigned i, j, reg[4] = { 0 };
    r = calloc(1, sizeof *r + 64 * sizeof *r->ranges); if (like) memcpy(r, like, sizeof *r + 64 * sizeof *r->ranges); r->ranges = (void *)(r + 1); r->uid = ++uids; if (like) return r;
    r->nparams = 3 + rnd(8);
    for (i = 0; i < r->nparams; i++) { struct madeira_ir_root_param *p = &r->params[i]; int k = i < 2 ? 0 : rnd(6); p->visibility = rnd(3) ? MADEIRA_IR_VIS_ALL : rnd(2) ? MADEIRA_IR_VIS_PIXEL : MADEIRA_IR_VIS_VERTEX;
        if (k < 4) { int smp = !rnd(4); p->type = MADEIRA_IR_PARAM_TABLE; p->first_range = r->nranges; p->num_ranges = 1 + rnd(3);
            for (j = 0; j < p->num_ranges; j++) { struct madeira_ir_root_range *g = &r->ranges[r->nranges++]; int c = smp ? 3 : rnd(3);
                g->range_type = c == 0 ? MADEIRA_IR_RANGE_CBV : c == 1 ? MADEIRA_IR_RANGE_SRV : c == 2 ? MADEIRA_IR_RANGE_UAV : MADEIRA_IR_RANGE_SAMPLER;
                g->num_descriptors = rnd(9) ? 1 + rnd(6) : ~0u; g->base_register = reg[c]; reg[c] += g->num_descriptors == ~0u ? 4 : g->num_descriptors; if (rnd(6) == 0 && reg[c] > 2) reg[c] -= 2; g->table_offset = rnd(3) ? ~0u : rnd(12); } }
        else { p->type = k == 4 ? MADEIRA_IR_PARAM_CONSTANTS : MADEIRA_IR_PARAM_CBV; p->num_constants = 1 + rnd(12); p->shader_register = rnd(4) ? reg[0]++ : rnd(reg[0] + 1); } }
    r->nsamplers = rnd(4); r->stab_cpu = stab; for (i = 0; i < r->nsamplers; i++) { r->samplers[i].shader_register = reg[3]++; r->samplers[i].visibility = MADEIRA_IR_VIS_ALL; }
    for (i = 0; i < 4; i++) r->scbv_n[i] = reg[i]; return r; }
static UINT mk_air(struct madeira_ir_air_range **out, const struct mad_rootsig *r, UINT *cb, UINT *arg, UINT *qw) { UINT n = rnd(24), i, co = 0, ao = 0; struct madeira_ir_air_range *a = calloc(n + 1, sizeof *a);
    for (i = 0; i < n; i++) { unsigned c = rnd(5) ? rnd(3) : 3, lim = r->scbv_n[c]; a[i].type = c == 0 ? MADEIRA_IR_AIR_CBV : c == 1 ? MADEIRA_IR_AIR_SRV : c == 2 ? MADEIRA_IR_AIR_UAV : MADEIRA_IR_AIR_SAMPLER;
        if (!lim) { a[i].type = MADEIRA_IR_AIR_CBV; c = 0; lim = r->scbv_n[0]; } a[i].lower_bound = lim ? rnd(lim) : 0; if (!rnd(400)) a[i].lower_bound = 99;
        if (c == 1 || c == 2) { a[i].flags = rnd(3) ? MADEIRA_IR_AIR_F_TEXTURE | (rnd(2) ? MADEIRA_IR_AIR_F_TEXTURE_ARRAY : 0) : MADEIRA_IR_AIR_F_BUFFER; if (c == 2 && !rnd(12)) a[i].flags |= MADEIRA_IR_AIR_F_UAV_COUNTER; }
        a[i].cb_table = c == 0 && rnd(30); if (a[i].cb_table) { a[i].ptr_offset = co++; } else { a[i].ptr_offset = ao; ao += 3; } }
    *out = a; *cb = co || rnd(2) ? 29 : ~0u; *arg = ao || rnd(2) ? 30 : ~0u; *qw = ao + rnd(3); return n; }
static void mk_all(void) { int i, k; for (i = 0; i < NRS; i++) { free(rs[i]); rs[i] = mk_rs(i == NRS - 1 ? rs[0] : NULL); }
    for (i = 0; i < NPSO; i++) { struct mad_pso *p = pso[i]; const struct mad_rootsig *r = rs[i % NRS]; if (p) { free(p->air); free(p->ps_air); free(p->air_plan[0]); free(p->air_plan[1]); free(p); }
        p = pso[i] = calloc(1, sizeof *p); p->is_compute = i >= NPSO - 3; strcpy(p->vs_name, "p"); p->nair = mk_air(&p->air, r, &p->cb_bind, &p->arg_bind, &p->arg_qwords); p->ps_nair = mk_air(&p->ps_air, r, &p->ps_cb_bind, &p->ps_arg_bind, &p->ps_arg_qwords); }
    for (i = 0; i < 4; i++) { if (!heap[i].cpu) heap[i].cpu = malloc(ND * sizeof(struct mad_descriptor)); heap[i].count = ND; heap[i].gpu_address = 0x100000000ull;   /* all the same: only the heap itself differs */
        for (k = 0; k < ND; k++) { heap[i].cpu[k] = rnd_desc(); if (i & 1) heap[i].cpu[k] = (struct mad_descriptor){ 0x7000 + rnd(9), rnd(3) ? 0 : 0x8000, rnd(4) }; } } }
static void replay(void) { unsigned i; for (i = 0; i < l.nrings; i++) memset(l.ring_cpu[i], 0xa5, MAD_ARG_RING_BYTES); l.ring_used = rnd(200); while (l.nrings <= l.ring_used / 60) mad_list_ring_grow(&e); e.keep = NULL; }
static UINT64 rnd_root(const struct mad_rootsig *r, int i) { if (!rnd(150)) return 0; return i < (int)r->nparams && r->params[i].type == MADEIRA_IR_PARAM_CBV ? 0x40000 + rnd(50) * 256
    : 0x100000000ull + rnd(rnd(60) ? 60 : 110) * sizeof(struct mad_descriptor) + (rnd(400) ? 0 : 8); }
static long draws, reused, failed, bad;
static void draw(const struct mad_rootsig *r, const struct mad_pso *p, int fs) {
    static UINT64 cb[QW], arg[QW]; const UINT32 *w[2][QW] = { 0 }; UINT k; obj_handle_t b[2] = { 0 }; UINT64 o[2] = { 0 }; long t0 = l.ring_used; int got, want;
    const unsigned vis = p->is_compute ? ~0u : fs ? (1u << MADEIRA_IR_VIS_ALL) | (1u << MADEIRA_IR_VIS_PIXEL) : (1u << MADEIRA_IR_VIS_ALL) | (1u << MADEIRA_IR_VIS_VERTEX) | (1u << MADEIRA_IR_VIS_GEOMETRY);
    UINT cbb = fs ? p->ps_cb_bind : p->cb_bind, arb = fs ? p->ps_arg_bind : p->arg_bind, qw = fs ? p->ps_arg_qwords : p->arg_qwords, n = fs ? p->ps_nair : p->nair; const struct madeira_ir_air_range *a = fs ? p->ps_air : p->air;
    if (l.ring_used > (CHUNKS - 2) * 60) { replay(); t0 = l.ring_used; }
    toks = 0; got = mad_air_build_tables(&e, r, rootv, (const UINT32 (*)[64])consts, p, fs, &b[0], &o[0], &b[1], &o[1]);
    memset(cb, 0, sizeof cb); memset(arg, 0, sizeof arg); want = ref_build(&e, r, rootv, (const UINT32 (*)[64])consts, n, a, vis, cb, arg, cbb != ~0u, arb != ~0u, w);
    draws++; if (dev.view_lock || dev.list_lock) { printf("FAIL a lock is left held\n"); exit(1); }
    if (got != want) { if (bad++ < 5) printf("FAIL draw %ld: %s, the old builder %s\n", draws, got ? "bound" : "skipped", want ? "binds" : "skips"); return; }
    if (!got) { failed++; return; }
    if (e.sk && e.sk->tab_on && toks != n) { if (bad++ < 5) printf("FAIL draw %ld: skin-check was told of %ld ranges, not %u\n", draws, toks, n); return; }
    if ((long)l.ring_used == t0 && n) reused++;
    const UINT64 *c = (const UINT64 *)mad_ring_bytes(&l, b[0], o[0]), *g = (const UINT64 *)mad_ring_bytes(&l, b[1], o[1]);
    if (!c != (cbb == ~0u) || !g != (arb == ~0u)) { if (bad++ < 5) printf("FAIL draw %ld: a table is missing\n", draws); return; }
    for (k = 0; k < n; k++) {
        const int t = a[k].cb_table; const UINT64 *x = t ? c : g, *y = t ? cb : arg; UINT o1 = a[k].ptr_offset, i, nc = 0; const unsigned char *m;
        if (!w[t][o1]) continue;   /* a root constant's word is the address of its ring slot: compare what is there, and where it is */
        for (i = 0; i < 32; i++) if (w[t][o1] == consts[i]) nc = r->params[i].num_constants;
        if (!(m = mad_ring_at(&l, x[o1])) || memcmp(m, w[t][o1], nc * 4)) { if (bad++ < 5) printf("FAIL draw %ld: root constants behind word %u differ\n", draws, o1); return; }
        if ((long)l.ring_used == t0 && (x[o1] - 0x700000000000ull) / MAD_ARG_RING_BYTES != (UINT64)(b[!t] - 0x1000) * 3) { if (bad++ < 5) printf("FAIL draw %ld: a kept table points at constants in another chunk\n", draws); return; }
        ((UINT64 *)y)[o1] = x[o1];
    }
    for (k = 0; g && k < qw; k++) if (g[k] != arg[k]) { if (bad++ < 5) printf("FAIL draw %ld: argument word %u is %llx, not %llx\n", draws, k, (unsigned long long)g[k], (unsigned long long)arg[k]); return; }
    for (k = 0; c && k < n; k++) if (a[k].cb_table && c[a[k].ptr_offset] != cb[a[k].ptr_offset]) { if (bad++ < 5) printf("FAIL draw %ld: constant-buffer word %u is %llx, not %llx\n", draws,
        a[k].ptr_offset, (unsigned long long)c[a[k].ptr_offset], (unsigned long long)cb[a[k].ptr_offset]); return; }
}
static void run(int streams, int steps) {
    int s, k, i;
    for (s = 1; s <= streams; s++) {
        const struct mad_rootsig *r; const struct mad_pso *p; static struct mad_skinx sk;
        seed = s * 7919ull; for (i = 0; i < 4; i++) rnd(2);
        for (i = 0; i < NT; i++) { if (tex[i].texture) rm_tex(i); mk_tex(i); }
        for (i = 0; i < 8; i++) { typed[i] = 0x5000000 + i; if (i < 7) mad_vmap_put_locked(&dev, typed[i], 10 + i, i); }
        for (i = 0; i < 4; i++) ctr_of[i] = rnd(3) * 64;
        mk_all(); e.srv = &heap[0]; e.smp = &heap[1]; e.q = &q; e.l = &l; e.sk = &sk; replay(); r = rs[0]; p = pso[0]; for (i = 0; i < 32; i++) { rootv[i] = rnd_root(r, i); if (rnd(3)) consts[i][rnd(12)] = rnd(9); }
        for (k = 0; k < steps; k++) {
            switch (rnd(22)) {
            case 0: i = rnd(NPSO); p = pso[i]; if (rnd(12)) r = rs[i % NRS]; break;
            case 1: r = r == rs[0] ? rs[NRS - 1] : r == rs[NRS - 1] ? rs[0] : rnd(20) ? r : rs[rnd(NRS)]; break;   /* the same layout again, or one the pipeline was not made for */
            case 2: e.srv = &heap[rnd(2) * 2]; break;
            case 3: e.smp = &heap[1 + rnd(2) * 2]; break;
            case 4: case 5: case 6: i = rnd(r->nparams); rootv[i] = rnd_root(r, i); break;
            case 7: case 8: i = rnd(r->nparams); consts[i][rnd(12)] = rnd(9); break;
            case 9: case 10: heap[rnd(4)].cpu[rnd(ND)] = rnd_desc(); break;   /* no valid game does this inside a replay */
            case 11: i = rnd(NT); rm_tex(i); mk_tex(i); break;
            case 12: i = rnd(8); if (!rnd(8) || i == 7) mad_vmap_del_locked(&dev, typed[i]); else mad_vmap_put_locked(&dev, typed[i], rnd(99), rnd(9)); break;
            case 13: if (!rnd(4)) replay(); break;
            case 14: if (!rnd(3)) { ctr_of[rnd(4)] = rnd(3) * 64; } break;
            case 15: if (!rnd(6)) { i = rnd(NT); if (!tex[i].srv_slot) mad_view_list_add(&dev, 0, &tex[i]); } break;
            case 16: if (!rnd(4)) { struct mad_rootsig *old = rs[1]; struct mad_rootsig *n = mk_rs(NULL); n->uid = ++uids; /* a released signature whose address is given out again */ LONG64 u = n->uid; memcpy(old, n, sizeof *n + 64 * sizeof *n->ranges); old->ranges = (void *)(old + 1); old->uid = u; free(n); replay(); } break;
            }
            sk.tab_on = !rnd(50); g_dump_tables = !rnd(50);
            draw(r, p, 0); if (!p->is_compute) draw(r, p, 1);
        }
    }
}
int main(int argc, char **argv) {
    long t; int k, i;
    l.rings = calloc(CHUNKS, sizeof *l.rings); l.ring_cpu = calloc(CHUNKS, sizeof *l.ring_cpu); l.ring_gpu = calloc(CHUNKS, sizeof *l.ring_gpu); dev.null_gpu = 0xdead0000;
    run(1500, 200); printf("table-reuse = 1: %ld stages, %ld bound again without building, %ld skipped as before\n", draws, reused, failed);
    if (reused < draws / 6 || failed < 1000 || failed > draws / 2) { printf("FAIL the streams do not exercise reuse\n"); bad++; }
    /* a steady pipeline: 1 CBV in a root descriptor, 64 textures in a table */
    struct mad_rootsig *r = calloc(1, sizeof *r + sizeof *r->ranges); struct mad_pso *p = calloc(1, sizeof *p); struct madeira_ir_air_range *a = calloc(65, sizeof *a);
    r->ranges = (void *)(r + 1); r->uid = ++uids; r->nparams = 2; r->nranges = 1; r->params[0] = (struct madeira_ir_root_param){ .type = MADEIRA_IR_PARAM_CBV, .visibility = MADEIRA_IR_VIS_ALL };
    r->params[1] = (struct madeira_ir_root_param){ .type = MADEIRA_IR_PARAM_TABLE, .visibility = MADEIRA_IR_VIS_ALL, .num_ranges = 1 }; r->ranges[0] = (struct madeira_ir_root_range){ MADEIRA_IR_RANGE_SRV, 64, 0, 0, 0 };
    a[0].type = MADEIRA_IR_AIR_CBV; a[0].cb_table = 1; for (i = 0; i < 64; i++) a[i + 1] = (struct madeira_ir_air_range){ .type = MADEIRA_IR_AIR_SRV, .lower_bound = i, .size = 1, .ptr_offset = i * 2, .flags = MADEIRA_IR_AIR_F_TEXTURE };
    p->ps_air = a; p->ps_nair = 65; p->ps_cb_bind = 29; p->ps_arg_bind = 30; p->ps_arg_qwords = 128; p->cb_bind = p->arg_bind = ~0u; g_dump_tables = 0; e.sk = NULL;
    for (i = 0; i < ND; i++) heap[0].cpu[i] = (struct mad_descriptor){ 0, tex[i % NT].gpu_resource_id, 0 }; e.srv = &heap[0]; rootv[0] = 0x40000; rootv[1] = heap[0].gpu_address; replay(); l.ring_used = 0;
    draw(r, p, 1); draw(r, p, 1); t = l.ring_used; for (k = 0; k < 1000; k++) draw(r, p, 1);
    if ((long)l.ring_used != t) { printf("FAIL 1000 draws with nothing changed built %ld tables\n", l.ring_used - t); bad++; }
    for (k = 0; k < 1000; k++) { rootv[0] += 256; draw(r, p, 1); }
    if ((long)l.ring_used - t != 1000) { printf("FAIL 1000 draws with a new constant buffer took %ld ring slots, not one each\n", l.ring_used - t); bad++; }
    g_table_reuse = 0; replay(); reused = 0; run(60, 200); if (reused || e.keep) { printf("FAIL table-reuse = 0 keeps tables\n"); bad++; }
    g_table_reuse = 2; run(200, 200); if (!g_tr_checked || g_tr_differ) { printf("FAIL table-reuse = 2: %d stages compared, %d different\n", (int)g_tr_checked, (int)g_tr_differ); bad++; }
    else printf("table-reuse = 2: %d stages compared with fresh ones, none different\n", (int)g_tr_checked);
    return bad != 0;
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
        r = subprocess.run([cc, "-std=gnu2x", "-O1", "-w", "-DDXMT_NATIVE", "-I", str(wm), "-I", str(root / "madeira-d3d12/src"), "-o", str(Path(tmp) / "t"), str(c)]
                           + sys.argv[2:], capture_output=True, text=True)
        check("harness compiles against winemetal.h", r.returncode == 0)
        if r.returncode:
            print(r.stderr[-3000:])
        else:
            r = subprocess.run([str(Path(tmp) / "t")], capture_output=True, text=True, timeout=120)
            print(r.stdout + r.stderr[-3000:], end="")
            check("every draw binds the tables the old builder makes, built only when an input changed", r.returncode == 0)
sys.exit(0 if ok else 1)
