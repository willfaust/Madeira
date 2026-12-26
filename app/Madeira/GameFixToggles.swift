//
//  GameFixToggles.swift
//  Madeira
//
//  (fix-toggles) the maintainer, Dec 19 2026 10:57 PM MT: players can't turn on the per-game fixes we post, because
//  they don't know config lines ("they think they can just go find FIFA 12 and click the option"). He picked the
//  mock-up app-redesign/fix-toggles (Dec 19 11:09 PM MT): the game page's Fixes list gets a "New fixes for this
//  game" section with one plain-words switch per fix written for that game, and a card under Play when there is
//  one the player hasn't looked at yet.
//
//  A switch writes the fix's lines into THIS game's own config (GameProfile, never madeira.cfg), under the comment
//  "# New fix turned on from the game page: <id>", and turning it off takes exactly that block out again.
//  Only fixes this build really has are shown: the switch must be in this build's config catalog
//  (ConfigCatalog.generated, made from the build's own source), and a fix this build already turns on for
//  this game (a test default) is not shown at all.
//
//  env.MADEIRA_FIX_TOGGLES = 0 in madeira.cfg: no section, no card, no "new" count (the game page as in 218).
//  Default: on in every build, public ones too (221: a game page feature, not a risky fix).
//
//  The table below is hand-kept. Add a row when a per-game fix goes into a build; tests/host/check-fix-toggles.py
//  checks every row against the catalog and the build list.
//

import Foundation

enum GameFixToggles {
    struct Line: Equatable {
        let key: String
        let value: String
        var text: String { "\(key) = \(value)" }
    }

    struct Fix: Identifiable, Equatable {
        /// The fix's Fix Book name (fix <id>).
        let id: String
        /// What the switch writes. The first line is the fix's own switch (the one the catalog must know).
        let lines: [Line]
        /// The problem, in the player's words.
        let title: String
        /// What it does, one short sentence.
        let note: String
        /// The first build that has it.
        let build: Int
        /// True once a device run proved it (Fix Book). False shows "Testing".
        let proven: Bool
        /// Which games: Steam app ids, program file names (lower case), words in the game's title (lower case).
        let steam: [Int]
        let exes: [String]
        let words: [String]
        /// Only for games that are not from Steam (the fix applies to another store's copy).
        var notSteam: Bool = false
    }

    static let header = "# New fix turned on from the game page: "

    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_FIX_TOGGLES", fallback: true) }

    private static func one(_ key: String, _ value: String = "1") -> [Line] { [Line(key: key, value: value)] }

    // MARK: The table (hand-kept; check-fix-toggles.py)

    static let table: [Fix] = [
        Fix(id: "child-desktop-reopen",
            lines: [Line(key: "env.MADEIRA_CHILD_DESKTOP_REOPEN", value: "1"), Line(key: "d3d9", value: "wined3d")],
            title: "Game closes a few seconds after it starts",
            note: "Uses Wine's own DirectX 9 and keeps the game's window when it starts.",
            build: 217, proven: false, steam: [], exes: ["fifa.exe", "fut12go.exe"], words: ["fifa 12"]),
        Fix(id: "dyn-keep-mb",
            lines: one("env.MADEIRA_DXMT_DYN_KEEP_MB", "256"),
            title: "Crashes after about a minute of play",
            note: "Keeps fewer old copies of big graphics buffers, so the game doesn't run out of memory.",
            build: 217, proven: false, steam: [], exes: ["fifa.exe", "fut12go.exe"], words: ["fifa 12"]),
        Fix(id: "d3d12-int-rt-noblend",
            lines: one("d3d12-int-rt-noblend"),
            title: "Closes while starting up",
            note: "Turns off blending on a kind of image Metal can't blend.",
            build: 205, proven: false, steam: [3764200], exes: ["re9.exe"], words: ["requiem"]),
        Fix(id: "dxil-dual-source",
            lines: one("dxil-dual-source"),
            title: "Graphics missing or broken",
            note: "Adds a Direct3D 12 blending mode these games' shaders use.",
            build: 205, proven: false, steam: [1962700, 1374490], exes: [],
            words: ["dragonwilds", "subnautica 2", "the complex"]),
        Fix(id: "ec-native-nowrite",
            lines: one("env.MADEIRA_EC_NATIVE_NOWRITE"),
            title: "Crashes at start when mods are installed",
            note: "Stops mod hooks from writing over Madeira's own code.",
            build: 202, proven: false, steam: [1145350], exes: ["hades2.exe"], words: ["hades ii", "hades 2"]),
        Fix(id: "icmp-ctx-double-free",
            lines: one("env.MADEIRA_ICMP_CTX_FIX"),
            title: "Freezes when the network drops",
            note: "Fixes a crash in Wine's network check.",
            build: 205, proven: false, steam: [], exes: ["robloxstudiobeta.exe", "robloxplayerbeta.exe", "robloxstudioinstaller.exe"], words: ["roblox"]),
        Fix(id: "system-dpi-96",
            lines: one("env.MADEIRA_SYSTEM_DPI_96"),
            title: "Cursor can't reach the whole screen",
            note: "Reports a normal screen scale to the game.",
            build: 202, proven: false, steam: [620], exes: ["portal2.exe"], words: ["portal 2"]),
        Fix(id: "fex-smc-crosspage",
            lines: one("env.MADEIRA_FEX_SMC_CROSSPAGE"),
            title: "Long freezes while playing",
            note: "Handles code that changes itself across memory pages without stopping the game.",
            build: 205, proven: false, steam: [108600, 641990, 1313140], exes: [],
            words: ["zomboid", "escapists 2", "cult of the lamb"]),
        Fix(id: "webview2-no-sandbox",
            lines: one("env.MADEIRA_WEBVIEW2_NO_SANDBOX"),
            title: "Battle.net sign-in window stays blank",
            note: "Starts the sign-in window without the sandbox it can't create here.",
            build: 202, proven: false, steam: [], exes: ["battle.net.exe", "battle.net launcher.exe", "overwatch.exe"],
            words: ["battle.net", "battlenet", "overwatch"]),
        Fix(id: "gs-empty-stagein",
            lines: one("env.MADEIRA_GS_EMPTY_STAGEIN"),
            title: "Menus and HUD missing",
            note: "Fixes a Direct3D 12 shader step the game's menus use.",
            build: 204, proven: false, steam: [1245620], exes: ["eldenring.exe"], words: ["elden ring"]),
        Fix(id: "dsound-listener-lock",
            lines: one("env.MADEIRA_DSOUND_LISTENER_LOCK"),
            title: "Crashes with 3D sound",
            note: "Fixes a DirectSound crash when the game moves its listener.",
            build: 205, proven: false, steam: [22380], exes: ["falloutnv.exe"], words: ["new vegas"]),
        Fix(id: "ucrt-attach-order",
            lines: one("env.MADEIRA_UCRT_ATTACH_ORDER"),
            title: "Crashes right at start",
            note: "Starts the game's memory library in the order Windows does.",
            build: 202, proven: false, steam: [], exes: ["robloxstudiobeta.exe", "robloxplayerbeta.exe", "robloxstudioinstaller.exe"], words: ["roblox"]),
        Fix(id: "sc2-arena-top",
            lines: one("env.MADEIRA_SC2_ARENA_TOP_MB", "8192"),
            title: "Runs out of memory while loading",
            note: "Gives the game more room in its memory map.",
            build: 202, proven: false, steam: [284160], exes: ["beamng.drive.x64.exe"], words: ["beamng"]),
        Fix(id: "sc2-meta-lend",
            lines: [Line(key: "env.MADEIRA_SC2_META_LEND", value: "1"),
                    Line(key: "env.MADEIRA_SC2_ARENA_TOP_SWAP", value: "1")],
            title: "Closes after a few minutes of driving",
            note: "Gives the game unused room when its memory map is full.",
            build: 232, proven: false, steam: [284160], exes: ["beamng.drive.x64.exe"], words: ["beamng"]),
        Fix(id: "place-proof-keep",
            lines: one("env.MADEIRA_PLACE_PROOF_KEEP"),
            title: "Freezes while a map loads or while driving",
            note: "Stops searching for room again and again when the memory map is full.",
            build: 237, proven: false, steam: [284160], exes: ["beamng.drive.x64.exe"], words: ["beamng"]),
        Fix(id: "lazy-ph-notify",
            lines: one("env.MADEIRA_LAZY_PH_NOTIFY"),
            title: "Closes in the menu after a minute or two",
            note: "Keeps the game's script code when its web view tidies memory.",
            build: 237, proven: false, steam: [284160], exes: ["beamng.drive.x64.exe"], words: ["beamng"]),
        Fix(id: "vmeta-quiet-blocks",
            lines: one("env.MADEIRA_EC_VMETA_QUIET_BLOCKS"),
            title: "Slow while a map loads",
            note: "Skips memory-order work the game says it does not need.",
            build: 313, proven: false, steam: [284160], exes: ["beamng.drive.x64.exe"], words: ["beamng"]),
        Fix(id: "beamng-arm64-d3dcompiler",
            lines: [Line(key: "env.MADEIRA_AARCH64_D3DCOMPILER", value: "1"),
                    Line(key: "env.MADEIRA_AARCH64_D3DCOMPILER_WOW", value: "1")],
            title: "Shader errors at start",
            note: "Uses Windows' own ARM64 shader compiler for this game.",
            build: 205, proven: false, steam: [284160], exes: ["beamng.drive.x64.exe"], words: ["beamng"]),
        Fix(id: "arm64-tls-index-sync",
            lines: one("env.MADEIRA_ARM64_TLS_SYNC"),
            title: "Closes while loading its ARM64 program",
            note: "Gives each library of a native ARM64 game its own thread storage.",
            build: 231, proven: false, steam: [284160], exes: ["beamng.drive.exe", "beamng.drive.x64.exe"], words: ["beamng"]),
        Fix(id: "linux-noeac",
            lines: one("env.MADEIRA_LINUX_NOEAC"),
            title: "Anti-cheat stops the game on Wine Linux",
            note: "Starts Rocket League without Easy Anti-Cheat. Offline modes only.",
            build: 217, proven: false, steam: [252950], exes: ["rocketleague.exe"], words: ["rocket league"]),
        Fix(id: "linux-ram-budget",
            lines: one("env.MADEIRA_LINUX_RAM_BUDGET", "auto"),
            title: "Closes for lack of memory on Wine Linux",
            note: "Sizes the memory limit to your device.",
            build: 217, proven: false, steam: [252950], exes: ["rocketleague.exe"], words: ["rocket league"]),
        Fix(id: "free-origin32",
            lines: one("env.MADEIRA_FREE_ORIGIN32"),
            title: "Crash while playing (collects details)",
            note: "Records more about this crash for a report. It does not fix it.",
            build: 218, proven: false, steam: [7670], exes: ["bioshock.exe"], words: []),
        Fix(id: "epic-program",
            lines: one("env.MADEIRA_EPIC_PROGRAM", "FalloutNV.exe"),
            title: "Launcher stops before the game (Epic)",
            note: "Starts the game itself instead of Epic's launcher.",
            build: 218, proven: false, steam: [], exes: [], words: ["new vegas"], notSteam: true),
        Fix(id: "dead-space-pso-blob",
            lines: one("d3d12-pso-cached-blob"),
            title: "DirectX Error box at start",
            note: "Answers a Direct3D 12 shader cache question the game asks.",
            build: 218, proven: false, steam: [1693980], exes: [], words: []),
        Fix(id: "wr-strip-noexec",
            lines: one("env.MADEIRA_WR_STRIP_NOEXEC"),
            title: "Closes when starting from the launcher",
            note: "Lets one of the game's own files write its data when it loads.",
            build: 219, proven: false, steam: [292120, 294100, 282800], exes: ["ffxiiiimg.exe", "rimworld.exe", "100orange.exe"], words: []),
        Fix(id: "scm-wow64-native",
            lines: one("env.MADEIRA_SCM_WOW64_NATIVE"),
            title: "A Windows service fails to start",
            note: "Lets a 32-bit game start Windows' service manager.",
            build: 219, proven: false, steam: [223670, 17410], exes: ["fifa.exe", "fut12go.exe", "f1_2013.exe", "mirrorsedge.exe"], words: ["fifa 12", "fables", "mirror's edge", "f1 2013"]),
        Fix(id: "self-vm-write",
            lines: one("env.MADEIRA_SELF_VM_WRITE"),
            title: "Closes early in the game (Forza)",
            note: "Lets the game write into its own memory.",
            build: 223, proven: false, steam: [1551360], exes: ["forzahorizon5.exe"], words: ["forza horizon 5"]),
        Fix(id: "tiny-window-table",
            lines: one("env.MADEIRA_TINY_WINDOW_FIX"),
            title: "The picture shows as a small strip",
            note: "Sizes a tiny game window to the screen.",
            build: 223, proven: false, steam: [227300, 270880], exes: ["eurotrucks2.exe", "amtrucks.exe"], words: ["euro truck simulator 2", "american truck simulator"]),
        Fix(id: "exe-window-end-parent-wait",
            lines: one("env.MADEIRA_EXE_WINDOW_END_PARENT_IN_WAIT"),
            title: "Closes when starting from the launcher",
            note: "Lets a launcher that waits for its game hand over the game's address range.",
            build: 223, proven: false, steam: [3717330], exes: ["yakuzakiwami_r.exe"], words: ["yakuza kiwami r"]),
        Fix(id: "dxmt-nv12",
            lines: [Line(key: "env.MADEIRA_NV12", value: "1"), Line(key: "env.MADEIRA_WG_AVC_APERTURE", value: "1")],
            title: "Videos show wrong or not at all",
            note: "Turns on video textures and the full video frame.",
            build: 223, proven: false, steam: [4150720], exes: ["pukey_goddess_shot_trick-win64-shipping.exe"], words: ["drunken goddess"]),
    ]

    // MARK: Which fixes a game gets

    /// The game's catalog option for `key`, the first one (as ConfigCatalog does).
    private static let catalog: [String: ConfigOption] = Dictionary(ConfigCatalog.generated.map { ($0.key, $0) },
                                                                   uniquingKeysWith: { a, _ in a })

    /// The fix is for this game: its Steam id, its program's file name, or a word in its title.
    static func isFor(_ fix: Fix, title: String, exe: String, steamAppID: Int?) -> Bool {
        if fix.notSteam, steamAppID != nil { return false }
        if let id = steamAppID, fix.steam.contains(id) { return true }
        let name = (exe.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased()
        if !name.isEmpty, fix.exes.contains(name) { return true }
        let t = title.lowercased()
        return fix.words.contains { !$0.isEmpty && t.contains($0) }
    }

    /// This build has the fix: its first line's key is in this build's catalog.
    static func inBuild(_ fix: Fix, keys: Set<String> = ConfigCatalog.keys) -> Bool {
        guard let first = fix.lines.first else { return false }
        return keys.contains(first.key)
    }

    /// This build already turns the fix on for this game by itself (a test default in a test build).
    static func onByMadeira(_ fix: Fix, exe: String, steamAppID: Int?, isTest: Bool = TestDefaults.isTestBuild,
                            testDefaults: Bool = TestDefaults.enabled, auto: Bool = TestDefaults.autoFixes) -> Bool {
        // (game-fixes-auto) every build turns a one-line fix on by itself for its own game: no switch needed for it.
        if fix.lines.count == 1, let first = fix.lines.first, first.key.hasPrefix("env."),
           TestDefaults.autoOn(name: String(first.key.dropFirst(4)), value: first.value, exe: exe, steamAppID: steamAppID,
                               auto: auto) { return true }
        guard isTest, testDefaults, let first = fix.lines.first, let o = catalog[first.key],
              !o.testDefault.isEmpty, o.testDefault == first.value else { return false }
        return o.testGames.isEmpty || TestDefaults.matches(o.testGames, exe: exe, steamAppID: steamAppID)
    }

    /// The fixes to show for a game, newest build first.
    static func fixes(title: String, exe: String, steamAppID: Int?) -> [Fix] {
        table.filter { isFor($0, title: title, exe: exe, steamAppID: steamAppID) && inBuild($0)
                       && !onByMadeira($0, exe: exe, steamAppID: steamAppID) }
             .sorted { $0.build > $1.build }
    }

    // MARK: On and off (pure: host test)

    /// On when the game's config ends up with every one of the fix's lines.
    static func isOn(_ fix: Fix, in text: String) -> Bool {
        let v = GameProfile.parse(text)
        return fix.lines.allSatisfy { v[$0.key] == $0.value }
    }

    /// The config with the fix turned on: its header, then each of its lines the config doesn't already end up with.
    /// nil when nothing would change. Written last, so it wins over an earlier line for the same key.
    static func turnedOn(_ fix: Fix, in text: String) -> String? {
        let v = GameProfile.parse(text)
        let add = fix.lines.filter { v[$0.key] != $0.value }
        guard !add.isEmpty else { return nil }
        var out = text
        if !out.isEmpty && !out.hasSuffix("\n") { out += "\n" }
        if !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out += "\n" }
        out += ([header + fix.id] + add.map(\.text)).joined(separator: "\n") + "\n"
        return out
    }

    /// The config with the fix turned off: its header and the lines right under it that are the fix's own come out
    /// (with the blank line before the header). A line the player had before stays, because it was never written
    /// under the header. With no header (edited by hand), the last copy of each of the fix's lines comes out.
    static func turnedOff(_ fix: Fix, in text: String) -> String {
        var rows = text.components(separatedBy: "\n")
        if rows.last == "" { rows.removeLast() }
        let mine = Set(fix.lines.map(\.text))
        func clean(_ s: String) -> String {
            // "key=value" and "key = value" are the same line.
            guard let eq = s.firstIndex(of: "=") else { return s.trimmingCharacters(in: .whitespaces) }
            return s[..<eq].trimmingCharacters(in: .whitespaces) + " = " + s[s.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        }
        if let h = rows.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == header + fix.id }) {
            var end = h + 1
            while end < rows.count, mine.contains(clean(rows[end])) { end += 1 }
            rows.removeSubrange(h..<end)
            if h > 0, h - 1 < rows.count, rows[h - 1].trimmingCharacters(in: .whitespaces).isEmpty { rows.remove(at: h - 1) }
        } else {
            for line in fix.lines {
                if let i = rows.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") && clean($0) == line.text }) {
                    rows.remove(at: i)
                }
            }
        }
        while let last = rows.last, last.trimmingCharacters(in: .whitespaces).isEmpty { rows.removeLast() }
        return rows.isEmpty ? "" : rows.joined(separator: "\n") + "\n"
    }

    /// Turns the fix on or off in the game's own config. Returns whether the file now says what was asked.
    @discardableResult
    static func set(_ on: Bool, _ fix: Fix, windowsPath: String, title: String) -> Bool {
        let file = GameProfile(windowsPath: windowsPath)
        let before = file.text
        let after = on ? (turnedOn(fix, in: before) ?? before) : turnedOff(fix, in: before)
        if after != before { file.text = after }
        let ok = isOn(fix, in: file.text) == on
        LogStore.shared.log("[fix-toggle] \(title): \(fix.id) \(on ? "on" : "off") from the game page"
                            + (ok ? " (\(fix.lines.map(\.text).joined(separator: ", ")))" : "; the config did not take it"),
                            level: ok ? .info : .error)
        return ok
    }

    // MARK: "New" (the card under Play and the count on the Fixes row)

    private static func seenKey(_ windowsPath: String) -> String {
        "fixToggles.seen." + String(format: "%016llx", LibraryPrefs.stableHash(windowsPath.lowercased()))
    }
    /// Fixes the player hasn't looked at yet: newer than the build they last opened Fixes on, and not on.
    static func unseen(_ fixes: [Fix], windowsPath: String) -> [Fix] {
        let seen = UserDefaults.standard.integer(forKey: seenKey(windowsPath))
        let text = GameProfile(windowsPath: windowsPath).text
        return fixes.filter { $0.build > seen && !isOn($0, in: text) }
    }
    /// Opening Fixes marks every fix shown as seen.
    static func markSeen(_ fixes: [Fix], windowsPath: String) {
        guard let top = fixes.map(\.build).max() else { return }
        let key = seenKey(windowsPath)
        if UserDefaults.standard.integer(forKey: key) < top { UserDefaults.standard.set(top, forKey: key) }
    }
}
