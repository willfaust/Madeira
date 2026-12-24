#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""d3d12-gs-object-only (madeira-d3d12/src/pe/madeira_d3d12.c): a geometry pipeline whose converted vertex library holds only the
object variant is built, and its library is never handed to Metal as a function. The end of mad_convert_stage_opts and the
three places in device_CreateGraphicsPipelineState_impl that use the result are cut out of the source and run on this host."""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
src = (root / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(encoding='utf-8')
def cut(a, b, at=0):
    i = src.index(a, at); return src[i:src.index(b, i)]
tail = cut('    /* The converter RENAMES entry points, so the function is looked up', '    if (mad_conv_log_ok())\n')
on = re.search(r'^static int mad_gs_object_only_on\(void\) \{\n.*?^\}\n', src, re.S | re.M)
impl = src.index('            memset(&ov, 0, sizeof ov); ov.gs_emulation = 1; ov.topology = (UINT)desc->PrimitiveTopologyType;')
ask = 'if (mad_gs_object_only_on()) ov.object_only = &gs_vs_is_lib;' if 'ov.object_only' in src else ''
vf = re.search(r'    rp\.vertex_function = ([^;]*);', src[impl:]).group(1)
plain = re.search(r'^    if \((!p->gs_emu && !p->has_tess[^\n]*?)\) \{', src[impl:], re.M).group(1)
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint64_t obj_handle_t; typedef unsigned DWORD; typedef long LONG64; typedef unsigned UINT;
struct mad_convert_opts { int gs_emulation; int *object_only; char *name_out; size_t name_cap; };
enum { LIB = 0x100, FN = 0x200 };
static int has_plain, lib_refs; static long lib_t0, g_pt_lib, g_pn_lib;
#define d3d12_log(...) ((void)0)
#define InterlockedExchangeAdd64(p, v) (*(p) += (v))
#define InterlockedIncrement(p) (++*(p))
static long mad_qpc(void) { return 0; }
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD z) { const char *e = getenv(n); if (!e) return 0; strncpy(v, e, z); return strlen(e); }
static obj_handle_t MTLLibrary_newFunction(obj_handle_t l, const char *n) { return has_plain ? FN : 0; }
static void NSObject_release(obj_handle_t o) { if (o == LIB) lib_refs--; }
static void NSObject_retain(obj_handle_t o) { if (o == LIB) lib_refs++; }
''' + (on.group(0) if on else '') + r'''
static obj_handle_t convert(struct mad_convert_opts *o, obj_handle_t *lib_out) {
    obj_handle_t lib = LIB, fn; const char *name = "VoxelizeVS", *tag = "VS(gs)"; void *buf = malloc(4);
    (void)tag; lib_refs = 1;
''' + tail + r'''    *lib_out = lib; free(buf); return fn;
}
int main(int c, char **v) {
    struct { obj_handle_t vs_fn, vs_lib; int gs_emu, has_tess; char vs_name[64]; } P = {0}, *p = &P;
    struct mad_convert_opts ov; int gs_vs_is_lib = 0, plain; obj_handle_t vfn;
    has_plain = atoi(v[1]);
    memset(&ov, 0, sizeof ov); ov.gs_emulation = atoi(v[2]); ov.name_out = p->vs_name; ov.name_cap = 64;
    if (ov.gs_emulation) { ''' + ask + r''' }
    p->vs_fn = convert(&ov, &p->vs_lib);
    vfn = ''' + vf + r''';
    plain = ''' + plain + r''';   /* Metal refused the geometry pipeline: is a plain one built? */
    printf("%#lx %#lx %d %#lx %d %s", (long)p->vs_fn, (long)p->vs_lib, lib_refs, (long)vfn, plain, p->vs_name);
    return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code)
    subprocess.run([shutil.which('cc') or 'cc', '-w', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for what, args, env, want in (
        ('object variant only: the library is the result, held twice, never a function', '0 1', {}, '0x100 0x100 2 0 0 VoxelizeVS'),
        ('plain function present: as before', '1 1', {}, '0x200 0x100 1 0x200 1 '),
        ('an ordinary vertex shader without its function still fails', '0 0', {}, '0 0 0 0 1 '),
        ('MADEIRA_D3D12_GS_OBJECT_ONLY=0: refused as before', '0 1', {'MADEIRA_D3D12_GS_OBJECT_ONLY': '0'}, '0 0 0 0 1 ')):
        got = subprocess.run([f'{t}/t', *args.split()], env=env, capture_output=True, text=True).stdout
        if want.startswith('0x200'): got = got.replace('VoxelizeVS', '')   # the name is noted after the cut
        print(('PASS ' if got == want else f'FAIL (got {got!r}) ') + what); bad += got != want
sys.exit(bad != 0)
