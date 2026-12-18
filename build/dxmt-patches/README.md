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
| `0002-dxmt-clear-discard-store-x64.patch` | Enables DXMT's `ml1190` dead color-store discard before full clears (`WMTStoreActionDontCare`) by default on 64-bit (`arm64`/`arm64ec`) builds as well as 32-bit, avoiding redundant TBDR tile-buffer writebacks on Apple Silicon when a render pass's color attachment is immediately full-cleared. `env.DXMT_CLEAR_DISCARD_STORE = 0` disables it on every architecture. Checked by `tests/host/check-dxmt-clear-discard-store-x64.py` |
| `0003-dxmt-occlusion-no-flush-and-bc-stream-quiet.patch` | Stops `End(D3D11_QUERY_OCCLUSION / D3D11_QUERY_OCCLUSION_PREDICATE)` on immediate and deferred D3D11 contexts from setting `promote_flush = true` and splitting frames into extra Metal command buffers (safe because `GetData()` flushes unsubmitted queries when `DONOTFLUSH` is not set and `Present()` commits at frame end), and suppresses zero-activity `[bc-stream] ml744 decoded total=0` log spam in `BCStreamReport`. `env.MADEIRA_D3D11_OCCLUSION_NO_FLUSH = 0` restores `promote_flush` on `End(OCCLUSION)`. Checked by `tests/host/check-dxmt-occlusion-no-flush.py` |

A patch must apply on the current `dxmt` pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).
