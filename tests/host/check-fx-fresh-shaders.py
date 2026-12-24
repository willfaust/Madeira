#!/usr/bin/env python3
"""fx-fresh-shaders: every shader inside an effect (fx_2_0, fx_4_0) is the one the same function gives when compiled alone.

Always: fx.c resets the compile state before each shader, behind MADEIRA_FX_FRESH_SHADERS.
With VKD3D_COMPILER set to a vkd3d-compiler built from wine/libs/vkd3d, an effect with four shaders is compiled with the
fix on and off: on, all four match; off, the later ones carry constants of the earlier ones (the bug)."""
from pathlib import Path
import os
import re
import struct
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'wine/libs/vkd3d/libs/vkd3d-shader/fx.c').read_text(encoding='utf-8', errors='replace')
fn = src[src.index('static bool compile_shader('):]
fn = fn[:fn.index('\n}\n')]
assert 'MADEIRA_FX_FRESH_SHADERS' in src
assert fn.index('reset_effect_compile_state(ctx)') < fn.index('hlsl_emit_vsir('), 'the reset must come before the compile'

EFFECT = '''float4x4 m : WORLDVIEWPROJ;
float4 tint;
texture t;
sampler s = sampler_state { Texture = <t>; MinFilter = LINEAR; };
void vs1(float4 p : POSITION, float2 u : TEXCOORD0, out float4 o : POSITION, out float2 ou : TEXCOORD0) { o = p * 2.5 + 0.25; ou = u * 3.0; }
void vs2(float4 p : POSITION, float2 u : TEXCOORD0, out float4 o : POSITION, out float2 ou : TEXCOORD0) { o = mul(p, m); ou = u + tint.xy; }
float4 ps1(float2 u : TEXCOORD0) : COLOR { return tex2D(s, u) * 0.125; }
float4 ps2(float2 u : TEXCOORD0) : COLOR { return tex2D(s, u) * tint + float4(0.75, 0.5, 0.0, 1.0); }
technique A {
 pass P0 { VertexShader = compile vs_2_0 vs1(); PixelShader = compile ps_2_0 ps1(); }
 pass P1 { VertexShader = compile vs_2_0 vs2(); PixelShader = compile ps_2_0 ps2(); }
}
'''

EFFECT4 = '''cbuffer cb { float4x4 m; float4 tint; };
Texture2D t; SamplerState s;
float4 vs1(float4 p : POSITION) : SV_Position { return p * 2.5 + tint; }
float4 vs2(float4 p : POSITION) : SV_Position { return mul(p, m); }
float4 ps1(float4 p : SV_Position) : SV_Target { return t.Sample(s, p.xy) * 0.125; }
float4 ps2(float4 p : SV_Position) : SV_Target { float4 a[2]; a[0] = t.Sample(s, p.xy); a[1] = tint; return a[int(p.x) & 1] + float4(0.75, 0.5, 0.0, 1.0); }
technique10 A { pass P0 { SetVertexShader(CompileShader(vs_4_0, vs1())); SetPixelShader(CompileShader(ps_4_0, ps1())); } pass P1 { SetVertexShader(CompileShader(vs_4_0, vs2())); SetPixelShader(CompileShader(ps_4_0, ps2())); } }
'''


def code(blob):
    """The shader's instructions without its comments (the constant table is one)."""
    w = struct.unpack('<%dI' % (len(blob) // 4), blob[:len(blob) // 4 * 4])
    out, i = [w[0]], 1
    while w[i] != 0xffff:
        if w[i] & 0xffff == 0xfffe:
            i += 1 + (w[i] >> 16 & 0x7fff)
            continue
        out.append(w[i])
        i += 1
    return tuple(out)


compiler = os.environ.get('VKD3D_COMPILER')
if not compiler:
    print('OK: the reset is in place (SKIP: set VKD3D_COMPILER to compile a sample effect)')
    sys.exit(0)
with tempfile.TemporaryDirectory() as tmp:
    fx, out = Path(tmp) / 'a.fx', Path(tmp) / 'a.out'
    fx.write_text(EFFECT)

    def run(profile, fmt, entry=None, off=False):
        env = dict(os.environ)
        env.pop('MADEIRA_FX_FRESH_SHADERS', None)
        if off:
            env['MADEIRA_FX_FRESH_SHADERS'] = '0'
        cmd = [compiler, '-x', 'hlsl', '-p', profile, '-b', fmt, str(fx), '-o', str(out)] + (['-e', entry] if entry else [])
        subprocess.run(cmd, env=env, check=True, capture_output=True)
        return out.read_bytes()

    alone = [code(run(p, 'd3d-bytecode', e)) for e, p in
             (('vs1', 'vs_2_0'), ('ps1', 'ps_2_0'), ('vs2', 'vs_2_0'), ('ps2', 'ps_2_0'))]

    def inside(off):
        d = run('fx_2_0', 'fx', off=off)
        found = [code(d[i:]) for i in range(0, len(d) - 3, 4) if d[i:i + 4] in (b'\0\2\xfe\xff', b'\0\2\xff\xff')]
        return [a in found for a in alone]

    assert inside(False) == [True] * 4, inside(False)
    assert inside(True) == [True, False, False, False], inside(True)
    fx.write_text(EFFECT4)

    def shdr(d):
        n = struct.unpack_from('<I', d, 28)[0]
        for o in struct.unpack_from('<%dI' % n, d, 32):
            if d[o:o + 4] == b'SHDR':
                return d[o + 8:o + 8 + struct.unpack_from('<I', d, o + 4)[0]]

    alone4 = [shdr(run(p, 'dxbc-tpf', e)) for e, p in
              (('vs1', 'vs_4_0'), ('ps1', 'ps_4_0'), ('vs2', 'vs_4_0'), ('ps2', 'ps_4_0'))]

    def inside4(off):
        d = run('fx_4_0', 'fx', off=off)
        return [shdr(d[m.start():]) == a for m, a in zip(re.finditer(b'DXBC', d), alone4)]

    assert inside4(False) == [True] * 4, inside4(False)
    assert inside4(True) == [True, False, False, False], inside4(True)
print('OK: each shader of an effect is the one it is alone; without the fix three of four are not')
