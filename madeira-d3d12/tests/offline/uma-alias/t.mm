/* Can the title's own memory BE the GPU's memory?  Zero-copy unified memory for
 * an Xbox title under XCL on Apple GPUs: the GPU addresses a window of title
 * memory through a placement-sparse buffer (one contiguous GPU address range,
 * resident only where pages are mapped), the pages come from a placement heap,
 * and the CPU sees the same physical pages at the title's own addresses through
 * a second mapping of the heap (mach_vm_remap, no copy).  Checked here:
 *   1. a Shared placement heap and a sparse buffer that maps onto it exist;
 *   2. a buffer over the whole heap gives the CPU the heap's pages;
 *   3. CPU writes there are what the GPU reads through the sparse buffer, and
 *      GPU writes through the sparse buffer are what the CPU reads;
 *   4. the same holds through a remap of those pages at a FIXED address inside
 *      an anonymous reservation (standing in for the title's window);
 *   5. the aliased pages are counted once in phys_footprint. */
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <sys/mman.h>
#include <stdio.h>
static const NSUInteger TILE = 65536;
static uint64_t footprint(void) {
    task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS) return 0;
    return vi.phys_footprint;
}
static NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void k(device uint *sp [[buffer(0)]], device uint *out [[buffer(1)]], uint id [[thread_position_in_grid]]) {\n"
    "  out[id] = sp[(5u*65536u)/4u + id];\n"
    "  out[16 + id] = sp[(9u*65536u)/4u + id];\n"
    "  if (id == 0) sp[(9u*65536u)/4u + 100u] = 0xC0FFEEu;\n"
    "}\n";
static int map_pages(id<MTLDevice> dev, id<MTL4CommandQueue> q, id<MTLSharedEvent> ev, uint64_t *v, id<MTLBuffer> sb, id<MTLHeap> h,
                     NSUInteger bpage, NSUInteger hpage, int map) API_AVAILABLE(macos(26.0)) {
    MTL4UpdateSparseBufferMappingOperation op; memset(&op, 0, sizeof op);
    op.mode = map ? MTLSparseTextureMappingModeMap : MTLSparseTextureMappingModeUnmap;
    op.bufferRange = NSMakeRange(bpage, 1); op.heapOffset = hpage;
    [q updateBufferMappings:sb heap:h operations:&op count:1];
    [q signalEvent:ev value:++*v];
    return [ev waitUntilSignaledValue:*v timeoutMS:2000] ? 0 : 1;
}
static int run_k(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLComputePipelineState> p, id<MTLBuffer> sb, id<MTLHeap> h, id<MTLBuffer> out) {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:p]; [e setBuffer:sb offset:0 atIndex:0]; [e setBuffer:out offset:0 atIndex:1];
    [e useHeap:h];
    [e dispatchThreads:MTLSizeMake(16,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
    [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
    return cb.status == MTLCommandBufferStatusCompleted ? 0 : 1;
}
int main(void) { @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> q = [dev newCommandQueue];
    fprintf(stderr, "device: %s\n", dev.name.UTF8String);
    if (@available(macOS 26.0, *)) {
        int bad = 0; NSError *err = nil;
        /* 1. a Shared placement heap, and a sparse buffer over it */
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement; hd.size = 64 * TILE; hd.storageMode = MTLStorageModeShared;
        hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
        id<MTLHeap> h = [dev newHeapWithDescriptor:hd];
        fprintf(stderr, "1. Shared placement heap (sparse-compatible): %s\n", h ? "made" : "REFUSED");
        if (!h) return 1;
        /* (a Shared placement-sparse buffer is refused by an assertion: "Invalid Storage Mode 0 for
         * Placement Sparse Buffer"; the GPU view is Private, its pages come from the Shared heap) */
        id<MTLBuffer> sb = [dev newBufferWithLength:256 * TILE options:MTLResourceStorageModePrivate placementSparsePageSize:MTLSparsePageSize64];
        const char *sbmode = "Private";
        fprintf(stderr, "   sparse buffer (%s storage): %s, gpu 0x%llx\n", sbmode, sb ? "made" : "REFUSED", sb ? (unsigned long long)sb.gpuAddress : 0ull);
        if (!sb) return 1;
        /* 2. the heap's pages for the CPU */
        id<MTLBuffer> hb = [h newBufferWithLength:64 * TILE options:MTLResourceStorageModeShared offset:0];
        uint8_t *cpu = (uint8_t *)hb.contents;
        fprintf(stderr, "2. buffer over the whole heap: %s, contents %p\n", hb ? "made" : "REFUSED", (void *)cpu);
        if (!cpu) return 1;
        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueue]; id<MTLSharedEvent> ev = [dev newSharedEvent]; uint64_t v = 0;
        bad |= map_pages(dev, q4, ev, &v, sb, h, 5, 2, 1);
        bad |= map_pages(dev, q4, ev, &v, sb, h, 9, 3, 1);
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err];
        id<MTLBuffer> out = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        /* 3. CPU writes through the heap buffer, GPU reads through the sparse buffer */
        uint32_t *w2 = (uint32_t *)(cpu + 2 * TILE), *w3 = (uint32_t *)(cpu + 3 * TILE);
        for (int i = 0; i < 16; i++) { w2[i] = 0x1000 + i; w3[i] = 0x2000 + i; }
        bad |= run_k(dev, q, p, sb, h, out);
        uint32_t *o = (uint32_t *)out.contents; int ok3 = 1;
        for (int i = 0; i < 16; i++) if (o[i] != 0x1000u + i || o[16 + i] != 0x2000u + i) ok3 = 0;
        fprintf(stderr, "3. GPU read the CPU's writes: %s (got 0x%x 0x%x); CPU sees the GPU's write: %s (0x%x)\n",
                ok3 ? "yes" : "NO", o[0], o[16], w3[100] == 0xC0FFEE ? "yes" : "NO", w3[100]);
        bad |= !ok3 || w3[100] != 0xC0FFEE;
        /* 4. the same pages at a FIXED address inside an anonymous reservation */
        size_t rsz = 16 * TILE;
        uint8_t *resv = (uint8_t *)mmap(NULL, rsz, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
        mach_vm_address_t at = (mach_vm_address_t)(uintptr_t)(resv + 4 * TILE);
        vm_prot_t cur = 0, max = 0;
        kern_return_t kr = mach_vm_remap(mach_task_self(), &at, 2 * TILE, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                                         mach_task_self(), (mach_vm_address_t)(uintptr_t)(cpu + 2 * TILE), FALSE, &cur, &max, VM_INHERIT_NONE);
        fprintf(stderr, "4. remap of heap pages 2-3 to %p (fixed, inside a reservation): kr=%d cur=%d max=%d\n", (void *)(uintptr_t)at, kr, cur, max);
        if (kr == KERN_SUCCESS) {
            uint32_t *a2 = (uint32_t *)(uintptr_t)at, *a3 = (uint32_t *)(uintptr_t)(at + TILE);
            int same = a2[0] == 0x1000 && a3[100] == 0xC0FFEE;
            for (int i = 0; i < 16; i++) { a2[i] = 0x3000 + i; a3[i] = 0x4000 + i; }
            a3[100] = 0;
            bad |= run_k(dev, q, p, sb, h, out);
            int ok4 = 1; for (int i = 0; i < 16; i++) if (o[i] != 0x3000u + i || o[16 + i] != 0x4000u + i) ok4 = 0;
            fprintf(stderr, "   alias shows the heap's data: %s; GPU read the alias's writes: %s; alias sees the GPU's write: %s\n",
                    same ? "yes" : "NO", ok4 ? "yes" : "NO", a3[100] == 0xC0FFEE ? "yes" : "NO");
            bad |= !same || !ok4 || a3[100] != 0xC0FFEE;
            /* the alias can be dropped and the reservation made PROT_NONE again, the heap page stays */
            void *back = mmap((void *)(uintptr_t)at, 2 * TILE, PROT_NONE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
            fprintf(stderr, "   alias replaced by PROT_NONE again: %s; heap page still holds 0x%x\n", back == (void *)(uintptr_t)at ? "yes" : "NO", w2[0]);
        } else bad = 1;
        /* 5. footprint: a 256 MB Shared placement heap, touched, then aliased and touched again */
        {
            MTLHeapDescriptor *bd = [MTLHeapDescriptor new];
            bd.type = MTLHeapTypePlacement; bd.size = 4096 * TILE; bd.storageMode = MTLStorageModeShared;
            bd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
            uint64_t f0 = footprint();
            id<MTLHeap> bh = [dev newHeapWithDescriptor:bd];
            uint64_t f1 = footprint();
            id<MTLBuffer> bb = [bh newBufferWithLength:4096 * TILE options:MTLResourceStorageModeShared offset:0];
            uint8_t *bc = (uint8_t *)bb.contents;
            for (size_t i = 0; i < 4096 * TILE; i += 16384) bc[i] = 1;
            uint64_t f2 = footprint();
            mach_vm_address_t ba = 0;
            kr = mach_vm_remap(mach_task_self(), &ba, 4096 * TILE, 0, VM_FLAGS_ANYWHERE, mach_task_self(), (mach_vm_address_t)(uintptr_t)bc, FALSE, &cur, &max, VM_INHERIT_NONE);
            if (kr == KERN_SUCCESS) for (size_t i = 0; i < 4096 * TILE; i += 16384) ((volatile uint8_t *)(uintptr_t)ba)[i] = 2;
            uint64_t f3 = footprint();
            fprintf(stderr, "5. footprint MB: before %.0f, heap made %.0f, heap touched %.0f, aliased and touched %.0f (kr=%d) -> alias costs %.0f MB\n",
                    f0 / 1048576.0, f1 / 1048576.0, f2 / 1048576.0, f3 / 1048576.0, kr, ((double)f3 - (double)f2) / 1048576.0);
        }
        /* 6. residency: a 1 GB Shared placement heap the GPU uses (useHeap) with 2 pages mapped
         * into a sparse buffer and 64 MB touched by the CPU -- does GPU use cost the whole heap? */
        {
            MTLHeapDescriptor *gd = [MTLHeapDescriptor new];
            gd.type = MTLHeapTypePlacement; gd.size = 16384 * TILE; gd.storageMode = MTLStorageModeShared;
            gd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
            uint64_t g0 = footprint();
            id<MTLHeap> gh = [dev newHeapWithDescriptor:gd];
            id<MTLBuffer> gb = [gh newBufferWithLength:16384 * TILE options:MTLResourceStorageModeShared offset:0];
            uint8_t *gc = (uint8_t *)gb.contents;
            for (size_t i = 0; i < 1024 * TILE; i += 16384) gc[i] = 1;
            uint64_t g1 = footprint();
            id<MTLBuffer> gsb = [dev newBufferWithLength:256 * TILE options:MTLResourceStorageModePrivate placementSparsePageSize:MTLSparsePageSize64];
            bad |= map_pages(dev, q4, ev, &v, gsb, gh, 5, 2, 1);
            bad |= map_pages(dev, q4, ev, &v, gsb, gh, 9, 3, 1);
            for (int r = 0; r < 3; r++) bad |= run_k(dev, q, p, gsb, gh, out);
            uint64_t g2 = footprint();
            fprintf(stderr, "6. 1 GB heap: made+64 MB touched %+.0f MB, after 3 GPU passes using it %+.0f MB more\n",
                    ((double)g1 - (double)g0) / 1048576.0, ((double)g2 - (double)g1) / 1048576.0);
        }
        fprintf(stderr, "%s\n", bad ? "*** ZERO-COPY PATH FAILED ***" : "zero-copy path works");
        return bad;
    }
    fprintf(stderr, "needs macOS 26\n"); return 1;
} }
