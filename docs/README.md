# Madeira documentation

Looking for how to do something in the app? Start with the **[guides](guides/README.md)**.

| Topic | Document |
|---|---|
| How Madeira works, and what is in each folder | [`HOW_IT_WORKS.md`](HOW_IT_WORKS.md) |
| Building from a clean checkout | [`BUILDING.md`](BUILDING.md) |
| StikDebug and built-in JIT setup | [`JIT.md`](JIT.md) |
| The game library | [`LIBRARY.md`](LIBRARY.md) |
| Steam sign-in, library and downloads | [`STEAM_SIGNIN.md`](STEAM_SIGNIN.md), [`STEAM_LIBRARY.md`](STEAM_LIBRARY.md) |
| Steam Cloud saves | [`STEAM_CLOUD.md`](STEAM_CLOUD.md) |
| Madeira Dock (the Steam client) | [`MADEIRA_DOCK.md`](MADEIRA_DOCK.md) |
| 32-bit games (WoW64) | [`WOW64.md`](WOW64.md) |
| Controllers and touch controls | [`CONTROLLERS.md`](CONTROLLERS.md) |
| Keyboard, mouse and trackpad | [`KEYBOARD_MOUSE.md`](KEYBOARD_MOUSE.md) |
| Audio and video | [`MEDIA.md`](MEDIA.md) |
| Stores: Epic, GOG, itch.io, EA app, Amazon Games, Game Jolt | [`EPIC.md`](EPIC.md), [`GOG.md`](GOG.md), [`ITCH.md`](ITCH.md), [`EA.md`](EA.md), [`AMAZON.md`](AMAZON.md), [`GAMEJOLT.md`](GAMEJOLT.md) |
| External drives | [`EXTERNAL_STORAGE.md`](EXTERNAL_STORAGE.md) |
| Windows language per game | [`GAME_LANGUAGE.md`](GAME_LANGUAGE.md) |
| Visual novels tested on an iPad | [`compatibility/visual-novels-ipad.md`](compatibility/visual-novels-ipad.md) |
| Licensing in detail | [`LICENSING.md`](LICENSING.md) |

## Licensing

Madeira is licensed under **GPL-3.0-or-later** ([`LICENSE`](../LICENSE)) with
the **Madeira Converter Exception** ([`LICENSE-EXCEPTION.md`](../LICENSE-EXCEPTION.md)),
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
[`THIRD-PARTY-NOTICES.md`](../THIRD-PARTY-NOTICES.md); the license texts are in
[`LICENSES/`](../LICENSES).

Microsoft's Visual C++ runtime DLLs are **not** distributed with Madeira. To
build with them, supply them yourself as described in
[`tools/fetch-vcruntime.md`](../tools/fetch-vcruntime.md).
