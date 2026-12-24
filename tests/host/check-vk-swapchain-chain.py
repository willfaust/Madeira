#!/usr/bin/env python3
"""vk-swapchain-chain: runs win32u's real vkCreateSwapchainKHR (wine/dlls/win32u/vulkan.c) with a swapchain whose size
is not the window's, and looks at what the driver gets. win32u put its scaling struct in place of the game's own
structs; DXVK's format list was gone, which Mesa's KosmicKrisp reads without a check. Needs cc."""
import os, pathlib, subprocess, sys, tempfile

root = pathlib.Path(__file__).resolve().parents[2]
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


src = (root / 'wine/dlls/win32u/vulkan.c').read_text()
start = src.index('static VkResult win32u_vkCreateSwapchainKHR(')
create = src[start:src.index('\n}\n', start) + 3]

HARNESS = r'''
#define WINE_IOS 1
#define WINE_UNIX_LIB 1
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef int BOOL, LONG; typedef unsigned int DWORD, UINT; typedef void *HWND, *HANDLE, *HMONITOR, *HINSTANCE, *LPVOID; typedef const uint16_t *LPCWSTR;
typedef struct { LONG left, top, right, bottom; } RECT;
typedef struct { DWORD nLength; void *lpSecurityDescriptor; BOOL bInheritHandle; } SECURITY_ATTRIBUTES;
#define WINAPI
#define CALLBACK
#define TRUE 1
#define FALSE 0
#define max(a, b) ((a) > (b) ? (a) : (b))
#include "wine/vulkan.h"
#define ERR(...) ((void)0)
#define FIXME(...) ((void)0)
struct ratio { int n, d; };
struct vulkan_object { int x; };
struct vulkan_instance { VkResult (*p_vkGetPhysicalDeviceSurfaceCapabilitiesKHR)(VkPhysicalDevice, VkSurfaceKHR, VkSurfaceCapabilitiesKHR *);
    struct { int has_VK_EXT_surface_maintenance1; } extensions; void (*p_insert_object)(struct vulkan_instance *, struct vulkan_object *); };
struct vulkan_physical_device { struct { VkPhysicalDevice physical_device; } host; struct vulkan_instance *instance;
    struct { int has_VK_KHR_swapchain_maintenance1; } extensions; };
struct vulkan_device { struct { VkDevice device; } host; struct vulkan_physical_device *physical_device;
    VkResult (*p_vkCreateSwapchainKHR)(VkDevice, const VkSwapchainCreateInfoKHR *, const void *, VkSwapchainKHR *); };
struct surface { HWND hwnd; struct { struct { VkSurfaceKHR surface; } host; } obj; void *client; };
struct swapchain { struct { struct vulkan_object obj; struct { VkSwapchainKHR swapchain; } host, client; } obj; struct surface *surface; VkExtent2D extents; };
static struct vulkan_device dev; static struct surface surf;
static struct swapchain *swapchain_from_handle(VkSwapchainKHR h) { return 0; }
static struct surface *surface_from_handle(VkSurfaceKHR h) { return &surf; }
static struct vulkan_device *vulkan_device_from_handle(VkDevice h) { return &dev; }
static BOOL NtUserIsWindow(HWND w) { return 1; }
static BOOL is_color_space_supported(void *p, void *s, VkFormat f, VkColorSpaceKHR c) { return 0; }
static BOOL client_surface_set_color_space(void *c, int s) { return 0; }
static void get_win_monitor_dpi(HWND h, struct ratio *r) {}
static BOOL get_surface_rect(HWND h, RECT *r, struct ratio d) { RECT q = { 0, 0, 800, 600 }; *r = q; return 1; }
static BOOL extents_equals(const VkExtent2D *e, const RECT *r) { return e->width == r->right && e->height == r->bottom; }
#define vulkan_object_init(o, h) ((void)(h))
static void insert(struct vulkan_instance *i, struct vulkan_object *o) {}
static VkResult caps(VkPhysicalDevice p, VkSurfaceKHR s, VkSurfaceCapabilitiesKHR *c) { memset(c, 0, sizeof *c); return 0; }
static VkResult driver(VkDevice d, const VkSwapchainCreateInfoKHR *ci, const void *a, VkSwapchainKHR *out)
{
    int scaling = 0, behaviour = 0, formats = 0, modes = 0, n = 0;
    for (const VkBaseInStructure *s = ci->pNext; s && n < 10; s = s->pNext, n++)
    {
        if (s->sType == VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_SCALING_CREATE_INFO_EXT) { scaling++; behaviour = ((const VkSwapchainPresentScalingCreateInfoEXT *)s)->scalingBehavior; }
        if (s->sType == VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO) formats += ((const VkImageFormatListCreateInfo *)s)->viewFormatCount;
        if (s->sType == VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_MODES_CREATE_INFO_EXT) modes++;
    }
    printf("scaling%d:%d formats%d modes%d\n", scaling, behaviour, formats, modes);
    return 0;
}
@CREATE@
int main(void)
{
    static struct vulkan_instance inst; static struct vulkan_physical_device pd;
    VkFormat f[2] = { 44, 50 }; VkPresentModeKHR m = 2; VkSwapchainKHR out;
    VkSwapchainPresentScalingCreateInfoEXT own = { VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_SCALING_CREATE_INFO_EXT, 0, VK_PRESENT_SCALING_ASPECT_RATIO_STRETCH_BIT_EXT };
    VkImageFormatListCreateInfo fl = { VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO, 0, 2, f };
    VkSwapchainPresentModesCreateInfoEXT pm = { VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_MODES_CREATE_INFO_EXT, &fl, 1, &m };
    VkSwapchainCreateInfoKHR ci = { .sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR, .pNext = &pm };
    inst.p_vkGetPhysicalDeviceSurfaceCapabilitiesKHR = caps; inst.p_insert_object = insert;
    inst.extensions.has_VK_EXT_surface_maintenance1 = pd.extensions.has_VK_KHR_swapchain_maintenance1 = 1;
    pd.instance = &inst; dev.physical_device = &pd; dev.p_vkCreateSwapchainKHR = driver;
    ci.imageExtent.width = 640; ci.imageExtent.height = 480; win32u_vkCreateSwapchainKHR(0, &ci, 0, &out);
    ci.imageExtent.width = 800; ci.imageExtent.height = 600; win32u_vkCreateSwapchainKHR(0, &ci, 0, &out);
    ci.imageExtent.width = 640; fl.pNext = &own; win32u_vkCreateSwapchainKHR(0, &ci, 0, &out);
    ci.pNext = 0; win32u_vkCreateSwapchainKHR(0, &ci, 0, &out);
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 't.c').write_text(HARNESS.replace('@CREATE@', create))
    (d / 'windef.h').write_text('')   # the types it needs are above
    subprocess.run([os.environ.get('CC', 'cc'), '-std=gnu11', '-w', '-I', d, '-I', root / 'wine/include', '-o', d / 't', d / 't.c'], check=True)

    def run(off=None):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_VK_SWAPCHAIN_CHAIN'}
        if off:
            env['MADEIRA_VK_SWAPCHAIN_CHAIN'] = off
        return subprocess.run([d / 't'], env=env, capture_output=True, text=True, check=True).stdout.splitlines()

    r = run()
    check(r[0] == 'scaling1:4 formats2 modes1', 'another size than the window: stretched, and the format list and present modes arrive (%s)' % r[0])
    check(r[1] == 'scaling0:0 formats2 modes1', 'same size as the window: passed through untouched')
    check(r[2].startswith('scaling1:') and r[2].endswith('formats2 modes1'), "the game's own scaling struct is not doubled (%s)" % r[2])
    check(r[3].startswith('scaling1:') and r[3].endswith('formats0 modes0'), 'a game without a chain: stretched, as before')
    check(run('0')[0].endswith('formats0 modes0'), 'MADEIRA_VK_SWAPCHAIN_CHAIN=0: as before')
print('%d failure(s)' % failures)
sys.exit(1 if failures else 0)
