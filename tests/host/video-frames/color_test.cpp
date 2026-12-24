// SPDX-License-Identifier: GPL-3.0-or-later
// Part of tests/host/check-video-frames.py.
// Runs the app's own conversion shaders (shader.inc, taken out of VideoFrames.m): a color goes to Y, Cb and Cr in 8 bits
// and comes back.
#include "../screen-effects/metal_shim.h"
#include <cstdio>
#define vertex
#define fragment
#define constant const
inline float saturate(float v) { return clamp(v, 0, 1); }
inline float3 saturate(float3 v) { return clamp(v, float3(0), float3(1)); }
inline float3 step(float e, float3 v) { return {v.x < e ? 0.f : 1.f, v.y < e ? 0.f : 1.f, v.z < e ? 0.f : 1.f}; }
inline float2 rg(float4 v) { return {v.x, v.y}; }
#include "shader.inc"

static int failed = 0;
static void expect(bool ok, const char *what) { printf("%s: %s\n", ok ? "PASS" : "FAIL", what); failed += !ok; }
static texture2d<float> one(float4 c) { texture2d<float> t; t.w = t.h = 1; t.px = {c}; return t; }
static float stored(float v) { return std::floor(saturate(v) * 255 + 0.5f) / 255; }
int main() {
    VfOut in; in.uv = float2(0.5f, 0.5f);
    for (int video = 0; video < 2; video++) for (int lin = 0; lin < 2; lin++) {
        VfArgs a; a.lin = float(lin); a.video = float(video);
        float worst = 0, low = 1, high = 0;
        for (int r = 0; r <= 255; r += 17) for (int g = 0; g <= 255; g += 17) for (int b = 0; b <= 255; b += 17) {
            float3 want(r / 255.f, g / 255.f, b / 255.f);
            auto pic = one(float4(lin ? vf_decode(want) : want, 1));
            float4 y = vf_y(in, pic, a), c = vf_c(in, pic, a);
            low = std::min(low, y.r); high = std::max(high, y.r);
            float3 got = vf_rgb(in, one(float4(stored(y.r), 0, 0, 1)), one(float4(stored(c.r), stored(c.g), 0, 1)), a).rgb;
            if (lin) got = vf_encode(got);
            worst = std::max({worst, std::fabs(got.r - want.r), std::fabs(got.g - want.g), std::fabs(got.b - want.b)});
        }
        char what[160];
        snprintf(what, sizeof what, "%s range, %s layer: every color comes back within 3 of 255 (%.2f)", video ? "video" : "full", lin ? "sRGB" : "plain", worst * 255);
        expect(worst * 255 <= 3, what);
        expect(video ? std::fabs(low * 255 - 16) < 0.6f && std::fabs(high * 255 - 235) < 0.6f : low < 0.002f && high > 0.998f, "black and white sit where the format puts them");
    }
    VfOut c0 = vf_vs(0), c1 = vf_vs(1), c2 = vf_vs(2);
    expect(c0.pos.x == -1 && c0.pos.y == 1 && c0.uv.x == 0 && c0.uv.y == 0 && c1.pos.x == 3 && c2.pos.y == -3, "one triangle covers the picture, the right way up");
    return failed != 0;
}
