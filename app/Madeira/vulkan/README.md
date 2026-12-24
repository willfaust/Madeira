# vulkan/ — Vulkan for x64 programs, and vkd3d-proton (opt-in)

`arm64ec-windows/` holds ARM64EC DLLs that are linked into a prefix only for a
session that asks for Vulkan (madeira.cfg `vulkan = ...` or `d3d12 = vkd3d`;
`WineProcessBridge.m`, `madeira_setup_vulkan`). They are deliberately outside
`arm64ec-windows/` at the bundle root, whose every file is linked into every
prefix: a program that probes for `vulkan-1.dll` must keep finding none by default.

- `winevulkan.dll`, `vulkan-1.dll`: Wine's Vulkan ICD and loader (tracked), built
  like every other builtin: `make -C wine/build-arm64ec dlls/winevulkan/arm64ec-windows/winevulkan.dll
  dlls/vulkan-1/arm64ec-windows/vulkan-1.dll`, then `arm64ec-w64-mingw32-strip --strip-debug`.
  Their unix side is linked into the app (`build/ntdll-unix/build.sh`, `build/win32u-unix/vulkan_ios.c`)
  and loads the Vulkan library from `gl/` (MoltenVK by default).
- `../aarch64-windows/` (`vulkan/aarch64-windows/`): the same two for a native ARM64 program (an aarch64 session),
  built by `build/wine-pe/build-aarch64-vulkan.sh` (its own tree, wine/build-aarch64). Linked into system32 only for an
  aarch64 session that asks for Vulkan; env.MADEIRA_VULKAN_AARCH64 = 0 leaves them out. DXVK and vkd3d-proton stay ARM64EC only.
- `d3d12.dll`, `d3d12core.dll`: vkd3d-proton, built by `build/vkd3d-proton/build.sh`
  (git-ignored, like `gl/`). Used instead of madeira-d3d12's with `d3d12 = vkd3d`.

Without the vkd3d-proton DLLs the app still builds; `d3d12 = vkd3d` then logs that
madeira-d3d12 stays.
