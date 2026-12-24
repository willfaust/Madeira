# Sources of the Wine Linux binaries (0.2.180-eac)

The Wine Linux engine ships two prebuilt frameworks and a small set of Linux guest files. This
directory holds everything needed to rebuild them: the public upstream commit of each component and
the patches applied on top of it. On 29 Nov 2026 we checked that each patch, applied to its base,
gives back exactly the source tree that was compiled.

Licence: voile-lkd and Neptune are GPL-3.0. FEX is MIT. The Obelisk glue in `ios/` is GPL-3.0-only.
Easy Anti-Cheat and the game files are not modified by any of this.

## ObeliskCore.framework

Recipe: `integration/ObeliskCore/CMakeLists.txt` and `integration/ObeliskCore/README.md`. Exported
symbols: exactly `integration/ObeliskCore/exports.txt`.

| Input | Public base | Patch in `patches/` |
|---|---|---|
| FEX (`FEX_SRC`, `FEX_BUILD`) | FEX-Emu/FEX `fa0eef3cb385763d253d92281f3bb0c2056d96eb` (voile-lkd's `fex` submodule) | `fex-ios.patch` (`External/` untouched) |
| voile-lkd (`OBELISK_VOILE_DIR`: `wsd/`, `input/` headers) | Zagrios/voile-lkd `9a210e623bc38a67904b36a040304d0ae9ff72f2` | `voile-mac.patch` without `fexdarwin/` |
| LKD (`OBELISK_LKD_LIB`) | same voile-lkd commit, `lkd/` | `voile-mac.patch` (`lkd/`), then `lkd-ram-budget.patch`, `lkd-fs-cache.patch`, then `lkd-window-budget-menu.c` copied to `lkd/src/mm/window.c` |
| fexdarwin (`OBELISK_FEXDARWIN_LIB`) | same voile-lkd commit, `fexdarwin/` | `fexdarwin-ios.patch` |
| Neptune vtest (`OBELISK_RENDER_DIR`) | Zagrios/neptune `b1bddb544a413c6106bc19a7b13f76dee6a71ac7` | `neptune-embedded.patch`; libepoxy 1.5.10 release tarball, unmodified |
| Engine, JIT arena, WSD server, input, counters | this directory, `ios/` (`OBELISK_IOS_DIR=obelisk/ios`, `OBELISK_DISPLAY_DIR`/`OBELISK_INPUT_DIR=obelisk/ios/ObeliskHello/App`) | none |

`lkd-swap-donor.patch` (Madeira's donated memory as the first swap stage) applies after the LKD
patches above. It is **not** in 0.2.180-eac; it belongs to the next version.

`tools/obelisk/rebuild-lkd.sh` rebuilds LKD for iOS from these inputs and prints the archive's SHA-256.

Rebuild outline:

```sh
git clone https://github.com/Zagrios/voile-lkd.git voile && cd voile
git checkout 9a210e623bc38a67904b36a040304d0ae9ff72f2 && git submodule update --init fex
git apply --exclude='fexdarwin/*' ../obelisk/patches/voile-mac.patch
git apply ../obelisk/patches/lkd-ram-budget.patch ../obelisk/patches/lkd-fs-cache.patch
cp ../obelisk/patches/lkd-window-budget-menu.c lkd/src/mm/window.c
git apply --directory=fexdarwin ../obelisk/patches/fexdarwin-ios.patch
git -C fex apply ../../obelisk/patches/fex-ios.patch
```

Then build FEX, fexdarwin and LKD for iOS arm64 (`LKD_MONO_PROCESS=ON`, compat headers in
`obelisk/ios/ObeliskHello/compat`), Neptune with `neptune-embedded.patch`, and configure
`integration/ObeliskCore` with the resulting directories.

## DXMTNative.framework

Zagrios/dxmt `a69fd3e089b53b664111543e73e9b3ad3d99c045` + `patches/dxmt-ios-native.patch`.

## obelisk-guestfiles

Used only by the diagnostics (`wine --version`, Notepad). Taken from the root of Zagrios's Voile
v26.3.0-24 Linux runtime: Wine 11.0 (Voile build) and Debian trixie packages dash 0.5.12-12,
coreutils 9.7-3, glibc 2.41-12+deb13u4, gcc-14 14.2.0-19 (libgcc_s), freetype 2.13.3+dfsg-1+deb13u1,
zlib 1:1.3.dfsg+really1.3.1-1, bzip2 1.0.8-6, libpng1.6 1.6.48-1+deb13u5, brotli 1.1.0-2. Sources:
https://snapshot.debian.org and https://github.com/Zagrios/Voile/releases/tag/v26.3.0-24.
Staged with `tools/obelisk/stage-guest.py`.

## Game runtime

Not redistributed. Madeira downloads `voile-v26.3.0-25.tar.xz` from
https://github.com/Zagrios/Voile/releases/tag/v26.3.0-25 and checks the SHA-256 in
`runtime/linux-runtime.json`.
