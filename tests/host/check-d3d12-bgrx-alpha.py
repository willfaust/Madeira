#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_D3D12_BGRX_ALPHA: a shader reads alpha 1 from a B8G8R8X8 texture.

Runs the texture half of device_CreateShaderResourceView, cut out of madeira_d3d12.c, and reads one texel (B 10, G 20,
R 30, X 0) through the channel mapping of the view it asks for.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
s = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(head, must=1, end='\n}'):
    if not must and s.count(head) != 1: return ''
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index(end, a) + len(end)] + '\n'
srv = func('static void STDMETHODCALLTYPE device_CreateShaderResourceView(')
srv = srv[srv.index('    float min_lod = 0.0f;\n'):]
dims = sorted(set(re.findall(r'D3D12_SRV_DIMENSION_\w+', srv)))
members = sorted(set(re.findall(r'desc->(Texture\w+)\.', srv)))
fields = sorted(set(re.findall(r'desc->Texture\w+\.(\w+)', srv)) - {'ResourceMinLODClamp'})
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef int LONG; typedef unsigned DWORD, UINT, UINT32; typedef unsigned long long UINT64; typedef struct { int x; } ID3D12Device;
#define d3d12_log(...) ((void)0)
#define InterlockedIncrement(p) (++*(p))
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD z) { const char *e = getenv(n); if (!e) return 0; strncpy(v, e, z); return strlen(e); }
typedef enum { DXGI_FORMAT_UNKNOWN = 0, DXGI_FORMAT_X32_TYPELESS_G8X24_UINT = 22, DXGI_FORMAT_X24_TYPELESS_G8_UINT = 47, DXGI_FORMAT_B8G8R8A8_UNORM = 87, DXGI_FORMAT_B8G8R8X8_UNORM, DXGI_FORMAT_R10, DXGI_FORMAT_B8G8R8A8_TYPELESS,
    DXGI_FORMAT_B8G8R8A8_UNORM_SRGB, DXGI_FORMAT_B8G8R8X8_TYPELESS, DXGI_FORMAT_B8G8R8X8_UNORM_SRGB } DXGI_FORMAT;
enum WMTTextureType { WMTTextureType2DArray, WMTTextureType2DMultisample, WMTTextureType2DMultisampleArray, WMTTextureType3D, WMTTextureTypeCubeArray };
enum WMTPixelFormat { WMTPixelFormatABGR4Unorm = 1, WMTPixelFormatX32_Stencil8, WMTPixelFormatBGRA8Unorm, WMTPixelFormatBGRA8Unorm_sRGB };
''' + 'enum { ' + ', '.join(dims) + ' };\n' + s[s.index('#define MAD_SWZ_IDENTITY'):].split('\n')[0].split('/*')[0] + '\n' + \
 'typedef struct { DXGI_FORMAT Format; int ViewDimension; UINT Shader4ComponentMapping; struct { UINT ' + ', '.join(fields) + '; float ResourceMinLODClamp; } ' + ', '.join(members) + '; } D3D12_SHADER_RESOURCE_VIEW_DESC;\n' + r'''
struct mad_device { int x; }; struct mad_descriptor { UINT64 gpu_va, texture_view_id, metadata; };
struct mad_resource { const char *name; UINT width, height; UINT64 gpu_resource_id; enum WMTTextureType tex_type; enum WMTPixelFormat tex_pf; UINT tex_mips, tex_layers; int is_depth, has_stencil; struct { DXGI_FORMAT Format; } desc; };
static LONG g_stencil_srv, g_srv_clamped; static float g_srv_clamp_max; static UINT asked;
static int mad_map_texture_format(DXGI_FORMAT f, int fl, enum WMTPixelFormat *o, int *d) { *d = 0; *o = f == DXGI_FORMAT_B8G8R8X8_UNORM_SRGB || f == DXGI_FORMAT_B8G8R8A8_UNORM_SRGB ? WMTPixelFormatBGRA8Unorm_sRGB : WMTPixelFormatBGRA8Unorm; return 1; }
static UINT64 mad_texture_view_id(struct mad_device *d, struct mad_resource *r, enum WMTTextureType w, UINT a, UINT b, UINT c, UINT e, enum WMTPixelFormat pf, UINT swz) { asked = swz; return 2; }
static void mad_view_list_add(struct mad_device *d, int u, struct mad_resource *r) { }
''' + func('static UINT mad_bgra4_swizzle(') + func('static int mad_bgrx_alpha_on(void) {', 0) + func('static int mad_format_is_bgrx(', 0) + func('static UINT mad_bgrx_swizzle(', 0) \
 + 'static void srv(ID3D12Device *This, struct mad_resource *r, const D3D12_SHADER_RESOURCE_VIEW_DESC *desc, struct mad_descriptor *e) {\n' + srv + r'''
static void look(DXGI_FORMAT tex, DXGI_FORMAT view, UINT map, float clamp, int nodesc) {
    struct mad_resource r = { "t", 64, 64, 1, WMTTextureType2DArray, WMTPixelFormatBGRA8Unorm, 4, 1 }; struct mad_descriptor e; D3D12_SHADER_RESOURCE_VIEW_DESC d; UINT c; int texel[6] = { 0, 255, 30, 20, 10, 0 };
    memset(&d, 0, sizeof d); r.desc.Format = tex; d.Format = view; d.ViewDimension = D3D12_SRV_DIMENSION_TEXTURE2D; d.Shader4ComponentMapping = map; d.Texture2D.MipLevels = 4; d.Texture2D.ResourceMinLODClamp = clamp; asked = MAD_SWZ_IDENTITY;
    srv(0, &r, nodesc ? 0 : &d, &e);
    for (c = 0; c < 4; c++) printf("%d%s", texel[(asked >> 8 * c) & 255], c < 3 ? "," : "  ");
}
#define DEF (0 | 1 << 3 | 2 << 6 | 3 << 9 | 1 << 12)
int main(void) {
    look(DXGI_FORMAT_B8G8R8X8_UNORM, DXGI_FORMAT_B8G8R8X8_UNORM, DEF, 0, 0);
    look(DXGI_FORMAT_B8G8R8X8_TYPELESS, DXGI_FORMAT_B8G8R8X8_UNORM_SRGB, DEF, 2, 0);
    look(DXGI_FORMAT_B8G8R8X8_UNORM, DXGI_FORMAT_UNKNOWN, 3 | 0 << 3 | 1 << 6 | 2 << 9 | 1 << 12, 0, 0);
    look(DXGI_FORMAT_B8G8R8X8_UNORM, 0, 0, 0, 1);
    printf("| "); look(DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_FORMAT_B8G8R8A8_UNORM, DEF, 0, 0); puts("");
    return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, want, what in ((None, '30,20,10,255  30,20,10,255  255,30,20,10  30,20,10,255  | 30,20,10,0', 'unset: alpha is 1 in every B8G8R8X8 view, and B8G8R8A8 keeps its own'),
                              ('0', '30,20,10,0  30,20,10,0  0,30,20,10  30,20,10,0  | 30,20,10,0', '0: the unused byte is alpha, as before')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_D3D12_BGRX_ALPHA'}
        if value: env['MADEIRA_D3D12_BGRX_ALPHA'] = value
        r = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=60)
        got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
sys.exit(bool(bad))
