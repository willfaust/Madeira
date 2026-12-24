/* SPDX-License-Identifier: GPL-3.0-or-later
 * Madeira Converter Exception, see LICENSE-EXCEPTION.md.
 * Host test. Include dxmt/src/d3d9shim and dxmt/include/native/{directx,windows}.
 * Use the real packet writer, object types and wire layouts. Stub the Win32
 * services and inspect a copy of each packet before emulating its reply.
 */
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>
#include <wctype.h>
typedef void *HCURSOR;
#include "d3d9shim_object.h"
#include "d3d9shim_batch.h"

#define OP(name) D3D9OP_Device9Ex_##name
#define ROUTE(name, block) d9b_route(OP(name), &(block), sizeof(block))
#define DEVICE 0x1234567887654321ull
#define GUEST_DATA 0x12000u

static struct d3d9shim_device dev;
static struct d3d9shim_impl vb, ib;
static struct d3d9shim_object decl;
static struct d3d9_Device9Ex_DrawIndexedPrimitive_params draw;
static struct d3d9_Device9Ex_SetRenderState_params state;
static struct d9b_packet last;
static float vectors[D9B_PER_SET][4];
static unsigned thread, sends;
static char flag, message[200];
static const wchar_t *path;
static enum { OK, TRANSPORT, BAD_SEAL, BAD_HR, BAD_OP, PARTIAL, REENTER } fault;

typedef unsigned CRITICAL_SECTION;
static void InitializeCriticalSection(CRITICAL_SECTION *n) { *n = 0; }
static void EnterCriticalSection(CRITICAL_SECTION *n) { ++*n; }
static void LeaveCriticalSection(CRITICAL_SECTION *n) { assert(*n); --*n; }
static DWORD GetCurrentThreadId(void) { return thread; }
static DWORD GetEnvironmentVariableA(const char *name, char *out, DWORD cap)
{
    assert(!strcmp(name, "MADEIRA_NFSW_BATCH") && cap > 1);
    out[0] = flag;
    out[1] = 0;
    return !!flag;
}
static DWORD GetModuleFileNameW(void *module, WCHAR *out, DWORD cap)
{
    assert(!module && wcslen(path) < cap);
    wcscpy(out, path);
    return (DWORD)wcslen(path);
}
static int _wcsicmp(const WCHAR *a, const WCHAR *b)
{
    while (*a && towlower(*a) == towlower(*b)) { ++a; ++b; }
    return towlower(*a) != towlower(*b);
}
static void d9b_trace(const char *line) { snprintf(message, sizeof(message), "%s", line); }

/* Provide one fake 32-bit guest address without relying on MAP_32BIT or
 * non-PIE linking. All other source addresses are ordinary host pointers. */
static void *copy_guest(void *dst, const void *src, size_t n)
{
    if ((uintptr_t)src == GUEST_DATA) {
        assert(n <= sizeof(vectors));
        src = vectors;
    }
    return memcpy(dst, src, n);
}
#define __wine_unixlib_handle 1
/* For normal packets use the actual receiver in native_batch_test.c. */
extern LONG deliver_packet(void *arg);
extern void check_receiver(void);
static LONG __wine_unix_call_dispatcher(unsigned handle, unsigned op, void *arg);
#define memcpy copy_guest
#include "d3d9shim_batch.inc"
#undef memcpy

static LONG __wine_unix_call_dispatcher(unsigned handle, unsigned op, void *arg)
{
    struct d9b_packet *p = arg;
    assert(handle == 1 && op == D3D9OP_init && p->magic == D9B_PACKET);
    assert(p->device == DEVICE && p->count && p->count <= D9B_COMMANDS);
    assert(!p->completed && !p->failed_op && !p->seal && !p->hr);
    assert(p->vectors <= D9B_VECTORS && d9b.busy && d9b.lock);
    ++sends;
    last = *p;
    if (fault == OK) return deliver_packet(p);
    if (fault == REENTER) assert(!ROUTE(SetRenderState, state));
    p->seal = fault == BAD_SEAL ? 0 : D9B_DONE;
    p->completed = p->count - (fault == PARTIAL);
    p->failed_op = fault == BAD_OP ? p->commands[0].op : 0;
    p->hr = fault == BAD_HR ? E_FAIL : 0;
    return fault == TRANSPORT ? (LONG)D3D9SHIM_STATUS_ARENA_EXHAUSTED : 0;
}

static void setup(void)
{
    assert(!d9b.lock);
    memset(&d9b, 0, sizeof(d9b));
    d9b_ready = 0;
    d9b_profile = 0;
    sends = 0;
    fault = OK;
    thread = 41;
    vb = (struct d3d9shim_impl){ .o.hdr = { .kind = D3D9SHIM_KIND_VERTEXBUFFER, .native = 4 },
                                 .batch_bytes = 48 };
    ib = (struct d3d9shim_impl){ .o.hdr = { .kind = D3D9SHIM_KIND_INDEXBUFFER, .native = 5 },
                                 .batch_bytes = 6, .batch_index_format = D3DFMT_INDEX16 };
    decl = (struct d3d9shim_object){ .kind = D3D9SHIM_KIND_VERTEXDECL, .native = 6 };
    dev = (struct d3d9shim_device){ .hdr.native = DEVICE, .can_hardware_vp = 1,
        .vs_const_f_count = 256, .in_scene = 1, .vertex_declaration = &decl,
        .stream_buffers[0] = &vb.o.hdr, .stream_strides[0] = 16, .index_buffer = &ib.o.hdr };
    draw = (struct d3d9_Device9Ex_DrawIndexedPrimitive_params){ .self = DEVICE,
        .primitive_type = D3DPT_TRIANGLELIST, .vertex_count = 3, .primitive_count = 1, .ret = E_FAIL };
    state = (struct d3d9_Device9Ex_SetRenderState_params){ .self = DEVICE, .state = D3DRS_ALPHAREF,
        .value = 7, .ret = E_FAIL };
}

static void start(void)
{
    setup();
    d9b_enable();
    d3d9shim_batch_device(&dev);
    assert(d9b.device == &dev && !d9b.stopped && !d9b.lock);
    d9b.known = D9B_BOUND;
}

static void gates(void)
{
    setup();
    d3d9shim_batch_device(&dev);
    assert(!d9b.device && !d9b_ready && !sends);
    path = L"C:\\Game\\NFSW.EXE";
    assert(!d9b_requested(4) && !d3d9shim_nfsw_profile());
    flag = '2';
    assert(!d9b_requested(4) && !d3d9shim_nfsw_profile());
    flag = '0';  /* Madeira: 0 is the stock path */
    assert(!d9b_requested(4) && !d3d9shim_nfsw_profile());
    flag = 'c';  /* Madeira: c is the synchronous control run */
    assert(!d9b_requested(4));
    assert(d3d9shim_nfsw_profile());
    assert(strstr(message, "control=1 enabled=0"));
    d9b_profile = 0;
    flag = '1';
    assert(!d9b_requested(8) && !d3d9shim_nfsw_profile());
    assert(d9b_requested(4) && d3d9shim_nfsw_profile());
    d9b_profile = 0;
    path = L"my-nfsw.exe";
    assert(!d9b_requested(4) && !d3d9shim_nfsw_profile());
    path = L"nfsw.exe";
    assert(d9b_requested(4));
    for (unsigned i = 0; i < 4; ++i) {
        setup();
        d9b_enable();
        assert(!ROUTE(SetRenderState, state));
        if (i == 0) dev.multithreaded = 1;
        if (i == 1) dev.can_software_vp = 1;
        if (i == 2) dev.can_hardware_vp = 0;
        if (i == 3) dev.vs_const_f_count = 8192;
        d3d9shim_batch_device(&dev);
        assert(d9b.stopped && !d9b.device && !sends);
    }
    start();
    dev.in_scene = 0;
    assert(!ROUTE(SetRenderState, state));
    dev.in_scene = 1;
    assert(!d9b_route(OP(SetRenderState), &state, sizeof(state) - 1));
    state.self++;
    assert(!ROUTE(SetRenderState, state) && state.ret == E_FAIL && !sends);
}

static void packing(void)
{
    start();
    assert(ROUTE(SetRenderState, state) == 1 && state.ret == D3D_OK);
    state.value = 42;
    for (unsigned i = 0; i < D9B_DRAWS; ++i)
        assert(!sends && ROUTE(DrawIndexedPrimitive, draw) == 1 && draw.ret == D3D_OK);
    assert(sends == 1 && last.count == D9B_DRAWS + 1 && !d9b.packet.count && !d9b.draws);
    assert(last.commands[0].op == OP(SetRenderState) && last.commands[0].args.SetRenderState.value == 7);
    for (unsigned i = 1; i < last.count; ++i)
        assert(last.commands[i].op == OP(DrawIndexedPrimitive) && !last.commands[i].reserved);
    for (unsigned i = 0; i < D9B_COMMANDS; ++i) assert(ROUTE(SetRenderState, state) == 1);
    assert(sends == 1 && ROUTE(DrawIndexedPrimitive, draw) == 1);
    assert(sends == 2 && last.count == D9B_COMMANDS && d9b.packet.count == 1);
    assert(!d9b_route(OP(EndScene), NULL, 0) && sends == 3 && last.count == 1);
    for (unsigned i = 0; i < 120; ++i) assert(!d9b_route(OP(Present), NULL, 0));
    assert(strstr(message, "grouped=9 drawPackets=2 packets=3") && !d9b.frames && !d9b.sent);
}

static void bounds(void)
{
    start();
#define REJECT(field, bad, good) do { (field) = (bad); \
    assert(!ROUTE(DrawIndexedPrimitive, draw) && !sends && !d9b.packet.count); (field) = (good); } while (0)
    REJECT(draw.base_vertex_idx, UINT32_MAX, 0);
    REJECT(draw.min_vertex_idx, UINT32_MAX, 0);
    REJECT(draw.primitive_type, D3DPT_POINTLIST, D3DPT_TRIANGLELIST);
    REJECT(draw.primitive_count, UINT32_MAX, 1);
    REJECT(draw.vertex_count, 0, 3);
    REJECT(draw.start_idx, 1, 0);
    REJECT(dev.vertex_declaration, NULL, &decl);
    REJECT(decl.native, 0, 6);
    REJECT(decl.kind, D3D9SHIM_KIND_TEXTURE, D3D9SHIM_KIND_VERTEXDECL);
    REJECT(vb.o.hdr.native, 0, 4);
    REJECT(ib.o.hdr.native, 0, 5);
    REJECT(dev.stream_strides[0], 0, 16);
    REJECT(dev.stream_offsets[0], 1, 0);
    REJECT(dev.stream_buffers[1], &vb.o.hdr, NULL);
    REJECT(vb.batch_bytes, 768u * 1024u, 48);
    REJECT(ib.batch_index_format, D3DFMT_UNKNOWN, D3DFMT_INDEX16);
    REJECT(ib.batch_index_format, D3DFMT_INDEX32, D3DFMT_INDEX16);
#undef REJECT
    ib.batch_index_format = D3DFMT_INDEX32;
    ib.batch_bytes = 12;
    draw.base_vertex_idx = UINT32_MAX;
    draw.min_vertex_idx = 1;
    assert(ROUTE(DrawIndexedPrimitive, draw) == 1);
    draw.start_idx = 1;
    assert(!ROUTE(DrawIndexedPrimitive, draw) && sends == 1 && last.count == 1);
}

static void constants(void)
{
    struct d3d9_Device9Ex_SetVertexShaderConstantF_params v = {
        .self = DEVICE, .reg_idx = 224, .count = D9B_PER_SET, .data = GUEST_DATA };
    struct d3d9_Device9Ex_SetPixelShaderConstantF_params p = {
        .self = DEVICE, .reg_idx = 223, .count = 1, .data = GUEST_DATA };
    start();
    p.data = 0;
    assert(!ROUTE(SetPixelShaderConstantF, p));
    p.data = UINT32_MAX - 8;
    assert(!ROUTE(SetPixelShaderConstantF, p));
    p.data = GUEST_DATA;
    p.reg_idx = 224;
    assert(!ROUTE(SetPixelShaderConstantF, p));
    p.reg_idx = 223;
    v.reg_idx++;
    assert(!ROUTE(SetVertexShaderConstantF, v));
    v.reg_idx--;
    vectors[0][0] = 7;
    for (unsigned i = 0; i < D9B_VECTORS / D9B_PER_SET; ++i)
        assert(ROUTE(SetVertexShaderConstantF, v) == 1);
    vectors[0][0] = 99;
    assert(!sends && ROUTE(SetPixelShaderConstantF, p) == 1);
    assert(sends == 1 && last.vectors == D9B_VECTORS && last.constants[0][0] == 7);
    assert(!last.commands[0].args.SetVertexShaderConstantF.data);
    assert(d9b.packet.vectors == 1 && d9b.packet.constants[0][0] == 99);
    assert(!d9b.packet.commands[0].args.SetPixelShaderConstantF.data);
}

static void bindings(void)
{
    start();
    struct d3d9_Device9Ex_SetSamplerState_params sampler = {
        .self = DEVICE, .state = D3DSAMP_DMAPOFFSET };
    struct d3d9_Device9Ex_SetStreamSource_params stream = {
        .self = DEVICE, .stream_idx = D3D9_MAX_VERTEX_STREAMS, .buffer = vb.o.hdr.native, .stride = 16 };
    struct d3d9_Device9Ex_SetIndices_params indices = { .self = DEVICE, .buffer = ib.o.hdr.native };
    struct d3d9_Device9Ex_SetVertexDeclaration_params declaration = {
        .self = DEVICE, .declaration = decl.native };
    struct d3d9_Device9Ex_EndStateBlock_params end = {0};
    assert(ROUTE(SetSamplerState, sampler) == 1);
    sampler.state++;
    assert(!ROUTE(SetSamplerState, sampler));
    assert(!ROUTE(SetStreamSource, stream));
    stream.stream_idx = 0;
    assert(!d9b_route(OP(DrawPrimitiveUP), NULL, 0));
    assert(!ROUTE(DrawIndexedPrimitive, draw));
    stream.ret = E_FAIL;
    d9b_result(OP(SetStreamSource), &stream);
    assert(!ROUTE(DrawIndexedPrimitive, draw));
    stream.ret = D3D_OK;
    d9b_result(OP(SetStreamSource), &stream);
    assert(ROUTE(DrawIndexedPrimitive, draw) == 1);
    assert(!d9b_route(OP(DrawIndexedPrimitiveUP), NULL, 0));
    d9b_result(OP(SetStreamSource), &stream);
    assert(!ROUTE(DrawIndexedPrimitive, draw));
    d9b_result(OP(SetIndices), &indices);
    assert(ROUTE(DrawIndexedPrimitive, draw) == 1);
    assert(!d9b_route(OP(BeginStateBlock), NULL, 0));
    d9b_result(OP(EndStateBlock), &end);
    d9b_result(OP(SetStreamSource), &stream);
    d9b_result(OP(SetIndices), &indices);
    assert(!ROUTE(DrawIndexedPrimitive, draw));
    d9b_result(OP(SetVertexDeclaration), &declaration);
    assert(ROUTE(DrawIndexedPrimitive, draw) == 1);
    assert(!d9b_route(OP(SetFVF), NULL, 0));
    assert(!ROUTE(DrawIndexedPrimitive, draw));
    assert(ROUTE(SetVertexDeclaration, declaration) == 1);
    assert(ROUTE(DrawIndexedPrimitive, draw) == 1);
    unsigned before = sends;
    assert(!d9b_route(D3D9OP_StateBlock9_Apply, NULL, 0));
    assert(!d9b.known && !d9b.stopped && sends == before + 1);
    assert(!ROUTE(DrawIndexedPrimitive, draw));
    assert(ROUTE(SetStreamSource, stream) == 1);
    assert(ROUTE(SetIndices, indices) == 1);
    assert(ROUTE(SetVertexDeclaration, declaration) == 1);
    assert(ROUTE(DrawIndexedPrimitive, draw) == 1);
}

static void barriers(void)
{
    struct d3d9_VertexBuffer9_Lock_params lock = { .ret = E_FAIL };
    struct d3d9_VertexBuffer9_Unlock_params unlock = {0};
    struct d3d9_Device9Ex_EndStateBlock_params end = { .ret = E_FAIL };
    struct d3d9_Device9Ex_SetStreamSourceFreq_params freq = { .self = DEVICE, .frequency = 1 };
    const unsigned stop[] = { OP(Release), OP(Reset), OP(ResetEx), OP(SetStreamSourceFreq) };
    start();
    assert(ROUTE(SetRenderState, state) == 1);
    assert(!d9b_route(D3D9OP_VertexBuffer9_Lock, &lock, sizeof(lock)) && sends == 1);
    d9b_result(D3D9OP_VertexBuffer9_Lock, &lock);
    assert(!d9b.mapped);
    lock.ret = D3D_OK;
    d9b_result(D3D9OP_VertexBuffer9_Lock, &lock);
    assert(!ROUTE(SetRenderState, state) && d9b.mapped);
    d9b_result(D3D9OP_VertexBuffer9_Unlock, &unlock);
    assert(ROUTE(SetRenderState, state) == 1);
    assert(!d9b_route(OP(BeginStateBlock), NULL, 0) && sends == 2);
    d9b_result(OP(EndStateBlock), &end);
    assert(!ROUTE(SetRenderState, state) && d9b.recording);
    end.ret = D3D_OK;
    d9b_result(OP(EndStateBlock), &end);
    assert(ROUTE(SetRenderState, state) == 1);
    ++thread;
    assert(!ROUTE(SetRenderState, state) && sends == 3 && d9b.stopped);
    start();
    assert(ROUTE(SetRenderState, state) == 1);
    d3d9shim_batch_device(&dev);
    assert(sends == 1 && d9b.stopped);
    start();
    assert(ROUTE(SetRenderState, state) == 1);
    assert(!ROUTE(SetStreamSourceFreq, freq) && sends == 1 && !d9b.stopped);
    assert(ROUTE(SetRenderState, state) == 1);
    freq.frequency = 2;
    assert(!ROUTE(SetStreamSourceFreq, freq) && sends == 2 && d9b.stopped);
    for (unsigned i = 0; i < sizeof(stop)/sizeof(*stop); ++i) {
        start();
        assert(ROUTE(SetRenderState, state) == 1);
        assert(!d9b_route(stop[i], NULL, 0) && sends == 1 && d9b.stopped);
        assert(!ROUTE(SetRenderState, state) && !d9b.device);
    }
}

static void errors(void)
{
    for (unsigned i = TRANSPORT; i <= REENTER; ++i) {
        start();
        fault = i;
        for (unsigned j = 1; j < D9B_DRAWS; ++j) assert(ROUTE(DrawIndexedPrimitive, draw) == 1);
        assert(ROUTE(DrawIndexedPrimitive, draw) == -1);
        assert(d9b.stopped && sends == 1 && !d9b.packet.count && !d9b.busy);
        assert(!ROUTE(DrawIndexedPrimitive, draw) && sends == 1);
    }
    start();
    fault = PARTIAL;
    assert(ROUTE(SetRenderState, state) == 1);
    assert(!d9b_route(OP(Release), NULL, 0) && sends == 1 && d9b.stopped);
    start();
    fault = BAD_HR;
    for (unsigned i = 0; i < D9B_COMMANDS; ++i) assert(ROUTE(SetRenderState, state) == 1);
    /* A full old packet failed. The new draw has not yet been submitted. */
    assert(!ROUTE(DrawIndexedPrimitive, draw) && sends == 1 && d9b.stopped);
}

int main(void)
{
    check_receiver();
    gates();
    packing();
    bounds();
    constants();
    bindings();
    barriers();
    errors();
    assert(!d9b.lock);
    puts("PASS guest D3D9 batch");
    return 0;
}
