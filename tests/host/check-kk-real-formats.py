#!/usr/bin/env python3
"""kk-real-formats: runs KosmicKrisp's own format query for a GPU with and without BC textures, then the
BC decoder's (build/win32u-unix/vk_bc_emul.c) own question whether it has to step in. Needs patch and cc.
KosmicKrisp said yes for every GPU, so on an A14 to A16 the decoder stayed off and the textures were lost.
"""
import os, pathlib, re, subprocess, sys, tempfile

PATCH = 'kosmickrisp-ios-*-real-formats.patch'
# Unpatched, MIT, copyright the Mesa authors.
MESA = {
'src/kosmickrisp/vulkan/kk_image.c': r'''

#include "vk_enum_defines.h"
#include "vk_enum_to_str.h"
#include "vk_format.h"
#include "wsi_common_private.h"

static VkFormatFeatureFlags2
kk_get_image_plane_format_features(struct kk_physical_device *pdev,
                                   VkFormat vk_format, VkImageTiling tiling,
                                   uint64_t drm_format_mod)
{
   VkFormatFeatureFlags2 features = 0;

   /* Metal does not support linear tiling for compressed formats */
   if (tiling == VK_IMAGE_TILING_LINEAR && vk_format_is_compressed(vk_format))
      return 0;

   enum pipe_format p_format = vk_format_to_pipe_format(vk_format);
   if (p_format == PIPE_FORMAT_NONE)
      return 0;

   /* You can't tile a non-power-of-two */
   if (!util_is_power_of_two_nonzero(util_format_get_blocksize(p_format)))
      return 0;

   const struct kk_va_format *va_format = kk_get_va_format(p_format);
   if (va_format == NULL)
      return 0;

   // Textures can at least be sampled
   features |= VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT;
   features |= VK_FORMAT_FEATURE_2_BLIT_SRC_BIT;

   if (va_format->filter) {
      features |= VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_FILTER_LINEAR_BIT;
      if (pdev->vk.supported_extensions.EXT_sampler_filter_minmax)
         features |= VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_FILTER_MINMAX_BIT;
   }

   /* TODO: VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_DEPTH_COMPARISON_BIT */
   if (vk_format_has_depth(vk_format)) {
      features |= VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_DEPTH_COMPARISON_BIT;
   }

   /* We disable A8 format due to lower blend pass issues */
   if (va_format->color && tiling != VK_IMAGE_TILING_LINEAR &&
       vk_format != VK_FORMAT_A8_UNORM) {
      features |= VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT;
      features |= VK_FORMAT_FEATURE_2_BLIT_DST_BIT;
      // TODO_KOSMICKRISP Support snorm formats once the following spec issue is
      // resolved: https://gitlab.khronos.org/vulkan/vulkan/-/issues/4293
      if (!vk_format_is_snorm(vk_format))
         features |= VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BLEND_BIT;
   }

   if (vk_format_is_depth_or_stencil(vk_format)) {
      if (tiling == VK_IMAGE_TILING_LINEAR)
         return 0;

      features |= VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT;
   }

   if (va_format->write) {
      features |= VK_FORMAT_FEATURE_2_STORAGE_IMAGE_BIT;
      features |= VK_FORMAT_FEATURE_2_STORAGE_READ_WITHOUT_FORMAT_BIT;
      features |= VK_FORMAT_FEATURE_2_STORAGE_WRITE_WITHOUT_FORMAT_BIT;
   }

   if (va_format->atomic)
      features |= VK_FORMAT_FEATURE_2_STORAGE_IMAGE_ATOMIC_BIT;

   if (features != 0) {
      features |= VK_FORMAT_FEATURE_2_TRANSFER_SRC_BIT;
      features |= VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT;

      /* Metal does not allow CPU access to combined depth-stencil */
      if (!util_format_is_depth_and_stencil(p_format))
         features |= VK_FORMAT_FEATURE_2_HOST_IMAGE_TRANSFER_BIT;
   }

   return features;
}
''',
'src/kosmickrisp/vulkan/kk_physical_device.c': r'''
      .shaderStorageImageReadWithoutFormat = true,
      .shaderStorageImageWriteWithoutFormat = true,
      .shaderTessellationAndGeometryPointSize = true,
      .shaderUniformBufferArrayDynamicIndexing = true,
      .tessellationShader = true,
      .textureCompressionASTC_LDR = true,
      .textureCompressionBC = true,
      .textureCompressionETC2 = true,
      .vertexPipelineStoresAndAtomics = true,

      /* Vulkan 1.1 */
      .multiview = true,
   /* ... */

static void
get_metal_limits(struct kk_physical_device *pdev)
{
   struct mtl_size workgroup_size =
      mtl_device_max_threads_per_threadgroup(pdev->mtl_dev_handle);
   pdev->info.max_workgroup_count[0] = workgroup_size.x;
   pdev->info.max_workgroup_count[1] = workgroup_size.y;
   pdev->info.max_workgroup_count[2] = workgroup_size.z;
   pdev->info.max_workgroup_invocations =
      MAX3(workgroup_size.x, workgroup_size.y, workgroup_size.z);

   pdev->info.max_compute_shared_memory_size =
      mtl_device_max_threadgroup_memory_length(pdev->mtl_dev_handle);
   pdev->info.max_buffer_size =
      mtl_device_max_buffer_length(pdev->mtl_dev_handle);
   pdev->info.max_sampler_count =
      mtl_device_max_argument_buffer_sampler_count(pdev->mtl_dev_handle);
   pdev->info.gpu_apple_family =
      mtl_device_get_gpu_apple_family(pdev->mtl_dev_handle);

   /* Determine the supported MSL version based on the OS. The version used to
    * compile determines what features are available. 4.0 unless
    * MADEIRA_KK_MSL41=1: the same MSL builds 2-2.6x faster as 4.0 on iOS 27
    * (Playport PLA-437). */
   const char *msl41_env = getenv("MADEIRA_KK_MSL41");
   const bool want_msl41 = msl41_env && msl41_env[0] == '1';

   if (ns_is_os_version_at_least(27, 0, 0) && want_msl41)
      pdev->info.msl_version = MTL_LANGUAGE_VERSION_4_1;
   else
      pdev->info.msl_version = MTL_LANGUAGE_VERSION_4_0;

   /* See Metal Feature Set Tables. Note that for certain MSAA sample counts the
    * tile size will actually be restricted to a width and/or height of 16, but
    * we typically don't know the actual sample count when querying granularity
    * or checking render area alignment. Use 32x32 always as a best effort
    * optimal rendering area, which will also ensure proper alignment for 16
    * wide/tall tiles chosen by Metal. */
   pdev->info.rendering_tile_width = 32;
   pdev->info.rendering_tile_height = 32;

   pdev->info.supported_sample_counts = VK_SAMPLE_COUNT_1_BIT;
   for (uint32_t sample_count = VK_SAMPLE_COUNT_2_BIT;
        sample_count <= VK_SAMPLE_COUNT_8_BIT; sample_count <<= 1) {
      if (mtl_device_supports_sample_count(pdev->mtl_dev_handle, sample_count))
         pdev->info.supported_sample_counts |= sample_count;
   }
   assert(pdev->info.supported_sample_counts <= (KK_MAX_SAMPLES << 1) - 1);
}
''',
}

root = pathlib.Path(__file__).resolve().parents[2]
patches = root / 'build/mesa-ios/patches'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


def as_built(tmp):
    """The Mesa functions below with the repo's patch on them, as the driver build has them."""
    for name, text in MESA.items():
        f = tmp / name
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(text)
    for p in sorted(patches.glob(PATCH)):
        text = p.read_text()
        at = [m.start() for m in re.finditer(r'^diff --git ', text, re.M)] + [len(text)]
        ours = ''.join(text[a:b] for a, b in zip(at, at[1:]) if text[a:b].split()[2][2:] in MESA)
        subprocess.run(['patch', '-p1', '-s', '-d', str(tmp)], input=ours, text=True, check=True)
    return {name: (tmp / name).read_text() for name in MESA}


emul = (root / 'build/win32u-unix/vk_bc_emul.c').read_text()
bcmaps = emul[emul.index('struct bcmap {'):emul.index('static int map_index(')]
mask = emul[emul.index('static uint32_t emul_mask_for('):emul.index('/* ---- physical-device queries')]

HARNESS = r'''
#include <assert.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { F(UNDEFINED) = 0, F(R8_UNORM) = 9, F(R8_SNORM) = 10, F(R8G8_UNORM) = 16, F(R8G8_SNORM) = 17,
       F(R8G8B8A8_UNORM) = 37, F(R8G8B8A8_SRGB) = 43, F(A8_UNORM) = 1000470001, F(R16G16B16A16_SFLOAT) = 97,
       F(R32_SFLOAT) = 100, F(R32G32_SFLOAT) = 103, F(R32G32B32A32_SFLOAT) = 109, F(D32_SFLOAT) = 126,
       F(BC1_RGB_UNORM_BLOCK) = 131, F(BC1_RGB_SRGB_BLOCK), F(BC1_RGBA_UNORM_BLOCK), F(BC1_RGBA_SRGB_BLOCK),
       F(BC2_UNORM_BLOCK), F(BC2_SRGB_BLOCK), F(BC3_UNORM_BLOCK), F(BC3_SRGB_BLOCK), F(BC4_UNORM_BLOCK),
       F(BC4_SNORM_BLOCK), F(BC5_UNORM_BLOCK), F(BC5_SNORM_BLOCK), F(BC6H_UFLOAT_BLOCK), F(BC6H_SFLOAT_BLOCK),
       F(BC7_UNORM_BLOCK), F(BC7_SRGB_BLOCK), F(ETC2_R8G8B8_UNORM_BLOCK) };
typedef int VkFormat, VkImageTiling; typedef uint32_t VkFormatFeatureFlags; typedef uint64_t VkFormatFeatureFlags2;
enum { VK_IMAGE_TILING_OPTIMAL, VK_IMAGE_TILING_LINEAR };
#define BIT_(n, v) n = 1u << (v)
enum { BIT_(SAMPLED_IMAGE, 0) };
enum { BIT_(VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT, 0), BIT_(VK_FORMAT_FEATURE_TRANSFER_DST_BIT, 15) };
#define FF(n, v) static const uint64_t VK_FORMAT_FEATURE_2_##n = 1ull << (v);
FF(SAMPLED_IMAGE_BIT, 0) FF(STORAGE_IMAGE_BIT, 1) FF(STORAGE_IMAGE_ATOMIC_BIT, 2) FF(COLOR_ATTACHMENT_BIT, 7)
FF(COLOR_ATTACHMENT_BLEND_BIT, 8) FF(DEPTH_STENCIL_ATTACHMENT_BIT, 9) FF(BLIT_SRC_BIT, 10) FF(BLIT_DST_BIT, 11)
FF(SAMPLED_IMAGE_FILTER_LINEAR_BIT, 12) FF(TRANSFER_SRC_BIT, 14) FF(TRANSFER_DST_BIT, 15)
FF(SAMPLED_IMAGE_FILTER_MINMAX_BIT, 16) FF(STORAGE_READ_WITHOUT_FORMAT_BIT, 31) FF(STORAGE_WRITE_WITHOUT_FORMAT_BIT, 32)
FF(SAMPLED_IMAGE_DEPTH_COMPARISON_BIT, 33) FF(HOST_IMAGE_TRANSFER_BIT, 46)
#define MAX3(a, b, c) ((a) > (b) ? ((a) > (c) ? (a) : (c)) : ((b) > (c) ? (b) : (c)))
enum pipe_format { PIPE_FORMAT_NONE };
static enum pipe_format vk_format_to_pipe_format(VkFormat f) { return (enum pipe_format)f; }
static bool vk_format_is_compressed(VkFormat f) { return f >= 131 && f < 1000; }
static bool vk_format_has_depth(VkFormat f) { return f == VK_FORMAT_D32_SFLOAT; }
static bool vk_format_is_depth_or_stencil(VkFormat f) { return vk_format_has_depth(f); }
static bool vk_format_is_snorm(VkFormat f) { return f == 10 || f == 17; }
static unsigned util_format_get_blocksize(enum pipe_format f) { return 16; }
static bool util_is_power_of_two_nonzero(unsigned v) { return v && !(v & (v - 1)); }
static bool util_format_is_depth_and_stencil(enum pipe_format f) { return false; }
struct kk_va_format { bool filter, color, write, atomic; };
static const struct kk_va_format *kk_get_va_format(enum pipe_format f) { static const struct kk_va_format v = { true, true }; return &v; }
struct mtl_size { uint32_t x, y, z; };
struct kk_device_info { uint32_t max_workgroup_count[3], max_workgroup_invocations, max_compute_shared_memory_size,
   gpu_apple_family; int msl_version; uint64_t max_buffer_size; uint32_t max_sampler_count, rendering_tile_width,
   rendering_tile_height; int supported_sample_counts; bool supports_bc_texture_compression, supports_32_bit_float_filtering; };
struct kk_physical_device { struct { struct { bool EXT_sampler_filter_minmax; } supported_extensions; } vk;
   struct kk_device_info info; void *mtl_dev_handle; };
static bool gpu_bc, gpu_f32;   /* what Metal answers */
static struct mtl_size mtl_device_max_threads_per_threadgroup(void *d) { struct mtl_size s = { 1, 1, 1 }; return s; }
static uint32_t mtl_device_max_threadgroup_memory_length(void *d) { return 1; }
static uint64_t mtl_device_max_buffer_length(void *d) { return 1; }
static uint32_t mtl_device_max_argument_buffer_sampler_count(void *d) { return 1; }
static uint32_t mtl_device_get_gpu_apple_family(void *d) { return 8; }
static bool mtl_device_supports_sample_count(void *d, uint32_t n) { return n < 8; }
static bool mtl_device_supports_bc_texture_compression(void *d) { return gpu_bc; }
static bool mtl_device_supports_32_bit_float_filtering(void *d) { return gpu_f32; }
static bool ns_is_os_version_at_least(int a, int b, int c) { return false; }
enum { MTL_LANGUAGE_VERSION_4_0, MTL_LANGUAGE_VERSION_4_1, KK_MAX_SAMPLES = 8 };
enum { VK_SAMPLE_COUNT_1_BIT = 1, VK_SAMPLE_COUNT_2_BIT = 2, VK_SAMPLE_COUNT_8_BIT = 8 };
@IMAGE@
@LIMITS@
typedef struct kk_physical_device *VkPhysicalDevice;
typedef struct { VkFormatFeatureFlags linearTilingFeatures, optimalTilingFeatures, bufferFeatures; } VkFormatProperties;
static void get_fmt(VkPhysicalDevice pd, VkFormat f, VkFormatProperties *p)
{ memset(p, 0, sizeof *p); p->optimalTilingFeatures = (uint32_t)kk_get_image_plane_format_features(pd, f, VK_IMAGE_TILING_OPTIMAL, 0); }
static struct { void (*GetFmt)(VkPhysicalDevice, VkFormat, VkFormatProperties *); } R = { get_fmt };
#define PD_CACHE 4
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static struct { VkPhysicalDevice pd; uint32_t mask; int known; } pd_cache[PD_CACHE];
#define LOG(...) fprintf(stderr, __VA_ARGS__)
@EMUL@
int main(int c, char **v)
{
   static struct kk_physical_device pd_, *pdev = &pd_;
   gpu_bc = v[1][0] == '1'; gpu_f32 = v[2][0] == '1';
   get_metal_limits(pdev);
#define LINEAR(f) !!(kk_get_image_plane_format_features(pdev, f, 0, 0) & VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_FILTER_LINEAR_BIT)
   struct { bool @FIELDS@; } features = {
@FEATURES@   };
   printf("BC %d emulated %d/%d linear %d %d %d %d", features.textureCompressionBC, __builtin_popcount(emul_mask_for(pdev)), NMAPS, LINEAR(VK_FORMAT_R8G8B8A8_UNORM),
          LINEAR(VK_FORMAT_R32_SFLOAT), LINEAR(VK_FORMAT_D32_SFLOAT), LINEAR(VK_FORMAT_ETC2_R8G8B8_UNORM_BLOCK));
   return 0;
}
'''.replace('F(', 'VKF(').replace('FVKF(', 'FF(')

with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    src = as_built(d)
    image = re.sub(r'^#include.*\n', '', src['src/kosmickrisp/vulkan/kk_image.c'], flags=re.M)
    features, limits = src['src/kosmickrisp/vulkan/kk_physical_device.c'].split('   /* ... */\n')
    text = '#define VKF(n) VK_FORMAT_##n\n' + HARNESS.replace('@IMAGE@', image) \
        .replace('@LIMITS@', limits).replace('@FEATURES@', features).replace('@EMUL@', bcmaps + mask)
    text = text.replace('@FIELDS@', ', '.join(re.findall(r'^ *\.(\w+) =', features, re.M)))
    (d / 't.c').write_text(text)
    subprocess.run([os.environ.get('CC', 'cc'), '-w', '-o', d / 't', d / 't.c', '-lpthread'], check=True)

    def run(bc, f32, off=None):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_KK_REAL_FORMATS'}
        if off:
            env['MADEIRA_KK_REAL_FORMATS'] = off
        return subprocess.run([d / 't', bc, f32], env=env, capture_output=True, text=True, check=True).stdout

    check(run('0', '0').startswith('BC 0 emulated 16/16'), 'GPU without BC textures: the BC decoder takes all 16 formats (%s)' % run('0', '0'))
    check(run('0', '0').endswith(' 1 0 1 1'), 'GPU without it: no linear filter for R32 float; RGBA8, depth and ETC2 keep theirs')
    check(run('1', '1') == 'BC 1 emulated 0/16 linear 1 1 1 1', 'GPU with both: everything stays native')
    check(run('0', '0', '0') == 'BC 1 emulated 0/16 linear 1 1 1 1', 'MADEIRA_KK_REAL_FORMATS=0: as before')

print('%d failure(s)' % failures)
sys.exit(1 if failures else 0)
