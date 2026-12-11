// Placement-sparse textures (Metal 4) as D3D12 tiled resources tier 2: tile shapes per format,
// mip tail, mapping two textures' tiles onto the SAME heap tiles (aliasing), and that unmapped
// tiles read as zero. Run on a Mac with a Metal 4 GPU: clang++ -fobjc-arc -framework Metal -framework Foundation t.mm -o t && ./t
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
int main() {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    printf("device %s, Metal4 queue: %d\n", dev.name.UTF8String, [dev respondsToSelector:@selector(newMTL4CommandQueue)]);
    struct { MTLPixelFormat f; const char *n; } fmts[] = {
      {MTLPixelFormatRGBA8Unorm,"RGBA8"},{MTLPixelFormatRG8Unorm,"RG8"},{MTLPixelFormatR8Unorm,"R8"},{MTLPixelFormatRGBA16Float,"RGBA16F"},
      {MTLPixelFormatRGBA32Float,"RGBA32F"},{MTLPixelFormatBC1_RGBA,"BC1"},{MTLPixelFormatBC7_RGBAUnorm,"BC7"},{MTLPixelFormatDepth32Float,"D32F"},
      {MTLPixelFormatDepth32Float_Stencil8,"D32S8"},{MTLPixelFormatRG11B10Float,"R11G11B10"}};
    for (auto &x : fmts) {
      MTLSize s = [dev sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:x.f sampleCount:1 sparsePageSize:MTLSparsePageSize64];
      printf("  64K tile %-10s %lux%lux%lu\n", x.n, s.width, s.height, s.depth);
    }
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypePlacement; hd.storageMode = MTLStorageModePrivate; hd.size = 64 << 20;
    hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
    if (getenv("TRACKED")) hd.hazardTrackingMode = MTLHazardTrackingModeTracked;
    id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
    printf("placement heap %p\n", heap);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2048 height:2048 mipmapped:YES];
    td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    td.placementSparsePageSize = MTLSparsePageSize64;
    if (getenv("TRACKED")) { td.hazardTrackingMode = MTLHazardTrackingModeTracked; td.usage |= MTLTextureUsagePixelFormatView; }
    if (getenv("SMALL")) { td.width = 256; td.height = 128; td.pixelFormat = MTLPixelFormatR8Unorm; td.mipmapLevelCount = 1; }
    id<MTLTexture> a = [dev newTextureWithDescriptor:td], b = [dev newTextureWithDescriptor:td];
    printf("sparse textures %p %p sparse=%d firstMipInTail=%lu tail=%lu\n", a, b, a.isSparse, a.firstMipmapInTail, a.tailSizeInBytes);
    id<MTL4CommandQueue> q = [dev newMTL4CommandQueue];
    // map tile (0,0) of mip 0 of both A and B onto heap tile 0 (alias); leave tile (1,0) of A unmapped
    MTL4UpdateSparseTextureMappingOperation op = {};
    op.mode = MTLSparseTextureMappingModeMap; op.textureRegion = MTLRegionMake2D(0, 0, 1, 1); op.textureLevel = 0; op.textureSlice = 0; op.heapOffset = 0;
    [q updateTextureMappings:a heap:heap operations:&op count:1];
    [q updateTextureMappings:b heap:heap operations:&op count:1];
    id<MTLSharedEvent> ev = [dev newSharedEvent];
    [q signalEvent:ev value:1];
    // classic queue for the rest: clear A's tile 0 to a colour with a render pass, read B back
    id<MTLCommandQueue> cq = [dev newCommandQueue];
    id<MTLResidencySet> rs = [dev newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil]; [rs addAllocation:heap]; [rs commit]; [cq addResidencySet:rs];
    id<MTLCommandBuffer> cb = [cq commandBuffer];
    [cb encodeWaitForEvent:ev value:1];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = a; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.5, 0.25, 1.0);
    [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
    id<MTLBuffer> rb = [dev newBufferWithLength:256 * 4 * 2 options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromTexture:b sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(5, 5, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:rb destinationOffset:0 destinationBytesPerRow:4 destinationBytesPerImage:4];
    [bl copyFromTexture:a sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(300, 5, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:rb destinationOffset:256 destinationBytesPerRow:4 destinationBytesPerImage:4];
    [bl endEncoding];
    [cb commit]; [cb waitUntilCompleted];
    uint32_t *p = (uint32_t *)rb.contents;
    printf("cb status %ld err %s\n", (long)cb.status, cb.error ? cb.error.localizedDescription.UTF8String : "none");
    printf("B (aliased tile, written through A) pixel = %08x (want ff4080ff-ish)\n", p[0]);
    printf("A unmapped tile (300,5) pixel = %08x (want 0)\n", p[64]);
  }
  return 0;
}
