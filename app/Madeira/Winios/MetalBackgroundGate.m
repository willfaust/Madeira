/* GPL-3.0-or-later WITH the Madeira Converter Exception, version 1. */
/* Copyright 2026 ft7t8drgwf-wq */
// MetalBackgroundGate.m -- no Metal command buffer is committed while Madeira
// is not the active app (BackgroundRun.swift installs it; madeira.cfg
// background-gpu-gate = 0 leaves it out).
//
// iOS refuses GPU work from an app in the background: the command buffer
// fails ("Insufficient Permission (to submit GPU work from background)") and
// MoltenVK then marks its VkDevice lost, so a Zink OpenGL game (Project
// Zomboid) never draws again. While Madeira kept running in the background
// only for its few seconds of grace, little could reach the GPU; now that it
// keeps running (BackgroundRun.swift), a game that loads in the background
// uploads textures, and Zink submits them without presenting -- past the
// present gates (madeira_gl_wait_active in WiniosGL.m, winemetal's
// background-pause).
//
// So every -[MTLCommandBuffer commit] made off the main thread waits here from
// WillResignActive until DidBecomeActive: that thread stands still, the
// others (CPU loading) carry on. The main thread never waits: it delivers the
// notification that ends the wait, and Madeira's own UI commits there. The
// concrete command buffer classes the device hands out are found once, at
// install, and their -commit is wrapped. Metal 4 queues (KosmicKrisp) are not
// covered.
//
// (gpu-meter-vk) The same wrapped -commit is where the GPU busy figure of the
// overlay and the session summary comes from for games that do not draw
// through DXMT: MoltenVK (Vulkan, and OpenGL through Zink) commits here too.
// KosmicKrisp's Metal 4 queue reports its own times (madeira_vk_gpu_interval).

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>

#include <dlfcn.h>
#include <os/lock.h>
#include <pthread.h>
#include <string.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#define MBG_CLASSES 4

static pthread_mutex_t mbg_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t mbg_cond = PTHREAD_COND_INITIALIZER;
static int mbg_inactive;
static int mbg_count;                  /* wrapped classes; 0 = not installed */
static unsigned mbg_logged;
/* vk-leave-drain: a Vulkan game that is left stops at its next present, and the work it submitted before goes through
 * first. Held from the first moment, a buffer another queue's committed buffer waits for never ran: that one timed out
 * on the GPU about 4 s later and MoltenVK lost the device for good (BeamNG.drive, 0.3.13). Apple allows finishing the
 * current frame after WillResignActive; the limit is DidEnterBackground, or MBG_DRAIN_S if that comes first.
 * Only once the game has presented through Vulkan. Off: env.MADEIRA_VK_LEAVE_DRAIN = 0 (holds at once, as before). */
#define MBG_DRAIN_S 0.8
static int mbg_background;             /* mbg_lock */
static double mbg_left_at;             /* mbg_lock */
static unsigned mbg_drained;           /* mbg_lock: buffers let through since the app was left */
static _Atomic int mbg_vk_presents;
/* 1 (default): while inactive, a commit whose caller is SwiftUI's RenderBox is not held. Held, it left
 * the main thread waiting on RenderBox in the scene-update watchdog (10 s) when Madeira went to the
 * background: 0x8BADF00D, Sentry GET-HELP-LOGS-31W. 0 = hold every off-main commit (0.2.180). Only
 * RenderBox is matched (not all system images): a tail-called commit could show libdispatch as caller. */
static int mbg_skip_render = 1;

void madeira_metal_gate_skip_system(int on) { mbg_skip_render = on; }

static double mbg_now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

/* mbg_lock held, app inactive */
static int mbg_draining(void) {
    return !mbg_background && atomic_load_explicit(&mbg_vk_presents, memory_order_relaxed)
           && mbg_now() - mbg_left_at < MBG_DRAIN_S;
}

static int mbg_inactive_now(void) {
    pthread_mutex_lock(&mbg_lock);
    int v = mbg_inactive;
    pthread_mutex_unlock(&mbg_lock);
    return v;
}

/* Looked up only while inactive, never on the active render path. */
static int mbg_caller_is_renderbox(void *ra) {
    Dl_info info;
    if (!ra || !dladdr(ra, &info) || !info.dli_fname) return 0;
    return strstr(info.dli_fname, "/RenderBox.framework/") != NULL;
}

static Class mbg_class[MBG_CLASSES];
static IMP mbg_orig[MBG_CLASSES];

static void mbg_set(int inactive) {
    pthread_mutex_lock(&mbg_lock);
    if (inactive && !mbg_inactive) {
        mbg_left_at = mbg_now();
        mbg_drained = 0;
    }
    if (!inactive) mbg_background = 0;
    mbg_inactive = inactive;
    pthread_cond_broadcast(&mbg_cond);
    pthread_mutex_unlock(&mbg_lock);
}

static void mbg_enter_background(void) {
    pthread_mutex_lock(&mbg_lock);
    mbg_background = 1;
    pthread_mutex_unlock(&mbg_lock);
}

/* vk-leave-drain: win32u calls this right before a Vulkan game's present (vulkan_ios.c), with no lock held. */
__attribute__((used, visibility("default")))
void madeira_vk_present_wait_active(void) {
    static _Atomic int on = -1;
    int v = atomic_load_explicit(&on, memory_order_relaxed);
    if (v < 0) {
        const char *e = getenv("MADEIRA_VK_LEAVE_DRAIN");
        v = mbg_count && !(e && e[0] == '0' && !e[1]);   /* not with background-gpu-gate = 0 */
        atomic_store_explicit(&on, v, memory_order_relaxed);
    }
    if (!v || [NSThread isMainThread]) return;
    atomic_store_explicit(&mbg_vk_presents, 1, memory_order_relaxed);
    pthread_mutex_lock(&mbg_lock);
    if (mbg_inactive) {
        double t0 = mbg_now();
        fprintf(stderr, "[vk-leave] app inactive: the game stops before its next Vulkan present rev=vk-leave-drain-1\n");
        while (mbg_inactive) pthread_cond_wait(&mbg_cond, &mbg_lock);
        fprintf(stderr, "[vk-leave] app active: presents go on after %.1f s, %u command buffers finished first\n",
                mbg_now() - t0, mbg_drained);
    }
    pthread_mutex_unlock(&mbg_lock);
}

static void mbg_wait(void) {
    pthread_mutex_lock(&mbg_lock);
    if (mbg_inactive && mbg_draining()) {
        mbg_drained++;
    } else if (mbg_inactive) {
        struct timespec t0, t1;
        int log = mbg_logged < 32;
        if (log) mbg_logged++;
        clock_gettime(CLOCK_MONOTONIC, &t0);
        if (log) fprintf(stderr, "[metal-bg] app inactive: a command buffer waits until Madeira is active again\n");
        while (mbg_inactive) pthread_cond_wait(&mbg_cond, &mbg_lock);
        clock_gettime(CLOCK_MONOTONIC, &t1);
        if (log) fprintf(stderr, "[metal-bg] app active: committed after %.1f s\n",
                         (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9);
    }
    pthread_mutex_unlock(&mbg_lock);
}

/* KosmicKrisp commits to a Metal 4 queue, which has no command buffer to wrap: it calls this before each submit
 * (build/mesa-ios/patches, looked up in the app and weak there). Not installed or active: returns at once. */
__attribute__((used, visibility("default")))
void madeira_metal_gate_wait(void) {
    if (![NSThread isMainThread]) mbg_wait();
}

/* ---- (gpu-meter-vk) GPU busy time for every way a game draws ------------
 * winemetal's own meter (madeira_gpu_meter_*, winemetal_unix.c) counts DXMT and Madeira's Direct3D 12, whose command
 * buffers it commits. MoltenVK and KosmicKrisp never pass it, so their games read n/a. This second meter counts what
 * winemetal does not, the same way (the part of GPUStartTime..GPUEndTime no earlier buffer covered), and
 * madeira_gpu_total_* below hands out one figure: winemetal's while it moves, else this one.
 * On by default (gpu-meter-vk-on); env.MADEIRA_GPU_METER_VK = 0: such games read n/a and nothing is attached. */
extern void madeira_gpu_meter_enable(int on);
extern double madeira_gpu_meter_busy_seconds(void);
extern uint64_t madeira_gpu_meter_cmdbufs(void);

static _Atomic int vkm_on;        /* someone reads the figure */
static _Atomic int vkm_attach;    /* and winemetal's meter stands still: count commits here */
static os_unfair_lock vkm_lock = OS_UNFAIR_LOCK_INIT;
static double vkm_busy_s, vkm_last_end;
static uint64_t vkm_buffers;

static int vkm_enabled(void) {
    static _Atomic int v = -1;
    int on = atomic_load_explicit(&v, memory_order_relaxed);
    if (on < 0) {
        const char *e = getenv("MADEIRA_GPU_METER_VK");
        on = !(e && e[0] == '0' && !e[1]);
        atomic_store_explicit(&v, on, memory_order_relaxed);
    }
    return on;
}

/* One finished piece of GPU work, in seconds on Metal's clock. Also called by KosmicKrisp from its commit feedback
 * (build/mesa-ios/patches, looked up in the app and weak there); any thread. */
__attribute__((used, visibility("default")))
void madeira_vk_gpu_interval(double start, double end) {
    if (!atomic_load_explicit(&vkm_on, memory_order_relaxed) || start <= 0.0 || end <= start) return;
    os_unfair_lock_lock(&vkm_lock);
    if (start < vkm_last_end) start = vkm_last_end;
    if (end > start) vkm_busy_s += end - start;
    if (end > vkm_last_end) vkm_last_end = end;
    vkm_buffers++;
    os_unfair_lock_unlock(&vkm_lock);
}

/* SwiftUI's render thread commits through here too, and its work is not the game's. dladdr is slow, so the answer is
 * kept per calling address (code addresses are 4-byte aligned: bit 0 holds it). */
static int vkm_caller_is_ui(void *ra) {
    static _Atomic uintptr_t seen[16];
    uintptr_t key = (uintptr_t)ra & ~(uintptr_t)3;
    _Atomic uintptr_t *slot = &seen[(key >> 2) & 15];
    uintptr_t v = atomic_load_explicit(slot, memory_order_relaxed);
    if (v && (v & ~(uintptr_t)3) == key) return (int)(v & 1);
    int ui = mbg_caller_is_renderbox(ra);
    atomic_store_explicit(slot, key | (uintptr_t)ui, memory_order_relaxed);
    return ui;
}

static void vkm_note_commit(id<MTLCommandBuffer> buffer, void *ra) {
    if (!atomic_load_explicit(&vkm_attach, memory_order_relaxed) || vkm_caller_is_ui(ra)) return;
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> done) {
        madeira_vk_gpu_interval(done.GPUStartTime, done.GPUEndTime);
    }];
}

/* What the overlay and the session summary read; main thread. Both figures only grow. Each call adds what one of the
 * two meters gained since the last call, so a game that uses both (a Direct3D game with an OpenGL window) is not
 * counted twice. winemetal's comes first, and until it has stood still for 2 s nothing is attached here. */
static double tot_busy_s, tot_dxmt_s, tot_vk_s, tot_dxmt_moved_at = -10.0;
static uint64_t tot_buffers, tot_dxmt_n, tot_vk_n;

static double vkm_now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void vkm_update(void) {
    double dxmt_s = madeira_gpu_meter_busy_seconds(), vk_s;
    uint64_t dxmt_n = madeira_gpu_meter_cmdbufs(), vk_n;
    os_unfair_lock_lock(&vkm_lock);
    vk_s = vkm_busy_s; vk_n = vkm_buffers;
    os_unfair_lock_unlock(&vkm_lock);
    if (dxmt_n != tot_dxmt_n) {
        tot_busy_s += dxmt_s - tot_dxmt_s;
        tot_buffers += dxmt_n - tot_dxmt_n;
        tot_dxmt_moved_at = vkm_now();
        atomic_store_explicit(&vkm_attach, 0, memory_order_relaxed);
    } else if (vkm_now() - tot_dxmt_moved_at > 2.0) {
        tot_busy_s += vk_s - tot_vk_s;
        tot_buffers += vk_n - tot_vk_n;
        atomic_store_explicit(&vkm_attach, atomic_load_explicit(&vkm_on, memory_order_relaxed), memory_order_relaxed);
    }
    tot_dxmt_s = dxmt_s; tot_dxmt_n = dxmt_n;
    tot_vk_s = vk_s; tot_vk_n = vk_n;
}

void madeira_gpu_total_enable(int on) {
    madeira_gpu_meter_enable(on);
    atomic_store_explicit(&vkm_on, on && vkm_enabled(), memory_order_relaxed);
    vkm_update();
}

double madeira_gpu_total_busy_seconds(void) { vkm_update(); return tot_busy_s; }
uint64_t madeira_gpu_total_cmdbufs(void) { return tot_buffers; }   /* as of the last madeira_gpu_total_busy_seconds */

/* The wrapped -commit: the original of the nearest wrapped class. */
static void mbg_commit(id self, SEL cmd) {
    IMP orig = NULL;
    for (Class c = object_getClass(self); c && !orig; c = class_getSuperclass(c))
        for (int i = 0; i < mbg_count; i++)
            if (mbg_class[i] == c) { orig = mbg_orig[i]; break; }
    if (![NSThread isMainThread]) {
        if (!(mbg_skip_render && mbg_inactive_now() && mbg_caller_is_renderbox(__builtin_return_address(0)))) mbg_wait();
        vkm_note_commit(self, __builtin_return_address(0));
    }
    if (orig) ((void (*)(id, SEL))orig)(self, cmd);
}

static void mbg_wrap(Class cls) {
    if (!cls || mbg_count >= MBG_CLASSES) return;
    for (int i = 0; i < mbg_count; i++)
        if (mbg_class[i] == cls) return;
    Method m = class_getInstanceMethod(cls, @selector(commit));
    if (!m) return;
    IMP orig = method_getImplementation(m);
    if (orig == (IMP)mbg_commit) return;
    /* An inherited -commit gets an override on this class only; its own is replaced. */
    if (!class_addMethod(cls, @selector(commit), (IMP)mbg_commit, method_getTypeEncoding(m)))
        orig = method_setImplementation(m, (IMP)mbg_commit);
    mbg_class[mbg_count] = cls;
    mbg_orig[mbg_count] = orig;
    mbg_count++;
    fprintf(stderr, "[metal-bg] command buffers of %s wait while Madeira is in the background\n",
            class_getName(cls));
}

/* swap-late (build/ntdll-unix/virtual_ios.c, env.MADEIRA_SWAP_LATE = 1): a no-copy buffer keeps the pages its
 * memory has now, so that memory must be where it stays before Metal takes it. Installed by
 * ios_swap_late_run when the first block is noted, so nothing is wrapped with the switch off.
 * void * for the objects: ARC must not touch the +1 result it hands through. */
extern void madeira_swap_late_pin(const void *ptr, size_t len);
typedef void *(*mbg_nocopy_imp)(void *, SEL, void *, NSUInteger, NSUInteger, void *);
static mbg_nocopy_imp mbg_nocopy_orig;

static void *mbg_nocopy(void *self, SEL cmd, void *ptr, NSUInteger len, NSUInteger options, void *deallocator) {
    madeira_swap_late_pin(ptr, len);
    return mbg_nocopy_orig(self, cmd, ptr, len, options, deallocator);
}

/* 1 = every no-copy buffer goes through mbg_nocopy; 0 = no block may stay in RAM to move later. */
int madeira_swap_late_wrap_metal(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            SEL sel = @selector(newBufferWithBytesNoCopy:length:options:deallocator:);
            Class cls = object_getClass(device);
            Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
            if (!m) return;
            mbg_nocopy_orig = (mbg_nocopy_imp)method_getImplementation(m);
            if (!class_addMethod(cls, sel, (IMP)mbg_nocopy, method_getTypeEncoding(m)))
                method_setImplementation(m, (IMP)mbg_nocopy);
        }
    });
    return mbg_nocopy_orig != NULL;
}

/* Called once on the main thread, before a game starts. Returns the number of classes wrapped. */
int madeira_metal_gate_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            id<MTLCommandQueue> queue = [device newCommandQueue];
            if (!queue) return;
            /* the kinds DXMT, MoltenVK and Mesa ask for; none is committed */
            mbg_wrap(object_getClass([queue commandBuffer]));
            mbg_wrap(object_getClass([queue commandBufferWithUnretainedReferences]));
            MTLCommandBufferDescriptor *d = [MTLCommandBufferDescriptor new];
            d.errorOptions = MTLCommandBufferErrorOptionEncoderExecutionStatus;
            mbg_wrap(object_getClass([queue commandBufferWithDescriptor:d]));
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            [nc addObserverForName:@"UIApplicationWillResignActiveNotification" object:nil queue:nil
                        usingBlock:^(NSNotification *n) { (void)n; mbg_set(1); }];
            [nc addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:nil
                        usingBlock:^(NSNotification *n) { (void)n; mbg_set(0); }];
            [nc addObserverForName:@"UIApplicationDidEnterBackgroundNotification" object:nil queue:nil
                        usingBlock:^(NSNotification *n) { (void)n; mbg_enter_background(); }];
        }
    });
    return mbg_count;
}
