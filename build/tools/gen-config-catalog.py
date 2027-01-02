#!/usr/bin/env python3
# Portions copyright 2026 thebcd69 (BCD): code taken from pull requests willfaust/Madeira#337 to #346 (thebcd69, 2026-10-15) and https://github.com/thebcd69/bcd-games
# under GPL-3.0-or-later and modified for Madeira in October and November 2026. See THIRD-PARTY-NOTICES.md.
"""Generate app/Madeira/ConfigCatalog.generated.swift: every option Madeira reads.

Two kinds of option live in Documents/madeira.cfg:
  - plain keys ("vram-mb = 4352"), read through build/madeira_cfg.h
    (madeira_cfg_get/int/bool), the D3D12 runtime (mad_cfg_int_pe/str_pe) or
    the app (MadeiraConfig.get/bool/flag);
  - environment switches ("env.NAME = value"), which the app exports before
    Wine starts; any MADEIRA_*/DXMT_*/MYTHIC_* name the code reads with getenv,
    GetEnvironmentVariable, env::getEnvVar, madeiraSwitch, ios_srv_switch or a flag helper.

The scan covers the tracked sources of this repository and of the wine, DXMT
and FEX submodules. Each option gets its type and default from the reading
call, a subsystem from the file it is read in, and the comment next to the
first read. OVERLAY adds titles and fixed choices for the options that have a
dedicated place in Settings.

    build/tools/gen-config-catalog.py           rewrite the Swift catalog
    build/tools/gen-config-catalog.py --check   exit 1 if it is out of date
"""
import collections, json, os, re, subprocess, sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
OUT = os.path.join(ROOT, "app", "Madeira", "ConfigCatalog.generated.swift")
REPOS = {
    ".": ["build", "app", "madeira-d3d12/src", "madeira-dock/src"],
    "dxmt": ["src"],
    "wine": ["dlls", "server"],
    "FEX": ["Source", "FEXCore/Source"],
}
EXT = (".c", ".h", ".m", ".mm", ".cpp", ".hpp", ".cc", ".swift")
SKIP = ("/host-tests/", "/ffmpeg/", "ConfigCatalog.generated.swift")

CFG = re.compile(r'\b(madeira_cfg_(?:get|int|bool)|mad_cfg_(?:int|str)_pe|'
                 r'MadeiraConfig\.(?:get|bool|flag))\(\s*"([A-Za-z0-9._-]+)"\s*(?:,\s*([^,)]+))?')
ENV = re.compile(r'\b(getenv|GetEnvironmentVariable[AW]?|env::getEnvVar|madeiraSwitch|startSwitch|'
                 r'madeira_switch_for_caller|mad_env_is_zero|flag|envFlag|ios_srv_switch)\(\s*L?"((?:MADEIRA|DXMT|MYTHIC)_[A-Z0-9_]+)"'
                 r'\s*(?:,\s*(?:fallback:|default:)?\s*([^,)]+))?')
BOOL_READERS = {"madeira_cfg_bool", "MadeiraConfig.bool", "MadeiraConfig.flag", "flag", "envFlag",
                "madeiraSwitch", "madeira_switch_for_caller", "mad_env_is_zero"}
INT_READERS = {"madeira_cfg_int", "mad_cfg_int_pe"}

# Titles, kinds and fixed choices for options with a dedicated Settings row.
# "choices" are (value, label); the empty value means "remove the key".
# What the Apple Pencil's touch, long press and squeeze can do (PencilAction in app/Madeira/ContentView.swift).
PENCIL_ACTIONS = [("none", "Nothing"), ("mouse-left", "Left click"), ("mouse-right", "Right click"),
                  ("mouse-middle", "Middle click"), ("scroll-up", "Scroll up"), ("scroll-down", "Scroll down"),
                  ("radial", "Radial menu"), ("keyboard", "Show the keyboard"),
                  ("esc", "Esc"), ("tab", "Tab"), ("enter", "Enter"), ("space", "Space"), ("backspace", "Backspace"),
                  ("shift", "Shift"), ("ctrl", "Ctrl"), ("alt", "Alt"),
                  ("up", "Up arrow"), ("down", "Down arrow"), ("left", "Left arrow"), ("right", "Right arrow")]
PENCIL_ACTIONS += [(c.lower(), c) for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"]
PENCIL_ACTIONS += [(f"f{n}", f"F{n}") for n in range(1, 13)]

OVERLAY = {
    # library-home (Dec 25 2026)
    "env.MADEIRA_LIBRARY_HOME": {"category": 'App & front end', "title": 'New Library look', "kind": "bool", "default": '1',
        "note": 'On (default): rows of games with wide art. 0: the grid before it, and no New Library look setting. Read at app start.'},
    # firework-spinner (Dec 25 2026)
    "env.MADEIRA_FIREWORK_SPINNER": {"category": 'App & front end', "title": 'Firework loading spinner', "kind": "bool", "default": '1',
        "note": 'On (default): the app\'s spinners are small fireworks. 0: the normal spinner. Reduce Motion always keeps the normal one.'},
    # credits-hearts (Dec 26 2026)
    "env.MADEIRA_CREDITS_HEARTS": {"category": 'App & front end', "title": 'Hearts on the Credits page', "kind": "bool", "default": '1',
        "note": 'On (default): shaking the device on the Credits page lets hearts fall. 0: it does nothing.'},
    # compat-page (Dec 23 2026)
    "env.MADEIRA_COMPAT_PAGE": {"category": 'App & front end', "title": 'Game compatibility page', "kind": "bool", "default": '1',
        "note": 'On (default): Settings lists how games ran when they were tested. 0: no Game compatibility page.'},
    # build 212
    "env.MADEIRA_FEX_JIT_EXIT_STACK_RESET": {"category": 'FEX emulator', "title": 'Emulator: reset the stack on JIT exit', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_FEX_MMX_PUNPCKL_M32": {"category": 'FEX emulator', "title": 'Emulator: MMX unpack reads 32 bits', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_FEX_UNITY_PLAYER": {"category": 'FEX emulator', "title": 'Emulator: Unity ring buffer ordering', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_FEX_RPM_THREAD_LOCK": {"category": 'FEX emulator', "title": 'Emulator: thread lock fix', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_FEX_ZEN2_OPS": {"category": 'FEX emulator', "title": 'Emulator: AMD wait instructions', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_EC_STALE_NOEXEC": {"category": 'FEX emulator', "title": 'Emulator: retry a stale no-execute fault', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_FWTABLE_TOUCH": {"category": 'Wine core', "title": 'Check the firmware table buffer first', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_GAMEDIR_DLL_LOG": {"category": 'Wine core', "title": 'Log DLLs loaded from the game folder', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_MACHINE_QUERY_LOG": {"category": 'Wine core', "title": 'Log machine type questions', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_SECTION_DEFER_PROT": {"category": 'Wine core', "title": 'Delay section protection', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_RECORD_READBACK": {"category": 'Wine core', "title": 'Read Steam records back after writing', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    # wine12rc2-mf-winhttp (Dec 21 2026): 16 upstream Wine 12.0-rc2 commits (Media Foundation, winegstreamer, winhttp), picked by emrah1818.
    "env.MADEIRA_WINE12_FIXES": {"category": 'Wine core', "title": 'Wine 12.0-rc2 video and web fixes', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1. 1: Media Foundation draining and end-of-stream fixes (videos, cutscenes), winegstreamer IAMStreamSelect::Enable, winhttp infinite default receive timeout and Content-Length removal for compressed replies, as in Wine 12.0-rc2. Turned on in the lists of the games it was tested with.'},
    "env.MADEIRA_MCD_FIXES": {"category": 'Wine core', "title": 'Minecraft Dungeons guards', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_STEAM_UPDATE_HOLD": {"category": 'App & front end', "title": 'Hold Steam updates', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_KEY_BAR": {"category": 'App & front end', "title": 'Floating key bar', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_WILL_IT_RUN": {"category": 'App & front end', "title": 'Will it run card', "kind": "bool", "default": '0',
        "note": 'Off unless set to 1.'},
    "env.MADEIRA_CRED_REGISTRY": {"category": 'Wine core', "title": 'Keep saved Xbox sign-ins', "kind": "bool", "default": '1',
        "note": '0 turns it off: games that look for a saved Microsoft or Xbox sign-in then no longer find it.'},
    "env.MADEIRA_MCD_REGISTRY": {"category": 'Wine core', "title": 'Minecraft Dungeons: registry guard', "kind": "bool", "default": '1',
        "note": '0 turns env.MADEIRA_CRED_REGISTRY off too. It no longer needs env.MADEIRA_MCD_FIXES.'},
    "env.MADEIRA_MCD_TOKEN_GUARD": {"category": 'Wine core', "title": 'Minecraft Dungeons: token guard', "kind": "bool", "default": '1',
        "note": 'Does nothing unless env.MADEIRA_MCD_FIXES = 1; 0 turns this part off.'},
    "env.MADEIRA_MCD_PROTECT_GUARD": {"category": 'Wine core', "title": 'Minecraft Dungeons: protect guard', "kind": "bool", "default": '1',
        "note": 'Does nothing unless env.MADEIRA_MCD_FIXES = 1; 0 turns this part off.'},
    "env.MADEIRA_MCD_GUEST_RESULT": {"category": 'Wine core', "title": 'Minecraft Dungeons: guest result', "kind": "bool", "default": '1',
        "note": 'Does nothing unless env.MADEIRA_MCD_FIXES = 1; 0 turns this part off.'},
    "env.MADEIRA_MCD_DRAW_LOG": {"category": 'Wine core', "title": 'Minecraft Dungeons: draw log', "kind": "bool", "default": '1',
        "note": 'Does nothing unless env.MADEIRA_MCD_FIXES = 1; 0 turns this part off.'},
    # (wine-reloc-imagebase, 183) Read in PE ntdll with RtlQueryEnvironmentVariable_U (the name is in an
    # RtlInitUnicodeString), which the scan does not match.
    "env.MADEIRA_HIDE_WINE_EXPORTS": {"category": "Wine core (ntdll)", "title": "Test only: hide Wine version lookups on ntdll", "kind": "text", "default": "",
                                      "note": "[hide-wine] test only (Overwatch 2 diagnosis). 1: the game gets no wine_get_version / wine_get_build_id / wine_get_host_version from ntdll (FEX startup lookups are not hidden); 2: only log the lookups; unset or 0: off."},
    "env.MADEIRA_EXE_WINVER": {"category": "Wine core (ntdll)", "title": "Windows version for one program", "kind": "text", "default": "",
                "sources": ["wine/dlls/ntdll/version.c"],
                "note": "[exe-winver] Program=version, more than one with ; between: EpicWebHelper.exe=win8. Only that program of the game is told it runs on that Windows. Unset or 0: off."},
    "env.MADEIRA_RELOC_IMAGEBASE": {"category": "Wine core (ntdll)", "title": "", "kind": "bool", "default": "1",
                "sources": ["wine/dlls/ntdll/loader.c"],
                "note": "On by default. After the PE loader relocates an image, its OptionalHeader.ImageBase is set to the "
                        "base it was loaded at, as Windows does (Overwatch's protection walks Steam's tier0_s64.dll that "
                        "way). 0: ImageBase keeps the preferred base."},
    # (bo3-needle-scan, 183) getenv has no default in the scan; the code is on only for exactly "1".
    "env.MADEIRA_NEEDLE_SCAN": {"kind": "bool", "default": "0",
                "note": "Off by default; for Black Ops 3 checks only. 1: after the first big .exe read (16 MB or more), "
                        "Madeira reads that file again and logs whether the bytes the game got match the file "
                        "([needle-scan] lines). Log only; nothing is changed."},
    # Read through DockInstallers.separateSession (a key string, not flag("...")), so the scan does not find it.
    "env.MADEIRA_DOCK_INSTALL_SEPARATE": {"category": "Steam & Dock", "title": "", "kind": "bool", "default": "",
                "sources": ["app/Madeira/DockInstallers.swift"],
                "note": "unset: only a game whose own lines hold an address-space layout line (env.MADEIRA_RDR2_VA_HOLD, "
                        "env.MADEIRA_SC_PA_POOLS) runs its one-time installs in a session of their own and starts after a "
                        "restart; every other game starts right after them in the same session. 1: always a session of their "
                        "own; 0: never"},
    # (shared-configs) app/Madeira/SharedConfigs.swift.
    "env.MADEIRA_GAME_PAGE_FIX": {"category": "App & front end", "title": "Fix this game and Reset to Recommended on the game page", "kind": "bool", "default": "1",
                "note": "Default on. Two buttons under Play on a game's page. They do the same as the copies in Advanced, which stay. Hidden when auto-tune is off (env.MADEIRA_AUTO_TUNE = 0). 0: only Advanced has them."},
    "env.MADEIRA_STOPPED_FIX": {"category": "App & front end", "title": "Fix this game in the Stopped box", "kind": "bool", "default": "1",
                "note": "Default on. When a game stopped the same way twice and Madeira knows one fix, the Stopped box also offers Fix this game. 0: the box is as before."},
    # (game-page-a) app/Madeira/Library.swift.
    "env.MADEIRA_GAME_PAGE_A": {"category": "App & front end", "title": "Simpler game page (Fixes page)", "kind": "bool", "default": "1",
                "note": "Default on. The game page as the maintainer picked on Dec 11: Display, Controls, Fixes; Launch, Library details and Settings files under Advanced; a 'Madeira fixed something' card with Undo under Play. 0: the page as in build 201."},
    # (game-page-a) app/Madeira/AutoTune.swift, app/Madeira/GetHelpView.swift.
    "env.MADEIRA_END_BEFORE_STOP": {"category": "App & front end", "title": "A game that crashed before you tapped Stop counts as a crash", "kind": "bool", "default": "1",
                "note": "On by default. When the game had already ended with an error and the player then tapped Quit game or Stop, auto-fix and Get Help treat the run as a crash. 0: such a run counts as ended by the player, as before."},
    "env.MADEIRA_AUTO_FIX_SELF": {"category": "App & front end", "title": "Auto-fix applies its known fix by itself", "kind": "bool", "default": "1",
                "note": "On by default (the maintainer, Dec 23). 0 turns it off. After a game fails the same way twice, the fix auto-tune found is applied at once as a trial (judged by the next run, Undo on the game page; at most 3 tries per game, then Get Help opens). Each game can turn it off on its Fixes page. Off: only the Fix this game button applies it."},
    # (fix-toggles) app/Madeira/GameFixToggles.swift, app/Madeira/Library.swift.
    "env.MADEIRA_FIX_TOGGLES": {"category": "App & front end", "title": "New fixes as switches on the game page", "kind": "bool", "default": "1",
                "note": "On by default. 0 turns it off. The game page's Fixes list starts with 'New fixes for this game': one switch per fix written for that game that this build has, named by the problem. A switch writes the fix's lines into the game's own config; off takes them out. A card under Play and 'N new' on the Fixes row point to fixes the player hasn't opened yet. 0: none of this."},
    # (game-fixes-auto) app/Madeira/TestDefaults.swift, app/Madeira/GameFixToggles.swift.
    "env.MADEIRA_GAME_FIXES_AUTO": {"category": "App & front end", "title": "Turn on each game's own fixes by itself", "kind": "bool", "default": "1",
                "note": "On by default (the maintainer, Dec 20). 0 turns it off. At each launch, in every build, the fixes written for a game (its exe name or Steam id) are turned on for that game only: never traces, never for other games. A line in madeira.cfg or in the game's own config wins (env.NAME = 0 turns one fix off for that game), and the team's kill list wins. The game page does not show a switch for a fix this already turns on. Log: [game-fixes-auto]."},
    # (auto-fix-log-rules) app/Madeira/AutoTune.swift, app/Madeira/AutoTuneCore.swift.
    "env.MADEIRA_AUTO_FIX_LOG_RULES": {"category": "App & front end", "title": "Auto-fix also uses Get Help's log rules", "kind": "bool", "default": "1",
                "note": "Default on (the maintainer, Dec 18). Auto-fix also knows Get Help's log-line rules (fixbook/log-rules.json, copied into the build), with the same safety: the same line twice, a trial start, kept only if the game got further, else taken out. Only rules whose fix was device-tested may be applied by itself (and only with env.MADEIRA_AUTO_FIX_SELF on); the rest wait for the Fix this game tap. Rules for a later build or no build are left out. 0: only the built-in rules."},
    # (auto-fix-try) app/Madeira/AutoTune.swift, app/Madeira/AutoTuneCore.swift.
    "env.MADEIRA_AUTO_FIX_TRY": {"category": "App & front end", "title": "Auto-fix tries the likeliest fix first", "kind": "bool", "default": "1",
                "note": "On by default. After a game fails, auto-fix picks the fix that fits the log best, tries one at a time, keeps it when the game got further than before, and takes it out when it did not. The log says which fix and which line pointed to it ([auto-fix-try]). With env.MADEIRA_AUTO_FIX_SELF on it also tries fixes that were not tested on a device, except settings a player may have chosen (launch arguments, graphics engine, swap). 0: table order, kept only after a minute of play."},
    # (auto-fix-fast-scan) app/Madeira/AutoTuneCore.swift, app/Madeira/AutoTune.swift.
    "env.MADEIRA_AUTO_FIX_FAST_SCAN": {"category": "App & front end", "title": "Auto-fix reads a game's log faster", "kind": "bool", "default": "1",
                "note": "Default on. Auto-fix tries a rule's pattern only on log lines that hold a word the pattern can't match without, so a long log is read many times faster with the same result. 0: every pattern on every line, as before."},
    # (worked-settings) app/Madeira/AutoTune.swift, app/Madeira/AutoTuneCore.swift.
    "env.MADEIRA_WORKED_SETTINGS": {"category": "App & front end", "title": "Auto-fix uses settings that worked on the same game and kind of phone", "kind": "bool", "default": "1",
                "note": "Default on. When a game stopped and no known fix fits its log, Madeira looks for settings that got the same game running on a device with the same chip and memory. Settings that worked for two or more players are tried by themselves at the next start and taken out again if they don't help; settings from one player are only offered as Fix this game. A line you set yourself always wins. 0: none of this."},
    # (worked-settings) app/Madeira/RemoteRecs.swift.
    "env.MADEIRA_WORKED_ONLINE": {"category": "App & front end", "title": "Get the newest settings that worked from the Get Help server", "kind": "bool", "default": "1",
                "note": "Default on. The table auto-fix uses for settings that worked on the same game and kind of phone comes signed from the Get Help server, at most every 6 hours, and is used from the next start. Nothing about you or your games is sent. 0: only the table this Madeira was made with."},
    # (small-phone-memory) app/Madeira/AutoTune.swift, app/Madeira/AutoTuneCore.swift.
    "env.MADEIRA_AUTO_FIX_SMALL_PHONE": {"category": "App & front end", "title": "Auto-fix knows phones with 4 GB of memory", "kind": "bool", "default": "1",
                "note": "Default on, 4 GB devices only. After a game fails, auto-fix also uses the rules written for these phones: a better size for translated code, and compressed textures that stay small. 0: those rules are used only when the log itself shows the phone's memory."},
    # (page-fresh-entry) app/Madeira/Library.swift.
    "env.MADEIRA_PAGE_FRESH_ENTRY": {"category": "App & front end", "title": "Game page starts from the stored settings", "kind": "bool", "default": "1",
                "note": "Default on. A game page that SwiftUI builds a second time starts from the stored entry, so closing it cannot save an older copy over newer settings (Launch arguments lost on 0.2.201). 0: the list's copy first, as before."},
    # (unity-options-tidy) app/Madeira/UnityPlayerPrefs.swift.
    "env.MADEIRA_UNITY_OPTIONS_TIDY": {"category": "App & front end", "title": "Tidy Unity game options page", "kind": "bool", "default": "1",
                "note": "Default on. Unity game options: one row style (name left, value right), plain names, Unity's own bookkeeping values folded under Advanced, room above the tab bar. 0: the page as in build 201."},
    # (low-memory-pill, Boris / brogamery2-byte) app/Madeira/FPSOverlay.swift.
    "env.MADEIRA_LOW_MEM_PILL": {"category": "App & front end", "title": "In-game overlay: LOW MEM pill before iOS closes Madeira", "kind": "bool", "default": "1",
                "note": "Default on (idea and code: Boris, brogamery2-byte). The overlay shows an orange LOW MEM pill from 384 MB of headroom below the 4096 MB limit (red MEM! at 128 MB or less) and for 10 s after an iOS memory warning; the collapsed dot turns orange. 0: no pill."},
    # (ea-anticheat-warning, Boris / brogamery2-byte) app/Madeira/EAGames.swift.
    "env.MADEIRA_EA_ANTICHEAT_WARNING": {"category": "App & front end", "title": "EA games: warning sign on games with EA's anti-cheat", "kind": "bool", "default": "1",
                "note": "Default on (idea and code: Boris, brogamery2-byte). A yellow triangle by Battlefield 2042, Battlefield 6, EA SPORTS FC and skate. in the EA list, and a note in the game sheet (EAGamesRules.antiCheatTable). 0: no sign, no note."},
    # (wine-linux-ea, @twentyrru / Twenty, madeira-linux 0.2.181-eac) app/Madeira/SwiftEA, EALibrary.swift.
    "env.MADEIRA_EA_STEAM_LINKED": {"category": "Steam & Dock", "title": "EA library: also list games bought on Steam and linked to the EA account", "kind": "bool", "default": "1",
                "note": "Default on. The EA library also asks EA for games bought on Steam and linked to the EA account (storefront STEAM, not verified against EA's schema: a refused query falls back to the EA store only). 0: the EA store only, as before."},
    "env.MADEIRA_EA_VERIFY_EXISTING": {"category": "Steam & Dock", "title": "EA install: keep matching files already in the folder", "kind": "bool", "default": "1",
                "note": "Default on. A first EA install also checks files already in the folder (for example a copy brought by cable) and keeps the ones whose CRC matches. 0: every file is downloaded, as before."},
    "env.MADEIRA_EA_STEAM_SOURCE": {"category": "Steam & Dock", "title": "EA launch: name Steam as the entitlement source for Steam-linked games", "kind": "bool", "default": "0",
                "note": "Default off (tried on NFS Heat, 29 Nov: no change). 1: a game bought on Steam is launched with EAEntitlementSource and EAExternalSource set to STEAM instead of EA."},
    # (eac-linux-toggle) app/Madeira/Library.swift.
    "env.MADEIRA_EAC_LINUX_SUGGEST": {"category": "App & front end", "title": "Wine Linux: offer the Engine choice only for games with Easy Anti-Cheat files", "kind": "bool", "default": "1",
                "note": "Default on, only in a build that bundles Wine Linux. Read only with env.MADEIRA_ENGINE_CHOICE = 0. The Engine picker (Wine iOS / Wine Linux, off = Wine iOS) appears on a game's page only when its folder holds Easy Anti-Cheat files (EasyAntiCheat folder, EasyAntiCheat_x64.dll and the like), or the game is already set to Wine Linux, or is Rocket League. 0: the picker is offered for every Epic, EA and hand-added game."},
    # (engine-choice) app/Madeira/ObeliskLinux.swift, Library.swift.
    "env.MADEIRA_ENGINE_CHOICE": {"category": "App & front end", "title": "Engine choice on every game: Automatic, Wine iOS or Wine Linux", "kind": "bool", "default": "1",
                "note": "Default on, only in a build that bundles Wine Linux. Every game's page (Advanced, Launch, Engine) offers Automatic, Wine iOS and Wine Linux, or says why Wine Linux can't start that game. 0: no Automatic, and the picker only for Epic, EA and hand-added games with Easy Anti-Cheat files, as before."},
    # (engine-switch) app/Madeira/GameEngines.swift.
    "env.MADEIRA_ENGINE_SWITCH": {"category": "App & front end", "title": "Engines beside the Wine ones (a jitless engine) can start games", "kind": "bool", "default": "1",
                "note": "Default on, and it does nothing in a build with no such engine. In a build that has one, the game page's Engine choice lists it, and a game set to it starts there without asking for JIT. 0: only Wine iOS and Wine Linux, as before; a game set to another engine starts on Automatic's."},
    # (linux-engine-183) app/Madeira/ObeliskLinux.swift.
    "env.MADEIRA_LINUX_RUNTIME_WINE": {"category": "App & front end", "title": "Wine Linux: use the Linux Wine of the downloaded runtime", "kind": "bool", "default": "1",
                "note": "Default on. Wine Linux games run on the Wine that comes with the downloaded Linux runtime. 0: the Wine bundled in the app, as before."},
    # (linux-steam-start) app/Madeira/ObeliskLinux.swift, ContentView.swift.
    "env.MADEIRA_LINUX_STEAM": {"category": "App & front end", "title": "Wine Linux: start Helldivers 2 and Back 4 Blood from Steam", "kind": "bool", "default": "1",
                "note": "Default on, only for these two Steam games and only in a build that bundles Wine Linux. Valve's own Linux client signs in with your Steam sign-in and must confirm you own the game, then the game starts with its own Easy Anti-Cheat. 0: both games run on Wine iOS only, as before."},
    # (rocket-league-recommended) app/Madeira/GameRecommendations.swift.
    "env.MADEIRA_REC_ROCKET_LEAGUE": {"category": "App & front end", "title": "Rocket League: the players' recommended list (Wine desktop + Windows services first)", "kind": "bool", "default": "1",
                "note": "Default on. Rocket League (rocketleague.exe / rocketleague_eac.exe) gets the list players reported working (sen, MrBouza, Discord, Dec 2-4): start in the Wine desktop with Windows services first. Player-reported, unproven by Madeira. 0: no recommended list for Rocket League."},
    # (pad-macros) app/Madeira/PadMacros.swift.
    "env.MADEIRA_PAD_MACROS": {"category": "App & front end", "title": "Controller macros", "kind": "bool", "default": "1",
                "note": "Default on: a game's Gyro aim, turbo & macros page can make a controller button play a chain of presses. Nothing changes for a game until you set a macro. 0: the rows are hidden and saved macros do nothing."},
    # (game-screenshot) app/Madeira/GameScreenshot.swift.
    "env.MADEIRA_SCREENSHOT": {"category": "App & front end", "title": "Screenshot button", "kind": "bool", "default": "1",
                "note": "Default on: the session menu has a Screenshot button that saves the game's picture, without the menu or the touch controls. 0 hides it."},
    "env.MADEIRA_SCREENSHOT_PHOTOS": {"category": "App & front end", "title": "Screenshots go to Photos too", "kind": "bool", "default": "1",
                "note": "Default on: iOS asks the first time. 0: screenshots are kept in Files, in Madeira's Screenshots folder, only."},
    # (gog-cloud-saves) app/Madeira/GOGCloud.swift.
    "env.MADEIRA_GOG_CLOUD": {"category": "App & front end", "title": "GOG cloud saves", "kind": "bool", "default": "1",
                "note": "Default on: a signed-in GOG game's saves are compared with GOG's cloud when Madeira starts and when the game's page opens; newer cloud saves are downloaded and what they replace is backed up. 0: off."},
    "env.MADEIRA_GOG_CLOUD_AUTO_UPLOAD": {"category": "App & front end", "title": "GOG cloud saves: upload without asking", "kind": "bool", "default": "0",
                "note": "Default off: newer saves on this device go to GOG only with Sync now. 1: they are uploaded at the next check."},
    # (gog-cloud-spelling) app/Madeira/SwiftGOG/GOGCloudSaves.swift, look.
    "env.MADEIRA_GOG_CLOUD_SPELLING": {"category": "App & front end", "title": "GOG cloud saves: names match without case", "kind": "bool", "default": "1",
                "note": "Default on: a save spelled with other capitals here than in GOG's cloud is the same save, as on Windows, so an old copy never comes back over a newer one. 0: names must match letter for letter, as before."},
    # (radial-menu) app/Madeira/TouchRing.swift.
    "env.MADEIRA_RADIAL_MENU": {"category": "App & front end", "title": "Radial menu for touch layouts", "kind": "bool", "default": "1",
                "note": "Default on: a gesture zone in the layout editor can be a radial menu, one button that opens a ring of up to eight keys, clicks or controller buttons. No layout has one until you add it. 0: not offered, and saved ones do nothing."},
    # (magnifier) app/Madeira/Magnifier.swift.
    "env.MADEIRA_MAGNIFIER": {"category": "App & front end", "title": "Magnifier", "kind": "bool", "default": "1",
                "note": "Default on: the session menu can enlarge the running game's picture 1.5, 2 or 3 times to read small text, with a bar that moves the view. Every game starts at normal size. 0 hides it."},
    # (livecontainer-jit) app/Madeira/JITBuiltInHost.swift, StikJITHelper.swift, build/ntdll-unix/signal_arm64_ios.c.
    # From domainus's Madeira fork.
    "env.MADEIRA_STEAM_ZSTD_LIB": {"category": "Steam & Dock", "title": "Fast decoder for Steam downloads",
                "kind": "bool", "default": "1", "sources": ["app/Madeira/SwiftSteam/Content/ContentDecryptor.swift"],
                "note": "On (default): zstd chunks of a Steam download are unpacked by zstd's own decoder. 0: by the "
                        "slower educational one, as before."},
    "env.MADEIRA_LC_JIT": {"category": "App & front end", "title": "JIT inside LiveContainer", "kind": "bool", "default": "1",
                "note": "Default on. Acts only when Madeira runs inside LiveContainer: Built-in StikJIT works there when LiveContainer 3.8.13 or newer has Helper Process Support on for Madeira, and StikDebug can be chosen. A normal installation is not affected. 0: both are refused there, as before."},
    # (jit-help) app/Madeira/JITSetup.swift.
    "env.MADEIRA_JIT_HELP": {"category": "App & front end", "title": "Settings > JIT: Help with JIT", "kind": "bool", "default": "1",
                "note": "Default on. A Help with JIT row under Settings > JIT opens an offline sheet with the plain setup and troubleshooting steps (guides/16-setup-and-jit-troubleshooting.md). 0: no row."},
    # (gamejolt-library) app/Madeira/GameJoltLibrary.swift.
    "env.MADEIRA_GAMEJOLT": {"category": "App & front end", "title": "Game Jolt: add a game by its link", "kind": "bool", "default": "1",
                "note": "Default on. Settings > Game Jolt > Add a game: paste a Game Jolt link, Madeira downloads the game's Windows build and adds it under Other games (no sign-in, no credentials). 0: no Game Jolt page."},
    # (graphics-presets) app/Madeira/GraphicsPresets.swift.
    "env.MADEIRA_GRAPHICS_PRESETS": {"category": "App & front end", "title": "Game details > Display > Graphics: Game's own / Recommended / Faster", "kind": "bool", "default": "1",
                "note": "[preset] / [preset-dump] Default on, only for games with a preset (Elden Ring first). The picker starts at Game's own, which changes nothing. A tier sets MetalFX and frame generation and only the listed keys in the game's own settings file (one .madeira-orig backup; Game's own puts it back). At launch the game's settings files are listed in the log. 0: no picker, no file writes, no dump."},
    "env.MADEIRA_GAME_ONLY_PROBES": {"category": "Debugging / logs", "title": "Game-only log probes: other games get them off", "kind": "bool", "default": "1",
                "note": "(game-only-probes) on (default): before a library game starts, Madeira exports 0 for the log-only probes written for another game (Overwatch exit probe and heap ring, Batman GDI+ probe, Raft TLS probe, Halo exit ring). A store program or the Desktop, which cannot be told apart, keeps them on. 0: every game gets every probe, as in 0.2.181."},
    "env.MADEIRA_JIT_POOL_AUTO_LAUNCHER": {"category": "Memory & JIT pool", "title": "Auto bigger pool: no NOCOPY for launcher programs", "kind": "bool", "default": "1",
                "note": "(jit-pool-auto-launcher) on (default): when Madeira adds pool-split and env.MADEIRA_X64_IMAGE_NOCOPY to a game that ran out of JIT memory, a launcher-type program (name has \"launcher\", REDprelauncher, PlayGTAV, ...) gets pool-split only. 0: both lines for every game, as in 0.2.181."},
    "env.MADEIRA_ALLOW_ARM64_ENTRIES": {"category": "App & front end", "title": "Library: accept native ARM64 Windows programs", "kind": "bool", "default": "1",
                "note": "[arm64-library-entries] on (default): the Library + picker (and the store scans that read a program's header) accept a native ARM64 Windows program (PE machine 0xaa64); it starts with the aarch64-windows Wine set. First use: Microsoft's ARM64 Java for Project Zomboid. 0: refused (\"Only x86 and x64 executables are supported.\"), as in 0.2.184."},
    "env.MADEIRA_BULK_ACTIONS": {"category": "App & front end", "title": "All games: Reset All and Verify All", "kind": "bool", "default": "1",
                "note": "The Settings section that resets or verifies every game at once. 0 hides it (madeira.cfg only). Read when Settings opens."},
    "env.MADEIRA_SHARED_CONFIGS": {"category": "App & front end", "title": "Shared settings from other players", "kind": "bool", "default": "1",
                "note": "Settings other players said work for a game, approved by Madeira, used as that game's recommended settings when it has no list of its own; Madeira asks Keep or Undo the first time. 0 turns it off. Read at app start."},
    # (dock-client-choice) app/Madeira/SteamRuntime.swift, MadeiraDockView.swift.
    "env.MADEIRA_DOCK_CLIENT_CHOICE": {"category": "App & front end", "title": "Choose the Steam client build for Dock", "kind": "bool", "default": "1",
                "note": "Default on. Madeira Dock's sheet offers Valve's January 2026 (default), September 2026 and November 2026 Steam client builds; "
                        "a newer one is for a game whose own Steam library the January client refuses. 0 hides the choice and installs January 2026 only, "
                        "as before; a newer client that is already installed stays until it is switched back. Read when the sheet opens."},
    # (dock-client-need) app/Madeira/SteamRuntime.swift, ContentView.swift, MadeiraDockView.swift.
    "env.MADEIRA_DOCK_CLIENT_NEED": {"category": "App & front end", "title": "Offer the newer Steam client when a game needs it", "kind": "bool", "default": "1",
                "note": "Default on. Play looks at the steam_api DLL in a Steam game's folder; when it asks for an interface the installed Steam client lacks "
                        "(SteamUtils011: Path of Exile 2 and other games built since mid-2026), Madeira offers the November 2026 client before the game starts. "
                        "Nothing changes until the player taps Switch. 0: never asks; the choice stays in Settings. Read at Play."},
    "env.MADEIRA_DOCK_CLIENT_SWITCH_KEYS": {"category": "App & front end", "title": "Steam client switch replaces another Steam folder in the registry", "kind": "bool", "default": "1",
                "note": "Default on. A switch of the Steam client goes through when the registry names another Steam folder, such as the one Steam Big Picture wrote there. "
                        "0: the switch stops with \"Existing Steam files need attention\" as before."},
    # (steam-pin-client, steam-pin-cfg) app/Madeira/ContentView.swift, SteamRuntime.swift.
    "env.MADEIRA_STEAM_PIN_CLIENT": {"category": "App & front end", "title": "Keep the Steam client build Dock supports", "kind": "bool", "default": "1",
                "note": "Default on. While the Steam folder's steamclient64.dll is the exact pinned build, steam.exe is started with -nobootstrapperupdate and "
                        "a steam.cfg (BootStrapperInhibitAll=Enable) is written in the Steam folder at every session start, so a Desktop or Start menu start "
                        "of steam.exe does not move the client to a build Dock refuses (code 30). 0: steam.exe updates as before; Madeira's own steam.cfg is removed."},
    # (jit-help) app/Madeira/JITSetup.swift.
    "env.MADEIRA_JIT_HELP": {"category": "App & front end", "title": "Settings > JIT: Help with JIT", "kind": "bool", "default": "1",
                "note": "Default on. A Help with JIT row under Settings > JIT opens an offline sheet with the plain setup and troubleshooting steps (guides/16-setup-and-jit-troubleshooting.md). 0: no row."},
    # (amazon-games) app/Madeira/AmazonLibrary.swift.
    "env.MADEIRA_AMAZON": {"category": "App & front end", "title": "Amazon Games: sign-in, library and downloads", "kind": "bool", "default": "1",
                "note": "Default on. Amazon Games in Stores and Settings: sign in on Amazon's own page, see the account's games, install, update and repair them into C:\\Amazon. Installed games start like any other and need no sign-in. 0: no Amazon Games anywhere; installed files stay."},
    # (gamejolt-library) app/Madeira/GameJoltLibrary.swift.
    "env.MADEIRA_GAMEJOLT": {"category": "App & front end", "title": "Game Jolt: add a game by its link", "kind": "bool", "default": "1",
                "note": "Default on. Settings > Game Jolt > Add a game: paste a Game Jolt link, Madeira downloads the game's Windows build and adds it under Other games (no sign-in, no credentials). 0: no Game Jolt page."},
    "env.MADEIRA_KILLLIST": {"category": "App & front end", "title": "Switches the team turned off", "kind": "bool", "default": "1",
                "note": "A signed list from the Madeira team of switches to keep off for a build, so a fix that breaks games can be turned off without a new app; a line in madeira.cfg or the game's own config still wins. 0 ignores the list. Read at app start."},
    # Madeira in the background (app/Madeira/BackgroundRun.swift, build/ntdll-unix/audio_null_ios.c).
    "env.MADEIRA_LIBRARY_COVER_CACHE": {"category": "App & front end", "title": "Library covers from the cover cache", "kind": "bool", "default": "1",
                "note": "On by default: the SwiftUI cards (list layouts, the original grid, the GOG, itch.io, Epic Games and EA "
                        "sections) take their covers from the zoomable grid's cover cache: downsampled off the main thread, kept "
                        "in memory and on disk, so a big library scrolls without covers popping in again. 0: AsyncImage, as before. "
                        "Read at app start."},
    "background-run": {"category": "App & front end", "title": "Keep a game running in the background (minutes)",
                "kind": "int", "default": "10", "sources": ["app/Madeira/BackgroundRun.swift"],
                "note": "Minutes a running game keeps going after you switch apps or lock the screen, so a long load "
                        "finishes while you are away. Loading and other CPU work go on; drawing waits until Madeira is "
                        "back (background-pause). The game's sound is muted meanwhile. 0: iOS pauses the game within "
                        "seconds, as before. A game's own config can set it. [bg-run] lines in the log."},
    # Apple Pencil as a mouse (app/Madeira/ContentView.swift, MetalBackedView).
    "pencil-mouse": {"category": "App & front end", "title": "Apple Pencil as a mouse",
                "kind": "bool", "default": "0", "sources": ["app/Madeira/ContentView.swift"],
                "note": "1: the Apple Pencil acts as a mouse. The pointer is always where its tip is: hovering moves it, "
                        "touching holds the left button, squeezing an Apple Pencil Pro holds the right one. The three "
                        "pencil- options below change what a touch, a long press and a squeeze do. Ignored in mouse-look "
                        "(relative) mode. A game's own config can set it. [pencil] line in the log."},
    "pencil-press": {"category": "App & front end", "title": "Apple Pencil: touch",
                "kind": "choice", "default": "", "sources": ["app/Madeira/ContentView.swift"],
                "choices": [("", "Default (left click)")] + PENCIL_ACTIONS,
                "note": "Held while the tip is on the screen. Needs Apple Pencil as a mouse. A game's own config can set it."},
    "pencil-long-press": {"category": "App & front end", "title": "Apple Pencil: long press",
                "kind": "choice", "default": "", "sources": ["app/Madeira/ContentView.swift"],
                "choices": [("", "Default (none)")] + PENCIL_ACTIONS,
                "note": "Runs when the tip stays still for half a second, and is held until it lifts. With one set, the "
                        "touch action waits until the tip moves or lifts. Needs Apple Pencil as a mouse. A game's own "
                        "config can set it."},
    "pencil-squeeze": {"category": "App & front end", "title": "Apple Pencil Pro: squeeze",
                "kind": "choice", "default": "", "sources": ["app/Madeira/ContentView.swift"],
                "choices": [("", "Default (right click)")] + PENCIL_ACTIONS,
                "note": "Held while you squeeze. Radial menu: the ring opens at the tip and waits for a tap; squeeze again "
                        "to close it. It needs the touch controls shown, and uses the layout's radial menu when it has "
                        "one. Needs Apple Pencil as a mouse. A game's own config can set it."},
    "background-gpu-gate": {"category": "App & front end", "title": "Hold GPU work in the background",
                "kind": "bool", "default": "1", "sources": ["app/Madeira/BackgroundRun.swift"],
                "note": "On by default. While Madeira is not the active app, any thread other than the app's main "
                        "thread that commits a Metal command buffer waits until Madeira is back, so a game that keeps "
                        "loading in the background (Zink OpenGL, Direct3D, Vulkan) never sends GPU work iOS refuses "
                        "and never loses its device. [metal-bg] lines in the log. 0: not installed. Read at app start."},
    "background-cpu": {"category": "App & front end", "title": "CPU cap in the background (% of one core)",
                "kind": "int", "default": "50", "sources": ["app/Madeira/BackgroundRun.swift"],
                "note": "While Madeira keeps a game or a download running in the background, its CPU use is held under "
                        "this percent of one core on average (threads are paused for 100 ms at a time when it is over), "
                        "because iOS ends a background app that averages more than about 80% for a minute. Higher loads "
                        "faster but risks that. 0: no cap. A game's own config can set it. [bg-cpu] lines in the log."},
    "background-download": {"category": "App & front end", "title": "Keep downloads running in the background (minutes)",
                "kind": "int", "default": "60", "sources": ["app/Madeira/BackgroundRun.swift"],
                "note": "Minutes a Steam, Epic, GOG, EA or itch.io download keeps going after you switch apps or lock "
                        "the screen. Then it pauses cleanly and continues when Madeira is active again. 0: only iOS's "
                        "short grace period, as before."},
    "background-sound": {"category": "App & front end", "title": "Game sound in the background",
                "kind": "bool", "default": "0", "sources": ["app/Madeira/BackgroundRun.swift"],
                "note": "Off by default: while a game keeps running in the background its sound is muted, and other "
                        "apps' audio plays normally. 1: you keep hearing the game. A game's own config can set it."},
    "env.MADEIRA_PASTE_INTERVAL_MS": {"category": "Windows, display & input", "title": "Clipboard typing interval (ms)",
                "kind": "int", "default": "10",
                "note": "Default 10 ms between pasted characters. Range 1-100 ms; use a longer interval for games "
                        "that miss fast text input. Enforced at delivery as well as queueing. Restart the session after changing it."},
    "env.MADEIRA_OPEN_LINKS": {"category": "Windows, display & input", "kind": "bool", "default": "1",
                "note": "On by default: when a game asks Windows to open a web page (winebrowser.exe with an "
                        "http or https address, such as DREDGE's Epic sign-in), the address is opened in Safari. "
                        "0 does not hand the address to the app (winebrowser.exe still starts and ends with code 1, "
                        "as before)."},
    # (dock-game-alive-grace) app/Madeira/Library.swift.
    "env.MADEIRA_DOCK_GAME_ALIVE_GRACE": {"category": "Steam & Dock", "title": "Keep a Dock session while the game still draws", "kind": "bool", "default": "1",
                "note": "[dock-game-alive-grace] Default on. A launcher game (Cyberpunk 2077: redprelauncher.exe) can leave Steam's game list before its real exe registers; the Dock host then reports result 0 while the game still runs. The session is kept while the game window presented a frame in the last 10 s, and closes 10 s after it stops drawing. 0: the session closes as soon as the host reports result 0, as in 0.2.185."},
    # (dock-install-dir-samefile) build/dock-patches/0009 (madeira-dock src/launch.c).
    "env.MADEIRA_DOCK_INSTALL_DIR_SAMEFILE": {"category": "Steam & Dock", "title": "Dock: accept the install folder when Steam names the same folder another way", "kind": "bool", "default": "1",
                "note": "Default on. Fixes Dock result 41 (launch-install-directory-mismatch) for games on an external drive (187/188): when Valve's client gives the install folder with other text than C:\\External\\..., the Dock opens both and accepts them only if they are the same directory (volume + file index). The lengths and common prefix are logged as numbers. 0: text-only check, as before."},
    # (dock-wait-library) build/dock-patches/0011 (madeira-dock src/launch.c).
    "env.MADEIRA_DOCK_WAIT_LIBRARY": {"category": "Steam & Dock", "title": "Dock: wait for Steam to load the drive library", "kind": "bool", "default": "0",
                "note": "When Steam names a folder that does not exist while the game is on the drive (code 41), "
                        "Dock keeps asking for up to 60 s. Off in every build; env.MADEIRA_DOCK_WAIT_LIBRARY = 1 turns it on."},
    # (dock-late-signin) build/dock-patches/0012-dock-late-signin.patch (madeira-dock).
    "env.MADEIRA_DOCK_LICENCE_WAIT": {"category": "Steam & Dock", "title": "Dock: a late Steam sign-in still gets time for the licence list", "kind": "bool", "default": "0",
                "note": "Off by default. 1: when Steam signs in late, Dock waits 45 s after the sign-in for the licence list (at most 180 s from the logon start) instead of ending with code 34 at 90 s."},
    # (dock-steam-readback) build/dock-patches/0013-dock-steam-readback.patch (madeira-dock).
    "env.MADEIRA_DOCK_READBACK": {"category": "Steam & Dock", "title": "Dock: report the published Steam values while a game starts", "kind": "bool", "default": "0",
                "note": "Off by default. 1: log only. Dock reads back the three values it published once a second until the game runs (launch-discovery-readback, launch-loop-gap-ms)."},
    # (dock-steam-readback) build/dock-patches/0013-dock-steam-readback.patch (madeira-dock).
    "env.MADEIRA_DOCK_REASSERT": {"category": "Steam & Dock", "title": "Dock: write a changed Steam value again", "kind": "bool", "default": "0",
                "note": "Off by default. 1: an experiment. A published value found changed while the game starts is written again."},
    # (dock-steam-readback) build/dock-patches/0013-dock-steam-readback.patch (madeira-dock).
    "env.MADEIRA_DOCK_PUMP_MS": {"category": "Steam & Dock", "title": "Dock: shorter wait loop for 20 s (1..50 ms)", "kind": "text", "default": "",
                "note": "Empty by default. An experiment: the wait loop sleeps this long instead of 50 ms for 20 s after the launch request."},
    # (dock-steam-views) build/dock-patches/0014-dock-steam-views.patch (madeira-dock).
    "env.MADEIRA_DOCK_STEAM_VIEWS": {"category": "Steam & Dock", "title": "Dock: publish Steam entries in the 32-bit registry view too", "kind": "bool", "default": "1",
                "note": "On by default, and does something only when a launcher has left a Wow6432Node key in HKCU. 0 turns it off. Dock also writes its pid and user into the 32-bit view of the Steam ActiveProcess key, which every game (32- and 64-bit) reads when a launcher has left a Wow6432Node key in HKCU, and puts them back at the end. launch-view-split in the log says the key is there."},
    # (dock-web-helper) build/dock-patches/0019-dock-web-helper.patch (madeira-dock), app/Madeira/SteamRuntime.swift, ContentView.swift.
    "env.MADEIRA_DOCK_WEB_HELPER": {"category": "Steam & Dock", "title": "Dock: start Steam's web helper for the game", "kind": "bool", "default": "0",
                "note": "Off by default. 1: for a game that needs Steam's built-in browser (Company of Heroes 2). Madeira offers to download Valve's own steamwebhelper.exe "
                        "at Play, and Dock starts it before the game and ends it after (web-helper-ready-ms, web-helper-missing, web-helper-exited in the log). 0: never."},
    # (dock-ceg-service-restart) build/dock-patches/0015-dock-ceg-service-restart.patch (madeira-dock).
    "env.MADEIRA_DOCK_CEG_SERVICE_RESTART": {"category": "Steam & Dock", "title": "Dock: start Steam Client Service again when it died", "kind": "bool", "default": "0",
                "note": "Off by default. 1: after the 2 s settle Dock looks at the service once more and starts it again when it is gone, up to three rounds (ceg-service-alive-after-settle, ceg-service-restarts)."},
    # (dock-ceg-scm-restart) build/dock-patches/0016-dock-ceg-scm-restart.patch (madeira-dock).
    "env.MADEIRA_DOCK_CEG_SCM_RESTART": {"category": "Steam & Dock", "title": "Dock: one fresh services.exe when the service cannot be kept running", "kind": "bool", "default": "0",
                "note": "Off by default. 1: when the service start still reports -1 and Dock started the service manager itself, it ends that services.exe, starts a fresh one and starts the service once more (ceg-scm-restarted, ceg-service-start-after-restart)."},
    "env.MADEIRA_DOCK_STEAM_RUN": {"category": "Steam & Dock", "kind": "bool", "default": "1",
                "note": "On by default: when a game in a Madeira Dock session asks Steam to start another game "
                        "(steam.exe with steam://run/<App ID>, as Black Ops II's campaign does for Zombies), "
                        "steam.exe is not started and Madeira starts that game when it is next opened. 0 lets "
                        "steam.exe start as before (the full Steam client, which updates itself and stops at a "
                        "black window in a Dock session).",
                "sources": ["build/ntdll-unix/process_ios.c"]},
    # The iOS audio driver (build/ntdll-unix/audio_null_ios.c): the two a player may need.
    "env.MADEIRA_AUDIO_LEAD_MS": {"category": "Audio", "title": "Sound buffer",
                "kind": "choice", "default": "",
                "choices": [("", "60 ms (default)"), ("100", "100 ms"), ("150", "150 ms"), ("200", "200 ms"),
                            ("300", "300 ms")],
                "note": "How much sound Madeira keeps queued ahead of the speaker (10-500 ms, default 60). If a "
                        "game's sound crackles or sounds scratchy, a larger buffer usually clears it, at the cost "
                        "of sound lagging slightly behind the picture: Black Ops II's Zombies crackled at 60 ms "
                        "and was clean at 150. A game's own config can set it for that game alone. Applies at "
                        "the next game start."},
    "env.MADEIRA_MICROPHONE": {"category": "Audio", "title": "Microphone",
                "kind": "bool", "default": "0",
                "note": "Off by default. Lets games record from the microphone, for voice chat and voice commands. "
                        "iOS asks for permission at the next game start; if you said no, allow it in iOS Settings > "
                        "Madeira. With Bluetooth headphones the device's own microphone is used, so game sound "
                        "keeps its quality.",
                "sources": ["app/Madeira/WineProcessBridge.m", "build/ntdll-unix/audio_null_ios.c"]},
    "env.MADEIRA_AUDIO_DOWNMIX": {"category": "Audio", "title": "Mix surround sound down to stereo",
                "kind": "bool", "default": "1",
                "note": "On by default: a game that plays 5.1 or 7.1 sound has every channel folded into the "
                        "two speakers, so voices (in the centre channel), bass and the rear channels are heard. "
                        "Off keeps only the front left and right channels, as Madeira did before, which loses "
                        "most dialogue in a surround game. Applies at the next game start."},
    "env.MADEIRA_PIN_GRAPHICS_DLLS": {"category": "Memory & JIT pool", "title": "Keep graphics DLLs loaded",
                "kind": "bool", "default": "0",
                "note": "Default off. On a D3D12 device/probe call, pins already loaded D3D12, DXGI and Wine Metal "
                        "DLLs until normal process shutdown, preventing repeated unload/reload copies. Keeps DLL "
                        "data live; does not recycle executable ranges or change GPU capabilities. Restart the "
                        "session after changing it.",
                "sources": ["madeira-d3d12/src/pe/madeira_d3d12.c"]},
    "env.MADEIRA_APP_DLL_SHADOW": {"category": "Wine core (ntdll)", "title": "Ignore these DLLs in the game's folder",
                "kind": "text", "default": "",
                "note": "Default empty. DLL names separated by ';' (e.g. vcruntime140.dll): a plain x64 copy of one of "
                        "them outside C:\\windows (the game's own folder) is reported as not loadable, so the loader "
                        "binds the system's, as it already does for ucrtbase.dll. For a game that ships Microsoft's "
                        "x64 vcruntime140.dll but not msvcp140.dll: Wine's msvcp140 cannot call that x64 copy "
                        "(Crysis 3 Remastered: \"MSVCP140.dll failed to initialize\", c000001d). Logged as "
                        "[app-dll-shadow]. Read at every DLL load.",
                "sources": ["build/ntdll-unix/virtual_ios.c"]},
    "env.MADEIRA_PRELOAD_DLLS": {"category": "Memory & JIT pool", "title": "Load these DLLs with the D3D12 device",
                "kind": "text", "default": "",
                "note": "Default empty. DLL names separated by ';' (e.g. xinput1_4.dll): each program loads and pins "
                        "them at its first D3D12 device or probe call, while the JIT pool still has room for their "
                        "copies. RDR2 loads xinput1_4.dll only at its first controller read, and on build 476 the "
                        "pool was full by then: no controller and no on-screen controls. Restart the session after "
                        "changing it.",
                "sources": ["madeira-d3d12/src/pe/madeira_d3d12.c"]},
    "env.MADEIRA_POOL_RECYCLE_IMAGES": {"category": "Memory & JIT pool", "title": "Images in retired code-buffer space",
                "kind": "bool", "default": "0",
                "note": "Default off. If other image allocations fail, retired region-C code buffers up to 64 MB "
                        "may enter the image freelist after a 3-second grace, executable-page and thread-PC checks. "
                        "Requires pool-low; 64-bit processes only. Live buffers and the pool-low-margin stay unchanged."},
    "env.MADEIRA_POOL_CODE_EXIT_RECLAIM": {"category": "Memory & JIT pool", "title": "Return an exited program's code buffers",
                "kind": "bool", "default": "1",
                "note": "On by default. When a program of the session exits (a launcher restarting itself, "
                        "RockstarService.exe, a setup step), the emulator's code buffers it held go back to the JIT "
                        "pool: reusable 3 seconds later, once no thread runs in them. Before, they stayed in use "
                        "until Madeira closed, and a game started after many such exits got 16 MB code buffers and "
                        "ran slowly. 0 keeps them in use, as before."},
    "env.MADEIRA_JIT_SMALL_NOTICE": {"category": "Memory & JIT pool", "title": "Banner when the JIT pool came out smaller",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: once a game is up, a banner says JIT memory is small this time whenever iPadOS "
                        "gave the pool less than asked (nearly every start without pool-split, and most games are fine). "
                        "A start that really runs out says Not enough memory either way."},
    "env.MADEIRA_JIT_POOL_NOTICE_NOW": {"category": "Memory & JIT pool", "title": "Say at once when a game ran out of JIT memory",
                "kind": "bool", "default": "1",
                "note": "Default on. When a library game's start runs out of JIT pool ([jit-pool] EXHAUSTED) while the "
                        "starting screen is up, the screen says Not enough memory at once and offers Close Madeira; the "
                        "next app run starts the game by itself. 0: the start waits for Steam's code 45 and the alert "
                        "comes after the session, as before."},
    "env.MADEIRA_JIT_POOL_AUTO": {"category": "Memory & JIT pool", "title": "Bigger JIT pool for a game that ran out",
                "kind": "bool", "default": "1",
                "note": "Default on. A library game whose session logs [jit-pool] EXHAUSTED gets pool-split = 1 and "
                        "env.MADEIRA_X64_IMAGE_NOCOPY = 1 added to its own config (a key it already sets, to any value, "
                        "stays as it is), and the alert after the session asks for Madeira to be reopened, since the pool "
                        "is set up once per app run. 0: nothing is added. Read when the pool runs out."},
    "env.MADEIRA_X64_IMAGE_NOCOPY": {"category": "Memory & JIT pool", "title": "Pure-x64 images without a JIT-pool copy",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: an x64-only image (not ARM64EC hybrid, not a Wine builtin) in a 64-bit "
                        "process is not copied into the JIT pool; the emulator runs its code from the loaded "
                        "image, as 32-bit programs already do, and its executable protections are applied without "
                        "EXEC. Frees the pool for hybrid DLL copies and code buffers. Hybrid images keep their "
                        "copy. Set it in the game's own file; restart the session after changing it."},
    "env.MADEIRA_FIXED_BASE_GUARD": {"category": "Memory & JIT pool", "title": "Keep 0x140000000 for a fixed-base game",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a resource-only image view (a version or resource query, e.g. the Rockstar "
                        "Games Launcher reading Social-Club-Setup.exe) never takes the reserved executable window at "
                        "0x140000000; it is mapped elsewhere. The window then stays free for a game exe without "
                        "relocations that can only run there (Red Dead Redemption 2). It moves other programs' "
                        "images too (GTA V Enhanced's, for one), so set it only in such a game's own file; read at "
                        "session start."},
    "env.MADEIRA_RDR2_VA_HOLD": {"category": "Memory & JIT pool", "title": "Keep 8960 MB free for Red Dead Redemption 2",
                "kind": "bool", "default": "0",
                "note": "Default off; only with env.MADEIRA_SC_PA_POOLS = 2. 1: Social Club's layout 2 keeps libcef.dll's "
                        "PartitionAlloc pools at 256 MB and its metadata at 1 GB, chrome_elf.dll's metadata at 6.25 GB, "
                        "gives the rest of the app's 4 GB hold to Wine's furniture (3.75 GB more room for threads and "
                        "allocations), keeps Oilpan's cage at 1 GB so the FEX arena grows to 15 GB, and holds "
                        "[0x75d0000000, 0x7800000000) from boot for one 8960 MB reserve, the one "
                        "Red Dead Redemption 2 makes as it starts. Set it only in that game's own file; GTA V keeps "
                        "layout 2 as it is. Read at session start."},
    "env.MADEIRA_SWAP_RESERVE_MAX_MB": {"category": "Memory & JIT pool", "title": "Swap tier: largest reservation backed (MB)",
                "kind": "int", "default": "", "sources": ["build/ntdll-unix/virtual_ios.c"],
                "note": "The largest new reservation the swap tier backs whole: 256 MB in wide (at most 4 GB), 8 GB in "
                        "broad (at most 16 GB). 9216 with broad coverage (swap-mode = 2) also backs Red Dead "
                        "Redemption 2's 8960 MB heap with the file. Read at session start."},
    "env.MADEIRA_STACK_SPILL_AUTO": {"category": "Memory & JIT pool", "title": "A new thread's stack may use the kernel's pick after the band refused it",
                "kind": "bool", "default": "1",
                "note": "Default on. When Wine's furniture band has no room for a new thread's stack (the request that "
                        "ends in \"[thr-create] FAILED at emulator stack\" or \"kernel stack\"), the kernel places it "
                        "anywhere still free instead of the thread failing. Nothing changes while the band has room. "
                        "Deep Rock Galactic on Direct3D 12, RimWorld and Survivalist: Invisible Strain stopped creating "
                        "threads this way with 16 GB free above the band. 0: such a thread fails, as before. Log "
                        "marker [stack-spill-auto]. Read at session start."},
    "env.MADEIRA_THREAD_STACK_SPILL": {"category": "Memory & JIT pool", "title": "New threads may use the kernel's pick when memory space is full",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a new thread's 1 MB kernel stack (and its emulator stack) is looked for from "
                        "the start of Wine's furniture band instead of from 4 GB (each new thread no longer tries "
                        "about 300 refused addresses first), and when that band is full the kernel places it "
                        "anywhere still free instead of the thread failing. Red Dead Redemption 2 froze four minutes "
                        "into the story because every new thread failed this way while 1.8 GB was free elsewhere. "
                        "Read at session start."},
    "env.MADEIRA_SMALL_STACK_EXES": {"category": "Memory & JIT pool", "title": "Programs whose threads keep a 2 MB stack",
                "kind": "text", "default": "",
                "note": "Empty by default: every thread stack is at least 8 MB (Chromium needs that). Exe names, "
                        "separated by commas (e.g. RDR2.exe): threads of these programs get the stack they ask for, "
                        "at least 2 MB, so their stacks take less of the shared memory space. Never list Chromium "
                        "programs (SocialClubHelper.exe, Launcher.exe, steamwebhelper.exe). Read when a thread starts."},
    "quiet-log": {"category": "Direct3D 12", "title": "Cheaper Direct3D 12 logging (no census frames)",
                "kind": "bool", "default": "0",
                "note": "1: the Direct3D 12 runtime's log lines skip OutputDebugString (an exception and a server "
                        "request each, ~0.5 ms a line on the device) and reach the log through Wine's own debug "
                        "output and stderr only; the census frames between presents 1500 and 3000 and the list "
                        "12000-12400 draw dumps are off (each froze the game for 1-2 s); the per-shader "
                        "\"converted at runtime\" line is kept for the first 64 shaders and then every 1000th. "
                        "A manual frame capture still works. Default off: the logging as before."},
    "replay-split": {"category": "Direct3D 12", "title": "Log where Direct3D 12 submission time goes",
                "kind": "bool", "default": "0",
                "note": "Default off, logging only. 1: every 5 seconds a [perf] replay split line divides the time "
                        "ExecuteCommandLists takes per frame into waiting for the queue, preparation, opening a "
                        "command buffer, each kind of command (draws, dispatches, copies, clears, barriers, render "
                        "targets, queries, state) and the end of each list. For finding why a game's frame is slow "
                        "when the GPU is not busy."},
    "env.MADEIRA_MFC": {"category": "Wine libraries", "title": "Microsoft MFC (mfc140.dll, mfc140u.dll)",
                "kind": "bool", "default": "1",
                "note": "On by default. MFC comes from the same Microsoft VC++ package as the C++ runtime and is "
                        "linked into the game's system32; games that import it (Horizon Zero Dawn) stop at once "
                        "without it. Wine has no MFC of its own. 0 leaves it out. Read at session start."},
    "fullscreen-window": {"category": "Direct3D 12", "title": "Full screen moves the game's window over the whole screen",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: when a Direct3D 12 game switches to full screen, its window is moved to the "
                        "screen's top-left corner and over the whole screen first, as Windows does; the game then "
                        "sizes it to the chosen mode. Without it a game that only resizes its window (Red Dead "
                        "Redemption 2) keeps it where it was, beside the Wine desktop. Read once per session."},
    "encode-batch": {"category": "Direct3D 12", "title": "One Metal call per encoder, not per draw",
                "kind": "bool", "default": "1",
                "note": "Default on. The commands a replay hands to one Metal encoder (every draw's state and draw, the "
                        "encoder's fence wait and update) are queued and handed over in one call when the encoder ends, "
                        "instead of one call into the Metal bridge per draw: the same commands in the same order, with "
                        "~1,500 fewer crossings a frame in Horizon Zero Dawn. 0: one call per draw, as before (for "
                        "telling a regression apart on the device). Read once per game start."},
    "draw-dedup": {"category": "Direct3D 12", "title": "Leave out render state the encoder already has",
                "kind": "bool", "default": "1",
                "note": "Default on. A draw no longer sends Metal the pipeline, viewport, scissor, depth-stencil state, "
                        "blend colour, rasterizer state or buffer bindings the render encoder already holds from the "
                        "draw before it; a buffer bound again with only a new offset is sent as an offset. Every draw "
                        "still runs with exactly the state it set (about half of a Horizon Zero Dawn draw's Metal "
                        "calls were such repeats). 0: every draw sends all of it, as before. Read once per game start."},
    "compute-open": {"category": "Direct3D 12", "title": "Keep a compute encoder open across resource barriers",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: with fence-chain 1 or 5 a barrier between two dispatches no longer ends the Metal "
                        "encoder: its dispatches already run one after another and see each other's writes. Matters in "
                        "games with many compute passes. An aliasing barrier still ends it. 0: every barrier does. "
                        "Read once per game start."},
    "use-once": {"category": "Direct3D 12", "title": "Declare viewed textures once per encoder, not per draw",
                "kind": "bool", "default": "1",
                "note": "Default on. A Metal encoder is told once which textures and root resources its draws may use, "
                        "and again when a view was created or destroyed since, instead of at every draw. Matters in "
                        "games with up to 256 viewed textures; above that the lists were not sent already. 0: every "
                        "draw declares all of them, as before (for telling a regression apart on the device). Read "
                        "once per game start."},
    "table-reuse": {"category": "Direct3D 12", "title": "Build shader argument tables only when their contents changed",
                "kind": "int", "default": "1",
                "note": "Default 1. A draw, dispatch or ExecuteIndirect record of a DXBC (shader model 5) pipeline binds "
                        "the tables of the one before it again when the pipeline, the root arguments it reads and every "
                        "descriptor in them are still the same, instead of building them again. 0: every draw builds "
                        "them, as before. 2: diagnostic, builds both, logs any difference as [table-reuse] and uses the "
                        "ones built as before (slower than 0). Read once per game start."},
    "pso-stage-memo": {"category": "Direct3D 12", "title": "Remember converted shaders while the game runs",
                "kind": "bool", "default": "1",
                "note": "Default on. A pipeline whose shaders, root signature, vertex layout and options were converted "
                        "before in this session takes the finished result from memory (16 MB at most) instead of hashing "
                        "the shaders byte by byte and reading the shader cache's files again. The files stay as they "
                        "are. 0: every pipeline goes through the files, as before. Read once per game start."},
    "addr-scan": {"category": "Direct3D 12", "title": "Quicker GPU-address lookups",
                "kind": "bool", "default": "1",
                "note": "Default on. Finding the buffer behind a GPU address (every vertex buffer, index buffer and root "
                        "descriptor a game records) walks back only over entries that can still reach the address, "
                        "instead of over every buffer within the largest buffer's size of it (124 MB in Horizon Zero "
                        "Dawn). The same buffer is found. 0: the old walk. Read once per game start."},
    # madeira-bcd: winemetal reads it (dxmt, the rp-lean change of this wave).
    "rp-lean": {"category": "Direct3D 12", "title": "Render passes fill only the targets they use",
                "kind": "bool", "default": "1",
                "note": "Default on. A Metal render pass is described with only the colour targets it uses; the bridge "
                        "filled all eight slots for every pass (~240 Objective-C calls and 8 allocations a pass, a few "
                        "hundred passes a frame). Metal ignores a slot without a texture, so the pass is the same. "
                        "Also used by Direct3D 9/10/11 games through DXMT. 0: all eight slots, as before. Read once "
                        "per game start."},
    "indirect-fast": {"category": "Direct3D 12", "title": "Encode ExecuteIndirect records without per-record setup",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: after the first record of an ExecuteIndirect, the other records (which share "
                        "all state but their offset) are encoded 64 at a time with only their offset and the "
                        "indirect draw or dispatch, instead of the whole per-draw setup each. For games that issue "
                        "thousands of indirect records a frame (Red Dead Redemption 2), where that setup costs more "
                        "CPU time than the GPU spends. DXIL and DXBC pipelines (DXBC from build 470); pipelines "
                        "with tessellation or geometry stages, diagnostics and captures keep the per-record path. "
                        "Read once per session."},
    "dxbc-register-spaces": {"category": "Direct3D 12", "title": "Shader model 5.1 resources in register spaces other than 0",
                "kind": "bool", "default": "0",
                "note": "Default off: a DXBC shader (shader model 5.1) that declares a resource in a register space "
                        "other than 0 is refused, and its pipeline is not created. 1: such shaders are converted, and "
                        "each resource is bound from the root-signature entry with the same space and register. "
                        "Horizon Zero Dawn needs it (its constant buffers sit in spaces 6 and 8). Shaders converted "
                        "with it on are cached apart from the others. Read once per session.",
                "sources": ["madeira-d3d12/src/unix/madeira_ir_unix.mm", "madeira-d3d12/src/pe/madeira_d3d12.c"]},
    "env.MADEIRA_GAME_DIALOG_CURSOR": {"category": "Windows, display & input", "title": "Cursor over a game's launcher or message box",
                "kind": "bool", "default": "1",
                "note": "Default on. A game session draws no cursor: the finger is the pointer. While the game shows a "
                        "launcher or message box, the arrow is drawn where the finger last touched (where the click "
                        "lands) and goes away with the box. Tap the button itself to press it. 0: no cursor, as "
                        "before. Desktop (Dock) sessions keep their own cursor."},
    # madeira-bcd: Horizon Zero Dawn on build 471 got no input at all.
    "env.MADEIRA_INPUT_FOREGROUND": {"category": "Windows, display & input",
                "title": "Bring the game to the front when no window is",
                "kind": "bool", "default": "0",
                "note": "Default off. iOS has no window manager: a game that shows its window without activating "
                        "it and reads no XInput stays in the background, and Windows sends raw keyboard and mouse "
                        "input only to the program in front (Horizon Zero Dawn ignored every key and tap). 1: while "
                        "no window at all is in front, the game's main window is brought to the front when it polls "
                        "its messages or a key or tap arrives. Never while another window is in front."},
    "env.MADEIRA_WGI_HOST_PADS": {"category": "Controllers", "title": "Controllers in Windows.Gaming.Input",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: each connected XInput controller (a paired pad or the touch controller) "
                        "is also a Windows.Gaming.Input gamepad, an Xbox pad to the game, with rumble. For games "
                        "that read their controller only that way (Horizon Zero Dawn); a game that also reads "
                        "XInput could list it twice. Read when the game first asks for a gamepad."},
    # madeira-bcd: Red Dead Redemption 2 on build 470, 1.5 GB of argument-ring chunks.
    "ind-probe": {"category": "Direct3D 12", "title": "ExecuteIndirect probe (diagnostic)",
                "kind": "bool", "default": "0",
                "note": "Default off (engine review ml-er10: each probe ends the open render pass). 1: every 3 s per "
                        "pipeline, the first argument record of an ExecuteIndirect is read back by a small compute "
                        "pass and logged as a [probe] line, 1500 lines at most."},
    # madeira-bcd: Horizon Zero Dawn's refused shaders (build 475, 2026-10-09 16:20).
    "msc-unbounded-retry": {"category": "Direct3D 12", "title": "Retry refused shaders with sized unbounded ranges",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a DXIL shader the converter refuses with code 4 (a resource not in the root "
                        "signature) is converted once more with the root signature's unbounded descriptor ranges "
                        "given a size (2048 samplers, 1000000 others). Horizon Zero Dawn's ranges start at register 4 "
                        "and ~4,900 of its shaders were refused. Once that works for a root signature, its later "
                        "shaders take the sized ranges first."},
    "msc-crash-retry": {"category": "Direct3D 12", "title": "Second try when the shader converter crashes",
        "kind": "bool", "default": "1",
        "note": "Apple's shader converter can crash on a shader. The shader is then converted once more, alone and on a new thread; if that crashes too, its draws are left out instead of the game getting an error. An empty shader is never kept. 0 = as before."},
    "msc-serial": {"category": "Direct3D 12", "title": "Convert one shader at a time",
        "kind": "bool", "default": "0",
        "note": "Only one shader conversion runs at any moment. Loading takes longer. For games where the log says the converter crashed."},
    "pso-placeholder": {"category": "Direct3D 12", "title": "Placeholder for pipelines whose shaders did not convert",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a graphics pipeline whose vertex or pixel shader did not convert is returned "
                        "to the game as a placeholder whose draws are skipped, instead of a failure. Horizon Zero "
                        "Dawn stopped with an \"Error\" box when its settings menu got such a failure."},
    # madeira-bcd: Horizon Zero Dawn's 23,045 libraries (build 480, 2026-10-09 20:28).
    "pso-lazy-libs": {"category": "Direct3D 12", "title": "Shader libraries only for pipelines in use",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a pipeline built at its first draw (or dispatch) lets its converted Metal "
                        "libraries go once the game has created it, and reads them back from the shader cache at "
                        "that first draw. Horizon Zero Dawn creates ~52,000 pipelines in its menu and draws a few "
                        "thousand; their libraries held hundreds of MB until iOS closed the game. Needs the shader "
                        "cache (on by default); with pso-warm, a library stays until its warm-up compile is done."},
    # madeira-bcd: Horizon Zero Dawn's corrupted first gameplay frames (build 480, 2026-10-09 20:37).
    "clear-rects": {"category": "Direct3D 12", "title": "Clear only the rectangles a game asks for",
                "kind": "bool", "default": "0",
                "note": "Default off: a render-target or depth-stencil clear with rectangles clears the whole view, as "
                        "before. 1: only the rectangles are cleared, in a small pass of their own (as DXMT's D3D11 "
                        "ClearView does); a rectangle that covers the view still clears it the fast way. Horizon Zero "
                        "Dawn passes rectangles from its first gameplay frames."},
    # madeira-bcd: render-pass memory traffic (Horizon Zero Dawn ~1.9 GB a frame through attachments, build 493).
    "clear-defer": {"category": "Direct3D 12", "title": "Clears wait for the pass that draws to their target",
                "kind": "bool", "default": "1",
                "note": "On by default. A whole render-target or depth-stencil clear becomes the clear the next "
                        "render pass that draws to that target starts with: a clear no longer ends the pass in "
                        "progress unless it is one of that pass's own targets, and needs no pass of its own (which "
                        "wrote the whole target to memory and read it back later). A barrier or copy that names the "
                        "cleared texture, or a pass or clear that uses it through another view, applies the clear "
                        "first, so nothing sees it uncleared. 0: every clear ends "
                        "the open pass and goes before the next pass on its own, as before. Read once per game start."},
    "rp-carry": {"category": "Direct3D 12", "title": "Experiment: render passes go on into the next command list",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: when a command list ends inside a render pass and the next list of the same "
                        "submission draws to the same targets first, with only state between the two draws, the pass "
                        "stays open: its targets are not written to memory and read back. Horizon Zero Dawn records "
                        "its depth and G-buffer passes in ~20 lists (0.3-0.6 GB a frame of such writes and reads), "
                        "GTA V Enhanced its G-buffer in ~12. Opt-in: the second list's draws no longer wait for the "
                        "whole first pass, an ordering Direct3D 12 does not promise but a game might rely on. Read "
                        "once per game start; [perf] gpu-traffic lines show what it saves."},
    "rp-discard": {"category": "Direct3D 12", "title": "Experiment: no load after, no store before DiscardResource",
                "kind": "bool", "default": "0", "sources": ["madeira-d3d12/src/pe/madeira_d3d12.c"],
                "note": "Default off. 1: after a game discards a whole render target or depth buffer "
                        "(DiscardResource), the next render pass that draws to it does not read its old contents "
                        "from memory, and a pass whose target is discarded (or cleared whole) next, before any other "
                        "use in the same submission, does not write it back -- as tile-based GPUs do on Windows. "
                        "Opt-in: a game that still reads what it discarded (desktop GPUs ignore discards) would show "
                        "garbage there. Read once per game start; [perf] gpu-traffic lines show the bytes."},
    "f6-rar": {"category": "Direct3D 12", "title": "Experiment: fence-chain 6 ignores read-to-read barriers",
                "kind": "bool", "default": "0",
                "note": "Default off; only with fence-chain = 6. 1: a ResourceBarrier whose every transition goes "
                        "from read states to read states (or is the first half of a split barrier) no longer makes "
                        "the next GPU pass wait for all earlier ones, and no longer ends an overlapping render pass "
                        "(which writes its targets to memory and reads them back). Direct3D 12 orders nothing at "
                        "such a barrier; a game that relied on it anyway would show flicker. Read once per game "
                        "start; [perf] f6-rar lines count them."},
    "skin-check": {"category": "Direct3D 12", "title": "Diagnostic: check meshes skinned on the GPU",
                "kind": "int", "default": "0",
                "note": "Default 0 (off). N: windows of N frames (1 = 8) log every draw that reads a vertex buffer a "
                        "compute shader wrote, the dispatches that wrote it with every binding, a summary of up to "
                        "32 KB of each such stream copied just before the draw, and the shaders' bytecode. For "
                        "characters drawn with missing faces or spikes (Horizon Zero Dawn); costs time in those frames."},
    "skin-check-every": {"category": "Direct3D 12", "title": "Diagnostic: presents between skin-check windows",
                "kind": "int", "default": "300",
                "note": "With skin-check on: a window starts this many presents after the previous one began "
                        "(at least 30); the first starts 60 presents after the first such draw."},
    "skin-check-capture": {"category": "Direct3D 12", "title": "Diagnostic: skin-check copies the streams",
                "kind": "bool", "default": "1",
                "note": "On by default with skin-check. 0: log only, with no GPU copies, which add a copy between "
                        "the skinning dispatches and the draw (to compare what the frames look like)."},
    "view-census": {"category": "Direct3D 12", "title": "Diagnostic: report buffer views that fall back",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: typed buffer views that cannot become a Metal texture buffer (the shader then "
                        "sees no data), views cut short at the end of their resource, and views or constant buffer "
                        "views past their resource are counted and named in the log, with Metal's minimum alignment "
                        "for each pixel format typed views use. Changes nothing else."},
    "skin-check-trace": {"category": "Direct3D 12", "title": "Diagnostic: skin-check traces whole frames",
                "kind": "bool", "default": "0",
                "note": "Default off. 1, with skin-check on: the first frame of the first two windows logs every draw "
                        "in one line (shaders, counts, streams, input layout); a pipeline with integer vertex inputs "
                        "(a mesh skinned in its vertex shader) also gets its vertex-stage bindings, copies of its "
                        "CPU-written inputs and first vertices, and its vertex shader's bytecode (32 such draws)."},
    "skin-dump": {"category": "Direct3D 12", "title": "Diagnostic: skin-check dumps the skinning data",
                "kind": "bool", "default": "0",
                "note": "Default off. 1, with skin-check on: in the first window's first two frames the compute "
                        "shaders that skin a mesh have their inputs and the stream they wrote copied whole (up to 256 KB "
                        "each) and logged as base64 (4 MB at most), so the skinning can be recomputed on a PC. Uses a "
                        "24 MB capture buffer."},
    "typed-view-align": {"category": "Direct3D 12", "title": "Typed buffer view alignment",
                "kind": "int", "default": "0",
                "note": "Default 0 (64 bytes, as before). 16 or 256: a typed buffer view's texture starts at that "
                        "boundary, never below Metal's minimum for its format (logged once per format); 16 is what "
                        "Apple's converter documents, so a float4 view has no padding elements. 4: every view's texture "
                        "starts exactly at its first element, for the element sizes a GPU probe at the first view shows "
                        "read right (logged); the others start at 16. A view Metal refuses there is made at 16, then 64. "
                        "Read once per game start."},
    "typed-view-shadow": {"category": "Direct3D 12", "title": "Aligned copies of offset typed views",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a typed shader-resource view of UPLOAD memory whose first element is not on a "
                        "16-byte boundary reads a 16-byte-aligned copy of its bytes, made when the view is made and "
                        "refreshed at every ExecuteCommandLists (the GPU rounds a texture buffer's start down to 16 bytes "
                        "and the shader converter ignores the element offset). view-census counts them. Read once per "
                        "game start."},
    "vis-trace": {"category": "Direct3D 12", "title": "Diagnostic: per-frame draws and culling readback",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: one log line per present (the HUD's frame number): draws, depth-only and "
                        "3+-target draws, indices, dispatches, depth-pyramid readback copies, new offset typed views, and "
                        "Queue::Wait calls (how many passed before the awaited batch was committed); and every value of the "
                        "22x10, 11x5 and 5x2 mips of the pyramid a game culls with, as the GPU wrote them. The GPU also "
                        "copies each of those mips into Madeira's own memory, and a mip whose readback memory holds "
                        "something else is flagged (an earlier frame's values: STALE). Read once per game start."},
    "readback-far": {"category": "Direct3D 12", "title": "Experiment: empty culling readback",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a readback of a depth pyramid (an R32_FLOAT mip of 1 or more of a texture with 4+ "
                        "mips, up to 64x64) is not copied; the CPU fills it with 4096, so a game that culls on the CPU "
                        "against it culls nothing (everything is drawn: slower). A test, not a fix. Read once per game "
                        "start."},
    "static-cbv": {"category": "Direct3D 12", "title": "Constant buffers as the draw was recorded",
                "kind": "int", "default": "0",
                "note": "Default off: the GPU reads every descriptor of a table when it runs. 1: a descriptor table's "
                        "single constant-buffer ranges are read when each draw or dispatch is recorded, as NVIDIA's "
                        "driver and vkd3d-proton do; a game that rewrites one after recording the draw no longer makes "
                        "that draw use another object's constants. Ranges marked VOLATILE stay as before. 2: VOLATILE "
                        "ones too (vkd3d-proton's force_static_cbv). 3: only count the rewrites ([static-cbv] lines). "
                        "Read once per game start."},
    "readback-swap": {"category": "Direct3D 12", "title": "D3D12 readback buffers on file-backed memory",
                "kind": "bool", "default": "1",
                "note": "Default on: like upload buffers (upload-swap), READBACK buffers of 8 MB or more live on "
                        "file-backed storage, off the memory footprint. 0: READBACK buffers get Metal's own memory "
                        "(Horizon Zero Dawn: two 32 MB buffers), so what the GPU writes into them reaches the CPU "
                        "without the file tier between; upload buffers stay where upload-swap puts them. Read once per "
                        "game start."},
    # madeira-bcd: A/B switches for the Sony ports' corrupted meshes (Horizon Zero Dawn, Ghost of Tsushima).
    "d3d12-wave-ops": {"category": "Direct3D 12", "title": "Report wave operations",
                "kind": "bool", "default": "1",
                "note": "On by default. 0: OPTIONS1 reports WaveOps FALSE, so a game with a fallback picks shaders "
                        "without wave intrinsics (an A/B for the shader converter's wave code; Horizon Zero Dawn reads "
                        "it). Read once per game start."},
    "d3d12-binding-tier": {"category": "Direct3D 12", "title": "Reported resource binding tier",
                "kind": "int", "default": "2",
                "note": "Default 2. 3: OPTIONS reports resource binding tier 3, as Apple's D3DMetal and vkd3d-proton do; "
                        "a game can take another binding path for it. Anything else keeps tier 2. Read once per game "
                        "start."},
    "d3d12-raw-typed-views": {"category": "Direct3D 12", "title": "Raw buffer views readable as typed",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: raw and structured buffer views also carry a texture-buffer view (R32, or "
                        "RG32/RGBA32 for a structured SRV whose stride allows it), as native drivers and vkd3d-proton "
                        "do, so a shader that reads one as Buffer<T> gets the data instead of zeros (vertices at the "
                        "origin). Costs one Metal texture object per such view."},
    "msc-fail-memo": {"category": "Direct3D 12", "title": "Remember refused shaders for the session",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a shader the converter refused is not converted again for the next pipeline "
                        "that uses it (same bytecode, root signature and options) until the game exits. Horizon Zero "
                        "Dawn converted each refused shader ~6 times, ~30,000 conversions in its first minutes."},
    "ring-share": {"category": "Direct3D 12", "title": "Share argument buffers between command lists",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a command list gives the argument-buffer chunks its replay wrote back as "
                        "soon as the GPU is done with them, instead of keeping them until it is recorded again; "
                        "all lists then share one pool. Red Dead Redemption 2 kept 1.5 GB of them (half of its "
                        "Metal memory) with the switch off."},
    # madeira-bcd: winemetal reads it (dxmt, the null-fragment change of this wave).
    "gs-null-fragment": {"category": "Direct3D 12", "title": "Empty fragment function for pipelines without a pixel shader",
                "kind": "bool", "default": "1",
                "note": "Default on. Metal aborts on a mesh pipeline (geometry shader or tessellation emulation) "
                        "with rasterization on and no fragment function, while D3D allows a pipeline with no pixel "
                        "shader. On: such a pipeline gets an empty fragment function and writes no render target, "
                        "as in D3D; depth and stencil work as before. Horizon Zero Dawn's pipeline thread died "
                        "without it and the game stopped after its first frame. 0: such a pipeline is refused "
                        "instead (the geometry shader is dropped). Pipelines with a pixel shader are not touched. "
                        "Read once per session."},
    "env.MADEIRA_BAND_CENSUS": {"category": "Debugging / logs", "title": "Log the 64 GB address band by piece",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: about once a minute and when a large reserve fails, [band] lines say what "
                        "each piece of [0x7000000000, 0x8000000000) uses (Social Club's pools and metadata, the "
                        "furniture, the V8 and Oilpan cages, the FEX arena), the largest free gap, and whether Red "
                        "Dead Redemption 2's 8960 MB reserve fits; 64 censuses at most. Logging only, changes no "
                        "placement; read at session start."},
    "env.MADEIRA_RUN_LEDGER": {"category": "Debugging / logs", "title": "Keep a one-line history of game runs", "kind": "bool", "default": "1",
                "note": "One line per game launch (game, build, result, length) kept in a small file for Get Help and shared logs. 0 stops keeping it. Read at app start."},
    "env.MADEIRA_QUIT_UPLOAD_END": {"category": "Debugging / logs", "title": "Count Upload saves and close as a normal end", "kind": "bool", "default": "1",
                "note": "After Upload saves and close, the next start no longer says the game stopped or offers Get Help. 0: it is reported like a crash, as before."},
    "env.MADEIRA_KEEP_LASTGOOD": {"category": "Debugging / logs", "title": "Keep the last good and last failed log per game", "kind": "bool", "default": "1",
                "note": "Saves the log of each game's last run that worked and last run that failed, so Get Help can show both. 0 stops saving them."},
    "env.MADEIRA_LOG_SETTINGS": {"category": "Debugging / logs", "title": "Put the game's settings in the log summary", "kind": "bool", "default": "1",
                "note": "Adds the game's settings to the top of its run in the log. 0 leaves them out."},
    "env.MADEIRA_LOG_LASTRUN": {"category": "Debugging / logs", "title": "Add the last run to Get Help reports", "kind": "bool", "default": "1",
                "note": "Adds the game's previous run to a Get Help report and shared log. 0 leaves it out."},
    "env.MADEIRA_LAST_END": {"category": "Debugging / logs", "title": "Say how the last run ended in Get Help", "kind": "bool", "default": "1",
                "note": "When Madeira closed while a game ran, the next start keeps how it ended (iOS in the background, iOS's memory limit, a crash, iOS's watchdog, the player) and the next Get Help report about that game says it. 0 leaves it out."},
    "env.MADEIRA_REPORT_CRASH_BLOCK": {"category": "Debugging / logs", "title": "Keep the crash report block in Get Help", "kind": "bool", "default": "1",
                "note": "Keeps Wine's [crash-report] block, line for line, in Get Help reports and shared logs. 0 treats it like any other lines."},
    "env.MADEIRA_SHOWN_STEP_DIRECT": {"category": "Debugging / logs", "title": "Record the game-shown step directly", "kind": "bool", "default": "1",
                "note": "Writes the game shown step into the run summary when a frame or the game's window made the screen go, instead of only reading it back from the log. 0 goes back to the log read alone."},
    # (remote-recs) app/Madeira/RemoteRecs.swift.
    "env.MADEIRA_REMOTE_RECS": {"category": "App & front end", "title": "Game lists from the Madeira server", "kind": "bool", "default": "1",
                "note": "A newer recommended list for a game, signed by Madeira and downloaded without a new app version, replaces the built-in list in configs nobody changed. A line you wrote always wins. 0 turns it off. Read at app start."},
    "env.MADEIRA_JIT_PORT_PROBE": {"category": "App & front end", "title": "Tell a silent device from a VPN problem", "kind": "bool", "default": "1",
                "note": "When Enable JIT fails with LocalDevVPN on and the device answering on its pairing port, Madeira asks the JIT port too (0.4 s) and, if it is silent, says so instead of blaming LocalDevVPN. 0 keeps the old message."},
    # (jit-reflector) app/Madeira/JITNetwork.swift, build/rppairing-ios/src/lib.rs.
    "env.MADEIRA_JIT_REFLECTOR": {"category": "App & front end", "title": "External JIT reflector (e.g. Tailscale)", "kind": "bool", "default": "0",
                "note": "Off by default. 1 allows a non-LocalDevVPN VPN tunnel routing 10.7.0.1 to be used as a JIT reflector, only after cryptographic Remote Pairing verification against this device's Keychain pairing file succeeds. Never accepts an arbitrary VPN, IP prefix, or bare TCP connect alone."},
    "env.MADEIRA_EC_HOOK_TRACE": {"category": "Debugging / logs", "title": "Log code patches the emulated copy misses",
                "kind": "bool", "default": "0",
                "note": "Default off, logging only. 1 compares executable PE sections and their pool copies before "
                        "sync, including x64 entry thunks. Separate budgets preserve later graphics-jump records "
                        "after native startup rewrites. A difference alone does not prove an inline hook."},
    # Upstream's switch (build/ntdll-unix/signal_arm64_ios.c); this wave's ntdll change adds
    # mode 2, which every game list sets.
    "env.MADEIRA_CTX_CPU_AREA": {"category": "Exceptions & threads", "title": "Cross-thread GetThreadContext from the x64 snapshot",
                "kind": "choice", "default": "",
                "choices": [("", "Off (default)"), ("1", "Control registers"), ("2", "Control and integer registers")],
                "note": "Another thread's GetThreadContext when the server has no control registers for it. Unset or "
                        "0 (default): off; the answer is the server's registers. 1 (upstream's opt-in): the control "
                        "registers (Pc/Sp/Fp/Lr) from the thread's last exit from emulated code. 2: also the integer "
                        "registers the caller asked for, and Cpsr 0, from the same snapshot; madeira-bcd's default "
                        "behaviour, which every game list sets (Ghost of Tsushima's loading screen froze without it). "
                        "The snapshot is where the thread last left emulated code, not where it is now: a context "
                        "written back moves the thread back there."},
    "env.MADEIRA_X64_GRAPHICS_ENTRY": {"category": "Direct3D 12", "title": "Patchable x64 graphics method entries",
                "kind": "bool", "default": "0",
                "note": "Default off. 1 exposes typed x64 ARM64EC entries for swapchain Present/Present1, "
                        "ResizeBuffers/ResizeBuffers1 and queue ExecuteCommandLists/GetTimestampFrequency/GetClockCalibration/GetDesc/Signal/Wait. "
                        "With a DXMT dxgi that has the x64 entries, "
                        "also selects the factory's patchable MakeWindowAssociation and swapchain-creation entries. "
                        "The x64 entries use the loader's PE addresses so code patches and nearby allocations agree. "
                        "Existing native implementations remain behind the entries. Restart the game session."},
    "env.MADEIRA_POOL_LOW_IMAGES": {"category": "Memory & JIT pool", "title": "Small images in spare code-buffer space",
                "kind": "bool", "default": "0",
                "note": "Default off. If the normal JIT image allocation fails, copies up to 16 MB may use "
                        "unallocated region C, preserving 4 MB for code buffers. Requires pool-low; 64-bit "
                        "processes only. Does not shrink live buffers or the pool-low-margin."},
    "env.MADEIRA_IMAGE_PATCH_TRACE": {"category": "Debugging / logs", "title": "DLL code patch trace", "kind": "choice", "default": "0",
                "choices": [("0", "Off"), ("1", "Short patches (1-16 bytes, 64 lines)"), ("2", "Wide (up to 4096 bytes, 160 lines)"), ("3", "Wide, also read-write protects")],
                "note": "1 logs up to 64 successful 1–16 byte executable-image protection requests and their PE/pool bytes. "
                        "2 (image-patch-wide) also logs ranges up to 4096 bytes, up to 160 lines, comparing the first 16 bytes. "
                        "3 (image-patch-wide-2) is 2 plus read-write and read-only protects without execute rights (data/IAT patching). "
                        "Read-only, owner-aware diagnostics; does not alter hooks or code."},
    "env.MADEIRA_MOUSE_ROUTING": {"title": "Mouse routing and pointer-lock fixes",
        "note": "Default on. 0 restores the previous desktop cursor routing, mouse button callbacks, surface-touch handling and key-window-only pointer lock. Keyboard input and manual Ctrl+Alt+P remain available. Fully restart Madeira after changing this switch."},
    "donor-pool-mb": {"category": "Memory & JIT pool", "title": "Donor pool size", "kind": "choice",
                "note": "ml1150: RAM for the swap tier that is not counted against Madeira's limit, donated by the MadeiraMemoryHost extension (512 MB regions, created untouched, handed over, then the extension exits). With swap-mb it is the swap tier's first stage, taken before the swap file; without swap-mb it is the only stage (ml2200 donor-only, madeira.cfg donor-only = 0 turns that off) and what it cannot cover stays normal app memory. Taken while free RAM stays above MADEIRA_DONOR_POOL_MARGIN_MB and iOS reports no memory pressure. Off by default; read at launch.",
                "choices": [("", "Off"), ("2048", "2 GB"), ("4096", "4 GB"), ("6144", "6 GB")]},
    "donor-only": {"category": "Memory & JIT pool", "title": "Donor pool without a swap file", "kind": "bool", "default": "1",
                "note": "ml2200: on (the default), donor-pool-mb set and swap-mb unset start the swap tier with the donor pool as its only "
                        "stage: no swap file is made, and memory the pool cannot cover stays normal app memory (iOS compresses it "
                        "inside the app's limit). 0: without swap-mb the donor pool is not started, as before. Read at launch."},
    # From domainus's Madeira fork.
    "env.MADEIRA_BC_NEON": {"category": "Direct3D 9/10/11 (DXMT)", "title": "Decode compressed textures a block at a time",
                "kind": "bool", "default": "1", "sources": ["dxmt/src/dxmt/dxmt_bcn.cpp"],
                "note": "On (default): on a GPU without BC textures (iPhones before the A17 Pro) they are unpacked with "
                        "vector instructions, to the same bytes. 0: one texel at a time, as before. Direct3D 9 to 12."},
    "env.MADEIRA_REPLY_OWN_WRITABLE": {"category": "Memory & JIT pool", "title": "Server replies: a writable page is written in place", "kind": "bool", "default": "1",
                "note": "ml2230: on (default): a server reply whose buffer lies in the JIT pool's address range but on a page that is writable at its own address (a page the pool gave up, which the system reused for a thread stack) is stored there, not through the pool's RW alias, which has no mapping for it. Before, a child process could die in its first reply (log 111: rpcss.exe, and the Steam client waited for it forever). 0: the pool's address range alone decides, as before."},
    "env.MADEIRA_CEF_VERBOSE": {"category": "Steam & Dock", "title": "Steam web helper: verbose CEF log", "kind": "bool", "default": "1",
                "note": "ml2230: on (default): steamwebhelper.exe gets --enable-logging=file --v=1 --log-severity=verbose, CEF's verbose file log. 0 (the Steam Big Picture list): Steam's own log level, which saves the UI threads the writes."},
    "env.MADEIRA_BIG_PICTURE_GPU": {"category": "Steam & Dock", "title": "Big Picture: draw the UI with the GPU", "kind": "bool", "default": "0",
                "note": "ml2230: 1 starts steam.exe without -cef-disable-gpu, so the web helper may draw with Chromium's ANGLE on the 32-bit D3D11 (DXMT) instead of the CPU. Off by default (software drawing, as before); a test switch."},
    "env.MADEIRA_BIG_PICTURE_LIBRARIES": {"category": "Steam & Dock", "title": "Big Picture: list Madeira's Steam games", "kind": "bool", "default": "1",
                "note": "ml2230: on (default): before each Big Picture start, Big Picture's libraryfolders.vdf (config/ and steamapps/) gets Madeira's Steam library (the Dock client's folder) and the libraries on connected drives, beside the client's own entries, so the games Madeira installed show as installed. 0: the files are left alone."},
    "env.MADEIRA_SUBFLOOR_HIGH": {"category": "Memory & JIT pool", "title": "Images based just above 4 GB run through a window", "kind": "bool", "default": "1",
                "note": "ml2240: on (default): a 64-bit exe or DLL without relocations whose base lies between 4 GB and the start of the app's address space (an old x64 linker's default 0x100000000, which iOS never maps) is mapped elsewhere, its header names the real base, and its own preferred-base addresses are served by the fault handler and FEX, as below 4 GB. The range is used only when a fixed allocation at its first and last page is refused as outside the map. Before, such an image failed to start (c0000018; log 115: the DirectX redistributable's x64 installer helper, so a game's first-run install script stopped). 0: the 4 GB limit, as before."},
    "env.MADEIRA_BIG_PICTURE_DOCK_LIBRARIES": {"category": "Steam & Dock", "title": "Big Picture: every library Madeira lists", "kind": "bool", "default": "1",
                "note": "ml2240: on (default): Big Picture's libraryfolders.vdf gets every library Madeira's Steam list reads: the Dock client's folder, the other C: libraries its libraryfolders.vdf names and the external drives' libraries. The log names each library with its number of install records. 0: only the Dock client's folder and the external drives (ml2230)."},
    "env.MADEIRA_SRW_HANG_DIAG_S": {"category": "Exceptions & threads", "title": "Diagnostic: 32-bit SRW-lock hangs", "kind": "int", "default": "30",
                "note": "ml2250: a 32-bit thread that has waited this many seconds without a timeout for an SRW lock held by shared owners has every 32-bit thread of its process logged once ([srw-hang]: x86 registers, EBP chain, module-resolved stack words), so the holders are named. Logs 116-119: Steam's 32-bit web helper stopped at start that way. 0: off."},
    "env.MADEIRA_SRW_HANG_KILL_S": {"category": "Exceptions & threads", "title": "End a process stuck on an SRW lock", "kind": "int", "default": "",
                "note": "ml2250: unset (default): never. N: once a 32-bit thread has waited N seconds for an SRW lock as above, the wineserver ends its process, as TerminateProcess from another process would, so a parent that restarts its helper gets a new one (Steam restarts its web helper). At most 3 per app run. The Steam Big Picture list sets 40."},
    "env.MADEIRA_NULL_CALL_TRACE": {"category": "x86 emulation (FEX)", "title": "FEX: log what jumped to address 0", "kind": "bool", "default": "1",
                "note": "[null-call] (LOG ONLY): when an x64 program jumps to guest address 0, log the stack top, the bytes of the call before it and the registers (first 4 per process). Nothing else changes. 0: no log. Also off when env.MADEIRA_LOW_RIP_FAULT = 0."},
    "env.MADEIRA_KB_STUBS": {"category": "Wine core", "title": 'Wine: export 497 kernelbase stub functions', "kind": 'bool', "default": '0',
                "note": "[kb-stubs]: off by default: the 497 kernelbase.dll functions Windows has and this port lacks stay hidden from the export name table. 1: they are exported by name and a call to one logs 'unimplemented function kernelbase.dll.<name>' (for a game whose anti-tamper walks every kernelbase export, such as Black Ops III). Put it in that game's own config. Read at process start."},
    "env.MADEIRA_MF_SYSMEM_FALLBACK": {"category": "Wine core", "title": 'Media Foundation: memory buffers when the video texture cannot be made', "kind": 'bool', "default": '1',
                "note": "[mf-sysmem]: on (default): when the graphics layer cannot make a video texture for a Media Foundation sample pool (NV12 on DXMT, Resident Evil Village's intro video), the pool uses memory buffers instead of failing. 0: the old failure. Log lines start with [mf-sysmem]."},
    "env.MADEIRA_MF_READER_LOG": {"category": "Wine core", "title": 'Media Foundation: log why a source reader fails', "kind": 'bool', "default": '1',
                "note": "[mf-reader] (LOG ONLY): log each failed step of making a source reader with the stream's name and content type, first 32 lines per process. 0: no log."},
    "env.MADEIRA_GUEST_MACHINE_X64": {"category": "Wine core", "title": 'Wine: tell x86/x64 programs the PC is x64', "kind": 'bool', "default": '0',
                "note": "[guest-machine-x64]: off by default. 1: an x86 or x64 program that asks for the native machine (IsWow64Process2, PROCESSOR_ARCHITEW6432) is told AMD64 instead of ARM64. 0: the host's real answer. ARM64 programs and the Windows installer keep the real answer. On by itself for a game with a Godot 4.7 or newer pack, which refuses OpenGL on an ARM64 PC (godot-gl-machine); a line here wins."},
    "env.MADEIRA_KI_LEGACY_FRAME": {"category": "Wine core", "title": 'Wine: old exception frame for hooked KiUserExceptionDispatcher', "kind": 'text', "default": '',
                "note": "[ki-legacy-frame]: unset: an x64 program that hooks KiUserExceptionDispatcher (Overwatch's loader) gets the old, smaller frame layout. 2: keep the new frame and only drop CONTEXT_XSTATE. 0: off, the Wine 11 frame."},
    "env.MADEIRA_ZINK_INT_ATTRIBS": {"category": "Windows, display & input", "title": "OpenGL on Zink: integer vertex inputs", "kind": "bool", "default": "1",
                "note": "[zink-madeira]: on (default, MoltenVK only): a vertex shader input declared int or uint that is fed from a float, normalized or scaled vertex format gets the same-size integer format, because Metal refuses such a pipeline and Zink then skips the draws (Vintage Story). 0: the old formats. 1 also turns it on for other Vulkan drivers."},
    "env.MADEIRA_ZINK_UNSYNC_UPLOAD": {"category": "Windows, display & input", "title": "OpenGL on Zink: upload textures on the game's thread", "kind": "bool", "default": "1",
                "note": "[zink-unsync-upload]: on (default): a new OpenGL texture is uploaded on the game's own thread, as in stock Mesa. 0: it goes through the driver's thread, so an upload can't land in a batch that is already closed and leave the texture with another texture's pixels (Project Zomboid's list uses it for its garbled small text)."},
    "env.MADEIRA_NULL_CALL_DUMP": {"category": "x86 emulation (FEX)", "title": "FEX: dump code and stack around a jump to address 0", "kind": "bool", "default": "1",
                "note": "[null-dump] (LOG ONLY): once per process, when an x64 program jumps to guest address 0, hex-dump the code before the return address and the stack top (about 300 log lines). Nothing else changes. 0: no dump. Needs env.MADEIRA_NULL_CALL_TRACE on."},
    "env.MADEIRA_CCALL_PEEK_FIXUP": {"category": "Wine core", "title": "Wine: survive a protected x64 call target", "kind": "bool", "default": "1",
                "note": "[ccall-peek]: on (default): when the call check reads the first bytes of an x64 call target that the program keeps unreadable (Overwatch's encrypted code), the fault no longer ends the program: the emulator runs the target and the program gets its normal x64 fault. 0: the old crash."},
    "env.MADEIRA_KB_NTCS": {"category": "Wine core", "title": "Wine: kernelbase NtCreateSection export", "kind": "bool", "default": "1",
                "note": "[kb-ntcs]: only matters with env.MADEIRA_KB_STUBS = 1: kernelbase.dll then also exports a working NtCreateSection that calls ntdll's (for Black Ops III's anti-tamper export walk). 0: hide that one export even with MADEIRA_KB_STUBS on."},
    "env.MADEIRA_FFS_PEEK_FIXUP": {"category": "x86 emulation (FEX)", "title": "FEX: survive a protected x64 call target", "kind": "bool", "default": "1",
                "note": "[ffs-peek]: on (default): when the call shortcut reads the first bytes of an x64 call target that the program keeps unreadable (Overwatch's encrypted code) and that read faults, FEX falls back to normal emulation so the program gets its normal x64 fault. 0: the old crash. Works together with env.MADEIRA_CCALL_PEEK_FIXUP."},
    "env.MADEIRA_WILD_EXEC_PROBE": {"category": "Wine core", "title": "Wine: log a jump into unknown memory", "kind": "bool", "default": "1",
                "note": "[wild-exec] (LOG ONLY): when an x64 program's execute fault lands outside every loaded module, log the guest registers and the top of the stack, the first few times. Nothing else changes. 0: no log."},
    "env.MADEIRA_WILD_EXEC_DUMP": {"category": "Wine core", "title": "Wine: dump memory around a jump into unknown memory", "kind": "text", "default": "",
                "note": "[wild-exec] (LOG ONLY, optional): with env.MADEIRA_WILD_EXEC_PROBE on, also dump the stack and code around the unknown address when an x64 program's execute fault lands outside every module. Unset: no dump. Used to find where a protected game jumps to."},
    "env.MADEIRA_BLOCK_RING_AT": {"category": "x86 emulation (FEX)", "title": "FEX: dump the block ring at one program address", "kind": "text", "default": "",
                "note": "[block-ring] (LOG ONLY): a hex offset into the main program. The first time FEX compiles the block at that address, it logs the thread's whole block ring once. Needs BLOCK_RING=1. Unset: off."},
    "env.MADEIRA_FLIGHT_CHANNELS": {"category": "Wine core", "title": "Flight recorder: channels", "kind": "text", "default": "",
                "note": "env.MADEIRA_FLIGHT_CHANNELS = trace+seh,trace+module: the Wine debug channels the flight recorder keeps in its ring instead of the default set (only trace+name and warn+name entries). The ring's last 60 s are copied into the log when a game run ends. Read once per Madeira launch."},
    "env.MADEIRA_FLIGHT_MB": {"category": "Wine core", "title": "Flight recorder: ring size (MB)", "kind": "text", "default": "8",
                "note": "env.MADEIRA_FLIGHT_MB = 16: the flight recorder's ring file size in MB, 1 to 64. Default 8 MB (16384 slots of 512 bytes)."},
    "env.MADEIRA_DXGI_COMPOSITION": {"category": "Direct3D 12", "title": "DXGI: swap chains for composition", "kind": "bool", "default": "1",
                "note": "[dxgi-composition]: on (default): CreateSwapChainForComposition (what Godot 4.5 games such as Slay the Spire 2 call) makes the swap chain on the program's largest visible window instead of failing with 'Not implemented'. 0: the old failure (black screen)."},
    "env.MADEIRA_DCOMP_PASSTHROUGH": {"category": "Direct3D 12", "title": "DirectComposition: pass-through device", "kind": "bool", "default": "1",
                "note": "[dcomp-passthrough]: on (default): DCompositionCreateDevice returns a device whose targets, visuals and Commit succeed without drawing anything, so a game that needs it only to attach its swap chain can start (Godot 4.5). Surfaces, transforms and animations still return not implemented. 0: the old not-implemented stub."},
    "env.MADEIRA_ARM64X_HOTPATCH_THUNKS": {"category": "Wine core", "title": "Wine: hotpatch prologue on x64 export thunks", "kind": "bool", "default": "0",
                "note": "[hotpatch-thunks]: off by default. 1: when a program loads a DLL, the loader rewrites bare ff25 x64 export forwarders in memory to lea rsp,[rsp] plus jmp, keeping the same slot, so a hook that patches the first bytes of an export finds a proper prologue. Needed by some protected games. The log line names how many thunks were changed."},
    "env.MADEIRA_WIN32U_ATTACH_FIRST": {"category": "Wine core", "title": "Wine: start win32u.dll before other DLLs", "kind": "bool", "default": "1",
                "note": "[win32u-first]: on (default): the loader starts win32u.dll (whose start-up sets the system-call dispatcher) before the DLL that imports it, so an early call from a game DLL no longer jumps to an empty slot (Satisfactory crashed at start). 0: the old order."},
    "env.MADEIRA_SUBPAGE_SWEEP": {"category": "Wine core", "title": "Wine: 4 KB pages inside 16 KB host pages", "kind": "bool", "default": "1",
                "note": "[subpage-sweep]: on (default): a program that keeps some 4 KB pages unreadable inside one 16 KB host page (Overwatch's protected code) no longer takes the host's wider rule: the emulator checks each 4 KB page itself. 0: the old handling."},
    "env.MADEIRA_BLOCK_RING_FIRST": {"category": "x86 emulation (FEX)", "title": "FEX: record each block in the ring only the first time it runs", "kind": "bool", "default": "0",
                "note": "[block-ring] (LOG ONLY): 1: the block ring (needs BLOCK_RING=1) records a translated block only the first time it runs in the process, so its 4096 entries span the distinct code path instead of being filled by one hot loop (Black Ops III: one API name-hash walk alone is about 3500 entries). When the table of 2 million blocks is full, blocks are recorded every time as before. Read once per process. 0 / unset: record every time."},
    "env.MADEIRA_TOKEN_SECATTR": {"category": "Wine core (ntdll)", "title": "Wine: answer TokenSecurityAttributes with an empty set", "kind": "bool", "default": "0",
                "note": "[token-secattr]: 1: a program that asks for a token's security attributes gets an empty set (what a token with none returns) instead of STATUS_NOT_IMPLEMENTED; the log says [token-secattr] once. 0 / unset (default): the old answer."},
    "env.MADEIRA_DOCK_REGISTRY_CREATE": {"category": "Steam & Dock", "title": "Dock: create Steam's discovery keys when they are missing", "kind": "bool", "default": "1",
                "note": "dock-registry-create: on (default): if Steam's ActiveProcess key (current user) or Steam key (machine, 32-bit view) cannot be opened, the Dock host waits 1 s, tries once more, and creates the key if it is still missing (log: launch-registry-created), instead of ending the launch with code 42. 0: open only, as before."},
    "env.MADEIRA_WOW64_PRIVATE_DATA": {"category": "Wine core", "title": "Wine: 32-bit programs keep their button and edit-box state", "kind": "bool", "default": "1",
                "note": "[wow64-private-data]: on (default): a 32-bit program's built-in buttons, static text, edit boxes, list boxes and combo boxes keep their state through a pointer that is now converted for the 64-bit side (the Fallout: New Vegas launcher crashed in a loop creating its first button). 0: the old unconverted pointer."},
    "env.MADEIRA_PAD_ARRIVAL": {"category": "Controllers", "title": "Tell games when a controller connects or leaves", "kind": "bool", "default": "1",
                "note": "pad-arrival: on (default): when a Madeira controller connects or goes, the Windows device-notification service tells the programs that listen for device changes (games that wait for a pad to arrive). 0: no message, as before."},
    "env.MADEIRA_EXC_RING": {"category": "Wine core (ntdll)", "title": "Wine: log the last unusual exceptions when a program quits", "kind": "bool", "default": "1",
                "note": "[exc-ring] (LOG ONLY): on (default): the 64-bit ntdll keeps the last 128 unusual exceptions a program raised and prints them when it quits (Overwatch). 0: no ring, no print."},
    "env.MADEIRA_X64_NTDLL_KEEP_NAME": {"category": "Wine core (ntdll)", "title": "Wine: keep ntdll's name for the 64-bit x86 ntdll file", "kind": "bool", "default": "1",
                "note": "[x64-ntdll-file]: on (default): a 64-bit x86 program that asks for the file name of the ntdll it was given (Black Ops III) gets the name ntdll.dll back instead of the host's own file name. 0: the old answer."},
    "env.MADEIRA_EC_RAW_IMAGE_METADATA": {"category": "Wine core (ntdll)", "title": "Wine: fill in the 64-bit x86 image data of a second copy of a DLL", "kind": "bool", "default": "1",
                "note": "[ec-raw-image-metadata]: on (default): a program that maps a second raw copy of a system DLL (Black Ops III reads gdi32 this way) gets that copy's ARM64EC metadata slots filled in, so the copy is usable. 0: left empty, as before."},
    "env.MADEIRA_GDI_DLLINIT_LEAF": {"category": "Wine core (gdi32)", "title": "Wine: a raw copy of gdi32 starts without calling anything", "kind": "bool", "default": "1",
                "note": "[gdi-dllinit-leaf]: on (default): the start-up of a raw second copy of gdi32.dll no longer calls a debug function that was never set up in that copy (Black Ops III, 0.2.79 run). Ships with ec-raw-image-metadata. 0: the old FIXME call comes back in the loader-loaded gdi32."},
    "env.MADEIRA_EC_DEBUG_REGS": {"category": "x86 emulation (FEX)", "title": "FEX: x86 debug registers for emulated code", "kind": "bool", "default": "1",
                "note": "[dr-pass] (Overwatch 2): on (default): the debug registers Dr0-Dr3, Dr6 and Dr7 are carried through a thread's context to FEX and back, so a program that sets hardware breakpoints for itself keeps them. 0: not carried, as before."},
    "env.MADEIRA_EC_PFAF_KEEP": {"category": "x86 emulation (FEX)", "title": "FEX: keep the parity and adjust flags in an exception context", "kind": "bool", "default": "1",
                "note": "[pfaf-keep] (Overwatch 2): on (default): the x86 PF and AF flags, which an ARM64EC context has no room for, are kept in spare bits of the context and restored. 0: lost, as before."},
    "env.MADEIRA_MSVCRT_EARLY_LOCALE": {"category": "Wine core", "title": "Wine: C runtime used before its own start-up", "kind": "bool", "default": "1",
                "note": "[msvcrt-early-locale] (Plants vs. Zombies Fusion with MelonLoader): on (default): when a DLL calls the C runtime before the runtime has started, its heap, locale and thread data are set up on first use instead of crashing. 0: the old crash."},
    "env.MADEIRA_EC_FFS_BYPASS": {"category": "x86 emulation (FEX)", "title": "FEX: skip the exit check when leaving emulation", "kind": "bool", "default": "1",
                "note": "[ffs-bypass]: on (default): FEX skips its exit check when ARM64EC code leaves emulation. 0: always check."},
    "env.MADEIRA_FEX_TRACKER_OWN_HEAP": {"category": "x86 emulation (FEX)", "title": "Code tracker uses its own memory", "kind": "bool", "default": "1",
                "note": "Default on. FEX's list of mapped files grows without the game's own heap, so a thread that holds that heap cannot wait for ever "
                        "(Path of Exile 2 froze on a still picture). 0: as before. Read once per process."},
    "env.MADEIRA_EC_SECTION_VIEWS": {"category": "x86 emulation (FEX)", "title": "FEX: several views of one file mapping", "kind": "bool", "default": "1",
                "note": "[section-views] (Overwatch 2): on (default): when a program maps the same section more than once, FEX keeps track of every view, so a write through one view invalidates translated code in the others. Contains code taken from MetalSharp (AGPL-3.0). 0: the old handling."},
    "env.MADEIRA_WG_AVC_TRANSFORM": {"category": "Wine core", "title": "Media: H.264 and AAC decoder transforms", "kind": "bool", "default": "1",
                "note": "[wg-avc-transform] (Black Ops III): on (default): the H.264 and AAC Media Foundation transforms work through the system video and audio decoders. Off for one game: add msmpeg2vdec,msauddecmft=d to its env.WINEDLLOVERRIDES line. 0: the transforms are refused, as before."},
    "env.MADEIRA_EC_JIT_INVAL": {"category": "x86 emulation (FEX)", "title": "FEX: drop stale translations when code is changed through another view", "kind": "bool", "default": "1",
                "note": "[jit-inval] (Overwatch 2): on (default): when code is changed through one view of a file mapping, FEX drops the translation of the range it changed, so the other views run the new code. 0: the old handling."},
    "env.MADEIRA_SMC_HOT_PAGE": {"category": "x86 emulation (FEX)", "title": "FEX: code pages written to often", "kind": "int", "default": "64",
                "note": "[smc-hot]: a code page that takes this many write faults within a second (default 64) stops being protected and its code is checked per instruction instead. 0: off, every write to a code page drops its translations (The Escapists 2 runs with 0). N: the threshold."},
    "env.MADEIRA_EC_ASSERT_DUMP": {"category": "x86 emulation (FEX)", "title": "FEX: log the state when a program's own check fails", "kind": "bool", "default": "1",
                "note": "[assert-dump] (LOG ONLY, Overwatch 2): on (default): when the program raises STATUS_ASSERTION_FAILURE (int 0x2c), the first 8 times the log gets its x86 registers, flags, the code around RIP and the top of the guest stack. 0: off."},
    "env.MADEIRA_EC_XSTATE_REVERT": {"category": "x86 emulation (FEX)", "title": "FEX: revert extended-state changes across exceptions", "kind": "bool", "default": "1",
                "note": "[xstate-revert] (Overwatch 2): on (default): the 64-bit ntdll gives a program's own XSAVE/XRSTOR state changes back as it left them across an exception. Credit: BOR1NG (Avery Felts), MetalSharp-Wine, AGPL-3.0. 0: as before; use 0 for a game that needs AVX across exceptions."},
    "env.MADEIRA_FEX_INTEL_FLAGS": {"category": "x86 emulation (FEX)", "title": "FEX: Intel behaviour for undefined flags", "kind": "bool", "default": "0",
                "note": "[intel-flags]: off by default. 1: where x86 leaves a flag undefined (shifts and rotates), the emulator gives what Intel hardware gives. Credit: BOR1NG (Avery Felts), MetalSharp FEX patch 0031, AGPL-3.0."},
    "env.MADEIRA_DXMT_MULLION_FIXES": {"category": "Graphics (DXMT)", "title": "DXMT: six Direct3D 11 fixes from Mullion", "kind": "bool", "default": "1",
                "note": "[mullion] on (default): six fixes ported from Mullion (dttdrv/mullion, LGPL-2.1-or-later): a null FinishCommandList, illegal constant-buffer ranges, releasing an object already at 0, a draw with no vertex shader, video-support fences, and fence events. 0 turns all six off; each also has its own switch MADEIRA_DXMT_MULLION_FINISH_NULL, _CB_RANGE, _RELEASE_ZERO, _NO_VS_DRAW, _VIDEO_FENCE, _FENCE_EVENT (0 = off)."},
    "env.MADEIRA_FEX_BRANCH_HISTORY": {"category": "Graphics (DXMT)", "title": "FEX: branch history for any program", "kind": "bool", "default": "0",
                "note": "[term-trace] (diagnostic): 1 records the branch history for any executable, not only the launcher (Black Ops III ending itself). Off by default. 0 keeps the launcher rule off."},
    "env.MADEIRA_EC_TSC_MHZ": {"category": "Wine core (ntdll)", "title": "Wine: report the CPU speed from the timer", "kind": "bool", "default": "1",
                "note": "[tsc-mhz] (Overwatch 2): on (default): the CPU speed the system reports follows the timer's own frequency, so a program that times itself against it sees a matching clock. Credit: BOR1NG (Avery Felts), MetalSharp-Wine 0134, LGPL. 0: as before."},
    "env.MADEIRA_EC_CTX_X64_FIELDS": {"category": "x86 emulation (FEX)", "title": "Wine: keep the x64 fields of a thread context", "kind": "bool", "default": "1",
                "note": "[ctx-x64-fields] (Overwatch 2): on (default): the x64 fields of a thread's context are carried through in the 64-bit ntdll. Credit: BOR1NG (Avery Felts), MetalSharp-Wine d100ac4215, LGPL. 0: as before."},
    "env.MADEIRA_EC_CRASHMAILER_DUMP": {"category": "x86 emulation (FEX)", "title": "Overwatch 2: record what happened before CrashMailer starts", "kind": "bool", "default": "1",
                "note": "[crashmailer-dump] (Overwatch 2, log only): on (default): when Overwatch starts CrashMailer, the log gets the program's state, stack, the last blocks it ran and the exception history. Changes nothing else; the block history is kept for Overwatch.exe only. 0: off. MADEIRA_BLOCK_RING = 0 turns only the block history off."},
    "env.MADEIRA_CS2_VOLATILE_STRIP": {"category": "Wine core (ntdll)", "title": "Counter-Strike 2: order every memory access (drop volatile metadata)", "kind": "bool", "default": "1",
                "note": "[cs2-vmeta] (MetalSharp-Wine PR 172, Avery Felts) on (default), only for ...\\game\\bin\\win64\\cs2.exe: its x64 modules lose their MSVC volatile metadata, so FEX orders every access and Source 2's lock-free queue no longer reads a freed node (AV READ of 8 at tier0.dll+0x5693f). May cost speed. 0: as in 0.2.184."},
    "env.MADEIRA_FEX_KUSER_REBASE": {"category": "x86 emulation (FEX)", "title": "FEX: read the shared system data directly", "kind": "bool", "default": "1",
                "note": "[kuser-rebase] (Overwatch 2): on (default): reads of the shared system data page (KUSER_SHARED_DATA) are rebased when the code is compiled, instead of failing and being fixed up each time they run. Credit: BOR1NG (Avery Felts), MetalSharp FEX patch 0001, MIT. 0: as before."},
    "env.MADEIRA_CPU_IDENTITY": {"category": "Wine core (ntdll)", "title": "Wine: report the CPU name and one entry per CPU", "kind": "bool", "default": "1",
                "note": "[cpu-identity] (Overwatch 2): on (default): the CPU name shows a speed (\"... @ x.xxGHz\"), there is one CentralProcessor registry key per CPU, and ProcessorNameString matches the brand text. Credit: BOR1NG (Avery Felts), MetalSharp FEX patch 0028 and Wine patch 198a71f8fa idea, MIT/LGPL. 0: as before."},
    "env.MADEIRA_HARD_ERROR_LOG": {"category": "Wine core (ntdll)", "title": "Wine: log a program's hard-error message", "kind": "bool", "default": "1",
                "note": "[hard-error-log] (log only): on (default): when a program calls NtRaiseHardError, the log gets the message and its parameters. Credit: BOR1NG (Avery Felts), MetalSharp-Wine patch 0084, LGPL-2.1. 0: off."},
    "env.MADEIRA_GLOBALROOT": {"category": "Wine core (ntdll)", "title": "Wine: open \\\\.\\GLOBALROOT paths", "kind": "bool", "default": "1",
                "note": "[globalroot] (Overwatch 2): on (default): paths that start with \\\\.\\GLOBALROOT\\??\\ open the file they name. Credit: BOR1NG (Avery Felts), MetalSharp-Wine patch 0085, LGPL-2.1. 0: as before."},
    "env.MADEIRA_TERM_DIFF": {"category": "Wine core (ntdll)", "title": "Black Ops III: compare the game's code with its file at exit", "kind": "bool", "default": "1",
                "note": "[term-diff] (Black Ops III, log only): on (default): at the game's own exit the log compares the main program's code in memory with the file on disk, to show code the game changed itself. Needs MADEIRA_TERM_HOOKS. 0: off."},
    "env.MADEIRA_QUIET_FALSE_ERRORS": {"category": "Logs and reports", "title": "Logs: quiet the two false error lines, clearer Shortcuts message", "kind": "bool", "default": "1",
                "note": "[quiet-false-errors] on (default): the harmless lines \"allow-jit: false\" (a macOS-only entitlement) and \"[no-footprint] pool applied=false\" are logged as information, not errors, and the message when Shortcuts cannot open says what to do. 0: as before."},
    "env.MADEIRA_FEX_CODE_BUFFER_MB": {"category": "x86 emulation (FEX)", "title": "FEX: largest code buffer (MB)", "kind": "int", "default": "",
                "note": "[code-buffer-big]: unset (default): 128 MB, as before. 129-1024 (whole 16 MB steps): a 64-bit program's code buffer may grow to this size, so it discards and recompiles its code less often. Only pool-low's region C serves a buffer above 128 MB (288 MB on most iPads: 256 is the useful value), and every byte of it is resident memory; anything the pool cannot afford is refused and the buffer steps down to 128 MB. 32-bit programs keep 128 MB. Idea: BOR1NG (Avery Felts), MetalSharp-Wine FEX patch 0045, MIT."},
    "env.MADEIRA_TOUCH_AS_FINGER": {"category": "Windows, display & input", "title": "Treat AssistiveTouch / AirDroid taps as finger taps", "kind": "bool", "default": "0",
                "note": "[hwinput] opt-in: off (default): a tap that looks like an AssistiveTouch or AirDroid click is dropped while a mouse is active (as before). 1: that tap is used as a finger tap at the place it lands, so clicks from AirDroid or AssistiveTouch reach the Windows screen. The log shows \"touch-as-finger on\" when it has been used. Restart to apply."},
    "env.MADEIRA_FEX_MB0_EXES": {"category": "x86 emulation (FEX)", "title": "FEX: programs translated one block at a time", "kind": "text", "default": "",
                "note": "[fex-mb0-exes] Unset by default. 64-bit program names separated by ; (for example Overwatch.exe): only these run with FEX_MULTIBLOCK = 0, every other program of the session keeps multiblock. A FEX_MULTIBLOCK line in the same config wins. In Battle.net's own list for Overwatch 2, whose start-up only got through with multiblock off. 0 or empty: off."},
    "env.MADEIRA_FEX_RWX_DOWNGRADE": {"category": "x86 emulation (FEX)", "title": "FEX: a code page locked again counts as locked", "kind": "text", "default": "",
                "note": "[fex-rwx-downgrade] (Overwatch 2) Unset by default. 64-bit program names separated by ; (for example Overwatch.exe), or 1 for every 64-bit program: when the program makes a writable code page read-only again, a later write to it gives the program the error Windows gives, instead of being let through. 0 or empty: as before."},
    "env.MADEIRA_VQ_GUEST_PROT": {"category": "x86 emulation (FEX)", "title": "FEX: a program is told its own page protection", "kind": "text", "default": "",
                "note": "[vq-guest-prot] (Overwatch 2) Unset by default. 64-bit program names separated by ; (for example Overwatch.exe), or 1 for every 64-bit program: when a program asks how one of its code pages is protected, it gets the protection it set, as on Windows, not the write lock FEX put on it. 0 or empty: as before. After athei/FEX 883827d (Alexander Theissen, MIT)."},
    "env.MADEIRA_FEX_FCW_HW": {"category": "x86 emulation (FEX)", "title": "FEX: the x87 control word reads as on a PC", "kind": "text", "default": "",
                "note": "[fcw-hw] (Overwatch 2) Unset by default. 64-bit program names separated by ;, or 1 for every program: the x87 control word reads with the fixed bits real hardware gives. 0 or empty: as before. After athei/FEX 9cdd76c (Alexander Theissen, MIT)."},
    "env.MADEIRA_VOLUME_C_DEVICE": {"category": "Wine server", "title": "Let a program open the C: volume itself", "kind": "bool", "default": "0",
                "note": "[storage-device] (Overwatch 2) off (default): a program that opens the drive itself (\\\\.\\C:, not a file on it) is told the path does not exist. 1: it opens, as in normal Wine, and answers which disk it is on, its size and that it is flash storage; it cannot be read or written. Drives other than C: are as before."},
    "env.MADEIRA_FEX_MB_FAULT_RIP": {"category": "x86 emulation (FEX)", "title": "FEX: right program address for a fault inside a multi-block", "kind": "bool", "default": "1",
                "note": "[multiblock-fault-rip] (Overwatch 2): on (default): when a fault happens inside code translated as several blocks together, the program address given to the game's handler is the right one. 0: as before."},
    # From domainus's Madeira fork.
    "env.MADEIRA_FARM_KEEP": {"category": "App & front end", "title": "Keep right DLL links at start",
                "kind": "bool", "default": "1", "sources": ["app/Madeira/WineProcessBridge.m"],
                "note": "On (default): a link in Wine's system folders that already names this app's file is left alone "
                        "at a start. 0: all of them (more than 1,000) are removed and made again, as before."},
    "env.MADEIRA_READ_RECORD": {"category": "Debugging / logs", "title": "Black Ops III: check the last file reads when it ends", "kind": "bool", "default": "0",
                "note": "[read-record] (diagnostic, log only): unset or 0 (default): off. 1: keeps the last 64 overlapped file reads with a checksum, and when the program ends itself reads the same places again and logs whether they match and whether the buffers were written over since. At a crash in the program's own code it also logs which registers and stack values point into those buffers."},
    "env.MADEIRA_RING_FOLLOW": {"category": "Debugging / logs", "title": "Black Ops III: follow the check thread (snapshots)", "kind": "int", "default": "",
                "note": "[ring-follow] (diagnostic, log only): unset or 0 (default): off. A number (max 1000): after the first thread reads a 16 MB or larger .exe file, a helper takes that many snapshots of its recent blocks and stack and logs them. Needs MADEIRA_BLOCK_RING = 1. MADEIRA_RING_FOLLOW_MS (default 500), MADEIRA_RING_FOLLOW_N (entries, default 1024, max 4096) and MADEIRA_RING_FOLLOW_MB (default 32) tune it."},
    "env.MADEIRA_CPU_IDENTITY_BRAND": {"category": "Wine core (ntdll)", "title": 'Wine: CPU brand text only', "kind": "bool", "default": "1",
                "note": '[cpu-identity] on (default, when MADEIRA_CPU_IDENTITY is on): the CPU brand text names the Intel Core i3-N305 with its speed. 0: keep the old brand text.'},
    "env.MADEIRA_FEX_CPU_COUNT": {"category": "x86 emulation (FEX)", "title": 'FEX: CPU count matches Wine', "kind": "bool", "default": "1",
                "note": '[cpu-identity] on (default, when MADEIRA_CPU_IDENTITY is on): the CPU count the emulator reports (leaf 0xB, hyper-threading, APIC id size) matches what Wine and the registry say. 0: as before.'},
    "env.MADEIRA_CPU_X64_IDENTITY": {"category": "Wine core (ntdll)", "title": 'Wine: report an x64 PC identity', "kind": "bool", "default": "1",
                "note": '[cpu-identity] on (default, when MADEIRA_CPU_IDENTITY is on): the system reports an Intel Core i3-N305 signature and AMD64 where programs read the processor type (GetNativeSystemInfo, emulation info, registry, environment). 0: as before.'},
    "env.MADEIRA_CPU_X64_NATIVE": {"category": "Wine core (ntdll)", "title": 'Wine: report the native processor as AMD64', "kind": "bool", "default": "0",
                "note": '[cpu-identity] opt-in: off (default). 1: the native (non-emulated) system information also says AMD64.'},
    "env.MADEIRA_GETCTX_GUEST": {"category": "x86 emulation (FEX)", "title": "FEX: another thread's context shows its x64 state", "kind": "bool", "default": "1",
                "note": "[getctx-guest] (Overwatch 2): on (default): reading another thread's context while it runs emulated code returns its x64 state (registers from the emulator; the program address only when it is inside the current block). 0: as before. MADEIRA_CTX_FRAME = 0 turns off the matching system-call-frame context; set both to 0 for a full rollback."},
    # (getctx-null-context) wine/dlls/ntdll/signal_arm64ec.c NtGetContextThread; read from the Windows environment.
    "env.MADEIRA_GETCTX_NULL": {"category": "Wine core (ntdll)", "title": "Wine: GetThreadContext with no context buffer fails cleanly", "kind": "bool", "default": "1",
                "note": "[getctx-null] rev=getctx-null-1 (Crash Bandicoot N. Sane Trilogy; idea from armada-os/armada PR 988) on (default): NtGetContextThread(thread, NULL) returns STATUS_ACCESS_VIOLATION like Windows instead of faulting inside ntdll. First 8 calls logged. 0: a NULL context faults as before."},
    "env.MADEIRA_BOOT_TIME": {"category": "Wine core (ntdll)", "title": 'Wine: boot time follows the same clock', "kind": "bool", "default": "1",
                "note": '[boot-time] (Overwatch 2): on (default): the system boot time is the current time minus the tick clock (the same clock as the shared data page and the performance counter). 0: as before.'},
    "env.MADEIRA_EMULATE_MRS": {"category": "Wine core (ntdll)", "title": "Wine: answer system-register reads of ARM64 programs", "kind": "bool", "default": "0",
                "note": "[emulate-mrs] (Project Zomboid with the ARM64 Java) off by default since build 202 (1 in the game's own config turns it on). When on: when a native ARM64 Windows program reads CurrentEL or an ID_AA64* feature register (not allowed on iOS), Wine answers instead of stopping it: CurrentEL 0, the feature registers from this device's own feature list (hw.optional), others 0. The first 8 reads are logged. 0: the program gets an illegal-instruction exception, as in 0.2.184."},
    "env.MADEIRA_PROC_LIST_SYSTEM": {"category": "Wine core (ntdll)", "title": 'Wine: show the Idle and System processes', "kind": "bool", "default": "1",
                "note": '[proc-list-system] (Overwatch 2): on (default): the process list includes Idle (pid 0) and System (pid 4), and opening process 4 says access denied. Needs MADEIRA_BOOT_TIME. 0: as before.'},
    # (zomboid-memmove-fault-log) build/ntdll-unix/signal_arm64_ios.c setup_exception.
    "env.MADEIRA_FAULT_ADDR_LOG": {"category": "Debugging / logs", "title": "Log the data address of faults in pool image copies", "kind": "bool", "default": "0",
                "note": "[fault-addr] Off by default. 1: every exception raised from a pc in a JIT-pool image copy (e.g. ucrtbase memmove, Project Zomboid) also logs the faulting data address and access type, the Windows thread id and TEB, whether it is the iOS main thread, the instruction word and that it was not replayed (handed to the game's handler). At most 200 lines per process, then a count every 1000."},
    # (apc-keep-inproc) wine/server/thread.c ios_apc_requeue_target.
    "env.MADEIRA_APC_KEEP_INPROC": {"category": "Exceptions & threads", "title": "Wine server: keep an async I/O APC on a busy thread with the in-process engine (opt-in)", "kind": "bool", "default": "0",
                "note": "Off by default. 1: with the in-process sync engine, an async I/O completion that no other thread can take stays on the busy thread and signals its in-process alert, instead of being dropped (EA installer error 1603, INST-14-1603). Wakes only an alertable in-process wait; Explorer's desktop start hung when such APCs were kept without it (243c626d56f), so it stays opt-in. [apc-requeue] says \"kept on the busy thread + in-process signal\"."},
    # (ffs-walk-trace) wine/dlls/ntdll/ffs_walk_trace.c, read in loader.c load_arm64ec_module.
    "env.MADEIRA_FFS_WALK_TRACE": {"category": "Debugging / logs", "title": "Overwatch 2: name the system export a 64-bit program walks into", "kind": "bool", "default": "0",
                "note": "[ffs-walk] Log only, off by default. 1: for each read access violation of a 64-bit program, scan the fast-forward export thunks of loaded system DLLs and log an export whose ARM64EC body, read as x86 call/jmp, lands within 15 bytes of the fault (Overwatch_loader reads kernelbase VirtualProtect as x64). Capped: 64 match lines, 24 no-match lines, 2048 scans per process."},
    # (x64-api-bodies) wine/dlls/ntdll/x64_api_bodies.c, installed in loader.c load_arm64ec_module.
    "env.MADEIRA_X64_API_BODIES": {"category": "x86 emulation (FEX)", "title": "Overwatch 2: give kernelbase VirtualProtect a real x64 body", "kind": "choice", "default": "",
                "note": "[x64-bodies] Off by default (game config). 1: VirtualProtect's fast-forward thunk jumps to a real x64 body (NtProtectVirtualMemory through ntdll's x64 syscall stub) in its own page near kernelbase, with an unwind entry. 2: the same body in the zero bytes after kernelbase .hexpthk (refuses if they are not there). ARM64EC callers are unchanged. For Overwatch_loader, which disassembles VirtualProtect as x64.",
                "choices": [("", "Off (default)"), ("1", "Own page near kernelbase"), ("2", "Inside kernelbase (.hexpthk slack)")]},
    # (guest-regmem) build/ntdll-unix/signal_arm64_ios.c, after ios_guest_fault_context (ml1291).
    "env.MADEIRA_GUEST_REGMEM": {"category": "Debugging / logs", "title": "At a game-code fault, log what the guest registers point to", "kind": "bool", "default": "0",
                "note": "[guest-regmem] Off by default (game config). 1: at the first 2 faults whose guest rip is inside a PE image, log 0x180 bytes behind every register holding a user pointer, and one level deeper for rax and r14; rev 2 adds a third level for r14 (pointers in each member's first 0x20 bytes, 0x40 bytes each, image pointers skipped, at most 24) (Resident Evil Requiem re9.exe+0x53f492e null hash-map bucket array). Reads only."},
    "env.MADEIRA_INT2D_LOG": {"category": "Debugging / logs", "title": "Log what a game's handler gets for a breakpoint (int 0x2d / int3)", "kind": "bool", "default": "0",
                "note": "[int2d-log] rev=int2d-log-1 (Black Ops III anti-tamper) off by default since build 202 (1 in the game's own config turns it on). When on: the first 24 STATUS_BREAKPOINT exceptions of an x64 program (then every 2000th) are logged with ExceptionAddress, Rip, Rax, the parameters and the bytes before Rip. Log only, changes nothing. 0: no lines."},
    "env.MADEIRA_EC_EXIT_HINT_TRACE": {"category": "Debugging / logs", "title": 'Overwatch 2: record what ran before it decides to quit', "kind": "bool", "default": "0",
                "note": "[ow2-quit-trace] rev=ow2-quit-trace-3 (Overwatch 2, log only). Off by default; 1 in the game's and Battle.net's own lists. Needs MADEIRA_EC_EXIT_PROBE on: from the moment the game has started CrashMailer_64.exe until it ends, logs the registers at each exception of that thread and the code blocks, queries and file opens in between (the 0.3 s in which it decides to quit). 0: off."},
    "env.MADEIRA_EC_EXIT_PROBE": {"category": "Debugging / logs", "title": 'Overwatch 2: record what happens before it quits', "kind": "bool", "default": "0",
                "note": '(game-only-probes) Off for every library game except Overwatch 2 / Battle.net, where Madeira leaves it on; a line here or in the game\'s own config still wins. env.MADEIRA_GAME_ONLY_PROBES = 0 puts the old behaviour (on for every game) back. [exit-probe] (Overwatch 2, log only): on (default): a 65536-block history for Overwatch.exe is kept and logged when the process ends, at the known crash addresses and at the first unrecoverable raise; the exit and message calls leading up to it are logged too. Needs MADEIRA_EC_CRASHMAILER_DUMP. 0: off.'},
    "env.MADEIRA_EC_PFAF_INT3": {"category": "x86 emulation (FEX)", "title": 'FEX: alignment flag for int3 / invalid / single-step traps', "kind": "bool", "default": "1",
                "note": "[pfaf-int3] (Overwatch 2): on (default): the alignment flag reaches the program's handler for int3, invalid-instruction and single-step traps. Needs MADEIRA_EC_PFAF_KEEP. 0: as before."},
    "env.MADEIRA_OFF_VALUES": {"category": "Debugging / logs", "title": "0 turns the old on/off switches off", "kind": "bool", "default": "0",
                "note": "[off-values] off by default (no approved-on line); 1 turns it on: 14 old debug switches (MADEIRA_NO_GL, MADEIRA_QUIET, MADEIRA_NO_HEAL and others) that any value turned on, 0 included, are off when their line says 0, off, no, false or nothing. Without the 1: any value turns them on, as before."},
    "env.MADEIRA_GAME_LINE_FIRST": {"category": "Debugging / logs", "title": "A game's own line wins over madeira.cfg in the app too", "kind": "bool", "default": "0",
                "note": "(game-line-first) off by default (no approved-on line); 1 turns it on: while a game runs, the app's own switches take the game's env line first, then madeira.cfg's, the order the engine already used; five choices made while a start is prepared (Steam and Epic identity, Delphi x87, Unity display path) read the game's own line too. Without the 1, in madeira.cfg: madeira.cfg first, as before."},
    "env.MADEIRA_CFG_LOSSY_ENV": {"category": "Logs and reports", "title": "madeira.cfg: keep env lines when the file is not UTF-8", "kind": "bool", "default": "1",
                "note": "[cfg-lossy-env] on (default): if madeira.cfg has a byte that is not UTF-8 (for example a comment saved as Windows-1252), the file is read as Latin 1 so its env lines still reach the game. 0: as before (no env line is exported from such a file). From upstream Madeira PR 629 (spenstars1)."},
    "env.MADEIRA_RING_FOLLOW_DEREF_OFF": {"category": "Debugging / logs", "title": "Black Ops III: skip the pointer dumps in ring-follow", "kind": "bool", "default": "0",
                "note": "[ring-follow] (diagnostic, log only): unset (default): with MADEIRA_RING_FOLLOW on, each snapshot also logs 96 bytes at what the registers and stack qwords point to (ring-follow-3). 1: skip those lines."},
    "env.MADEIRA_EC_PTR_ORIGIN": {"category": "Debugging / logs", "title": "Overwatch 2: where the bad pointer comes from", "kind": "bool", "default": "0",
                "note": "(game-only-probes) Off for every library game except Overwatch 2 / Battle.net, where Madeira leaves it on; a line here or in the game's own config still wins. env.MADEIRA_GAME_ONLY_PROBES = 0 puts the old behaviour (on for every game) back. [ptr-origin] (Overwatch 2, log only): on (default, when MADEIRA_EC_EXIT_PROBE is on): keeps a ring of the last 16384 heap allocations and frees and, at the known crash address, logs where the read address sits (modules, region, heap blocks, stored copies). 0: off."},
    # (d3d12-new-options) madeira-d3d12/src/pe/madeira_d3d12.c device_CheckFeatureSupport.
    "env.MADEIRA_D3D12_NEW_OPTIONS": {"category": "Graphics", "title": "D3D12: answer OPTIONS19/20/21 instead of refusing", "kind": "bool", "default": "0",
                "note": "[d3d12-new-options] Off by default (game config; Resident Evil Requiem test). 1: CheckFeatureSupport features 48, 49 and 53 at their exact sizes return S_OK with every feature reported as not supported and the Windows limits (2048 samplers, 1,000,000 views, ExecuteIndirect tier 1.0), instead of E_INVALIDARG. One log line per feature."},
    "env.MADEIRA_PC_HEADER_DYNTABLE": {"category": "Wine core (ntdll)", "title": "Wine: find images a program maps itself (C++ exceptions)", "kind": "bool", "default": "1",
                "note": "[pc-header-dyntable] (xcl titles): on (default): when an address is in no loaded module, RtlPcToFileHeader also looks at the function tables a program registered itself, and answers with that table's image when a PE image sits at its base and covers the address, so C++ exceptions thrown from such images are caught. JIT tables (no PE image) still give no answer, as on Windows. 0: as before."},
    "env.MADEIRA_PC_HEADER_POOL": {"category": "Wine core (ntdll)", "title": "Wine: C++ errors raised by Windows libraries can be caught", "kind": "bool", "default": "1",
                "note": "[pc-header-pool] (CloverPit): on (default): when an address is in no loaded module but in the executable copy of one, RtlPcToFileHeader answers with that module, so a game can catch a C++ error raised by Wine's own libraries instead of closing with a read of a small address. 0: as in 198 to 0.3.8."},
    "env.MADEIRA_START_SCAN_BG": {"category": "App & front end", "title": "Dock start: scan the game folder in the background", "kind": "bool", "default": "1",
                "note": "[start-scan] (Left 4 Dead 2) on (default): before a Dock start, the walk of the game folder that sizes the executable window runs off the main thread and stops after 200000 entries or 3 seconds; each start step is logged with its time. 0: the old walk on the main thread, no limits."},
    "env.MADEIRA_KK_SHAPE_PROBE": {"category": "Vulkan routes", "title": "KosmicKrisp: log pipeline compile time by shader size", "kind": "bool", "default": "0",
                "note": "[kk-shape] (diagnostic, log only; Detroit first compile) off (default). 1: every 10 s the KosmicKrisp driver logs Metal pipeline compile time per shader-size bucket, the 5 slowest pipelines with their sizes, this process's CPU use and the whole device's CPU busy %. Nothing is changed. Mesa patch kosmickrisp-ios-0034."},
    "env.MADEIRA_KK_DISK_CACHE": {"category": "Vulkan routes", "title": "KosmicKrisp: keep compiled shaders on disk", "kind": "bool", "default": "1",
                "note": "[kk-disk-cache] on (default): the KosmicKrisp Vulkan driver keeps the shaders it translates in Library/Caches (up to 4 GB), so a long first shader compile is not lost when the app closes and the next launch skips what was already done. Metal still builds its pipelines each run. 0: no disk cache, as before (MESA_SHADER_CACHE_DISABLE=true also works)."},
    "env.MADEIRA_TLS_PROBE": {"category": "Debugging / logs", "title": "Raft: log TLS slot clears and the TLS at a crash", "kind": "bool", "default": "0",
                "note": "(game-only-probes) Off for every library game except Raft, where Madeira leaves it on; a line here or in the game's own config still wins. env.MADEIRA_GAME_ONLY_PROBES = 0 puts the old behaviour (on for every game) back. [tls-probe] (Raft, log only): on (default): every TlsFree that clears a slot in other threads is logged with the threads whose slot held a value (first 256), and a fatal guest fault logs the faulting thread's non-zero TLS slots and a wider dump before its first two return addresses (first 4 faults). Nothing is changed. 0: off."},
    "env.MADEIRA_RING_FOLLOW_BIG_OFF": {"category": "Debugging / logs", "title": "Black Ops III: skip the big table dumps in ring-follow", "kind": "bool", "default": "0",
                "note": "[ring-follow] (diagnostic, log only, ring-follow-4-2): unset (default): with MADEIRA_RING_FOLLOW on, each run also logs 1 KB at rsi (the table the check reads) and 256 bytes at up to 8 new stack values that point into the exe image, each address once. 1: skip those lines (MADEIRA_RING_FOLLOW_DEREF_OFF = 1 skips them too)."},
    "env.MADEIRA_RAW_ABS_DELTA": {"category": "App & front end", "title": "Trackpad: re-sync a raw-mouse game's own cursor before a press", "kind": "bool", "default": "0",
                "note": "[raw-abs-delta] (Batman: Arkham Asylum title screen) off (default). 1 (in the game's config): before each trackpad press, a program that reads raw mouse input gets one big negative step and then a step to the cursor, so its own software cursor lands on the tap. Not for mouse-look 3D games: their camera would jump on each tap. Needs MADEIRA_TRACKPAD_CLICK_SYNC."},
    "env.MADEIRA_GNUTLS_NO_CHACHA20": {"category": "Wine libraries", "title": "TLS: do not offer ChaCha20 (GTA V Enhanced login)", "kind": "bool", "default": "0",
                "note": "[gta-chacha20] off (default): Wine's TLS (secur32 / GnuTLS) offers ChaCha20-Poly1305 as before. 1 (in the game's config): it is left out, so servers pick AES-GCM as with a Windows client; for GTA V Enhanced / Epic Online Services, whose login fails on a ChaCha20 session (SChannel has no algorithm id for it). Read once per process."},
    "env.MADEIRA_TRACKPAD_CLICK_SYNC": {"category": "App & front end", "title": "Trackpad: press where the cursor is drawn", "kind": "bool", "default": "1",
                "note": "[trackpad-click-sync] on (default): each trackpad press (tap click, long-press drag, two-finger right click) first moves Wine's cursor to the drawn trackpad cursor, so the first taps of a Dock session no longer click the top-left corner. 0: the press carries no position, as before. Read at each press."},
    "env.MADEIRA_TAP_CLICK_HOLD": {"category": "App & front end", "title": "Taps: hold the click for a moment", "kind": "bool", "default": "1",
                "note": "[tap-click-hold] (Dave the Diver, Unity menus) on (default): a tap click (Touch mode tap, trackpad tap, two- and three-finger taps, Pencil squeeze) releases the button after the on-screen keys' minimum hold (MADEIRA_TOUCH_KEY_MIN_HOLD_MS, 60 ms), so games that read the mouse once per frame see it. 0: press and release at once, as before. Read at each tap."},
    "env.MADEIRA_SC2_PA16": {"category": "Memory & JIT pool", "title": "CEF layout 2: room for an older Chromium's 16 GB pools", "kind": "bool", "default": "1",
                "note": "[sc-cef] (Baldur's Gate 3 launcher) on (default): in layout 2 (MADEIRA_SC_PA_POOLS = 2), a 16 GB pool asked on a 16 GB boundary by a CEF host gets one of the held 16 GB-aligned slots (E, J2, L, Oilpan), as an older Chromium's PartitionAlloc expects. Asks Chromium 128+ makes are decided as before. 0: off, the generic path takes them."},
    "env.MADEIRA_SC2_PA32_ALIGN16": {"category": "Memory & JIT pool", "title": "CEF layout 2: 32 GB pools on a 16 GB boundary", "kind": "bool", "default": "0",
                "note": "[sc-cef] (Minecraft Dungeons II) off (default): in layout 2 (MADEIRA_SC_PA_POOLS = 2), a CEF host's 32 GB PartitionAlloc block is served only when asked on a 32 GB boundary. 1 (in the game's config, with MADEIRA_SC_PA_POOLS and MADEIRA_CEF_PA_EXES): also when asked on a 16 GB boundary, as an older Chromium does."},
    "env.MADEIRA_SC2_PA32_SECOND": {"category": "Memory & JIT pool", "title": "CEF layout 2: room for the second 16 GB pool", "kind": "bool", "default": "1",
               "note": "[sc-cef] (Minecraft Dungeons II) on (default), and only with MADEIRA_SC2_PA32_ALIGN16 = 1: the second of an older Chromium's two 16 GB pools also gets real address space, the held slot 16 GB above the first. 0: only the first pool does, as before."},
    "env.MADEIRA_KK_COMPILE_TIMING": {"category": "Vulkan routes", "title": "KosmicKrisp: log where shader-compile time goes", "kind": "bool", "default": "1",
                "note": "[kk-compile] (Detroit: Become Human, log only) on (default): while the KosmicKrisp Vulkan driver makes pipelines, at most one line every 10 s gives new and cache-hit counts, average and longest time, the share spent in Metal, and how many are built at once. Nothing compiled changes. 0: no timing, no lines."},
    "env.MADEIRA_STOCK_APPLE_4": {"category": "App & front end", "title": "Stock Apple look, stage 4", "kind": "bool", "default": "1",
                "note": "[stock-apple-4] Stage 4 (Nov 24 2026): the starting screen as one grouped list on Apple's grouped background, the store page's icon as a grouped row, Apple bordered buttons on the rate-after-run card, Apple's cell color for Get Help fix lines, and trailing checkmarks for first-time setup's Game Parts. Look only. 0: as in 0.2.99. Read at app start."},
    "env.MADEIRA_PAD_FOCUS_HOLD": {"category": "App & front end", "title": "Controller: keep iPadOS's own focus off the rows", "kind": "bool", "default": "1",
                "note": "[pad-highlight] on (default): every tab and sheet holds iPadOS's own (blue) focus while a controller is connected and Madeira's highlight shows, so only one row looks selected; a text field may still take the focus, and a keyboard alone walks the lists as before. 0: as in 0.2.99. Read at app start."},
    "env.MADEIRA_PAD_FOCUS_GATE": {"category": "App & front end", "title": "Controller: one selection in lists", "kind": "bool", "default": "1",
                "note": "[pad-focus-gate] (iPad) on (default): while a controller is connected, iPadOS's own blue selection is kept off list rows, so only Madeira's shows and A presses one row. A keyboard's own keys, text fields, alerts and first-time setup work as before. 0: as in 0.3.29. Read at app start."},
    "env.MADEIRA_PAD_TIDY": {"category": "App & front end", "title": "Controller: ring and hints tidy", "kind": "bool", "default": "1",
                "note": "[pad-tidy] on (default): the ring has room around Select and the Store's filters, the button hints hide while the on-screen keyboard is up, and the highlight never goes to a button of another tab. 0: as in 0.3.29. Read at app start."},
    "env.MADEIRA_STEAM_AWAY_RETRY": {"category": "Steam & Dock", "title": "Steam's game list: ask again after the background", "kind": "bool", "default": "1",
                "note": "[steam-library] on (default): a request for your Steam games that was cut off because Madeira went to the background is made once more, instead of showing Steam Can't Be Reached. 0: as in 0.3.29."},
    "env.MADEIRA_LOCK_SLOW_RETRY": {"category": "Windows, display & input", "title": "Pointer lock: keep asking after a refusal", "kind": "bool", "default": "1",
                "note": "[hwinput] pointer lock slow retry (iPad, Arma 3 report) on (default): after the four quick tries (MADEIRA_LOCK_RETRY), ask iPadOS for the pointer lock again every 4 s, up to 30 times, while the game wants it and Madeira is in front. 0: stop after the quick tries, as before. iPhone: no effect."},
    "env.MADEIRA_LOGI_SIDE_BUTTONS": {"category": "Windows, display & input", "title": "Logitech mouse: hold the side buttons", "kind": "bool", "default": "1",
                "note": "[side-buttons] (Left 4 Dead 2, Arma 3 report) on (default): some Logitech mice (Signature M650, MX Anywhere 3) send Mouse 4 and Mouse 5 only as a click when the button is let go. Madeira asks a Logitech mouse on Bluetooth LE to report the real press and release; iPadOS asks once for Bluetooth. Handed back when Madeira goes to the background. 0 (madeira.cfg, then restart): never use Bluetooth, side buttons as the mouse sends them."},
    "env.MADEIRA_STEAM_DIRECT_USER_ARGS": {"category": "Steam & Dock", "title": "Steam games started directly: add the Launch arguments field", "kind": "bool", "default": "1",
                "note": "(tModLoader) on (default): a Steam game with Start with = The game gets the Launch arguments field's text after Steam's own launch arguments; an empty field changes nothing. 0 (madeira.cfg only; a game's own line does not turn it off): only Steam's arguments, as before."},
    "env.MADEIRA_KK_METAL_ARCHIVE": {"category": "Vulkan routes", "title": "KosmicKrisp: keep Apple's compiled shaders between runs", "kind": "bool", "default": "0",
                "note": "[kk-archive] (Detroit: Become Human, opt-in) 1: each compiling thread saves Apple's compiled pipelines (Metal 4 archives) under the shader cache's kk-metal-archive folder, and later runs look them up first; [kk-archive] lines give library and pipeline times. Unset or anything but 1 (default): as before."},
    "env.MADEIRA_DIRECT_RELATIVE_TOUCH": {"category": "App & front end", "title": "Relative pointer mode: finger moves as scaled deltas", "kind": "bool", "default": "1",
                "note": "[direct-relative-touch] on (default): in a direct (non-Dock) session with Pointer mode Relative, one finger's motion is sent as deltas scaled by the relative sensitivity (sensRel) and mouse speed, like the Dock path; a second finger never takes the camera. 0: absolute finger positions, as before."},
    "env.MADEIRA_RAWINPUT_PROBE": {"category": "Debugging / logs", "title": "Log the first raw mouse packets", "kind": "bool", "default": "1",
                "note": "[rawinput-probe] (log only) on (default): the first 60 raw-input mouse packets per process are logged (flags, button flags, lLastX/lLastY). Nothing is changed. 0: no lines."},
    "env.MADEIRA_RING_FOLLOW_STOP_OFF": {"category": "Debugging / logs", "title": "Black Ops III: no search-stop probe in ring-follow", "kind": "bool", "default": "0",
                "note": "[search-stop] (diagnostic, log only, rev=ring-follow-5): unset (default): with MADEIRA_RING_FOLLOW on, the followed thread is polled while it searches the file and the search's begin/end are logged. 1: off, as in ring-follow-4-2."},
    "env.MADEIRA_RING_FOLLOW_STOP_US": {"category": "Debugging / logs", "title": "Black Ops III: search-stop poll interval (us)", "kind": "int", "default": "1000",
                "note": "[search-stop] how often (microseconds, minimum 200) the search-stop probe polls the followed thread. Default 1000."},
    "env.MADEIRA_GDIP_PROBE": {"category": "Debugging / logs", "title": "GDI+: log drawing calls (Batman launcher)", "kind": "bool", "default": "0",
                "note": "(game-only-probes) Off for every library game except Batman: Arkham Asylum, where Madeira leaves it on; a line here or in the game's own config still wins. env.MADEIRA_GAME_ONLY_PROBES = 0 puts the old behaviour (on for every game) back. [gdip-probe] (Batman: Arkham Asylum launcher, log only): on (default): the first 600 GDI+ create, text, fill, clear and GetDC/ReleaseDC calls of each program are logged with their inputs, result, target and pixel counts. Nothing is changed. 0: off."},
    "env.MADEIRA_INSTALL_DRIVE_LINKS": {"category": "Steam & Dock", "title": "Dock: run install scripts of games on a drive", "kind": "bool", "default": "1",
                "note": "[dock-installers] on (default): a game in a Steam library on a connected drive (C:\\External\\<name>) has its install scripts read too, so its redistributables (VC++, PhysX) and registry values are set up before the first start, as Steam does. 0: only games inside drive_c, as before."},
    "env.MADEIRA_INSTALL_ALL_LIBRARIES": {"category": "Steam & Dock", "title": "Dock: shared redistributables from every Steam library", "kind": "bool", "default": "1",
                "note": "[dock-installers] (Batman: Arkham Asylum, PhysXLoader.dll) on (default): Steam keeps shared redistributables (Steamworks Shared/_CommonRedist) in whichever library got them first, so every Steam library's copy is read, not only the game's own; the first copy of each program is used. 0: only the game's own library."},
    "env.MADEIRA_PAD_CLAIM_RECHECK": {"category": "Controllers", "title": "Controller: claim the pad's events again if the first try had no window", "kind": "bool", "default": "1",
                "note": "[pad-claim] on (default): if there was no key window at app start, try again every 0.5 s (up to 40 times), and again when a scene becomes active or a controller connects. 0: as in 0.2.100."},
    "env.MADEIRA_POINTER_PREMOVE": {"category": "Windows, display & input", "title": "Trackpad taps and two/three-finger taps: move the pointer first", "kind": "bool", "default": "1",
                "note": "[tap-premove] pointer-premove (Half-Life 2 menus) on (default): trackpad tap, trackpad two-finger right click and Touch-mode right/middle taps move the pointer first and press env.MADEIRA_TAP_PREMOVE_MS later, as the Touch-mode left tap already does. 0: move and press back to back, as in 0.2.184."},
    "env.MADEIRA_QUEUE_KEEP_UPS": {"category": "Windows, display & input", "title": "Full input queue: keep button and key releases", "kind": "bool", "default": "1",
                "note": "[input-queue] input-queue-keep-ups on (default): when the 256-event input ring is full, a button-up or key-up makes room by dropping the oldest plain mouse move (else the oldest event), so a release is not lost (stuck button). The first 5 drops are logged. 0: the new event is dropped, as in 0.2.184."},
    "env.MADEIRA_TAP_PREMOVE_MS": {"category": "Windows, display & input", "title": "Touch mode tap: move the pointer first, press this many ms later", "kind": "int", "default": "80",
                "note": "[tap-premove] a single Touch-mode tap moves the pointer first, then presses this many milliseconds later (0 to 500). 0: move and press in one event, as in 0.2.100."},
    "env.MADEIRA_L4D2_WORKSHOP_SYNC": {"category": "Steam & Dock", "title": "Left 4 Dead 2: copy downloaded Workshop add-ons into addons", "kind": "bool", "default": "1",
                "note": "[l4d2-workshop-sync] Left 4 Dead 2 (550) only, on by default: before a Dock start, copy each Workshop item Steam has already downloaded to left4dead2/addons/workshop. 0 (madeira.cfg): as in 0.2.100."},
    "env.MADEIRA_DOCK_LAUNCH_FALLBACK": {"category": "Steam & Dock", "title": "Dock: no .exe launch option, take the best non-beta Windows one", "kind": "bool", "default": "1",
                "note": "[dock-launch-fallback] (tModLoader) on by default: when no launch option is an .exe on disk, use the best Windows option that is not a beta branch instead of option 0. 0 (madeira.cfg): option 0, as before."},
    "env.MADEIRA_MOUSE_STICK": {"category": "Windows, display & input", "title": "Touch controls: Mouse output for stick zones", "kind": "bool", "default": "1",
                "note": "[ctl-mouse-stick] on (default): a stick gesture zone can move the mouse. 0: Mouse is not offered and an existing Mouse zone sends nothing."},
    "env.MADEIRA_STICK_THRESHOLD": {"category": "Windows, display & input", "title": "Touch controls: extra action when a stick is pushed far", "kind": "bool", "default": "1",
                "note": "[ctl-threshold] on (default): a stick zone can hold one extra action past a set point. 0: no row, nothing sent."},
    "env.MADEIRA_GYRO_BUTTONS": {"category": "Controllers", "title": "Gyro aim: more activation buttons and a touch Gyro button", "kind": "bool", "default": "1",
                "note": "[ctl-gyro-button] on (default): RT, A, B, X, Y, L3, R3 and an on-screen Gyro button can turn gyro aim on. 0: new choices hidden; a saved new choice acts as Always."},
    "env.MADEIRA_PAD_LATCH": {"category": "Windows, display & input", "title": "Touch controls: Latch on controller buttons", "kind": "bool", "default": "1",
                "note": "[pad-latch] On (default): controller buttons (A, B, LB, RT, D-pad arrows, Start...) offer 'Latch (tap on, tap off)': one tap holds the button, the next lets go. Sticks never latch. 0: not offered; saved ones act as plain buttons."},
    "env.MADEIRA_TOUCH_DPAD8": {"category": "Windows, display & input", "title": "Touch controls: 8-way D-pad", "kind": "bool", "default": "1",
                "note": "[touch-dpad8] On (default): the Controller list offers '8-way', one round D-pad that also presses diagonals (two D-pad buttons at once) and lets the thumb roll between directions. 0: not offered; saved ones still work."},
    "env.MADEIRA_TOUCH_RAPID": {"category": "Windows, display & input", "title": "Touch controls: Rapid fire on key and mouse buttons", "kind": "bool", "default": "1",
                "note": "[ctl-rapid] On (default): key and mouse buttons offer 'Rapid fire (hold repeats)' with a presses-a-second slider (2-15): holding the button presses it again and again; with Latch, a tap starts and the next stops. 0: not offered; saved ones act as plain buttons."},
    "env.MADEIRA_TOUCH_LONG_PRESS": {"category": "Windows, display & input", "title": "Touch controls: Long press delay", "kind": "bool", "default": "1",
                "note": "[ctl-long] On (default): touch buttons offer a 'Long press delay' slider (Off to 1.5 s): a quick tap sends one short press, holding that long turns it into a held press; Latch and Rapid fire start at the long press. 0: not offered; saved ones act as plain buttons."},
    "env.MADEIRA_BUTTON_DRAG": {"category": "Windows, display & input", "title": "Touch controls: drag with a held button", "kind": "bool", "default": "0",
                "note": "[ctl-button-drag] Off by default. 1: key and mouse buttons offer 'Drag moves the mouse': hold L or R and slide to drag with it pressed."},
    "env.MADEIRA_BUTTON_SIZE_TOOLS": {"category": "Windows, display & input", "title": "Touch controls: typed size, same size as, duplicate", "kind": "bool", "default": "0",
                "note": "[ctl-size-tools] Off by default. 1: the button panel adds Type size, Same size as and Duplicate under Size."},
    # From domainus's Madeira fork.
    "env.MADEIRA_EA_ZLIB": {"category": "App & front end", "title": "Fast decoder for EA downloads",
                "kind": "bool", "default": "1", "sources": ["app/Madeira/SwiftEA/EADownloader.swift"],
                "note": "On (default): files of an EA download are unpacked with the system's zlib. 0: by Madeira's own "
                        "slower decoder, as before."},
    "env.MADEIRA_LOOK_CLICK_SIDES": {"category": "Windows, display & input", "title": "Touch controls: Look zone sides click", "kind": "bool", "default": "0",
                "note": "[ctl-look-sides] Off by default. 1: a Look zone can have left and right parts where a held finger presses that mouse button and then drags."},
    "env.MADEIRA_SWIPE_COUNT": {"category": "Windows, display & input", "title": "Touch controls: swipe counts number keys", "kind": "bool", "default": "0",
                "note": "[ctl-swipe-count] Off by default. 1: a Left/Right or Up/Down swipe zone can step number keys 1 to N back and forth (hotbars)."},
    "env.MADEIRA_LAYOUT_MANAGER": {"category": "Windows, display & input", "title": "Touch controls: manage layouts outside a game", "kind": "bool", "default": "0",
                "note": "[controls-layout] Off by default. 1: game page Touch layout row and Manage layouts (edit, copy, rename, delete without a game); a game on a custom layout starts with its current version."},
    "env.MADEIRA_BUTTON_LATCH": {"category": "Windows, display & input", "title": "Touch controls: latching buttons and a second action", "kind": "bool", "default": "1",
                "note": "[ctl-latch] on (default): on-screen key/mouse buttons can latch and send a second key or button. 0: options hidden and ignored."},
    "env.MADEIRA_BUTTON_STYLE": {"category": "Windows, display & input", "title": "Touch controls: button opacity and colour", "kind": "bool", "default": "1",
                "note": "Per-button opacity and colour (no log line). 0: ignored and not offered."},
    "env.MADEIRA_VCRT_PARENTS": {"category": "Wine server", "title": "Visual C++ ARM64 marker: leave parent registry keys ordinary", "kind": "bool", "default": "1",
                "note": "[vcrt-arm64] on (default): only the arm64 leaf is volatile, so installers can write Runtimes\\X64 (Little Nightmares vc_redist error 1627). Only exactly 0 turns it off: parents volatile too, as in 0.2.100."},
    "env.MADEIRA_ALIAS_TABLE_MAX": {"category": "FEX", "title": "Pool-alias table size", "kind": "int", "default": "1024",
                "note": "How many pool-alias entries FEX keeps (Fallout 4: the 256-entry table filled up). 1 to 1024; 256 is the old cap."},
    "env.MADEIRA_HALO_EXIT_RING": {"category": "FEX", "title": "Halo MCC: block ring dumped at exit (log only)", "kind": "bool", "default": "0",
                "note": "(game-only-probes) Off for every library game except Halo MCC, where Madeira leaves it on; a line here or in the game's own config still wins. env.MADEIRA_GAME_ONLY_PROBES = 0 puts the old behaviour (on for every game) back. [halo-mcc-exit-ring-1] on (default): MCC-Win64-Shipping.exe keeps the last translated blocks and logs them at exit. 0: off."},
    "env.MADEIRA_DOCK_INSTALL_DIR_WAIT": {"category": "Steam & Dock", "title": "Dock: wait for Steam's install folder before error 41", "kind": "bool", "default": "1",
                "note": "On (default): ask again every 500 ms for up to 10 s when Steam's install folder does not match yet, and log both paths. 0: as before."},
    "env.MADEIRA_POOL_OCCUPANTS": {"category": "Memory", "title": "Log what fills the JIT pool window (log only)", "kind": "bool", "default": "1",
                "note": "[pool-occupants] on (default): one line per large mapping below the pool window at start. 0: off."},
    "env.MADEIRA_MID_MAP": {"category": "Memory", "title": "Log what occupies 12 to 64 GB of the address map (log only)", "kind": "bool", "default": "1",
                "note": "[mid-map] on (default): runs and free gaps of 64 MB or more in 12-64 GB, at app start and before the JIT pool request. 0: off."},
    "env.MADEIRA_VERSION_LINE": {"category": "App & front end", "title": "Settings > About: version line", "kind": "bool", "default": "1",
                "note": "On (default): the About page shows the version and build number. 0: section hidden."},
    "env.MADEIRA_UPDATE_CHECK": {"category": "App & front end", "title": "Settings > About: check for a newer public build", "kind": "bool", "default": "1",
                "note": "On (default): opening About fetches the public apps.json once and says if a newer build exists. 0: no network."},
    "env.MADEIRA_EXTRA_MODULES": {"category": "Wine core (ntdll)", "title": "Extra Wine DLLs and programs", "kind": "bool", "default": "0",
                "note": "[extra-modules] off (default). 1: about 280 extra 64-bit Wine DLLs (e.g. quartz, mshtml, kerberos, gamingtcui) and programs (msiexec, regsvr32, rundll32 ...) become visible to games. Off again: 0, or no line; links left by an earlier session are removed. Works in a game's own config or madeira.cfg."},
    "env.MADEIRA_ARIAL_FONT": {"category": "Wine core (ntdll)", "title": "Add an Arial-named fallback font", "kind": "bool", "default": "0",
                "note": "Off (default). 1: copy the bundled Liberation Sans, renamed to the family Arial, into C:\\\\windows\\\\Fonts at launch unless a real Arial is there (RimWorld blank menu text). 0 does not remove copies already made."},
    "env.MADEIRA_CORE_FONTS": {"category": "Wine core (ntdll)", "title": "Add fonts with the common Windows font names", "kind": "choice", "default": "0",
                "choices": [("0", "Off (default)"), ("1", "Times New Roman, Courier New, Arial"), ("2", "Also Segoe UI and Georgia (no Cyrillic)")],
                "note": "[core-fonts] Off (default). 1: at launch, copy free fonts named Times New Roman, Courier New and Arial (all styles; Liberation 2.1.5, SIL OFL 1.1) into C:\\\\windows\\\\Fonts unless a real font of that name is there. 2: also Segoe UI (Selawik) and Georgia (Gelasio), which have no Cyrillic. 0 removes the copies again."},
    "env.MADEIRA_BSD_SOCKETS": {"category": "Wine core (ntdll)", "title": "Wine: sockets that behave like the host's", "kind": "bool", "default": "1",
                "note": "[bsd-sockets] (Overwatch 2): on (default): socket calls (connect, send, shutdown and the wait for a connection) follow the host's own behaviour, which Overwatch 2's network code expects. Credit: BOR1NG (Avery Felts), MetalSharp-Wine patch 0155, LGPL-2.1. 0: as before."},
    "env.MADEIRA_EC_ISEC_BOUND": {"category": "Wine core (ntdll)", "title": "Wine: bound a program's section-table lookup", "kind": "bool", "default": "1",
                "note": "[isec-bound] (Overwatch 2): on (default): a lookup of the image section that holds an address stops at the image's own section count. Credit: BOR1NG (Avery Felts), MetalSharp-Wine 554d343543, LGPL-2.1. 0: as before."},
    "env.MADEIRA_FEX_POP_RSP_FAULT": {"category": "x86 emulation (FEX)", "title": "FEX: POP into a stack-relative address that faults", "kind": "bool", "default": "1",
                "note": "[pop-rsp-fault] (Overwatch 2): on (default): a POP whose memory operand faults is resumed with RSP in the right place, not off by the operand size. Credit: BOR1NG (Avery Felts), MetalSharp-Wine FEX patch 0003, MIT. 0: the old single path."},
    "env.MADEIRA_FEX_X87_FLAGS": {"category": "x86 emulation (FEX)", "title": "FEX: x87 exception flags", "kind": "bool", "default": "1",
                "note": "[x87-flags] (Overwatch 2): on (default): the x87 exception flags in the status word are kept as real x87 hardware keeps them. Credit: BOR1NG (Avery Felts), MetalSharp-Wine FEX patch 0006, MIT. 0: as before."},
    "env.MADEIRA_EC_X87_CTX": {"category": "x86 emulation (FEX)", "title": "FEX: x87 control in a thread context", "kind": "bool", "default": "1",
                "note": "[x87-ctx] (Overwatch 2): on (default): the x87 control and status words go through a 64-bit thread context, which has no room for them, so x87 precision is kept across an exception. Affects x87 precision for all 64-bit games. Credit: BOR1NG (Avery Felts), MetalSharp-Wine FEX patch 0033, MIT. 0: as before."},
    "env.MADEIRA_EC_DF_CTX": {"category": "x86 emulation (FEX)", "title": "FEX: the direction flag in a thread context", "kind": "bool", "default": "1",
                "note": "[df-ctx] (Overwatch 2): on (default): the direction flag (DF) is written through at once and carried in a thread context. Credit: BOR1NG (Avery Felts), MetalSharp-Wine FEX patch 0004, MIT. 0: as before."},
    "env.MADEIRA_FLUSH_OWN_LOCK": {"category": "x86 emulation (FEX)", "title": "FEX: skip its own code flushes under the invalidation lock", "kind": "bool", "default": "1",
                "note": "[flush-own-lock]: on (default): when FEX flushes its own translated code (a block unlinked while code is being invalidated) and wine passes the flush back to it, FEX returns at once instead of waiting for its thread lock. Before, that wait and a write fault on another thread waited on each other forever (PvZ Fusion with MelonLoader froze 24 to 100 s in, Test 8 logs, Nov 10). 0: the old wait. Read once per process."},
    "env.MADEIRA_FEX_PRELOADED_IMAGES": {"category": "x86 emulation (FEX)", "title": "FEX: record images loaded before it starts", "kind": "bool", "default": "1",
                "note": "ml2260: on (default): when FEX starts in a 64-bit process it records the code sections of every image already loaded (kernel32, kernelbase, ucrtbase are mapped for it before its notifications work). Before, their x64 export thunks were not known as code: a 64-bit x64 program's call into one ended it with c0000005 (log 120: the DirectX redistributable's x64 helper, at its first kernel32 call). 0: as before."},
    "env.MADEIRA_EPIC_LAUNCHER_PARENT": {"category": "App & front end", "title": "Start Epic games under the Epic client's name", "kind": "bool", "default": "1",
                "note": "ml2320: on (default): an Epic library game's x64 program starts as the child of C:\\windows\\system32\\EpicGamesLauncher.exe (build/epic-parent: starts its command line, waits, returns its exit code; not the Epic client, no window, no network), as it does under the Epic client on Windows. A publisher's launcher that did not find a process with that name treated the Epic copy as not owned and showed its store page (testers' log, 2026-10-31: a publisher's launcher started by an Epic copy said 'Failed to relaunch from third party platform' and offered the game for sale; Heroic does the same for that launcher). A batch or a 32-bit program starts as before. 0: the program starts directly."},
    "env.MADEIRA_STORE_STEAM_IDENTITY": {"category": "App & front end", "title": "Give games from other stores the fixed Steam identity", "kind": "bool", "default": "0",
                "note": "ml2310: off (default): a game from another store (an Epic library entry) starts without the fixed Steam identity (SteamAppId, SteamGameId, SteamAppPath) every other launch outside Madeira Dock gets. With it, a game's launcher took its Steam path, its Steam API start failed and it showed only an error (testers' log, 2026-10-31: a publisher's launcher started by an Epic copy, 'Steam failed to initialize'). 1: publishes it as before."},
    "env.MADEIRA_RESPAWN_GUARD": {"category": "Wine core (ntdll)", "title": "Stop a program that keeps restarting itself", "kind": "bool", "default": "1",
                "note": "respawn-guard, default on: when a program starts a new copy of itself after 3 earlier copies of it each closed within 6 s of starting (inside 60 s), that start is refused, the log says [respawn-guard], and after the session the player is told; nothing else changes. Copies with --type= on their command line (Chromium/CEF helpers such as Battle.net's) and other programs never count (Fallout: New Vegas with FalloutNV.exe in the launcher's place started itself 32 times until a copy ran out of memory). 0: no check (old behaviour)."},
    # (external-validate-stat) app/Madeira/ExternalDrives.swift validateRoot + ExternalStorage.swift ExternalStorageIdentity.verify.
    "env.MADEIRA_EXTERNAL_STAT_VALIDATE": {"category": "App & front end", "title": "Check external drives with stat (no app freeze on a stuck drive)", "kind": "bool", "default": "1",
                "note": "On by default. The drive check at launch uses stat()/lstat() instead of URL resource values, which hold a process-wide lock while a stuck drive answers, freezing the main thread until the launch watchdog kills the app (190, exFAT drive). 0: the old URL calls."},
    # (external-late-drives) app/Madeira/ExternalDrives.swift openLate/openNow/reopenPicked.
    "env.MADEIRA_EXTERNAL_LATE_DRIVES": {"category": "App & front end", "title": "Open drives plugged in after Madeira started", "kind": "bool", "default": "1",
                "note": "On by default. A saved drive that was missing at app start is tried again every 5 s while Madeira is on screen and no game runs, on coming back to Madeira, on Play and when a Steam download starts; picking a saved folder again renews it instead of adding it twice. 0: drives open at app start and at a game's start only, as before."},
    # (browser-link-open) app/Madeira/Library.swift ExecutableBrowser.
    "env.MADEIRA_BROWSER_FOLLOW_LINKS": {"category": "App & front end", "title": "Open added drives in Add a Game", "kind": "bool", "default": "1",
                "note": "On by default. A drive or folder added in Settings is a link inside drive_c/External; Add a Game now lists what the link points at. 0: the old way, which stops with \"The file couldn't be opened\"."},
    "env.MADEIRA_EXTERNAL_NESTED_LOG": {"category": "App & front end", "title": "Log nested drive libraries", "kind": "bool", "default": "1",
                "note": "Drive libraries: the log names a Steam library that sits inside another listed library on the same drive (both are written to libraryfolders.vdf; Valve's client may keep only one; DJMAX RESPECT V code 41, Sentry Nov 16). Log only. 0 leaves the line out."},
    "env.MADEIRA_DOTNET10": {"category": "App & front end", "title": ".NET 10 runtime in Settings", "kind": "bool", "default": "1",
                "note": "Default on: Settings > Runtimes shows .NET 10 Desktop Runtime, which downloads Microsoft's .NET 10.0.9 x64 zips (base runtime + Windows Desktop runtime, size and SHA-512 pinned), and unpacks them into the prefix at C:\\Program Files\\dotnet\\x64 for .NET 10 programs (Emuera). 0: the section is hidden. Logged as [dotnet10]."},
    "env.MADEIRA_STEAM_FIXED_IDENTITY": {"category": "App & front end", "title": "Give this game the fixed Steam identity", "kind": "bool", "default": "1",
                "note": "on (default): a game started outside Madeira Dock and not through Steam's \"The game\" start gets the bridge's fixed Steam identity (SteamAppId 356400, SteamGameId, SteamAppPath = Thumper's folder). A game with its own Steam wrapper then sees another title's app ID. Seasons after Fall quits by itself with exit code 0 after about 90 s with it (testers' logs, 2026-11-15). 0, in that game's own config: no Steam identity is published for this game."},
    "env.MADEIRA_WIDE_MONITOR": {"category": "App & front end", "title": "Never a screen narrower than 16:9 (this game)", "kind": "text", "default": "0",
                "note": "1, in a game's own config: a Resolution narrower than 16:9 (an iPad's default 1152x800, 4:3) starts as the 16:9 size nearest in pixels (1280x720). Resident Evil Requiem's Demo looked up its screen without end at 1152x800 (0.2.232, iPad13,16). 720 (ow2-screen): the same, but never fewer than 720 lines (944x656 starts as 1280x720, not 960x540); in Overwatch's, Battle.net's and its installer's lists. Off (default): the Resolution as chosen."},
    "env.MADEIRA_NO_STEAM_IDENTITY": {"category": "App & front end", "title": "", "kind": "text", "default": "",
                "note": "set by the library for one launch of a game from another store; not a setting"},
    "env.MADEIRA_THREAD_REAP_CHECKED": {"category": "Exceptions & threads", "title": "Check the previous exited thread before freeing it", "kind": "bool", "default": "1",
                "note": "ml2290: on (default): a thread that exits frees the previous exited thread's stacks only after finding that thread, by its process, thread id and pthread, in the live TEB list (the hand-off env.MADEIRA_EA_CEF = 1 already used). 32-bit processes started one after another can get the same window and TEB addresses; the unchecked hand-off then made a new thread free its own kernel stack at exit and hang there holding the memory lock (testers' log, 2026-10-31: a launcher installer's second VC++ redistributable, the installer waiting on that thread forever). 0: the upstream hand-off, unless MADEIRA_EA_CEF = 1."},
    "env.MADEIRA_EC_NATIVE_CHILD": {"category": "Wine core (ntdll)", "title": "Start aarch64 programs in a 64-bit x86 session", "kind": "bool", "default": "0",
                "note": "ml2280: off (default): an aarch64 program (services.exe, cmd.exe, conhost.exe) started in a session whose first program is 64-bit x86 (ARM64EC) is refused and CreateProcess fails at once. The session's ntdll loads the emulator into it and its threads have no CPU area, so it crashed at its first executable allocation and its exception path faulted until the storm handler ended it (testers' log, 2026-10-28: services.exe started on demand for a launcher installer, twice, 20 s each). A game that needs one starts in the Wine desktop. 1: starts them anyway; MADEIRA_EC_CONHOST=1 still lets conhost.exe through."},
    "env.MADEIRA_EC_WOW_NTDLL": {"category": "Wine core (ntdll)", "title": "Give 32-bit helper programs of a 64-bit game their own ntdll", "kind": "choice",
                "note": "[ec-wow-ntdll]: a 32-bit program started by a 64-bit x86 game that Madeira started directly got a copy of the game's ARM64EC ntdll, which its 64-bit side cannot use, and ended with 0xC00000FD (Fallout: New Vegas launcher from Epic, People Playground's mod compiler). Unset (default): only those programs get an aarch64 ntdll of their own. 1: every 32-bit program of the session does. 0: none, as before.",
                "choices": [("", "Listed programs only (default)"), ("1", "Every 32-bit program"), ("0", "Off")]},
    "env.MADEIRA_SCM_ON_DEMAND": {"category": "Wine libraries", "title": "Start the service manager when a program needs it", "kind": "bool", "default": "1",
                "note": "ml2270: on (default): when a 64-bit program opens the service manager and services.exe is not running (the session did not start Windows services first), sechost starts it once per process, waits up to 20 s for its pipe and asks again. Before, the call failed: a game from another store whose first start runs a launcher installer could not register the launcher's service and the installer stopped (testers' logs, 2026-10-28: a publisher's launcher installer run by an Epic copy's first start). 0: as before."},
    "env.MADEIRA_WOW_AREA_BY_REQUEST": {"category": "Memory & JIT pool", "title": "32-bit windows: judge a merged area by the request", "kind": "bool", "default": "1",
                "note": "ml2220: on (default): when two adjacent guest windows' reserved areas have merged into one (a slot carved from the holdback beside slot 0), a 32-bit process's allocation is judged by the window that holds its request. Before, the first window in the merged area decided, the second process was refused its own window and failed to create its TEB (every second concurrent 32-bit process of a session). 0: as before."},
    "env.MADEIRA_WOW_KEEP_ALERT": {"category": "Synchronisation", "title": "32-bit games: keep wake-ups meant for the game", "kind": "bool", "default": "1",
                "note": "[wow-alert] (wow-keep-alert, wow-keep-alert-all) On by default. When the emulator waits for one of its own locks on a 32-bit game's thread, a wake-up meant for the game is handed back to it. Before, it was used up and that thread slept forever on a free lock (FINAL FANTASY X/X-2 HD Remaster, build 221: still picture after 6 frames). 0: as before.", "sources": ["wine/dlls/ntdll/sync.c"]},
    "env.MADEIRA_SUSPEND_LOCK_SAFE": {"category": "Exceptions & threads", "title": "Pause threads fully: not while they hold an engine lock", "kind": "bool", "default": "0",
                "note": "[suspend-safe] (suspend-lock-safe) Off by default; only does something together with env.MADEIRA_REAL_SUSPEND = 1 (Unity IL2CPP games). 1: a thread that holds one of the emulator's own locks runs on until it lets go, then it is paused, half a second at most. Before, the game's memory cleanup could pause it with the lock held and then wait for that lock itself: a still picture for good (Cat Mail Co., Football Manager 27, STORY OF SEASONS: Grand Bazaar). 0: as before.", "sources": ["build/wineserver/mach_ios.c"]},
    "env.MADEIRA_WOW_AFFINITY32": {"category": "Exceptions & threads", "title": "32-bit thread group affinity", "kind": "bool", "default": "1",
                "note": "ml2210: on (default): a 32-bit program's GROUP_AFFINITY thread attribute (12 bytes, a 32-bit mask) is decoded field by field when the thread is created; read as the 16-byte native struct, NtCreateThreadEx failed with c000000d and a 32-bit Chromium's thread pool threw. 0: read as before."},
    "env.MADEIRA_STEAM_ALLOW_CRASHPAD": {"category": "Steam & Dock", "title": "Steam web helper: allow its crash reporter", "kind": "bool", "default": "0",
                "note": "ml2210: 1 (the Steam Big Picture list) lets steamwebhelper.exe start exactly one kind of child, --type=crashpad-handler, with its command line unchanged; without it the 32-bit web helper ends itself at start (crash server failed to launch). Every other --type= child stays refused. Off (default): all are refused."},
    "env.MADEIRA_BIG_PICTURE_PIN": {"category": "Steam & Dock", "title": "Big Picture: keep the installed 32-bit client", "kind": "bool", "default": "1",
                "note": "ml2210: on (default): once Big Picture's folder holds the 32-bit client's web helper (bin/cef/cef.win7), steam.exe starts with -nobootstrapperupdate -skipinitialbootstrap, so it cannot move itself to the 64-bit client, whose CEF pools do not fit the address space. 0: Steam updates itself at every start, as before."},
    "donor-pool-kind": {"category": "Memory & JIT pool", "title": "Donor pool memory kind", "kind": "choice",
                "note": "ml1152: how the extension creates each donated region. ledger (the default): a named memory entry tagged to the extension's ledger. purgeable: a purgeable allocation in the extension named by a memory entry (the way MeloNX donates RAM). Everything else in the tier is the same, so the two can be compared.",
                "choices": [("", "Ledger-tagged entry (default)"), ("purgeable", "Purgeable allocation")]},
    "env.MADEIRA_DISPLAY_SYNC": {"category": "Windows, display & input", "title": "Metal layer: keep display sync", "kind": "bool", "default": "0",
                "note": "ml2021 A/B: 1 leaves the game's Metal layer in CoreAnimation's display-sync scheduling. Off (the default) sets the private displaySyncEnabled=false (the MeloNX pattern, 2026-07-03). For a title parked 18-72 ms a frame in nextDrawable with the display link honoured at 120 Hz, this is one of the two suspects for late drawables (the other: env.MADEIRA_PROMOTE_KICK)."},
    "env.MADEIRA_PROMOTE_KICK": {"category": "Windows, display & input", "title": "Display link: commit a transaction per tick", "kind": "bool", "default": "0",
                "note": "ml2021 experiment: 1 adds a one-pixel layer whose opacity alternates on every display-link tick, so each tick commits a CoreAnimation transaction. For a title parked 80 ms a frame in nextDrawable with the 120 Hz link armed: if the waits fall with this on, the compositor needed a transaction, not an intent."},
    "donor-pool-guard": {"category": "Memory & JIT pool", "title": "Donor pool: memory-pressure guard", "kind": "choice",
                "note": "ml2021: what iOS's memory-pressure notification does to the pool. Unset: nothing, the pool is spent like MeloNX's (on an 8 GB phone the critical notification refused 502 takes and left 2.6 GB of the pool unused while the title's own memory, compressed, filled the app's limit; donated pages are the extension's to compress, not the app's). 1: a critical notification stops takes. 2: warning and critical (the old behaviour).",
                "choices": [("", "Off (spend the pool)"), ("1", "Stop at critical pressure"), ("2", "Stop at warning")]},
    "env.MADEIRA_DONOR_WINDOWS": {"category": "Memory & JIT pool", "title": "Donor pool: permanent region windows", "kind": "bool", "default": "0",
                "note": "ml2021: 1 maps every donated region into the address space when it is registered, as the first port did. Off (the default) maps only the range being freed, for its zeroing: the permanent windows were placed before Wine held the 32-bit guest-window slot and took it, so 32-bit programs failed at guest-window-reserve."},
    "env.MADEIRA_DONOR_POOL_MARGIN_MB": {"category": "Memory & JIT pool", "title": "Donor pool free-RAM margin (MB)",
                "note": "ml1150: the donor pool takes no more memory while the host's free RAM is below this many MB. Off (0) since ml2021: iOS keeps free RAM low on purpose, so 1024 and then 256 refused most takes on device; the memory-pressure notification alone guards. Set 256 to restore the old floor."},
    "env.MADEIRA_SWAP_X64_CHURN": {"category": "Memory & JIT pool", "title": "Swap tier: churn filter for 64-bit programs beside a 32-bit one", "kind": "bool", "default": "0",
                "note": "ml2021: off (the default) sends a 64-bit program's short-lived allocation sizes to the swap file too while a 32-bit program is in the session, instead of leaving them anonymous (the ml1258 churn filter): beside a 32-bit title the launcher chain is idle, and its anonymous pages were compressed into the footprint. 1 keeps the filter for them."},
    "swap-x64": {"category": "Memory & JIT pool", "title": "Swap tier: where 64-bit programs go first", "kind": "choice",
                "note": "ml2021: the stage a 64-bit program's memory takes first; the other is the fallback. Unset: the swap file while a 32-bit program is in the session (a guest window held or in use), so the kernel can evict the launcher chain's idle pages and the donor pool stays for the 32-bit program, which may not use the file; donor RAM first otherwise. 1: donor RAM first, always (the old behaviour). 2: the swap file first, always.",
                "choices": [("", "File while a 32-bit program runs, else donor RAM"), ("1", "Donor RAM first"), ("2", "Swap file first")]},
    "swap-wow64": {"category": "Memory & JIT pool", "title": "Swap tier for 32-bit programs", "kind": "choice",
                "note": "ml2021: what the tier may do with memory a 32-bit program commits (inside its WoW64 guest window). Unset: donor RAM only, the memory stays ordinary RAM when the pool has none; it never goes to the swap file, which paged a 32-bit title's heap in and out of flash and froze it for seconds at a time. 1: donor RAM, then the swap file, like 64-bit programs (the old behaviour). 2: never tiered. The 64-bit launcher and helpers next to it still use the pool and the file.",
                "choices": [("", "Donor RAM only (default)"), ("1", "Donor RAM, then the swap file"), ("2", "Never tiered (RAM only)")]},
    "swap-mb": { "note": "Moves game data to a file on this device's storage when memory runs short, up to this size. Off by default; read at launch.", "category": "Memory & JIT pool","title": "Swap tier size", "kind": "choice",
                "choices": [("", "Off"), ("1024", "1 GB"), ("2048", "2 GB"), ("3072", "3 GB"), ("4096", "4 GB")]},
    "env.MADEIRA_SWAP_COVERAGE": {"category": "Memory & JIT pool", "note": "Which allocations the swap tier backs with its file (only when the tier is on). Large allocations (classic, the default): single 8 MB+ commits in the guest band. All allocations of 1 MB+ (blocks). 1 MB+ and overflow (wide): blocks plus allocations outside the band and fresh reservations. Whole reservations 4 MB+ (broad, ml1257): every new reservation of at least swap-min-mb (4 MB) below FEX's band backed whole when made, holes punched on decommit, swap-mb caps the disk it uses (a soft cap, checked when a block is backed). Unset: broad if swap-mode = 2, else classic.", "title": "Swap tier coverage", "kind": "choice",
                "choices": [("", "Large allocations (8 MB+)"), ("blocks", "All allocations of 1 MB+"), ("wide", "1 MB+ and overflow"), ("broad", "Whole reservations 4 MB+ (broad)")]},
    "swap-mode": {"category": "Memory & JIT pool", "title": "Swap tier mode (2 = broad)",
                "note": "2 selects broad swap coverage (ml1257) when env.MADEIRA_SWAP_COVERAGE is unset; any other value, classic. The coverage key wins when set."},
    "swap-min-mb": {"category": "Memory & JIT pool", "title": "Swap tier floor (MB)",
                "note": "The smallest allocation the swap tier backs (ml1257): 8 MB in classic, 1 MB in blocks and wide, 4 MB in broad unless set. MADEIRA_SWAP_MIN_KB overrides it for blocks, wide and broad."},
    "inproc-sync": { "category": "Synchronisation","title": "Madsync (in-process sync)", "default": "0",
                "note": "1 selects madsync (Settings > Sync engine > Madsync). Unset: fastsync, the default engine; 0 without env.MADEIRA_FASTSYNC: Wine standard sync."},
    "env.MADEIRA_FASTSYNC": {"category": "Synchronisation", "title": "Fastsync (in-process sync, default)", "kind": "choice",
                "note": "Fastsync is the default engine: with neither this nor inproc-sync set, the app exports auto. Settings > Sync engine > Fastsync removes both keys. Never runs while madsync is on. auto arms the fast wake path on heavy event traffic, 1 from the start, cells only answers polls, 0 is off.",
                "choices": [("", "Default (auto)"), ("auto", "Auto"), ("1", "On"), ("cells", "Poll answers only"), ("0", "Off")]},
    # Read by winemetal (the DXGI budget) and, for the opt-in D3DKMT adapter, by
    # build/win32u-unix/d3dkmt_ios.c; keep the DXMT category and note.
    "vram-mb": {"title": "Video memory budget (MB)", "category": "Direct3D 9/10/11 (DXMT)",
                "note": "ml1095: madeira.cfg vram-mb = N"},
    "pool": { "category": "Memory & JIT pool","title": "JIT pool size (MB)"},
    "totalphys": { "category": "Memory & JIT pool","title": "Reported physical memory (MB)",
                "note": "ml1095: madeira.cfg totalphys = N. 0 (default): Madeira's memory limit. N: Windows programs are told "
                        "N MB of physical memory, above the device's RAM too (totalphys-raise), for a game that refuses "
                        "to start below its minimum. Only the number changes."},
    "eco": { "note": 'Runs guest threads at a lower iOS QoS class so the system favours efficiency and saves power; can cost speed. Class chosen by eco-qos.',"title": "Eco scheduling"},
    "eco-qos": {"title": "Eco QoS class", "kind": "choice", "note": "The QoS class guest threads run at while eco is on.",
                "choices": [("", "Utility (default)"), ("background", "Background"), ("initiated", "User initiated")]},
    "env.MADEIRA_WG_VIDEO_AHEAD": {"title": "Media: decode video ahead (32-bit programs)",
                "kind": "bool", "default": "0",
                "note": "Off by default. 1: each video stream of a movie decodes ahead on a thread of its own, so the sound is not held "
                        "up behind a picture (Senren*Banka). 0: on the thread that asks for it."},
    "env.MADEIRA_WG_BACKPRESSURE": {"title": "Media: a slow movie reader holds the file reader back", "kind": "bool", "default": "1",
                "note": "On by default. When a movie's picture is read more slowly than its sound, the reader waits after 16 MB "
                        "instead of dropping pictures after 64 MB. 0: as before."},
    "env.MADEIRA_WG_COMPRESSED": {"title": "Media: compressed WMV/WMA samples (32-bit programs)",
                "note": "0 refuses the WM reader's compressed samples of an ASF again; by default an application that "
                        "decodes them itself (KiriKiri's movie plugin, through the WMV/WMA decoder DMOs) gets the file's packets."},
    "env.MADEIRA_WG_WMV_TRANSFORM": {"title": "Media: WMV video decoder",
                "note": "0 refuses the Windows Media video transform again, as before: the WMVideo Decoder DMO and MFT cannot be "
                        "created. By default they decode WMV1/2/3, WMVA and WVC1 with libavcodec. WMA is unaffected."},
    "env.MADEIRA_WG_VIDEO": {"title": "Media: MP4 video (32-bit programs)",
                "note": "0 limits the media parser to MP3/WAV; by default MP4 with H.264/HEVC video decodes through VideoToolbox."},
    "env.MADEIRA_WOW_RWX_PLAIN": {"category": "Memory & JIT pool", "note": "Unset: a 32-bit window's anonymous RWX memory is plain read/write to the host once Wine Mono's libmono-2.0-x86.dll is mapped there (ml1279/ml1282). 1: in every 32-bit window. 0: never (stores go through the JIT pool's alias, and FEX's Mono bridge stays off)."},
    "env.MADEIRA_X64_RWX_PLAIN": {"category": "Memory & JIT pool", "note": "Unset: a 64-bit program's anonymous RWX memory is plain read/write to the host once Unity's mono-2.0-bdwgc.dll is mapped. 1: in every 64-bit process. 0: never (stores go through the JIT pool's alias)."},
    "env.MADEIRA_WINEMONO_BRIDGE": {"note": "FEX's Mono backpatcher bridge (ml712). On by itself for Wine Mono, 32- and 64-bit (ml1282/ml1286); for the 32-bit runtime in a guest window it also turns SMC detection off once the backpatcher is found (ml1280). 0 keeps it off."},
    "env.MADEIRA_MONO_DEFAULTS": {"category": "Wine libraries", "note": "Wine Mono, 32- and 64-bit: mscoree sets MONO_THREADS_SUSPEND=coop and adds keep-delegates to MONO_DEBUG before Mono loads, and puts the previous values back once Mono has read them (ml1282); values already set win. 0 sets nothing."},
    "cpu-count": {"title": "Reported CPU count (0 = device)"},
    "desktop-size": {"title": "Virtual desktop size (WxH)",
                     "note": "The developer interface's Wine desktop size (ml1127); its Resolution menu writes it (ml1157). Madeira Dock sessions without a game's Resolution use it too. Unset: this screen's shape at 1280x720's pixel count (ml1172: 1408x648 on a 19.5:9 iPhone, 1152x800 on an 11-inch iPad). Applies at the next app start."},
    "d3d9": {"title": "Direct3D 9 frontend", "kind": "choice",
             "choices": [("", "Default (emulated)"), ("native", "Native ARM64 frontend"),
                         ("wined3d", "Wine wined3d on OpenGL (Zink)")],
             "note": "Unset or \"emulated\": DXMT's D3D9 frontend, translated by FEX in 32-bit programs (x64 programs "
                     "always get DXMT's native ARM64EC build). \"native\": 32-bit programs run DXMT's frontend as native "
                     "ARM64 code. \"wined3d\": 32- and 64-bit programs get Wine's own d3d9 on wined3d's OpenGL renderer "
                     "(opengl32 on Zink/MoltenVK; needs gl-backend = zink, the default when the bundle has gl/)."},
    "fence-chain": {"title": "D3D12 fence chain mode"},
    "async-reset-wait": {"title": "D3D12 command list reset notifications",
                         "note": "With async-submit = 1, set this to 1 to sleep until the worker finishes replaying "
                                 "a command list. Falls back to polling on timeout. Off by default."},
    "async-submit": {"title": "D3D12 asynchronous submission",
                     "note": "Set to 1 to replay submitted command lists on a separate queue worker. Off by default."},
    "upload-swap": {"title": "D3D12 upload buffers on file-backed memory"},
    "d3d12-typed-uav-load": {"title": "D3D12 typed UAV loads (report support)"},
    # The Vulkan routes: vkd3d-proton for Direct3D 12, DXVK for Direct3D 10/11 and the
    # Vulkan library (WineProcessBridge.m, madeira_setup_vulkan; docs/BUILDING.md
    # "winevulkan and vkd3d-proton", docs/DXVK.md).
    "d3d11": {"category": "Vulkan routes", "title": "Direct3D 10/11 runtime (x64)", "kind": "choice",
              "choices": [("", "DXMT (default)"), ("dxvk", "DXVK on Vulkan")],
              "note": "Unset: DXMT, Direct3D 10/11 on Metal. \"dxvk\": this session's d3d11.dll, d3d10core.dll and "
                      "dxgi.dll are DXVK's (Direct3D 10/11 and DXGI on Vulkan, the bundle's vulkan/ folder), replacing "
                      "DXMT for Direct3D 10/11 and DXGI; Vulkan is on (see vulkan). DXVK's DXGI only presents for Vulkan "
                      "devices, so Direct3D 12 pairs with vkd3d-proton: with d3d12 unset this implies d3d12 = vkd3d. "
                      "x64 programs only; read at session start; also from a game's own lines. Experimental, not "
                      "device-tested."},
    "d3d12": {"category": "Vulkan routes", "title": "Direct3D 12 runtime (x64)", "kind": "choice",
              "choices": [("", "madeira-d3d12 (default)"), ("vkd3d", "vkd3d-proton on Vulkan")],
              "note": "Unset: madeira-d3d12, Direct3D 12 on Metal. \"vkd3d\": this session's d3d12.dll and d3d12core.dll "
                      "are vkd3d-proton's (Direct3D 12 on Vulkan, the bundle's vulkan/ folder) and Vulkan is on (see "
                      "vulkan). x64 programs only; read at session start; also from a game's own lines. Not "
                      "device-tested. \"1\" (ml1095, developer) runs madeira-d3d12's shader converter canary at app start."},
    "d3d11-package": {"category": "Vulkan routes", "title": "DXVK package for this game", "kind": "text",
                      "note": "wcp-import: the name of an imported DXVK .wcp package (Mods page, Graphics packages). With d3d11 = dxvk "
                              "this game's d3d11.dll, d3d10core.dll and dxgi.dll come from that package instead of the app's own. "
                              "Unset, or a package that is missing, uses the app's. Per game; read at session start. Experimental."},
    "d3d12-package": {"category": "Vulkan routes", "title": "vkd3d-proton package for this game", "kind": "text",
                      "note": "wcp-import: the name of an imported vkd3d-proton .wcp package. With d3d12 = vkd3d (or d3d11 = dxvk) "
                              "this game's d3d12.dll and d3d12core.dll come from that package instead of the app's own. Unset, or a "
                              "package that is missing, uses the app's. Per game; read at session start. Experimental."},
    "env.MADEIRA_ASPECT_MODS": {"category": "App & front end", "title": "Aspect ratio mods", "kind": "bool", "default": "1",
                                "note": "On (default): the Mods page of a game in the list offers its aspect ratio mod. 0: the card is "
                                        "hidden; a mod already added stays in the Installed list, with its switch and Remove."},
    "env.MADEIRA_WCP_IMPORT": {"category": "Vulkan routes", "title": "Import graphics packages (.wcp)", "kind": "bool", "default": "1",
                               "note": "On (default): the Mods page can import DXVK / vkd3d-proton .wcp packages and a game's "
                                       "d3d11-package / d3d12-package lines are used. 0: the section is hidden and the lines are ignored."},
    "vulkan": {"category": "Vulkan routes", "title": "Vulkan library (x64)", "kind": "choice",
               "choices": [("", "Off, MoltenVK with d3d12 = vkd3d or d3d11 = dxvk"), ("moltenvk", "MoltenVK"),
                           ("kosmickrisp", "KosmicKrisp"), ("metalvulkan", "MetalVulkan 14.0 (BOR1NG)"), ("off", "Off")],
               "note": "The Vulkan driver Wine's winevulkan loads: moltenvk = gl/libMoltenVK.dylib (the one Zink uses), "
                       "kosmickrisp = gl/libvulkan_kosmickrisp.dylib, metalvulkan = gl/libvulkan_metalvulkan.dylib (MetalVulkan 14.0 by BOR1NG, AGPL-3.0; env.MADEIRA_METALVULKAN = 0 uses MoltenVK instead), or a .dylib path (absolute or bundle-relative). "
                       "Setting it turns Vulkan on for x64 programs (vulkan-1.dll and winevulkan.dll in the prefix); "
                       "unset, Vulkan is off unless d3d12 = vkd3d or d3d11 = dxvk. Read at session start; also from a "
                       "game's own lines."},
    "env.VKD3D_DEBUG": {"category": "Vulkan routes", "title": "vkd3d-proton log level",
               "note": "vkd3d-proton's log: none, err, warn, fixme (default), info, trace. Passed to the Windows "
                       "environment like any env line; only with d3d12 = vkd3d."},
    "env.VKD3D_SHADER_DEBUG": {"category": "Vulkan routes", "title": "vkd3d-proton shader log level",
               "note": "The shader translators' log level (none, err, warn, fixme, info, trace); with d3d12 = vkd3d."},
    "env.VKD3D_CONFIG": {"category": "Vulkan routes", "title": "vkd3d-proton options",
               "note": "Comma-separated vkd3d-proton flags (e.g. no_upload_hvv, force_static_cbv, skip_driver_workarounds); "
                       "with d3d12 = vkd3d. See vkd3d-proton's README."},
    "env.DXVK_LOG_LEVEL": {"category": "Vulkan routes", "title": "DXVK log level",
               "note": "DXVK's log (none, error, warn, info, debug, trace), written to the session log through Wine's "
                       "debug output. d3d11 = dxvk sets info unless this is set."},
    "env.DXVK_CONFIG_FILE": {"category": "Vulkan routes", "title": "DXVK config file",
               "note": "A dxvk.conf to read instead of the one in the program's working folder (a Windows path, "
                       "e.g. C:\\users\\madeira\\dxvk.conf); with d3d11 = dxvk. See DXVK's dxvk.conf for the options."},
    "env.DXVK_CONFIG": {"category": "Vulkan routes", "title": "DXVK options",
               "note": "dxvk.conf options inline, separated by ';' (e.g. dxgi.maxFrameRate=60;d3d11.cachedDynamicResources=a); "
                       "applied after the config file; with d3d11 = dxvk."},
    # opengl32 32-bit thunks (patches/wine-opengl-winios.patch, applied to the wine tree at
    # build time, so the scanner never sees it): ml1340 query-buffer offsets.
    "env.MADEIRA_GL_QUERY_BUFFER_OFFSETS": {"category": "Graphics", "title": "32-bit GL query results as buffer offsets",
               "kind": "bool", "default": "1",
               "note": "On (default): a 32-bit program's glGetQueryObject*v result pointer is an offset into the bound "
                       "GL_QUERY_BUFFER (wined3d reads occlusion results that way; converting it as a pointer left "
                       "the game spinning at 1 fps, ml1340). 0: the old pointer conversion."},
    # opengl32 (wgl.c, PE side in this Wine; gl-trap-missing): trap for refused wglGetProcAddress lookups.
    "env.MADEIRA_GL_TRAP_MISSING": {"category": "Graphics", "title": "Log refused OpenGL function lookups",
               "kind": "bool", "default": "0",
               "note": "Diagnostic, off by default. 1: every wglGetProcAddress lookup that opengl32 refuses is logged by "
                       "name with the reason (\"[winios-gl] trap: ...\"), so a game that then calls a NULL function "
                       "can be matched to the missing function (DOOM 2016 on gl-backend = wmgl). Changes nothing else."},
    # build/win32u-unix/opengl_ios.c (ml1344): ZINK_VULKAN_LIBRARY for the desktop OpenGL backend.
    "gl-vulkan": {"category": "Graphics", "title": "Vulkan driver for OpenGL (Zink)", "kind": "choice",
               "note": "The Vulkan driver Zink runs desktop OpenGL (and d3d9 = wined3d) on: MoltenVK (default) or "
                       "KosmicKrisp (gl/libvulkan_kosmickrisp.dylib); any other value is a .dylib name in the gl "
                       "folder or an absolute path. env.MADEIRA_GL_VULKAN is the fallback. Read when a program "
                       "first creates an OpenGL context; the log says \"ml1344 zink Vulkan library: ...\".",
               "choices": [("", "MoltenVK (default)"), ("moltenvk", "MoltenVK"), ("kosmickrisp", "KosmicKrisp"), ("metalvulkan", "MetalVulkan 14.0 (BOR1NG)")]},
    # Read by DXMT's DXGI (dxmt/src/dxgi/dxgi_swapchain_vk.cpp, ml1320).
    "env.MADEIRA_DXGI_VK_SWAPCHAIN": {"category": "Vulkan routes", "title": "DXGI swapchains for vkd3d-proton",
               "kind": "bool", "default": "1",
               "note": "On (default): DXMT's DXGI presents for a Direct3D 12 device on Vulkan (d3d12 = vkd3d) by "
                       "wrapping vkd3d-proton's swapchain (IDXGIVkSwapChainFactory); windowed only, a fullscreen "
                       "request keeps the window. 0: CreateSwapChain fails with \"Unsupported device type\" for "
                       "those devices, as before."},
    # madeira-bcd: the packed shader cache (madeira-d3d12/src/unix/madeira_sc_pack.c).
    "d3d12-shader-pack": {"category": "Direct3D 12", "title": "D3D12 shader cache in two pack files",
                "kind": "bool", "default": "0",
                "note": "Off by default: one file per converted shader in Documents/shadercache, as before. 1: the "
                        "converter keeps its DXBC and DXIL cache entries in two append-only files "
                        "(shadercache/pack/dxbc.mdpk, dxil.mdpk); loose entries of earlier runs move in as games use "
                        "them. Off again, the packs are not read: what moved into them converts again. Bounds: DXIL as "
                        "env.MADEIRA_D3D12_DXIL_CACHE_MB (512 MB), DXBC 2 GB; a full pack starts over. Read once per "
                        "app start; the game's own file wins."},
    # madeira-bcd: madeira-d3d12's shader cache without Wine's file API (winemetal ops 20-22, dxmt).
    "shader-cache-native": {"category": "Direct3D 12", "title": "D3D12 shader cache files read natively",
                "kind": "bool", "default": "1",
                "note": "On by default. The Direct3D 12 runtime's shader cache (AppData\\Local\\Madeira\\ShaderCache) "
                        "is read and written by Madeira itself instead of through Wine's file calls, which asked "
                        "Wine's server three times per entry (~3.5 ms each in Horizon Zero Dawn's menu, ~1,000 "
                        "entries a second, with the server on a performance core). The same files either way. "
                        "0: Wine's file calls, as before. Read when the game creates its first pipeline.",
                "sources": ["madeira-d3d12/src/pe/madeira_d3d12.c"]},
    # Read by DXMT's DXGI and by win32u's display adapter (sysparams_ios.c); a
    # library entry's "Report an NVIDIA GPU" sets it.
    "env.DXMT_ENABLE_NVEXT": {"category": "Direct3D 9/10/11 (DXMT)", "title": "Report an NVIDIA GPU (all games)",
                "note": "1: DXGI names NVIDIA as the vendor, DXMT's NVAPI answers and win32u registers the display "
                        "adapter as a GeForce RTX 3060 (driver 581.57). Per game: Game details > Report an NVIDIA GPU, "
                        "which also sets the matching DXGI device id."},
    # Set by a library entry's "Graphics card the game sees" (app/Madeira/GPUCards.swift),
    # which also gives DXMT's DXGI and Direct3D 9 the same card.
    "env.MADEIRA_GPU_VENDOR": {"title": "Windows' display adapter: PCI vendor id (hex)",
                "note": "With MADEIRA_GPU_DEVICE: the display adapter win32u registers (EnumDisplayDevices, SetupAPI, "
                        "the display driver key, D3DKMT), instead of Apple 106B:0001 or the RTX 3060 of Report an "
                        "NVIDIA GPU. Per game: Game details > Graphics card the game sees, which sets DXGI and "
                        "Direct3D 9 to the same card."},
    "env.MADEIRA_GPU_DEVICE": {"title": "Windows' display adapter: PCI device id (hex)",
                "note": "With MADEIRA_GPU_VENDOR: the adapter's device id. Per game: Game details > Graphics card the game sees."},
    "env.MADEIRA_GPU_NAME": {"title": "Windows' display adapter: name",
                "note": "The adapter name Windows reports with MADEIRA_GPU_VENDOR and MADEIRA_GPU_DEVICE; unset, the "
                        "name of the PCI id. Per game: Game details > Graphics card the game sees."},
    "ags-rewrite": {"title": "D3D12 AMD AGS 64-bit atomics rewrite"},
    "env.MADEIRA_EXE": {"title": "Program to start at launch (Windows path or name)"},
    "env.MADEIRA_ONBOARDING": {"title": "First-run Steam setup"},
    "env.MADEIRA_XINPUT": {"title": "Physical controllers (XInput)"},
    "env.MADEIRA_TOUCH_XINPUT": {"title": "Touch controller as XInput player 1"},
    "env.MADEIRA_TOUCH_PAD_MIN_HOLD_MS": {"category": "Controllers", "title": "Touch controller: shortest button press (ms)", "kind": "text",
                "default": "60",
                "note": "A quick tap on an on-screen controller button lasts at least this long, so a game that reads the "
                        "controller once per frame sees it. 0 to 500; 0 releases at once, as before.",
                "sources": ["app/Madeira/GamepadInput.swift"]},
    "env.MADEIRA_DINPUT_PAD": {"title": "DirectInput joystick from the host gamepad"},
    # ml2100: the HID controller (build/wineserver/hidpad_ios.c, docs/CONTROLLERS.md).
    "env.MADEIRA_PAD_MODE": {"category": "Controllers", "title": "Controller API (player 1)", "kind": "choice",
                "note": "Automatic (recommended, default): a Godot 4 game gets a generic HID gamepad, every other game XInput; the [pad-auto] log line says which and why. XInput: every controller is an Xbox pad. hid: player 1 becomes a HID game controller, "
                        "a DualSense (054C:0CE6) when it is a PlayStation pad, and leaves XInput; any other pad stays "
                        "on XInput. dualsense/generic force the identity. xinput-hid: XInput, plus the HID device Windows lists for an Xbox pad, for games that look for that first (older Unity games). Read at session start; the game's own file wins.",
                "choices": [("", "Automatic (recommended)"), ("xinput", "XInput (always)"), ("hid", "DirectInput / HID"), ("dualsense", "HID, always a DualSense"),
                            ("generic", "HID, always a generic gamepad"), ("xinput-hid", "XInput, also listed as a HID device")],
                "sources": ["app/Madeira/GamepadInput.swift"]},
    "env.MADEIRA_PAD_AUTO": {"category": "Controllers", "title": "Controller API: automatic choice", "kind": "bool",
                "default": "1",
                "note": "0: the automatic Controller API choice is off; with env.MADEIRA_PAD_MODE unset player 1 is XInput, as before.",
                "sources": ["app/Madeira/GamepadInput.swift"]},
    "env.MADEIRA_PAD_AUTO_SDL_HID": {"category": "Controllers", "title": "Automatic choice: SDL games as a generic HID gamepad", "kind": "bool",
                "default": "0",
                "note": "1: a game with SDL2.dll/SDL3.dll in its folder gets the generic HID gamepad again. Off (default): "
                        "XInput, the pad SDL has a button mapping for.",
                "sources": ["app/Madeira/GamepadInput.swift"]},
    "env.SDL_JOYSTICK_RAWINPUT": {"category": "Controllers", "title": "SDL games: raw input controller driver", "kind": "bool",
                "default": "0",
                "note": "0 (Madeira's default): SDL games read controllers through XInput. 1: SDL's own default, which "
                        "skips XInput pads and finds no controller here.",
                "sources": ["app/Madeira/WineProcessBridge.m"]},
    "env.MADEIRA_HIDPAD": {"category": "Controllers",
                "note": "Set by the app at session start from env.MADEIRA_PAD_MODE (dualsense, generic or xinput-hid) for the "
                        "wineserver and ntdll; not meant to be set by hand."},
    "env.MADEIRA_HIDPAD_NAME": {"category": "Controllers",
                "note": "Set by the app: the product string a generic HID gamepad reports (the physical pad's name)."},
    "env.MADEIRA_HIDPAD_XINPUT": {"category": "Controllers", "title": "HID mode: keep player 1 on XInput too", "kind": "bool",
                "default": "0",
                "note": "1: with the HID controller on, player 1 also stays an XInput pad. Off by default, so a game "
                        "that reads both APIs does not see the same pad twice.",
                "sources": ["app/Madeira/GamepadInput.swift"]},
    "env.MADEIRA_HIDPAD_AUTO_GENERIC": {"category": "Controllers", "title": "HID mode: other pads as a generic HID gamepad",
                "kind": "bool", "default": "0",
                "note": "1: with env.MADEIRA_PAD_MODE = hid, a pad that is not a PlayStation one becomes a generic HID "
                        "gamepad and leaves XInput (the old behaviour). Off: it stays on XInput.",
                "sources": ["app/Madeira/GamepadInput.swift"]},
    "env.MADEIRA_PSO_ARCHIVE_INLINE": {"category": "Direct3D 12", "title": "Pipeline archive: compile once",
                "kind": "bool", "default": "1",
                "note": "With pso-archive on: 1 (default) compiles a pipeline the saved archive does not have once, into "
                        "an open archive, and creates it from there. 0: created, then compiled again on one queue to be "
                        "added (the first version; it kept about a quarter of a session's pipelines).",
                "sources": ["dxmt/src/winemetal/unix/winemetal_unix.c"]},
    # From domainus's Madeira fork.
    "env.MADEIRA_REG_SECTIONS": {"category": "App & front end", "title": "Read only the wanted registry sections",
                "kind": "bool", "default": "1", "sources": ["app/Madeira/RegistryText.swift"],
                "note": "On (default): the app looks at only the sections of Wine's registry file that it needs before a "
                        "Steam game starts. 0: at all 90,000 lines, as before."},
    "env.MADEIRA_PSO_ARCHIVE_MB": {"category": "Direct3D 12", "title": "Pipeline archive: size cap (MB)",
                "kind": "int", "default": "1024",
                "note": "With pso-archive on: the most a game's pipeline archive folder keeps across builds. Over it, the "
                        "oldest chunks are deleted at launch down to three quarters; a session adds none once it is reached.",
                "sources": ["dxmt/src/winemetal/unix/winemetal_unix.c"]},
    "env.MADEIRA_PSO_ARCHIVE_PER_BUILD": {"category": "Direct3D 12", "title": "Pipeline archive: one per build",
                "kind": "bool", "default": "0",
                "note": "1: the archive folder sits in the build's shader cache directory and goes with it when a new build "
                        "prunes it (the first version). Off: Madeira/PipelineArchive in LOCALAPPDATA, kept across builds.",
                "sources": ["madeira-d3d12/src/pe/madeira_d3d12.c"]},
    "env.MADEIRA_X18_TRAMP_ALIGN": {"category": "Memory & JIT pool", "title": "x18 trampolines on their own page",
                "kind": "bool", "default": "1",
                "note": "1 (default): an image whose .data was shifted to a 16 KB page gets its x18 trampolines on the "
                        "page after it, not on its last .data page (mapped without exec). 0: the old offsets.",
                "sources": ["build/ntdll-unix/virtual_ios.c"]},
    # ml2106: game output to the physical pad (app/Madeira/PadOutput.m).
    "env.MADEIRA_PAD_OUTPUT": {"category": "Controllers", "title": "Rumble, adaptive triggers and lightbar to the pad",
                "kind": "choice",
                "note": "On (default): XInput rumble plays on the controller (CoreHaptics), and in DualSense HID mode the "
                        "game's output reports drive rumble, adaptive triggers (closest GameController mode), lightbar "
                        "and player LEDs. hid: only the DualSense's; xinput: only XInput rumble; 0: none. Read at "
                        "session start; the game's own file wins.",
                "choices": [("", "On (default)"), ("hid", "DualSense output only"), ("xinput", "XInput rumble only"),
                            ("0", "Off")],
                "sources": ["app/Madeira/GamepadInput.swift", "app/Madeira/PadOutput.m"]},
    # ml2170/ml2171: XInput battery and Windows.Gaming.Input host pads (docs/CONTROLLERS.md).
    "env.MADEIRA_XINPUT_BATTERY": {"category": "Controllers", "title": "Controller battery level to XInput",
                "kind": "bool", "default": "1",
                "note": "On (default): XInputGetBatteryInformation reports each pad's GameController battery (wired "
                        "while charging, else a level) and XInputGetCapabilities flags a battery-powered pad as "
                        "wireless. 0: an unknown battery, as before."},
    "env.MADEIRA_XINPUT_SLOT0_RECONNECT": {"category": "Controllers",
                "title": "Reconnected controller back to player 1", "kind": "bool", "default": "1",
                "note": "On (default): when player 1's controller reconnects and GameController reports it as a new "
                        "controller before the old one leaves, it is moved from the slot it landed in back to slot 0. "
                        "0: it stays where it landed, as before."},
    "env.MADEIRA_XINPUT_PROFILE_CHECK": {"category": "Controllers",
                "title": "Re-read a controller's input profile", "kind": "bool", "default": "1",
                "note": "ml2190: on (default): every 2 s the app checks each connected controller's extended-gamepad profile and, "
                        "when GameController has replaced it (a remap or a mode change after the controller joined), reads the "
                        "live one; the first 8 times the sticks leave rest the raw values are logged ([xinput] ml2190). 0: a "
                        "slot keeps the profile its controller had when it joined, as before."},
    "env.MADEIRA_XINPUT_ENABLE_FOREGROUND": {"category": "Controllers",
                "title": "Ignore a stale XInput disable while the game is in front", "kind": "bool", "default": "1",
                "note": "On (default): when a game has switched XInput off (XInputEnable(FALSE), usually on losing "
                        "focus) but its window is in front, it still reads the pad; activation messages at startup can "
                        "leave it off for good. 0: the pad reads at rest while disabled, as before. Read by win32u, so "
                        "32- and 64-bit games alike."},
    "env.MADEIRA_PROMOTE": {"title": "Hold the display at its maximum rate"},
    # madeira-bcd: GTA V Enhanced's Social Club (StikJITHelper.swift, process_ios.c, virtual_ios.c).
    "env.MADEIRA_RESERVED_MERGE_GUARD": {"category": "Memory & JIT pool", "kind": "bool", "default": "0",
                "title": "Keep the emulator's memory area apart",
                "note": "Off by default; test builds turn it on for Trackmania, Far Cry 4, Watch Dogs, Combat Master and the Ubisoft launchers. 1: a general memory area that grows stops at the emulator's own area instead of taking it over. 0 / unset: as before."},
    # The 64-bit hook zone (build/ntdll-unix/virtual_ios.c and loader_ios.c; Far Cry 4).
    "env.MADEIRA_X64_HOOK_ZONE": {"category": "Memory & JIT pool", "kind": "bool", "default": "0",
                "title": "Free room above a 64-bit program's ntdll for hook code",
                "note": "Default off. 1: each 64-bit program keeps 16 MB of address space directly above its ntdll free "
                        "for requests at a fixed address, and its other DLLs load below, so a hook that needs its target "
                        "within 2 GB of the function finds room there, as on Windows (Far Cry 4's FC64.dll and Trackmania otherwise "
                        "quit with 'Error at hooking API'). Set it in the game's own file; read when each 64-bit program starts; "
                        "logged as [hook-zone].",
                "sources": ["build/ntdll-unix/virtual_ios.c"]},
    # In-process WriteProcessMemory (build/ntdll-unix/virtual_ios.c ios_self_write; Ubisoft Connect, Far Cry 4, Trackmania).
    "env.MADEIRA_SELF_WRITE": {"category": "Memory & JIT pool", "kind": "bool", "default": "0",
                "title": "A program writes its own memory",
                "note": "(ubisoft-self-write) Default off; on by itself for the games it was written for. 1: a program's "
                        "WriteProcessMemory into itself (the hooks Ubisoft Connect, Far Cry 4 and Trackmania install) is done "
                        "in ntdll, page by page as on Windows: a 32-bit program inside its own window, a 64-bit program inside "
                        "its DLLs and EXE or its hook zone (env.MADEIRA_X64_HOOK_ZONE). 0: the write goes to the server, which "
                        "has no task port for the process and refuses it. A process's first one is logged as [self-write].",
                "sources": ["build/ntdll-unix/virtual_ios.c"]},
    "env.MADEIRA_STORE_ART": {"category": "App & front end", "kind": "bool", "default": "1",
                "title": "The stores' own pictures",
                "note": "(store-art) On (default): a store's installed app (Battle.net, EA, Epic, GOG, itch.io, Rockstar, Steam, Ubisoft) gets that store's cover and the Stores list shows the stores' logos; a picture you chose wins. 0: empty cards and letters, as before. Read at app start.",
                "sources": ["app/Madeira/StoreArt.swift"]},
    "env.MADEIRA_BNET_BARE_EXE": {"category": "App & front end", "kind": "bool", "default": "1",
                "title": "A stray Battle.net.exe adds the installed Battle.net",
                "note": "(bnet-bare-exe) On (default): Battle.net.exe picked in Add a Game outside Battle.net's own folder (a copied file, which cannot start) adds the installed Battle.net instead, when there is one. 0: the picked file is added, as before.",
                "sources": ["app/Madeira/BattleNet.swift"]},
    "env.MADEIRA_OW2_LAUNCHER_CARD": {"category": "App & front end", "kind": "bool", "default": "1",
                "title": "Overwatch Launcher starts the way Battle.net does",
                "note": "(ow2-launcher-card) On (default): a card for Overwatch Launcher.exe (Battle.net's copy) gets Battle.net's recommended settings, the Wine desktop and Windows services; a card added before gets the last two once. 0: it starts directly, as before.",
                "sources": ["app/Madeira/BattleNet.swift"]},
    "env.MADEIRA_DLL_OFF": {"category": "Wine core (ntdll)", "kind": "text", "default": "",
                "title": "Keep a DLL from one program",
                "note": "(ow2-screen) Unset by default. program.exe:dll pairs separated by ; (for example Overwatch.exe:d3d12): that program does not get that DLL, every other program of the session does. In the lists of Overwatch, Battle.net and its installer: Overwatch then uses Direct3D 11. Empty: off.",
                "sources": ["wine/dlls/ntdll/unix/loadorder.c"]},
    "env.MADEIRA_SELF_WRITE_EXES": {"category": "Memory & JIT pool", "kind": "text", "default": "",
                "title": "Programs that write their own memory",
                "note": "(ow2-self-write) Unset by default. Program names separated by ; (for example Overwatch.exe): only these get env.MADEIRA_SELF_WRITE, every other program of the session stays as before. In Battle.net's and its installer's lists for Overwatch 2. Empty: off.",
                "sources": ["build/ntdll-unix/virtual_ios.c"]},
    "env.MADEIRA_SELF_WRITE_PRIVATE": {"category": "Memory & JIT pool", "kind": "bool", "default": "0",
                "title": "A 64-bit program also writes memory it allocated",
                "note": "(ubisoft-self-write) Default off; needs env.MADEIRA_SELF_WRITE = 1. 1: a 64-bit program's "
                        "WriteProcessMemory into memory it allocated itself is done in ntdll too, for a hook whose trampoline "
                        "lies outside the hook zone (Combat Master).",
                "sources": ["build/ntdll-unix/virtual_ios.c"]},
    "pool-split": {"category": "Memory & JIT pool", "title": "Split JIT pool around the main thread's stack",
                "kind": "bool", "default": "0",
                "note": "1: when the pool would shrink below its size (pool, 896 MB by default) because the main "
                        "thread's stack splits the only executable band, the free run above the stack becomes a "
                        "second debugger region and both form one pool (about 880 MB instead of 560-630 MB). Costs "
                        "the second region's size in memory. Off by default; read at launch, the game's own file "
                        "wins."},
    "pool-page-fit": {"category": "Memory & JIT pool", "title": "Fit split pool regions to memory pages",
                "kind": "bool", "default": "0",
                "note": "With pool-split on: fit regions A/B to 16 KB pages instead of 16 MB steps, retaining small "
                        "remainders in free runs without increasing the requested pool budget. With pool-low on, "
                        "also fit region C to pages while preserving pool-low-margin. Costs the additional pages in memory. Off by default; read at "
                        "launch, the game's own file wins. Restart Madeira and enable JIT again after changing it."},
    "pool-pair": {"category": "Memory & JIT pool", "title": "Split JIT pool: prefer two runs above the window",
                "kind": "bool", "default": "1",
                "note": "With pool-split on: the pool takes two runs above the 0x140000000 executable window when "
                        "together they are larger than the single run it would get -- whether that run lies below the "
                        "window, where the pool cannot split (GTA V: 368 + 320 MB instead of 464 MB), or is the higher "
                        "of two runs above it (The Adventures of Elliot: 240 + 288 MB instead of 288 MB). Falls back to "
                        "the single run if the placement misses. On by default; 0 turns it off. Read at launch, the "
                        "game's own file wins."},
    "pool-addr-probe": {"category": "Debugging / logs", "title": "TEST: can the debugger prepare JIT memory at our own address?", "kind": "choice", "default": "",
                "choices": [("", "Off (default)"), ("1", "Plain region"), ("2", "Remapped debugger region")],
                "note": "[pool-addr-probe] R-J2, test only, log only, off by default. 1: plain region we allocate, 2: debugger region remapped to an address we choose. Runs once just before the debugger detaches, on its own 1 MB regions (never the real pool); every step goes to Documents/pool-addr-probe.log before it runs. One launch per mode is enough; then set it back to 0."},
    "pool-b-hold": {"category": "Memory & JIT pool", "title": "Hold the split pool's second region from app start",
                "kind": "bool", "default": "0",
                "note": "Opt-in (madeira.cfg only: it is read before main, before a game's own file is known). At app start, reserve the free run above the main thread's stack, below 0x180000000, where pool-split puts region B, and release it right before the pool request, so a large mapping made during game start cannot land there (Halo MCC 0.2.183: a 223 MB mapping there left a 608 MB single-region pool and a blank Xbox sign-in). No memory cost. The log says [pool-b-hold] released, or why nothing was held. Unproven on device. Off by default."},
    "pool-pair-below": {"category": "Memory & JIT pool", "title": "Split JIT pool: a run below the window plus one above",
                "kind": "bool", "default": "0",
                "note": "Opt-in, with pool-split on: when no pair of runs above the 0x140000000 executable window beats the single run, region A is a free run below the window and region B the largest run above it, with the window inside the pool's hole (WINE_IOS_JIT_HOLE; ntdll never hands out those offsets). Used only when A + B beats the single pool by 64 MB or more; with pool-mid the run between can become region M; pool-low does nothing in this layout. Resident Evil Requiem 182 model: 352 + 272 MB instead of 352 MB. Unproven on device. Off by default; read at launch, the game's own file wins."},
    "pool-pair-below-wins": {"category": "Memory & JIT pool", "title": "Split JIT pool: the pair below the window may beat a pair above",
                "kind": "bool", "default": "0",
                "note": "Opt-in, with pool-split = 1 and pool-pair-below = 1: the pair below the window (a run below it plus the largest run above it) is also tried when a pair of runs above the window was found, and is used when it is larger. Demon Slayer Hinokami Chronicles 215 (iPhone18,1): pair above 192 + 272 MB = 464 MB while a 304-336 MB run sat below the window, then [jit-pool] EXHAUSTED. Unproven on device. Off by default; read at launch, the game's own file wins."},
    "pool-mid": {"category": "Memory & JIT pool", "title": "Split JIT pool: use the free run between the regions",
                "kind": "bool", "default": "0",
                "note": "With pool-split on: when another mapping sits between the pool's two regions and leaves a "
                        "free run of 64 MB or more there, that run becomes a third debugger region in the same pool "
                        "(RDR2 build 470: 604 MB pool, a 71 MB mapping and 213 MB free between the regions; the "
                        "DLL copies ran out and the game failed with ERR_GFX_INIT). Only from what the two regions "
                        "left of the pool size; costs that region's size in memory. Off by default (RDR2's list turns "
                        "it on); read at launch, the game's own file wins.",
                "sources": ["app/Madeira/StikJITHelper.swift", "build/ntdll-unix/virtual_ios.c"]},
    "pool-low": {"category": "Memory & JIT pool", "title": "JIT code buffers below the executable window",
                "kind": "bool", "default": "0",
                "note": "1: a free run below the 0x140000000 executable window (less pool-low-margin) "
                        "becomes a third debugger region for the emulator's code buffers, so the whole JIT pool is "
                        "left to DLL copies (GTA V: about 300 MB more). Needs the pool above the window; costs the "
                        "region's size in memory. Off by default; read at launch, the game's own file wins."},
    "exe-window-mb": {"category": "Memory & JIT pool", "title": "Executable window size (MB)",
                "kind": "int", "default": "128",
                "note": "The address range at 0x140000000 kept for a game exe without relocations, which can only run there. Unset: 128 MB, or for a Madeira Dock launch the size of the largest such exe in the game's folder (The Adventures of Elliot: 473 MB -> 480). The JIT pool then starts above it and is that much smaller, so a large one also needs env.MADEIRA_X64_IMAGE_NOCOPY = 1 and pool-split = 1. A number sets it (129 to 960); 128 or less keeps 128 MB. Read at launch, the game's own file wins.",
                "sources": ["app/Madeira/StikJITHelper.swift"]},
    "pool-low-margin": {"category": "Memory & JIT pool", "title": "Code-buffer region: MB left free below the window",
                "kind": "int", "default": "128",
                "note": "With pool-low on: how much of the free run below the executable window stays free for "
                        "programs that load there (child processes' main executables). A run with a free run at "
                        "least this large below it keeps none. 128 by default."},
    "env.MADEIRA_SC_CEF": {"category": "Wine core (ntdll)", "title": "Social Club's Chromium in one process",
                "kind": "bool", "default": "1",
                "note": "On by default; 0 turns it off. SocialClubHelper.exe runs --single-process with "
                        "PartitionAllocBackupRefPtr disabled and V8 --jitless (MADEIRA_JITLESS = 0 keeps V8's JIT), its "
                        "--type= children are refused, and a process with socialclub.dll mapped that is not the "
                        "helper (the game) gets no JIT-pool copy of libcef.dll: its load fails, as it did when the "
                        "pool was full. No effect on programs without Social Club."},
    "env.MADEIRA_SC_CEF_FLAGS": {"category": "Wine core (ntdll)", "title": "Extra SocialClubHelper.exe switches",
                "note": "Appended verbatim to SocialClubHelper.exe's command line while env.MADEIRA_SC_CEF is on, "
                        "e.g. --disable-gpu or --enable-logging=file --v=1. A --js-flags= in it gets --jitless as its "
                        "first flag (Chromium keeps only the last --js-flags=), unless MADEIRA_JITLESS = 0."},
    "env.MADEIRA_SC_PA_POOLS": {"category": "Memory & JIT pool", "title": "Room for Social Club's PartitionAlloc pools",
                "kind": "choice", "default": "",
                "choices": [("", "Off"), ("1", "Layout 1 (chrome_elf.dll only)"), ("2", "Layout 2 (chrome_elf, libcef, Oilpan)")],
                "note": "1: Wine boots with the emulator's arena at 0x7d00000000 (12 GB instead of 16 GB) and keeps "
                        "0x7c00000000 +4 GB free, so SocialClubHelper.exe's 32 GB PartitionAlloc reservation, which "
                        "must start on a 32 GB boundary, gets 0x7800000000 (20 GB of it really reserved). 2: also "
                        "libcef.dll's (0x7000000000) and Oilpan's; the JIT pool's RW alias moves to 0x7900000000. "
                        "Off by default; set it in the game's own file; read at session start."},
    "env.MADEIRA_CEF_CMDLINE": {"category": "Memory & JIT pool", "title": "Let in-process Chromium read the game's command line",
                "kind": "bool", "default": "0",
                "note": "1: in a program named by env.MADEIRA_CEF_PA_EXES, libcef.dll's cef_initialize clears the game's "
                        "command_line_args_disabled, so Chromium switches given with env.MADEIRA_CHILD_ARGS (such as "
                        "--single-process) reach it. For a game whose Chromium helper processes are refused memory "
                        "(BeamNG.drive). Default off; set it in the game's own file; log [cef-cmdline]."},
    "env.MADEIRA_SC2_TRUSTED_HOLD": {"category": "Memory & JIT pool", "title": "Social Club layout 2: hold the last 1 GB Chromium needs", "kind": "bool", "default": "0",
                "note": "[sc-cef] (GTA V Enhanced) with env.MADEIRA_SC_PA_POOLS = 2: 1 GB at 0x7300000000 is held from session start for the 1 GB SocialClubHelper.exe's Chromium needs at a 4 GB boundary, so nothing else can take the last place it fits. Costs the game that 1 GB of address space (not memory). Default off."},
    "env.MADEIRA_CEF_REAP_BIG": {"category": "Memory & JIT pool", "title": "Free a dead Chromium process's big reservations", "kind": "bool", "default": "0",
                "note": "[cef-reap-big] (State of Decay 2) off by default since build 202 (1 in the game's own config turns it on). When on: a CEF host's reservations of 256 MB up to 1 GB are remembered like its 1 GB+ ones and released after the process dies (after env.MADEIRA_CEF_REAP_GRACE_MS). Only while the CEF gate is on. 0: as in 0.2.184 (they stay reserved until the session ends)."},
    "env.MADEIRA_CEF_REAP_GRACE_MS": {"category": "Memory & JIT pool", "title": "Wait before freeing a dead Chromium process's reservations (ms)", "kind": "int", "default": "2000",
                "note": "[cef-reap-big] milliseconds a dead CEF process's 256 MB-1 GB reservations wait before they are released, so a thread still unwinding cannot touch freed memory. 1 GB+ reservations keep their old timing."},
    "env.MADEIRA_CEF_PA_EXES": {"category": "Memory & JIT pool", "title": "Games that run Chromium in their own process",
                "kind": "text", "default": "",
                "note": "Exe names, separated by ';' (e.g. BeamNG.drive.x64.exe). A listed program gets the address "
                        "space SocialClubHelper.exe gets under env.MADEIRA_SC_PA_POOLS: room for chrome_elf.dll's and "
                        "libcef.dll's PartitionAlloc pools, Oilpan and V8's cage. Use it with env.MADEIRA_SC_PA_POOLS = 2 "
                        "for a game that loads libcef.dll itself and stops in chrome_elf.dll (80000003). Empty by "
                        "default; set it in the game's own file; read at session start."},
    "avail-phys": {"category": "Memory & JIT pool", "title": "Report the memory left before the app's limit as available",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: Windows programs' available physical memory (GlobalMemoryStatusEx) is what "
                        "remains before Madeira's memory limit instead of the phone's free memory, so Chromium "
                        "(Social Club, Steam) frees caches below 1000 MB and 400 MB left, and a game can see memory "
                        "running out. Set it in the game's own file; read at session start."},
    # madeira-bcd: the memory before the game (2026-10-09, virtual_ios.c ios_avail_phys / ios_swap_image_flush).
    "avail-phys-cef-mb": {"category": "Memory & JIT pool", "title": "Available memory Chromium sees (MB)",
                "kind": "int", "default": "0",
                "note": "0 (default): off. N: Social Club's SocialClubHelper.exe and Steam's steamwebhelper.exe see at "
                        "most N MB of available physical memory, nobody else (the game and the launcher keep the real "
                        "figure). Below 400 (e.g. 300) Chromium reports critical memory pressure every 5 s and purges "
                        "caches and garbage; 400-999 (e.g. 900), moderate every 10 s. Independent of avail-phys. Set it "
                        "in the game's own file; read at session start."},
    # totalphys-raise (Dec 21 2026, ported from emrah1818/Madeira 7b5eaf0, GPL-3.0, credit emrah1818): Digimon Story Time Stranger.
    "avail-phys-floor-mb": {"category": "Memory & JIT pool", "title": "Minimum available memory reported (MB)",
                "kind": "int", "default": "0",
                "note": "0 (default): off. N: Windows programs see at least N MB of available physical memory and "
                        "available page file (GlobalMemoryStatusEx), held 512 MB below the device's RAM, for a game "
                        "that checks free memory before it starts. Only the numbers change. Set it in the game's own "
                        "file; read at session start."},
    "swap-images": {"category": "Memory & JIT pool", "title": "Swap tier: pure-x64 DLLs and programs in the file",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: the sections of pure-x64 images (with env.MADEIRA_X64_IMAGE_NOCOPY = 1: "
                        "libcef.dll, steamclient64.dll, launchers, the game exe) move to the swap tier's file once they "
                        "are read, so they stop counting against the memory limit (iOS writes them back and may drop "
                        "them). Needs swap-mb. Page edges shared with a neighbouring section stay in memory. Set it in "
                        "the game's own file; read at session start."},
    # madeira-bcd: budget-change events in DXMT's dxgi (the dxmt change of this wave).
    "env.MADEIRA_DXGI_BUDGET_EVENTS": {"category": "Direct3D 9/10/11 (DXMT)",
                "title": "Tell the game when its video memory budget changes",
                "kind": "bool", "default": "0",
                "note": "Read by DXMT's dxgi with the budget-event change. The video memory budget DXGI reports "
                        "shrinks as Madeira nears its memory limit (vram-trim-mb below it). 1: a game's budget-change event is "
                        "registered for real, signalled at once and again whenever the budget moves by 32 MB, so a "
                        "game that waits for it (Red Dead Redemption 2) reads the smaller budget and frees textures. "
                        "Off (default): the registration is refused, as before. Set it in the game's own file; read "
                        "at session start."},
    # the video budget's trim counts the swap tier's donor pool (winemetal, log 96).
    "vram-count-donor": {"category": "Direct3D 9/10/11 (DXMT)",
                "title": "Video memory budget counts donated RAM",
                "kind": "bool", "default": "0",
                "note": "The video memory budget a game reads shrinks as memory runs short (vram-trim-mb), judged "
                        "by the app's own memory. 1: the donor pool's memory counts as well, since it is the device's "
                        "RAM even though it is not under the app's limit, so with a full pool on a phone with less "
                        "RAM the game is told to keep fewer textures. Off by default (a test option). Read at "
                        "session start."},
    # a 64-bit title beside 32-bit helpers keeps the churn filter (virtual_ios.c, log 96).
    "env.MADEIRA_SWAP_TITLE_CHURN": {"category": "Memory & JIT pool",
                "title": "Short-lived memory of the game stays in RAM",
                "kind": "bool", "default": "1",
                "note": "On by default: a 64-bit game started beside 32-bit helpers keeps memory it frees and "
                        "allocates again soon in RAM instead of the swap file, until less than "
                        "MADEIRA_SWAP_CHURN_TIGHT_MB is left before the memory limit. 0: that memory goes to the "
                        "donor pool or the swap file like the rest (slower once the device is out of free RAM). "
                        "Read at session start."},
    # browsers' memory stays off the donor pool (virtual_ios.c, log 99).
    "env.MADEIRA_DONOR_BROWSERS": {"category": "Memory & JIT pool",
                "title": "Browsers take donor RAM",
                "kind": "bool", "default": "0",
                "note": "Off by default: memory of the Chromium browsers next to a game (Social Club's "
                        "SocialClubHelper.exe, Steam's steamwebhelper.exe) is backed by the swap file, never by the "
                        "donor pool. The pool is handed out by reserved size whether the pages are used or not, and "
                        "Social Club's 4 GB allocator reservation used to take all of it before the game asked. "
                        "1: browsers take donor RAM like any program. Read at session start."},
    "env.MADEIRA_DONOR_WHOLE_MAX_MB": {"category": "Memory & JIT pool",
                "title": "Largest reservation given donor RAM (MB)",
                "kind": "int", "default": "0",
                "note": "0 (default): no limit. N: a reservation larger than N MB is backed by the swap file only, "
                        "never by the donor pool (a test; a game's own big heap is usually hot and runs faster in "
                        "donor RAM). Read at session start."},
    "env.MADEIRA_DONOR_CHURN": {"category": "Memory & JIT pool",
                "title": "Short-lived memory takes donor RAM",
                "kind": "bool", "default": "1",
                "note": "On by default: memory a game frees and allocates again soon takes donor RAM while the "
                        "pool has room, instead of counting against the app's memory limit. 0: it stays in the "
                        "app's own memory as before. Read at session start."},
    # madeira-bcd: the wineserver names an opened file with F_GETPATH (build/wineserver/fd_ios.c).
    "env.MADEIRA_SRV_FGETPATH": {"category": "Wine core (ntdll)", "title": "Name opened files with one call (server)",
                "kind": "bool", "default": "0",
                "sources": ["app/Madeira/WineProcessBridge.m", "build/wineserver/fd_ios.c"],
                "note": "1: the Wine server takes the path of a file it has just opened from its descriptor "
                        "(fcntl F_GETPATH) instead of realpath, which checks the path one folder at a time "
                        "(~0.5 ms a file on the device). Same resolved path; realpath stays the fallback. For "
                        "games that open many files a second (Horizon Zero Dawn's shader cache in its menu). "
                        "Off (default): realpath as before. Read at each launch; a later game of the same app run does not "
                        "inherit it."},
    # madeira-bcd: one default keyed event per guest process (build/ntdll-unix/loader_ios.c).
    "env.MADEIRA_KEYED_EVENT_PER_PROCESS": {"category": "Wine core (ntdll)", "title": "A default keyed event per process",
                "kind": "bool", "default": "1",
                "sources": ["build/ntdll-unix/loader_ios.c"],
                "note": "On (default): each Windows process gets its own keyed event for the waits and wakes that "
                        "pass no handle (RtlRunOnce among them), created on first use. 0: every "
                        "process uses the one the first process created, as before, whose handle is not valid in the "
                        "others (Slay the Spire 2 failed in RtlRunOnceComplete). Read once per app run."},
    "env.MADEIRA_SRV_DIRECT": {"category": "Wine server", "title": "Run simple server requests on the calling thread",
                "kind": "text", "default": "0",
                "choices": [("", "Off (default)"), ("1", "Files, handles, registry, events, semaphores"),
                            ("2", "Also waits, timers and the cursor")],
                "sources": ["build/wineserver/request_ios.c", "build/wineserver/fd_ios.c", "build/ntdll-unix/server_ios.c"],
                "note": "Default off. 1: the Wine server's simplest requests (opening files and their descriptors, "
                        "closing handles, mappings looked up, registry keys and values, events, semaphores, mutexes, "
                        "completion ports) run on the thread that asks, under the server's lock, instead of a round "
                        "trip through a pipe to the server thread: no thread switches, and the work runs on the asking "
                        "thread's core. 2: waits (select), timers and set_cursor too. Every other request goes through "
                        "the pipe as before. Horizon Zero Dawn's menu sends ~7000 requests a second. Read at each launch."},
    "env.MADEIRA_SRV_ECO_FOLLOW": {"category": "Wine server", "title": "Server thread follows ECO",
                "kind": "bool", "default": "0",
                "sources": ["build/wineserver/fd_ios.c", "app/Madeira/WineProcessBridge.m"],
                "note": "Default off. 1: while ECO is on, the Wine server thread runs at utility QoS (ECO's default "
                        "class) instead of user-interactive, so it moves to the efficiency cores with the game's "
                        "threads, and back when ECO goes off. In Horizon Zero Dawn's menu with "
                        "eco = 1 the server was the only thread left on a performance core (0.54 cores at ~3.9 GHz). "
                        "Server requests may take longer. Read at each launch."},
    "env.MADEIRA_SRV_IDLE_US": {"category": "Wine server", "title": "Server loop's longest sleep (us)",
                "kind": "int", "default": "1000",
                "sources": ["build/wineserver/fd_ios.c", "app/Madeira/WineProcessBridge.m"],
                "note": "Default 1000 (1 ms, as before); 100 to 50000. Requests and timers wake the Wine server at "
                        "once; only its socket polls and fd scans wait for this tick, so a longer one means fewer "
                        "server wake-ups while idle (1000 a second at the default) and slower readiness of network "
                        "sockets and pipes. Mostly useful with env.MADEIRA_SRV_DIRECT. Read at each launch."},
    "env.MADEIRA_SRV_FD_SOCKET": {"category": "Wine server", "title": "File descriptors through the process socket",
                "kind": "bool", "default": "0",
                "sources": ["build/ntdll-unix/server_ios.c", "build/wineserver/fd_ios.c"],
                "note": "Kill switch, default 0: a file's descriptor comes back in the server's get_handle_fd reply "
                        "(a copy the server makes; it shares this process's descriptor table), the same descriptor "
                        "without a sendmsg, a recvmsg, an fcntl and two server log lines per file. 1: through the "
                        "process socket, as before. Read once per app run."},
    "env.MADEIRA_FILE_INFO_FULL": {"category": "Wine core (ntdll)", "title": "File size queries read attributes too",
                "kind": "bool", "default": "0",
                "note": "Kill switch, default 0: a file's size, index or end-of-file query (GetFileSizeEx and the "
                        "like) is answered from one fstat; the two extended-attribute reads that came after it fed "
                        "only file attributes, which these queries do not return. 1: as before. Read once per app run."},
    "env.MADEIRA_DIRCACHE": {"category": "Wine core (ntdll)", "title": "Remember directory listings for file lookups",
                "kind": "bool", "default": "1",
                "note": "Kill switch, default 1: a file name that does not match in its exact case is looked up in "
                        "an in-memory copy of its directory instead of a volume query and a directory read each "
                        "time (twice when the name is absent). Source-engine games such as Team Fortress 2 probe "
                        "thousands of absent paths while loading and during play. 0: as before. Read once per app run."},
    "env.MADEIRA_DIRCACHE_TTL_MS": {"category": "Wine core (ntdll)", "title": "Directory listing trust window (ms)",
                "kind": "int", "default": "1000",
                "note": "How long a remembered listing is used without checking the directory, while no file was "
                        "created, renamed, linked or deleted through Wine. After that one stat of the directory "
                        "decides whether it is read again. 0 checks it on every lookup. Read once per app run."},
    # From domainus (build/ntdll-unix/server_ios.c ios_srv_more_rings).
    "env.MADEIRA_SRV_MORE_RINGS": {"category": "Wine server", "title": "Tell the server at once about thread exits and large requests",
                "kind": "bool", "default": "1",
                "sources": ["build/ntdll-unix/server_ios.c", "build/ntdll-unix/thread_ios.c"],
                "note": "On (default): a thread that ends, and a request or reply larger than 64 KB, wake the Wine server "
                        "at once. 0: they wait for the server's next look at every thread (up to 10 ms each), as before. "
                        "Read once per app run."},
    "env.MADEIRA_SRV_LOG_ALL": {"category": "Wine server", "title": "Every per-descriptor server log line",
                "kind": "bool", "default": "0",
                "sources": ["build/wineserver/fd_ios.c", "build/wineserver/request_ios.c"],
                "note": "Kill switch, default 0: the Wine server's add_poll_user and send_client_fd log lines (one per "
                        "opened file or descriptor sent, each a formatted write to the log file on the server thread) "
                        "are written for their first 64 and then every 1000th; a failed send is always written. 1: "
                        "every line, as before. Read at each launch."},
    # A repeated ClipCursor answered by win32u (build/madeira_clip_shm.h).
    "env.MADEIRA_CLIP_CLIENT": {"category": "Wine server", "title": "Answer a repeated ClipCursor without the server",
                "kind": "bool", "default": "1",
                "sources": ["build/wineserver/queue_ios.c", "build/win32u-unix/input_ios.c"],
                "note": "On (default): a game that asks for the same cursor rectangle again and again gets its answer "
                        "from shared memory while that rectangle, the monitors and the cursor inside it are unchanged. "
                        "0, or env.MADEIRA_CLIP_NOTIFY_ALWAYS = 1: every call goes to the Wine server, as before. "
                        "Read once per app run."},
    # madeira-bcd: WM_TIMER not starved by WM_PAINT (build/wineserver/queue_ios.c).
    "env.MADEIRA_TIMER_FAIRNESS": {"category": "Wine server", "title": "Timers run while a window keeps repainting",
                "kind": "bool", "default": "1", "sources": ["build/wineserver/queue_ios.c"],
                "note": "Default on. A thread gets its paint messages before its timers, so a window that "
                        "invalidates itself while it paints starved every timer of that thread for good: the "
                        "Rockstar Games Launcher installer, whose status text and finish page run on a timer, "
                        "stayed at \"Preparing to Install...\" after its work was done. A timer that has waited "
                        "100 ms now goes before such a paint. 0: the strict order, as before. Read once per app run."},
    # madeira-bcd: lean periodic diagnostics (build/ntdll-unix/server_ios.c, virtual_ios.c).
    "env.MADEIRA_LEAN_DIAG": {"category": "Debugging / logs", "title": "Lean diagnostics (no thread-suspending samplers)",
                "kind": "bool", "default": "0",
                "sources": ["build/ntdll-unix/server_ios.c", "build/ntdll-unix/virtual_ios.c"],
                "note": "1: the samplers that suspend threads stop ([thread-sample] bursts every 20 s, the guest RIP "
                        "profile behind [rip-profile] and [cpu-split], [wprof]); the warmer's address-space walks "
                        "([phys-map], slot and window inventory) run every ~10 min instead of every minute, its zone "
                        "check and allocation probe every minute instead of every 2 s; mprotect_exec's per-call ERR "
                        "line is kept for the first 200 calls, then every 1000th. [xp], [xp-t], [xp-api] and "
                        "[sync-census] keep their rates. Unset (default): the warmer's part of this from a 2400 MB footprint on "
                        "(ml-er10), the samplers as before. 0: every diagnostic as before at any footprint. Read at session start."},
    # madeira-bcd: the runtime's native helper threads at utility QoS (build/ntdll-unix/thread_ios.c).
    "env.MADEIRA_ECO_NATIVE": {"category": "Wine core (ntdll)", "title": "Runtime helper threads on efficiency cores",
                "kind": "bool", "default": "0",
                "sources": ["build/ntdll-unix/thread_ios.c", "build/ntdll-unix/virtual_ios.c",
                            "build/ntdll-unix/signal_arm64_ios.c"],
                "note": "1: the JIT-pool warmer (page warming and the periodic memory walks) and the stale-pointer "
                        "healer run at utility QoS, on the efficiency cores, ECO on or off; neither does work a frame "
                        "waits for. The wineserver thread, the exception thread, audio and the interface keep their "
                        "QoS. Off (default): they keep the QoS they were created with. Read at session start."},
    # madeira-bcd: the power probe (build/ntdll-unix/server_ios.c ios_power_probe_tick).
    "env.MADEIRA_POWER_PROBE": {"category": "Debugging / logs", "title": "Log GPU and device power every 5 s",
                "kind": "bool", "default": "0",
                "sources": ["build/ntdll-unix/server_ios.c"],
                "note": "1: every 5 s a [power] line next to [xp]'s CPU energy: the GPU energy and time the driver "
                        "charged to the app's coalition, the SoC's Energy Model counters (IOReport) and the battery's "
                        "voltage and current (the whole device while unplugged), each source named unavailable once "
                        "when the system gives nothing; and [power-t], the threads that used the most energy. Off "
                        "(default): nothing is read. Needs the [xp] sampler. Read at session start."},
    # madeira-bcd: the frame-cap power governor (build/ntdll-unix/server_ios.c ios_fps_gov_step,
    # madeira-d3d12 Present, winemetal's frame cap in dxmt).
    "env.MADEIRA_FPS_CAP": {"category": "Windows, display & input", "title": "Fixed frame cap (fps)",
                "kind": "int", "default": "",
                "sources": ["build/ntdll-unix/server_ios.c", "madeira-d3d12/src/pe/madeira_d3d12.c"],
                "note": "Unset (default): no cap beyond the FPS limit. 10-120: frames start at most N times a second for "
                        "the whole session: a Direct3D 12 game's thread waits after each Present, a DXMT game's encode "
                        "thread before each present (a timed kernel wait, not a spin). Any value, e.g. 20 or 24, unlike "
                        "the FPS limit's 30/40/60; the lower of the two applies. While it is set, env.MADEIRA_FPS_GOV_MW "
                        "is ignored. Needs the [xp] sampler (MADEIRA_PROBES not 0). Read at session start."},
    "env.MADEIRA_FPS_GOV_MW": {"category": "Windows, display & input", "title": "Hold CPU power with a frame cap (mW)",
                "kind": "int", "default": "",
                "sources": ["build/ntdll-unix/server_ios.c", "madeira-d3d12/src/pe/madeira_d3d12.c"],
                "note": "Unset (default): off. N: while the game presents, the process's CPU power ([xp]'s energy) is "
                        "held at N mW on average by moving a frame cap between 60, 40, 30, 24 and 20 fps (at most one "
                        "step per 3 s; held while nothing presents). Unlike env.MADEIRA_POWER_GOV_MW it moves no thread "
                        "to the efficiency cores. Menus and loading at 3-4 W fill the budget after which iOS clamps the "
                        "CPU; e.g. 1500 keeps a 60 fps menu near 30-40 fps. [fps-gov] lines every 10 s. "
                        "env.MADEIRA_FPS_GOV_MIN / _MAX (20 / 60) bound the cap, _BAND_MJ (1500) is the energy the "
                        "average may drift before it moves. Needs the [xp] sampler. Read at session start."},
    "env.MADEIRA_FPS_GOV_MAX": {"category": "Windows, display & input", "title": "Frame-cap governor: highest cap (fps)",
                "kind": "int", "default": "60", "sources": ["build/ntdll-unix/server_ios.c"],
                "note": "Only with env.MADEIRA_FPS_GOV_MW set: the highest frame cap the governor uses, the largest of "
                        "60, 40, 30, 24 and 20 at or below this value (20 when lower). Unset: 60. Read at session start."},
    "env.MADEIRA_FPS_GOV_MIN": {"category": "Windows, display & input", "title": "Frame-cap governor: lowest cap (fps)",
                "kind": "int", "default": "20", "sources": ["build/ntdll-unix/server_ios.c"],
                "note": "Only with env.MADEIRA_FPS_GOV_MW set: the lowest frame cap the governor goes down to, the "
                        "smallest of 60, 40, 30, 24 and 20 at or above this value, never above the highest cap. "
                        "Unset: 20. Read at session start."},
    "env.MADEIRA_FPS_GOV_BAND_MJ": {"category": "Windows, display & input", "title": "Frame-cap governor: energy band (mJ)",
                "kind": "int", "default": "1500", "sources": ["build/ntdll-unix/server_ios.c"],
                "note": "Only with env.MADEIRA_FPS_GOV_MW set: how much energy the running balance may drift above or "
                        "below the target before the cap moves one step (100-100000; unset or out of range: 1500). "
                        "Smaller moves the cap sooner and more often. Read at session start."},
    "env.MADEIRA_LOCK_ORPHAN": {"category": "Wine core (ntdll)", "title": "Orphan-lock reaper mode",
                "kind": "choice", "default": "",
                "choices": [("", "Only stamped locks (default)"), ("stamped", "Only stamped locks"), ("0", "Off")],
                "note": "Default and stamped: only a lock seen held by FEX can be released, after three monitor "
                        "cycles with the same lock word and no live owner stamp. Guest locks are never released. "
                        "0: no orphan-lock releases. The dead-thread reaper is unchanged. Restart the session after changing it."},
    # (orphan-safe-read, 231) read with getenv, which has no default in the scan.
    "env.MADEIRA_ORPHAN_SAFE_READ": {"category": "Wine core (ntdll)", "title": "Orphan-lock check reads the lock without a fault",
                "kind": "bool", "default": "0",
                "note": "[orphan-check] Off by default; test builds turn it on for Age of Empires II: Definitive Edition. 1: the orphan-lock check reads a lock word through Mach, so a lock "
                        "address that is mapped but not readable is skipped (it stopped the app with SIGBUS on build 225). "
                        "0 / unset: the old plain read. Changes nothing for a readable lock."},
    # madeira-bcd: small staging rings in DXMT's d3d11 (the dxmt change of this wave).
    "env.DXMT_SMALL_RINGS": {"category": "Direct3D 9/10/11 (DXMT)", "title": "Small DXMT staging rings for these programs",
                "kind": "text", "default": "",
                "note": "Read by DXMT's d3d11 with the small-rings change. Program file names separated by ';' "
                        "(e.g. Launcher.exe;SocialClubHelper.exe), or 1 for every program: in those programs DXMT's staging "
                        "ring, copy-temp ring and upload heap use 4 MB Metal blocks instead of 32 MB. A ring keeps its "
                        "blocks until 300 later submissions and an idle program keeps them for good (Rockstar Games "
                        "Launcher 132 MB, Social Club 68 MB through a whole RDR2 session). Larger uploads still get a "
                        "block of their own; each named program logs one [small-rings] line. Unset or 0 (default): "
                        "32 MB, as before. Set it in the game's own file; read when the program starts."},
    "env.MADEIRA_FEX_INDEPENDENT_DENORMALS": {"category": "x86 emulation (FEX)",
                "title": "x86: keep denormal input and output modes independent",
                "kind": "bool", "default": "0",
                "sources": ["app/Madeira/WineProcessBridge.m"],
                "note": "1: selects FEX enableafp after a positive AFP host probe. Adds FPCR writes at native transitions. "
                        "Explicit enableafp/disableafp, numeric host-feature masks and FEX_APP_CONFIG keep their own policy."},
    "env.MADEIRA_MF_CPU_VIDEO": {"category": "Media",
                "title": "Media Foundation: use CPU-backed video samples",
                "kind": "bool", "default": "0",
                "sources": ["app/Madeira/WineProcessBridge.m"],
                "note": "1: defaults to the 64-bit parser, ARGB32 video and software video-device fallback. "
                        "Nonempty individual parser, format and device settings still win."},
    "env.MADEIRA_D3D11_NO_VIDEO_DEVICE": {"category": "Direct3D 9/10/11 (DXMT)",
                "title": "Direct3D 11: use software video presentation",
                "kind": "bool", "default": "",
                "sources": ["dxmt/src/d3d11/d3d11.cpp"],
                "note": "1: reject D3D11 devices explicitly requested with VIDEO_SUPPORT so Unity can fall back "
                        "to CPU-backed Media Foundation samples. Direct3D rendering still uses Metal. "
                        "0: keep the video device. Unset: follow MADEIRA_MF_CPU_VIDEO (off by default). Set per game."},
    # DXMT's Direct3D 9 index buffers read it (dxmt, build/dxmt-patches/0001-d3d9-index-range-per-draw.patch).
    "env.MADEIRA_D3D9_INDEX_RANGE": {"category": "Direct3D 9/10/11 (DXMT)",
                "title": "Direct3D 9: upload only the index bytes a draw reads",
                "kind": "bool", "default": "1", "sources": ["build/dxmt-patches/0001-d3d9-index-range-per-draw.patch"],
                "note": "On by default. A 32-bit Direct3D 9 game writes its index buffers through a copy Madeira keeps; "
                        "an indexed draw now copies only the indices it reads into the buffer the GPU reads, instead of "
                        "the whole buffer before every draw after a lock (the slowdown in engines that lock a little of "
                        "one big index buffer before each draw, such as Call of Duty's). A lock without NOOVERWRITE still "
                        "gives the next draw a fresh buffer, so draws already recorded keep what they read. "
                        "[d3d9-index-range] lines in the log say how much was copied. 0: the whole-buffer copy, as before. "
                        "Read once per session."},
    # DXMT's Direct3D 9 format gate reads it (dxmt/src/d3d9/d3d9_format.cpp, isColorRTFormat).
    "env.MADEIRA_D3D9_LUMINANCE_RT": {"category": "Direct3D 9/10/11 (DXMT)",
                "title": "Direct3D 9: luminance formats as render targets",
                "kind": "bool", "default": "1", "sources": ["dxmt/src/d3d9/d3d9_format.cpp"],
                "note": "On by default. A Direct3D 9 program may render into an L8, A8L8 or L16 texture (one-channel "
                        "targets for ambient occlusion, blur passes or masks), as native drivers and DXVK allow; DXMT "
                        "used to refuse the texture, and a program that builds such targets through its engine's "
                        "format table then got none and could sit on its loading screen for good. The storage is "
                        "R8Unorm, RG8Unorm or R16Unorm, renderable on every Metal GPU; the shader's .r lands in the "
                        "luminance channel and samples read back as (L, L, L, 1). 0: refuse them, as before. "
                        "Read once per session."},
    # Mesa's opengl32 on D3D12 over Wine's stub (WineProcessBridge.m, build/mesa-d3d12).
    "env.MADEIRA_OPENGL": {"category": "Windows, display & input", "title": "OpenGL through Mesa on D3D12",
                "kind": "bool", "default": "0",
                "note": "On: x64 games get Mesa's opengl32.dll (OpenGL 3.3 on D3D12, then Metal) "
                        "when build/mesa-d3d12/build.sh has put it in the app. 0: Wine's builtin opengl32, "
                        "which uses the native WGL OpenGL ES/Zink route. A game folder's own opengl32.dll still wins. Read at session start."},
    # The D3D12/DXGI GPU as a D3DKMT adapter (build/win32u-unix/d3dkmt_ios.c).
    "env.MADEIRA_KMT_ADAPTER": {"category": "Windows, display & input", "title": "D3DKMT adapter for the GPU (WDDM 3.1)",
                "kind": "bool", "default": "0",
                "note": "1: D3DKMTEnumAdapters2 lists the GPU DXGI and D3D12 report (same LUID) and "
                        "D3DKMTQueryAdapterInfo answers like a WDDM 3.1 driver (driver version, caps, device ids, "
                        "memory, performance data). Off (default): no adapter is listed, as before. Read at "
                        "session start."},
    # The registry's Fonts values for C:\windows\Fonts (wine dlls/win32u/font.c, update_external_font_keys).
    "env.MADEIRA_FONT_KEYS_REPAIR": {"category": "Windows, display & input", "title": "Repair the registry's font list",
                "kind": "bool", "default": "1",
                "note": "On (default): a session that found no fonts leaves the registry's Fonts key alone, stale "
                        "external entries that name a font of C:\\windows\\Fonts are dropped, and the Windows "
                        "directory's fonts get their Fonts values back (DirectWrite lists only those, so without "
                        "them embedded browsers crash and dialogs draw no text). 0: upstream Wine's font key "
                        "update. Read at session start."},
    # madeira-bcd: the ARM64EC JIT's boundary with native code (FEX, the jit-boundary change of this wave; all on by default).
    "env.MADEIRA_FEX_CALLRET_ELIDE": {"category": "x86 emulation (FEX)", "title": "64-bit JIT without the call-return shadow stack",
                "kind": "bool", "default": "1",
                "note": "Default on. The 64-bit (ARM64EC) JIT no longer keeps FEX's call-return shadow stack, which "
                        "nothing reads on iOS: 9 instructions less per guest CALL and per RET, and linked calls become "
                        "`bl`, so the CPU's return predictor follows guest calls. 0: the stack as before. Read when a "
                        "program starts."},
    "env.MADEIRA_FEX_EC_RET_DIRECT": {"category": "x86 emulation (FEX)", "title": "Returns from native code straight into the JIT",
                "kind": "bool", "default": "1",
                "note": "Default on. When a native (ARM64EC) function returns to the game's x64 code, the return enters "
                        "the 64-bit JIT at once instead of testing the native-code bitmap first; the JIT's dispatcher "
                        "already tests every address it has no translation for. 11 instructions less per return from a "
                        "system DLL. 0: the test as before. Read when a program starts."},
    "env.MADEIRA_FEX_EC_RET": {"category": "x86 emulation (FEX)", "title": "Returns from native code through the return predictor",
                "kind": "bool", "default": "1",
                "note": "Default on. A guest call into native (ARM64EC) code leaves the JIT with BLR and its return "
                        "comes back with RET after an L1 lookup (10 instructions instead of 22), so the CPU's "
                        "return-address predictor stays in step with the guest's calls. 0: BR and the dispatcher loop "
                        "as before. Read when a program starts."},
    "env.MADEIRA_FEX_EC_BITMAP_CACHE": {"category": "x86 emulation (FEX)", "title": "Native-code check with the thread's bitmap pointer",
                "kind": "bool", "default": "1",
                "note": "Default on. The 64-bit JIT's dispatcher tests the native-code bitmap through a pointer kept in "
                        "the thread's state instead of walking TPIDRRO_EL0, the TEB and the PEB: 4 instructions less on "
                        "every call into a system DLL through its import table. 0: the walk as before. Read when a "
                        "program starts."},
    "env.MADEIRA_FEX_EC_EXIT_LEAN": {"category": "x86 emulation (FEX)", "title": "Lean exit from the JIT into native code",
                "kind": "bool", "default": "1",
                "note": "Default on while AFP is off (the default). Calls from the 64-bit JIT into native (ARM64EC) code "
                        "use a shorter stub: no FPCR read, the CPU area and suspend doorbell from the thread's state, the "
                        "call counted per thread instead of with an atomic, and the alias lookup starting at the thread's "
                        "own last hit; 31 instructions instead of 44. [xp-api] x64->EC rates lag by under 64 calls per "
                        "thread. 0: ExitFunctionEC as before. Read when a program starts."},
    "env.MADEIRA_FEX_EC_EXIT_MAP": {"category": "x86 emulation (FEX)", "title": "Find the native copy of a system DLL through a page map",
                "kind": "bool", "default": "1",
                "note": "Default on. A call from the 64-bit JIT into a system DLL looks up where that DLL's runnable copy "
                        "is by the target's page. Before, only the thread's last DLL was remembered, and a game that calls "
                        "several DLLs in turn searched the whole list of loaded DLLs (about 240) on nearly every call. "
                        "0: the last DLL, then the search, as before. Needs MADEIRA_FEX_EC_EXIT_LEAN on. Read when a "
                        "program starts."},
    # 2026-10-26 merge wave: engine switches read by build/ntdll-unix, build/win32u-unix and madeira-d3d12
    # (titles and notes for the scan's entries; a key whose reader is not merged yet is listed all the same).
    "env.LC_ALL": {"category": "Wine core (ntdll)", "title": "Wine's locale for this game", "kind": "text", "default": "",
                "note": "Empty: Wine takes the user locale from the device's language. en_US.UTF-8 gives the game an English "
                        "system and user locale, for a game that fails right after loading a non-English OEM code page. "
                        "Read at session start."},
    "env.MADEIRA_NLS_EXTRA": {"category": "Wine core (ntdll)", "title": "Extra code page tables", "kind": "bool", "default": "1",
                "note": "Default on. A code page table that is not in the app's nls folder (932, 936, 949, 950, 874, 1250, "
                        "1251, 1253-1258, the OEM pages 720-869 and 20866) is read from the nls/extra folder when Wine asks for "
                        "it, so programs started on a non-English device language (Chinese, Japanese, Korean, Russian and "
                        "others) get their code page. 0: turn it off; such a request then fails as in older builds "
                        "(GetCPInfo and MultiByteToWideChar return an error). Logged as [nls-extra]; [nls-missing] names a "
                        "table that was not found. Read at every request."},
    "env.MADEIRA_GAME_LOCALE": {"category": "Wine core (ntdll)", "title": "Windows language", "kind": "choice", "default": "",
                "choices": [("", "Automatic (default)"), ("ja", "Japanese"), ("zh-CN", "Chinese (Simplified)"),
                            ("zh-TW", "Chinese (Traditional)")],
                "note": "Unset: Windows' language follows the device's. Otherwise the game runs with that system and user "
                        "locale (LC_ALL) and its ANSI and OEM code page (932, 936 or 950), with the extra code page tables "
                        "(env.MADEIRA_NLS_EXTRA), and a font of that language is installed in C:\\windows\\Fonts with the "
                        "language's Windows fonts (MS Gothic, SimSun, Microsoft YaHei, PMingLiU and others) mapped onto it. "
                        "For Japanese and Chinese games whose text shows as squares or gibberish or overlaps, or that do not "
                        "start: choose the language of the game's text. Game details › Compatibility › Windows language sets "
                        "it for one game. Logged as [game-locale]. Read at session start."},
    "env.MADEIRA_JAPANESE": {"category": "Wine core (ntdll)", "title": "Japanese locale and fonts", "kind": "bool", "default": "0",
                "note": "Default off. 1: the same as env.MADEIRA_GAME_LOCALE = ja, which wins when both are set. Read at session start."},
    "env.MADEIRA_ALIAS_RELEASE": {"category": "Memory & JIT pool", "title": "Drop a released arena's code copies", "kind": "bool",
                "default": "0",
                "note": "Default off. 1: anonymous memory the game made executable (copied into the JIT pool) follows the game's "
                        "MEM_RELEASE and MEM_DECOMMIT: a released view drops its copies' records, a decommit zeroes each copy in "
                        "its pool slot. For a game that releases a memory arena and reserves it again at the same base. Logged "
                        "as [alias-release]. Read once per session."},
    "env.MADEIRA_GUARD_4K": {"category": "Memory & JIT pool", "title": "Guard pages guard 4 KB only",
                "kind": "bool", "default": "0",
                "note": "Not set: on for 32-bit programs, off for 64-bit ones. An access next to a guard page, in the same 16 KB iOS "
                        "page, is let through instead of raising the guard page exception (0x80000001). The guard beside it is "
                        "spent. 32-bit: programs with an old built-in Chromium (Wizard101's launcher, Half-Life 2: Update). 1: "
                        "64-bit programs too, for a game that stops with 0x80000001 on its own data (Microsoft Flight Simulator "
                        "2024). 0: off. Logged as [guard-4k]. Read once per session."},
    "env.MADEIRA_VA_HINT_PAST_END": {"category": "Memory & JIT pool", "title": "Memory wanted at an address iOS doesn't have",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a 64-bit program that asks for memory at an address above the end of the iOS address map "
                        "(512 GB or less) gets it at another place instead of a refusal. For a game that keeps asking at such "
                        "addresses without end (Spelunky 2). Logged as [va-hint]. Read once per session."},
    "env.MADEIRA_CONSOLE_TITLE_QUIET": {"category": "Wine core", "title": "Text programs may set a window title without a window",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a console program started without a console may set the window title and the text "
                        "colours; the calls answer yes and do nothing, instead of failing with 'Invalid access'. For .NET "
                        "programs that stop on it, such as SMAPI (Stardew Valley's mod loader). Read once per program."},
    "env.MADEIRA_JUMBO_PLAN": {"category": "Memory & JIT pool", "title": "Sizes for a game's big address reservations",
                "kind": "text", "default": "0",
                "note": "Default 0 (off). A list of sizes in MB with commas, one for each reservation of 1 GB or more in the "
                        "order the game makes them; an entry only makes a reservation smaller, 0 leaves it. For Black Ops III, "
                        "which asks for 91 GB of addresses where the phone has 64: the parts it uses much keep their room, so "
                        "its textures no longer land on its other data. Wins over env.MADEIRA_JUMBO_FIT_GB. Read when a game starts."},
    "env.MADEIRA_JUMBO_HALF": {"category": "Memory & JIT pool", "title": "Give a too-large probe reservation half its size",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a reserve-only request of 4 GB or more (a power of two) that finds no hole gets half its "
                        "size at a half-aligned free slot below the emulator's arena, for a game that finds each aligned arena "
                        "with a double-size probe and keeps only half. A game that uses the whole reservation would fault, so "
                        "set it per game. Logged as [jumbo-half]."},
    "env.MADEIRA_FEX_BAND_KEEP_MB": {"category": "Memory & JIT pool",
                "title": "Keep the lowest MB of the emulator's address range for the emulator", "kind": "int", "default": "0",
                "note": "Default 0 (off). N MB: reservations of 32 MB to 1 GB that are placed above the game's own range because "
                        "that range is tight may not take the lowest N MB of the emulator's 16 GB range; what no longer fits goes "
                        "below it. For a game that reserves many 511 MB ranges and then ends with \"FEXAlloc could not "
                        "allocate\"; 6144 keeps 6 GB. Only with the 16 GB range at 0x7c00000000. Logged as [fex-keep]. Read once "
                        "per session."},
    "env.MADEIRA_WOW_CPU_POOL_ONLY": {"category": "Memory & JIT pool", "title": "32-bit emulator module runs from its JIT-pool copy only",
                "kind": "bool", "default": "1",
                "note": "Default on. Where the kernel lets an image become executable in place (iOS 18; iOS 26 without TXM), the "
                        "32-bit emulator module (xtajit.dll) kept an executable view beside its JIT-pool copy, and its start-up "
                        "code ran in the view while the emulator was called in the copy. On: EXEC is taken back from that view "
                        "once the copy exists. 0: as before. Logged as [wow-cpu-pool]. Read once per session."},
    "d3d12-pso-cached-blob": {"category": "Direct3D 12", "title": "Cached blob of a pipeline", "kind": "bool", "default": "0",
                "note": "Default off: ID3D12PipelineState::GetCachedBlob fails (E_NOTIMPL), as before. 1: it answers a 16-byte "
                        "blob, for an engine that treats the failure as fatal. Creating a pipeline never reads a blob handed "
                        "back. Read once per game start."},
    "d3d12-fl-12-1": {"category": "Direct3D 12", "title": "Claim feature level 12_1", "kind": "bool", "default": "0",
                "note": "Default off: 12_0 is the highest feature level the runtime claims. 1: 12_1, for a game that creates its "
                        "device at 12_1 and stops when that is refused; OPTIONS still reports no conservative rasterization or "
                        "ROVs. Read once per game start."},
    "d3d12-sm-6-7": {"category": "Direct3D 12", "title": "Report shader model 6.7", "kind": "bool", "default": "0",
                "note": "Default off: SHADER_MODEL reports up to 6.6. 1: up to 6.7, for a game that requires it; the converter "
                        "may still refuse a 6.7 shader, which fails its pipeline like any other conversion failure. Read once "
                        "per game start."},
    "d3d12-raytracing-tier": {"category": "Direct3D 12", "title": "Experiment: report a ray-tracing tier", "kind": "int",
                "default": "0",
                "note": "Experiment, default 0. 10 or 11 reports DXR tier 1.0 or 1.1 in OPTIONS5 although the runtime has no ray "
                        "tracing (its calls stay unimplemented stubs, logged once). Only for finding out whether a game's "
                        "device check wants it."},
    "dxil-tess-patch-topology": {"category": "Direct3D 12", "title": "Experiment: DXIL tessellation with the patch input topology",
                "kind": "bool", "default": "0",
                "note": "Experiment, default off. 1: the stages of a DXIL tessellation pipeline are converted with the "
                        "converter's patch input topology instead of triangles; such shaders are cached apart."},
    "fence-early": {"category": "Direct3D 12", "title": "Fences advance when the GPU reached their batch", "kind": "choice",
                "default": "0",
                "choices": [("0", "Off (default)"), ("1", "On, except batches with visibility queries"), ("2", "On, with visibility queries too")],
                "note": "Default off. 1: a job whose command buffers have no query results advances its fence right after the "
                        "GPU's shared event, and its buffers are retired in order on a second thread; under the CPU clamp the "
                        "completion bookkeeping took 2-5 ms per job, which a game that polls its fences many times a frame "
                        "waited for. 2: jobs with query results too, their results are handed over at the same moment. A full "
                        "ring or upload-guard takes the old order. Read once per game start; [perf] fence-early lines show it."},
    "query-timestamps": {"category": "Direct3D 12", "title": "Timestamp queries from the CPU clock", "kind": "bool", "default": "0",
                "note": "Default off: every timestamp resolves to zero. 1: a resolved timestamp is the process's monotonic clock "
                        "in ns when the resolve is recorded (plus its place in the range), and GetClockCalibration's GPU value is "
                        "the same clock, for a game that spins on zero timestamps. Nothing is measured on the GPU. Read once per "
                        "game start."},
    "write-buffer-immediate": {"category": "Direct3D 12", "title": "WriteBufferImmediate writes its values", "kind": "bool",
                "default": "0",
                "note": "Default off: the method stays a stub (nothing written). 1: the values are written by the GPU in list "
                        "order and a submission that wrote one is committed at once. CheckFeatureSupport still reports no "
                        "support either way. Read once per game start."},
    "env.MADEIRA_D3D12_CAPS_BY_FAMILY": {"category": "Direct3D 12", "title": "Report 64-bit atomics and wave operations by GPU",
                "kind": "bool", "default": "0",
                "note": "Default off: both are claimed on every GPU, as before. 1: 64-bit atomics (OPTIONS9, OPTIONS11) only on "
                        "Apple9 GPUs (A17 Pro, A18, M3 and later) and wave operations (OPTIONS1) only from Apple7 (A14, M1), for "
                        "an engine that picks shader paths the GPU cannot run."},
    "ignore-volatile-metadata": {"category": "x86 emulation (FEX)", "title": "FEX: x86 ordering for the whole image", "kind": "bool",
                "default": "0",
                "note": "Default off. 1: an x64 image's PE volatile metadata (MSVC /volatileMetadata) is cleared when it is "
                        "mapped, so FEX orders every instruction of it by its TSO settings instead of only the listed ones. "
                        "Slower; for testing memory-ordering bugs. Logged as [fex-vmeta]. Read at session start."},
    "env.MADEIRA_AUDIO_MIX": {"category": "Audio", "title": "Play alongside other apps' audio", "kind": "bool", "default": "1",
                "note": "Default on: a game's sound mixes with other apps', so a Discord voice call or music keeps playing "
                        "while Madeira runs. 0: Madeira's audio stops the others, as before. Read when a session starts."},
    "env.MADEIRA_AUDIO_RESUME": {"category": "Audio", "title": "Bring game audio back after an interruption", "kind": "bool",
                "default": "0",
                "note": "Default off: after a call, Siri, an alarm or a suspension the sound stays off until the game restarts. "
                        "1: the audio session is activated again and the output restarted; while iOS holds it stopped the game's "
                        "audio clock keeps running. Logged as [audio] interruption began / ended. Read when the session starts."},
    "env.MADEIRA_AUDIO_GAIN": {"category": "Audio", "title": "Game volume at the output (%)", "kind": "int", "default": "100",
                "note": "Percent of the game's level, 10-200; unset or 100 leaves it unchanged. Read once, at the first audio "
                        "endpoint. Set it in the game's own file."},
    "env.MADEIRA_TAIL_CARVE_EXEC_CHECK": {"category": "Memory & JIT pool", "title": "Refuse a code buffer that cannot execute",
                "kind": "bool", "default": "1",
                "note": "Default on: a new emulator code buffer whose first 16 MB hold a JIT-pool page that lost execute "
                        "permission for good is refused, and the emulator asks for half the size elsewhere. 0: every buffer is "
                        "granted, as before. Read once per session."},
    "env.MADEIRA_EA_CEF": {"category": "Memory & JIT pool", "title": "A store launcher's Chromium in one process", "kind": "bool",
                "default": "0",
                "note": "Default off; set with env.MADEIRA_SC_PA_POOLS = 2 for the EA app's launcher. EADesktop.exe runs "
                        "--single-process with V8 --jitless (MADEIRA_JITLESS = 0 keeps V8's JIT), its --type= children are "
                        "refused, and its four PartitionAlloc pools get the four 16 GB slots of the address band instead of "
                        "overlapping. No effect on any other program."},
    "env.MADEIRA_EA_CEF_FLAGS": {"category": "Memory & JIT pool", "title": "Extra EADesktop.exe switches", "kind": "text", "default": "",
                "note": "Appended verbatim to EADesktop.exe's command line while env.MADEIRA_EA_CEF is on (e.g. --disable-gpu)."},
    "env.MADEIRA_EA_CEF_CMDLINE": {"category": "Memory & JIT pool", "title": "Rewrite EADesktop.exe's command line", "kind": "bool",
                "default": "1",
                "note": "Default on. 0: while env.MADEIRA_EA_CEF is on, EADesktop.exe's command line is not rewritten; its "
                        "--type= children are still refused. For testing a switch the launcher may not know."},
    "env.MADEIRA_NTDLL_DATA_SYNC_RANGE": {"category": "Memory & JIT pool", "title": "ntdll data patches copy only the bytes asked for",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: when a 64-bit game changes the protection of a few bytes of ntdll's writable data, only "
                        "those bytes are copied to the copy ntdll runs from, not the whole page (which also overwrote live "
                        "callbacks next to the slot). Logged as [ntdll-data-sync]. Read once per session."},
    "env.MADEIRA_FAULT_LOOP_GUEST_PROGRESS": {"category": "Exceptions & threads",
                "title": "A run of breakpoints at different addresses is not a stuck thread", "kind": "bool", "default": "0",
                "note": "Default off. 1: the loop breaker (50 faults at one place end the thread) no longer counts int3 traps at "
                        "different guest addresses as one stuck fault, though the emulator raises all of them from one host "
                        "instruction. Logged as [fault-progress]. Read once per session."},
    "env.MADEIRA_FAULT_GUARD_GUEST_RIP": {"category": "Exceptions & threads", "title": "Fault guards tell FEX's invalid instructions apart",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: the fault-storm guards also key an invalid-instruction delivery on the guest instruction "
                        "FEX saved, so a program that steps over a long run of them in its own handler is not ended while it "
                        "advances, and the 50-fault page breaker counts memory faults only. Logged as [redeliv] guest_rip. Read "
                        "once per session."},
    "env.MADEIRA_FAULT_GUARD_RATE": {"category": "Exceptions & threads", "title": "Fault-storm guards end only a real storm",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a run of 2000 faults at one instruction ends the game only when it is dense (inside half "
                        "a second) or presenting makes no progress, and the 5-repeat guard counts per thread within 5 ms; for a "
                        "Unity title that throws managed exceptions through null-check traps while it keeps drawing. Read once "
                        "per session."},
    "env.MADEIRA_VCRT_ARM64_AUTO": {"category": "Wine core (ntdll)", "title": "ARM64 Visual C++ marker for Unreal games", "kind": "bool", "default": "1",
                "note": "Default on: a game with an Unreal Engine folder (Engine\\Binaries or Engine\\Extras) starts with "
                        "env.MADEIRA_VCRT_ARM64_KEY = 1, so its bootstrap stops asking for the ARM64 Visual C++ redistributable "
                        "(Satisfactory, Subnautica 2). A MADEIRA_VCRT_ARM64_KEY line in madeira.cfg or the game's config wins. "
                        "0: only such a line sets it. Read at launch."},
    "env.MADEIRA_VCRT_X64_KEY": {"category": "Wine core (ntdll)", "title": "x64 Visual C++ runtime marker", "kind": "text", "default": "",
                "note": "Default empty: nothing written, except for an Unreal Engine game, which gets 1 automatically (env.MADEIRA_VCRT_X64_AUTO). 0 turns it off for a game. 1 (or a version): the session has the x64 Visual C++ 2015-2022 Installed marker (volatile keys; one the prefix has is left alone). Read at session start."},
    "env.MADEIRA_VCRT_ARM64_KEY": {"category": "Wine core (ntdll)", "title": "ARM64 Visual C++ runtime marker", "kind": "text", "default": "",
                "note": "Default empty: nothing written, except for an Unreal Engine game, which gets 1 automatically "
                        "(env.MADEIRA_VCRT_ARM64_AUTO). 0 turns it off for a game. 1 (or a version such as 14.50.35717): the session has the ARM64 Visual "
                        "C++ 2015-2022 redistributable's Installed marker (volatile keys; one the prefix has is left alone), for "
                        "an Unreal bootstrap program that sees an ARM64 machine and stops asking for that redistributable "
                        "(exit 0x2329). Read at session start."},
    "env.MADEIRA_TINY_WINDOW_FIX": {"category": "Windows, display & input", "title": "Size a tiny game window to the screen",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: a window a swapchain presents into whose client area stays under 160x120 for 3 seconds "
                        "while the swapchain draws 320x200 or more is sized to the virtual screen (at most twice per window). "
                        "Needs a desktop (Dock) session. Logged as [tiny-win]. Read at session start."},
    "env.MADEIRA_RECOVERY_LOG_SAMPLE": {"category": "Exceptions & threads", "title": "Sample routine instruction recovery logs",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: of FEX's records about each recovered invalid instruction (C000001D) only the first 16 "
                        "and every 1024th are kept, and of the shared-trap ILL reports the first 8 and every 1024th; only the "
                        "log changes. For a game that recovers thousands a second. Read before guest threads start."},
    "env.MADEIRA_RESERVED_REMAP": {"category": "Memory & JIT pool", "title": "Last resort for a refused window placement",
                "kind": "bool", "default": "1",
                "note": "Default on, and only on the path that already fails: when the system refuses every placement of a "
                        "32-bit program's request inside its 4 GB window (ENOMEM), the first refused range, which Wine's tables "
                        "call free, is unmapped and mapped again without overwriting; if that fails the request fails as before. "
                        "0: no last resort. Read when a program starts."},
    "env.MADEIRA_VDCFG_PATH": {"category": "Windows, display & input", "title": "QueryDisplayConfig lists the monitor's path",
                "kind": "bool", "default": "0",
                "note": "Default off: success with no path, as before. 1: QueryDisplayConfig returns the virtual monitor's one path "
                        "(source and target mode, the desktop size) and DisplayConfigGetDeviceInfo names its source, target and "
                        "adapter and answers its preferred mode and colour info, for a game that builds its fullscreen window from "
                        "the paths (Unity, e.g. REPLACED: white screen)."},
    "env.MADEIRA_REDELIV_CHILD_ONLY": {"category": "Exceptions & threads", "title": "A fault storm in a helper program ends only that program",
                "kind": "bool", "default": "1",
                "note": "Default on: when the fault-storm guard gives up on a thread of a program the session started (a "
                        "launcher's helper), that program ends and the app keeps running; the session's first program keeps the "
                        "old ending. 0: the whole app ends for every storm, as before."},
    "env.MADEIRA_USER_VA_GB": {"category": "Memory & JIT pool", "title": "Address space the game is told it has (GiB)", "kind": "int",
                "default": "0",
                "note": "Default 0 (off): a 64-bit game is told its user address space is what the device maps. N (4-4096, never "
                        "more than the real figure): it is told N GiB; only the figure changes, not placement. For a game that "
                        "sizes one reservation from it and quits when it cannot get it (32 is the value to try). Logged as "
                        "[user-va]. Read once per session."},
    "env.MADEIRA_ANON_CAS_FLUSH": {"category": "Exceptions & threads", "title": "Atomic code patches go through the emulator", "kind": "bool",
                "default": "0",
                "note": "Default off: a compare-and-swap the game does on its own executable memory (a .NET runtime patching a stub "
                        "it ran) is completed by the host. 1: it is handed to the emulator, which discards its translation of the "
                        "page first, as in older builds. Slower. Logged as [anon-cas]. Read once per session."},
    "env.MADEIRA_VA_PRESSURE_GAP_OK": {"category": "Memory & JIT pool", "title": "A slow scan through the refused hole is not pressure",
                "kind": "bool", "default": "0",
                "note": "Default off. 1: an address-space scan that succeeded after grinding through the hole iOS refuses below the "
                        "app image does not mark the address space as under pressure (which steers big reservations away from "
                        "the swap tier). Read once."},
    "env.MADEIRA_ATOM_ARG": {"category": "Windows, display & input", "title": "Atoms in a 32-bit program's class and property names",
                "kind": "bool", "default": "1",
                "note": "Default on: a class or property name given as an atom that arrives offset by the 32-bit program's window "
                        "base (inside its never-mapped first 64 KB) is taken as the atom, not read as a string pointer. 0 turns "
                        "it off."},
    "env.DOTNET_EnableWriteXorExecute": {"category": "Wine core (ntdll)", "title": ".NET runtime: W^X mapping", "kind": "text", "default": "",
                "note": "Passed into the game's environment and read by the .NET (CoreCLR) runtime itself. 0 turns off its "
                        "write-xor-execute double mapping of JIT code, for a .NET game whose JIT stops at start."},
    "env.DOTNET_GCRegionRange": {"category": "Wine core (ntdll)", "title": ".NET runtime: GC region reservation", "kind": "text", "default": "",
                "note": "Passed into the game's environment and read by the .NET runtime: the size (hex bytes) of the address "
                        "range its regions GC reserves at start, for a .NET game whose default reservation fails."},
    "env._JAVA_OPTIONS": {"category": "Wine core (ntdll)", "title": "Java runtime options", "kind": "text", "default": "",
                "note": "Passed into the game's environment and read by a bundled Java runtime (e.g. -XX:-UseZGC to leave a garbage "
                        "collector off that cannot map its heap here)."},
    "dxmt": {"title": "DXMT options (a=b;c=d)",
             "note": "Exported as DXMT_CONFIG with the options joined by ';', a library game's own dxmt options after these: "
                     "e.g. d3d11.mipClampBC=1;d3d11.preferredMaxFrameRate=30. DXMT reads at most 259 characters of it, "
                     "and nothing at all from a longer value (ml1255)."},
    "gl-backend": {"title": "OpenGL backend (desktop OpenGL for wined3d and OpenGL games; WineMetalGL is experimental)", "kind": "choice",
             "note": "Unset: zink when the bundle has gl/libOSMesa.dylib, else gles. zink: desktop OpenGL 3.3-4.x on Mesa Zink + MoltenVK. "
                     "wmgl: desktop OpenGL through WineMetalGL (OpenGL on Metal, no Vulkan layer; gl/libwinemetalgl.dylib, iOS 26; "
                     "experimental, opt-in; WineMetalGL is LGPL-3.0-or-later, backend by BOR1NG / aaf2tbz, PR #8). gles: Apple's OpenGL ES 3.0. "
                     "The driver falls back to gles by itself if zink or wmgl cannot start. MADEIRA_GL_BACKEND in the environment wins.",
             "choices": [("", "Default"), ("zink", "Zink (Mesa)"), ("wmgl", "WineMetalGL (experimental)"), ("gles", "OpenGL ES")]},
    "metalfx-upscale": {"title": "MetalFX upscaling factor", "kind": "choice",
             "note": "Scales the presented picture with Apple's MetalFX spatial scaler (Direct3D 11 and 12). Usually set per game in Game details > Display.",
             "choices": [("", "Off"), ("1.5", "1.5x"), ("2", "2x")]},
}


# (test-defaults) Rule 3 as changed Dec 9 2026 (job T; replaces job L's "every queued fix starts ON"): in INTERNAL TEST
# builds (Info.plist MadeiraTestBuild = 1, build/tools/set-test-build-stamp.sh) every risky fix and every fix written for
# named games is OFF, and starts ON only for those games (the third item: exe:<file name> and/or steam:<app id>, matched
# at launch by TestDefaults.applyForGame). Only pure logging (and features that are inert by themselves) may be ON for
# every game. Public builds keep the normal defaults. Rendered as testDefault/testGames (TestDefaults.swift sets them
# with overwrite 0: any config line, a game's own line and the kill list win). testRisk "risky: why" goes into the build
# notes (build/tools/build-notes-fixes.py). The full inventory, with what is OFF everywhere and why, is
# docs/test-defaults-inventory.tsv. Never here: rule-15 bypasses (JIT_ALIAS_RELEASE, FEX_DECODE_PAST_CALL).
_OW = "exe:Overwatch.exe exe:Overwatch_loader.exe steam:2357570"
_BO3 = "exe:BlackOps3.exe steam:311210"
_DETROIT = "exe:DetroitBecomeHuman.exe steam:1222140"
_RE9 = "exe:re9.exe steam:3764200"
_OWB = _OW + " exe:Battle.net.exe"   # 205: Overwatch 2 and Battle.net
_FH6 = "exe:ForzaHorizon6.exe steam:2483190"
# Trackmania, Far Cry 4, Watch Dogs, Combat Master (ubisoft-self-write), Riders Republic, Steep (ubisoft-connect-games)
_HOOK64 = ("steam:2225070 exe:Trackmania.exe steam:298110 exe:FarCry4.exe steam:243470 exe:Watch_Dogs.exe "
           "steam:2281730 exe:CombatMaster.exe"
           " steam:2290180 exe:RidersRepublic.exe steam:460920 exe:steep.exe dir:Epic%20Games/TrackmaniaNext")
# plain-code-memory-lists: 32-bit Unity games on their own old mono.dll whose logs show 29,000 to 232,000 trapped stores a second
_OLD_MONO32 = " steam:339800 exe:HuniePop.exe steam:426790 exe:GrowUP.exe steam:1840490 exe:Christmas%20Massacre.exe"
TEST_DEFAULTS = {
    # (small-buffers) 64-bit Direct3D 11 games with 98 to 672 MB in buffers of up to 4 KB ("buffers by size: <=4K=" in 2,276 player logs of Dec 25):
    # Just Cause 3 672, Stray 638, Hearts of Iron IV 338, Scarlet Nexus 316, Palworld 250, Sifu 180, Queen's Domain 120, Tekken 7 111, Kingdom Hearts III 98, Tell Me Why 98. Not run on a device.
    "env.MADEIRA_DXMT_SMALL_BUFFERS": ("1", "risky: a small Direct3D buffer gets its whole page of memory only when the game writes it often",
                                       "steam:225540 exe:JustCause3.exe steam:1332010 exe:Stray-Win64-Shipping.exe steam:394360 exe:hoi4.exe steam:1665140 exe:ScarletNexus-Win64-Shipping.exe "
                                       "steam:1623730 exe:Palworld-Win64-Shipping.exe exe:Palworld.exe exe:Sifu-Win64-Shipping.exe exe:Sifu.exe steam:1799840 exe:QueensDomain-Win64-Shipping.exe "
                                       "steam:389730 exe:TekkenGame-Win64-Shipping.exe exe:TEKKEN%207.exe steam:2552450 exe:KINGDOM%20HEARTS%20III.exe steam:1180660 exe:TME-Win64-Shipping.exe"),
    # dxmt-async-pso: Counter-Strike 2 stood still up to 2.6 s at a time in a match while shaders were built (iPhone18,2, 0.3.11, Dec 25)
    "env.MADEIRA_DXMT_ASYNC_PSO": ("1", "risky: Direct3D 11 draws whose shaders are still being built are left out until they are ready", "steam:730 exe:cs2.exe steam:1422450 exe:deadlock.exe steam:1048290"),   # dxmt-async-pso-games: Deadlock and Heavy Rain Demo show the same sign (HeavyRain.exe is left out: the full game has the same file name and no log)
    # (batch 2) manifest-keep, dock-wait-library, installscript-scan-light and steam-offline have NO row: off in every
    # build until the drive investigation says they are safe.
    # (batch 3, build 202) acf-write-log needs no row: env.MADEIRA_ACF_LOG is log only and on by default in the
    # wineserver. No row for every game was added; X64_API_BODIES has NO row (Overwatch 2's own config only: it broke 194).
    # every game: log only, or inert by itself
    "env.MADEIRA_AUTO_FIX_KEEP_FURTHER": ("1", "risky: a fix Madeira added by itself stays after a stop when its log lines are gone and a window showed; lines taken out before are tried once more (auto-fix-keep-further)", "exe:sonic_x_shadow_generations.exe exe:sonicracingcrossworldssteam.exe steam:2513280 steam:2486820"),
    "env.MADEIRA_LOG_OUTBOX": ("1", "safe"),                  # log-outbox: test builds send their logs; public builds off
    # (quick-calls) locks, TlsGetValue and GetCurrentThreadId answered inside translated code: the games that call them most
    "env.MADEIRA_CS_X64": ("1", "risky: a free critical section is taken in translated code", "steam:239140 exe:DyingLightGame.exe steam:374320 exe:DarkSoulsIII.exe steam:1245620 exe:eldenring.exe steam:814380 exe:sekiro.exe"),
    "env.MADEIRA_TLS_X64": ("1", "risky: TlsGetValue and GetCurrentThreadId are answered in translated code", "steam:239140 exe:DyingLightGame.exe steam:374320 exe:DarkSoulsIII.exe steam:1245620 exe:eldenring.exe steam:814380 exe:sekiro.exe"),
    # ubisoft-self-write (build 231): programs that hook their own ntdll and quit with 0xDEADC0DE when that fails
    # Assassin's Creed II (32-bit, Steam 33230; its upc.exe shows "Error at hooking API" on 0.3.3): self write + merge guard only, no 64-bit hook zone
    "env.MADEIRA_X64_HOOK_ZONE": ("1", "risky: a 64-bit program's DLLs load below 16 MB kept free above its ntdll", _HOOK64),
    "env.MADEIRA_SELF_WRITE": ("1", "risky: a program's writes into its own memory go in-process", _HOOK64 + " steam:220240 exe:FC3UpdaterSteam.exe exe:UplayLaunch.exe exe:UbisoftConnect.exe exe:upc.exe steam:33230 exe:AssassinsCreedIIGame.exe"),
    "env.MADEIRA_RESERVED_MERGE_GUARD": ("1", "risky: a growing memory area stops at the emulator's own area", _HOOK64 + " steam:220240 exe:FC3UpdaterSteam.exe exe:UplayLaunch.exe exe:UbisoftConnect.exe exe:upc.exe steam:33230 exe:AssassinsCreedIIGame.exe"),
    "env.MADEIRA_SELF_WRITE_PRIVATE": ("1", "risky: also into memory it allocated", "steam:2225070 exe:Trackmania.exe steam:2281730 exe:CombatMaster.exe steam:2290180 exe:RidersRepublic.exe steam:460920 exe:steep.exe dir:Epic%20Games/TrackmaniaNext"),
    # (getdata-rest) games whose render thread was measured asking the GPU query again and again in a closed loop, builds 231-233
    "env.MADEIRA_D3D11_GETDATA_PARK": ("2", "risky: a thread that polls a Direct3D 11 query in a closed loop sleeps up to 0.5 ms per poll until the GPU is done",
                                       "steam:1654660 exe:EnGarde.exe steam:396900 exe:Grip.exe steam:1954200 exe:Kena.exe steam:1210320 steam:1623730 exe:Palworld.exe "
                                       "steam:1977530 steam:495420 exe:StateOfDecay2-Win64-Shipping.exe steam:4573090 exe:Pibcremental.exe steam:1092730 "
                                       "steam:710920 exe:DarksidersGenesis.exe steam:1971650 exe:Octopath_Traveler2.exe steam:2701660 exe:DQIIIHD2DRemake.exe "
                                       "steam:1313140 steam:627270 exe:Injustice2.exe"),
    # (dyn-reserve) Direct3D 11 games measured remaking 4,700 to 62,000 thrown-away buffers a second ("dynamic recycle" in player logs
    # 8687EDA8, 59EDD12F, 025D8173, 04A52F33, 14FD6A8A, 3F7B3485). At most 48 MB more memory. Not run on a device.
    "env.MADEIRA_DXMT_DYN_RESERVE": ("1", "risky: Direct3D keeps up to 48 MB more finished copies of busy buffers for reuse",
                                     "steam:227300 exe:eurotrucks2.exe steam:883710 exe:re2.exe steam:952060 exe:re3.exe steam:489830 exe:SkyrimSE.exe "
                                     "steam:1092730 steam:361420 exe:Astro-Win64-Shipping.exe"),
    # (zink-samplers) Slay the Spire 2 on OpenGL: 6 to 8 fps in all 5 iPhone logs on 0.3.4 to 0.3.6. One particle shader has 26 textures, does not
    # link with 16 ("Too many vertex shader texture samplers") and Godot then repeats its whole warm-up on every frame. Its lock calls were 35% of the main thread.
    "env.MADEIRA_ZINK_SAMPLERS_32": ("1", "risky: OpenGL programs may use 32 textures for each shader stage instead of 16", "steam:2868840 exe:SlayTheSpire2.exe"),
    "env.MADEIRA_FUTEX_FASTPATH": ("1", "risky: a wake with no thread waiting returns at once", "steam:2868840 exe:SlayTheSpire2.exe"),
    "env.MADEIRA_SYNC_LEAN": ("1", "risky: no lock history for the log", "steam:2868840 exe:SlayTheSpire2.exe"),
    # dock-web-helper: the game quits when ISteamHTMLSurface has no web helper to talk to
    "env.MADEIRA_DOCK_WEB_HELPER": ("1", "risky: Dock starts Valve's steamwebhelper.exe beside the game, downloaded at Play", "steam:231430 exe:RelicCoH2.exe"),
    # child-ntdll-own: a new process whose own ntdll copy is missing from the table gets another one (OMORI hung at start)
    "env.MADEIRA_CHILD_NTDLL_OWN": ("1", "queued fix: a starting process always runs on its own ntdll copy", "steam:1150690 exe:omori.exe"),
    # 205 per game, internal builds only
    "env.MADEIRA_HIDE_WINE_EXPORTS": ("1", "risky: the program no longer finds ntdll's wine_get_* lookups; diagnosis", _OWB),
    "env.FEX_MULTIBLOCK": ("0", "risky: slower; part of the Overwatch 2 test config", _OWB),
    # (aot-diskcache rev 4) the one game whose saved-code runs were measured on a phone (builds 204 and 205). The cap is per
    # program; past it nothing more is saved.
    "env.FEX_DISKCACHE": ("1", "risky: translated code is kept on storage and reused at the next start", _RE9),
    "env.FEX_DISKCACHEMAXFILESIZE": ("536870912", "risky: size cap of that file, 512 MB", _RE9),
    # (qpc-spin-relief, build 231) games measured reading the clock in a closed loop on one thread; A.A.U. Black Site's render
    # thread does it while it waits for the GPU (aau-spin-relief)
    "env.MADEIRA_QPC_SPIN_RELIEF": ("100", "risky: a thread that polls the clock without a break sleeps 100 us per poll; changes frame pacing by up to that much",
                                    "exe:StateOfDecay2-Win64-Shipping.exe steam:495420 exe:DarkSoulsIII.exe steam:374320 exe:ASTLIBRA.exe steam:1718570 exe:SlayTheSpire2.exe steam:2868840 steam:3607440 steam:2131650 exe:sekiro.exe steam:814380"),
    # Plutonium (Call of Duty community client): its launcher dies in 0.2 s, or its bootstrapper waits for ever (plutonium-start)
    "env.MADEIRA_FEX_IOSB_WOW": ("1", "risky: the 32-bit emulator's own console and file writes use another status block", "exe:plutonium.exe exe:plutonium-launcher-win32.exe exe:plutonium-bootstrapper-win32.exe"),
    "env.MADEIRA_FEX_WOW_TCM_RECURSIVE": ("1", "risky: changes locking in the 32-bit emulator (fex-wow-recursive-tcm)", "exe:plutonium.exe exe:plutonium-launcher-win32.exe exe:plutonium-bootstrapper-win32.exe"),
    "env.MADEIRA_DSOUND_LISTENER_LOCK": ("1", "risky: changes dsound mixing locks", "exe:FalloutNV.exe steam:22380 exe:oblivion.exe steam:22330 dir:Epic%20Games/FalloutNewVegas"),
    "env.MADEIRA_AUDIO_RETRY_MS": ("2", "risky: wakes the game's sound thread more often (audio-short-ring)",
                                   "exe:ffxiiiimg.exe steam:292120 exe:BH6.exe steam:221040 exe:SpaceEngine.exe steam:314650 "
                                   "exe:hoi4.exe steam:394360 exe:SpeedRunners.exe steam:207140"),
    "env.MADEIRA_XAUDIO2_KEEP_BUILTIN": ("1", "risky: these games get Wine's XAudio2 2.7 where they got none (xaudio2-keep-builtin)",
                                         "exe:SSSS.exe steam:348710 exe:F1_2013.exe steam:329440 steam:202970 steam:202990 steam:212910 steam:223670"),
    "env.MADEIRA_DSOUND_ZERO_ALIGN_GUARD": ("1", "risky: changes dsound mixing", "exe:FalloutNV.exe steam:22380 exe:oblivion.exe steam:22330 dir:Epic%20Games/FalloutNewVegas"),
    "env.MADEIRA_DSOUND_FREE_QUARANTINE": ("1", "risky: released DirectSound buffers are kept out of reuse (dsound-free-quarantine)", "exe:FalloutNV.exe steam:22380 exe:oblivion.exe steam:22330 dir:Epic%20Games/FalloutNewVegas"),
    "env.MADEIRA_STEAM_UPDATE_TRACE": ("1", "safe: log only (steam-update-trace)", "exe:BlackOps3.exe steam:311210"),
    "env.MADEIRA_KK_TESS_INDIRECT": ("1", "risky: changes how the KosmicKrisp Vulkan driver sizes indirect tessellated draws", "steam:1203620 exe:enshrouded.exe"),   # kk-tess-indirect
    "env.MADEIRA_KK_DEVICE_BARRIERS": ("1", "risky: extra shader barriers in the KosmicKrisp Vulkan driver, may cost GPU time", "steam:1174180 exe:RDR2.exe"),   # kk-rdr2-barriers
    "env.MADEIRA_DXIL_DUAL_SOURCE": ("1", "risky: changes how DXIL pixel shaders are compiled", "steam:1374490 steam:1962700 dir:XboxGames/Subnautica%202%20(Game%20Preview)"),
    # 223 per game (README of each fix)
    "env.MADEIRA_SELF_VM_WRITE": ("1", "risky: a process's writes into its own memory go in-process", "steam:1551360 exe:ForzaHorizon5.exe"),
    "env.MADEIRA_TINY_WINDOW_FIX": ("1", "risky: sizes a swapchain window left under 160x120 to the screen", "steam:227300 steam:270880 exe:eurotrucks2.exe exe:amtrucks.exe"),
    "env.MADEIRA_NFSW_BATCH": ("1", "risky: batches Direct3D 9 draws, errors are reported late (only nfsw.exe on the native d3d9 route)", "exe:nfsw.exe"),   # d3d9-nfsw-batch
    # 224 per game: the two untested fixes, on only for their own games
    "env.MADEIRA_SHORT_MAP_WOW_SLOT": ("1", "risky: keeps the only 32-bit slot of a 454 GB address map free (does nothing on other maps)", "steam:250900 exe:isaac-ng.exe steam:224760 exe:fez.exe steam:219150 exe:hotlinemiami.exe steam:274170"),   # short-map-slot-arena
    "env.MADEIRA_SHORT_MAP_HOLD_WALK": ("1", "risky: short-map hold check walks the map entries (only runs where SHORT_MAP_WOW_SLOT = 1)", "steam:250900 exe:isaac-ng.exe steam:224760 exe:fez.exe steam:219150 exe:hotlinemiami.exe steam:274170"),
    # (d3d9-vertex-range) per game: Resident Evil 4 (2005), the game the fix was written for; off everywhere else
    "env.DXMT_D9_VB_RANGE": ("1", "risky: Direct3D 9 non-indexed draws upload only the vertices they read", "steam:254700 exe:bio4.exe"),
    # henry-stickmin-rwx-plain: Adobe AIR's code chunks stay plain memory (13 of 13 logged crashes were inside the chunk just moved to the JIT pool)
    "env.MADEIRA_WOW_RWX_PLAIN_REREAD": ("1", "risky: the 32-bit plain-memory setting is read again on every call", "steam:1089980 exe:henrystickmin.exe" + _OLD_MONO32),
    "env.MADEIRA_ORPHAN_SAFE_READ": ("1", "risky: the orphan-lock check reads through Mach (crash report a player, build 225)", "steam:813780 exe:AoE2DE_s.exe"),
    "env.MADEIRA_PUKEY_BINNED3_AUTO": ("1", "risky: allocator slots in the game's own image are made smaller", "steam:4150720 exe:pukey_goddess_shot_trick-win64-shipping.exe"),
    "env.MADEIRA_WOW_RWX_PLAIN": ("1", "risky: a 32-bit program's own code memory is plain read/write, not JIT-pool aliased", "steam:1089980 exe:henrystickmin.exe" + _OLD_MONO32),
    "env.MADEIRA_SMC_HOT_PAGE": ("0", "risky: every write to a code page drops its translations (as The Escapists 2 runs)", _OLD_MONO32.strip()),
    # plain-code-memory-lists: Java games that write into their own code memory all the time, as Project Zomboid
    "env.MADEIRA_X64_RWX_PLAIN": ("1", "risky: a 64-bit program's own code memory is plain read/write, not JIT-pool aliased", "steam:1127400 exe:Mindustry.exe exe:starsector.exe dir:Fractal%20Softworks/Starsector"),
    # small-map-third-window: these start through a launcher; with the 32-bit SteamService that is three 32-bit programs, and a 63 GB map allows two
    "env.MADEIRA_WOW_SMALL_VA_SLOTS": ("3", "risky: one more 32-bit program at once on a phone with a 63 GB address map", "steam:15100 exe:assassinscreed_game.exe steam:49520 exe:borderlands2.exe steam:35140 exe:shippingpc-bmgame.exe steam:200260 exe:batmanac.exe"),
    # 223 per game (Drunken Goddess Reflux only; both off everywhere else)
    "env.MADEIRA_NV12": ("1", "risky: Direct3D 11 NV12 video textures (outside code, VertXcorporation)", "steam:4150720 exe:pukey_goddess_shot_trick-win64-shipping.exe"),
    "env.MADEIRA_WG_AVC_APERTURE": ("1", "risky: H.264 crop window follows the decoded size (outside code, VertXcorporation)", "steam:4150720 exe:pukey_goddess_shot_trick-win64-shipping.exe"),
    # mirrors-edge-steam-views: the readback trace for Mirror's Edge only (its 32-bit steam_api found no ActiveProcess key on 225)
    "env.MADEIRA_DOCK_READBACK": ("1", "safe", "steam:17410 exe:mirrorsedge.exe steam:348710 exe:ssss.exe steam:322170 exe:geometrydash.exe"),
    # dock-ceg-service-restart: on only for the games it was written for
    "env.MADEIRA_DOCK_CEG_SERVICE_RESTART": ("1", "risky: Dock restarts the Steam Client Service when it died after its start (dock-ceg-service-restart)", "steam:50130 exe:mafia2.exe"),
    # dock-ceg-scm-restart: on only for the games it was written for
    "env.MADEIRA_DOCK_CEG_SCM_RESTART": ("1", "risky: Dock restarts the service manager it started (dock-ceg-scm-restart)", "steam:50130 exe:mafia2.exe"),
    # audit-crash-ring (log only): the last blocks before the crash, for two games whose logs don't say why they stop
    "env.MADEIRA_BLOCK_RING": ("1", "trace: keeps the last 4096 pieces of code a thread ran and logs them when the game crashes", "steam:3227590 exe:MIDA.exe exe:Arphros.exe"),
    # suspend-lock-safe: on only for the games whose logs show a thread paused with FEX's lock held
    "env.MADEIRA_SUSPEND_LOCK_SAFE": ("1", "risky: SuspendThread waits until the thread holds no emulator lock", "steam:4380490 exe:catmailco.exe steam:4530370 exe:fm.exe steam:2508780 exe:SOSGrandBazaar.exe exe:PeepingHG2.exe exe:Yakuzarogue.exe steam:2333000 exe:Carpenter.exe steam:2638080 exe:Annihilated.exe steam:3636770 exe:ServantOfTheLake.exe"),
    # wow-keep-alert: on only for the games whose logs show a thread asleep on a free lock
    "env.MADEIRA_WOW_KEEP_ALERT": ("1", "risky: changes how 64-bit waits end on a 32-bit game's threads", "steam:359870 exe:FFX.exe exe:FFX-2.exe exe:DREDGE.exe steam:1562430 steam:1150690"),
    # fex-moffs-rip: on only for the games it was written for
    "env.MADEIRA_FEX_MOFFS_RIP": ("1", "risky: fEX: MOV with a literal address records its place in the program (fex-moffs-rip)", "steam:13250 exe:unreal.exe steam:13240"),
    # fex-exit-runaway: on only for the games it was written for
    "env.MADEIRA_FEX_EXIT_RUNAWAY": ("1", "risky: fEX: end a process whose exit keeps asking the closed emulator for code (fex-exit-runaway)", "steam:1203620 exe:enshrouded.exe"),
    # fex-inval-null-thread: on only for the games it was written for
    "env.MADEIRA_FEX_INVAL_NULL_THREAD": ("1", "risky: fEX: skip a thread without caches in the code-invalidation walk (fex-inval-null-thread)", "steam:238320 exe:olgame.exe steam:12110 exe:gta-vc.exe"),
    # fex-ec-teardown-ctx: on only for the games it was written for
    "env.MADEIRA_FEX_EC_TEARDOWN_CTX": ("1", "risky: fEX: an exception after the emulator closed goes on to Wine (fex-ec-teardown-ctx)", "steam:1903340 exe:sandfall-win64-shipping.exe"),
    # fex-flush-selfshared: on only for the games it was written for
    "env.MADEIRA_FEX_FLUSH_SELFSHARED": ("1", "risky: fEX: a code flush does not wait for the lock its own thread holds (fex-flush-selfshared)", "steam:4530370"),
    # wine-xaudio2-callbacks: on only for the games it was written for
    "env.MADEIRA_XAUDIO2_CALLBACK_ORDER": ("1", "risky: xAudio2: publish engine callbacks before their count (wine-xaudio2-callbacks)", "exe:tesv.exe steam:72850"),
    # wine-codesign-roots: on only for the games it was written for
    "env.MADEIRA_CODESIGN_ROOTS": ("1", "risky: winVerifyTrust: trust a code-signing root Windows trusts (wine-codesign-roots)", "steam:287700 exe:mgsvtpp.exe"),
    # wine-dns-refuse-crash: on only for the games it was written for
    "env.MADEIRA_DNS_REFUSE_CRASH": ("1", "risky: sockets: answer the crash-upload host lookup at once (wine-dns-refuse-crash)", "steam:4000 exe:gmod.exe exe:gmod_win64.exe"),
    # wine-import-appdir: on only for the games it was written for
    "env.MADEIRA_IMPORT_APPDIR": ("1", "risky: loader: look for a missing import in the program folder too (wine-import-appdir)", "steam:698780 exe:ddlc.exe"),
    # wine-sleep-kernel-apc: on only for the games it was written for
    "env.MADEIRA_SLEEP_KERNEL_APC": ("1", "risky: sleep: run queued I/O completions during a plain sleep (wine-sleep-kernel-apc)", "steam:220240 exe:fc3updatersteam.exe steam:298110 exe:farcry4.exe steam:2225070 exe:trackmania.exe steam:2290180 exe:ridersrepublic.exe steam:460920 exe:steep.exe dir:Epic%20Games/TrackmaniaNext"),
    # wine-overlapped-system-apc: on only for the games it was written for
    "env.MADEIRA_OVERLAPPED_SYSTEM_APC": ("1", "risky: overlapped I/O: polls let system completions run (wine-overlapped-system-apc)", "steam:220240 exe:fc3updatersteam.exe steam:2225070 exe:trackmania.exe exe:farcry3.exe exe:farcry3_d3d11.exe steam:2290180 exe:ridersrepublic.exe steam:460920 exe:steep.exe dir:Epic%20Games/TrackmaniaNext"),
    # wine-rpc-assoc-rebind: on only for the games it was written for
    "env.MADEIRA_RPC_ASSOC_REBIND": ("1", "risky: rPC: bind again when a restarted server refuses the old group (wine-rpc-assoc-rebind)", "steam:50130 exe:mafia2.exe"),
    # wine-enumfonts-facename: on only for the games it was written for
    "env.MADEIRA_ENUMFONTS_FACENAME": ("1", "risky: fonts: cut a face name that does not fit (wine-enumfonts-facename)", "steam:39140 exe:ffvii_launcher.exe"),
    # wine-hide-host-version-plist: on only for the games it was written for
    "env.MADEIRA_HIDE_HOST_VERSION_PLIST": ("1", "risky: files: hide the device's own version file from the program (wine-hide-host-version-plist)", "steam:698780 exe:ddlc.exe"),
    # dxmt-update-subresource-staging: on only for the games it was written for
    "env.DXMT_UPDATE_SUBRESOURCE_STAGING": ("1", "risky: direct3D 11: drop UpdateSubresource on a staging buffer (dxmt-update-subresource-staging)", "exe:fifa23.exe steam:1811260"),
    # dxmt-layer-format-safe: on only for the games it was written for
    "env.MADEIRA_GUARD_4K": ("1", "risky: an access beside a guard page opens its 16 KB iOS page (guard-page-4k)", "steam:2537590 exe:FlightSimulator2024.exe"),
    "env.MADEIRA_VA_HINT_PAST_END": ("1", "risky: a reservation wanted past the end of the iOS map is placed elsewhere (va-hint-past-end)", "steam:418530 exe:Spel2.exe"),
    "env.MADEIRA_CONSOLE_TITLE_QUIET": ("1", "risky: title and colour calls answer yes when there is no console (console-title-quiet)", "steam:413150 exe:StardewModdingAPI.exe"),
    "env.DXMT_LAYER_FORMAT_SAFE": ("1", "risky: dXMT: never hand the screen layer a pixel format it refuses (dxmt-layer-format-safe)", "exe:war3.exe exe:WizardGraphicalClient.exe steam:799960"),
    # dxmt-buffer-rtv-empty: on only for the games it was written for
    "env.MADEIRA_BUFFER_RTV_EMPTY": ("1", "risky: direct3D 11: answer a render target view on a buffer with no view (dxmt-buffer-rtv-empty)", "exe:bf3.exe exe:Need%20For%20Speed%20The%20Run.exe steam:1238820"),
    # wine-hlsl-point-name: on only for the games it was written for
    "env.MADEIRA_HLSL_POINT_NAME": ("1", "risky: shader compiler: the word point may be a name (wine-hlsl-point-name)", "steam:4500 steam:20510 steam:41700 exe:xrengine.exe"),
    # wine-hlsl-keyword-names: on only for the games it was written for
    "env.MADEIRA_HLSL_KEYWORD_NAMES": ("1", "risky: shader compiler: six more words may be names (wine-hlsl-keyword-names)", "steam:4500 steam:20510 steam:41700 exe:xrengine.exe"),
    # wine-hlsl-register-target: on only for the games it was written for
    "env.MADEIRA_HLSL_REGISTER_TARGET": ("1", "risky: shader compiler: honour register(ps, c0) style reservations (wine-hlsl-register-target)", "steam:4500 steam:20510 steam:41700 exe:xrengine.exe"),
    # wine-hlsl-sm1-texld: on only for the games it was written for
    "env.MADEIRA_HLSL_SM1_TEXLD": ("1", "risky: shader compiler: retry a failed ps_1_x texld compile as ps_2_0 (wine-hlsl-sm1-texld)", "steam:4500 steam:20510 steam:41700 exe:xrengine.exe"),
    # wine-wow64-token-null-sid: on only for the games it was written for
    "env.MADEIRA_WOW64_TOKEN_NULL_SID": ("1", "risky: 32-bit programs: answer a token query that has no SID (wine-wow64-token-null-sid)", "steam:4000 exe:gmod.exe"),
    # wine-emu-dispatch-gap: on only for the games it was written for
    "env.MADEIRA_EMU_DISPATCH_GAP": ("1", "risky: resumes into x64 code leave 16 bytes below the stack alone (wine-emu-dispatch-gap)", "steam:648800 exe:raft.exe steam:294100 steam:1313140 steam:1030300 steam:333640 exe:coq.exe steam:2416450 steam:1621690 exe:corekeeper.exe dir:XboxGames/Hollow%20Knight_%20Silksong"),   # Core Keeper: duet-research
    # duet-research: Football Manager 27 asks for the firmware table; Valve's check of its buffer (Proton 880bb88739)
    "env.MADEIRA_FWTABLE_TOUCH": ("1", "risky: the firmware table buffer is checked before the call (fwtable-touch)", "steam:4530370"),
    # fex-flush-direction: on only for the games it was written for
    "env.MADEIRA_FEX_FLUSH_DIRECTION": ("1", "risky: fEX: the direction flag is saved before every instruction (fex-flush-direction)", "steam:212680 exe:ftlgame.exe exe:re9.exe steam:3764200"),
    # fex-store-before-flags: on only for the games it was written for
    "env.MADEIRA_FEX_STORE_BEFORE_FLAGS": ("1", "risky: fEX: ADC, SBB, RCL, RCR to memory store before they set the carry (fex-store-before-flags)", "exe:re9.exe steam:3764200 steam:212680 exe:ftlgame.exe"),
    # d3d12-indirect-expand: on only for the game it was written for
    "env.MADEIRA_D3D12_INDIRECT_EXPAND": ("1", "risky: D3D12: draws whose records also change buffers are recorded from the CPU's records (d3d12-indirect-expand)", "steam:1167630 exe:teardown.exe"),
    "env.MADEIRA_D3D12_BGRA4": ("1", "risky: D3D12: 16-bit B4G4R4A4 textures are created and sampled (d3d12-bgra4-textures)", "steam:2058180"),
    # per game: traces
    "env.DXMT_D11_TEX_TRACE": ("1", "safe", "exe:t6sp.exe exe:t6mp.exe exe:t6zm.exe steam:202970 steam:202990 steam:212910"),
    "env.MADEIRA_NEEDLE_SCAN": ("1", "safe", _BO3),
    "env.MADEIRA_FREE_ORIGIN32": ("1", "safe", "steam:7670 exe:Bioshock.exe"),   # 218: free-origin32, log only
    "env.MADEIRA_WR_STRIP_NOEXEC": ("1", "risky: retries a refused page protection without execute", "steam:292120 exe:ffxiiiimg.exe steam:294100 exe:rimworld.exe steam:282800 exe:100orange.exe"),   # 219; RimWorld 1.7 (wr-strip-noexec-rimworld)
    "env.MADEIRA_SCM_WOW64_NATIVE": ("1", "risky: 32-bit programs start the 64-bit service manager", "exe:fifa.exe exe:fut12go.exe steam:223670 exe:F1_2013.exe steam:17410 exe:MirrorsEdge.exe"),   # 219
    "env.MADEIRA_INT2D_LOG": ("1", "safe", _BO3),                                 # batch 3: step 22
    "env.MADEIRA_FFS_WALK_TRACE": ("1", "safe", _OW),                             # batch 3: step 76
    "env.MADEIRA_GUEST_REGMEM": ("1", "safe", _RE9),                              # batch 3: steps 78 + 87 (rev 2)
    "env.MADEIRA_IMAGE_PATCH_TRACE": ("3", "safe", "exe:RobloxStudioBeta.exe exe:RobloxStudioInstaller.exe"),   # batch 3: steps 81 + 85
    "env.MADEIRA_ILLEGAL_OWNER": ("1", "safe", "exe:RobloxStudioBeta.exe exe:RobloxStudioInstaller.exe"),       # batch 3: illegal-owner (195)
    "env.MADEIRA_VA_OCCUPANT_TRACE": ("1", "safe", "exe:BeamNG.drive.x64.exe steam:284160"),   # batch 3: va-occupant (195)
    "env.MADEIRA_UCRT_ATTACH_ORDER": ("1", "risky: hides ucrtbase's attached flag during the program's import walk", "exe:RobloxStudioBeta.exe exe:RobloxStudioInstaller.exe"),   # batch 3: step 96 ucrt-attach-order
    "env.MADEIRA_UCRT_GIVE_ALLOC": ("1", "risky: retargets 18 ucrtbase entry sequences once the program's allocator has hooked malloc", "exe:RobloxStudioBeta.exe exe:RobloxStudioInstaller.exe"),   # ucrt-give-alloc
    "env.MADEIRA_DESKTOP_ZORDER": ("1", "risky: restacks the Wine desktop's window layers", "exe:RobloxStudioBeta.exe exe:RobloxStudioInstaller.exe"),   # desktop-zorder
    "env.MADEIRA_WINSXS_AMD64_COMCTL": ("1", "safe", "exe:RobloxStudioBeta.exe exe:RobloxStudioInstaller.exe"),   # studio-by-hand
    "env.MADEIRA_GUEST_LOG": ("all", "safe", "exe:RobloxStudioBeta.exe exe:RobloxStudioInstaller.exe"),   # roblox-installer-handoff: log only, test builds only (_LOG name)
    "env.MADEIRA_BAND_CENSUS": ("1", "safe", "exe:BeamNG.drive.x64.exe steam:284160"),   # batch 3: step 116 (census beside sc2-arena-top)
    "env.MADEIRA_SC2_ARENA_TOP_MB": ("8192", "risky: shrinks the emulator's arena in the Social Club layout 2", "exe:BeamNG.drive.x64.exe steam:284160"),   # batch 3: step 116 sc2-arena-top
    "env.MADEIRA_PLACE_PROOF_KEEP": ("1", "risky: a failed large reserve is trusted for 8 s, across releases whose gap was measured", "exe:BeamNG.drive.x64.exe steam:284160"),   # place-proof-keep
    "env.MADEIRA_LAZY_PH_NOTIFY": ("1", "risky: a coalesce of address placeholders is not reported to the emulator as a free", "exe:BeamNG.drive.x64.exe steam:284160"),   # lazy-ph-notify
    "env.MADEIRA_EC_VMETA_QUIET_BLOCKS": ("1", "risky: code the game marked as having no shared-memory accesses runs without x86 ordering", "exe:BeamNG.drive.x64.exe steam:284160"),   # vmeta-quiet-blocks
    "env.MADEIRA_SC2_META_LEND": ("1", "risky: gives away the unused half of two Chromium metadata regions when the memory map is full", "exe:BeamNG.drive.x64.exe steam:284160"),   # sc2-meta-lend
    "env.MADEIRA_SC2_ARENA_TOP_SWAP": ("1", "safe", "exe:BeamNG.drive.x64.exe steam:284160"),   # sc2-meta-lend: only matters with a swap file and SC2_ARENA_TOP_MB
    "env.MADEIRA_WNDPROC_TRACE": ("1", "safe", _BO3),   # batch 3: step 108 bo3-wndproc-trace
    "env.MADEIRA_WNDPROC_PE": ("1", "risky: window-procedure pointers handed to the program are module addresses, not JIT-pool ones", _BO3),   # bo3-wndproc-pe
    "env.MADEIRA_POOL_FIT": ("1", "risky: a smaller JIT pool, sized to the game's own measured use", "exe:RocketLeague.exe steam:252950 exe:SpaceEngine.exe steam:314650 exe:hoi4.exe steam:394360 dir:rocketleague/Binaries"),   # pool-fit (231): Rocket League, SpaceEngine, Hearts of Iron IV
    "env.MADEIRA_POOL_STRAY_KEEP": ("1", "risky: a pool region that lands below the window is kept as region C", "exe:Cyberpunk2077.exe steam:1091500"),   # pool-stray-keep: Cyberpunk 2077 lost region C on 0.2.229
    "env.MADEIRA_POOL_TOPUP": ("1", "risky: a split JIT pool that came out short takes the free runs that were left over", "steam:3357650 steam:1490890 steam:2059530 steam:1637320 exe:domekeeper.exe exe:FE.exe"),   # pool-topup: PRAGMATA, Demon Slayer Hinokami, Dawn of Defiance, Dome Keeper, TUNNEL ESCAPE: each ran out of a short pool on small DLLs in a player's log
    "env.MADEIRA_DRAW_COST_TRACE": ("1", "safe", "steam:3607440"),   # batch 3: step 120 aau-draw-cost-trace (A.A.U. Black Site)
    "env.MADEIRA_PASS_MERGE_ARGBUF": ("1", "risky: merges two render passes by re-binding argument buffers", "steam:3607440"),   # 204
    "env.MADEIRA_PASS_TIME_TRACE": ("1", "safe", "steam:3607440"),   # 204: pass-time trace
    "env.MADEIRA_KUSER_TRACE": ("1", "safe", _RE9),   # 206: RE Requiem freeze trace
    "env.MADEIRA_DXGI_VMI_TRACE": ("1", "safe", _RE9),   # 206: RE Requiem video memory trace
    "env.MADEIRA_COMPUTE_PASS_TRACE": ("1", "safe", "steam:3607440"),   # 206
    "env.MADEIRA_PASS_MERGE_COMPUTE": ("1", "risky: merges compute passes behind a memory barrier", "steam:3607440"),   # 206
    "env.MADEIRA_DXMT_RG32_APPLE9": ("1", "risky: changes which textures may be atomic", "exe:pukey_goddess_shot_trick-win64-shipping.exe steam:4150720"),   # 206
    "env.MADEIRA_GS_EMPTY_STAGEIN": ("1", "risky: changes how a geometry pipeline with an empty vertex input is built", "exe:eldenring.exe steam:1245620"),   # 204
    # per game: behaviour fixes
    "env.MADEIRA_DBGCORE": ("stub", "safe", "steam:2907670 steam:548430 exe:FSD-Win64-Shipping.exe"),   # DR. MATBEN; Deep Rock Galactic (drg-small-phone)
    "env.MADEIRA_EC_KEEP_JIT_REGS": ("1", "risky: rewrites x13/x14/x23/x24/x28 on every EC context restore; unproven", _FH6),
    "env.MADEIRA_EC_SMC_BLOCK": ("1", "risky: per-block SMC check can miss code that rewrites itself inside a block", _FH6),
    "env.MADEIRA_EC_VMETA_LOAD_FENCE": ("1", "safe", "exe:cs2.exe steam:730"),
    "env.MADEIRA_KK_METAL_ARCHIVE": ("1", "risky: keeps Apple's compiled shaders between runs; kk-bg-compile needs it", _DETROIT),
    "env.MADEIRA_D3D12_NEW_OPTIONS": ("1", "safe", _RE9),                         # batch 3: step 88
    "env.MADEIRA_WINSXS_X64_COMCTL": ("1", "safe", _RE9 + " exe:hoi4.exe steam:394360"),   # batch 3: comctl-v6-native-target (opt-in)
    # vulkan-off-icd: on only for the Godot 4 games whose logs show the NULL Vulkan call (Buckshot Roulette, Wild Cosmos Demo,
    # just volleyball, harem-colony, PurrCorrectional)
    "env.MADEIRA_VULKAN_OFF_ICD": ("1", "risky: a session without Vulkan links winevulkan.dll, so vulkan-1.dll answers no driver instead of handing out NULL (vulkan-off-icd)",
                                   "steam:2835570 steam:3431550 exe:wild_cosmos_demo_windows.exe steam:5037200 exe:volleyball.exe exe:harem-colony.exe exe:purrcorrectional.exe"),
}
# (batch 3, build 202) PC-side items from the old line 185-198: every one OFF by default, on with 1 in the game's own config.
OVERLAY["env.MADEIRA_LOW_RESERVE_TAKEN"] = {"category": "Memory & JIT pool", "title": "Addresses below 4 GB count as taken", "kind": "bool", "default": "1", "note": "[low-reserve-taken] On by default. A program that asks for memory at a fixed address below 4 GB, which no iOS app can have, is told that the address is taken and tries the next one (s&box). 0 = it is told that memory ran out, as before."}
OVERLAY["env.MADEIRA_APC_CONTEXT_REFUSE"] = {"category": "Exceptions & threads", "title": "Refuse a thread call with a data context", "kind": "bool", "default": "1", "note": "On by default. QueueUserAPC2 with the callback data context flag fails, as on Windows versions without it, and newer .NET uses its older way to stop a thread. 0 = the call is delivered without that context, as before."}
OVERLAY["env.MADEIRA_D3D12_GS_OBJECT_ONLY"] = {"category": "Direct3D 12", "title": "Keep geometry shader effects without a plain vertex function", "kind": "bool", "default": "1", "note": "(d3d12-gs-object-only) Effects such as the volumetric fog of RuneScape: Dragonwilds are drawn; they were skipped. 0 = skipped, as before."}
OVERLAY.setdefault("env.MADEIRA_EC_NATIVE_NOWRITE", {"category": "Memory & JIT pool", "title": "Refuse execute+write on native ARM64EC code (Hades II mods)", "kind": "bool", "default": "0",
                   "note": "[ec-native-nowrite] Off by default; Hades II's own config only. 1: an x64 hook library's PAGE_EXECUTE_READWRITE request on pages of native ARM64EC code fails with STATUS_INVALID_PAGE_PROTECTION, so the hook is not written over ARM64 code. Risky: hook libraries fail to hook. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_TLS_ALERT_TRACE", {"category": "Debugging / logs", "title": "Trace: TLS alert records", "kind": "bool", "default": "0",
                   "note": "[tls-alert] Log only, off by default. 1: one line per TLS alert record sent or received (level and description of a plaintext alert, only the length of an encrypted one; no payload). 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_IMAGE_TAIL_PAGE", {"category": "Memory & JIT pool", "title": "Map the missing last page of a shifted image", "kind": "bool", "default": "0",
                   "note": "[image-tail] (aau-image-tail-page) Off by default; A.A.U. Black Site's own config only. 1: after a data-align shift, if the last 16 KB page of the image copy is not mapped, map it zero-filled and read-only. 0 / unset: off."})
# (build 213) switches of the nine 213 fixes: every one OFF by default.
OVERLAY["env.MADEIRA_D3D12_VIEWPORT_ARRAYS"] = {"category": "Direct3D 12", "title": "All viewports of a draw are used", "kind": "bool", "default": "1", "note": "(d3d12-viewport-arrays) A game can bind up to 16 viewports and clip rectangles and choose one per triangle, for example for several shadow maps in one draw. Only the first was used. 0 = only the first, as before."}
OVERLAY["env.MADEIRA_ZINK_NAME_EARLY"] = {"category": "Windows, display & input", "title": "OpenGL: read the Zink driver name before its test context is freed", "kind": "bool", "default": "0",
    "note": "Off by default. 1: read the Zink driver name before its test context is freed. 0 / unset: as before build 234."}
OVERLAY["env.MADEIRA_MSIEXEC64"] = {"category": 'Steam & Dock', "title": 'Show the 64-bit msiexec.exe', "kind": 'bool', "default": '0',
                   "note": "[msiexec64-bundle] Off by default; s&box's own config. 1: the bundle's ARM64EC msiexec.exe is linked into system32 and sysx64 (only that program, not the other extras), so a 64-bit Windows Installer package can start its custom action server. 0 / unset: off."}
OVERLAY["env.MADEIRA_MSI_CA_WAIT_PROC"] = {"category": 'Wine libraries', "title": 'Installer: stop waiting for a custom action server that ended', "kind": 'bool', "default": '0',
                   "note": "[msi-ca-wait] Off by default; s&box's own config. 1: Windows Installer custom actions stop waiting when their server program ends before it connects (the action fails) instead of waiting forever. 0 / unset: off."}
OVERLAY["env.MADEIRA_D3D12_BLEND_DEFAULT"] = {"category": "Direct3D 12", "title": "Blend factor starts at 1", "kind": "bool", "default": "1", "note": "(d3d12-blend-default) A command list that never sets the blend factor blends with 1,1,1,1, as Direct3D 12 does. It used Metal's 0,0,0,0. 0 = as before."}
OVERLAY["env.MADEIRA_DXMT_LAYER_BGR10"] = {"category": 'Direct3D 9/10/11 (DXMT)', "title": '10-bit games: show the layer directly', "kind": 'bool', "default": '0',
                   "note": '[dxmt-layer-bgr10a2] Off by default (Alloy by Flake, GPL-3.0). 1: a 10-bit (R10G10B10A2) back buffer gets a BGR10A2 layer, which macOS shows without compositing it each frame. Whether iOS gains from it is unproven. 0 / unset: off.'}
OVERLAY["env.MADEIRA_DXMT_MAX_FRAME_LATENCY"] = {"category": 'Direct3D 9/10/11 (DXMT)', "title": 'Frames queued ahead of the GPU (1 to 16)', "kind": 'text', "default": '',
                   "note": "[dxmt-max-frame-latency] Off by default (Alloy by Flake, GPL-3.0). A number from 1 to 16 replaces how many frames the CPU may queue ahead of the GPU (the game's own value, 3 unless it asks otherwise). Fewer: less input delay and less memory in flight, maybe a lower frame rate. Try 2, then 1. Empty / 0: off."}
OVERLAY["env.MADEIRA_FEX_CODE_READ_SAFE"] = {"category": 'x86 emulation (FEX)', "title": 'Emulator: code another thread locks while it is read', "kind": 'bool', "default": '0',
                   "note": '[fex-code-read-safe] Off by default (MetalSharp FEX 0150, MIT). 1: a page of game code that another thread locks while the emulator translates it counts as not executable, so the game gets the execute fault a CPU would give. For protections that decrypt code as it runs (Arxan). 0 / unset: off.'}
OVERLAY["env.MADEIRA_EC_CTX_KEEP_NATIVE"] = {"category": 'Wine core (ntdll)', "title": "Keep a thread's native registers when its context is written back", "kind": 'bool', "default": '0',
                   "note": '[ec-ctx-keep-native] Off by default (MetalSharp-Wine 0367, AGPL). 1: SetThreadContext on another thread keeps the registers the emulator needs, for games that suspend a thread, read its context and write it back. 0 / unset: off.'}
OVERLAY["env.MADEIRA_UNWIND_SELFLOOP"] = {"category": 'Wine core (ntdll)', "title": 'Stop a stack walk that returns to itself', "kind": 'bool', "default": '0',
                   "note": '[unwind-selfloop] Off by default (MetalSharp-Wine 0358, AGPL). 1: an ARM64 stack walk ends at a leaf function that returns to itself instead of looping forever. 0 / unset: off.'}
OVERLAY["env.MADEIRA_INPUT_DRAIN_RELEASE"] = {"category": "Windows, display & input", "title": "Touch and keys keep working after a program was ended", "kind": "bool", "default": "1",
    "note": "(input-drain-release) When a program ends while a touch, mouse move or key is being passed on, the next program still gets input. 0 = the old code: touch, mouse and keys could stay dead in every program until Madeira was started again."}
OVERLAY["env.MADEIRA_NET_CONNECTION_COST"] = {"category": 'Wine libraries', "title": "Network: answer 'unmetered' for the connection cost", "kind": 'bool', "default": '0',
                   "note": '[net-connection-cost] Off by default (MetalSharp-Wine 0362, AGPL). 1: IConnectionProfile::GetConnectionCost answers Unrestricted instead of failing, for Unity and .NET games that ask whether the network is metered (VRChat). 0 / unset: off.'}
OVERLAY["env.MADEIRA_LAYOUT_SHARE"] = {"category": 'App & front end', "title": 'Controller Layouts: share and download layouts', "kind": 'bool', "default": '0',
                   "note": '[layout-share] Off by default. 1: the game page shows Controller Layouts (share your touch controls and controller settings, use community ones). With the Settings > Controllers page on, its toggle decides unless this line is set. 0: off.'}
OVERLAY["env.MADEIRA_STEAM_MULTI_ACCOUNT"] = {"category": "Steam & Dock", "title": "Several Steam accounts", "kind": "bool", "default": "0",
                   "note": "[steam-multi-account] Off by default. 1: more than one Steam account can stay signed in, and a game only another saved account owns shows under that account. The Settings > Steam toggle (shown while signed in) sets the same thing; this line wins over the toggle. 0 / unset: off."}
OVERLAY["env.MADEIRA_D3D12_COPY_BC_BLOCKS"] = {"category": "Direct3D 12", "title": "Copies between compressed and plain textures", "kind": "bool", "default": "1", "note": "(d3d12-copy-bc-blocks) Textures that a game compresses on the GPU are copied into place block by block through a buffer. Metal cannot copy between two formats directly. 0 = copied directly, as before."}
OVERLAY["env.MADEIRA_CONTROLLERS_TAB"] = {"category": 'App & front end', "title": 'Settings > Controllers page', "kind": 'bool', "default": '0',
                   "note": '[controllers-tab] Off by default. 1: Settings shows a Controllers page (connected controllers, which player each is, swap players, player lights, community layouts toggle). 0 / unset: hidden.'}
OVERLAY.setdefault("env.MADEIRA_ILLEGAL_OWNER", {"category": "Memory & JIT pool", "title": "Trace: who owns the memory of an illegal instruction", "kind": "bool", "default": "0",
                   "note": "[illegal-owner] 1: on a c000001d, names the JIT-pool copy that holds the pc (log only, first 6). Test builds turn it on for Roblox Studio. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_VA_OCCUPANT_TRACE", {"category": "Memory & JIT pool", "title": "Trace: what fills the memory map", "kind": "bool", "default": "0",
                   "note": "[va-occupant] 1: when the 64-bit guest band refuses an allocation, lists the host mappings in it by Mach tag (log only). Test builds turn it on for BeamNG.drive. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_UCRT_ATTACH_ORDER", {"category": "Memory & JIT pool", "title": "Show ucrtbase as attached only when the program's imports reach it", "kind": "bool", "default": "0",
                   "note": "[ucrt-attach-order] 1: ucrtbase.dll (attached early for the emulator) is shown as not yet attached until the program's own imports reach it, as on Windows, so mimalloc-redirect.dll redirects. Test builds turn it on for Roblox Studio. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_UCRT_GIVE_ALLOC", {"category": "Memory & JIT pool", "title": "Text functions use the program's own memory library", "kind": "bool", "default": "0",
                   "note": "[crt-give] 1: when a 64-bit program's memory library (mimalloc) has taken over malloc and free, the C runtime functions that return memory the program frees (_strdup, _getcwd, _Getdays and 15 more) take that memory from the same library, as on Windows. On by itself for Roblox Studio. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_BOX_ROUTE", {"category": "Windows, display & input", "title": "Taps reach a message box shown over the game", "kind": "bool", "default": "1",
    "note": "When a game puts its own window in front of its message box, the box stays visible; taps on it now go to the box. 0 = as before."})
OVERLAY.setdefault("env.MADEIRA_DESKTOP_ZORDER", {"category": "Windows, display & input", "title": "Wine desktop: windows drawn in Wine's own front-to-back order", "kind": "bool", "default": "0",
                   "note": "[win-order] (desktop-zorder) 1: in the Wine desktop a window that comes to the front is also drawn in front, as on Windows. Without it windows are drawn in the order they were made, so a menu or dialog that is shown again can stay hidden behind a newer window or 3D view. On by itself for Roblox Studio. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_WINSXS_AMD64_COMCTL", {"category": "App & front end", "title": "Common-Controls 6.0 for 64-bit programs in the Wine desktop", "kind": "bool", "default": "0",
                   "note": "(studio-by-hand) 1: 64-bit programs opened in the Wine desktop get Windows' newer dialogs and controls (fixes \"unimplemented function COMCTL32.dll.TaskDialogIndirect\"); the desktop's own programs keep theirs. On by itself for Roblox Studio and its installer. A line env.MADEIRA_WINSXS_X64_COMCTL wins. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_STEAM_REFUSAL_WORDS", {"category": "App & front end", "title": "Say why Steam refused to start a game", "kind": "bool", "default": "1",
                   "note": "[steam-refusal-words] On. Steam's own start errors for Steam Families, playtime, storage, missing files, a shared game in use, a pending purchase and a refused sign-in are shown in words. 0 in madeira.cfg: the old generic text."})
OVERLAY.setdefault("env.MADEIRA_STEAM_STUCK_WORDS", {"category": "App & front end", "title": "Say when Steam keeps refusing a start", "kind": "bool", "default": "1",
                   "note": "[steam-stuck-words] On. When Steam still says content is missing (17) or an update is needed (19) after Madeira asked again 3 times, the starting screen says so and names Repair installed files. 0 in madeira.cfg: it keeps saying Steam is installing content."})
OVERLAY.setdefault("env.MADEIRA_STEAM_46_WORDS", {"category": "App & front end", "title": "Steam launch error 46: say what it means", "kind": "bool", "default": "0",
                   "note": "[steam-launch-46-words] Off by default (no approved-on line yet). 1 in madeira.cfg: Steam's launch refusal 46 is shown as \"Steam started this game's program, but it could not be loaded. Export the log: it names the reason.\" 0 / unset: the old generic launch text."})
OVERLAY.setdefault("env.MADEIRA_WOW_RWX_PLAIN_REREAD", {"category": "Memory & JIT pool", "title": "Read the 32-bit plain-memory setting again on every call", "kind": "bool", "default": "0",
                   "note": "[henry-stickmin-rwx-plain] Off by default; test builds turn it on for The Henry Stickmin Collection. 1: MADEIRA_WOW_RWX_PLAIN is read again on every call, so each game's own value counts (read once, the first game's value stayed for every later one). 0 / unset: read once, as before."})
OVERLAY.setdefault("env.MADEIRA_PUKEY_BINNED3_AUTO", {"category": "Memory & JIT pool", "title": "Drunken Goddess Reflux: smaller allocator slots by itself", "kind": "bool", "default": "0",
                   "note": "[pukey-binned3-auto] Off by default; test builds turn it on for this game. 1: 512 MiB slots (32 on a short address map) in the game's own memory image, so the 48 GiB reserve no longer fails. 0 / unset: the old behaviour (nothing changes unless pukey-binned3-mb names a size). Nothing happens for any other program."})
OVERLAY["env.MADEIRA_D3D12_RESOLVE_REGION"] = {"category": "Direct3D 12", "title": "ResolveSubresourceRegion works", "kind": "bool", "default": "1", "note": "(d3d12-resolve-region) The Direct3D 12 call that resolves part of a multisampled picture does its work; it did nothing. Not for depth. 0 = does nothing, as before."}
OVERLAY.setdefault("env.MADEIRA_CHROMIUM_LEAN", {"category": "Memory & JIT pool", "title": "Fewer processes for a Chromium game", "kind": "bool", "default": "0",
                   "note": "[chromium-lean] 1: an NW.js game (nw.dll beside its program) starts with --in-process-gpu, and no Chromium program of the game starts its crash reporter, so fewer copies of the system DLLs fill the JIT pool. A game's own config only. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_ROBLOX_DESKTOP", {"category": "App & front end", "title": "Roblox Studio starts in the Wine desktop", "kind": "bool", "default": "1",
                   "note": "(roblox-studio-desktop) On by default: Roblox Studio and its installer start in the Wine desktop, unless Game details > Launch > Start says Directly, and get their own recommended list (memory lines, sign-in with the browser). 0: they start directly with the standard list, as before."})
OVERLAY.setdefault("env.MADEIRA_SIGNIN_LINK", {"category": "Windows, display & input", "title": "Roblox Studio: sign in with the browser", "kind": "bool", "default": "1",
                   "note": "[signin-link] (roblox-browser-signin) On by default: Roblox Studio's \"Log In via Browser\" page opens in iOS's sign-in sheet over the session, and its answer goes back to the Studio that waits. 0: the page opens in Safari, which cannot give the answer back."})
OVERLAY["env.MADEIRA_D3D12_DESC_FREE"] = {"category": "Direct3D 12", "title": "Give back descriptor memory", "kind": "bool", "default": "0", "note": "(d3d12-desc-free) Off by default. 1 = the GPU memory of descriptor heaps and static samplers is given back once the GPU is done with it. 0 = kept until the game closes, as before."}
OVERLAY.setdefault("env.MADEIRA_CHILD_ARGS_QUOTED", {"category": "App & front end", "title": "Program names with spaces in extra launch arguments", "kind": "bool", "default": "1",
                   "note": "[child-args-quoted] (player-fix-lists) On by default. env.MADEIRA_CHILD_ARGS takes a program name with spaces in double quotes: "
                           "\"Buckshot Roulette.exe\" --rendering-driver opengl3. 0: the name ends at the first space, as before; a value without quotes is read the same way either way."})
OVERLAY.setdefault("env.MADEIRA_CHILD_SWAP", {"category": "App & front end", "title": "Start another program of the same game", "kind": "text", "default": "",
                   "note": "[child-swap] (child-exe-swap) \"<path end> > <path end>\": when a program starts the first one, the second one starts instead, with the same arguments; the first one still starts when the second is missing. BeamNG.drive: BinArm64/BeamNG.drive.arm64.exe > Bin64/BeamNG.drive.x64.exe. A game's own config only. Empty / 0 / unset: nothing is swapped."})
OVERLAY.setdefault("env.MADEIRA_ARM64_TLS_SYNC", {"category": "Memory & JIT pool", "title": "Native ARM64 programs: each library's own thread storage", "kind": "bool", "default": "0",
                   "note": "[tls-jit-sync] (arm64-tls-index-sync) 1: a native ARM64 program's libraries see their own thread-storage slot in the copy iOS runs, as x64 games' do. Without it BeamNG.drive.arm64.exe stops in draco.dll. A game's own config only. 0 / unset: off."})
OVERLAY["env.MADEIRA_D3D12_LATENCY_HANDLE"] = {"category": "Direct3D 12", "title": "Own copy of the frame latency handle", "kind": "bool", "default": "1", "note": "(d3d12-latency-handle) The game gets its own copy of the handle, which it may close. 0 = the runtime's own handle, as before."}
OVERLAY.setdefault("env.MADEIRA_SC2_META_LEND", {"category": "Memory & JIT pool", "title": "When the memory map is full, use Chromium's unused metadata space", "kind": "bool", "default": "0",
                   "note": "[sc2-meta-lend] 1: with env.MADEIRA_SC_PA_POOLS = 2, a request of 1 GB or less that finds no room gets up to 2 x 4 GB more: the upper half of each Chromium metadata region, only while no page of it is in use. BeamNG.drive. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_SC2_ARENA_TOP_SWAP", {"category": "Memory & JIT pool", "title": "Swap file: also for the part of the emulator's arena the game got", "kind": "bool", "default": "0",
                   "note": "[sc2-arena-top-swap] 1: game memory in the part env.MADEIRA_SC2_ARENA_TOP_MB hands over can go to the swap file like the rest (only with a swap file on). BeamNG.drive. 0 / unset: it stays in RAM."})
OVERLAY.setdefault("env.MADEIRA_BAND_FULL_FEX_SPILL", {"category": "Memory & JIT pool", "title": "When the memory map is full, use the idle top of the emulator's arena", "kind": "bool", "default": "0",
                   "note": "[fex-spill] (band-full-fex-spill) 1: a hint-less request of at most 64 MB that failed with no memory is tried once more inside the FEX arena, top-down, while env.MADEIRA_BAND_FULL_FEX_KEEP_MB (default 4096) stays free. Risky: guest memory inside the emulator's arena. No test-default row; BeamNG.drive's own config. 0 / unset: off."})
OVERLAY["env.MADEIRA_D3D12_BGRX_ALPHA"] = {"category": "Direct3D 12", "title": "Textures without alpha are opaque", "kind": "bool", "default": "1", "note": "(d3d12-bgrx-alpha) A B8G8R8X8 texture reads as alpha 1. 0 = its unused byte is the alpha, as before."}
OVERLAY.setdefault("env.MADEIRA_SC2_ARENA_TOP_MB", {"category": "Memory & JIT pool", "title": "Social Club layout 2: FEX arena only the top N MB", "kind": "int", "default": "0",
                   "note": "[sc2-arena-top] N (MB): with env.MADEIRA_SC_PA_POOLS = 2 the FEX arena is only the top N MB of its 12 GB (min 4096) and the lower part becomes ordinary address space for the game. Risky: shrinks the emulator's arena. Test builds set 8192 for BeamNG.drive. 0 / unset: off (whole 12 GB)."})
OVERLAY.setdefault("env.MADEIRA_WNDPROC_PE", {"category": "Windows, display & input", "title": "Window-procedure pointers inside their module", "kind": "bool", "default": "0",
                   "note": "[wndproc-pe] (bo3-wndproc-pe) 1: GetWindowLongPtr(GWLP_WNDPROC), GetClassLongPtr and GetClassInfoEx return a built-in or native-DLL class procedure as an address inside its loaded module, as Windows does, instead of an address in the JIT pool; the pointer is turned back when the program hands it in again. 64-bit programs only. On for Black Ops III. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_SMALL_PHONE_POOL", {"category": "Memory & JIT pool", "title": "Smaller JIT pool on 4 GB phones after an early crash", "kind": "bool", "default": "1",
                   "note": "[small-phone-pool] On by default, only on devices with 4 GB of memory. The whole JIT pool (896 MB) counts against the iOS memory limit there, which is about 2.3 GB. When Madeira closes in the first five minutes of a game, that game's next start asks for 512 MB. If 512 MB runs out, the start after it asks for 640 MB, then 896 MB again. A pool line, pool-low, Dock's compact pool and Rockstar's games keep their own size. 0 = always 896 MB."})
OVERLAY.setdefault("env.MADEIRA_POOL_FIT", {"category": "Memory & JIT pool", "title": "JIT pool sized to the game's own use", "kind": "bool", "default": "0",
                   "note": "[pool-fit] 1: the whole JIT pool (896 MB) counts against the iOS memory limit whether it is used or not, so after three runs of five minutes or more the pool is sized to the most this game used (images x 1.15 + FEX code buffers + 176 MB, at least 448 MB). A fitted run that runs out, is refused a code buffer or passes 90 % full puts the next starts back on the standard pool. A pool line, pool-low and Dock's compact pool keep their own size. Risky: a pool that is too small stops a game from loading. On by itself for Rocket League, SpaceEngine and Hearts of Iron IV. 0 / unset: off (896 MB)."})
OVERLAY["env.MADEIRA_D3D12_SHADER_ROOTSIG"] = {"category": "Direct3D 12", "title": "Use the root signature inside the shaders", "kind": "bool", "default": "1", "note": "(d3d12-shader-rootsig) A pipeline made without a root signature uses the one its shaders carry. 0 = none, as before."}
OVERLAY.setdefault("env.MADEIRA_WNDPROC_TRACE", {"category": "Debugging / logs", "title": "Trace: window-procedure pointers handed to the program", "kind": "bool", "default": "0",
                   "note": "[wndproc-trace] 1: logs every window-procedure pointer win32u returns (GetWindowLongPtr GWLP_WNDPROC, GetClassLongPtr, GetClassInfoEx), first 600 per process, with the caller's PEB and user32 base. Log only, changes no value. Test builds turn it on for Black Ops III. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_RECORD_FULLSYNC", {"category": "Steam & Dock", "title": "Hard-flush Steam install records", "kind": "bool", "default": "0",
                   "note": "[record-fullsync] 1: appmanifest_*.acf and libraryfolders.vdf get F_FULLFSYNC (fsync if refused) at flush, at close of a writable handle and after a rename (file + folder). Untested on a device. A game's own config only. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_STEAM_CEF_FLAGS", {"category": "Steam & Dock", "title": "Extra switches for Steam's web helper", "kind": "text", "default": "",
                   "note": "[steam-cef-flags] Switches appended to steamwebhelper.exe's browser process (no --type=), after --single-process. Example: --disable-gpu --disable-gpu-compositing. A config's own line only. Empty / 0 / unset: nothing added."})
OVERLAY["env.MADEIRA_D3D12_CHILD_DEVICE"] = {"category": "Direct3D 12", "title": "Objects answer their own device", "kind": "bool", "default": "1", "note": "(d3d12-child-device) GetDevice of a fence, allocator, pipeline or root signature answers the device that made it. 0 = the newest device, as before."}
OVERLAY.setdefault("env.MADEIRA_WEB_WINDOW", {"category": "App & front end", "title": "Web pages in programs: use iOS's own browser", "kind": "bool", "default": "0",
                   "note": "[web-window] 1: a program that shows web pages with Microsoft Edge WebView2 gets Madeira's own replacement, and iOS's browser engine shows the page over the program's window (sign-in pages, home pages). On by itself for Bambu Studio. A game's own config only. 0: off, as before.",
                   "sources": ["app/Madeira/WineProcessBridge.m"]})
OVERLAY.setdefault("env.MADEIRA_WEBVIEW2_NO_SANDBOX", {"category": "App & front end", "title": "WebView2: start Edge's helper without its sandbox", "kind": "bool", "default": "0",
                   "note": "[webview2-no-sandbox] 1: programs that host Microsoft Edge WebView2 (Battle.net launcher) get it started without the sandbox. A config's own line only. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_AUTO_FIX_KEEP_FURTHER", {"category": "Memory & JIT pool", "title": "Keep an automatic fix that got the game further", "kind": "bool", "default": "0",
    "summary": "After Madeira adds lines by itself (the bigger JIT pool), the next run judges them. With this on, a run that stopped by itself still keeps them when a window showed and the log no longer has the lines the fix is for; and lines that were taken out before are written back once. Off: any stop takes them out, as before.",
    "sources": ["app/Madeira/AutoTune.swift", "app/Madeira/AutoTuneCore.swift", "app/Madeira/LibraryBCD.swift"]})
OVERLAY["env.MADEIRA_D3D12_HEAP_PROPERTIES"] = {"category": "Direct3D 12", "title": "Answer a resource's heap properties", "kind": "bool", "default": "1", "note": "(d3d12-heap-properties) GetHeapProperties works, which some games need for screenshots. 0 = an error, as before."}
OVERLAY.setdefault("env.MADEIRA_SYSTEM_DPI_96", {"category": "App & front end", "title": "Use 96 dpi whatever the prefix says", "kind": "bool", "default": "0",
                   "note": "[system-dpi] 1: this process uses 96 dpi even when the prefix's LogPixels is not 96 (pointer reaches only part of the screen, Portal 2 report). Cause not proven. A game's own config only. 0 / unset: no change (a log line names a LogPixels that is not 96)."})
OVERLAY.setdefault("env.MADEIRA_EMU_RET_FASTPATH", {"category": "Memory & JIT pool", "title": "Resume into x64 code without the signal round trip", "kind": "bool", "default": "0",
                   "note": "[emu-ret-fastpath] (Upstream Madeira #658 by TimmyTurner51, via BCD; LGPL-2.1) 1: a context set to resume in x64 code leaves the syscall by plain ret instead of raise(SIGUSR2). Speed only, unproven. A game's own config. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_AUDIO_RETRY_MS", {"category": "Audio", "title": "Constant crackle: ask the game for sound sooner (ms)", "kind": "int", "default": "0",
                   "note": "[audio-short-ring] 1-9: a sound request the game had no room to answer is repeated after that many ms instead of 10. For games that queue only 20 ms of sound (Microsoft XAudio2 2.7, SDL) and crackle all the time. A game's own config only. 0 / unset: 10 ms as before."})
OVERLAY["env.MADEIRA_D3D12_FENCE_FLAGS"] = {"category": "Direct3D 12", "title": "Make fences that ask to be shared", "kind": "bool", "default": "1", "note": "(d3d12-fence-flags) A fence with a flag is made and works inside the game. 0 = refused, as before."}
OVERLAY["env.MADEIRA_D3D12_CROSS_WAIT"] = {"category": "Direct3D 12", "title": "Signals cover the work their queue waited for", "kind": "bool", "default": "1", "note": "(d3d12-cross-wait) A graphics queue that waited for another one no longer reports done while that work is still running. 0 = as before."}
OVERLAY.setdefault("env.MADEIRA_XAUDIO2_KEEP_BUILTIN", {"category": "Audio", "title": "Keep Wine's XAudio2 2.7 when Microsoft's is not installed", "kind": "bool", "default": "1",
                   "note": "[xaudio2-keep-builtin] 1 / unset: a 32-bit game that asks Windows for XAudio2 2.7 finds Wine's own copy again. With 0 the file is taken away at start unless Microsoft's XAudio2 is installed in Settings, Runtimes, and the log says xaudio2_7.dll status=c0000135. On for every game. 0: taken away, as before."})
OVERLAY.setdefault("env.MADEIRA_AUDIO_CLOCK_GUARD", {"category": "Audio", "title": "Audio clock guard (no replay or stall after an interruption)", "kind": "bool", "default": "0",
                   "note": "[ios_audio] clock-guard (Upstream Madeira #655 by TimmyTurner51, via BCD; LGPL-2.1) 1: play position past write position counts as nothing queued, padding answers 0, and GetPosition never goes backwards. A game's own config. 0 / unset: the old arithmetic."})
OVERLAY.setdefault("env.MADEIRA_SENDPORT_CACHE", {"category": "Memory & JIT pool", "title": "wineserver: keep each thread's Mach send right", "kind": "bool", "default": "0",
                   "note": "[sendport-cache] (Upstream Madeira #656 by TimmyTurner51, via BCD; LGPL-2.1) 1: the wineserver keeps a thread's Mach control port send right instead of extracting it for every signal. Speed only, unproven. 0 / unset: off."})
OVERLAY["env.MADEIRA_DXMT_INT_TARGET"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 10/11: draw plain shaders into whole-number targets", "kind": "bool", "default": "1", "note": "On by default. A shader written for ordinary colours that draws into a target of whole numbers gets the target's own type; Metal refused it and the draw was left out (Trails through Daybreak II, Door Kickers 2). 0 = as before."}
OVERLAY["env.MADEIRA_DXMT_LIST_GROWTH"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 10/11: large shaders are read faster", "kind": "bool", "default": "1", "note": "(list-growth) On (default): the list a shader is read into grows by half each time, so a large shader is not copied hundreds of times while it is read. 0: it grows by 1 KB, as before. Read once per game start.", "sources": ["dxmt/src/airconv/packed_variant_list.hpp"]}
OVERLAY["env.MADEIRA_DXMT_SHADER_FIXES"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 10/11: repairs in the shader translator", "kind": "bool", "default": "1", "note": "(dxmt-shader-fixes) Division by zero, writes past a buffer, clip distances and a few rarer forms do what Direct3D says. Shaders are converted again once. 0 = the old code."}
OVERLAY.setdefault("env.MADEIRA_DRAW_COST_TRACE", {"category": "Graphics (DXMT)", "title": "Trace: what DXMT hands to Metal per frame", "kind": "bool", "default": "0",
                   "note": "[draw-cost] (aau-draw-cost-trace) Log only, off by default. 1: every 64 frames, passes, draws, Metal commands, uploads and the heaviest passes. Test builds turn it on for A.A.U. Black Site only. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_PASS_MERGE_ARGBUF", {"category": "Graphics (DXMT)", "title": "Merge passes that differ only in argument buffers", "kind": "bool", "default": "0",
                   "note": "[pass-merge] (pass-merge-argbuf) Off by default. 1: two render passes to the same targets are merged by re-binding. Test builds turn it on for A.A.U. Black Site only. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_PASS_TIME_TRACE", {"category": "Graphics (DXMT)", "title": "Trace: GPU time per pass", "kind": "bool", "default": "0",
                   "note": "(pass-time-trace) Log only, off by default. 1: GPU time of the slowest passes. Test builds turn it on for A.A.U. Black Site only. 0 / unset: off."})
OVERLAY.setdefault("env.MADEIRA_GS_EMPTY_STAGEIN", {"category": "Graphics (D3D12)", "title": "Geometry pipelines with an empty vertex input", "kind": "bool", "default": "0",
                   "note": "(gs-empty-stagein) Off by default; Elden Ring's missing menus / HUD. 1 in the game's own config. Unproven on a device. 0 / unset: as before."})
OVERLAY.setdefault("env.MADEIRA_ACF_LOG", {"category": "Steam & Dock", "title": "Log writes to Steam install records", "kind": "bool", "default": "1",
                   "note": "(acf-write-log) Logging only: who writes appmanifest files, and their size and NUL bytes afterwards. 0 turns it off."})
OVERLAY.setdefault("env.MADEIRA_WINSXS_X64_COMCTL", {})
OVERLAY["env.MADEIRA_LOW_IMAGE_FULL"] = {"category": "Exceptions & threads", "title": "64-bit programs with a fixed low address: all vector and lock instructions", "kind": "bool", "default": "1",
    "note": "(low-image-lanes) A 64-bit program that must sit at a low address (0x400000) can load and store half a vector there, and its locks are taken in one step. 0 = the old code: the first ended in an access violation, the second could lose an unlock and hang."}
OVERLAY["env.MADEIRA_WINSXS_X64_COMCTL"].update({"category": "App & front end", "title": "Common-Controls 6.0 for 64-bit programs", "kind": "choice", "default": "",
                   "choices": [("", "Default: x64 game sessions only"), ("1", "Also in Steam / native ARM64 sessions"), ("0", "Off")],
                   "note": "(hoi4-comctl-v6-x64, comctl-v6-native-target) No line: the 64-bit Common-Controls 6.0 side-by-side entry is seeded when the game itself is an x64 program, as in 184. 1 (the game's own config; test builds set it for Resident Evil Requiem and Hearts of Iron IV): also when the session starts as a native ARM64 program, as a Steam session does (fixes \"unimplemented function COMCTL32.dll.345\"). 0: no entry."})
OVERLAY.setdefault("env.MADEIRA_BLOCK_RING", {"category": "Debugging / logs", "title": "Log the last code a thread ran before a crash", "kind": "bool", "default": "0",
    "note": "[block-ring] (log only) Off except for games whose crash no log explains. 1: each thread keeps its last 4096 pieces of code, and a crash writes the crashed thread's list to the log. Slows the game a little.", "sources": ["FEX/FEXCore/Source/Interface/Core/JIT/JIT.cpp", "build/ntdll-unix/signal_arm64_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_FEX_VEX_UNASKED", {"category": "Emulator (FEX)", "title": "64-bit games: run AVX instructions a game uses without asking", "kind": "bool", "default": "1",
    "note": "[vex-unasked] (vex-unasked) On by default. Games are still told that there is no AVX, but an AVX instruction they run anyway is carried out. Before, the game stopped with Windows error 0xC000001D or exit code 3 (SILENT HILL 2, Arphros). 0: as before. Does nothing when AVX is on for the game (env.MADEIRA_FEX_AVX).", "sources": ["FEX/Source/Windows/Common/CPUFeatures.cpp", "FEX/FEXCore/Source/Interface/Core/Frontend.cpp"]})
OVERLAY.setdefault("env.MADEIRA_FEX_NOEXEC_INVAL", {"category": "x86 emulation (FEX)", "title": "FEX: drop stale no-execute fault stubs on page unlock", "kind": "bool", "default": "1",
    "note": "[noexec-inval] On by default. Avoids caching pure NOEXEC/PARTIAL_DECODE fault stubs and invalidates the preceding 4 KB page when a page becomes executable so page-straddling instructions do not keep a stale fault. 0: as before.", "sources": ["FEX/FEXCore/Source/Interface/Core/Core.cpp", "FEX/Source/Windows/Common/InvalidationTracker.cpp", "FEX/Source/Windows/ARM64EC/Module.cpp"]})
OVERLAY.setdefault("env.MADEIRA_FEX_SECTION_MTRACK", {"category": "x86 emulation (FEX)", "title": "FEX: track writes to shared section views via page faults", "kind": "text", "default": "",
    "note": "[section-mtrack] Unset by default. 64-bit program names separated by ; (for example Overwatch.exe), or 1 for every 64-bit program: traps writes to sibling views of shared code sections via page faults instead of per-instruction SMC_FULL validation. 0 or empty: off.", "sources": ["FEX/Source/Windows/Common/InvalidationTracker.cpp", "FEX/Source/Windows/ARM64EC/Module.cpp"]})
OVERLAY.setdefault("env.MADEIRA_FEX_SUBPAGE_READ", {"category": "x86 emulation (FEX)", "title": "FEX: lazy per-4 KB read guard inside 16 KB host pages", "kind": "text", "default": "",
    "note": "[subpage-read] Unset by default. 64-bit program names separated by ; (for example Overwatch.exe), or 1 for every 64-bit program: emits a fast inline check for reads targeting locked 4 KB subpages inside 16 KB host pages instead of sweeping sibling pages (use with env.MADEIRA_SUBPAGE_SWEEP = 0). 0 or empty: off.", "sources": ["FEX/FEXCore/Source/Interface/Core/OpcodeDispatcher.cpp", "FEX/FEXCore/Source/Interface/Core/JIT/ALUOps.cpp", "FEX/Source/Windows/ARM64EC/Module.cpp"]})
OVERLAY.setdefault("env.MADEIRA_FEX_FIST_RANGE", {"category": "Emulator (FEX)", "title": "32-bit games: numbers too big to convert", "kind": "bool", "default": "1",
    "note": "(fex-fist-range) On by default. An old-style (x87) number that does not fit into an integer becomes the value a PC gives, 0x80000000, not 0 or the nearest limit. 0: as before.", "sources": ["FEX/FEXCore/Source/Interface/Core/OpcodeDispatcher/X87F64.cpp"]})
OVERLAY.setdefault("env.MADEIRA_WINSXS_COMCTL_NATIVE", {})
OVERLAY["env.MADEIRA_WINSXS_COMCTL_NATIVE"].update({"category": "App & front end", "title": "Common-Controls 6.0 in Steam sessions: off line", "kind": "bool", "default": "1",
                   "note": "(comctl-v6-native-target) Only matters with env.MADEIRA_WINSXS_X64_COMCTL = 1. 0: a session that starts as a native ARM64 program (Steam) gets no 64-bit Common-Controls 6.0 entry, as in 184."})
OVERLAY.setdefault("env.MADEIRA_LOG_OUTBOX", {"category": "App & front end", "title": "Send logs to the Madeira team", "kind": "bool", "default": "1",
                   "note": "(log-outbox, log-every-run) On. Crash reports, Get Help reports and game logs are saved and uploaded until the server has them, unless Settings > Logs > Send crash reports is off. 0: off."})
# (build 215) switches of the items brought back from the old line 185-198.
OVERLAY["env.MADEIRA_D3D9_VARYINGS"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9: draw objects whose shaders do not match exactly", "kind": "bool", "default": "1", "note": "(dxmt-d3d9-varyings) A value the vertex shader does not write reads as 0 instead of the object being left out (Serious Sam HD). Shaders are converted again once. 0 = the old code."}
OVERLAY['env.MADEIRA_GEN_STORE'] = {'category': 'Wine core (ntdll)', 'title': 'Wine/FEX: one decoder for every store into JIT pages', 'kind': 'bool', 'default': '1', 'note': '[gen-store] On by default, as in builds 185-198. 0: off.'}
OVERLAY['env.MADEIRA_FEX_REPNE_BSF'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: BSF/BSR with a REPNE prefix (SecuROM)', 'kind': 'bool', 'default': '1', 'note': '[repne-bsf] On by default, as in builds 185-198. 0: off.'}
OVERLAY['env.MADEIRA_FEX_PARTIAL_SIZE'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: report a fetch fault at the first unreadable byte', 'kind': 'bool', 'default': '1', 'note': '[partial-size] On by default, as in builds 185-198. 0: off.'}
# (fex-moffs-rip) build/fex-patches/0058-fex-moffs-rip.patch
OVERLAY['env.MADEIRA_FEX_MOFFS_RIP'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: MOV with a literal address records its place in the program', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A 32-bit game whose self-modifying code resumed in front of a MOV moffs store and ran the instructions before it twice. With the line the instruction records its guest address like every other memory instruction.'}
# (fex-exit-runaway) build/fex-patches/0059-fex-exit-runaway.patch
OVERLAY["env.MADEIRA_D3D9_BLOCK_CONSTANTS"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9: a saved state gives back only what it saved", "kind": "bool", "default": "1", "note": "(dxmt-d3d9-state-fixes) 0 = the old code: neighbouring shader values were put back too."}
OVERLAY["env.MADEIRA_D3D9_CLEAR_SRGB"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9: clear with the colour setting of that moment", "kind": "bool", "default": "1", "note": "(dxmt-d3d9-state-fixes) 0 = the old code, which could make a background too bright or too dark."}
OVERLAY["env.FEX_DISKCACHE"] = {"category": "x86 emulation (FEX)", "title": "Keep translated code between runs", "kind": "bool", "default": "0",
    "note": "[aot-diskcache] Off by default; on by itself for Resident Evil Requiem. 1 in a game's own config: 64-bit code that was translated once is saved on storage and loaded at the next start instead of being translated again. Each program has its own file; a new Madeira engine or a new version of the program starts a fresh one.",
    "sources": ["FEX/FEXCore/Source/Interface/Core/DiskCache.cpp"]}
OVERLAY["env.FEX_DISKCACHEMAXFILESIZE"] = {"category": "x86 emulation (FEX)", "title": "Saved translated code: largest file (bytes)", "kind": "int", "default": "1073741824",
    "note": "[aot-diskcache] Only with env.FEX_DISKCACHE = 1. When the file reaches this size nothing more is saved. 536870912 (512 MB) for Resident Evil Requiem.",
    "sources": ["FEX/FEXCore/Source/Interface/Core/DiskCache.cpp"]}
OVERLAY['env.MADEIRA_FEX_EXIT_RUNAWAY'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: end a process whose exit keeps asking the closed emulator for code', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A process that is shutting down and asks the torn-down emulator for a host address is ended (STATUS_PROCESS_IS_TERMINATING) instead of compiling the same page for ever. Log line [exit-runaway].'}
# (terminate-busy-thread) build/ntdll-unix/signal_arm64_ios.c
OVERLAY['env.MADEIRA_TERMINATE_BUSY'] = {'category': 'x86 emulation (FEX)', 'title': 'End a stopped thread that keeps running', 'kind': 'bool', 'default': '0', 'note': 'Off by default, on in Persona 5 Royal. 1: a thread the game terminates while it loops in its own code is really ended. Without it, it keeps a core busy and holds its translated-code buffer until the game closes. Log line [terminate-busy].'}
# (fex-inval-null-thread) build/fex-patches/0060-fex-inval-null-thread.patch
OVERLAY['env.MADEIRA_FEX_INVAL_NULL_THREAD'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: skip a thread without caches in the code-invalidation walk', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: The code-invalidation walk skips a registered thread that has no decoder or lookup cache instead of faulting with two locks held (every game thread then waited for ever). Log line [inval-null].'}
# (fex-ec-teardown-ctx) build/fex-patches/0061-fex-ec-teardown-ctx.patch
OVERLAY['env.MADEIRA_FEX_EC_TEARDOWN_CTX'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: an exception after the emulator closed goes on to Wine', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: An exception that arrives after the emulator was torn down is passed on to Wine instead of faulting on the missing context about 50 times in a row.'}
# (fex-threadterm-clear-area) build/fex-patches/0062-fex-threadterm-clear-area.patch
OVERLAY["env.MADEIRA_DXMT_HOOK_ONCE"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Overlays and mods see each frame once", "kind": "bool", "default": "1", "note": "(dxmt-hook-once) 0 = the old code: a program that hooks both Present calls saw each frame twice."}
OVERLAY['env.MADEIRA_FEX_THREADTERM_CLEAR_AREA'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: a finished thread no longer names its freed emulator state', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: When a thread ends, its CPU area stops naming the destroyed emulator state, so a late exception on that thread does not read freed memory.'}
# (fex-flush-selfshared) build/fex-patches/0063-fex-flush-selfshared.patch
OVERLAY['env.MADEIRA_FEX_FLUSH_SELFSHARED'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: a code flush does not wait for the lock its own thread holds', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A flush or dirty callback that arrives while this thread already holds the code-invalidation lock shared is skipped instead of waiting for itself for ever. Log line [flush-selfshared].'}
# (fex-wow-threads-ctor) build/fex-patches/0064-fex-wow-threads-ctor.patch
OVERLAY['env.MADEIRA_FEX_WOW_THREADS_CTOR'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX (32-bit): build the thread map when it was never set up', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: 32-bit programs: when the thread map has no initial state at the first thread, it is constructed instead of ending the process. The log line [wow64-ctor] is written for such a map with or without the switch.'}
# (fex-thread-init-nomem) build/fex-patches/0065-fex-thread-init-nomem.patch
OVERLAY["env.MADEIRA_D3D11_MT_UNLOCK_OWNER"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: no hang when a video starts", "kind": "bool", "default": "1", "note": "(dxmt-mt-unlock-owner) A program can turn on thread protection while another thread is drawing. 0 = the old code: the device could stay locked for good after that."}
OVERLAY['env.MADEIRA_FEX_THREAD_INIT_NOMEM'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX (32-bit): a thread that gets no emulator state ends alone', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: 32-bit programs: a thread for which the emulator has no room ends by itself with STATUS_NO_MEMORY instead of taking the whole process along. Log line [wow64-tls].'}
# (fex-wow-recursive-tcm) build/fex-patches/0066-fex-wow-recursive-tcm.patch
OVERLAY['env.MADEIRA_FEX_WOW_TCM_RECURSIVE'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX (32-bit): the thread-creation lock lets its owner in again', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: 32-bit programs: a fault taken while the thread already holds the thread-creation lock (a library that passes a pointer into its own self-modifying page) no longer waits for itself for ever.'}
# (wow64-oldprot-after) wine tree
OVERLAY['env.MADEIRA_WOW_OLDPROT_AFTER'] = {'category': 'Wine core', 'title': '32-bit programs: hand over the old page protection after the lock is free', 'kind': 'bool', 'default': '1', 'note': 'On by default. A packed 32-bit program that asks for the old protection to be written into its own code page no longer waits for itself for ever. 0: as before.'}
# (plutonium-start) build/fex-patches/0073-fex-iosb-wow.patch
OVERLAY['env.MADEIRA_FEX_IOSB_WOW'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX (32-bit): console output no longer overwrites code', 'kind': 'bool', 'default': '0', 'note': "Off by default. 1: 32-bit programs whose output goes to a launcher's pipe: the emulator's own log lines give Wine a real 32-bit status block. Without it Wine stored 8 bytes at a stale stack address, which could be code (0xC000001D right after start)."}
# (fex-mono-bp-unlocked-miss) build/fex-patches/0067-fex-mono-bp-unlocked-miss.patch
OVERLAY["env.MADEIRA_DXMT_DS_STAGING"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: a game can read its depth buffer", "kind": "bool", "default": "1", "note": "(dxmt-ds-staging) A game can make a copy of its depth buffer that the CPU reads. 0 = the old code: making that copy failed."}
OVERLAY['env.MADEIRA_MONO_BP_UNLOCKED_MISS'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: Mono backpatch store outside the invalidation lock on a miss', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: Mono/Unity games: when the writable alias of a backpatch address is missing, the direct store runs outside the code-invalidation lock, so a fault there does not leave the lock held.'}
# (fex-spin-park) build/fex-patches/0068-fex-spin-park.patch
OVERLAY['env.MADEIRA_FEX_PARK_RIP'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: move named spin threads to background priority', 'kind': 'text', 'default': '', 'note': 'Empty by default. Takes up to 8 hex guest addresses. A thread whose first block is at one of them puts itself in the background state. Empty: nothing changes.'}
# (fex-apple-features) build/fex-patches/0070-fex-apple-features.patch
OVERLAY['env.MADEIRA_FEX_APPLE_FEATURES'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: use CSSC, FRINTTS and RPRES where the device has them', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: FEX\'s translator may use three Apple-core instruction sets (CSSC, FRINTTS, RPRES) when the app\'s device probe says the device has them. Speed only; the log line "FEX: apple-features" shows what was found.'}
# (dead-thread-codebuf) build/fex-patches/0076-dead-thread-codebuf.patch
OVERLAY["env.MADEIRA_DXMT_MESH_INDEX_KEY"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: right corners with geometry and tessellation shaders", "kind": "bool", "default": "1", "note": "(dxmt-mesh-index-key) Objects drawn with geometry or tessellation shaders read their index list in the right size. 0 = the old code: the size of an earlier object could be used, which tears the shape apart."}
OVERLAY['env.MADEIRA_FEXLOCK_WALK_BOUND'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: stop the lock\'s diagnostic stack walk at the top of the stack', 'kind': 'bool', 'default': '1', 'note': 'On by default. The walk that notes who holds FEX\'s write lock stops at the top of the stack it is on instead of reading one record past it (Teardown, Injustice 2 and Servant of the Lake died at start with a page fault there). 0: the walk is unbounded, as before.'}
OVERLAY['env.MADEIRA_FEX_LOOKUP_UNMARK_FIRST'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: stop tracking a thread\'s lookup tables before freeing them', 'kind': 'bool', 'default': '0', 'note': 'Off by default from 235 (on only in its own games). When a thread ends, its lookup tables are taken off the tracking list before the memory is freed, so a new thread given the same address keeps its own entry. 0: the old order.'}
OVERLAY['env.MADEIRA_FEX_HEAP_OWNER'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: a finished thread\'s memory heap has no owner', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: when a thread ends, the FEX memory heap it used is marked as nobody\'s until another thread takes it, so a later thread that gets the same thread address does not treat it as its own.'}
OVERLAY['env.MADEIRA_MEM_RESET_REUSE'] = {'category': 'Memory & JIT pool', 'title': 'Give memory back when a game says it is done with it', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: when a program resets memory (MEM_RESET), plain private pages leave the app\'s memory total. JIT pool, swap and mapped files are never touched. The log says [mem-reset].'}
OVERLAY['env.MADEIRA_D3D11_RT_OVER_DEPTH'] = {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Draw a pass whose picture is larger than its depth buffer', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: when a game binds a render target larger than the depth buffer (Black Ops III\'s upscaling pass), the pass is drawn without the depth buffer instead of being refused. The log says [rt-over-depth].'}
OVERLAY['env.MADEIRA_D3D11_COMPILE_JOIN'] = {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Finish shader compiles before a graphics device closes', 'kind': 'bool', 'default': '0', 'note': 'Off by default from 235 (on only in its own games). When a game closes its Direct3D 11 device while shaders are compiling, the compile threads finish first and only then is their memory freed. 0: the old order.'}
OVERLAY["env.MADEIRA_DXMT_BC_COPY_CLAMP"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: small levels of streamed textures are filled", "kind": "bool", "default": "1", "note": "(dxmt-bc-copy-clamp) The smallest levels of compressed textures are copied. 0 = the old code: such a copy was dropped, which leaves wrong colours in the distance."}
OVERLAY['env.MADEIRA_FEX_COMPILE_GUARD'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: leave a thread alone while it is translating code', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: when old translated code is cleared out, a thread that is in the middle of translating keeps its current code buffer and is moved over on a later pass. No log line.'}
OVERLAY['env.MADEIRA_FEX_INT_AV'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: unknown interrupts end as Windows reports them', 'kind': 'bool', 'default': '0', 'note': '[fex-int-av] Off by default. 1: when a program runs an INT number Windows has no handler for, it gets an access violation as on Windows, not an illegal-instruction error. Some protected games check this. FEX already logs "Unknown interrupt: 0x..".'}
OVERLAY['env.MADEIRA_FEX_DEAD_THREAD_FREE'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: give back the code buffer of a thread the game ended', 'kind': 'bool', 'default': '0', 'note': 'Off by default, on in Slay the Spire 2\'s own list. 1: when a game ends one of its threads from another thread, the code buffer (up to 128 MB of the JIT pool) that thread used is given back once the thread has really ended. 0: it stays taken until Madeira closes.'}
OVERLAY['env.MADEIRA_FEX_CODEBUF_ONCE'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: one new code buffer when several threads fill the old one', 'kind': 'bool', 'default': '0', 'note': '[codebuf-once] Off by default, on in Black Ops III\'s own list. 1: when several threads of a game find the memory for translated code full at the same moment, the first one starts a new buffer and the others use it. 0: each starts its own, which can use up the JIT pool.'}
OVERLAY['env.MADEIRA_POOL_B_HOLD_NEXT'] = {'category': 'Memory & JIT pool', 'title': 'Keep room for the JIT pool from the next start of Madeira', 'kind': 'bool', 'default': '0', 'note': '[pool-b-hold-next] Off by default, on in Black Ops III\'s own list. 1: each start of this game asks Madeira to keep the upper part of the split JIT pool free from the moment it opens next time, until another game is started. Costs no memory. madeira.cfg pool-b-hold = 0 wins.'}
# (pool-reserve-lend) build/ntdll-unix/virtual_ios.c
OVERLAY['env.MADEIRA_POOL_ROOM'] = {'category': 'Memory & JIT pool', 'title': 'JIT pool: unused code memory does not count', 'kind': 'choice', 'default': '0', 'choices': [('0', 'Off'), ('1', 'On'), ('2', 'On, and code buffers count only as far as they are filled')], 'note': '(pool-room) Off by default. The memory for translated code is set aside whole at the start, up to 896 MB, and all of it counts against the memory iOS allows. 1: the part no code uses is given back to iOS until it is needed, which leaves the game more room. 2: also leaves new code buffers unfilled. Not run on a device yet: go back to 0 if a game closes as it starts.'}
OVERLAY['env.MADEIRA_POOL_RESERVE_LEND'] = {'category': 'Memory & JIT pool', 'title': 'JIT pool: let a DLL use the room kept for helper programs', 'kind': 'bool', 'default': '0', 'note': 'Off by default; on by itself for the games it was written for. 1: when a game file no longer fits in the translated-code memory only because 8 MB are kept for helper programs, it is loaded there instead of failing.'}
# (wine-xaudio2-callbacks) wine tree
OVERLAY["env.MADEIRA_DXMT_CB_FULL_RANGE"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: a buffer bound without a range is bound whole", "kind": "bool", "default": "1", "note": "(dxmt-cb-full-range) A shader reads its constants from the start of the buffer again after a part of it was bound. 0 = the old code: the old part stayed."}
OVERLAY['env.MADEIRA_XAUDIO2_CALLBACK_ORDER'] = {'category': 'Wine libraries', 'title': 'XAudio2: publish engine callbacks before their count', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: RegisterForCallbacks grows and fills the callback array before raising the count, so the audio thread never reads a slot that is not there yet.'}
# (wine-codesign-roots) wine tree
OVERLAY['env.MADEIRA_CODESIGN_ROOTS'] = {'category': 'Wine libraries', 'title': 'WinVerifyTrust: trust a code-signing root Windows trusts', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: For this game only, a code-signing root certificate that Windows ships is accepted when its own signature check walks the chain. Adds trust that real Windows has; it does not skip the check.'}
# (wine-dns-refuse-crash) wine tree
OVERLAY['env.MADEIRA_DNS_REFUSE_CRASH'] = {'category': 'Wine libraries', 'title': 'Sockets: answer the crash-upload host lookup at once', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: The lookup of Valve\'s crash-upload host name is answered "not found" at once instead of stalling the start for up to 150 s on a network that drops it. Log line [dns].'}
OVERLAY['env.MADEIRA_WINE_NULL_ARGS'] = {'category': 'Wine libraries', 'title': 'Media Foundation and .NET: accept left-out answers', 'kind': 'bool', 'default': '0', 'note': '[wine-null-args] Off by default. 1: three Windows calls accept a NULL pointer for an answer the program does not want, as Windows does, instead of crashing: MFCreateWaveFormatExFromMFMediaType, MFCreateMFVideoFormatFromMFMediaType (game video and sound) and GetRequestedRuntimeInfo (.NET launchers).'}
# (wine-import-appdir) wine tree
OVERLAY["env.MADEIRA_DXMT_NULL_SAMPLER"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 10/11: smooth textures when a game sets no sampler", "kind": "bool", "default": "1", "note": "(dxmt-null-sampler) A texture read without a sampler is smoothed and uses its smaller levels, as on Windows. 0 = the old code: hard pixels and shimmer."}
OVERLAY['env.MADEIRA_IMPORT_APPDIR'] = {'category': 'Wine core (ntdll)', 'title': 'Loader: look for a missing import in the program folder too', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A DLL that a module imports and the loader does not find is searched once more in the application folder. The [import-miss] log line (8 a process) is written with or without the switch.'}
# (wine-sleep-kernel-apc) wine tree
OVERLAY['env.MADEIRA_SLEEP_KERNEL_APC'] = {'category': 'Wine core (ntdll)', 'title': 'Sleep: run queued I/O completions during a plain sleep', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A non-alertable sleep waits in the server so a queued I/O completion runs during it, as on Windows.'}
# (wine-overlapped-system-apc) wine tree
OVERLAY['env.MADEIRA_OVERLAPPED_SYSTEM_APC'] = {'category': 'Wine core (ntdll)', 'title': 'Overlapped I/O: polls let system completions run', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A program that polls an overlapped operation without waiting lets the pending system completion run, so the poll can ever succeed.'}
# (wine-rpc-assoc-rebind) wine tree
OVERLAY["env.MADEIRA_DXMT_UAV_ONLY_SIZE"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: drawing without a picture covers its whole area", "kind": "bool", "default": "1", "note": "(dxmt-uav-only-size) Passes that only write to buffers or volumes cover all of the area the game set. 0 = the old code: they could be cut to an earlier, smaller size."}
OVERLAY['env.MADEIRA_RPC_ASSOC_REBIND'] = {'category': 'Wine libraries', 'title': 'RPC: bind again when a restarted server refuses the old group', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: When a restarted RPC server refuses a bind because of a stale association group id (1727), the client clears the id and binds once more. Goes with dock-ceg-scm-restart.'}
# (wine-shell32-navpane-null) wine tree
OVERLAY['env.MADEIRA_SHELL32_NAVPANE'] = {'category': 'Wine libraries', 'title': 'Explorer: closing a folder window without a navigation pane', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: Closing a folder window whose navigation pane was never created no longer reads a NULL pointer.'}
# (wine-enumfonts-facename) wine tree
OVERLAY['env.MADEIRA_ENUMFONTS_FACENAME'] = {'category': 'Wine core', 'title': 'Fonts: cut a face name that does not fit', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A font face name of 32 or more characters without an end mark is cut to 31 instead of overrunning the field (the host ended the program with c0000026).'}
# (wine-hide-host-version-plist) wine tree
OVERLAY['env.MADEIRA_HIDE_HOST_VERSION_PLIST'] = {'category': 'Wine core (ntdll)', 'title': "Files: hide the device's own version file from the program", 'kind': 'bool', 'default': '0', 'note': "Off by default. 1: The iOS host's SystemVersion.plist is reported as not found, so a Windows Python (Ren'Py 6.99) does not decide it runs on a Mac and stop at start."}
# (dxmt-update-subresource-staging) dxmt tree
OVERLAY['env.DXMT_UPDATE_SUBRESOURCE_STAGING'] = {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 11: drop UpdateSubresource on a staging buffer', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: UpdateSubresource on a buffer that has no Metal buffer behind it (a STAGING buffer) is dropped, as Direct3D 11 does, instead of crashing the encode thread with c0000005. Log line [update-subresource-staging].'}
# (dxmt-layer-format-safe) dxmt tree
OVERLAY['env.DXMT_LAYER_FORMAT_SAFE'] = {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'DXMT: never hand the screen layer a pixel format it refuses', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A back buffer format the Metal layer does not accept (a 16-bit R5G6B5 Direct3D 9 back buffer) is presented into a BGRA8 layer instead of ending the app with CAMetalLayerInvalid. Log line [layer-format].'}
OVERLAY["env.MADEIRA_KEYED_EVENT_HOLD"] = {"category": "Synchronisation", "title": "An ending thread frees the start-once lock", "kind": "bool", "default": "1",
    "note": "(keyed-event-exit) When a program ends while one of its threads runs a start-once routine for the first time, the lock it holds is freed. 0 = the old code: every other program could then freeze at its next such routine, and the memory of ended programs was not given back."}
OVERLAY["env.MADEIRA_VMODE_SESSION_SIZE"] = {"category": "Windows, display & input", "title": "Keep your resolution in the game's list", "kind": "bool", "default": "0",
    "note": "[vmode-session-size] Off by default. 1 in a game's own config: the resolution the game was started with stays in the list of screen sizes after the game switches to another one, as on a real monitor. For games that stop with an error box when they go back to it (Resident Evil 0). Log: [vmode] vmode-session-size.",
    "testDefault": "1", "testRisk": "queued fix: one more entry at the end of the screen mode list", "testGames": "exe:re0hd.exe steam:339340 exe:BattlefrontII.exe steam:6060"}
# (dxmt-buffer-rtv-empty) dxmt tree
OVERLAY['env.MADEIRA_BUFFER_RTV_EMPTY'] = {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 11: answer a render target view on a buffer with no view', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: CreateRenderTargetView on a buffer answers S_OK with no view (what DXVK did from 2018 to 2026) instead of E_INVALIDARG, which stops Frostbite 2 games with a DirectX error box. Every failed view is logged as [rtv-fail] with or without the switch.'}
# (wine-hlsl-point-name) wine tree
OVERLAY["env.MADEIRA_DXMT_VARIANT_LOCK"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: one thread at a time makes a form of a shader", "kind": "bool", "default": "1", "note": "(dxmt-variant-lock) Two threads that need the same shader wait for each other. 0 = the old code: they could damage its table, a rare crash."}
OVERLAY['env.MADEIRA_HLSL_POINT_NAME'] = {'category': 'Wine libraries', 'title': 'Shader compiler: the word point may be a name', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: In HLSL compiled at run time, the word point is a name unless a type follows it, as Direct3D 9 shaders use it; before it was a syntax error.'}
# (wine-hlsl-keyword-names) wine tree
OVERLAY['env.MADEIRA_HLSL_KEYWORD_NAMES'] = {'category': 'Wine libraries', 'title': 'Shader compiler: six more words may be names', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: In HLSL compiled at run time, centroid, line, lineadj, linear, triangle and triangleadj are names unless a type follows them.'}
# (wine-hlsl-register-target) wine tree
OVERLAY['env.MADEIRA_HLSL_REGISTER_TARGET'] = {'category': 'Wine libraries', 'title': 'Shader compiler: honour register(ps, c0) style reservations', 'kind': 'bool', 'default': '0', 'note': "Off by default. 1: A register reservation that names a shader target applies only when compiling for that shader type and is ignored for another, as Direct3D's compiler does; before it was a compile error."}
# (wine-hlsl-sm1-texld) wine tree
OVERLAY["env.MADEIRA_DXMT_SO_COMPONENTS"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: vertices written back by the GPU are complete", "kind": "bool", "default": "1", "note": "(dxmt-so-components) Values that share a register are written back from the right place. 0 = the old code: some were left out or copied from their neighbour."}
OVERLAY['env.MADEIRA_HLSL_SM1_TEXLD'] = {'category': 'Wine libraries', 'title': 'Shader compiler: retry a failed ps_1_x texld compile as ps_2_0', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A ps_1_1 to ps_1_4 pixel shader whose compile fails on the texld instruction is compiled once more as ps_2_0; a failed retry keeps the first error. Log line [hlsl-sm1-fallback].'}
# (wine-wow64-token-null-sid) wine tree
OVERLAY['env.MADEIRA_WOW64_TOKEN_NULL_SID'] = {'category': 'Wine core', 'title': '32-bit programs: answer a token query that has no SID', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A 32-bit program that asks for a token SID that does not exist (the AppContainer SID of a normal token) gets an empty answer instead of a crash inside wow64.dll.'}
# (wine-msgbox-timeout) wine tree
OVERLAY['env.MADEIRA_MSGBOX_TIMEOUT'] = {'category': 'Windows, display & input', 'title': 'MessageBoxTimeout closes its box when the time is up', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: MessageBoxTimeoutA/W honour their timeout: the box closes by itself and returns 32000, as on Windows. Unset: the box stays until it is answered, as before.'}
# (dxmt-mtl-tex-fail) dxmt tree
# (upstream-footprint-log rev 2) build/ntdll-unix/virtual_ios.c
OVERLAY["env.MADEIRA_DXMT_SO_PIPELINE_KEY"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: each write-back layout has its own pipeline", "kind": "bool", "default": "1", "note": "(dxmt-so-pipeline-key) 0 = the old code: a second layout with the same shader used the pipeline of the first."}
OVERLAY['env.MADEIRA_FOOTPRINT_DETAIL'] = {'category': 'Debugging / logs', 'title': 'Memory log: phone memory and compressed pages', 'kind': 'bool', 'default': '1', 'note': 'On by default, log only. Adds the whole phone\'s free and wired memory to the memory log, and which memory areas hold the pages that count against the limit. 0 turns the extra lines off.'}
# (fex-restart-safe) build/fex-patches/0085-fex-restart-safe.patch
OVERLAY['env.MADEIRA_FEX_RESTART_SAFE'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: keep values when a block is made again', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: when a block of code does not fit and FEX makes it again, the second try works from the right data. Without it the compiler reuses the place where that data was kept. No game is proven to need it yet. Log line [fex-restart-safe].'}
# (msvcp-exit-thunks) build/wine-pe/build-optin-dlls.sh: the msvcp*-optin.dll copies
OVERLAY['env.MADEIRA_OPTIN_DLLS'] = {'category': 'Wine libraries', 'title': 'Extra Windows DLLs for this game', 'kind': 'text', 'default': '', 'note': 'Default empty. Names separated by commas, for example mfplay or msvcp140. Each named DLL that ships as an extra copy is used for this game only. msvcp60, 80, 90, 100, 110, 120 and 140 are copies for 64-bit games that bring their own vcruntime140.dll and close at start. 0 turns the list off. Log line [optin-dlls].'}
# (upstream-jit-port-lookup rev 2) app/Madeira/JITNetwork.swift RemotePairingPort
OVERLAY["env.MADEIRA_DXMT_BC_STAGING_COPY"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: compressed textures are read back from the right place", "kind": "bool", "default": "1", "note": "(dxmt-bc-staging-copy) 0 = the old code: a compressed tile copied for the CPU could land outside of its memory, or not be copied."}
OVERLAY['jit-port-lookup'] = {'category': 'App & front end', 'title': 'Built-in JIT: look for a moved port', 'kind': 'bool', 'default': '1', 'note': 'On by default. When this device does not answer for JIT on the usual port 49152 while LocalDevVPN works, Madeira asks the device for its real port (iOS 27.0.1 moved it on some devices) and uses that. 0 always uses 49152. Log line [jit-port].'}
# (tso-probe) app/Madeira/MadeiraTsoProbe.c
OVERLAY['env.MADEIRA_TSO_PROBE'] = {'category': 'Debugging / logs', 'title': 'Ask iOS once about x86 memory ordering', 'kind': 'bool', 'default': '0', 'note': 'Off by default, log only. 1 in madeira.cfg: at the next start Madeira asks iOS once whether an app may turn on Apple\'s own x86 memory ordering, which could make games faster one day. It takes about 3 seconds; if iOS closes the app, open it again. Log lines [tso-probe], also in tso-probe.txt.'}
# (dxmt-hazard-rebind) dxmt tree
OVERLAY['env.MADEIRA_DXMT_HAZARD_REBIND'] = {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 11: check a replaced texture for read and write overlap', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: a texture or vertex buffer bound over another one in the same slot takes part in the check that unbinds it when the game starts to write to it.'}
OVERLAY['env.DXMT_MTL_TEX_FAIL'] = {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'DXMT: refuse a texture size no Apple GPU accepts', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: A texture larger than 32768 (or 2048 deep / 2048 layers) is refused before Metal sees it; Metal ends the whole app (SIGABRT) on such a size. Log line [mtl-tex-fail].'}
# (wine-emu-dispatch-gap) build/ntdll-unix/signal_arm64_ios.c
OVERLAY["env.MADEIRA_DXMT_NULL_VIEW_CLEAR"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: clearing nothing does nothing", "kind": "bool", "default": "1", "note": "(dxmt-null-view-clear) 0 = the old code: clearing a depth buffer or UAV that does not exist crashed."}
OVERLAY['env.MADEIRA_EMU_DISPATCH_GAP'] = {'category': 'Wine core (ntdll)', 'title': 'Resume: leave 16 bytes below the stack alone', 'kind': 'bool', 'default': '0', 'note': "Off by default. 1: when a 64-bit thread resumes in the game's own code, the 16 bytes below its stack pointer keep their contents, as on Windows. Written for Unity Mono games, whose garbage collector stops threads there. Log line [emu-dispatch-gap]."}
# (fex-flush-direction) build/fex-patches/0071-fex-flush-direction.patch
OVERLAY['env.MADEIRA_FEX_FLUSH_DIRECTION'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: save the direction flag before every instruction', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: a packed program that fills its own code page backwards (STD, REP STOS) no longer runs forwards after the write fault. Written for FTL: Faster Than Light. Log line [flush-direction].'}
OVERLAY['env.MADEIRA_FEX_SKIP_RESERVE'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: memory that is only reserved holds no code', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: memory a program has set aside but not put in use yet is not treated as code. For games that stop with every thread waiting while a script engine (.NET, JavaScript) is making code; the log line is [skip-reserve]. Upstream FEX always works this way since Nov 16 2026 (ba800514b).'}
OVERLAY['env.MADEIRA_HUD_BAR_LATE'] = {'category': 'App & front end', 'title': 'In-game screen: read the status bar outside screen updates', 'kind': 'bool', 'default': '1', 'note': 'On by default. The game screen reads the height of the iPhone status bar after each update instead of during it, which could close the app as a game started. 0 in madeira.cfg brings the old way back.'}
# (screen-fx) app/Madeira/ScreenEffects.swift
OVERLAY["env.MADEIRA_DXMT_FINISH_QUERIES"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: open queries end with their command list", "kind": "bool", "default": "1", "note": "(dxmt-finish-queries) 0 = the old code: a query left open at the end of a command list could crash the game."}
OVERLAY['screen-fx'] = {'category': 'App & front end', 'title': 'Screen effects', 'kind': 'text', 'note': 'Usually set per game in Game details > Display. A look (crisp, vivid, cinema, crt, noir) and/or values, separated by commas: sharpen, bloom, vignette, crt 0 to 100, vibrance -100 to 100, contrast and brightness -50 to 50, gamma 50 to 250 (100 = unchanged), fxaa:1, lut:<file>.cube (added in Game details), lut-strength 0 to 100. Example: cinema,bloom:0. Direct3D games only.'}
OVERLAY['env.MADEIRA_SCREEN_FX'] = {'category': 'App & front end', 'title': 'Screen effects: the menu rows and the effects', 'kind': 'bool', 'default': '1', 'note': 'On by default; no effect is on until a player picks one. 0: no Screen effects rows and no effects.'}
# (video-frames) app/Madeira/VideoFrames.swift
OVERLAY['video-frames'] = {'category': 'App & front end', 'title': 'Smooth motion: extra pictures from iOS 26', 'kind': 'choice', 'choices': [('1', 'One between two frames'), ('3', 'Up to three')], 'note': 'Usually set per game in Game details > Display. iOS makes pictures between the frames of a Direct3D game, up to about 1280x720. Needs iOS 26. Log lines [video-frames].'}
OVERLAY['env.MADEIRA_VIDEO_FRAMES'] = {'category': 'App & front end', 'title': 'Smooth motion: the menu rows and the pictures', 'kind': 'bool', 'default': '1', 'note': 'On by default; nothing is made until a player picks it for a game. 0: no Smooth motion rows and no extra pictures.'}
# (lossless-scaling) app/Madeira/LosslessScaling.swift
OVERLAY['lossless-scaling'] = {'category': 'App & front end', 'title': 'Lossless Scaling frame generation', 'kind': 'choice', 'choices': [('1', '2x (one frame added)'), ('2', '3x (two added)'), ('3', '4x (three added)')], 'note': 'Usually set per game in Game details > Display. Needs your own copy of Lossless Scaling, set up in Settings > Display and Graphics. Direct3D 10, 11 and 12 games. Log lines [lossless] and [lsfg].'}
OVERLAY['lossless-flow'] = {'category': 'App & front end', 'title': 'Lossless Scaling: motion search detail', 'kind': 'text', 'note': 'The motion search works on the picture divided by this number, 1 to 4. 1 is the default; more is cheaper and less exact.'}
OVERLAY['lossless-quality'] = {'category': 'App & front end', 'title': 'Lossless Scaling: quality passes', 'kind': 'bool', 'default': '0', 'note': '1: the quality passes, which cost more graphics power. The lighter ones are the default.'}
OVERLAY['env.MADEIRA_LOSSLESS'] = {'category': 'App & front end', 'title': 'Lossless Scaling: the rows and the extra frames', 'kind': 'bool', 'default': '1', 'note': 'On by default; no frames are made until a player sets it up and picks it for a game. 0: no rows and no extra frames.'}
OVERLAY['env.MADEIRA_LSFG_ANY_PROCESS'] = {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Lossless Scaling: also for launchers and helper programs', 'kind': 'bool', 'default': '0', 'note': 'Programs with names such as launcher, helper or setup get no extra frames; 1 lets them.'}
for _k in ('CTL', 'SHADERS'): OVERLAY['env.MADEIRA_LSFG_' + _k] = {'category': 'Direct3D 9/10/11 (DXMT)', 'kind': 'text', 'note': 'Set by the app for a game with Lossless Scaling on. Not a setting.'}
# (fex-store-before-flags) build/fex-patches/0072-fex-store-before-flags.patch
OVERLAY["env.MADEIRA_DXMT_TASKS_STOP_WAKEUP"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Closing the graphics device: always wake the workers", "kind": "bool", "default": "1", "note": "[tasks-stop] On by default. Closing a D3D9/10/11 device could wait for ever for a worker that missed its wake-up. 0: as before."}
OVERLAY['env.MADEIRA_FEX_STORE_BEFORE_FLAGS'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: store before setting the carry', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: ADC, SBB, RCL and RCR to memory, and POP to an address based on the stack pointer, give the same result when their write faults on a page with translated code and runs again. For packed and protected programs. Log line [store-before-flags].'}
# (fex-fast-locks) build/fex-patches/0079-fex-fast-locks.patch
OVERLAY['env.MADEIRA_FEX_FAST_LOCKS'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: take a free lock without leaving translated code', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: when a 64-bit game takes or gives back a critical section that no other thread holds or waits for, FEX does it itself instead of calling Wine and coming back. Everything else still goes to Wine. Does the same job as env.MADEIRA_CS_X64 in another way, so use one of the two. Speed only; the log line is [fex-fast-locks].'}
OVERLAY['env.MADEIRA_CS_X64'] = {'title': 'Take a free lock without leaving translated code'}
OVERLAY['env.MADEIRA_TLS_X64'] = {'title': 'Answer TlsGetValue and GetCurrentThreadId in translated code'}
# (yield-nap-after) wine tree
OVERLAY['yield-nap-after-us'] = {'category': 'Synchronisation', 'title': 'Busy waiting: sleep only after this long (microseconds)', 'kind': 'int', 'default': '0', 'note': 'Off by default (0): a thread that keeps giving up its turn sleeps after yield-streak times. 2000: it sleeps only once one wait has lasted 2 ms, so short waits are not slowed.'}
# (yield-work) wine tree
OVERLAY["env.MADEIRA_YIELD_WORK"] = {"category": "Synchronisation", "title": "No rest between small pieces of work", "kind": "bool", "default": "0",
    "note": "(yield-work) Off by default, on for Star Wars Battlefront II (2005). 1: a thread that waited on something since it last gave up its turn is not put to sleep for 0.1 ms when it does so again. The game's level load does that about 1.15 million times. 0: as before."}
# (wine-dinput-cdecl-callbacks) wine tree
OVERLAY["env.MADEIRA_DXMT_CLEAR3D_ONCE"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Clear 3D textures once, not once per slice", "kind": "bool", "default": "1", "note": "[clear3d-once] On by default. A volume texture was cleared as many times as it is deep. Same picture, less GPU work. 0: as before."}
OVERLAY['env.MADEIRA_DINPUT_CDECL_CALLBACKS'] = {'category': 'Windows, display & input', 'title': 'DirectInput: survive a game callback that cleans the stack the wrong way', 'kind': 'bool', 'default': '0', 'note': 'Off by default. 1: 32-bit only. Every call DirectInput makes into the game goes through a small frame that restores the stack, so a cdecl callback (Telltale 32-bit games) no longer makes the game jump into data. Unset: direct calls, as before. No effect in 64-bit games.'}
# (wine-desktop-movable-icons) wine tree
OVERLAY['env.MADEIRA_DESKTOP_MOVABLE_ICONS'] = {'category': 'Windows, display & input', 'title': 'Windows desktop: drag shortcut icons and keep their places', 'kind': 'bool', 'default': '1', 'note': 'On by default. Shortcut icons on the Windows desktop can be dragged; they snap to a grid and their places are kept between sessions (registry, per shortcut name). A double tap still opens the shortcut. ON by default (app feature); 0 gives the fixed layout as before.'}
# (wine-vulkan-fps-cap) wine tree
OVERLAY['env.MADEIRA_VK_FPS_CAP'] = {'category': 'Windows, display & input', 'title': 'Frame-rate limit also holds Windows Vulkan games', 'kind': 'bool', 'default': '1', 'note': "On by default. The in-game menu's 60 / 40 / 30 FPS limit and the fixed frame cap now hold a game that draws with Vulkan (through MoltenVK or KosmicKrisp); before, only DirectX games through DXMT were held. ON by default (app feature); 0 leaves Vulkan games unlimited as before. Log line [winios-vk] the frame-rate limit holds Vulkan presents."}
OVERLAY['env.MADEIRA_VK_LEAVE_DRAIN'] = {'category': 'App & front end', 'title': 'Vulkan games finish their frame when Madeira is left', 'kind': 'bool', 'default': '1', 'note': "On by default, only for games that draw with Vulkan. When Madeira is left, the game stops before its next frame and the GPU work it already sent goes through first (at most 0.8 s, never in the background). 0 holds that work at once, as before; a half-sent frame could then time out on the GPU and the game lost its Vulkan device for good. Needs background-gpu-gate on. Log lines [vk-leave]."}
OVERLAY['env.MADEIRA_FEX_EXEC_TRACK'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: re-check executable memory when a fetch is refused', 'kind': 'bool', 'default': '0', 'note': "[exec-track] Off by default. 1 in a game's own config (written for Black Ops III)."}
OVERLAY["env.MADEIRA_DXMT_EDR_DEFAULTS"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Report a plain sRGB display instead of random values", "kind": "bool", "default": "1", "note": "[edr-defaults] On by default. Display colours and HDR headroom were left unset on iOS, so an HDR picture got a random brightness. 0: as before."}
OVERLAY['env.MADEIRA_VK_BC_DECODE'] = {'category': 'Vulkan routes', 'title': 'Vulkan: decode BC textures on GPUs without BC', 'kind': 'bool', 'default': '1', 'note': '[vk-bc-emul] On by default, as in builds 185-198; only acts on a GPU without BC sampling. 0: off.'}
OVERLAY['env.MADEIRA_VK_BC_SHADOW_MB'] = {'category': 'Vulkan routes', 'title': 'Vulkan BC decode: memory cap (MB)', 'kind': 'text', 'default': '', 'note': '[vk-bc-emul] Cap for the decoded copies, in MB. Empty: built-in cap.'}
OVERLAY['env.MADEIRA_VK_GPU_CARD'] = {'category': 'Vulkan routes', 'title': 'Vulkan reports the graphics card the game sees', 'kind': 'bool', 'default': '0', 'note': "[vk-gpu-card] Off by default. 1 in a game's own config (written for Detroit: Become Human)."}
OVERLAY['env.MADEIRA_VULKAN_AARCH64'] = {'category': 'Vulkan routes', 'title': 'Vulkan for native ARM64 programs', 'kind': 'bool', 'default': '1', 'note': '[vulkan] On by default, as in builds 185-198. 0: no ARM64 Vulkan DLLs.'}
OVERLAY['env.MADEIRA_FPS_STALL'] = {'category': 'App & front end', 'title': 'FPS overlay: show STALL when the game stops presenting', 'kind': 'bool', 'default': '1', 'note': '[fps-stall] On by default, as in builds 187-198. 0: off.'}
OVERLAY['env.MADEIRA_SHORT_MAP_ALIAS'] = {'category': 'Memory & JIT pool', 'title': 'Lower JIT alias address when the device map is short', 'kind': 'bool', 'default': '0', 'note': '[short-map-rw-alias] Off by default. 1: on.'}
OVERLAY["env.MADEIRA_DXMT_PRESENTER_FREE"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Free the presenter of a closed swapchain", "kind": "bool", "default": "0", "note": "[presenter-free] Off by default. 1 = a closed swap chain gives back about 32 KB and its present pipelines. 0: kept, as before."}
OVERLAY['env.MADEIRA_KK_BG_COMPILE'] = {'category': 'Vulkan routes', 'title': 'KosmicKrisp: compile pipelines in the background', 'kind': 'bool', 'default': '0', 'note': "[kk-bg-compile] Off by default. 1 in a game's own config; needs MADEIRA_KK_METAL_ARCHIVE = 1."}
OVERLAY['env.MADEIRA_KK_FULL_KEYS'] = {'category': 'Vulkan routes', 'title': 'KosmicKrisp: never reuse the wrong saved shader', 'kind': 'bool', 'default': '0', 'note': "[kk-full-keys] Off by default. 1: the saved-shader cache tells apart pipelines that differ only in alpha to coverage, depth clip or clamp, attachment maps, or (without a pixel shader) depth and blend state. Before, the second one could get the first one's shader: wrong or missing shadows and edges. New pipelines are compiled once more. Log line [kk-full-keys] on."}
OVERLAY['env.MADEIRA_KK_DEVICE_BARRIERS'] = {'category': 'Vulkan routes', 'title': 'KosmicKrisp: stronger shader memory barriers on iOS 27', 'kind': 'bool', 'default': '0', 'note': '[kk-device-barriers] Off by default, on for Red Dead Redemption 2. 1: on iOS 27 and an A17 Pro, M3 or newer, compute and pixel shaders keep the extra barrier older systems get; without it trees and rocks flashed in Red Dead Redemption 2 on a Mac. No effect on older chips or before iOS 27. Log line [kk-device-barriers] on.'}
OVERLAY['env.MADEIRA_KK_TESS_INDIRECT'] = {'category': 'Vulkan routes', 'title': 'KosmicKrisp: right size for tessellated draws the GPU counts itself', 'kind': 'bool', 'default': '0', 'note': '[kk-tess-indirect] Off by default, on for Enshrouded. 1: when the GPU itself sets how much tessellated ground to draw, the driver no longer runs that work up to 64 times too often and past the end of its buffers, which stopped Enshrouded on a Mac. Log line [kk-tess-indirect] on.'}
OVERLAY["env.MADEIRA_D3D12_INDIRECT_EXPAND"] = {"category": "Direct3D 12", "title": "D3D12: draw commands that also change buffers", "kind": "bool", "default": "0",
    "note": "Off by default. 1: ExecuteIndirect calls whose records change a buffer view or constants before the draw are drawn from the records the CPU wrote, instead of being skipped. Written for Teardown (its world was missing in DirectX 12). A game that changes its records after recording would draw old ones."}
OVERLAY["env.MADEIRA_D3D12_UAV_CLEAR_RANGES"] = {"category": "Direct3D 12", "title": "D3D12: clear only the part of a texture the game names", "kind": "bool", "default": "0",
    "note": "Off by default. 1: ClearUnorderedAccessView on a texture clears only the rectangles it is given and only the depth slices of its view. Off: the whole mip level is cleared. Log lines [uav3d] and [uav-clear]."}
OVERLAY["env.MADEIRA_WORKSHOP_KEEP_OLD"] = {"category": "App & front end", "title": "Workshop: keep the old version until the update is complete", "kind": "bool", "default": "1",
    "note": "On by default. The new version of a Workshop item is downloaded beside the old one, which needs room for both for a moment. 0: the old version is deleted first."}
OVERLAY["env.MADEIRA_DIRCACHE_EXACT"] = {"category": "Wine core (ntdll)", "title": "Two folders whose names differ only in capitals", "kind": "bool", "default": "1",
    "note": "(dircache-exact-name) When a game folder holds both Data and data, the one the game asked for is opened. 0 = the old code: the first one found, so files in the other were reported missing."}
OVERLAY["env.MADEIRA_AUDIO_OWN_STREAMS"] = {"category": "Audio", "title": "Sound: a program that closes ends only its own sound", "kind": "bool", "default": "1",
    "note": "On by default. All programs of a session share one sound output. 1: when a launcher or helper closes, only its own sound ends. 0: the sound of every program ends, as before. Log line [ios-astream] own-streams."}
OVERLAY["env.MADEIRA_MIDI"] = {"category": "Audio", "title": "MIDI music", "kind": "bool", "default": "1",
    "note": "On by default. Many older games play their music as MIDI; Madeira plays it with a built-in synthesizer, which takes about 12 MB of memory while a game has MIDI open and nothing otherwise. 0: Windows programs see no MIDI device and that music is silent, as before. Read when the game starts. Log lines [midi]."}
OVERLAY["env.MADEIRA_MIDI_SOUNDFONT"] = {"category": "Audio", "title": "MIDI music: sound bank", "kind": "text", "default": "",
    "note": "The .sf2 file MIDI music is played with: a name in Madeira's SoundFonts folder (Files > Madeira > SoundFonts). Empty: the first .sf2 in that folder, else the built-in bank. A bank takes about twice its file size in memory; over 64 MB it is not used."}
OVERLAY["env.MADEIRA_AUDIO_MIX_EXACT"] = {"category": "Audio", "title": "Sound: full output format and exact speed", "kind": "bool", "default": "1",
    "note": "On by default. 1: the output is always stereo and at least 44.1 kHz, and sound at another rate plays at its exact speed. 0: the output copies the format of the first program that opened sound (a mono launcher takes away every later game's right channel), as before."}
OVERLAY["env.MADEIRA_WOW_STACK_OVERFLOW"] = {"category": "Exceptions & threads", "title": "32-bit programs: running out of stack is reported as on Windows", "kind": "bool", "default": "1",
    "note": "(wow-stack-overflow) A 32-bit program that runs out of stack gets the stack overflow error it can handle. 0 = the old code: it got a guard page error, which such programs do not expect."}
OVERLAY["env.MADEIRA_DECOMMIT_GUARD"] = {"category": "Memory & JIT pool", "title": "Safe MEM_DECOMMIT edges", "kind": "bool", "default": "1",
    "note": "Default on. A MEM_DECOMMIT of a whole block that is not a multiple of 16 KB, of a page made PAGE_NOACCESS, or over never-committed pages next to a code copy no longer ends the thread or the app. 0 = the old code."}
OVERLAY["env.MADEIRA_THIN_RESERVE_LIVE"] = {"category": "Memory & JIT pool", "title": "Count thin reservations by what is in use", "kind": "bool", "default": "1",
    "note": "Default on. Thin 64 MB heads for 1-2 GB reservations start once 8 GB of them are reserved at the same time. 0 = the old lifetime count, which turned them on after the ninth level load even when the space was free."}
OVERLAY["env.MADEIRA_LAZY_PH_SPLIT"] = {"category": "Memory & JIT pool", "title": "Split big placeholders at 16 MB steps", "kind": "bool", "default": "1",
    "note": "Default on. A 64 MB to 1 GB address placeholder can be split at a multiple of 16 MB (ring buffers mapped twice). 0 = the old code, which refused that split."}
OVERLAY["env.MADEIRA_PLACE_PROOF_KEEP"] = {"category": "Memory & JIT pool", "title": "Remember a full address space", "kind": "bool", "default": "0",
    "note": "1: when no gap was large enough for a big memory reserve, that answer stays valid for 8 seconds even when the game frees memory in between, unless a freed piece opened a larger gap. Off: every such reserve searches the whole address space again (about 0.3 s each when it is full). On by itself for BeamNG.drive."}
OVERLAY["env.MADEIRA_LAZY_PH_NOTIFY"] = {"category": "Memory & JIT pool", "title": "Keep code beside a big placeholder", "kind": "bool", "default": "0",
    "note": "Default off, on for BeamNG.drive. A web view (Chromium) keeps big address placeholders of which Madeira reserves only the first 16 MB. 1 = joining their pieces no longer tells the emulator that the whole range was freed, which made it refuse a game's own live code there (AV EXEC on a valid page). 0 = the old report."}
OVERLAY["env.MADEIRA_EC_VMETA_QUIET_BLOCKS"] = {"category": "x86 emulation (FEX)", "title": "Trust the game's own memory-order list everywhere", "kind": "bool", "default": "0",
    "note": "Default off, on for BeamNG.drive. Many Windows programs carry a list of the few memory accesses that need strict x86 order. 1 = a piece of code the list covers, with none of those accesses in it, runs without the strict order, and MADEIRA_EC_VMETA_LOAD_FENCE is on with it. 0 = the old rule: such code kept the strict order on every access, which is slower."}
OVERLAY["env.MADEIRA_STEER_OWNER"] = {"category": "Memory & JIT pool", "title": "Keep big reservations until the program ends", "kind": "bool", "default": "1",
    "note": "Default on. When address space runs low, a big reservation is released only if the program that made it has ended. 0 = the old rule, which went by the thread that made it and could take memory a running game still used."}
OVERLAY["env.MADEIRA_DEEP_UNWIND"] = {"category": "Exceptions & threads", "title": "A caught stack overflow does not end the program", "kind": "bool", "default": "1",
    "note": "(deep-unwind) The search for the code that handles an error goes as deep as the stack. 0 = the old code: it gave up after 65536 calls, so a program that catches its own endless recursion was ended."}
OVERLAY["env.MADEIRA_MONO_ALIAS_REPUBLISH"] = {"category": "Memory & JIT pool", "title": "Find reused Mono code buffers", "kind": "bool", "default": "1",
    "note": "Default on. A Mono code buffer allocated again at the address of a freed one is entered as live in the table FEX uses for code writes. 0 = the old code, which left such an entry dead."}
OVERLAY["env.MADEIRA_POOL_ANON_RETURN"] = {"category": "Memory & JIT pool", "title": "Give freed code memory back at once", "kind": "bool", "default": "0",
    "note": "Default off. 1 = executable memory a program frees returns its JIT pool range at once instead of when the program ends. For programs that keep making and freeing code (Mono, .NET, script engines) and end with [jit-pool] EXHAUSTED."}
OVERLAY["env.MADEIRA_CTX_REFRESH_64"] = {"category": "Wine core (ntdll)", "title": "Read 64-bit thread registers fresh", "kind": "bool", "default": "0",
    "note": "Default off. 1 = GetThreadContext on another 64-bit thread returns its registers now, not those of the first time it was stopped. For Unity and .NET games that crash or corrupt memory around garbage collection ([srv-suspend] counts climb in the log)."}
OVERLAY["env.MADEIRA_CONNECT_RETRY_FD"] = {"category": "Wine core (ntdll)", "title": "Safe second connect on a refused socket", "kind": "bool", "default": "1",
    "note": "Default on. When a program tries to connect again on a socket whose first try failed, the request follows the new kernel socket. 0 = the old code, whose server could read freed memory and close the app."}
OVERLAY["env.MADEIRA_QPC_TIGHT_SYNC"] = {"category": "Wine core (ntdll)", "title": "The game clock does not jump ahead when a thread is interrupted", "kind": "bool", "default": "1",
    "note": "(qpc-tight-sync) The fast game clock is compared with the system clock once a second. A comparison that was interrupted is made again. 0 = the old code: such a one moved the clock some milliseconds ahead for the rest of the game."}
OVERLAY["env.MADEIRA_SUBFLOOR_EXCL"] = {"category": "x86 emulation (FEX)", "title": "Atomic locks in low-address programs", "kind": "bool", "default": "1",
    "note": "Default on. Locks and counters inside a 64-bit program loaded below 4 GB (fixed base, for example old Delphi programs) are changed atomically. 0 = the old emulation, with which two threads could take the same lock."}
OVERLAY["env.MADEIRA_USER_LOCK_ABORT"] = {"category": "Windows, display & input", "title": "Free the window lock of a killed program", "kind": "bool", "default": "1",
    "note": "Default on. A thread ended while it holds the window lock all programs share releases it first. 0 = the old exit, after which the next window call of every program could wait for good."}
OVERLAY["env.MADEIRA_ALERT_KILL_WAKE"] = {"category": "Wine core (ntdll)", "title": "End sleeping threads of an ended program", "kind": "bool", "default": "0",
    "note": "Default off. 1 = when a program is ended, its threads asleep on a lock are woken and end too, so its memory is given back and a game that crashed on a worker thread is seen as over. For games that stay \"running\" with a black window after they quit or crash."}
OVERLAY["env.MADEIRA_FAST_EVENT_RELEASE"] = {"category": "Wine core (ntdll)", "title": "Release every waiter of a quick set and reset", "kind": "bool", "default": "0",
    "note": "Default off. 1 = with fastsync, SetEvent on a manual-reset event releases every thread waiting at that moment even when ResetEvent follows at once, as on Windows. For busy games that freeze or load for ever at random with fastsync on."}
OVERLAY["env.MADEIRA_SWAP_FREE_ALL"] = {"category": "Memory & JIT pool", "title": "Swap file: all freed memory is given back", "kind": "bool", "default": "1",
    "note": "(swap-placeholder-free) Only for games with a swap file (swap-mb). Memory that a game frees while it keeps the address is given back to the swap file. 0 = the old code: it was not, so the file could fill up and later memory counted against the limit again."}
OVERLAY["env.MADEIRA_CLASS_OWN_PROCESS"] = {"category": "Windows, display & input", "title": "Each program sees its own window classes", "kind": "bool", "default": "1",
    "note": "Default on. A program that asks for a window class gets its own registration, not that of the launcher that ran before it. 0 = the old search over the classes of every program."}
OVERLAY["env.MADEIRA_CREATE_SUSPENDED"] = {"category": "Wine core (ntdll)", "title": "Honour CREATE_SUSPENDED program starts", "kind": "bool", "default": "0",
    "note": "Default off. 1 = a program that a mod loader or script extender starts suspended waits until it is resumed, as on Windows, instead of running at once. For games whose mods or loader work only on some starts."}
OVERLAY["env.MADEIRA_DEAD_WINDOW_LAYER"] = {"category": "Windows, display & input", "title": "Remove windows of ended programs", "kind": "bool", "default": "1",
    "note": "Default on. The picture of a window goes away when its program ends, crashes or is killed with the window open. 0 = the old way, which left it on the screen until the app closed."}
OVERLAY["env.MADEIRA_SERVER_DIR_REPAIR"] = {"category": "Wine core (ntdll)", "title": "Repair the server folder's permissions", "kind": "bool", "default": "1",
    "note": "Default on. After a move to a new phone or a restored backup, Wine's server folder can come back readable by others and the server then refused to start, so no game opened. It is set right at start. 0 = refuse, as before."}
OVERLAY["env.MADEIRA_FEX_APPEND_HINT"] = {"category": "x86 emulation (FEX)", "title": "Faster translation of code with many jumps", "kind": "bool", "default": "0",
    "note": "Default off. 1 = while translating, a new block is added right after the last one instead of walking the whole list to find the end. Same translated code, less time on long functions full of jumps (browser engines, big scripts)."}
OVERLAY["env.MADEIRA_FEX_SUSPEND_TCM"] = {"category": "x86 emulation (FEX)", "title": "FEX (32-bit): count the memory-call lock before a pause", "kind": "bool", "default": "0",
    "note": "Default off. Only with env.MADEIRA_SUSPEND_LOCK_SAFE = 1 and real suspend. 1 = a 32-bit thread is not paused in the middle of a memory call, where it would hold a lock every other thread needs."}
OVERLAY["env.MADEIRA_FEX_THREADLIST_LOCK"] = {"category": "x86 emulation (FEX)", "title": "Lock the thread list for code changes", "kind": "bool", "default": "0",
    "note": "Default off. 1 = a 64-bit thread starts and ends under the lock that code invalidation holds while it walks the thread list. For games that crash at random when threads end (end of a loading screen) in xtajit64. Threads then wait for a running compile."}
OVERLAY["env.MADEIRA_MOUSE_POINTER_OWN"] = {"category": "Windows, display & input", "title": "Mouse as touch pointer: each program decides for itself", "kind": "bool", "default": "1",
    "note": "(mouse-pointer-own) A program can ask for its mouse as pointer messages. That now counts for that program only. 0 = the old code: the first program (a launcher) decided for all, so a game got messages it did not ask for or was refused the ones it needs."}
OVERLAY["env.MADEIRA_D3D12_INITIAL_PSO"] = {"category": "Direct3D 12", "title": "Command lists start with the pipeline state they are given", "kind": "bool", "default": "1",
    "note": "(d3d12-initial-pso) The pipeline state a game passes to Reset or CreateCommandList is used; it was ignored, so draws before the first SetPipelineState were skipped. 0 = ignored, as before."}
OVERLAY["env.MADEIRA_D3D12_FOOTPRINT_SIZE"] = {"category": "Direct3D 12", "title": "Upload sizes as Direct3D 12 reports them", "kind": "bool", "default": "1",
    "note": "(d3d12-footprint-size) GetCopyableFootprints leaves the padding of the last row out of the total, as Direct3D 12 does. With it counted, Microsoft's UpdateSubresources helper found some upload buffers too small and copied nothing. 0 = counted, as before."}
OVERLAY["env.MADEIRA_D3D12_EMPTY_SCISSOR"] = {"category": "Direct3D 12", "title": "Nothing is drawn through an empty clip rectangle", "kind": "bool", "default": "1",
    "note": "(d3d12-empty-scissor) A draw whose scissor rectangle is empty or outside the picture is dropped, as Direct3D 12 does. It used the rectangle before it, so clipped menu parts could appear over the picture. 0 = as before."}
OVERLAY["env.MADEIRA_D3D12_APPEND_ALIGN"] = {"category": "Direct3D 12", "title": "Small vertex elements packed as Direct3D 12 packs them", "kind": "bool", "default": "1",
    "note": "(d3d12-append-align) A 1 or 2 byte vertex element placed after another one starts on its own size, not always on 4 bytes. Shader Model 6 games only; older shaders already did this. 0 = always 4, as before."}
OVERLAY["env.MADEIRA_WOW_HOOK_CHAIN"] = {"category": "Windows, display & input", "title": "32-bit programs: keyboard and mouse hooks of two programs at once", "kind": "bool", "default": "1",
    "note": "(wow-ll-hook-chain) When a 32-bit program watches all keys or the mouse, another program that does the same still gets the events. 0 = the old code: the first one (an overlay, a hotkey tool) got nothing any more."}
OVERLAY["env.MADEIRA_DINPUT_PAD_GUIDS"] = {"category": "Controllers", "title": "DirectInput: open the controller by its general name", "kind": "bool", "default": "1",
    "note": "(dinput-pad-guids) An older game that opens the first joystick, or a joystick by its model, gets the controller. 0 = the old code: only the exact device name from the list worked, so such a game saw a controller and then failed to open it."}
OVERLAY["env.MADEIRA_D3D12_CACHE_KEY_SETTINGS"] = {"category": "Direct3D 12", "title": "Shader settings get their own shader cache", "kind": "bool", "default": "1",
    "note": "(shader-cache-key) dxil-dual-source, env.MADEIRA_MSC_403, env.MADEIRA_D3D12_DXBC_SLOTS = 1 and ags-rewrite = 0 use a shader cache of their own, so turning one on after a run takes effect. Games without them keep their cache. 0 = as before."}
OVERLAY["env.MADEIRA_D3D12_DEVICE_FREE"] = {"category": "Direct3D 12", "title": "Closing a Direct3D 12 device frees all of its memory", "kind": "bool", "default": "0",
    "note": "(d3d12-device-free) 1 = when a game closes its device (back to menu, graphics settings) the heaps, argument buffers and residency set it still held are released. 0 = part of that memory stays until the game ends, as before."}
OVERLAY["env.MADEIRA_LOG_OUTBOX_SWITCH_OFF"] = {"category": "Logs and reports", "title": "Turning off Send crash reports also deletes waiting logs", "kind": "bool", "default": "1",
    "note": "(outbox-switch-off) With Settings > Logs > Send crash reports off, logs that were saved to send by themselves are deleted instead of sent. Reports the player sent with a tap still go. 0 = waiting logs are still sent, as before."}
OVERLAY["env.MADEIRA_STORE_UPDATE_KEEP"] = {"category": "App & front end", "title": "itch.io and Game Jolt updates keep saves and mods", "kind": "bool", "default": "1",
    "note": "(store-update-keep) An update replaces the game's files but brings along what the player has in its folder: saves, settings, mods. Two games with the same title get a folder each. 0 = the whole folder is replaced, as before."}
OVERLAY["env.MADEIRA_PAUSE_SCAN"] = {"category": "Windows, display & input", "title": "Pause on a keyboard is Pause", "kind": "bool", "default": "1",
    "note": "(pause-key-scan) The Pause key of a hardware keyboard reaches a game as Pause. 0 = the old code: a game that reads keys by position saw the right Ctrl key."}
OVERLAY["env.MADEIRA_STEAM_DOWNLOAD_SAFE"] = {"category": "Steam & Dock", "title": "Safer Steam downloads", "kind": "bool", "default": "1",
    "note": "(steam-download-safe) A download without enough space leaves the installed game as it was. A file deleted during a stopped download is fetched again, a game stays in its folder when Steam renames it, and unfinished files no longer count as space in use. 0 = as before."}
OVERLAY["env.MADEIRA_STORE_LIST_CALM"] = {"category": "App & front end", "title": "Smooth Store list during Steam downloads", "kind": "bool", "default": "1",
    "note": "(store-list-calm) The Store list no longer filters and sorts every game again with each step of a Steam download. 0 = as before."}
OVERLAY["env.MADEIRA_STEAM_LOGON_END"] = {"category": "Steam & Dock", "title": "A stopped Steam sign-in stays stopped", "kind": "bool", "default": "1",
    "note": "(steam-logon-end) Signing out while Madeira still connects to Steam ends that connection, so the old account does not come back beside the next one. When Steam closes the connection early, another server is tried at once. 0 = as before."}
OVERLAY["env.MADEIRA_STEAM_LIBRARY_COMPLETE"] = {"category": "Steam & Dock", "title": "The Steam library shows all games, and only owned ones", "kind": "bool", "default": "1",
    "note": "(steam-library-complete) When Steam's answer comes only in part, the library stays as it was instead of losing games and DLC. Games from a free weekend that is over are not listed. What an account owns is asked again after switching accounts. 0 = as before."}
OVERLAY["env.MADEIRA_STEAM_PRIVATE_BETA_TEXT"] = {"category": "Steam & Dock", "title": "Steam betas with a password download", "kind": "bool", "default": "1",
    "note": "(steam-private-beta) Reads the list of a protected beta's files the way Steam sends it. 0 = as before: the download stops with 'needs a beta code' even with the right code."}
OVERLAY["env.MADEIRA_STEAM_WORKSHOP_DEPOT"] = {"category": "Steam & Dock", "title": "Workshop items of games with a separate Workshop depot", "kind": "bool", "default": "1",
    "note": "(steam-workshop-depot) Some games keep their Workshop items under another number than the game's own. Madeira asks Steam which one. 0 = always the game's own number, as before; those items then fail to download."}
OVERLAY["env.MADEIRA_STEAM_SHARED_DEPOT_RETRY"] = {"category": "Steam & Dock", "title": "Steam games with a refused shared part download", "kind": "bool", "default": "1",
    "note": "(steam-shared-depot-retry) Some games, such as BioShock: Legacy Edition, include a small part that belongs to another Steam app. When Steam refuses it under that app, Madeira asks again as the game. 0 = as before: the whole download stops with HTTP 401."}
OVERLAY["env.MADEIRA_STEAM_SHARED_DEPOT_SKIP"] = {"category": "Steam & Dock", "title": "Steam games install without a tiny refused part", "kind": "bool", "default": "1",
    "note": "(steam-shared-depot-skip) When Steam refuses a small part that belongs to another Steam app both ways, as with some BioShock and Mafia games, Madeira installs the game without it. A part known to be larger than 1 MB still stops the download. 0 = as before: the whole download stops with HTTP 401."}
OVERLAY["env.MADEIRA_STEAM_LICENSED_LANGUAGE"] = {"category": "Steam & Dock", "title": "Steam games sold for certain languages only", "kind": "bool", "default": "1",
    "note": "(steam-licensed-language) Some copies include only certain languages. When Steam refuses every file of the chosen language, Madeira downloads the game in a language the copy includes. 0 = as before: the game installs without language files, and Black Ops II stops with a font error."}
OVERLAY["env.MADEIRA_STEAM_LICENSED_SIZE"] = {"category": "Steam & Dock", "title": "Steam sizes count your copy's files only", "kind": "bool", "default": "1",
    "note": "(steam-licensed-size) Some games are sold in one set of files per region, and the download and installed sizes added them all up. They now leave out the files your licenses do not include. Takes effect at the next library refresh. 0 = as before."}
OVERLAY["env.MADEIRA_STEAM_NET_DROP"] = {"category": "Steam & Dock", "title": "Steam downloads wait for a lost network", "kind": "bool", "default": "1",
    "note": "(steam-net-drop) When Wi-Fi or mobile data goes away, a running download waits up to two minutes for it and then goes on. 0 = as before: it fails after about four seconds."}
OVERLAY["env.MADEIRA_STEAM_CM_LIST_CACHE"] = {"category": "Steam & Dock", "title": "Steam connects when its server list cannot be loaded", "kind": "bool", "default": "1",
    "note": "(steam-cm-list-cache) When the page with Steam's server addresses does not answer, Madeira uses the addresses it got last time. 0 = as before: the connection fails."}
OVERLAY["env.MADEIRA_STEAM_REMOVE_DROPPED"] = {"category": "Steam & Dock", "title": "Steam updates remove files the new version dropped", "kind": "bool", "default": "1",
    "note": "(steam-download-safe) Only files that still are exactly as the old version installed them. Mods, saves and changed files stay. 0 = old files stay, as before."}
OVERLAY["env.MADEIRA_STEAM_KEEP_OWNER_RECORD"] = {"category": "Steam & Dock", "title": "A Steam game's install record is not changed by its add-on game", "kind": "bool", "default": "0",
    "note": "(steam-download-safe) 1 = installing a game that shares files with another installed game leaves that game's build and beta record alone. Off: no run has shown yet that Steam's client accepts it."}
OVERLAY["env.MADEIRA_SIGN_IN_LOCKED"] = {"category": "App & front end", "title": "Store sign-ins work while the device is locked", "kind": "bool", "default": "1",
    "note": "(sign-in-locked) A download queue signs in again and renews its Steam, Epic or GOG sign-in with the screen locked, and one lost request does not end a Steam sign-in. 0 = as before."}
OVERLAY["env.MADEIRA_CRYPT32_KEEP"] = {"category": "Wine libraries", "title": "Certificates keep working after another program unloads the library", "kind": "bool", "default": "1",
    "note": "(crypt32-unload) A program that unloads crypt32.dll no longer switches certificate files off for the other programs. 0 = the old code: a launcher could then fail to open its certificate."}
OVERLAY["env.MADEIRA_STEAM_CLOUD_RECORD"] = {"category": "Steam & Dock", "title": "Steam Cloud keeps each account's saves apart", "kind": "bool", "default": "1",
    "note": "(steam-cloud-record) Signing in to another Steam account starts from that account's own sync record. A save from the cloud is not put in place while the game runs. A save changed here goes up again after it was deleted in the cloud. 0 = as before."}
OVERLAY["env.MADEIRA_XBOX_CLOUD_SAVES"] = {"category": "App & front end", "title": "Xbox games use their Xbox cloud saves", "kind": "bool", "default": "1",
    "note": "(xbox-saves) A game's saves come down from Xbox when it starts, and go up only after all of them came down. 0 = saves stay on this device, nothing goes down or up."}
OVERLAY["env.MADEIRA_XBOX_SAVES_SAFE"] = {"category": "App & front end", "title": "Xbox saves are written and synced whole", "kind": "bool", "default": "1",
    "note": "(xbox-saves-safe) A full disk or an app that iOS ends keeps the save from before. A save comes down from Xbox with all its files or not at all, a deleted save stays deleted, each Xbox account has its own saves, and nothing goes up while Xbox's list can't be read. 0 = as before."}
OVERLAY["env.MADEIRA_XBOX_DOWNLOAD_SAFE"] = {"category": "App & front end", "title": "Safer Xbox downloads", "kind": "bool", "default": "1",
    "note": "(xbox-downloads) A stopped Xbox download goes on with the files that are missing, a full disk gives a message at once (also when it fills up later, or at Play), Pause and Cancel work while a download is being prepared, and it pauses properly when Madeira goes to the background. 0 = as before."}
OVERLAY["env.MADEIRA_XBOX_LAUNCH_SAFE"] = {"category": "App & front end", "title": "Xbox games lock and unlock cleanly", "kind": "bool", "default": "1",
    "note": "(xbox-launch-safe) A game unlocked for a start that never came is locked again before the next start, a start that waited long for JIT unlocks its game again, and this device's Xbox sign-in is renewed before it runs out. 0 = as before."}
OVERLAY["env.MADEIRA_XBOX_WINE_IOS"] = {"category": "App & front end", "title": "Xbox games always start on Wine iOS", "kind": "bool", "default": "1",
    "note": "(xbox-wine-ios) Wine Linux was offered for Xbox games but got the program still locked. 0 = as before."}
OVERLAY["env.MADEIRA_XBOX_LIBRARY_WHOLE"] = {"category": "App & front end", "title": "The Xbox library keeps its games when Xbox answers only in part", "kind": "bool", "default": "1",
    "note": "(xbox-library-whole) A part of the list that fails is asked for again, and if it still fails the games known from last time stay. A refresh that was running at a sign-out does not bring the old account's games back. 0 = as before."}
OVERLAY["env.MADEIRA_XBOX_SERVICE_RP"] = {"category": "App & front end", "title": "Xbox games: sign-in token made for PlayFab and Minecraft", "kind": "bool", "default": "1",
    "note": "(xbox-playfab-token) on (default): when an Xbox app game asks for a sign-in token for PlayFab (playfabapi.com) or Minecraft's service (api.minecraftservices.com), the token is made for that service, which accepts no other. 0: the plain Xbox token, as before."}
OVERLAY["env.MADEIRA_XBOX_MP_RP_SLASH"] = {"category": "App & front end", "title": "Xbox store token: try mp.microsoft.com/ if licensing is refused", "kind": "bool", "default": "1",
    "note": "(xbox-mp-rp-slash, changed in 237 by adventures-xbox-8) The Xbox library asks for its collections token at http://licensing.xboxlive.com first; only if that is refused does it try http://mp.microsoft.com/. 0 = no second try."}
OVERLAY["env.MADEIRA_XBOX_INIT_BACKGROUND"] = {"category": "App & front end", "title": "Xbox start-up off the main thread", "kind": "bool", "default": "1",
    "note": "(xbox-init-background) Xbox's start-up runs in the background at launch, so it can't hold up the first screen (235: one launch killed by iOS's watchdog while waiting in it). A sign-in, refresh or Play tapped first waits for it. 0 = on the main thread, as in 235."}
OVERLAY["env.MADEIRA_STORE_DOWNLOAD_SAFE"] = {"category": "App & front end", "title": "Safer store downloads", "kind": "bool", "default": "1",
    "note": "(store-download-safe) Cancel never deletes a folder that was there before the download. A half-finished update is not started. Updates keep files the player changed. A paused itch.io download goes on from where it stopped. 0 = as before."}
OVERLAY["env.MADEIRA_GOG_DOWNLOAD_SAFE"] = {"category": "App & front end", "title": "Safer GOG downloads", "kind": "bool", "default": "1",
    "note": "(gog-download-safe) A download resumed while it was still pausing goes on. A cancelled one does not come back after a game. A half-finished update is not started, also after Cancel, and leaves no files of a withdrawn build. 0 = as before."}
OVERLAY["env.MADEIRA_ITCH_DOWNLOAD_SAFE"] = {"category": "App & front end", "title": "Safer itch.io and Game Jolt downloads", "kind": "bool", "default": "1",
    "note": "(itch-download-safe) A download resumed while it was still pausing goes on. What is already downloaded counts as space, and a pause while unpacking does not download it again. Games added by link stay in the list when Madeira starts offline. 0 = as before."}
OVERLAY["env.MADEIRA_EA_DOWNLOAD_SAFE"] = {"category": "App & front end", "title": "Safer EA downloads", "kind": "bool", "default": "1",
    "note": "(ea-download-safe) A half-finished update is not started, also after Cancel or when Madeira was closed, and leaves no files of a withdrawn build. A cancelled download does not come back after a game. 0 = as before."}
OVERLAY["env.MADEIRA_MOVE_KEEP_SETTINGS"] = {"category": "App & front end", "title": "Moved and updated games keep their settings", "kind": "bool", "default": "1",
    "note": "(move-keep-settings) A game that is moved to another drive, or whose program has another path after an update, keeps its own config and switches. A move that was cut off can be done again, and an Unreal game moves as a whole. 0 = as before."}
OVERLAY["env.MADEIRA_GAME_PAGE_CURRENT"] = {"category": "App & front end", "title": "An open game page follows changes made elsewhere", "kind": "bool", "default": "1",
    "note": "(game-page-current) A shared setup, Reset All, a finished update or a removal while a game's page is open is no longer undone when the page closes, and Play works again after a start that was held. 0 = as before."}
OVERLAY["env.MADEIRA_START_STOP_CLEAN"] = {"category": "App & front end", "title": "Stop, a second Play and a failed start end cleanly", "kind": "bool", "default": "1",
    "note": "(start-stop-clean) Stop on the starting screen really stops the start, two starts at once are held, a Home Screen shortcut does not start a half-updated game, and after a failed JIT start Play works again without reopening Madeira. 0 = as before."}
OVERLAY["env.MADEIRA_TEB_SLOT_NONE"] = {"category": "Exceptions & threads", "title": "Games that start more than 1000 threads", "kind": "bool", "default": "1",
    "note": "(teb-slot-overflow) After 1020 threads in one run of the app, a new thread no longer takes the place of the first one. 0 = the old code: the first thread and all late ones could continue with the data of another thread after an error was handled."}
OVERLAY["env.MADEIRA_TOUCH_PAD_RELEASE"] = {"category": "Windows, display & input", "title": "Touch buttons, keys and the controller let go cleanly", "kind": "bool", "default": "1",
    "note": "(touch-pad-release) No button stays down when a menu opens or Madeira is left while it is held, a button held in the menu does not reach the game, and a finger on a touch button does not count as a second finger on the game. 0 = as before."}
OVERLAY["env.MADEIRA_SETUP_SHARE_WHOLE"] = {"category": "App & front end", "title": "Shared setups bring everything they hold", "kind": "bool", "default": "1",
    "note": "(setup-share-whole) A shared setup also brings its .cfg and .xml settings files and the graphics card choice, keeps a copy of the settings file it replaces, and a settings file with mixed line ends is written back as it was. 0 = as before."}
OVERLAY["env.MADEIRA_HELP_SIGNING_TIDY"] = {"category": "App & front end", "title": "Get Help and signing tidy up after themselves", "kind": "bool", "default": "1",
    "note": "(help-signing-privacy) Closing Get Help really stops the report from being sent, auto-fix knows which build a run had, and with the signing refresh off a sign-in file an installer left is deleted. 0 = as before."}
OVERLAY["env.MADEIRA_LAUNCH_LOGS"] = {"category": "Debugging / logs", "title": "Read the last session's log after the library shows", "kind": "bool", "default": "1",
    "note": "(launch-logs) The summary, the search for a fix and the zips for the team wait until the library is on screen, run one after the other at the lowest priority, and read each line with less work. 0 = as before."}
OVERLAY["env.MADEIRA_KEPT_LOG_RUN"] = {"category": "Debugging / logs", "title": "A log kept for later is always the game's own", "kind": "bool", "default": "1",
    "note": "(kept-log-run) When Madeira started once more between a game and the start that kept its log, the log sent later is taken from Documents/logs instead of being dropped. 0 = as before."}
OVERLAY["env.MADEIRA_APP_ODDS_236"] = {"category": "App & front end", "title": "Small repairs of build 236", "kind": "bool", "default": "1",
    "note": "(app-odds-236) A real-suspend line in one game's config works (Persona 3 Reload, Graveyard Keeper), achievements earned offline survive a change of Steam client, a game in a folder with letters like é starts with services, and the frame rate line of one game's config counts. 0 = as before."}
OVERLAY["env.MADEIRA_AUDIO_PCM_ALL"] = {"category": "Audio", "title": "Sound in 8-bit and 24-bit form is played", "kind": "bool", "default": "1",
    "note": "(audio-pcm-8-24) Older games that play 8-bit sounds, and programs with packed 24-bit sound, are heard. 0 = the old code: that sound was accepted and stayed silent."}
OVERLAY["env.MADEIRA_SAVE_BACKUP_DEEP"] = {"category": "App & front end", "title": "Back up saves: folders named Steam, Logs or Cache inside a game's own", "kind": "bool", "default": "1",
    "note": "(save-backup-deep) Back up saves takes everything in Documents and Saved Games, and leaves out only cache folders in AppData. A game that saves in a folder named Steam, such as Remnant II, was missing from the backup. 0 = as before."}
OVERLAY["env.MADEIRA_STEAM_SHARED_FOLDER"] = {"category": "Steam & Dock", "title": "Uninstalling a Steam game keeps a folder another game uses", "kind": "bool", "default": "1",
    "note": "(steam-shared-folder) Two Steam games can have the same folder name. Uninstalling one, or cancelling its install, no longer deletes the files of the other. 0 = the folder goes, as before."}
OVERLAY["env.MADEIRA_STEAM_QUEUE_RETURN"] = {"category": "Steam & Dock", "title": "Steam downloads go on after the background or a game", "kind": "bool", "default": "1",
    "note": "(steam-queue-return) A download goes on when Madeira is opened again just after it was paused, one that was paused or cancelled by hand stays that way, and the library and downloads work again after a game in which Upload saves could not finish. 0 = as before."}
OVERLAY["env.MADEIRA_STEAM_OWNER_RECORD"] = {"category": "Steam & Dock", "title": "Uninstalling a Steam game keeps the shared parts another game needs", "kind": "bool", "default": "1",
    "note": "(steam-owner-record) Two games that share Steamworks Common Redistributables, or a game and its expansion, share a Steam record. Uninstalling one no longer removes that record while the other needs it; the other then would not start. 0 = as before."}
OVERLAY["env.MADEIRA_STEAM_CLOUD_PROBLEM"] = {"category": "Steam & Dock", "title": "Play asks when a Steam Cloud save did not come down", "kind": "bool", "default": "1",
    "note": "(steam-cloud-problem) When one save could not be downloaded and another was uploaded in the same sync, Play started on the older save without a word. 0 = as before."}
OVERLAY["env.MADEIRA_WORKSHOP_BROWSE_ORDER"] = {"category": "Steam & Dock", "title": "Workshop: Browse shows only the list that was chosen last", "kind": "bool", "default": "1",
    "note": "(workshop-browse-order) A new choice under Show while the first list still loaded mixed both lists. 0 = as before."}
OVERLAY["env.MADEIRA_MOVE_WORKSHOP"] = {"category": "App & front end", "title": "Move to takes a Steam game's Workshop items along", "kind": "bool", "default": "1",
    "note": "(move-workshop) The items stayed on the old drive, where neither the game nor Madeira looks for them. 0 = they stay behind, as before."}
OVERLAY["env.MADEIRA_MOVE_SAFE"] = {"category": "App & front end", "title": "Move to takes only the game's own folder, whole, and holds Play meanwhile", "kind": "bool", "default": "1",
    "note": "(move-safe) Moving a program from a shared folder (Steam's own, Games, Downloads) took everything in it along; empty folders and file dates were lost; a game could be started while its files moved. 0 = as before."}
OVERLAY["env.MADEIRA_DRIVE_CHOICE_KEPT"] = {"category": "App & front end", "title": "External drives: a change in Settings outlives a slow drive", "kind": "bool", "default": "1",
    "note": "(drive-choice-kept) A drive that was still opening wrote the old settings back: the place for Steam games changed back and a removed drive returned. 0 = as before."}
OVERLAY["env.MADEIRA_EXTERNAL_SCAN_GAMES"] = {"category": "App & front end", "title": "External drives: Find games lists games named like a helper", "kind": "bool", "default": "1",
    "note": "(external-scan-games) Programs that start with Crash (Crash Bandicoot) and games in a folder called Windows were left out. 0 = as before."}
OVERLAY["env.MADEIRA_STORE_PAD_POPUPS"] = {"category": "App & front end", "title": "Controller: the stores' questions keep the page behind them still", "kind": "bool", "default": "1",
    "note": "(store-pad-popups) With a controller, A and B reached the page behind a store's sign-out, uninstall, cancel and error questions, and the Xbox game sheet. 0 = as before."}
OVERLAY["env.MADEIRA_STORE_COVER_KEPT"] = {"category": "App & front end", "title": "A cover you pick is not replaced by the store's", "kind": "bool", "default": "1",
    "note": "(store-cover-kept) A cover picked by hand while a store's cover was still loading was written over. 0 = as before."}
OVERLAY["env.MADEIRA_STORAGE_ALL_STORES"] = {"category": "App & front end", "title": "Storage page: Xbox and Game Jolt are guarded like the other stores", "kind": "bool", "default": "1",
    "note": "(storage-all-stores) Temporary files could be cleared under a running Game Jolt or Xbox download, and deleting a program added by hand could delete the store game around it. 0 = as before."}
OVERLAY["env.MADEIRA_MOVE_STORE_GUARD"] = {"category": "App & front end", "title": "No Move to for Epic, GOG, itch.io, EA, Xbox and Game Jolt games", "kind": "bool", "default": "1",
    "note": "(move-store-games) The store keeps its own note of where a game is. Move to did not change it, so a moved game showed as not installed. 0 = Move to is offered, as before."}
OVERLAY["env.MADEIRA_MODS_PLAN_FIRST"] = {"category": "App & front end", "title": "Mods: write down the originals before they move", "kind": "bool", "default": "1",
    "note": "(mods-plan-first) Turning a mod on first notes where each of the game's own files goes. If Madeira is closed in the middle, the Mods page puts them back; before, they were lost to it. 0 = noted after the last file, as before."}
OVERLAY["env.MADEIRA_AUDIO_VOLUME"] = {"category": "Audio", "title": "Volume and mute set by a game are heard", "kind": "bool", "default": "1",
    "note": "(audio-volume) A game that sets its volume or mute through Windows (also films and older games that use waveOut) is heard at that level. 0 = the old code: the setting was accepted and changed nothing."}
OVERLAY["env.MADEIRA_SHARED_LAYOUT_KEEP"] = {"category": "Windows, display & input", "title": "A game's touch buttons stay that game's", "kind": "bool", "default": "1",
    "note": "(shared-layout-keep) When Madeira was closed while a game with its own touch layout ran, that layout became the one for every new game. It is no longer written over the shared one. 0 = as before."}
OVERLAY["env.MADEIRA_EPIC_DOWNLOAD_SAFE"] = {"category": "App & front end", "title": "Safer Epic downloads", "kind": "bool", "default": "1",
    "note": "(epic-download-safe) A big file goes on where a pause stopped it instead of starting again; a download that Madeira paused for a game or in the background always goes on by itself, and one you paused or cancelled does not; an update that Madeira was closed in the middle of comes back as paused, so the half-updated game is not started; Repair removes files the current build no longer has. 0 = as before."}
OVERLAY["env.MADEIRA_EPIC_OFFLINE_5XX"] = {"category": "App & front end", "title": "Epic games: start offline when Epic's servers are down", "kind": "bool", "default": "1",
    "note": "(epic-offline-5xx) A game Epic marks as playable offline starts without a sign-in code when Epic's servers answer with an error of their own (HTTP 500 to 599), as it does without a connection. 0 = it does not start, as before."}
OVERLAY["env.MADEIRA_EPIC_SAVES_GONE"] = {"category": "App & front end", "title": "Epic cloud saves: ask when the saves on this device are gone", "kind": "bool", "default": "1",
    "note": "(epic-saves-gone) After a reset or reinstall an empty device counted as the newer side, so the cloud saves could not be brought back. Now the page asks, and the copy from the cloud can be chosen. 0 = as before."}
OVERLAY["env.MADEIRA_EARLY_CONFIG_LINES"] = {"category": "Memory & JIT pool", "title": "Settings read at the start of a launch follow the config lines", "kind": "bool", "default": "1",
    "note": "(early-config-lines) Seven switches (EXE_WINDOW_SHORT, EXE_WINDOW_CARVE, POOL_STRAY_KEEP, POOL_TOPUP, POOL_FIT, AUDIO_IO_MS, DRAG_PREMOVE_MS) were read before a config line could reach them, or only from one place. 0 = as before."}
OVERLAY["env.MADEIRA_D3D12_TYPED_BUF_CLEAR"] = {"category": "Direct3D 12", "title": "D3D12: clear typed buffers with all four values", "kind": "bool", "default": "0",
    "note": "Off by default. 1: ClearUnorderedAccessView on a typed buffer view writes each value into its own channel. Off: the first value is written everywhere. Written for The Last of Us Part I. Log line [typed-buf-clear]."}
OVERLAY["env.MADEIRA_AUDIO_QPC"] = {"category": "Audio", "title": "Sound position and game clock agree", "kind": "bool", "default": "1",
    "note": "(audio-clock-qpc) A game or player that compares the sound position with the clock gets both on the same clock. 0 = the old code: they were apart by all the time the phone had slept since it was started."}
OVERLAY["env.MADEIRA_NVAPI_NULL_GPU"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "NVIDIA: answer calls that name no GPU", "kind": "bool", "default": "0",
    "note": "Off by default. 1: NVIDIA driver questions asked without naming a GPU are answered for the first one, instead of refused. Written for The Last of Us Part I. Needs the NVIDIA switch. Log line [nvapi-null-gpu]."}
OVERLAY["env.MADEIRA_NVAPI_DEVICE_ID"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "NVIDIA: card id the driver reports", "kind": "text", "default": "",
    "note": "Hexadecimal, for example 2544 (GeForce RTX 3060). Empty: 0, as before."}
OVERLAY["env.MADEIRA_GS_INPUT_SIV"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "D3D11: let geometry shaders read the target and viewport index", "kind": "bool", "default": "0",
    "note": "Off by default from 235 (the maintainer's card; on only in its own games). A geometry shader that reads the render target or viewport index of its input works. 0: the game stops at such a shader. Log line [gs-siv]."}
OVERLAY["env.MADEIRA_SECTION_VIEW_GROW"] = {"category": "Wine libraries", "title": "Files: let a game map more than the file holds", "kind": "bool", "default": "0",
    "note": "Off by default. 1: a cache file a game maps at its full future size is extended to that size (it takes no space until written). Off: the map is refused. Written for Path of Exile 2. Log line [section-grow]."}
OVERLAY["env.MADEIRA_AUDIO_RESET_WAIT"] = {"category": "Audio", "title": "Sound starts clean after a stop", "kind": "bool", "default": "1",
    "note": "(audio-reset-race) When a game stops a sound just while it is mixed, the next one starts clean. 0 = the old code: now and then the last bit of sound repeated without end, or that sound stayed silent."}
OVERLAY["env.MADEIRA_SECTION_VIEW_CAP_GB"] = {"category": "Wine libraries", "title": "Files: largest such map, in GB", "kind": "int", "default": "16",
    "note": "1 to 48. Only used with MADEIRA_SECTION_VIEW_GROW = 1."}
OVERLAY["env.MADEIRA_HLSL_SAMPLER_PARAM"] = {"category": "Wine libraries", "title": "Shader compiler: a plain sampler fits a sampler2D parameter", "kind": "bool", "default": "1",
    "note": "(hlsl-sampler-param) On. 0: in HLSL compiled at run time, a function that wants a sampler2D (or 1D, 3D, CUBE) can't be called with a plain sampler, or the other way round.", "sources": ["wine/libs/vkd3d/libs/vkd3d-shader/hlsl.y"]}
OVERLAY["env.MADEIRA_GOG_XDD"] = {"category": "Wine libraries", "title": "GOG's xdd.dll: use Madeira's DirectDraw instead", "kind": "bool", "default": "",
    "note": "Unset: Heroes of Might and Magic 3 from GOG (Heroes3.exe) gets Madeira's ddraw.dll in place of the xdd.dll beside it, which ends the game at the start on every Wine. 1: any 32-bit game. 0: the game's own xdd.dll. Log line [gog-xdd]."}
OVERLAY["env.MADEIRA_HLSL_REVERSEBITS"] = {"category": "Wine libraries", "title": "Shader compiler: the reversebits function", "kind": "bool", "default": "1",
    "note": "(hlsl-reversebits) On (default): a shader that calls reversebits() compiles while the game runs. 0: it stops with \"Function reversebits is not defined\", as before (Funkin).", "sources": ["wine/libs/vkd3d/libs/vkd3d-shader/hlsl.y"]}
OVERLAY["env.MADEIRA_HLSL_VECTOR_TYPES"] = {"category": "Wine libraries", "title": "Shader compiler: keep signed and unsigned numbers apart", "kind": "bool", "default": "0",
    "note": "1: for shaders a game compiles while it runs, a signed and an unsigned conversion of the same value are no longer merged into one. Off by default."}
OVERLAY["env.MADEIRA_FEX_POOL_NULL"] = {"category": "x86 emulation (FEX)", "title": "FEX: cope with a full memory area", "kind": "bool", "default": "0",
    "note": "Off by default from 235 (the maintainer's card; on only in its own games). When FEX has no room for a new work buffer, idle buffers are freed and it tries again. If that fails, the block is not translated. 0: as before, FEX writes to an empty address. Log line [fex-pool-null]."}
OVERLAY["env.MADEIRA_ZERO_CONTEXT_KEEP"] = {"category": "Wine core (ntdll)", "title": "Keep running when a game resumes with an empty state", "kind": "bool", "default": "0",
    "note": "1: when a program resumes a thread with an empty program position and stack, the thread's own are kept, not address 0. Off by default, on in the list of F1 2020."}
OVERLAY["env.MADEIRA_FULL_PATH_MISSING"] = {"category": "Wine core (ntdll)", "title": "A library that is missing at its full path stays missing", "kind": "bool", "default": "0",
    "note": "(missing-dll-full-path) Off by default. 1 = when a game asks for a library by full path and the file is not there, it is told so, as on Windows, and takes its other way. Off: it gets the Windows library of the same name. For a game that starts the wrong graphics mode after such a question."}
OVERLAY["env.MADEIRA_MOVE_LOOP_WAKE"] = {"category": "Input", "title": "Windowed games: no freeze after a tap on the window frame", "kind": "bool", "default": "0",
    "note": "1: while a window is being moved or resized, its thread keeps reading taps and keys, so letting go is seen. Off by default."}
OVERLAY["env.MADEIRA_MZ_VIEW_CHECK"] = {"category": "Memory & JIT pool", "title": "Unity games: tell code memory from the file next to it", "kind": "bool", "default": "0",
    "note": "1: memory a Unity game makes for its code is no longer taken for the end of the file loaded just before it. Off by default, on in the lists of the games it was written for."}
OVERLAY["d3d12-heap-va-align"] = {"category": "Direct3D 12", "title": "Direct3D 12: start graphics memory where the game expects it", "kind": "int", "default": "0",
    "note": "1: large blocks of graphics memory start on a 64 KB boundary, as Direct3D 12 promises. 2: on the boundary the game asked for, at most 4 MB. Off by default, on in the lists of Clair Obscur: Expedition 33 and SILENT HILL f."}
OVERLAY["env.MADEIRA_POOL_CODE_FOREGROUND"] = {"category": "Memory & JIT pool", "title": "Keep code memory for the game, not its launcher", "kind": "bool", "default": "0",
    "note": "1: programs outside the game's folder, such as its launcher, get code buffers of at most 16 MB, and buffers the game gave back are kept for it for two minutes. Off by default, on in the lists of games that start through a Rockstar or Ubisoft launcher."}
OVERLAY["env.MADEIRA_GAME_FOLDER"] = {"category": "App & front end", "title": "", "kind": "text", "default": "",
    "note": "set by the app for one launch: the folder of the program being played; not a setting"}
OVERLAY["env.MADEIRA_DPI_OWN"] = {"category": "Windows, display & input", "title": "Screen scale setting: each program decides for itself", "kind": "bool", "default": "0",
    "note": "(dpi-awareness-own) Off by default. 1 = the way a program handles screen scaling counts for that program only, as on Windows. Off: the first program (a launcher) decides for all. For a game that is shown at the wrong size after its launcher, with another screen scale than 100 percent."}
OVERLAY["env.MADEIRA_FEX_ARENA_REAP"] = {"category": "Memory & JIT pool", "title": "Give back the memory a closed launcher window leaves behind", "kind": "int", "default": "0",
    "note": "1: when one of the game's programs ends, what it left in the emulator's own memory is released after three seconds. 2: only counted in the log. Off by default, on in the lists of games that start through a Rockstar or Ubisoft launcher."}
OVERLAY["env.MADEIRA_D3D12_ROOT_BUF_LEN"] = {"category": "Direct3D 12", "title": "Direct3D 12: draw objects whose shader reads a root buffer", "kind": "bool", "default": "0",
    "note": "(d3d12-dxbc-draw) Off by default. 1 = a draw or compute call whose older (DXBC) shader reads a buffer bound directly in the root signature is run. 0 = it is skipped, as before."}
OVERLAY["env.MADEIRA_D3D12_PLAIN_CUBE"] = {"category": "Direct3D 12", "title": "Direct3D 12: plain cube maps and 1D textures for older shaders", "kind": "bool", "default": "0",
    "note": "(d3d12-dxbc-draw) Off by default. 1 = an older (DXBC) shader that reads a cube map (reflections, sky) or a 1D texture gets the kind of view it declares. 0 = an array view, as before."}
OVERLAY["env.MADEIRA_D3D12_CLEAR_OWN_VALUES"] = {"category": "Direct3D 12", "title": "Direct3D 12: clears stay right after 32 different values", "kind": "bool", "default": "1",
    "note": "(d3d12-small-repairs) A command list makes its own buffer for a clear value the device has no room for. 0 = such a clear is dropped or gets a wrong value, as before."}
OVERLAY["env.MADEIRA_D3D12_MULTIWAIT_ONCE"] = {"category": "Direct3D 12", "title": "Direct3D 12: a wait for several fences signals once", "kind": "bool", "default": "1",
    "note": "(d3d12-small-repairs) A wait for any of several fences signals its event for the first one only, and a call without an event waits. 0 = as before: every fence signals, and a call without an event fails."}
OVERLAY["env.MADEIRA_D3D12_STEP_RATE_0"] = {"category": "Direct3D 12", "title": "Direct3D 12: per-instance data that never moves on", "kind": "bool", "default": "1",
    "note": "(d3d12-small-repairs) A per-instance vertex element with step rate 0 is the same for every instance. 0 = each instance reads the next one, as before."}
OVERLAY["env.MADEIRA_KK_REAL_FORMATS"] = {"category": "Vulkan routes", "title": "KosmicKrisp: only texture formats this GPU has", "kind": "bool", "default": "1", "note": "[kk-real-formats] On by default. On an A14 to A16 the driver said it had BC textures, so our decoder for them stayed off. 0: as before. Log line [kk-real-formats]."}
OVERLAY["env.MADEIRA_D3D12_RP_SLOTS"] = {"category": "Direct3D 12", "title": "Direct3D 12: render pass targets keep their slots", "kind": "bool", "default": "1",
    "note": "(d3d12-small-repairs) A render pass target without access leaves its slot empty. 0 = the targets after it move down one slot, as before."}
OVERLAY["env.MADEIRA_D3D12_CONST_CHUNK"] = {"category": "Direct3D 12", "title": "Direct3D 12: root constants stay next to their draw", "kind": "bool", "default": "1",
    "note": "(d3d12-small-repairs) The constants of a draw with an older (DXBC) shader are kept in the same block of memory as the rest of its data. 0 = as before: about 1 draw in 30 could read them from memory the GPU was not told about."}
OVERLAY["env.MADEIRA_RAW_MOUSE_LISTED"] = {"category": "Windows, display & input", "title": "List a mouse among the PC's devices", "kind": "bool", "default": "0",
    "note": "(raw-mouse-listed) 1 = a program that asks Windows for its raw input devices finds a mouse. Some Unreal games ignore clicks on objects in a level while there is none. On for FNaF Remake Maps. Unset or 0 = no mouse in the list, as before."}
OVERLAY["env.MADEIRA_UNREAL_CLICK_TRACE"] = {"category": "Debugging / logs", "title": "Log why FNaF Remake Maps ignores a click", "kind": "bool", "default": "0",
    "note": "(unreal-click-trace) 1 = at each tap or click the log says which of the game's own conditions for a click is not met. Log only; reads nothing in any other program. On for FNaF Remake Maps. Unset or 0 = off."}
OVERLAY["env.MADEIRA_TOUCH_CURSOR"] = {"category": "Windows, display & input", "title": "Show the game's cursor for touch (Relative)", "kind": "bool", "default": "1",
    "note": "(touch-cursor) In Relative pointer mode, while a game shows its cursor, the cursor is drawn for a finger too and a tap clicks there. 0 = no cursor for touch, as before."}
OVERLAY["env.MADEIRA_RAWINPUT_OWN"] = {"category": "Windows, display & input", "title": "Raw mouse and keyboard input per program", "kind": "bool", "default": "1",
    "note": "(rawinput-own-process) Each Windows program keeps its own raw input registrations and device list. 0 = all programs share one set, as before: a launcher could end the mouse and keyboard input of a game."}
OVERLAY["env.MADEIRA_WOW_STACK_ASKED"] = {"category": "Memory & JIT pool", "title": "32-bit games: threads take only the stack they ask for", "kind": "bool", "default": "0",
    "note": "(wow-stack-size) Off by default. 1 = a thread of a 32-bit game takes the address space it asks for (often 1 MB) and not 8 MB of the 2 GB. For a 32-bit game with many threads that runs out of memory. Not for programs with a built-in web browser."}
OVERLAY["env.MADEIRA_SHARED_LOCK_ABORT"] = {"category": "Synchronisation", "title": "Ended threads let go of the locks all programs share", "kind": "bool", "default": "1",
    "note": "(shared-lock-abort) A thread that is ended while it reads a folder, raw input, the clipboard or the display list releases that lock first. 0 = the old code: the lock stayed taken and every program that needed it hung until Madeira was restarted."}
OVERLAY["env.MADEIRA_DINPUT_UNPLUG"] = {"category": "Controllers", "title": "DirectInput: a controller that disconnects is let go", "kind": "bool", "default": "1",
    "note": "(dinput-unplug) A controller that disconnects leaves the list of devices in use, and asking for it again says that it is unplugged. 0 = the old code: a game could hang or crash after a controller disconnected."}
OVERLAY["env.MADEIRA_D3DX9_LOST_STATE"] = {"category": "Wine libraries", "title": "Direct3D 9 effects let go before a device reset", "kind": "bool", "default": "1",
    "note": "(d3d9-reset-effects) OnLostDevice of a D3DX effect releases the states it saved, as Windows does. 0 = the old code: changing the resolution or leaving the game could fail for good in games that use D3DX effects."}
OVERLAY["env.MADEIRA_SEH_NULL_CALL"] = {"category": "Exceptions & threads", "title": "Games may catch a call through a null pointer", "kind": "bool", "default": "1",
    "note": "(seh-null-call) When a 64-bit program calls through a null pointer, the handlers of the calling function are searched, as on Windows. 0 = the old code: the crash was final even when the game had a handler for it."}
OVERLAY["env.MADEIRA_LINUX_START_TIDY"] = {"category": "Wine core", "title": "Wine Linux: delete the files of a start afterwards", "kind": "bool", "default": "1",
    "note": "(linux-start-cleanup) The files Madeira writes for one start of a game on the Wine Linux engine are deleted when that session ends, and once when the app opens. 0 = the old code: only two of them, when a session ends."}
OVERLAY["env.MADEIRA_EXIT_LOCK_WAIT"] = {"category": "Synchronisation", "title": "Wait briefly for a taken lock while a program ends", "kind": "bool", "default": "1",
    "note": "(exit-lock-wait) While a program ends, a lock that another of its threads holds is waited for up to 0.1 seconds. 0 = the old code: it was entered at once, next to the thread that still used it, which could crash the exit."}
OVERLAY["env.MADEIRA_DIR_INFO_VERIFY"] = {"category": "Wine core", "title": "Folder lists show the present size and time of a file", "kind": "bool", "default": "1",
    "note": "(dir-info-fresh) A folder listing checks each remembered file once, so its size and time are right after a write. 0 = the old code: for up to 2 seconds a list could show the old size (save files, downloads, updaters)."}
OVERLAY["env.MADEIRA_PAD_ARRIVAL_CAPS"] = {"category": "Controllers", "title": "Watching for a controller leaves the windows alone", "kind": "bool", "default": "1",
    "note": "(pad-arrival-quiet) The thread that waits for a new controller no longer counts as a program reading its controller. 0 = the old code: a launcher in the background could put its window in front of the game."}
OVERLAY["env.MADEIRA_REG_SAVE_DIR"] = {"category": "Wine server", "title": "The registry is always saved in its own folder", "kind": "bool", "default": "1",
    "note": "(registry-save-dir) The registry files are written in the Wine folder whatever program was started last. 0 = the old code: a save could land in a game folder and be lost (settings, logins, first-run steps asked again)."}
OVERLAY["env.MADEIRA_DOCK_SERVICE_LIST"] = {"category": "Steam & Dock", "title": "Dock: find the services that launchers installed", "kind": "bool", "default": "0",
    "note": "(dock-service-list) Off by default. 1 = Madeira Dock looks for a launcher's own service where Wine writes it, and starts the service manager for a game that has one. For a launcher that says its service is not running. The same for one game without the search: env.MADEIRA_DOCK_GAME_SCM = 1."}
OVERLAY["env.MADEIRA_MODE_RESTORE"] = {"category": "Windows, display & input", "title": "Screen size goes back when a full-screen program ends", "kind": "bool", "default": "1",
    "note": "(mode-restore) A program that changed the screen size and ended without changing it back no longer leaves its size to the desktop and the next program. 0 = the old code."}
OVERLAY["env.MADEIRA_DESKTOP_ICON_SNAP"] = {"category": "Windows, display & input", "title": "Windows desktop: moved icons keep their place", "kind": "bool", "default": "1",
    "note": "(desktop-icon-snap) A dragged desktop icon snaps to the grid and its place is saved. 0 = the old code: it stayed where it was dropped until the next start, then went back."}
OVERLAY["env.MADEIRA_SESSION_IMAGE_INFO"] = {"category": "Wine core (ntdll)", "title": "The first program keeps its own program details", "kind": "bool", "default": "1",
    "note": "(session-image-info) The program that starts the session keeps its own stack sizes and type while it starts another program. 0 = the old code: its new threads could get the details of the program being started, for good if that start failed."}
OVERLAY["env.MADEIRA_APC_ADOPT"] = {"category": "Wine server", "title": "Another thread runs a waiting system call for a busy one", "kind": "bool", "default": "0",
    "note": "(server-apc-adopt) Default off. 1 = when a thread is too busy to do what another program asks of it (memory in another process, a cancelled read), the first waiting thread of its program does it. For games or launchers that hang in WriteProcessMemory, VirtualAllocEx or CreateRemoteThread."}
OVERLAY["env.MADEIRA_ICON_HANDLES"] = {"category": "Windows, display & input", "title": "Window icons: give their handles back", "kind": "bool", "default": "1",
    "note": "(icon-handle-leak) The bitmaps Wine makes to show the icon of a window are deleted afterwards. 0 = the old code: four of 65,536 handles were lost each time a program set an icon or showed a window with one."}
OVERLAY["env.MADEIRA_D3D9_COPY_FENCE"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9: copies wait for the drawing before them", "kind": "bool", "default": "1",
    "note": "(d3d9-copy-order) A screenshot, read-back or stretched copy waits until the drawing it copies is finished. 0 = the old code: the copy could hold an unfinished picture (flicker, black or old image)."}
OVERLAY["env.MADEIRA_D3D9_PART_RESOLVE"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9: anti-aliased copies of a part of the picture", "kind": "bool", "default": "1",
    "note": "(d3d9-copy-order) Copying a part of an anti-aliased picture, or into another place or format, copies just that. 0 = the old code: the whole picture could be copied 1:1 instead."}
OVERLAY["env.MADEIRA_D3D9_AUTOGEN_FULL"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9: automatic mip levels get all their levels", "kind": "bool", "default": "1",
    "note": "(d3d9-autogen-mips) A texture that asks for automatic mip levels gets the whole chain, as on Windows. 0 = the old code: one level only, which shimmers in the distance."}
OVERLAY["env.MADEIRA_D3D9_NATIVE_REFS"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Native Direct3D 9: a device can be ended and reset", "kind": "bool", "default": "1",
    "note": "(d3d9-native-refs) Only with d3d9 = native. A device and its surfaces hold each other the way Windows does. 0 = the old code: a device was never freed, or freed while a surface still used it."}
OVERLAY["env.MADEIRA_D3D9_NATIVE_MONITOR"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Native Direct3D 9: games get the real monitor", "kind": "bool", "default": "1",
    "note": "(d3d9-native-monitor) Only with d3d9 = native. A game that asks which monitor it draws on gets one Windows knows. 0 = the old code: a placeholder, and Spelunky stopped with 'Error getting monitor info'."}
OVERLAY["env.MADEIRA_FOREGROUND_RETURN"] = {"category": "Windows, display & input", "title": "Window focus: ignore a late loss of the front", "kind": "bool", "default": "1",
    "note": "(foreground-return) When a game opens a second window or a launcher closes, a message that the game lost the front can arrive after it got the front back. That message is ignored now. 0 = the old code: only when the same window has the front, otherwise the game was told to pause or minimize."}
OVERLAY["env.MADEIRA_DXMT_INIT_RETRY"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9/10/11: uploads are not dropped", "kind": "bool", "default": "1",
    "note": "(dxmt-upload-retry) A texture upload that finds its buffer full is tried again after a flush. 0 = the old code: that upload was dropped, which left a black, white or old texture."}
OVERLAY["env.MADEIRA_DXMT_BC_PLAIN"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: changing compressed textures on devices without them", "kind": "bool", "default": "1",
    "note": "(dxmt-bc-dynamic) On an iPhone or iPad whose GPU has no BC textures, a compressed texture the game changes while running is decoded like the others. 0 = the old code: noise in such textures, and reads past the end of a buffer."}
OVERLAY["env.MADEIRA_DXMT_DEFERRED_LATEST"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: textures written from a second thread stay intact", "kind": "bool", "default": "1",
    "note": "(dxmt-deferred-map) The memory a deferred context gave a texture is not handed out again while the texture shows it. 0 = the old code: a later write could change a picture that is still being drawn (videos, menus)."}
OVERLAY["env.MADEIRA_DXGI_VRAM32"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "32-bit games see the right amount of video memory", "kind": "bool", "default": "1",
    "note": "(dxgi-vram-32) A 32-bit program is told at most 3 GB of video memory. 0 = the old code: a device with 4 GB or more could be reported as having 0 or 256 MB, which makes a game refuse to start or use its lowest textures."}
OVERLAY["env.MADEIRA_KEY_REPEAT_STOP"] = {"category": "Windows, display & input", "title": "Held key: stop repeating when another window opens", "kind": "bool", "default": "1",
    "note": "(key-repeat-front) A key that is held while another window gets the front no longer repeats into that window. 0 = the old code: Enter held in a launcher could press the button of the window that opened next."}
OVERLAY["env.MADEIRA_FEX_SMC_16K"] = {"category": "x86 emulation (FEX)", "title": "Notice code that rewrites itself 4 to 16 KB away", "kind": "bool", "default": "0",
    "note": "(fex-smc-16k) Default off. 1 = a program that changes the code it is running is noticed when the change is up to 16 KB away, the size of a memory page here, instead of 4 KB. For copy-protected or packed programs that crash or loop at start."}
OVERLAY["env.MADEIRA_FEX_LINK_RECHECK"] = {"category": "x86 emulation (FEX)", "title": "Check a jump target again before it is linked", "kind": "bool", "default": "0",
    "note": "(fex-link-recheck) Off by default, on for Project Zomboid. 1 = a jump to code that another thread has just changed is not tied to the old translation. For Java, .NET and script games that crash or misbehave after a while (not tested)."}
OVERLAY["env.MADEIRA_FEX_CACHE_NO_REBASE"] = {"category": "x86 emulation (FEX)", "title": "Saved translations hold no address of this launch", "kind": "bool", "default": "1",
    "note": "(fex-cache-rebase) Only with env.FEX_DISKCACHE = 1. A translation that is saved for the next launch looks its addresses up again. 0 = the old code: a program that is loaded elsewhere next time could read the wrong memory from saved code."}
OVERLAY["env.MADEIRA_DINPUT_QUIET_ACQUIRE"] = {"category": "Windows, display & input", "title": "DirectInput: no window messages during Acquire", "kind": "bool", "default": "1",
    "note": "(dinput-quiet-acquire) A game that turns on its mouse, keyboard or controller through DirectInput no longer gets messages of other programs in the middle of that call. 0 = the old code. For older games that crash right after their window opens."}
OVERLAY["env.MADEIRA_KK_RECORD_TABLE"] = {"category": "Vulkan routes", "title": "KosmicKrisp: command lists that are used again", "kind": "bool", "default": "0",
    "note": "(kk-record-table) Default off. Only with the KosmicKrisp Vulkan driver. 1 = a Vulkan command list that is run from another one, or sent twice, draws every time. For Vulkan and DXVK games with missing parts of the picture on KosmicKrisp."}
OVERLAY["env.MADEIRA_KK_QUERY_OOM"] = {"category": "Vulkan routes", "title": "KosmicKrisp: out of memory is reported, not a crash", "kind": "bool", "default": "1",
    "note": "(kk-query-oom) Only with the KosmicKrisp Vulkan driver. When memory runs short while a game makes a query pool, the game gets the error. 0 = the old code: the driver crashed there."}
OVERLAY["env.MADEIRA_ZINK_SKIP_STATE"] = {"category": "Vulkan routes", "title": "OpenGL: a skipped draw does not spoil the next one", "kind": "bool", "default": "1",
    "note": "(zink-skip-state) OpenGL games on Zink: after a draw whose pipeline could not be built, the next draws use their own state. 0 = the old code: later draws could use the wrong pipeline or shape (missing or stretched parts)."}
OVERLAY["env.MADEIRA_VCOMP_DYNAMIC"] = {"category": "Wine libraries", "title": "OpenMP: share dynamic loops evenly between threads", "kind": "bool", "default": "1",
    "note": "(vcomp-dynamic-loops) For games and programs that use Microsoft's OpenMP (vcomp140.dll). A loop marked dynamic is handed out in the small pieces the program asked for. 0 = the old code: large pieces first. Loops with a 64-bit counter, which ended the program before, work either way."}
OVERLAY["env.MADEIRA_WG_AVC_SIZE"] = {"category": "Media", "title": "Films that change their size", "kind": "bool", "default": "1",
    "note": "(avc-decoder-fixes) A film whose picture size or settings change while it plays is shown right. 0 = the old code: only its first size was used (wrong picture or a stopped film)."}
OVERLAY["env.MADEIRA_WG_AAC_TIME"] = {"category": "Media", "title": "Film sound follows a jump or a loop", "kind": "bool", "default": "1",
    "note": "(avc-decoder-fixes) After a film jumps or starts again, its sound gets the new time. 0 = the old code: the sound kept counting, so picture and sound could stop or drift apart."}
OVERLAY["env.MADEIRA_WG_AVC_REFUSE"] = {"category": "Media", "title": "A full film decoder says so", "kind": "bool", "default": "0",
    "note": "(avc-decoder-fixes) Off by default, on for Yakuza 5 Remastered. 1 = the film decoder refuses more data until the game has taken its pictures, as on Windows, instead of dropping the oldest. For films that stutter, skip or stop (not tested). Not for Black Ops III."}
OVERLAY["env.MADEIRA_GDI_WINDOW_TEARDOWN"] = {"category": "Windows, display & input", "title": "Drawing state survives an ended 32-bit program", "kind": "bool", "default": "0",
    "note": "(gdi-dead-window) Default off. 1 = what Windows drawing still holds in the memory of a 32-bit program that ended is moved before the next 32-bit program gets that memory. For launchers that start one 32-bit program after another and then draw garbage or crash."}
OVERLAY["env.MADEIRA_WSA_CONTROL_COPY"] = {"category": "Wine core (ntdll)", "title": "Network: copy packet details at their real size", "kind": "bool", "default": "1",
    "note": "(wsa-control-copy) For 32-bit games that ask which address a network packet came in on. 0 = the old code: 16 bytes too many were written behind the buffer of the game for each packet, and a buffer of the right size was refused."}
OVERLAY["env.MADEIRA_WOW64_BASE_CHECK"] = {"category": "Wine core (ntdll)", "title": "32-bit programs: check which program a handle names", "kind": "bool", "default": "1",
    "note": "(wow64-addresses) A 32-bit program that works on the memory of another program looks up that program each time. 0 = the old code: after a handle number was used again, it could write into the wrong program."}
OVERLAY["env.MADEIRA_WOW64_SEGMENTS"] = {"category": "Wine core (ntdll)", "title": "32-bit programs: scattered file reads and writes", "kind": "bool", "default": "1",
    "note": "(wow64-addresses) ReadFileScatter and WriteFileGather of a 32-bit program (databases, some game archives) use the right addresses. 0 = the old code: the call failed or touched the wrong memory."}
OVERLAY["env.MADEIRA_DMUSIC_WAVE_REWIND"] = {"category": "Audio", "title": "DirectMusic: play sounds from their beginning", "kind": "bool", "default": "1",
    "note": "(dmusic-wave-rewind) For older games that use DirectMusic. A sound that is played again starts at its beginning. 0 = the old code: it went on where it had stopped, so it could be cut short or silent."}
OVERLAY["env.MADEIRA_WOW64_QUERY_0"] = {"category": "Wine core (ntdll)", "title": "32-bit programs: walk memory from address 0", "kind": "bool", "default": "1",
    "note": "(wow64-addresses) A 32-bit program that lists its memory from address 0 gets its own memory. 0 = the old code: it was told that everything is free, so trainers, protections and crash tools found nothing."}
OVERLAY["env.MADEIRA_GL_MAP_RETRY"] = {"category": "Graphics", "title": "OpenGL: ask again when a buffer map is refused", "kind": "bool", "default": "1",
    "note": "(gl-map-retry) A game that asks for a graphics buffer and gets none can crash. The driver finishes its work and is asked once more, and the log says what was refused. 0 passes the refusal on. Desktop OpenGL on Zink only."}
OVERLAY["env.MADEIRA_GL_BUFFER_OWNER"] = {"category": "Graphics", "title": "OpenGL: a program that ends frees only its own buffers", "kind": "bool", "default": "1",
    "note": "(gl-own-buffers) 0 = the old code: a program that let go of OpenGL freed the mapped buffers of every other program too, which could crash the game after its launcher closed."}
OVERLAY["env.MADEIRA_GL_OFFSETS"] = {"category": "Graphics", "title": "OpenGL: several buffers at once in 32-bit games", "kind": "bool", "default": "1",
    "note": "(gl-wow64-offsets) A 32-bit OpenGL game that sets several buffers in one call gets the right start and size for each. 0 = the old code: those numbers were read as addresses, so parts were missing."}
OVERLAY["env.MADEIRA_INPUT_INTERNAL_SKIP"] = {"category": "Windows, display & input", "title": "Input: do not wait for another thread's internal message", "kind": "bool", "default": "1",
    "note": "(input-queue-internal) For games whose windows belong to several threads. A key or click is delivered although another thread of the game has not yet taken an internal message. 0 = the old code: input could stop until that thread looked at its messages."}
OVERLAY["env.MADEIRA_GL_EXIT_CONTEXTS"] = {"category": "Graphics", "title": "OpenGL: a program that ends gives its memory back", "kind": "bool", "default": "0",
    "note": "(gl-exit-contexts) Default off. 1 = the OpenGL contexts, textures and buffers of a program that ends are freed. For an OpenGL game that runs out of memory after its launcher or an earlier program used OpenGL."}
OVERLAY["env.MADEIRA_D3DX_BC7_MIPS"] = {"category": "Wine libraries", "title": "D3DX 10 and 11 load BC7 textures without small levels", "kind": "bool", "default": "1",
    "note": "(d3dx-bc7-mips) A BC7 texture file loads with the mip levels it has. 0 = the old code: a file without its smallest levels failed to load (missing textures or a stop at start)."}
OVERLAY["env.MADEIRA_CLIPBOARD_OWN"] = {"category": "Windows, display & input", "title": "Copied data belongs to the program that copied it", "kind": "bool", "default": "1",
    "note": "(clipboard-own-process) Each program keeps its own list of clipboard data. 0 = the old code: one list for all, so pasting in another program could use a handle that is not its own (empty paste or a crash)."}
OVERLAY["env.MADEIRA_LONG_TIMEOUT"] = {"category": "Wine server", "title": "Waits: a very long wait stays long", "kind": "bool", "default": "1",
    "note": "(server-long-timeout) A program that waits with the longest time there is (it means \"for ever\") waits. 0 = the old code: such a wait ended at once, over and over."}
OVERLAY["env.MADEIRA_EC_STACK_WALK"] = {"category": "Exceptions & threads", "title": "Stack walks pass through Windows library code", "kind": "bool", "default": "0",
    "note": "(ec-stack-walk) Default off. 1 = a 64-bit program that lists its own callers (RtlCaptureStackBackTrace, StackWalk) gets past the Windows libraries. For protections, profilers and crash reporters that need the whole list."}
OVERLAY["env.MADEIRA_CPU_COUNT_ALL"] = {"category": "Wine core (ntdll)", "title": "A set processor count holds everywhere", "kind": "bool", "default": "1",
    "note": "(cpu-count-all) Only when a processor count is set for the game. Every Windows call that lists processors then gives that count. 0 = the old code: some calls still listed all of them, so a game could crash or start too many threads."}
OVERLAY["env.MADEIRA_ALERT_SLOT_FREE"] = {"category": "Synchronisation", "title": "An ended thread gives its wait entry back", "kind": "bool", "default": "1",
    "note": "(alert-slot-release) 0 = the old code: every thread that ever waited kept its entry in a table of fixed size, so after many threads the wait checks and env.MADEIRA_ALERT_KILL_WAKE no longer saw new ones."}
OVERLAY["env.MADEIRA_KK_INDEX_ALIGN"] = {"category": "Vulkan routes", "title": "KosmicKrisp: draw the last triangle on iOS 26", "kind": "bool", "default": "1", "note": "[kk-index-align] On by default. iOS 26 skips the last index of a 16-bit index buffer that ends on an odd one. 0: as before. No effect on iOS 27."}
OVERLAY["env.MADEIRA_WOW64WIN_POINTERS"] = {"category": "Windows, display & input", "title": "32-bit programs: child windows and pattern pens", "kind": "bool", "default": "1",
    "note": "(wow64win-pointers) A 32-bit program can name the class of a document window by number and draw with a bitmap pen. 0 = the old code: the number was read as an address, and the address of the bitmap was wrong."}
OVERLAY["env.MADEIRA_SYSCALL_PROBE_LOOP"] = {"category": "Wine core (ntdll)", "title": "Let a game test the same bad memory address many times", "kind": "bool", "default": "1",
    "note": "On by default. When a game asks Windows to read memory that is not there, the request fails each time, as on Windows, and is not taken for an endless loop. 0: after 50 such requests Madeira ends the game's thread, as before."}
OVERLAY["env.MADEIRA_HAPTIC_GUARD"] = {"category": "Input", "title": "Controller rumble: keep running when iOS stops the motor", "kind": "bool", "default": "0",
    "note": "1: a rumble command sent after iOS switched the controller's motor off is caught, and the motor is started again. Off by default, on in the list of Sable."}
OVERLAY["env.MADEIRA_KK_PLAIN_TEMPS"] = {"category": "Vulkan routes", "title": "KosmicKrisp: faster compile of very long shaders", "kind": "bool", "default": "1", "note": "[kk-plain-temps] On by default. Leaves out starting values that nothing reads and that slow Apple's compiler down. 0: as before."}
OVERLAY["env.MADEIRA_IAT_SYNC_SPAN"] = {"category": "Memory & JIT pool", "title": "Faster start for games with large files in memory", "kind": "bool", "default": "0",
    "note": "1: when a game's image is changed in memory, words that cannot point into any loaded image are no longer looked up one by one. Off by default."}
OVERLAY["env.MADEIRA_CRT_DETACH_REUSE"] = {"category": "Wine core (ntdll)", "title": "No use of freed C runtime data when a thread ends", "kind": "bool", "default": "1",
    "note": "(crt-detach-reuse) On by default. A thread that ended could still read its freed C runtime data and stop with a lock held: the game then froze at its start. 0: as before."}
OVERLAY["env.MADEIRA_TZ_INVERSE_DST"] = {"category": "Wine core (ntdll)", "title": "Clock: right time zone for Singapore and three others", "kind": "bool", "default": "0",
    "note": "Off by default from 235 (the maintainer's card; on only in its own games). Games in the time zones of Singapore, Kuala Lumpur, Santo Domingo and Danmarkshavn saw a clock one hour off. 0: as before."}
OVERLAY["env.MADEIRA_SYSTEM_MSVCRT"] = {"category": "Wine core (ntdll)", "title": "Use Madeira's msvcrt.dll, not the game's copy", "kind": "bool", "default": "0",
    "note": "(system-msvcrt) Some old games keep a Windows XP msvcrt.dll in their folder, which does not start here: \"msvcrt.dll\" failed to initialize. 1: Madeira's own is used, as Windows does. Off by default, on for Splinter Cell: Chaos Theory."}
OVERLAY["env.MADEIRA_WAIT_AUTO"] = {"category": "App & front end", "title": "Keep the game when its launcher closes", "kind": "bool", "default": "1",
    "note": "(launcher-wait-auto) On by default. When a launcher starts the game and closes by itself, the session goes on until the game ends; before, it ended with the launcher. Not in Steam sessions, after a crash or after Quit. env.MADEIRA_WAIT_CHILDREN = 0 or 1 in a game's config decides instead. 0: as before.", "sources": ["app/Madeira/WineProcessBridge.m"]}
OVERLAY["env.MADEIRA_WAIT_SYSTEM_END"] = {"category": "App & front end", "title": "Go back to the library when only Windows services are left", "kind": "bool", "default": "1",
    "note": "(wait-system-on) On by default. With env.MADEIRA_WAIT_CHILDREN = 1 a session stays open while a program the launcher started still runs. Wine's own services counted as one, so Madeira stayed on the game's last picture after the game had closed. Now the session ends 10 seconds after the last real program has gone. 0: it waits on, as before."}
OVERLAY["env.MADEIRA_VK_SWAPCHAIN_CHAIN"] = {"category": "Vulkan routes", "title": "Vulkan: keep the game's own options for its picture", "kind": "bool", "default": "1", "note": "[vk-swapchain-chain] On by default. When the picture is not the window's size, DXVK's format list and present modes still reach the driver. 0: they are dropped, as before."}
OVERLAY["env.MADEIRA_D3D12_FENCE1"] = {"category": "Direct3D 12", "title": "D3D12: answer the newer fence interface", "kind": "bool", "default": "0",
    "note": "1: a game that asks for ID3D12Fence1 gets it, as on Windows. Off by default; on in the list of The Last of Us Part I."}
OVERLAY["env.MADEIRA_D3DX9_VOLUME_RESOURCE"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9: load 3D textures stored inside the game's files", "kind": "bool", "default": "0",
    "note": "1: four helper calls that load such a texture work. Off by default, on in the list of Grand Theft Auto IV: the calls then fail, and the game gets an error back instead of being ended."}
OVERLAY["env.MADEIRA_D3D12_METACMD_EMPTY"] = {"category": "Direct3D 12", "title": "D3D12: answer that there are no meta commands", "kind": "bool", "default": "0",
    "note": "Off by default. 1: EnumerateMetaCommands succeeds with zero commands, as a driver without any answers. Off: it fails as not implemented, which can stop DirectStorage from starting. Log line [metacmd-empty]."}
OVERLAY["env.MADEIRA_WINDOW_NO_FADE"] = {"category": "Windows, display & input", "title": "Windows repaint at once", "kind": "bool", "default": "1", "note": "[window-no-fade] On by default. Launcher and dialog windows no longer fade from one picture to the next. 0: as before."}
OVERLAY["env.MADEIRA_D3D12_BGRA4"] = {"category": "Direct3D 12", "title": "D3D12: 16-bit B4G4R4A4 textures", "kind": "bool", "default": "0",
    "note": "Off by default. 1: a texture in the packed 16-bit format B4G4R4A4 can be created and sampled. Off: creating it fails, which can end the game. Written for Judgment. Log line [bgra4]."}
OVERLAY["env.MADEIRA_SWAP_INIT_FAIL"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: report a swap chain that has no back buffer", "kind": "bool", "default": "0",
    "note": "Off by default. 1: when the back buffer cannot be made, creating the swap chain (and GetBuffer after a failed resize) answers an error instead of a chain without a buffer. The failure is logged as [swap-init] either way."}
OVERLAY["env.MADEIRA_D3D11_GETDATA_PARK"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: rest a thread that waits for the GPU by asking in a loop", "kind": "choice", "default": "",
    "choices": [("", "Automatic (default)"), ("0", "Off"), ("2", "Sleep until the GPU is done"), ("1", "Give way to other threads")],
    "note": "[getdata-rest, getdata-rest-auto] Automatic: nothing changes until the log's own count shows 16,000 or more unanswered questions a frame over 64 frames; from then on it is 2 for the rest of the session, and the log says [getdata-storm]. 0: never. 2 in a game's own config: once a thread has asked the same event or occlusion query 16 times with under 50 us in between, each further question sleeps until the GPU has finished that work, for at most 0.5 ms. 1: the older way, which only yields and keeps the core busy (event queries only). On at 2 for the games it was measured in.",
    "sources": ["dxmt/src/d3d11/d3d11_context_imm.cpp"]}
OVERLAY["env.MADEIRA_ZINK_BATCH_SIZE"] = {"category": "Windows, display & input", "title": "OpenGL on Zink: count memory per frame correctly", "kind": "bool", "default": "1", "note": "[zink-batch-size] On by default. Many small buffers or textures no longer cut a frame and wait for the GPU. 0: as before."}
OVERLAY["env.MADEIRA_D3D11_SERIALIZE"] = {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: let only one thread draw at a time", "kind": "bool", "default": "0",
    "note": "Off by default. 1: the immediate context starts with multithread protection on, as if the game had asked for it. For testing a game that crashes because several of its threads draw at once; can cost speed. Log line [d3d11-mt]."}
OVERLAY['env.MADEIRA_KK_BG_COMPILE_THREADS'] = {'category': 'Vulkan routes', 'title': 'KosmicKrisp background compile: threads', 'kind': 'text', 'default': '', 'note': '[kk-bg-compile] 1 to 16. Empty: 4.'}
OVERLAY['env.MADEIRA_KK_SERIALIZED_BATCH'] = {'category': 'Vulkan routes', 'title': 'KosmicKrisp: faster tessellation shader build', 'kind': 'bool', 'default': '1', 'note': '[kk-serialized-batch] On by default, as in builds 189-198. 0: off.'}
OVERLAY['env.MADEIRA_FPS_COUNT_VK'] = {'category': 'App & front end', 'title': 'FPS overlay: count Vulkan frames', 'kind': 'bool', 'default': '1', 'note': '[fps-count-vk] On by default. 0: Vulkan frames are not counted.'}
OVERLAY["env.MADEIRA_GPU_METER_VK"] = {"category": "App & front end", "title": "GPU load for Vulkan and OpenGL games", "kind": "bool", "default": "1",
    "note": "[gpu-meter-vk] On by default. Reading only, while the overlay shows GPU or the session summary reads it. The overlay's GPU field and the session summary also work for games drawn through MoltenVK or KosmicKrisp (needs the 233 KosmicKrisp library). 0: they show n/a for those.",
    "sources": ["app/Madeira/Winios/MetalBackgroundGate.m"]}
OVERLAY["env.MADEIRA_ZINK_USAGE_ORDER"] = {"category": "Windows, display & input", "title": "OpenGL on Zink: always wait before reading back", "kind": "bool", "default": "1", "note": "[zink-usage-order] On by default. Closes a gap in which a read-back did not wait for the GPU. 0: as before."}
OVERLAY['env.MADEIRA_GL_PICKER'] = {'category': 'App & front end', 'title': 'Settings: OpenGL backend picker', 'kind': 'bool', 'default': '1', 'note': '[wmgl] On by default. 0: hides the picker. The default backend is unchanged.'}
OVERLAY['d3d9.supportDFFormats'] = {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'D3D9: advertise DF24/DF16 depth formats', 'kind': 'bool', 'default': '1', 'note': '[d3d9-support-df-formats] True by default (unchanged behaviour). False: not advertised.'}
OVERLAY['env.MADEIRA_LINUX_DEFAULT'] = {'category': 'App & front end', 'title': 'Rocket League starts on Wine Linux by default', 'kind': 'bool', 'default': '1',
                   'note': '[linux-default] On by default (Epic Rocket League only). 0: no game starts on Wine Linux unless its Engine choice says so.'}
OVERLAY["env.MADEIRA_QPC_SPIN_RELIEF"] = {"category": "Wine core (ntdll)", "title": "Rest a thread that busy-waits on the clock (microseconds)", "kind": "int", "default": "0",
    "note": "[qpc-spin-relief] Off by default (unset or 0). 20-2000 in a game's own config: a 64-bit game thread that has read the clock in a closed loop for 300 us sleeps that many microseconds per read until it does other work. Frees the core the loop burns; a frame limiter that spins up to its deadline is late by at most that long. On at 100 for State of Decay 2, DARK SOULS III, ASTLIBRA Revision and Slay the Spire 2.",
    "sources": ["wine/dlls/ntdll/time.c"]}
OVERLAY["env.MADEIRA_QPC_SPIN_GAPS"] = {"category": "Wine core (ntdll)", "title": "Clock busy-wait rest: allow a slower read now and then", "kind": "bool", "default": "0",
    "note": "[qpc-spin-relief-2] Only matters where env.MADEIRA_QPC_SPIN_RELIEF is on. Off by default from 235 (the maintainer's card; on only in its own games): a waiting loop still counts as waiting when some of its clock reads come more than 1 us apart (at most a quarter of the time, none longer than 50 us). 0: any such read ends the rest, as in builds 231 to 234.",
    "sources": ["wine/dlls/ntdll/time.c"]}
OVERLAY["env.MADEIRA_WOW_SMALL_VA_SLOTS"] = {"category": "Memory & JIT pool", "title": "32-bit programs at once on a small address map", "kind": "int", "default": "2",
    "note": "Only on a phone whose address map ends below 512 GB. How many 32-bit programs may run at once (each takes 4 GB of addresses, not memory). Default 2: a third is refused ([wow-window] refused: map too small for another window). 3: a game that starts through a 32-bit launcher while Steam's 32-bit service runs.", "sources": ["build/ntdll-unix/virtual_ios.c"]}
OVERLAY["env.MADEIRA_FUTEX_FASTPATH"] = {"category": "Wine libraries", "title": "Faster WakeByAddress with no waiters", "kind": "bool", "default": "0",
    "note": "[upstream683-futex-fastpath] Off by default. 1 in a game's own config: a wake with no waiter skips the lock."}
OVERLAY["env.MADEIRA_THERMAL_CAP"] = {"category": "App & front end", "title": "Hold a lower, even frame rate while the device is hot", "kind": "choice", "default": "",
    "choices": [("", "Automatic (default)"), ("0", "Off"), ("1", "Always at serious heat")],
    "note": "[heat-hold] Automatic: at the 60 FPS limit, a game whose frame rate swings for 20 s while the device is hot is held at 40 FPS (30 where 40 is not offered), only when that costs at most a fifth of its average, until the device has cooled. A notice says so and a tap goes back. Hot is a serious or critical thermal state, or iOS keeping the fast cores back. 0: never. 1: the older rule, the lower cap whenever the thermal state is serious or critical, until nominal. Log: [thermal-cap].",
    "sources": ["app/Madeira/FPSOverlay.swift"]}
OVERLAY["env.MADEIRA_POWER_NOTICE"] = {"category": "App & front end", "title": "Say when Low Power Mode or Eco mode slows a game", "kind": "bool", "default": "1",
    "note": "[power-notice] On by default. A notice over the game, once a session, when Low Power Mode or Eco mode is on and the game ran under 9/10 of its FPS limit for 15 s. 0: no notice (the log line stays).",
    "sources": ["app/Madeira/FPSOverlay.swift"]}
OVERLAY["env.MADEIRA_SUMMARY_SPEED"] = {"category": "Debugging / logs", "title": "Session summary: GPU load, power modes and [hitch] lines", "kind": "bool", "default": "1",
    "note": "[summary-speed] On by default, log only. The session summary line also says how busy the GPU was, and how long Low Power Mode and Eco mode were on; each frame of 250 ms or more gets a [hitch] line (at most 60 a session). 0: the older line, no [hitch] lines, and the summary does not keep the GPU meter on.",
    "sources": ["app/Madeira/SessionSummary.swift"]}
OVERLAY["env.MADEIRA_FPS_WINDOWS"] = {"category": "Debugging / logs", "title": "FPS through the session, piece by piece", "kind": "bool", "default": "1",
    "note": "[fps-windows] On by default, log only. Every two minutes and at the end one [fps-windows] line gives the FPS of each part of the session, its slowest second, GPU time and command buffers a frame, and memory, so the menu and the game can be told apart. Frames made by Lossless Scaling or Smooth motion are counted apart. 0: no such lines.",
    "sources": ["app/Madeira/SessionSummary.swift"]}
OVERLAY["env.MADEIRA_EXE_WINDOW_CARVE"] = {"category": "Memory", "title": "Keep the window above the JIT pool for a big exe", "kind": "bool", "default": "0",
    "note": "[exe-window-carve] Off by default. For a large game .exe that can only load at 0x140000000."}
OVERLAY["env.MADEIRA_VMODE_DEPTHS"] = {"category": "Windows, display & input", "title": "List 16-bit and 8-bit screen modes", "kind": "bool", "default": "0",
    "note": "[vmode-depths] Off by default. 1 in a game's own config: every screen size is also listed at 16 and 8 bits per pixel, as on Windows, for old games that refuse to start without them (\"Cannot find 640x480 video mode\"). Log: [vmode] vmode-depths."}
OVERLAY["env.MADEIRA_JIT_LOST_DEBUGGER"] = {"category": "App & front end", "title": "Stay open when the JIT app stops answering", "kind": "bool", "default": "1",
    "note": "[jit-lost-debugger] On by default. When the app that switched on JIT leaves before it has set up the game's JIT memory, Madeira stays open and offers "
            "Enable JIT instead of closing after 10 seconds. 0: close as before.", "sources": ["app/Madeira/StikJITHelper.swift"]}
OVERLAY["env.MADEIRA_JIT_EARLY_POOL"] = {"category": "App & front end", "title": "Set up JIT memory before Play", "kind": "bool", "default": "0",
    "note": "[jit-early-pool] Off by default, and turns itself on after the JIT app once left a late Play unanswered; Off keeps it off. madeira.cfg only. When JIT was switched on by StikDebug or another app and Play has not been pressed 25 seconds "
            "later, Madeira sets up the JIT memory in the library, before that app stops answering. 8 GB devices and up; uses about 900 MB while the library is open.",
    "sources": ["app/Madeira/StikJITHelper.swift"]}
OVERLAY["env.MADEIRA_SELF_REOPEN"] = {"category": "App & front end", "title": "Madeira opens itself again after a game", "kind": "bool", "default": "0",
    "note": "[self-reopen] Off by default; madeira.cfg only. Close Madeira becomes Reopen Madeira: Madeira closes, its JIT helper opens it again, and a game that was waiting "
            "starts by itself. Needs Built-in StikJIT with its pairing file, and LocalDevVPN connected at that moment; otherwise Madeira closes as before.",
    "sources": ["app/Madeira/JITBuiltInHost.swift"]}
OVERLAY["env.MADEIRA_FIXED_BASE_CHECK"] = {"category": "App & front end", "title": "Ask to reopen Madeira when a game's fixed address is taken", "kind": "bool", "default": "1",
    "note": "[fixed-base-check] On by default. Some games can load only at one address, and in some app runs iOS has already put Madeira's own memory there; they then end "
            "with 0xC0000018. Play now asks to close and open Madeira again, and the game starts by itself. 0: start without looking.", "sources": ["app/Madeira/Library.swift"]}
OVERLAY["env.MADEIRA_EXE_WINDOW_SHORT"] = {"category": "Memory", "title": "Keep the free start of a game's fixed address", "kind": "bool", "default": "0",
    "note": "[exe-window-short] Off by default. When something of the app sits between 0x140000000 and +128 MB, hold the free part below it, so a "
            "small program that can only load at 0x140000000 still starts (Hard Reset Redux's launcher starts hr.x64.exe, which ended with 0xC0000018)."}
# (read-delay) wine/dlls/ntdll/unix/file.c
OVERLAY['env.WINE_SIMULATE_ASYNC_READ'] = {'category': 'Wine libraries', 'title': 'File reads take as long as from a disk', 'kind': 'bool', 'default': '0', 'note': '(read-delay) Off by default. 1: a read a game does not wait for takes 1 ms. For old games that stop on the loading screen because the data is there too soon (Bully: Scholarship Edition). Loading takes a little longer.'}
OVERLAY["env.MADEIRA_EPIC_EXE_WINDOW"] = {"category": "Memory", "title": "Keep an Epic game's fixed address from Madeira's helper", "kind": "bool", "default": "1",
    "note": "[epic-exe-window] On by default. Acts only when something of the app sits between 0x140000000 and +128 MB and the Epic game being started can load only "
            "at 0x140000000: the free part below is held for it, so EpicGamesLauncher.exe does not take it (Alan Wake Remastered ended with 0xC0000018). 0: as before."}
OVERLAY["env.MADEIRA_AUTO_FIX_NOT_LOADED"] = {"category": "App & front end", "title": "Auto run: a game that never loaded does not judge a fix", "kind": "bool", "default": "1",
    "note": "(auto-fix-not-loaded) On by default. When the game's program could not be loaded at all (0xC0000018), the fix being tried stays for the next run, three times at most. "
            "0: the fix is taken out, as before."}
OVERLAY["env.MADEIRA_PUKEY_ROOM_FIT"] = {"category": "Memory & JIT pool", "title": "Drunken Goddess Reflux: ask for less when there is less room", "kind": "bool", "default": "1",
    "note": "[pukey-room-fit] On by default, for this game's exe only. After the game's Visual C++ installer ran, its 24 GB request no longer fits; the slots then become 256 MiB (12 GB) or smaller. 0: 24 GB is asked for as before."}
OVERLAY["env.MADEIRA_XBOX_EVENTS"] = {"category": "App & front end", "title": "Xbox games: say that the player and the network are there", "kind": "bool", "default": "",
    "note": "(mcd2-xbox-events) An Xbox game registers to hear that the player is signed in and that the network is up. Minecraft Dungeons II waits for that before it goes online. No line: on for Minecraft Dungeons II only. 1: on for this game. 0: off."}
OVERLAY["env.MADEIRA_XBOX_ONLINE"] = {"category": "App & front end", "title": "Xbox games: online sign-in for Minecraft Dungeons II", "kind": "bool", "default": "",
    "note": "(mcd2-xbox-online) Answers an Xbox game that asks which network security a server needs, and names the device in its PlayFab and Minecraft sign-in. No line: on for Minecraft Dungeons II only. 1: on for this game. 0: off."}
OVERLAY["env.MADEIRA_XBOX_STORE"] = {"category": "App & front end", "title": "Xbox games: ask Microsoft for the game's licence token", "kind": "bool", "default": "",
    "note": "(mcd2-xbox-store) Minecraft Dungeons II asks the Store for a licence token after it signs in. Madeira gets it from Microsoft with your own Xbox sign-in; Microsoft decides what you own. No line: on for Minecraft Dungeons II only. 1: on for this game. 0: off."}
OVERLAY["env.MADEIRA_EXE_WINDOW_NEAR_ALLOC"] = {"category": "Memory", "title": "Executable memory next to the game's exe", "kind": "bool", "default": "0",
    "note": "[exe-window-near-alloc] Off by default. 1: when a program asks for executable memory (1 MB or more) at an address inside the "
            "range held at 0x140000000, the range is released to it. For a program whose own code must lie within 2 GB of its exe "
            "(Age of Empires III: Definitive Edition). A later program that can only load at 0x140000000 may then not start."}
for _key, _value, _risk, _games in (
        ("env.MADEIRA_EXE_WINDOW_NEAR_ALLOC", "1", "risky: gives up the range kept for a fixed-base program", "exe:AoE3DE_s.exe steam:933110 exe:Dungeons-WinGDK-Shipping.exe dir:XboxGames/Minecraft%20Dungeons%20II exe:ForzaHorizon5.exe steam:1551360"),
        ("env.MADEIRA_EXE_WINDOW_SHORT", "1", "queued fix: a fixed-base program behind a launcher", "steam:407810 exe:hr.x64.exe"),
        ("env.MADEIRA_CPU_COUNT_RANDOM", "1", "queued fix: RtlGenRandom with a CPU count override", "exe:ForzaHorizon5.exe steam:1551360"),
        ("env.MADEIRA_VMODE_DEPTHS", "1", "queued fix: more entries in the screen mode list", "exe:gta3.exe exe:gta-vc.exe steam:12100 steam:12110"),
        ("env.MADEIRA_EXE_WINDOW_CARVE", "1", "risky: JIT pool address layout", "exe:LEGOBatmanLotDK-Win64-Shipping.exe steam:2215200"),
        ("env.MADEIRA_DRAG_PREMOVE_MS", "50", "queued fix: drag starts, cause unproven", "exe:Balatro.exe steam:2379780"),
        ("env.MADEIRA_D3D9_DESKTOP_MODE", "1", "queued fix: fullscreen at the desktop size", "exe:BattlefrontII.exe steam:6060"),
        ("env.MADEIRA_YIELD_WORK", "1", "risky: the thread that loads a level is no longer put to sleep, so it keeps a core busy meanwhile", "exe:BattlefrontII.exe steam:6060"),
        ("env.WINE_SIMULATE_ASYNC_READ", "1", "queued fix: file reads take 1 ms, so loading is slower", "exe:bully.exe steam:12200")):
    OVERLAY.setdefault(_key, {}).update({"testDefault": _value, "testRisk": _risk, "testGames": _games})
OVERLAY.setdefault("env.MADEIRA_TEST_DEFAULTS", {"category": "App & front end", "title": "Test build: queued fixes start on", "kind": "bool", "default": "1",
                   "note": "(test-defaults) Only in internal test builds (Info.plist MadeiraTestBuild = 1): the switches the build notes list start ON unless a config line sets them. 0: a test build reads the public defaults. Public builds: no effect."})
OVERLAY.setdefault("env.MADEIRA_MANIFEST_KEEP", {"category": "Steam & Dock", "title": "Keep games whose Steam record cannot be read", "kind": "bool", "default": "0",
                   "note": "(manifest-keep) Off in every build until the drive check. 1: a game whose appmanifest cannot be read stays listed from its last good reading, marked needs repair; nothing is downloaded over it."})
# (desktop-own-window) wine/dlls/win32u/window.c
OVERLAY['env.MADEIRA_DESKTOP_OWN_WINDOW'] = {'category': 'Wine libraries', 'title': 'A program that owns the desktop window knows it', 'kind': 'bool', 'default': '1', 'note': '(desktop-own-window) On by default; acts only when the first program of a start owns the desktop window itself. Its windows then have a top-level parent again and their buttons take clicks. 0: as before.'}
OVERLAY.setdefault("env.MADEIRA_FEX_SMC_LATE_STATE", {"category": "Emulator (FEX)", "title": "Keep x87, MMX and AVX values when a program changes its own code page", "kind": "bool", "default": "1",
    "note": "(fex-smc-late-state) On by default. When a store hits a page that holds running code, the block is finished first, so values that only the block knows are not lost. 0: as before, they were lost.", "sources": ["FEX/FEXCore/Source/Interface/Core/Core.cpp"]})
OVERLAY.setdefault("env.MADEIRA_INSTALLSCRIPT_SCAN_LIGHT", {"category": "Steam & Dock", "title": "Lighter install-script scan", "kind": "bool", "default": "0",
                   "note": "(installscript-scan-light) Off in every build until the drive check. 1: the Dock sheet's count of one-time installs walks one game at a time, once per app run, and not a drive library while a game runs. 0: as before."})
OVERLAY.setdefault("env.MADEIRA_STEAM_OFFLINE", {"category": "Steam & Dock", "title": "Start Steam offline", "kind": "bool", "default": "0",
                   "note": "(steam-offline, untested) A game's own line. 1: the Dock start asks Valve's client for its offline sign-in although there is a network. Needs one earlier online start."})
# A third item = the games a switch starts ON for (exe:<file name> and/or steam:<app id>),
# per game at launch (TestDefaults.applyForGame); without it the switch is ON for every game (log only / inert).
OVERLAY.setdefault("env.FEX_MULTIBLOCK", {"category": "x86 emulation (FEX)", "title": "FEX multiblock translation", "kind": "bool", "default": "1",
                   "note": "0 makes FEX translate one block at a time (slower). Test builds set 0 for Overwatch 2 / Battle.net only."})
OVERLAY.setdefault("env.MADEIRA_FEX_TRAP_SIBLING", {"category": "Emulator (FEX)", "title": "Notice changed code next to memory made writable", "kind": "bool", "default": "1",
    "note": "(fex-trap-sibling) On by default. Making 4 KB writable also takes the write protection from code in the same 16 KB, so that code is translated again. 0: as before, a later change to it could go unnoticed.", "sources": ["FEX/Source/Windows/Common/InvalidationTracker.cpp"]})
OVERLAY.setdefault("env.MADEIRA_DXIL_DUAL_SOURCE", {"category": "Graphics (D3D12)", "title": "Dual-source blending for DXIL pixel shaders", "kind": "bool", "default": "0",
                   "note": "(d3d12-dxil-dual-source) Off by default; the key dxil-dual-source = 0 or 1 wins over this. Test builds turn it on for RuneScape: Dragonwilds and Subnautica 2."})
OVERLAY.setdefault("env.MADEIRA_KUSER_TRACE", {"category": "Debugging / logs", "title": "Trace: who reads the Windows clock page", "kind": "bool", "default": "0",
    "note": "kuser-trace-1: one line a second naming the thread and code that take the clock-page traps. Log only.", "sources": ["build/ntdll-unix/signal_arm64_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_DXGI_VMI_TRACE", {"category": "Debugging / logs", "title": "Trace: video memory figures the game is told", "kind": "bool", "default": "0",
    "note": "dxgi-vmi-trace-1: what QueryVideoMemoryInfo returns. Log only.", "sources": ["dxmt/src/dxgi/dxgi_adapter.cpp"]})
OVERLAY.setdefault("env.MADEIRA_COMPUTE_PASS_TRACE", {"category": "Graphics (DXMT)", "title": "Trace: DXMT compute passes", "kind": "bool", "default": "0",
    "note": "compute-pass-trace-1: counts compute encoders and their pipelines. Log only.", "sources": ["dxmt/src/dxmt/dxmt_context.cpp"]})
OVERLAY.setdefault("env.MADEIRA_FEX_SMALL_REPAIRS", {"category": "Emulator (FEX)", "title": "Small translator repairs", "kind": "bool", "default": "1",
    "note": "(fex-small-repairs) On by default. fsin, fcos, fptan, fprem, f2xm1 and fscale leave the processor flags alone; a failed locked 16-bit exchange across 16 bytes is reported as failed; the cache size reported to games is right. 0: as before.", "sources": ["FEX/FEXCore/Source/Interface/Core/IosSmallRepairs.h"]})
OVERLAY.setdefault("env.MADEIRA_PASS_MERGE_COMPUTE", {"category": "Graphics (DXMT)", "title": "Merge back-to-back compute passes", "kind": "bool", "default": "0",
    "note": "pass-merge-compute-1: one Metal encoder for compute passes that follow each other. Off by default.", "sources": ["dxmt/src/dxmt/dxmt_context.cpp"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_RG32_APPLE9", {"category": "Graphics (DXMT)", "title": "RG32 texture atomics only on Apple9 and newer", "kind": "bool", "default": "0",
    "note": "dxmt-rg32-atomic-apple9: for A15/A16 iPhones. Off by default.", "sources": ["dxmt/src/dxmt/dxmt_format.cpp"]})
# (218) read from the environment in Swift or from the game's config text, which the scan does not see.
OVERLAY.setdefault("env.MADEIRA_POOL_STRAY_KEEP", {"category": "Memory & JIT pool", "title": "Keep executable memory that landed low", "kind": "bool", "default": "0",
    "note": "(pool-stray-keep) Off by default, on for Cyberpunk 2077, not device-tested. Needs pool-split = 1 and pool-low = 1. When the second pool region lands below the executable window, iOS does not give the range back; 1 uses it for the emulator's code buffers (region C) instead of losing it, and tries harder to place the region where it belongs.", "sources": ["app/Madeira/StikJITHelper.swift"]})
OVERLAY.setdefault("env.MADEIRA_POOL_TOPUP", {"category": "Memory & JIT pool", "title": "Fill up a JIT pool that came out short", "kind": "bool", "default": "0",
    "note": "(pool-topup) Off by default, on for the games it was written for, not device-tested. When the split pool is smaller than asked, 1 also uses the free run between its two parts and then a region below the executable window for the emulator's code buffers, never more in total than was asked for. pool-mid = 0 and pool-low = 0 still turn those parts off.", "sources": ["app/Madeira/StikJITHelper.swift"]})
OVERLAY.setdefault("env.MADEIRA_POOL_RX_RETRY", {"category": "Memory & JIT pool", "title": "Ask once more for executable memory", "kind": "bool", "default": "0",
    "note": "(pool-rx-retry) Off by default, not device-tested. 1: one more request for the JIT pool when the first is refused.", "sources": ["app/Madeira/StikJITHelper.swift"]})
OVERLAY.setdefault("env.MADEIRA_FEX_EARLY_TRAP", {"category": "Emulator (FEX)", "title": "Notice code changed while it is translated", "kind": "bool", "default": "1",
    "note": "(fex-early-trap) On by default. A page of code is watched before it is read for the first time, so a change another thread makes at that moment is not missed. 0: watched only after the translation, as before.", "sources": ["FEX/FEXCore/Source/Interface/Core/Frontend.cpp"]})
OVERLAY.setdefault("env.MADEIRA_EPIC_PROGRAM", {"category": "App & front end", "title": "Epic game: program to start instead", "kind": "text", "default": "",
    "note": "(epic-program-1) Off by default. In an Epic game's own config: a .exe in the game's folder to start instead of the one Epic names.", "sources": ["app/Madeira/Library.swift"]})
OVERLAY.setdefault("env.MADEIRA_WR_STRIP_NOEXEC", {"category": "Exceptions & threads", "title": "32-bit write heal without execute", "kind": "bool", "default": "0",
    "note": "(wr-strip-noexec) Off by default. 1: when iOS refuses read/write/execute on a mixed host page that never allowed execute, retry with read/write.", "sources": ["build/ntdll-unix/signal_arm64_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_SCM_WOW64_NATIVE", {"category": "Wine libraries", "title": "32-bit programs: start the 64-bit service manager", "kind": "bool", "default": "0",
    "note": "(scm-wow64-native) Off by default. 1: a 32-bit program that needs the service manager starts the 64-bit services.exe.", "sources": ["wine/dlls/sechost/service.c"]})
OVERLAY.setdefault("env.MADEIRA_MEM_SMALL_REPAIRS", {"category": "Memory & JIT pool", "title": "Small memory repairs", "kind": "bool", "default": "1",
    "note": "(memory-small-repairs) On by default. Low addresses of a program that ended are given back, a game does not wait 10 seconds for a file view nobody owns, freed translator memory is handed to a request that needs it, and the translator's own reserve is not shown as free. 0: as before.", "sources": ["build/ntdll-unix/virtual_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_LINUX_NOEAC", {"category": "App & front end", "title": "Wine Linux: Rocket League without anti-cheat", "kind": "bool", "default": "0",
    "note": "(linux-noeac) Off by default. 1: start without Easy Anti-Cheat, offline modes only.", "sources": ["app/Madeira/ContentView.swift"]})
OVERLAY.setdefault("env.MADEIRA_LINUX_RAM_BUDGET", {"category": "App & front end", "title": "Wine Linux: memory budget", "kind": "text", "default": "",
    "note": "(linux-ram-budget) Off by default. auto, or a number of MiB.", "sources": ["app/Madeira/ObeliskLinux.swift"]})
OVERLAY.setdefault("env.MADEIRA_MEM_BREAKDOWN", {"category": "Memory & JIT pool", "title": "Trace: what fills the memory before iOS ends Madeira", "kind": "bool", "default": "0",
    "note": "(mem-breakdown) Trace, off by default. 1: [mem-bd] lines with the footprint split and the biggest memory tags.", "sources": ["app/Madeira/MemBreakdown.inc"]})
OVERLAY.setdefault("env.MADEIRA_REG_SEED", {"category": "Steam & Dock", "title": "Registry values a game needs before its first start", "kind": "text", "default": "",
    "note": "(sottr-recommended) HKCU\\key\\name=dword:hex entries separated by ';'. Written into the Dock prefix before the start; a value already there stays. Off: MADEIRA_REG_SEED_WRITE = 0.", "sources": ["app/Madeira/DockInstallers.swift"]})
OVERLAY.setdefault("env.MADEIRA_LOCK_REPAIRS", {"category": "Memory & JIT pool", "title": "Unaligned locks in executable memory", "kind": "bool", "default": "1",
    "note": "(lock-repairs) On by default. A lock at an odd address in memory that also holds code is taken; before, the thread could try for ever or the program ended. 0: as before.", "sources": ["build/ntdll-unix/signal_arm64_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_UE_INI_SEED", {"category": "Steam & Dock", "title": "Unreal settings written before each start", "kind": "text", "default": "",
    "note": "(grip-material-quality) <Project>: key=value,key=value goes into [SystemSettings] of the game's Saved/Config/Windows/Engine.ini; <Project>/WindowsNoEditor: for Unreal 4 games. Empty: the game's built-in seed, if it has one (GRIP: Combat Racing). 0: off.", "sources": ["app/Madeira/DockInstallers.swift"]})
OVERLAY.setdefault("env.MADEIRA_D3D9_NV12", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9 video shared with Direct3D 11", "kind": "bool", "default": "0",
    "note": "Off by default. Let a 64-bit game decode NV12 video on Direct3D 9 and display it on Direct3D 11. Used by WARRIORS OROCHI 3 Ultimate.", "sources": ["build/dxmt-patches/0115-d3d9-nv12.patch"]})
OVERLAY.setdefault("env.MADEIRA_NV12", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11 video textures (NV12)", "kind": "bool", "default": "0",
    "note": "(dxmt-nv12) Off by default, outside code by VertXcorporation. 1: Direct3D 11 NV12 textures work, for games that play video into them.", "sources": ["dxmt/src/dxmt/dxmt_nv12.hpp"]})
OVERLAY.setdefault("env.MADEIRA_WG_AVC_APERTURE", {"category": "Media", "title": "Video crop window follows the decoded size", "kind": "bool", "default": "0",
    "note": "(wg-avc-aperture) Off by default, outside code by VertXcorporation. 1: the H.264 crop window follows the decoded size, so a player copies the whole frame.", "sources": ["build/ntdll-unix/wg_transform_avc_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_METALVULKAN", {"category": "Vulkan routes", "title": "MetalVulkan 14.0 (BOR1NG)", "kind": "bool", "default": "1",
    "note": "(metalvulkan-ios) A game opts in with vulkan = metalvulkan (or gl-vulkan = metalvulkan). 0: that choice uses stock MoltenVK instead.", "sources": ["app/Madeira/WineProcessBridge.m"]})
OVERLAY.setdefault("env.MADEIRA_DXVK_NEEDS_DRIVER", {"category": "Vulkan routes", "title": "DXVK without a driver it can use: keep DXMT", "kind": "bool", "default": "1",
    "note": "(dxvk-needs-driver) On (default): with d3d11 = dxvk and the bundled MoltenVK, which DXVK refuses, Direct3D 10/11 games keep DXMT. 0: they get DXVK anyway and stop with \"No adapters found\".", "sources": ["app/Madeira/WineProcessBridge.m"]})
OVERLAY.setdefault("env.MADEIRA_GODOT_SIGNED_PACK", {"category": "Vulkan routes", "title": "Find Godot 4 in a signed program or one folder down", "kind": "bool", "default": "1",
    "note": "(godot-signed-pack) The start on OpenGL also works for a Godot 4 game whose program is signed or sits one folder down. 0 = as before."})
OVERLAY.setdefault("env.MADEIRA_DMO_STOP_ORDER", {"category": "Wine libraries", "title": "Skipping a WMV movie can't hang", "kind": "bool", "default": "1",
    "note": "(movie-skip-hang) A stopped movie decoder gives its buffers back before it waits for its thread. 0 = as before."})
OVERLAY.setdefault("env.MADEIRA_GODOT_VULKAN_OFF", {"category": "Vulkan routes", "title": "Godot 4 games start on OpenGL while Vulkan is off", "kind": "bool", "default": "1",
    "note": "(godot-vulkan-off) On; only for a game with a Godot 4 pack, and only while no Vulkan driver is picked. The game is told there is no Vulkan driver (env.MADEIRA_VULKAN_OFF_ICD for that session), and Godot 4.0 to 4.3 also start with --rendering-driver opengl3. Without it such a game calls an empty address and closes at start. 0: as before.", "sources": ["app/Madeira/GamepadInput.swift"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_VIS_MERGE", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9/10/11: right visibility counts when passes are joined", "kind": "bool", "default": "1",
    "note": "(vis-merge) On by default. When DXMT joins two render passes into one, draws after a visibility (occlusion) query no longer count for it. Log line [vis-merge]. 0: as before. Read once per game start.", "sources": ["build/dxmt-patches/0109-vis-merge.patch"]})
OVERLAY.setdefault("env.MADEIRA_VM_COUNTERS", {"category": "Memory & JIT pool", "title": "A game sees the memory it really uses", "kind": "bool", "default": "1",
    "note": "(vm-counters) On. A program that asks Windows how much memory it has committed gets the app's real footprint. 0: it gets every address Madeira has reserved, 400 GB and more, as before.", "sources": ["build/ntdll-unix/process_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_SXS_PRIVATE_DLLS", {"category": "Wine core (ntdll)", "title": "Find the DLLs a program keeps in its own assembly folder", "kind": "bool", "default": "1",
                   "note": "(sxs-private-dlls) On by default. A 64-bit program started through Steam has no Common-Controls 6.0 entry, and that also hid the DLLs it keeps in a folder of its own (Blender: 34 files, 0xC0000135). 0: as before."})
OVERLAY.setdefault("env.MADEIRA_YUV_RGB_NEON", {"category": "Media", "title": "Fast colour conversion for videos", "kind": "bool", "default": "1",
    "note": "(yuv-blue) On. 64-bit games' videos are turned into RGB with the fast code, whose wrong blue is fixed. 0: the slower plain code does it.", "sources": ["wine/libs/ffmpeg/libswscale/aarch64/swscale_unscaled.c"]})
OVERLAY.setdefault("env.MADEIRA_DUALSTACK_IPV4", {"category": "Wine core (ntdll)", "title": "IPv4 options on a game's IPv6 socket", "kind": "bool", "default": "1",
    "note": "(dualstack-ipv4) On. When iOS refuses an IPv4 option on an IPv6 socket, the IPv6 option with the same meaning is set, so a game's online socket stays open. 0: the refusal goes back to the game.", "sources": ["wine/dlls/ntdll/unix/socket.c"]})
OVERLAY.setdefault("env.MADEIRA_TCP_TABLE_ROOM", {"category": "Wine core (ntdll)", "title": "A connection list that changes while it is read", "kind": "bool", "default": "1",
    "note": "(tcp-table-room) On. A connection that changes state while a program reads the connection list is left out of it. 0: that ends the Wine server and with it the app, as before.", "sources": ["wine/server/sock.c"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_SMALL_BUFFERS", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 10/11: small buffers take less memory", "kind": "bool", "default": "0",
    "note": "(small-buffers) Off by default, on for games whose logs show about 100 to 670 MB of small buffers. 1: a small buffer gets room for two contents at first and a whole 4 KB page only once the game writes it often. For 64-bit games whose log says '[off-fix] the game holds more than 96 MB of small Direct3D buffers'. Log line [small-buffers]. Read once per game start.", "sources": ["build/dxmt-patches/0110-small-buffers.patch"]})
OVERLAY.setdefault("env.MADEIRA_DXGI_LATENCY_ZERO", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Frame latency 0 means the default", "kind": "bool", "default": "1",
    "note": "(dxgi-latency-zero) On. A Direct3D 10/11 game that calls SetMaximumFrameLatency(0) gets 3 frames, as Microsoft documents. 0: the 0 is kept and every Present waits for the frame just drawn.", "sources": ["dxmt/src/d3d11/d3d11_device.cpp"]})
OVERLAY.setdefault("env.MADEIRA_VULKAN_OFF_ICD", {"category": "Vulkan routes", "title": "Vulkan off: the loader answers \"no driver\"", "kind": "bool", "default": "0",
    "note": "(vulkan-off-icd) Off by default; on for the Godot 4 games it was written for. 1: a session without Vulkan links winevulkan.dll beside vulkan-1.dll, so a program that asks for Vulkan is told there is no driver (and Godot 4.3+ goes to Direct3D 12) instead of getting NULL functions and crashing. No Vulkan library is loaded. 0: as before.", "sources": ["app/Madeira/WineProcessBridge.m"]})
OVERLAY.setdefault("env.MADEIRA_SHORT_MAP_FEX_ARENA", {"category": "Memory & JIT pool", "title": "Emulators use the smaller arena of a 454 GB map", "kind": "bool", "default": "1",
    "note": "(short-map-fex-arena) On; only matters on phones whose address map ends below 496 GB. Lets the 64-bit emulator take an arena of 512 MB or more and gives the 32-bit emulator the same arena when it finds no other room. 0: both refuse it, as before.", "sources": ["build/ntdll-unix/virtual_ios.c", "FEX/External/rpmalloc/rpmalloc/rpmalloc.c"]})
OVERLAY.setdefault("env.MADEIRA_SHORT_MAP_ROOM", {"category": "Memory & JIT pool", "title": "More room for 32-bit games without Memory+", "kind": "bool", "default": "1",
    "note": "(short-map-room) On; only for a 32-bit game on a phone whose address map ends at 454 GB. The JIT pool is 384 MB instead of 896 and the 64-bit emulator's call tables take 64 KB per thread instead of 8 MB, so the emulator has room for the game. A pool line in the game's config keeps its size. 0: as before.", "sources": ["app/Madeira/StikJITHelper.swift"]})
OVERLAY.setdefault("env.MADEIRA_SWAP_RELEASE_REMAP", {"category": "Memory & JIT pool", "title": "Swap file: move a block back in one step", "kind": "bool", "default": "1",
    "note": "(swap-release-remap) On by default, only used with a swap file. A block that leaves the swap file, because the game makes it executable or guards it, never shows zeros to other threads meanwhile. 0: as before.", "sources": ["build/ntdll-unix/virtual_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_UNREAL_RHI_THREAD", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Unreal games: Direct3D 11 calls on their own thread", "kind": "bool", "default": "0",
    "note": "(unreal-rhi) Off by default, a trial for speed. 1: a 64-bit Unreal Engine game that uses Direct3D 11 makes its graphics calls on a thread of their own, as it does with Direct3D 12. Can crash a game that doesn't expect it. Not used beside an anti-cheat. Log line [unreal-rhi]. The game's own -norhithread turns it off too. Read once per game start.", "sources": ["build/dxmt-patches/0111-unreal-rhi.patch"]})
OVERLAY.setdefault("env.MADEIRA_SHORT_MAP_HOLD_WALK", {"category": "Memory & JIT pool", "title": "Short-map hold check walks the map entries", "kind": "bool", "default": "1",
    "note": "(short-map-hold-walk) On; only runs where MADEIRA_SHORT_MAP_WOW_SLOT = 1. The hold check walks the map entries instead of one region. 0: the old one-region check.", "sources": ["build/ntdll-unix/virtual_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_BIG_PICTURE_ROOM", {"category": "Memory & JIT pool", "title": "Room for Steam Big Picture", "kind": "bool", "default": "1",
    "note": "(big-picture-room) On. After a start that lost the memory space Steam's web page program needs, the next launch of Madeira holds it from the beginning, and a Big Picture start that cannot work stops with a message. 0: starts it anyway, as before.", "sources": ["app/Madeira/StikJITHelper.swift", "app/Madeira/JITAllocator.c"]})
OVERLAY.setdefault("env.MADEIRA_EXE_WINDOW_END_PARENT_IN_WAIT", {"category": "Memory & JIT pool", "title": "Launcher that waits for its game hands over the fixed base", "kind": "bool", "default": "0",
    "note": "(exe-window-end-parent-wait) Off by default; on in the Yakuza Kiwami R list. 1: a launcher waiting with no time limit is woken to hand the fixed base over.", "sources": ["build/ntdll-unix/server_ios.c"]})
OVERLAY.setdefault("env.DXMT_D3D9_DEC3N_FETCH", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9 DEC3N and UDEC3 vertices", "kind": "bool", "default": "1",
    "note": "(d3d9-dec3n-fetch, dec3n-for-all) On by default. DEC3N and UDEC3 vertices are unpacked in the shader. 0: the old way, which ends the game at the first such shader.", "sources": ["dxmt/src/airconv/air_operations.cpp"]})
OVERLAY.setdefault("env.DXMT_D9_VB_RANGE", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9: upload only the vertex bytes a draw reads", "kind": "bool", "default": "0",
    "note": "(d3d9-vertex-range) Off by default; on for Resident Evil 4 (2005). 1: a 32-bit Direct3D 9 game's non-indexed draw copies only the vertices it reads into the buffer the GPU reads, instead of the whole vertex buffer before every draw after a lock. Instancing and any stream that cannot be trusted keep the whole copy. [d3d9-vertex-range] lines in the log say how much was copied. Read once per session.", "sources": ["build/dxmt-patches/0027-d3d9-vertex-range-per-draw.patch"]})
OVERLAY.setdefault("env.MADEIRA_ALIAS_KEEP_EXEC", {"category": "Memory & JIT pool", "title": "Keep code memory connected when it is made writable", "kind": "bool", "default": "0",
    "note": "(alias-keep-exec) Off by default. 1: code memory a program switches between writable and executable stays one with the JIT pool, so a file read into it arrives. Each store into it is slower. For unpackers and loaders that end with a wrong instruction.", "sources": ["build/ntdll-unix/virtual_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_NFSW_BATCH", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Need for Speed World: batch indexed draws", "kind": "choice", "default": "",
    "choices": [("", "Default"), ("0", "Off"), ("c", "Test without batching"), ("1", "Batch draws")],
    "note": "(d3d9-nfsw-batch) Off by default; on for Need for Speed World. Only affects nfsw.exe with native Direct3D 9 (d3d9 = native). 1: up to eight draws go to the GPU side in one call, and errors can be reported late. c: the same device-lifetime fix without batching. 0: off. Restart the game after changing it. [nfsw-batch] lines in the log.", "sources": ["build/dxmt-patches/0037-d3d9-nfsw-batch.patch"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_DYN_FAST", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9/10/11: no counting of old buffer copies on every draw", "kind": "bool", "default": "1",
    "note": "(dyn-fast) On by default. A game that writes one buffer again for every draw no longer makes DXMT count all its old copies each time. The same copies are kept and handed out as before. Log line [dyn-fast]. 0: count them every time, as before. Read once per game start.", "sources": ["build/dxmt-patches/0104-dyn-fast.patch"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_DYN_RESERVE", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 9/10/11: keep more finished buffer copies", "kind": "bool", "default": "0",
    "note": "(dyn-reserve) Off by default, on for the games measured remaking thousands of buffers a second. 1: a buffer the game writes again for every draw keeps as many finished copies as it uses, instead of 64: at most 16 MB for one buffer and 48 MB in all. For games whose log says '[off-fix] the game remakes more than 2000 thrown-away Direct3D buffers a second'. Log line [dyn-reserve]. env.DXMT_DYN_KEEP in a game's config takes over from it. Read once per game start.", "sources": ["build/dxmt-patches/0107-dyn-reserve.patch"]})
OVERLAY.setdefault("env.MADEIRA_DX11_CAPTURE", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Capture the next frame in DirectX 9, 10 and 11 games", "kind": "bool", "default": "1",
    "note": "(dx11-capture) On by default, does nothing until \"Capture the next frame\" is pressed. Then the next frame's render and compute passes are written to Documents/capture as numbered pictures on f<frame>_sheetNN.png with f<frame>_sheets_index.txt, as in DirectX 12 games. It uses at most a quarter of the memory left. 0: DirectX 12 games only, as before.", "sources": ["dxmt/src/winemetal/unix/madeira_dx11_capture.h"]})
OVERLAY.setdefault("env.MADEIRA_ZINK_SAMPLERS_32", {"category": "Windows, display & input", "title": "OpenGL on Zink: 32 textures for each shader stage", "kind": "bool", "default": "0",
    "note": "(zink-samplers) Off by default, on for Slay the Spire 2. 1: an OpenGL game may use up to 32 textures in one shader stage, as on a PC, instead of 16. For games whose log says 'Too many vertex shader texture samplers' or 'Too many fragment shader texture samplers'. Log line [zink-samplers]. Read once per game start.", "sources": ["build/mesa-ios/patches/0015-zink-samplers.patch"]})
OVERLAY.setdefault("env.MADEIRA_SWAP_SMALL_MAP", {"category": "Memory & JIT pool", "title": "Swap tier on a small address map", "kind": "bool", "default": "1",
    "note": "(swap-small-map) On by default, acts only on a small map; outside code by VertXcorporation. The swap band follows the map. 0: the fixed range, as before.", "sources": ["build/ntdll-unix/virtual_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_SELF_VM_WRITE", {"category": "Memory & JIT pool", "title": "A process writes into its own memory in-process", "kind": "bool", "default": "0",
    "note": "(self-vm-write) Off by default; on for Forza Horizon 5 only. 1: writes through a handle to the process itself stay in-process.", "sources": ["build/ntdll-unix/virtual_ios.c"]})
OVERLAY.setdefault("env.MADEIRA_D3D12_DXBC_SLOTS", {"category": "Direct3D 12", "title": "Direct3D 12 DXBC shaders: new buffer slots", "kind": "bool", "default": "0",
    "note": "(d3d12-dxbc-slots) Off by default. 1 = Direct3D 12 shaders of the older kind (DXBC, Shader Model 4 and 5) get their buffers at the numbers the shader compiler uses. 0 = the old numbers, which no shader reads: black or missing parts.", "sources": ["madeira-d3d12/src/pe/madeira_d3d12.c"]})
OVERLAY.setdefault("env.MADEIRA_HELP_LINUX_LOG", {"category": "App & front end", "title": "Wine Linux game log in shared logs", "kind": "bool", "default": "1",
    "note": "(help-linux-log) On. 0: shares and Save copy for Discord do not add the Wine Linux game log.", "sources": ["app/Madeira/LogTrail.swift"]})
OVERLAY.setdefault("env.MADEIRA_GAME_CFG_SEED", {"category": "Steam & Dock", "title": "Values set in a game's own .cfg file before each start", "kind": "text", "default": "",
    "note": "(spaceengine-vram-cap) Files inside the game's folder (or, after ~/, in the Windows user folder), first one found: name=value,... (config/main-user.cfg|config/main-def.cfg: VideoMemorySize=1024). Only values the file already has change. 0 puts the game's own values back.", "sources": ["app/Madeira/DockInstallers.swift"]})
OVERLAY.setdefault("env.MADEIRA_REG_SEED_WRITE", {"category": "Steam & Dock", "title": "Write a game's registry seeds", "kind": "bool", "default": "1",
    "note": "(sottr-recommended) On. 0: registry values a game's config asks for are not written.", "sources": ["app/Madeira/DockInstallers.swift"]})
OVERLAY.setdefault("env.MADEIRA_DX_NATIVES_FROM", {"category": "App & front end", "title": "Microsoft's DirectX files from the game's own folder", "kind": "text", "default": "",
    "note": "(dx-natives-from-game) With env.MADEIRA_DX_NATIVES = 1: a folder inside the game's folder and the DLLs to take from its cabinets (redist/directx9c: d3dx9_42,d3dcompiler_42).", "sources": ["app/Madeira/VCRedist.swift"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_TESS_LIMITS", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: draw all of a tessellated surface", "kind": "bool", "default": "0",
    "note": "(dxmt-tess-limits) Off by default. 1: three later DXMT fixes for tessellated surfaces (ground, water, snow): the room for generated pieces is counted for every patch of a group and for four-sided patches, so none are dropped. The affected shaders are saved in a file of their own and compiled once more. Try it when Direct3D 11 ground has holes or spikes.", "sources": ["build/dxmt-patches/0041-dxmt-tess-limits.patch"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_REPLAY_SLOTS", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: keep the data of command lists that run again", "kind": "bool", "default": "0",
    "note": "(dxmt-replay-slots) Off by default. 1: after a recorded command list ran, the next write to one of its dynamic buffers gets new memory, so a list that runs again never shares memory with other draws. Try it when objects flicker or jump in a Direct3D 11 game with multithreaded drawing. Uses a little more memory.", "sources": ["build/dxmt-patches/0042-dxmt-replay-slots.patch"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_BC_ASTC", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: keep compressed textures compressed (iPhone 12 to 15)", "kind": "bool", "default": "0",
    "note": "(dxmt-bc-astc) Off by default; on for the games it was written for. GPUs before the A17 Pro cannot sample BC textures, so they are stored as RGBA8, 4 to 8 times bigger. 1: BC1, BC2, BC3 and BC7 textures are stored as ASTC 4x4, a quarter of RGBA8. Loading takes a little longer and fine detail can differ slightly. No effect where the GPU has BC (iPhone 15 Pro and newer).", "sources": ["dxmt/src/dxmt/dxmt_resource_initializer.cpp"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_ASTC_CLAMP", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: smaller large textures on iPhone 12 to 15 (levels to drop)", "kind": "int", "default": "0",
    "note": "(dxmt-astc-clamp) Default 0 (off); on for the game it was written for. 1 to 4: with env.MADEIRA_DXMT_BC_ASTC = 1, textures the game makes with their data lose up to that many top detail levels, never below 256 pixels on the longer side; each level is a quarter of the memory of the one above. Also lets compressed storage work together with d3d11.mipClampBC. No effect where the GPU has BC (iPhone 15 Pro and newer).", "sources": ["dxmt/src/d3d11/d3d11_texture_device.cpp"]})
OVERLAY['env.MADEIRA_D3D12_RGB10A2_UINT'] = {'category': 'Graphics', 'title': 'Direct3D 12: characters with packed bone numbers', 'kind': 'bool', 'default': '0', 'note': "Off by default, on for PRAGMATA and Resident Evil Requiem. 1: a vertex shader input stored as R10G10B10A2_UINT is unpacked in the shader, because Metal has no such vertex format; without it those pipelines are refused and their draws skipped. 0: as before.", 'choices': []}
OVERLAY.setdefault("env.MADEIRA_DXMT_STATE_SKIP", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: don't send unchanged state again", "kind": "bool", "default": "0",
    "note": "(dxmt-state-skip) Off by default. 1: blend factor, depth-stencil state, empty shader stages, input layout, index and vertex buffers and the default rasterizer state are not sent again when the game sets what is already set; can save CPU time in games with many draws. From BOR1NG's Mullion fork. Log line [state-skip]. Read once per game start.", "sources": ["build/dxmt-patches/0040-dxmt-state-skip.patch"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_TEMP_REGS", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: keep a shader's own small arrays in registers", "kind": "bool", "default": "0",
    "note": "(temp-regs) Off by default. 1: an array of up to 8 registers that a shader looks up by a computed index is kept in GPU registers instead of thread memory; can raise the frame rate in games with many plants or trees drawn that way. The shaders are saved in a file of their own, so they compile once more after a change. The log line [temp-regs] says whether a game has such shaders. From hanzpo's DXMT fork.", "sources": ["build/dxmt-patches/0102-temp-regs.patch"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_RING_TRIM", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Free finished upload memory early", "kind": "bool", "default": "0",
    "note": "(dxmt-ring-trim) Off by default; on for the games it was written for. DXMT keeps upload memory for 300 submissions after its last use, and a loading screen can leave 200 to 400 MB there. 1: finished blocks go after 32 submissions, at once when nothing is left to upload, and at most about 128 MB of uploads wait for the GPU.", "sources": ["dxmt/src/dxmt/dxmt_ring_bump_allocator.hpp"]})
OVERLAY.setdefault("env.MADEIRA_X64_IMAGE_AUTO_RUN", {"category": "Memory & JIT pool", "title": "Big game programs start on a split JIT pool", "kind": "bool", "default": "0",
    "note": "(x64-image-auto-run) Off by default; on for the games it was written for. 1: acts only where the start would fail. A pure x64 program of 64 MB or more that fits the free JIT pool in total but no single free part of it runs from the loaded image without a pool copy (Persona 5 Royal, Jurassic World Evolution 1 and 2, Undisputed). 0: such a start ends with 0xC0000017.", "sources": ["build/ntdll-unix/virtual_ios.c"]})
OVERLAY.setdefault("upload-swap-mb", {"category": "Direct3D 12", "title": "D3D12 upload buffers on file-backed memory: smallest size (MB)", "kind": "int", "default": "8",
    "note": "(upload-swap-mb) Default 8. The smallest upload or readback buffer upload-swap moves off the memory footprint, 1 to 1024. Needs the swap tier on, with swap-min-mb at this size or lower. Read once per game start.", "sources": ["madeira-d3d12/src/pe/madeira_d3d12.c"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_ASYNC_PSO", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Direct3D 11: don't stop the picture for new shaders", "kind": "bool", "default": "0",
    "note": "(async-pso) Off by default, on for Counter-Strike 2, Deadlock and Heavy Rain Demo. 1: a draw into the scene whose shaders are still being built is left out until they are ready, so the picture does not stand still; an object can appear a moment late. Compute work, depth-only passes, passes without depth and small targets still wait. 0: every draw waits. Log lines [async-pso] and [pso-wait]. Read once per game start.", "sources": ["build/dxmt-patches/0103-async-pso.patch"]})
OVERLAY.setdefault("env.MADEIRA_DXMT_NIL_PSO_SKIP", {"category": "Direct3D 9/10/11 (DXMT)", "title": "Skip draws whose GPU pipeline failed to build", "kind": "bool", "default": "0",
    "note": "(dxmt-nil-pso-skip) Off by default. 1: after a pipeline that failed to build, its draws and dispatches are skipped until the next pipeline, instead of drawing with no pipeline (can hang the GPU) or with the previous one. [nil-pso-skip] lines in the log show the failed pipelines either way. Read once per game start.", "sources": ["build/dxmt-patches/0036-dxmt-nil-pso-skip.patch"]})
OVERLAY.setdefault('env.MADEIRA_D3D9_PSIZE_TOPOLOGY', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 9: point size only for points', 'kind': 'bool', 'default': '1',
    'note': '(dxmt-psize-topology) On by default. 0 turns it off. A Direct3D 9 vertex shader that writes a point size kept writing it when the game drew triangles with it. Metal refuses such a pipeline, so the draw is missing (Alan Wake). The point size is written only when points are drawn. The shader cache number goes up by one, so shaders are built once more after the update.', 'sources': ['dxmt/src/airconv/dxso_compile.cpp', 'dxmt/src/airconv/madeira_d3d9_varyings.hpp']})
OVERLAY.setdefault('env.MADEIRA_DXMT_UNHANDLED_OP', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Unknown shader instruction: skip that shader', 'kind': 'bool', 'default': '1',
    'note': '(dxmt-unhandled-op) On by default. 0 turns it off. The shader compiler ended the whole game at an instruction it does not know (Devil May Cry 5). Only that shader fails to build; the game goes on without its draws. The log names the instruction.', 'sources': ['dxmt/src/airconv/dxbc_converter.cpp', 'dxmt/src/airconv/dxbc_converter.hpp']})
OVERLAY.setdefault('env.MADEIRA_DXMT_TEX_LIMIT', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Refuse texture sizes the GPU cannot make', 'kind': 'bool', 'default': '1',
    'note': '(dxmt-tex-limit) On by default. 0 turns it off. A texture larger than Direct3D or the GPU allows was handed to Metal, which ends the app (The Witness, Tomb Raider, SnowRunner). Such a request gets the Direct3D error a PC gives.', 'sources': ['dxmt/src/d3d11/d3d11_resource.hpp', 'dxmt/src/d3d11/d3d11_resource_helper.cpp']})
OVERLAY.setdefault('env.MADEIRA_DXGI_SET_ROTATION', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Screen rotation calls answer as on a PC', 'kind': 'bool', 'default': '1',
    'note': '(dxmt-swapchain-rotation) On by default. 0 turns it off. SetRotation and GetRotation answered "not implemented", and a game that checks the answer stops (The Battle for Wesnoth, other SDL2 games). Rotation "none" is accepted and reported.', 'sources': ['dxmt/src/d3d11/d3d11_swapchain.cpp']})
OVERLAY.setdefault('env.MADEIRA_D3D11_LOCAL_SHARE_NOMACH', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Shared textures inside the app without a port', 'kind': 'bool', 'default': '1',
    'note': '(dxmt-local-share-nomach) On by default. 0 turns it off. When iOS refuses the port for a shared texture, creating it failed, although both sides are in the same app (Warriors Orochi 3). The texture is shared inside the app without the port.', 'sources': ['dxmt/src/d3d11/d3d11_texture_device.cpp']})
OVERLAY.setdefault('env.MADEIRA_TINY_FULLSCREEN', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Tiny window in fullscreen gets the screen size', 'kind': 'bool', 'default': '1',
    'note': '(dxmt-tiny-fullscreen) On by default. 0 turns it off. American Truck Simulator goes fullscreen from a tiny start window and the picture kept that size. A fullscreen window that is tiny gets the screen size.', 'sources': ['dxmt/src/util/wsi_window_headless.cpp']})
OVERLAY.setdefault('env.MADEIRA_D3D9_ANY_EXTENT', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 9: accept any sensible fullscreen size', 'kind': 'bool', 'default': '1',
    'note': '(dxmt-d3d9-any-extent) On by default. 0 turns it off. Direct3D 9 refused fullscreen at a size that is not in the list, and the game stops with an error (Blur, Monkey Island Special Edition). A size between the smallest and the largest sensible one is accepted; the picture is scaled as before.', 'sources': ['dxmt/src/d3d9/d3d9_interface.cpp']})
OVERLAY.setdefault('env.DXMT_QUERY_TS_WATCHDOG', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 11: answer a GPU timer that never finishes', 'kind': 'bool', 'default': '0',
    'note': '(dxmt-query-watchdog) Off by default; on for the game it was written for. WRC 9 waits forever for a GPU timer answer that never comes; Counter-Strike: Source waits for a lost occlusion answer. After a wait the query is answered. Two lines: env.DXMT_QUERY_TS_WATCHDOG = 1 (Direct3D 11 timers) and env.DXMT_D9_QUERY_LOST_MS = 100 to 60000 (Direct3D 9, milliseconds).', 'sources': ['dxmt/src/d3d11/d3d11_context_imm.cpp', 'dxmt/src/d3d9/d3d9_query.cpp']})
OVERLAY.setdefault('env.DXMT_D9_QUERY_LOST_MS', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 9: answer a lost GPU question after (ms)', 'kind': 'int', 'default': '',
    'note': '(dxmt-query-watchdog) Unset: off. 100 to 60000: a Direct3D 9 occlusion or event question with no answer after that many milliseconds is answered as finished (Counter-Strike: Source).', 'sources': ['dxmt/src/d3d11/d3d11_context_imm.cpp', 'dxmt/src/d3d9/d3d9_query.cpp']})
OVERLAY.setdefault('env.MADEIRA_D3D9_FORCE_MT', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 9: always thread-safe', 'kind': 'bool', 'default': '0',
    'note': '(dxmt-d9-batch-guards) Off by default. A batch of small draws could read past its buffer (Grim Dawn, The Witcher 2). Bounds are checked first. env.MADEIRA_D3D9_FORCE_MT = 1 also makes every Direct3D 9 device thread-safe, for a game that draws from two threads without asking for it.', 'sources': ['dxmt/src/d3d9/d3d9_device.cpp', 'dxmt/src/d3d9/unix/d3d9_native_glue.cpp']})
OVERLAY.setdefault('env.DXMT_MODE_LIST_ANY_BPP', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'List screen sizes for every colour depth', 'kind': 'bool', 'default': '0',
    'note': '(dxmt-modes-any-bpp) Off by default; on for the game it was written for. Crash Bandicoot N. Sane Trilogy asks for screen sizes in a format whose list is empty here and crashes on it. The 32-bit list is given for every format.', 'sources': ['dxmt/src/dxgi/dxgi_output.cpp']})
OVERLAY.setdefault('env.MADEIRA_ROTTR_BACKBUFFER', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Rise of the Tomb Raider: repair the picture height', 'kind': 'bool', 'default': '0',
    'note': '(dxmt-rottr-backbuffer) Off by default; on for the game it was written for. The game hands over an error code as its picture height. The height comes from the window instead.', 'sources': ['dxmt/src/d3d11/d3d11_device.cpp', 'dxmt/src/d3d11/d3d11_swapchain.cpp']})
OVERLAY.setdefault('heap-untracked', {'category': 'Direct3D 12', 'title': 'Memory blocks without Metal tracking', 'kind': 'bool', 'default': '0',
    'note': "(dxmt-heap-untracked) Off by default. Metal tracks every use of a big memory block as a whole, which makes unrelated work wait (Horizon Forbidden West, Red Dead Redemption 2). heap-untracked = 1 in the game's config turns that off; the Direct3D 12 layer already orders its own work.", 'sources': ['dxmt/src/winemetal/unix/winemetal_unix.c']})
OVERLAY.setdefault('env.MADEIRA_RESIDENCY_LOCK', {'category': 'Direct3D 12', 'title': 'One thread at a time changes the GPU memory list', 'kind': 'bool', 'default': '1',
    'note': "(dxmt-residency-lock) On by default. 0 turns it off. Metal's list of memory in use is not made for several threads, and the Direct3D 12 layer changes it from several. Ghost of Tsushima died inside that call. Our source had the same open calls (checked: no lock in any of the nine). One lock around every change. It also puts the missing braces around the iOS 18 check of one of them.", 'sources': ['dxmt/src/winemetal/unix/winemetal_unix.c']})
OVERLAY.setdefault('env.MADEIRA_D3DX_HRESULT', {'category': 'Wine libraries', 'title': 'DirectX helpers always write their result', 'kind': 'bool', 'default': '1',
    'note': '(wine-d3dx-hresult) On by default. 0 turns it off. Some D3DX calls left the result variable unwritten; a game that reads it sees rubbish (BioShock; that this is its stop is unproven). The variable is always written.', 'sources': ['wine/dlls/d3dx11_43/async.c', 'wine/dlls/d3dx9_36/d3dx10_compiler.c']})
OVERLAY.setdefault('env.MADEIRA_MF_KEEP_NODE', {'category': 'Wine libraries', 'title': 'Videos fall back to normal memory', 'kind': 'bool', 'default': '1',
    'note': '(wine-mf-session-keep-node) On by default. 0 turns it off. When a video had no format the GPU path takes, the whole video failed. It falls back to normal memory.', 'sources': ['wine/dlls/mf/session.c']})
OVERLAY.setdefault('env.MADEIRA_DXVA2_RENDER_TARGET', {'category': 'Wine libraries', 'title': 'Direct3D 9 videos: black picture with sound', 'kind': 'bool', 'default': '0',
    'note': 'Off by default. 1: the surfaces a Media Foundation movie is drawn to (Wine\'s DXVA2 video processor, for the EVR) are render targets, and a picture that is scaled to the window is filtered. For a Direct3D 9 game whose movie plays as a black window with sound, like Senren Banka. Such a game usually needs env.MADEIRA_WG_VIDEO_FORMAT = rgb32 too.', 'sources': ['wine/dlls/dxva2/main.c']})
OVERLAY.setdefault('env.MADEIRA_MF_DISCARD_COPY', {'category': 'Wine libraries', 'title': 'Direct3D 9 videos: no read-back', 'kind': 'bool', 'default': '0',
    'note': '(wine-mf-discard-copy) Off by default. Each video picture was first read back from the GPU although it was about to be overwritten. The read-back is left out.', 'sources': ['wine/dlls/mfplat/buffer.c']})
OVERLAY.setdefault('env.MADEIRA_XATTR_ONE_LIST', {'category': 'Wine libraries', 'title': 'Folder listings: ask for attributes once', 'kind': 'bool', 'default': '1',
    'note': '(wine-xattr-one-list) On by default. 0 turns it off. For every file in a listing the system was asked several times whether it has extra attributes. The names are asked for once per file.', 'sources': ['wine/dlls/ntdll/unix/file.c']})
OVERLAY.setdefault('env.MADEIRA_D3DX9_EFFECT_COMPILER', {'category': 'Wine libraries', 'title': 'Direct3D 9 effects: newer compiler first', 'kind': 'bool', 'default': '0',
    'note': "(wine-d3dx9-effect-compiler) Off by default; on for the game it was written for. The old effect builder refuses the game's effect files. The effect goes to the newer compiler first.", 'sources': ['wine/dlls/d3dx9_36/effect.c']})
OVERLAY.setdefault('env.MADEIRA_WMREADER_STREAMS', {'category': 'Wine libraries', 'title': 'Windows Media reader: compressed streams', 'kind': 'bool', 'default': '1',
    'note': '(wine-wmreader-streams) On by default. 0 turns it off. KiriKiri visual novels ask the Windows Media reader for calls that answered "not implemented". The calls work.', 'sources': ['wine/dlls/winegstreamer/wm_reader.c']})
OVERLAY.setdefault('env.MADEIRA_FEX_DEP_REPROMOTE', {'category': 'x86 emulation (FEX)', 'title': '32-bit: allow code in memory taken again', 'kind': 'bool', 'default': '1',
    'note': '(fex-dep-repromote) On by default. 0 turns it off. A 32-bit program that frees a memory page and gets it again without the "may run" right was stopped, although the first use had been allowed (Need for Speed: Underground). The page is allowed again.', 'sources': ['FEX/Source/Windows/Common/InvalidationTracker.cpp']})
OVERLAY.setdefault('env.MADEIRA_FEX_CALLRET_RESERVE_KB', {'category': 'x86 emulation (FEX)', 'title': 'Call table size per thread (KB)', 'kind': 'int', 'default': '',
    'note': '(fex-callret-small) Off by default; on for the game it was written for. Every thread takes a large piece of address room for its call table, which runs out in the Rockstar launcher chain. The table gets the size in KB you name (64 to 8191).', 'sources': ['FEX/FEXCore/Source/Interface/Core/ArchHelpers/Arm64Emitter.cpp', 'FEX/FEXCore/Source/Interface/Core/Core.cpp']})
OVERLAY.setdefault('env.MADEIRA_HINT_STORM_N', {'category': 'Memory & JIT pool', 'title': 'Move impossible memory requests after N refusals', 'kind': 'int', 'default': '0',
    'note': '(ntdll-hint-storm) Off by default; on for the game it was written for. Its sound library asks again and again for 32 MB at an address this device does not have (up to 225 million times), so the game never gets past the start. After that many refusals in a row on one thread, the request is answered at another address.', 'sources': ['build/ntdll-unix/virtual_ios.c']})
OVERLAY.setdefault('env.MADEIRA_WOW_ALLOC_INSIDE', {'category': 'Memory & JIT pool', 'title': "A 32-bit program's memory must lie in its window", 'kind': 'bool', 'default': '0',
    'note': '(ntdll-wow-alloc-inside) Off by default; on for the game it was written for. A 32-bit game was given memory outside the 4 GB it can reach, then used a cut-off address and crashed. Such a block is asked for again inside; with no room there the game is told so.', 'sources': ['build/ntdll-unix/virtual_ios.c']})
OVERLAY.setdefault('env.MADEIRA_WOW_UNITY_PLAIN', {'category': 'Memory & JIT pool', 'title': '32-bit Unity: its own Mono counts as Mono', 'kind': 'bool', 'default': '0',
    'note': "(ntdll-wow-unity-plain) Off by default. The fast path for Wine's Mono did not know Unity's own Mono, so each write into its code was emulated (From the Darkness: 92,000 a second and 2.2 FPS on BCD). Unity's Mono counts as well.", 'sources': ['build/ntdll-unix/virtual_ios.c']})
OVERLAY.setdefault('env.MADEIRA_RESERVED_SKIP', {'category': 'Memory & JIT pool', 'title': "32-bit games: go on past the system's fixed blocks", 'kind': 'bool', 'default': '1',
    'note': '(ntdll-reserved-skip) On by default. 0 turns it off. On phones with a small address map, iOS keeps blocks inside the 32-bit window that nothing can replace. Placement kept trying next to them and gave up (Hotline Miami 2, Metro: Last Light). Only in the last try, where the request failed anyway: it goes on past the block, or uses a stretch iOS says is free.', 'sources': ['build/ntdll-unix/virtual_ios.c']})
OVERLAY.setdefault('env.MADEIRA_X64_NOCOPY_DATAIMP', {'category': 'Memory & JIT pool', 'title': 'Data links of programs run without a copy', 'kind': 'bool', 'default': '0',
    'note': "(ntdll-x64-nocopy-dataimp) Off by default; on for the game it was written for. A program run without a copy in the JIT pool read a library's data at the wrong place and stopped (Poppy Playtime's launcher, the launcher of The Witcher 3 and Cyberpunk 2077). Its data links are set to the live copy, as for every other program.", 'sources': ['build/ntdll-unix/virtual_ios.c']})
OVERLAY.setdefault('env.MADEIRA_EXE_WINDOW_SMALL_MAIN', {'category': 'Memory & JIT pool', 'title': 'Small program that keeps its preferred address (file name)', 'kind': 'text', 'default': '',
    'note': '(ntdll-exe-window-small-main) Off by default; on for the game it was written for. The game was moved to another address and still read its old one. The named program gets its own address when it is free.', 'sources': ['build/ntdll-unix/virtual_ios.c']})
OVERLAY.setdefault('env.MADEIRA_REPORT_HZ', {'category': 'Windows, display & input', 'title': 'Tell games the real refresh rate', 'kind': 'bool', 'default': '0',
    'note': '(win32u-report-hz) Off by default; on for the game it was written for. Windows programs were always told 60 Hz, so Hollow Knight: Silksong runs its step for 60 on a 120 Hz screen. With the FPS limit on Max, Unlimited or 40, the monitor reports the real rate, and every size is listed at 60 Hz and at that rate.', 'sources': ['app/Madeira/Library.swift', 'app/Madeira/TestDefaults.swift']})
OVERLAY.setdefault('env.MADEIRA_SESSION_HZ', {'category': 'Windows, display & input', 'title': '', 'kind': 'int', 'default': '',
    'note': '(win32u-report-hz) Set by the app at each launch: the rate the session holds the screen at. Not a setting.', 'sources': ['app/Madeira/Library.swift', 'app/Madeira/TestDefaults.swift']})
OVERLAY.setdefault('env.MADEIRA_COMMIT_GUARD_CLEAR', {'category': 'Memory & JIT pool', 'title': 'Clear a leftover guard mark next to new memory', 'kind': 'bool', 'default': '0',
    'note': '(ntdll-commit-guard-clear) Off by default. iOS pages are 16 KB and Windows pages 4 KB, so a leftover mark on unused memory made the memory beside it unreadable (Half-Life 2 with its browser, on BCD). The mark is taken off before the memory is used. A mark on memory in use stays.', 'sources': ['build/ntdll-unix/virtual_ios.c']})
OVERLAY.setdefault('env.MADEIRA_GL_EMPTY_EXTENSIONS', {'category': 'Graphics', 'title': 'OpenGL feature list: empty instead of none', 'kind': 'bool', 'default': '0',
    'note': '(ntdll-gl-empty-extensions) Off by default; on for the game it was written for. The check asks for the OpenGL feature list, gets nothing and ends the game. The list is empty instead of missing.', 'sources': ['build/ntdll-unix/virtual_ios.c']})
OVERLAY.setdefault('env.MADEIRA_KILL_REAP', {'category': 'Wine core (ntdll)', 'title': 'Free the memory of a program another one ended', 'kind': 'bool', 'default': '0',
    'note': "(ntdll-kill-reap) Off by default; on for the game it was written for. Ubisoft Connect ends the first copy of a game and starts it again; the first copy's memory stayed taken until you left the game. It is released as at a normal exit.", 'sources': ['build/ntdll-unix/process_ios.c']})
OVERLAY.setdefault('env.MADEIRA_DISPLAY_FOLLOW_BORDERLESS', {'category': 'Windows, display & input', 'title': "The screen follows a game's borderless window", 'kind': 'bool', 'default': '0',
    'note': '(win32u-display-follow) Off by default; on for the game it was written for. The game changes the size of its window and never the screen mode, so a small picture stayed in a corner. The virtual screen takes the size of such a window.', 'sources': ['build/win32u-unix/driver_ios.c', 'build/win32u-unix/sysparams_ios.c']})
OVERLAY.setdefault('env.MADEIRA_SYSTEM32_X86_TOOLS', {'category': 'App & front end', 'title': 'Windows command-line tools for 64-bit programs', 'kind': 'bool', 'default': '1',
    'note': '(app-system32-x86-tools) On by default. 0 turns it off. "Launch Messiah.bat" needs reg and find, which were only there for 32-bit programs, so nothing started. 25 small Windows tools are linked where their name is missing.', 'sources': ['app/Madeira/WineProcessBridge.m']})
OVERLAY.setdefault('env.MADEIRA_REG_SYSTEM32_VIEW', {'category': 'App & front end', 'title': 'reg shows 64-bit programs the 64-bit registry', 'kind': 'bool', 'default': '1',
    'note': "(reg-system32-view) On by default. 0 turns it off. The reg tool here is a 32-bit program, so a 64-bit program that ran it got the 32-bit half of the registry. Car Detailing Simulator's launcher asks for the computer's ID that way and got nothing.", 'sources': ['wine/programs/reg/reg.c']})
OVERLAY.setdefault('env.MADEIRA_EXE_WINDOW_FIT', {'category': 'Memory & JIT pool', 'title': "Room for a game's own program: never less than it needs", 'kind': 'bool', 'default': '1',
    'note': "(exe-window-fit) On by default. 0 turns it off. A game's list can name the room its program gets (exe-window-mb). Hogwarts Legacy's list says 448 MB, but the Epic copy needs 464 MB and stopped before its window with Windows error 0xC0000018. The larger of the two numbers is used.", 'sources': ['app/Madeira/StikJITHelper.swift']})
OVERLAY.setdefault('env.MADEIRA_DXMT_VOLUME_SLICES', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 10/11: draw into several slices of a 3D texture at once', 'kind': 'bool', 'default': '1',
    'note': "(volume-slice-targets) On by default. 0 turns it off. A game can draw into several layers of one 3D texture in a single pass, for fog or color tables. The layers were taken for one picture bound twice, so the request was dropped and the draws went to the old targets. From Mullion.", 'sources': ['dxmt/src/d3d11/d3d11_view.hpp']})
OVERLAY.setdefault('env.MADEIRA_NVAPI_STAY', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': "Keep the NVIDIA DLL loaded after it says there is no NVIDIA card", 'kind': 'bool', 'default': '1',
    'note': "(nvapi-stay) On by default. 0 turns it off. SecretFlasherManaka brings its own nvapi64.dll. Ours was freed after the answer 'no NVIDIA card' and then still called by it, which ended the game at 8 seconds. After that answer our DLL now stays loaded until the program ends.", 'sources': ['dxmt/src/nvapi/nvapi.cpp']})
OVERLAY.setdefault('env.MADEIRA_IMPORT_EXTRA', {'category': 'Wine core (ntdll)', 'title': 'Hidden Windows DLLs for programs that cannot start without them', 'kind': 'bool', 'default': '1',
    'note': "(import-extra) On by default. 0 turns it off. This build keeps about 200 rarely used Windows DLLs out of sight, because some games act differently when they see them. A program that names one in its own import list could not start at all. NUSGet and NX2Apple stopped that way: their copy of Qt needs icuuc.dll. Such a DLL is now found for imports only.", 'sources': ['app/Madeira/WineProcessBridge.m', 'wine/dlls/ntdll/loader.c']})
OVERLAY.setdefault('env.MADEIRA_FX_FRESH_SHADERS', {'category': 'Wine libraries', 'title': 'Effects: build each shader from a clean state', 'kind': 'bool', 'default': '1',
    'note': '(wine-effect-fresh-shaders) On by default. 0 turns it off. A Direct3D 9, 10 or 11 effect file holds many shaders. Each one after the first was built with leftovers of the ones before: constants, registers and buffer places. In a test effect with four shaders, three came out different from the same shader built alone, in Direct3D 9 and in Direct3D 10 form. What a build leaves behind is cleared before the next shader. All four then match, byte for byte.', 'sources': ['wine/libs/vkd3d/libs/vkd3d-shader/fx.c']})
OVERLAY.setdefault('env.MADEIRA_DIR_PATH_CHECK', {'category': 'Wine core (ntdll)', 'title': 'Folder listings: check the path first', 'kind': 'bool', 'default': '1',
    'note': '(wine-dir-path-check) On by default. 0 turns it off. A folder is read by its path. When the folder was moved or replaced while open, the path leads to another folder or nowhere, and the game got a wrong or empty list. The path is used only while it still names the open folder. Otherwise the folder is read through its handle.', 'sources': ['wine/dlls/ntdll/unix/file.c']})
OVERLAY.setdefault('env.MADEIRA_SESSION_MODES', {'category': 'Windows, display & input', 'title': "Remember a game's saved screen size", 'kind': 'bool', 'default': '0',
    'note': '(win32u-session-modes) Off by default. Windows keeps a saved screen size beside the one in use, and a game can go back to it. Here a return always went to the size the session started at. A size the game saves is kept until Madeira closes, and a return goes to it.', 'sources': ['build/win32u-unix/sysparams_ios.c']})
OVERLAY.setdefault('env.MADEIRA_D3D12_ZERO_CLEAR', {'category': 'Direct3D 12', 'title': 'Clear to zero through any view', 'kind': 'bool', 'default': '1',
    'note': "(d3d12-zero-clear) On by default. 0 turns it off. The Last of Us Part I clears a picture to zero through a view with another element size. The clear was skipped, so the picture kept the last frame's data. Zero is the same bytes in every format, so the whole picture is cleared in its own size. Any other value is still skipped.", 'sources': ['madeira-d3d12/src/pe/madeira_d3d12.c']})
OVERLAY.setdefault('env.MADEIRA_SWAP_RETRY_BGRA8', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Window buffer: plain format after an impossible one', 'kind': 'bool', 'default': '0',
    'note': '(dxmt-swap-retry-bgra8) Off by default; on for the game it was written for. The game asks for its window buffer in a format number that does not exist (0x81460001), so it starts without a picture. After that request has failed, one plain buffer of the same size is made. The log line [swap-retry] names the bad number.', 'sources': ['dxmt/src/d3d11/d3d11_swapchain.cpp']})
OVERLAY.setdefault('env.DXMT_D9_VB_RANGE_INDEXED', {'category': 'Direct3D 9/10/11 (DXMT)', 'title': 'Direct3D 9: indexed draws copy only the vertices they read', 'kind': 'bool', 'default': '0',
    'note': "(dxmt-d9-indexed-vertex-range) Off by default; on for the game it was written for. Each small draw copied the whole changed vertex buffer to the GPU. Madeira already limits that for draws without an index list; this is the same for draws with one. The draw's own index list says which vertices it reads, and only those are copied. It needs env.DXMT_D9_VB_RANGE = 1, which is already on for this game.", 'sources': ['dxmt/src/d3d9/d3d9_buffer.cpp', 'dxmt/src/d3d9/d3d9_device.cpp']})
OVERLAY.setdefault('env.MADEIRA_INPUT_MSG_TRACE', {'category': 'Debugging / logs', 'title': "Log the taps, clicks and keys a game's window gets", 'kind': 'bool', 'default': '0',
    'note': "(input-msg-trace) 1 = the log says which touch, mouse, key and focus messages the game's windows take, and which are dropped on the way. Log only. On for Peeping Dorm Manager. Unset or 0 = off.", 'sources': ['build/win32u-unix/message_ios.c']})
OVERLAY.setdefault('env.MADEIRA_XACT_ENDED_WAVE', {'category': 'Wine libraries', 'title': "Asking about a sound that has ended can't crash", 'kind': 'bool', 'default': '1',
    'note': "(xact-ended-wave) On. Games with XACT sound can ask how long a sound is after part of it has ended. Madeira then divided by zero and the game closed (Resident Evil 4, 2005). It now answers from the sound's own file. 0 = as before.", 'sources': ['wine/libs/faudio/src/FACT.c']})
OVERLAY.setdefault('env.MADEIRA_AUDIO_CAPTURE', {'category': 'Windows, display & input', 'title': 'Offer a silent microphone', 'kind': 'bool', 'default': '0',
    'note': '(audio-silent-mic) Off by default. Madeira offers no recording device. On a PC without one, some games stay silent or stop (BioShock players turn on "Stereo Mix" for that). One recording device that never records anything is offered. The real microphone is never used and iOS shows no question.', 'sources': ['build/ntdll-unix/audio_null_ios.c']})
OVERLAY.setdefault('env.MADEIRA_PAUSE_GAME', {'category': 'App & front end', 'title': 'Pause button in the in-game menu', 'kind': 'bool', 'default': '1',
    'note': "(pause-game) On by default. 0 turns it off. There was no way to stop a game that has no pause of its own. Pause holds the game at its next picture and its sound with it, until Resume. Quit, Stop and the end of a game always let it go. A game that shows its pictures another way (OpenGL) says it can't be paused after 2 seconds.", 'sources': ['app/Madeira/Library.swift', 'dxmt/src/winemetal/unix/winemetal_unix.c']})
OVERLAY.setdefault('env.MADEIRA_PHONE_RUMBLE', {'category': 'App & front end', 'title': 'Vibrate the iPhone when no controller is connected', 'kind': 'bool', 'default': '1',
    'note': '(phone-rumble) On by default. 0 turns it off. With touch controls a game had no vibration. The controller vibration of player 1 plays on the phone. With a controller connected nothing changes, and an iPad has no motor.', 'sources': ['app/Madeira/PadOutput.m']})
OVERLAY.setdefault('env.MADEIRA_PAD_RUMBLE_AUTO', {'category': 'App & front end', 'title': 'Use the iPhone for a controller that cannot rumble', 'kind': 'bool', 'default': '1',
    'note': '(pad-rumble-auto) On by default. 0 turns it off. A game\'s rumble was sent to a controller even when it has no motors. When iOS reports no haptics for player 1\'s controller, or its name is a model known not to rumble on iOS, the iPhone shakes instead. An iPad has no motor.', 'sources': ['app/Madeira/PadOutput.m']})
OVERLAY.setdefault('env.MADEIRA_PAD_RUMBLE_ASK', {'category': 'App & front end', 'title': 'Ask once whether a new controller shook', 'kind': 'bool', 'default': '1',
    'note': '(pad-rumble-ask) On by default. 0 turns it off. iOS can report haptics for a controller that has no motors. The first time a controller connects in the Library, on an iPhone, it shakes once and Madeira asks whether you felt it. After No, that controller\'s rumble plays on the iPhone.', 'sources': ['app/Madeira/ControllersSettings.swift', 'app/Madeira/PadOutput.m']})
OVERLAY.setdefault('env.MADEIRA_FORCE_PHONE_RUMBLE', {'category': 'App & front end', 'title': 'Rumble with a controller: iPhone or controller', 'kind': 'bool', 'default': '',
    'note': "(pad-rumble-auto) Not set: automatic. 1 always shakes the iPhone, 0 always the controller. For controllers without motors that pass for another model. From sinesterrr's fork.", 'sources': ['app/Madeira/PadOutput.m', 'app/Madeira/SettingsPages.swift']})
OVERLAY.setdefault('env.MADEIRA_NO_INPUT_HINT', {'category': 'App & front end', 'title': 'Hint when nothing can control the game', 'kind': 'bool', 'default': '1',
    'note': '(no-input-hint) On by default. 0 turns it off. Someone with no controller and touch controls off sees a game that does nothing. After 45 seconds of picture with no controller, keyboard, mouse, touch controls or touch, one line says where the touch controls are. Once per game start.', 'sources': ['app/Madeira/ContentView.swift', 'app/Madeira/Library.swift']})
OVERLAY.setdefault('env.MADEIRA_PAD_SYSTEM_GESTURES', {'category': 'App & front end', 'title': 'Home and Share buttons go to the game', 'kind': 'bool', 'default': '0',
    'note': '(pad-home-share) Off by default. iOS keeps these two buttons for its own gestures and hands them on late. While the game runs they go to the game at once. iOS gets them back when it ends.', 'sources': ['app/Madeira/GamepadInput.swift', 'app/Madeira/Library.swift']})
OVERLAY.setdefault('env.MADEIRA_TOUCH_ACCEL', {'category': 'App & front end', 'title': 'Touch camera: faster swipes turn further', 'kind': 'bool', 'default': '0',
    'note': '(touch-look-speed) Off by default. A swipe moves the camera by its length only, so turning round takes several swipes. From 200 to 1,200 points a second the movement grows evenly from 1 to 2.5 times.', 'sources': ['app/Madeira/ContentView.swift']})
OVERLAY.setdefault('env.MADEIRA_TOUCH_AUTO_HIDE', {'category': 'App & front end', 'title': 'Touch controls: allow hiding when not used', 'kind': 'bool', 'default': '1',
    'note': '(touch-auto-hide) On by default. 0 turns it off. Touch controls always covered part of the picture, also in a cutscene. In the in-game menu, "Hide when not used" takes Never, 5, 10, 30 or 60 seconds. The next touch on the game brings them back and still counts in the game.', 'sources': ['app/Madeira/ContentView.swift', 'app/Madeira/Library.swift']})
OVERLAY.setdefault('env.MADEIRA_CONTROLS_REFIT', {'category': 'App & front end', 'title': 'Touch buttons: check their size after a fold', 'kind': 'bool', 'default': '1',
    'note': '(controls-refit) On by default. 0 turns it off. Right when the phone folds or unfolds iOS can still report the old size, and the window with the touch buttons kept it. 293 of the 4,236 player reports name the iPhone Duo (iPhone19,4); none was seen that names this fault. Its size is looked at once more 0.6 seconds later and corrected only when it differs.', 'sources': ['app/Madeira/ContentView.swift']})
OVERLAY.setdefault('env.MADEIRA_FOLDER_PICK_ID', {'category': 'App & front end', 'title': 'Add a drive: name the right App ID', 'kind': 'bool', 'default': '1',
    'note': "(folder-pick-open) On by default. 0 turns it off. Some signing tools leave the app's bundle ID different from the App ID in its certificate. iOS then refuses the folder that was picked: the blue Open button does nothing, so no drive or folder can be added. The cause comes from the notes of the project it was ported from (they took iOS apart to find it); no Madeira log proves it, because nothing was logged. While the folder picker is open on such a copy, iOS is told the App ID this copy is really signed with. The player still picks the folder. The log line is [folder-pick].", 'sources': ['app/Madeira/AutoTest.swift', 'app/Madeira/ExternalDrives.swift']})
OVERLAY.setdefault('env.MADEIRA_FOLDER_PICK_SIGNED', {'category': 'App & front end', 'title': 'Add a drive: read the App ID from the signature', 'kind': 'bool', 'default': '1',
    'note': '(folder-pick-signed) On by default. 0 turns it off. MADEIRA_FOLDER_PICK_ID took the App ID from the signing profile only, so it did nothing on a copy without a profile or with a wildcard one. Now the App ID in the signature of the app comes first. The [folder-pick] line is written each time a folder picker opens.', 'sources': ['app/Madeira/ExternalDrives.swift']})
OVERLAY.setdefault('env.MADEIRA_APISET_OLDER', {'category': 'Wine libraries', 'title': 'Accept older revisions of a Windows library name', 'kind': 'bool', 'default': '1',
    'note': '(apiset-older-off-line) On by default. 0 turns it off. Two loose ends of the first 38. wine-apiset-memory had no off line for its answer about older revisions. dxmt-query-watchdog named Counter-Strike: Source, but its line was not turned on for that game. env.MADEIRA_APISET_OLDER = 0 gives back the exact-revision answer. Counter-Strike: Source starts with env.DXMT_D9_QUERY_LOST_MS = 5000.', 'sources': ['wine/dlls/ntdll/loader.c']})
for _k, _t in TEST_DEFAULTS.items():
    OVERLAY.setdefault(_k, {}).update({"testDefault": _t[0], "testRisk": _t[1], **({"testGames": _t[2]} if len(_t) > 2 else {})})

def category(path):
    p = path.replace("\\", "/")
    rules = [
        ("madeira-d3d12", "Direct3D 12"), ("dxmt", "Direct3D 9/10/11 (DXMT)"),
        ("madeira-dock", "Steam & Dock"), ("FEX/", "x86 emulation (FEX)"),
        ("winegstreamer", "Media"), ("audio", "Audio"), ("madsync", "Synchronisation"),
        ("/sync", "Synchronisation"), ("virtual_ios", "Memory & JIT pool"), ("JITAllocator", "Memory & JIT pool"),
        ("StikJIT", "Memory & JIT pool"), ("signal_", "Exceptions & threads"), ("thread", "Exceptions & threads"),
        ("wine/server", "Wine server"), ("wineserver", "Wine server"), ("win32u", "Windows, display & input"),
        ("Winios", "Windows, display & input"), ("Input", "Windows, display & input"), ("Gamepad", "Controllers"),
        ("Touch", "Controllers"), ("dinput", "Controllers"), ("xinput", "Controllers"),
        ("Steam", "Steam & Dock"), ("Dock", "Steam & Dock"), ("Onboarding", "Steam & Dock"),
        ("Library", "App & front end"), ("FPSOverlay", "App & front end"), ("app/Madeira", "App & front end"),
        ("ntdll", "Wine core (ntdll)"), ("wine/dlls", "Wine libraries"), ("build/", "Wine core (ntdll)"),
    ]
    for needle, name in rules:
        if needle in p:
            return name
    return "Other"


def comment_near(lines, i):
    """The comment on line i, else the nearest comment block within 8 lines above."""
    def trailing(line):
        for m in re.finditer(r'//+|/\*+', line):
            if line[:m.start()].count('"') % 2 == 0:   # not inside a string literal
                return line[m.end():]
        return None
    parts = []
    t = trailing(lines[i])
    if t and t.strip(" */"):
        parts.append(t)
    else:
        j = i - 1
        while j >= 0 and j >= i - 8 and not lines[j].strip().startswith(("//", "/*", "*")) \
                and not lines[j].rstrip().endswith("*/"):
            j -= 1
        block = []
        while j >= 0 and j >= i - 14:
            t = lines[j].strip()
            if t.startswith(("//", "/*", "*")) or t.endswith("*/"):
                if not t.startswith(("//", "/*", "*")):
                    t = trailing(t) or t
                block.insert(0, t)
                j -= 1
            else:
                break
        parts += block
    text = " ".join(parts)
    text = re.sub(r'/\*+|\*+/|//+', ' ', text)
    text = re.sub(r'(^|\s)\*(\s|$)', ' ', text)
    text = re.sub(r'\s+', ' ', text).strip(" *-")
    return (text[:237] + "...") if len(text) > 240 else text


def scan():
    opts = {}
    for repo, dirs in REPOS.items():
        base = os.path.join(ROOT, repo)
        if not os.path.isdir(base):
            continue
        out = subprocess.run(["git", "-C", base, "ls-files", "--"] + dirs,
                             capture_output=True, text=True).stdout.split()
        for rel in out:
            path = os.path.normpath(os.path.join(repo, rel))
            if not path.endswith(EXT) or any(s in path for s in SKIP):
                continue
            try:
                txt = open(os.path.join(ROOT, path), errors="ignore").read()
            except OSError:
                continue
            lines = txt.split("\n")
            for pat, is_env in ((CFG, False), (ENV, True)):
                for m in pat.finditer(txt):
                    reader, name, arg = m.group(1), m.group(2), (m.group(3) or "").strip()
                    if is_env or reader == "MadeiraConfig.flag":
                        key = "env." + name
                    else:
                        key = name
                    ln = txt.count("\n", 0, m.start())
                    kind = "bool" if reader in BOOL_READERS else "int" if reader in INT_READERS else "text"
                    dflt = ""
                    if reader in ("madeira_cfg_int", "madeira_cfg_bool", "mad_cfg_int_pe"):
                        dflt = arg if re.fullmatch(r'-?\d+|0x[0-9a-fA-F]+', arg or "") else ""
                    elif reader in ("MadeiraConfig.flag", "flag", "envFlag"):
                        dflt = "0" if arg.endswith("false") else "1" if (not arg or arg.endswith("true")) else ""
                    elif reader in ("madeiraSwitch", "madeira_switch_for_caller"):
                        dflt = "32-bit only"
                    elif reader == "MadeiraConfig.bool":
                        dflt = "1" if arg.endswith("true") else "0"
                    o = opts.setdefault(key, {"key": key, "kind": kind, "default": dflt, "sites": []})
                    if o["kind"] == "text" and kind != "text":
                        o["kind"] = kind
                    if not o["default"] and dflt:
                        o["default"] = dflt
                    o["sites"].append((path, ln + 1, comment_near(lines, ln)))
    # The engine code that acts on an option describes it better than the
    # Settings UI that merely reads it back: prefer sites outside app/.
    for o in opts.values():
        sites = sorted(o.pop("sites"), key=lambda s: (s[0].startswith("app/"), s[0], s[1]))
        o["category"] = category(sites[0][0])
        o["note"] = next((n for _, _, n in sites if n), "")
        files = []
        for p, _, _ in sites:                 # file names only: line numbers would make
            if p not in files:                # the catalog stale on every unrelated edit
                files.append(p)
        o["sources"] = files[:3]
    for key, extra in OVERLAY.items():
        o = opts.setdefault(key, {"key": key, "kind": "text", "default": "", "category": "App & front end",
                                  "note": "", "sources": []})
        o.update({k: v for k, v in extra.items()})
    return [opts[k] for k in sorted(opts, key=lambda k: (opts[k]["category"], k.lower()))]


def swift_str(s):
    return json.dumps(s, ensure_ascii=False)


# (208) Fixes with no recorded device test: off in public builds (TestDefaults.publicOff), on in internal test builds.
PUBLIC_OFF = ("env.MADEIRA_AARCH64_D3DCOMPILER", "env.MADEIRA_GETCTX_NULL", "env.MADEIRA_CS2_VOLATILE_STRIP",
              "env.MADEIRA_POINTER_PREMOVE",
              "env.MADEIRA_QUEUE_KEEP_UPS",
              "env.MADEIRA_ALLOW_ARM64_ENTRIES",
              "env.MADEIRA_EXTERNAL_STAT_VALIDATE",
              "env.MADEIRA_DOCK_GAME_ALIVE_GRACE",
              "env.MADEIRA_DOCK_INSTALL_DIR_SAMEFILE")
OVERLAY['env.MADEIRA_BUS_SYSCALL_RET'] = {'category': 'Wine core', 'title': 'A system call that faults on its result address fails', 'kind': 'bool', 'default': '1', 'note': 'On by default. A system call that cannot write its result (a page without write access) returns the error to the game, as Windows and Wine on Linux do. Before, the game got a broken exception ("Exception: Code: 202") and ended. 0: the old handling.'}
OVERLAY['env.MADEIRA_SYSCALL_OUT_GUARD'] = {'category': 'Wine core', 'title': "Write some system call results from the game's side", 'kind': 'bool', 'default': '0', 'note': 'Off by default, on for STAGE TOUR, Sky: Children of the Light and Minecraft Dungeons. 1: the results of NtOpenThreadToken, NtOpenProcessToken and NtProtectVirtualMemory are stored where the emulator can let a write through to a page it watches for translated code.'}
OVERLAY['env.MADEIRA_X18_STORE_RECHECK'] = {'category': 'Wine core', 'title': 'OpenGL: check the thread pointer after storing it', 'kind': 'bool', 'default': '1', 'note': "On by default. Every OpenGL call hands over the calling thread's pointer from a register that iOS clears when it switches threads. The pointer is now looked at again after it is stored, and stored once more when it was cleared; before, that one OpenGL call was lost. 0: as before."}
OVERLAY['env.MADEIRA_GETCTX_X18'] = {'category': 'Wine core', 'title': "Garbage collection: read the game's own stack address", 'kind': 'bool', 'default': '0', 'note': 'Off by default, on for games that end with Unity\'s "Unexpected: ... GetThreadContext" or grow without end around garbage collection. 1: when a game asks where its other threads are, the emulator works out the game\'s own registers; without it the emulator\'s stack address is handed back. Not tested on a device.'}
OVERLAY['env.MADEIRA_ISOS_DOMAIN_MEMBER'] = {'category': 'Wine core', 'title': 'Say the computer belongs to a company domain', 'kind': 'bool', 'default': '0', 'note': 'Off by default, as on a home PC. 1: the old answer (yes), which made Chromium, NW.js and CEF programs believe a company manages the computer.'}
OVERLAY['env.MADEIRA_HEAP_TAIL_KEEP'] = {'category': 'Memory', 'title': 'Keep a freed 512 KB at the end of a heap block', 'kind': 'bool', 'default': '0', 'note': 'Off by default, on for Rocket League. 1: a 64-bit program that takes and gives back the same buffer over and over no longer returns and asks for the memory each time. Speed at loading; up to 512 KB more per heap block.'}
OVERLAY['env.MADEIRA_LATE_WINRT_CLASSES'] = {'category': 'Wine core', 'title': 'Find newer Windows parts in an older install', 'kind': 'bool', 'default': '0', 'note': "Off by default, on for Minecraft: Windows' share window and JSON lists are found although the Windows folder was made by an older Madeira. The share window takes the game's request and shows nothing. 0: the game is told they don't exist."}
OVERLAY['env.MADEIRA_STACK_LOW_ALIAS'] = {'category': 'Memory', 'title': "A thread's stack also answers below 4 GB", 'kind': 'bool', 'default': '0', 'note': 'Off by default, on for Gal*Gun: Double Peace. 1: a program that cuts the address of a local variable to 32 bits still reaches it. Each such access is slow.'}
OVERLAY['env.MADEIRA_IMAGE_ABOVE_CEILING'] = {'category': 'Memory', 'title': "Load a DLL above Madeira's own limit when nothing is left below", 'kind': 'bool', 'default': '1', 'note': 'On by default. Only used when a DLL finds no room in its usual range: it is then placed above it instead of failing with c0000017 (Make Way, steamclient64.dll). 0: it fails, as before.'}
OVERLAY['env.MADEIRA_DOTNET_ROOM'] = {'category': 'Memory & JIT pool', 'title': 'Room for .NET 7 and newer games', 'kind': 'bool', 'default': '1',
    'note': '(dotnet-room) On. .NET 7 and newer ask for 256 GB of address space at start, which no device has. This sets DOTNET_GCRegionRange (16 GB, less on small maps) and DOTNET_EnableWriteXorExecute = 0 unless the game has its own lines. 0: as before.', 'sources': ['app/Madeira/WineProcessBridge.m']}
OVERLAY['env.MADEIRA_OPENSSL_OLD_SHA'] = {'category': 'Wine libraries', 'title': "Old OpenSSL copies skip their broken SHA code", 'kind': 'bool', 'default': '1', 'note': "On by default. Unreal Engine 4.13 to 4.21 games carry an OpenSSL whose SHA code for newer processors jumps to a garbage address. 0: they use it, as before.", 'sources': ['app/Madeira/WineProcessBridge.m']}
OVERLAY['env.MADEIRA_WOW_WINDOWS'] = {'category': 'Memory', 'title': '32-bit programs at once (16)', 'kind': 'text', 'default': '16', 'note': 'How many 32-bit programs can run at the same time when there is room for them. 8: the old number (a 32-bit game with Ubisoft Connect reached it).'}
OVERLAY['env.MADEIRA_D3D12_BUNDLES'] = {'category': 'Graphics', 'title': 'Direct3D 12: bundles', 'kind': 'bool', 'default': '0', 'note': "Off by default, on for KINGDOM HEARTS HD 1.5+2.5 ReMIX. 1: command bundles are recorded and copied into the list that runs them; without it the game is told they don't exist and reads from an empty pointer. Not tested on a device."}
OVERLAY['env.MADEIRA_FEX_KUSER_INLINE'] = {'category': 'x86 emulation (FEX)', 'title': 'FEX: read the system clock page without a fault', 'kind': 'int', 'default': '0', 'note': "Off by default. 1 (SHINOBI: Art of Vengeance): every load checks in line whether it reads Windows' shared system page (0x7ffe0000), so copy protection that reads it through a register no longer costs a system exception each time (6 million in one start); all other loads get a little slower, and it does nothing while env.FEX_DISKCACHE = 1 saves code. 2 (Resident Evil Requiem): only code seen doing that is translated again with the check; nothing else changes, also with FEX_DISKCACHE. Not tested on a device."}
OVERLAY['env.MADEIRA_TRACKPAD_AUTO_LOOK'] = {'category': 'Input', 'title': 'Trackpad turns the camera while the pointer is hidden', 'kind': 'bool', 'default': '0', 'note': "Off by default, on for Portal 2. 1: with the pointer set to Trackpad, dragging sends the finger's motion instead of a position whenever the game hides Windows' pointer, so the camera turns. A game that draws its own pointer would then lose tap-to-point."}
OVERLAY['env.MADEIRA_THREAD_FAULT_ISOLATE'] = {'category': 'Wine core', 'title': "End only a DLL's own thread when it crashes", 'kind': 'text', 'default': '', 'note': 'Off by default, GfeSDK.dll for TEKKEN 7. DLL names, comma separated: a thread one of them started that hits an error nobody handles ends alone, and the game goes on. 0: off.', 'sources': ['wine/dlls/kernelbase/debug.c']}
OVERLAY['env.MADEIRA_REPORT_TRACE'] = {'category': 'Debugging / logs', 'title': 'More lines for reports whose cause is still open (log only)', 'kind': 'bool', 'default': '0', 'note': 'Off by default, on for the games of open Get Help reports. Extra lines only: who ended the program and what it was started with, the last files it asked for, the calls before a crash, shaders and OpenGL requests that failed, what a paused thread did, a count of the input, and the plain text logs some games write. Changes nothing else.'}
# (kcb-early-uxtheme) build/ntdll-unix
OVERLAY['env.MADEIRA_KCB_EARLY_UXTHEME'] = {'category': 'Wine core', 'title': 'No theme call before a 64-bit program is ready for it', 'kind': 'bool', 'default': '1', 'note': 'On by default. A 64-bit program that opens a window class before its own user32 has started no longer runs the theme library as the wrong kind of code (0xC000001D in uxtheme.dll). 0: as before.'}


def shown(text):
    """The text the All settings screen shows: credit stays in the source files, not in the app's screens."""
    text = text.replace(", via BCD", "").replace("thebcd69/bcd-dxmt, commit 8ae252b ", "")
    text = text.replace("Rename drain from (", "Rename drain (")
    text = text.replace("DLLs BCD keeps opt-in", "DLLs usually kept opt-in").replace("madeira-bcd's ", "the ")
    text = re.sub(r"BCDLaunch(\.\w+)?", "the launch settings", text)
    text = re.sub(r"madeira-bcd:? ?", "", text)
    # (public-text-names, 0.3.5) Settings notes go to every player: no maintainer's name, no internal call notes,
    # no names of programs we keep out of public text. the public-text check, which is kept outside this tree, fails on any left.
    text = text.replace(" (Emuera)", "").replace("Emuera", "a .NET 10 program")
    text = re.sub(r"\bthe maintainer's\b", "the maintainer's", text)
    text = re.sub(r"\bthe maintainer\b", "the maintainer", text)
    text = re.sub(r"\b(his|HIS) (call|CALL|ask|ASK|go|GO)\b", "the maintainer's call", text)
    text = re.sub(r" ?\(project memory\)", "", text)
    return re.sub(r"(^|[.!?] )the maintainer", lambda m: m.group(1) + "The maintainer", text)


def render(opts):
    out = ["// Generated by build/tools/gen-config-catalog.py from the sources that read each option.",
           "// Do not edit by hand: run the script (tests/host/check-config-catalog.py fails when stale).",
           "", "extension ConfigCatalog {"]
    # One 1,500-row array literal made the Swift type checker use over 20 GB (build 223); rows go in chunks.
    CHUNK = 150
    nchunks = (len(opts) + CHUNK - 1) // CHUNK
    for i, o in enumerate(opts):
        if i % CHUNK == 0:
            if i: out.append("    ]")
            out.append(f"    private static let generatedPart{i // CHUNK}: [ConfigOption] = [")
        o = dict(o, title=shown(o.get("title", "")), note=shown(o["note"]))
        if o["key"] in PUBLIC_OFF:
            o.update(default="0", testDefault="1", note=o["note"].rstrip() + " Public builds: off unless a config line turns it on.")
        choices = ", ".join(f"({swift_str(v)}, {swift_str(l)})" for v, l in o.get("choices", []))
        sources = ", ".join(swift_str(s) for s in o["sources"])
        out.append(f'        ConfigOption(key: {swift_str(o["key"])}, title: {swift_str(o.get("title", ""))}, '
                   f'kind: .{o["kind"]}, defaultValue: {swift_str(o["default"])}, '
                   f'category: {swift_str(o["category"])}, note: {swift_str(o["note"])}, '
                   f'choices: [{choices}], sources: [{sources}]'
                   + (f', testDefault: {swift_str(o["testDefault"])}' if o.get("testDefault") else "")
                   + (f', testGames: {swift_str(o["testGames"])}' if o.get("testGames") else "") + '),')
    out.append("    ]")
    out.append("")
    out.append("    static let generated: [ConfigOption] = {")
    out.append("        var all: [ConfigOption] = []")
    out.append(f"        all.reserveCapacity({len(opts)})")
    for n in range(nchunks):
        out.append(f"        all += generatedPart{n}")
    out += ["        return all", "    }()", "}", ""]
    return "\n".join(out)


def main():
    text = render(scan())
    if "--check" in sys.argv:
        cur = open(OUT).read() if os.path.exists(OUT) else ""
        if cur != text:
            print("ConfigCatalog.generated.swift is out of date: run build/tools/gen-config-catalog.py")
            return 1
        print("ConfigCatalog.generated.swift is current")
        return 0
    open(OUT, "w").write(text)
    print(f"wrote {OUT}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
