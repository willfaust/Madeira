// SPDX-License-Identifier: GPL-3.0-only
// Portions copyright 2026 thebcd69 (BCD), https://github.com/thebcd69/bcd-games (GPL-3.0-only), modified for Madeira on 2026-12-23.
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
//
// The shader and the parameter handling are BCD's; the pass itself works in place here: the drawable's
// picture is copied once and drawn back into the drawable through the shader, on the game's own command
// buffer. Cost while an effect is on: one picture of the drawable's size (width x height x 4 bytes) and
// the colour table (at most 65 x 65 x 65 x 4 bytes, 1.1 MB). Nothing is allocated while no effect is on.

#import "ScreenEffectsEngine.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* The same order as SfxUniforms in the shader. */
typedef struct {
    float sharpen, vibrance, contrast, brightness, gamma, vignette, bloom, crt, lutStrength, fxaa;
    float hasLUT, lutSize;
    float invW, invH, dstW, dstH;
    float domainMinR, domainMinG, domainMinB, domainInvR, domainInvG, domainInvB;
    float dstSRGB;
} SfxUniforms;

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_active;        /* an effect is on */
static _Atomic int g_holds;         /* a picture copy is allocated */

static MadeiraScreenEffectsParams g_params;
static uint8_t *g_lut_rgba;
static int g_lut_size;
static int g_lut_dirty;
static float g_lut_dmin[3], g_lut_dmax[3] = {1.0f, 1.0f, 1.0f};

static id<MTLDevice> g_dev;
static id<MTLLibrary> g_lib;
static int g_compile_dead;
static id<MTLRenderPipelineState> g_pso[4];
static MTLPixelFormat g_pso_fmt[4];
static int g_pso_next;
static id<MTLTexture> g_lut_tex, g_no_lut;

static id<MTLTexture> g_copy;       /* the picture as the game left it */
static id<MTLTexture> g_copy_read;  /* the same, read without sRGB decoding */

/* One layer at a time, the largest one presenting, as frame generation does: a launcher's or a browser
 * helper's window must not take turns with the game on the one picture copy. A layer that has not presented
 * for 2 s gives its place up. Compared, never dereferenced. */
static void *g_layer;
static uint64_t g_layer_ns, g_layer_area;

static NSString *const kScreenEffectsShader = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct SfxUniforms {\n"
"    float sharpen;\n"
"    float vibrance;\n"
"    float contrast;\n"
"    float brightness;\n"
"    float gamma;\n"
"    float vignette;\n"
"    float bloom;\n"
"    float crt;\n"
"    float lutStrength;\n"
"    float fxaa;\n"
"    float hasLUT;\n"
"    float lutSize;\n"
"    float invW;\n"
"    float invH;\n"
"    float dstW;\n"
"    float dstH;\n"
"    float domainMinR;\n"
"    float domainMinG;\n"
"    float domainMinB;\n"
"    float domainInvR;\n"
"    float domainInvG;\n"
"    float domainInvB;\n"
"    float dstSRGB;\n"
"};\n"
"\n"
"struct SfxOut {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"\n"
"vertex SfxOut madeira_sfx_vs(uint vid [[vertex_id]],\n"
"                               constant SfxUniforms &u [[buffer(0)]]) {\n"
"    SfxOut o;\n"
"    float2 p = float2((vid << 1) & 2, vid & 2);\n"
"    o.pos = float4(p * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
"    o.uv = p;\n"
"    return o;\n"
"}\n"
"\n"
"/* What an sRGB drawable takes: it encodes again when it stores. */\n"
"static float3 sfx_to_linear(float3 c) {\n"
"    return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= 0.04045);\n"
"}\n"
"\n"
"static float sfx_luma(float3 c) {\n"
"    return dot(c, float3(0.299, 0.587, 0.114));\n"
"}\n"
"\n"
"fragment float4 madeira_sfx_fs(SfxOut in [[stage_in]],\n"
"                              texture2d<float> src [[texture(0)]],\n"
"                              texture3d<float> lut [[texture(1)]],\n"
"                              constant SfxUniforms &u [[buffer(0)]]) {\n"
"    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"    float2 uv = in.uv;\n"
"\n"
"    if (u.crt > 0.001) {\n"
"        float2 c = uv * 2.0 - 1.0;\n"
"        float k = u.crt * 0.08;\n"
"        c *= 1.0 + k * float2(c.y * c.y, c.x * c.x);\n"
"        uv = c * 0.5 + 0.5;\n"
"        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {\n"
"            return float4(0.0, 0.0, 0.0, 1.0);\n"
"        }\n"
"    }\n"
"\n"
"    float2 dx = float2(u.invW, 0.0);\n"
"    float2 dy = float2(0.0, u.invH);\n"
"    float4 center = src.sample(s, uv);\n"
"    float3 rgb = center.rgb;\n"
"\n"
"    if (u.fxaa > 0.5) {\n"
"        float3 nw = src.sample(s, uv - dx - dy).rgb;\n"
"        float3 ne = src.sample(s, uv + dx - dy).rgb;\n"
"        float3 sw = src.sample(s, uv - dx + dy).rgb;\n"
"        float3 se = src.sample(s, uv + dx + dy).rgb;\n"
"        float lNW = sfx_luma(nw), lNE = sfx_luma(ne), lSW = sfx_luma(sw), lSE = sfx_luma(se);\n"
"        float lM = sfx_luma(rgb);\n"
"        float lMin = min(lM, min(min(lNW, lNE), min(lSW, lSE)));\n"
"        float lMax = max(lM, max(max(lNW, lNE), max(lSW, lSE)));\n"
"        float2 dir = float2(-((lNW + lNE) - (lSW + lSE)), (lNW + lSW) - (lNE + lSE));\n"
"        float dirReduce = max((lNW + lNE + lSW + lSE) * 0.03125, 1.0 / 128.0);\n"
"        float rcpMin = 1.0 / (min(abs(dir.x), abs(dir.y)) + dirReduce);\n"
"        dir = clamp(dir * rcpMin, float2(-4.0), float2(4.0)) * float2(u.invW, u.invH);\n"
"        float3 a = 0.5 * (src.sample(s, uv + dir * (1.0 / 3.0 - 0.5)).rgb + src.sample(s, uv + dir * (2.0 / 3.0 - 0.5)).rgb);\n"
"        float3 b = a * 0.5 + 0.25 * (src.sample(s, uv + dir * -0.5).rgb + src.sample(s, uv + dir * 0.5).rgb);\n"
"        float lB = sfx_luma(b);\n"
"        rgb = (lB < lMin || lB > lMax) ? a : b;\n"
"    }\n"
"\n"
"    if (u.sharpen > 0.001) {\n"
"        float3 n = src.sample(s, uv - dy).rgb;\n"
"        float3 w = src.sample(s, uv - dx).rgb;\n"
"        float3 e = src.sample(s, uv + dx).rgb;\n"
"        float3 s0 = src.sample(s, uv + dy).rgb;\n"
"        float3 mn = min(min(min(n, s0), min(w, e)), rgb);\n"
"        float3 mx = max(max(max(n, s0), max(w, e)), rgb);\n"
"        float3 amp = clamp(min(mn, 2.0 - mx) / max(mx, 1e-4), 0.0, 1.0);\n"
"        float3 wgt = -amp * (0.125 * u.sharpen);\n"
"        rgb = clamp((rgb + (n + s0 + w + e) * wgt) / max(1.0 + 4.0 * wgt, 1e-4), 0.0, 1.0);\n"
"    }\n"
"\n"
"    if (u.bloom > 0.001) {\n"
"        float2 o1 = float2(u.invW, u.invH) * 2.5;\n"
"        float2 o2 = float2(u.invW, u.invH) * 5.0;\n"
"        float3 glow = float3(0.0);\n"
"        float3 s1 = src.sample(s, uv + float2( o1.x,  o1.y)).rgb;\n"
"        float3 s2 = src.sample(s, uv + float2(-o1.x,  o1.y)).rgb;\n"
"        float3 s3 = src.sample(s, uv + float2( o1.x, -o1.y)).rgb;\n"
"        float3 s4 = src.sample(s, uv + float2(-o1.x, -o1.y)).rgb;\n"
"        float3 s5 = src.sample(s, uv + float2( o2.x,  0.0)).rgb;\n"
"        float3 s6 = src.sample(s, uv + float2(-o2.x,  0.0)).rgb;\n"
"        float3 s7 = src.sample(s, uv + float2( 0.0,   o2.y)).rgb;\n"
"        float3 s8 = src.sample(s, uv + float2( 0.0,  -o2.y)).rgb;\n"
"        glow += max(s1 - 0.62, 0.0) + max(s2 - 0.62, 0.0) + max(s3 - 0.62, 0.0) + max(s4 - 0.62, 0.0);\n"
"        glow += max(s5 - 0.62, 0.0) + max(s6 - 0.62, 0.0) + max(s7 - 0.62, 0.0) + max(s8 - 0.62, 0.0);\n"
"        rgb = clamp(rgb + glow * (u.bloom * 0.11), 0.0, 1.0);\n"
"    }\n"
"\n"
"    if (abs(u.brightness) > 0.001 || abs(u.contrast) > 0.001) {\n"
"        rgb = clamp((rgb + u.brightness - 0.5) * (1.0 + u.contrast) + 0.5, 0.0, 1.0);\n"
"    }\n"
"    if (abs(u.gamma - 1.0) > 0.001) {\n"
"        rgb = pow(max(rgb, float3(0.0001)), float3(1.0 / max(u.gamma, 0.25)));\n"
"    }\n"
"    if (abs(u.vibrance) > 0.001) {\n"
"        float l = sfx_luma(rgb);\n"
"        float mx = max(rgb.r, max(rgb.g, rgb.b));\n"
"        float mn = min(rgb.r, min(rgb.g, rgb.b));\n"
"        float sat = mx - mn;\n"
"        float amt = u.vibrance >= 0.0 ? u.vibrance * (1.0 - sat) : u.vibrance;\n"
"        rgb = clamp(mix(float3(l), rgb, clamp(1.0 + amt, 0.0, 2.5)), 0.0, 1.0);\n"
"    }\n"
"\n"
"    if (u.hasLUT > 0.5 && u.lutStrength > 0.001) {\n"
"        float3 domMin = float3(u.domainMinR, u.domainMinG, u.domainMinB);\n"
"        float3 domInv = float3(u.domainInvR, u.domainInvG, u.domainInvB);\n"
"        float3 normC = clamp((rgb - domMin) * domInv, 0.0, 1.0);\n"
"        float3 coord = (0.5 + normC * (u.lutSize - 1.0)) / u.lutSize;\n"
"        float3 graded = lut.sample(s, coord).rgb;\n"
"        rgb = clamp(mix(rgb, graded, u.lutStrength), 0.0, 1.0);\n"
"    }\n"
"\n"
"    if (u.crt > 0.001) {\n"
"        float scan = 0.5 + 0.5 * sin(uv.y * u.dstH * 3.14159265);\n"
"        float scanDark = 1.0 - u.crt * 0.32 * (1.0 - scan);\n"
"        float triad = fmod(floor(in.pos.x), 3.0);\n"
"        float3 mask = mix(float3(1.0), float3(triad == 0.0 ? 1.12 : 0.90,\n"
"                                             triad == 1.0 ? 1.12 : 0.90,\n"
"                                             triad == 2.0 ? 1.12 : 0.90), u.crt * 0.65);\n"
"        rgb = clamp(rgb * scanDark * mask, 0.0, 1.0);\n"
"    }\n"
"\n"
"    if (u.vignette > 0.001) {\n"
"        float dist = length(in.uv - 0.5) * 1.41421356;\n"
"        float vig = 1.0 - u.vignette * 0.70 * smoothstep(0.42, 1.02, dist);\n"
"        rgb *= max(vig, 0.0);\n"
"    }\n"
"\n"
"    if (u.dstSRGB > 0.5) rgb = sfx_to_linear(clamp(rgb, 0.0, 1.0));\n"
"    return float4(rgb, center.a);\n"
"}\n";

/* A thread killed with its Wine process can leave the lock held: wait a bounded time, then go on without. */
static int sfx_lock(int ms) {
    for (int i = 0; i <= ms * 5; i++) {
        if (pthread_mutex_trylock(&g_mu) == 0) return 1;
        struct timespec t = {0, 200000};
        nanosleep(&t, NULL);
    }
    return 0;
}

static float sfx_clamp(float v, float lo, float hi) {
    if (!isfinite(v)) return lo > 0.0f ? 1.0f : 0.0f;
    return v < lo ? lo : (v > hi ? hi : v);
}

static void sfx_recompute_locked(void) {
    const MadeiraScreenEffectsParams *p = &g_params;
    int on = p->sharpen > 0.001f || fabsf(p->vibrance) > 0.001f || fabsf(p->contrast) > 0.001f
        || fabsf(p->brightness) > 0.001f || (p->gamma > 0.0f && fabsf(p->gamma - 1.0f) > 0.001f)
        || p->vignette > 0.001f || p->bloom > 0.001f || p->crt > 0.001f || p->fxaa
        || (g_lut_rgba && p->lut_strength > 0.001f);
    atomic_store_explicit(&g_active, on, memory_order_release);
}

static void sfx_release_copy_locked(void) {
    g_copy = nil;
    g_copy_read = nil;
    g_layer = NULL;
    atomic_store_explicit(&g_holds, 0, memory_order_relaxed);
}

void madeira_sfx_set_params(const MadeiraScreenEffectsParams *params) {
    if (!sfx_lock(250)) { fprintf(stderr, "[screen-fx] the settings are busy: nothing changed\n"); return; }
    memset(&g_params, 0, sizeof g_params);
    g_params.gamma = 1.0f;
    if (params) {
        g_params.sharpen = sfx_clamp(params->sharpen, 0.0f, 1.0f);
        g_params.vibrance = sfx_clamp(params->vibrance, -1.0f, 1.0f);
        g_params.contrast = sfx_clamp(params->contrast, -0.5f, 0.5f);
        g_params.brightness = sfx_clamp(params->brightness, -0.5f, 0.5f);
        g_params.gamma = sfx_clamp(params->gamma, 0.5f, 2.5f);
        g_params.vignette = sfx_clamp(params->vignette, 0.0f, 1.0f);
        g_params.bloom = sfx_clamp(params->bloom, 0.0f, 1.0f);
        g_params.crt = sfx_clamp(params->crt, 0.0f, 1.0f);
        g_params.lut_strength = sfx_clamp(params->lut_strength, 0.0f, 1.0f);
        g_params.fxaa = params->fxaa ? 1 : 0;
    }
    sfx_recompute_locked();
    pthread_mutex_unlock(&g_mu);
}

void madeira_sfx_set_lut(int size, const uint8_t *rgba, const float domain_min[3], const float domain_max[3]) {
    uint8_t *copy = NULL;
    size_t bytes = 0;
    if (size >= 2 && size <= 65 && rgba && domain_min && domain_max) {
        bytes = (size_t)size * (size_t)size * (size_t)size * 4u;
        if ((copy = malloc(bytes))) memcpy(copy, rgba, bytes);
    }
    if (!sfx_lock(250)) { free(copy); fprintf(stderr, "[screen-fx] the settings are busy: the color table stays\n"); return; }
    free(g_lut_rgba);
    g_lut_rgba = copy;
    g_lut_size = copy ? size : 0;
    for (int i = 0; i < 3; i++) {
        g_lut_dmin[i] = copy ? domain_min[i] : 0.0f;
        g_lut_dmax[i] = copy && domain_max[i] > domain_min[i] ? domain_max[i] : g_lut_dmin[i] + 1.0f;
    }
    g_lut_tex = nil;
    g_lut_dirty = copy != NULL;
    sfx_recompute_locked();
    pthread_mutex_unlock(&g_mu);
}

void madeira_sfx_reset(void) {
    madeira_sfx_set_params(NULL);
    madeira_sfx_set_lut(0, NULL, NULL, NULL);
    if (!sfx_lock(250)) return;
    sfx_release_copy_locked();
    pthread_mutex_unlock(&g_mu);
}

__attribute__((used, visibility("default")))
int madeira_sfx_wanted(void) {
    return atomic_load_explicit(&g_active, memory_order_acquire);
}

static int sfx_format(MTLPixelFormat f, MTLPixelFormat *plain) {
    switch (f) {
        case MTLPixelFormatBGRA8Unorm_sRGB: *plain = MTLPixelFormatBGRA8Unorm; return 1;
        case MTLPixelFormatRGBA8Unorm_sRGB: *plain = MTLPixelFormatRGBA8Unorm; return 1;
        case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatBGR10A2Unorm: case MTLPixelFormatRGB10A2Unorm: *plain = f; return 1;
        default: return 0;
    }
}

static id<MTLRenderPipelineState> sfx_pipeline_locked(id<MTLDevice> dev, MTLPixelFormat fmt) {
    NSError *err = nil;
    if (g_dev != dev) {
        for (int i = 0; i < 4; i++) g_pso[i] = nil;
        g_lib = nil; g_lut_tex = nil; g_no_lut = nil; g_copy = nil; g_copy_read = nil;
        g_lut_dirty = g_lut_rgba != NULL;
        g_compile_dead = 0;
        g_dev = dev;
    }
    for (int i = 0; i < 4; i++)
        if (g_pso[i] && g_pso_fmt[i] == fmt) return g_pso[i];
    if (g_compile_dead) return nil;
    if (!g_lib) g_lib = [dev newLibraryWithSource:kScreenEffectsShader options:nil error:&err];
    id<MTLRenderPipelineState> pso = nil;
    if (g_lib) {
        MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
        desc.vertexFunction = [g_lib newFunctionWithName:@"madeira_sfx_vs"];
        desc.fragmentFunction = [g_lib newFunctionWithName:@"madeira_sfx_fs"];
        desc.colorAttachments[0].pixelFormat = fmt;
        pso = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
    }
    if (!pso) {
        fprintf(stderr, "[screen-fx] off for this run: the shader could not be built (format %lu): %s\n",
                (unsigned long)fmt, err ? err.localizedDescription.UTF8String : "?");
        g_compile_dead = 1;
        return nil;
    }
    int slot = g_pso_next++ & 3;
    g_pso[slot] = pso;
    g_pso_fmt[slot] = fmt;
    return pso;
}

static id<MTLTexture> sfx_table(id<MTLDevice> dev, NSUInteger n, const uint8_t *rgba) {
    MTLTextureDescriptor *d = [[MTLTextureDescriptor alloc] init];
    d.textureType = MTLTextureType3D;
    d.pixelFormat = MTLPixelFormatRGBA8Unorm;
    d.width = n; d.height = n; d.depth = n;
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    [t replaceRegion:MTLRegionMake3D(0, 0, 0, n, n, n) mipmapLevel:0 slice:0 withBytes:rgba bytesPerRow:n * 4 bytesPerImage:n * n * 4];
    return t;
}

/* The picture copy, made again when the drawable's size or format changes. */
static int sfx_copy_locked(id<MTLDevice> dev, id<MTLTexture> dst, MTLPixelFormat plain) {
    if (g_copy && g_copy.width == dst.width && g_copy.height == dst.height && g_copy.pixelFormat == dst.pixelFormat) return 1;
    g_copy = nil; g_copy_read = nil;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:dst.pixelFormat width:dst.width height:dst.height mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = plain == dst.pixelFormat ? MTLTextureUsageShaderRead : MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    id<MTLTexture> r = t && plain != dst.pixelFormat ? [t newTextureViewWithPixelFormat:plain] : t;
    if (!t || !r) {
        static _Atomic int told;
        if (!atomic_exchange(&told, 1)) fprintf(stderr, "[screen-fx] no memory for the picture copy: the picture stays as it is\n");
        atomic_store_explicit(&g_holds, 0, memory_order_relaxed);
        return 0;
    }
    g_copy = t; g_copy_read = r;
    atomic_store_explicit(&g_holds, 1, memory_order_relaxed);
    fprintf(stderr, "[screen-fx] on: %lux%lu, format %lu, %.1f MB\n", (unsigned long)dst.width, (unsigned long)dst.height,
            (unsigned long)dst.pixelFormat, (double)t.allocatedSize / 1048576.0);
    return 1;
}

/* Is another, larger layer the one that gets the effects? */
static int sfx_other_layer_locked(void *layer, uint64_t area) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (g_layer && layer != g_layer && now - g_layer_ns < 2000000000ull && area <= g_layer_area) return 1;
    g_layer = layer; g_layer_ns = now; g_layer_area = area;
    return 0;
}

__attribute__((used, visibility("default")))
int madeira_sfx_apply(void *cb_ptr, void *drawable_ptr) {
    int active = madeira_sfx_wanted();
    if (!active && !atomic_load_explicit(&g_holds, memory_order_relaxed)) return 0;
    if (!cb_ptr || !drawable_ptr) return 0;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)cb_ptr;
        id<CAMetalDrawable> drawable = (__bridge id<CAMetalDrawable>)drawable_ptr;
        id<MTLTexture> dst = drawable.texture, copy = nil, read = nil, table = nil;
        id<MTLRenderPipelineState> pso = nil;
        MTLPixelFormat plain = MTLPixelFormatInvalid;
        SfxUniforms u;
        if (!active) {   /* switched off while the game runs: the copy goes back */
            if (pthread_mutex_trylock(&g_mu) == 0) {
                if (!madeira_sfx_wanted()) {
                    sfx_release_copy_locked();
                    fprintf(stderr, "[screen-fx] off: the picture copy is released\n");
                }
                pthread_mutex_unlock(&g_mu);
            }
            return 0;
        }
        if (!dst.width || !dst.height) return 0;
        if (dst.framebufferOnly) {
            /* Switched on while the game runs, on a layer whose drawables cannot be read: ask for readable
             * ones on the main thread, where layer properties are set, and let this frame through. */
            static _Atomic unsigned asked;
            if (atomic_fetch_add_explicit(&asked, 1, memory_order_relaxed) % 120 == 0) {
                CAMetalLayer *layer = drawable.layer;
                dispatch_async(dispatch_get_main_queue(), ^{ layer.framebufferOnly = NO; });
            }
            return 0;
        }
        if (!sfx_format(dst.pixelFormat, &plain)) {
            static _Atomic int told;
            if (!atomic_exchange(&told, 1))
                fprintf(stderr, "[screen-fx] not applied: the game shows an HDR picture (format %lu)\n", (unsigned long)dst.pixelFormat);
            return 0;
        }
        static _Atomic unsigned busy;   /* a lock held by a killed thread: stop waiting for it after 30 frames */
        if (!sfx_lock(atomic_load_explicit(&busy, memory_order_relaxed) < 30 ? 4 : 0)) {
            if (atomic_fetch_add_explicit(&busy, 1, memory_order_relaxed) == 29)
                fprintf(stderr, "[screen-fx] not applied: the settings stay busy\n");
            return 0;
        }
        atomic_store_explicit(&busy, 0, memory_order_relaxed);
        if (!madeira_sfx_wanted() || sfx_other_layer_locked((__bridge void *)drawable.layer, (uint64_t)dst.width * dst.height)
            || !(pso = sfx_pipeline_locked(dst.device, dst.pixelFormat)) || !sfx_copy_locked(dst.device, dst, plain)) {
            pthread_mutex_unlock(&g_mu);
            return 0;
        }
        if (g_lut_dirty) { g_lut_tex = sfx_table(dst.device, (NSUInteger)g_lut_size, g_lut_rgba); g_lut_dirty = 0; }
        if (!g_no_lut) { const uint8_t white[4] = {255, 255, 255, 255}; g_no_lut = sfx_table(dst.device, 1, white); }
        copy = g_copy; read = g_copy_read; table = g_lut_tex ? g_lut_tex : g_no_lut;
        memset(&u, 0, sizeof u);
        u.sharpen = g_params.sharpen; u.vibrance = g_params.vibrance; u.contrast = g_params.contrast;
        u.brightness = g_params.brightness; u.gamma = g_params.gamma; u.vignette = g_params.vignette;
        u.bloom = g_params.bloom; u.crt = g_params.crt; u.lutStrength = g_params.lut_strength;
        u.fxaa = g_params.fxaa ? 1.0f : 0.0f;
        u.hasLUT = g_lut_tex ? 1.0f : 0.0f;
        u.lutSize = g_lut_size >= 2 ? (float)g_lut_size : 2.0f;
        u.invW = 1.0f / (float)dst.width; u.invH = 1.0f / (float)dst.height;
        u.dstW = (float)dst.width; u.dstH = (float)dst.height;
        u.domainMinR = g_lut_dmin[0]; u.domainMinG = g_lut_dmin[1]; u.domainMinB = g_lut_dmin[2];
        u.domainInvR = 1.0f / fmaxf(1e-5f, g_lut_dmax[0] - g_lut_dmin[0]);
        u.domainInvG = 1.0f / fmaxf(1e-5f, g_lut_dmax[1] - g_lut_dmin[1]);
        u.domainInvB = 1.0f / fmaxf(1e-5f, g_lut_dmax[2] - g_lut_dmin[2]);
        u.dstSRGB = plain != dst.pixelFormat ? 1.0f : 0.0f;
        pthread_mutex_unlock(&g_mu);

        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:dst toTexture:copy];
        [blit endEncoding];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:pso];
        [enc setVertexBytes:&u length:sizeof u atIndex:0];
        [enc setFragmentBytes:&u length:sizeof u atIndex:0];
        [enc setFragmentTexture:read atIndex:0];
        [enc setFragmentTexture:table atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
    }
    return 1;
}
