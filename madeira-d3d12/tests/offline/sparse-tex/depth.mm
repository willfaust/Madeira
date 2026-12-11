// Placement-sparse DEPTH textures: can Metal make one (Depth32Float_Stencil8 / Depth32Float), map a
// tile, clear it as a depth attachment and read it back? clang++ -fobjc-arc -framework Metal -framework Foundation depth.mm -o depth
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <stdio.h>
static void one(id<MTLDevice> dev, MTLPixelFormat pf, const char *name) {
  MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
  hd.type = MTLHeapTypePlacement; hd.storageMode = MTLStorageModePrivate; hd.size = 64 << 20;
  hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64; hd.hazardTrackingMode = MTLHazardTrackingModeTracked;
  id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
  MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:1280 height:720 mipmapped:NO];
  td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
  td.placementSparsePageSize = MTLSparsePageSize64; td.hazardTrackingMode = MTLHazardTrackingModeTracked;
  id<MTLTexture> t = [dev newTextureWithDescriptor:td];
  printf("%s: sparse texture %s", name, t ? "made" : "REFUSED");
  if (!t) { printf("\n"); return; }
  MTLSize ts = [dev sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:pf sampleCount:1 sparsePageSize:MTLSparsePageSize64];
  printf(", tile %lux%lu, tail mip %lu\n", ts.width, ts.height, t.firstMipmapInTail);
  id<MTL4CommandQueue> q = [dev newMTL4CommandQueue];
  MTL4UpdateSparseTextureMappingOperation op = {};
  op.mode = MTLSparseTextureMappingModeMap; op.textureRegion = MTLRegionMake2D(0, 0, (1280 + ts.width - 1) / ts.width, (720 + ts.height - 1) / ts.height); op.heapOffset = 0;
  [q updateTextureMappings:t heap:heap operations:&op count:1];
  id<MTLSharedEvent> ev = [dev newSharedEvent]; [q signalEvent:ev value:1];
  id<MTLCommandQueue> cq = [dev newCommandQueue];
  id<MTLResidencySet> rs = [dev newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil]; [rs addAllocation:heap]; [rs commit]; [cq addResidencySet:rs];
  id<MTLCommandBuffer> cb = [cq commandBuffer]; [cb encodeWaitForEvent:ev value:1];
  MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
  rp.depthAttachment.texture = t; rp.depthAttachment.loadAction = MTLLoadActionClear; rp.depthAttachment.storeAction = MTLStoreActionStore; rp.depthAttachment.clearDepth = 0.25;
  if (pf == MTLPixelFormatDepth32Float_Stencil8) { rp.stencilAttachment.texture = t; rp.stencilAttachment.loadAction = MTLLoadActionClear; rp.stencilAttachment.storeAction = MTLStoreActionStore; rp.stencilAttachment.clearStencil = 0x5a; }
  [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
  id<MTLBuffer> rb = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
  id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
  [bl copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(7, 7, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:rb destinationOffset:0 destinationBytesPerRow:4 destinationBytesPerImage:4 options:MTLBlitOptionDepthFromDepthStencil];
  [bl endEncoding];
  [cb commit]; [cb waitUntilCompleted];
  printf("   cb status %ld err %s depth read back %f (want 0.25)\n", (long)cb.status, cb.error ? cb.error.localizedDescription.UTF8String : "none", *(float *)rb.contents);
}
int main() {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    one(dev, MTLPixelFormatDepth32Float, "Depth32Float");
    one(dev, MTLPixelFormatDepth32Float_Stencil8, "Depth32Float_Stencil8");
  }
  return 0;
}
