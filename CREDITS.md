# Credits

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
- **Porthole** ([tylerkaska112/Porthole](https://github.com/tylerkaska112/Porthole), GPL-3.0) and **lsfg-vk** ([PancakeTAS/lsfg-vk](https://github.com/PancakeTAS/lsfg-vk), MIT): Lossless Scaling frame generation
- **domainus** ([domainus/Madeira](https://github.com/domainus/Madeira)): less work in the Wine server, Direct3D 12, texture unpacking and store downloads
- **Recall** ([AsherJN/recall](https://github.com/AsherJN/recall), LGPL-2.1): Overwatch settings and faster reading of large shaders
- **DroidDeck-iOS** ([Droid-Deck/DroidDeck-iOS](https://github.com/Droid-Deck/DroidDeck-iOS), GPL-3.0): a Wine fix for programs that own the desktop window
- **Twenty** ([@User-8753102](https://github.com/User-8753102), [madeira-linux](https://github.com/User-8753102/madeira-linux), GPL-3.0-or-later): the Wine Linux engine
- **Zagrios** ([@Zagrios](https://github.com/Zagrios), GPL-3.0): [Obelisk](https://github.com/Zagrios/Obelisk), [voile-lkd](https://github.com/Zagrios/voile-lkd), [Neptune](https://github.com/Zagrios/neptune) and [Voile](https://github.com/Zagrios/Voile), which the Wine Linux engine is built on
- **noralstat** ([@noralstat](https://github.com/noralstat), GPL-3.0): Direct3D 12 indirect draws with several arguments per record

## Work from pull requests

- [@achilsivex](https://github.com/achilsivex) (#580): the Social Club renderer bridge for helper build 2.4.0.302
- [@domainus](https://github.com/domainus) (#596, #600): a separate JIT code buffer for Final Fantasy Resonance, and WinMM sound in child processes
- [@Dragooon](https://github.com/Dragooon) (#585, #586, #587, #632): the Direct3D 12 shader cache scan on its own thread, concurrent compute encoders, and section views that grow past the end of a file
- [@fJavierLasso](https://github.com/fJavierLasso) (#778): the gyro aim axis swap
- [@GDemay](https://github.com/GDemay) (#675): the desktop probe that is read once per process
- [@intraducine](https://github.com/intraducine) (#478, #479, #481, #482, #608, #613, #614, #616): game folder and ZIP imports, GOG installs and services, Vulkan patches, and Direct3D 12 cache and compute fixes
- [@JeanCaicedo](https://github.com/JeanCaicedo) (#758, #762): store buttons and badges in the player's language, and Spanish text fixes
- [@KennLDN](https://github.com/KennLDN) (#808): Overwatch fixes in the engine and its recommended settings
- [@kkarayannis](https://github.com/kkarayannis) (#761): the controller mode for Yakuza 5 Remastered
- [@leewsimpson](https://github.com/leewsimpson) (#624): screen shapes that follow an iPhone Duo's fold
- [@martingoonwood](https://github.com/martingoonwood) (#581): the Apple Pencil as a mouse
- [@mckenna654](https://github.com/mckenna654) (#379): shared executable sections for the Diablo II: Resurrected loader
- [@MrBouza](https://github.com/MrBouza) (#769): Steam Input events in Madeira's log
- [@mugnimaestra](https://github.com/mugnimaestra) (#679, #680, #681, #684, #717): Direct3D 11 query, texture and occlusion fixes, the early memory holdback, touch tap timing, and smoother library scrolling
- [@NevesHenry](https://github.com/NevesHenry) (#611, #620, #771): WoW64 start-up when memory is short, and Steam downloads that keep a content server after one error, and sizes that count only licensed files
- [@PGSCOM](https://github.com/PGSCOM) (#757, #781, #793): the window buffer and settings for LEGO City Undercover, the Apple Pencil options, and microphone support
- [@RageMC](https://github.com/RageMC) (#651): gdiplus and mlang in the Windows files
- [@ramarivera](https://github.com/ramarivera) (#779): JIT through an external reflector
- [@rbarton124](https://github.com/rbarton124) (#615): Ubisoft Connect, Far Cry 3 and Far Cry 4 through Madeira Dock
- [@samuaz](https://github.com/samuaz) (#664): typed buffer views that start at their first element
- [@sinesterrr](https://github.com/sinesterrr) (#753): controller rumble on the iPhone
- [@SirDank](https://github.com/SirDank) (#594, #609, #610): the wave 13 app, log and input work, reused child process slots, and the window dump that is off unless asked for
- [@sky9662](https://github.com/sky9662) (#763): selecting several touch controls in the editor
- [@spenstars1](https://github.com/spenstars1) (#629): settings files that are not UTF-8
- [@ssbert8](https://github.com/ssbert8) (#755, #773): sliding between touch buttons, and Rockstar Social Club helper 2.4.0.319
- [@TimmyTurner51](https://github.com/TimmyTurner51) (#636, #638 to #643, #655, #656, #658, #659): stall readouts, clearer engine and network logs, the audio clock guard, and Wine server and Direct3D 12 speed-ups
- [@Vuqar05](https://github.com/Vuqar05) (#572, #621, #622): Steam Friends in the in-game menu, and a fix for periodic stalls
- [@wadefengx](https://github.com/wadefengx) (#766, #786, #787, #790, #791): Direct3D 9 and 12 fixes and settings for DYNASTY WARRIORS: ORIGINS, DRAGON BALL: Sparking! ZERO and WARRIORS OROCHI 4 Ultimate
- [@wenze-allen](https://github.com/wenze-allen) (#631, #733, #734, #742, #743): Windows Media movies, the Windows language of a game, and settings for Aokana and Counter-Strike 2
- [@yufeiran](https://github.com/yufeiran) (#588): denormal and video compatibility settings
- [@zeolsas](https://github.com/zeolsas) (#677): Minecraft Dungeons start-up, sign-in and video

Madeira is built on [Wine](https://www.winehq.org/), [FEX-Emu](https://github.com/FEX-Emu/FEX),
[DXMT](https://github.com/3Shain/DXMT) by Feifan He (3Shain) with the Direct3D 9
frontend by David Acevedo (dacevedo12), [rpmalloc](https://github.com/mjansson/rpmalloc)
by Mattias Jansson, [StikDebug](https://github.com/StikDebug/StikDebug),
[StikJIT](https://github.com/StikDebug/StikJIT) and
[idevice](https://github.com/jkcoxson/idevice) for enabling JIT. Thank you to everyone who contributes to them.

The gameplay in the README's video was recorded by camhawk, EmuByte, Deadshot32, llama, idk, uhhnoobie, svenxx, ʙʟᴀᴄᴋ 衣, seinekyu, New_Latverian, bouza, MasterPDiddy and 爱情Fake. Some of the pictures at its end were recorded by Brian, Laio, Link and Uker.
