#!/usr/bin/env python3
"""dx11-capture: "Capture the next frame" in the games DXMT draws (dxmt/src/winemetal/unix/madeira_dx11_capture.h).

1. The hooks are in winemetal_unix.c and the app's text names the right games.
2. Every texel format of the sheets gives the same colour as the Direct3D 12 sheets' own code (madeira_d3d12.c), on random texels.
3. The shipped header runs as Objective-C against a stand-in Metal whose GPU runs encoders in the LATEST order the fences
   allow, so a picture taken without waiting shows a later pass. Pictures, index, memory limit, leaks and the off line are checked.
Parts 2 and 3 need clang and GCC's libobjc (libobjc-13-dev on Ubuntu)."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
unix_dir = root / 'dxmt/src/winemetal/unix'
unix = (unix_dir / 'winemetal_unix.c').read_text(errors='replace')
bad = 0


def check(what, good):
    global bad
    print(('ok   ' if good else 'FAIL ') + what)
    bad += not good


if not (unix_dir / 'madeira_dx11_capture.h').exists():
    sys.exit('FAIL madeira_dx11_capture.h is not there: Direct3D 11 frames are not captured')
header = (unix_dir / 'madeira_dx11_capture.h').read_text()


def body(name):
    i = unix.index('\n' + name + '(void *obj) {')
    return unix[i:unix.index('\n}\n', i)]


for name, hook in {'_MTLCommandBuffer_blitCommandEncoder': 'C11_BLIT, NULL)', '_MTLCommandBuffer_computeCommandEncoder': 'C11_COMPUTE, NULL)',
                   '_MTLCommandBuffer_renderCommandEncoder': 'C11_RENDER, info)', '_MTLCommandBuffer_blitCommandEncoderWithSampleBuffers': 'C11_BLIT, NULL)',
                   '_MTLComputeCommandEncoder_encodeCommands': 'c11_commands((id)params->encoder, next)', '_MTLRenderCommandEncoder_encodeCommands': 'c11_commands(encoder, next)'}.items():
    check(f'{name} is hooked', hook in body(name))
r = body('_MTLCommandBuffer_renderCommandEncoder')
check('store actions are settled before the pass opens', r.index('c11_pass(descriptor)') < r.index('renderCommandEncoderWithDescriptor:'))
check('endEncoding is replaced only while a capture is on', bool(re.search(r'if \(c11_active\(\)\) c11_end\(.*?\n  else \[\(id<MTLCommandEncoder>\)params->handle endEncoding\];', body('_MTLCommandEncoder_endEncoding'))))
for name in ('_MTLCommandBuffer_presentDrawable', '_MTLCommandBuffer_presentDrawableAfterMinimumDuration'):
    b = body(name)
    check(f'{name} is the frame edge, before anything it draws itself', b.index('madeira_capture_present(') < b.index('madeira_game_pause_gate()'))
check('Direct3D 12 keeps its own requests', 'c11_present(cb, atomic_load_explicit(&g_madeira_present_count, memory_order_relaxed), &g_madeira_capture_req, madeira_capture_dx12())' in unix)
check('off means the button says so', 'if (!c11_enabled()) return;\n  g_madeira_capture_seen_dxmt =' in unix)
check('the menu names the right games', 'This works only while a DirectX 9, 10, 11 or 12 game is drawing.' in (root / 'app/Madeira/Library.swift').read_text())

HARNESS = r'''
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <objc/objc.h>
#include <objc/runtime.h>
#define nil ((id)0)
typedef unsigned long NSUInteger;
struct block { void *isa; int flags, reserved; void (*invoke)(void *); struct { unsigned long reserved, size; } *descriptor; };
void *_NSConcreteStackBlock[32], *_NSConcreteGlobalBlock[32];
void _Block_object_assign(void *to, const void *from, const int flags) { *(const void **)to = from; }
void _Block_object_dispose(const void *what, const int flags) {}
static void *keep(const void *b) { size_t n = ((struct block *)b)->descriptor->size; void *c = malloc(n); memcpy(c, b, n); return c; }

static uint64_t now_ = 1000000000000ull;
#define CLOCK_UPTIME_RAW 0
static uint64_t clock_gettime_nsec_np(int c) { return now_; }
typedef int os_unfair_lock;
#define OS_UNFAIR_LOCK_INIT 0
static void os_unfair_lock_lock(os_unfair_lock *l) { if ((*l)++) abort(); }
static void os_unfair_lock_unlock(os_unfair_lock *l) { if (--*l) abort(); }

/* The writer queue runs what it gets at once. */
typedef void (^dispatch_block_t)(void);
struct group { int in; struct block *then; };
typedef struct group *dispatch_group_t; typedef int *dispatch_queue_t;
#define DISPATCH_QUEUE_SERIAL 0
static int a_queue;
static dispatch_queue_t dispatch_queue_create(const char *n, int k) { return &a_queue; }
static dispatch_group_t dispatch_group_create(void) { return calloc(1, sizeof(struct group)); }
static void settle(dispatch_group_t g) { if (!g->in && g->then) { struct block *b = g->then; g->then = NULL; b->invoke(b); } }
static void dispatch_group_enter(dispatch_group_t g) { g->in++; }
static void dispatch_group_leave(dispatch_group_t g) { g->in--; settle(g); }
static void dispatch_async(dispatch_queue_t q, dispatch_block_t b) { b(); }
static void dispatch_group_notify(dispatch_group_t g, dispatch_queue_t q, dispatch_block_t b) { g->then = keep(b); settle(g); }

/* Stand-in Metal. */
typedef struct { size_t x, y, z; } MTLOrigin; typedef struct { size_t width, height, depth; } MTLSize;
static MTLOrigin MTLOriginMake(size_t x, size_t y, size_t z) { MTLOrigin o = {x, y, z}; return o; }
static MTLSize MTLSizeMake(size_t x, size_t y, size_t z) { MTLSize o = {x, y, z}; return o; }
typedef enum { MTLStoreActionDontCare, MTLStoreActionStore, MTLStoreActionMultisampleResolve } MTLStoreAction;
enum { MTLStorageModeShared, MTLStorageModePrivate = 2, MTLStorageModeMemoryless };
enum { MTLTextureType2D = 2, MTLTextureType3D = 7, MTLTextureTypeTextureBuffer = 9 };
enum { MTLRenderStageFragment = 2 }; typedef int MTLRenderStages;
enum { MTLBlitOptionNone, MTLBlitOptionDepthFromDepthStencil, MTLBlitOptionStencilFromDepthStencil };
enum { MTLResourceStorageModeShared }; enum { MTLCommandBufferStatusCompleted = 4, MTLCommandBufferStatusError };
__attribute__((objc_root_class)) @interface NSObject { Class isa; @public int refs; }
+ (id)alloc; - (id)init; - (id)retain; - (void)release; - (BOOL)conformsToProtocol:(Protocol *)p;
@end
static int alive;
@implementation NSObject
+ (id)alloc { alive++; NSObject *o = class_createInstance(self, 0); o->refs = 1; return o; }
- (id)init { return self; }
- (id)retain { refs++; return self; }
- (void)gone {}
- (void)release { if (!--refs) { [self gone]; alive--; object_dispose(self); } }
- (BOOL)conformsToProtocol:(Protocol *)p { return class_conformsToProtocol(isa, p); }
@end
@interface NSAutoreleasePool : NSObject
+ (id)new; - (void)drain;
@end
@implementation NSAutoreleasePool
+ (id)new { return [self alloc]; }
- (void)drain { [self release]; }
@end
@protocol MTLFence @end
@protocol MTLBuffer - (void)release; @end
@protocol MTLDevice
- (id<MTLFence>)newFence;
- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)p length:(NSUInteger)n options:(int)o deallocator:(void (^)(void *, NSUInteger))d;
@end
@protocol MTLTexture
@property (readonly) NSUInteger width, height, depth, sampleCount;
@property (readonly) int pixelFormat, storageMode, textureType; @property (readonly) BOOL framebufferOnly; @property (readonly) id<MTLDevice> device;
@end
@protocol MTLCommandEncoder - (void)endEncoding; @end
@protocol MTLRenderCommandEncoder <MTLCommandEncoder> - (void)waitForFence:(id)f beforeStages:(int)s; - (void)updateFence:(id)f afterStages:(int)s; @end
@protocol MTLComputeCommandEncoder <MTLCommandEncoder> - (void)waitForFence:(id)f; - (void)updateFence:(id)f; @end
@protocol MTLBlitCommandEncoder <MTLComputeCommandEncoder>
- (void)copyFromTexture:(id)t sourceSlice:(NSUInteger)s sourceLevel:(NSUInteger)l sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)z toBuffer:(id)b
      destinationOffset:(NSUInteger)f destinationBytesPerRow:(NSUInteger)r destinationBytesPerImage:(NSUInteger)i options:(int)opt;
@end
@protocol MTLCommandQueue - (id)retain; - (void)release; @end
@protocol MTLCommandBuffer
@property (readonly) id<MTLCommandQueue> commandQueue; @property (readonly) id<MTLDevice> device; @property (readonly) int status;
- (id)retain; - (void)release; - (id)blitCommandEncoder; - (void)addCompletedHandler:(void (^)(id<MTLCommandBuffer>))b;
@end
@interface MTLRenderPassAttachmentDescriptor : NSObject { id<MTLTexture> texture; MTLStoreAction storeAction; }
@property (assign) id<MTLTexture> texture; @property (assign) MTLStoreAction storeAction;
@end
@implementation MTLRenderPassAttachmentDescriptor @synthesize texture, storeAction; @end
@interface Eight : NSObject { @public MTLRenderPassAttachmentDescriptor *a[8]; }
- (MTLRenderPassAttachmentDescriptor *)objectAtIndexedSubscript:(NSUInteger)i;
@end
@implementation Eight - (MTLRenderPassAttachmentDescriptor *)objectAtIndexedSubscript:(NSUInteger)i { return a[i]; } @end
@interface MTLRenderPassDescriptor : NSObject { @public Eight *colorAttachments; MTLRenderPassAttachmentDescriptor *depthAttachment, *stencilAttachment; }
@property (readonly) Eight *colorAttachments; @property (readonly) MTLRenderPassAttachmentDescriptor *depthAttachment, *stencilAttachment;
@end
@implementation MTLRenderPassDescriptor @synthesize colorAttachments, depthAttachment, stencilAttachment; @end

@interface Fence : NSObject <MTLFence> @end
@implementation Fence @end
@interface Queue : NSObject <MTLCommandQueue> @end
@implementation Queue @end
@interface Buffer : NSObject <MTLBuffer> { @public uint8_t *p; size_t n; struct block *free_; } @end
@implementation Buffer - (void)gone { ((void (*)(void *, void *, size_t))free_->invoke)(free_, p, n); } @end
static size_t mapped, mapped_top;
@interface Device : NSObject <MTLDevice> @end
@implementation Device
- (id<MTLFence>)newFence { return [Fence alloc]; }
- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)p length:(NSUInteger)n options:(int)o deallocator:(void (^)(void *, NSUInteger))d {
  if (((uintptr_t)p | n) & 4095) abort();
  Buffer *b = [Buffer alloc]; b->p = p; b->n = n; b->free_ = keep(d); mapped += n; if (mapped > mapped_top) mapped_top = mapped; return b; }
@end
static void unmap(void *p, size_t n) { mapped -= n; munmap(p, n); }
#define munmap unmap
static Device *device;
@interface Texture : NSObject <MTLTexture> { @public NSUInteger width, height, depth, sampleCount; int pixelFormat, storageMode, textureType; BOOL framebufferOnly; uint8_t texel[8][16]; }
@end
@implementation Texture
@synthesize width, height, depth, sampleCount, pixelFormat, storageMode, textureType, framebufferOnly;
- (id<MTLDevice>)device { return device; }
@end
/* A recorded encoder: at most one write of a whole texture, or copies. */
struct copy { Texture *t; Buffer *b; size_t w, h, bpr, z; int opt; };
@interface Encoder : NSObject <MTLRenderCommandEncoder, MTLBlitCommandEncoder> { @public id wait[8], update[8]; int nw, nu, ended, run; Texture *write; int plane; uint8_t value[16]; struct copy copies[16]; int nc; } @end
@implementation Encoder
- (void)waitForFence:(id)f { if (ended || nu) abort(); wait[nw++] = f; }
- (void)updateFence:(id)f { if (ended) abort(); update[nu++] = f; }
- (void)waitForFence:(id)f beforeStages:(int)s { [self waitForFence:f]; }
- (void)updateFence:(id)f afterStages:(int)s { [self updateFence:f]; }
- (void)endEncoding { if (ended++) abort(); }
- (void)copyFromTexture:(id)t sourceSlice:(NSUInteger)s sourceLevel:(NSUInteger)l sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)z toBuffer:(id)b
      destinationOffset:(NSUInteger)f destinationBytesPerRow:(NSUInteger)r destinationBytesPerImage:(NSUInteger)i options:(int)opt {
  if (ended || r * z.height > ((Buffer *)b)->n) abort();
  struct copy c = {t, b, z.width, z.height, r, o.z, opt}; copies[nc++] = c; }
@end
@interface CB : NSObject <MTLCommandBuffer> { @public Queue *q; Encoder *e[4096]; int n; struct block *done[4]; int nd; }
@end
@implementation CB
- (id<MTLCommandQueue>)commandQueue { return q; }
- (id<MTLDevice>)device { return device; }
- (int)status { return MTLCommandBufferStatusCompleted; }
- (Encoder *)open { if (n && !e[n - 1]->ended) abort(); return e[n++] = [Encoder alloc]; }
- (id)blitCommandEncoder { return [self open]; }
- (void)addCompletedHandler:(void (^)(id<MTLCommandBuffer>))b { done[nd++] = keep(b); }
/* The GPU: the latest encoder that no fence holds back goes first. */
- (void)execute {
  for (int left = n; left; left--) {
    int i, j, k, m, held = 1;
    for (i = n - 1; i >= 0; i--) {
      if (e[i]->run) continue;
      for (held = j = 0; j < i; j++) for (k = 0; k < e[i]->nw; k++) for (m = 0; m < e[j]->nu; m++) held |= !e[j]->run && e[j]->update[m] == e[i]->wait[k];
      if (!held) break;
    }
    if (held) abort();
    Encoder *x = e[i]; x->run = 1;
    if (x->write) memcpy(x->write->texel[x->plane], x->value, 16);
    for (j = 0; j < x->nc; j++) {
      struct copy *c = &x->copies[j]; size_t bpp = c->bpr / c->w, y, z;
      for (y = 0; y < c->h; y++) for (z = 0; z < c->w; z++) memcpy(c->b->p + y * c->bpr + z * bpp, c->t->texel[c->opt == 2 ? 1 : c->z], bpp);
    }
  }
  for (int i = 0; i < nd; i++) ((void (*)(void *, id))done[i]->invoke)(done[i], self);
  for (int i = 0; i < n; i++) [e[i] release];
  [self release];
}
@end

/* winemetal's own names, from winemetal.h's values as the code uses them */
typedef id obj_handle_t_;
#define obj_handle_t id
enum { WMTLoadActionDontCare, WMTLoadActionLoad, WMTLoadActionClear }; enum { WMTRenderStagePreRaster = 25, WMTResourceUsageWrite = 2 };
struct WMTColorAttachmentInfo { id texture; int load_action, store_action; uint16_t level, slice; uint32_t depth_plane; id resolve_texture; uint16_t resolve_level, resolve_slice; uint32_t resolve_depth_plane; };
struct WMTRenderPassInfo { struct WMTColorAttachmentInfo colors[8], depth, stencil; };
struct wmtcmd_base { int type; struct { const struct wmtcmd_base *ptr; } next; };
struct wmtcmd_render_useresource { int type; struct { const struct wmtcmd_base *ptr; } next; id resource; int usage; };
#define wmtcmd_compute_useresource wmtcmd_render_useresource
enum { WMTRenderCommandUseResource = 5, WMTComputeCommandUseResource = 6, DRAW = 7 };
static int wmt_render_cmd_is_draw(uint32_t t) { return t == DRAW; }
static int wmt_compute_cmd_is_dispatch(uint32_t t) { return t == DRAW; }
static long long madeira_cfg_int(const char *k, long long d) { return d; }
static uint64_t memory_left = 4ull << 30;
static uint64_t c11_memory_left(void) { return memory_left; }
static uint8_t sheet[8][1300 * 924 * 3]; static int sheets; static char sheet_name[8][256];
static int c11_png(uint8_t *rgb, unsigned w, unsigned h, const char *path) { if (w != 1300 || h != 924) abort(); if (sheets < 8) { memcpy(sheet[sheets], rgb, sizeof sheet[0]); snprintf(sheet_name[sheets], 256, "%s", path); } sheets++; return 1; }
#include "madeira_dx11_capture.h"

static int failures;
#define OK(what, good) do { int g_ = (good); printf("%s%s\n", g_ ? "ok   " : "FAIL ", what); failures += !g_; } while (0)
static volatile int req; static Queue *queue; static CB *cb; static Fence *game; static uint64_t frame = 100;
static CB *buffer(void) { CB *c = [CB alloc]; c->q = queue; return c; }
static Texture *tex(int pf, int w, int h) { Texture *t = [Texture alloc]; t->pixelFormat = pf; t->width = w; t->height = h; t->depth = t->sampleCount = 1; t->storageMode = MTLStorageModePrivate; t->textureType = MTLTextureType2D; return t; }
static struct WMTRenderPassInfo rt(Texture *t) { struct WMTRenderPassInfo i; memset(&i, 0, sizeof i); i.colors[0].texture = t; i.colors[0].load_action = WMTLoadActionLoad; return i; }
/* One pass as winemetal_unix.c sends it: the hooks in the same places. The game's own fence keeps its passes in order. */
static void pass(CB *c, int kind, struct WMTRenderPassInfo info, int work, Texture *write, int plane, uint32_t v0, uint32_t v1, struct wmtcmd_base *cmds) {
  Encoder *e; int i; struct wmtcmd_base d[8]; uint32_t v[4] = {v0, v1, 0, 0};
  e = [c open];
  if (c11_active()) c11_opened(c, e, kind, kind == C11_RENDER ? &info : NULL);
  [e waitForFence:game];
  for (i = 0; i < work; i++) { d[i].type = DRAW; d[i].next.ptr = i + 1 < work ? &d[i + 1] : cmds; }
  if (c11_active()) c11_commands(e, work ? d : cmds);
  e->write = write; e->plane = plane; memcpy(e->value, v, 16);
  [e updateFence:game];
  if (c11_active()) c11_end(e); else [e endEncoding];
}
static uint8_t *cell(int n) { return sheet[(n - 1) / 20] + ((size_t)(4 + (n - 1) % 20 / 4 * 184 + 90) * 1300 + 4 + (n - 1) % 4 * 324 + 160) * 3; }
static int is(int n, int r, int g, int b) { uint8_t *p = cell(n); if (p[0] == r && p[1] == g && p[2] == b) return 1; printf("     #%d is %d %d %d\n", n, p[0], p[1], p[2]); return 0; }
static char *index_(void) { static char b[1 << 17]; char p[300]; snprintf(p, 300, "%s/capture/f%llu_sheets_index.txt", getenv("MADEIRA_DOCS_DIR"), (unsigned long long)frame); FILE *f = fopen(p, "r"); size_t n = f ? fread(b, 1, sizeof b - 1, f) : 0; b[n] = 0; if (f) fclose(f); return b; }

int main(void) {
  struct WMTRenderPassInfo none; Texture *a = tex(80, 64, 36), *hdr = tex(115, 32, 18), *ds = tex(260, 64, 36), *vol = tex(115, 16, 9), *ms = tex(80, 64, 36), *other = tex(70, 64, 36);
  memset(&none, 0, sizeof none);
  device = [Device alloc]; queue = [Queue alloc]; game = [Fence alloc];
  vol->textureType = MTLTextureType3D; vol->depth = 8; ms->sampleCount = 4;
  if (getenv("MADEIRA_DX11_CAPTURE")) { OK("off line: read", !c11_enabled()); return failures; }

  cb = buffer(); int n0 = 0;
  c11_present(cb, frame, &req, 0); pass(cb, C11_RENDER, rt(a), 1, a, 0, 0xffff0000, 0, NULL);
  OK("nothing asked: no extra encoder, fence or memory", cb->n == 1 && cb->e[0]->nw == 1 && cb->e[0]->nu == 1 && !g_c11.fence && !g_c11.writer);
  req = 1; c11_present(cb, frame, &req, 1); OK("a Direct3D 12 game's request is left alone", req == 1 && !c11_active());
  c11_present(cb, frame, &req, 0); OK("a present takes the request", req == 0 && c11_active());

  /* the frame */
  MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor alloc]; d->colorAttachments = [Eight alloc];
  for (int i = 0; i < 8; i++) d->colorAttachments->a[i] = [MTLRenderPassAttachmentDescriptor alloc];
  d->depthAttachment = [MTLRenderPassAttachmentDescriptor alloc]; d->stencilAttachment = [MTLRenderPassAttachmentDescriptor alloc];
  Texture *less = tex(252, 64, 36); less->storageMode = MTLStorageModeMemoryless;
  d->colorAttachments->a[0].texture = a; d->colorAttachments->a[1].texture = ms; d->colorAttachments->a[1].storeAction = MTLStoreActionMultisampleResolve; d->depthAttachment.texture = less;
  c11_pass(d);
  OK("a picture the pass would throw away is kept, a memoryless one can't be", d->colorAttachments->a[0].storeAction == MTLStoreActionStore && d->depthAttachment.storeAction == MTLStoreActionDontCare && d->colorAttachments->a[1].storeAction == MTLStoreActionMultisampleResolve);
  pass(cb, C11_RENDER, rt(a), 3, a, 0, 0xffff0000, 0, NULL);                       /* #1 red */
  pass(cb, C11_RENDER, rt(a), 0, a, 0, 0xffffffff, 0, NULL);                       /* a clear: no picture */
  pass(cb, C11_RENDER, rt(a), 5, a, 0, 0xff00ff00, 0, NULL);                       /* #2 green, same target */
  struct WMTRenderPassInfo i = none; i.depth.texture = i.stencil.texture = ds; float z = 0.25f; uint32_t zb; memcpy(&zb, &z, 4); ds->texel[1][0] = 7;
  pass(cb, C11_RENDER, i, 1, ds, 0, zb, 0, NULL);                                  /* #3 depth, #4 stencil */
  i = none; i.colors[0].texture = ms; i.colors[0].resolve_texture = other;
  pass(cb, C11_RENDER, i, 0, other, 0, 0xff302010, 0, NULL);                       /* #5 resolve without a draw */
  pass(cb, C11_BLIT, none, 0, a, 0, 0xff0000ff, 0, NULL);                          /* the game's own copy into a: no picture, and #2 must not show it */
  /* compute: writes the middle layer of a volume (NaN), reads a texture, writes a buffer */
  Buffer *buf = [Buffer alloc];
  struct wmtcmd_render_useresource u[4] = {{WMTComputeCommandUseResource, {(void *)&u[1]}, vol, 3}, {WMTComputeCommandUseResource, {(void *)&u[2]}, a, 1}, {WMTComputeCommandUseResource, {(void *)&u[3]}, buf, 2}, {WMTComputeCommandUseResource, {0}, vol, 2}};
  pass(cb, C11_COMPUTE, none, 2, vol, 4, 0x7e003c00, 0x3c00, (void *)u);           /* #6 */
  CB *cb2 = buffer(); Queue *mine = queue; queue = [Queue alloc]; CB *up = buffer(); queue = mine;
  pass(up, C11_RENDER, rt(other), 1, other, 0, 0, 0, NULL);
  OK("another queue is left alone", up->n == 1 && up->e[0]->nw == 1);
  Texture *screen = tex(80, 64, 36); screen->framebufferOnly = 1;
  pass(cb2, C11_RENDER, rt(hdr), 1, hdr, 0, 0x3c003c00, 0x3c00, NULL);             /* #7 in a second command buffer */
  pass(cb2, C11_RENDER, rt(screen), 1, screen, 0, 0, 0, NULL);                     /* the screen itself can't be copied */
  pass(cb2, C11_RENDER, rt(ms), 1, ms, 0, 0, 0, NULL);                             /* nor can MSAA */
  n0 = cb2->n; req = 1; c11_present(cb2, frame + 1, &req, 0);
  pass(cb2, C11_RENDER, rt(a), 1, a, 0, 0xff112233, 0, NULL);
  OK("the next present ends it: later passes are plain", !c11_active() && cb2->n == n0 + 1);
  c11_present(cb2, frame + 1, &req, 0); OK("a second request waits until the files are written", req == 1 && !c11_active());
  Encoder *copy1 = cb->e[2]; OK("the copy comes right after its pass", copy1->nc == 1 && copy1->copies[0].t == a);
  [cb execute]; OK("no file before the last command buffer is done", sheets == 0);
  [cb2 execute];
  char *x = index_(); fputs(x, stdout);
  OK("one sheet, named by its frame", sheets == 1 && strstr(sheet_name[0], "/capture/f100_sheet00.png"));
  OK("#1 shows the first pass, not what came later", is(1, 255, 0, 0)); OK("#2 shows the second pass into the same target", is(2, 0, 255, 0));
  OK("#3 depth, #4 stencil", is(3, 127, 127, 127) && is(4, c11_int(7), c11_int(7), c11_int(7))); OK("#5 the resolved picture", is(5, 0x10, 0x20, 0x30));
  OK("#6 NaN in magenta, from the middle layer", is(6, 255, 0, 255)); OK("#7 half white", is(7, 186, 186, 186));
  OK("index: draws, sizes, formats, depth, NaN count", strstr(x, "#1 sheet00 cell 1: enc#00001 rt0 64x36 pf80 | pass, 3 draws, load\n") && strstr(x, "#2 sheet00 cell 2: enc#00002 rt0 64x36 pf80 | pass, 5 draws") &&
     strstr(x, "depth8 64x36 pf260") && strstr(x, "depth 0.25000..0.25000") && strstr(x, "stencil9 64x36 pf253") && strstr(x, "resolved") && strstr(x, "uav0 16x9 pf115 | compute, 2 dispatches, layer 4 of 8 NaN/Inf=144\n") && !strstr(x, "#8"));
  OK("all memory is back", mapped == 0 && g_c11.in_flight == 0 && !g_c11.fence && !g_c11.queue && !g_c11.head);

  /* too much for the phone: 200 full-size HDR targets in one command buffer with 800 MB left */
  Texture *big = tex(115, 1408, 648); int before = alive; memory_left = 800ull << 20; mapped_top = 0; sheets = 0; frame = 101;
  cb = buffer(); c11_present(cb, frame, &req, 0); OK("the waiting request starts the next capture", c11_active() && !req);
  for (int k = 0; k < 200; k++) pass(cb, C11_RENDER, rt(big), 1, big, 0, 0x3c003c00, 0x3c00, NULL);
  c11_present(cb, frame, &req, 0); unsigned skipped = g_c11.skipped; [cb execute];
  printf("     %llu MB at most, %u of 200 left out\n", (unsigned long long)(mapped_top >> 20), skipped);
  OK("never more than a quarter of the memory left", mapped_top <= 200ull << 20 && skipped == 200 - 28 && sheets == 2);
  OK("nothing leaks", mapped == 0 && alive == before);
  /* the same in pieces: finished command buffers make room */
  sheets = 0; frame = 102; req = 1; cb = buffer(); c11_present(cb, frame, &req, 0);
  for (int k = 0; k < 40; k++) { pass(cb, C11_RENDER, rt(big), 1, big, 0, 0x3c003c00, 0x3c00, NULL); if (k % 10 == 9 && k < 39) { [cb execute]; cb = buffer(); } }
  c11_present(cb, frame, &req, 0); skipped = g_c11.skipped; [cb execute]; OK("finished command buffers make room", !skipped && sheets == 2 && strstr(index_(), "#40 sheet01 cell 20"));
  memory_left = 100ull << 20; req = 1; cb = buffer(); c11_present(cb, 103, &req, 0); OK("next to no memory: no capture, and the request is gone", !c11_active() && !req);
  memory_left = 4ull << 30; req = 1; c11_present(cb, 104, &req, 0); now_ += 11000000000ull; pass(cb, C11_RENDER, rt(a), 1, a, 0, 0, 0, NULL);
  OK("a game that stops presenting ends it after 10 s", !c11_active() && !atomic_load(&g_c11_busy));

  /* the texels, against the Direct3D 12 sheets */
  static const int pf[] = {10,12,13,14,20,22,23,24,25,30,32,33,34,53,54,55,60,62,63,64,65,70,71,72,73,74,80,81,90,91,92,93,94,103,104,105,110,112,113,114,115,123,124,125,250,252,253,260};
  int same = 1; srand(7);
  for (unsigned p = 0; p < sizeof pf / sizeof *pf; p++) {
    if (pf[p] != 250 && pf[p] != 253 && pf[p] != 252 && pf[p] != 260 && c11_texel_bytes(pf[p]) != mad_pf_texel_bytes(pf[p])) { printf("     pf%d: size\n", pf[p]); same = 0; }
    for (int k = 0; k < 20000; k++) {
      uint8_t t[16], u0[3], u1[3]; int r0, r1; for (int j = 0; j < 16; j++) t[j] = rand() >> 7;
      r0 = c11_texel(t, pf[p], 0.2f, 0.8f, u0, 0); r1 = mad_texel_rgb(t, pf[p], c11_texel_bytes(pf[p]), 0.2f, 0.8f, u1, 0);
      if (r0 != r1 || memcmp(u0, u1, 3)) { printf("     pf%d differs: %d %d %d / %d %d %d\n", pf[p], u0[0], u0[1], u0[2], u1[0], u1[1], u1[2]); same = 0; break; }
    }
  }
  OK("48 formats look the same as on the Direct3D 12 sheets", same);
  return failures != 0;
}
'''
d12 = (root / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(errors='replace')
cut = d12[d12.index('static float mad_h2f(UINT16 h) {'):d12.index('static const UINT16 g_digits[10]')]
code = HARNESS.replace('#include "madeira_dx11_capture.h"', '#line 1 "madeira_dx11_capture.h"\n' + header.replace('#include <os/lock.h>', '') +
                       '\ntypedef unsigned UINT; typedef uint32_t UINT32; typedef uint16_t UINT16;\n#line 1 "madeira_d3d12.c"\n' + cut)
clang = os.environ.get('OBJC_CLANG') or shutil.which('clang', path='/usr/bin') or shutil.which('clang')
gcc = shutil.which('gcc')
ask = lambda what: subprocess.run([gcc, '-print-file-name=' + what], capture_output=True, text=True).stdout.strip() if gcc else ''
inc, lib = ask('include'), ask('libobjc.so')
if sys.platform == 'darwin' or not clang or not os.path.isfile(lib) or not os.path.isfile(inc + '/objc/objc.h'):
    print("SKIP: needs clang and GCC's libobjc (Linux); the capture itself was not run")
    sys.exit(bad != 0)
with tempfile.TemporaryDirectory(prefix='madeira-dx11-capture-') as tmp:
    m, exe = Path(tmp) / 'check.m', Path(tmp) / 'check'
    m.write_text(code)
    os.symlink(inc + '/objc', Path(tmp) / 'objc')   # only the runtime's headers: the rest of GCC's clash with clang's
    subprocess.run([clang, '-O1', '-g', '-w', '-fobjc-runtime=gcc', '-fblocks', '-fobjc-exceptions', '-fconstant-string-class=NSObject', '-I' + tmp,
                    str(m), lib, '-lm', '-o', str(exe)], check=True)
    env = {**os.environ, 'MADEIRA_DOCS_DIR': tmp}
    env.pop('MADEIRA_DX11_CAPTURE', None)
    for e in (env, {**env, 'MADEIRA_DX11_CAPTURE': '0'}):
        rc = subprocess.run([str(exe)], env=e, stderr=subprocess.DEVNULL, timeout=60).returncode
        if rc: print(f'FAIL the harness ended with {rc}')
        bad += rc != 0
sys.exit(1 if bad else 0)
