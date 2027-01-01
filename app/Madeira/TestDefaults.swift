// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  (test-defaults) the maintainer's rule 3, Dec 9 2026 (job T; replaces Dec 6 "every fix ON"): in INTERNAL TEST builds a risky
//  or game-specific fix is OFF and starts ON only for its games; only pure logging / inert features are ON for every
//  game. Public builds keep the normal defaults.
//
//  The public-ID IPA is a restamp of the SAME binary (bundle id only), so the choice keys off a build stamp, not the
//  code: Info.plist `MadeiraTestBuild` = 1 in the internal iPhone/iPad IPAs, 0 (or absent) in the public restamp
//  (build/tools/set-test-build-stamp.sh, like MadeiraSharedConfigsKey). Absent = public = nothing changes.
//
//  Which switches: catalog options with a `testDefault` (build/tools/gen-config-catalog.py OVERLAY, rendered into
//  ConfigCatalog.generated.swift). Only `env.NAME` options with MADEIRA_*/FEX_*/DXMT_* names, and only short plain
//  values (1, 3, stub, a byte count): no spaces, no quotes, at most 16 characters.
//
//  How: at app start, right after KillList.apply and before anything reads a switch, each one is put in the process
//  environment with setenv(NAME, value, overwrite = 0). That is the lowest priority there is:
//    - a line in madeira.cfg (`env.NAME = 0`) wins: such a name is skipped here, and the cfg export overwrites anyway;
//    - a line in a game's own config wins (exported with overwrite at launch);
//    - the team's kill list wins (it ran first and set "0"; overwrite = 0 keeps it);
//    - names the launch sets per game (WineProcessBridge per_launch) are never touched.
//  Per game: such an option has
//  testGames ("exe:re9.exe steam:311210"); it is not set at app start but at each launch (applyForGame, from
//  LibraryEntry.applyEnvironment): set for a matching game, removed again for the next game if this set it. A config
//  line, the game's own lines and the kill list still win.
//  Off: env.MADEIRA_TEST_DEFAULTS = 0 (madeira.cfg) makes a test build read the public defaults.
//  Logs: [test-defaults] ...
//
//  (game-fixes-auto) the maintainer, Dec 20 2026 ("yes" to: fixes turn on by themselves for their own game, so players stop
//  asking him for config lines). In EVERY build, public too: at each launch a fix written for named games (the catalog
//  option's testGames, plus `moreGames` below for fixes that have a game but no test row) is turned ON for those games
//  only, matched by the program's file name or Steam app id. Traces and test-only diagnosis are never turned on this
//  way (`notForPlayers` and the trace name test). Same priority as the per-game test defaults: madeira.cfg's own line,
//  the game's own config line (env.NAME = 0 turns that fix off for that game) and the team's kill list all win.
//  A public build's "untested, start off" value (publicOff) is the one value this may replace, for its own game only.
//  Off: env.MADEIRA_GAME_FIXES_AUTO = 0 (madeira.cfg). Log: [game-fixes-auto] for this game ON: NAME=value ...

import Foundation

enum TestDefaults {
    /// Info.plist MadeiraTestBuild: 1 (string, number or bool) = internal test build. Anything else = public.
    static func isTestStamp(_ info: [String: Any]?) -> Bool {
        switch info?["MadeiraTestBuild"] {
        case let s as String: return s.trimmingCharacters(in: .whitespaces) == "1"
        case let n as NSNumber: return n.intValue == 1
        case let b as Bool: return b
        default: return false
        }
    }
    static let isTestBuild = isTestStamp(Bundle.main.infoDictionary)
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_TEST_DEFAULTS") }

    /// Names the launch exports per game and WineProcessBridge.m treats "already set" as the game's own choice
    /// (per_launch): a test default there would hide madeira.cfg's line. Never touched.
    static let perLaunch: Set<String> = ["MADEIRA_DESKTOP", "MADEIRA_FASTSYNC", "MADEIRA_FASTSYNC_SEM", "MADEIRA_CPU_COUNT",
        "DXMT_D9_ANISO_LIMIT", "FEX_X87REDUCEDPRECISION", "MADEIRA_VDCFG_PATH", "MADEIRA_DINPUT_PAD", "MADEIRA_FEX_AVX",
        "MADEIRA_FRAMEGEN", "DXMT_ENABLE_NVEXT", "DXMT_WSI_MONITOR_IDENTITY", "DXMT_WSI_MODE_TABLE",
        "MADEIRA_GPU_VENDOR", "MADEIRA_GPU_DEVICE", "MADEIRA_GPU_NAME", "MADEIRA_SESSION_HZ"]
    /// Plumbing a test default must never flip (same idea as KillList.neverKill).
    static let never: Set<String> = ["MADEIRA_TEST_DEFAULTS", "MADEIRA_KILLLIST", "MADEIRA_ENV_LOCKED", "MADEIRA_CFG_GAME",
                                     "MADEIRA_DOCK_CLIENT_SERVICE"]   // only the player turns it on (SteamService)

    /// A name this may set: MADEIRA_/FEX_/DXMT_ then capitals, digits and underscores; not plumbing, not per launch.
    static func safeName(_ name: String) -> Bool {
        guard ["MADEIRA_", "FEX_", "DXMT_"].contains(where: { name.hasPrefix($0) }), name.count <= 70,
              !never.contains(name), !perLaunch.contains(name) else { return false }
        return name.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
    }

    /// A value this may set: 1-16 of A-Z a-z 0-9 . _ -
    static func safeValue(_ v: String) -> Bool {
        (1...16).contains(v.count) && v.unicodeScalars.allSatisfy {
            ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0) || ".-_".unicodeScalars.contains($0)
        }
    }

    /// (NAME, value) for every catalog option with a test default; perGame picks the per-game traces instead.
    static func wanted(_ options: [ConfigOption], perGame: Bool = false) -> [(name: String, value: String)] {
        options.compactMap { o in
            guard !o.testDefault.isEmpty, o.key.hasPrefix("env."), o.testGames.isEmpty != perGame else { return nil }
            let name = String(o.key.dropFirst(4))
            guard safeName(name), safeValue(o.testDefault) else { return nil }
            return (name, o.testDefault)
        }
    }

    /// Start of the app, after KillList.apply, before any switch is read. Writes to stderr (LogStore is not up yet).
    static func apply(isTest: Bool = isTestBuild, enabled: @autoclosure () -> Bool = enabled,
                      options: [ConfigOption] = ConfigCatalog.generated,
                      cfgLine: (String) -> String? = { MadeiraConfig.get($0) },
                      set: (String, String) -> Void = { setenv($0, $1, 0) }) {
        guard isTest else {
            applyPublicOff(cfgLine: cfgLine, current: { getenv($0).map { String(cString: $0) } }, set: set)
            say("[test-defaults] public build (MadeiraTestBuild is not 1): normal defaults; untested fixes off: "
                + publicOff.joined(separator: " "))
            return
        }
        guard enabled() else { say("[test-defaults] test build, but env.MADEIRA_TEST_DEFAULTS = 0: normal defaults"); return }
        var on: [String] = []
        for (name, value) in wanted(options) {
            // The player's line in madeira.cfg wins; leave the environment alone so native readers see only it.
            guard cfgLine("env." + name) == nil else { continue }
            set(name, value)
            on.append("\(name)=\(value)")
        }
        say("[test-defaults] test build: \(on.count) queued fix\(on.count == 1 ? "" : "es") ON unless a config line says otherwise: "
            + on.joined(separator: " "))
    }

    /// (208, 209) Fixes with no recorded device test, and switches added after build 184, start OFF in public builds. `env.NAME = 1` in madeira.cfg or in a
    /// game's own config turns one on. Internal test builds are unchanged.
    static let publicOff = ["MADEIRA_AARCH64_D3DCOMPILER", "MADEIRA_GETCTX_NULL", "MADEIRA_CS2_VOLATILE_STRIP",
                            // (209) added after build 184
                            "MADEIRA_POINTER_PREMOVE",
                            "MADEIRA_QUEUE_KEEP_UPS",
                            "MADEIRA_ALLOW_ARM64_ENTRIES",
                            "MADEIRA_EXTERNAL_STAT_VALIDATE",
                            "MADEIRA_DOCK_GAME_ALIVE_GRACE",
                            "MADEIRA_DOCK_INSTALL_DIR_SAMEFILE",
                            // (switches-237-defaults) Repairs new in 237 that could change a game that works today (the maintainer, Dec 23 2026 9:18 PM MT:
                            // off, and on per game when its log shows the need). Each one's reason: the build notes.
                            "MADEIRA_D3D12_VIEWPORT_ARRAYS", "MADEIRA_D3D12_COPY_BC_BLOCKS", "MADEIRA_DXMT_SHADER_FIXES", "MADEIRA_D3D9_VARYINGS",
                            "MADEIRA_D3D9_BLOCK_CONSTANTS", "MADEIRA_D3D9_CLEAR_SRGB", "MADEIRA_DXMT_HOOK_ONCE", "MADEIRA_DXMT_NULL_SAMPLER",
                            "MADEIRA_DXMT_UAV_ONLY_SIZE", "MADEIRA_DXMT_CLEAR3D_ONCE", "MADEIRA_KK_REAL_FORMATS", "MADEIRA_KK_PLAIN_TEMPS",
                            "MADEIRA_VK_SWAPCHAIN_CHAIN", "MADEIRA_WINDOW_NO_FADE", "MADEIRA_ZINK_BATCH_SIZE", "MADEIRA_OPENSSL_OLD_SHA",
                            "MADEIRA_QPC_TIGHT_SYNC", "MADEIRA_MOUSE_POINTER_OWN", "MADEIRA_DINPUT_PAD_GUIDS", "MADEIRA_WOW_HOOK_CHAIN",
                            "MADEIRA_AUDIO_VOLUME", "MADEIRA_AUDIO_QPC", "MADEIRA_FOREGROUND_RETURN", "MADEIRA_KEY_REPEAT_STOP",
                            "MADEIRA_DINPUT_QUIET_ACQUIRE", "MADEIRA_INPUT_INTERNAL_SKIP", "MADEIRA_FEX_FIST_RANGE", "MADEIRA_FEX_SMC_LATE_STATE",
                            "MADEIRA_FEX_TRAP_SIBLING", "MADEIRA_FEX_SMALL_REPAIRS", "MADEIRA_FEX_EARLY_TRAP", "MADEIRA_MEM_SMALL_REPAIRS",
                            // (switches-238-defaults) New in 238: it changes how every file is asked about, in games that work today.
                            "MADEIRA_XATTR_ONE_LIST",
                            // (switches-238-defaults rev 2) Effect files: every shader after the first comes out different, also in games that work.
                            "MADEIRA_FX_FRESH_SHADERS",
                            // (switches-238-defaults rev 3) Where FEX's code tracker keeps its lists, in every game; on for the two games that froze.
                            "MADEIRA_FEX_TRACKER_OWN_HEAP",
                            // (switches-238-defaults rev 4) When VirtualProtect hands back the old protection, in every 32-bit program.
                            "MADEIRA_WOW_OLDPROT_AFTER"]
    static func applyPublicOff(cfgLine: (String) -> String? = { MadeiraConfig.get($0) },
                               current: (String) -> String? = { getenv($0).map { String(cString: $0) } },
                               set: (String, String) -> Void = { setenv($0, $1, 0) }) {
        for name in publicOff where cfgLine("env." + name) == nil {
            // (game-fixes-auto) Only a "0" this put there may later be replaced for the fix's own game; a "0" the kill
            // list set first stays.
            if current(name) == nil { publicOffMine.insert(name) }
            set(name, "0")
        }
    }
    /// (game-fixes-auto) publicOff names whose "0" came from applyPublicOff, not from the kill list.
    nonisolated(unsafe) private static var publicOffMine = Set<String>()

    // MARK: per-game traces (job L change)

    /// True when a testGames list ("exe:a.exe exe:b.exe steam:123") names this game: exe by file name, case-insensitive.
    static func matches(_ games: String, exe: String, steamAppID: Int?) -> Bool {
        let name = (exe as NSString).lastPathComponent.lowercased()
        let folder = "/" + exe.replacingOccurrences(of: "\\", with: "/").lowercased()
        for token in games.split(whereSeparator: { $0 == " " || $0 == "," }) {
            // (dispatcher-queue) "%20" in an exe: token stands for a space ("exe:Microsoft%20Bubble.exe"): tokens are split on spaces.
            if token.hasPrefix("exe:"), !name.isEmpty,
               token.dropFirst(4).lowercased().replacingOccurrences(of: "%20", with: " ") == name { return true }
            if token.hasPrefix("steam:"), let id = steamAppID, Int(token.dropFirst(6)) == id { return true }
            // (mcd2-xbox-launcher) "dir:XboxGames/Minecraft%20Dungeons%20II": any program under that folder of the library, for a
            // game whose library entry is a starter with a common name (Dungeons.exe, both Minecraft Dungeons games).
            if token.hasPrefix("dir:"), token.count > 4,
               folder.contains("/" + token.dropFirst(4).lowercased().replacingOccurrences(of: "%20", with: " ") + "/") { return true }
        }
        return false
    }

    /// Names applyForGame set for the current game (removed again before the next one).
    private static var setForGame = Set<String>()
    private static let gameLock = NSLock()

    /// At each launch (LibraryEntry.applyEnvironment, before the config export): turn this game's traces on, and take
    /// the previous game's back off. Never over a value this did not set (madeira.cfg, the kill list, a session's own).
    static func applyForGame(exe: String, steamAppID: Int?, isTest: Bool = isTestBuild, enabled: @autoclosure () -> Bool = enabled,
                             auto: @autoclosure () -> Bool = autoFixes,
                             options: [ConfigOption] = ConfigCatalog.generated,
                             cfgLine: (String) -> String? = { MadeiraConfig.get($0) },
                             current: (String) -> String? = { getenv($0).map { String(cString: $0) } },
                             set: (String, String) -> Void = { setenv($0, $1, 1) }, unset: (String) -> Void = { unsetenv($0) }) {
        gameLock.lock(); defer { gameLock.unlock() }
        for name in setForGame { unset(name) }
        setForGame.removeAll()
        // A config line's env value from the last launch may have been taken back off: put the public off value back.
        if !isTest { applyPublicOff(cfgLine: cfgLine, current: current, set: { if current($0) == nil { set($0, $1) } }) }
        if isTest && enabled() {
            var on: [String] = []
            for o in options where !o.testGames.isEmpty {
                guard let w = wanted([o], perGame: true).first, matches(o.testGames, exe: exe, steamAppID: steamAppID),
                      cfgLine("env." + w.name) == nil, current(w.name) == nil else { continue }
                set(w.name, w.value)
                setForGame.insert(w.name)
                on.append("\(w.name)=\(w.value)")
            }
            if !on.isEmpty { sayGame("[test-defaults] test build: for this game ON: " + on.joined(separator: " ")) }
        }
        // (game-fixes-auto) every build: the fixes written for this game.
        guard auto() else { return }
        var on: [String] = []
        for w in autoWanted(options) where matches(w.games, exe: exe, steamAppID: steamAppID) {
            guard cfgLine("env." + w.name) == nil else { continue }
            if let v = current(w.name) {
                // Already set: by the test defaults above, a session's own value, the kill list, or the public "0".
                // Only the public "0" this file set itself gives way, and only to the fix's own value.
                guard !isTest, v == "0", publicOffMine.contains(w.name), v != w.value else { continue }
            }
            set(w.name, w.value)
            setForGame.insert(w.name)
            on.append("\(w.name)=\(w.value)")
        }
        if !on.isEmpty {
            sayGame("[game-fixes-auto] for this game ON: " + on.joined(separator: " ")
                + " (env.NAME = 0 in the game's own config turns one off; env.MADEIRA_GAME_FIXES_AUTO = 0 turns this off)")
        }
    }

    // MARK: fixes ON for their own games in every build (game-fixes-auto)

    /// env.MADEIRA_GAME_FIXES_AUTO = 0 in madeira.cfg: no fix is turned on by itself for its game (as in 222).
    static var autoFixes: Bool { MadeiraConfig.flag("MADEIRA_GAME_FIXES_AUTO") }

    /// Per-game test rows that are traces or test-only diagnosis: never turned on for players. (Names with TRACE, CENSUS,
    /// _LOG, _SCAN, _DUMP or _PROBE are traces too, see isTraceName.)
    static let notForPlayers: Set<String> = [
        "MADEIRA_HIDE_WINE_EXPORTS",   // "Test only": hides Wine's version lookups, Overwatch 2 diagnosis
        "FEX_MULTIBLOCK",              // 0 = slower; part of the Overwatch 2 test config, not a fix
        "MADEIRA_FREE_ORIGIN32",       // BioShock, log only
        "MADEIRA_GUEST_REGMEM",        // RE Requiem, log only
        "MADEIRA_ILLEGAL_OWNER",       // Roblox Studio, "Trace: who owns ..."
    ]
    static func isTraceName(_ name: String) -> Bool {
        ["TRACE", "CENSUS", "_LOG", "_SCAN", "_DUMP", "_PROBE"].contains { name.contains($0) }
    }

    /// Fixes written for named games that have no per-game test row (game-fixes.tsv / GameFixToggles rows with one env
    /// line). exe:/steam: tokens as in testGames. Used only when the build's catalog has the switch.
    static let moreGames: [(name: String, value: String, games: String)] = [
        // 235, the maintainer's card (features + repairs on, riskier engine changes off except in their own games):
        ("MADEIRA_QPC_SPIN_GAPS", "1", "steam:495420 steam:374320 steam:1718570 steam:2868840 steam:3607440 steam:2131650"),   // qpc-spin-relief-2 games
        ("MADEIRA_X64_IMAGE_AUTO_RUN", "1", "exe:P5R.exe exe:JWE.exe exe:jwe2.exe exe:NeedForSpeedHeat.exe steam:1222680 exe:SonicRacingCrossWorlds.exe exe:SonicRacingCrossWorldsSteam.exe steam:2486820 exe:Undisputed.exe steam:1451190 exe:Minecraft.Windows.exe steam:1687950 steam:648350 steam:1244460"),   // x64-image-auto-run: Persona 5 Royal, Jurassic World Evolution 1 and 2; x64-image-auto-run-games: Need for Speed Heat, Sonic Racing: CrossWorlds, Undisputed, Minecraft for Windows
        ("MADEIRA_DXMT_DYN_KEEP_MB", "256", "exe:fifa.exe exe:fut12go.exe"),                                // FIFA 12
        // hades-vcruntime: the Game Pass copy of Hades brings Microsoft's vcruntime140.dll but no msvcp140.dll. Our msvcp140 then
        // jumps to its own first byte and the game closes in a second (Crysis 3 Remastered's stop, same line in its list).
        // alan-wake-start: Alan Wake Remastered (Epic) stops at the same place (0.3.6, "[wild-exec] #1 ... in system DLL MSVCP140.dll +0x0").
        ("MADEIRA_APP_DLL_SHADOW", "vcruntime140.dll", "exe:Hades.exe exe:Game_f_x64_EOS.exe"),                // Hades, Alan Wake Remastered
        ("MADEIRA_EC_NATIVE_NOWRITE", "1", "exe:hades2.exe steam:1145350 dir:XboxGames/Hades%20II"),                                   // Hades II mods
        ("MADEIRA_ICMP_CTX_FIX", "1", "exe:RobloxStudioBeta.exe exe:RobloxPlayerBeta.exe exe:RobloxStudioInstaller.exe"),   // Roblox
        // dxbc-slots-list: these games' Direct3D 12 shaders are DXBC (shader model 5) in player logs, and every such run drew
        // empty colour tables: the runtime binds buffers 29/30/16, the compiler reads 0/1/2. SMT V demo, Sonic Racing: CrossWorlds,
        // Hi-Fi RUSH, Dead Space (2023), Resident Evil 7, Pacific Drive, Kena, Escape the Backrooms.
        // dynasty-warriors-origins: player logs show Direct3D 12 SM5/DXBC with cbTable=29 argTable=30 and no picture.
        // Candidates, same shaders but the black picture not proven to come from this: Dead Space, Resident Evil 7, Spider-Man Remastered, Elden Ring.
        ("MADEIRA_D3D12_DXBC_SLOTS", "1", "exe:SonicRacingCrossWorlds.exe exe:SonicRacingCrossWorldsSteam.exe exe:SonicRacingCrossWorldsDemo.exe steam:2486820 steam:3601140 exe:SMT5V.exe exe:SMT5V-Win64-Shipping.exe steam:1875830 exe:Hi-Fi-RUSH.exe steam:1817230 exe:Dead%20Space.exe steam:1693980 exe:re7.exe steam:418370 exe:PenDriverPro.exe exe:PenDriverPro-Win64-Shipping.exe steam:1458140 exe:Kena.exe exe:Kena-Win64-Shipping.exe steam:1954200 exe:Spider-Man.exe steam:1817070 exe:eldenring.exe steam:1245620 steam:1943950 exe:DWORIGINS.exe steam:2384580"),
        ("MADEIRA_D3D12_ROOT_BUF_LEN", "1", "exe:SonicRacingCrossWorlds.exe exe:SonicRacingCrossWorldsSteam.exe exe:SonicRacingCrossWorldsDemo.exe steam:2486820 steam:3601140 exe:SMT5V.exe exe:SMT5V-Win64-Shipping.exe steam:1875830 exe:Hi-Fi-RUSH.exe steam:1817230 exe:Dead%20Space.exe steam:1693980 exe:re7.exe steam:418370 exe:PenDriverPro.exe exe:PenDriverPro-Win64-Shipping.exe steam:1458140 exe:Kena.exe exe:Kena-Win64-Shipping.exe steam:1954200 exe:Spider-Man.exe steam:1817070 exe:eldenring.exe steam:1245620 steam:1943950"),
        ("MADEIRA_D3D12_PLAIN_CUBE", "1", "exe:SonicRacingCrossWorlds.exe exe:SonicRacingCrossWorldsSteam.exe exe:SonicRacingCrossWorldsDemo.exe steam:2486820 steam:3601140 exe:SMT5V.exe exe:SMT5V-Win64-Shipping.exe steam:1875830 exe:Hi-Fi-RUSH.exe steam:1817230 exe:Dead%20Space.exe steam:1693980 exe:re7.exe steam:418370 exe:PenDriverPro.exe exe:PenDriverPro-Win64-Shipping.exe steam:1458140 exe:Kena.exe exe:Kena-Win64-Shipping.exe steam:1954200 exe:Spider-Man.exe steam:1817070 exe:eldenring.exe steam:1245620 steam:1943950"),
        // roblox-installer-handoff: the installer starts Studio and exits; the session must go on with Studio.
        // + unity-short-map: Epic's starter exits after ~1 s (Graveyard Keeper). ONE row per name: the first row wins.
        ("MADEIRA_WAIT_CHILDREN", "1", "exe:RobloxStudioInstaller.exe exe:EOSBootstrapper.exe"),
        // Log only: more of Studio's own error lines than the default 64. Every line (MADEIRA_GUEST_LOG = all) only in test builds.
        ("MADEIRA_GUEST_LOG_LIMIT", "2000", "exe:RobloxStudioInstaller.exe exe:RobloxStudioBeta.exe"),
        // system-msvcrt: the game's folder holds Windows XP's msvcrt.dll, which does not start here ("msvcrt.dll" failed to initialize).
        ("MADEIRA_SYSTEM_MSVCRT", "1", "exe:splintercell3.exe steam:13570"),
        // dxmt-bc-astc: 6 GB iPhones store these games' compressed textures 4 to 8 times bigger (player logs with BC = NO, most
        // ended at 3.9 to 4.09 of 4096 MB). Does nothing on an iPhone 15 Pro or newer, whose GPU samples them as they are.
        ("MADEIRA_DXMT_BC_ASTC", "1", "exe:SlimeRancher.exe steam:433340 exe:TheLongDrive.exe steam:1017180 exe:UltimateChickenHorse.exe steam:386940 exe:DREDGE.exe exe:F1_2013.exe exe:t6zm.exe exe:GH.exe exe:FSD-Win64-Shipping.exe steam:548430 steam:1562430 steam:223670 exe:Planet%20Crafter.exe steam:1284190 exe:TheForest.exe steam:242760 exe:Schedule%20I.exe steam:3164500 exe:Hollow%20Knight%20Silksong.exe steam:1030300 exe:Drift%20Legends%202.exe steam:3664010 exe:The%20Park%20Keeper.exe steam:5484380"),
        // (bc-astc-list-2) The last six ended at 3972 to 4089 of 4096 MB; none of them copies or updates these textures while it runs.
        // (hunt-lists-drives) The Long Drive is 1017180; 1030300, here before, is Hollow Knight: Silksong.
        // dxmt-ring-trim: these logs held 160 to 580 MB of finished upload blocks.
        // (ring-trim-list) Denshattack! held 2628 MB, The Wolf Among Us Remastered 1320 MB, Euro Truck Simulator 2 840 MB when iOS
        // was about to end Madeira.
        ("MADEIRA_DXMT_RING_TRIM", "1", "exe:TheLongDrive.exe steam:1017180 exe:UltimateChickenHorse.exe steam:386940 exe:GH.exe exe:deadlock.exe steam:1422450 steam:1284190 steam:1313140 exe:BeamNG.drive.x64.exe steam:284160 exe:hoi4.exe exe:left4dead2.exe exe:MudRunner.exe exe:NieRAutomata.exe exe:oriwotw.exe steam:1057090 exe:PEAK.exe exe:hollow_knight.exe exe:SlimeRancher.exe steam:433340 exe:SlimeRancher2.exe exe:WaterparkSimulator.exe exe:BREACHLINE.exe exe:FSD-Win64-Shipping.exe steam:548430 exe:Denshattack_Proto-Win64-Shipping.exe steam:2524850 exe:TheWolfAmongUsRemastered.exe steam:227300 steam:394360 steam:550 steam:675010 steam:524220 steam:3527290 steam:367520 steam:1657630 steam:5393860 steam:3884860"),
        ("MADEIRA_SYSTEM_DPI_96", "1", "exe:portal2.exe steam:620"),                                          // Portal 2
        ("MADEIRA_FEX_SMC_CROSSPAGE", "1", "steam:108600 steam:641990 steam:1313140"),                        // Zomboid, Escapists 2, Cult of the Lamb
        // web-window: Bambu Studio's home page and sign-in, which need WebView2 (a player's report).
        ("MADEIRA_WEB_WINDOW", "1", "exe:bambu-studio.exe"),
        ("MADEIRA_WEBVIEW2_NO_SANDBOX", "1", "exe:Battle.net.exe exe:Overwatch.exe exe:Overwatch_loader.exe steam:2357570"),
        ("MADEIRA_AARCH64_D3DCOMPILER", "1", "exe:BeamNG.drive.x64.exe steam:284160"),                        // BeamNG (publicOff)
        ("MADEIRA_X64_HOOK_MIRROR", "1", "exe:GK12.exe steam:2401970"),                                       // Ace Attorney Investigations Collection
        // (dispatcher-queue) Wine had no Windows.System.DispatcherQueue; the game's ad SDK ends its bootstrap ("Error initializing
        // dispatcher queue", then "Intentionally caused fatal error"). Microsoft Bubble (Xbox, Unity), 0.2.233 Xbox 1 log Dec 23.
        ("MADEIRA_DISPATCHER_QUEUE", "1", "exe:Microsoft%20Bubble.exe"),
        // (thread-fault-isolate) NVIDIA's GfeSDK.dll uses a lock it already freed; its own thread ends instead of the game (3 logs on 235).
        ("MADEIRA_THREAD_FAULT_ISOLATE", "GfeSDK.dll", "exe:TEKKEN%207.exe exe:TekkenGame-Win64-Shipping.exe steam:389730"),
        ("MADEIRA_CS2_VOLATILE_STRIP", "1", "exe:cs2.exe steam:730"),                                         // Counter-Strike 2 (publicOff)
        // (pool-reserve-lend) DLLs refused with room left: Blender, Dawn of Defiance, Demon Slayer (Hinokami Chronicles), Poppy Playtime.
        ("MADEIRA_POOL_RESERVE_LEND", "1", "exe:blender.exe steam:2059530 steam:1490890 exe:APK-Win64-Shipping.exe exe:Poppy_Playtime-Win64-Shipping.exe steam:1721470 steam:365670"),
        // (video-auto-games) Movies. Unreal games: "LogWmfMedia: Failed to load mfplay.dll" turned every Windows movie off.
        // (asphalt-mfplay) Asphalt Legends' own exe imports MFPlay.DLL and ends with 0xC0000135 before its window without it.
        ("MADEIRA_OPTIN_DLLS", "mfplay", unrealMovies + " exe:Asphalt9_Steam_x64_rtl.exe steam:1815780"),
        ("MADEIRA_WG_64BIT", "1", unrealMovies + " " + unityMovies),
        ("MADEIRA_WG_VIDEO_FORMAT", "argb32", unityMovies),
        ("MADEIRA_D3D11_NO_VIDEO_DEVICE", "1", unityMovies),
        // syscall-out-guard: died in the first store of NtOpenThreadToken / NtProtectVirtualMemory ("Exception: Code: 202")
        ("MADEIRA_SYSCALL_OUT_GUARD", "1", "exe:StageTour.exe steam:4452700 exe:Sky.exe steam:2325290 exe:Dungeons-Win64-Shipping.exe steam:1672970"),
        // getctx-x18: Unity's collector got the emulator stack's address as a thread's Rsp
        ("MADEIRA_GETCTX_X18", "1", "steam:5064170 exe:Go%20Next.exe exe:SeaOfStars.exe steam:1244090 exe:Annihilated.exe steam:2638080 exe:SonsOfTheForest.exe steam:1326470 exe:Drift%20Racing%20Online.exe steam:635260 exe:Totally%20Reliable%20Delivery%20Service.exe exe:AEONS_ECHO.exe steam:2832330 steam:1569580 exe:BLUE%20PRINCE.exe steam:2828020 exe:Citystate%20Metropolis.exe steam:1011670"),
        // the same games: read a suspended thread's registers fresh
        ("MADEIRA_CTX_REFRESH_64", "1", "steam:5064170 exe:Go%20Next.exe exe:SeaOfStars.exe steam:1244090 exe:Annihilated.exe steam:2638080 exe:SonsOfTheForest.exe steam:1326470 exe:Drift%20Racing%20Online.exe steam:635260 exe:Totally%20Reliable%20Delivery%20Service.exe exe:AEONS_ECHO.exe steam:2832330 steam:1569580 exe:BLUE%20PRINCE.exe steam:2828020 exe:Citystate%20Metropolis.exe steam:1011670"),
        // heap-tail-keep: 16384 rounds of one 256 KB buffer in its first seconds
        ("MADEIRA_HEAP_TAIL_KEEP", "1", "exe:RocketLeague.exe steam:252950 dir:rocketleague/Binaries"),
        // late-winrt-classes: DataTransferManager and JsonArray were not found
        ("MADEIRA_LATE_WINRT_CLASSES", "1", "exe:Minecraft.Windows.exe"),
        // stack-low-alias: a PhysX DLL cuts a stack address to 32 bits
        ("MADEIRA_STACK_LOW_ALIAS", "1", "exe:GG2Game.exe steam:511740"),
        // d3d12-bundles: CreateCommandAllocator for bundles was refused, then a read through a null pointer
        ("MADEIRA_D3D12_BUNDLES", "1", "exe:KINGDOM%20HEARTS%20HD%201.5+2.5%20ReMIX.exe steam:2552430"),
        // d3d12-rgb10a2-uint: Metal refused the 8-bone characters' vertex shaders (bone numbers packed as 10:10:10:2)
        ("MADEIRA_D3D12_RGB10A2_UINT", "1", "exe:PRAGMATA.exe steam:3357650 exe:re9.exe steam:3764200 exe:re9demo.exe steam:4459100"),
        // terminate-busy-thread: a thread the game terminated kept a core and a 64 MB code buffer to the end of the run
        ("MADEIRA_TERMINATE_BUSY", "1", "exe:P5R.exe steam:1687950"),
        // kuser-inline: 6 million faults on 0x7ffe0000 in one start
        ("MADEIRA_FEX_KUSER_INLINE", "1", "exe:SHINOBI_AOV.exe steam:2361770"),
        // trackpad-auto-look: Source puts the pointer back in the middle every frame, so positions never turned the camera
        ("MADEIRA_TRACKPAD_AUTO_LOOK", "1", "exe:portal2.exe steam:620"),
        // switches-237-defaults: written for these games, off for the rest
        ("MADEIRA_D3D9_VARYINGS", "1", "steam:41000"),                  // Serious Sam HD: The First Encounter
        ("MADEIRA_OPENSSL_OLD_SHA", "1", "steam:521890 steam:851890"),  // Hello Neighbor, Gal*Gun 2
        // duet2-own-games: Java threads hit a retired method thousands of times (a stale jump); a film decoder that dropped
        // pictures just before the crash. Leads, not proven for these games.
        ("MADEIRA_FEX_LINK_RECHECK", "1", "steam:108600"),
        ("MADEIRA_WG_AVC_REFUSE", "1", "exe:Yakuza5.exe steam:1105510"),
        // report-trace, log only: the games whose reports of Dec 2026 still have no proven cause
        ("MADEIRA_REPORT_TRACE", "1", "steam:307690 steam:1912410 steam:1551360 steam:4066520 steam:108600 steam:233860 steam:7670 steam:3192310 steam:34190 steam:21090 steam:322170 steam:3601140 steam:5471710 steam:2215260 steam:3905010 steam:21690 steam:264710 steam:5064170 steam:620 steam:1245620 steam:230290 steam:2486820 steam:1048290 steam:287700 exe:sdhdship.exe exe:ProjectZomboid64.exe exe:Samorost3.exe exe:kenshi_x64.exe exe:Bioshock.exe exe:Minecraft.Windows.exe exe:Microsoft%20Bubble.exe exe:X-Plane%2011%20Installer.exe exe:FarmingSimulator2019Game.exe exe:GeometryDash.exe exe:OPGG.exe exe:re9demo.exe exe:MyLittlePony_x64.exe exe:Go%20Next.exe exe:mgsvtpp.exe exe:Subnautica.exe exe:dirttown.exe exe:Scott.exe"),
        // dxmt-query-watchdog: WRC 9, Counter-Strike: Source
        ("DXMT_QUERY_TS_WATCHDOG", "1", "exe:wrc9.exe steam:1267540"),
        // dxmt-modes-any-bpp: Crash Bandicoot N. Sane Trilogy
        ("DXMT_MODE_LIST_ANY_BPP", "1", "steam:731490"),
        // dxmt-rottr-backbuffer: Rise of the Tomb Raider
        ("MADEIRA_ROTTR_BACKBUFFER", "1", "exe:ROTTR.exe steam:391220"),
        // wine-d3dx9-effect-compiler: Mini Ninjas
        ("MADEIRA_D3DX9_EFFECT_COMPILER", "1", "exe:ninja.exe steam:35000"),
        // fex-callret-small: GTA V (both versions), Far Cry 3
        ("MADEIRA_FEX_CALLRET_RESERVE_KB", "64", "steam:3240220 steam:271590 steam:220240"),
        // ntdll-hint-storm: Spelunky 2
        ("MADEIRA_HINT_STORM_N", "4096", "exe:spel2.exe steam:418530"),
        // ntdll-wow-alloc-inside: The Binding of Isaac: Repentance
        ("MADEIRA_WOW_ALLOC_INSIDE", "1", "exe:isaac-ng.exe steam:250900"),
        // ntdll-x64-nocopy-dataimp: Poppy Playtime, The Witcher 3, Cyberpunk 2077
        ("MADEIRA_X64_NOCOPY_DATAIMP", "1", "steam:1721470 steam:292030 steam:1091500 exe:REDprelauncher.exe"),
        // ntdll-exe-window-small-main: Titanfall 2
        ("MADEIRA_EXE_WINDOW_SMALL_MAIN", "titanfall2.exe", "exe:Titanfall2.exe steam:1237970"),
        // win32u-report-hz: Hollow Knight: Silksong
        ("MADEIRA_REPORT_HZ", "1", "steam:1030300 dir:XboxGames/Hollow%20Knight_%20Silksong"),
        // ntdll-gl-empty-extensions: Far Cry 4
        ("MADEIRA_GL_EMPTY_EXTENSIONS", "1", "exe:FarCry4.exe steam:298110"),
        // ntdll-kill-reap: Far Cry 3, Far Cry 4
        ("MADEIRA_KILL_REAP", "1", "steam:220240 steam:298110"),
        // input-msg-trace (log only): Peeping Dorm Manager
        ("MADEIRA_INPUT_MSG_TRACE", "1", "exe:Peeping%20Dorm%20Manager.exe"),
        // win32u-display-follow: Dying Light
        ("MADEIRA_DISPLAY_FOLLOW_BORDERLESS", "1", "exe:DyingLightGame.exe steam:239140"),
        // dxmt-swap-retry-bgra8: LEGO City Undercover
        ("MADEIRA_SWAP_RETRY_BGRA8", "1", "steam:578330 exe:LEGOLCUR_DX11.exe"),
        // dxmt-d9-indexed-vertex-range: Resident Evil 4 (2005)
        ("DXMT_D9_VB_RANGE_INDEXED", "1", "steam:254700 exe:bio4.exe"),
        // apiset-older-off-line: Counter-Strike: Source
        ("DXMT_D9_QUERY_LOST_MS", "5000", "steam:240"),
        // switches-238-defaults rev 3 (fex-tracker-own-heap): Path of Exile 2, Potion Craft
        ("MADEIRA_FEX_TRACKER_OWN_HEAP", "1", "steam:2694490 steam:1210320 exe:Potion%20Craft.exe"),
    ]

    /// (video-auto-games) Unreal games whose player logs show mfplay.dll missing. Off for one game: env.MADEIRA_OPTIN_DLLS = 0
    /// and env.MADEIRA_WG_64BIT = 0 in its own config.
    static let unrealMovies = "exe:OAR-Win64-Shipping.exe steam:2551020 exe:NightfallClient-Win64-Shipping.exe steam:1430190 "     // One-armed robber, Killing Floor 3
        + "exe:RSDragonwilds-Win64-Shipping.exe steam:1374490 exe:StateOfDecay2-Win64-Shipping.exe steam:495420 "                 // Dragonwilds, State of Decay 2
        + "exe:Polaris-Win64-Shipping.exe steam:1778820 exe:Denshattack_Proto-Win64-Shipping.exe steam:2524850 "                  // TEKKEN 8, Denshattack!
        + "exe:RaccoonCh1-Win64-Shipping.exe steam:2504480 steam:2402790 exe:PenDriverPro-Win64-Shipping.exe steam:1458140 "      // Indigo Park, Thereafter, Pacific Drive
        + "exe:SandFall-Win64-Shipping.exe steam:1903340 exe:FSD-Win64-Shipping.exe steam:548430 "                                // Clair Obscur, Deep Rock Galactic
        + "exe:AC2-Win64-Shipping.exe steam:805550 exe:FFRS-Win64-Shipping.exe steam:3259780 "                                    // Assetto Corsa Competizione, FF Resonance
        + "exe:Grip-Win64-Shipping.exe steam:396900 steam:1912410 dir:XboxGames/Minecraft%20Dungeons%20II exe:SAOFB-Win64-Shipping.exe steam:626690 "                     // GRIP, Minecraft Dungeons II, SAO Fatal Bullet
        + "steam:2453060 exe:MotorSlice-Win64-Shipping.exe exe:OAC-Win64-Shipping.exe steam:1977530 steam:1721470"               // Dreamcore, MotorSlice, One-armed cook, Poppy Playtime

    /// (video-auto-games) Unity 64-bit games that log "WindowsVideoMedia error 0xc00d36bb": the recipe tested on Silksong and
    /// The Planet Crafter. Off for one game: env.MADEIRA_WG_64BIT = 0 in its own config.
    static let unityMovies = "exe:oriwotw.exe steam:1057090 steam:1313140 exe:FTK.exe"

    /// (NAME, value, games) of every fix this turns on for its own games: catalog per-game rows that are not traces,
    /// then moreGames (only switches the catalog knows, first row of a name wins).
    static func autoWanted(_ options: [ConfigOption]) -> [(name: String, value: String, games: String)] {
        var out: [(name: String, value: String, games: String)] = []
        var seen = Set<String>()
        for o in options where !o.testGames.isEmpty {
            guard let w = wanted([o], perGame: true).first, !notForPlayers.contains(w.name), !isTraceName(w.name),
                  !seen.contains(w.name) else { continue }
            out.append((w.name, w.value, o.testGames)); seen.insert(w.name)
        }
        let known = Set(options.map(\.key))
        for m in moreGames where known.contains("env." + m.name) && !seen.contains(m.name)
            && safeName(m.name) && safeValue(m.value) && !notForPlayers.contains(m.name) {
            out.append(m); seen.insert(m.name)
        }
        return out
    }

    /// True when this build turns `name` = `value` on by itself for this game (the game page hides such a switch).
    static func autoOn(name: String, value: String, exe: String, steamAppID: Int?, auto: Bool = autoFixes,
                       options: [ConfigOption] = ConfigCatalog.generated) -> Bool {
        auto && autoWanted(options).contains { $0.name == name && $0.value == value && matches($0.games, exe: exe, steamAppID: steamAppID) }
    }

    // MARK: [fixes] startup line (job N, part B)

    /// `[fixes] build <N> stamp=<0|1>: <X> on, <Y> off; off: <list>` over the catalog's fix switches (the options with a
    /// test default). A per-game trace counts as on in a test build (it starts for its games) and is listed after.
    /// atLaunch: a game is starting, applyForGame has run, so a per-game switch counts only if it is really set.
    static func fixesLine(build: String, isTest: Bool, enabled: Bool, options: [ConfigOption],
                          cfgLine: (String) -> String?, current: (String) -> String?, atLaunch: Bool = false,
                          auto: Bool = false) -> String {
        var on = 0, off: [String] = [], perGame = 0
        // (game-fixes-auto) a fix turned on for its own games counts like a per-game test default, in every build.
        let autoNames = auto ? Set(autoWanted(options).map(\.name)) : []
        for o in options where !o.testDefault.isEmpty && o.key.hasPrefix("env.") {
            let name = String(o.key.dropFirst(4))
            if let v = cfgLine(o.key) ?? current(name) {
                if ["", "0", "off", "no", "false"].contains(v.lowercased()) { off.append(name) } else { on += 1 }
            } else if !atLaunch && !o.testGames.isEmpty && ((isTest && enabled) || autoNames.contains(name)) {
                perGame += 1; on += 1
            } else if !["", "0", "off", "no", "false"].contains(o.defaultValue.lowercased()) {
                on += 1
            } else {
                off.append(name)
            }
        }
        return "[fixes] build \(build) stamp=\(isTest ? 1 : 0): \(on) on, \(off.count) off; off: "
            + (off.isEmpty ? "none" : off.sorted().joined(separator: ", ")) + (perGame > 0 ? " (\(perGame) of the on are per-game traces)" : "")
    }

    /// Once at app start, after apply(): the build's fix switches as they stand.
    static func logFixes() {
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        say(fixesLine(build: build, isTest: isTestBuild, enabled: enabled, options: ConfigCatalog.generated,
                      cfgLine: { MadeiraConfig.get($0) }, current: { getenv($0).map { String(cString: $0) } }, auto: autoFixes))
    }

    /// In every game's log (the app-start line is written before the log file is open): the switches as this launch has
    /// them. gameLines = the game's own config, which wins over everything.
    static func logFixesForGame(_ gameLines: [String: String]) {
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        sayGame(fixesLine(build: build, isTest: isTestBuild, enabled: enabled, options: ConfigCatalog.generated,
                                      cfgLine: { gameLines[$0] ?? MadeiraConfig.get($0) },
                                      current: { getenv($0).map { String(cString: $0) } }, atLaunch: true))
    }

    private static func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

    /// (fix-lines-to-log) At a game's launch LogStore is up, so these lines go into Madeira's log (the game's own log and
    /// every upload). Written only to stderr before, they were in none of about 500 player logs from 225 and 229, so no
    /// log could show which per-game fixes a launch had on. App-start lines (apply, logFixes) stay on stderr: LogStore is
    /// not up then. env.MADEIRA_FIX_LINES_TO_LOG = 0: stderr only, as before.
    private static func sayGame(_ s: String) {
        guard MadeiraConfig.get("env.MADEIRA_FIX_LINES_TO_LOG") != "0" else { say(s); return }
        LogStore.shared.log(s)
    }
}
