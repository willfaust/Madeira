#!/usr/bin/env python3
"""A resource barrier keeps an open compute encoder open (madeira_d3d12.c,
madeira.cfg compute-open).

With the default fence chain every barrier ended the compute encoder, so 200
dispatches with a barrier after each became 200 Metal encoders. The encoder
has already waited for all earlier work and runs its dispatches one after
another, so the barrier needs no new one. Three checks:

 1. list_ResourceBarrier and the replay's MC_BARRIER case are cut out of the
    source and compiled; every barrier kind, fence mode and open encoder is
    tried. Only a compute encoder of modes 1 and 5 stays open, and an aliasing
    barrier (alone, or folded with others in either order), ind-count's pending
    records and compute-open = 0 still end it.
 2. The text the argument rests on: compute encoders are created serial, each
    waits for the fence right after it is created, and passes, copies and
    the list's end close the encoder and pass the fence on.
 3. On a Mac with Metal: 100 rounds of dispatches in one serial encoder see each
    other's buffer writes, texture writes through another view and indirect
    arguments, all reached through an argument buffer in a placement heap as the
    runtime does it. A concurrent encoder runs beside it to show that the
    kernels notice a missing order.

usage: check-barrier-encoder.py [madeira_d3d12.c]
"""
from pathlib import Path
import os
import platform
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
path = Path(sys.argv[1]) if len(sys.argv) > 1 else root / 'madeira-d3d12/src/pe/madeira_d3d12.c'
src = path.read_text()
cc = os.environ.get('CC', 'cc')
ok = True


def check(what, cond):
    global ok
    print(('ok   ' if cond else 'FAIL ') + what)
    ok &= bool(cond)


def cut(start, end):
    i = src.index(start)
    return src[i:src.index(end, i) + len(end)]


record = cut('static void STDMETHODCALLTYPE list_ResourceBarrier(ID3D12GraphicsCommandList *This, UINT n', '\n}\n')
replay = cut('        case MC_BARRIER:   /* ml1091;', '        case MC_QUERY_BEGIN:')
replay = replay[:replay.rindex('        case MC_QUERY_BEGIN:')]
keeps = cut('static int g_compute_open = -1;', '\n}\n')
barrier = re.search(r'struct \{[^}]*\} barrier;', src).group(0)
classes = re.search(r'enum \{ BC_RAR,[^}]*\};', src).group(0)

harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned UINT; typedef unsigned char UINT8; typedef int LONG; typedef unsigned long long obj_handle_t;
#define STDMETHODCALLTYPE
typedef struct ID3D12GraphicsCommandList ID3D12GraphicsCommandList; typedef struct ID3D12Resource ID3D12Resource;
enum { D3D12_RESOURCE_BARRIER_TYPE_TRANSITION, D3D12_RESOURCE_BARRIER_TYPE_ALIASING, D3D12_RESOURCE_BARRIER_TYPE_UAV };
enum { D3D12_RESOURCE_BARRIER_FLAG_NONE, D3D12_RESOURCE_BARRIER_FLAG_BEGIN_ONLY, D3D12_RESOURCE_BARRIER_FLAG_END_ONLY };
enum { D3D12_RESOURCE_STATE_RENDER_TARGET = 4, D3D12_RESOURCE_STATE_UNORDERED_ACCESS = 8, D3D12_RESOURCE_STATE_DEPTH_WRITE = 16,
       D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE = 64, D3D12_RESOURCE_STATE_STREAM_OUT = 256, D3D12_RESOURCE_STATE_INDIRECT_ARGUMENT = 512,
       D3D12_RESOURCE_STATE_COPY_DEST = 1024, D3D12_RESOURCE_STATE_RESOLVE_DEST = 4096 };
typedef struct { int Type, Flags; union { struct { ID3D12Resource *pResource; UINT Subresource; int StateBefore, StateAfter; } Transition;
    struct { ID3D12Resource *pResourceBefore, *pResourceAfter; } Aliasing; struct { ID3D12Resource *pResource; } UAV; }; } D3D12_RESOURCE_BARRIER;
struct mad_resource { int x; };
''' + classes + r'''
enum { MC_BARRIER = 1, MC_OTHER };
struct mad_cmd { int kind; union { ''' + barrier + r''' } u; };
struct mad_list { struct mad_cmd cmds[64]; UINT ncmds; };
struct mad_exec { int mode; obj_handle_t cenc, benc, renc; int fence_needed, wr_all, f6_sync_needed, f6_enc_synced; unsigned nwr; struct mad_resource *wr[4]; unsigned nic; };
static LONG g_barriers, g_barrier_seen, g_f6_rar_passed, g_f6_kept_open, g_barrier_renc_closed, g_f6_rclose;
static int g_barrier_render = -1, g_f6_compute_open = -1, cfg_compute_open = 1, ended;
#define InterlockedIncrement(p) (++*(p))
#define d3d12_log(...) ((void)0)
static long long mad_cfg_int_pe(const char *k, long long d) { return strcmp(k, "compute-open") ? d : cfg_compute_open; }
static struct mad_cmd *mad_list_push(struct mad_list *l, int kind) { struct mad_cmd *c = &l->cmds[l->ncmds++]; memset(c, 0, sizeof *c); c->kind = kind; return c; }
static int f6_rar_only(const struct mad_cmd *c) { return 0; }
static void f7_census_barrier(struct mad_exec *e, const struct mad_cmd *c) { }
static void exec_bip_mark(struct mad_exec *e, const struct mad_cmd *c) { (void)e; (void)c; }   /* acts on an open pass only */
static void exec_end(struct mad_exec *e) { ended++; e->cenc = e->benc = e->renc = 0; }
''' + keeps + record + r'''
static void replay(struct mad_exec *pe, struct mad_cmd *c)
{
    struct mad_exec e = *pe;
    switch (c->kind) {
''' + replay + r'''
    }
    *pe = e;
}
static struct mad_resource R[16];
static D3D12_RESOURCE_BARRIER uav(int i) { D3D12_RESOURCE_BARRIER b; memset(&b, 0, sizeof b); b.Type = D3D12_RESOURCE_BARRIER_TYPE_UAV; b.UAV.pResource = i < 0 ? NULL : (void *)&R[i]; return b; }
static D3D12_RESOURCE_BARRIER tr(int i, int a, int z, int f) { D3D12_RESOURCE_BARRIER b; memset(&b, 0, sizeof b); b.Flags = f; b.Transition.pResource = (void *)&R[i]; b.Transition.StateBefore = a; b.Transition.StateAfter = z; return b; }
static D3D12_RESOURCE_BARRIER alias(int i) { D3D12_RESOURCE_BARRIER b; memset(&b, 0, sizeof b); b.Type = D3D12_RESOURCE_BARRIER_TYPE_ALIASING; b.Aliasing.pResourceAfter = i < 0 ? NULL : (void *)&R[i]; return b; }
/* what: 0 UAV, 1 null UAV, 2 to shader read, 3 to indirect argument, 4/5 split, 6 twelve at once; 7.. aliasing */
static int fill(int what, D3D12_RESOURCE_BARRIER *b)
{
    int i;
    switch (what) {
    case 0: b[0] = uav(1); return 1;
    case 1: b[0] = uav(-1); return 1;
    case 2: b[0] = tr(1, 8, 64, 0); return 1;
    case 3: b[0] = tr(1, 8, 512, 0); return 1;
    case 4: b[0] = tr(1, 8, 64, 1); return 1;
    case 5: b[0] = tr(1, 8, 64, 2); return 1;
    case 6: for (i = 0; i < 12; i++) b[i] = i & 1 ? uav(i) : tr(i, 8, 64, 0); return 12;
    case 7: b[0] = alias(-1); return 1;
    case 8: b[0] = alias(2); return 1;
    case 9: b[0] = alias(2); b[1] = uav(-1); return 2;
    case 10: b[0] = uav(1); b[1] = tr(3, 8, 64, 0); b[2] = alias(2); return 3;
    default: for (i = 0; i < 12; i++) b[i] = i == 10 ? alias(4) : uav(i); return 12;
    }
}
int main(int argc, char **argv)
{
    static struct mad_list l;
    int what, then, mode, enc, nic, bad = 0, n = 0, kept = 0;
    cfg_compute_open = atoi(argv[1]);
    for (what = 0; what < 12; what++) for (then = -1; then < 12; then++) {   /* `then`: a second call, folded into the same record */
        D3D12_RESOURCE_BARRIER b[16];
        l.ncmds = 0;
        list_ResourceBarrier((void *)&l, fill(what, b), b);
        if (then >= 0) list_ResourceBarrier((void *)&l, fill(then, b), b);
        if (l.ncmds != 1) { printf("barriers were not folded\n"); return 1; }
        for (mode = 0; mode <= 5; mode++) for (enc = 0; enc < 4; enc++) for (nic = 0; nic < 2; nic++) {
            const int al = what >= 7 || then >= 7;
            const int want = enc == 0 ? 0 : enc == 3 ? 0   /* a render pass is not a barrier's business */
                           : enc == 2 || al || nic || mode == 0 || mode == 2 || mode == 3 || mode == 4 || !cfg_compute_open;
            struct mad_exec e;
            memset(&e, 0, sizeof e); e.mode = mode; e.nic = nic;
            if (enc == 1) e.cenc = 5; if (enc == 2) e.benc = 6; if (enc == 3) e.renc = 7;
            ended = 0; replay(&e, &l.cmds[0]); n++;
            if (ended != want) { if (bad++ < 5) printf("barrier %d then %d, fence mode %d, encoder %d, ind-count %d: ended %d, want %d\n", what, then, mode, enc, nic, ended, want); }
            else if (enc == 1 && !ended) kept++;
        }
    }
    printf("compute-open %d: %d cases, %d kept a compute encoder open, %d wrong\n", cfg_compute_open, n, kept, bad);
    return bad != 0 || (cfg_compute_open ? !kept : kept);
}
'''

metal = r'''
#import <Metal/Metal.h>
static const char *src = R"(
#include <metal_stdlib>
using namespace metal;
struct A { device uint *b; device uint *args; texture2d<uint, access::read_write> w; texture2d<uint> r; texture2d<uint, access::read_write> w2; };
static uint slow(uint v, int n) { for (int k = 0; k < n; k++) v = v * 1664525u + 1013904223u; return v; }
kernel void rmw(constant A &a [[buffer(0)]], uint i [[thread_position_in_grid]]) { a.b[i] = slow(a.b[i] + 1, 200); }
kernel void mkargs(constant A &a [[buffer(0)]], constant uint &n [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    if (i == 0) { uint v = slow(n, 20000); a.args[0] = 1 + (n * 7) % 64 + (v == 0x12345u); a.args[1] = 1; a.args[2] = 1; } }
kernel void count(device atomic_uint *c [[buffer(2)]], uint i [[thread_position_in_threadgroup]]) { if (i == 0) atomic_fetch_add_explicit(c, 1, memory_order_relaxed); }
kernel void twr(constant A &a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { a.w.write(uint4(slow(a.w2.read(p).x + 1, 50)), p); }
kernel void trd(constant A &a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { a.w2.write(uint4(a.r.read(255 - p).x ^ p.x), p); }
)";
static uint32_t slow(uint32_t v, int n) { for (int k = 0; k < n; k++) v = v * 1664525u + 1013904223u; return v; }
enum { M = 65536, N = 100 };
static uint32_t s[M], w[M];
int main(int c, char **v) { @autoreleasepool {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    if (!d) { printf("no Metal device\n"); return 77; }
    NSError *err = nil; id<MTLLibrary> l = [d newLibraryWithSource:@(src) options:nil error:&err];
    if (!l) { printf("no kernels: %s\n", err.localizedDescription.UTF8String); return 77; }
    id<MTLComputePipelineState> p[5]; NSString *names[] = { @"rmw", @"mkargs", @"count", @"twr", @"trd" };
    for (int i = 0; i < 5; i++) if (!(p[i] = [d newComputePipelineStateWithFunction:[l newFunctionWithName:names[i]] error:nil])) return 77;
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new]; hd.type = MTLHeapTypePlacement; hd.size = 16 << 20; hd.storageMode = MTLStorageModePrivate; hd.hazardTrackingMode = MTLHazardTrackingModeTracked;
    id<MTLHeap> h = [d newHeapWithDescriptor:hd];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:256 height:256 mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView; td.storageMode = MTLStorageModePrivate;
    id<MTLBuffer> b = [h newBufferWithLength:M * 4 options:MTLResourceStorageModePrivate offset:0], ar = [h newBufferWithLength:4096 options:MTLResourceStorageModePrivate offset:1 << 20];
    id<MTLTexture> t = [h newTextureWithDescriptor:td offset:4 << 20], t2 = [h newTextureWithDescriptor:td offset:8 << 20], tv = [t newTextureViewWithPixelFormat:MTLPixelFormatR32Uint];
    if (!b || !ar || !t || !t2 || !tv) { printf("no placement heap\n"); return 77; }
    id<MTLBuffer> ab = [d newBufferWithLength:256 options:0], out = [d newBufferWithLength:M * 4 options:0], out2 = [d newBufferWithLength:M * 4 options:0], zero = [d newBufferWithLength:M * 4 options:0];
    struct { uint64_t b, a; MTLResourceID w, r, w2; } *A = ab.contents;
    A->b = b.gpuAddress; A->a = ar.gpuAddress; A->w = t.gpuResourceID; A->r = tv.gpuResourceID; A->w2 = t2.gpuResourceID;
    uint32_t x = 0; for (int n = 0; n < N; n++) x = slow(x + 1, 200);
    for (int n = 0; n < N; n++) { for (int i = 0; i < M; i++) w[i] = slow(s[i] + 1, 50); for (int i = 0; i < M; i++) s[i] = w[M - 1 - i] ^ (i & 255); }
    id<MTLCommandQueue> q = [d newCommandQueue]; int serial_bad = 0;
    for (int serial = 1; serial >= 0; serial--) {
        id<MTLBuffer> cnt = [d newBufferWithLength:N * 4 options:0]; id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be fillBuffer:b range:NSMakeRange(0, M * 4) value:0]; [be fillBuffer:ar range:NSMakeRange(0, 4096) value:0];
        for (id<MTLTexture> y in @[t, t2]) [be copyFromBuffer:zero sourceOffset:0 sourceBytesPerRow:1024 sourceBytesPerImage:M * 4 sourceSize:MTLSizeMake(256, 256, 1) toTexture:y destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [be endEncoding];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoderWithDispatchType:serial ? MTLDispatchTypeSerial : MTLDispatchTypeConcurrent];
        id<MTLResource> all[] = { b, ar, t, t2 }; [e useResources:all count:4 usage:MTLResourceUsageRead | MTLResourceUsageWrite]; [e setBuffer:ab offset:0 atIndex:0];
        for (uint32_t n = 0; n < N; n++) {
            [e setComputePipelineState:p[0]]; [e dispatchThreads:MTLSizeMake(M, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [e setComputePipelineState:p[1]]; [e setBytes:&n length:4 atIndex:1]; [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
            [e setComputePipelineState:p[2]]; [e setBuffer:cnt offset:n * 4 atIndex:2]; [e dispatchThreadgroupsWithIndirectBuffer:ar indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
            for (int k = 3; k < 5; k++) { [e setComputePipelineState:p[k]]; [e dispatchThreads:MTLSizeMake(256, 256, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; }
        }
        [e endEncoding]; be = [cb blitCommandEncoder]; [be copyFromBuffer:b sourceOffset:0 toBuffer:out destinationOffset:0 size:M * 4];
        [be copyFromTexture:t2 sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(256, 256, 1) toBuffer:out2 destinationOffset:0 destinationBytesPerRow:1024 destinationBytesPerImage:M * 4];
        [be endEncoding]; [cb commit]; [cb waitUntilCompleted];
        if (cb.error) { printf("the GPU refused: %s\n", cb.error.localizedDescription.UTF8String); return 77; }
        uint32_t *O = out.contents, *C = cnt.contents, *T = out2.contents; int bb = 0, ba = 0, bt = 0;
        for (int i = 0; i < M; i++) { bb += O[i] != x; bt += T[i] != s[i]; }
        for (uint32_t n = 0; n < N; n++) ba += C[n] != 1 + (n * 7) % 64;
        printf("%s encoder: %d of %d buffer words, %d of %d texels, %d of %d indirect counts wrong\n", serial ? "serial" : "concurrent (control)", bb, M, bt, M, ba, N);
        if (serial) serial_bad = bb + ba + bt; else if (!(bb + ba + bt)) printf("note: this GPU ordered the control too\n");
    }
    return serial_bad != 0; } }
'''

with tempfile.TemporaryDirectory(prefix='madeira-barrier-encoder-') as directory:
    d = Path(directory)
    (d / 'b.c').write_text(harness)
    build = subprocess.run([cc, '-std=gnu11', '-O1', '-w', '-o', str(d / 'b'), str(d / 'b.c')], capture_output=True, text=True)
    assert build.returncode == 0, build.stderr
    for on in ('1', '0'):
        run = subprocess.run([str(d / 'b'), on], capture_output=True, text=True)
        print(run.stdout, end='')
        check('a barrier ends exactly the encoders it must' + ('' if on == '1' else ' (compute-open = 0: all of them, as before)'), run.returncode == 0)

    calls = re.findall(r'= MTLCommandBuffer_computeCommandEncoder\(e->cb, (\w+)\)', src)
    check(f'every compute encoder of a replay is created serial ({len(calls)})', len(calls) >= 4 and set(calls) == {'false'})
    # cs-concurrent = 1 makes the encoder in exec_dispatch concurrent; such an encoder must not stay open
    conc = re.findall(r'= MTLCommandBuffer_computeCommandEncoder\(e->cb, (cs_concurrent > 0[^)]*)\)', src)
    check('the only concurrent one is cs-concurrent\'s, and its barriers still end it',
          len(conc) == 1 and 'g_cs_concurrent <= 0' in keeps and src.count('MTLCommandBuffer_computeCommandEncoder(e->cb,') == len(calls) + 1)
    spots = [m.start() for m in re.finditer(r'e->cenc = MTLCommandBuffer_computeCommandEncoder\(e->cb, false\)', src)]
    check('each waits for the fence before anything is encoded into it',
          all(0 < src.find('exec_fence_compute(e, e->cenc, 0);', s) - s < 1100 and 'encodeCommands' not in src[s:src.find('exec_fence_compute(e, e->cenc, 0);', s)] for s in spots))
    unix = (root / 'dxmt/src/winemetal/unix/winemetal_unix.c')
    if unix.exists():
        check('winemetal: false = MTLDispatchTypeSerial', 'computeCommandEncoderWithDispatchType:params->arg ? MTLDispatchTypeConcurrent : MTLDispatchTypeSerial]' in unix.read_text())
    end = cut('static void exec_end(struct mad_exec *e) {', '\n}\n')
    check('ending it passes the fence on first', end.index('if (e->cenc) exec_fence_compute(e, e->cenc, 1);') < end.index('MTLCommandEncoder_endEncoding(e->cenc)'))
    blit = cut('static int exec_begin_blit(struct mad_exec *e) {', '\n}\n')
    check('a copy ends it', blit.index('exec_end(e);') < blit.index('MTLCommandBuffer_blitCommandEncoder'))
    rend = cut('static int exec_begin_render(struct mad_exec *e) {', '\n}\n')
    check('a render pass ends it', 'exec_end(e);' in rend and rend.index('exec_end(e);') < rend.index('renderCommandEncoder('))

    if platform.system() == 'Darwin':
        (d / 'm.m').write_text(metal)
        build = subprocess.run(['clang', '-std=gnu17', '-O1', '-w', '-fobjc-arc', '-o', str(d / 'm'), str(d / 'm.m'), '-framework', 'Metal', '-framework', 'Foundation'],
                               capture_output=True, text=True)
        assert build.returncode == 0, build.stderr
        run = subprocess.run([str(d / 'm')], capture_output=True, text=True, timeout=120)
        print(run.stdout, end='')
        if run.returncode == 77:
            print('skip the GPU half')
        else:
            check('dispatches of one serial encoder see everything the ones before them wrote', run.returncode == 0)
    else:
        print('skip the GPU half: no Metal here')

print('PASS' if ok else 'FAILED')
sys.exit(0 if ok else 1)
