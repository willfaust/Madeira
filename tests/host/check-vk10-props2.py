#!/usr/bin/env python3
"""win32u init_physical_device() on a Vulkan 1.0 instance (wine/dlls/win32u/vulkan.c); no Wine runs.

win32u's own d3dkmt instance asks for Vulkan 1.0 plus VK_KHR_get_physical_device_properties2, so a driver that is
loaded without the Vulkan loader (KosmicKrisp) has vkGetPhysicalDeviceProperties2KHR and no
vkGetPhysicalDeviceProperties2. Compiles the production function against stubs and checks: a 32-bit caller gets its
placement alignment through the KHR name, a 1.1 instance still uses the 1.1 name, a 64-bit caller asks neither, and
the instance really is a 1.0 one. Fails (the harness calls address 0) without the fix.
"""
from pathlib import Path
import re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / "wine/dlls/win32u/vulkan.c").read_text()
body = src[src.index("static VkResult init_physical_device("):src.index("static VkResult init_physical_devices(")]
create = src[src.index("struct vulkan_instance *vulkan_instance_create("):]
assert "pApplicationInfo" not in create[:create.index("\n}\n")], "the d3dkmt instance is no longer Vulkan 1.0"
d3dkmt = (root / "wine/dlls/win32u/d3dkmt.c").read_text()
assert ".has_VK_KHR_get_physical_device_properties2 = 1" in d3dkmt

harness = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
typedef uint32_t UINT; typedef uintptr_t UINT_PTR; typedef int VkResult; typedef void *VkPhysicalDevice_host;
#define TRACE(...) do {} while (0)
#define WARN(...) do {} while (0)
#define ERR(...) printf( __VA_ARGS__ )
#define debugstr_a(x) (x)
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAP_MEMORY_PLACED_FEATURES_EXT 1
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 2
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAP_MEMORY_PLACED_PROPERTIES_EXT 3
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2 4
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_MEMORY_HOST_PROPERTIES_EXT 5
#define ALL_VK_DEVICE_EXTS USE_VK_EXT(VK_EXT_map_memory_placed) USE_VK_EXT(VK_KHR_map_memory2) \
    USE_VK_EXT(VK_EXT_external_memory_host) USE_VK_EXT(VK_KHR_external_memory_win32) USE_VK_EXT(VK_KHR_win32_keyed_mutex) \
    USE_VK_EXT(VK_KHR_timeline_semaphore) USE_VK_EXT(VK_KHR_external_semaphore_fd)
#define ALL_VK_CLIENT_DEVICE_EXTS ALL_VK_DEVICE_EXTS
#define USE_VK_EXT(x) unsigned has_ ## x : 1;
struct vulkan_device_extensions { ALL_VK_DEVICE_EXTS };
#undef USE_VK_EXT
typedef struct { char extensionName[64]; } VkExtensionProperties;
typedef struct { int sType; void *pNext; } VkPhysicalDeviceFeatures2, VkPhysicalDeviceProperties2;
typedef struct { int sType; void *pNext; int memoryMapPlaced, memoryMapRangePlaced, memoryUnmapReserve; } VkPhysicalDeviceMapMemoryPlacedFeaturesEXT;
typedef struct { int sType; void *pNext; UINT minPlacedMemoryMapAlignment; } VkPhysicalDeviceMapMemoryPlacedPropertiesEXT;
typedef struct { int sType; void *pNext; UINT minImportedHostPointerAlignment; } VkPhysicalDeviceExternalMemoryHostPropertiesEXT;
struct client { int obj; struct vulkan_device_extensions extensions; };
typedef struct client *VkPhysicalDevice;
typedef void (*PFN_vkGetPhysicalDeviceProperties2)( VkPhysicalDevice, VkPhysicalDeviceProperties2 * );
struct vulkan_instance
{
    void (*p_vkGetPhysicalDeviceMemoryProperties)( VkPhysicalDevice, int * );
    VkResult (*p_vkEnumerateDeviceExtensionProperties)( VkPhysicalDevice, const char *, uint32_t *, VkExtensionProperties * );
    void (*p_vkGetPhysicalDeviceFeatures2KHR)( VkPhysicalDevice, VkPhysicalDeviceFeatures2 * );
    PFN_vkGetPhysicalDeviceProperties2 p_vkGetPhysicalDeviceProperties2, p_vkGetPhysicalDeviceProperties2KHR;
};
struct vulkan_physical_device { int obj; struct vulkan_instance *instance; int memory_properties;
    struct vulkan_device_extensions extensions; UINT map_placed_align, external_memory_align; };
static void vulkan_object_init_ptr( int *o, UINT_PTR h, int *c ) { (void)o; (void)h; (void)c; }
static int wow, core, khr;
static UINT_PTR caller_zero_bits(void) { return wow ? 0x7fffffff : 0; }
static void map_ext( struct vulkan_device_extensions *e ) { (void)e; }
static struct { void (*p_map_device_extensions)( struct vulkan_device_extensions * ); } funcs = { map_ext }, *driver_funcs = &funcs;
static void mem( VkPhysicalDevice d, int *p ) { (void)d; *p = 0; }
static VkResult enum_ext( VkPhysicalDevice d, const char *l, uint32_t *n, VkExtensionProperties *p )
{ (void)d; (void)l; *n = 2; if (p) { strcpy( p[0].extensionName, "VK_EXT_map_memory_placed" ); strcpy( p[1].extensionName, "VK_KHR_map_memory2" ); } return 0; }
static void feat( VkPhysicalDevice d, VkPhysicalDeviceFeatures2 *f )
{ VkPhysicalDeviceMapMemoryPlacedFeaturesEXT *m = f->pNext; (void)d; m->memoryMapPlaced = m->memoryUnmapReserve = 1; }
static void set( VkPhysicalDeviceProperties2 *p ) { ((VkPhysicalDeviceMapMemoryPlacedPropertiesEXT *)p->pNext)->minPlacedMemoryMapAlignment = 0x4000; }
static void props_core( VkPhysicalDevice d, VkPhysicalDeviceProperties2 *p ) { (void)d; core++; set( p ); }
static void props_khr( VkPhysicalDevice d, VkPhysicalDeviceProperties2 *p ) { (void)d; khr++; set( p ); }
""" + body + r"""
static UINT run( int is_wow, int has_core )
{
    struct vulkan_instance i = { mem, enum_ext, feat, has_core ? props_core : NULL, props_khr };
    struct vulkan_physical_device p = {0}; struct client c = {0};
    wow = is_wow; core = khr = 0;
    if (init_physical_device( &p, &c, &c, &i )) return ~0u;
    return p.map_placed_align;
}
int main(void)
{
    if (run( 0, 0 ) != 0 || core || khr) return 1;
    if (run( 1, 1 ) != 0x4000 || core != 1 || khr) return 2;
    if (run( 1, 0 ) != 0x4000 || core || khr != 1) return 3;
    puts( "ok" );
    return 0;
}
"""
with tempfile.TemporaryDirectory() as t:
    c = Path(t) / "p.c"; c.write_text(harness)
    subprocess.run(["cc", "-std=gnu11", "-w", "-fsanitize=address,undefined", str(c), "-o", str(Path(t) / "p")], check=True)
    out = subprocess.run([str(Path(t) / "p")], capture_output=True, text=True)
    if out.returncode or not out.stdout.strip().endswith("ok"):
        sys.exit(f"FAIL: {out.returncode} {out.stdout[-300:]} {out.stderr[-600:]}")
print("PASS: a 32-bit caller on a Vulkan 1.0 instance reads the placement alignment through the KHR name")
