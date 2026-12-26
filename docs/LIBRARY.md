# Library front end

Madeira starts in a game library. The original diagnostic screen (the
"developer interface") is still there: **Settings › Interface › Use developer
interface** switches to it, and its **Use New Interface** button switches back.
Either change applies at the next start (close Madeira in the app switcher and
open it again).

The code is `app/Madeira/Library.swift` and `app/Madeira/GuestDisplay.swift`
(the virtual monitor and its layout), plus the wiring in `ContentView.swift`
(`launchLibraryEntry`, `runWineFullSequence(profile:)`, `sessionBody`, the
library HUD inside `TouchControlsOverlay`, and `MetalBackedView`'s layout and
touch mapping).

## Adding games

Copy a game's whole folder into **Madeira › wine › drive_c** with the Files app,
tap **+** and choose its `.exe`, or a `.bat`/`.cmd` batch file (ml1163). Only x86
and x64 PE executables and batch files inside drive_c can be added; the library
stores the path relative to drive_c, so a changed app container path does not
break entries. Adding an entry installs nothing. A batch file gets a **Batch**
badge and, like every entry, starts directly by default (see **Launch** below).

The library reads the executable's PE imports (and those of the DLLs next to
it, plus bounded scans for dynamically loaded renderer DLL names) to show a
graphics-API badge, and measures the install folder's size. The badge names an
API only when exactly one is found: it describes what the files import, not
which renderer a game picks at run time.

Library data is written atomically to `Documents/madeira-library.json`
(version 1; the ml1163 fields `launchMode`, `workingDirectory` and
`startServices` are optional, so older files still load);
covers chosen from Files are stored as thumbnails in
`Documents/madeira-art/`. A library file that cannot be read, or that has a
newer version, is left untouched and cannot be overwritten from the UI.
Removing an entry never removes the game's files or saves.

## Library screen

- New look (the default; Settings › Appearance › **New look** off, or
  `env.MADEIRA_NEW_LOOK = 0`, brings back the page described below, with
  **New library grid** if that is on): the Madeira island behind every page and a
  tab bar with **Library**, **Stores**, **Downloads**, **Settings** and a separate
  **Search** button. On an iPhone held upright the bar floats at the bottom;
  sideways and on iPad it sits at the top. On iOS 26 the bar, Search, the game
  page's back button and the button hints are Apple's Liquid Glass and **Play** is
  Apple's prominent glass button (before iOS 26, and with Reduce Transparency, a
  blurred or solid capsule); cards and rows stay plain. **Library** lists every installed game
  of every store and the games you added, most recently played first, under a
  banner of the game played last (its wide art, **Play** and **Game page**; only
  under All), with a chip per store, and the JIT pill (**Ready** and the free space when JIT is on, **JIT
  is off** to enable it). Until Steam's install records are read the first time,
  an empty Library shows **Loading your games…**, not "Nothing installed yet".
  A pinch on the covers changes how big they are as the fingers move (a click as
  each column goes; lifting the fingers never opens a game), and Settings ›
  Appearance › **Cover size** picks Small, Medium or Large. A cover opens the game's page; there **Play** is the only
  filled button, the quick switches (FPS limit, performance overlay, touch
  controls) and each group of pages follow, each row with a line saying what it does, then **Get Help**, and **Uninstall**
  is last. Its pages slide in and out (with New look off they open at once). **Stores** lists every store with whether you are signed in and how
  many of its games are installed; a store's page is that store's own section
  below (sign-in, downloading and installed games, Not installed, and each game's
  download sheet), and the pencil on its icon changes the icon (**Choose from
  Photos**, **Choose from Files**: the middle square of the picture, kept in
  Documents/madeira-art/store-icon-<store>.png; **Reset icon** brings the letter
  back). **Other games** is the games you added and **Add a game file**.
  **Downloads** shows the running download big under **Now**, with its store's
  steps (Get ready, Check files, Download files, Finish installing; itch.io: Get
  ready, Download files, Unpack files) and "Step 2 of 4 · 1.2 GB of 13 GB · about 5
  min left"; failed ones are under **Needs attention** and waiting or paused ones
  under **Waiting**, each with **Pause**, **Resume** (**Try
  again** after a failure) and **Remove**, which asks first (a first install also
  loses the files downloaded so far; an update or a repair only stops). Each row
  shows how much is done, e.g. "1.2 GB of 13 GB · about 5 min left". The tab
  shows the overall % while one runs and **!** when one failed. **Settings** starts
  with four tiles (JIT, Memory+, Free space, Games ready), then the pages in short
  groups (Games, Storage, This device, Stores, Look, Help, About), each with its
  coloured icon, under the JIT pill; a page
  opens as before, with the island behind it. **Search** finds your installed games,
  the games in your stores that are not installed (opening that store's page and the
  game's own sheet), the stores, and the Settings pages; a tap outside the field or
  a drag puts the keyboard away. The starting screen shows the
  island, **Starting <game>** with the elapsed time, a tile per step (Get ready,
  First-time setup when the game has one-time installs, Start Steam and Open
  <game> for a Madeira Dock start) and **Stop**; a start that stopped says why with
  **Get Help** first. Wave 8's store sidebar is gone.
- A controller in the new look (`PadHighlight.swift`; player 1's pad through
  `LibraryController`, so only while no game runs, and on the starting screen):
  the first press shows one highlight where it was, and touching the screen hides
  it. The D-pad or left stick moves it to the nearest item that way (a held
  direction repeats), **A** presses it, **B** goes back, cancels or closes, **X**
  plays the highlighted game (or the page's game), **Y** opens Search, **LB**/**RB**
  pick the previous or next tab (B on Search goes back to the tab you came from),
  **LT**/**RT** move a page up or down and **Menu**
  opens a cover's options (Play, Game page, Cancel). A sheet keeps the highlight
  inside it and starts on its safe choice; closing it puts the highlight back.
  On the starting screen B moves the highlight to **Stop** and only A on Stop stops.
  The highlight reaches a store's page too (its game cards, sign-in card and Not
  installed); on a store game's sheet A is its Install, Resume, Pause or Open and B
  closes it. The Settings list and Search's results are highlight items, and B on a
  Settings page goes back (the switches inside a page are touch only). On a game's
  pages (Display, Controls, Launch, Compatibility, Library, Advanced) every row is a
  highlight item and the page scrolls with it: A flips a switch, steps a choice or a
  slider to its next value, or opens the row. **Ready** in the JIT pill is not an
  item (only **JIT is off** is). In the Library the page scrolls with the highlight
  down the covers. The highlight follows the shape it is on: around a button or
  cover at a 4 pt gap, on a tab's own capsule (so it stays inside the bar), and
  inside a row of a card, rounded to match the card. The button hints draw the
  controller's own symbols (a DualSense's cross, circle, square and triangle; an
  Xbox pad's letters).
  The log notes `[new-look] cover size <width> (<n> across)` after a pinch.
  `env.MADEIRA_NEW_LOOK_PAD = 0` turns the highlight off. The log notes
  `[pad-highlight] on` and `[pad-highlight] layer <name> opened`, and
  `[new-look] downloads: pause|resume|remove <store>:<id>` and
  `[new-look] store icon: <store> changed|reset`.
- With New look off, the store pages and Game details keep the blue controller ring
  (`MenuPad.swift`): the D-pad moves it, **A** opens, **B** goes back, on a store
  game's sheet A is its Install, Resume, Pause or Open and B closes it.
  `env.MADEIRA_MENU_CONTROLLER = 0` turns it off. The log notes
  `[menu-pad] connected <controller>` once per controller.
- Layouts: cards, compact cards, list and compact list (one short row per
  game). Sort by last played, name, date added or folder size. Search by title.
- Group by: **Platform** (the default) is the sections below. **Last played**
  (Today, Past 7 days, Past 30 days, Earlier, Never played), **Installed**
  (Installed, then Not installed) and **None** (one grid) list the games you
  added and Steam's games together, each group in the Sort by order. A Steam
  game counts as played when Madeira or Steam last started it, and as
  installed while it downloads. Not installed Steam games are listed only while
  signed in. Group titles collapse like the section titles, and each one's
  state is remembered.
- Sections, as in the fork's library: when Madeira Dock is available,
  **Steam** (the Steam games being downloaded and the games Steam has
  installed, with their count; a **Sign in to Steam** card when signed out),
  its **Not installed** group (the account's other games, with their count),
  then **Other games** (the games you added; **+** in the navigation bar adds one). Tapping
  **Steam** or **Other games** collapses it; **Not installed** folds on its
  own, open by default; each state is remembered. Search, the layout and, for
  installed games, Sort by apply to every section. Pull down to read the
  Steam install records and the account's library again. Without Madeira
  Dock the games you added are one grid.
- Store tabs: with Group by Platform and two or more sections, a segmented control at
  the top of the page shows **All** of them or one at a time (**Steam**, **Other** for the
  games you added, **GOG**, **itch.io**, **Epic**, **EA**). Only the sections the page shows
  get a tab; the choice is remembered, and a tab whose store is turned off shows All. When
  the segments do not fit across, they become capsules that scroll sideways.
- Grid cards: a game that is not installed shows its artwork darkened, with a
  download glyph on a soft circle of blur. Every grid card throws ambient
  light on the page around it, like an LED strip behind a TV: its artwork's own
  colours, with arcs of the ring brightening and falling into shadow and the
  colours travelling around it as if a film were playing (fainter and less vivid
  for a game that is not installed; held still with Reduce Motion). Pressing a
  card shrinks its artwork, and its light draws in with crisp rays and goes out
  behind it like a spotlight's aperture closing; on release the artwork springs
  back and the light opens again slowly. The width a row of cards leaves goes
  into the gaps between them, so each card's light keeps to its own space.
- **Desktop** opens the Wine desktop (explorer and services in a virtual
  desktop) with its own profile; its Resolution is the desktop's size.
- The build label (`MadeiraBuild` in Info.plist, else the bundle version) is
  shown in Settings (Ready to play) and in the developer interface's status row.
- **Settings**: JIT and memory status, Enable JIT, JIT method and setup
  (StikDebug or the built-in helper), extended logging, pointer
  mode (Absolute, Relative or Touch) and touch sensitivity, **Graphics** (see
  below), **Display** (hold
  the display at its maximum rate, off by default), **Memory & sync** (swap tier
  Off/1/2/4 GB, off by default; sync engine, Fastsync by default), the interface
  switch and **Credits** (the last section). Display applies from the next session or FPS limit change; Memory &
  sync after a restart. They write `env.MADEIRA_PROMOTE`, `swap-mb`,
  `env.MADEIRA_SWAP_COVERAGE`, `inproc-sync` and `env.MADEIRA_FASTSYNC` in
  `Documents/madeira.cfg`, keeping every other line. With neither sync key set
  the engine is fastsync (`madeira_cfg_sync_engine` in `build/madeira_cfg.h`);
  `inproc-sync = 1` selects madsync.
- **Swap coverage** (Memory & sync, `env.MADEIRA_SWAP_COVERAGE`) picks which
  allocations the swap tier backs: large ones only (8 MB+, classic, the
  default), all of 1 MB+ (`blocks`), those plus overflow (`wide`), or **Whole
  reservations 4 MB+** (`broad`, ml1257: every new reservation of at least
  `swap-min-mb`, 4 MB by default, below FEX's band is backed whole when it is
  made, decommits punch holes, and `swap-mb` caps the disk it uses: a soft
  cap, checked when a block is backed).
  Without the key, `swap-mode = 2` in madeira.cfg means broad and the picker
  shows it; choosing large allocations then writes `classic` explicitly.
- **Graphics** (below Pointer; `GraphicsSettings` in `Library.swift`) puts the
  graphics routes on the Settings page itself instead of All settings:
  **Direct3D 9** (DXMT, the default; DXMT's native frontend for 32-bit games,
  `d3d9 = native`; or Wine's wined3d on OpenGL, `d3d9 = wined3d`,
  experimental, needs the Zink backend), **Direct3D 12** (madeira-d3d12, the
  default; or vkd3d-proton on Vulkan, `d3d12 = vkd3d`, experimental, x64
  only), **Vulkan driver** (Automatic: off, MoltenVK when vkd3d-proton is
  chosen; `vulkan = moltenvk`; or `vulkan = kosmickrisp`, iOS 26 on an A14 or
  newer, offered only when the bundle has `gl/libvulkan_kosmickrisp.dylib`). Each control
  writes its key in `Documents/madeira.cfg` and the default removes it;
  **Reset to defaults** removes all four. They apply at the next session
  start. The rows show the global file; a game's **Advanced › This game's
  config** lines still win for that game. While the section is shown, All
  settings and the Settings search leave the four keys out;
  `env.MADEIRA_GRAPHICS_SETTINGS = 0` hides it and puts them back.

## Game details

Tapping a game opens its details page; it stays up until the session's
starting screen takes over (or an error is shown). The Desktop's page has every
setting below as well; it leaves out only what names or starts one program (title
and cover, Launch, launch arguments, the Home Screen link and the executable),
and check-frontend fails if a setting is hidden from it. A profile holds:

- title and cover image;
- **Resolution**: the size of the Windows screen (the virtual monitor) the game
  renders for, chosen from this device's list (ml1172, `ResolutionChoices` in
  `GuestDisplay.swift`; the developer interface's Resolution menu shows the
  same list):
  - **This screen's shape**, which fills the screen without bars: the screen's
    aspect ratio at 944×656's pixel count (light), at 1280×720's (≈720p, the
    **default**, so a 19.5:9 iPhone keeps the 1408×648 it always had and a
    game's mode list is unchanged) and at 1920×1080's (≈1080p), sides rounded
    to multiples of 8, then the screen's **native** pixels; a size past native
    is left out. On an 11-inch iPad (1180×820 points): 944×656, 1152×800,
    1728×1200, 2360×1640; on an iPhone 16 Pro Max: 1168×536, 1408×648,
    2120×976, 2868×1320;
  - **16:9 widescreen**: 960×540, 1280×720, 1600×900, 1920×1080, 2560×1440;
  - **4:3 classic**: 640×480, 800×600, 1024×768, 1280×960.

  Each PC group's title says whether it fills this screen or leaves bars
  above and below or at the sides (in Fit). A saved size the list lacks (chosen
  on another device) is shown as "saved". The choice is exported as the session
  default (`MADEIRA_SCREEN_W/H`, `MADEIRA_SCREEN_SRC=knob`), which win32u
  reports for the session. A program's own display-mode change
  (ChangeDisplaySettings to a size win32u lists) resizes that monitor for the
  rest of the session and the picture follows it;
  `env.MADEIRA_VIRTUAL_MODE_SET = 0` keeps the chosen size. New entries, and
  the Desktop entry, take the default. Upstream's fixed default, 1408×648, is
  a 19.5:9 phone's shape; on a screen of another shape, entries saved with it
  are reset once to the default (UserDefaults
  `madeira.ml1172.resolution-reset`);
- **Aspect & scaling**: how that screen is shown. **Fit** letterboxes it,
  **Fill** covers the screen and crops, **Stretch** fills it exactly, **Aspect**
  letterboxes the shape the game actually draws (its back buffer) and **Fill
  height** keeps that shape at full height. Touches are mapped through the same
  rectangle, so input lines up in every mode;
- **MetalFX upscaling** (Off, 1.5× or 2×): the picture is
  scaled up with MetalFX's spatial scaler before it reaches the screen, by the
  D3D12 runtime's swapchain or DXMT's MetalFX swapchain for D3D11. It becomes
  the game's `metalfx-upscale` line (see This game's config). With 1.5×,
  Resolution also offers the screen's shape at 480 lines, which 1.5× brings to
  720;
- FPS limit: 60, the display maximum or uncapped (the same presentation
  pacing modes as the FPS pill in the developer interface), and 30 when DXMT
  has its 30 FPS cap (willfaust/dxmt#1; DXMT without it would present mode 3
  uncapped, so the choice is hidden and a saved 30 runs as 60), and 40 (mode 4)
  when DXMT has its 40 FPS cap (`madeira_dxmt_has_40_cap`) and the panel reaches
  120 Hz, which is held while it runs (25 ms is three 120 Hz refreshes but
  rounds to 33 ms at 60 Hz); a saved 40 runs as 60 otherwise;
- x87 precision: Automatic by default, which exports nothing, so FEX's own
  default applies (reduced precision for 32-bit games, ml950, full for 64-bit
  ones) along with any madeira.cfg line; Reduced exports
  `FEX_X87REDUCEDPRECISION=1`, Full exports `0`. Full precision on a 32-bit
  game costs 20-50 % of its CPU (Fallout: New Vegas fell to about 15 FPS);
- **AVX and AVX2**: off by default, as in FEX's iOS build; only an explicit
  choice exports `MADEIRA_FEX_AVX=1`, which makes the ARM64EC FEX module report
  and emulate AVX/AVX2 for a game built for AVX processors (64-bit games; WOW64
  has no AVX);
- **Large memory reservations**: off by default; turned on, it adds
  `oversize-reserve = 1` to the game's config lines (see **This game's config**
  below), and ntdll serves a reservation of 64 GB or more that the app's
  address map cannot hold with a real part (`oversize-reserve-mb`, 16 GB) and
  reports the size that was asked for. It is for a game that quits at start
  because such a reservation fails (Final Fantasy Tactics - The Ivalice
  Chronicles reserves 256 GB); a program that falls back to a smaller
  reservation when a huge one fails is better off without it;
- **Pause threads fully** (Automatic, On or Off): `MADEIRA_REAL_SUSPEND` for
  the session (ml730: a Wine SuspendThread really stops the thread instead of
  only snapshotting it). Automatic follows madeira.cfg's `real-suspend` when
  set, otherwise turns it on when `GameAssembly.dll` is in the game's folder
  (Unity IL2CPP, whose garbage collector scans suspended threads' stacks:
  Megabonk crashed while loading without it). The launch unsets it when
  nothing chooses it, and wineserver reads it on every call;
- **CPU cores reported** (Automatic, 1, 2, 4 or 6) and **D3D9 anisotropic
  filtering** (Application default, up to 1×, 2×, 4× or 8×): only a choice
  other than the default exports `MADEIRA_CPU_COUNT` (wine) or
  `DXMT_D9_ANISO_LIMIT` (DXMT); the defaults export nothing. AVX above, frame
  generation below and the game's own config lines are the library's other
  engine switches. The anisotropic filtering picker shows only for a game that
  already has a limit, so it can be set back to Application default;
- **Frame generation (experimental)**, off by default: exports
  `MADEIRA_FRAMEGEN=1`, and DXMT's present path (D3D11 and D3D12 alike) shows a
  MetalFX-interpolated frame between every two game frames; FPS limits do not
  apply while it is on;
- **Screen effects** (`screenEffects`, off until picked): a look (Crisp, Vivid,
  Cinema, Old TV, Black and white), sliders and .cube color tables, handed on as
  the game's `screen-fx` line. One Metal pass (`ScreenEffectsEngine.m`) draws the
  finished picture again just before DXMT presents it, so it covers Direct3D 9 to
  12 but not OpenGL, Vulkan or vkd3d-proton. It holds one copy of the picture
  while an effect is on (4 to 15 MB) and nothing while none is. The Session
  menu's Display tab changes it live. Off switch: `env.MADEIRA_SCREEN_FX = 0`;
- **Smooth motion** (`videoFrames`, off until picked, iOS 26 devices only): iOS's
  own video frame interpolation (VideoToolbox) makes one or up to three pictures
  between two frames, handed on as the game's `video-frames` line. DXMT's
  `nextDrawable` hands out a stand-in picture and a worker (`VideoFrames.m`)
  presents, so the game never waits for the model. FPS limits hold the game's own
  frames and the panel runs at its maximum. Never together with frame generation.
  Pictures up to about 1280x720 (Apple's limit; the log says when iOS refuses a
  size). Off switch: `env.MADEIRA_VIDEO_FRAMES = 0`;
- launch arguments (double-quoted tokens, at most 64 and 4 KB in total, the
  whole command included; not for Steam games, which start with Steam's own
  launch option, through Madeira Dock or as **The game**), in their own section
  with chips for common flags (`-dx11`, `-dx12`, `-dx10`, `-dx9`, `-windowed`,
  `-fullscreen`, `-nosplash`; the renderer flags exclude each other, as do the
  window flags) and the command line the next start runs (with a **Launch**
  choice above, what starts the program: explorer.exe or cmd.exe with its
  whole command);
- performance overlay, live logs and touch controls for the session, with the
  controls' **opacity** and overall **size**. The touch layout itself is saved
  per game from the in-game editor;
- **Settings files** (games only; the Desktop has no folder of its own): the
  game's own .ini files, edited in the app instead of the Files app. **Add
  .ini file** lists the .ini files in the game's folder and in
  `Documents/My Games`; the editor shows each section's settings as switches,
  numbers and text, with an ⓘ that says what a setting does (a sentence for
  well-known Bethesda settings, otherwise what its name's type letter means).
  Saving rewrites only the changed values and keeps line endings, encoding,
  comments and order; a file the game rewrote since it was saved here is
  noted when it opens. Close the game before saving, or it may write over the
  change. `tests/host/check-ini-editor.py` covers the parser and the save.
- **Advanced › This game's config**: lines in madeira.cfg's syntax for this
  game only. Each launch writes them to `Application Support/madeira-game.cfg`
  and exports `MADEIRA_CFG_GAME` (unset when there are none): a key set there
  wins over madeira.cfg wherever the runtime reads it (`build/madeira_cfg.h`),
  `env.NAME` lines are exported after madeira.cfg's, and `dxmt` options are
  added to madeira.cfg's (all joined with `;`, as `DXMT_CONFIG` requires; DXMT
  reads at most 259 characters of it and nothing from a longer value, so the
  app logs an error past that, ml1255).
  Settings the app reads itself at launch (such as `pool`) stay global.

A switch the game's page exports for a launch (the x87, AVX, CPU core,
anisotropy and frame generation choices, the fastsync switches, the
DirectInput controller choice, and the launch's desktop mode) wins over the same
`env.` key in madeira.cfg:
that cfg line is skipped and logged as `[madeira-env] ml1184 KEY=... kept`.
These keys are unset when the session ends (ml1184). The game's own config
lines come after both and win.

**Launch** (ml1163), the section above **Launch arguments**. Shown for the
games you added and for a Steam game that starts as **The game**; not for the
Desktop entry, nor for a Steam game started through Madeira Dock, whose desktop
and command are Dock's:

- **Start** (`launchMode`): **Directly** (nil, the default) makes the program
  Wine's first process, with no desktop; DXMT draws straight to the screen, and
  of the windows drawn with GDI only the small ones (launchers, message boxes)
  are drawn over the game, not one that covers the guest desktop. **In the
  Wine desktop** (`"desktop"`) runs
  `explorer.exe /desktop=shell,<Resolution> "<exe>" <args>`, so every window
  shows. A `.bat`/`.cmd` runs as `cmd.exe /c "<file>"` directly, or
  `cmd /c "<file>"` inside the desktop. For **The game** the program is Steam's
  (or the one chosen under **Program**) with Steam's arguments.
  Directly exports `MADEIRA_DESKTOP=0`, and the Wine desktop exports `1`, so a
  global `env.MADEIRA_DESKTOP` cannot undo the choice. The game's own config
  still wins over both. Desktop mode shows GDI windows; Directly presents
  DirectX to the game display. A small window stays small inside the desktop:
  choose fullscreen or a higher resolution in the game itself to enlarge it.
  Enlarging the desktop alone does not increase the game's rendering resolution.
  For a direct-mode game which draws in monitor pixels but leaves its original
  small Windows client unchanged, its own config can set
  `env.MADEIRA_DIRECT_WINDOW_SIZE = 1`. After creating its Metal view, Madeira
  asks the window's owner thread to size its client to the selected resolution,
  preserving its border widths, and repeats this if the engine shrinks it
  again after startup. This is opt-in: ordinary windowed games keep
  their requested size and use client-coordinate input mapping.
- **Working folder** (`workingDirectory`): a `C:\` folder; empty means Steam's
  working folder for **The game**, else the program's own folder. It is
  exported as `MADEIRA_WORKDIR` (the bridge reads and clears it) whenever what
  starts lives elsewhere: a desktop game would otherwise inherit explorer's
  folder, and a batch file cmd.exe's. It must exist on drive C:.
- **Start Windows services first** (`startServices`): Play writes
  `C:\madeira-games\<entry id>.bat` (`start "" services.exe`, `cd /d` the
  working folder, then `start "" "<exe>" <args>` or `call "<file>" <args>`),
  and that batch is what starts, directly or in the desktop. It is for
  launchers that need the SCM and rpcss (Steam-style COM). A batch that cannot
  be written stops the launch with a message.
- **Risk:** Wine stops when its first process exits. Started directly, a batch
  file (or the services batch) that starts the game and exits closes the game
  too, as does a launcher exe that starts the real game and exits. The details
  page says so; start such programs in the Wine desktop, where explorer is the
  first process. `env.MADEIRA_WAIT_CHILDREN = 1` (opt-in, in madeira.cfg or the
  game's own config) keeps a direct session while a child started in the last
  minute before the first process exited still runs, but not usefully with
  **Start Windows services first**: services.exe never exits, so the session
  would outlast the game.

A Steam game's page (`docs/STEAM_LIBRARY.md`)
adds a **Steam** section under the library details: **Start with** Madeira
Dock (the default) or **The game** (its own program without Steam, from Steam's
launch configuration or chosen under **Program**), Dock's per-launch pool
choice, **One-time installs**, updates, **Repair
installed files**, App ID, free space and **Uninstall**; its **Executable**
section shows the install folder, and it has no **Remove from library** (the
entry goes with **Uninstall**).

## Sessions

Play applies the profile and runs the same `runWineFullSequence` as the
developer interface's buttons. The game is shown full screen in either
orientation. A starting screen with the game's cover stays until the first
frames arrive (Metal presents or a desktop surface); after 30 seconds it offers
**Show game view**. A Madeira Dock start keeps it, with the Dock's status,
until the game's own window is shown, and adds **Show desktop**
(`docs/MADEIRA_DOCK.md`, "Starting screen"). A row of round glyph-only buttons (their words are
VoiceOver labels) holds **Show live log**, which shows the most recent log lines.
Lines known to be harmless in a normal session (Wine's other display drivers,
Windows' sign-in packages, Steam's optional modules such as SDL3 and
steamservice, the WoW64 CPU fallback, FEX's code-buffer mprotect note) show in
grey as "harmless: …" instead of as errors; out of memory (c0000017) never does
(`tests/host/check-harmless-warnings.py`).

The small menu button (drag to move; it fades after three seconds) opens the
in-game menu:

1. touch controls on/off, their **Controller layout** (the built-in Xbox
   controller, the user's custom layouts, **Create new layout**; remembered per
   game), their **Opacity** and **Size**, their **Button style** (Glass, the
   system's Liquid Glass, or Solid, a plain opaque disc; remembered for every
   game, also in Settings › Appearance), **Edit controls**
   (the existing editor) and the **Keyboard** (its own key window, with an
   Esc/Ctrl/Shift/Alt/Tab/Enter/arrow row; modifiers latch);
2. the FPS limit, **Aspect & scaling**, **Eco mode** (the developer overlay's
   ECO pill: guest threads at a low priority while it is on), and the mouse and
   pointer settings;
3. the performance overlay and its fields (FPS, average frame time, CPU load
   with the busiest thread, GPU load with GPU time per frame, memory
   footprint, JIT memory (the JIT pool's use from its own log lines, such as
   "JIT 374/560 MB", "(small)" when iPadOS gave the pool less room at launch,
   "FULL" once a DLL did not fit; counted with Live logs off too), battery,
   and the thermal state: Cool, Warm, Hot or Critical; a
   change is logged as `[thermal]` while the overlay is shown), then
   **Diagnostics**: **Capture the next frame** and **GPU sync** F1/F6/F5/F0,
   the developer overlay's CAP and F pills, for Direct3D 12 games (shown only with
   `MADEIRA_SESSION_DIAGNOSTICS=1`);
4. **Quit game** in red. Quit asks the program to close with Alt+F4 through
   the normal input queue, so it can save; the session ends when it exits.

Changes made in the menu (FPS limit, Aspect & scaling, controls, overlay) are
saved to the game's profile.

**Pointer modes.** Absolute drags the pointer like a trackpad, Relative sends
finger movement as mouse movement (mouse-look), and **Touch** clicks where the
finger is: tap to click, hold or move to drag, a two- or three-finger tap for a
right or middle click, a two-finger drag to scroll. Touch works in direct and
desktop sessions.

When the session ends Madeira returns to the library, restores the touch layout
it had before, and hides the ended session's surfaces. If the session ended by
itself and the program Madeira launched exited with a Windows error status
(for example `0xC0000005`, memory access violation), a message says so. The
status comes from one weak hook in ntdll's common exit wrapper
(`wine_launched_process_did_exit` in `build/ntdll-unix/server_ios.c`), called
only for the session's initial process, the one the app handed to
`__wine_main`; helpers and processes the program starts are never reported.
The hook takes one integer, does not allocate and does not log; the app keeps
only the last error status. No program names are involved.

One Wine session runs per app run: a second one cannot start in the same
process (the wineserver's permanent objects from the first session remain and
the registry initialisation aborts). The library asks to restart Madeira
instead. The alert names the game whose Play it held: its Close Madeira keeps
that game (`NextLibraryGame`, `SavesAndShortcuts.swift`), and the next app run
starts it by itself through Play, once, if Madeira is opened again within 30
minutes and no Home Screen shortcut or `steam://run` request comes first.
Later forgets it. Log: `[session-once] the next app run starts the held game`,
then `[session-once] starting <title>, which Play asked for before the
restart`.

## First-run setup

The code is `app/Madeira/Onboarding.swift`. It uses `JITCoordinator` for the
JIT method and validated pairing-file import, `OnDevicePairing` for in-app
pairing (iOS 27, `docs/JIT.md`), Steam sign-in
(`docs/STEAM_SIGNIN.md`) through `SteamSignInModel`/`SteamSignInView` (the
token stays in sign-in's Keychain store), and Madeira Dock
(`docs/MADEIRA_DOCK.md`) through
`MadeiraDockModel.prepareClient()`/`MadeiraDockView`, and Wine Mono through
`WineMonoModel` (`app/Madeira/WineMono.swift`, below).

**First-run setup.** On a new install (and once after an update that raises
the setup revision, below) the library opens a full-screen setup: welcome, **Install LocalDevVPN** (only when it is missing: every JIT way
reaches the device through it; **Get LocalDevVPN** opens the App Store, and
Madeira checks again with `canOpenURL` whenever it comes back to the front.
With `MADEIRA_JIT_WIREGUARD` on, the default, the page sets up WireGuard
instead, see `docs/JIT.md`),
**Set up JIT**, **Sign in to Steam**, **Prepare Madeira Dock**
(Valve's client components, about 73 MB, only when Dock is available),
**Add .NET Framework support** (Wine Mono, only when the device has none),
**Install the Visual C++ runtime** (the DLLs out of Microsoft's installers, only
while the device lacks the pinned version), done.
The JIT page offers three ways in, **In-app** (iOS 27 and later),
**In-app with pairing file** and **StikDebug**, or **I'll do this later**.
Each way opens numbered steps that tick off as they are done, with **Back to
options**. A completed pairing or a valid pairing-file import selects Built-in
StikJIT; it does not enable JIT yet. Steam and Dock steps have **Set up later**, and the welcome
page has **Skip setup**. Finishing or skipping stores the setup revision
(`madeiraOnboardingRevision`) in the app's UserDefaults, which iOS removes with
the app. Setup opens on a new install, and once after an update whose
`OnboardingRules.revision` is higher than the stored one; raise it in a release
whose setup every existing install should see. Revision 2 (Install LocalDevVPN,
in-app pairing, the Madeira JIT shortcut) also reopens setup for installs
that finished it before revisions (`madeiraOnboardingDone`). After an update,
setup shows only the pages added since the revision the device last saw
(`Step.introduced`), under **New in Madeira**: revision 3 adds Wine Mono, so an
install that finished revision 2 sees just that page, and nothing at all when
it already has Wine Mono; revision 4 adds the Visual C++ runtime the same way.
A new install and **Run setup again** show every page.
The JIT page is always available; Steam pages follow their feature
switches. Setup never opens over a running session.

**Wine Mono** (`app/Madeira/WineMono.swift`). Games built on .NET Framework
start through Wine's mscoree, which needs Wine Mono at `C:\windows\mono\mono-2.0`.
Release builds do not carry it; setup's Wine Mono page and **Settings › .NET
Framework** download it from WineHQ (`wine-mono-<ver>-x86.tar.xz`, about 42 MB,
pinned by SHA-256 in `build/wine-mono/pin.sh`), unpack it on the device with
Apple's LZMA decoder and a small tar reader, without the compile-time
`lib/mono/*-api` assemblies (about 135 MB installed), apply bundle.sh's ml1281
mscorlib patch (both hashes checked), and install it in one rename to
`Library/Application Support/WineMono/wine-mono`, excluded from backups. Each
session links `C:\windows\mono\mono-2.0` to the bundled copy (a development
build made after `build/wine-mono/fetch.sh`) or, failing that, to the download.
Settings can remove it again. `tests/host/check-wine-mono.py` runs the installer
code on the real tarball. Log tag: `[wine-mono]`.

**Visual C++ runtime** (`app/Madeira/VCRedist.swift`, `CabinetReader.c`). Many
games need Microsoft's Visual C++ 2015-2022 runtime. Builds made with
`tools/fetch-vcruntime.sh` carry its x64 DLLs in the app bundle and link them
over Wine's builtins at every session (`WineProcessBridge.m`, 64-bit games only;
`Documents/vcruntime` is consulted first). Setup's **Install the Visual C++
runtime** page and **Settings › Visual C++ runtimes** get the runtime onto any
build, for 64-bit and 32-bit games, without a Windows session: the app downloads
Microsoft's two installers (`VC_redist.x64.exe` and `VC_redist.x86.exe`, version
14.44.35211.0, about 38 MB) from their versioned
`download.visualstudio.microsoft.com` URLs, pinned with their sizes and SHA-256
sums (`VCRedistPin`; a new runtime version is a new pin), and reads the DLLs out
of them on the device. Each installer is a WiX Burn bundle: its attached cabinet
holds the packages, and the packages' own cabinets hold the DLLs as
`<name>.dll_amd64` / `<name>.dll_x86` entries, all MSZIP, which
`CabinetReader.c` (a reader written from the Cabinet File Format specification,
on zlib) unpacks. The 14 names of the bundled set are taken (13 for x86:
Microsoft ships no 32-bit `vcruntime140_1.dll`); MFC's language DLLs and the
managed `mfcm140` are not. Every DLL is checked (PE machine, a signature
directory, the pinned version) and kept byte for byte as Microsoft shipped it,
under Microsoft's licence terms, in `Documents/vcruntime` (x64) and
`Documents/vcruntime32` (x86), written to a staging folder and swapped in at once,
excluded from backups. The bridge links the x64 folder as before, with the two
exemptions in force (`vcruntime140.dll` and `msvcp140.dll` stay Wine's ARM64EC
builtins for the SEH and C++ exception paths); `madeira_overlay_vcruntime32`
links the x86 folder over Wine's i386 builtins in `syswow64`, after the farm links,
so removing the folder brings the builtins back at the next session. Installed
means every expected DLL is present in a folder, one version, at least the pinned
one. Nothing restarts: the next game start uses the files. Install and remove are
refused while a session runs. `tests/host/check-vcredist.py` compiles the reader
and the pin, PE and install code, runs the extraction over the real installers
when they are cached or downloadable, and checks the wiring. Log tags:
`[vcredist]`, `[WineProc] Symlinked ... MS VC++ x86 runtime DLLs`.

Setup starts no Wine session and allocates no JIT pool. It stores the selected
JIT method and may store a validated pairing file (paired on the device or
imported) in the Keychain (docs/JIT.md). On iOS 27, a Connect automatically
page after the JIT guide offers the Madeira JIT shortcut and its switch; the
component download runs Dock's own
verified download without Wine. It changes no engine switch or launch
configuration.

**Settings › JIT** and **Settings › Steam** both show **Run setup again**.
**Settings › .NET Framework** shows Wine Mono's state, with **Download Wine
Mono** or **Remove Wine Mono** (hidden in a build that carries it).
**Settings › Web pages in programs** does the same for **Wine Gecko**
(`app/Madeira/WineGecko.swift`), the HTML engine Wine's mshtml (Internet
Explorer's web view) loads for installers and launchers that show web
pages. Wine's own "Wine Gecko Installer" window downloaded it
through Wine's networking and hung at 8%. Madeira instead fetches the same two
MSIs from WineHQ with iOS networking (x86 for 32-bit programs, x86_64 for 64-bit
ones: clang defines `__x86_64__` for ARM64EC, so Wine's 64-bit side asks for it), by itself on app start when on Wi-Fi (not on
cellular or in Low Data Mode; without Wi-Fi the next start tries again), checks
them against the SHA-256s in Wine's `appwiz.cpl`, and keeps them in Application
Support/WineGecko. Every session links them into the prefix's Wine download
cache (`$HOME/.cache/wine`, `[wine-gecko]` log lines), so Wine installs Gecko
from there the first time a program needs it, without the download window.
After **Remove Wine Gecko** they are not fetched again on its own.
Settings › Steam also shows the signed-in account with **Sign out of Steam**
(or **Sign in to Steam**), the **Steam Cloud saves** switch
(`docs/STEAM_CLOUD.md`), **Madeira Dock** (Dock's sheet, with the last Dock
result under it). A game started from the Dock sheet here runs as a library
session: full-screen view, starting screen, in-game menu, and the
one-session-per-run rule. That session is not added to the library.

**Steam games in the library** (`app/Madeira/SteamGames.swift`). When Madeira
Dock is available, the library shows a **Steam** section above **Other
games**, the games you added. It lists the games Steam has installed in the
prefix, exactly as Dock's own discovery finds them (`appmanifest_<appid>.acf`
in `C:\Program Files (x86)\Steam\steamapps` and the other C: libraries its
`libraryfolders.vdf` lists), and, once you are signed in, under **Not
installed**, the account's owned games that are not installed yet, which are
installed from their download sheet (`docs/STEAM_LIBRARY.md`); a game being
downloaded moves up to the installed games. The section follows the library's
search and layout and collapses like Other games. Artwork comes from Steam's
public store CDN.
An installed game opens its **Game details** page (above): the game is a
library entry with its own settings, listed only in the Steam section, and its
**Play** goes through Dock's launch path with the entry as its launch profile,
as a library session. When a download finishes, the sheet's button reads
**Open** and opens that page. Play starts only a game Steam marks fully
installed (and not being downloaded), with Valve's client components present
and a Steam sign-in. Reading install records never
writes Steam files; only the downloads and **Uninstall** of `docs/STEAM_LIBRARY.md`
do, and only in Madeira Dock's own library folder. Controller focus does not
reach the section yet.

Log tags: `[onboarding]` (`shown reason=… steps=…`, `step=…`, `done`,
`skipped`), `[steam-games]` (counts and App IDs), `[library-sections]`
(`native-steam=… sections=… collapse=…`, flags only) and the library and download
tags of `docs/STEAM_LIBRARY.md`. No account name, token or path is logged.

## Memory+ status

The **Memory+** badge in Settings reads the signed app's Increased Memory
Limit entitlement (`com.apple.developer.kernel.increased-memory-limit`).
It is separate from JIT and cannot be enabled by an in-app switch. When it is
unavailable, the status explains that the signing tool must grant this
capability to Madeira. Sign and install the updated copy over the existing
app; do not delete the app and its game data to change this status.

A green badge confirms the entitlement, not that every game will launch or
that a particular amount of memory is available. The signing-method-specific
reports in [issue #256](https://github.com/willfaust/Madeira/issues/256) are
individual results, not a universal workaround.

## Controllers

Player 1's controller navigates the library through `GamepadInput`: D-pad or
left stick moves the focus, A opens and plays, B goes back, Y adds a game and
the shoulder buttons switch between Library and Settings. In a session,
Back+Start opens the in-game menu and B closes it. While the library or its
menu owns input, the game sees a connected pad at rest.

## Switches

`env.NAME = 0` in `Documents/madeira.cfg` (or `NAME=0` in `madeira-env.txt`):

| Switch | Default | `0` means |
| --- | --- | --- |
| `MADEIRA_FRONTEND_DEFAULT_NEW` | on | the developer interface is the default |
| `MADEIRA_FRONTEND` | unset | `env.MADEIRA_FRONTEND = 0/1` picks the interface when nothing was chosen in the app |
| `MADEIRA_FRONTEND_CONTROLLER` | on | no controller navigation |
| `MADEIRA_ONE_SESSION_PER_RUN` | on | a second session is attempted anyway |
| `MADEIRA_VCREDIST` | on | setup and Settings do not offer Microsoft's Visual C++ runtime |
| `MADEIRA_VCREDIST_X86` | on | 32-bit programs keep Wine's own C++ runtime instead of the downloaded Microsoft x86 runtime |
| `MADEIRA_EXIT_REPORT` | on | no message when a session ends by itself |
| `MADEIRA_LIBRARY_HIDE_ENDED_DESKTOP` | on | the ended desktop's surface is left as it was |
| `MADEIRA_BUILD_LABEL` | on | no build label (the `[build]` log line stays) |
| `MADEIRA_UI_LOG_IDLE` | on | the log view keeps parsing while hidden |
| `MADEIRA_LOG_VIA_STDERR` | on | Swift log lines use their own file handle |
| `MADEIRA_RUNTIME_SETTINGS` | on | no Display and Memory & sync sections in Settings |
| `MADEIRA_GRAPHICS_SETTINGS` | on | no Graphics section in Settings; `d3d9`, `d3d12`, `vulkan` and `windowed` are back in All settings |
| `MADEIRA_SESSION_TOOLS` | on | no Aspect & scaling (a session does not save it) and no Diagnostics in the in-game menu |
| `MADEIRA_SESSION_TABS` | on | the in-game menu has Controls, Display and Power tabs with their settings in place; `0` brings back the one page with three sub-pages |
| `MADEIRA_SESSION_DIAGNOSTICS` | off | `1` shows the in-game menu's Diagnostics: frame capture (render-target pixels to `Documents/capture`) and GPU sync, for Direct3D 12 games |
| `MADEIRA_FRONTEND_KEYBOARD` | on | Keyboard opens the game view's own keyboard instead of the key window |
| `MADEIRA_ONBOARDING` | on | first-run setup never opens, and Settings › JIT/Steam have no **Run setup again** |
| `MADEIRA_LIBRARY_COLLAPSE` | on | the **Steam** and **Other games** titles do not collapse (**Not installed** still folds) |
| `MADEIRA_LIBRARY_TABS` | on | no store tabs: every section on one page |
| `MADEIRA_NEW_LOOK` | on | the library as before the new look (and no New look toggle in Appearance) |
| `MADEIRA_NEW_LOOK_PAD` | on | the new look works by touch only: no controller highlight |
| `MADEIRA_MENU_CONTROLLER` | on | with New look off: no controller ring on the store pages and Game details |
| `MADEIRA_LIBRARY_AMBIENT` | on | no ambient light around the library's grid cards |
| `MADEIRA_POWER_NOTICE` | on | no notice when Low Power Mode or Eco mode slows the game |

Opt-in (`env.NAME = 1`), off by default:

| Switch | `1` means |
| --- | --- |
| `MADEIRA_PROMOTE` | the display link also holds the panel at its maximum rate in the 60 FPS cap (Settings › Display and Graphics) |
| `MADEIRA_THERMAL_CAP` | (unset: automatic, `0`: off) the older rule: while iOS reports the device as serious or critical, a session at the 60 cap, MAX or RAW runs at the 40 cap (30 where 40 is not offered) and returns to its own mode at nominal. Automatic: only a game at the 60 cap that swings while hot is held, see `HeatHold` in FPSOverlay.swift. A cap chosen during the session is kept. Logs `[thermal-cap]` |
| `MADEIRA_DEVICE_STATS` | a `[device-load]` line (thermal state, low power, screen capture) every 10 s while Wine runs |

Log tags: `[frontend]`, `[library]` (ml1163: each game's start mode, batch, services and working folder), `[display]`, `[display-shape]`, `[frontend-pointer]`, `[launch-view]`, `[startup-log]`, `[exit-report]`,
`[session-once]`, `[library-surface]`, `[library-metadata]`, `[onboarding]`,
`[frontend-controller]`, `[frontend-keyboard]`, `[device-load]`, `[promote]`, `[thermal-cap]`.

**Session summary.** When a session returns to the library (or when Madeira
goes to the background), `LogSummary` reads the log once and writes
`Documents/madeira-summary.txt`: the program, the programs started and how
each ended (exit code, or the Windows error in plain words and where it
crashed), the JIT pool's size and use and whether it ran out, out-of-memory
and wrong-architecture DLLs, other missing DLLs minus a known-harmless list,
Quit game and force close, iPadOS refusing a second 32-bit program, and Madeira
Dock's result in words. A session that never got back is summarised at the
next launch from `madeira-log.prev.txt`. `tests/host/check-log-summary.py`
covers it on synthetic logs.

## Tests

`tests/host/check-frontend.py` (profiles incl. resolution and scaling,
the ml1163 launch options (desktop or direct, batch files, working folder, the
services batch, the command line shown),
the engine switches a profile exports, the 30 FPS fallback, the display layout
math, controller commands, the exit hook, and the presence of the details and
in-game menu options), `tests/host/check-runtime-settings.py`
(`MadeiraConfig.set` and the Settings defaults) and
`tests/host/check-library-api.py` (renderer detection and the badge).
`tests/host/check-jit-pool-meter.py` covers the JIT memory field's parsing
(split pools, the small-pool note) and that it counts with Live logs off.
`tests/host/check-onboarding.py` covers first-run setup: the JIT choices,
pairing import, pages with and without Dock, the done key, the
`MADEIRA_ONBOARDING` switch, and the wiring (no Wine session, no pool or
engine switch; JIT, sign-in and Dock through their public pieces).
`tests/host/check-vcredist.py` covers the Visual C++ runtime: the pins, the
cabinet reader over the real installers, the PE checks, the staged install and
the wiring.
`tests/host/check-steam-games.py` covers the library's Steam section: Dock's
discovery on a synthetic drive_c laid out as Steam writes it, the merge of
installed and owned games, the section, status, card pill, search, Play and
artwork rules, the program an installed game's pills describe, the groups of the
library's sections and their Sort by order, and that Play uses only Dock's launch
path. `tests/host/check-library-sections.py` covers the library page's
sections (order, texts, collapsing, search, layout, pull to refresh).
`tests/host/check-steam-library.py`
covers the owned library and downloads (`docs/STEAM_LIBRARY.md`).
