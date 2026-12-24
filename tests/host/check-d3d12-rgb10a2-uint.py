#!/usr/bin/env python3
"""d3d12-rgb10a2-uint (Dec 24 2026, PRAGMATA): madeira_rgb10a2_rewrite() in madeira-d3d12/src/unix/madeira_ags.cpp.

Metal has no vertex format for DXGI_FORMAT_R10G10B10A2_UINT, so the vertex shader unpacks the raw 32 bits itself.
1. The switch: off unless env MADEIRA_D3D12_RGB10A2_UINT = 1, in both shader cache keys, a way back to the game's own shader,
   and the raw vertex format only for the inputs the shader was rewritten for.
2. With LLVM 15 installed: a small vertex shader goes through the pass and is RUN, with a loadInput that returns what Metal
   would for MTLVertexFormatUInt (raw, 0, 0, 1); every component must come out as D3D12 defines it.
3. With DXC set (path of Microsoft's dxc): the same pass on a shader DXC compiled."""
import os, re, struct, subprocess, sys, tempfile

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..')
def src(p): return open(os.path.join(ROOT, p), encoding='utf-8').read()


def switches():
    ir, pe = src('madeira-d3d12/src/unix/madeira_ir_unix.mm'), src('madeira-d3d12/src/pe/madeira_d3d12.c')
    assert 'getenv("MADEIRA_D3D12_RGB10A2_UINT");\n        on = (v && v[0] == \'1\') ? 1 : 0;' in ir, 'off unless 1'
    assert 'env.packed_layout = v10_wanted ?' in ir and '"v10a"' in src('madeira-d3d12/src/unix/madeira_dxil_cache.h'), 'the DXIL cache key'
    assert 'mad_env_is_1("MADEIRA_D3D12_RGB10A2_UINT") ? ",v10" : ""' in pe, 'the shader cache identity'
    assert 'if (!output && v10_on) {' in ir and 'input = in0; v10_on = 0;' in ir, 'the way back to the original'
    assert 'if (vsin[j].attribute & MADEIRA_IR_VSIN_RGB10A2_UINT) fmt = 36;' in pe, 'the raw format only with the rewritten shader'
    assert ir.index('g_ir.IRObjectDestroy(input);', ir.index('done:')) < ir.index('free(v10_buf);'), 'the converter borrows the buffer'
    print('PASS: off by default, in both cache keys, falls back to the original shader and vertex format')


# ids: 0 POSITION (float), 1 INDEX rows {0, 1} packed, 2 INDEX2 uint4 (R8G8B8A8, not packed), 3 COLOR0 packed but read as float
SHADER = '''target datalayout = "e-m:e-p:32:32-i1:32-i8:32-i16:32-i32:32-i64:64-f16:32-f32:32-f64:64-n8:16:32:64"
target triple = "dxil-ms-dx"
define void @main() {{
{body}  ret void
}}
declare i32 @dx.op.loadInput.i32(i32, i32, i32, i8, i32)
declare float @dx.op.loadInput.f32(i32, i32, i32, i8, i32)
declare void @dx.op.storeOutput.i32(i32, i32, i32, i8, i32)
declare i32 @row()
!dx.entryPoints = !{{!0}}
!0 = !{{void ()* @main, !"main", !1, null, null}}
!1 = !{{!2, null, null}}
!2 = !{{!3, !4, !5}}
!3 = !{{i32 0, !"POSITION", i8 9, i8 0, !6, i8 0, i32 1, i8 3, i32 0, i8 0, null}}
!4 = !{{i32 1, !"INDEX", i8 5, i8 0, !7, i8 0, i32 2, i8 4, i32 1, i8 0, null}}
!5 = !{{i32 2, !"INDEX", i8 5, i8 0, !8, i8 0, i32 1, i8 4, i32 3, i8 0, null}}
!6 = !{{i32 0}}
!7 = !{{i32 0, i32 1}}
!8 = !{{i32 2}}
'''
MAIN = '''#include <cstdio>
#include <cstdlib>
#include <cstring>
#include "madeira_ir_abi.h"
extern "C" int madeira_rgb10a2_rewrite(const void *, size_t, const struct madeira_ir_input_layout *, void **, size_t *, char *, size_t);
int main(int c, char **v) {   /* in out name:index:format .. */
    FILE *f = fopen(v[1], "rb"); fseek(f, 0, SEEK_END); size_t n = ftell(f); rewind(f);
    void *b = malloc(n), *o; size_t on; char t[192];
    struct madeira_ir_input_layout L; memset(&L, 0, sizeof L);
    if (fread(b, 1, n, f) != n) return 9;
    for (int i = 3; i < c; i++) sscanf(v[i], "%31[^:]:%u:%u", L.el[L.n].semantic, &L.el[L.n].semantic_index, &L.el[L.n].format), L.n++;
    int rc = madeira_rgb10a2_rewrite(b, n, &L, &o, &on, t, sizeof t);
    printf("%d %s", rc, t);
    if (rc == 1) { f = fopen(v[2], "wb"); fwrite(o, 1, on, f); fclose(f); }
    return 0;
}
'''
RAW = [0x9ABCDEF1, 0x47654321]      # INDEX0, INDEX1
STUB = '''#include <stdio.h>
unsigned load(int op, int id, int row, signed char col, int u) __asm__("dx.op.loadInput.i32");
unsigned load(int op, int id, int row, signed char col, int u) {
    static const unsigned raw[2] = { 0x%xu, 0x%xu };
    if (id == 1) return col == 0 ? raw[row] : col == 3 ? 1 : 0;      /* MTLVertexFormatUInt: raw, 0, 0, 1 */
    return 1000 * id + 10 * row + col;
}
void store(int op, int id, int row, signed char col, unsigned v) __asm__("dx.op.storeOutput.i32");
void store(int op, int id, int row, signed char col, unsigned v) { printf("%%u ", v); }
int row(void) { return 1; }
extern void dxmain(void) __asm__("main_dx");
int main(void) { dxmain(); return 0; }
''' % tuple(RAW)


def container(bc):
    bc += b'\0' * (-len(bc) % 4)
    dxil = struct.pack('<II4sIII', 0x10060, 6 + len(bc) // 4, b'DXIL', 0x100, 16, len(bc)) + bc
    parts = [(b'PSV0', struct.pack('<I', 0)), (b'HASH', b'\1' * 20), (b'DXIL', dxil)]
    out, at, offs = b'', 32 + 4 * len(parts), []
    for cc, p in parts: offs.append(at + len(out)); out += cc + struct.pack('<I', len(p)) + p
    return b'DXBC' + b'\1' * 16 + struct.pack('<III', 1, at + len(out), len(parts)) + struct.pack(f'<{len(parts)}I', *offs) + out


def bitcode(d):
    assert struct.unpack_from('<I', d, 24)[0] == len(d) and b'HASH' not in d[:200], 'container'
    at = [o for o in struct.unpack_from(f"<{struct.unpack_from('<I', d, 28)[0]}I", d, 32) if d[o:o + 4] == b'DXIL'][0] + 8
    bo, bs = struct.unpack_from('<II', d, at + 16)
    return d[at + 8 + bo:at + 8 + bo + bs]


def the_pass():
    llvm = os.environ.get('LLVM15', '/usr/lib/llvm-15')
    if not os.path.exists(llvm + '/bin/llvm-as') or not os.path.exists(llvm + '/include/llvm/IR/Module.h'):
        print('SKIP: the pass itself (no LLVM 15 at ' + llvm + ')'); return
    inc = os.path.join(ROOT, 'madeira-d3d12/src')
    with tempfile.TemporaryDirectory() as t:
        def sh(*a): return subprocess.run(a, check=True, capture_output=True, text=True).stdout
        def w(n, s): open(f'{t}/{n}', 'wb' if isinstance(s, bytes) else 'w').write(s)
        def rd(n): return open(f'{t}/{n}', 'rb').read()
        w('main.cpp', MAIN); w('stub.c', STUB)
        sh(os.environ.get('CXX', 'c++'), '-std=c++17', '-fno-rtti', '-w', '-I' + llvm + '/include', '-I' + inc, t + '/main.cpp',
           inc + '/unix/madeira_ags.cpp', '-L' + llvm + '/lib', '-Wl,-rpath,' + llvm + '/lib', '-lLLVM-15', '-o', t + '/rw')
        layout = ['POSITION:0:6', 'index:0:25', 'INDEX:1:25', 'INDEX:2:30']      # semantics ignore case
        def go(body, layout=layout):
            w('s.ll', SHADER.format(body=body)); sh(llvm + '/bin/llvm-as', '-opaque-pointers=0', t + '/s.ll', '-o', t + '/s.bc')
            w('s.dxbc', container(rd('s.bc')))
            return sh(t + '/rw', t + '/s.dxbc', t + '/o.dxbc', *layout)
        def load(n, id, row, col): return f'  %{n} = call i32 @dx.op.loadInput.i32(i32 4, i32 {id}, i32 {row}, i8 {col}, i32 undef)\n'
        def store(n): return f'  call void @dx.op.storeOutput.i32(i32 5, i32 0, i32 0, i8 0, i32 %{n})\n'
        reads = [(1, r, c) for r in (0, 1) for c in range(4)] + [(2, 0, c) for c in range(4)]
        body = ''.join(load(f'v{i}', *x) for i, x in enumerate(reads)) + '  %dyn = call i32 @row()\n' + load('d', 1, '%dyn', 2)
        r = go(body + ''.join(store(f'v{i}') for i in range(len(reads))) + store('d'))
        assert r.startswith('1 9 read(s)'), r
        w('o.bc', bitcode(rd('o.dxbc')))
        ll = sh(llvm + '/bin/llvm-dis', '-opaque-pointers=0', t + '/o.bc', '-o', '-')
        sh(llvm + '/bin/opt', '-opaque-pointers=0', '-passes=verify', t + '/o.bc', '-o', '/dev/null')
        ll = re.sub(r'^target .*\n', '', ll, flags=re.M).replace('@main', '@main_dx')
        w('run.ll', ll)
        sh(llvm + '/bin/clang', '-w', '-mllvm', '-opaque-pointers=0', '-Xclang', '-no-opaque-pointers', t + '/run.ll', t + '/stub.c', '-o', t + '/run')
        got = [int(x) for x in sh(t + '/run').split()]
        d3d = lambda raw, c: raw >> 30 if c == 3 else raw >> (10 * c) & 1023
        want = [d3d(RAW[r], c) if i == 1 else 2000 + c for i, r, c in reads] + [d3d(RAW[1], 2)]
        assert got == want, (got, want)
        assert go(body, ['POSITION:0:6', 'INDEX:0:30', 'INDEX:1:30', 'INDEX:2:30']).startswith('0'), 'no packed element: left alone'
        assert go(load('a', 2, 0, 1)).startswith('0'), 'the packed input is not read: left alone'
        assert go('  %dyn = call i32 @row()\n' + load('a', 1, '%dyn', 1), ['INDEX:0:25', 'INDEX:1:30']).startswith('-1'), 'mixed rows'
        assert go('  %a = call float @dx.op.loadInput.f32(i32 4, i32 1, i32 0, i8 0, i32 undef)\n').startswith('-1'), 'read as float'
        print('PASS: every component comes out as D3D12 defines it; other inputs and shaders are left alone')
        dxc = os.environ.get('DXC')
        if not dxc: print('SKIP: a shader from DXC (set DXC to its path)'); return
        w('v.hlsl', 'float4x4 b[1024]; float4 main(float3 p : POSITION, uint3 i0 : INDEX0, uint4 i1 : INDEX1, uint4 w : BLENDWEIGHT) : SV_Position\n'
                    '{ return mul(b[i0.x], float4(p, 1)) * w.x + mul(b[i0.z], float4(p, 1)) * w.y + mul(b[i1.y + i1.w], float4(p, 1)) * w.z; }')
        sh(dxc, '-T', 'vs_6_6', '-E', 'main', t + '/v.hlsl', '-Fo', t + '/s.dxbc')
        r = sh(t + '/rw', t + '/s.dxbc', t + '/o.dxbc', 'POSITION:0:6', 'INDEX:0:25', 'INDEX:1:25', 'BLENDWEIGHT:0:28')
        assert r.startswith('1 4 read(s)'), r
        w('o.bc', bitcode(rd('o.dxbc')))
        sh(llvm + '/bin/opt', '-opaque-pointers=0', '-passes=verify', t + '/o.bc', '-o', '/dev/null')
        print('PASS: a skinning shader from DXC: ' + r)


if __name__ == '__main__':
    switches()
    the_pass()
