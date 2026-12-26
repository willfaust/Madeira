<p align="center">
  <img src="docs/assets/banner.png" alt="Madeira — Bringing PC gaming to your iPhone." width="100%">
</p>

<p align="center">
  <a href="https://discord.gg/4t5mNjwCn7"><img src="https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fdiscord.com%2Fapi%2Finvites%2F4t5mNjwCn7%3Fwith_counts%3Dtrue&query=%24.approximate_member_count&suffix=%20members&label=Discord&logo=discord&logoColor=white&color=5865F2&style=for-the-badge" alt="Join the Madeira Discord"></a>
  &nbsp;&nbsp;&nbsp;
  <a href="https://github.com/willfaust/Madeira/releases"><img src="https://img.shields.io/github/v/release/willfaust/Madeira?label=Release&style=for-the-badge&color=brightgreen" alt="Latest release"></a>
  &nbsp;&nbsp;&nbsp;
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0--or--later-yellow?style=for-the-badge" alt="License: GPL-3.0-or-later"></a>
</p>

Madeira runs Windows PC games on an iPhone, with no jailbreak. Games run as they
are, unmodified, inside a single iOS app.

> [!NOTE]
> Madeira is an active research project. Many games start and some play well,
> but performance and compatibility vary from game to game, and things change
> quickly. Expect rough edges.

<p align="center">
  <img src="docs/assets/screenshots/tour.webp" alt="Madeira in motion: the library, the stores, the settings, then twelve games being played and many more. Gameplay recorded by EmuByte, bouza, New_Latverian, Brian, Laio, Link, Uker and danielvolt." width="100%">
</p>

<p align="center">
  <img src="docs/assets/screenshots/library.png" alt="Library: your installed games" width="23%">
  <img src="docs/assets/screenshots/store.png" alt="Store: games you own, ready to install" width="23%">
  <img src="docs/assets/screenshots/settings.png" alt="Settings: JIT, memory and graphics" width="23%">
  <img src="docs/assets/screenshots/search.png" alt="Search: games, stores and settings" width="23%">
</p>

## How it works

| Layer | What it does |
|---|---|
| **[FEX-Emu](https://github.com/FEX-Emu/FEX)** | Translates the game's x86 and x86-64 code to ARM64 as it runs. |
| **[Wine](https://www.winehq.org/)** 11.22 | Provides Windows. It is built for ARM64EC, so Wine itself runs natively and only the game's own code is translated. 32-bit games run through WoW64. |
| **[DXMT](https://github.com/3Shain/DXMT)** | Draws Direct3D 9, 10 and 11 with Metal. |
| **[madeira-d3d12](madeira-d3d12)** | Madeira's own Direct3D 12 implementation on Metal, converting DXIL shaders at run time with Apple's Metal Shader Converter. |

iOS apps cannot start other programs, so everything runs in one process: even
Wine's server runs as a thread instead of a separate program.

## Features

- **Game library** with artwork, search and a Windows desktop session.
- **Steam**: sign in, browse the games you own, install and update them, and
  start them through Valve's own Windows Steam client (Madeira Dock).
- **Steam Cloud saves**: saves sync with Steam Cloud when Madeira starts and
  before a game starts, and **Upload saves and close Madeira** in the game
  menu sends them when you stop playing. Saves that
  changed on both sides are never overwritten without asking, and anything a
  sync replaces is backed up.
- **Controllers**: Bluetooth controllers through XInput, plus customisable
  on-screen touch controls.
- **Keyboard, mouse and trackpad** passed through to games as real input.
- **Video and audio** for cutscenes and music, through FFmpeg, VideoToolbox and AudioToolbox.
- **Windows language** per game, for Japanese and Chinese games and visual novels
  whose text shows as squares or gibberish or overlaps, or that do not start: the
  language's code page (Shift-JIS, GBK or Big5) and a bundled font
  ([details](docs/GAME_LANGUAGE.md)).

## Requirements

- An iPhone on **iOS 26 or later**, the only version Madeira currently runs
  on reliably. Development happens on recent Pro iPhones.
- **JIT**, which iOS only allows while a debugger is attached. Madeira can use
  [StikDebug](https://github.com/StikDebug/StikDebug) or its built-in StikJIT
  helper. On iOS 27 the built-in helper can pair the iPhone itself, without a
  computer.
- An **Apple ID** to sideload the app. A free account works; its signing
  expires after 7 days, so the app needs refreshing weekly with the installer
  that signed it. Madeira's own refresh is off by default
  ([details](docs/JIT.md#refreshing-the-signing)).
  Your games and saves are kept across reinstalls.

Because JIT needs a debugger, Madeira cannot be offered on the App Store.

## Installing

1. Download the IPA from the [latest release](https://github.com/willfaust/Madeira/releases).
2. Sideload it with your own Apple ID using SideStore, AltStore, Sideloadly,
   Plume or a similar tool.
3. Open Madeira and enable JIT. Automatic mode uses StikDebug when installed,
   otherwise it guides you through the built-in setup; see
   [JIT setup](docs/JIT.md).
4. In **Settings**, check that **JIT** and **Memory+** both show a green check:
   Madeira then says **Ready to play**.
5. Add a game. Steam games come from **Sign in to Steam** in the library. For
   a Windows game you already have, copy its whole folder into
   **Madeira › wine › drive_c** with the Files app, then tap **+** in the
   library and choose its `.exe`, `.bat` or `.cmd`; see
   [Adding games](docs/LIBRARY.md#adding-games).

Some 64-bit games need Microsoft's Visual C++ runtime, which is not included
(see [Licensing](#licensing)).

## Building from source

```sh
git clone --recurse-submodules https://github.com/willfaust/Madeira.git
```

`FEX`, `wine`, `dxmt` and `madeira-dock` are submodules that point at Madeira's
own forks; upstream checkouts will not build here. The build has several parts
(the Wine unix libraries, the ARM64EC Windows modules, FEX, DXMT and the app)
and some inputs that are not in the repository, such as the toolchains.
[`docs/BUILDING.md`](docs/BUILDING.md) walks through all of it.
git clone --recurse-submodules <this repo>
cd Madeira
./tools/build-ipa.sh   # produces dist/Madeira.ipa

See [`BUILDING.md`](BUILDING.md) for prerequisites, timing, and re-run notes.

Note that `FEX`, `wine` and `research/dxmt` are submodules pointing at forks
containing the iOS work; upstream clones will not build here.

### Repository layout

| Path | Contents |
|---|---|
| [`app/`](app) | The iOS app: SwiftUI front end, Wine bridge and bundled resources |
| [`wine/`](https://github.com/willfaust/wine), [`FEX/`](https://github.com/willfaust/FEX), [`dxmt/`](https://github.com/willfaust/dxmt), [`madeira-dock/`](https://github.com/willfaust/madeira-dock) | Madeira's forks and the Steam client launcher (submodules) |
| [`madeira-d3d12/`](madeira-d3d12) | The native Direct3D 12 runtime |
| [`build/`](build) | Build scripts and iOS-side sources, one folder per component |
| [`tests/`](tests) | Host checks and x86, x86-64 and DXMT test programs |
| [`tools/`](tools) | Helper scripts |
| [`docs/`](docs) | Documentation |
| [`research/`](research) | Experiments that are not part of the app |

## Documentation

| Topic | Document |
|---|---|
| Building from a clean checkout | [`docs/BUILDING.md`](docs/BUILDING.md) |
| StikDebug and built-in JIT setup | [`docs/JIT.md`](docs/JIT.md) |
| The game library | [`docs/LIBRARY.md`](docs/LIBRARY.md) |
| Steam sign-in, library and downloads | [`docs/STEAM_SIGNIN.md`](docs/STEAM_SIGNIN.md), [`docs/STEAM_LIBRARY.md`](docs/STEAM_LIBRARY.md) |
| Steam Cloud saves | [`docs/STEAM_CLOUD.md`](docs/STEAM_CLOUD.md) |
| Madeira Dock (the Steam client) | [`docs/MADEIRA_DOCK.md`](docs/MADEIRA_DOCK.md) |
| 32-bit games (WoW64) | [`docs/WOW64.md`](docs/WOW64.md) |
| Controllers and touch controls | [`docs/CONTROLLERS.md`](docs/CONTROLLERS.md) |
| Keyboard, mouse and trackpad | [`docs/KEYBOARD_MOUSE.md`](docs/KEYBOARD_MOUSE.md) |
| Audio and video | [`docs/MEDIA.md`](docs/MEDIA.md) |
| Licensing in detail | [`docs/LICENSING.md`](docs/LICENSING.md) |

## Licensing

Madeira is licensed under **GPL-3.0-or-later** ([`LICENSE`](LICENSE)) with
the **Madeira Converter Exception** ([`LICENSE-EXCEPTION.md`](LICENSE-EXCEPTION.md)),
an additional permission that allows it to work with Apple's Metal Shader
Converter.

The projects it builds on keep their own licenses upstream, but Madeira's forks
are not all licensed the same way as their upstreams:

| Component | License |
|---|---|
| [Wine fork](https://github.com/willfaust/wine) | LGPL-2.1-or-later, like upstream Wine |
| [FEX-Emu fork](https://github.com/willfaust/FEX), [DXMT fork](https://github.com/willfaust/dxmt) | Upstream code stays MIT; Madeira's changes are GPL-3.0-or-later with the exception |
| [rpmalloc fork](https://github.com/willfaust/rpmalloc) | Upstream code stays 0BSD; Madeira's changes are GPL-3.0-or-later with the exception |
| [Madeira Dock](https://github.com/willfaust/madeira-dock) | GPL-3.0-or-later with the exception |

Anything obtained earlier under a permissive license stays available under it.
Per-component details, including GnuTLS, Nettle, GMP, FFmpeg and LLVM, are in
[`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md); the license texts are in
[`LICENSES/`](LICENSES).

Microsoft's Visual C++ runtime DLLs are **not** distributed with Madeira. To
build with them, supply them yourself as described in
[`tools/fetch-vcruntime.md`](tools/fetch-vcruntime.md).

## Contributing

Contributions are welcome under GPL-3.0-or-later; see
[`CONTRIBUTING.md`](CONTRIBUTING.md).

Madeira's forks contain a lot of AI-assisted work. FEX-Emu does not accept
AI-generated code, so please **do not send changes from these forks upstream**
to FEX-Emu, and check each upstream project's contribution policy before
proposing anything to it.

## Credits

- **Will Faust** ([@willfaust](https://github.com/willfaust)): created Madeira
- **Nick** ([@125hz](https://github.com/125hz)): 32-bit game support, the game library and Madeira Dock
- **camhawk** ([@camhoc](https://github.com/camhoc)): leads Madeira's development: every release and nightly build, game fixes, testing, Get Help, the stores and mod support
- **BCD**: game fixes, engine work and per-game settings from the BCD project
- **BOR1NG** ([@aaf2tbz](https://github.com/aaf2tbz)): OpenGL, Vulkan and OpenCL on Metal, plus Wine and FEX fixes (experimental projects)
- **Jfishin** ([@Jfishin](https://github.com/Jfishin)): the original native Steam sign-in, library and downloads
- **Jesse** ([@JesseLovelace](https://github.com/JesseLovelace)): Steam Cloud saves, faster game launches, and fixes that let more games run
- **Dan Perks** ([@danperks](https://github.com/danperks)): in-app JIT without StikDebug, and pairing without a computer
- **bahacan16** ([@bahacan16](https://github.com/bahacan16)): Direct3D 12 and game fixes
- **spitefulowl** ([@spitefulowl](https://github.com/spitefulowl)): Wine and FEX runtime fixes, DXMT texture and memory fixes, audio, the swap tier, and library launch options
- **meshoklv** ([@meshoklv](https://github.com/meshoklv)): controller fixes for games that ship their own XInput or need focus, touch taps that stay off the mouse, and a crash-guard fix
- **TheHadesc** ([@TheHadesc](https://github.com/TheHadesc)): Madeira Dock starts for games whose Steam launch entries do not start at zero, and a touch gamepad that survives the in-game keyboard
- **MetalSharp, Avery Felts** ([metalsharp/MetalSharp-Wine](https://github.com/metalsharp/MetalSharp-Wine), AGPL-3.0; its FEX patches are MIT): the thread-context, stack-walk, network-cost and code-read fixes in Wine and FEX that Madeira ported (ec-ctx-keep-native, unwind-selfloop, net-connection-cost, fex-code-read-safe); each is off unless a game turns it on
- **Alloy by Flake** ([FlakeIdea/alloy](https://github.com/FlakeIdea/alloy), GPL-3.0): the DXMT 10-bit layer and maximum frame latency options
- **Work from pull requests**: [@achilsivex](https://github.com/achilsivex) (#580), [@domainus](https://github.com/domainus) (#596, #600), [@leewsimpson](https://github.com/leewsimpson) (#624), [@martingoonwood](https://github.com/martingoonwood) (#581), [@NevesHenry](https://github.com/NevesHenry) (#611, #620), [@RageMC](https://github.com/RageMC) (#651), [@SirDank](https://github.com/SirDank) (#594, #609, #610), [@TimmyTurner51](https://github.com/TimmyTurner51) (#638 to #643), [@Vuqar05](https://github.com/Vuqar05) (#622), [@wenze-allen](https://github.com/wenze-allen) (#631, #733, #734), [@yufeiran](https://github.com/yufeiran) (#588)

Madeira is built on [Wine](https://www.winehq.org/), [FEX-Emu](https://github.com/FEX-Emu/FEX),
[DXMT](https://github.com/3Shain/DXMT) by Feifan He (3Shain) with the Direct3D 9
frontend by David Acevedo (dacevedo12), [rpmalloc](https://github.com/mjansson/rpmalloc)
by Mattias Jansson, [StikDebug](https://github.com/StikDebug/StikDebug),
[StikJIT](https://github.com/StikDebug/StikJIT) and
[idevice](https://github.com/jkcoxson/idevice) for enabling JIT. Thank you to everyone who contributes to them.

<p align="center">
  <a href="https://discord.gg/4t5mNjwCn7"><b>Join the community on Discord</b></a>
</p>
