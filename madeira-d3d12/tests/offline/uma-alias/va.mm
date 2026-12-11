/* Does a Shared placement heap hold CPU address space for its whole life, or only while a
 * Shared buffer over it exists? And does a vm_remap alias of its pages outlive that buffer?
 * (gta27: the heaps' CPU views landed in gaps of Wine's own address bands, and 275 of Wine's
 * address scans then failed.) */
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <sys/mman.h>
#include <stdio.h>
static const NSUInteger T = 65536;
static uint64_t vsize(void) { task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n); return vi.virtual_size; }
static int mapped(void *p) { mach_vm_address_t a = (mach_vm_address_t)(uintptr_t)p; mach_vm_size_t sz = 0; vm_region_basic_info_data_64_t info; mach_msg_type_number_t c = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t o;
    if (mach_vm_region(mach_task_self(), &a, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &c, &o) != KERN_SUCCESS) return 0; return a <= (mach_vm_address_t)(uintptr_t)p; }
int main(void) { @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> q = [dev newCommandQueue];
    if (@available(macOS 26.0, *)) {
        uint64_t v0 = vsize();
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement; hd.size = 1024 * T; hd.storageMode = MTLStorageModeShared; hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
        id<MTLHeap> h = [dev newHeapWithDescriptor:hd];
        uint64_t v1 = vsize();
        uint8_t *cpu; void *alias;
        id<MTLBuffer> sb = [dev newBufferWithLength:256 * T options:MTLResourceStorageModePrivate placementSparsePageSize:MTLSparsePageSize64];
        @autoreleasepool {
            id<MTLBuffer> hb = [h newBufferWithLength:1024 * T options:MTLResourceStorageModeShared offset:0];
            cpu = (uint8_t *)hb.contents;
            uint64_t v2 = vsize();
            fprintf(stderr, "virtual size MB: heap made %+.0f, Shared buffer over it %+.0f (contents %p)\n", (v1 - (double)v0) / 1048576.0, (v2 - (double)v1) / 1048576.0, cpu);
            memset(cpu + 2 * T, 0x5a, T);
            uint8_t *resv = (uint8_t *)mmap(NULL, 16 * T, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
            mach_vm_address_t at = (mach_vm_address_t)(uintptr_t)(resv + 4 * T); vm_prot_t cur, max;
            kern_return_t kr = mach_vm_remap(mach_task_self(), &at, T, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(), (mach_vm_address_t)(uintptr_t)(cpu + 2 * T), FALSE, &cur, &max, VM_INHERIT_NONE);
            alias = (void *)(uintptr_t)at;
            fprintf(stderr, "alias kr=%d\n", kr);
            hb = nil;
        }
        uint64_t v3 = vsize();
        fprintf(stderr, "after the buffer is released: virtual size %+.0f MB, heap's CPU view %s, alias reads 0x%x\n",
                (v3 - (double)v1) / 1048576.0, mapped(cpu) ? "STILL MAPPED" : "unmapped", ((uint8_t *)alias)[100]);
        /* the alias must still be the heap's page for the GPU: map sparse page 5 onto heap page 2, write via alias, read on the GPU */
        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueue]; id<MTLSharedEvent> ev = [dev newSharedEvent];
        MTL4UpdateSparseBufferMappingOperation op; memset(&op, 0, sizeof op); op.mode = MTLSparseTextureMappingModeMap; op.bufferRange = NSMakeRange(5, 1); op.heapOffset = 2;
        [q4 updateBufferMappings:sb heap:h operations:&op count:1]; [q4 signalEvent:ev value:1]; [ev waitUntilSignaledValue:1 timeoutMS:2000];
        ((uint32_t *)alias)[0] = 0xABCD1234;
        id<MTLBuffer> out = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromBuffer:sb sourceOffset:5 * T toBuffer:out destinationOffset:0 size:16]; [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
        fprintf(stderr, "GPU reads the alias's write after the CPU buffer is gone: %s (0x%x)\n", ((uint32_t *)out.contents)[0] == 0xABCD1234 ? "yes" : "NO", ((uint32_t *)out.contents)[0]);
        /* and a second Shared buffer at a smaller offset range: how much VA does it take? */
        uint64_t v4 = vsize();
        id<MTLBuffer> part = [h newBufferWithLength:2 * T options:MTLResourceStorageModeShared offset:6 * T];
        uint64_t v5 = vsize();
        fprintf(stderr, "a 128 KB Shared buffer inside the heap: virtual size %+.0f MB (contents %p, heap view was %p)\n", (v5 - (double)v4) / 1048576.0, part.contents, cpu);
    }
    return 0;
} }
