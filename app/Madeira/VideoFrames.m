// SPDX-License-Identifier: GPL-3.0-only
// Portions copyright 2026 thebcd69 (BCD), https://github.com/thebcd69/bcd-games (GPL-3.0-only), modified for Madeira on 2026-12-23.
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
// A command buffer of its own for every made picture, committed before the next drawable is taken, is the arrangement of
// Porthole's patch 0189 (https://github.com/tylerkaska112/Porthole, GPL-3.0-or-later, copyright 2026 The Porthole authors).
//
// How a frame goes: nextDrawable hands the game's side a stand-in whose texture is one of three pictures of the
// drawable's size. When the command buffer that drew it is committed, the picture is copied into a pixel buffer
// VideoToolbox reads, right behind it on the same queue, and the frame goes to a worker. The worker waits for that
// copy, lets VideoToolbox make the pictures between the frame before and this one, and presents them and then the
// game's own frame, each into a real drawable, from a command buffer of its own, at its own time. The game never
// waits for the model or for a drawable, and only the worker takes real drawables of the followed layer.
//
// The worker, the choice of formats, the color conversion and the counting rules are BCD's (its VideoToolbox
// experiment). Different here: no live upscaling path underneath, one layer and one session object that owns
// every picture, no in-between copies of the made pictures, and screen effects on every picture shown.
//
// Memory while it runs, for a picture of w x h: three pictures (4 bytes a pixel), three frames and one or three made
// pictures in VideoToolbox's format (4 bytes a pixel for BGRA, 1.5 for 4:2:0), and Apple's model, whose size Apple
// does not say. The log line "session ready" gives the difference in the app's memory. Nothing while it is off.

#import "VideoFrames.h"
#import "ScreenEffectsEngine.h"

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>
#import <objc/runtime.h>
#include <TargetConditionals.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#if TARGET_OS_SIMULATOR
#define VF_BUILT 0   /* the frame processors are not in the simulator's SDK */
#else
#define VF_BUILT 1
#endif

/* vf-pure-begin: plain C (tests/host/check-video-frames.py compiles these on the host) */
/* How many pictures this game frame gets. want: 1 or 3. dt: the game's frame time in seconds. hz: the rate the screen
 * is held at (0 = not known: 60). backlog: frames waiting behind this one. The screen has to be able to show them
 * all (with a little slack), and a worker that is behind makes none, so it catches up. */
static int vf_count(int want, double dt, int hz, int backlog) {
  double shown;
  if (want < 1 || backlog > 0 || !(dt > 0.0)) return 0;
  if (hz <= 0) hz = 60;
  shown = dt * (double)hz * 1.05;   /* how many screen refreshes one game frame lasts */
  if (want >= 3 && shown >= 4.0) return 3;
  return shown >= 2.0 ? 1 : 0;
}
/* When picture i of n (1..n) and the game's own frame (n + 1) go to the screen, in seconds after the first. */
static double vf_offset(int i, int n, double dt) {
  if (n < 1 || i <= 1) return 0.0;
  if (i > n + 1) i = n + 1;
  return dt * (double)(i - 1) / (double)(n + 1);
}
#define VF_BGRA 0x42475241u   /* 'BGRA' */
#define VF_420F 0x34323066u   /* '420f': 8-bit 4:2:0, two planes, full range */
#define VF_420V 0x34323076u   /* '420v': the same, video range */
/* The pixel format used, of those the processor takes; 0 = none. */
static unsigned vf_pick(const unsigned *offered, int count) {
  static const unsigned order[3] = { VF_BGRA, VF_420F, VF_420V };
  int o, i;
  for (o = 0; o < 3; o++)
    for (i = 0; i < count; i++)
      if (offered[i] == order[o]) return order[o];
  return 0;
}
/* The layer formats handled (Metal's numbers: RGBA8Unorm 70, its sRGB 71, BGRA8Unorm 80, its sRGB 81).
 * *linear: a texture of that format reads and takes linear values. */
static int vf_layer_format(unsigned long fmt, int *linear) {
  *linear = fmt == 81 || fmt == 71;
  return fmt == 80 || fmt == 81 || fmt == 70 || fmt == 71;
}
/* The frame time, smoothed. *stall: the frame before is no neighbour of this one. */
static double vf_frame_time(double before, double measured, int first, int *stall) {
  *stall = first || measured > 0.25;
  if (first) return before;
  if (measured < 1.0 / 240.0) measured = 1.0 / 240.0;
  if (measured > 0.25) measured = 0.25;
  return before > 0.0 ? before * 0.8 + measured * 0.2 : measured;
}
/* vf-pure-end */

static NSString *const kVideoFramesShader = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VfOut { float4 pos [[position]]; float2 uv; };\n"
"struct VfArgs { float lin; float video; };\n"
"vertex VfOut vf_vs(uint vid [[vertex_id]]) {\n"
"  VfOut o; float2 p = float2((vid << 1) & 2, vid & 2);\n"
"  o.pos = float4(p * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0); o.uv = p; return o;\n"
"}\n"
"constexpr sampler vf_s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"static float3 vf_encode(float3 c) { c = saturate(c); return mix(c * 12.92, 1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, step(0.0031308, c)); }\n"
"static float3 vf_decode(float3 c) { c = saturate(c); return mix(c / 12.92, pow((c + 0.055) / 1.055, float3(2.4)), step(0.04045, c)); }\n"
"static float3 vf_stored(texture2d<float> t, float2 uv, float lin) {\n"
"  float3 c = t.sample(vf_s, uv).rgb; return lin > 0.5 ? vf_encode(c) : saturate(c);\n"
"}\n"
"fragment float4 vf_copy(VfOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
"  return float4(t.sample(vf_s, in.uv).rgb, 1.0);\n"
"}\n"
"fragment float4 vf_y(VfOut in [[stage_in]], texture2d<float> t [[texture(0)]], constant VfArgs &a [[buffer(0)]]) {\n"
"  float y = dot(vf_stored(t, in.uv, a.lin), float3(0.2126, 0.7152, 0.0722));\n"
"  if (a.video > 0.5) y = (16.0 + 219.0 * y) / 255.0;\n"
"  return float4(y, 0.0, 0.0, 1.0);\n"
"}\n"
"fragment float4 vf_c(VfOut in [[stage_in]], texture2d<float> t [[texture(0)]], constant VfArgs &a [[buffer(0)]]) {\n"
"  float3 c = vf_stored(t, in.uv, a.lin);\n"
"  float y = dot(c, float3(0.2126, 0.7152, 0.0722));\n"
"  float2 cc = float2((c.b - y) / 1.8556, (c.r - y) / 1.5748);\n"
"  cc = (128.0 + (a.video > 0.5 ? 224.0 : 255.0) * cc) / 255.0;\n"
"  return float4(cc, 0.0, 1.0);\n"
"}\n"
"fragment float4 vf_rgb(VfOut in [[stage_in]], texture2d<float> ty [[texture(0)]], texture2d<float> tc [[texture(1)]],\n"
"                       constant VfArgs &a [[buffer(0)]]) {\n"
"  float y = ty.sample(vf_s, in.uv).r;\n"
"  float2 cc = tc.sample(vf_s, in.uv).rg * 255.0 - 128.0;\n"
"  if (a.video > 0.5) { y = (y * 255.0 - 16.0) / 219.0; cc = cc / 224.0; } else { cc = cc / 255.0; }\n"
"  float3 c = float3(y + 1.5748 * cc.y, y - 0.1873 * cc.x - 0.4681 * cc.y, y + 1.8556 * cc.x);\n"
"  return float4(a.lin > 0.5 ? vf_decode(c) : saturate(c), 1.0);\n"
"}\n";

#define VF_RING 3       /* frames VideoToolbox reads: the one before, this one, and the one being copied */
#define VF_PICTURES 3   /* what the game draws into */

/* Everything made for one size and format. Every field up to `lastOut` is set once, before the session is used. */
@interface MadeiraVideoFrameSession : NSObject {
@public
  unsigned w, h;
  MTLPixelFormat fmt;
  int linear, video, planar, frames;
  id processor;                      /* VTFrameProcessor */
  CVPixelBufferRef src[VF_RING], dst[3];
  id<MTLTexture> srcTex[VF_RING][2], dstTex[3][2], picture[VF_PICTURES];
  id<MTLRenderPipelineState> toY, toC, toBGRA, toLayer, copyLayer;
  _Atomic int busy[VF_PICTURES];     /* a stand-in holds this picture */
  /* the committing thread */
  int last, valid;
  long long lastTime;
  _Atomic int reset;                 /* the worker: a copy failed, the next frame has no frame before it */
  /* the worker */
  int errors;
  id<MTLCommandBuffer> lastOut;      /* still reads a made picture until it has finished */
}
@end
@implementation MadeiraVideoFrameSession
- (void)dealloc {
  for (int i = 0; i < VF_RING; i++) if (src[i]) CVPixelBufferRelease(src[i]);
  for (int i = 0; i < 3; i++) if (dst[i]) CVPixelBufferRelease(dst[i]);
#if VF_BUILT
  if (@available(iOS 26.0, *)) {   /* ending a session can take a while: not on a thread of the game */
    VTFrameProcessor *p = processor;
    if (p) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [p endSession]; });
  }
#endif
}
@end

static _Atomic int g_pending;        /* stand-ins presented on a command buffer that is not committed yet */

/* What the game's side holds in place of a drawable. It answers the two questions that side asks one: its texture and
 * its layer. The layer is held weakly: its last release belongs to the main thread. */
@interface MadeiraVideoFrameDrawable : NSObject {
@public
  MadeiraVideoFrameSession *session;
  __weak CAMetalLayer *weakLayer;
  int slot, noted;
  double minDuration;
}
- (id<MTLTexture>)texture;
- (CAMetalLayer *)layer;
@end
@implementation MadeiraVideoFrameDrawable
- (id<MTLTexture>)texture { return session->picture[slot]; }
- (CAMetalLayer *)layer { return weakLayer; }
- (void)dealloc {
  if (noted) atomic_fetch_sub_explicit(&g_pending, 1, memory_order_relaxed);
  if (session) atomic_store_explicit(&session->busy[slot], 0, memory_order_release);
}
@end

static struct {
  _Atomic int want;                  /* pictures asked for: 0, 1 or 3 */
  _Atomic int state;                 /* 0 nothing, 1 the model is loading, 2 ready, -1 not possible for this size */
  _Atomic int attempts;              /* sessions made for this game */
  _Atomic int outstanding;           /* frames with the worker */
  _Atomic int hz;
  /* the followed layer's drawing thread */
  void *layer;                       /* compared, never dereferenced */
  uint64_t layer_ns;
  uint64_t frame_ns;                 /* the frame before */
  double dt;
  /* the worker */
  double next_free;                  /* when the last picture it presented is due */
  uint64_t stat_ns;
  unsigned long long stat_frames, stat_made, stat_pairs, stat_us, skip_rate, skip_busy, errors, total;
  unsigned lines;
  volatile double game_fps, made_fps, pair_ms;
} g;
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static MadeiraVideoFrameSession *g_session;   /* under g_mu */
static unsigned g_w, g_h;                     /* under g_mu: what the session is, or is being, made for */
static MTLPixelFormat g_fmt;                  /* under g_mu */
static int g_epoch;                           /* under g_mu: a session made for an ended game is thrown away */
static char g_why[200];                       /* under g_mu */
static char g_key;

/* Bounded: a thread killed with its Wine process can leave the lock held. */
static int vf_lock(int ms) {
  for (int i = 0; i <= ms * 5; i++) {
    if (pthread_mutex_trylock(&g_mu) == 0) return 1;
    usleep(200);
  }
  return 0;
}
static uint64_t vf_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static double vf_footprint_mb(void) {
  task_vm_info_data_t info;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0.0;
  return (double)info.phys_footprint / 1048576.0;
}

static CVPixelBufferRef vf_buffer(NSDictionary *need, unsigned fourcc, unsigned w, unsigned h) CF_RETURNS_RETAINED;
static CVPixelBufferRef vf_buffer(NSDictionary *need, unsigned fourcc, unsigned w, unsigned h) {
  NSDictionary *mine = @{ (__bridge id)kCVPixelBufferPixelFormatTypeKey: @(fourcc), (__bridge id)kCVPixelBufferWidthKey: @(w),
                          (__bridge id)kCVPixelBufferHeightKey: @(h), (__bridge id)kCVPixelBufferIOSurfacePropertiesKey: @{},
                          (__bridge id)kCVPixelBufferMetalCompatibilityKey: @YES };
  CFDictionaryRef both = NULL;
  CVPixelBufferRef pb = NULL;
  if (need && CVPixelBufferCreateResolvedAttributesDictionary(kCFAllocatorDefault, (__bridge CFArrayRef)@[need, mine], &both) != kCVReturnSuccess)
    both = NULL;
  if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, fourcc, both ? both : (__bridge CFDictionaryRef)mine, &pb) != kCVReturnSuccess) pb = NULL;
  if (both) CFRelease(both);
  if (pb) {   /* what the numbers in it mean: sRGB-encoded, BT.709 */
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, kCVAttachmentMode_ShouldPropagate);
    if (fourcc != VF_BGRA)
      CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
  }
  return pb;
}
static id<MTLTexture> vf_plane(id<MTLDevice> dev, CVPixelBufferRef pb, size_t plane, MTLPixelFormat fmt) {
  IOSurfaceRef surface = CVPixelBufferGetIOSurface(pb);
  size_t w = CVPixelBufferIsPlanar(pb) ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb);
  size_t h = CVPixelBufferIsPlanar(pb) ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb);
  if (!surface || !w || !h) return nil;
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
  d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
  d.storageMode = MTLStorageModeShared;
  return [dev newTextureWithDescriptor:d iosurface:surface plane:plane];
}
/* The textures of a buffer's planes: one (BGRA, encoded like the layer) or two (Y, CbCr). */
static int vf_planes(id<MTLDevice> dev, CVPixelBufferRef pb, int planar, int linear, __strong id<MTLTexture> t[2]) {
  if (!pb) return 0;
  t[0] = vf_plane(dev, pb, 0, planar ? MTLPixelFormatR8Unorm : linear ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm);
  if (planar) t[1] = vf_plane(dev, pb, 1, MTLPixelFormatRG8Unorm);
  return t[0] && (!planar || t[1]);
}
static id<MTLRenderPipelineState> vf_pipeline(id<MTLDevice> dev, id<MTLLibrary> lib, NSString *fragment, MTLPixelFormat fmt) {
  MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
  d.vertexFunction = [lib newFunctionWithName:@"vf_vs"];
  d.fragmentFunction = [lib newFunctionWithName:fragment];
  d.colorAttachments[0].pixelFormat = fmt;
  return d.vertexFunction && d.fragmentFunction ? [dev newRenderPipelineStateWithDescriptor:d error:NULL] : nil;
}
static void vf_pass(id<MTLCommandBuffer> cb, MadeiraVideoFrameSession *s, id<MTLRenderPipelineState> pso, id<MTLTexture> a, id<MTLTexture> b, id<MTLTexture> into) {
  struct { float lin, video; } args = { s->linear ? 1.0f : 0.0f, s->video ? 1.0f : 0.0f };
  MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
  rp.colorAttachments[0].texture = into;
  rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
  rp.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
  [enc setRenderPipelineState:pso];
  [enc setFragmentTexture:a atIndex:0];
  if (b) [enc setFragmentTexture:b atIndex:1];
  [enc setFragmentBytes:&args length:sizeof args atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
}

/* A session, or nil and why. Slow (the model loads): never on a thread of the game. */
static MadeiraVideoFrameSession *vf_open(id<MTLDevice> dev, unsigned w, unsigned h, MTLPixelFormat fmt, int frames, char *why, size_t n) {
  int linear = 0;
  snprintf(why, n, "iOS 26 is needed");
  if (!vf_layer_format((unsigned long)fmt, &linear)) {
    snprintf(why, n, "the game shows an HDR or 10-bit picture (format %lu)", (unsigned long)fmt);
    return nil;
  }
#if VF_BUILT
  if (@available(iOS 26.0, *)) {
    double before = vf_footprint_mb();
    uint64_t started = vf_now();
    NSError *err = nil;
    if (!VTLowLatencyFrameInterpolationConfiguration.isSupported) { snprintf(why, n, "this device does not support it"); return nil; }
    VTLowLatencyFrameInterpolationConfiguration *config =
      [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:w frameHeight:h numberOfInterpolatedFrames:frames >= 3 ? 3 : 1];
    if (!config) { snprintf(why, n, "iOS does not take a picture of %ux%u", w, h); return nil; }
    unsigned offered[16], fourcc;
    int count = 0, ok = 1;
    for (NSNumber *f in config.frameSupportedPixelFormats) if (count < 16) offered[count++] = f.unsignedIntValue;
    if (!(fourcc = vf_pick(offered, count))) { snprintf(why, n, "iOS wants a pixel format Madeira does not make (%d offered, first %08x)", count, count ? offered[0] : 0); return nil; }
    VTFrameProcessor *processor = [[VTFrameProcessor alloc] init];
    if (![processor startSessionWithConfiguration:config error:&err]) {
      snprintf(why, n, "iOS could not start it for %ux%u: %s", w, h, err ? err.localizedDescription.UTF8String : "no reason given");
      return nil;
    }
    MadeiraVideoFrameSession *s = [[MadeiraVideoFrameSession alloc] init];
    s->processor = processor;
    s->w = w; s->h = h; s->fmt = fmt; s->linear = linear; s->frames = frames >= 3 ? 3 : 1;
    s->planar = fourcc != VF_BGRA; s->video = fourcc == VF_420V;
    s->last = -1;
    for (int i = 0; i < VF_RING && ok; i++) {
      s->src[i] = vf_buffer(config.sourcePixelBufferAttributes, fourcc, w, h);
      ok = vf_planes(dev, s->src[i], s->planar, linear, s->srcTex[i]);
    }
    for (int i = 0; i < s->frames && ok; i++) {
      s->dst[i] = vf_buffer(config.destinationPixelBufferAttributes, fourcc, w, h);
      ok = vf_planes(dev, s->dst[i], s->planar, linear, s->dstTex[i]);
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModePrivate;
    for (int i = 0; i < VF_PICTURES && ok; i++) ok = (s->picture[i] = [dev newTextureWithDescriptor:d]) != nil;
    if (!ok) { snprintf(why, n, "no memory for the pictures (%ux%u)", w, h); return nil; }
    id<MTLLibrary> lib = [dev newLibraryWithSource:kVideoFramesShader options:nil error:&err];
    s->copyLayer = lib ? vf_pipeline(dev, lib, @"vf_copy", fmt) : nil;
    if (s->planar) {
      s->toY = vf_pipeline(dev, lib, @"vf_y", MTLPixelFormatR8Unorm);
      s->toC = vf_pipeline(dev, lib, @"vf_c", MTLPixelFormatRG8Unorm);
      s->toLayer = vf_pipeline(dev, lib, @"vf_rgb", fmt);
      ok = s->toY && s->toC;
    } else {
      s->toBGRA = vf_pipeline(dev, lib, @"vf_copy", s->srcTex[0][0].pixelFormat);
      s->toLayer = s->copyLayer;
      ok = s->toBGRA != nil;
    }
    if (!ok || !s->copyLayer || !s->toLayer) { snprintf(why, n, "the shaders could not be built: %s", err ? err.localizedDescription.UTF8String : "?"); return nil; }
    fprintf(stderr, "[video-frames] session ready: %ux%u, up to %d between two frames, pixel format %c%c%c%c, %.0f ms, about %.0f MB more memory\n",
            w, h, s->frames, (char)(fourcc >> 24), (char)(fourcc >> 16), (char)(fourcc >> 8), (char)fourcc, (double)(vf_now() - started) / 1e6,
            vf_footprint_mb() - before);
    why[0] = 0;
    return s;
  }
#endif
  (void)dev; (void)w; (void)h; (void)frames;
  return nil;
}

/* The session for this size: ready, or nil while one is being made in the background or none can be. */
static MadeiraVideoFrameSession *vf_session(id<MTLDevice> dev, unsigned w, unsigned h, MTLPixelFormat fmt) {
  MadeiraVideoFrameSession *s = nil;
  int state, same, epoch, frames = atomic_load_explicit(&g.want, memory_order_relaxed);
  if (!vf_lock(2)) return nil;
  state = atomic_load_explicit(&g.state, memory_order_relaxed);
  same = g_w == w && g_h == h && g_fmt == fmt;
  if (same && state == 2) s = g_session;
  if (s || state == 1 || (same && state != 0) || !frames || !dev || atomic_load_explicit(&g.attempts, memory_order_relaxed) >= 6) {
    pthread_mutex_unlock(&g_mu);
    return s;
  }
  atomic_fetch_add_explicit(&g.attempts, 1, memory_order_relaxed);   /* a game that keeps changing its size */
  atomic_store_explicit(&g.state, 1, memory_order_relaxed);
  g_w = w; g_h = h; g_fmt = fmt; epoch = g_epoch;
  g_session = nil;   /* the size before: its memory goes back before the new one is made */
  pthread_mutex_unlock(&g_mu);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    @autoreleasepool {
      char why[200];
      MadeiraVideoFrameSession *made = vf_open(dev, w, h, fmt, frames, why, sizeof why);
      if (!vf_lock(500)) { fprintf(stderr, "[video-frames] off: its lock stays busy\n"); atomic_store(&g.want, 0); return; }
      if (epoch == g_epoch) {
        g_session = made;
        snprintf(g_why, sizeof g_why, "%s", why);
        atomic_store_explicit(&g.state, made ? 2 : -1, memory_order_relaxed);
        if (!made) fprintf(stderr, "[video-frames] no extra pictures: %s\n", why);
      }
      pthread_mutex_unlock(&g_mu);
    }
  });
  return nil;
}
/* Gives the session up; frames already with the worker keep it until they are shown. */
static void vf_drop(int state, const char *why) {
  MadeiraVideoFrameSession *old = nil;
  if (!vf_lock(250)) return;
  old = g_session;
  g_session = nil;
  g_epoch++;
  if (why) snprintf(g_why, sizeof g_why, "%s", why);
  atomic_store_explicit(&g.state, state, memory_order_relaxed);
  pthread_mutex_unlock(&g_mu);
  (void)old;   /* released here, after the lock */
}

/* As madeira_vframes_next; *out comes back retained. */
static int vf_next(CAMetalLayer *layer, int want, int waiting, int panel_hz, void **out) {
  CGSize size = layer.drawableSize;
  unsigned w = (unsigned)size.width, h = (unsigned)size.height;
  uint64_t now = vf_now();
  MadeiraVideoFrameSession *s = nil;
  if (g.layer != (__bridge void *)layer) {
    /* one layer is followed: the first with a picture of 640x360 or more, until it has not drawn for two seconds */
    if (w < 640 || h < 360 || waiting || (g.layer && now - g.layer_ns < 2000000000ull)) return 0;
    g.layer = (__bridge void *)layer;
    g.frame_ns = 0;
  }
  g.layer_ns = now;
  if (panel_hz >= 0) atomic_store_explicit(&g.hz, panel_hz, memory_order_relaxed);
  if (want && panel_hz >= 0) s = vf_session(layer.device, w, h, layer.pixelFormat);
  for (int tries = 0; tries < 400; tries++) {   /* at most about 100 ms */
    if (!s) {   /* back to the layer's own drawables, once the worker has shown what it has */
      if (atomic_load_explicit(&g.outstanding, memory_order_acquire) <= 0) return 0;
    } else {
      for (int i = 0; i < VF_PICTURES; i++) {
        int unused = 0;
        if (!atomic_compare_exchange_strong(&s->busy[i], &unused, 1)) continue;
        MadeiraVideoFrameDrawable *d = [[MadeiraVideoFrameDrawable alloc] init];
        d->session = s;
        d->weakLayer = layer;
        d->slot = i;
        *out = (void *)CFBridgingRetain(d);
        return 1;
      }
    }
    usleep(250);
  }
  return s ? -1 : 0;
}
__attribute__((used, visibility("default")))
int madeira_vframes_next(void *layer, int panel_hz, void **out) {
  int want = atomic_load_explicit(&g.want, memory_order_relaxed), waiting = atomic_load_explicit(&g.outstanding, memory_order_acquire) > 0, r;
  if (!want && !waiting) return 0;
  @autoreleasepool { r = vf_next((__bridge CAMetalLayer *)layer, want, waiting, panel_hz, out); }
  if (r > 0) CFAutorelease(*out);   /* in the caller's pool, like a drawable */
  return r;
}

__attribute__((used, visibility("default")))
int madeira_vframes_present(void *cb_ptr, void *drawable_ptr, double min_duration) {
  if (!atomic_load_explicit(&g.want, memory_order_relaxed) && !g.layer) return 0;
  id object = (__bridge id)drawable_ptr;
  if (!cb_ptr || object_getClass(object) != [MadeiraVideoFrameDrawable class]) return 0;
  MadeiraVideoFrameDrawable *d = object;
  if (!d->noted) { d->noted = 1; atomic_fetch_add_explicit(&g_pending, 1, memory_order_relaxed); }
  d->minDuration = min_duration;
  objc_setAssociatedObject((__bridge id)cb_ptr, &g_key, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  return 1;
}

/* The worker: the pictures between frame `prev` and frame `cur` of the ring, into s->dst. Returns how many. */
static int vf_make(MadeiraVideoFrameSession *s, int prev, long long prev_us, int cur, long long us, int n) {
#if VF_BUILT
  if (@available(iOS 26.0, *)) {
    NSMutableArray<NSNumber *> *phases = [NSMutableArray array];
    NSMutableArray<VTFrameProcessorFrame *> *made = [NSMutableArray array];
    VTLowLatencyFrameInterpolationParameters *params = nil;
    NSError *err = nil;
    uint64_t started;
    if (us <= prev_us + n) us = prev_us + n + 1;   /* times that go forwards, with room for the pictures between */
    VTFrameProcessorFrame *now = [[VTFrameProcessorFrame alloc] initWithBuffer:s->src[cur] presentationTimeStamp:CMTimeMake(us, 1000000)];
    VTFrameProcessorFrame *before = [[VTFrameProcessorFrame alloc] initWithBuffer:s->src[prev] presentationTimeStamp:CMTimeMake(prev_us, 1000000)];
    for (int i = 0; i < n; i++) {
      double phase = (double)(i + 1) / (double)(n + 1);
      VTFrameProcessorFrame *f = [[VTFrameProcessorFrame alloc] initWithBuffer:s->dst[i]
                                                         presentationTimeStamp:CMTimeMake(prev_us + (long long)((double)(us - prev_us) * phase), 1000000)];
      if (f) { [made addObject:f]; [phases addObject:@((float)phase)]; }
    }
    if (now && before && (int)made.count == n)
      params = [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:now previousFrame:before interpolationPhase:phases destinationFrames:made];
    started = vf_now();
    if (params && [(VTFrameProcessor *)s->processor processWithParameters:params error:&err]) {
      s->errors = 0;
      g.stat_pairs++;
      g.stat_us += (vf_now() - started) / 1000;
      return n;
    }
    s->errors++;
    if (++g.errors <= 3 || g.errors % 256 == 0)
      fprintf(stderr, "[video-frames] iOS made no picture (%s; %llu so far)\n",
              err ? err.localizedDescription.UTF8String : params ? "no reason given" : "the frames were not accepted", g.errors);
  }
#endif
  (void)prev; (void)prev_us; (void)cur; (void)us; (void)n;
  return 0;
}
/* Once a second: the numbers the menu shows, and a line in the log every ten seconds. */
static void vf_report(int made) {
  uint64_t now = vf_now();
  double secs;
  g.stat_frames++; g.stat_made += (unsigned long long)made; g.total += (unsigned long long)made;
  if (!g.stat_ns) { g.stat_ns = now; g.stat_frames = g.stat_made = g.stat_pairs = g.stat_us = 0; return; }
  secs = (double)(now - g.stat_ns) / 1e9;
  if (secs < 1.0) return;
  g.game_fps = (double)g.stat_frames / secs;
  g.made_fps = (double)g.stat_made / secs;
  g.pair_ms = g.stat_pairs ? (double)g.stat_us / 1000.0 / (double)g.stat_pairs : 0.0;
  if (g.lines++ % 10 == 0)
    fprintf(stderr, "[video-frames] game %.1f fps, extra %.1f a second, %.1f ms a pair | so far %llu, skipped: screen cannot show them %llu, worker busy %llu, errors %llu\n",
            g.game_fps, g.made_fps, g.pair_ms, g.total, g.skip_rate, g.skip_busy, g.errors);
  g.stat_ns = now; g.stat_frames = g.stat_made = g.stat_pairs = g.stat_us = 0;
}
/* Into a real drawable, with the player's screen effects. nil when the layer has none, or has another size by now. */
static id<CAMetalDrawable> vf_show(id<MTLCommandBuffer> cb, MadeiraVideoFrameSession *s, CAMetalLayer *layer, id<MTLRenderPipelineState> pso, id<MTLTexture> a, id<MTLTexture> b) {
  id<CAMetalDrawable> d = [layer nextDrawable];
  if (!d || d.texture.width != s->w || d.texture.height != s->h || d.texture.pixelFormat != s->fmt) return nil;
  vf_pass(cb, s, pso, a, b, d.texture);
  madeira_sfx_apply((__bridge void *)cb, (__bridge void *)d);
  return d;
}
static void vf_job(id<MTLCommandQueue> queue, MadeiraVideoFrameDrawable *frame, id<MTLCommandBuffer> copy, int prev, long long prev_us, int cur, long long us, double dt) {
  MadeiraVideoFrameSession *s = frame->session;
  CAMetalLayer *layer = frame->weakLayer;
  int n = 0, made = 0, shown = 0;
  if (!layer) return;
  void *held = (void *)CFBridgingRetain(layer);   /* a layer's last release belongs to the main thread */
  if (copy && prev >= 0) {
    int behind = atomic_load_explicit(&g.outstanding, memory_order_relaxed) - 1;
    n = vf_count(s->frames, dt, atomic_load_explicit(&g.hz, memory_order_relaxed), behind);
    if (!n) { if (behind > 0) g.skip_busy++; else g.skip_rate++; }
  }
  if (n) {
    [copy waitUntilCompleted];
    if (copy.status == MTLCommandBufferStatusError) {
      atomic_store_explicit(&s->reset, 1, memory_order_relaxed);
    } else {
      [s->lastOut waitUntilCompleted];   /* it may still read what is written now */
      s->lastOut = nil;
      made = vf_make(s, prev, prev_us, cur, us, n);
      if (s->errors == 3) {
        fprintf(stderr, "[video-frames] three errors in a row: no more extra pictures for this game\n");
        atomic_store_explicit(&g.attempts, 1000, memory_order_relaxed);
        vf_drop(-1, "iOS failed three times in a row");
      }
    }
  }
  double now = CACurrentMediaTime(), base = now < g.next_free ? g.next_free : now;
  if (base > now + dt) base = now + dt;   /* never more than a frame ahead */
  for (int i = 0; i < made; i++) {   /* a command buffer of its own for each, committed before the next drawable is taken */
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<CAMetalDrawable> d = vf_show(cb, s, layer, s->toLayer, s->dstTex[i][0], s->planar ? s->dstTex[i][1] : nil);
    if (d) {
      double at = base + vf_offset(i + 1, made, dt);
      if (at <= now) [cb presentDrawable:d]; else [cb presentDrawable:d atTime:at];
      shown++;
    }
    [cb commit];
    s->lastOut = cb;
  }
  id<MTLCommandBuffer> cb = [queue commandBuffer];
  id<CAMetalDrawable> d = vf_show(cb, s, layer, s->copyLayer, s->picture[frame->slot], nil);
  if (d) {
    if (shown) [cb presentDrawable:d atTime:base + vf_offset(made + 1, made, dt)];
    else if (frame->minDuration > 0.0) [cb presentDrawable:d afterMinimumDuration:frame->minDuration];
    else [cb presentDrawable:d];
  }
  [cb commit];
  g.next_free = shown ? base + vf_offset(made + 1, made, dt) : 0.0;
  vf_report(shown);
  layer = nil;
  dispatch_async(dispatch_get_main_queue(), ^{ CFRelease(held); });
}

__attribute__((used, visibility("default")))
void madeira_vframes_committed(void *cb_ptr) {
  if (!atomic_load_explicit(&g_pending, memory_order_relaxed)) return;
  static dispatch_queue_t worker;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    worker = dispatch_queue_create("madeira.video-frames", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
  });
  @autoreleasepool {
    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)cb_ptr;
    MadeiraVideoFrameDrawable *frame = objc_getAssociatedObject(cb, &g_key);
    if (!frame) return;
    objc_setAssociatedObject(cb, &g_key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (frame->noted) { frame->noted = 0; atomic_fetch_sub_explicit(&g_pending, 1, memory_order_relaxed); }
    MadeiraVideoFrameSession *s = frame->session;
    id<MTLCommandQueue> queue = cb.commandQueue;
    id<MTLCommandBuffer> copy = nil;
    uint64_t now = vf_now();
    long long us = (long long)(now / 1000), prev_us = s->lastTime;
    int stall, cur = -1, prev = -1;
    double dt = g.dt = vf_frame_time(g.dt, (double)(now - g.frame_ns) / 1e9, !g.frame_ns, &stall);
    g.frame_ns = now;
    if (atomic_exchange_explicit(&s->reset, 0, memory_order_relaxed)) s->valid = 0;
    /* A third frame while two are with the worker would be written over the buffer one of them still reads. */
    if (atomic_load_explicit(&g.outstanding, memory_order_acquire) <= 1 && (copy = [queue commandBuffer])) {
      cur = (s->last + 1) % VF_RING;
      if (s->valid && !stall) prev = s->last;
      id<MTLTexture> picture = s->picture[frame->slot];
      if (s->planar) {
        vf_pass(copy, s, s->toY, picture, nil, s->srcTex[cur][0]);
        vf_pass(copy, s, s->toC, picture, nil, s->srcTex[cur][1]);
      } else {
        vf_pass(copy, s, s->toBGRA, picture, nil, s->srcTex[cur][0]);
      }
      [copy commit];
      s->last = cur; s->valid = 1; s->lastTime = us;
    } else {
      s->valid = 0;
    }
    atomic_fetch_add_explicit(&g.outstanding, 1, memory_order_acq_rel);
    dispatch_async(worker, ^{
      @autoreleasepool { vf_job(queue, frame, copy, prev, prev_us, cur, us, dt); }
      atomic_fetch_sub_explicit(&g.outstanding, 1, memory_order_release);
    });
  }
}

int madeira_vframes_supported(void) {
#if VF_BUILT
  if (@available(iOS 26.0, *)) return VTLowLatencyFrameInterpolationConfiguration.isSupported ? 1 : 0;
#endif
  return 0;
}
void madeira_vframes_set(int pictures) {
  int n = pictures >= 3 ? 3 : pictures == 1 ? 1 : 0;
  if (!n && !atomic_load_explicit(&g.want, memory_order_relaxed)) return;
  atomic_store_explicit(&g.want, 0, memory_order_release);
  vf_drop(0, "");
  atomic_store_explicit(&g.attempts, 0, memory_order_relaxed);
  g.frame_ns = 0; g.dt = 0.0; g.next_free = 0.0; g.stat_ns = 0;
  g.skip_rate = g.skip_busy = g.errors = g.total = 0; g.lines = 0;
  g.game_fps = g.made_fps = g.pair_ms = 0.0;
  atomic_store_explicit(&g.want, n, memory_order_release);
}
int madeira_vframes_status(double *game_fps, double *made_fps, double *pair_ms, char *why, int why_size) {
  int state = atomic_load_explicit(&g.state, memory_order_relaxed);
  if (game_fps) *game_fps = g.game_fps;
  if (made_fps) *made_fps = g.made_fps;
  if (pair_ms) *pair_ms = g.pair_ms;
  if (why && why_size > 0) {
    why[0] = 0;
    if (vf_lock(5)) { snprintf(why, (size_t)why_size, "%s", g_why); pthread_mutex_unlock(&g_mu); }
  }
  if (!atomic_load_explicit(&g.want, memory_order_relaxed)) return 0;
  return state < 0 ? 4 : state == 2 ? (g.made_fps > 0.5 ? 3 : 2) : 1;
}
