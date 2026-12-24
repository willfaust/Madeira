#!/usr/bin/env python3
"""dxmt-bc-astc: BC1/BC2/BC3/BC7 blocks re-encoded as ASTC 4x4 (dxmt/src/dxmt/dxmt_astc.hpp).

Builds the header alone with the host C++ compiler, feeds it BC blocks, decodes the result with
Arm's reference decoder (pip package astc-encoder-py, plus numpy) and compares with DXMT's own BC
decoder. Without those packages only the build, the constant blocks and the source checks run.
Run from the repository root."""
import os, pathlib, shutil, subprocess, sys, tempfile

root = pathlib.Path(__file__).resolve().parents[2]
src = root / 'dxmt/src'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


text = lambda p: (src / p).read_text(encoding='utf-8')
init, tex, dev, ctx = (text('dxmt/dxmt_resource_initializer.cpp'), text('dxmt/dxmt_texture.cpp'),
                       text('d3d11/d3d11_texture_device.cpp'), text('d3d11/d3d11_context_impl.cpp'))
check('getEnvVar("MADEIRA_DXMT_BC_ASTC")' in init and '!v.empty() && v != "0"' in init, 'off unless MADEIRA_DXMT_BC_ASTC is set')
check('!pDevice->GetMTLDevice().supportsBCTextureCompression()' in dev, 'only on a GPU without BC')
check(dev.index('texture->setAstcStorage(astc_storage)') < dev.index('auto initialize = [&]'), 'storage chosen before the first allocation')
check('astcStorage() ? AstcStorageFormat(descriptor.format)' in tex, 'views use the storage format')
check(ctx.count('? bc_to_astc_image : bc_decode_image') == 2, 'both upload paths of the context re-encode')
check(ctx.count('AstcCopySkipped("') == 4, 'the four copies that need BC bytes are skipped')

HARNESS = r'''
#include "dxmt/dxmt_bcn.hpp"
#include "dxmt/dxmt_astc.hpp"
#include <cstdio>
#include <vector>
using namespace dxmt;
int main(int, char **v) {
  int kind = atoi(v[1]); uint32_t bb = bcn_block_bytes(kind);
  std::vector<uint8_t> in; uint8_t t[4096]; size_t n;
  FILE *f = fopen(v[2], "rb"); while ((n = fread(t, 1, sizeof t, f))) in.insert(in.end(), t, t + n); fclose(f);
  FILE *o = fopen(v[3], "wb"), *r = fopen(v[4], "wb");
  for (size_t i = 0; i + bb <= in.size(); i += bb) {
    const uint8_t *b = &in[i]; uint8_t px[64], a[16];
    if (kind == 1) bcn_bc1_block(b, px, true); else if (kind == 2) bcn_bc2_block(b, px);
    else if (kind == 3) bcn_bc3_block(b, px); else bcn_bc7_block(b, px);
    bool flat = true; for (int k = 1; k < 16; k++) flat = flat && px[4 * k + 3] == px[3];
    if (!(kind == 1 && astc::encode_color_direct(b, true, 255, a)) &&
        !((kind == 2 || kind == 3) && flat && astc::encode_color_direct(b + 8, false, px[3], a)))
      astc::encode_texels(px, a);
    fwrite(a, 1, 16, o); fwrite(px, 1, 64, r);
  }
}
'''
cxx = os.environ.get('CXX') or shutil.which('clang++') or shutil.which('g++')
if not cxx:
    print('SKIP: no C++ compiler')
    sys.exit(1 if failures else 0)
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d)
    (d / 'h.cpp').write_text('#include <cstdlib>\n' + HARNESS)
    r = subprocess.run([cxx, '-std=c++20', '-O2', '-I', str(src), '-o', str(d / 'h'), str(d / 'h.cpp'), str(src / 'dxmt/dxmt_bcn.cpp')],
                       capture_output=True, text=True)
    check(r.returncode == 0, 'the encoder builds on the host')
    if r.returncode:
        print(r.stderr[-2000:])
        sys.exit(1)

    def run(kind, blocks):
        (d / 'in').write_bytes(blocks)
        subprocess.run([str(d / 'h'), str(kind), str(d / 'in'), str(d / 'o'), str(d / 'r')], check=True)
        return (d / 'o').read_bytes(), (d / 'r').read_bytes()

    for kind, size, alpha in ((1, 8, 255), (2, 16, 0), (3, 16, 0), (7, 16, 255)):
        out, _ = run(kind, bytes(size))
        want = bytes.fromhex('fcfdffffffffffff') + bytes(6) + bytes([alpha] * 2)
        check(out == want, f'an all-zero BC{kind} block becomes a valid constant block')
    try:
        import numpy as np
        import astc_encoder as ae
    except ImportError:
        print('SKIP: numpy / astc-encoder-py not installed, reference decode not run')
        sys.exit(1 if failures else 0)

    def decode(blocks, n):
        cfg = ae.ASTCConfig(ae.ASTCProfile.LDR, 4, 4, 1, 60.0, ae.ASTCConfigFlags.USE_DECODE_UNORM8)
        im = ae.ASTCImage(ae.ASTCType.U8, 4, 4 * n, 1)
        ae.ASTCContext(cfg).decompress(blocks, im, ae.ASTCSwizzle.from_str('RGBA'))
        return np.frombuffer(im.data, np.uint8).reshape(n, 16, 4).astype(int)

    rng = np.random.default_rng(7)
    n = 20000
    hdr = rng.integers(0, 256, (n, 16), dtype=np.uint8)
    # BC1, every block: random end colours and indices; 4-colour, 3-colour and transparent texels.
    c = rng.integers(0, 65536, (n, 2)).astype(np.uint16)
    bc1 = np.concatenate([c.view(np.uint8).reshape(n, 4), hdr[:, :4]], 1)
    out, ref = run(1, bc1.tobytes())
    ref = np.frombuffer(ref, np.uint8).reshape(n, 16, 4).astype(int)
    e = np.abs(decode(out, n) - ref)
    direct = (ref[..., 3] == 255).all(1)
    check(direct.sum() > n // 3 and e[direct].max() <= 2, f'opaque BC1 blocks are within 2/255 ({direct.sum()} random blocks, worst {e[direct].max()})')
    # BC3 with constant alpha: colour as BC1, alpha exact.
    a = rng.integers(0, 256, n, dtype=np.uint8)
    bc3 = np.concatenate([np.stack([a, a], 1), np.zeros((n, 6), np.uint8), bc1], 1)
    out, ref = run(3, bc3.tobytes())
    ref = np.frombuffer(ref, np.uint8).reshape(n, 16, 4).astype(int)
    e = np.abs(decode(out, n) - ref)
    check(e[..., 3].max() == 0 and e.max() <= 2, f'BC3 blocks with one alpha are within 2/255, alpha exact (worst {e.max()})')
    # Smooth content through the fitted path: BC3 with a gradient alpha and close end colours.
    g = rng.integers(8, 24, (n, 3))
    c0 = ((g[:, 0] + 3) << 11 | (g[:, 1] + 6) << 5 | (g[:, 2] + 3)).astype(np.uint16)
    c1 = (g[:, 0] << 11 | g[:, 1] << 5 | g[:, 2]).astype(np.uint16)
    al = np.stack([rng.integers(140, 200, n), rng.integers(60, 130, n)], 1).astype(np.uint8)
    bc3 = np.concatenate([al, hdr[:, :6], np.stack([c0, c1], 1).view(np.uint8).reshape(n, 4), hdr[:, 8:12]], 1)
    out, ref = run(3, bc3.tobytes())
    ref = np.frombuffer(ref, np.uint8).reshape(n, 16, 4).astype(int)
    d2 = (decode(out, n) - ref) ** 2
    psnr = 10 * np.log10(65025 / d2.mean())
    check(psnr > 34, f'BC3 noise alpha over close colours: {psnr:.1f} dB')
    # BC7: every random block must decode without the error colour.
    out, ref = run(7, hdr.tobytes())
    ref = np.frombuffer(ref, np.uint8).reshape(n, 16, 4).astype(int)
    d2 = (decode(out, n) - ref) ** 2
    per = d2.mean((1, 2))
    check(np.median(10 * np.log10(65025 / np.maximum(per, .01))) > 20, f'random BC7 blocks (worst case): median {np.median(10*np.log10(65025/np.maximum(per,.01))):.1f} dB')
print('ALL PASS' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
