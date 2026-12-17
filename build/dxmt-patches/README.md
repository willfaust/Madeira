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
| `0002-resource-initializer-uaf-and-ref-guard.patch` | Fixes `ResourceInitializer` use-after-free and dropped-upload bugs (zero-initializes carved blit commands in `allocateBlit`, reorders `ALLOC_GPU` before `ALLOC_BLIT` in `initWithData`, replaces broken `do { ... } while (0)` retry loops with bounded 4-attempt loops, fixes `allocateZeroBuffer` sawtooth/double-flush and OOM ordering, raises `kResourceInitializerChunks` to 4) and adds self-assignment guards to `WMT::Reference::operator=`. Checked by `tests/host/check-dxmt-resource-initializer.py` |
| `0003-d3d11-getdata-bounded-park.patch` | Stops tight `MTLD3D11ImmediateContext::GetData()` `S_FALSE` polling loops on `D3D11_QUERY_EVENT`, `D3D11_QUERY_TIMESTAMP`, `D3D11_QUERY_TIMESTAMP_DISJOINT`, `D3D11_QUERY_OCCLUSION`, and `D3D11_QUERY_OCCLUSION_PREDICATE` (including deferred `ExecuteCommandList`/`DoDeferredQuery` occlusion queries in `d3d11_query.cpp`) from busy-spinning or repeatedly flushing already-submitted chunks: after a burst of 16 consecutive `S_FALSE` polls, flushes only if the query's chunk is still unsubmitted (preserving `D3D11_ASYNC_GETDATA_DONOTFLUSH` on early polls and spaced async checks) and cooperatively parks via `CommandQueue::WaitCPUFenceBounded` for up to 250 µs without holding the immediate context lock. `env.MADEIRA_D3D11_GETDATA_PARK = 0` disables parking and restores prior behavior. Checked by `tests/host/check-dxmt-d3d11-getdata-park.py` |
| `0004-dynamic-linear-texture-pitch-and-sync.patch` | Clamps the `TDynamicLinearTexture` initial-data row copy to `std::min<size_t>(pInitialData->SysMemPitch, bytes_per_row_)` to prevent out-of-bounds overwrites when `SysMemPitch > bytes_per_row_`, and emits `std::atomic_thread_fence(std::memory_order_release)` in `MTLD3D11ImmediateContext::Unmap()` for `DynamicLinearTexture` so write-combined CPU writes are ordered before command encoding. No kill switch (pure bounds and memory-ordering fix). Checked by `tests/host/check-dxmt-dynamic-linear-pitch.py` |

A patch must apply on the current `dxmt` pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).
