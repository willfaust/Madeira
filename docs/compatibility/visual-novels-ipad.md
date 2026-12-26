# Visual novels tested on an iPad

Played by a contributor (wenze-allen) on an iPad Air 11-inch (M3), iPadOS 27.2.1, with Madeira
0.3.13 on 2026-12-27. The iPad is set to English and the games to Simplified Chinese. "Works" means
that no problem was found in the time played. None of these is a full playthrough.

| Game | Engine | Result | What it needs |
|---|---|---|---|
| **Senren＊Banka** (千恋＊万花, 千戀＊萬花), Steam 1144400 | KiriKiri Z | Works | Madeira's recommended settings |
| **Aokana - Four Rhythms Across the Blue** (蒼の彼方のフォーリズム, 苍之彼方的四重奏, 蒼之彼方的四重奏), Steam 1044620 | Unity (Mono, 32-bit) | Works | **Pause threads fully** set to On. Without it the game closed about 3 seconds after the opening movie |
| **Summer Pockets** (サマーポケッツ, 夏日口袋), Steam 897220 | SiglusEngine | Works | **Windows language** set to 简体中文 for the Chinese text, or its characters are drawn on top of each other |

## Where the settings are

Open the game's page, then **Fixes › Turn on only if you see this**:

- **Pause threads fully** is the row "A Unity game crashes while loading".
- **Windows language** is the row "Text shows as squares or gibberish, or overlaps".
  [`GAME_LANGUAGE.md`](../GAME_LANGUAGE.md) explains it.

Both apply the next time the game starts.
