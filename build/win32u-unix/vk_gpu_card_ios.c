/* LGPL-2.1-or-later: part of the Wine unix side (see docs/LICENSING.md). */
/*
 * [vk-gpu-card] "Graphics card the game sees", for Vulkan.
 *
 * The game's graphics card choice (GPUCards.swift: MADEIRA_GPU_VENDOR,
 * MADEIRA_GPU_DEVICE, MADEIRA_GPU_NAME) reaches DXGI, Direct3D 9 and Windows'
 * own adapter, but a game that asks Vulkan itself still reads the host
 * driver's answer (vendor 0x106b, Apple). Detroit: Become Human (Vulkan only)
 * then stops at its own box "Your graphics card is not officially supported
 * ... Do you still want to launch the game?" (build 184 sweep log
 * 25-Detroit-Become-Human.txt, [win-name] #104).
 *
 * OFF by default. env.MADEIRA_VK_GPU_CARD = 1 in the game's own config turns
 * it on: vkGetPhysicalDeviceProperties / Properties2(KHR) then report the
 * chosen card's vendor id, device id and name. Without a card choice it
 * reports an AMD Radeon RX 6700 XT (1002:73df), the same entry as GPUCards'.
 * Nothing else in the answer changes (limits, driverVersion, driver
 * properties and features stay the host's).
 *
 * Why opt-in: DXVK and vkd3d-proton read the same Vulkan answer to pick
 * per-vendor workarounds, so this must never be on for a session that did not
 * ask for it.
 *
 * How it plugs in: like vk_bc_emul.c, through ios_vulkan_sym() in
 * vulkan_ios.c, which hands the host's vkGetInstanceProcAddr to
 * madeira_vkgpu_wrap_sym(). Host handles only; no Wine structure is touched.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef __WINESRC__
#include "windef.h"
#include "winbase.h"
#include "wine/vulkan.h"
#else
#include <vulkan/vulkan.h>
#endif

#ifndef VKAPI_CALL
#define VKAPI_CALL
#endif

typedef void (VKAPI_CALL *vkgpu_props_fn)( VkPhysicalDevice, VkPhysicalDeviceProperties * );
typedef void (VKAPI_CALL *vkgpu_props2_fn)( VkPhysicalDevice, VkPhysicalDeviceProperties2 * );

static PFN_vkGetInstanceProcAddr vkgpu_real_gipa;
static vkgpu_props_fn  vkgpu_real_props;
static vkgpu_props2_fn vkgpu_real_props2, vkgpu_real_props2_khr;

static int      vkgpu_on = -1;
static uint32_t vkgpu_vendor, vkgpu_device;
static char     vkgpu_name[VK_MAX_PHYSICAL_DEVICE_NAME_SIZE];

/* hex id from the environment; 0 when unset, empty or not hex */
static uint32_t vkgpu_hex( const char *env )
{
    const char *v = getenv( env );
    char *end;
    unsigned long n;

    if (!v || !*v) return 0;
    n = strtoul( v, &end, 16 );
    return (*end || n > 0xffff) ? 0 : (uint32_t)n;
}

static void vkgpu_init( void )
{
    const char *v = getenv( "MADEIRA_VK_GPU_CARD" ), *name = getenv( "MADEIRA_GPU_NAME" );

    vkgpu_on = v && v[0] == '1' && !v[1];
    if (!vkgpu_on) return;
    vkgpu_vendor = vkgpu_hex( "MADEIRA_GPU_VENDOR" );
    vkgpu_device = vkgpu_hex( "MADEIRA_GPU_DEVICE" );
    if (!vkgpu_vendor || vkgpu_vendor == 0x106b)
    {
        /* no PC card chosen: GPUCards' "amd-rx6700xt" */
        vkgpu_vendor = 0x1002;
        vkgpu_device = 0x73df;
        name = "AMD Radeon RX 6700 XT";
    }
    if (!name || !*name) name = vkgpu_vendor == 0x10de ? "NVIDIA GeForce GPU"
                              : vkgpu_vendor == 0x8086 ? "Intel(R) Graphics" : "AMD Radeon Graphics";
    snprintf( vkgpu_name, sizeof(vkgpu_name), "%s", name );
}

static void vkgpu_apply( VkPhysicalDeviceProperties *p )
{
    static int logged;

    if (!p) return;
    if (!__atomic_exchange_n( &logged, 1, __ATOMIC_RELAXED ))
        dprintf( 2, "[vk-gpu-card] Vulkan reports %04x:%04x \"%s\" (host said %04x:%04x \"%s\"); "
                    "off: remove env.MADEIRA_VK_GPU_CARD\n",
                 vkgpu_vendor, vkgpu_device, vkgpu_name, p->vendorID, p->deviceID, p->deviceName );
    p->vendorID = vkgpu_vendor;
    p->deviceID = vkgpu_device;
    memset( p->deviceName, 0, sizeof(p->deviceName) );
    memcpy( p->deviceName, vkgpu_name, strlen( vkgpu_name ) );
}

static void VKAPI_CALL vkgpu_props( VkPhysicalDevice gpu, VkPhysicalDeviceProperties *p )
{
    vkgpu_real_props( gpu, p );
    vkgpu_apply( p );
}

static void VKAPI_CALL vkgpu_props2( VkPhysicalDevice gpu, VkPhysicalDeviceProperties2 *p )
{
    vkgpu_real_props2( gpu, p );
    if (p) vkgpu_apply( &p->properties );
}

static void VKAPI_CALL vkgpu_props2_khr( VkPhysicalDevice gpu, VkPhysicalDeviceProperties2 *p )
{
    vkgpu_real_props2_khr( gpu, p );
    if (p) vkgpu_apply( &p->properties );
}

static PFN_vkVoidFunction VKAPI_CALL vkgpu_gipa( VkInstance instance, const char *name )
{
    PFN_vkVoidFunction fn = vkgpu_real_gipa( instance, name );

    if (!fn || !name) return fn;
    if (!strcmp( name, "vkGetPhysicalDeviceProperties" ))
    {
        vkgpu_real_props = (vkgpu_props_fn)fn;
        return (PFN_vkVoidFunction)vkgpu_props;
    }
    if (!strcmp( name, "vkGetPhysicalDeviceProperties2" ))
    {
        vkgpu_real_props2 = (vkgpu_props2_fn)fn;
        return (PFN_vkVoidFunction)vkgpu_props2;
    }
    if (!strcmp( name, "vkGetPhysicalDeviceProperties2KHR" ))
    {
        vkgpu_real_props2_khr = (vkgpu_props2_fn)fn;
        return (PFN_vkVoidFunction)vkgpu_props2_khr;
    }
    return fn;
}

/* called by ios_vulkan_sym() (vulkan_ios.c) for every symbol win32u loads */
void *madeira_vkgpu_wrap_sym( const char *name, void *ptr )
{
    if (!ptr) return ptr;
    if (vkgpu_on < 0) vkgpu_init();
    if (!vkgpu_on) return ptr;
    if (!strcmp( name, "vkGetInstanceProcAddr" ))
    {
        vkgpu_real_gipa = (PFN_vkGetInstanceProcAddr)ptr;
        return (void *)vkgpu_gipa;
    }
    return ptr;
}
