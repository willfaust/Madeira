#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception, see LICENSE-EXCEPTION.md.
"""Exercise the actual guest reference code with Win32 and native releases stubbed.

Pass the path to the patched DXMT checkout, or run from the Madeira root.
Set CFLAGS="-fsanitize=address,undefined -fno-sanitize-recover=all" for sanitizers.
"""
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile

dxmt = Path(sys.argv[1] if len(sys.argv) > 1 else "dxmt")
src = dxmt / "src/d3d9shim"
code = (src / "d3d9shim_object.c").read_text()


def section(start, stop):
    i = code.index(start)
    return code[i:code.index(stop, i + len(start))]


# Use DXMT's native declarations for the Win32 object types. Compile only the
# lifetime and registry code so no PE linker, graphics driver or game is needed.
preamble = r"""
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef void *HCURSOR;
#include "d3d9shim_object.h"

typedef struct d3d9shim_object Obj;
#define DEVICE D3D9SHIM_KIND_DEVICE
#define BLOCK D3D9SHIM_KIND_STATEBLOCK
#define D3D9 D3D9SHIM_KIND_D3D9
#define HeapAlloc(h, f, n) calloc(1, n)
#define HeapFree(h, f, p) free(p)
static int active, depth;
static unsigned retired[16], count;
static Obj *receiver;
static struct { const void *vtbl; unsigned type_value; } d3d9shim_kinds[D3D9SHIM_KIND_COUNT];
extern int d3d9shim_nfsw_profile(void);
int d3d9shim_nfsw_profile(void) { return active; }
static void table_lock(void) { ++depth; }
static void table_unlock(void) { assert(depth > 0); --depth; }
static Obj *note_receiver(void) { return receiver; }
static unsigned note_op(void) { return D3D9OP_Device9Ex_EndStateBlock; }
static const void *note_block(void) { return NULL; }
void d3d9shim_window_on_device_destroy(struct d3d9shim_device *dev) { assert(dev); }
static void obj_native_release(struct d3d9shim_impl *impl)
{
    assert(count < sizeof(retired) / sizeof(*retired));
    retired[count++] = impl->o.hdr.kind;
}
"""
methods = [
    section("#define D3D9SHIM_HASH_BUCKETS", "static CRITICAL_SECTION"),
    section("static unsigned int\nhash_of(", "/* ----------------"),
    section("static struct d3d9shim_impl *\nobj_alloc_nolock(", "/* The locking"),
    section("static struct d3d9shim_object *\ndevice_field(", "/* ----------------"),
    section("static void obj_destroy(struct d3d9shim_impl *impl);", "static void\nobj_native_release("),
    section("static void\ndrop_child(", "uint64_t\nd3d9shim_obj_native("),
    section("static struct d3d9shim_object *\ncreate_wrapper(", "/* ----------------"),
    section("static struct d3d9shim_object *\nadopt_child(", "/* One synchronous crossing"),
    section("void\nd3d9shim_device_invalidate_children(", "struct d3d9shim_device_extra *\nd3d9shim_extra("),
]
cases = r"""
static Obj *device(int profile)
{
    active = profile;
    count = 0;
    Obj *root = &obj_alloc_nolock(D3D9, 1, NULL, 0)->o.hdr;
    struct d3d9shim_impl *impl = obj_alloc_nolock(DEVICE, 2, root, 0);
    impl->o.device.d3d9 = root;
    receiver = &impl->o.hdr;
    return receiver;
}
static void done(unsigned n)
{
    assert(count == n && !depth);
    for (unsigned i = 0; i < D3D9SHIM_HASH_BUCKETS; ++i) assert(!d3d9shim_hash[i]);
}
static void stateblock(int profile)
{
    Obj *dev = device(profile);
    Obj *root = dev->parent;
    /* Hold extra references for the stock path. It drops a device reference
     * on block destruction even though the initial acquisition did not pin. */
    if (!profile) {
        d3d9shim_obj_addref(root);
        d3d9shim_obj_addref(dev);
    }
    Obj *block = d3d9shim_obj_from_native(BLOCK, 3);
    assert(block && block->refcount == 1 && dev->refcount == 2);
    assert(d3d9shim_obj_from_native(BLOCK, 3) == block);
    assert(block->refcount == 2 && dev->refcount == 2);
    assert(d3d9shim_obj_release(block) == 1 && dev->refcount == 2);
    assert(!d3d9shim_obj_release(block) && dev->refcount == 1);
    assert(count == 1 && retired[0] == BLOCK);
    assert(!d3d9shim_obj_release(dev));
    if (!profile) assert(!d3d9shim_obj_release(root));
    done(3);
}
static void bound_child(void)
{
    Obj *dev = device(1);
    Obj *shader = d3d9shim_obj_from_native(D3D9SHIM_KIND_PIXELSHADER, 3);
    D3D9SHIM_IMPL(dev)->o.device.pixel_shader = shader;
    d3d9shim_obj_addref_private(shader);
    assert(!d3d9shim_obj_release(shader) && dev->refcount == 1 && !count);
    assert(d3d9shim_obj_from_native(D3D9SHIM_KIND_PIXELSHADER, 3) == shader);
    assert(d3d9shim_obj_release(dev) == 1 && !count);
    assert(!d3d9shim_obj_release(shader));
    done(3);
    assert(retired[0] == D3D9SHIM_KIND_PIXELSHADER && retired[2] == DEVICE);
}
static Obj *surface(Obj *owner)
{
    return adopt_child(owner, D3D9SHIM_KIND_SURFACE, 4, D3D9SHIM_F_IMPLICIT);
}
static void alias(int rt_first)
{
    Obj *dev = device(1);
    struct d3d9shim_device *d = &D3D9SHIM_IMPL(dev)->o.device;
    Obj *sc = adopt_child(dev, D3D9SHIM_KIND_SWAPCHAIN, 3, D3D9SHIM_F_IMPLICIT);
    d->swapchains[0] = sc;
    if (rt_first) d->render_targets[0] = surface(dev);
    Obj *bb = D3D9SHIM_IMPL(sc)->o.swapchain.back_buffers[0] = surface(sc);
    if (!rt_first) d->render_targets[0] = surface(dev);
    assert(d->render_targets[0] == bb && bb->priv_refcount == 2 && !bb->refcount);
    assert(!dev->priv_refcount && sc->priv_refcount == (rt_first ? 1 : 2));
    assert(d3d9shim_obj_addref(bb) == 1 && dev->refcount == 2);
    assert(d3d9shim_obj_release(dev) == 1 && !count);
    assert(!d3d9shim_obj_release(bb));
    done(4);
    assert(retired[3] == DEVICE);
}
int main(void)
{
    stateblock(0);
    stateblock(1);
    bound_child();
    alias(0);
    alias(1);
    puts("PASS: stock and profiled state blocks, bound child, both alias orders");
    return 0;
}
"""

with tempfile.TemporaryDirectory() as tmp:
    exe = str(Path(tmp) / "lifetime")
    cmd = shlex.split(os.environ.get("CC", "cc")) + ["-std=c11", "-O1", "-Wall", "-Werror"]
    cmd += shlex.split(os.environ.get("CFLAGS", ""))
    cmd += ["-I" + str(p) for p in (src, dxmt / "include/native/directx", dxmt / "include/native/windows")]
    subprocess.run(cmd + ["-x", "c", "-", "-o", exe], input="\n".join([preamble, *methods, cases]),
                   text=True, check=True)
    subprocess.run([exe], check=True)
