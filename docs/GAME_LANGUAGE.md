# Japanese and Chinese games

Wine takes its Windows language from the iPhone's or iPad's. A game made for
another language then runs with the wrong code page, and none of the fonts it
asks for exist:

- **Japanese** games, visual novels above all, keep their text in Shift-JIS
  (Windows code page 932) and draw it with MS Gothic, MS Mincho or MS UI Gothic;
- **Chinese** games keep theirs in GBK (936, simplified) or Big5 (950,
  traditional) and draw it with SimSun, Microsoft YaHei, PMingLiU and others.

What it looks like:

- text shows as gibberish (mojibake) or as empty squares, or does not show at all;
- text overlaps: each character is drawn half a character after the last one. The
  text itself is Unicode, but the game asks the code page how wide a character is,
  and a code page that lacks it says one byte, half width. Summer Pockets (Siglus
  engine, Chinese edition) did this on a device set to English;
- some games do not start at all, because a file name, a script or a resource
  name cannot be converted.

## Turning it on

**Game details › Compatibility › Windows language**, for each game that needs it:
日本語, 简体中文 or 繁體中文. Choose the language of the game's *text* (a Chinese
translation of a Japanese game needs Chinese). **Automatic** follows the device.
It applies the next time the game starts.

The same choice can be written by hand, for one game in **Game details › This
game's config** or for every game in `Documents/madeira.cfg`:

```text
env.MADEIRA_GAME_LOCALE = zh-CN
```

The values are `ja`, `zh-CN` and `zh-TW`. `env.MADEIRA_JAPANESE = 1`, from when
there was only a Japanese switch, still means `ja`.

## What it does

| Part | Effect |
|---|---|
| Locale | `LC_ALL` is `ja_JP.UTF-8`, `zh_CN.UTF-8` or `zh_TW.UTF-8`: Wine's system and user locale are that language, so the ANSI and OEM code pages are 932, 936 or 950. An `env.LC_ALL` of the same language already in the game's config is kept (for `zh-TW`, also Hong Kong's and Macau's). |
| Code page tables | `env.MADEIRA_NLS_EXTRA = 1`: Wine's `c_932.nls`, `c_936.nls` and `c_950.nls` (and the other tables, plus `c_10000.nls`, Mac Roman, which Wine's font code asks for when it reads font names) are loaded from the app's `nls/extra` folder. |
| Font | The bundled **Noto Sans JP** (Japanese) or **Noto Sans SC** (Chinese) is copied into the prefix's `C:\windows\Fonts`. Both are under the SIL Open Font License 1.1. One Chinese font serves both languages: Noto Sans SC has every Chinese character of GBK and of Big5. |
| Font names | `HKCU\Software\Wine\Fonts\Replacements` maps the language's Windows fonts onto it, by their English and their own names. Japanese: MS Gothic, MS PGothic, MS UI Gothic, MS Mincho, MS PMincho, Meiryo, Yu Gothic, Yu Mincho (ＭＳ ゴシック, ＭＳ 明朝 …). Chinese: SimSun, NSimSun, SimHei, Microsoft YaHei, DengXian, KaiTi, FangSong, MingLiU, PMingLiU, Microsoft JhengHei, DFKai-SB (宋体, 黑体, 微软雅黑, 新細明體, 標楷體 …). A replacement only applies while no real font of that name is installed, so a game that brings its own fonts keeps them. |

The font and the font names stay in the prefix once written. Other games only
see them when they ask for one of those names or draw text of that language. The
locale and code page are set only for the games that have a language chosen.

The log shows `[game-locale]` lines for each step.

## Known limits

- Serif names (Mincho, SimSun, MingLiU) and KaiTi are mapped to the same
  sans-serif font; the text is readable but does not look like them.
- MS Gothic, SimSun and MingLiU are fixed-pitch fonts and the Noto fonts are not.
  A game that lays out half-width Latin text in fixed columns can show it slightly
  misaligned. If a game needs the real metrics, installing a fixed-pitch font (for
  example IPAGothic) into `C:\windows\Fonts` takes precedence over the mapping.
- Traditional Chinese is drawn with the mainland forms of a few characters, since the
  font is the Simplified Chinese one.
- Text inside the game's own images is not affected.
