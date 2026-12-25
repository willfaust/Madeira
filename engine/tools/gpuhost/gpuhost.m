// The app's half of the graphics on a Mac, for testing the guest's without a
// device: serves the GPU channels (kernel/linux/web/chan_file.js has a
// channel's file layout) of a Wine run by tools/linuxrun.js, with the same
// libraries the app links, built for the Mac (engine/host/graphics/build.sh mac,
// engine/host/graphics/build-d3d11.sh mac). preload.js starts it.
//   gpuhost <fifo>: a line for each channel, its file's path
// Environment:
//   GPUHOST_SHOTS=dir      presented frames as dir/frame-<n>.png
//   GPUHOST_FRAMES=1,60    which ones (default: 1, 2, 4, 8, ...)
//   GPUHOST_TRACE=1        each call (its number in winemetal's table), and what it encodes
//   MADEIRA_MSC_DYLIB      the Metal Shader Converter for the Mac (its package
//                          has it in usr/local/lib), for Direct3D 12's DXIL
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "wmt_app.h"
#include "winemetal_thunks.h"

#define REQ_MAX (32u << 20)
#define RESP_MAX (32u << 20)
#define FILE_SIZE (4096u + REQ_MAX + RESP_MAX)
void wmt_board_drop(uint8_t *base);

// ---- the channels, a thread each ----

static void *serve(void *arg) {
  uint8_t *base = arg;
  _Atomic uint32_t *req = (_Atomic uint32_t *)(base + 64), *resp = (_Atomic uint32_t *)(base + 128);
  uint32_t last = atomic_load(req);
  atomic_store((_Atomic uint32_t *)(base + 136), 1); // (ready)
  uint64_t done = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  for (;;) {
    const uint32_t s = atomic_load(req);
    if (s == last) {
      const uint64_t idle = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - done;
      if (idle > 30000) usleep(idle < 2000000 ? 20 : idle < 50000000 ? 100 : 1000);
      continue;
    }
    // (no autorelease pool around a request: the guest makes its own, over many)
    *(int32_t *)(base + 132) = wmt_app_serve(base + 4096, *(uint32_t *)(base + 68), base + 4096 + REQ_MAX, RESP_MAX);
    atomic_store(resp, s);
    last = s;
    done = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  }
  return NULL;
}

static void attach(const char *path) {
  const int fd = open(path, O_RDWR);
  void *m = fd < 0 ? MAP_FAILED : mmap(NULL, FILE_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (fd >= 0) close(fd);
  unlink(path); // (both sides have it open)
  if (m == MAP_FAILED) { fprintf(stderr, "[gpuhost] can't map %s\n", path); return; }
  pthread_t t;
  pthread_attr_t a;
  pthread_attr_init(&a);
  pthread_attr_setstacksize(&a, 8 << 20); // (the shader compiler runs on it)
  pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INTERACTIVE, 0);
  pthread_create(&t, &a, serve, m);
  pthread_detach(t);
}

static void *listener(void *fifo) {
  FILE *f = fopen(fifo, "r+"); // (open for writing too: no end of file between writers)
  char line[1024];
  while (f && fgets(line, sizeof line, f)) {
    line[strcspn(line, "\n")] = 0;
    attach(line);
  }
  return NULL;
}

// ---- presented frames ----

static _Atomic uint64_t presents;
static int wanted(uint64_t n) {
  const char *dir = getenv("GPUHOST_SHOTS"), *list = getenv("GPUHOST_FRAMES");
  if (!dir) return 0;
  if (!list) return (n & (n - 1)) == 0;
  for (const char *p = list; *p;) {
    char *end;
    if (strtoull(p, &end, 10) == n) return 1;
    p = *end ? end + 1 : end;
  }
  return 0;
}
static void write_png(const char *path, const uint8_t *px, size_t w, size_t h, size_t row, int bgra) {
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGDataProviderRef p = CGDataProviderCreateWithData(NULL, px, row * h, NULL);
  CGImageRef img = CGImageCreate(w, h, 8, 32, row, cs, bgra ? (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little : (CGBitmapInfo)kCGImageAlphaNoneSkipLast, p, NULL, NO, kCGRenderingIntentDefault);
  CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(path)], CFSTR("public.png"), 1, NULL);
  if (img && d) { CGImageDestinationAddImage(d, img, NULL); CGImageDestinationFinalize(d); }
  if (d) CFRelease(d);
  CGImageRelease(img);
  CGDataProviderRelease(p);
  CGColorSpaceRelease(cs);
}

static void presented(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable) {
  const uint64_t n = atomic_fetch_add(&presents, 1) + 1;
  if (!wanted(n)) return;
  id<MTLTexture> t = drawable.texture;
  const int bgra = t.pixelFormat == MTLPixelFormatBGRA8Unorm || t.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;
  if (t.framebufferOnly || (!bgra && t.pixelFormat != MTLPixelFormatRGBA8Unorm && t.pixelFormat != MTLPixelFormatRGBA8Unorm_sRGB)) {
    fprintf(stderr, "[gpuhost] frame %llu: %lux%lu, format %lu, not saved\n", n, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat);
    return;
  }
  const size_t w = t.width, h = t.height, row = w * 4;
  id<MTLBuffer> b = [cb.device newBufferWithLength:row * h options:MTLResourceStorageModeShared];
  id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
  [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * h];
  [e endEncoding];
  [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
    char path[1024];
    snprintf(path, sizeof path, "%s/frame-%llu.png", getenv("GPUHOST_SHOTS"), n);
    write_png(path, b.contents, w, h, row, bgra);
    fprintf(stderr, "[gpuhost] %s: %zux%zu, status %ld\n", path, w, h, (long)done.status);
  }];
}

// Every present passes here, the guest's own (a call of winemetal's) and those
// of the Direct3D 11 that runs in this process: Metal's methods are replaced.
static void (*present_)(id, SEL, id);
static void present(id cb, SEL s, id drawable) { presented(cb, drawable); present_(cb, s, drawable); }
static void (*present_after_)(id, SEL, id, CFTimeInterval);
static void present_after(id cb, SEL s, id drawable, CFTimeInterval d) { presented(cb, drawable); present_after_(cb, s, drawable, d); }
static void (*framebuffer_only_)(id, SEL, BOOL);
static void framebuffer_only(id layer, SEL s, BOOL on) { (void)on; framebuffer_only_(layer, s, NO); } // (frames are read back)
static void watch_presents(void) {
  Class c = object_getClass([[MTLCreateSystemDefaultDevice() newCommandQueue] commandBuffer]);
  present_ = (void *)method_setImplementation(class_getInstanceMethod(c, @selector(presentDrawable:)), (IMP)present);
  present_after_ = (void *)method_setImplementation(class_getInstanceMethod(c, @selector(presentDrawable:afterMinimumDuration:)), (IMP)present_after);
  framebuffer_only_ = (void *)method_setImplementation(class_getInstanceMethod(CAMetalLayer.class, @selector(setFramebufferOnly:)), (IMP)framebuffer_only);
}

// (wmt_app.c calls it after each of the guest's calls)
void frame_dump_after(uint32_t call, const void *params) {
  static int on = -1;
  if (on < 0) on = getenv("GPUHOST_TRACE") != NULL;
  if (!on) return;
  const uint64_t *p = params;
  char line[4096];
  int n = snprintf(line, sizeof line, "[call] %u %llx", call, p[0]);
  if (call >= 36 && call <= 38)
    for (const struct wmtcmd_base *c = (const void *)p[1]; c && n < (int)sizeof line - 200; c = c->next.ptr) {
      n += snprintf(line + n, sizeof line - n, " %u", c->type);
      if (call != 38) continue;
      const struct wmtcmd_render_setviewports *v = (const void *)c;
      const struct wmtcmd_render_setscissorrects *sc = (const void *)c;
      const struct wmtcmd_render_setscissorrect *s1 = (const void *)c;
      const struct wmtcmd_render_draw *d = (const void *)c;
      const struct wmtcmd_render_setbuffer *b = (const void *)c;
      const struct WMTViewport *vp = v->viewports.ptr;
      const struct WMTScissorRect *r = sc->scissor_rects.ptr;
      switch (c->type) {
      case WMTRenderCommandSetVertexBuffer: case WMTRenderCommandSetFragmentBuffer: n += snprintf(line + n, sizeof line - n, "[%u: %llx+%llu]", b->index, b->buffer, b->offset); break;
      case WMTRenderCommandSetViewports: n += snprintf(line + n, sizeof line - n, "[%u: %g %g %g %g, %g %g]", v->viewport_count, vp->originX, vp->originY, vp->width, vp->height, vp->znear, vp->zfar); break;
      case WMTRenderCommandSetScissorRects: n += snprintf(line + n, sizeof line - n, "[%u: %llu %llu %llu %llu]", sc->rect_count, r->x, r->y, r->width, r->height); break;
      case WMTRenderCommandSetScissorRect: n += snprintf(line + n, sizeof line - n, "[%llu %llu %llu %llu]", s1->scissor_rect.x, s1->scissor_rect.y, s1->scissor_rect.width, s1->scissor_rect.height); break;
      case WMTRenderCommandSetViewport: vp = &((const struct wmtcmd_render_setviewport *)c)->viewport; n += snprintf(line + n, sizeof line - n, "[%g %g %g %g, %g %g]", vp->originX, vp->originY, vp->width, vp->height, vp->znear, vp->zfar); break;
      case WMTRenderCommandSetRasterizerState: { const struct wmtcmd_render_setrasterizerstate *q = (const void *)c; n += snprintf(line + n, sizeof line - n, "[fill %d cull %d clip %d winding %d]", q->fill_mode, q->cull_mode, q->depth_clip_mode, q->winding); break; }
      case WMTRenderCommandDraw: n += snprintf(line + n, sizeof line - n, "[%llu from %llu, %u instances]", d->vertex_count, d->vertex_start, d->instance_count); break;
      default: break;
      }
    }
  fprintf(stderr, "%s\n", line);
}

// ---- windows: a layer for each HWND, shown nowhere ----

typedef struct { void *hwnd, *window, *view, *client_view; } win_data_t;
static win_data_t win_data;
static win_data_t *get_win_data(void *hwnd) { win_data.hwnd = win_data.view = win_data.client_view = hwnd; return &win_data; }
static void release_win_data(win_data_t *d) { (void)d; }
static void *create_metal_device(void) { return (void *)1; }
static void release_metal_device(void *d) { (void)d; }
static void *create_metal_view(void *v, void *d) {
  (void)d;
  CAMetalLayer *l = [CAMetalLayer layer];
  l.framebufferOnly = NO;
  l.displaySyncEnabled = NO;
  fprintf(stderr, "[gpuhost] a layer for window %p\n", v);
  return (void *)CFBridgingRetain(l);
}
static void *get_metal_layer(void *v) { return v; }
static void release_metal_view(void *v) { CFRelease(v); }
static void on_main(dispatch_block_t b) { if (NSThread.isMainThread) b(); else dispatch_sync(dispatch_get_main_queue(), b); }
__attribute__((used, visibility("default"))) struct {
  void *init_display_devices;
  win_data_t *(*get_win_data)(void *);
  void (*release_win_data)(win_data_t *);
  void *get_cocoa_window;
  void *(*create_metal_device)(void);
  void (*release_metal_device)(void *);
  void *(*view_create_metal_view)(void *, void *);
  void *(*view_get_metal_layer)(void *);
  void (*view_release_metal_view)(void *);
  void (*on_main_thread)(dispatch_block_t);
} macdrv_functions = { NULL, get_win_data, release_win_data, NULL, create_metal_device, release_metal_device, create_metal_view, get_metal_layer, release_metal_view, on_main };

int main(int argc, char **argv) {
  if (argc != 2) { fprintf(stderr, "usage: gpuhost <fifo>\n"); return 2; }
  setvbuf(stderr, NULL, _IOLBF, 0);
  const pid_t parent = getppid();
  watch_presents();
  pthread_t t;
  pthread_create(&t, NULL, listener, argv[1]);
  dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(s, DISPATCH_TIME_NOW, NSEC_PER_SEC, 0);
  __block uint64_t last = 0;
  dispatch_source_set_event_handler(s, ^{
    if (getppid() != parent) exit(0); // (the run is over)
    const uint64_t n = atomic_load(&presents);
    if (n != last) fprintf(stderr, "[gpuhost] %llu frames, %llu in the last second\n", n, n - last);
    last = n;
  });
  dispatch_resume(s);
  CFRunLoopRun();
  return 0;
}
