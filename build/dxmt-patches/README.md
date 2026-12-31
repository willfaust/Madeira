# Madeira's DXMT patches

Changes to DXMT (the `dxmt` submodule) that live in this repository until
they are in DXMT's own repository. `apply.sh` applies them, in file-name
order, to the `dxmt` working tree before `build/dxmt-ios/build.sh` (the
native Direct3D 9 frontend in `libdxmt_combined.a`),
`build/wine-i386/build.sh` (the 32-bit DLLs) and
`build/windows-runtime/build.sh` (the 64-bit DLLs) build DXMT; it skips a
patch that is already applied, and `apply.sh --revert` takes them out. The
`dxmt` submodule pin does not change. The current marked pin already includes
0001 through 0114. Only later patches are applied or reverted there.

| Patch | What it fixes |
|---|---|
| `0115-d3d9-nv12.patch` | With `env.MADEIRA_D3D9_NV12 = 1`, a 64-bit game can open DXVA2 video surfaces on D3D9Ex and display the shared target with D3D11. Tested with WARRIORS OROCHI 3 Ultimate. See `tests/host/check-d3d9-video.py`. |
| `0058-dxmt-shader-fixes.patch` | Nine faults in the Direct3D 10/11 shader translator: repaired. On by default, `env.MADEIRA_DXMT_SHADER_FIXES = 0` turns it off. Checked by `tests/host/check-dxmt-shader-fixes.py`. |
| `0109-vis-merge.patch` | From Will Faust (willfaust/Madeira, app-store-target, engine/patches/dxmt/0003): a visibility query no longer counts the draws of a later render pass that DXMT joined to its own. On by default, `env.MADEIRA_DXMT_VIS_MERGE = 0` turns it off. Checked by `tests/host/check-dxmt-vis-merge.py`. |
| `0045-dxmt-getdata-rest.patch` | With `env.MADEIRA_D3D11_GETDATA_PARK = 2` (off by default, on for named games through the catalog test row), a thread that asks the same Direct3D 11 event or occlusion query again and again sleeps on the CPU fence of that work, at most 0.5 ms a time, instead of keeping a core busy until the GPU is done. 1 stays the yielding park of `0021` (from upstream PR 680). Needs `0021`. |
| `0059-dxmt-d3d9-varyings.patch` | Direct3D 9: objects are not drawn when the pixel shader reads a value the vertex shader does not write: repaired. On by default, `env.MADEIRA_D3D9_VARYINGS = 0` turns it off. Checked by `tests/host/check-dxmt-d3d9-varyings.py`. |
| `0001-d3d9-index-range-per-draw.patch` | A 32-bit Direct3D 9 indexed draw copies only the index bytes it reads, instead of the whole index buffer before every draw after a lock (Call of Duty: Black Ops drew at 2 to 20 FPS). `env.MADEIRA_D3D9_INDEX_RANGE = 0` goes back to the whole copy. Checked by `tests/host/check-d3d9-index-range.py` |
| `0060-dxmt-d3d9-state-fixes.patch` | Direct3D 9: saved states give back values the game never saved, and a clear can use the wrong colour setting: repaired. On by default, `env.MADEIRA_D3D9_BLOCK_CONSTANTS = 0` turns it off. Checked by `tests/host/check-d3d9-clear-srgb.py` and `tests/host/check-d3d9-recorded-constants.py`. |
| `0002-d3d11-video-device-fallback.patch` | With `env.MADEIRA_D3D11_NO_VIDEO_DEVICE = 1`, refuse a Direct3D 11 device explicitly requested for video so Unity can fall back to CPU-backed Media Foundation samples. Ordinary rendering devices still work. |
| `0061-dxmt-hook-once.patch` | An overlay or mod that hooks Present sees each frame twice: repaired. On by default, `env.MADEIRA_DXMT_HOOK_ONCE = 0` turns it off. Checked by `tests/host/check-dxmt-hook-once.py`. |
| `0110-small-buffers.patch` | From Will Faust (same branch, dxmt/0010), reworked: with `env.MADEIRA_DXMT_SMALL_BUFFERS = 1` (off by default, on for named games through the catalog test row) a small dynamic Direct3D 11 buffer gets a whole page only when the game writes it often. Checked by `tests/host/check-dxmt-small-buffers.py`. |
| `0027-d3d9-vertex-range-per-draw.patch` | From BCD (BCD Material; off by default, on for Resident Evil 4 (2005) through the catalog test row): with `env.DXMT_D9_VB_RANGE = 1`, a 32-bit Direct3D 9 non-indexed draw (DrawPrimitive, fans included) copies only the vertices it reads of each bound vertex buffer, instead of the whole buffer before every draw after a lock (Resident Evil 4 (2005) drew at 4 FPS copying a 3.8 MB buffer about 210 times a frame). The vertex counterpart of the index range, with its rules; a stream that cannot be trusted with a range (instancing, a stride of 0, an element past the stride, one buffer on two streams) keeps the whole copy. `[d3d9-vertex-range]` lines in the log. Checked by `tests/host/check-dxmt-d9-vb-range.py` |
| `0062-dxmt-mt-unlock-owner.patch` | Turning multithread protection on during a draw locks the device for good: repaired. On by default, `env.MADEIRA_D3D11_MT_UNLOCK_OWNER = 0` turns it off. Checked by `tests/host/check-dxmt-mt-unlock-owner.py`. |
| `0037-d3d9-nfsw-batch.patch` | From ssbert8 (Madeira fork commit 41f72cbd, GPL-3.0-or-later; on for Need for Speed World through the catalog test row): with `env.MADEIRA_NFSW_BATCH = 1`, nfsw.exe on the native 32-bit Direct3D 9 route (`env.MADEIRA_D3D9 = native`) sends up to eight indexed triangle-list draws and the state calls between them in one WoW64 call. `c` is the synchronous control run with the same device-lifetime fix; `0` or unset is the stock path. Errors inside a batch are reported late, then batching stops. `[nfsw-batch]` lines in the log. Checked by `tests/host/check-d3d9-nfsw-batch.py` |
| `0063-dxmt-ds-staging.patch` | A STAGING texture in a depth-stencil format cannot be made: repaired. On by default, `env.MADEIRA_DXMT_DS_STAGING = 0` turns it off. Checked by `tests/host/check-dxmt-ds-staging.py`. |
| `0028-dxmt-update-subresource-staging.patch` | From BCD (BCD Material; off by default, on for FIFA 23 through the catalog test row): with `env.DXMT_UPDATE_SUBRESOURCE_STAGING = 1`, UpdateSubresource goes through a staging copy. |
| `0064-dxmt-mesh-index-key.patch` | Geometry and tessellation pipelines keep the index format of an earlier draw: repaired. On by default, `env.MADEIRA_DXMT_MESH_INDEX_KEY = 0` turns it off. Checked by `tests/host/check-dxmt-mesh-index-key.py`. |
| `0111-unreal-rhi.patch` | From Will Faust (same branch, dxmt/0008): with `env.MADEIRA_UNREAL_RHI_THREAD = 1` (off by default) a 64-bit Unreal game makes its Direct3D 11 calls on a thread of their own. Checked by `tests/host/check-dxmt-unreal-rhi.py`. |
| `0029-dxmt-layer-format-safe.patch` | From BCD (BCD Material; off by default, on for Warcraft III through the catalog test row): with `env.DXMT_LAYER_FORMAT_SAFE = 1`, a swap chain layer format Metal cannot show falls back to a safe one. |
| `0065-dxmt-bc-copy-clamp.patch` | A whole 4x4 block copied into a small BC level is dropped: repaired. On by default, `env.MADEIRA_DXMT_BC_COPY_CLAMP = 0` turns it off. Checked by `tests/host/check-dxmt-bc-copy-clamp.py`. |
| `0030-dxmt-buffer-rtv-empty.patch` | From BCD (BCD Material; off by default, on for Battlefield 3 through the catalog test row): with `env.MADEIRA_BUFFER_RTV_EMPTY = 1`, a buffer render target view with no elements no longer fails. |
| `0066-dxmt-cb-full-range.patch` | A plain *SetConstantBuffers keeps the range of an earlier *SetConstantBuffers1: repaired. On by default, `env.MADEIRA_DXMT_CB_FULL_RANGE = 0` turns it off. Checked by `tests/host/check-dxmt-cb-full-range.py`. |
| `0041-dxmt-tess-limits.patch` | Upstream DXMT 8377538, 583210c and 5be53a7 (Feifan He, Nov 25 2026) behind `env.MADEIRA_DXMT_TESS_LIMITS = 1` (off by default): the packed tessellation payload, the mesh workgroup maximum for every patch of a group, and the quad domain's workload count. Such shaders go to their own cache file (`_tess2`). |
| `0067-dxmt-null-sampler.patch` | A slot without a sampler reads the nearest texel of the top level: repaired. On by default, `env.MADEIRA_DXMT_NULL_SAMPLER = 0` turns it off. Checked by `tests/host/check-dxmt-null-sampler.py`. |
| `0042-dxmt-replay-slots.patch` | From Mullion 999f30a (dttdrv, LGPL-2.1-or-later), reworked: with `env.MADEIRA_DXMT_REPLAY_SLOTS = 1` (off by default) the immediate context does not write into a dynamic buffer that a command list still owns, so a list run twice does not draw with overwritten data. |
| `0068-dxmt-uav-only-size.patch` | A pass with only UAVs is cut to the size of its first viewport: repaired. On by default, `env.MADEIRA_DXMT_UAV_ONLY_SIZE = 0` turns it off. Checked by `tests/host/check-dxmt-uav-only-size.py`. |
| `0031-dxmt-mtl-tex-fail.patch` | From BCD (BCD Material; off by default, no test row): with `env.DXMT_MTL_TEX_FAIL = 1`, a failed Metal texture creation is reported to the game instead of crashing. Not compiled before 230. |
| `0069-dxmt-variant-lock.patch` | One shader's variant table is changed by two threads at once: repaired. On by default, `env.MADEIRA_DXMT_VARIANT_LOCK = 0` turns it off. Checked by `tests/host/check-dxmt-variant-lock.py`. |
| `0040-dxmt-state-skip.patch` | With `env.MADEIRA_DXMT_STATE_SKIP = 1` (off by default, no game yet), Direct3D 11 state that a game sets again without changing it is not sent again, and a depth-stencil texture's initial data is split and written at once. Ported from BOR1NG's Mullion commits 145cb76e, 79f6b6e1, cb7ecf22, 952ac851, 0b7b613f and 75d828aa (LGPL-2.1-or-later). Applies after 0036 to 0039, or without them. |
| `0070-dxmt-so-components.patch` | Stream output writes the wrong parts of packed outputs, or none: repaired. On by default, `env.MADEIRA_DXMT_SO_COMPONENTS = 0` turns it off. Checked by `tests/host/check-dxmt-so-components.py`. |
| `0032-dxmt-framegen-live.patch` | Frame generation made live inside the existing setting (off unless a game turns Frame generation on; MetalFX, iOS 26 and later). Includes Porthole-derived gates (GPL-3.0-or-later, credited in the source comment and in THIRD-PARTY-NOTICES.md). |
| `0071-dxmt-so-pipeline-key.patch` | Two stream-output declarations share the first one's pipeline: repaired. On by default, `env.MADEIRA_DXMT_SO_PIPELINE_KEY = 0` turns it off. Checked by `tests/host/check-dxmt-so-pipeline-key.py`. |
| `0034-dxmt-bc-astc.patch` | With `env.MADEIRA_DXMT_BC_ASTC = 1` (off by default, on for named games in `TestDefaults.moreGames`), Direct3D 11 BC1/BC2/BC3/BC7 textures that are only sampled are stored as ASTC 4x4 instead of RGBA8 on a GPU without BC (A14 to A16 iPhones): a quarter of the memory. Checked by `tests/host/check-dxmt-astc.py`. |
| `0072-dxmt-bc-staging-copy.patch` | Block-compressed copies into a STAGING texture land in the wrong place or are not done: repaired. On by default, `env.MADEIRA_DXMT_BC_STAGING_COPY = 0` turns it off. Checked by `tests/host/check-dxmt-bc-staging-copy.py`. |
| `0046-dxmt-astc-clamp.patch` | With `env.MADEIRA_DXMT_ASTC_CLAMP = N` (default 0 = off, on for Totally Reliable Delivery Service through its list) on top of 0034, a texture stored as ASTC that arrives with its data loses up to N top detail levels, never below 256 pixels on the longer side; ASTC storage then also works together with `d3d11.mipClampBC`. Needs 0034. Checked by `tests/host/check-dxmt-astc-clamp.py`. |
| `0073-dxmt-null-view-clear.patch` | Clearing a null depth or UAV view crashes: repaired. On by default, `env.MADEIRA_DXMT_NULL_VIEW_CLEAR = 0` turns it off. Checked by `tests/host/check-dxmt-null-view-clear.py`. |
| `0035-dxmt-ring-trim.patch` | With `env.MADEIRA_DXMT_RING_TRIM = 1` (off by default, on for named games), finished upload blocks are freed after 32 submissions instead of 300, at once when nothing is left to upload, and at most about 128 MB of creation-time uploads wait for the GPU. Checked by `tests/host/check-dxmt-ring-trim.py`. |
| `0074-dxmt-finish-queries.patch` | FinishCommandList walks a map while it is emptied: repaired. On by default, `env.MADEIRA_DXMT_FINISH_QUERIES = 0` turns it off. Checked by `tests/host/check-dxmt-finish-queries.py`. |
| `0038-dxmt-swap-init-fail.patch` | From BCD (BCD Material; off by default, no test row): with `env.MADEIRA_SWAP_INIT_FAIL = 1`, a swap chain whose back buffer could not be made answers the error instead of a chain without a buffer. The failure is logged as `[swap-init]` with or without the switch. |
| `0075-dxmt-tasks-stop.patch` | Closing a D3D11 or D3D9 device can hang for ever (lost wake-up): repaired. On by default, `env.MADEIRA_DXMT_TASKS_STOP_WAKEUP = 0` turns it off. Checked by `tests/host/check-dxmt-tasks-stop.py`. |
| `0039-dxmt-ctx-serialize.patch` | From BCD (BCD Material; off by default, no test row): with `env.MADEIRA_D3D11_SERIALIZE = 1`, the Direct3D 11 immediate context starts multithread protected, as if the game had called SetMultithreadProtected(TRUE). |
| `0076-dxmt-clear3d-once.patch` | Clearing a 3D texture (UAV) does the work once per slice too often: repaired. On by default, `env.MADEIRA_DXMT_CLEAR3D_ONCE = 0` turns it off. Checked by `tests/host/check-dxmt-clear3d-once.py`. |
| `0047-nvapi-null-gpu.patch` | From BCD (BCD Material; off by default, no test row): with `env.MADEIRA_NVAPI_NULL_GPU = 1`, `nvapi64.dll` answers the GPU questions asked with a null handle for the first GPU, instead of refusing them, and reports one P0 performance state. `env.MADEIRA_NVAPI_DEVICE_ID` sets the PCI device id. |
| `0077-dxmt-edr-defaults.patch` | iOS display queries leave their answers unwritten: repaired. On by default, `env.MADEIRA_DXMT_EDR_DEFAULTS = 0` turns it off. Checked by `tests/host/check-dxmt-edr-defaults.py`. |
| `0112-list-growth.patch` | From Recall (AsherJN/recall, `patches/dxmt-shader-list-growth.patch`, LGPL-2.1-or-later): the list a Direct3D 10/11 shader is read into grows by half instead of 1 KB at a time, which copied the whole list for every kilobyte of a large shader. On by default, `env.MADEIRA_DXMT_LIST_GROWTH = 0` turns it off. Checked by `tests/host/check-dxmt-list-growth.py`. |
| `0048-gs-input-siv.patch` | From BCD (BCD Material; on by default, no test row): a geometry shader may read `SV_RenderTargetArrayIndex` and `SV_ViewportArrayIndex`; the converter stopped the game there. `env.MADEIRA_GS_INPUT_SIV = 0` restores the stop. |
| `0078-dxmt-vd-leak.patch` | D3D12 pipelines with an input layout leak their vertex descriptor: repaired. On by default, `env.MADEIRA_DXMT_CREATE_DRAIN = 0` turns it off. Checked by `tests/host/check-dxmt-create-release.py`. |
| `0036-dxmt-nil-pso-skip.patch` | With `env.MADEIRA_DXMT_NIL_PSO_SKIP = 1` (off by default, no game yet), draws and dispatches after a pipeline that failed to build (a nil SetPSO) are skipped until the next real pipeline, instead of drawing with no pipeline (a GPU hang) or, in Direct3D 11, with the previous one. The nil pipeline is logged as `[nil-pso-skip]` either way. Reworked from icey9527's Madeira-15.6 commits c5fa0477 and aa80acc7. |
| `0079-dxmt-presenter-free.patch` | Every swapchain leaves its Presenter behind: repaired. Off by default, `env.MADEIRA_DXMT_PRESENTER_FREE = 1` turns it on. Checked by `tests/host/check-dxmt-presenter-free.py`. |
| `0056-dxmt-screen-fx.patch` | The hook for the player's screen effects (Game details › Display › Screen effects): the present path calls the app's `madeira_sfx_apply` on each picture just before it is presented (generated frames too), and the layer's drawables are readable while an effect is on. Nothing happens while none is. Off: `env.MADEIRA_SCREEN_FX = 0`. Checked by `tests/host/check-screen-effects.py`. |
| `0057-dxmt-video-frames.patch` | The hooks for Smooth motion (Game details › Display), on top of 0056: `nextDrawable`, the presents and the commit call the app's `madeira_vframes_*` (VideoFrames.m), which hands out a stand-in for the drawable and presents it from a worker with iOS 26's interpolated pictures. FPS limits hold the game's own frames through the present limiter. One check per call while it is off. Off: `env.MADEIRA_VIDEO_FRAMES = 0`. Checked by `tests/host/check-video-frames.py`. |
| `0113-dxmt-lossless-scaling.patch` | From BCD (BCD Material), after Porthole's patches 0189, 0191 and 0197 (GPL-3.0-or-later) and lsfg-vk 1.0.0 (MIT): Lossless Scaling's frame generation (Game details › Display) runs in the Direct3D 11 swap chain, from the shaders of the player's own copy, and `DXMTLsfgBegin/Run/Abort` run it for Direct3D 12 games. The FPS limit counts every frame shown. Nothing runs unless the app sets `MADEIRA_LSFG_CTL` for the game. Off: `env.MADEIRA_LOSSLESS = 0`. Checked by `tests/host/check-lossless-scaling.py`. |

A patch must apply on the current `dxmt` pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).

0012 pass-time-trace-samplebuf (camhawk): the pass-time counter sample buffer asked for 131072 B (limit 32768), so the trace never started on A.A.U.; now 1024 slots.

0026 ps-pair-types (camhawk): airconv declares a pixel shader input with the paired vertex shader's type (env.MADEIRA_PS_PAIR_TYPES = 1; off = log lines only). Used by Pacific Drive's list v2; the D3D12 side is madeira-d3d12/src/unix/madeira_ir_unix.mm.

0043 dxmt-rt-over-depth (off by default, env.MADEIRA_D3D11_RT_OVER_DEPTH = 1; after Siliconium and FineWine dxmt 0013, LGPL-2.1-or-later; source: fix dxmt-rt-over-depth/README.md)

0044 dxmt-compile-join (on; off env.MADEIRA_D3D11_COMPILE_JOIN = 0; after protium dxmt 0009, LGPL-2.1-or-later; source: fix dxmt-compile-join/README.md)

0049 d3d9-copy-order (Direct3D 9 read-backs, stretches and resolves wait for the draws before them; a part resolve is not folded into the whole attachment; source: fix d3d9-copy-order/README.md)

0050 d3d9-autogen-mips (a Direct3D 9 texture with automatic mip levels gets the whole chain; source: fix d3d9-autogen-mips/README.md)

0051 d3d9-native-refs (the native Direct3D 9 route counts references as its NFS World profile does, for every program; source: fix d3d9-native-refs/README.md)

0052 dxmt-upload-retry (a texture upload that finds the command memory full is tried again instead of dropped; source: fix dxmt-upload-retry/README.md)

0053 dxmt-bc-dynamic (dynamic BC textures are decoded on a GPU without BC, and block copies that would read past the buffer are skipped; source: fix dxmt-bc-dynamic/README.md)

0054 dxmt-deferred-map (the storage of a linear texture mapped in a deferred context is not reused while the texture still uses it; source: fix dxmt-deferred-map/README.md)

0055 dxgi-vram-32 (a 32-bit program sees at most 3 GB of video memory instead of the lower 32 bits; source: fix dxgi-vram-32/README.md)

0080 dxmt-psize-topology (point size only for points; env.MADEIRA_D3D9_PSIZE_TOPOLOGY; from BCD by thebcd69, GPL-3.0; source: fix dxmt-psize-topology/README.md)

0081 dxmt-unhandled-op (an unknown shader instruction does not end the game; env.MADEIRA_DXMT_UNHANDLED_OP; from BCD by thebcd69, GPL-3.0; source: fix dxmt-unhandled-op/README.md)

0082 dxmt-tex-limit (texture sizes Metal cannot make are refused; env.MADEIRA_DXMT_TEX_LIMIT; from BCD by thebcd69, GPL-3.0; source: fix dxmt-tex-limit/README.md)

0083 dxmt-swapchain-rotation (screen rotation calls answer as on a PC; env.MADEIRA_DXGI_SET_ROTATION; from BCD by thebcd69, GPL-3.0; source: fix dxmt-swapchain-rotation/README.md)

0084 dxmt-local-share-nomach (a shared texture works inside the app when iOS gives no port; env.MADEIRA_D3D11_LOCAL_SHARE_NOMACH; from BCD by thebcd69, GPL-3.0; source: fix dxmt-local-share-nomach/README.md)

0085 dxmt-blend-state-null (no crash on a blend state question without a description; no off line; from BCD by thebcd69, GPL-3.0; source: fix dxmt-blend-state-null/README.md)

0086 dxmt-tiny-fullscreen (a tiny window is not taken for the screen size; env.MADEIRA_TINY_FULLSCREEN; from BCD by thebcd69, GPL-3.0; source: fix dxmt-tiny-fullscreen/README.md)

0087 dxmt-d3d9-any-extent (direct3D 9 fullscreen accepts any sensible size; env.MADEIRA_D3D9_ANY_EXTENT; from BCD by thebcd69, GPL-3.0; source: fix dxmt-d3d9-any-extent/README.md)

0088 dxmt-query-watchdog (a lost GPU answer does not stop the game; env.DXMT_QUERY_TS_WATCHDOG; from BCD by thebcd69, GPL-3.0; source: fix dxmt-query-watchdog/README.md)

0089 dxmt-d9-batch-guards (direct3D 9 draw batches stay inside their buffers; env.MADEIRA_D3D9_FORCE_MT; from BCD by thebcd69, GPL-3.0; source: fix dxmt-d9-batch-guards/README.md)

0090 dxmt-modes-any-bpp (screen sizes are listed whatever colour depth is asked; env.DXMT_MODE_LIST_ANY_BPP; from BCD by thebcd69, GPL-3.0; source: fix dxmt-modes-any-bpp/README.md)

0091 dxmt-rottr-backbuffer (rise of the Tomb Raider: a broken window height is repaired; env.MADEIRA_ROTTR_BACKBUFFER; from BCD by thebcd69, GPL-3.0; source: fix dxmt-rottr-backbuffer/README.md)

0092 dxmt-headroom-zero (no memory left counts as no memory left; no off line; from BCD by thebcd69, GPL-3.0; source: fix dxmt-headroom-zero/README.md)

0093 dxmt-heap-untracked (direct3D 12 memory blocks without Metal tracking; heap-untracked; from BCD by thebcd69, GPL-3.0; source: fix dxmt-heap-untracked/README.md)

0094 dxmt-residency-lock (one thread at a time changes the GPU memory list; env.MADEIRA_RESIDENCY_LOCK; from BCD by thebcd69, GPL-3.0; source: fix dxmt-residency-lock/README.md)

0095 dxmt-swap-retry-bgra8 (LEGO City Undercover gets a normal window buffer; env.MADEIRA_SWAP_RETRY_BGRA8; from BCD by thebcd69, GPL-3.0; source: fix dxmt-swap-retry-bgra8/README.md)
0114 dxmt-swap-retry-early (0095 never ran: the impossible window buffer format was refused before the chain was made; the retry now sits at that refusal, and every refused format is named in the log; env.MADEIRA_SWAP_RETRY_BGRA8, on for LEGO City Undercover only; from BCD by thebcd69, GPL-3.0, and PGSCOM's pull request 757; checked by tests/host/check-dxmt-swap-retry.py; source: fix dxmt-swap-retry-early/README.md)

0096 dxmt-d9-indexed-vertex-range (Resident Evil 4 (2005): far less data copied per draw; env.DXMT_D9_VB_RANGE_INDEXED; from BCD by thebcd69, GPL-3.0; source: fix dxmt-d9-indexed-vertex-range/README.md)

0097 pause-game (the in-game menu's Pause holds the game at its next picture; env.MADEIRA_PAUSE_GAME; the idea is from BCD by thebcd69; source: fix pause-game/README.md)

0098 int-target (a shader with float outputs draws into an integer render target with the bits as they are, as the Direct3D 12 path does; env.MADEIRA_DXMT_INT_TARGET; source: fix int-target/README.md)

0099 dec3n-for-all (Direct3D 9 vertices in the DEC3N and UDEC3 formats no longer end the game, for every game; env.DXMT_D3D9_DEC3N_FETCH = 0 gives the old stop; source: fix dec3n-for-all/README.md)

0100 getdata-rest-auto (a thread that asks a Direct3D 11 query in a closed loop rests between polls once 16,000 unanswered polls a frame were measured over 64 frames, in every game; env.MADEIRA_D3D11_GETDATA_PARK = 0 turns it off; needs 0045; source: fix getdata-rest-auto/README.md)
0107 dyn-reserve (the bigger reserve of finished buffer copies from 0104 is its own switch, off; env.MADEIRA_DXMT_DYN_RESERVE = 1; what 0104 leaves on keeps and hands out the same copies as before it; needs 0104; checked by tests/host/check-dxmt-dyn-fast.py; source: fix dxmt-dyn-fast/README.md)
0101 off-fix-signs (log only; `[off-fix]` line names env.DXMT_MTL_TEX_FAIL before Metal stops on a texture above its size limit; source: fix off-fix-signs/README.md)
0105 dx11-capture ("Capture the next frame" also in Direct3D 9, 10 and 11 games; winemetal's unix side only, no DLL; env.MADEIRA_DX11_CAPTURE = 0 turns it off; needs capture-dx12-note; checked by tests/host/check-dx11-capture.py; source: fix dx11-capture/README.md)
0106 bcn-neon-decode (a GPU that cannot sample BC textures, iPhones before the A17 Pro, has them decoded on the CPU by the thread that uploads them: ARM64 and ARM64EC builds, the Direct3D 12 runtime included, decode a block at a time in NEON, to the same bytes; env.MADEIRA_BC_NEON = 0 keeps the scalar decoder; from domainus's Madeira fork, 28abf46; checked by tests/host/check-bcn-neon.py; source: fix bcn-neon-decode/README.md)
