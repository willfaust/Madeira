#!/usr/bin/env python3
"""Host check for build/win32u-unix/vk_gpu_card_ios.c ([vk-gpu-card]).

Compiles the file with a small stand-in vulkan.h and a fake host driver, and
checks: off by default (pointers pass through untouched); on = vendor, device
and name replaced in Properties, Properties2 and Properties2KHR; the card
choice (MADEIRA_GPU_*) wins; an Apple or missing choice gives the AMD default;
other symbols and other fields are untouched. Also checks vulkan_ios.c and
build.sh are wired. Run from the repo root: python3 tests/host/check-vk-gpu-card.py
"""
import os, subprocess, sys, tempfile, textwrap

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(ROOT, "build", "win32u-unix", "vk_gpu_card_ios.c")

HDR = r'''
#include <stdint.h>
#define VK_MAX_PHYSICAL_DEVICE_NAME_SIZE 256
#define VKAPI_CALL
typedef struct VkInstance_T *VkInstance;
typedef struct VkPhysicalDevice_T *VkPhysicalDevice;
typedef void (*PFN_vkVoidFunction)(void);
typedef PFN_vkVoidFunction (*PFN_vkGetInstanceProcAddr)(VkInstance, const char *);
typedef struct { uint32_t apiVersion, driverVersion, vendorID, deviceID, deviceType;
                 char deviceName[VK_MAX_PHYSICAL_DEVICE_NAME_SIZE]; uint8_t rest[64]; } VkPhysicalDeviceProperties;
typedef struct { int sType; void *pNext; VkPhysicalDeviceProperties properties; } VkPhysicalDeviceProperties2;
'''

MAIN = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>
extern void *madeira_vkgpu_wrap_sym(const char *name, void *ptr);
static void host_props(VkPhysicalDevice g, VkPhysicalDeviceProperties *p)
{ memset(p, 0, sizeof(*p)); p->apiVersion = 7; p->driverVersion = 9; p->vendorID = 0x106b; p->deviceID = 0x1234;
  strcpy(p->deviceName, "Apple M4"); memset(p->rest, 0x5a, sizeof(p->rest)); }
static void host_props2(VkPhysicalDevice g, VkPhysicalDeviceProperties2 *p) { host_props(g, &p->properties); }
static void host_other(void) {}
static PFN_vkVoidFunction host_gipa(VkInstance i, const char *n)
{ if (!strcmp(n, "vkGetPhysicalDeviceProperties")) return (PFN_vkVoidFunction)host_props;
  if (!strcmp(n, "vkGetPhysicalDeviceProperties2")) return (PFN_vkVoidFunction)host_props2;
  if (!strcmp(n, "vkGetPhysicalDeviceProperties2KHR")) return (PFN_vkVoidFunction)host_props2;
  if (!strcmp(n, "vkMissing")) return NULL;
  return host_other; }
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); return 1; } } while (0)
int main(int argc, char **argv)
{
    int on = atoi(argv[1]); unsigned vendor = strtoul(argv[2], 0, 16), device = strtoul(argv[3], 0, 16);
    PFN_vkGetInstanceProcAddr gipa = madeira_vkgpu_wrap_sym("vkGetInstanceProcAddr", (void *)host_gipa);
    VkPhysicalDeviceProperties p; VkPhysicalDeviceProperties2 p2; int i;
    CHECK(madeira_vkgpu_wrap_sym("vkGetInstanceProcAddr", NULL) == NULL);
    CHECK(madeira_vkgpu_wrap_sym("vkGetDeviceProcAddr", (void *)host_other) == (void *)host_other);
    if (!on) { CHECK(gipa == host_gipa); puts("OK off"); return 0; }
    CHECK(gipa != host_gipa);
    CHECK(gipa(0, "vkCreateDevice") == host_other);
    CHECK(gipa(0, "vkMissing") == NULL);
    ((void (*)(VkPhysicalDevice, VkPhysicalDeviceProperties *))gipa(0, "vkGetPhysicalDeviceProperties"))(0, &p);
    CHECK(p.vendorID == vendor); CHECK(p.deviceID == device); CHECK(!strcmp(p.deviceName, argv[4]));
    CHECK(p.apiVersion == 7 && p.driverVersion == 9);
    for (i = 0; i < 64; i++) CHECK(p.rest[i] == 0x5a);
    ((void (*)(VkPhysicalDevice, VkPhysicalDeviceProperties2 *))gipa(0, "vkGetPhysicalDeviceProperties2"))(0, &p2);
    CHECK(p2.properties.vendorID == vendor && p2.properties.deviceID == device);
    memset(&p2, 0, sizeof(p2));
    ((void (*)(VkPhysicalDevice, VkPhysicalDeviceProperties2 *))gipa(0, "vkGetPhysicalDeviceProperties2KHR"))(0, &p2);
    CHECK(p2.properties.vendorID == vendor && !strcmp(p2.properties.deviceName, argv[4]));
    puts("OK on"); return 0;
}
'''

def main():
    fails = 0
    with tempfile.TemporaryDirectory() as tmp:
        os.makedirs(os.path.join(tmp, "vulkan"))
        open(os.path.join(tmp, "vulkan", "vulkan.h"), "w").write(HDR)
        open(os.path.join(tmp, "main.c"), "w").write(MAIN)
        exe = os.path.join(tmp, "t")
        cc = os.environ.get("CC", "cc")
        subprocess.check_call([cc, "-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter", "-I", tmp,
                               SRC, os.path.join(tmp, "main.c"), "-o", exe])
        cases = [
            ({}, ["0", "0", "0", ""]),
            ({"MADEIRA_VK_GPU_CARD": "0"}, ["0", "0", "0", ""]),
            ({"MADEIRA_VK_GPU_CARD": "yes"}, ["0", "0", "0", ""]),
            ({"MADEIRA_VK_GPU_CARD": "1"}, ["1", "1002", "73df", "AMD Radeon RX 6700 XT"]),
            ({"MADEIRA_VK_GPU_CARD": "1", "MADEIRA_GPU_VENDOR": "106b", "MADEIRA_GPU_DEVICE": "0001",
              "MADEIRA_GPU_NAME": "Apple M4 GPU"}, ["1", "1002", "73df", "AMD Radeon RX 6700 XT"]),
            ({"MADEIRA_VK_GPU_CARD": "1", "MADEIRA_GPU_VENDOR": "10de", "MADEIRA_GPU_DEVICE": "2544",
              "MADEIRA_GPU_NAME": "NVIDIA GeForce RTX 3060"}, ["1", "10de", "2544", "NVIDIA GeForce RTX 3060"]),
            ({"MADEIRA_VK_GPU_CARD": "1", "MADEIRA_GPU_VENDOR": "1002", "MADEIRA_GPU_DEVICE": "67df"},
             ["1", "1002", "67df", "AMD Radeon Graphics"]),
            ({"MADEIRA_VK_GPU_CARD": "1", "MADEIRA_GPU_VENDOR": "zz"}, ["1", "1002", "73df", "AMD Radeon RX 6700 XT"]),
        ]
        for env, args in cases:
            e = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}
            e.update(env)
            r = subprocess.run([exe] + args, env=e, capture_output=True, text=True)
            ok = r.returncode == 0
            print(("ok   " if ok else "FAIL ") + str(env) + " " + r.stdout.strip() + r.stderr.strip()[:0])
            fails += not ok
    glue = open(os.path.join(ROOT, "build", "win32u-unix", "vulkan_ios.c")).read()
    sh = open(os.path.join(ROOT, "build", "win32u-unix", "build.sh")).read()
    for what, ok in [("vulkan_ios.c calls madeira_vkgpu_wrap_sym", "madeira_vkgpu_wrap_sym(name," in glue),
                     ("build.sh compiles vk_gpu_card_ios.c", "vk_gpu_card_ios.c" in sh)]:
        print(("ok   " if ok else "FAIL ") + what)
        fails += not ok
    sys.exit(1 if fails else 0)

if __name__ == "__main__":
    main()
