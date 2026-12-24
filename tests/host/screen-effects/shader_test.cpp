// SPDX-License-Identifier: GPL-3.0-or-later
// Part of tests/host/check-screen-effects.py.
// Runs the app's own shader text (shader.inc, taken out of ScreenEffectsEngine.m) over a small test picture.
#include "metal_shim.h"
#include <cstdio>
#include <cstring>
#define vertex
#define fragment
#define constant const
#define abs msl_abs     // the C library's own abs and fmod would make these calls ambiguous
#define fmod msl_fmod
#include "shader.inc"
#undef abs
#undef fmod

static const int W = 96, H = 54;
static texture2d<float> pic;
static texture3d<float> lut;
static SfxUniforms base() {
    SfxUniforms u; memset(&u, 0, sizeof u);
    u.gamma = 1; u.lutSize = 2; u.invW = 1.f / W; u.invH = 1.f / H; u.dstW = W; u.dstH = H;
    u.domainInvR = u.domainInvG = u.domainInvB = 1;
    return u;
}
static std::vector<float4> draw(const SfxUniforms &u) {
    std::vector<float4> out;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        SfxOut in; in.pos = float4(x + 0.5f, y + 0.5f, 0, 1); in.uv = float2((x + 0.5f) / W, (y + 0.5f) / H);
        out.push_back(madeira_sfx_fs(in, pic, lut, u));
    }
    return out;
}
static int failed = 0;
static void expect(bool ok, const char *what) { printf("%s: %s\n", ok ? "PASS" : "FAIL", what); failed += !ok; }
static float luma(float4 c) { return sfx_luma(c.rgb); }
static float sat(float4 c) { return std::max({c.r, c.g, c.b}) - std::min({c.r, c.g, c.b}); }
template <class F> static float mean(const std::vector<float4> &p, F f) { double s = 0; for (auto &c : p) s += f(c); return float(s / p.size()); }
static float worst(const std::vector<float4> &a, const std::vector<float4> &b) {
    float m = 0; for (size_t i = 0; i < a.size(); i++) m = std::max({m, std::fabs(a[i].r - b[i].r), std::fabs(a[i].g - b[i].g), std::fabs(a[i].b - b[i].b)}); return m;
}
static bool sane(const std::vector<float4> &p) { for (auto &c : p) for (float v : {c.r, c.g, c.b}) if (!(v >= 0 && v <= 1)) return false; return true; }
static float edge(const std::vector<float4> &p) { return luma(p[10 * W + 30]) - luma(p[10 * W + 29]); }
static void ppm(const char *dir, const char *name, const std::vector<float4> &p) {
    char path[1024]; snprintf(path, sizeof path, "%s/%s.ppm", dir, name);
    if (FILE *f = fopen(path, "wb")) { fprintf(f, "P6 %d %d 255\n", W, H); for (auto &c : p) { unsigned char b[3] = {(unsigned char)(c.r * 255 + .5f), (unsigned char)(c.g * 255 + .5f), (unsigned char)(c.b * 255 + .5f)}; fwrite(b, 1, 3, f); } fclose(f); }
}

int main(int argc, char **argv) {
    pic.w = W; pic.h = H;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        float3 c(0.25f + 0.3f * x / W, 0.35f, 0.55f - 0.3f * y / H);
        if (x >= 30 && x < 60 && y >= 5 && y < 20) c = float3(0.6f, 0.62f, 0.58f);     // a block with straight edges
        if (x > 60 && y > 25 && x - 60 > y - 25) c = float3(0.95f, 0.9f, 0.85f);        // a bright one with a stair edge
        pic.px.push_back(float4(c, 1));
    }
    lut.n = 2;   // red and blue swapped: input (r, g, b) at (x, y, z)
    for (int z = 0; z < 2; z++) for (int y = 0; y < 2; y++) for (int x = 0; x < 2; x++) lut.px.push_back(float3(z, y, x));
    SfxUniforms u = base();
    auto plain = draw(u);
    expect(worst(plain, pic.px) < 1e-4f, "with every value at rest the picture is unchanged");
    auto show = [&](const char *name, const std::vector<float4> &p) { if (argc > 1) ppm(argv[1], name, p); if (!sane(p)) { printf("FAIL: %s leaves 0...1\n", name); failed++; } };
    show("plain", plain);
    { auto v = u; v.sharpen = 1; auto p = draw(v); show("sharpen", p); expect(edge(p) > edge(plain) + 0.01f, "sharpen: an edge gets steeper"); }
    { auto v = u; v.fxaa = 1; auto p = draw(v); show("fxaa", p); expect(worst(p, plain) > 0.05f && std::fabs(mean(p, luma) - mean(plain, luma)) < 0.01f, "edge smoothing: edges blend, the picture stays as bright"); }
    { auto v = u; v.vibrance = -1; auto p = draw(v); show("gray", p); expect(mean(p, sat) < 0.001f, "color -100: gray"); }
    { auto v = u; v.vibrance = 0.5f; auto p = draw(v); show("vibrance", p); expect(mean(p, sat) > mean(plain, sat) * 1.1f, "color 50: more color"); }
    { auto v = u; v.brightness = 0.2f; expect(mean(draw(v), luma) > mean(plain, luma) + 0.1f, "brightness"); }
    { auto v = u; v.contrast = 0.4f; auto p = draw(v); show("contrast", p); expect(luma(p[0]) < luma(plain[0]) && luma(p[40 * W + 90]) > luma(plain[40 * W + 90]), "contrast: dark gets darker, bright gets brighter"); }
    { auto v = u; v.gamma = 1.8f; expect(mean(draw(v), luma) > mean(plain, luma) + 0.05f, "gamma above 1 lifts the shadows"); }
    { auto v = u; v.bloom = 1; auto p = draw(v); show("bloom", p); expect(luma(p[45 * W + 77]) > luma(plain[45 * W + 77]) + 0.01f && worst({p[0]}, {plain[0]}) < 1e-4f, "bloom: only next to bright areas"); }
    { auto v = u; v.vignette = 1; auto p = draw(v); show("vignette", p); expect(luma(p[0]) < luma(plain[0]) * 0.6f && worst({p[27 * W + 48]}, {plain[27 * W + 48]}) < 1e-4f, "vignette: dark corners, clean middle"); }
    { auto v = u; v.crt = 1; auto p = draw(v); show("crt", p); expect(luma(p[0]) == 0 && luma(p[27 * W + 48]) != luma(p[28 * W + 48]), "old TV: curved corners and scan lines"); }
    { auto v = u; v.hasLUT = 1; v.lutStrength = 1; auto p = draw(v); show("lut", p); auto a = p[300], b = plain[300]; expect(std::fabs(a.r - b.b) < 0.01f && std::fabs(a.b - b.r) < 0.01f && std::fabs(a.g - b.g) < 0.01f, "color table: red is the first index"); }
    { auto v = u; v.dstSRGB = 1; auto p = draw(v); float m = 0; for (size_t i = 0; i < p.size(); i++) { float c = p[i].r, s = c <= 0.0031308f ? c * 12.92f : 1.055f * std::pow(c, 1 / 2.4f) - 0.055f; m = std::max(m, std::fabs(s - plain[i].r)); } expect(m < 1e-3f, "an sRGB drawable shows the same colors after its own encoding"); }
    { auto v = u; v.sharpen = v.vibrance = v.vignette = v.bloom = v.crt = v.fxaa = 1; v.contrast = v.brightness = 0.5f; v.gamma = 0.5f; auto p = draw(v); show("all", p); expect(sane(p), "everything at once stays in range"); }
    SfxOut a = madeira_sfx_vs(0, u), b = madeira_sfx_vs(1, u), c = madeira_sfx_vs(2, u);
    expect(a.pos.x == -1 && a.pos.y == 1 && a.uv.x == 0 && a.uv.y == 0 && b.pos.x == 3 && b.uv.x == 2 && c.pos.y == -3 && c.uv.y == 2, "one triangle covers the screen, the right way up");
    return failed != 0;
}
