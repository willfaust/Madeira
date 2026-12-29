/* SPDX-License-Identifier: GPL-3.0-only
 * Copyright 2026 thebcd69 (BCD); BCD Material: additional terms under GPL-3.0 section 7 apply, see LICENSE-BCD.md.
 * Modified for Madeira in December 2026. The Direct3D 12 side of Lossless Scaling frame generation, cut out of
 * madeira_d3d12.c (bridge.inc, made by check-lossless-scaling.py) and run with stand-ins for the Metal calls. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
typedef uint32_t UINT; typedef uint64_t UINT64; typedef long LONG; typedef void *HMODULE; typedef uint64_t obj_handle_t; typedef unsigned long DWORD;
enum { WMTBlitCommandCopyFromTextureToTexture = 7 };
struct wmtcmd_base { int type; };
struct wmtcmd_blit_copy_from_texture_to_texture { int type; obj_handle_t src; struct { UINT64 width, height, depth; } src_size; obj_handle_t dst; };
struct mad_device { obj_handle_t mtl_queue, enc_fence; };
struct mad_queue { struct mad_device *device; };
struct mad_resource { obj_handle_t texture; UINT width, height; };
struct mad_swapchain { struct mad_queue *queue; struct { UINT Format; } desc; obj_handle_t fx_scaler, fx_out, layer; UINT fx_w, fx_h; };
static char g_ops[16384], g_log[8192];
static void op(const char *fmt, ...) { va_list ap; size_t n = strlen(g_ops); va_start(ap, fmt); vsnprintf(g_ops + n, sizeof g_ops - n, fmt, ap); va_end(ap); strcat(g_ops, " | "); }
static void d3d12_log(const char *fmt, ...) { va_list ap; size_t n = strlen(g_log); va_start(ap, fmt); vsnprintf(g_log + n, sizeof g_log - n, fmt, ap); va_end(ap); }
static LONG InterlockedIncrement(LONG *v) { return ++*v; }
static int g_sd_state, g_fence_strict; static void mad_strict_cb_wait(struct mad_device *d, obj_handle_t cb) { (void)d; op("cb%llu: strict wait", (unsigned long long)cb); }
static unsigned g_enc_seq; static int g_f6_used; enum { F6_RENDER, F6_BLIT, F6_COMPUTE };
static void f6_encode(obj_handle_t enc, int kind, obj_handle_t *f, int n, obj_handle_t update) { (void)kind; (void)f; (void)n; (void)update; op("cb%llu: wait for the frame's fence", (unsigned long long)(enc >> 8)); }
/* the environment and the bridge */
static const char *g_env_ctl; static int g_have_dll = 1, g_have_bridge = 1, g_env_reads, g_loads;
static DWORD GetEnvironmentVariableA(const char *name, char *buf, DWORD n) { (void)buf; (void)n; g_env_reads++; return (!strcmp(name, "MADEIRA_LSFG_CTL") && g_env_ctl) ? (DWORD)strlen(g_env_ctl) : 0; }
static HMODULE LoadLibraryA(const char *name) { g_loads++; return (g_have_dll && !strcmp(name, "d3d11.dll")) ? (HMODULE)0x11 : NULL; }
struct lsfg_bridge_frame;
static int g_begin_answer = 1, g_run_answer = 1, g_begins, g_runs, g_aborts;
static int fake_begin(struct lsfg_bridge_frame *f);
static int fake_run(struct lsfg_bridge_frame *f);
static void fake_abort(struct lsfg_bridge_frame *f);
static void *GetProcAddress(HMODULE m, const char *name) {
  (void)m;
  if (!g_have_bridge) return NULL;
  return !strcmp(name, "DXMTLsfgBegin") ? (void *)fake_begin : !strcmp(name, "DXMTLsfgRun") ? (void *)fake_run : !strcmp(name, "DXMTLsfgAbort") ? (void *)fake_abort : NULL;
}
/* Metal */
static obj_handle_t g_next_cb = 1; static int g_no_cb, g_no_drawable_after = 99, g_drawables, g_passes_done = 1;
static UINT64 g_event[8];
static obj_handle_t MTLCommandQueue_commandBuffer(obj_handle_t q) { (void)q; return g_no_cb ? 0 : g_next_cb++; }
static obj_handle_t MTLCommandBuffer_blitCommandEncoder(obj_handle_t cb) { return cb << 8; }
static void MTLBlitCommandEncoder_encodeCommands(obj_handle_t enc, const struct wmtcmd_base *c) {
  const struct wmtcmd_blit_copy_from_texture_to_texture *t = (const void *)c;
  op("cb%llu: copy %llu -> %llu (%llux%llu)", (unsigned long long)(enc >> 8), (unsigned long long)t->src, (unsigned long long)t->dst, (unsigned long long)t->src_size.width, (unsigned long long)t->src_size.height);
}
static void MTLCommandEncoder_endEncoding(obj_handle_t enc) { (void)enc; }
static void MTLCommandBuffer_encodeSignalEvent(obj_handle_t cb, obj_handle_t ev, UINT64 v) { op("cb%llu: signal event %llu = %llu", (unsigned long long)cb, (unsigned long long)ev, (unsigned long long)v); }
static void MTLCommandBuffer_encodeWaitForEvent(obj_handle_t cb, obj_handle_t ev, UINT64 v) { op("cb%llu: wait event %llu = %llu", (unsigned long long)cb, (unsigned long long)ev, (unsigned long long)v); }
static void MTLCommandBuffer_encodeSpatialScale(obj_handle_t cb, obj_handle_t sc, obj_handle_t in, obj_handle_t out, obj_handle_t f) { (void)sc; (void)f; op("cb%llu: MetalFX %llu -> %llu", (unsigned long long)cb, (unsigned long long)in, (unsigned long long)out); }
static void MTLCommandBuffer_presentDrawable(obj_handle_t cb, obj_handle_t d) { op("cb%llu: present drawable %llu", (unsigned long long)cb, (unsigned long long)d); }
static void MTLCommandBuffer_commit(obj_handle_t cb) { op("cb%llu: commit", (unsigned long long)cb); }
static int MTLSharedEvent_waitUntilSignaledValue(obj_handle_t ev, UINT64 v, UINT ms) { op("CPU waits up to %u ms for event %llu = %llu", ms, (unsigned long long)ev, (unsigned long long)v); return g_passes_done; }
static UINT64 MTLSharedEvent_signaledValue(obj_handle_t ev) { return g_event[ev & 7]; }
static void MTLSharedEvent_signalValue(obj_handle_t ev, UINT64 v) { g_event[ev & 7] = v; op("CPU signals event %llu = %llu", (unsigned long long)ev, (unsigned long long)v); }
static obj_handle_t MetalLayer_nextDrawable(obj_handle_t layer) { (void)layer; if (g_drawables >= g_no_drawable_after) { op("no drawable"); return 0; } return 900 + ++g_drawables; }
static obj_handle_t MetalDrawable_texture(obj_handle_t d) { return d + 1000; }
#include "bridge.inc"

static int fake_begin(struct lsfg_bridge_frame *f) {
  g_begins++;
  if (!g_begin_answer) return 0;
  f->input_texture = 50; f->input_event = 1; f->input_value = (UINT64)g_begins;
  op("bridge: begin %ux%u format %u", f->width, f->height, f->dxgi_format);
  return 1;
}
static int fake_run(struct lsfg_bridge_frame *f) {
  int i;
  g_runs++;
  op("bridge: run");
  for (i = 0; i < g_run_answer; i++) f->out_texture[i] = 60 + (UINT64)i;
  f->out_event = 2; f->out_value = (UINT64)g_runs; f->done_event = 3; f->done_value = (UINT64)g_runs; f->count = (UINT)g_run_answer;
  return g_run_answer;
}
static void fake_abort(struct lsfg_bridge_frame *f) { (void)f; g_aborts++; op("bridge: abort"); }
static int fails;
static void expect(int c, const char *m) { printf("%s %s\n", c ? "ok  " : "FAIL", m); if (!c) { fails++; printf("     ops: %s\n     log: %s\n", g_ops, g_log); } }
static void reset(void) { g_ops[0] = 0; g_log[0] = 0; g_next_cb = 1; g_drawables = 0; }
static struct mad_device dev = { 5, 0 };
static struct mad_queue queue = { &dev };
static struct mad_swapchain sc = { &queue, { 87 }, 0, 0, 77, 0, 0 }, other = { &queue, { 87 }, 0, 0, 78, 0, 0 };
static struct mad_resource back = { 40, 1920, 1080 }, tiny = { 41, 320, 200 };
/* what mad_present_run does with the two functions */
static UINT present(struct mad_swapchain *s, struct mad_resource *src) {
  struct lsfg_bridge_frame lf;
  UINT ngen = mad_lsfg_before(s, src, &lf);
  if (ngen) mad_lsfg_show(s, &lf, ngen, src->width, src->height);
  return ngen;
}
int main(int argc, char **argv) {
  int phase = argc > 1 ? atoi(argv[1]) : 0, i;
  if (phase == 0) {   /* the app did not set the variable */
    for (i = 0; i < 1000; i++) present(&sc, &back);
    expect(g_lsfg.state == -1 && g_env_reads == 1 && g_loads == 0 && g_begins == 0 && !g_ops[0] && !g_log[0],
           "without MADEIRA_LSFG_CTL: the first Present reads the variable, then 999 more do nothing at all: nothing loaded, no call, no line");
    return fails ? 1 : 0;
  }
  g_env_ctl = "C:\\ProgramData\\Madeira\\lsfg.ctl";
  if (phase == 1) {   /* the session's d3d11.dll is upstream's: no bridge */
    g_have_bridge = 0;
    for (i = 0; i < 100; i++) present(&sc, &back);
    expect(g_lsfg.state == -1 && g_loads == 1 && !g_ops[0] && strstr(g_log, "d3d11.dll has no bridge (functions missing") && strstr(g_log, "\n") == g_log + strlen(g_log) - 1,
           "a d3d11.dll without the bridge: looked up once, one line says so, nothing more ever happens");
    return fails ? 1 : 0;
  }
  /* ---- the bridge is there */
  expect(present(&sc, &tiny) == 0 && g_begins == 0 && g_lsfg.sc == NULL, "a 320x200 swap chain (a probe or helper window) is not followed");
  g_begin_answer = 0; reset();
  expect(present(&sc, &back) == 0 && g_begins == 1 && !g_ops[0] && g_lsfg.sc == (const void *)&sc && strstr(g_log, "follows swap chain"),
         "the first large swap chain is followed; the bridge says no (game fast enough, switched off): no command buffer, nothing presented");
  expect(present(&other, &back) == 0 && g_begins == 1, "another swap chain is not asked about at all");
  g_begin_answer = 1; g_run_answer = 2; reset();
  expect(present(&sc, &back) == 2 && !strcmp(g_ops,
         "bridge: begin 1920x1080 format 87 | cb1: copy 40 -> 50 (1920x1080) | cb1: signal event 1 = 2 | cb1: commit | bridge: run | CPU waits up to 40 ms for event 2 = 1 | "
         "cb2: wait event 2 = 1 | cb2: copy 60 -> 1901 (1920x1080) | cb2: present drawable 901 | cb2: commit | "
         "cb3: wait event 2 = 1 | cb3: copy 61 -> 1902 (1920x1080) | cb3: signal event 3 = 1 | "
         "cb3: present drawable 902 | cb3: commit | "),
         "two generated pictures: the game's picture is copied, signalled and committed before the passes run; each generated picture goes out from a buffer of its own after the passes' event; the last signals done");
  g_run_answer = 1; g_passes_done = 0; reset();
  expect(present(&sc, &back) == 1 && strstr(g_ops, "CPU waits up to 40 ms") && strstr(g_ops, "CPU signals event 3 = 2") && !strstr(g_ops, "present drawable")
         && strstr(g_log, "the passes were not done after 40 ms"),
         "passes that are late: the frame goes without extra pictures, nothing waits on the GPU for them, and the bridge is told it may go on");
  g_passes_done = 1; g_run_answer = 3; g_no_drawable_after = 1; reset();
  expect(present(&sc, &back) == 3 && strstr(g_ops, "cb2: present drawable 901") && strstr(g_ops, "no drawable") && !strstr(g_ops, "cb3: present")
         && strstr(g_ops, "CPU signals event 3 = 3"), "the layer gives one drawable of three: one picture is shown and the bridge is not left waiting for the rest");
  g_no_drawable_after = 99; g_no_cb = 1; reset();
  expect(present(&sc, &back) == 0 && g_aborts == 1 && strstr(g_ops, "bridge: abort") && !strstr(g_ops, "bridge: run"), "no command buffer for the copy: the bridge is told, and no passes run");
  g_no_cb = 0; g_run_answer = 0; reset();
  expect(present(&sc, &back) == 0 && strstr(g_ops, "bridge: run") && !strstr(g_ops, "present"), "the passes made nothing (history not built yet, measure only): nothing extra is presented");
  g_run_answer = 1; g_f6_used = 1; dev.enc_fence = 9; reset();
  expect(present(&sc, &back) == 1 && strstr(g_ops, "cb1: wait for the frame's fence | cb1: copy 40 -> 50"), "with encoder fences in use the copy waits for the frame's batches first");
  g_f6_used = 0; dev.enc_fence = 0; g_sd_state = 1; g_fence_strict = 1; reset();
  expect(present(&sc, &back) == 1 && strstr(g_ops, "cb1: strict wait | cb1: copy 40 -> 50"), "with fence-strict the copy waits as the present does");
  g_sd_state = g_fence_strict = 0;
  sc.fx_scaler = 70; sc.fx_out = 71; sc.fx_w = 2880; sc.fx_h = 1620; reset();
  expect(present(&sc, &back) == 1 && strstr(g_ops, "cb2: wait event 2 = ") && strstr(g_ops, "cb2: MetalFX 60 -> 71 | cb2: copy 71 -> 1901 (2880x1620)"),
         "MetalFX upscaling in the swap chain: a generated picture is enlarged like the game's own before it is copied to the drawable");
  sc.fx_scaler = 0;
  /* the swap chain is released (what swap_Release does), a new one presents */
  if (g_lsfg.sc == (const void *)&sc) g_lsfg.sc = NULL;
  reset();
  expect(present(&other, &back) == 1 && g_lsfg.sc == (const void *)&other && present(&sc, &back) == 0, "after a release the next large swap chain is followed, and only that one");
  expect(g_env_reads == 1 && g_loads == 1, "the variable was read once and d3d11.dll looked up once for all of this");
  return fails ? 1 : 0;
}
