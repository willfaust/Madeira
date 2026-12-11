/* Do D3D12 mesh shaders run through the path madeira-d3d12 uses?  The Metal
 * Shader Converter compiles a DXIL mesh shader to a Metal mesh function and an
 * amplification shader to an object function; the runtime builds a Metal mesh
 * pipeline from them with the reflected thread-group sizes and the
 * amplification payload size, binds the top-level argument buffer at
 * kIRArgumentBufferBindPoint on the object and mesh stages, and draws with
 * drawMeshThreadgroups (DispatchMesh) or its indirect form (ExecuteIndirect with
 * DISPATCH_MESH arguments, the same three counts).  Checked here: a mesh shader
 * alone, an amplification + mesh pair whose payload swaps the halves, and the
 * indirect draw, each by the colours of the two halves of the target. */
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <metal_irconverter/metal_irconverter.h>
#define IR_PRIVATE_IMPLEMENTATION
#include <metal_irconverter_runtime/metal_irconverter_runtime.h>
static uint8_t *load(const char*p,size_t*n){FILE*f=fopen(p,"rb");if(!f){fprintf(stderr,"missing %s\n",p);exit(1);}fseek(f,0,SEEK_END);*n=ftell(f);rewind(f);uint8_t*b=(uint8_t*)malloc(*n);fread(b,1,*n,f);fclose(f);return b;}
struct stage { id<MTLFunction> fn; uint32_t tg[3]; uint32_t payload; IRShaderStage st; };
static IRRootSignature *g_rs;
static struct stage convert(id<MTLDevice> dev, const char *file, const char *entry) {
    struct stage s; memset(&s,0,sizeof s);
    IRError *err=NULL; size_t n; uint8_t *d=load(file,&n);
    IRCompiler *c=IRCompilerCreate();
    IRCompilerSetGlobalRootSignature(c,g_rs);
    IRCompilerSetEntryPointName(c,entry);
    IRCompilerSetMinimumDeploymentTarget(c,IROperatingSystem_macOS,"15.0");
    IRCompilerSetMinimumGPUFamily(c,IRGPUFamilyApple8);
    IRObject *in=IRObjectCreateFromDXIL(d,n,IRBytecodeOwnershipNone);
    IRObject *o=IRCompilerAllocCompileAndLink(c,entry,in,&err);
    if(!o){fprintf(stderr,"%s: CONVERSION FAILED %u\n",file,err?IRErrorGetCode(err):0); exit(1);}
    s.st=IRObjectGetMetalIRShaderStage(o);
    IRMetalLibBinary *mlb=IRMetalLibBinaryCreate(); IRObjectGetMetalLibBinary(o,s.st,mlb);
    size_t ln=IRMetalLibGetBytecodeSize(mlb); uint8_t *lb=(uint8_t*)malloc(ln); IRMetalLibGetBytecode(mlb,lb);
    IRShaderReflection *r=IRShaderReflectionCreate(); IRObjectGetReflection(o,s.st,r);
    if(s.st==IRShaderStageMesh){ IRVersionedMSInfo mi; memset(&mi,0,sizeof mi);
        if(IRShaderReflectionCopyMeshInfo(r,IRReflectionVersion_1_0,&mi)){ memcpy(s.tg,mi.info_1_0.num_threads,12); s.payload=mi.info_1_0.max_payload_size_in_bytes;
            fprintf(stderr,"%s: mesh stage, numthreads %u %u %u, %u verts %u prims, payload %u\n",file,s.tg[0],s.tg[1],s.tg[2],
                    mi.info_1_0.max_vertex_output_count,mi.info_1_0.max_primitive_output_count,s.payload);
            IRShaderReflectionReleaseMeshInfo(&mi);} }
    else if(s.st==IRShaderStageAmplification){ IRVersionedASInfo ai; memset(&ai,0,sizeof ai);
        if(IRShaderReflectionCopyAmplificationInfo(r,IRReflectionVersion_1_0,&ai)){ memcpy(s.tg,ai.info_1_0.num_threads,12); s.payload=ai.info_1_0.max_payload_size_in_bytes;
            fprintf(stderr,"%s: amplification stage, numthreads %u %u %u, payload %u\n",file,s.tg[0],s.tg[1],s.tg[2],s.payload);
            IRShaderReflectionReleaseAmplificationInfo(&ai);} }
    else fprintf(stderr,"%s: stage %d\n",file,(int)s.st);
    NSError *e=nil;
    id<MTLLibrary> L=[dev newLibraryWithData:dispatch_data_create(lb,ln,NULL,DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&e];
    if(!L){fprintf(stderr,"%s: metallib rejected: %s\n",file,e.localizedDescription.UTF8String); exit(1);}
    s.fn=[L newFunctionWithName:[NSString stringWithUTF8String:IRShaderReflectionGetEntryPointFunctionName(r)]];
    if(!s.fn){fprintf(stderr,"%s: no function '%s'\n",file,IRShaderReflectionGetEntryPointFunctionName(r)); exit(1);}
    return s;
}
static int run(id<MTLDevice> dev, id<MTLCommandQueue> q, struct stage *as, struct stage *ms, struct stage *ps, int indirect, const char *what, int swapped) {
    MTLMeshRenderPipelineDescriptor *md=[MTLMeshRenderPipelineDescriptor new];
    md.objectFunction=as?as->fn:nil; md.meshFunction=ms->fn; md.fragmentFunction=ps->fn;
    md.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    if(as) md.payloadMemoryLength=as->payload;
    NSError *e=nil;
    id<MTLRenderPipelineState> p=[dev newRenderPipelineStateWithMeshDescriptor:md options:0 reflection:nil error:&e];
    if(!p){fprintf(stderr,"%s: mesh pipeline REFUSED: %s\n",what,e.localizedDescription.UTF8String); return 1;}
    MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead; td.storageMode=MTLStorageModeShared;
    id<MTLTexture> t=[dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *rp=[MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture=t; rp.colorAttachments[0].loadAction=MTLLoadActionClear;
    rp.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,0); rp.colorAttachments[0].storeAction=MTLStoreActionStore;
    float rc[4]={1.0f,0.5f,0.25f,1.0f};   /* the root constants: the top-level argument buffer holds them inline */
    uint32_t args[3]={2,1,1};
    id<MTLBuffer> ib=[dev newBufferWithBytes:args length:sizeof args options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb=[q commandBuffer];
    id<MTLRenderCommandEncoder> enc=[cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:p];
    [enc setObjectBytes:rc length:sizeof rc atIndex:kIRArgumentBufferBindPoint];
    [enc setMeshBytes:rc length:sizeof rc atIndex:kIRArgumentBufferBindPoint];
    [enc setFragmentBytes:rc length:sizeof rc atIndex:kIRArgumentBufferBindPoint];
    MTLSize otg=MTLSizeMake(as?as->tg[0]:1,as?as->tg[1]:1,as?as->tg[2]:1), mtg=MTLSizeMake(ms->tg[0],ms->tg[1],ms->tg[2]);
    if(indirect) [enc drawMeshThreadgroupsWithIndirectBuffer:ib indirectBufferOffset:0 threadsPerObjectThreadgroup:otg threadsPerMeshThreadgroup:mtg];
    else [enc drawMeshThreadgroups:MTLSizeMake(2,1,1) threadsPerObjectThreadgroup:otg threadsPerMeshThreadgroup:mtg];
    [enc endEncoding]; [cb commit]; [cb waitUntilCompleted];
    uint8_t px[64*64*4]; [t getBytes:px bytesPerRow:256 fromRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0];
    const uint8_t *L=px+(32*64+16)*4, *R=px+(32*64+48)*4;
    /* group 0 = tint.rgb (255,128,64), group 1 = tint.bgr (64,128,255); the payload swaps where they land */
    const uint8_t a[3]={255,128,64}, b[3]={64,128,255};
    const uint8_t *wl=swapped?b:a, *wr=swapped?a:b;
    int bad=0; for(int k=0;k<3;k++){ if(abs(L[k]-wl[k])>2||abs(R[k]-wr[k])>2) bad=1; }
    fprintf(stderr,"%s: status %ld, left %u,%u,%u right %u,%u,%u -> %s\n",what,(long)cb.status,L[0],L[1],L[2],R[0],R[1],R[2],bad?"*** WRONG ***":"correct");
    return bad;
}
int main(void){@autoreleasepool{
    id<MTLDevice> dev=MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> q=[dev newCommandQueue];
    fprintf(stderr,"device: %s\n", dev.name.UTF8String);
    IRError *err=NULL;
    IRRootParameter1 param; memset(&param,0,sizeof param);
    param.ParameterType=IRRootParameterType32BitConstants;
    param.Constants.ShaderRegister=0; param.Constants.RegisterSpace=0; param.Constants.Num32BitValues=4;
    param.ShaderVisibility=IRShaderVisibilityMesh;   /* D3D12_SHADER_VISIBILITY_MESH, as the runtime now maps it */
    IRVersionedRootSignatureDescriptor rsd; memset(&rsd,0,sizeof rsd);
    rsd.version=IRRootSignatureVersion_1_1; rsd.desc_1_1.NumParameters=1; rsd.desc_1_1.pParameters=&param;
    g_rs=IRRootSignatureCreateFromDescriptor(&rsd,&err);
    if(!g_rs){fprintf(stderr,"root signature refused\n"); return 1;}
    struct stage as=convert(dev,"AS.dxil","ASMain"), ms=convert(dev,"MS.dxil","MSMain"),
                 msp=convert(dev,"MSP.dxil","MSPlain"), ps=convert(dev,"PS.dxil","PSMain");
    int bad=0;
    bad|=run(dev,q,NULL,&msp,&ps,0,"mesh only, direct",0);
    bad|=run(dev,q,NULL,&msp,&ps,1,"mesh only, indirect",0);
    bad|=run(dev,q,&as,&ms,&ps,0,"amplification + mesh, direct",1);
    bad|=run(dev,q,&as,&ms,&ps,1,"amplification + mesh, indirect",1);
    fprintf(stderr,"%s\n",bad?"*** MESH PATH IS WRONG ***":"mesh path is correct");
    return bad; } }
