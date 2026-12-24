// SPDX-License-Identifier: GPL-3.0-or-later
// Part of tests/host/check-screen-effects.py.
// The few Metal Shading Language types and functions the screen effects shader uses, for a CPU build of it.
#pragma once
#include <algorithm>
#include <cmath>
#include <vector>
typedef unsigned uint;
struct bool3 { bool x, y, z; };
struct float2 {
    float x, y;
    float2() : x(0), y(0) {} float2(float a) : x(a), y(a) {} float2(float a, float b) : x(a), y(b) {}
};
struct float3 {
    union { struct { float x, y, z; }; struct { float r, g, b; }; };
    float3() : x(0), y(0), z(0) {} float3(float a) : x(a), y(a), z(a) {} float3(float a, float b, float c) : x(a), y(b), z(c) {}
};
struct float4 {
    union { struct { float x, y, z, w; }; struct { float r, g, b, a; }; struct { float3 rgb; float pad; }; };
    float4() : x(0), y(0), z(0), w(0) {} float4(float a, float b, float c, float d) : x(a), y(b), z(c), w(d) {}
    float4(float3 v, float d) : x(v.x), y(v.y), z(v.z), w(d) {} float4(float2 v, float c, float d) : x(v.x), y(v.y), z(c), w(d) {}
    float4(const float4 &o) : x(o.x), y(o.y), z(o.z), w(o.w) {} float4 &operator=(const float4 &o) { x = o.x; y = o.y; z = o.z; w = o.w; return *this; }
};
#define OP(o) \
    inline float2 operator o(float2 a, float2 b) { return {a.x o b.x, a.y o b.y}; } \
    inline float3 operator o(float3 a, float3 b) { return {a.x o b.x, a.y o b.y, a.z o b.z}; } \
    inline float2 &operator o##=(float2 &a, float2 b) { return a = a o b; } \
    inline float3 &operator o##=(float3 &a, float3 b) { return a = a o b; }
OP(+) OP(-) OP(*) OP(/)
inline float3 operator-(float3 a) { return {-a.x, -a.y, -a.z}; }
inline bool3 operator<=(float3 a, float3 b) { return {a.x <= b.x, a.y <= b.y, a.z <= b.z}; }
#define F1(f) inline float f(float a) { return std::f(a); } inline float3 f(float3 a) { return {std::f(a.x), std::f(a.y), std::f(a.z)}; }
F1(floor)
inline float msl_abs(float a) { return std::fabs(a); }
inline float min(float a, float b) { return a < b ? a : b; }
inline float max(float a, float b) { return a > b ? a : b; }
inline float3 min(float3 a, float3 b) { return {min(a.x, b.x), min(a.y, b.y), min(a.z, b.z)}; }
inline float3 max(float3 a, float3 b) { return {max(a.x, b.x), max(a.y, b.y), max(a.z, b.z)}; }
inline float2 clamp(float2 v, float2 a, float2 b) { return {min(max(v.x, a.x), b.x), min(max(v.y, a.y), b.y)}; }
inline float clamp(float v, float a, float b) { return min(max(v, a), b); }
inline float3 clamp(float3 v, float3 a, float3 b) { return min(max(v, a), b); }
inline float3 mix(float3 a, float3 b, float3 t) { return a + (b - a) * t; }
inline float3 pow(float3 a, float3 b) { return {std::pow(a.x, b.x), std::pow(a.y, b.y), std::pow(a.z, b.z)}; }
inline float3 select(float3 a, float3 b, bool3 c) { return {c.x ? b.x : a.x, c.y ? b.y : a.y, c.z ? b.z : a.z}; }
inline float dot(float3 a, float3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
inline float length(float2 a) { return std::sqrt(a.x * a.x + a.y * a.y); }
inline float msl_fmod(float a, float b) { return std::fmod(a, b); }
inline float smoothstep(float a, float b, float x) { float t = clamp((x - a) / (b - a), 0, 1); return t * t * (3 - 2 * t); }
struct sampler { int unused; };
template <class T> struct texture2d {
    int w = 0, h = 0; std::vector<float4> px;
    float4 at(int x, int y) const { return px[size_t(std::clamp(y, 0, h - 1)) * w + std::clamp(x, 0, w - 1)]; }
    float4 sample(sampler, float2 uv) const {
        float fx = clamp(uv.x, 0, 1) * w - 0.5f, fy = clamp(uv.y, 0, 1) * h - 0.5f;
        int x = int(std::floor(fx)), y = int(std::floor(fy)); float tx = fx - x, ty = fy - y;
        float3 top = mix(at(x, y).rgb, at(x + 1, y).rgb, tx), low = mix(at(x, y + 1).rgb, at(x + 1, y + 1).rgb, tx);
        return float4(mix(top, low, ty), at(int(std::floor(fx + 0.5f)), int(std::floor(fy + 0.5f))).a);
    }
};
template <class T> struct texture3d {
    int n = 0; std::vector<float3> px;
    float3 at(int x, int y, int z) const { auto c = [&](int v) { return size_t(std::clamp(v, 0, n - 1)); }; return px[(c(z) * n + c(y)) * n + c(x)]; }
    float4 sample(sampler, float3 p) const {
        float f[3] = {p.x * n - 0.5f, p.y * n - 0.5f, p.z * n - 0.5f}; int i[3]; float t[3];
        for (int k = 0; k < 3; k++) { i[k] = int(std::floor(f[k])); t[k] = f[k] - i[k]; }
        float3 z[2];
        for (int dz = 0; dz < 2; dz++)
            z[dz] = mix(mix(at(i[0], i[1], i[2] + dz), at(i[0] + 1, i[1], i[2] + dz), t[0]),
                        mix(at(i[0], i[1] + 1, i[2] + dz), at(i[0] + 1, i[1] + 1, i[2] + dz), t[0]), t[1]);
        return float4(mix(z[0], z[1], t[2]), 1);
    }
};
