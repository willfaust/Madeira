#!/usr/bin/env python3
"""A shader stage converted before is answered from memory (madeira.cfg
pso-stage-memo, default 1), and only when every input is the same; no Wine, no
Metal.

This test cuts the shader cache's key, its file layout, the conversion path, the
shared-library table, pso-lazy-libs and the stage memo out of madeira_d3d12.c and
runs mad_convert_stage_opts against a fake converter whose every output depends on
every input it is given (shader, entry name, root parameters, ranges, static
samplers, input layout, pixel-stage facts, paired vertex shader, ...). So the
right answer to any request is known, and a memo hit under a key that misses one
input is a wrong answer. Random requests differ from an earlier one in one field;
the shaders come in fresh memory each time and are overwritten afterwards. Also:
no file is read for a repeat, the names of the files are those of before, a
deleted or damaged file, a refusal that later succeeds, a retry with sized ranges,
a full memo, no shared libraries, pso-lazy-libs, eight threads, and no reference
left over. With --mutants every part of the key is left out in turn, and the run
must fail each time.
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
args = [a for a in sys.argv[1:] if not a.startswith("-")]
src = (Path(args[0]) if args else root / "madeira-d3d12/src/pe/madeira_d3d12.c").read_text()
ok = True


def check(what, cond):
    global ok
    print(("ok   " if cond else "FAIL ") + what)
    ok &= bool(cond)


def cut(a, b, start=0):
    i = src.index(a, start)
    return src[i:src.index(b, i)]


init = cut("static int mad_sc_init(void) {", "\n}\n")
check("the memory hash is ready before the cache is published",
      0 < init.index("mad_mh_init(); g_stm_on = 1;") < init.index("g_sc_on = on;"))
check("on by default, and only with the shader cache", 'if (on && mad_cfg_int_pe("pso-stage-memo", 1))' in init)
cat = (root / "app/Madeira/ConfigCatalog.generated.swift").read_text()
check("catalog lists pso-stage-memo, on by default", re.search(r'key: "pso-stage-memo".*defaultValue: "1"', cat) is not None)
gfx = cut("static HRESULT device_CreateGraphicsPipelineState_impl(ID3D12Device *This,\n        const D3D12_GRAPHICS_PIPELINE_STATE_DESC *desc, REFIID riid, void **out) {", "\n}\n")
check("a remembered stage counts as converted in a graphics pipeline",
      "if (p->vs_fn || lzv.bare) {" in gfx and "if (p->ps_fn || lzp.bare) {" in gfx and
      "if (!(p->vs_fn || lzv.bare) || (desc->PS.pShaderBytecode && !(p->ps_fn || lzp.bare))) {" in gfx)
check("and its pipeline is dropped, or gets the library it left out",
      "if (lz_on && p->lazy && !p->rps && (mad_lzlib_can_drop(p, &lzv, &lzp) || !mad_lzlib_fill(p, &lzv, &lzp)))\n        mad_lzlib_drop(p, &lzv, &lzp);" in gfx)
cs = cut("static HRESULT device_CreateComputePipelineState_impl(ID3D12Device *This,\n        const D3D12_COMPUTE_PIPELINE_STATE_DESC *desc, REFIID riid, void **out) {", "\n}\n")
check("the same for a compute pipeline", "if ((p->vs_fn || lzc.bare) && air.backend" in cs and "if (!p->vs_fn && !lzc.bare) {" in cs)

opts = cut("struct mad_dtess_refl {", "static obj_handle_t mad_convert_stage_opts(")
air = cut("struct mad_air_out {", "\n};\n") + "\n};\n"
key = cut("#define MAD_SC_MAGIC", "static void mad_sc_rmtree(")
memo = cut("static void mad_sc_stats(void) {", "/* madeira-bcd shader-cache-native: winemetal reads and writes the entry files")
note = cut("static void mad_sc_in_fill(", "static int mad_sc_read_file(")
conv = cut("/* Fills every output as MadeiraIRConvert would", "static void mad_sc_write_file(") + \
    cut("static void mad_sc_save(", "/* SHARED METAL LIBRARIES.")
# msc-crash-retry has a test of its own (check-msc-crash-retry.py); the fake converter never crashes, so call it directly.
if "static void mad_ir_convert_guarded(" in conv:
    i = conv.index("/* msc-crash-retry (madeira.cfg or the game's own file; 0 = off)")
    j = conv.index("\n}\n", conv.index("static void mad_ir_convert_guarded(")) + 3
    conv = "static int mad_ir_crash_retry_on(void) { return 1; }\n" + conv[:i] + \
        "static void mad_ir_convert_guarded(struct madeira_ir_convert_args *a) { MadeiraIRConvert(a); }\n" + conv[j:]
share = cut("struct mad_libshare { UINT64 k0, k1;", "/* madeira-bcd rsig-miss: the converter") + \
    cut("static int mad_libshare_find(", "/* madeira-bcd pso-lazy-libs (madeira.cfg")
lz = cut("static int mad_lzlib_on(void) {", "/* madeira-bcd msc-unbounded-retry (madeira.cfg")
stage = cut("#define MAD_UNB_FAILS_MAX 4", "/* madeira-bcd pso-placeholder: see") + \
    cut("static void mad_fill_convert_inputs(", "/* Colour formats this build can present.")

harness = r'''
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "madeira_ir_abi.h"
typedef uint64_t UINT64; typedef uint32_t UINT32; typedef unsigned UINT; typedef int LONG; typedef unsigned ULONG; typedef unsigned DWORD;
typedef long long LONG64; typedef size_t SIZE_T; typedef uintptr_t ULONG_PTR; typedef uint64_t obj_handle_t; typedef wchar_t WCHAR;
typedef union { long long QuadPart; } LARGE_INTEGER;
#define MAX_PATH 260
#define TLS_OUT_OF_INDEXES 0xffffffffu
typedef pthread_rwlock_t SRWLOCK;
#define SRWLOCK_INIT PTHREAD_RWLOCK_INITIALIZER
#define AcquireSRWLockShared pthread_rwlock_rdlock
#define ReleaseSRWLockShared pthread_rwlock_unlock
#define AcquireSRWLockExclusive pthread_rwlock_wrlock
#define ReleaseSRWLockExclusive pthread_rwlock_unlock
#define InterlockedIncrement(p) __atomic_add_fetch((p), 1, __ATOMIC_SEQ_CST)
#define InterlockedExchangeAdd64(p, v) __atomic_fetch_add((p), (v), __ATOMIC_SEQ_CST)
static LONG InterlockedCompareExchange(volatile LONG *p, LONG v, LONG cmp) { __atomic_compare_exchange_n(p, &cmp, v, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); return cmp; }
#define MemoryBarrier() __atomic_thread_fence(__ATOMIC_SEQ_CST)
static pthread_key_t tls_key;
static DWORD TlsAlloc(void) { pthread_key_create(&tls_key, NULL); return 0; }
static void TlsFree(DWORD i) { (void)i; }
static void *TlsGetValue(DWORD i) { (void)i; return pthread_getspecific(tls_key); }
static void TlsSetValue(DWORD i, void *v) { (void)i; pthread_setspecific(tls_key, v); }
static void QueryPerformanceCounter(LARGE_INTEGER *q) { static long long t; q->QuadPart = 1000 + __atomic_add_fetch(&t, 7, __ATOMIC_RELAXED); }
static void QueryPerformanceFrequency(LARGE_INTEGER *q) { q->QuadPart = 1000000; }
static DWORD GetCurrentThreadId(void) { return 42; }
static DWORD GetEnvironmentVariableA(const char *k, char *v, DWORD n) { (void)k; (void)v; (void)n; return 0; }
static void d3d12_log(const char *fmt, ...) { (void)fmt; }
static int mad_conv_log_ok(void) { return 0; }
static long long mad_qpc(void) { LARGE_INTEGER t; QueryPerformanceCounter(&t); return t.QuadPart; }

static int cfg_memo = 1, cfg_share = 1, cfg_lz, cfg_unb, cfg_warm;
static long long mad_cfg_int_pe(const char *k, long long d) {
    if (!strcmp(k, "pso-share-libs")) return cfg_share;
    if (!strcmp(k, "pso-lazy-libs")) return cfg_lz;
    if (!strcmp(k, "msc-unbounded-retry")) return cfg_unb;
    if (!strcmp(k, "pso-warm")) return cfg_warm;
    return d;
}
struct mad_rootsig { UINT root_flags; struct madeira_ir_root_param *params; UINT nparams; struct madeira_ir_root_range *ranges; UINT nranges;
                     struct madeira_ir_static_sampler *samplers; UINT nsamplers; volatile LONG unb_state, unb_fails; };
struct mad_device { obj_handle_t mtl_device; };
struct mad_target { UINT32 os, family; char os_version[16]; };
static struct mad_target g_target = { 1, 1009, "18.0" };
struct WMTRenderPipelineInfo { obj_handle_t vertex_function, fragment_function; };
struct mad_pso { obj_handle_t vs_lib, ps_lib, vs_fn, ps_fn, device_handle; struct WMTRenderPipelineInfo rp;
                 int lz, lz_has_ps, is_compute; UINT64 lz_vs_key[2], lz_ps_key[2]; char vs_name[64], ps_name[64]; };
#define MAD_LOC_MAX 64
static char g_last_entry[64];
static volatile LONG64 g_pt_conv, g_pt_lib, g_lib_bytes; static volatile LONG g_pn_lib, g_lib_count;
static int g_lzlib = -1; static volatile LONG g_lzlib_dropped, g_lzlib_kept, g_lzlib_restored, g_lzlib_failed;

static _Thread_local int thr;
static int bad;
#define EXPECT(c, ...) do { if (!(c)) { if (__atomic_add_fetch(&bad, 1, __ATOMIC_RELAXED) < 12) { printf("FAIL "); printf(__VA_ARGS__); printf("\n"); } } } while (0)

/* objects: a library keeps its bytes, a function its library */
#define NOBJ 400000
static struct obj { int refs; unsigned char *data; size_t len; obj_handle_t lib; } *objs;
static int nobj;
static obj_handle_t new_obj(void) { int i = __atomic_add_fetch(&nobj, 1, __ATOMIC_SEQ_CST); if (i >= NOBJ) abort(); objs[i].refs = 1; return (obj_handle_t)i; }
static void NSObject_retain(obj_handle_t h) { __atomic_add_fetch(&objs[h].refs, 1, __ATOMIC_SEQ_CST); }
static void NSObject_release(obj_handle_t h) {
    int r = __atomic_sub_fetch(&objs[h].refs, 1, __ATOMIC_SEQ_CST);
    EXPECT(r >= 0, "released once too often");
    if (!r) { free(objs[h].data); objs[h].data = NULL; }
}
static obj_handle_t DispatchData_alloc_init(uint64_t p, uint64_t n) {
    obj_handle_t h = new_obj(); objs[h].data = malloc(n); memcpy(objs[h].data, (void *)(uintptr_t)p, n); objs[h].len = n; return h;
}
static obj_handle_t MTLDevice_newLibrary(obj_handle_t d, obj_handle_t dd, obj_handle_t *err) {
    obj_handle_t h = new_obj(); (void)d; (void)err;
    objs[h].len = objs[dd].len; objs[h].data = malloc(objs[dd].len); memcpy(objs[h].data, objs[dd].data, objs[dd].len); return h;
}
static obj_handle_t MTLLibrary_newFunction(obj_handle_t lib, const char *name) {
    obj_handle_t h = new_obj(); (void)name; objs[h].lib = lib; return h;
}
static void mad_log_nserror(const char *w, obj_handle_t e) { (void)w; (void)e; }

''' + air + opts + key + r'''
static int g_stm_on;
static int mad_sc_init(void) { return g_sc_on; }
static volatile LONG g_sc_made[8];
''' + memo + r'''
static void mad_scn_there(const UINT64 key[2]) { (void)key; }

/* the shader cache's files */
static struct file { UINT64 key[2]; unsigned char *blob; size_t size; } files[200000];
static int nfiles, nreads, nwrites; static pthread_mutex_t file_mu = PTHREAD_MUTEX_INITIALIZER; static int write_fails;
static struct file *file_of(const UINT64 k[2]) {
    int i; for (i = nfiles - 1; i >= 0; i--) if (files[i].key[0] == k[0] && files[i].key[1] == k[1]) return &files[i]; return NULL;
}
static int mad_sc_exists(const UINT64 k[2]) { int r; pthread_mutex_lock(&file_mu); r = file_of(k) && file_of(k)->blob; pthread_mutex_unlock(&file_mu); return r; }
''' + note + r'''
static int mad_sc_read_file(const UINT64 k[2], unsigned char **b, SIZE_T *n) {
    struct file *f; int r = 0;
    pthread_mutex_lock(&file_mu); nreads++;
    if ((f = file_of(k)) && f->blob) { *b = malloc(f->size); memcpy(*b, f->blob, f->size); *n = f->size; r = 1; }
    pthread_mutex_unlock(&file_mu); return r;
}
static void mad_sc_write_file(const UINT64 k[2], const unsigned char *b, SIZE_T n) {
    struct file *f;
    pthread_mutex_lock(&file_mu); nwrites++;
    if (!write_fails) {
        if (!(f = file_of(k))) f = &files[nfiles++];
        free(f->blob); f->key[0] = k[0]; f->key[1] = k[1]; f->blob = malloc(n); memcpy(f->blob, b, n); f->size = n;
    }
    pthread_mutex_unlock(&file_mu);
}

/* The fake converter: a digest of every input, and every output from the digest. */
static UINT64 dg(UINT64 h, const void *p, size_t n) {
    const unsigned char *c = p; size_t i; h = (h ^ n) * 0x9e3779b97f4a7c15ull;
    if (p) for (i = 0; i < n; i++) h = (h ^ c[i]) * 0x100000001b3ull;
    return h ^ (h >> 29);
}
#define DGV(h, v) dg((h), &(v), sizeof (v))
#define P(x) ((const void *)(uintptr_t)(x))
static UINT64 inputs(const struct madeira_ir_convert_args *a) {
    UINT64 h = 7; UINT32 f = (a->out_air_ranges != 0);
    const struct madeira_ir_input_layout *l = P(a->layout);
    h = dg(h, P(a->dxil), a->dxil_len); if (a->entry_point) h = dg(h, P(a->entry_point), strlen(P(a->entry_point)));
    h = dg(h, P(a->params), a->num_params * sizeof(struct madeira_ir_root_param)); h = dg(h, P(a->ranges), a->num_ranges * sizeof(struct madeira_ir_root_range));
    h = dg(h, P(a->samplers), a->num_samplers * sizeof(struct madeira_ir_static_sampler));
    h = DGV(h, a->target_os); h = DGV(h, a->gpu_family); h = dg(h, P(a->os_version), strlen(P(a->os_version)));
    h = DGV(h, a->input_topology); if (l) h = dg(h, l, offsetof(struct madeira_ir_input_layout, el) + l->n * sizeof l->el[0]);
    h = DGV(h, a->ps_valid); h = DGV(h, a->ps_sample_mask); h = DGV(h, a->ps_flags); h = DGV(h, a->ps_unorm_output_mask);
    h = dg(h, P(a->vs_bytecode), a->vs_bytecode_len); h = DGV(h, f);
    return h;
}
#define REFUSED 0xEE   /* first shader byte: refused; 0xED: refused with code 4 while a range is unbounded */
static int refusing = 1, nconv;
static size_t lib_len(UINT64 h) { return 60 + h % 90; }
static void MadeiraIRConvert(struct madeira_ir_convert_args *a) {
    UINT64 h = inputs(a), x; const unsigned char *d = P(a->dxil); size_t n = lib_len(h), i; UINT32 q;
    const struct madeira_ir_root_range *r = P(a->ranges);
    __atomic_add_fetch(&nconv, 1, __ATOMIC_SEQ_CST);
    a->ret_backend = d[1] & 1 ? MADEIRA_IR_BACKEND_AIRCONV : MADEIRA_IR_BACKEND_MSC;
    if (d[0] == 0xED) { a->ret_backend = MADEIRA_IR_BACKEND_MSC; for (i = 0; i < a->num_ranges; i++) if (r[i].num_descriptors == 0xffffffffu) { a->ret_status = MADEIRA_IR_COMPILE_FAILED; a->ret_error_code = 4; return; } }
    if (d[0] == REFUSED && refusing) { a->ret_status = MADEIRA_IR_COMPILE_FAILED; a->ret_error_code = 9; return; }
    a->ret_len = n;
    if (!a->out_buf || a->out_cap < n) { a->ret_status = MADEIRA_IR_BUFFER_TOO_SMALL; return; }
    for (i = 0; i < n; i++) ((unsigned char *)(uintptr_t)a->out_buf)[i] = (unsigned char)(h >> (8 * (i & 7))) ^ (unsigned char)i;
    snprintf((char *)(uintptr_t)a->out_entry, MADEIRA_IR_ENTRY_MAX, d[1] & 2 ? "main_%016llx_with_a_name_that_is_longer_than_a_pipeline_can_hold" : "main_%016llx", (unsigned long long)h);
    x = h * 31; a->ret_status = MADEIRA_IR_OK; a->ret_stage = (UINT32)x & 7;
    a->ret_vs_input_count = x % 5; a->ret_loc_count = (x >> 9) % 6; a->ret_air_nranges = a->ret_backend == MADEIRA_IR_BACKEND_AIRCONV ? 1 + (x >> 13) % 5 : 0;
    a->ret_tg_size[0] = 1 + (x >> 20) % 64; a->ret_tg_size[1] = 1 + (x >> 26) % 8; a->ret_tg_size[2] = 1 + (x >> 30) % 4;
    a->ret_cb_table_bind = (UINT32)(x >> 5); a->ret_arg_table_bind = (UINT32)(x >> 7); a->ret_arg_qwords = (UINT32)(x >> 11); a->ret_air_slot_mask = (UINT32)(x >> 15);
    if (a->out_vs_inputs) for (q = 0; q < a->ret_vs_input_count && q < a->vs_input_cap; q++) memset(&((struct madeira_ir_vs_input *)(uintptr_t)a->out_vs_inputs)[q], (int)(x >> q), sizeof(struct madeira_ir_vs_input));
    if (a->out_locs) for (q = 0; q < a->ret_loc_count && q < a->loc_cap; q++) memset(&((struct madeira_ir_loc *)(uintptr_t)a->out_locs)[q], (int)(x >> (q + 8)), sizeof(struct madeira_ir_loc));
    if (a->out_air_ranges) for (q = 0; q < a->ret_air_nranges && q < a->air_range_cap; q++) memset(&((struct madeira_ir_air_range *)(uintptr_t)a->out_air_ranges)[q], (int)(x >> (q + 3)), sizeof(struct madeira_ir_air_range));
}
static void mad_rsig_miss_log(const char *t, const struct mad_rootsig *r, const void *d, SIZE_T n) { (void)t; (void)r; (void)d; (void)n; }
static const char *mad_ir_status_name(UINT32 s) { (void)s; return ""; }
''' + conv + share + lz + stage + r'''
/* One request, everything by value; its pointers are made anew for every call. */
struct req {
    unsigned char dxil[90], vs[70]; UINT dxil_len, vs_len;
    struct madeira_ir_root_param params[3]; struct madeira_ir_root_range ranges[3]; struct madeira_ir_static_sampler samplers[2]; UINT np, nr, ns;
    struct madeira_ir_input_layout lay; int kind, entry, air, vsin_cap; UINT topology, smask, flags, unorm;   /* kind 0 VS, 1 PS, 2 CS */
};
#define NAMED 24
static unsigned rnd(unsigned *s) { *s = *s * 1664525u + 1013904223u; return *s >> 8; }
static void req_new(struct req *r, unsigned seed) {
    unsigned s = seed * 7919u + 13, i;
    memset(r, 0, sizeof *r);
    r->kind = seed % 3; r->dxil_len = 34 + rnd(&s) % 56; for (i = 0; i < r->dxil_len; i++) r->dxil[i] = (unsigned char)rnd(&s);
    r->dxil[0] = seed % 41 == 40 ? REFUSED : 1; r->dxil[1] &= 0xfd; if (seed % 17 == 16) r->dxil[1] |= 2;
    r->np = 1 + rnd(&s) % 3; r->nr = 1 + rnd(&s) % 3; r->ns = rnd(&s) % 3; r->air = 1;
    for (i = 0; i < r->np; i++) { r->params[i].type = rnd(&s) % 5; r->params[i].shader_register = rnd(&s) % 9; }
    for (i = 0; i < r->nr; i++) { r->ranges[i].range_type = rnd(&s) % 4; r->ranges[i].num_descriptors = 1 + rnd(&s) % 8; r->ranges[i].table_offset = i * 8; }
    for (i = 0; i < r->ns; i++) { r->samplers[i].filter = rnd(&s) % 90; r->samplers[i].max_lod = (float)(rnd(&s) % 15); }
    if (r->kind == 0) { r->lay.n = 1 + rnd(&s) % 3; r->vsin_cap = 32; for (i = 0; i < r->lay.n; i++) { r->lay.el[i].semantic[0] = (char)('A' + i); r->lay.el[i].format = rnd(&s) % 99; } }
    if (r->kind == 1) { r->vs_len = 34 + rnd(&s) % 36; for (i = 0; i < r->vs_len; i++) r->vs[i] = (unsigned char)rnd(&s); r->smask = ~0u; r->flags = rnd(&s) & 3; r->unorm = rnd(&s) & 255; }
}
/* the n-th way to differ from r in one input (0: none); fields a kind does not have are left alone */
static const char *req_vary(struct req *r, int n) {
    switch (n) {
    case 1: r->dxil[r->dxil_len - 1] ^= 1; return "last shader byte";
    case 2: r->dxil[2] ^= 0x80; return "an early shader byte";
    case 3: r->dxil[r->dxil_len++] = 0; return "a zero byte more";
    case 4: r->params[r->np - 1].visibility ^= 1; return "a root parameter";
    case 5: r->ranges[0].register_space ^= 4; return "a range";
    case 6: if (r->nr > 1) r->nr--; return "one range less";
    case 7: if (r->np > 1) r->np--; return "one root parameter less";
    case 8: if (r->ns) r->samplers[r->ns - 1].mip_lod_bias += 1; return "a static sampler";
    case 9: if (r->ns < 2) r->ns++; return "one static sampler more";
    case 10: if (r->kind == 0) r->lay.el[r->lay.n - 1].offset ^= 4; return "the input layout";
    case 11: if (r->kind == 0) r->lay.n--; return "one input element less";
    case 12: if (r->kind == 1) r->smask ^= 2; return "the sample mask";
    case 13: if (r->kind == 1) r->flags ^= 1; return "the pixel flags";
    case 14: if (r->kind == 1) r->unorm ^= 1; return "the UNORM mask";
    case 15: if (r->kind == 1) r->vs[3] ^= 1; return "the paired vertex shader";
    case 16: r->topology ^= 2; return "the topology";
    case 17: r->entry ^= 1; return "the entry name";
    case 18: r->air ^= 1; return "the DXBC tables asked for";
    case 19: if (r->kind == 0) r->vsin_cap = 1; return "room for one vertex input";
    case 20: if (r->kind == 0) r->vsin_cap = 0; return "no vertex inputs asked for";
    case 21: if (r->kind == 1) { r->kind = 3; } return "no pixel facts";
    default: return "nothing";
    }
}
static struct mad_device dev = { 1 };
struct got { obj_handle_t fn, lib; struct mad_lzkey lz; char name[MADEIRA_IR_ENTRY_MAX]; };
/* asks, and compares every output with what the converter gives for these inputs; returns 0 for a refusal */
static int ask(const struct req *r, int lzmode, int unb, struct got *g, const char *why) {
    struct req *m = malloc(sizeof *m); struct mad_rootsig *rs = calloc(1, sizeof *rs);
    unsigned char *dx = malloc(r->dxil_len), *vb = malloc(r->vs_len + 1);
    struct madeira_ir_vs_input vi[32]; struct madeira_ir_loc lo[MAD_LOC_MAX]; unsigned nvi = 99, nlo = 99; UINT tg[3] = { 0, 0, 0 };
    struct mad_convert_opts o; struct mad_air_out *ao = malloc(2 * sizeof *ao), *want_ao = ao + 1; struct madeira_ir_convert_args w;
    static const char *const entries[2] = { "mainA", "mainB" };
    unsigned char lib[256]; char name[MADEIRA_IR_ENTRY_MAX]; struct madeira_ir_vs_input wvi[32]; struct madeira_ir_loc wlo[MAD_LOC_MAX]; int same;
    *m = *r; memcpy(dx, r->dxil, r->dxil_len); memcpy(vb, r->vs, r->vs_len);
    rs->params = m->params; rs->nparams = m->np; rs->ranges = m->ranges; rs->nranges = m->nr; rs->samplers = m->ns ? m->samplers : NULL; rs->nsamplers = m->ns; rs->unb_state = unb;
    memset(&o, 0, sizeof o); memset(g, 0, sizeof *g); memset(vi, 0, sizeof vi); memset(lo, 0, sizeof lo); memset(ao, 0x5a, sizeof *ao);
    o.name_out = g->name; o.name_cap = sizeof g->name; o.topology = m->topology; if (m->air) o.air = ao;
    if (m->kind == 0 && m->lay.n) o.layout = &m->lay;
    if (m->kind == 1) { o.ps_valid = 1; o.ps_sample_mask = m->smask; o.ps_flags = m->flags; o.ps_unorm_mask = m->unorm; }
    if (m->vs_len) { o.vs_bc = vb; o.vs_bc_len = m->vs_len; }
    if (lzmode) o.lz = &g->lz;
    /* the right answer */
    mad_fill_convert_inputs(&w, rs, dx, m->dxil_len, entries[m->entry], &o);
    w.out_buf = (uintptr_t)lib; w.out_cap = sizeof lib; w.out_entry = (uintptr_t)name; name[0] = 0; memset(want_ao, 0, sizeof *want_ao);
    memset(wvi, 0, sizeof wvi); memset(wlo, 0, sizeof wlo); if (m->vsin_cap) { w.out_vs_inputs = (uintptr_t)wvi; w.vs_input_cap = m->vsin_cap; }
    w.out_locs = (uintptr_t)wlo; w.loc_cap = MAD_LOC_MAX; if (m->air) w.out_air_ranges = (uintptr_t)want_ao->ranges;
    struct madeira_ir_root_range *sized = dx[0] == 0xED ? mad_unb_sized_copy(rs) : NULL;
    if (sized) w.ranges = (uintptr_t)sized;
    MadeiraIRConvert(&w); __atomic_sub_fetch(&nconv, 1, __ATOMIC_SEQ_CST);
    g->fn = mad_convert_stage_opts(&dev, rs, dx, m->dxil_len, entries[m->entry], &g->lib, "T", m->vsin_cap ? vi : NULL, m->vsin_cap, &nvi, tg, lo, &nlo, &o);
    if (sized) { EXPECT(!strncmp(g->name, "main_", 5), "%s: a retried stage has no name", why); }
    if (w.ret_status != MADEIRA_IR_OK) {
        EXPECT(!g->fn && !g->lib && !g->lz.bare, "%s: a refused stage was answered", why);
    } else {
        EXPECT(g->fn || g->lz.bare, "%s: no answer", why);
        same = !strcmp(g->name, name) && nvi == MAD_SC_MIN(w.ret_vs_input_count, (UINT)m->vsin_cap) && nlo == w.ret_loc_count && !memcmp(tg, w.ret_tg_size, sizeof tg);
        EXPECT(same && !memcmp(vi, wvi, sizeof vi) && !memcmp(lo, wlo, sizeof lo), "%s: another stage's name or reflection", why);
        if (m->air) {
            want_ao->backend = w.ret_backend; want_ao->cb_bind = w.ret_cb_table_bind; want_ao->arg_bind = w.ret_arg_table_bind;
            want_ao->arg_qwords = w.ret_arg_qwords; want_ao->nranges = w.ret_air_nranges; want_ao->slot_mask = w.ret_air_slot_mask;
            EXPECT(!memcmp(ao, want_ao, sizeof *ao), "%s: another stage's DXBC tables", why);
        }
        if (g->fn) EXPECT(objs[g->fn].lib == g->lib && objs[g->lib].len == w.ret_len && !memcmp(objs[g->lib].data, lib, w.ret_len), "%s: ANOTHER SHADER", why);
        if (g->lz.ok) {
            struct mad_pso p; obj_handle_t l = 0, f = 0; UINT64 k[2];
            struct madeira_ir_convert_args b = w; b.ranges = (uintptr_t)(sized ? sized : rs->ranges);
            mad_sc_key(&b, k); EXPECT(k[0] == g->lz.key[0] && k[1] == g->lz.key[1], "%s: another file's key", why);
            memset(&p, 0, sizeof p);
            EXPECT(mad_lzlib_stage(&p, g->lz.key, g->name, &l, &f) && objs[l].len == w.ret_len && !memcmp(objs[l].data, lib, w.ret_len), "%s: the file read back is ANOTHER SHADER", why);
            if (f) NSObject_release(f); if (l) NSObject_release(l);
        }
    }
    free(sized); memset(dx, 0xcc, m->dxil_len); memset(vb, 0xcc, m->vs_len); memset(m, 0xcc, sizeof *m); free(dx); free(vb); free(m); free(rs); free(ao);
    return w.ret_status == MADEIRA_IR_OK;
}
static void drop(struct got *g) { if (g->fn) NSObject_release(g->fn); if (g->lib) NSObject_release(g->lib); }
static int once(const struct req *r, int lzmode, const char *why) { struct got g; int a = ask(r, lzmode, 0, &g, why); drop(&g); return a; }

/* every field a request can differ in, also those the memo's own stages leave at 0, changes the memo's key */
static void every_input(void) {
    static struct madeira_ir_input_layout l; static struct madeira_ir_root_param p[2]; static struct madeira_ir_root_range g[2]; static struct madeira_ir_static_sampler s[2];
    static char b[5][40], os[2][8] = { "18.0", "26.0" }; struct madeira_ir_convert_args a, z; UINT64 k[2], j[2]; int i, n = 0;
    memset(&a, 0, sizeof a); l.n = 31;
    for (i = 0; i < 5; i++) memset(b[i], 'a' + i, 40);
    a.dxil = (uintptr_t)b[0]; a.dxil_len = 40; a.vs_bytecode = (uintptr_t)b[1]; a.vs_bytecode_len = 40; a.hs_bytecode = (uintptr_t)b[2]; a.hs_bytecode_len = 40;
    a.ds_bytecode = (uintptr_t)b[3]; a.ds_bytecode_len = 40; a.gs_bytecode = (uintptr_t)b[4]; a.gs_bytecode_len = 40; a.entry_point = (uintptr_t)"main";
    a.params = (uintptr_t)p; a.num_params = 2; a.ranges = (uintptr_t)g; a.num_ranges = 2; a.samplers = (uintptr_t)s; a.num_samplers = 2; a.layout = (uintptr_t)&l;
    a.os_version = (uintptr_t)os[0]; a.out_vs_inputs = (uintptr_t)b; a.vs_input_cap = 32; a.out_locs = (uintptr_t)b; a.loc_cap = MAD_LOC_MAX;
    mad_stm_key(&a, k);
#define DIFFERS(what, change) do { z = a; change; mad_stm_key(&z, j); n++; EXPECT(k[0] != j[0] && k[1] != j[1], "the memo's key misses %s", what); } while (0)
#define FLIP(what, x) do { DIFFERS(what, (x) ^= 1); (x) ^= 1; } while (0)
    FLIP("the converter's identity", g_sc_stamp[0]); FLIP("the converter's switches", g_sc_rt[95]);
    FLIP("the shader", b[0][39]); FLIP("the paired vertex shader", b[1][20]); FLIP("the hull shader", b[2][0]); FLIP("the domain shader", b[3][39]); FLIP("the geometry shader", b[4][39]);
    FLIP("a root parameter", p[1].reserved); FLIP("a range", g[1].table_offset); FLIP("a sampler", s[1].visibility); FLIP("an input element", l.el[30].attr_format);
    DIFFERS("the element count past 31", l.n = 33); l.n = 31;
    DIFFERS("the entry name", z.entry_point = (uintptr_t)"mail"); DIFFERS("a missing entry name", z.entry_point = 0); DIFFERS("a missing layout", z.layout = 0);
    DIFFERS("the parameter count", z.num_params--); DIFFERS("the range count", z.num_ranges--); DIFFERS("the sampler count", z.num_samplers--);
    DIFFERS("the shader's length", z.dxil_len--); DIFFERS("the root flags", z.root_flags = 1); DIFFERS("the system", z.target_os = 2); DIFFERS("the GPU family", z.gpu_family = 9);
    DIFFERS("the system version", z.os_version = (uintptr_t)os[1]); DIFFERS("geometry emulation", z.gs_emulation = 1); DIFFERS("the topology", z.input_topology = 3);
    DIFFERS("pixel facts given", z.ps_valid = 1); DIFFERS("the sample mask", z.ps_sample_mask = 1); DIFFERS("the pixel flags", z.ps_flags = 1); DIFFERS("the UNORM mask", z.ps_unorm_output_mask = 1);
    DIFFERS("the tessellation stage", z.tess_stage = 1); DIFFERS("the index format", z.tess_index_format = 1); DIFFERS("the geometry stage", z.gs_stage = 1); DIFFERS("the strip flag", z.gs_strip = 1);
    DIFFERS("the DXBC tables", z.out_air_ranges = 1); DIFFERS("the hull's DXBC tables", z.out_air_ranges2 = 1); DIFFERS("room for vertex inputs", z.vs_input_cap = 31);
    DIFFERS("vertex inputs asked for", z.out_vs_inputs = 0); DIFFERS("locations asked for", z.out_locs = 0);
    z = a; z.out_buf = 5; z.out_cap = 9; z.out_entry = 5; mad_stm_key(&z, j); EXPECT(k[0] == j[0] && k[1] == j[1], "the key depends on an address");
    EXPECT(n == 38, "%d inputs", n);
}
static int lzmode_all;
static void *worker(void *arg) {
    unsigned s = (unsigned)(uintptr_t)arg * 977 + 5; int i; thr = 1;
    for (i = 0; i < 2500; i++) { struct req r; unsigned v = rnd(&s) % 30; req_new(&r, rnd(&s) % 40); once(&r, lzmode_all, (req_vary(&r, (int)v), "threads")); }
    free(mad_sc_memo_get()); return NULL;
}
int main(int c, char **v) {
    const char *mode = c > 1 ? v[1] : ""; int i, n, reads, convs, lzm = 0, on; struct req r, q; struct got g; UINT64 k[2]; pthread_t t[8];
    objs = calloc(NOBJ, sizeof *objs); nobj = 0;
    if (strstr(mode, "off")) cfg_memo = 0;
    if (strstr(mode, "noshare")) cfg_share = 0;
    if (strstr(mode, "lz")) lzm = cfg_lz = 1;
    if (strstr(mode, "warm")) cfg_warm = 2;
    if (strstr(mode, "unb")) cfg_unb = 1;
    lzmode_all = lzm; on = cfg_memo && (lzm ? !cfg_warm : cfg_share);
    snprintf(g_sc_stamp, sizeof g_sc_stamp, "stamp"); snprintf(g_sc_rt, sizeof g_sc_rt, "rt");
    if (cfg_memo) { mad_mh_init(); g_stm_on = 1; }
    g_sc_on = 1;

    {   /* the files keep their names: the key of one fixed request, as computed before pso-stage-memo */
        struct madeira_ir_convert_args a; struct madeira_ir_input_layout l; struct madeira_ir_root_param p = { 3, 1, 2, 0, 0, 1, 0, 0 };
        memset(&a, 0, sizeof a); memset(&l, 0, sizeof l); l.n = 2; l.el[1].format = 6;
        a.dxil = (uintptr_t)"DXBC some shader"; a.dxil_len = 16; a.params = (uintptr_t)&p; a.num_params = 1; a.os_version = (uintptr_t)"18.0"; a.target_os = 1; a.gpu_family = 1009;
        a.layout = (uintptr_t)&l; a.ps_valid = 1; a.ps_sample_mask = 0xffffffffu;
        mad_sc_key(&a, k);
        EXPECT(k[0] == 0xb644dc1bdb95600bull && k[1] == 0xf414f1e739ddf1ebull, "the cache file's name changed: %016llx%016llx", (unsigned long long)k[0], (unsigned long long)k[1]);
    }
    if (cfg_memo) every_input();
    for (i = 0; i < 60; i++) { req_new(&r, i); once(&r, lzm, "first"); }                      /* converted and stored */
    reads = nreads; convs = nconv; n = 0;
    for (i = 0; i < 60; i++) {
        int long_name; req_new(&r, i); long_name = r.dxil[1] & 2; if (r.dxil[0] == REFUSED) continue;
        ask(&r, lzm, 0, &g, "again"); n += lzm ? g.lz.bare : 1;
        if (lzm && on) EXPECT(!!g.lz.bare == !long_name, "a stage with a%s name was%s answered without its library", long_name ? " long" : " short", g.lz.bare ? "" : " not");
        drop(&g);
    }
    if (on && !lzm) EXPECT(nreads == reads, "repeats read %d files", nreads - reads);
    if (!on) EXPECT(nreads > reads && !g_stm_hits, "the old path was not taken");
    EXPECT(nconv == convs, "repeats were converted %d times", nconv - convs);
    /* one input different at a time, from every base, in both orders */
    for (i = 0; i < 60; i++) for (n = 1; n < NAMED; n++) {
        const char *why; req_new(&r, i); q = r; why = req_vary(&q, n);
        once(&q, lzm, why); once(&r, lzm, why); once(&q, lzm, why);
    }
    /* a file deleted, then one damaged, while the game runs: the stage is still right (lz: and stored again) */
    req_new(&r, 3); once(&r, lzm, "before the deletion");
    for (i = 0; i < nfiles; i++) { free(files[i].blob); files[i].blob = NULL; }
    convs = nconv; ask(&r, lzm, 0, &g, "file deleted"); EXPECT(!g.lz.bare, "a deleted file was promised"); drop(&g);
    if (on && !lzm) EXPECT(nconv == convs, "converted although the library is in memory");
    if (lzm) EXPECT(nconv == convs + 1, "a deleted file is written again");
    if (lzm && on) { ask(&r, lzm, 0, &g, "file back"); EXPECT(g.lz.bare, "remembered again once the file is back"); drop(&g); }
    /* the disk is full: nothing is promised to pso-lazy-libs */
    write_fails = 1; req_new(&r, 7001); r.dxil[0] = 1; for (i = 0; i < 3; i++) { ask(&r, lzm, 0, &g, "disk full"); EXPECT(!g.lz.ok && !g.lz.bare, "no file, but promised"); drop(&g); } write_fails = 0;
    /* a refusal is not remembered */
    req_new(&r, 40); EXPECT(r.dxil[0] == REFUSED && !once(&r, lzm, "refused") && !once(&r, lzm, "refused again"), "refused twice");
    refusing = 0; EXPECT(once(&r, lzm, "accepted later"), "a refusal was remembered"); once(&r, lzm, "accepted, again"); refusing = 1;
    /* msc-unbounded-retry: converted with sized ranges after a refusal, then sized first */
    if (cfg_unb) for (i = 0; i < 4; i++) { req_new(&r, 9000 + i); r.dxil[0] = 0xED; r.ranges[0].num_descriptors = 0xffffffffu; for (n = 0; n < 4; n++) { ask(&r, lzm, n > 1, &g, "sized ranges"); drop(&g); } }
    if (on) EXPECT(g_stm_hits > 0, "never answered from memory");
    if (on && strstr(mode, "full")) {   /* more stages than fit: memory stays bounded and answers stay right */
        for (i = 0; i < 27000; i++) { req_new(&r, 100000 + 3 * i); r.dxil[0] = 1; r.dxil_len = 40; memcpy(r.dxil + 4, &i, 4); once(&r, lzm, "filling"); if (!(i % 9)) once(&r, lzm, "filling, again"); if (nfiles > 150000) break; nfiles = 0; }
        EXPECT(g_stm_resets > 0 && g_stm_used <= MAD_STM_BYTES && g_stm_n < MAD_STM_SLOTS, "the memo grew without a bound");
    }
    for (i = 0; i < 8; i++) pthread_create(&t[i], NULL, worker, (void *)(uintptr_t)(i + 1));
    for (i = 0; i < 8; i++) pthread_join(t[i], NULL);
    /* what is left: one reference per library and function in the shared table */
    for (n = 0, i = 1; i <= nobj; i++) n += objs[i].refs; for (i = 0; i < (int)g_libshare_cap; i++) if (g_libshare[i].lib) n -= 2;
    n -= 0; for (i = 1; i <= nobj; i++) if (objs[i].refs > 1) n += 1000;
    EXPECT(n == 0, "references left over: %d", n);
    printf("%s %s: %d conversions, %d reads, %ld answered from memory\n", bad ? "BAD " : "fine", mode, nconv, nreads, (long)g_stm_hits);
    return bad != 0;
}
'''


def build(tmp, name, text, extra=()):
    exe = tmp / name
    (tmp / (name + ".c")).write_text(text)
    p = subprocess.run([cc, "-std=gnu11", "-O1", "-w", "-I" + str(root / "madeira-d3d12/src"), *extra,
                        "-o", str(exe), str(tmp / (name + ".c")), "-lpthread"], capture_output=True, text=True)
    return exe, p


modes = ["default", "off", "noshare", "lz", "lz-off", "lz-warm", "unb", "lz-unb", "full", "lz-full"]
cc = shutil.which("clang") or shutil.which("cc") or shutil.which("gcc")
if not cc:
    check("a host C compiler", False)
else:
    with tempfile.TemporaryDirectory() as t:
        tmp = Path(t)
        san = ["-fsanitize=" + next((a[6:] for a in sys.argv if a.startswith("--san=")), "address,undefined"), "-fno-sanitize-recover=undefined"]
        exe, p = build(tmp, "memo", harness, san)
        check("builds with sanitizers" + ("" if p.returncode == 0 else ":\n" + p.stderr[-3000:]), p.returncode == 0)
        if p.returncode == 0:
            with ThreadPoolExecutor(2) as ex:
                for m, r in zip(modes, ex.map(lambda m: subprocess.run([str(exe), m], capture_output=True, text=True), modes)):
                    out = (r.stdout + r.stderr).strip()
                    check(m + ": " + (out if r.returncode == 0 else "\n" + out[-2500:]), r.returncode == 0)
        if "--mutants" in sys.argv:
            body = cut("static void mad_sc_key_from(", "\n}\n")
            parts = [l for l in body.split("\n") if "mad_sc_feed" in l]
            part = '    mad_sc_feed_u64(&h, ((UINT64)(a->out_vs_inputs ? a->vs_input_cap : 0) << 1) | (a->out_locs != 0));\n'
            # "} else" feeds a mark for "no layout"; the layout's own feeds already differ from none
            muts = [(l.strip()[:70], harness.replace(body, body.replace(l, "    if (!h.mem) { " + l.strip() + " }", 1)))
                    for l in parts if not l.strip().startswith("}")]
            muts.append(("the shape of the outputs", harness.replace(part, "")))
            muts.append(("the bytes after the last full step", harness.replace("    if (n) { memcpy(last, c, n);", "    if (0) { memcpy(last, c, n);")))

            def mutant(iw):
                i, (what, text) = iw
                exe, p = build(tmp, "mut%d" % i, text)
                return what, text != harness and p.returncode == 0, any(subprocess.run([str(exe), m], capture_output=True).returncode == 1 for m in ("default", "lz"))
            with ThreadPoolExecutor(2) as ex:
                for what, built, caught in ex.map(mutant, enumerate(muts)):
                    check("a wrong answer is caught without: " + what, built and caught)

print("PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
