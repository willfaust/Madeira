// madeira-bcd: helper kernels for madeira_d3d12.dll, compiled to a metallib by
// build/madeira-d3d12/build-pe.sh and embedded in the DLL.
#include <metal_stdlib>
using namespace metal;

struct mad_tess_ind_params {
    uint count;          // argument records
    uint rec_words;      // record stride in 32-bit words (ExecuteIndirect ByteStride / 4)
    uint verts_per_tg;   // patches per object threadgroup x control points per patch
    uint pad;
};

// One D3D12 DRAW_ARGUMENTS / DRAW_INDEXED_ARGUMENTS record (vertex or index
// count first, instance count second) -> MTLDispatchThreadgroupsIndirectArguments
// for the converter's tessellation emulation: ceil(count / verts_per_tg) object
// threadgroups by the instance count. Output records are 16 bytes apart.
kernel void mad_tess_indirect_args(device const uint *args [[buffer(0)]],
                                   device uint *out [[buffer(1)]],
                                   constant mad_tess_ind_params &p [[buffer(2)]],
                                   uint i [[thread_position_in_grid]])
{
    if (i >= p.count)
        return;
    device const uint *a = args + i * p.rec_words;
    uint n = a[0], inst = a[1];
    device uint *o = out + i * 4;
    o[0] = p.verts_per_tg ? (n + p.verts_per_tg - 1) / p.verts_per_tg : 0;
    o[1] = inst;
    o[2] = 1;
    o[3] = 0;
}

// Diagnostics: copy the first n words of an argument record (indirect draw or
// dispatch arguments the GPU wrote) to a CPU-visible ring, read seconds later.
kernel void mad_probe_words(device const uint *src [[buffer(0)]],
                            device uint *dst [[buffer(1)]],
                            constant uint &n [[buffer(2)]],
                            uint i [[thread_position_in_grid]])
{
    if (i < n)
        dst[i] = src[i];
}

// madeira-bcd typed-view-align = 4: what texture buffers made at offsets that
// are not a multiple of 16 bytes read at their first texels. Metal documents a
// 16-byte minimum, but the converter's typed reads only come out right when a
// view's texture starts exactly at its first element. The runtime fills a
// buffer with bytes 0, 1, 2, ... and compares. Compiled again without it
// (-DMAD_NO_TEXBUF_PROBE) if it does not compile.
#ifndef MAD_NO_TEXBUF_PROBE
kernel void mad_texbuf_probe(texture_buffer<uint, access::read> t32 [[texture(0)]],
                             texture_buffer<uint, access::read> t32b [[texture(1)]],
                             texture_buffer<uint, access::read> t16 [[texture(2)]],
                             texture_buffer<uint, access::read> t8 [[texture(3)]],
                             device uint *out [[buffer(0)]],
                             uint i [[thread_position_in_grid]])
{
    if (i != 0)
        return;
    out[0] = t32.read(0u).x;
    out[1] = t32.read(1u).x;
    out[2] = t32b.read(0u).x;
    out[3] = t16.read(0u).x;
    out[4] = t8.read(0u).x;
}
#endif

// nan-clean: replaces a float texture's NaN/Inf texels and counts them. In a 3D
// texture (a fog volume) a bad texel takes the nearest good one in front of it,
// else, and in 2D, its bad components become 0. The exponent bits are tested, so
// fast math can't fold the test away. Textures 0 and 1 are the same texture; a
// thread that reads a neighbour another thread has just replaced takes that good
// value. p: size, then counter | texture index << 8. The
// centre column (front, middle, back) is stored as read, for the log.
#ifndef MAD_NO_NAN_CLEAN
static bool4 mad_nan_bad(float4 v) {
    return (as_type<uint4>(v) & uint4(0x7f800000u)) == uint4(0x7f800000u);
}
static void mad_nan_probe(uint3 g, constant uint4 &p, device uint *out, float4 v) {
    if (g.x != p.x / 2 || g.y != p.y / 2) return;
    uint4 b = as_type<uint4>(v);
    uint at = 64 + ((p.w & 0xffu) * 2 + (p.w >> 8)) * 12;
    for (uint i = 0; i < 3; i++)
        if (g.z == (i == 0 ? 0u : i == 1 ? p.z / 2 : p.z - 1))
            for (uint k = 0; k < 4; k++) out[at + i * 4 + k] = b[k];
}
kernel void mad_nan_clean_3d(texture3d<float, access::read> src [[texture(0)]],
                             texture3d<float, access::write> dst [[texture(1)]],
                             constant uint4 &p [[buffer(0)]],
                             device atomic_uint *count [[buffer(1)]],
                             device uint *probe [[buffer(2)]],
                             uint3 g [[thread_position_in_grid]]) {
    if (any(g >= p.xyz)) return;
    float4 v = src.read(g);
    if ((p.w >> 8) < 2) mad_nan_probe(g, p, probe, v);
    bool4 bad = mad_nan_bad(v);
    if (!any(bad)) return;
    v = select(v, float4(0.0f), bad);
    for (uint z = g.z; z > 0; z--) {
        float4 f = src.read(uint3(g.xy, z - 1));
        if (!any(mad_nan_bad(f))) { v = f; break; }
    }
    dst.write(v, g);
    atomic_fetch_add_explicit(&count[p.w & 0xffu], 1u, memory_order_relaxed);
}
kernel void mad_nan_clean_2d(texture2d_array<float, access::read> src [[texture(0)]],
                             texture2d_array<float, access::write> dst [[texture(1)]],
                             constant uint4 &p [[buffer(0)]],
                             device atomic_uint *count [[buffer(1)]],
                             device uint *probe [[buffer(2)]],
                             uint3 g [[thread_position_in_grid]]) {
    if (any(g >= p.xyz)) return;
    float4 v = src.read(g.xy, g.z);
    if ((p.w >> 8) < 2) mad_nan_probe(g, p, probe, v);
    bool4 bad = mad_nan_bad(v);
    if (!any(bad)) return;
    dst.write(select(v, float4(0.0f), bad), g.xy, g.z);
    atomic_fetch_add_explicit(&count[p.w & 0xffu], 1u, memory_order_relaxed);
}
#endif

// madeira-bcd clear-rects: ClearRenderTargetView / ClearDepthStencilView with
// rectangles, as DXMT's D3D11 ClearView does them: one triangle over the whole
// target per rectangle, cut by the scissor, one instance per array layer. The
// value is fragment buffer 0 (x is the depth); a stencil value comes from the
// depth-stencil state's reference. The build compiles the file again
// without them (-DMAD_NO_CLEAR_RECTS) if they do not compile, so the
// kernels above never depend on them.
#ifndef MAD_NO_CLEAR_RECTS
struct mad_clear_out {
    float4 position [[position]];
    uint layer [[render_target_array_index]];
};

vertex mad_clear_out mad_clear_vs(ushort id [[vertex_id]], ushort inst [[instance_id]])
{
    mad_clear_out o;
    float2 uv = float2((id << 1) & 2, id & 2);
    o.position = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
    o.layer = inst;
    return o;
}

fragment float4 mad_clear_fs_float(constant float4 &v [[buffer(0)]]) { return v; }
fragment uint4 mad_clear_fs_uint(constant float4 &v [[buffer(0)]]) { return (uint4)v; }
fragment int4 mad_clear_fs_sint(constant float4 &v [[buffer(0)]]) { return (int4)v; }

struct mad_clear_depth_out {
    float depth [[depth(any)]];
};

fragment mad_clear_depth_out mad_clear_fs_depth(constant float4 &v [[buffer(0)]])
{
    mad_clear_depth_out o;
    o.depth = v.x;
    return o;
}
#endif
