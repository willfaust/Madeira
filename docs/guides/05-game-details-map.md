# Game page: what is where

**Touch and hold** a cover and tap **Game Page**.

## The whole page

<img src="clips/g05-1.webp" width="300" alt="The whole page">

Everything here changes only this game.

<details>
<summary><b>Good to know</b></summary>

**Where did Launch and Compatibility go?**  
Compatibility is now called Fixes. Launch, Library details and Settings files moved into Advanced, at the top.

**How do the new fix switches work?**  
Turn one on, then press Play. It writes that fix’s lines into this game’s own config; turning it off takes them out again. Try one at a time. If it doesn’t help, tap Get Help after the next start.

**The page I want isn’t there**  
Pages depend on the game and its store. A non-Steam game has no Steam page; the Windows Desktop entry has no store pages and no Mods.

**I changed something and want it back**  
Fixes › Reset to Madeira’s setup, or Advanced › Reset to Recommended. Your own lines in that game’s config are replaced.

</details>

<details>
<summary><b>What each part does</b></summary>

Touch and hold a game’s cover in the Library and tap Game Page (a plain tap starts the game). The game at the top of the Library has its own Game Page button. Under Play is **Game settings**, then a short list of pages in three groups: Settings, the game’s store, and Game files. Store pages only appear for games from that store.

### Under Play

- **New fixes card**: Shows when this build has a fix written for this game that you haven’t looked at yet. See fixes opens the Fixes page.
- **Madeira fixed something**: Shows when Madeira changed this game’s settings by itself after the same failure. Undo or OK.
- **Set up by Madeira for this game**: This game has Madeira’s own tested setup.

### Game settings

- **FPS limit**: The most frames a second the game may draw.
- **Performance overlay**: Frame rate and memory over the game.
- **Touch controls**: Buttons on the screen while you play, with Touch layout and Manage layouts.
- **Fix this game**: Puts in the fix Madeira knows for this game’s last problem, when it has one.

### Settings

- **Display**: Resolution, Aspect & scaling, Landscape on start, Graphics, MetalFX upscaling, frame generation (experimental).
- **Controls**: Controller mode (Game’s own support, XInput and DirectInput, Keyboard and mouse), Gyro aim, turbo & macros, Mouse, control opacity and size. Buttons are edited from the in-game menu.
- **Fixes**: Was Compatibility. First **New fixes for this game**: one switch per new fix, named by the problem, with the build it came in and “Testing” until proven. Then Fix this game automatically, then switches named by the problem (Closes with error c000001d, Says there is no graphics card, Error about msvcp, Text shows as squares…), then Performance and hardware (x87 precision, CPU cores, graphics card the game sees), then Reset to Madeira’s setup.

### Store

- **Steam · Steam Cloud · Achievements · Steam Workshop**: Start with, Steam starts (Guide 3), Smaller JIT pool, One-time installs, updates, Repair installed files, language, DLC, Uninstall, Install Location.
- **Epic Games · GOG · itch.io · EA app · Amazon Games · Xbox**: That store’s options, updates and Uninstall.

### Game files

- **Mods**: Mod tools for this game.
- **Advanced**: First **How it starts and its files**: Launch (Directly or In the Wine desktop, Launch arguments), Library details (title, cover, Home Screen link, Install Location, Remove), Settings files (the game’s .ini and .cfg). Then Live logs, This game’s config, Crash debug, Undo Get Help, Copy Compat Report, Share Setup / Apply Shared Setup, Copy Settings, Share Logs, Reset to Recommended.

</details>

---
The clips are the real app (Madeira 0.3.13) on a simulated iPhone, with example games. [All guides](README.md) · [one-page picture](05-game-details-map.png)
