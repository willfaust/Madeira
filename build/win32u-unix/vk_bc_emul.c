/* LGPL-2.1-or-later: part of the Wine unix side (see docs/LICENSING.md). */
/*
 * [vk-bc-emul] BC1-BC5 and BC7 texture emulation for Vulkan drivers that do not
 * sample block-compressed formats (Apple A14-A16 through MoltenVK; Buckshot
 * Roulette, Until Then and other Godot 4 games ship only BC textures, so every
 * texture load failed: plans/vulkan-bc-texture-decode.md).
 *
 * How it plugs in: win32u loads every host Vulkan function through the host
 * library's vkGetInstanceProcAddr / vkGetDeviceProcAddr, which it gets from
 * ios_vulkan_sym() in vulkan_ios.c. That function passes the two symbols through
 * madeira_vkbc_wrap_sym() below, which returns wrappers. The wrappers see HOST
 * handles only, so no Wine thunk or wrapper structure is touched.
 *
 * What it does, only when the host GPU lacks BC sampling (decided per physical
 * device and per format from the host's own format properties; A17 Pro and A19
 * Pro report BC natively and are left completely alone):
 *   - reports textureCompressionBC and BC1/2/3/4/5/7 format support, and clears
 *     the feature bit again in vkCreateDevice so the host accepts the device;
 *   - creates BC images as RGBA8 / R8 / RG8 images and BC image views likewise;
 *   - turns vkCmdCopyBufferToImage(2) into a copy from a shadow buffer, and
 *     fills the shadow buffer with decoded texels at vkQueueSubmit time (the
 *     staging buffer is only guaranteed to hold the data then);
 *   - decoders: DXMT's dxmt_bcn for BC1-5/7 (vk_bc_decode.cpp, the one madeira-d3d12 and the D3D11 path use) and
 *     Mesa's BC6H decoder (vk_bc6h.c, MIT) to RGBA16F;
 *   - shadow memory is capped (env.MADEIRA_VK_BC_SHADOW_MB, default 1024): over the cap, the shadow data of
 *     finished one-time command buffers is reclaimed after a vkDeviceWaitIdle.
 * Not covered (logged once): copies from an emulated image to a buffer,
 * storage/render-target use of BC images (never legal for BC anyway).
 *
 * Off: env.MADEIRA_VK_BC_DECODE = 0. Log lines start with [vk-bc-emul].
 */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#ifdef __WINESRC__
#include "windef.h"      /* wine/vulkan.h uses SECURITY_ATTRIBUTES (VK_KHR_external_*_win32) */
#include "winbase.h"
#include "wine/vulkan.h"
#else
#include <vulkan/vulkan.h>
#endif

extern void madeira_vkbc_decode(const uint8_t *src, size_t src_pitch, uint8_t *dst, size_t dst_pitch,
                                uint32_t width, uint32_t height, int kind);
extern void madeira_vkbc_decode_bc6h(const uint8_t *src, size_t src_pitch, uint8_t *dst, size_t dst_pitch,
                                     uint32_t width, uint32_t height, int is_signed);   /* vk_bc6h.c, from Mesa */

/* kinds: DXMT's 1,2,3,4,5,7,14,15 plus 6 = BC6H unsigned, 16 = BC6H signed (vk_bc6h.c) */
static void decode_image( const uint8_t *src, size_t src_pitch, uint8_t *dst, uint32_t w, uint32_t h, int kind )
{
    if (kind == 6 || kind == 16) madeira_vkbc_decode_bc6h( src, src_pitch, dst, 0, w, h, kind == 16 );
    else madeira_vkbc_decode( src, src_pitch, dst, 0, w, h, kind );
}

#define LOG(...) dprintf( 2, "[vk-bc-emul] " __VA_ARGS__ )

/* ---- format table ------------------------------------------------------- */

struct bcmap { VkFormat bc, dec; int kind; unsigned block_bytes, texel_bytes; int rgb; };

static const struct bcmap bcmaps[] =
{
    { VK_FORMAT_BC1_RGB_UNORM_BLOCK,  VK_FORMAT_R8G8B8A8_UNORM, 1,  8, 4, 1 },
    { VK_FORMAT_BC1_RGB_SRGB_BLOCK,   VK_FORMAT_R8G8B8A8_SRGB,  1,  8, 4, 1 },
    { VK_FORMAT_BC1_RGBA_UNORM_BLOCK, VK_FORMAT_R8G8B8A8_UNORM, 1,  8, 4, 0 },
    { VK_FORMAT_BC1_RGBA_SRGB_BLOCK,  VK_FORMAT_R8G8B8A8_SRGB,  1,  8, 4, 0 },
    { VK_FORMAT_BC2_UNORM_BLOCK,      VK_FORMAT_R8G8B8A8_UNORM, 2, 16, 4, 0 },
    { VK_FORMAT_BC2_SRGB_BLOCK,       VK_FORMAT_R8G8B8A8_SRGB,  2, 16, 4, 0 },
    { VK_FORMAT_BC3_UNORM_BLOCK,      VK_FORMAT_R8G8B8A8_UNORM, 3, 16, 4, 0 },
    { VK_FORMAT_BC3_SRGB_BLOCK,       VK_FORMAT_R8G8B8A8_SRGB,  3, 16, 4, 0 },
    { VK_FORMAT_BC4_UNORM_BLOCK,      VK_FORMAT_R8_UNORM,       4,  8, 1, 0 },
    { VK_FORMAT_BC4_SNORM_BLOCK,      VK_FORMAT_R8_SNORM,      14,  8, 1, 0 },
    { VK_FORMAT_BC5_UNORM_BLOCK,      VK_FORMAT_R8G8_UNORM,     5, 16, 2, 0 },
    { VK_FORMAT_BC5_SNORM_BLOCK,      VK_FORMAT_R8G8_SNORM,    15, 16, 2, 0 },
    { VK_FORMAT_BC7_UNORM_BLOCK,      VK_FORMAT_R8G8B8A8_UNORM, 7, 16, 4, 0 },
    { VK_FORMAT_BC7_SRGB_BLOCK,       VK_FORMAT_R8G8B8A8_SRGB,  7, 16, 4, 0 },
    { VK_FORMAT_BC6H_UFLOAT_BLOCK,    VK_FORMAT_R16G16B16A16_SFLOAT, 6, 16, 8, 0 },
    { VK_FORMAT_BC6H_SFLOAT_BLOCK,    VK_FORMAT_R16G16B16A16_SFLOAT, 16, 16, 8, 0 },
};
#define NMAPS ((int)(sizeof(bcmaps) / sizeof(bcmaps[0])))

static int map_index( VkFormat f )
{
    int i;
    for (i = 0; i < NMAPS; i++) if (bcmaps[i].bc == f) return i;
    return -1;
}

/* ---- registries ---------------------------------------------------------- */

struct node { struct node *next; uint64_t key; };
#define NB 2048
struct tbl { struct node *b[NB]; };

#define KEY(h) ((uint64_t)(uintptr_t)(h))
static unsigned hash64( uint64_t k ) { return (unsigned)((k >> 4) ^ (k >> 15) ^ (k >> 27)) % NB; }

static void *tbl_find( struct tbl *t, uint64_t k )
{
    struct node *n;
    for (n = t->b[hash64( k )]; n; n = n->next) if (n->key == k) return n;
    return NULL;
}

static void *tbl_add( struct tbl *t, uint64_t k, size_t size )
{
    struct node *n = tbl_find( t, k );
    unsigned h = hash64( k );
    if (n)
    {
        struct node *next = n->next;
        memset( n, 0, size );
        n->next = next;
        n->key = k;
        return n;
    }
    if (!(n = calloc( 1, size ))) return NULL;
    n->key = k;
    n->next = t->b[h];
    t->b[h] = n;
    return n;
}

static void tbl_del( struct tbl *t, uint64_t k )
{
    struct node **p = &t->b[hash64( k )];
    while (*p)
    {
        if ((*p)->key == k) { struct node *d = *p; *p = d->next; free( d ); return; }
        p = &(*p)->next;
    }
}

struct chunk
{
    struct chunk *next;
    VkBuffer buf;
    VkDeviceMemory mem;
    uint8_t *map;
    VkDeviceSize size, used;
    int refs, current;
};

struct dev_ent
{
    struct node hdr;           /* key = VkDevice */
    VkPhysicalDevice pd;
    uint32_t emul_mask;        /* bit i: bcmaps[i] is emulated on this device */
    uint32_t mem_type;         /* host-visible + coherent, or ~0 */
    struct chunk *chunks;
    VkDeviceSize total;        /* bytes of live shadow chunks */
    int blocked;               /* over the cap and nothing was reclaimable; cleared when a chunk is freed */
};
struct img_ent { struct node hdr; int idx; uint32_t layers, mips, depth; VkDevice dev; };
struct buf_ent { struct node hdr; VkDeviceMemory mem; VkDeviceSize off; };
struct mem_ent { struct node hdr; VkDevice dev; void *mapped; VkDeviceSize mapoff; };
struct cmd_ent;
struct job
{
    VkDevice dev;
    VkDeviceMemory mem;        /* source staging memory */
    VkDeviceSize src_off;
    struct chunk *ck;
    VkDeviceSize dst_off;
    size_t src_pitch, src_slice, dst_slice;
    uint32_t w, h, depth, layers;
    int kind;
    int submitted;             /* queued to the GPU at least once */
    int pre_wait;              /* submitted before the current reclaim's vkDeviceWaitIdle began */
};
struct cmd_ent { struct node hdr; VkDevice dev; VkCommandPool pool; struct job *jobs; size_t n, cap; int one_time;
                     VkCommandBuffer *secs; size_t nsec, capsec; };   /* secondaries executed by this buffer */

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static struct tbl t_dev, t_img, t_buf, t_mem, t_cmd;

/* ---- real function pointers ---------------------------------------------- */

static PFN_vkGetInstanceProcAddr real_gipa;
static PFN_vkGetDeviceProcAddr real_gdpa;
static int g_on = -1;
static VkInstance g_instance;

static struct
{
    PFN_vkCreateInstance CreateInstance;
    PFN_vkGetPhysicalDeviceFeatures GetFeatures;
    PFN_vkGetPhysicalDeviceFeatures2 GetFeatures2, GetFeatures2KHR;
    PFN_vkGetPhysicalDeviceFormatProperties GetFmt;
    PFN_vkGetPhysicalDeviceFormatProperties2 GetFmt2, GetFmt2KHR;
    PFN_vkGetPhysicalDeviceImageFormatProperties GetImgFmt;
    PFN_vkGetPhysicalDeviceImageFormatProperties2 GetImgFmt2, GetImgFmt2KHR;
    PFN_vkGetPhysicalDeviceMemoryProperties GetMemProps;
    PFN_vkCreateDevice CreateDevice;
    /* device level (same pointers for every device of the one ICD) */
    PFN_vkDestroyDevice DestroyDevice;
    PFN_vkDeviceWaitIdle DeviceWaitIdle;
    PFN_vkAllocateMemory AllocateMemory;
    PFN_vkFreeMemory FreeMemory;
    PFN_vkMapMemory MapMemory;
    PFN_vkMapMemory2KHR MapMemory2, MapMemory2KHR;
    PFN_vkUnmapMemory UnmapMemory;
    PFN_vkUnmapMemory2KHR UnmapMemory2, UnmapMemory2KHR;
    PFN_vkBindBufferMemory BindBufferMemory;
    PFN_vkBindBufferMemory2 BindBufferMemory2, BindBufferMemory2KHR;
    PFN_vkCreateBuffer CreateBuffer;
    PFN_vkDestroyBuffer DestroyBuffer;
    PFN_vkGetBufferMemoryRequirements GetBufMemReq;
    PFN_vkCreateImage CreateImage;
    PFN_vkDestroyImage DestroyImage;
    PFN_vkCreateImageView CreateImageView;
    PFN_vkGetDeviceImageMemoryRequirements GetDevImgMemReq, GetDevImgMemReqKHR;
    PFN_vkAllocateCommandBuffers AllocCmd;
    PFN_vkFreeCommandBuffers FreeCmd;
    PFN_vkResetCommandBuffer ResetCmd;
    PFN_vkBeginCommandBuffer BeginCmd;
    PFN_vkResetCommandPool ResetPool;
    PFN_vkDestroyCommandPool DestroyPool;
    PFN_vkCmdCopyBufferToImage CopyB2I;
    PFN_vkCmdExecuteCommands ExecCmds;
    PFN_vkCmdCopyBufferToImage2 CopyB2I2, CopyB2I2KHR;
    PFN_vkQueueSubmit QueueSubmit;
    PFN_vkQueueSubmit2 QueueSubmit2, QueueSubmit2KHR;
} R;

static void load_instance_fns( VkInstance inst )
{
#define LI(field, name) R.field = (void *)real_gipa( inst, name )
    LI( GetFeatures, "vkGetPhysicalDeviceFeatures" );
    LI( GetFeatures2, "vkGetPhysicalDeviceFeatures2" );
    LI( GetFeatures2KHR, "vkGetPhysicalDeviceFeatures2KHR" );
    LI( GetFmt, "vkGetPhysicalDeviceFormatProperties" );
    LI( GetFmt2, "vkGetPhysicalDeviceFormatProperties2" );
    LI( GetFmt2KHR, "vkGetPhysicalDeviceFormatProperties2KHR" );
    LI( GetImgFmt, "vkGetPhysicalDeviceImageFormatProperties" );
    LI( GetImgFmt2, "vkGetPhysicalDeviceImageFormatProperties2" );
    LI( GetImgFmt2KHR, "vkGetPhysicalDeviceImageFormatProperties2KHR" );
    LI( GetMemProps, "vkGetPhysicalDeviceMemoryProperties" );
    LI( CreateDevice, "vkCreateDevice" );
#undef LI
}

static void load_device_fns( VkDevice dev )
{
#define LD(field, name) do { void *p = (void *)real_gdpa( dev, name ); if (p && !R.field) R.field = p; } while (0)
    LD( DestroyDevice, "vkDestroyDevice" );
    LD( DeviceWaitIdle, "vkDeviceWaitIdle" );
    LD( AllocateMemory, "vkAllocateMemory" );
    LD( FreeMemory, "vkFreeMemory" );
    LD( MapMemory, "vkMapMemory" );
    LD( MapMemory2, "vkMapMemory2" );
    LD( MapMemory2KHR, "vkMapMemory2KHR" );
    LD( UnmapMemory, "vkUnmapMemory" );
    LD( UnmapMemory2, "vkUnmapMemory2" );
    LD( UnmapMemory2KHR, "vkUnmapMemory2KHR" );
    LD( BindBufferMemory, "vkBindBufferMemory" );
    LD( BindBufferMemory2, "vkBindBufferMemory2" );
    LD( BindBufferMemory2KHR, "vkBindBufferMemory2KHR" );
    LD( CreateBuffer, "vkCreateBuffer" );
    LD( DestroyBuffer, "vkDestroyBuffer" );
    LD( GetBufMemReq, "vkGetBufferMemoryRequirements" );
    LD( CreateImage, "vkCreateImage" );
    LD( DestroyImage, "vkDestroyImage" );
    LD( CreateImageView, "vkCreateImageView" );
    LD( GetDevImgMemReq, "vkGetDeviceImageMemoryRequirements" );
    LD( GetDevImgMemReqKHR, "vkGetDeviceImageMemoryRequirementsKHR" );
    LD( AllocCmd, "vkAllocateCommandBuffers" );
    LD( FreeCmd, "vkFreeCommandBuffers" );
    LD( ResetCmd, "vkResetCommandBuffer" );
    LD( BeginCmd, "vkBeginCommandBuffer" );
    LD( ResetPool, "vkResetCommandPool" );
    LD( DestroyPool, "vkDestroyCommandPool" );
    LD( CopyB2I, "vkCmdCopyBufferToImage" );
    LD( ExecCmds, "vkCmdExecuteCommands" );
    LD( CopyB2I2, "vkCmdCopyBufferToImage2" );
    LD( CopyB2I2KHR, "vkCmdCopyBufferToImage2KHR" );
    LD( QueueSubmit, "vkQueueSubmit" );
    LD( QueueSubmit2, "vkQueueSubmit2" );
    LD( QueueSubmit2KHR, "vkQueueSubmit2KHR" );
#undef LD
}

/* ---- which formats does this GPU need emulated? ---------------------------- */

#define PD_CACHE 8
static struct { VkPhysicalDevice pd; uint32_t mask; int known; } pd_cache[PD_CACHE];

static uint32_t emul_mask_for( VkPhysicalDevice pd )
{
    uint32_t mask = 0;
    int i;

    pthread_mutex_lock( &g_mu );
    for (i = 0; i < PD_CACHE; i++)
        if (pd_cache[i].known && pd_cache[i].pd == pd) { mask = pd_cache[i].mask; pthread_mutex_unlock( &g_mu ); return mask; }
    pthread_mutex_unlock( &g_mu );

    if (!R.GetFmt) return 0;
    for (i = 0; i < NMAPS; i++)
    {
        VkFormatProperties bc, dec;
        const VkFormatFeatureFlags need = VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT | VK_FORMAT_FEATURE_TRANSFER_DST_BIT;
        R.GetFmt( pd, bcmaps[i].bc, &bc );
        if ((bc.optimalTilingFeatures & VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT)) continue;   /* native */
        R.GetFmt( pd, bcmaps[i].dec, &dec );
        if ((dec.optimalTilingFeatures & need) == need) mask |= 1u << i;
    }
    pthread_mutex_lock( &g_mu );
    for (i = 0; i < PD_CACHE; i++)
        if (!pd_cache[i].known) { pd_cache[i].pd = pd; pd_cache[i].mask = mask; pd_cache[i].known = 1; break; }
    pthread_mutex_unlock( &g_mu );
    if (mask) LOG( "physical device %p lacks native BC sampling: emulating %d BC formats (mask 0x%x)\n", (void *)pd,
                   __builtin_popcount( mask ), mask );
    return mask;
}

/* ---- physical-device queries --------------------------------------------- */

static void VKAPI_CALL hook_GetFeatures( VkPhysicalDevice pd, VkPhysicalDeviceFeatures *f )
{
    R.GetFeatures( pd, f );
    if (emul_mask_for( pd )) f->textureCompressionBC = VK_TRUE;
}
static void VKAPI_CALL hook_GetFeatures2( VkPhysicalDevice pd, VkPhysicalDeviceFeatures2 *f )
{
    R.GetFeatures2( pd, f );
    if (emul_mask_for( pd )) f->features.textureCompressionBC = VK_TRUE;
}
static void VKAPI_CALL hook_GetFeatures2KHR( VkPhysicalDevice pd, VkPhysicalDeviceFeatures2 *f )
{
    R.GetFeatures2KHR( pd, f );
    if (emul_mask_for( pd )) f->features.textureCompressionBC = VK_TRUE;
}

static void fill_fmt_props( VkPhysicalDevice pd, VkFormat fmt, VkFormatProperties *out, uint32_t mask )
{
    int i = map_index( fmt );
    VkFormatProperties dp;
    const VkFormatFeatureFlags keep = VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT | VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT |
                                      VK_FORMAT_FEATURE_BLIT_SRC_BIT | VK_FORMAT_FEATURE_TRANSFER_SRC_BIT |
                                      VK_FORMAT_FEATURE_TRANSFER_DST_BIT;
    if (i < 0 || !(mask & (1u << i))) return;
    R.GetFmt( pd, bcmaps[i].dec, &dp );
    out->linearTilingFeatures = 0;
    out->optimalTilingFeatures = dp.optimalTilingFeatures & keep;
    out->bufferFeatures = 0;
}

static void VKAPI_CALL hook_GetFmt( VkPhysicalDevice pd, VkFormat fmt, VkFormatProperties *out )
{
    R.GetFmt( pd, fmt, out );
    fill_fmt_props( pd, fmt, out, emul_mask_for( pd ) );
}
static void fill_fmt_props2( VkPhysicalDevice pd, VkFormat fmt, VkFormatProperties2 *out )
{
    uint32_t mask = emul_mask_for( pd );
    int i = map_index( fmt );
    VkBaseOutStructure *n;
    fill_fmt_props( pd, fmt, &out->formatProperties, mask );
    if (i < 0 || !(mask & (1u << i))) return;
    for (n = (VkBaseOutStructure *)out->pNext; n; n = n->pNext)
        if (n->sType == VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_3)
        {
            VkFormatProperties3 *p3 = (VkFormatProperties3 *)n;      /* low 32 bits of FormatFeatureFlags2 equal FormatFeatureFlags */
            p3->linearTilingFeatures = 0;
            p3->optimalTilingFeatures = out->formatProperties.optimalTilingFeatures;
            p3->bufferFeatures = 0;
        }
}
static void VKAPI_CALL hook_GetFmt2( VkPhysicalDevice pd, VkFormat fmt, VkFormatProperties2 *out )
{
    R.GetFmt2( pd, fmt, out );
    fill_fmt_props2( pd, fmt, out );
}
static void VKAPI_CALL hook_GetFmt2KHR( VkPhysicalDevice pd, VkFormat fmt, VkFormatProperties2 *out )
{
    R.GetFmt2KHR( pd, fmt, out );
    fill_fmt_props2( pd, fmt, out );
}

static VkResult VKAPI_CALL hook_GetImgFmt( VkPhysicalDevice pd, VkFormat fmt, VkImageType type, VkImageTiling tiling,
                                           VkImageUsageFlags usage, VkImageCreateFlags flags, VkImageFormatProperties *out )
{
    int i = map_index( fmt );
    if (i >= 0 && (emul_mask_for( pd ) & (1u << i)))
    {
        if (tiling != VK_IMAGE_TILING_OPTIMAL) return VK_ERROR_FORMAT_NOT_SUPPORTED;
        flags &= ~VK_IMAGE_CREATE_BLOCK_TEXEL_VIEW_COMPATIBLE_BIT;
        fmt = bcmaps[i].dec;
    }
    return R.GetImgFmt( pd, fmt, type, tiling, usage, flags, out );
}

static VkResult imgfmt2( PFN_vkGetPhysicalDeviceImageFormatProperties2 fn, VkPhysicalDevice pd,
                         const VkPhysicalDeviceImageFormatInfo2 *info, VkImageFormatProperties2 *out )
{
    int i = map_index( info->format );
    VkPhysicalDeviceImageFormatInfo2 copy;
    if (i < 0 || !(emul_mask_for( pd ) & (1u << i))) return fn( pd, info, out );
    if (info->tiling != VK_IMAGE_TILING_OPTIMAL) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    copy = *info;
    copy.format = bcmaps[i].dec;
    copy.flags &= ~VK_IMAGE_CREATE_BLOCK_TEXEL_VIEW_COMPATIBLE_BIT;
    return fn( pd, &copy, out );
}
static VkResult VKAPI_CALL hook_GetImgFmt2( VkPhysicalDevice pd, const VkPhysicalDeviceImageFormatInfo2 *info, VkImageFormatProperties2 *out )
{ return imgfmt2( R.GetImgFmt2, pd, info, out ); }
static VkResult VKAPI_CALL hook_GetImgFmt2KHR( VkPhysicalDevice pd, const VkPhysicalDeviceImageFormatInfo2 *info, VkImageFormatProperties2 *out )
{ return imgfmt2( R.GetImgFmt2KHR, pd, info, out ); }

/* ---- instance / device ---------------------------------------------------- */

static VkResult VKAPI_CALL hook_CreateInstance( const VkInstanceCreateInfo *ci, const VkAllocationCallbacks *a, VkInstance *inst )
{
    VkResult res = R.CreateInstance( ci, a, inst );
    if (res == VK_SUCCESS)
    {
        g_instance = *inst;
        load_instance_fns( *inst );
    }
    return res;
}

static uint32_t pick_mem_type( VkPhysicalDevice pd )
{
    VkPhysicalDeviceMemoryProperties mp;
    uint32_t i;
    if (!R.GetMemProps) return ~0u;
    R.GetMemProps( pd, &mp );
    for (i = 0; i < mp.memoryTypeCount; i++)
    {
        const VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        if ((mp.memoryTypes[i].propertyFlags & want) == want) return i;
    }
    return ~0u;
}

static VkResult VKAPI_CALL hook_CreateDevice( VkPhysicalDevice pd, const VkDeviceCreateInfo *ci, const VkAllocationCallbacks *a, VkDevice *dev )
{
    uint32_t mask = emul_mask_for( pd );
    const VkPhysicalDeviceFeatures *orig1 = ci->pEnabledFeatures;   /* points into the application's memory: never written */
    VkPhysicalDeviceFeatures local1;
    VkPhysicalDeviceFeatures2 *feat2 = NULL;
    VkBaseOutStructure *n;
    int was2 = 0;
    VkResult res;

    if (mask)
    {
        if (orig1 && orig1->textureCompressionBC)
        {
            local1 = *orig1;
            local1.textureCompressionBC = VK_FALSE;
            ((VkDeviceCreateInfo *)ci)->pEnabledFeatures = &local1;   /* the struct itself is the thunk's copy */
        }
        for (n = (VkBaseOutStructure *)ci->pNext; n; n = n->pNext)
            if (n->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2) { feat2 = (VkPhysicalDeviceFeatures2 *)n; break; }
        if (feat2 && feat2->features.textureCompressionBC) { was2 = 1; feat2->features.textureCompressionBC = VK_FALSE; }
    }
    res = R.CreateDevice( pd, ci, a, dev );
    ((VkDeviceCreateInfo *)ci)->pEnabledFeatures = orig1;
    if (feat2 && was2) feat2->features.textureCompressionBC = VK_TRUE;
    if (res == VK_SUCCESS)
    {
        struct dev_ent *d;
        load_device_fns( *dev );
        pthread_mutex_lock( &g_mu );
        if ((d = tbl_add( &t_dev, KEY( *dev ), sizeof(*d) )))
        {
            d->pd = pd;
            d->emul_mask = mask;
            d->mem_type = mask ? pick_mem_type( pd ) : ~0u;
        }
        pthread_mutex_unlock( &g_mu );
        if (mask) LOG( "device %p: BC emulation on (shadow memory type %u)\n", (void *)*dev, d ? d->mem_type : ~0u );
    }
    return res;
}

#define CHUNK_MIN (64ull << 20)
#define SHADOW_ALIGN 256
static VkDeviceSize g_cap = 1024ull << 20;     /* env.MADEIRA_VK_BC_SHADOW_MB */

static void chunk_free( struct dev_ent *d, struct chunk *c )
{
    if (R.DestroyBuffer) R.DestroyBuffer( (VkDevice)(uintptr_t)d->hdr.key, c->buf, NULL );
    if (R.FreeMemory) R.FreeMemory( (VkDevice)(uintptr_t)d->hdr.key, c->mem, NULL );   /* freeing unmaps */
    d->total -= c->size;
    d->blocked = 0;
    free( c );
}

static void VKAPI_CALL hook_DestroyDevice( VkDevice dev, const VkAllocationCallbacks *a )
{
    struct dev_ent *d;
    pthread_mutex_lock( &g_mu );
    if ((d = tbl_find( &t_dev, KEY( dev ) )))
    {
        struct chunk *c;
        while ((c = d->chunks)) { d->chunks = c->next; chunk_free( d, c ); }
    }
    tbl_del( &t_dev, KEY( dev ) );
    pthread_mutex_unlock( &g_mu );
    R.DestroyDevice( dev, a );
}

/* ---- memory and buffer bookkeeping ----------------------------------------- */

static VkResult VKAPI_CALL hook_AllocateMemory( VkDevice dev, const VkMemoryAllocateInfo *ai, const VkAllocationCallbacks *a, VkDeviceMemory *mem )
{
    VkResult res = R.AllocateMemory( dev, ai, a, mem );
    if (res == VK_SUCCESS)
    {
        struct mem_ent *m;
        pthread_mutex_lock( &g_mu );
        if ((m = tbl_add( &t_mem, KEY( *mem ), sizeof(*m) ))) m->dev = dev;
        pthread_mutex_unlock( &g_mu );
    }
    return res;
}
static void VKAPI_CALL hook_FreeMemory( VkDevice dev, VkDeviceMemory mem, const VkAllocationCallbacks *a )
{
    pthread_mutex_lock( &g_mu );
    tbl_del( &t_mem, KEY( mem ) );
    pthread_mutex_unlock( &g_mu );
    R.FreeMemory( dev, mem, a );
}

static void note_map( VkDeviceMemory mem, void *ptr, VkDeviceSize off )
{
    struct mem_ent *m;
    pthread_mutex_lock( &g_mu );
    if ((m = tbl_find( &t_mem, KEY( mem ) ))) { m->mapped = ptr; m->mapoff = off; }
    pthread_mutex_unlock( &g_mu );
}
static VkResult VKAPI_CALL hook_MapMemory( VkDevice dev, VkDeviceMemory mem, VkDeviceSize off, VkDeviceSize size, VkMemoryMapFlags fl, void **pp )
{
    VkResult res = R.MapMemory( dev, mem, off, size, fl, pp );
    if (res == VK_SUCCESS) note_map( mem, *pp, off );
    return res;
}
static VkResult VKAPI_CALL hook_MapMemory2( VkDevice dev, const VkMemoryMapInfoKHR *info, void **pp )
{
    VkResult res = R.MapMemory2( dev, info, pp );
    if (res == VK_SUCCESS) note_map( info->memory, *pp, info->offset );
    return res;
}
static VkResult VKAPI_CALL hook_MapMemory2KHR( VkDevice dev, const VkMemoryMapInfoKHR *info, void **pp )
{
    VkResult res = R.MapMemory2KHR( dev, info, pp );
    if (res == VK_SUCCESS) note_map( info->memory, *pp, info->offset );
    return res;
}
static void VKAPI_CALL hook_UnmapMemory( VkDevice dev, VkDeviceMemory mem )
{
    note_map( mem, NULL, 0 );
    R.UnmapMemory( dev, mem );
}
static VkResult VKAPI_CALL hook_UnmapMemory2( VkDevice dev, const VkMemoryUnmapInfoKHR *info )
{
    note_map( info->memory, NULL, 0 );
    return R.UnmapMemory2( dev, info );
}
static VkResult VKAPI_CALL hook_UnmapMemory2KHR( VkDevice dev, const VkMemoryUnmapInfoKHR *info )
{
    note_map( info->memory, NULL, 0 );
    return R.UnmapMemory2KHR( dev, info );
}

static void note_bind( VkBuffer buf, VkDeviceMemory mem, VkDeviceSize off )
{
    struct buf_ent *b;
    pthread_mutex_lock( &g_mu );
    if ((b = tbl_add( &t_buf, KEY( buf ), sizeof(*b) ))) { b->mem = mem; b->off = off; }
    pthread_mutex_unlock( &g_mu );
}
static VkResult VKAPI_CALL hook_BindBufferMemory( VkDevice dev, VkBuffer buf, VkDeviceMemory mem, VkDeviceSize off )
{
    VkResult res = R.BindBufferMemory( dev, buf, mem, off );
    if (res == VK_SUCCESS) note_bind( buf, mem, off );
    return res;
}
static VkResult VKAPI_CALL hook_BindBufferMemory2( VkDevice dev, uint32_t n, const VkBindBufferMemoryInfo *infos )
{
    VkResult res = R.BindBufferMemory2( dev, n, infos );
    uint32_t i;
    if (res == VK_SUCCESS) for (i = 0; i < n; i++) note_bind( infos[i].buffer, infos[i].memory, infos[i].memoryOffset );
    return res;
}
static VkResult VKAPI_CALL hook_BindBufferMemory2KHR( VkDevice dev, uint32_t n, const VkBindBufferMemoryInfo *infos )
{
    VkResult res = R.BindBufferMemory2KHR( dev, n, infos );
    uint32_t i;
    if (res == VK_SUCCESS) for (i = 0; i < n; i++) note_bind( infos[i].buffer, infos[i].memory, infos[i].memoryOffset );
    return res;
}
static void VKAPI_CALL hook_DestroyBuffer( VkDevice dev, VkBuffer buf, const VkAllocationCallbacks *a )
{
    pthread_mutex_lock( &g_mu );
    tbl_del( &t_buf, KEY( buf ) );
    pthread_mutex_unlock( &g_mu );
    R.DestroyBuffer( dev, buf, a );
}

/* ---- images ---------------------------------------------------------------- */

static uint32_t dev_mask( VkDevice dev )
{
    struct dev_ent *d;
    uint32_t m = 0;
    pthread_mutex_lock( &g_mu );
    if ((d = tbl_find( &t_dev, KEY( dev ) ))) m = d->emul_mask;
    pthread_mutex_unlock( &g_mu );
    return m;
}

static int fmt_emulated( VkDevice dev, VkFormat f )
{
    int i = map_index( f );
    return i >= 0 && (dev_mask( dev ) & (1u << i)) ? i : -1;
}

/* Point a VkImageFormatListCreateInfo (the thunk's copy of the struct) at a private array with the BC
 * entries swapped. The application's own array (possibly read-only memory) is never written. */
static VkFormat *swap_format_list( VkDevice dev, const VkImageCreateInfo *ci, VkImageFormatListCreateInfo **listp,
                                   const VkFormat **origp )
{
    const VkBaseInStructure *n;
    for (n = ci->pNext; n; n = n->pNext)
        if (n->sType == VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO)
        {
            VkImageFormatListCreateInfo *l = (VkImageFormatListCreateInfo *)n;
            VkFormat *priv;
            uint32_t i;
            if (!l->viewFormatCount || !(priv = malloc( l->viewFormatCount * sizeof(*priv) ))) return NULL;
            for (i = 0; i < l->viewFormatCount; i++)
            {
                int k = fmt_emulated( dev, l->pViewFormats[i] );
                priv[i] = k >= 0 ? bcmaps[k].dec : l->pViewFormats[i];
            }
            *listp = l;
            *origp = l->pViewFormats;
            l->pViewFormats = priv;
            return priv;
        }
    return NULL;
}

static VkResult VKAPI_CALL hook_CreateImage( VkDevice dev, const VkImageCreateInfo *ci, const VkAllocationCallbacks *a, VkImage *img )
{
    int k = fmt_emulated( dev, ci->format );
    VkImageCreateInfo copy;
    VkImageFormatListCreateInfo *list = NULL;
    VkFormat *saved;
    const VkFormat *orig_list = NULL;
    VkResult res;
    static int logged[24];

    if (k < 0 && !(ci->pNext && dev_mask( dev ))) return R.CreateImage( dev, ci, a, img );
    saved = swap_format_list( dev, ci, &list, &orig_list );
    if (k < 0)
    {
        res = R.CreateImage( dev, ci, a, img );
        goto done;
    }
    copy = *ci;
    copy.format = bcmaps[k].dec;
    copy.flags &= ~VK_IMAGE_CREATE_BLOCK_TEXEL_VIEW_COMPATIBLE_BIT;
    copy.usage |= VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    res = R.CreateImage( dev, &copy, a, img );
    if (res == VK_SUCCESS)
    {
        struct img_ent *e;
        pthread_mutex_lock( &g_mu );
        if ((e = tbl_add( &t_img, KEY( *img ), sizeof(*e) )))
        {
            e->idx = k; e->layers = ci->arrayLayers; e->mips = ci->mipLevels; e->depth = ci->extent.depth; e->dev = dev;
        }
        pthread_mutex_unlock( &g_mu );
        if (!logged[k]++)
            LOG( "first BC image: format %d -> %d, %ux%u, %u mips, %u layers\n", (int)ci->format, (int)bcmaps[k].dec,
                 ci->extent.width, ci->extent.height, ci->mipLevels, ci->arrayLayers );
    }
done:
    if (saved)
    {
        list->pViewFormats = orig_list;
        free( saved );
    }
    return res;
}

static void VKAPI_CALL hook_DestroyImage( VkDevice dev, VkImage img, const VkAllocationCallbacks *a )
{
    pthread_mutex_lock( &g_mu );
    tbl_del( &t_img, KEY( img ) );
    pthread_mutex_unlock( &g_mu );
    R.DestroyImage( dev, img, a );
}

static VkResult VKAPI_CALL hook_CreateImageView( VkDevice dev, const VkImageViewCreateInfo *ci, const VkAllocationCallbacks *a, VkImageView *view )
{
    int k = fmt_emulated( dev, ci->format );
    VkImageViewCreateInfo copy;
    if (k < 0) return R.CreateImageView( dev, ci, a, view );
    copy = *ci;
    copy.format = bcmaps[k].dec;
    if (bcmaps[k].rgb)      /* BC1_RGB has no alpha: whatever reads the A channel gets 1 */
    {
        if (copy.components.a == VK_COMPONENT_SWIZZLE_IDENTITY) copy.components.a = VK_COMPONENT_SWIZZLE_ONE;
        if (copy.components.r == VK_COMPONENT_SWIZZLE_A) copy.components.r = VK_COMPONENT_SWIZZLE_ONE;
        if (copy.components.g == VK_COMPONENT_SWIZZLE_A) copy.components.g = VK_COMPONENT_SWIZZLE_ONE;
        if (copy.components.b == VK_COMPONENT_SWIZZLE_A) copy.components.b = VK_COMPONENT_SWIZZLE_ONE;
        if (copy.components.a == VK_COMPONENT_SWIZZLE_A) copy.components.a = VK_COMPONENT_SWIZZLE_ONE;
    }
    return R.CreateImageView( dev, &copy, a, view );
}

static void devimgmemreq( PFN_vkGetDeviceImageMemoryRequirements fn, VkDevice dev, const VkDeviceImageMemoryRequirements *info, VkMemoryRequirements2 *out )
{
    int k = info->pCreateInfo ? fmt_emulated( dev, info->pCreateInfo->format ) : -1;
    if (k < 0) { fn( dev, info, out ); return; }
    {
        VkDeviceImageMemoryRequirements ic = *info;
        VkImageCreateInfo cc = *info->pCreateInfo;
        cc.format = bcmaps[k].dec;
        cc.flags &= ~VK_IMAGE_CREATE_BLOCK_TEXEL_VIEW_COMPATIBLE_BIT;
        cc.usage |= VK_IMAGE_USAGE_TRANSFER_DST_BIT;
        ic.pCreateInfo = &cc;
        fn( dev, &ic, out );
    }
}
static void VKAPI_CALL hook_GetDevImgMemReq( VkDevice dev, const VkDeviceImageMemoryRequirements *i, VkMemoryRequirements2 *o ) { devimgmemreq( R.GetDevImgMemReq, dev, i, o ); }
static void VKAPI_CALL hook_GetDevImgMemReqKHR( VkDevice dev, const VkDeviceImageMemoryRequirements *i, VkMemoryRequirements2 *o ) { devimgmemreq( R.GetDevImgMemReqKHR, dev, i, o ); }

/* ---- command buffers and shadow copies -------------------------------------- */

/* Drop one job's reference on its chunk; a retired chunk with no jobs left is freed. */
static void chunk_unref_locked( VkDevice dev, struct chunk *ck )
{
    struct dev_ent *d;
    struct chunk **p;
    if (--ck->refs != 0 || ck->current) return;
    if (!(d = tbl_find( &t_dev, KEY( dev ) ))) return;
    for (p = &d->chunks; *p && *p != ck; p = &(*p)->next) ;
    if (*p) *p = ck->next;
    chunk_free( d, ck );
}

static void jobs_release_locked( struct cmd_ent *c )
{
    size_t i;
    for (i = 0; i < c->n; i++)
        if (c->jobs[i].ck) chunk_unref_locked( c->jobs[i].dev, c->jobs[i].ck );
    c->n = 0;
}

/* Over the shadow-memory cap. The GPU wait runs WITHOUT g_mu (another thread's submit may be what a
 * submitted command buffer's fence/semaphore needs): mark what was submitted before the wait, wait, then
 * give back the shadow data of those ONE_TIME_SUBMIT command buffers (they cannot be submitted again). */
static void ensure_room( VkDevice dev, VkDeviceSize need )
{
    struct dev_ent *d;
    size_t b, i, marked = 0, freed = 0;
    struct chunk *c;

    pthread_mutex_lock( &g_mu );
    if (!(d = tbl_find( &t_dev, KEY( dev ) )) || d->blocked || !R.DeviceWaitIdle || d->total + need <= g_cap)
        goto out;
    for (c = d->chunks; c; c = c->next)        /* the current chunk may already have room */
        if (c->current && c->used + need + SHADOW_ALIGN <= c->size) goto out;
    for (b = 0; b < NB; b++)
    {
        struct node *n;
        for (n = t_cmd.b[b]; n; n = n->next)
        {
            struct cmd_ent *ce = (struct cmd_ent *)n;
            if (ce->dev != dev || !ce->one_time) continue;
            for (i = 0; i < ce->n; i++)
                if (ce->jobs[i].submitted && ce->jobs[i].ck) { ce->jobs[i].pre_wait = 1; marked++; }
        }
    }
    if (!marked) { d->blocked = 1; goto out; }
    pthread_mutex_unlock( &g_mu );
    R.DeviceWaitIdle( dev );
    pthread_mutex_lock( &g_mu );
    for (b = 0; b < NB; b++)
    {
        struct node *n;
        for (n = t_cmd.b[b]; n; n = n->next)
        {
            struct cmd_ent *ce = (struct cmd_ent *)n;
            if (ce->dev != dev) continue;
            for (i = 0; i < ce->n; i++)
                if (ce->jobs[i].pre_wait && ce->jobs[i].ck)
                {
                    chunk_unref_locked( dev, ce->jobs[i].ck );
                    ce->jobs[i].ck = NULL;
                    freed++;
                }
        }
    }
    if ((d = tbl_find( &t_dev, KEY( dev ) )))
    {
        if (!freed) d->blocked = 1;
        LOG( "shadow memory over the %llu MB cap: reclaimed %zu finished uploads\n", (unsigned long long)(g_cap >> 20), freed );
    }
out:
    pthread_mutex_unlock( &g_mu );
}

static VkResult VKAPI_CALL hook_AllocCmd( VkDevice dev, const VkCommandBufferAllocateInfo *ai, VkCommandBuffer *cbs )
{
    VkResult res = R.AllocCmd( dev, ai, cbs );
    if (res == VK_SUCCESS && dev_mask( dev ))
    {
        uint32_t i;
        pthread_mutex_lock( &g_mu );
        for (i = 0; i < ai->commandBufferCount; i++)
        {
            struct cmd_ent *c = tbl_add( &t_cmd, KEY( cbs[i] ), sizeof(*c) );
            if (c) { c->dev = dev; c->pool = ai->commandPool; }
        }
        pthread_mutex_unlock( &g_mu );
    }
    return res;
}

static void cmd_forget_locked( VkCommandBuffer cb, int erase )
{
    struct cmd_ent *c = tbl_find( &t_cmd, KEY( cb ) );
    if (!c) return;
    jobs_release_locked( c );
    c->nsec = 0;
    if (erase) { free( c->jobs ); free( c->secs ); tbl_del( &t_cmd, KEY( cb ) ); }
}

static void VKAPI_CALL hook_FreeCmd( VkDevice dev, VkCommandPool pool, uint32_t n, const VkCommandBuffer *cbs )
{
    uint32_t i;
    pthread_mutex_lock( &g_mu );
    for (i = 0; i < n; i++) cmd_forget_locked( cbs[i], 1 );
    pthread_mutex_unlock( &g_mu );
    R.FreeCmd( dev, pool, n, cbs );
}
static VkResult VKAPI_CALL hook_ResetCmd( VkCommandBuffer cb, VkCommandBufferResetFlags f )
{
    pthread_mutex_lock( &g_mu );
    cmd_forget_locked( cb, 0 );
    pthread_mutex_unlock( &g_mu );
    return R.ResetCmd( cb, f );
}
static VkResult VKAPI_CALL hook_BeginCmd( VkCommandBuffer cb, const VkCommandBufferBeginInfo *bi )
{
    pthread_mutex_lock( &g_mu );
    cmd_forget_locked( cb, 0 );          /* vkBegin on a recorded buffer resets it */
    {
        struct cmd_ent *c = tbl_find( &t_cmd, KEY( cb ) );
        if (c) c->one_time = bi && (bi->flags & VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT) ? 1 : 0;
    }
    pthread_mutex_unlock( &g_mu );
    return R.BeginCmd( cb, bi );
}

static void pool_forget( VkCommandPool pool, int erase )
{
    size_t b;
    pthread_mutex_lock( &g_mu );
    for (b = 0; b < NB; b++)
    {
        struct node *n = t_cmd.b[b], *next;
        for (; n; n = next)
        {
            struct cmd_ent *c = (struct cmd_ent *)n;
            next = n->next;
            if (c->pool != pool) continue;
            jobs_release_locked( c );
            c->nsec = 0;
            if (erase) { free( c->jobs ); free( c->secs ); tbl_del( &t_cmd, n->key ); }
        }
    }
    pthread_mutex_unlock( &g_mu );
}
static VkResult VKAPI_CALL hook_ResetPool( VkDevice dev, VkCommandPool pool, VkCommandPoolResetFlags f )
{
    pool_forget( pool, 0 );
    return R.ResetPool( dev, pool, f );
}
static void VKAPI_CALL hook_DestroyPool( VkDevice dev, VkCommandPool pool, const VkAllocationCallbacks *a )
{
    pool_forget( pool, 1 );
    R.DestroyPool( dev, pool, a );
}


/* Take `bytes` of shadow memory for device `dev`; returns the chunk (refs taken)
 * and the buffer offset. Called with g_mu held. */
static struct chunk *shadow_alloc_locked( VkDevice dev, VkDeviceSize bytes, VkDeviceSize *off )
{
    struct dev_ent *d = tbl_find( &t_dev, KEY( dev ) );
    struct chunk *c;
    VkBufferCreateInfo bi = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO };
    VkMemoryRequirements req;
    VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO };
    VkDeviceSize size;
    void *ptr = NULL;


    if (!d || d->mem_type == ~0u) return NULL;
    for (c = d->chunks; c; c = c->next)
        if (c->current)
        {
            VkDeviceSize at = (c->used + SHADOW_ALIGN - 1) & ~(VkDeviceSize)(SHADOW_ALIGN - 1);
            if (at + bytes <= c->size) { c->used = at + bytes; c->refs++; *off = at; return c; }
            c->current = 0;                       /* full: retire it */
            if (c->refs == 0)
            {
                struct chunk **p = &d->chunks;
                while (*p != c) p = &(*p)->next;
                *p = c->next;
                chunk_free( d, c );
            }
            break;
        }
    {
        VkDeviceSize cmin = g_cap / 4 < CHUNK_MIN ? g_cap / 4 : CHUNK_MIN;
        size = bytes > cmin ? bytes : cmin;
    }
    if (d->total + size > g_cap)
    {
        static int once;
        if (!once++) LOG( "shadow memory cap (%llu MB) reached and nothing to reclaim: an upload is skipped\n", (unsigned long long)(g_cap >> 20) );
        return NULL;
    }
    if (!(c = calloc( 1, sizeof(*c) ))) return NULL;
    bi.size = size;
    bi.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
    bi.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    if (R.CreateBuffer( dev, &bi, NULL, &c->buf ) != VK_SUCCESS) { free( c ); return NULL; }
    R.GetBufMemReq( dev, c->buf, &req );
    if (!(req.memoryTypeBits & (1u << d->mem_type))) { R.DestroyBuffer( dev, c->buf, NULL ); free( c ); return NULL; }
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = d->mem_type;
    if (R.AllocateMemory( dev, &ai, NULL, &c->mem ) != VK_SUCCESS) { R.DestroyBuffer( dev, c->buf, NULL ); free( c ); return NULL; }
    if (R.BindBufferMemory( dev, c->buf, c->mem, 0 ) != VK_SUCCESS ||
        R.MapMemory( dev, c->mem, 0, VK_WHOLE_SIZE, 0, &ptr ) != VK_SUCCESS)
    {
        R.DestroyBuffer( dev, c->buf, NULL ); R.FreeMemory( dev, c->mem, NULL ); free( c ); return NULL;
    }
    c->map = ptr;
    d->total += size;
    c->size = size;
    c->used = bytes;
    c->refs = 1;
    c->current = 1;
    c->next = d->chunks;
    d->chunks = c;
    *off = 0;
    LOG( "shadow chunk of %llu MB for device %p\n", (unsigned long long)(size >> 20), (void *)dev );
    return c;
}

static int job_push_locked( struct cmd_ent *c, const struct job *j )
{
    if (c->n == c->cap)
    {
        size_t nc = c->cap ? c->cap * 2 : 16;
        struct job *nj = realloc( c->jobs, nc * sizeof(*nj) );
        if (!nj) return 0;
        c->jobs = nj;
        c->cap = nc;
    }
    c->jobs[c->n++] = *j;
    return 1;
}

/* One buffer->image region of an emulated image. On success `out` is the region
 * rewritten to read decoded texels from the shadow chunk buffer. */
struct region_in
{
    VkDeviceSize buffer_offset;
    uint32_t row_length, image_height;
    VkImageSubresourceLayers sub;
    VkExtent3D extent;
};

static int plan_region_locked( struct cmd_ent *c, struct img_ent *im, struct buf_ent *bu, const struct region_in *r,
                               VkBuffer *shadow_buf, VkDeviceSize *shadow_off )
{
    const struct bcmap *m = &bcmaps[im->idx];
    uint32_t layers = r->sub.layerCount == VK_REMAINING_ARRAY_LAYERS ? im->layers - r->sub.baseArrayLayer : r->sub.layerCount;
    uint32_t row = r->row_length ? r->row_length : r->extent.width;
    uint32_t ih = r->image_height ? r->image_height : r->extent.height;
    struct job j;
    struct chunk *ck;
    VkDeviceSize off, total;

    memset( &j, 0, sizeof j );
    j.src_pitch = (size_t)((row + 3) / 4) * m->block_bytes;
    j.src_slice = (size_t)((ih + 3) / 4) * j.src_pitch;
    j.dst_slice = (size_t)r->extent.width * m->texel_bytes * r->extent.height;
    j.w = r->extent.width; j.h = r->extent.height; j.depth = r->extent.depth ? r->extent.depth : 1; j.layers = layers;
    j.kind = m->kind;
    j.dev = c->dev;
    j.mem = bu->mem;
    j.src_off = bu->off + r->buffer_offset;
    total = (VkDeviceSize)j.dst_slice * j.depth * layers;
    if (!total || !(ck = shadow_alloc_locked( c->dev, total, &off ))) return 0;
    j.ck = ck;
    j.dst_off = off;
    if (!job_push_locked( c, &j )) { ck->refs--; return 0; }
    *shadow_buf = ck->buf;
    *shadow_off = off;
    return 1;
}

static int resolve_locked( VkCommandBuffer cb, VkImage img, VkBuffer buf, struct cmd_ent **c, struct img_ent **im, struct buf_ent **bu )
{
    *im = tbl_find( &t_img, KEY( img ) );
    if (!*im) return 0;                         /* not an emulated image */
    *c = tbl_find( &t_cmd, KEY( cb ) );
    *bu = tbl_find( &t_buf, KEY( buf ) );
    return 1;
}

/* Shadow bytes a set of regions will need, so the cap can be enforced before g_mu is taken for planning. */
static VkDeviceSize regions_need( struct img_ent *im, VkExtent3D ext, uint32_t layer_count )
{
    const struct bcmap *m = &bcmaps[im->idx];
    uint32_t layers = layer_count == VK_REMAINING_ARRAY_LAYERS ? im->layers : layer_count;
    return ((VkDeviceSize)ext.width * m->texel_bytes * ext.height * (ext.depth ? ext.depth : 1) * layers) + SHADOW_ALIGN;
}

static void VKAPI_CALL hook_CopyB2I( VkCommandBuffer cb, VkBuffer buf, VkImage img, VkImageLayout layout, uint32_t n, const VkBufferImageCopy *regs )
{
    struct cmd_ent *c; struct img_ent *im; struct buf_ent *bu;
    VkBufferImageCopy *out = NULL;
    VkBuffer *bufs = NULL;
    uint32_t i, kept = 0;
    int emul;
    VkDevice room_dev = NULL;
    VkDeviceSize room_need = 0;

    pthread_mutex_lock( &g_mu );
    if (resolve_locked( cb, img, buf, &c, &im, &bu ) && c)
    {
        room_dev = c->dev;
        for (i = 0; i < n; i++) room_need += regions_need( im, regs[i].imageExtent, regs[i].imageSubresource.layerCount );
    }
    pthread_mutex_unlock( &g_mu );
    if (room_dev) ensure_room( room_dev, room_need );

    pthread_mutex_lock( &g_mu );
    emul = resolve_locked( cb, img, buf, &c, &im, &bu );
    if (emul && c && bu && n && (out = malloc( n * sizeof(*out) )) && (bufs = malloc( n * sizeof(*bufs) )))
    {
        for (i = 0; i < n; i++)
        {
            struct region_in r = { regs[i].bufferOffset, regs[i].bufferRowLength, regs[i].bufferImageHeight,
                                   regs[i].imageSubresource, regs[i].imageExtent };
            VkDeviceSize so;
            VkBuffer sb;
            if (!plan_region_locked( c, im, bu, &r, &sb, &so )) { LOG( "region %u of a BC copy skipped (no shadow memory)\n", i ); continue; }
            out[kept] = regs[i];
            out[kept].bufferOffset = so;
            out[kept].bufferRowLength = 0;
            out[kept].bufferImageHeight = 0;
            bufs[kept++] = sb;
        }
    }
    pthread_mutex_unlock( &g_mu );
    if (!emul) { R.CopyB2I( cb, buf, img, layout, n, regs ); return; }
    if (!out || !bufs || !kept)
    {
        static int once;
        if (!once++) LOG( "BC copy dropped: command buffer or staging buffer unknown to the emulation\n" );
    }
    else
    {
        /* regions can sit in two chunks (the first filled up): one call per run of the same buffer */
        for (i = 0; i < kept;)
        {
            uint32_t j = i + 1;
            while (j < kept && bufs[j] == bufs[i]) j++;
            R.CopyB2I( cb, bufs[i], img, layout, j - i, out + i );
            i = j;
        }
    }
    free( out );
    free( bufs );
}

static void copyb2i2( PFN_vkCmdCopyBufferToImage2 fn, VkCommandBuffer cb, const VkCopyBufferToImageInfo2 *info )
{
    struct cmd_ent *c; struct img_ent *im; struct buf_ent *bu;
    VkBufferImageCopy2 *out = NULL;
    VkBuffer *bufs = NULL;
    VkCopyBufferToImageInfo2 ni;
    uint32_t i, kept = 0;
    int emul;
    VkDevice room_dev = NULL;
    VkDeviceSize room_need = 0;

    pthread_mutex_lock( &g_mu );
    if (resolve_locked( cb, info->dstImage, info->srcBuffer, &c, &im, &bu ) && c)
    {
        room_dev = c->dev;
        for (i = 0; i < info->regionCount; i++)
            room_need += regions_need( im, info->pRegions[i].imageExtent, info->pRegions[i].imageSubresource.layerCount );
    }
    pthread_mutex_unlock( &g_mu );
    if (room_dev) ensure_room( room_dev, room_need );

    pthread_mutex_lock( &g_mu );
    emul = resolve_locked( cb, info->dstImage, info->srcBuffer, &c, &im, &bu );
    if (emul && c && bu && info->regionCount && (out = malloc( info->regionCount * sizeof(*out) )) &&
        (bufs = malloc( info->regionCount * sizeof(*bufs) )))
    {
        for (i = 0; i < info->regionCount; i++)
        {
            const VkBufferImageCopy2 *s = &info->pRegions[i];
            struct region_in r = { s->bufferOffset, s->bufferRowLength, s->bufferImageHeight, s->imageSubresource, s->imageExtent };
            VkDeviceSize so;
            VkBuffer sb;
            if (!plan_region_locked( c, im, bu, &r, &sb, &so )) continue;
            out[kept] = *s;
            out[kept].bufferOffset = so;
            out[kept].bufferRowLength = 0;
            out[kept].bufferImageHeight = 0;
            bufs[kept++] = sb;
        }
    }
    pthread_mutex_unlock( &g_mu );
    if (!emul) { fn( cb, info ); return; }
    if (out && bufs && kept)
        for (i = 0; i < kept;)
        {
            uint32_t j = i + 1;
            while (j < kept && bufs[j] == bufs[i]) j++;
            ni = *info;
            ni.srcBuffer = bufs[i];
            ni.regionCount = j - i;
            ni.pRegions = out + i;
            fn( cb, &ni );
            i = j;
        }
    free( out );
    free( bufs );
}
static void VKAPI_CALL hook_CopyB2I2( VkCommandBuffer cb, const VkCopyBufferToImageInfo2 *i ) { copyb2i2( R.CopyB2I2, cb, i ); }
static void VKAPI_CALL hook_CopyB2I2KHR( VkCommandBuffer cb, const VkCopyBufferToImageInfo2 *i ) { copyb2i2( R.CopyB2I2KHR, cb, i ); }

/* ---- decode at submit time --------------------------------------------------- */

static void VKAPI_CALL hook_ExecCmds( VkCommandBuffer cb, uint32_t n, const VkCommandBuffer *secs )
{
    struct cmd_ent *c;
    uint32_t i;
    pthread_mutex_lock( &g_mu );
    if ((c = tbl_find( &t_cmd, KEY( cb ) )))
        for (i = 0; i < n; i++)
        {
            if (c->nsec == c->capsec)
            {
                size_t nc = c->capsec ? c->capsec * 2 : 8;
                VkCommandBuffer *ns = realloc( c->secs, nc * sizeof(*ns) );
                if (!ns) break;
                c->secs = ns;
                c->capsec = nc;
            }
            c->secs[c->nsec++] = secs[i];
        }
    pthread_mutex_unlock( &g_mu );
    R.ExecCmds( cb, n, secs );
}

static uint64_t now_us( void )
{
    struct timespec ts;
    clock_gettime( CLOCK_MONOTONIC, &ts );
    return (uint64_t)ts.tv_sec * 1000000u + ts.tv_nsec / 1000;
}

static void run_job( const struct job *j )
{
    const uint8_t *base;
    void *tmp = NULL;
    struct mem_ent *m;
    uint32_t l, z;
    int temp_map = 0;

    if (!j->ck) return;                 /* shadow data was reclaimed */

    pthread_mutex_lock( &g_mu );
    m = tbl_find( &t_mem, KEY( j->mem ) );
    base = m && m->mapped ? (const uint8_t *)m->mapped - m->mapoff : NULL;
    pthread_mutex_unlock( &g_mu );
    if (!base)
    {
        if (R.MapMemory( j->dev, j->mem, 0, VK_WHOLE_SIZE, 0, &tmp ) != VK_SUCCESS)
        {
            static int once;
            if (!once++) LOG( "cannot map the staging memory of a BC upload: texture stays blank\n" );
            return;
        }
        base = tmp;
        temp_map = 1;
    }
    for (l = 0; l < j->layers; l++)
        for (z = 0; z < j->depth; z++)
        {
            size_t idx = (size_t)l * j->depth + z;
            decode_image( base + j->src_off + idx * j->src_slice, j->src_pitch,
                          j->ck->map + j->dst_off + idx * j->dst_slice, j->w, j->h, j->kind );
        }
    if (temp_map) R.UnmapMemory( j->dev, j->mem );
}

static void mark_submitted( VkCommandBuffer cb )
{
    struct cmd_ent *c;
    size_t i, k;
    pthread_mutex_lock( &g_mu );
    if ((c = tbl_find( &t_cmd, KEY( cb ) )))
    {
        for (i = 0; i < c->n; i++) c->jobs[i].submitted = 1;
        for (k = 0; k < c->nsec; k++)
        {
            struct cmd_ent *s2 = tbl_find( &t_cmd, KEY( c->secs[k] ) );
            if (s2) for (i = 0; i < s2->n; i++) s2->jobs[i].submitted = 1;
        }
    }
    pthread_mutex_unlock( &g_mu );
}

static void run_cmd_jobs( VkCommandBuffer cb )
{
    static unsigned long long total_jobs, total_us, last_report;
    struct job *copy = NULL;
    size_t n = 0, i, k;
    uint64_t t0;

    pthread_mutex_lock( &g_mu );
    {
        struct cmd_ent *c = tbl_find( &t_cmd, KEY( cb ) );
        size_t total = c ? c->n : 0;
        if (c) for (k = 0; k < c->nsec; k++) { struct cmd_ent *s2 = tbl_find( &t_cmd, KEY( c->secs[k] ) ); if (s2) total += s2->n; }
        if (total && (copy = malloc( total * sizeof(*copy) )))
        {
            memcpy( copy, c->jobs, c->n * sizeof(*copy) );
            n = c->n;
            for (k = 0; k < c->nsec; k++)
            {
                struct cmd_ent *s2 = tbl_find( &t_cmd, KEY( c->secs[k] ) );
                if (s2 && s2->n) { memcpy( copy + n, s2->jobs, s2->n * sizeof(*copy) ); n += s2->n; }
            }
        }
    }
    pthread_mutex_unlock( &g_mu );
    if (!n) { free( copy ); return; }
    t0 = now_us();
    for (i = 0; i < n; i++) run_job( &copy[i] );
    free( copy );
    total_jobs += n;
    total_us += now_us() - t0;
    if (total_jobs - last_report >= 500)
    {
        last_report = total_jobs;
        LOG( "decoded %llu BC regions so far, %llu ms in the decoder\n", total_jobs, total_us / 1000 );
    }
}

static VkResult VKAPI_CALL hook_QueueSubmit( VkQueue q, uint32_t n, const VkSubmitInfo *subs, VkFence fence )
{
    uint32_t i, k;
    VkResult res;
    for (i = 0; i < n; i++)
        for (k = 0; k < subs[i].commandBufferCount; k++) run_cmd_jobs( subs[i].pCommandBuffers[k] );
    res = R.QueueSubmit( q, n, subs, fence );
    for (i = 0; i < n; i++)
        for (k = 0; k < subs[i].commandBufferCount; k++) mark_submitted( subs[i].pCommandBuffers[k] );
    return res;
}
static VkResult VKAPI_CALL hook_QueueSubmit2( VkQueue q, uint32_t n, const VkSubmitInfo2 *subs, VkFence fence )
{
    uint32_t i, k;
    VkResult res;
    for (i = 0; i < n; i++)
        for (k = 0; k < subs[i].commandBufferInfoCount; k++) run_cmd_jobs( subs[i].pCommandBufferInfos[k].commandBuffer );
    res = R.QueueSubmit2( q, n, subs, fence );
    for (i = 0; i < n; i++)
        for (k = 0; k < subs[i].commandBufferInfoCount; k++) mark_submitted( subs[i].pCommandBufferInfos[k].commandBuffer );
    return res;
}
static VkResult VKAPI_CALL hook_QueueSubmit2KHR( VkQueue q, uint32_t n, const VkSubmitInfo2 *subs, VkFence fence )
{
    uint32_t i, k;
    VkResult res;
    for (i = 0; i < n; i++)
        for (k = 0; k < subs[i].commandBufferInfoCount; k++) run_cmd_jobs( subs[i].pCommandBufferInfos[k].commandBuffer );
    res = R.QueueSubmit2KHR( q, n, subs, fence );
    for (i = 0; i < n; i++)
        for (k = 0; k < subs[i].commandBufferInfoCount; k++) mark_submitted( subs[i].pCommandBufferInfos[k].commandBuffer );
    return res;
}

/* ---- proc-addr plumbing --------------------------------------------------------- */

struct hook { const char *name; void *fn; void **real; };

static const struct hook hooks[] =
{
    { "vkCreateInstance", hook_CreateInstance, (void **)&R.CreateInstance },
    { "vkGetPhysicalDeviceFeatures", hook_GetFeatures, (void **)&R.GetFeatures },
    { "vkGetPhysicalDeviceFeatures2", hook_GetFeatures2, (void **)&R.GetFeatures2 },
    { "vkGetPhysicalDeviceFeatures2KHR", hook_GetFeatures2KHR, (void **)&R.GetFeatures2KHR },
    { "vkGetPhysicalDeviceFormatProperties", hook_GetFmt, (void **)&R.GetFmt },
    { "vkGetPhysicalDeviceFormatProperties2", hook_GetFmt2, (void **)&R.GetFmt2 },
    { "vkGetPhysicalDeviceFormatProperties2KHR", hook_GetFmt2KHR, (void **)&R.GetFmt2KHR },
    { "vkGetPhysicalDeviceImageFormatProperties", hook_GetImgFmt, (void **)&R.GetImgFmt },
    { "vkGetPhysicalDeviceImageFormatProperties2", hook_GetImgFmt2, (void **)&R.GetImgFmt2 },
    { "vkGetPhysicalDeviceImageFormatProperties2KHR", hook_GetImgFmt2KHR, (void **)&R.GetImgFmt2KHR },
    { "vkCreateDevice", hook_CreateDevice, (void **)&R.CreateDevice },
    { "vkDestroyDevice", hook_DestroyDevice, (void **)&R.DestroyDevice },
    { "vkAllocateMemory", hook_AllocateMemory, (void **)&R.AllocateMemory },
    { "vkFreeMemory", hook_FreeMemory, (void **)&R.FreeMemory },
    { "vkMapMemory", hook_MapMemory, (void **)&R.MapMemory },
    { "vkMapMemory2", hook_MapMemory2, (void **)&R.MapMemory2 },
    { "vkMapMemory2KHR", hook_MapMemory2KHR, (void **)&R.MapMemory2KHR },
    { "vkUnmapMemory", hook_UnmapMemory, (void **)&R.UnmapMemory },
    { "vkUnmapMemory2", hook_UnmapMemory2, (void **)&R.UnmapMemory2 },
    { "vkUnmapMemory2KHR", hook_UnmapMemory2KHR, (void **)&R.UnmapMemory2KHR },
    { "vkBindBufferMemory", hook_BindBufferMemory, (void **)&R.BindBufferMemory },
    { "vkBindBufferMemory2", hook_BindBufferMemory2, (void **)&R.BindBufferMemory2 },
    { "vkBindBufferMemory2KHR", hook_BindBufferMemory2KHR, (void **)&R.BindBufferMemory2KHR },
    { "vkDestroyBuffer", hook_DestroyBuffer, (void **)&R.DestroyBuffer },
    { "vkCreateImage", hook_CreateImage, (void **)&R.CreateImage },
    { "vkDestroyImage", hook_DestroyImage, (void **)&R.DestroyImage },
    { "vkCreateImageView", hook_CreateImageView, (void **)&R.CreateImageView },
    { "vkGetDeviceImageMemoryRequirements", hook_GetDevImgMemReq, (void **)&R.GetDevImgMemReq },
    { "vkGetDeviceImageMemoryRequirementsKHR", hook_GetDevImgMemReqKHR, (void **)&R.GetDevImgMemReqKHR },
    { "vkAllocateCommandBuffers", hook_AllocCmd, (void **)&R.AllocCmd },
    { "vkFreeCommandBuffers", hook_FreeCmd, (void **)&R.FreeCmd },
    { "vkResetCommandBuffer", hook_ResetCmd, (void **)&R.ResetCmd },
    { "vkBeginCommandBuffer", hook_BeginCmd, (void **)&R.BeginCmd },
    { "vkResetCommandPool", hook_ResetPool, (void **)&R.ResetPool },
    { "vkDestroyCommandPool", hook_DestroyPool, (void **)&R.DestroyPool },
    { "vkCmdCopyBufferToImage", hook_CopyB2I, (void **)&R.CopyB2I },
    { "vkCmdExecuteCommands", hook_ExecCmds, (void **)&R.ExecCmds },
    { "vkCmdCopyBufferToImage2", hook_CopyB2I2, (void **)&R.CopyB2I2 },
    { "vkCmdCopyBufferToImage2KHR", hook_CopyB2I2KHR, (void **)&R.CopyB2I2KHR },
    { "vkQueueSubmit", hook_QueueSubmit, (void **)&R.QueueSubmit },
    { "vkQueueSubmit2", hook_QueueSubmit2, (void **)&R.QueueSubmit2 },
    { "vkQueueSubmit2KHR", hook_QueueSubmit2KHR, (void **)&R.QueueSubmit2KHR },
};

static void *lookup( const char *name, void *real )
{
    size_t i;
    if (!real) return NULL;
    for (i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++)
        if (!strcmp( name, hooks[i].name ))
        {
            if (!*hooks[i].real) *hooks[i].real = real;
            return hooks[i].fn;
        }
    return real;
}

static PFN_vkVoidFunction VKAPI_CALL hook_gipa( VkInstance inst, const char *name )
{
    void *real = (void *)real_gipa( inst, name );
    if (inst && !g_instance) { g_instance = inst; load_instance_fns( inst ); }
    return (PFN_vkVoidFunction)lookup( name, real );
}

static PFN_vkVoidFunction VKAPI_CALL hook_gdpa( VkDevice dev, const char *name )
{
    void *real = (void *)real_gdpa( dev, name );
    return (PFN_vkVoidFunction)lookup( name, real );
}

/* Called by ios_vulkan_sym() for every symbol win32u asks the host library for. */
void *madeira_vkbc_wrap_sym( const char *name, void *ptr )
{
    if (!ptr) return ptr;
    if (g_on < 0)
    {
        const char *v = getenv( "MADEIRA_VK_BC_DECODE" );
        g_on = !(v && v[0] == '0' && !v[1]);
        if ((v = getenv( "MADEIRA_VK_BC_SHADOW_MB" )) && atoi( v ) > 0) g_cap = (VkDeviceSize)atoi( v ) << 20;
        if (!g_on) LOG( "off (env.MADEIRA_VK_BC_DECODE = 0)\n" );
    }
    if (!g_on) return ptr;
    if (!strcmp( name, "vkGetInstanceProcAddr" )) { real_gipa = ptr; return (void *)hook_gipa; }
    if (!strcmp( name, "vkGetDeviceProcAddr" )) { real_gdpa = ptr; return (void *)hook_gdpa; }
    return ptr;
}
