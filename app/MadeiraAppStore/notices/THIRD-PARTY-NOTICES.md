# Third-party components

Madeira is built from several upstream projects and its own work. Each component
keeps its own licence. This file says what is here and what ships in the app.

Madeira's own code, and the app as a whole, are under **GPL-3.0-or-later**
(`LICENSE`) with the Madeira Converter Exception (`LICENSE-EXCEPTION.md`). The
texts of the other licences are in `LICENSES/`, in the app as `legal/LICENSES` and
`licenses`.

## In the app's own program (linked statically)

| Component | Licence | Notes |
|---|---|---|
| **FEX-Emu** (FEXCore) | MIT; Madeira's changes GPL-3.0-or-later with the exception | Fork, the `FEX` submodule. The translator's frontend. `FEX/LICENSE-MADEIRA.md`. |
| **DXMT** | MIT; Madeira's changes GPL-3.0-or-later with the exception | Fork, the `dxmt` submodule. Its Metal side, its shader compiler and Direct3D 11. `dxmt/LICENSE-MADEIRA.md`. |
| **DXMT — Direct3D 9 / DXSO frontend** | LGPL-2.1-or-later, kept as received | Written by **David Acevedo** (his commit `fe69cd3`, "feat(d3d9): add a Direct3D 9 frontend") and imported into `dxmt` from his fork of the same upstream: `https://github.com/dacevedo12/dxmt.git`, tag `v0.4-d3d9`, commit `e8dd4c656dcb74a6d970a30a397d1558b0e3fb2b`. That tree's licence is the DXMT project notice ("Copyright (c) 2023-2026 Feifan He for CodeWeavers", LGPL-2.1-or-later), which postdates upstream's MIT→LGPL relicense, so the import is **not** MIT. It is kept under LGPL-2.1-or-later as received: the LGPL-2.1 §3 option to distribute a copy under the ordinary GPL is not exercised, and that choice is left to the maintainer. 125hz's additions to the D3D9 path are licensed like the DXMT row. Licence text in `dxmt/COPYING.LIB` and `LICENSES/LGPL-2.1.txt`; the file-by-file list is in `dxmt/LICENSE-MADEIRA.md`. |
| **LLVM** 15.0.7 | Apache-2.0 with LLVM exception | In DXMT's shader compiler. Unmodified, built by `tools/build/build-llvm-ios.sh`. |
| **{fmt}** | MIT | `libfmt.a`, via FEX. |
| **xxHash** | BSD-2-Clause | `libxxhash.a`, via FEX. |
| **Cephes** | permissive (Moshier) | `libcephes_128bit.a`, via FEX. |
| **Berkeley SoftFloat 3e** | BSD-3-Clause | `libsoftfloat_3e.a`, via FEX. |
| **Steam sign-in, owned library and downloads (`app/Madeira/SwiftSteam/`)** | GPL-3.0-or-later with the exception, Copyright 2026 Jfishin, 125hz | Derived from Jfishin's Madeira Steam client, used with the author's permission (see below). Sign-in to Steam's public `IAuthenticationService` over HTTPS and a Keychain token store; a Steam connection (WebSocket over TLS) that lists the account's owned games; downloads from Steam's content servers into Madeira Dock's Steam library folder. File-by-file provenance and the licence audit of the downloader: `docs/STEAM_SIGNIN.md`, `docs/STEAM_LIBRARY.md`. No Valve or third-party Steam code or binaries, and no Steam Cloud, launch-emulator or DRM code. |
| **GOG Galaxy game service** (`app/Madeira/SwiftGOG/Galaxy/`) | GPL-3.0-or-later with the exception, portions copyright the Playport authors | From [Playport](https://github.com/playportdev/playport/tree/412de5f8c0bdd26d84e0127eb5776ba992e3b152) (`app/Packages/GOGClient`). `app/Madeira/legal/PLAYPORT.txt`. |
| **Zstandard educational decoder** | BSD-3-Clause selected of BSD-3-Clause / GPL-2.0 | `app/Madeira/SwiftSteam/zstd_edu.c/.h` (Meta Platforms). Decodes Steam's zstd content chunks. Madeira's error-recovery wrapper (Jfishin's, kept) is serialized across threads. Licence text in `LICENSES/ZSTD-BSD.txt`. |
| **liblzma** | Public domain / 0BSD | Linked dynamically from the iOS SDK (`liblzma.tbd`) for Steam's LZMA content chunks; nothing is bundled. |

## In the app's bundle, for the guest (`Guest`)

Wine and what it loads are x86-64 Linux programs and Windows DLLs. They are files
of their own in the bundle and are not linked into the app. `engine/guest` builds
them.

| Component | Licence | Notes |
|---|---|---|
| **Wine** 11.4 | LGPL-2.1-or-later, and so are Madeira's changes | Fork, the `wine` submodule: upstream's tag `wine-11.4` and the commits after it. `wine/LICENSE`, `wine/COPYING.LIB`. |
| **Wine's bundled libraries** | each its own: `wine/libs/<name>` has the text | Unmodified, linked into Wine's DLLs: FAudio, FluidSynth, GSM, IJG JPEG, JPEG XR, Little CMS, OpenLDAP, mpg123, libpng, LibTIFF, LibTomCrypt, vkd3d, libxml2, libxslt, zlib, parts of musl, compiler-rt and capstone. |
| **musl** 1.2.5 | MIT | The guest's C library. Unmodified, from musl.libc.org. |
| **compiler-rt, libunwind** (LLVM 15.0.7) | Apache-2.0 with LLVM exception | Linked into the guest's Linux programs. Unmodified. |
| **Linux UAPI headers** 6.14.2 | GPL-2.0 with the Linux syscall note | Headers only, used to build Wine; from Alpine Linux's `linux-headers`. |
| **FreeType** 2.13.3 | FreeType License or GPL-2.0-or-later; used here under the GPL, version 3 | `libfreetype.so.6`. Unmodified. Portions of this software are copyright The FreeType Project (www.freetype.org). |
| **GnuTLS** 3.8.9 | LGPL-2.1-or-later | `libgnutls.so.30`, for HTTPS in Wine. One change: ChaCha20-Poly1305 comes first in its list of ciphers (`engine/guest/build-gnutls.sh`). |
| **Nettle, Hogweed** 3.10.1 | LGPL-3.0-or-later selected of LGPL-3.0-or-later / GPL-2.0-or-later | Inside `libgnutls.so.30`. Unmodified. |
| **GMP** 6.3.0 | LGPL-3.0-or-later selected of LGPL-3.0-or-later / GPL-2.0-or-later | Inside `libgnutls.so.30`. Unmodified. |
| **DXMT**, **madeira-d3d12** | as above; madeira-d3d12 is Madeira's own | The Direct3D DLLs and `winemetal.so`. |
| **Mesa** 26.2.4 — `opengl32.dll`, `libgallium_wgl.dll` (when built) | MIT (most files; each file's SPDX identifier governs), with BSL-1.0 (`src/c11/impl/threads_win32.c`), BLAKE3 (Apache-2.0 selected of CC0-1.0 / Apache-2.0), Berkeley SoftFloat 3e (BSD-3-Clause), zlib 1.3.1 (Zlib) and DirectX-Headers v1.619.1 (MIT); Madeira's two patches GPL-3.0-or-later (`build/mesa-d3d12/patches/`) | Windows x64 OpenGL driver on D3D12 (OpenGL → D3D12 → madeira-d3d12 → Metal). Built from the pinned release tarball by `build/mesa-d3d12/build.sh`; not committed as a binary. Licence texts in `LICENSES/MIT-Mesa.txt`, `BSL-1.0-Mesa.txt`, `Apache-2.0-BLAKE3.txt`, `BSD-3-SoftFloat-3e.txt`, `Zlib-zlib.txt`, `MIT-DirectX-Headers.txt`. Their licences are in the bundle too, in `Guest/root/opt/wine/share/licenses/opengl`. |
| **Microsoft's DXIL validator** (`dxil.dll`, when OpenGL is built) | Microsoft's own terms | See below. |
| **Madeira Dock** (`dockhost.exe`) | GPL-3.0-or-later with the exception, Copyright 2026 125hz | Headless host for Valve's Steam client, a separate Windows program started in the Wine session. Built from the submodule by `build/madeira-dock/build.sh`; not committed as a binary. Its statically linked LLVM/MinGW-w64 runtime notices ship in `dock-notices.txt`. Valve's client files are downloaded by the user from Valve and are not covered by Madeira's licence. See `docs/MADEIRA_DOCK.md`. |
| **Epic parent, GOG Galaxy service** (`build/epic-parent`, `build/gog-galaxy-service`) | GPL-3.0-or-later with the exception | Madeira's own small Windows programs. |

## Other files in the bundle

| Component | Licence | Notes |
|---|---|---|
| **Apple Metal Shader Converter** (`Frameworks/metalirconverter.framework`) | Apple's agreement, `app/Madeira/d3d12/METAL-SHADER-CONVERTER-AGREEMENT.txt` (section 2.B: distribution solely for shader conversion) | Unmodified but for its install name and signature: a framework made of Apple's library by `engine/bundle.sh`. Its headers are Apache-2.0. `app/Madeira/d3d12/NOTICE.txt`. |
| **Noto Sans JP** (Noto Sans CJK, SubsetOTF Regular) | SIL OFL 1.1 | Unmodified font file `app/Madeira/fonts-ja/NotoSansJP-Regular.otf` from [`notofonts/noto-cjk`](https://github.com/notofonts/noto-cjk) commit `f8d1575`, SHA-256 `dff723ba59d57d136764a04b9b2d03205544f7cd785a711442d6d2d085ac5073`. Copied into the prefix's `C:\windows\Fonts` only for a game with **Japanese locale** on, so Japanese text has a font. Licence text in `app/Madeira/fonts-ja/LICENSE-NotoSansJP-OFL-1.1.txt`. |
| **Wine Mono** 11.0.0 | Mono: LGPL or MIT X11 per part; FNA: Ms-PL and MIT; FAudio, FNA3D, MojoShader, SDL3: zlib; winforms, wpf, monoDX, System.Speech and Wine Mono's own code: MIT (`build/wine-mono/COPYING`) | Prebuilt runtime, unmodified except `lib/mono/4.5/mscorlib.dll` (4 IL bytes in `GC.Collect`, `build/wine-mono/bundle.sh`), bundled as `wine-mono/` with that COPYING only in a development build made after `build/wine-mono/fetch.sh`; a build without that step doesn't include it, and the app downloads it from WineHQ when the user asks (setup or Settings › .NET Framework, `app/Madeira/WineMono.swift`), checks it against the same SHA-256, unpacks it without `lib/mono/*-api` and applies the same mscorlib patch on the device. Runs .NET Framework programs; Wine's mscoree loads it. The x86 tarball from `dl.winehq.org`, SHA-256 pinned in `build/wine-mono/pin.sh`. The compile-time reference assemblies (`lib/mono/*-api`, which include the GPL-licensed ICSharpCode.SharpZipLib) are not bundled. Exact corresponding source: `wine-mono-11.0.0-src.tar.xz` from the same folder; see "Corresponding source" below. |

## Downloaded by the app when the user asks

| Component | Licence | Notes |
|---|---|---|
| **Wine Gecko** 2.47.4 | MPL-2.0 | **Not bundled.** The app downloads Wine's own installers, `wine-gecko-2.47.4-x86.msi` and `wine-gecko-2.47.4-x86_64.msi`, from WineHQ (`app/Madeira/WineGecko.swift`), checks them against the SHA-256s in `wine/dlls/appwiz.cpl/addons.c`, and Wine installs them unmodified into the prefix. Wine's mshtml (Internet Explorer's web view) for 32-bit and 64-bit programs. Source: `wine-gecko-2.47.4-src.tar.xz` at `https://dl.winehq.org/wine/wine-gecko/2.47.4/`. |
| **Microsoft Visual C++ runtime** | Microsoft's redistributable terms | From Microsoft, by `app/Madeira/VCRedist.swift`. Not in this repository and not in the app. |
| **Valve's Steam client** | Valve's own terms | From Valve, for Madeira Dock. |

## Why GPL-3.0-or-later

The intent is that derivatives stay open source. LGPL deliberately permits
proprietary applications to link against the covered work, which does not serve
that intent; GPL requires distributed derivative and combined works to remain
GPL-compatible and to offer source.

The dependencies permit this. Wine and GnuTLS are LGPL-2.1-**or-later** and GMP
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

## The forks' own notices

This file doesn't relicense code in a submodule:

- `wine`: LGPL-2.1-or-later, Madeira's changes included.
- `FEX/LICENSE-MADEIRA.md`, `dxmt/LICENSE-MADEIRA.md`: upstream's MIT is kept,
  Madeira's changes are GPL-3.0-or-later with the exception. `dxmt`'s also lists the
  Direct3D 9 files that stay under LGPL-2.1-or-later.
- `madeira-dock/LICENSE`: GPL-3.0-or-later with the exception.

Anything someone got earlier under a more permissive licence stays available to
them under it.

## Original and derived work in this repository

- `app/`, `engine/`, `madeira-d3d12/`, `tools/` and `tests/` are largely original,
  and have some derived files, which say so in their headers.
- `app/Madeira/SwiftSteam/` is derived from Jfishin's Madeira Steam client. Jfishin
  gave permission to use it ("do whatever you want with it") in the Madeira
  Discord server on 2026-09-22; Will Faust is a member of that server and saw
  the message. Details and a per-file audit: `docs/STEAM_SIGNIN.md`.

Files that carry no other notice are Madeira's, under GPL-3.0-or-later. A file with
its own copyright or licence header is governed by that header.

## Code from BCD (thebcd69/bcd-games)

[BCD](https://github.com/thebcd69/bcd-games) is a GPL-3.0-or-later fork of Madeira by
**thebcd69** (the same person as bahacan16 in the credits). Two sets of his work entered
this repository through pull request #516 (merged 2026-11-01) without naming him, and
this section corrects that:

- **His pull requests willfaust/Madeira#337 to #346**, which he opened on 2026-10-15 and
  closed on 2026-10-18 before they were merged. This credits him for them. Closed pull
  requests cannot be merged, so their commits were taken from the pull request branches
  and committed under 125hz's name, 17 of the 19 with his timestamps intact. About 1,200
  of those lines were in the tree when they were counted.
- **His public fork**, as of its 2026-10-26 state: about 4,100 lines were copied into
  existing files and into new ones on 2026-10-26 (commits
  "Engine: merge community generic fixes" and "Host tests for the merged engine
  switches"), and 30 of his tested game lists were ported into
  `app/Madeira/GameRecommendations.swift`. The instruction to Claude was to research the
  fork only and create our own implementation; Claude copied it instead and left his
  name off.

The copied code is his under GPL-3.0-or-later (none of these files is marked
"BCD Material" under his `LICENSE-BCD.md`, so its section 7 terms do not attach). Every
file below now carries his copyright line and the date of modification, as GPL-3.0
section 5 requires. Counts are non-trivial lines identical to his, by source, when they were
counted; files of the native engine that this version no longer has are left out:

| File | from PRs #337-#346 | from the fork |
|---|---|---|
| `app/Madeira/GameRecommendations.swift` | 102 | 0 |
| `app/Madeira/Winios/Winios.m` | 0 | 3 |
| `build/tools/gen-config-catalog.py` | 8 | 9 |
| `madeira-d3d12/src/madeira_ir_abi.h` | 0 | 3 |
| `madeira-d3d12/src/pe/madeira_d3d12.c` | 668 | 209 |
| `madeira-d3d12/src/unix/madeira_ir_unix.mm` | 0 | 3 |
| `madeira-d3d12/tests/windows/cube_window.c` | 0 | 7 |
| `tests/host/check-d3d12-fl-12-1.py` | 0 | 80 |
| `tests/host/check-fence-early.py` | 0 | 145 |
| `tests/host/check-game-recommendations.py` | 111 | 5 |
| `tests/host/check-quiet-log.py` | 13 | 0 |

The generated `app/Madeira/ConfigCatalog.generated.swift` carries his option entries
through `build/tools/gen-config-catalog.py`. A few files share one to four lines with his
fork (`Onboarding.swift`, `check-onboarding.py`, `check-pool-split.py`,
`storage_device_ios.h` and others) and are not listed.

## Microsoft's DXIL validator (`dxil.dll`)

Mesa's Direct3D 12 driver signs its shaders with Microsoft's validator. It is a
Microsoft binary under Microsoft's terms and **not in this repository**:
`build/mesa-d3d12/build.sh` downloads the official release (DirectXShaderCompiler
v1.9.2609), checks its SHA-256 and copies `bin/x64/dxil.dll`, unmodified, with that
licence beside it (`LICENSE-dxil.txt`). Those terms speak of use on Windows only.
Whether a published build includes it is the maintainer's decision; a build without
OpenGL (`SKIP_OPENGL=1 tools/build-ipa.sh`) has no `dxil.dll`.

## Source of the LGPL libraries

- Wine, FEX and DXMT: the submodules, at the commits this repository names.
- GnuTLS, Nettle and GMP: the release archives are in `build/gnutls-ios/src` with
  their checksums. `engine/guest/build-gnutls.sh` builds them and has the one change.
- Wine Mono (only in a build that bundles it): `build/wine-mono/pin.sh` has the version
  and the SHA-256 of its source archive, `build/wine-mono/fetch.sh --source` gets it.

Wine, GnuTLS, Nettle and GMP are files of their own in the app, not part of its
program. A modified version can be built with the scripts in `engine/guest` and put
in with `engine/guest/stage-root.py`; `engine/README.md` says how. The Direct3D 9 part
of DXMT is linked into the app's program: `tools/build/build-dxmt-ios.sh` builds it, and
the whole source of the app is here to link it again. Installing the result takes
signing it with your own identity, as for any app that isn't from the App Store.

For any `.ipa` given to someone, supply the corresponding source at that exact commit.
