# Third-party components

Madeira is built from several upstream projects plus original work. Each
component keeps its own license. This file records what is here, what ships in
the binary, and what is still unresolved.

Madeira's own code, and the combined application as distributed, are under
**GPL-3.0-or-later** (`LICENSE`). Each upstream keeps its own license; the
dependency license texts are in `LICENSES/`. See "Why GPL-3.0-or-later" below.

## Components that ship in the built app

| Component | Upstream license | **Madeira's fork** | Notes |
|---|---|---|---|
| **Wine** | LGPL-2.1-or-later | **GPL-3.0-or-later** | Fork relicensed under LGPL-2.1 §3, which expressly permits applying the ordinary GPL to a copy. `ntdll`, `wineserver`, `win32u`, ARM64EC loader modified for iOS. |
| **FEX-Emu** | MIT | upstream MIT + **modifications GPL-3.0-or-later** | Forked. x86-64 → ARM64 translation. |
| **DXMT** | MIT | upstream MIT + **modifications GPL-3.0-or-later** | Forked. D3D11 → Metal. |
| **DXMT — Direct3D 9 / DXSO frontend** | **LGPL-2.1-or-later** | **LGPL-2.1-or-later**, kept as received | Written by **David Acevedo** (his commit `fe69cd3`, "feat(d3d9): add a Direct3D 9 frontend") and imported into `dxmt` from his fork of the same upstream: `https://github.com/dacevedo12/dxmt.git`, tag `v0.4-d3d9`, commit `e8dd4c656dcb74a6d970a30a397d1558b0e3fb2b`. That tree's licence is the DXMT project notice ("Copyright (c) 2023-2026 Feifan He for CodeWeavers", LGPL-2.1-or-later), which postdates upstream's MIT→LGPL relicense, so the import is **not** MIT. It is kept under LGPL-2.1-or-later as received: the LGPL-2.1 §3 option to distribute a copy under the ordinary GPL is not exercised, and that choice is left to the maintainer. 125hz's additions to the D3D9 path are licensed like the DXMT row. Licence text in `dxmt/COPYING.LIB` and `LICENSES/LGPL-2.1.txt`; the file-by-file list is in `dxmt/LICENSE-MADEIRA.md`. |
| **rpmalloc** | 0BSD | 0BSD + **Will Faust's modifications GPL-3.0-or-later** | Nested submodule of FEX, forked to `willfaust/rpmalloc`; the exact commit each build uses is also kept on `camhoc/Madeira` branch `fix/rpmalloc-madeira-0.2.180`, and the build fetches it from there. Commits by Ryan Houdek are **not** relicensed. |
| **GMP** 6.3.0 | **LGPL-3.0-or-later** or GPL-2.0-or-later | Static (`libgmp.a`). |
| **Nettle / Hogweed** 3.10.2 | **LGPL-3.0-or-later** or GPL-2.0-or-later | Static (`libnettle.a`, `libhogweed.a`). |
| **GnuTLS** 3.8.13 | LGPL-2.1-or-later | Static (`libgnutls.a`). Used by Wine's bcrypt/secur32/crypt32. |
| **FFmpeg** 7.1.5 — libavformat, libavcodec, libavutil, libswresample | **LGPL-2.1-or-later** | Static (`libavformat.a`, `libavcodec.a`, `libavutil.a`, `libswresample.a`). Configured `--disable-gpl --disable-nonfree --disable-version3 --disable-everything`, then only: the WMA-family decoders (`wmav1,wmav2,wmapro,wmalossless,xma1,xma2`), the `mp1,mp2,mp3` and `pcm_u8,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_f64le` decoders, the Windows Media and MPEG video decoders (`wmv1,wmv2,wmv3,vc1,msmpeg4v1,msmpeg4v2,msmpeg4v3,mpeg1video,mpeg2video`), the `mp3`, `wav`, `mov` (MP4/MOV/M4A), `asf` (WMV/WMA), `mpegps` and `mpegvideo` demuxers and the `mpegaudio`, `mpegvideo` and `vc1` parsers. No H.264, HEVC or AAC decoder or parser (those streams are decoded by Apple's VideoToolbox/AudioToolbox), no protocols, no muxers, no zlib. No GPL, version3 or non-free component is enabled, so the result is LGPL-2.1-or-later. Used only by `build/ntdll-unix/winegstreamer_unixlib_ios.c` and `build/ntdll-unix/wg_parser_av_ios.c`, winegstreamer's unix side on this port (the Windows WMA decoder MFT/DMO, and the wg_parser behind quartz's MP3/WAV splitters and Media Foundation's MP4 source); upstream Wine implements both with GStreamer, which does not exist on iOS. |
| **{fmt}** | MIT | Static (`libfmt.a`), via FEX. |
| **xxHash** | BSD-2-Clause | Static (`libxxhash.a`). |
| **Cephes** | permissive (Moshier) | Static (`libcephes_128bit.a`), via FEX. |
| **Berkeley SoftFloat 3e** | BSD-3-Clause | Static (`libsoftfloat_3e.a`), via FEX. |
| **Steam sign-in, owned library and downloads (`app/Madeira/SwiftSteam/`)** | Derived from Jfishin's Madeira Steam client, used with the author's permission (see below); Jfishin confirmed that he wrote the depot downloader himself | GPL-3.0-or-later + Converter Exception, Copyright 2026 Jfishin, 125hz | Sign-in to Steam's public `IAuthenticationService` over HTTPS and a Keychain token store; a Steam connection (WebSocket over TLS) that lists the account's owned games; downloads from Steam's content servers into Madeira Dock's Steam library folder. File-by-file provenance and the licence audit of the downloader: `docs/STEAM_SIGNIN.md`, `docs/STEAM_LIBRARY.md`. No Valve or third-party Steam code or binaries, and no Steam Cloud, launch-emulator or DRM code. |
| **Zstandard** 1.5.7, decoder only | BSD-3-Clause or GPL-2.0 | BSD-3-Clause selected | `app/Madeira/SwiftSteam/zstddeclib.c` (Meta Platforms), unmodified. Decodes Steam's zstd content chunks through `zstd_shim.c`. Generated from the official release `zstd-1.5.7.tar.gz` (SHA-256 `eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3`) in its `build/single_file_libs` folder with `python3 combine.py -r ../../lib -x legacy/zstd_legacy.h -o zstddeclib.c zstddeclib-in.c`; SHA-256 of the result `5eb38abe0a7eea13674b312a006df72002d4192f0f0b4d09e6f03fb927a1f3d0`. The educational decoder used before (`zstd_edu.c/.h`, same author and licence, with Jfishin's error-recovery wrapper) stays behind `env.MADEIRA_STEAM_ZSTD_LIB = 0`. Licence text in `LICENSES/ZSTD-BSD.txt`. |
| **liblzma** | Public domain / 0BSD | System library | Linked dynamically from the iOS SDK (`liblzma.tbd`) for Steam's LZMA content chunks; nothing is bundled. |
| **Madeira Dock (`madeira-dock`, built into `arm64ec-windows/dockhost.exe`)** | original work, Copyright 2026 125hz | GPL-3.0-or-later + Converter Exception | Headless host for Valve's Steam client, a separate Windows program started in the Wine session. Built from the submodule by `build/madeira-dock/build.sh`; not committed as a binary. Its statically linked LLVM/MinGW-w64 runtime notices ship in `dock-notices.txt`. Valve's client files are downloaded by the user from Valve and are not covered by Madeira's licence. See `docs/MADEIRA_DOCK.md`. |
| **Mesa** 25.0.7 (OSMesa, Zink, softpipe) | MIT (+ permissive, see `docs/license.rst`) | Patched (`build/mesa-ios/patches`). Separate dylib `gl/libOSMesa.dylib`, desktop OpenGL backend. |
| **Hadron**'s KosmicKrisp shader-key fixes, by David Andrews (Broyojo, <https://github.com/Broyojo/hadron>, Mesa patches 0087 to 0089), and by Sercan Firat (Mesa merge request 47559), modified for Madeira | MIT (Mesa's) | `build/mesa-ios/patches/kosmickrisp-ios-0043-full-keys.patch`, off unless `env.MADEIRA_KK_FULL_KEYS = 1`. |
| **Protium**'s Red Dead Redemption 2 barrier fix for KosmicKrisp, by Ethan Hurst (<https://github.com/0xLeathery/protium>, bd03f7b), modified for Madeira | MIT (Mesa's) | `build/mesa-ios/patches/kosmickrisp-ios-0044-device-barriers.patch`, on for Red Dead Redemption 2 only. |
| Mesa merge request 47632 by Sercan Firat, based on **Mach9** (Alexander Theißen) and Hadron, modified for Madeira | MIT (Mesa's) | `build/mesa-ios/patches/kosmickrisp-ios-0045-tess-indirect.patch`, on for Enshrouded only. |
| **MoltenVK** 1.4.2 | Apache-2.0 | Unmodified. Separate dylib `gl/libMoltenVK.dylib`; contains SPIRV-Cross, SPIRV-Tools (Apache-2.0) and cereal (BSD-3-Clause). |
| **WineMetalGL** 4.9.1 | **LGPL-3.0-or-later**; its release carries the licences of the third-party code in the project: SPIRV-Cross (Apache-2.0), glslang (its own set of permissive licences), a tessellator (MIT), an x87 helper (MIT) and Wine (LGPL-2.1-or-later) | Unmodified. Separate dylib `gl/libwinemetalgl.dylib`, the optional `wmgl` desktop OpenGL backend, loaded with dlopen. The official release's iOS package, pinned by SHA-256 in `build/winemetalgl-ios/fetch.sh`, which copies its licence texts to `licenses/WineMetalGL-*`. Source: https://github.com/metalsharp/WineMetalGL, tag `winemetalgl-4.9.1`. |
| **vkd3d-proton** `750061ae2b` (with dxil-spirv and dxbc-spirv) | **LGPL-2.1-or-later**; dxil-spirv MIT (Hans-Kristian Arntzen for Valve), dxbc-spirv MIT (Philip Rebohle) | Three patches (`build/vkd3d-proton/patches`, from NutsEmu, LGPL-2.1-or-later, origin and dates in each header). Separate ARM64EC DLLs `vulkan/arm64ec-windows/d3d12.dll` and `d3d12core.dll`, built by `build/vkd3d-proton/build.sh` (corresponding source: upstream at that commit + the patches); used only with madeira.cfg `d3d12 = vkd3d`. Licence texts copied by the script into `app/Madeira/licenses/`. |
| **OpenAL Soft** (tag pinned in `build/openal-soft/build.sh`) | **LGPL-2 or later** (upstream README: "provided under the terms of the LGPL 2 or later"; COPYING is the LGPL-2 text); bundled pffft under its own BSD-style licence (`LICENSE-pffft`), parts under BSD-3-Clause (`BSD-3Clause`), bundled fmt MIT with an object-code exception; default HRTF data is the MIT KEMAR set (docs/hrtf.txt; credit Bill Gardner and Keith Martin, MIT Media Lab 1994) | One Madeira patch (`build/openal-soft/patches`, LGPL-2-or-later like OpenAL Soft: ARM64EC build guards so the EC DLL uses the ARM64/NEON code, no change for x86), built by `build/openal-soft/build.sh` as separate dynamic DLLs `openal/arm64ec-windows/OpenAL32.dll` and `openal/i386-windows/OpenAL32.dll` (a user can replace them). Licence texts copied by the script into `app/Madeira/licenses/` (`OpenAL-Soft-LGPL-2.txt`, `OpenAL-Soft-pffft.txt`, `OpenAL-Soft-BSD-3-Clause.txt`, `OpenAL-Soft-HRTF-KEMAR.txt`). Corresponding source: https://github.com/kcat/openal-soft at the pinned tag + the patch. | Linked into the Wine prefix (system32/sysx64 for x64 programs, syswow64 for 32-bit ones) only where the prefix has no OpenAL32.dll of its own, for games that expect Creative's installer (BIT.TRIP BEAT). A real OpenAL32.dll in the prefix is never replaced. `env.MADEIRA_OPENAL = 0` leaves it out and removes earlier links. |
| **DXVK** v3.1.1 (`b1a1c99ab5`, with dxbc-spirv and libdisplay-info) | **zlib** (Philip Rebohle, Joshua Ashton, Robin Kertels, Jeffrey Ellison); dxbc-spirv MIT (Philip Rebohle), libdisplay-info MIT (its contributors) | One Madeira patch (`build/dxvk/patches`, zlib like DXVK, marked in the source as the licence asks). Separate ARM64EC DLLs `vulkan/arm64ec-windows/dxvk-d3d11.dll`, `dxvk-d3d10core.dll` and `dxvk-dxgi.dll`, built by `build/dxvk/build.sh` (source: upstream at that commit + the patch); used only with madeira.cfg `d3d11 = dxvk`. Licence texts copied by the script into `app/Madeira/licenses/`. |
| **SDL** 3 (upstream `b1362f8a4`, release-3.4.0-98) | **zlib** (Sam Lantinga and contributors) | Unmodified. `arm64ec-windows/SDL3.dll`, an x86-64 DLL built by `build/sdl3/build.sh`; not committed as a binary. Licence text staged beside it as `sdl3-notices.txt`. | Loaded by Valve's 64-bit `steamclient64.dll` inside Madeira Dock, which reads controllers through SDL3. |
| **LuaJIT** 2.1 | MIT | Unmodified. Separate x86-64 Windows DLL (`compat/love/lua51.dll`, built by `build/luajit-x64/build.sh`), loaded in place of a game's `lua51.dll` when that is an x64 LuaJIT needing memory below 2 GB (`build/wineserver/luajit_compat.c`); game files are not modified. |
| **StikJIT** 1.9.0 | MPL-2.0 | Bundled XCFramework in the iOS 26 JIT helper | Enables JIT for Madeira through the device's RSD tunnel. Exact corresponding source: [`StikDebug/StikJIT` tag `1.9.0`](https://github.com/StikDebug/StikJIT/tree/1.9.0); license text: `LICENSES/MPL-2.0.txt`. The framework contains **idevice**, Copyright 2026 Jackson Coxson, under MIT; source: [`jkcoxson/idevice`](https://github.com/jkcoxson/idevice), license text: `LICENSES/MIT-idevice.txt`. |
| **xgameruntime** (upstream `xodus-gaming/xgameruntime` commit `be461f1`, "Xbox Game runtime Library", written by Weather) | **LGPL-2.1-or-later** | **LGPL-2.1-or-later**, kept as received | Separate Windows DLL `arm64ec-windows/xgameruntime.dll`, built from source by `build/xgameruntime/build.sh`; not committed as a binary. Changes by **Adventures (Blue7366)**: GDK XUser, XUserDevice, XGameSave (local saves and Xbox cloud saves), XNetworking, XSystem, XGame, XMisc, XPersistentLocalStorage and XGameRuntimeFeature; a few lines by camhawk (a user exists only when the player is signed in to Xbox in Madeira). All changes are in `build/xgameruntime/adventures-xgameruntime.patch` (be461f1 to the shipped tree) and keep the LGPL-2.1 file headers. Licence text: `build/xgameruntime/src/LICENSE` and `LICENSES/LGPL-2.1.txt`. Corresponding source: upstream at `be461f1` + that patch. |
| **Xodus** (`xodus-gaming/xodus` commit `4ba69362`: crates `xodus`, `msixvc`, `msixvc-common`) | **GPL-3.0** (the repository's `LICENSE` is the GPL-3.0 text; its Cargo.toml files name no licence) | Unmodified; used as a Rust library | Statically linked into the app binary through `build/xodus-ios` (`libmadeira_xodus.a`, Madeira's bridge, GPL-3.0-or-later; integration by **Adventures (Blue7366)**, keyed token bridge and launch unlock by camhawk). Xbox sign-in, library and installs: Xbox packages (MSIXVC) are downloaded from Microsoft's servers for the signed-in account; files the package keeps encrypted stay encrypted on disk and are unlocked only for a launch with that account's licence. Pinned in `build/xodus-ios/Cargo.lock`. Source: https://github.com/xodus-gaming/xodus at that commit. |
| **ntfs** (`xodus-gaming/ntfs` commit `5edc794c`, a fork of Colin Finck's `ntfs` crate 0.4.0) | **MIT OR Apache-2.0** (Copyright 2021 Colin Finck) | Unmodified; used as a Rust library | Statically linked into the app binary through `build/xodus-ios`; reads the NTFS image inside Xbox packages. Licence texts: the crate's `LICENSE-MIT` and `LICENSE-APACHE`. Pinned in `build/xodus-ios/Cargo.lock`. |
| **xal** (`xodus-gaming/xal-rs` commit `6aa2420`, Xbox Authentication Library for Rust) | **MIT** (Copyright (c) 2023 Team OpenXbox) | Unmodified; used as a Rust library | Statically linked into the app binary through `build/xodus-ios`, pulled in by Xodus; Microsoft account / Xbox Live sign-in token exchange for the player's own account. Licence text: the crate's `LICENSE`. Pinned in `build/xodus-ios/Cargo.lock`. |
| **On-device pairing, signing refresh and Apple ID sign-in** (`libmadeira_rppairing.a`) | **idevice** 0.1.68, Copyright 2026 Jackson Coxson, MIT; **isideload** 0.4.4, Copyright (c) 2025 nab138, MIT; their Rust dependencies under MIT, Apache-2.0, BSD-2-Clause, BSD-3-Clause, ISC, Zlib, Unicode-3.0 or CDLA-Permissive-2.0, and one, **apple-codesign-quick** 0.1.0 (Dadoum/apple-crates, which isideload signs apps with), under LGPL-2.1-or-later | Madeira's wrapper (`build/rppairing-ios`) **GPL-3.0-or-later**; dependencies unmodified, static in the app | iOS 27 on-device remote pairing for Built-in StikJIT (`app/Madeira/JITPairing.swift`), and installing a new provisioning profile with the pairing file (`app/Madeira/SigningRefresh.swift`) and the Apple ID sign-in that asks Apple for one (`app/Madeira/AppleSignIn.swift`, isideload); docs/JIT.md. Built from crates.io at the versions pinned in `build/rppairing-ios/Cargo.lock`. Every crate in the binary, with its licence files, is listed in `app/Madeira/legal/LICENSES-rppairing-crates.txt` (bundled as `legal/LICENSES-rppairing-crates.txt`), regenerated by `build/rppairing-ios/build.sh`. idevice's licence text: `LICENSES/MIT-idevice.txt`. isideload's: `LICENSES/MIT-isideload.txt`. apple-codesign-quick's: `LICENSES/LGPL-2.1.txt`; Madeira calls none of its code, and its source is the crate at the pinned version. |
| **Slashplayed** (github.com/paulstraw/slashplayed) | MIT, Copyright (c) 2026 Straw Dynamics | Madeira's code (`build/rppairing-ios/src/lib.rs`, `app/MadeiraJITHelper/MadeiraJITHelper.swift`) **GPL-3.0-or-later** | How the JIT helper opens Madeira again after a game: it outlives the app, connects first, waits for the process to end, then launches and tries again. Off by default (`env.MADEIRA_SELF_REOPEN`); docs/JIT.md. Licence text: `LICENSES/MIT-slashplayed.txt`. |
| **libxml2** 2.12.10 and **libxslt** 1.1.45 | MIT (Daniel Veillard and contributors) | Unmodified, statically linked into Wine's `msxml3.dll` (`arm64ec-windows`) | Wine's bundled copies (`wine/libs/xml2`, `wine/libs/xslt`), built with the module by `build/wine-pe/build-modules.sh`. Licence texts in `LICENSES/MIT-libxml2.txt` and `LICENSES/MIT-libxslt.txt`. |
| **NVAPI SDK headers** | MIT (NVIDIA Corporation & affiliates) | Unmodified headers, compiled into DXMT's `nvapi64.dll` (`arm64ec-windows`) | `dxmt/external/nvapi`. DXMT's own NVAPI implementation answers only with Madeira's opt-in "Report an NVIDIA GPU" switch; no NVIDIA binary is shipped. Licence text in `LICENSES/MIT-NVAPI.txt`. |
| **Wine Mono** 11.0.0 | Mono: LGPL or MIT X11 per part; FNA: Ms-PL and MIT; FAudio, FNA3D, MojoShader, SDL3: zlib; winforms, wpf, monoDX, System.Speech and Wine Mono's own code: MIT (`build/wine-mono/COPYING`) | Prebuilt runtime, unmodified except `lib/mono/4.5/mscorlib.dll` (4 IL bytes in `GC.Collect`, `build/wine-mono/bundle.sh`), bundled as `wine-mono/` with that COPYING only in a development build made after `build/wine-mono/fetch.sh`; **release builds do not include it** (the packaging step removes `wine-mono/`). Instead the app downloads it from WineHQ when the user asks (setup or Settings › .NET Framework, `app/Madeira/WineMono.swift`), checks it against the same SHA-256, unpacks it without `lib/mono/*-api` and applies the same mscorlib patch on the device | Runs .NET Framework programs; Wine's mscoree loads it. The x86 tarball from `dl.winehq.org`, SHA-256 pinned in `build/wine-mono/pin.sh`. The compile-time reference assemblies (`lib/mono/*-api`, which include the GPL-licensed ICSharpCode.SharpZipLib) are not bundled. Exact corresponding source: `wine-mono-11.0.0-src.tar.xz` from the same folder; see "Corresponding source" below. |
| **Noto Sans JP** (Noto Sans CJK, SubsetOTF Regular) | SIL OFL 1.1 | Unmodified font file `app/Madeira/fonts-ja/NotoSansJP-Regular.otf` from [`notofonts/noto-cjk`](https://github.com/notofonts/noto-cjk) commit `f8d1575`, SHA-256 `dff723ba59d57d136764a04b9b2d03205544f7cd785a711442d6d2d085ac5073` | Copied into the prefix's `C:\windows\Fonts` only for a game whose **Windows language** is Japanese, so Japanese text has a font. Licence text in `app/Madeira/fonts-ja/LICENSE-NotoSansJP-OFL-1.1.txt`. Wine's code page tables `c_932/936/949/950.nls` (`app/Madeira/nls/extra`) come unmodified from the Wine fork. |
| **Noto Sans SC** (Noto Sans CJK, SubsetOTF Regular) | SIL OFL 1.1 | Unmodified font file `app/Madeira/fonts-zh/NotoSansSC-Regular.otf` from [`notofonts/noto-cjk`](https://github.com/notofonts/noto-cjk) commit `f8d1575`, SHA-256 `faa6c9df652116dde789d351359f3d7e5d2285a2b2a1f04a2d7244df706d5ea9` | Copied into the prefix's `C:\windows\Fonts` only for a game whose **Windows language** is Simplified or Traditional Chinese, so Chinese text has a font. Licence text in `app/Madeira/fonts-zh/LICENSE-NotoSansSC-OFL-1.1.txt`. |
| **Wine Gecko** 2.47.4 | MPL-2.0 | **Not bundled.** The app downloads Wine's own installers, `wine-gecko-2.47.4-x86.msi` and `wine-gecko-2.47.4-x86_64.msi`, from WineHQ (`app/Madeira/WineGecko.swift`), checks them against the SHA-256s in `wine/dlls/appwiz.cpl/addons.c`, and Wine installs them unmodified into the prefix | Wine's mshtml (Internet Explorer's web view) for 32-bit and 64-bit programs. Source: `wine-gecko-2.47.4-src.tar.xz` at `https://dl.winehq.org/wine/wine-gecko/2.47.4/`. |
| **Mesa** 26.2.4 — `opengl32.dll`, `libgallium_wgl.dll` (`x86_64-opengl`, when built) | MIT (most files; each file's SPDX identifier governs), with BSL-1.0 (`src/c11/impl/threads_win32.c`), BLAKE3 (Apache-2.0 selected of CC0-1.0 / Apache-2.0), Berkeley SoftFloat 3e (BSD-3-Clause), zlib 1.3.1 (Zlib) and DirectX-Headers v1.619.1 (MIT) | upstream licences + **Madeira's two patches GPL-3.0-or-later** (`build/mesa-d3d12/patches/`) | Windows x64 OpenGL driver on D3D12 (OpenGL → D3D12 → `madeira_d3d12` → Metal). Built from the pinned release tarball by `build/mesa-d3d12/build.sh`; not committed as a binary. Licence texts in `LICENSES/MIT-Mesa.txt`, `BSL-1.0-Mesa.txt`, `Apache-2.0-BLAKE3.txt`, `BSD-3-SoftFloat-3e.txt`, `Zlib-zlib.txt`, `MIT-DirectX-Headers.txt`. |
| **cnc-ddraw** v7.1.0.0 (FunkyFr3sh) | **MIT** (Copyright (c) 2022 github.com/FunkyFr3sh); inside it LodePNG (zlib, Lode Vandevenne), Khronos headers (MIT), code from Microsoft Detours (MIT), crc32.c (public domain) | Unmodified sources in `third-party/cnc-ddraw` (SHA256SUMS, `BCD-SOURCE.txt`), built for i686 by `build/wine-i386/build-cnc-ddraw.sh` into the i386 farm as `cnc-ddraw.dll`; not committed as a binary | Opt-in DirectDraw for 32-bit games: linked as `syswow64\ddraw.dll` only with `env.MADEIRA_DDRAW = cnc` (Wine's `ddraw.dll` stays the default). Ported from BCD. Licence text in `LICENSES/MIT-cnc-ddraw.txt`. |
| **d3d8to9** v1.16.0 (crosire) | **BSD-2-Clause** (Copyright (C) 2015 Patrick Mours) | Unmodified sources in `third-party/d3d8to9` (SHA256SUMS, `BCD-SOURCE.txt`), built for i686 by `build/wine-i386/build-d3d8to9.sh` into the i386 farm as `d3d8to9.dll`; not committed as a binary | Opt-in Direct3D 8 for 32-bit games on the session's Direct3D 9: linked as `syswow64\d3d8.dll` only with `env.MADEIRA_D3D8 = d3d9` (Wine's `d3d8.dll` stays the default). Ported from BCD. Licence text in `LICENSES/BSD-2-d3d8to9.txt`. |
| **SteamAnyAspectRatioMods** (TLin-Y), the list in `app/Madeira/aspect-mods.json` | **MIT** (Copyright (c) 2026 TLin-Y; the project's own code and documentation) | The list is made from the project's catalog by `build/tools/gen-aspect-mods.py`. **No mod is bundled.** | A game's Mods page downloads one mod from <https://github.com/TLin-Y/SteamAnyAspectRatioMods> at one fixed commit when the player taps Add, and checks its SHA-256. Each mod stays under its own author's licence; the card names the author and links the mod's page. Licence text in `LICENSES/MIT-SteamAnyAspectRatioMods.txt`. |
| **Microsoft Edge WebView2 SDK** headers (`WebView2.h`, `EventToken.h`) | **BSD-3-Clause** (Copyright (C) Microsoft Corporation) | Unmodified, in `build/webwindow/include` | Compiled into Madeira's own `webwindow/*/webview2loader.dll` (`build/webwindow`, GPL-3.0-or-later), used only with `env.MADEIRA_WEB_WINDOW = 1`. No Microsoft binary is shipped. Licence text in `LICENSES/BSD-3-Clause-WebView2-SDK.txt`. |

## Wine Linux engine (optional; only in builds that bundle it)

The Wine Linux engine (`app/Madeira/ObeliskLinux*.swift`, `LinuxRuntimeInstaller.swift`, `LinuxSwap.swift`,
`LinuxLaunchProgress.swift`, `SessionInput.swift`, `integration/ObeliskCore/`, `tools/obelisk/`, `runtime/`) was written
by **@twentyrru** (<https://github.com/User-8753102/madeira-linux>, GPL-3.0-or-later). Madeira thanks them. It uses work by
**Zagrios**, all GPL-3.0:

| Component | License | Where | Notes |
|---|---|---|---|
| **Obelisk** (<https://github.com/Zagrios/Obelisk>) | GPL-3.0 | `ObeliskCore.framework` (prebuilt, bundled only when `MADEIRA_OBELISK_CORE_FRAMEWORK` is set at build time) | The iOS engine core is built from Obelisk's iOS sources. |
| **voile-lkd** (<https://github.com/Zagrios/voile-lkd>) | GPL-3.0 | inside `ObeliskCore.framework` | LKD (Linux Kernel on Darwin): a reimplementation of Linux system calls on Darwin, not Linux kernel code; plus the fexdarwin host and the wsd window server. Its own NOTICE lists HyperLinux (Apache-2.0), FEX-Emu (MIT) and the Linux uapi headers (GPL-2.0 WITH Linux-syscall-note, used as numeric ABI facts only). |
| **Neptune** (<https://github.com/Zagrios/neptune>) | GPL-3.0 | inside `ObeliskCore.framework` and the guest files | UTM's D3D11/DXGI/D3D12-over-vtest work adapted for Voile's Linux engine (guest Mesa driver, virglrenderer render server). |
| **Voile** (<https://github.com/Zagrios/Voile>) | GPL-3.0 | **not distributed**: the app downloads Zagrios's own release archive (`runtime/linux-runtime.json`, SHA-256 checked) | The Linux runtime (rootfs and Linux Wine). |
| **FEX-Emu** | MIT | inside `ObeliskCore.framework` | As in the FEX-Emu row above. |
| **DXMT native** (`DXMTNative.framework`, prebuilt, bundled only when `MADEIRA_OBELISK_DXMT_FRAMEWORK` is set) | MIT upstream + modifications (as in the DXMT row above) | `Frameworks/DXMTNative.framework` | The Wine Linux engine's D3D11 → Metal renderer (Neptune → DXMT native). |
| **Mesa / virglrenderer** (Neptune's guest driver and render server) | MIT (each file's SPDX identifier governs) | inside `ObeliskCore.framework` and the guest files | Adapted by Neptune. |
| **Wine (Linux build)** | LGPL-2.1-or-later | **not distributed**: inside the Voile runtime archive the app downloads | Voile's Linux Wine. |

The engine's own source is in this repository; the prebuilt framework's corresponding source is the
upstream repositories above at the commits its build used.

The Zagrios repositories state "GNU General Public License v3.0". Where that means GPL-3.0-only, a build that
bundles the engine is GPL-3.0-only as a whole. The Converter Exception that some Madeira parts carry does NOT
cover the Wine Linux engine or Zagrios's work: those parts keep their own GPL-3.0 licence. camhawk spoke
with Zagrios and Twenty (@twentyrru) on a personal voice call (no business involved, Dec 2 2026): they agree to
Madeira including the engine on the terms that their licence is copied and they are credited. So: their licence
texts and notices are kept in `integration/ObeliskCore/` (`LICENSE`, `SOURCES.md`, README) and in the rows above, and
the credits are in Settings > Credits, the release notes and the README. Voice agreement only, not a written grant.

## Why GPL-3.0-or-later

The intent is that derivatives stay open source. LGPL deliberately permits
proprietary applications to link against the covered work, which does not serve
that intent; GPL requires distributed derivative and combined works to remain
GPL-compatible and to offer source.

The dependencies permit this. Wine, GnuTLS and FFmpeg are LGPL-2.1-**or-later** and GMP
and Nettle are LGPL-3.0-or-later; LGPL explicitly allows a combined work to be
distributed under GPL terms, and the MIT and BSD components impose no obstacle.

What GPL does and does not achieve here, stated plainly so it is not
over-relied on:

- Obligations attach on **distribution**. Someone may modify this privately and
  never publish anything.
- It does **not** cover games, data files or other independent programs merely
  run through Madeira. They are separate works.
- It cannot stop anyone independently reimplementing the same functionality.
- FEX-Emu and DXMT code already published under MIT **remains available under
  MIT**. Choosing GPL here cannot revoke a grant those projects already made.
  If the intent is for changes inside the submodule forks to be GPL too, those
  repositories need their own licensing decision; this file governs the main
  repository.

## Each fork carries its own license notice

`THIRD-PARTY-NOTICES.md` in this repository does **not** relicense code that
lives in a separate submodule. Each fork therefore carries its own
`LICENSE-MADEIRA.md` and `CONTRIBUTING.md` stating what is licensed how:

- `wine/LICENSE-MADEIRA.md` — the LGPL-2.1 §3 conversion, exactly what changed
  and the two deliberate exceptions.
- `FEX/LICENSE-MADEIRA.md`, `dxmt/LICENSE-MADEIRA.md` — upstream MIT
  preserved; Madeira's modifications GPL-3.0-or-later. `dxmt`'s notice
  also records the Direct3D 9 / DXSO import, file by file, which is kept under
  LGPL-2.1-or-later as received.
- `FEX/External/rpmalloc/LICENSE-MADEIRA.md` — 0BSD preserved; only Will
  Faust's commits are GPL, and authorship is distinguishable via `git log`.

### What relicensing does and does not achieve

The goal is that **distributed** derivatives stay open source. Stated honestly:

- **It is not retroactive.** The FEX, DXMT and Wine forks were public before
  this change, under their upstream permissive/lesser licenses. Anyone who
  already obtained a copy keeps those rights, and that grant cannot be revoked.
  Only contributions from 2026-08-28 onward are GPL-only.
- Upstream projects are unaffected and their code stays available from them
  under its original license.
- The GPL constrains distribution, not private modification or internal use.
- It does not cover games or other independent programs merely run through
  Madeira.

## Original vs. derived work in this repository

Do **not** assume that everything outside the submodules is original. It is not.

- `build/ntdll-unix/`, `build/wineserver/`, `build/win32u-unix/` and similar are
  substantially **Wine-derived**. Files such as `build/ntdll-unix/loader_ios.c`
  are forks of upstream Wine sources and retain upstream copyright headers
  (e.g. "Copyright (C) 2020 Alexandre Julliard"). Roughly 2,700 files under
  `build/` carry an upstream copyright notice of some kind.
- `build/gnutls-ios/` contains build scripting only; the library sources are
  fetched separately (see the open issue below).
- `app/`, `tools/` and `tests/` are largely original, but contain vendored and
  derived files too.
- `app/Madeira/SwiftSteam/` is derived from Jfishin's Madeira Steam client. Jfishin
  gave permission to use it ("do whatever you want with it") in the Madeira
  Discord server on 2026-09-22; Will Faust is a member of that server and saw
  the message. Details and a per-file audit: `docs/STEAM_SIGNIN.md`.

Rather than claim authorship of whole directories: **original Madeira-authored
files that do not carry another license notice are licensed under
GPL-3.0-or-later.** Files carrying their own copyright or license header are
governed by that header.

## Code from MetalSharp (AGPL-3.0)

Nightly 0.2.83 and later contain code ported from **MetalSharp** (patches `fex/0025`, `fex/0026` and `fex/0031`,
and MetalSharp-Wine), written by **BOR1NG (Avery Felts, <https://github.com/aaf2tbz>)** and licensed **AGPL-3.0**.
Madeira thanks BOR1NG for this work. It is used in these fixes:

| Fix | Where | What |
|---|---|---|
| Overwatch 2 "section views" (`env.MADEIRA_EC_SECTION_VIEWS = 0` off) | `build/fex-patches/0005-windows-ios-section-views.patch` (FEX `Core.cpp`, `Module.cpp`, `InvalidationTracker.cpp/.h`) and `wine/dlls/ntdll/signal_arm64ec.c` | Several views of one file mapping are tracked so a write through one view invalidates translated code in the others; the changed-code block is placed right after the current block (MetalSharp `fex/0025`, `fex/0026`). |
| Overwatch 2 debug registers (`env.MADEIRA_EC_DEBUG_REGS = 0` off) | `wine/dlls/ntdll/signal_arm64ec.c`, FEX `Module.cpp` | The x86 debug registers pass through a thread's context (the idea is cited from MetalSharp-Wine `4614051`). |
| Overwatch 2 XSAVE state revert (`env.MADEIRA_EC_XSTATE_REVERT = 0` off) | `wine/dlls/ntdll/signal_arm64ec.c`, `wine/dlls/ntdll/unix/system.c` | Credit in the source comments: BOR1NG, MetalSharp-Wine. |
| Intel flag behaviour (`env.MADEIRA_FEX_INTEL_FLAGS = 1` on, off by default) | `build/fex-patches/0010-fexcore-intel-flags.patch` (FEXCore `ALUOps.cpp`, `OpcodeDispatcher.cpp/.h`, `OpcodeDispatcher/Flags.cpp`) | Where x86 leaves a flag undefined, the emulator gives what Intel hardware gives (MetalSharp `fex/0031`). |
| Overwatch 2 clock and CPU speed (`env.MADEIRA_EC_TSC_MHZ = 0` off; MetalSharp-Wine patch 0134, LGPL) | `wine/dlls/ntdll/unix/system.c`, `wine/programs/wineboot/wineboot.c` | The CPU speed the system reports follows the timer's own frequency. Credit: BOR1NG (Avery Felts). |
| Overwatch 2 x64 context fields (`env.MADEIRA_EC_CTX_X64_FIELDS = 0` off; MetalSharp-Wine d100ac4215, LGPL) | `wine/dlls/ntdll/signal_arm64ec.c` | The x64 fields of a thread context are carried through. Credit: BOR1NG (Avery Felts). |

As that code is AGPL-3.0, the complete corresponding source of every build that contains it is published with that
build's release at <https://github.com/camhoc/Madeira> (AGPL-3.0 section 13). Madeira's own code remains
GPL-3.0-or-later (GPL-3.0 section 13 and AGPL-3.0 section 13 let the two be combined). The AGPL-3.0 text is in
`LICENSES/AGPL-3.0.txt` (in the app: `licenses/AGPL-3.0.txt`), and the files are also listed in `FEX/LICENSE-MADEIRA.md`.

## Code from MetalSharp-Wine (LGPL-2.1) and MetalSharp's FEX patches (MIT)

Nightlies 0.2.91 and 0.2.92 contain fourteen Overwatch 2 items (nine in 0.2.91, four more in 0.2.92, one opt-in in 0.2.93) ported from MetalSharp-Wine (<https://github.com/metalsharp/MetalSharp-Wine>)
and MetalSharp's FEX patches, written by **BOR1NG (Avery Felts, <https://github.com/aaf2tbz>)**. The Wine changes are
**LGPL-2.1**, the FEX changes **MIT**. Madeira thanks BOR1NG for all of them.

| Fix (off switch) | MetalSharp source | Where |
|---|---|---|
| cs2-volatile-metadata, 0.2.185 (`env.MADEIRA_CS2_VOLATILE_STRIP = 0`): Counter-Strike 2's x64 modules lose their volatile metadata, so FEX orders every access | MetalSharp-Wine PR 172, commit c7136c8 (Avery Felts, LGPL-2.1-or-later) | `wine/dlls/ntdll/signal_arm64ec.c` |
| bsd-sockets (`env.MADEIRA_BSD_SOCKETS = 0`) | MetalSharp-Wine 0155 (LGPL-2.1) | `wine/dlls/ntdll/unix/socket.c`, `virtual.c`, `unix_private.h`, `wine/dlls/ws2_32/unixlib.c`, `wine/server/fd.c`, `file.h`, `sock.c`, `build/wineserver/fd_ios.c`, `build/ntdll-unix/virtual_ios.c` |
| isec-bound (`env.MADEIRA_EC_ISEC_BOUND = 0`) | MetalSharp-Wine 554d343543 (LGPL-2.1) | `wine/dlls/ntdll/signal_arm64ec.c` |
| ro-view-cow (opt-in `env.MADEIRA_EC_RO_VIEW_COW = 1`) | MetalSharp-Wine (LGPL-2.1) | `build/ntdll-unix/virtual_ios.c` |
| selector-answer (`env.MADEIRA_EC_SELECTOR_ANSWER = 0`) | MetalSharp-Wine (LGPL-2.1) | `build/ntdll-unix/signal_arm64_ios.c` |
| partial-copy (`env.MADEIRA_SRV_PARTIAL_COPY = 0`) | MetalSharp-Wine 9df1933a57 (LGPL-2.1) | `build/wineserver/mach_ios.c` |
| pop-rsp-fault (`env.MADEIRA_FEX_POP_RSP_FAULT = 0`) | FEX patch 0003 (MIT) | `build/fex-patches/0012-fexcore-pop-rsp-fault.patch` |
| x87-flags (`env.MADEIRA_FEX_X87_FLAGS = 0`) | FEX patch 0006 (MIT) | `build/fex-patches/0013-fexcore-x87-flags.patch` |
| fex-int-av (opt-in `env.MADEIRA_FEX_INT_AV = 1`), by **Sean LaPlante** | FEX-Emu PR 6247 (MIT) | `build/fex-patches/0080-fex-int-av.patch` |
| x87-ctx (`env.MADEIRA_EC_X87_CTX = 0`) | FEX patch 0033 (MIT) | `build/fex-patches/0014-windows-ios-x87-ctx.patch` |
| df-ctx (`env.MADEIRA_EC_DF_CTX = 0`) | FEX patch 0004 (MIT) | `build/fex-patches/0015-windows-ios-df-ctx.patch`, `wine/dlls/ntdll/signal_arm64ec.c`, `unwind.h` |
| kuser-rebase (`env.MADEIRA_FEX_KUSER_REBASE = 0`) | FEX patch 0001 (MIT) | `build/fex-patches/0017-fexcore-kuser-rebase.patch` |
| cpu-identity (`env.MADEIRA_CPU_IDENTITY = 0`) | FEX patch 0028 (MIT) and a Wine idea from 198a71f8fa (LGPL-2.1) | `build/fex-patches/0018-fexcore-cpu-identity.patch`, `build/ntdll-unix/server_ios.c`, `hw_registry_ios.h` |
| code-buffer-big (opt-in `env.MADEIRA_FEX_CODE_BUFFER_MB = 256`) | idea from FEX patch 0045 (MIT) | `build/fex-patches/0019-fexcore-code-buffer-big.patch`, `build/ntdll-unix/virtual_ios.c` |
| hard-error-log (`env.MADEIRA_HARD_ERROR_LOG = 0`) | MetalSharp-Wine 0084 (LGPL-2.1) | `wine/dlls/ntdll/unix/system.c` |
| globalroot (`env.MADEIRA_GLOBALROOT = 0`) | MetalSharp-Wine 0085 (LGPL-2.1) | `wine/dlls/ntdll/unix/file.c` |
| fex-fast-locks (opt-in `env.MADEIRA_FEX_FAST_LOCKS = 1`), by **AxxzyWasTaken**: a critical section nobody else holds is taken and given back inside FEX | MetalSharp-Wine commit e95950b27a, `Arm64ECFastLeaves.h` (MIT), modified for Madeira | `build/fex-patches/0079-fex-fast-locks.patch` |

## Code from Mullion (LGPL-2.1-or-later)

Nightly 0.2.89 and later contain six Direct3D 11 fixes ported from **Mullion** (<https://github.com/dttdrv/mullion>, by
dttdrv and contributors, a DXMT fork under **LGPL-2.1-or-later**, the same license as the DXMT files they touch): a null
FinishCommandList, illegal constant-buffer ranges, releasing an object already at zero, a draw with no vertex shader,
fences on video-support devices, and fence events. The change is `src/d3d11` and `src/util/util_mullion_fix.hpp` in the
`dxmt` folder; each call site names the Mullion commit it came from. Off switch: `env.MADEIRA_DXMT_MULLION_FIXES = 0`
(and one switch per fix). Thank you, dttdrv.

`build/dxmt-patches/0040-dxmt-state-skip.patch` ports six more Direct3D 11 commits by **BOR1NG** (Avery Felts,
<https://github.com/aaf2tbz>) from <https://github.com/aaf2tbz/mullion>, also LGPL-2.1-or-later: 145cb76e, 79f6b6e1,
cb7ecf22, 952ac851, 0b7b613f and 75d828aa. Off by default: `env.MADEIRA_DXMT_STATE_SKIP = 1` turns it on.

`build/dxmt-patches/0042-dxmt-replay-slots.patch` ports Mullion 999f30a by dttdrv (LGPL-2.1-or-later). Off by default:
`env.MADEIRA_DXMT_REPLAY_SLOTS = 1` turns it on.

## Code from BCD (thebcd69/bcd-games)

Includes work from BCD by thebcd69 (https://github.com/thebcd69/bcd-games)

The controller editor selection and alignment in TouchControlEditing.swift and the
arranging gestures in ContentView.swift are adapted from BCDTouchLive.swift and
BCDTouchControls.swift at sky9662/bcd-games commit
2fa14a0b1fcdd983f51897ff425e5f2c2ecdf917, modified for Madeira on 2026-12-26.
Their original GPL-3.0-only / LICENSE-BCD.md notices are retained.

The opt-in DLL list (`env.MADEIRA_OPTIN_DLLS`, `build/wine-pe/build-optin-dlls.sh`, `build/wine-pe/bcd-patches/`) is
ported from BCD under GPL-3.0 with BCD's additional terms; their text is `LICENSE-BCD.md` at the top of this repository.
A build that contains it comes with its full source.

The Direct3D 8 and DirectDraw routes (`env.MADEIRA_D3D8 = d3d9`, `env.MADEIRA_DDRAW = cnc`: `madeira_link_wow_routes` in
`app/Madeira/WineProcessBridge.m`, `build/wine-i386/build-d3d8to9.sh`, `build/wine-i386/build-cnc-ddraw.sh`,
`third-party/cnc-ddraw/bcd/ddraw_dx1.h` and the `BCD-SOURCE.txt` notes) are ported from BCD 0.1.1014 (round 602) by
MrBouza on 2026-12-22, under GPL-3.0 with BCD's additional terms (`LICENSE-BCD.md`); the third-party sources they build
are listed in the table above.

[BCD](https://github.com/thebcd69/bcd-games) is a GPL-3.0-or-later fork of Madeira by
**thebcd69** (the same person as bahacan16 in the credits). Two sets of his work entered
this repository through pull request #516 (merged 2026-11-01) without naming him, and
this section corrects that:

- **His pull requests willfaust/Madeira#337 to #346**, which he opened on 2026-10-15 and
  closed on 2026-10-18 before they were merged. This credits him for them. Closed pull
  requests cannot be merged, so their commits were taken from the pull request branches
  and committed under 125hz's name, 17 of the 19 with his timestamps intact. About 1,200
  of those lines are still in the tree.
- **His public fork**, as of its 2026-10-26 state: about 4,100 lines were copied into
  existing files and into the new memory-host extension files on 2026-10-26 (commits
  "Engine: merge community generic fixes" and "Host tests for the merged engine
  switches"), and 30 of his tested game lists were ported into
  `app/Madeira/GameRecommendations.swift`. The instruction to Claude was to research the
  fork only and create our own implementation; Claude copied it instead and left his
  name off.

The copied code is his under GPL-3.0-or-later (none of these files is marked
"BCD Material" under his `LICENSE-BCD.md`, so its section 7 terms do not attach). Every
file below now carries his copyright line and the date of modification, as GPL-3.0
section 5 requires. Counts are non-trivial lines identical to his, by source:

| File | from PRs #337-#346 | from the fork |
|---|---|---|
| `app/Madeira/GameRecommendations.swift` | 102 | 0 |
| `app/Madeira/MemoryHostProtocol.h` | 0 | 36 |
| `app/Madeira/MemoryHostTest.h` | 0 | 7 |
| `app/Madeira/MemoryHostTest.m` | 0 | 174 |
| `app/Madeira/Winios/Winios.m` | 0 | 3 |
| `app/MadeiraMemoryHost/Info.plist` | 0 | 22 |
| `app/MadeiraMemoryHost/MemoryHost.m` | 0 | 55 |
| `build/madeira-d3d12/build-pe.sh` | 3 | 9 |
| `build/ntdll-unix/audio_null_ios.c` | 24 | 114 |
| `build/ntdll-unix/env_ios.c` | 0 | 10 |
| `build/ntdll-unix/hw_registry_ios.h` | 0 | 15 |
| `build/ntdll-unix/loader_ios.c` | 0 | 43 |
| `build/ntdll-unix/process_ios.c` | 2 | 134 |
| `build/ntdll-unix/server_ios.c` | 0 | 345 |
| `build/ntdll-unix/signal_arm64_ios.c` | 0 | 340 |
| `build/ntdll-unix/thread_ios.c` | 39 | 125 |
| `build/ntdll-unix/virtual_ios.c` | 209 | 633 |
| `build/tools/gen-config-catalog.py` | 8 | 9 |
| `build/win32u-unix/class_ios.c` | 0 | 18 |
| `build/win32u-unix/d3dkmt_ios.c` | 0 | 183 |
| `build/win32u-unix/driver_ios.c` | 0 | 112 |
| `build/win32u-unix/madeira_kmt.h` | 0 | 1 |
| `build/win32u-unix/sysparams_ios.c` | 0 | 121 |
| `build/wineserver/mapping_ios.c` | 0 | 70 |
| `build/wineserver/queue_ios.c` | 0 | 19 |
| `madeira-d3d12/src/madeira_ir_abi.h` | 0 | 3 |
| `madeira-d3d12/src/pe/madeira_d3d12.c` | 668 | 209 |
| `madeira-d3d12/src/unix/madeira_ir_unix.mm` | 0 | 3 |
| `madeira-d3d12/tests/windows/cube_window.c` | 0 | 7 |
| `tests/host/check-alias-release.py` | 0 | 209 |
| `tests/host/check-avail-phys.py` | 0 | 96 |
| `tests/host/check-d3d12-fl-12-1.py` | 0 | 80 |
| `tests/host/check-fence-early.py` | 0 | 145 |
| `tests/host/check-fex-band-keep.py` | 0 | 69 |
| `tests/host/check-game-recommendations.py` | 111 | 5 |
| `tests/host/check-hw-registry.py` | 0 | 7 |
| `tests/host/check-jit-dump-optin.py` | 0 | 41 |
| `tests/host/check-jumbo-half.py` | 0 | 81 |
| `tests/host/check-kmt-adapter.py` | 0 | 4 |
| `tests/host/check-quiet-log.py` | 13 | 0 |
| `tests/host/check-reserved-area-retry.py` | 0 | 202 |
| `tests/host/check-spawn-cwd-log.py` | 0 | 22 |
| `tests/host/check-tail-carve-exec.py` | 0 | 68 |
| `tests/host/check-tiny-window.py` | 0 | 57 |
| `tests/host/check-va-pressure-gap.py` | 0 | 46 |
| `tests/host/check-vcrt-arm64-key.py` | 0 | 138 |
| `tests/host/check-vmon-identity.py` | 0 | 42 |

The generated `app/Madeira/ConfigCatalog.generated.swift` carries his option entries
through `build/tools/gen-config-catalog.py`. A few files share one to four lines with his
fork (`Onboarding.swift`, `check-onboarding.py`, `check-pool-split.py`,
`storage_device_ios.h` and others) and are not listed.


### Upstream Madeira pull requests by TimmyTurner51, taken via BCD (outside code, batch 3 / build 202)

Three opt-in fixes (all OFF unless their switch is 1) are ports of open willfaust/Madeira pull requests by
TimmyTurner51 (LGPL-2.1-or-later), taken via BCD 0.1.1009 by thebcd69 (https://github.com/thebcd69/bcd-games,
commit 438afa4): #658 emu-ret-fastpath (`env.MADEIRA_EMU_RET_FASTPATH`, build/ntdll-unix/signal_arm64_ios.c),
#655 audio-clock-guard (`env.MADEIRA_AUDIO_CLOCK_GUARD`, build/ntdll-unix/audio_clock_guard.h, audio_null_ios.c),
#656 sendport-cache (`env.MADEIRA_SENDPORT_CACHE`, build/wineserver/mach_ios.c). The copied lines keep their
licence notice and credit comments. A build containing them is posted with its full source.

The Direct3D 9 vertex-buffer range refresh (build/dxmt-patches/0027-d3d9-vertex-range-per-draw.patch, env.DXMT_D9_VB_RANGE, and tests/host/check-dxmt-d9-vb-range.py) follows BCD's tools/patch-dxmt-d9-vb-range.py and its test, written again for Madeira's index-range code by MrBouza on 2026-12-22 (GPL-3.0 with BCD's terms; the new d3d9_vb_range.hpp is under DXMT's Zlib licence).

Multi-argument ExecuteIndirect from CPU-written records (madeira-d3d12/src/pe/madeira_d3d12.c `mad_indirect_expand` and `mad_indirect_arg_size`, env.MADEIRA_D3D12_INDIRECT_EXPAND, and tests/host/check-d3d12-indirect-expand.py) is by noralstat (thebcd69/bcd-games pull request #67, GPL-3.0-only), taken via BCD 0.1.1023 by thebcd69 and modified for Madeira on 2026-12-22; BCD's additional terms are in LICENSE-BCD.md.

Screen effects (app/Madeira/ScreenEffects.swift, ScreenEffectsUI.swift, ScreenEffectsEngine.h and .m, env.MADEIRA_SCREEN_FX and `screen-fx`): the shader, the looks and the .cube reader are by thebcd69 (BCD, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

Smooth motion (app/Madeira/VideoFrames.h, .m and .swift, env.MADEIRA_VIDEO_FRAMES and `video-frames`): the worker that runs Apple's video frame interpolation, the choice of pixel formats and the color conversion are by thebcd69 (BCD, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md. The one-command-buffer-per-picture arrangement follows patch 0189 of Porthole (https://github.com/tylerkaska112/Porthole, GPL-3.0-or-later, copyright 2026 The Porthole authors).

The compile guard for the code buffer sweep (build/fex-patches/0078-fex-compile-guard.patch, env.MADEIRA_FEX_COMPILE_GUARD) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-22; additional terms are in LICENSE-BCD.md.

Immediate context protection at creation (build/dxmt-patches/0039-dxmt-ctx-serialize.patch, env.MADEIRA_D3D11_SERIALIZE) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-22; additional terms are in LICENSE-BCD.md.

Swap chain creation failures (build/dxmt-patches/0038-dxmt-swap-init-fail.patch, env.MADEIRA_SWAP_INIT_FAIL) are by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-22; additional terms are in LICENSE-BCD.md.

B4G4R4A4 textures (madeira-d3d12/src/pe/madeira_d3d12.c `mad_bgra4_swizzle`, env.MADEIRA_D3D12_BGRA4) are by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-22; additional terms are in LICENSE-BCD.md.

Typed buffer clears (madeira-d3d12/src/pe/madeira_d3d12.c `mad_record_typed_buf_clear`, env.MADEIRA_D3D12_TYPED_BUF_CLEAR) are by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

NVIDIA calls without a GPU handle (build/dxmt-patches/0047-nvapi-null-gpu.patch, env.MADEIRA_NVAPI_NULL_GPU and env.MADEIRA_NVAPI_DEVICE_ID) are by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

Geometry shader inputs that carry the render target or viewport index (build/dxmt-patches/0048-gs-input-siv.patch, env.MADEIRA_GS_INPUT_SIV) are by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The inverse daylight saving test in wine/dlls/ntdll/unix/system.c (get_timezone_info, env.MADEIRA_TZ_INVERSE_DST) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

Reserve views past the end of a file (build/ntdll-unix/virtual_ios.c `ios_section_view_grow`, build/wineserver/mapping_ios.c map_view, env.MADEIRA_SECTION_VIEW_GROW, and tests/host/check-section-view-grow.py) are by Dragooon (willfaust/Madeira pull request #632, GPL-3.0-or-later), taken via BCD 0.1.1024 by thebcd69 (GPL-3.0-only) and modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The ID3D12Fence1 answer (madeira-d3d12/src/pe/madeira_d3d12.c fence_QI and g_fence_vtbl1, env.MADEIRA_D3D12_FENCE1) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The launcher-wait rule (build/madeira_wait_children.h and its use in app/Madeira/WineProcessBridge.m, env.MADEIRA_WAIT_SYSTEM_END) is by thebcd69 (BCD, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

D3DXCreateVolumeTextureFromResourceExA/W in wine/dlls/d3dx9_36/texture.c (env.MADEIRA_D3DX9_VOLUME_RESOURCE) are by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The type test in the HLSL expression vectorizer (wine/libs/vkd3d/libs/vkd3d-shader/hlsl_codegen.c is_same_vectorizable_expr, env.MADEIRA_HLSL_VECTOR_TYPES) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The span test in the image sync (build/ntdll-unix/virtual_ios.c ios_jit_pe_span, env.MADEIRA_IAT_SYNC_SPAN) and tests/host/check-iat-sync-span.py are by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

Texture UAV clear ranges (madeira-d3d12/src/pe/madeira_d3d12.c `mad_uav_window` and `mad_uav_rect`, env.MADEIRA_D3D12_UAV_CLEAR_RANGES) are by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-22; additional terms are in LICENSE-BCD.md.

The import anchor in wine/dlls/msvcp90/exception.c (msvcp_exit_thunk_anchor) follows build/wine12/ec_crt.py by thebcd69 (BCD 0.1.1024, GPL-3.0-only), written again for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The Zink renderer check in build/win32u-unix/opengl_ios.c (is_zink, read before the context is freed) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-22; additional terms are in LICENSE-BCD.md.

BCD's tested per-game settings (recommended/recommendations.json version 102, 2026-12-14) are in build/bcd-recommendations/recommendations.json, unchanged; build/tools/gen-bcd-recommendations.py turns the lists for games Madeira has no list of its own for into GameRecommendations.bcdTitles (ported by MrBouza on 2026-12-22, under GPL-3.0 with BCD's terms; modified for Madeira on 2026-12-22: only complete lists BCD's notes do not mark untried, no trace lines, see the generator's header and build/bcd-recommendations/held.tsv).

## Microsoft Visual C++ runtime redistributables — NOT DISTRIBUTED

Games built with MSVC require Microsoft's Visual C++ runtime DLLs. Those are
Microsoft-authored binaries, redistributable only under the Visual Studio
redistributable terms and only in unmodified form. They are **not** covered by
this project's license and are **no longer tracked in this repository**;
`app/Madeira/x86_64-vcruntime/*.dll` is gitignored and must be supplied locally.
See `tools/fetch-vcruntime.md`.

### Earlier malformed copies were purged from history

Twelve such DLLs were previously committed here, and they had been modified:
each one's Authenticode signature had been truncated away, removing exactly the
advertised certificate payload and leaving a PE header still claiming a
signature the file no longer contained.

Those blobs have been removed from this repository's history entirely. Anyone
holding a clone or fork taken before the rewrite may still have them, and should
not redistribute those copies.

## Microsoft DXIL validator (`dxil.dll`) — NOT TRACKED

Mesa's D3D12 driver signs the DXIL shaders it compiles with Microsoft's
validator, `dxil.dll`. It is a Microsoft-authored binary under Microsoft's own
licence terms (`LICENSE-MS.txt` in the DirectXShaderCompiler release), not under
this project's licence. It is **not tracked in this repository**:
`build/mesa-d3d12/build.sh` downloads the official release
(DirectXShaderCompiler v1.9.2609, `dxc_2026_09_29.zip`), checks its SHA-256,
and copies `bin/x64/dxil.dll` unmodified into `app/Madeira/x86_64-opengl/`
with that licence beside it as `LICENSE-dxil.txt`. Whether a published build
includes it is the maintainer's decision.

## Corresponding source for the statically linked libraries

`libgmp.a`, `libnettle.a`, `libhogweed.a` and `libgnutls.a` are tracked as
compiled binaries, so the exact sources they were built from are tracked too:

- `build/gnutls-ios/src/gmp-6.3.0.tar.xz`
- `build/gnutls-ios/src/nettle-3.10.2.tar.gz`
- `build/gnutls-ios/src/gnutls-3.8.13.tar.xz`
- `build/gnutls-ios/src/SHA256SUMS` -- checksums for the above
- `build/gnutls-ios/build.sh` -- the exact build machinery and configure flags

All three are unmodified upstream releases; no patches are applied. A reference
to an upstream project would not have been enough on its own, which is why the
tarballs themselves are here.

FFmpeg's archives are git-ignored outputs of its build script (like
`libntdll_unix.a`), but the app links them, so a built package contains them
and the exact source they are built from is tracked here in the same way:

- `build/ffmpeg/src/ffmpeg-7.1.5.tar.xz` -- the unmodified upstream release
  from `ffmpeg.org`
- `build/ffmpeg/src/SHA256SUMS` -- its checksum
  (`733984395e0dbbe5c046abda2dc49a5544e7e0e1e2366bba849222ae9e3a03b1`), which
  every run of the build script verifies before extracting
- `build/ffmpeg/build.sh` -- the exact build machinery and configure flags. No
  patches are applied, and the script needs no network.

Wine Mono is not linked into anything: `build/wine-mono/bundle.sh` copies the
prebuilt runtime into the bundle as files. Its source release is 372 MB, too
large for the repository, so it is pinned rather than tracked:

- `build/wine-mono/pin.sh` -- the version, and the SHA-256 of both the x86
  tarball that is bundled and `wine-mono-11.0.0-src.tar.xz`, its source
  (`c504cb0b91ce09b72869e063844ce114564d4ac340479a82aa6789f51510e520`)
- `build/wine-mono/fetch.sh --source` -- downloads both from
  `https://dl.winehq.org/wine/wine-mono/11.0.0/` and verifies them

Release builds do not ship Wine Mono (decided 2026-10-06): the packaging step
removes `wine-mono/` from the app, and Madeira fetches it from WineHQ on first
use instead (`app/Madeira/WineMono.swift`), so the copy on a device comes from
WineHQ, not from Madeira. A release that did ship it would have to attach that source
tarball next to the package and add the licence texts COPYING lists to
`LICENSES/`.

## Relinking and static linking

The Wine-derived unix libraries, the crypto stack and FFmpeg are linked **statically**
into the app binary.

LGPL section 6 (v2.1) / section 4 (v3) contemplates a recipient being able to
relink the application against a modified version of the library. Providing the
library's source alone does not satisfy this; the relevant clauses also
contemplate supplying the application in a form — object code or source — that
permits relinking. This repository does not currently ship such a package.

Note the distinction between publishing source and distributing binaries.
Publishing this repository alone distributes no combined binary, so the
question does not arise. **Handing someone a built `.ipa` does distribute one.**

For any `.ipa` given to a tester, supply the corresponding source at that exact
commit together with the build and signing instructions needed to reproduce it.
That is a practice to follow, not something the repository can satisfy on its
own.

If relinking needs to be supported properly, shipping the Wine-derived parts as
a dynamic framework is one possible approach, and easier to plan for than to
retrofit -- though on iOS it is not a complete answer by itself, since code
signing may still prevent a recipient from substituting a modified framework
into a signed app.

## Present in the working tree but not distributed

`LiveContainer/` and `research/LiveContainer/` are AGPL-3.0 reference copies
used for local research. Both are gitignored, untracked, and no part of them is
linked into or shipped with the app. They form no part of the combined work.

## Optional experimental Vulkan backend

`build/vulkan-ios/fetch.sh` retrieves the official KhronosGroup/MoltenVK v1.4.2
iOS archive, pinned by SHA-256. MoltenVK and its bundled shader-conversion code
are distributed under Apache-2.0; the archive's license is copied by the optional
build to `app/Madeira/legal/LICENSE-MoltenVK.txt`. The integration and Wine Unix
adapters retain their LGPL-2.1-or-later source notices. No third-party runtime
binary is added to this repository. Build and validation limits are documented
in `build/vulkan-ios/README.md`.

## Outside code added in build 206

- `build/ntdll-unix/pukey_binned3.h` and its use in `virtual_ios.c`: ported from Horoshik/Madeira-Pukey commit 81ee053 (GPL-3.0 fork of Madeira; the files keep their LGPL-2.1-or-later notice). Credit: Horoshik. Original finding: Coratol-Rirris (willfaust/Madeira issue 667).
- RG32 atomic rule in DXMT (`build/dxmt-patches/0016`): our own code; the idea is from VertXcorporation's patch of December 2026.

## Code from Porthole (GPL-3.0-or-later)

The Amazon Games sign-in, service calls, manifest reader and installer in `app/Madeira/SwiftAmazon/` (AmazonAuth.swift,
AmazonAPI.swift, AmazonManifest.swift; `env.MADEIRA_AMAZON`) are taken from `app/Sources/Amazon/` of Porthole
(https://github.com/tylerkaska112/Porthole, commit 99ec315), Copyright (C) 2026 The Porthole authors, licensed
GPL-3.0-or-later like Madeira itself, by way of BCD by thebcd69 (https://github.com/thebcd69/bcd-games), who modified
them in November 2026. Modified for Madeira on 2026-12-23; each file says what changed.

The Frame generation gates in `dxmt/src/winemetal/unix/winemetal_unix.c` (the drawable gate, the screen-rate gate and the
slow-game limits) follow patches 0135 to 0138 of Porthole (https://github.com/tylerkaska112/Porthole, commit 99ec315),
Copyright 2026 The Porthole authors, licensed GPL-3.0-or-later like Madeira itself. The credit is also in the source
comment, and the code was modified for Madeira. Frame generation stays off unless a game's own setting turns it on (`env.MADEIRA_FRAMEGEN`).

Lossless Scaling frame generation (build/dxmt-patches/0113-dxmt-lossless-scaling.patch, the bridge for Direct3D 12 in
madeira-d3d12/src/pe/madeira_d3d12.c, app/Madeira/LosslessScaling.swift and LosslessScalingLive.swift, `lossless-scaling` and
`env.MADEIRA_LOSSLESS`) is taken from Porthole (https://github.com/tylerkaska112/Porthole, commit 99ec315, patches 0189, 0191, 0196 and
0197 and app/Sources/Core/Lossless*.swift), Copyright (C) 2026 The Porthole authors, licensed GPL-3.0-or-later like Madeira itself, by
way of BCD by thebcd69 (GPL-3.0-only, additional terms in LICENSE-BCD.md), who modified it in November 2026. Modified for Madeira in
December 2026. The order of its passes and the list of shader numbers follow lsfg-vk 1.0.0 (https://github.com/PancakeTAS/lsfg-vk,
Copyright (c) 2025 lsfg-vk, MIT; text in `LICENSES/MIT-lsfg-vk.txt`). Nothing of Lossless Scaling itself is in Madeira: its file is
downloaded from Steam with the player's own account, when that account owns it.

The empty context guard in signal_set_full_context, build/ntdll-unix/signal_arm64_ios.c (env.MADEIRA_ZERO_CONTEXT_KEEP) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The size/move loop wake in build/win32u-unix/driver_ios.c and defwnd_ios.c (env.MADEIRA_MOVE_LOOP_WAKE) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The view check in mprotect_exec, build/ntdll-unix/virtual_ios.c (env.MADEIRA_MZ_VIEW_CHECK) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The heap address alignment in madeira-d3d12/src/pe/madeira_d3d12.c (d3d12-heap-va-align) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The code buffer policy for the program being played in build/ntdll-unix/virtual_ios.c (env.MADEIRA_POOL_CODE_FOREGROUND) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The release of an ended process's emulator arena memory in build/ntdll-unix/virtual_ios.c (env.MADEIRA_FEX_ARENA_REAP) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The system call test in both fault loop breakers, build/ntdll-unix/signal_arm64_ios.c (env.MADEIRA_SYSCALL_PROBE_LOOP) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

The CoreHaptics exception guard in app/Madeira/PadOutput.m (env.MADEIRA_HAPTIC_GUARD) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

## JIT inside LiveContainer

The check for LiveContainer's Helper Process Support (MadeiraLCHelper in app/Madeira/JITBuiltInHost.swift) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), portions copyright 2026 le0-VV, modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

## Controller macros and the Screenshot button

app/Madeira/PadMacros.swift and app/Madeira/GameScreenshot.swift are ported from BCD 0.1.1024 by thebcd69 (GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

## Radial menu

app/Madeira/TouchRing.swift is ported from BCD 0.1.1024 (app/Madeira/BCDRadial.swift and BCDRadialViews.swift) by thebcd69 (GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

## Magnifier

app/Madeira/Magnifier.swift is ported from BCD 0.1.1024 (app/Madeira/BCDMagnifier.swift, BCDMagnifierBar.swift and BCDMagnifierLive.swift) by thebcd69 (GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

## GOG cloud saves

app/Madeira/SwiftGOG/GOGCloudSaves.swift is written for Madeira from the protocol in heroic-gogdl (https://github.com/Heroic-Games-Launcher/heroic-gogdl, GPL-3.0).

## FEX: a work buffer that cannot be allocated

The check in `FEX/FEXCore/include/FEXCore/Utils/ThreadPoolAllocator.h` and its callers (`[fex-pool-null]`) is adapted from BCD 0.1.1024
(`tools/patch-fex-ios-pool-alloc-null.py`), Copyright 2026 thebcd69, GPL-3.0-only with the section 7 terms in its LICENSE-BCD.md,
and was modified for Madeira. FEX itself stays MIT.

## Code from FineWine (LGPL-2.1-or-later)

The MEM_RESET change (build/ntdll-unix/virtual_ios.c `ios_mem_reset_reuse`, env.MADEIRA_MEM_RESET_REUSE) is based on "ntdll: reclaim anonymous MEM_RESET pages on macOS" by Hernan Florez Burgos, patches/runtime/0168 of FineWine (https://github.com/stoicswe/FineWine, commit b863458), LGPL-2.1-or-later, modified for Madeira on 2026-12-23.

## Code from FineWine and Siliconium (DXMT, LGPL-2.1-or-later)

The larger-than-depth render target rule (build/dxmt-patches/0043-dxmt-rt-over-depth.patch, env.MADEIRA_D3D11_RT_OVER_DEPTH) is adapted from FineWine patches/dxmt/0013 (https://github.com/stoicswe/FineWine), itself adapted from Siliconium (https://github.com/sirdankdabs/siliconium), LGPL-2.1-or-later, modified for Madeira on 2026-12-23.

Aspect ratio mods (app/Madeira/AspectMods.swift, env.MADEIRA_ASPECT_MODS): the settings-file size rules and the install checks follow work by thebcd69 (https://github.com/thebcd69/bcd-games, GPL-3.0-only), written again for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md.

## Code from protium (DXMT, LGPL-2.1-or-later)

The order in which a Direct3D 11 device stops its compile threads (build/dxmt-patches/0044-dxmt-compile-join.patch, env.MADEIRA_D3D11_COMPILE_JOIN) follows macos/patches/dxmt/0009 of protium (https://github.com/0xLeathery/protium), LGPL-2.1-or-later, modified for Madeira on 2026-12-23.

## Code from EmuPC (GPL-3.0)

Reading the status bar's height outside view updates (app/Madeira/Library.swift, LibraryHUD, env.MADEIRA_HUD_BAR_LATE) is adapted from EmuPC (https://github.com/yabdelsa2862-lab/EmuPC, commit aca7175b), itself based on Madeira, GPL-3.0, modified for Madeira on 2026-12-23.

MIDI output (build/ntdll-unix/midi_out_ios.c and midi_out_ios.h, env.MADEIRA_MIDI) is by thebcd69 (BCD, build/ntdll-unix/bcd_midi_ios.c, GPL-3.0-only), modified for Madeira on 2026-12-23; additional terms are in LICENSE-BCD.md. Its synthesizer is TinySoundFont (build/ntdll-unix/tsf.h, commit a3621a19, only its line endings changed) by Bernhard Schelling, based on SFZero by Steve Folta, under the MIT licence. The app carries the General MIDI sound bank TimGM6mb.sf2 by Tim Brechbill (2004) and David Bolton (2010), unmodified, under GPL-2.0-only, as a separate data file; tools/fetch-soundfont.sh gets it at build time. The notice and both licence texts are in app/Madeira/soundfont/.

dxmt-psize-topology: "Point size only for points" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-unhandled-op: "An unknown shader instruction does not end the game" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-tex-limit: "Texture sizes Metal cannot make are refused" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-swapchain-rotation: "Screen rotation calls answer as on a PC" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-local-share-nomach: "A shared texture works inside the app when iOS gives no port" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-blend-state-null: "No crash on a blend state question without a description" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-tiny-fullscreen: "A tiny window is not taken for the screen size" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-d3d9-any-extent: "Direct3D 9 fullscreen accepts any sensible size" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-query-watchdog: "A lost GPU answer does not stop the game" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-d9-batch-guards: "Direct3D 9 draw batches stay inside their buffers" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-modes-any-bpp: "Screen sizes are listed whatever colour depth is asked" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-rottr-backbuffer: "Rise of the Tomb Raider: a broken window height is repaired" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-headroom-zero: "No memory left counts as no memory left" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-heap-untracked: "Direct3D 12 memory blocks without Metal tracking" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

dxmt-residency-lock: "One thread at a time changes the GPU memory list" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

wine-d3dx-hresult: "DirectX helper calls always write their result" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

wine-apiset-memory: "Newer names of the Windows memory library" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

wine-mf-session-keep-node: "A video goes on when the GPU cannot take its format" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md. The change to Wine is by wenze-allen (willfaust/wine pull request 78, LGPL-2.1-or-later), as carried in BCD.

wine-mf-discard-copy: "Direct3D 9 video pictures are copied without a read-back" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md. The change to Wine is by wenze-allen (willfaust/wine pull request 78, LGPL-2.1-or-later), as carried in BCD.

wine-xattr-one-list: "Faster folder listings" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

wine-d3dx9-effect-compiler: "Mini Ninjas: effects are built by the newer compiler" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

wine-wmreader-streams: "Windows Media reader gives its compressed streams" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md. The change to Wine is by wenze-allen (willfaust/wine pull request 78, LGPL-2.1-or-later), as carried in BCD.

fex-lookup-nomem: "No crash when a thread starts without memory for its code table" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

fex-dep-repromote: "Memory freed and taken again can hold code again" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

fex-callret-small: "Smaller call table per thread" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

fex-no-cpu-area: "Threads of Windows itself do not crash the translator" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

ntdll-hint-storm: "Spelunky 2: a memory request that can never work is moved" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

ntdll-wow-alloc-inside: "The Binding of Isaac: memory stays inside the 32-bit window" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

ntdll-wow-unity-plain: "32-bit Unity games write their code at full speed" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

ntdll-reserved-skip: "32-bit games find room past the system's fixed blocks" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

ntdll-x64-nocopy-dataimp: "Launchers that run without a pool copy find their library data" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

ntdll-exe-window-small-main: "Titanfall 2 starts at the address it wants" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

win32u-report-hz: "Games are told the real refresh rate" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

ntdll-commit-guard-clear: "A leftover guard mark does not block new memory" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

ntdll-gl-empty-extensions: "Far Cry 4's hardware check survives without OpenGL" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

ntdll-kill-reap: "A program ended by another one gives its memory back" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

win32u-display-follow: "Dying Light: the picture fills the screen at every resolution" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

app-system32-x86-tools: "Batch files find reg, find and xcopy" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only), modified for Madeira on 2026-12-24; additional terms are in LICENSE-BCD.md.

wine-effect-fresh-shaders: "Each shader of an effect file is built right" is by thebcd69 (BCD's Wine branch, LGPL-2.1-or-later), modified for Madeira on 2026-12-24.

wine-dir-path-check: "A folder that was moved is still listed right" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

win32u-session-modes: "A saved screen size is remembered" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

d3d12-zero-clear: "Direct3D 12 pictures are cleared to black through any view" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

dxmt-swap-retry-bgra8: "LEGO City Undercover gets a normal window buffer" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

dxmt-d9-indexed-vertex-range: "Resident Evil 4 (2005): far less data copied per draw" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

audio-silent-mic: "A silent microphone for games that want one" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

pause-game: "Pause button in the in-game menu" follows an idea of thebcd69 (BCD 0.1.1024); written for Madeira on 2026-12-24.

phone-rumble: "The iPhone itself vibrates when no controller is connected" follows an idea of thebcd69 (BCD 0.1.1024); written for Madeira on 2026-12-24.

no-input-hint: "A hint when nothing can control the game" follows an idea of thebcd69 (BCD 0.1.1024); written for Madeira on 2026-12-24.

pad-home-share: "A controller's Home and Share buttons reach the game at once" follows an idea of thebcd69 (BCD 0.1.1024); written for Madeira on 2026-12-24.

touch-look-speed: "A quick swipe turns the camera further" follows an idea and figures of thebcd69 and sky9662 (BCD 0.1.1024); written for Madeira on 2026-12-24.

touch-auto-hide: "Touch controls can hide when nobody uses them" follows an idea of thebcd69 (BCD 0.1.1024); written for Madeira on 2026-12-24.

controls-refit: "Touch buttons land right after folding an iPhone Duo" follows an idea of thebcd69 (BCD 0.1.1024); written for Madeira on 2026-12-24.

folder-pick-open: "Adding a drive works on copies signed with another App ID" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

apiset-older-off-line: "Off line for older Windows library names, and Counter-Strike: Source gets its line" is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

d3d12-cross-wait: "A graphics queue that waited for another one reports done at the right time" (madeira-d3d12/src/pe/madeira_d3d12.c `mad_queue_note_wait`, env.MADEIRA_D3D12_CROSS_WAIT) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

d3d12-fence-early-2: "The faster fence setting also covers visibility queries" (madeira-d3d12/src/pe/madeira_d3d12.c `mad_vis_retire_ex`, fence-early = 2) is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-24.

dec25-start-lists: "Need for Speed: Underground 2 keeps its code memory plain" (app/Madeira/GameRecommendations.swift, env.MADEIRA_WOW_RWX_PLAIN) follows the list for it by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md), modified for Madeira on 2026-12-25.

### Work from pull requests to willfaust/Madeira (0.3.12)

wmv-movies: Windows Media movies (WMV decoder transform, WM reader formats and compressed samples, decode-ahead, back-pressure) are by wenze-allen (pull request 631 and its two Wine commits; app and build code GPL-3.0-or-later, Wine and unixlib code LGPL-2.1-or-later). Modified for Madeira on 2026-12-25: decode-ahead is off unless a game's settings turn it on, and back-pressure has an off line.

game-language: the Windows language of a game (Japanese, Simplified and Traditional Chinese) is by wenze-allen (pull request 734, GPL-3.0-or-later); it ships Noto Sans SC under the SIL Open Font License 1.1 (app/Madeira/fonts-zh/LICENSE-NotoSansSC-OFL-1.1.txt).

aokana-list: the settings for Aokana - Four Rhythms Across the Blue are by wenze-allen (pull request 733, GPL-3.0-or-later).

av-compat: the denormal and video compatibility lines are by yufeiran (pull request 588, GPL-3.0-or-later).

dxmt-swap-retry-early: making the LEGO City Undercover window buffer retry before the format is refused (build/dxmt-patches/0114-dxmt-swap-retry-early.patch) is by PGSCOM (pull request 757, GPL-3.0-or-later), modified for Madeira on 2026-12-28; the retry itself is by thebcd69 (BCD 0.1.1024, GPL-3.0-only; additional terms are in LICENSE-BCD.md).

duo-display: screen shapes that follow an iPhone Duo's fold are by Lee Simpson (pull request 624, GPL-3.0-or-later), modified for Madeira on 2026-12-25.

### Store logos

store-art: the logos in app/Madeira/store-art (Battle.net, EA, Epic Games, GOG.com, itch.io, Rockstar Games, Steam, Ubisoft) are drawn from Simple Icons 16.41.0 (github.com/simple-icons/simple-icons, CC0-1.0). Names and logos are trademarks of their owners. They are there only to say which store a card or a row belongs to; Madeira is not made, approved or sponsored by any of these companies. The lettering is Bebas Neue (SIL Open Font License 1.1), drawn into the pictures. No Microsoft or Amazon logo ships with the app.

pad-rumble-auto: the choice to play a controller's rumble on the iPhone, and its config line env.MADEIRA_FORCE_PHONE_RUMBLE, are from sinesterrr's fork of Madeira (https://github.com/sinesterrr/Madeira, GPL-3.0-or-later); written for Madeira on 2026-12-27.
