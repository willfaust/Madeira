# Madeira's Wine patches

Changes to Wine (the `wine` submodule) that live in this repository until
they are in Wine's own repository. `apply.sh` applies them, in file-name
order, to the `wine` working tree before `build/wine-pe/build-modules.sh`
and `build/wine-i386/build.sh` build Wine modules; it skips a patch that is
already applied, and `apply.sh --revert` takes them out. The `wine`
submodule pin does not change.

| Patch | Purpose | Kill switch | Host test |
|---|---|---|---|
| `0001-winegstreamer-software-video-output.patch` | Defaults `winegstreamer`'s `video_decoder` MFT (`msmpeg2vdec.dll`) to CPU 2D-buffer software output (`MF_SA_D3D_AWARE=0`, `MF_SA_D3D11_AWARE=0`, `MFT_OUTPUT_STREAM_PROVIDES_SAMPLES`) with an enlarged `(16, 32)` sample allocator pool and in-place handling for caller-supplied `samples->pSample`, so DXMT/ElectraPlayer decode H.264 via VideoToolbox without D3D11 NV12 textures or `MF_E_SAMPLEALLOCATOR_EMPTY`. | `MADEIRA_MF_D3D_VIDEO=1` (restores stock D3D11-aware video output) | `tests/host/check-wine-patches.py` |

A patch must apply on the current `wine` pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).
