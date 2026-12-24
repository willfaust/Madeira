# Madeira's DXMT patches

Changes to DXMT (the `dxmt` submodule) that live in this repository until
they are in DXMT's own repository. `apply.sh` applies them, in file-name
order, to the `dxmt` working tree before `build/dxmt-ios/build.sh` (the
native Direct3D 9 frontend in `libdxmt_combined.a`),
`build/wine-i386/build.sh` (the 32-bit DLLs) and
`build/windows-runtime/build.sh` (the 64-bit DLLs) build DXMT; it skips a
patch that is already applied, and `apply.sh --revert` takes them out. The
`dxmt` submodule pin does not change.

| Patch | What it fixes |
|---|---|
| `0001-d3d9-index-range-per-draw.patch` | A 32-bit Direct3D 9 indexed draw copies only the index bytes it reads, instead of the whole index buffer before every draw after a lock (Call of Duty: Black Ops drew at 2 to 20 FPS). `env.MADEIRA_D3D9_INDEX_RANGE = 0` goes back to the whole copy. Checked by `tests/host/check-d3d9-index-range.py` |
| `0002-d3d11-video-device-fallback.patch` | With `env.MADEIRA_D3D11_NO_VIDEO_DEVICE = 1`, refuse a Direct3D 11 device explicitly requested for video so Unity can fall back to CPU-backed Media Foundation samples. Ordinary rendering devices still work. |
| `0027-d3d9-vertex-range-per-draw.patch` | From BCD (BCD Material; off by default, on for Resident Evil 4 (2005) through the catalog test row): with `env.DXMT_D9_VB_RANGE = 1`, a 32-bit Direct3D 9 non-indexed draw (DrawPrimitive, fans included) copies only the vertices it reads of each bound vertex buffer, instead of the whole buffer before every draw after a lock (Resident Evil 4 (2005) drew at 4 FPS copying a 3.8 MB buffer about 210 times a frame). The vertex counterpart of the index range, with its rules; a stream that cannot be trusted with a range (instancing, a stride of 0, an element past the stride, one buffer on two streams) keeps the whole copy. `[d3d9-vertex-range]` lines in the log. Checked by `tests/host/check-dxmt-d9-vb-range.py` |
| `0028-dxmt-update-subresource-staging.patch` | From BCD (BCD Material; off by default, on for FIFA 23 through the catalog test row): with `env.DXMT_UPDATE_SUBRESOURCE_STAGING = 1`, UpdateSubresource goes through a staging copy. |
| `0029-dxmt-layer-format-safe.patch` | From BCD (BCD Material; off by default, on for Warcraft III through the catalog test row): with `env.DXMT_LAYER_FORMAT_SAFE = 1`, a swap chain layer format Metal cannot show falls back to a safe one. |
| `0030-dxmt-buffer-rtv-empty.patch` | From BCD (BCD Material; off by default, on for Battlefield 3 through the catalog test row): with `env.MADEIRA_BUFFER_RTV_EMPTY = 1`, a buffer render target view with no elements no longer fails. |
| `0031-dxmt-mtl-tex-fail.patch` | From BCD (BCD Material; off by default, no test row): with `env.DXMT_MTL_TEX_FAIL = 1`, a failed Metal texture creation is reported to the game instead of crashing. Not compiled before 230. |
| `0032-dxmt-framegen-live.patch` | Frame generation made live inside the existing setting (off unless a game turns Frame generation on; MetalFX, iOS 26 and later). Includes Porthole-derived gates (GPL-3.0-or-later, credited in the source comment and in THIRD-PARTY-NOTICES.md). |
| `0034-dxmt-bc-astc.patch` | With `env.MADEIRA_DXMT_BC_ASTC = 1` (off by default, on for named games in `TestDefaults.moreGames`), Direct3D 11 BC1/BC2/BC3/BC7 textures that are only sampled are stored as ASTC 4x4 instead of RGBA8 on a GPU without BC (A14 to A16 iPhones): a quarter of the memory. Checked by `tests/host/check-dxmt-astc.py`. |
| `0035-dxmt-ring-trim.patch` | With `env.MADEIRA_DXMT_RING_TRIM = 1` (off by default, on for named games), finished upload blocks are freed after 32 submissions instead of 300, at once when nothing is left to upload, and at most about 128 MB of creation-time uploads wait for the GPU. Checked by `tests/host/check-dxmt-ring-trim.py`. |

A patch must apply on the current `dxmt` pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).

0012 pass-time-trace-samplebuf (camhawk): the pass-time counter sample buffer asked for 131072 B (limit 32768), so the trace never started on A.A.U.; now 1024 slots.

0026 ps-pair-types (camhawk): airconv declares a pixel shader input with the paired vertex shader's type (env.MADEIRA_PS_PAIR_TYPES = 1; off = log lines only). Used by Pacific Drive's list v2; the D3D12 side is madeira-d3d12/src/unix/madeira_ir_unix.mm.
