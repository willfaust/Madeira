//
//  AutoTuneCore.swift
//  Madeira
//
//  (auto-tune) The part of auto-tune that needs no app: the rule model, the rule
//  table, the log scan, which rule fits a run, and whether a fix that was tried
//  stays. Foundation only, so the host test can build it with swiftc on its own.
//
//  A rule says: when a game ended this way (it crashed, iOS closed it) and its log
//  has every one of these lines and none of those, adding these lines to the
//  game's own config is worth one try. Every rule names our own logs that showed
//  the line ("evidence"); a rule without evidence is refused when the table loads.
//  Rules are written by us from our own fixes, not taken from anywhere else.
//
//  Nothing here writes a file. AutoTune.swift reads the log, keeps the per-game
//  state and goes through Get Help's shared Apply and Undo (GetHelp.apply with
//  source .autoTune(rule id)).
//

import Foundation

enum AutoTuneCore {

    // MARK: Model

    /// How a run ended, as auto-tune sorts it.
    enum Ending: String, Codable, CaseIterable {
        /// It stopped by itself: a Windows error, an exit code other than 0, or no window.
        case crashed
        /// Madeira itself went away while the game ran in the foreground (a crash, or iOS ending it for memory).
        case killed
        /// The player ended it, or it ended with exit code 0. Step 4 adds "played-slow" and "played-choppy".
        case played
    }

    struct Line: Codable, Equatable {
        var key: String
        var value: String
        /// One plain sentence for the card: what the line does.
        var plain: String
    }

    struct Rule: Codable, Equatable {
        /// Lower-case letters, digits and "-": the record's "auto-tune:<id>" tag.
        var id: String
        /// Which endings it is for: "crashed", "killed" (and later "played-slow", "played-choppy").
        var when: [String]
        /// Regular expressions; every one must match some line of the run's log.
        var all: [String]
        /// Regular expressions; none may match any line (for example: the fix is on already).
        var none: [String]?
        var lines: [Line]
        /// Only for builds from / until this one ("0.2.48"), both included.
        var fromBuild: String?
        var untilBuild: String?
        /// What Madeira saw, in plain words, for the card.
        var reason: String
        /// Our own logs that showed it (Send Log or Sentry ids, a games/ note).
        var evidence: [String]
        /// (auto-fix) true: Madeira applies it by itself elsewhere (JITPoolAuto), so `pick` never offers it; the table
        /// only lets the verdict judge it and take it out again when the next run fails the same way.
        var auto: Bool? = nil
        /// (auto-fix-log-rules) Only for rules from Get Help's log-rules table: "fix" = the fix was device-tested
        /// against this exact log line; "line" = the line is proven but the fix is not. nil (the built-in rules) = proven.
        var proof: String? = nil
        /// (auto-fix-log-rules) Not for a game whose name holds one of these words (any case), as Get Help skips it.
        var notFor: [String]? = nil
        /// (worked-settings) Only for settings that worked on the same game and phone: how many players they worked for.
        /// 2 or more = Madeira may try them by itself; 1 = only the Fix this game tap applies them.
        var players: Int? = nil

        /// (auto-fix-log-rules) Only the "Fix this game" tap may apply it: its fix is not device-proven.
        var tapOnly: Bool { proof != nil && proof != "fix" }
    }

    // MARK: The rule table

    /// The rules this build ships. JSON, so a signed copy can later come the same way as the
    /// recommendations (RemoteRecs) and go through the same `rules(from:)`.
    static let builtInJSON = #"""
    [
      {
        "id": "avx-vex-illegal",
        "when": ["crashed"],
        "all": ["Unhandled illegal instruction",
                "\\[guest-code\\] .*\\): c[45] "],
        "none": ["MADEIRA_FEX_AVX=[12]"],
        "lines": [{"key": "env.MADEIRA_FEX_AVX", "value": "1",
                   "plain": "Turns on AVX and AVX2 for this game (the same as Game details > Compatibility > AVX and AVX2)."}],
        "reason": "The game stopped on an AVX instruction, and AVX is off for it.",
        "evidence": ["Sentry 7848583628 (Blue Prince, Nov 15): [guest-code] bytes c4 c1 68 c2 d8 0e (a VEX, so AVX, instruction) at the illegal instruction, AVX off",
                     "Not for Sentry 7853042697 (Minecraft Dungeons II, Nov 17): illegal instruction with AVX already on (MADEIRA_FEX_AVX=1 in its log) and no VEX bytes logged"]
      },
      {
        "id": "big-reserve-oversize",
        "when": ["crashed"],
        "all": ["\\[jumbo\\] kernel-pick reserve failed \\(0xc0000017\\)",
                "\\[oversize\\] ml1298 unhinted reserve .* would serve it in part"],
        "lines": [{"key": "oversize-reserve", "value": "1",
                   "plain": "Lets the game reserve more memory than fits, in part (Game details > Large memory reservations)."}],
        "reason": "The game asked for a very large block of memory and did not get it.",
        "evidence": ["Sentry 2G/2M/2N/2P (Plants vs Zombies RH, Test 8): [jumbo] kernel-pick reserve failed (0xc0000017); oversize-reserve = 1 fixed the crash in the player's next 2 runs",
                     "The same runs have [oversize] ml1298 '... does not fit the map and fails; oversize-reserve = 1 ... would serve it in part' (said only while it is off). games/subliminal-oversize-2026-11-17.md: with it on, the line is a different one (commit ... failed) and the rule does not fit"]
      }
      ,
      {
        "id": "jit-pool-auto",
        "when": ["crashed", "killed"],
        "all": ["\\[jit-pool\\] EXHAUSTED"],
        "auto": true,
        "lines": [{"key": "pool-split", "value": "1", "plain": "A bigger JIT memory pool for this game."},
                  {"key": "env.MADEIRA_X64_IMAGE_NOCOPY", "value": "1", "plain": "Does not copy pure 64-bit DLLs into the JIT pool."}],
        "reason": "The game ran out of JIT memory, so Madeira gave it a bigger pool.",
        "evidence": ["Slay the Spire 2 and Satisfactory (jit-pool-auto): [jit-pool] EXHAUSTED before the logo, fixed by these two lines",
                     "Cyberpunk 2077 (0.2.181 iPad, madeira-last-game-log_cyberpunk-14-12.txt): the same two lines were in the config and redprelauncher.exe crashed in PocoFoundation.dll; without NOCOPY it reached the title"]
      }
    ]
    """#

    struct Loaded {
        var rules: [Rule]
        /// Why a rule was left out, one line each (logged by the app).
        var refused: [String]
    }

    static let endingNames = Set(Ending.allCases.map(\.rawValue))

    /// Decodes a rule table and keeps only rules that are whole: a usable id (once), known
    /// endings, patterns that compile, at least one config line, a reason and evidence.
    static func rules(from data: Data) -> Loaded {
        guard let decoded = try? JSONDecoder().decode([Rule].self, from: data) else {
            return Loaded(rules: [], refused: ["the rule table is not valid JSON"])
        }
        return validated(decoded)
    }

    /// Keeps only rules that are whole (see `rules(from:)`); `taken`: ids in use already (another table).
    static func validated(_ decoded: [Rule], taken: Set<String> = [], refused earlier: [String] = []) -> Loaded {
        var kept: [Rule] = [], refused: [String] = earlier, seen = taken
        let idChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        for rule in decoded {
            let problem: String? = {
                if rule.id.isEmpty || rule.id.unicodeScalars.contains(where: { !idChars.contains($0) }) { return "bad id" }
                if seen.contains(rule.id) { return "id used twice" }
                if rule.when.isEmpty || rule.when.contains(where: { !endingNames.contains($0) }) { return "unknown ending" }
                if rule.all.isEmpty { return "no log line to look for" }
                if (rule.all + (rule.none ?? [])).contains(where: { (try? NSRegularExpression(pattern: $0)) == nil }) { return "a pattern does not compile" }
                if rule.lines.isEmpty { return "no config line" }
                for line in rule.lines {
                    let key = line.key.trimmingCharacters(in: .whitespaces)
                    if key.isEmpty || key.hasPrefix("#") || key.contains("=") || key != line.key { return "bad key \(line.key)" }
                    if (line.key + line.value).contains(where: { $0.isNewline }) || line.value.trimmingCharacters(in: .whitespaces).isEmpty { return "bad value for \(line.key)" }
                    if line.plain.isEmpty { return "no plain words for \(line.key)" }
                }
                if Set(rule.lines.map(\.key)).count != rule.lines.count { return "a key twice" }
                if rule.reason.isEmpty { return "no reason" }
                if rule.evidence.isEmpty || rule.evidence.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) { return "no evidence from our logs" }
                if let f = rule.fromBuild, buildNumber(f) == nil { return "fromBuild is not a build number" }
                if let u = rule.untilBuild, buildNumber(u) == nil { return "untilBuild is not a build number" }
                return nil
            }()
            if let problem { refused.append("\(rule.id.isEmpty ? "?" : rule.id): \(problem)") }
            else { kept.append(rule); seen.insert(rule.id) }
        }
        return Loaded(rules: kept, refused: refused)
    }

    static let builtIn: Loaded = rules(from: Data(builtInJSON.utf8))

    // MARK: Trying fixes one after another (auto-fix-try, Dec 24)

    /// (auto-fix-try) Settings Madeira never tries by itself, even when a log line asks for them; the Fix this game tap
    /// and Get Help still can. They replace something the player may have chosen (launch arguments, DLL overrides, the
    /// graphics engine), take storage, change what the phone reports, or only write more log. Lower case.
    static let neverTry: Set<String> = [
        "env.madeira_child_args", "env.winedlloverrides", "env.wine_d3d_config", "env._java_options",
        "dxmt", "d3d9", "d3d11", "vulkan", "gl-backend", "env.madeira_gl_backend", "engine",
        "swap-mb", "swap-mode", "swap-min-mb", "swap-images", "env.madeira_swap_min_kb",
        "totalphys", "vram-mb", "background-run", "env.madeira_epic_program",
        "env.madeira_guest_log", "env.madeira_guest_log_limit", "env.madeira_mem_breakdown", "env.madeira_valloc_log_all",
        // (auto-fix-never-more) Lines that broke or badly slowed games in another project's tests: a crash while loading,
        // 2-3 frames a second, no sound, every 64-bit game crashing. No rule asks for one today; a new rule can't try one either.
        "eco", "env.madeira_pool_head_reserve_mb", "env.madeira_audio_max_channels", "default-buffer-swap", "fence-chain",
        "env.madeira_ir_no_bounds_check", "pso-parallel", "pso-lazy", "env.madeira_child_own_ntdll", "env.madeira_heal_owner",
        "env.madeira_ntdll_sync", "env.madeira_sc_cef_flags",
    ]
    /// ...and every switch that starts with one of these: the app itself, signing, JIT, the kill list, Get Help.
    static let neverTryPrefixes = ["env.madeira_frontend", "env.madeira_signing", "env.madeira_get_help", "env.madeira_new_look",
                                   "env.madeira_killlist", "env.madeira_jit", "env.madeira_shared_configs", "env.madeira_auto_",
                                   "env.madeira_env_", "env.madeira_cfg_"]

    /// Whether Madeira may try this rule without a tap: a proven fix always; with auto-fix-try (`tryOn`) also a fix
    /// whose log line is proven, unless one of its settings is on the never list.
    static func mayTryItself(_ rule: Rule, tryOn: Bool) -> Bool {
        if let players = rule.players, players < 2 { return false }   // (worked-settings) one player's word is a suggestion
        if rule.players == nil {
            if !rule.tapOnly { return true }
            guard tryOn else { return false }
        }
        return !rule.lines.contains { line in
            let key = line.key.lowercased()
            return neverTry.contains(key) || neverTryPrefixes.contains { key.hasPrefix($0) }
        }
    }

    /// Likeliest first: device-proven fixes, then the rules that ask for more log lines (a closer match), then table order.
    static func likeliestFirst(_ rules: [Rule]) -> [Rule] {
        rules.enumerated().sorted { a, b in
            if a.element.tapOnly != b.element.tapOnly { return !a.element.tapOnly }
            if a.element.all.count != b.element.all.count { return a.element.all.count > b.element.all.count }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// How far a run got: whether a window showed, and for how long the game ran.
    struct Reach: Codable, Equatable {
        var seconds: Double
        var windowShown: Bool

        /// Further than `before`: a window where there was none, or with the same window state at least 30 s and half as long again.
        func further(than before: Reach) -> Bool {
            if windowShown != before.windowShown { return windowShown }
            return seconds >= before.seconds + 30 && seconds >= before.seconds * 1.5
        }
        var words: String { "\(Int(seconds)) s, \(windowShown ? "window shown" : "no window")" }
    }

    /// (small-phone-memory) The "Device:" line of a Get Help report for a 4 GB device ("Device: iPhone12,1, 3851 MB RAM"),
    /// or nil for one with more memory: 4 GB devices report 3500 to 3999 MB, 6 GB ones 5500 and up.
    static func smallDeviceLine(machine: String, ramMB: Int) -> String? {
        ramMB >= 3000 && ramMB < 4000 ? "Device: \(machine), \(ramMB) MB RAM" : nil
    }

    // MARK: Get Help's log rules (auto-fix-log-rules, Dec 18)

    /// (auto-fix-log-rules) Get Help's table, as it was when this build was made. Copied in by
    /// tools/autofix/sync_log_rules.py (project files) from fixbook/log-rules.json; never edit by hand.
    // BEGIN log-rules.json
    static let logRulesJSON = ##"""
{
 "rules": [
  {
   "id": "msiexec64-missing",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "msiexec\\.exe(?:\\\\?\"|\")?:? c0000135|msiexec\\.exe ended itself with Windows error 0xC0000135"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_MSIEXEC64",
     "value": "1",
     "plain": "Adds the 64-bit Windows installer program, which this setup needs."
    },
    {
     "key": "env.MADEIRA_MSI_CA_WAIT_PROC",
     "value": "1",
     "plain": "Stops an installer from waiting forever when its helper fails."
    }
   ],
   "min_build": 213,
   "say": "A 64-bit installer this game runs (for example .NET) hung because Madeira was missing the 64-bit Windows installer program. Apply the fix below, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dotnet-gc-region",
   "proof": "fix",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "GC heap initialization failed with error 0x8007000E"
   ],
   "not_for": [
    "baldur"
   ],
   "lines": [
    {
     "key": "env.DOTNET_GCRegionRange",
     "value": "400000000",
     "plain": "Makes the .NET runtime reserve a smaller block of memory space, one that iOS allows."
    },
    {
     "key": "env.DOTNET_EnableWriteXorExecute",
     "value": "0",
     "plain": "Turns off a .NET memory protection mode that fails at start here."
    }
   ],
   "min_build": 0,
   "say": "The game's .NET runtime tried to reserve more memory space than iOS allows. The two lines below make it ask for less.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dotnet-wxe-assert",
   "proof": "fix",
   "when": [
    "crashed"
   ],
   "all": [
    "m_pRegionToGenTableImmediate"
   ],
   "lines": [
    {
     "key": "env.DOTNET_EnableWriteXorExecute",
     "value": "0",
     "plain": "Turns off a .NET memory protection mode that fails at start here."
    }
   ],
   "min_build": 0,
   "say": "The game's .NET runtime stopped on an internal check a few seconds after start. The line below turns off the .NET mode that trips it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unity-mono-swap-loop",
   "proof": "fix",
   "when": [
    "killed",
    "crashed"
   ],
   "all": [
    "\\[lse-fex-stats\\] swaps=\\d+ .*same-value-unprotected=\\d{6,} "
   ],
   "none": [
    "\\[madeira-env\\] game MADEIRA_SMC_HOT_PAGE=0\\s*$"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SMC_HOT_PAGE",
     "value": "0",
     "plain": "Keeps the game's own code pages protected, which stops a loop that makes loading crawl."
    }
   ],
   "min_build": 0,
   "say": "The game was stuck repeating the same memory swap hundreds of thousands of times, so it loaded very slowly. The line below stops that loop.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unity-video-0xc00d36bb",
   "proof": "line",
   "when": [
    "stuck",
    "crashed"
   ],
   "all": [
    "WindowsVideoMedia error 0xc00d36bb"
   ],
   "none": [
    "\\[madeira-env\\] game MADEIRA_WG_64BIT=1\\s*$"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WG_64BIT",
     "value": "1",
     "plain": "Uses the 64-bit video decoder so the game's videos can play."
    },
    {
     "key": "env.MADEIRA_WG_VIDEO_FORMAT",
     "value": "argb32",
     "plain": "Hands video frames to the game in a format it can draw."
    },
    {
     "key": "env.MADEIRA_D3D11_NO_VIDEO_DEVICE",
     "value": "1",
     "plain": "Makes the game use its simpler video path."
    }
   ],
   "min_build": 181,
   "say": "The game couldn't play one of its videos (Windows video error 0xc00d36bb), which can leave a black screen. The same lines fixed this in Silksong and Planet Crafter; try them for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-dual-source-blend",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "index\\(1\\) that is required for blending"
   ],
   "lines": [
    {
     "key": "dxil-dual-source",
     "value": "1",
     "plain": "Lets DirectX 12 shaders use dual-source blending on Metal."
    }
   ],
   "min_build": 205,
   "say": "A DirectX 12 shader failed to build on Metal because it uses dual-source blending. The line below turns on our fix for that.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dsound-div-zero",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "exception 0xc0000094 at 0x[0-9a-fA-F]+ \\(DSOUND\\.dll\\+0x[0-9a-fA-F]+\\)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DSOUND_LISTENER_LOCK",
     "value": "1",
     "plain": "Stops the game's 3D sound updates from racing the sound mixer."
    },
    {
     "key": "env.MADEIRA_DSOUND_ZERO_ALIGN_GUARD",
     "value": "1",
     "plain": "Skips a broken sound instead of crashing, and writes a [dsound-guard] line to the log."
    }
   ],
   "min_build": 205,
   "say": "The game's sound mixer crashed on a divide by zero (a sound buffer with a broken format). The two lines below turn on our sound-mixer fixes for that.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dsound-null-call",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "exception 0xc0000005 at 0x00000000,",
    "\\(scan\\) 0x[0-9a-fA-F]+ \\(DSOUND\\.dll\\+0x[0-9a-fA-F]+\\)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DSOUND_LISTENER_LOCK",
     "value": "1",
     "plain": "Stops the game's 3D sound updates from racing the sound mixer."
    },
    {
     "key": "env.MADEIRA_DSOUND_ZERO_ALIGN_GUARD",
     "value": "1",
     "plain": "Skips a broken sound instead of crashing, and writes a [dsound-guard] line to the log."
    },
    {
     "key": "env.MADEIRA_DSOUND_FREE_QUARANTINE",
     "value": "1",
     "plain": "Keeps a released sound's memory from being reused while the game still uses it."
    }
   ],
   "min_build": 226,
   "say": "The game's sound mixer crashed on a sound whose memory had already been freed. The lines below turn on our sound-mixer fixes for that.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "pvz-fusion-jit-pool-full",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "PlantsVsZombiesRH|name:plantsvszombiesrh",
    "EXEC ALLOC FAILED.*JIT pool exhausted|JIT pool: (\\d+) MB, peak use \\1 MB of \\1 MB"
   ],
   "lines": [
    {
     "key": "pool",
     "value": "512",
     "plain": "Gives this game more room for translated code. It ran out of room and closed."
    }
   ],
   "min_build": 212,
   "say": "The game ran out of room for its translated code while starting and closed. Apply the fix below, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "zomboid-memory-no-swap",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Game in this report: Project Zomboid",
    "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira \\| mem-split: donor \\d+/\\d+ MB \\(\\d+ guarded\\), swap file 0 MB"
   ],
   "lines": [
    {
     "key": "swap-mb",
     "value": "4096",
     "plain": "Lets Madeira move up to 4 GB of the game's memory into a file, so iOS doesn't close it while a world loads."
    },
    {
     "key": "swap-mode",
     "value": "2",
     "plain": "Puts the game's whole memory blocks into that file, not only the large ones."
    }
   ],
   "min_build": 0,
   "say": "Project Zomboid used up the iPhone's memory while the world was loading, so iOS closed Madeira. The two lines below let Madeira move part of the game's memory into a file. Apply them, then load the world again.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "metal-rg32-ulong-atomics",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "validateWithDevice:\\]:\\d+: failed assertion `Texture Descriptor Validation|does not support ulong texture atomics, so MTLPixelFormatRG32Uint",
    "\"loadedDirectX\" : \"[^\"]*DX12"
   ],
   "none": [
    "has (?:width|height|depth) of zero"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_RG32_APPLE9",
     "value": "1",
     "plain": "Stops Madeira from asking this iPhone's graphics chip for a texture feature it doesn't have (only A16 and older chips; no effect on newer ones)."
    },
    {
     "key": "env.MADEIRA_D3D12_CAPS_BY_FAMILY",
     "value": "1",
     "plain": "Tells the game which graphics features this chip really has, so it doesn't pick ones it can't run."
    }
   ],
   "min_build": 216,
   "say": "The game crashed when iOS's graphics system refused a texture it asked for: this iPhone's graphics chip doesn't have a feature Madeira asked for. Apply the fix below, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "vex-opcode-avx-off",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[illegal-x64\\] c000001d state\\.rip=[0-9a-f]{9,} bytes\\(-16\\.\\.\\+31, rip is 17th\\)=(?:[0-9a-f?]{2} ){16}(?:c5 |c4 [02468ace][1-3] )"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_FEX_AVX=[12]",
    "\\[madeira-env\\] game MADEIRA_FEX_AVX=[12]"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_AVX",
     "value": "1",
     "plain": "Turns on AVX and AVX2, the processor instructions this program stopped on."
    }
   ],
   "min_build": 0,
   "say": "The program stopped on an AVX instruction, which Madeira leaves off unless a game asks for it. The line below turns AVX on for this game. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "jit-pool-cfg-too-small",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "JIT pool overridden to (?:2[5-9]\\d|[34]\\d\\d)MB via madeira\\.cfg pool",
    "\\[jit-pool\\] EXHAUSTED \\(image"
   ],
   "none": [
    "JIT pool overridden to \\d+MB via the game's settings",
    "^Device: [^\\n]*, 3\\d{3} MB RAM|hw\\.memsize says 3\\d{3} MB|\\[footprint\\][^\\n]* phys=[3-9]\\d\\d MB [^\\n]* left=1\\d{3} MB"
   ],
   "not_for": [
    "rockstar",
    "red dead",
    "rdr2",
    "grand theft",
    "gta",
    "max payne",
    "noire"
   ],
   "lines": [
    {
     "key": "pool",
     "value": "896",
     "plain": "Gives this game Madeira's normal amount of code memory; the main settings file had made it much smaller."
    }
   ],
   "min_build": 0,
   "say": "Madeira's main settings file makes the code memory much smaller than normal, and this game ran out of it while loading its files. The line below gives this game the normal size. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bo3-kernelbase-null-call",
   "proof": "fix",
   "when": [
    "crashed"
   ],
   "all": [
    "blackops3\\.exe",
    "CALL blackops3\\.exe\\+0x212d84c"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_LDR_WINDOWS_ORDER",
     "value": "1",
     "plain": "Lists Windows' system files in the order Windows uses, so Black Ops III's start-up check finds what it looks for."
    },
    {
     "key": "env.MADEIRA_KB_STUBS",
     "value": "1",
     "plain": "Shows Black Ops III the full list of Windows system functions it walks at start."
    },
    {
     "key": "arena-mb",
     "value": "4096",
     "plain": "Keeps Madeira's own reserved memory range smaller, so the game's very large memory pools have room."
    },
    {
     "key": "env.MADEIRA_JUMBO_FIT_GB",
     "value": "4",
     "plain": "Gives each of Black Ops III's 18 GB memory pools 4 GB of address space, so all of them fit."
    }
   ],
   "min_build": 209,
   "say": "Black Ops III closed during its start-up check: it looked for a Windows system function in a list that was in a different order than on Windows, found nothing and crashed. Apply the fix below (Black Ops III's recommended lines), then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bo3-exe-pool-copy-full",
   "proof": "fix",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "blackops3\\.exe",
    "\\[jit-pool\\] EXHAUSTED \\(image [^)]*\\+0x1d75bc00\\)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Runs the game's very large program file in place instead of copying it into translated-code memory."
    },
    {
     "key": "pool-split",
     "value": "1",
     "plain": "Lets translated-code memory use the space on both sides of the main thread's stack."
    },
    {
     "key": "env.MADEIRA_LDR_WINDOWS_ORDER",
     "value": "1",
     "plain": "Lists Windows' system files in the order Windows uses, so Black Ops III's start-up check finds what it looks for."
    },
    {
     "key": "env.MADEIRA_KB_STUBS",
     "value": "1",
     "plain": "Shows Black Ops III the full list of Windows system functions it walks at start."
    },
    {
     "key": "arena-mb",
     "value": "4096",
     "plain": "Keeps Madeira's own reserved memory range smaller, so the game's very large memory pools have room."
    },
    {
     "key": "env.MADEIRA_JUMBO_FIT_GB",
     "value": "4",
     "plain": "Gives each of Black Ops III's 18 GB memory pools 4 GB of address space, so all of them fit."
    }
   ],
   "min_build": 209,
   "say": "Black Ops III's program file is very large (471 MB) and there was no single free space big enough to copy it into Madeira's translated-code memory, so it could not start. Apply the fix below (Black Ops III's recommended lines), then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bo3-mem-mappage",
   "proof": "fix",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "blackops3\\.exe",
    "text=\"Mem_Internal_MapPage failed\""
   ],
   "none": [
    "\\[jumbo-fit\\] \\d+ MB reserve-only request given"
   ],
   "lines": [
    {
     "key": "arena-mb",
     "value": "4096",
     "plain": "Keeps Madeira's own reserved memory range smaller, so the game's very large memory pools have room."
    },
    {
     "key": "env.MADEIRA_JUMBO_FIT_GB",
     "value": "4",
     "plain": "Gives each of Black Ops III's 18 GB memory pools 4 GB of address space, so all of them fit."
    }
   ],
   "min_build": 209,
   "say": "Black Ops III showed its own \"Mem_Internal_MapPage failed\" error: it asks for several 18 GB memory pools and there was no address space left for the last one. Apply the fix below (from Black Ops III's recommended lines), then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "short-map-wow-slot",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[wow-window\\] SHORT MAP: the map ends at 0x71[4-9a-f][0-9a-f]{7}\\b",
    "guest-window-reserve|main-process reserve FAILED"
   ],
   "none": [
    "\\[short-map-wow\\] placeholder reserved"
   ],
   "lines": [],
   "min_build": 0,
   "say": "This start needs a 32-bit program, and that can't run while Memory+ is off: iOS then gives Madeira a smaller memory map with no usable place for one. Turning Memory+ on gives the full map. A fix for the smaller map is also written for a newer Madeira build.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-wavesize",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[madeira-d3d12\\] \\w+ conversion failed: compile/link failed \\(dxil backend, code 6\\)"
   ],
   "none": [
    "\\[madeira-ir\\] d3d12-wavesize: on"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_WAVESIZE_FIX",
     "value": "1",
     "plain": "Lets Madeira convert graphics shaders that Apple's shader converter refuses because of the GPU wave size they ask for."
    }
   ],
   "min_build": 216,
   "say": "Some of this game's graphics shaders could not be converted for the iPhone/iPad GPU because they ask for a specific GPU wave size. Apply the fix below, then start the game again. If the screen stays black, send a new report.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "witcher3-32gb-reserve-half",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "witcher3\\.exe",
    "\\[jumbo-limits\\] NtAllocateVirtualMemory [^\\n]*size=0x800000000 type=0x2000 [^\\n]*st=0xc0000017"
   ],
   "none": [
    "\\[jumbo-half\\]",
    "MADEIRA_JUMBO_HALF=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_JUMBO_HALF",
     "value": "1",
     "plain": "When The Witcher 3 asks for a 32 GB block of address space that does not fit on this device, Madeira gives it 16 GB instead of refusing."
    }
   ],
   "min_build": 212,
   "say": "The Witcher 3 asks Windows for a 32 GB block of address space at start. It does not fit on this device, the request was refused, and the game crashed because it does not expect a refusal. Apply the fix below, which gives the game half that size, then start the game again. If it still closes, send a new report.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mcd-startup-code-202",
   "proof": "fix",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "Dungeons-Win64-Shipping",
    "Exception: Code: 202 Address: 70[0-9A-F]+",
    "Unhandled exception code [0-9a-f]+ flags 0 addr 0x70[0-9a-f]+"
   ],
   "none": [
    "game MADEIRA_MCD_FIXES=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_MCD_FIXES",
     "value": "1",
     "plain": "Turns on Minecraft Dungeons' start-up guards, so the game gets past the crash right after it starts."
    }
   ],
   "min_build": 212,
   "say": "Minecraft Dungeons crashed right after it started, before its window showed. Apply the fix below (Minecraft Dungeons' start-up guards), then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "yakuza-kiwami2-32gb-reserve-half",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "[Yy]akuza[Kk]iwami2_[Rr]\\.exe",
    "\\[exact-fit\\] padded 0x800010000 failed; exact 0x800000000 failed too"
   ],
   "none": [
    "\\[jumbo-half\\]",
    "MADEIRA_JUMBO_HALF=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_JUMBO_HALF",
     "value": "1",
     "plain": "When Yakuza Kiwami 2 asks for a 32 GB block of address space that does not fit on this device, Madeira gives it 16 GB instead of refusing."
    },
    {
     "key": "oversize-reserve",
     "value": "0",
     "plain": "Turns off Large memory reservations for this game: it gave Yakuza Kiwami 2 only 1 GB of that block, and the game crashed writing past it."
    }
   ],
   "min_build": 212,
   "say": "Yakuza Kiwami 2 asks Windows for a 32 GB block of address space at start. It does not fit on this device, so the request was refused (or only 1 GB of it was real), and the game crashed writing into it. Apply the fix below, which gives the game a real 16 GB block, then start the game again. If it still closes, send a new report.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "wow-image-heal-rwx-refused",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[heal-host-prot\\] ml-erE251 wr-strip [^\\n]*4K-page prot=3 host-page prot=7",
    "\\[wr-strip\\] mprotect\\([^)]*, 7\\) FAILED errno=13"
   ],
   "none": [
    "MADEIRA_HEAL_HOST_PAGE_PROT=0",
    "^(?:Madeira build|Build): (?:Madeira(?: Nightly)? |v)(?:0\\.2\\.(?:219|2[2-9][0-9]|[3-9][0-9][0-9])\\b|0\\.[3-9]\\.\\d+ \\((?:219|2[2-9][0-9]|[3-9][0-9][0-9])\\))"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_HEAL_HOST_PAGE_PROT",
     "value": "0",
     "plain": "When the game writes to a part of its own files that Windows says it may write to, Madeira makes that memory writable again in the simple way, instead of a way this device refuses."
    }
   ],
   "min_build": 212,
   "say": "The game stopped while loading one of its own files at start, because Madeira tried to make a piece of memory writable in a way this device does not allow. Apply the fix below, then start the game again. If it still closes, send a new report.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "poppy-main-exe-child-reserve",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Poppy_Playtime-Win64-Shipping\\.exe",
    "\\[jit-pool\\] EXHAUSTED \\(image",
    "\\[main-exe\\] virtual_map_module = 0xc0000017"
   ],
   "none": [
    "MADEIRA_POOL_CHILD_RESERVE=0"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_POOL_CHILD_RESERVE",
     "value": "0",
     "plain": "Lets the game's large program file use the last few MB of translated-code memory that are normally kept back for helper programs."
    }
   ],
   "min_build": 215,
   "say": "Poppy Playtime's main program file (79 MB) did not fit in Madeira's translated-code memory by about 7 MB, so it could not start. Apply the fix below, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "amelia-nwjs-many-processes",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Amelia and the Erotic Tentacle",
    "Game\\.exe \\((?:[4-9]|\\d\\d+)x\\)",
    "The JIT pool ran out \\d+x|\\[jit-pool\\] EXHAUSTED"
   ],
   "none": [
    "in-process-gpu"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CHILD_ARGS",
     "value": "Game.exe --in-process-gpu",
     "plain": "Runs the game's graphics helper inside the game itself instead of as extra copies of Game.exe, so fewer programs share translated-code memory."
    }
   ],
   "min_build": 215,
   "say": "This game runs on NW.js (a built-in web browser) and started Game.exe 10 times; each copy took part of Madeira's translated-code memory until system files could not load. Apply the fix below, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "demon-slayer-pool-pair-below",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "APK-Win64-Shipping\\.exe",
    "pair above the window: .*single best was \\d+MB at 0x[0-9a-f]+, below the window",
    "The JIT pool ran out \\d+x|\\[jit-pool\\] EXHAUSTED"
   ],
   "none": [
    "pool-pair-below-wins"
   ],
   "lines": [
    {
     "key": "pool-split",
     "value": "1",
     "plain": "Lets translated-code memory use the space on both sides of the main thread's stack."
    },
    {
     "key": "pool-pair-below",
     "value": "1",
     "plain": "Lets translated-code memory also use the large free space below the game's program file."
    },
    {
     "key": "pool-pair-below-wins",
     "value": "1",
     "plain": "Uses that space whenever it gives more room than the two spaces above the program file."
    },
    {
     "key": "pool-mid",
     "value": "1",
     "plain": "Also uses the free space between those regions."
    }
   ],
   "min_build": 216,
   "say": "Madeira's translated-code memory was only about 450-490 MB for this game, so system files stopped loading. Apply the fix below, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "exe-window-carve-lego-batman",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "LEGOBatmanLotDK-Win64-Shipping\\.exe",
    "\\[exe-window\\] could NOT widen the window to \\d+MB",
    "first blocker in \\[0x148000000,",
    "c0000018"
   ],
   "none": [
    "exe-window-carve"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EXE_WINDOW_CARVE",
     "value": "1",
     "plain": "Keep room for the game's big program file"
    }
   ],
   "min_build": 235,
   "say": "The game's program file (388 MB) has to load at one fixed address, and something else took part of that space first. The line below asks Madeira to keep that room. It is something to try; it has not been tested on a device.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bioshock-freed-view-read",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "Bioshock\\.exe\\+0x3f158d",
    "0\\.2\\.(?:2(?:09|[1-9]\\d)|[3-9]\\d\\d)|0\\.[3-9]\\.\\d+ \\((?:2[1-9]\\d|[3-9]\\d\\d)\\)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*FEX_X87REDUCEDPRECISION=0"
   ],
   "lines": [
    {
     "key": "env.FEX_X87REDUCEDPRECISION",
     "value": "0",
     "plain": "Uses exact old-style decimal math. Slower."
    }
   ],
   "min_build": 209,
   "say": "BioShock crashes before its window shows, while it looks up an entry in a table with a wrong number. Why the number is wrong isn't known, and there is no fix yet. The line below is only a weak guess to try: it makes the game's old-style math exact. Take it out if nothing changes. Holding back freed memory was tried before and did not help.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "launcher-exits-child-runs",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "\\[WineProc\\] the main process exited while \\d+ child process\\(es\\) it started still run \\((?:(?:(?:services|rpcss|conhost|dockhost|steamservice|steam|steamwebhelper|crashpad_handler|unitycrashhandler64|unitycrashhandler32)\\.exe )*(?!(?:services|rpcss|conhost|dockhost|steamservice|steam|steamwebhelper|crashpad_handler|unitycrashhandler64|unitycrashhandler32)\\.exe[ )])[^ )]+\\.exe|(?!dockhost\\.exe )(?:(?:services|rpcss|conhost|dockhost|steamservice|steam|steamwebhelper|crashpad_handler|unitycrashhandler64|unitycrashhandler32)\\.exe )*(?!(?:services|rpcss|conhost|dockhost|steamservice|steam|steamwebhelper|crashpad_handler|unitycrashhandler64|unitycrashhandler32)\\.exe[ )])[^)]+?\\.exe)"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_WAIT_CHILDREN=1",
    "still run \\([^)]*graveyard keeper\\.exe",
    "still run \\((?:[^)]* )?(?!services\\.exe|conhost\\.exe|rpcss\\.exe|dockhost\\.exe)([^ )]+\\.exe)[^)]*\\)[\\s\\S]*\\[child-end\\] \\1 status=0x0*[1-9a-f]",
    "\\[child-end\\] (?!services\\.exe|conhost\\.exe|rpcss\\.exe|dockhost\\.exe)([^ \\n]+\\.exe) status=0x0*[1-9a-f][\\s\\S]*still run \\([^)]*\\b\\1[ )]",
    "still run \\([^)]*\\)[\\s\\S]{0,8000}\\[game-end\\][^\\n]*: (?:Quit game|Stop on the starting screen);",
    "code=c000001d addr=0*1405CD556"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WAIT_CHILDREN",
     "value": "1",
     "plain": "Keeps the game running when its launcher starts the real game program and then closes."
    }
   ],
   "min_build": 0,
   "say": "This game's launcher started the real game program and then closed, and Madeira ended the session with it. The line below keeps the session open while the game program runs. Apply it, then start the game again.",
   "evidence": [
    "6 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dotnet-wb-patch-assert",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "0xf0f0f0f0f0f0f0f0 == \\*\\(UINT64\\*\\)patchLocation|\\*pLocation == 0xf0f0f0f0"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*DOTNET_EnableWriteXorExecute=0"
   ],
   "lines": [
    {
     "key": "env.DOTNET_EnableWriteXorExecute",
     "value": "0",
     "plain": "Turns off a .NET memory protection mode that fails at start here."
    }
   ],
   "min_build": 0,
   "say": "The game's .NET runtime stopped on an internal check while it set itself up. The line below turns off the .NET mode that trips it. Apply it, then start the game again.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "olympus-dotnet-failfast",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "Olympus\\.Sharp\\.exe",
    "code c0000602"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*DOTNET_EnableWriteXorExecute=0"
   ],
   "lines": [
    {
     "key": "env.DOTNET_EnableWriteXorExecute",
     "value": "0",
     "plain": "Turns off a .NET protection mode for its own generated code."
    }
   ],
   "min_build": 0,
   "say": "The .NET helper inside Olympus stopped on one of .NET's own checks as it started. The line below turns off the .NET mode that trips a check like it in other games. It has not been tested with Olympus.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "cpu-count-override-random-fail",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "platform\\.cpp \\(1026\\) : (?:bRtlGenRandomOK|Fatal assert; application exiting)",
    "\"cpuCount\" : [0-9]+"
   ],
   "none": [
    "MADEIRA_CPU_COUNT_RANDOM"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CPU_COUNT_RANDOM",
     "value": "1",
     "plain": "Lets the game's random-number call work even though this game's CPU core count is set below the device's real count."
    }
   ],
   "min_build": 0,
   "say": "This game has its CPU cores reported set to a number below what the device really has, which makes Windows' random-number call fail, so Steam stops itself (the log has \"Fatal assert; application exiting\"). Open Game details for this game, set CPU cores reported back to Automatic, and start the game again. The line below also fixes it with the setting left as it is.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "servant-lake-unity-vmeta",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "ServantOfTheLake\\.exe",
    "Blitter is already initialized|RankException: Only single dimension arrays|IndexOutOfRangeException|Unhandled page fault on (?:read|write|execute) access"
   ],
   "none": [
    "\\[fex-vmeta\\]",
    "ignore-volatile-metadata ?= ?1"
   ],
   "lines": [
    {
     "key": "ignore-volatile-metadata",
     "value": "1",
     "plain": "Makes the game's Unity code keep the strict memory order it was written for, instead of the faster loose order that can scramble its data."
    }
   ],
   "min_build": 0,
   "say": "Servant of the Lake's Unity code runs with a loose memory order on Madeira, and its startup data gets scrambled: you see only the cursor, or it closes after a few seconds. Apply the line below, then start the game again. If it still shows only the cursor or closes, send a new report.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "spaceengine-old-opengl-zink",
   "proof": "fix",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "SpaceEngine",
    "CRITICAL ERROR: Old OpenGL version \\(4\\.1 \\(Core Profile\\) Mesa"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_GL_BACKEND",
     "value": "wmgl",
     "plain": "Runs SpaceEngine's OpenGL on WineMetalGL (OpenGL 4.6) instead of the default driver, which only offers 4.1."
    }
   ],
   "min_build": 0,
   "say": "SpaceEngine closed itself because Madeira's default OpenGL driver only offers OpenGL 4.1 and the game needs newer. The line below switches it to WineMetalGL (OpenGL 4.6). Apply it and start the game again.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "spaceengine-memory-trace",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "SpaceEngine",
    "MADEIRA_GL_BACKEND=wmgl",
    "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira"
   ],
   "none": [
    "\\[mem-bd\\]",
    "MADEIRA_MEM_BREAKDOWN=1"
   ],
   "lines": [
    {
     "key": "swap-mb",
     "value": "8192",
     "plain": "Lets Madeira move up to 8 GB of the game's memory into a file."
    },
    {
     "key": "swap-mode",
     "value": "2",
     "plain": "Puts the game's whole memory blocks into that file, not only the large ones."
    },
    {
     "key": "env.MADEIRA_MEM_BREAKDOWN",
     "value": "1",
     "plain": "Records what is filling the memory (graphics or game data) in the log, so the next fix can target it. Logging only."
    }
   ],
   "min_build": 223,
   "say": "SpaceEngine loads, then runs out of the iPad's memory before the first frame, so iOS closes Madeira. Nobody knows yet what fills that memory. The lines below keep the swap file on and add a recording of what uses the memory. Apply them, start SpaceEngine once, and send the new report with Get Help.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "spaceengine-memory-limits",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "SpaceEngine",
    "MADEIRA_GL_BACKEND=wmgl",
    "MADEIRA_MEM_BREAKDOWN=1",
    "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira"
   ],
   "none": [
    "WINEMETALGL_TRANSIENT_MB=64"
   ],
   "lines": [
    {
     "key": "env.WINEMETALGL_TRANSIENT_MB",
     "value": "64",
     "plain": "Lets the graphics driver hold less temporary memory for drawing."
    },
    {
     "key": "env.WINEMETALGL_PREWARM",
     "value": "0",
     "plain": "Compiles shaders when they are first used instead of all at once."
    },
    {
     "key": "env.WINEMETALGL_PREDICT_PIPELINES",
     "value": "0",
     "plain": "Stops the driver building graphics pipelines ahead of time."
    },
    {
     "key": "env.MADEIRA_GUEST_LOG",
     "value": "all",
     "plain": "Copies SpaceEngine's own log into the report. Logging only."
    },
    {
     "key": "env.MADEIRA_GUEST_LOG_LIMIT",
     "value": "3000",
     "plain": "How many lines of that log to copy. Logging only."
    }
   ],
   "min_build": 231,
   "say": "SpaceEngine runs out of the iPad's memory while it sets up its first view; graphics grow the most at that point. The steps make the game use less memory and the lines trim the graphics driver. This has not been tried on this game yet, so it may not be enough.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "spaceengine-limits-237",
   "proof": "fix",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: SpaceEngine\\b",
    "WINEMETALGL_TRANSIENT_MB ?= ?64",
    "iOS memory warning #\\d+"
   ],
   "none": [
    "\\[game-cfg-seed\\][^\\n]* set: "
   ],
   "lines": [],
   "min_build": 0,
   "say": "SpaceEngine fills all the memory iOS gives it and then stops. Madeira has a memory limit for this game, but it never reached the game: it was written to the wrong settings folder. That is corrected for the build after 0.2.236. It has not been tested on a device yet. Your settings are fine as they are; there is nothing to change until then.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "hlsl-sampler-param-237",
   "proof": "fix",
   "when": [
    "wrong",
    "crashed"
   ],
   "all": [
    "\\[hlsl-no-compatible\\]\\s+arg \\d+: sampler\\s*$",
    "\\[hlsl-no-compatible\\]\\s+param \\d+: sampler(1D|2D|3D|CUBE)\\b"
   ],
   "none": [
    "iOS memory warning #\\d+"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Madeira refused some of this game's shaders, the small programs that draw its picture, so parts of the picture can be missing or wrong. The game writes them in a way that Windows accepts and Madeira did not. That is corrected for the build after 0.2.236. It has not been tested on a device yet. Your settings are fine; there is nothing to change until then.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "ffxiii-wr-strip-noexec",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[heal-host-prot\\] ml-erE251 wr-strip [^\\n]*4K-page prot=3 host-page prot=7",
    "\\[wr-strip\\] mprotect\\([^)]*, 7\\) FAILED errno=13",
    "^(?:Madeira build|Build): (?:Madeira(?: Nightly)? |v)(?:0\\.2\\.(?:219|2[2-9][0-9]|[3-9][0-9][0-9])\\b|0\\.[3-9]\\.\\d+ \\((?:219|2[2-9][0-9]|[3-9][0-9][0-9])\\))"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_WR_STRIP_NOEXEC=1",
    "\\[game-fixes-auto\\][^\\n]*MADEIRA_WR_STRIP_NOEXEC=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WR_STRIP_NOEXEC",
     "value": "1",
     "plain": "When one of the game's own files writes to its memory, Madeira asks this device for writable memory without the execute permission it refuses."
    }
   ],
   "min_build": 219,
   "say": "The game stopped while loading one of its own files (bink2w32.dll) at start, because Madeira asked this device for memory with a permission it refuses. Apply the line below, then start the game again. It is a test fix, not yet proven on a device. If it still closes, send a new report.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "pacific-drive-dx12-black",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "PenDriverPro-Win64-Shipping\\.exe",
    "\\[madeira-d3d12\\]"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_CHILD_ARGS=[^\\n]*PenDriverPro[^\\n]*-dx11",
    "PenDriverPro[^\\n]*\\s-dx11\\b"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CHILD_ARGS",
     "value": "PenDriverPro-Win64-Shipping.exe -dx11",
     "plain": "Starts Pacific Drive in its DirectX 11 mode, the mode players report shows a picture."
    }
   ],
   "min_build": 0,
   "say": "Pacific Drive started in its DirectX 12 mode, where players report a black screen. Players report it runs in DirectX 11 mode. The line below starts it in that mode, also when you start it from the Desktop entry. Apply it, then start the game again. If the screen stays black, send a new report.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bioshock-alloc-trace",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "Bioshock\\.exe\\+0x3f1721",
    "access violation: read of 0x26689cb6"
   ],
   "none": [
    "MADEIRA_VALLOC_LOG_ALL"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_VALLOC_LOG_ALL",
     "value": "1",
     "plain": "Logs every block of memory BioShock asks for, so the next report shows where the game expected its data to be."
    },
    {
     "key": "env.MADEIRA_FREE_DELAY_MS",
     "value": "0",
     "plain": "Turns the earlier BioShock memory hold back off for this one test run."
    }
   ],
   "min_build": 221,
   "say": "BioShock got past its first crash with the earlier fix, then crashed at a second spot. Apply the lines below (they only add logging for one run), start the game once, and send the new report. After that, Undo them.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "tracker-heap-deadlock",
   "proof": "line",
   "when": [
    "stuck",
    "killed",
    "crashed"
   ],
   "all": [
    "(?:RtlpWaitForCriticalSection section [0-9A-F]+ \"\\.\\./dlls/ntdll/heap\\.c: main process heap section\" wait timed out in thread|\\[census-hold\\] +WAITING-ON addr=0x[0-9a-f]+ea038 age=(?:[7-9]|[0-9]{2,})s INF)",
    "(?:PathOfExileSteam|Potion Craft)\\.exe"
   ],
   "none": [
    "MADEIRA_EC_SECTION_VIEWS=0",
    "\\[tracker-heap\\] rev=tracker-own-heap-1 on"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EC_SECTION_VIEWS",
     "value": "0",
     "plain": "Turns off a list of mapped files that this game does not need and that can lock up with the game's own memory."
    }
   ],
   "min_build": 0,
   "say": "The game froze because two of its threads waited for each other for ever. The line below turns off the list one of them was filling, so they should not meet there. It has not been tried on a device yet. A repair for this is part of Madeira 0.3.6 and newer; it has not been confirmed on a device yet. Apply the line, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "tracker-own-heap-305",
   "proof": "line",
   "when": [
    "stuck",
    "killed",
    "crashed"
   ],
   "all": [
    "(?:RtlpWaitForCriticalSection section [0-9A-F]+ \"\\.\\./dlls/ntdll/heap\\.c: main process heap section\" wait timed out in thread|\\[census-hold\\] +WAITING-ON addr=0x[0-9a-f]+ea038 age=(?:[7-9]|[0-9]{2,})s INF)",
    "(?:Madeira build|Build): [^\\n]*(?:0\\.2\\.(?:30[5-9]|3[1-9]\\d|[4-9]\\d\\d)\\b|0\\.[3-9]\\.\\d+ \\((?:30[5-9]|3[1-9]\\d|[4-9]\\d\\d)\\))"
   ],
   "none": [
    "(?:PathOfExileSteam|Potion Craft)\\.exe",
    "\\[tracker-heap\\] rev=tracker-own-heap-1 on",
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_FEX_TRACKER_OWN_HEAP ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_TRACKER_OWN_HEAP",
     "value": "1",
     "plain": "Keeps one of Madeira's own lists out of the game's memory, so the two can't lock each other up."
    }
   ],
   "min_build": 305,
   "say": "Two parts of the game waited for each other for ever over the game's memory. Madeira has a repair for one known cause of that, and the line below turns it on. Whether it is the cause in this game is not proven, and it has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "frozen-after-game-ended",
   "proof": "line",
   "when": [
    "stuck",
    "crashed",
    "killed"
   ],
   "all": [
    "\\[WineProc\\] still running: 1 child process\\(es\\) \\(services\\.exe\\), \\d{3,} s"
   ],
   "none": [
    "MADEIRA_WAIT_SYSTEM_END ?= ?\\d"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WAIT_SYSTEM_END",
     "value": "1",
     "plain": "Goes back to the library about 10 seconds after the game has ended."
    }
   ],
   "min_build": 235,
   "say": "The game itself had already ended. Madeira was still waiting for one of Windows' own background programs, so its last picture stayed on the screen. With this line Madeira goes back to the library by itself. It doesn't change why the game ended.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "rocket-league-windows-engine",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Rocket League",
    "(?:## Wine Linux game log \\(|\\[obelisk-linux\\] play Sugar|\\[obelisk-hello\\])"
   ],
   "none": [
    "^Engine in this run: (?!Wine Linux)"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Rocket League is running on the Wine Linux engine, and in every Wine Linux run of this game Madeira has on record the game never drew a picture. Madeira's other engine, Wine iOS (the Windows engine), has run Rocket League with a picture, so switch to it. On devices with 6 GB of memory it can still close for lack of memory, and the team is working on that. This report shows a Wine Linux run, so check the Engine setting first.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-launch-update-wait",
   "proof": "line",
   "when": [
    "stuck",
    "killed"
   ],
   "all": [
    "\\[dock-report\\] launch-update-wait=(17|19|20)\\b"
   ],
   "none": [
    "\\[dock-report\\] launch-update-ready=",
    "\\[dock-report\\] launch-client-error=0\\b"
   ],
   "lines": [],
   "min_build": 209,
   "say": "Steam refused to start the game until it is updated, and nothing was downloading while Madeira waited. Update or repair the game from its page in Madeira, then start it again."
  },
  {
   "id": "godot-gl-arm64",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Could not initialize OpenGL\\.[\\s\\S]{0,160}at: DisplayServerWindows \\(platform[\\\\/]windows[\\\\/]display_server_windows\\.cpp:\\d+\\)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_GUEST_MACHINE_X64 ?="
   ],
   "lines": [
    {
     "key": "env.MADEIRA_GUEST_MACHINE_X64",
     "value": "1",
     "plain": "Tells the game it is on a normal PC (x64), so it no longer refuses OpenGL."
    }
   ],
   "min_build": 209,
   "say": "The game's engine, Godot, will not use OpenGL when it is told the PC has an ARM chip, so it stopped before it drew anything. The line below tells it the PC is a normal x64 one. Apply it, then start the game again. It has not been tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mfplay-exe-needs",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[dll-missing\\] rev=\\w+ #\\d+ L\"[Mm][Ff][Pp][Ll][Aa][Yy]\\.[Dd][Ll][Ll]\" status=c0000135",
    "Windows error 0x[Cc]0000135"
   ],
   "none": [
    "\\[optin-dlls\\] mfplay\\.dll -> "
   ],
   "lines": [
    {
     "key": "env.MADEIRA_OPTIN_DLLS",
     "value": "mfplay",
     "plain": "Gives the game the Windows video player file it cannot start without."
    }
   ],
   "min_build": 221,
   "say": "The game cannot start without a Windows file, mfplay.dll, that Madeira has but does not hand out by itself, so it stopped before its window showed. The line below hands it out. Apply it, then start the game again. What the game does after that has not been tested.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "missing-xpsprint",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "(?:\\[dll-missing\\] rev=\\w+ #\\d+ L\"|Library )[Xx][Pp][Ss][Pp][Rr][Ii][Nn][Tt]\\.[Dd][Ll][Ll]\\b"
   ],
   "none": [
    "\\[optin-dlls\\] xpsprint\\.dll -> "
   ],
   "lines": [
    {
     "key": "env.MADEIRA_OPTIN_DLLS",
     "value": "xpsprint",
     "plain": "Gives the game the Windows file it looked for (xpsprint.dll)."
    }
   ],
   "min_build": 201,
   "say": "The game needs a Windows file, xpsprint.dll, that Madeira has but does not hand out by itself, so it stopped before its window showed. The line below hands it out. Apply it, then start the game again. What the game does after that has not been tested.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "tekken7-gfesdk",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "TekkenGame-Win64-Shipping\\.exe (?:crashed: exception|ended itself with Windows error) 0x[cC]0000008"
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_THREAD_FAULT_ISOLATE",
     "value": "GfeSDK.dll",
     "plain": "Ends only the NVIDIA overlay part of the game when it fails, not the whole game."
    }
   ],
   "min_build": 304,
   "say": "A part of the game made for NVIDIA's GeForce Experience overlay (GfeSDK.dll) failed and took the whole game down. The line below ends only that part. It has not been tested on a device.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "eac-launcher-error-window",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "EACLauncherChildWnd' text=\"EAC Launcher Error Background Window|Easy Anti-Cheat failed to initialize"
   ],
   "none": [
    "Game in this report: Rocket ?League"
   ],
   "not_for": [
    "rocket league"
   ],
   "lines": [],
   "min_build": 0,
   "say": "This game starts through Easy Anti-Cheat, which Madeira can't run in this build: it showed its own error (\"Easy Anti-Cheat failed to initialize\") and the game closed. No setting fixes this.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "openssl-old-sha",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[fault_rip\\] cnt=\\d+ rip=0x3c "
   ],
   "none": [],
   "lines": [
    {
     "key": "env.OPENSSL_ia32cap",
     "value": ":0",
     "plain": "Makes the game's old security library skip a piece of code that is known to crash."
    }
   ],
   "min_build": 0,
   "say": "Older Unreal games carry a copy of OpenSSL with a known crash on newer processors, and this crash looks like it. The line below is Intel's own way around it. It is likely, not proven, and has not been tested on a device.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unreal-mfplay-missing",
   "proof": "line",
   "when": [
    "stuck",
    "crashed"
   ],
   "all": [
    "LogWmfMedia: Failed to load mfplay\\.dll|\\[dll-missing\\] rev=\\w+ #\\d+ L\"mfplay\\.dll\" status=c0000135"
   ],
   "none": [
    "\\[optin-dlls\\] mfplay\\.dll -> "
   ],
   "not_for": [
    "PUKEY"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_OPTIN_DLLS",
     "value": "mfplay",
     "plain": "Gives the game the Windows video player file it looked for."
    },
    {
     "key": "env.MADEIRA_WG_64BIT",
     "value": "1",
     "plain": "Uses the 64-bit video decoder so the game's videos can play."
    }
   ],
   "min_build": 221,
   "say": "The game looked for a Windows video player file (mfplay.dll) that Madeira leaves out, so its intro videos and cutscenes can't play. The two lines below turn them on; they work in Minecraft Dungeons. This may not be what stopped the game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "xaudio2-7-missing",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "\\[dll-missing\\] rev=\\w+ #\\d+ L\"C:\\\\+windows\\\\+system32\\\\+xaudio2_7\\.dll\" status=c0000135",
    "no class object \\{5a508685-a254-4fba-9b82-9a24b00306af\\} could be created"
   ],
   "none": [
    "Symlinked \\d+ Microsoft XAudio2 2\\.7 DLLs"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_XAUDIO2_KEEP_BUILTIN",
     "value": "1",
     "plain": "Keeps the sound file (XAudio2 2.7) the game asks for."
    }
   ],
   "min_build": 231,
   "say": "The game asked for the sound system XAudio2 2.7 and Madeira did not have it in place, so the game has no sound and can crash. The line below keeps it in place.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-drm-needs-dock-53",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Steam starts: not used \\(this game starts directly",
    "exit code 53\\b"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game closed because it is set to start on its own, and it needs Steam running to open (it quit with exit code 53). Start it through Madeira Dock instead.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "jit-pool-own-setting-too-small",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "JIT pool overridden to (?:2[5-9]\\d|[34]\\d\\d)MB via the game's settings",
    "\\[jit-pool\\] EXHAUSTED|JIT pool ran out \\d+x"
   ],
   "none": [
    "^Device: [^\\n]*, 3\\d{3} MB RAM|hw\\.memsize says 3\\d{3} MB|\\[footprint\\][^\\n]* phys=[3-9]\\d\\d MB [^\\n]* left=1\\d{3} MB"
   ],
   "not_for": [
    "rockstar",
    "red dead",
    "rdr2",
    "grand theft",
    "gta",
    "max payne",
    "noire"
   ],
   "lines": [
    {
     "key": "pool",
     "value": "896",
     "plain": "Gives this game Madeira's normal amount of code memory; its own setting had made it much smaller."
    }
   ],
   "min_build": 0,
   "say": "This game's own settings make the code memory much smaller than normal, and it ran out while starting. The line below puts the normal size back. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "ow2-shared-section",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "SHARES its section with another view",
    "\\[jit-copy\\] ml634 #\\d+ PRE-REMAP 0x[0-9a-f]+\\+0x[0-9a-f]+: 0/\\d+ bytes nonzero",
    "\"Overwatch_loader\\.dll\" failed to initialize"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_SHARED_SECTION_EXEC=1",
    "\\[game-fixes-auto\\][^\\n]*MADEIRA_SHARED_SECTION_EXEC=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SHARED_SECTION_EXEC",
     "value": "1",
     "plain": "Keeps the memory the game's loader shares between two views of one file, so its translated code is not copied empty."
    },
    {
     "key": "env.MADEIRA_NTDLL_DATA_SYNC_RANGE",
     "value": "1",
     "plain": "Keeps a Windows system memory range in step while the game starts."
    },
    {
     "key": "env.MADEIRA_FAULT_GUARD_RATE",
     "value": "1",
     "plain": "Lets Madeira's crash guard handle repeated memory faults at start instead of stopping at the first."
    },
    {
     "key": "env.FEX_MULTIBLOCK",
     "value": "0",
     "plain": "Translates the game's code one block at a time, which let Overwatch get through its start-up in more runs."
    },
    {
     "key": "env.MADEIRA_X64_RWX_PLAIN",
     "value": "1",
     "plain": "Lets the game's code memory be plain read-write-execute memory, which got Overwatch to its first game code sooner."
    }
   ],
   "min_build": 201,
   "say": "The game's own loader stopped during start-up (\"failed to initialize\") right after Madeira copied a shared piece of its memory in empty. These five lines fix that first stop and let the game get further through its start-up. They only get it past the first crash: Overwatch has not reached gameplay on any build yet, so the next log may show a different stop. Apply the lines below, start the game again and send a new report if it stops.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d2r-shared-section",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "SHARES its section with another view",
    "\\[jit-copy\\] ml634 #\\d+ PRE-REMAP 0x[0-9a-f]+\\+0x[0-9a-f]+: 0/\\d+ bytes nonzero",
    "\"D2R_loader\\.dll\" failed to initialize"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_SHARED_SECTION_EXEC=1",
    "\\[game-fixes-auto\\][^\\n]*MADEIRA_SHARED_SECTION_EXEC=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SHARED_SECTION_EXEC",
     "value": "1",
     "plain": "Keeps the memory the game's loader shares between two views of one file, so its translated code is not copied empty."
    },
    {
     "key": "env.MADEIRA_NTDLL_DATA_SYNC_RANGE",
     "value": "1",
     "plain": "Keeps a Windows system memory range in step while the game starts."
    },
    {
     "key": "env.MADEIRA_FAULT_GUARD_RATE",
     "value": "1",
     "plain": "Lets Madeira's crash guard handle repeated memory faults at start instead of stopping at the first."
    }
   ],
   "min_build": 201,
   "say": "The game's own loader stopped during start-up (\"failed to initialize\") right after Madeira copied a shared piece of its memory in empty. These three lines fix that first stop. This only gets the game past this first crash; Overwatch has not reached gameplay on any build yet, so the next log may show a different stop. Apply the lines below, start the game again and send a new report if it stops.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unity-heap-blocks-no-room",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[alloc-fail\\] ml814 #\\d+ status=c0000017 hint=0x0 size=0x1ffff000 type=0x2000",
    "UnityPlayer\\.dll"
   ],
   "none": [
    "-systemallocator",
    "env\\.MADEIRA_UNITY_SYSTEM_ALLOCATOR ?= ?0"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_UNITY_SYSTEM_ALLOCATOR",
     "value": "1",
     "plain": "Starts this Unity game with Unity's own -systemallocator option, so it stops asking for 511 MB blocks of address space your device can't give it."
    }
   ],
   "min_build": 233,
   "say": "This Unity game asks for memory in 511 MB blocks, and the app has no room left for another one on your device, so the game stops while it starts. The line below makes Unity ask for smaller pieces. On a Steam game the line alone does nothing yet on this build, so also type -systemallocator in the game's Launch arguments (on the game's page). Apply it, then start the game again.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unity-heaps-block-steam-library",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[bigres\\] tid=[0-9a-f]+ #\\d+ size=0x1ffff000",
    "\\[va-scan\\] FAILED [^\\n]*size=0x18[0-9a-f]{5} ",
    "\\[dll-missing\\][^\\n]*steamclient64\\.dll\\\" status=c0000017",
    "UnityPlayer\\.dll"
   ],
   "none": [
    "-systemallocator",
    "env\\.MADEIRA_UNITY_SYSTEM_ALLOCATOR ?= ?0",
    "no JIT-pool copy for executable section"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_UNITY_SYSTEM_ALLOCATOR",
     "value": "1",
     "plain": "Starts this Unity game with Unity's own -systemallocator option, so it stops asking for 511 MB blocks of address space your device can't give it."
    }
   ],
   "min_build": 233,
   "say": "This Unity game fills the app's address space with its own memory blocks, so Steam's library can't load and the game starts without Steam. The line below makes Unity ask for smaller pieces. On a Steam game the line alone does nothing yet on this build, so also type -systemallocator in the game's Launch arguments (on the game's page). Apply it, then start the game again.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "graveyard-keeper-epic-window",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "(?:EOSBootstrapper|eosbootstrapper)\\.exe",
    "(?:Graveyard Keeper|graveyard keeper)\\.exe",
    "\\[child-desktop\\] [^\\n]*retry 0xc0000008 -> top_window=0|CreateWindow failed with error 5|still run \\([^)]*graveyard keeper\\.exe"
   ],
   "none": [
    "MADEIRA_EPIC_PROGRAM"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EPIC_PROGRAM",
     "value": "Graveyard Keeper.exe",
     "plain": "Starts the game itself instead of Epic's small starter program, so it can open its window."
    }
   ],
   "min_build": 218,
   "say": "Epic's small starter program opens Graveyard Keeper and then closes, and the game can't open its window that way. The line below starts the game itself. Apply it, then start the game again. If it stops later while loading, send a new report.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "gta-640x480-video-mode",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[win-name\\][^\\n]*text=\"Cannot find 640x480 video mode\""
   ],
   "none": [
    "\\[vmode\\] vmode-depths rev=\\d+"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_VMODE_DEPTHS",
     "value": "1",
     "plain": "Lists every screen size at 16-bit and 8-bit colour too, as Windows does, for old games that look for those modes."
    }
   ],
   "min_build": 231,
   "say": "The game showed its own error box, \"Cannot find 640x480 video mode\", and did not start. Madeira lists screen modes at 32-bit colour only; this line adds the 16-bit and 8-bit modes old games look for. It is new and not yet confirmed on this game, so send a new report if the box still shows.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sdl-pad-generic",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[pad-auto\\] picked generic HID: [Ss][Dd][Ll][23]\\.[Dd][Ll][Ll] in the game folder",
    "\\[touch-xinput\\] connected=1"
   ],
   "none": [
    "^(?:Madeira build|Build): (?:Madeira(?: Nightly)? |v)(?:0\\.2\\.(?:23[1-9]|2[4-9][0-9]|[3-9][0-9][0-9])\\b|0\\.[3-9]\\.\\d+ \\((?:23[1-9]|2[4-9][0-9]|[3-9][0-9][0-9])\\))",
    "\\[game-cfg\\][^\\n]*MADEIRA_PAD_MODE=",
    "\\[game-cfg\\][^\\n]*SDL_JOYSTICK_RAWINPUT=0"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_PAD_MODE",
     "value": "xinput",
     "plain": "Gives this game an Xbox controller, which it can read."
    },
    {
     "key": "env.SDL_JOYSTICK_RAWINPUT",
     "value": "0",
     "plain": "Stops the game's controller library from using its own raw reading, so the Xbox controller is the one it sees."
    }
   ],
   "min_build": 0,
   "say": "This game was given a controller type it can't read. These two lines give it an Xbox controller. Try them, then start the game again; they have not been tested on this game yet, so send a new report if the controls still do not work.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "beamng-webview-forgotten-code",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: BeamNG",
    "Exception: Code: C0000005 Address: (7[0-9A-F]{9}) AV EXEC of \\1"
   ],
   "none": [
    "MADEIRA_LAZY_PLACEHOLDERS ?= ?0(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_LAZY_PLACEHOLDERS",
     "value": "0",
     "plain": "Keeps the game's built-in web pages and its scripts in separate memory."
    }
   ],
   "min_build": 0,
   "say": "BeamNG.drive stopped because Madeira lost track of some of the game's own script code. In two full logs this came from the game's built-in web pages, which show its menus. The line below should keep the two apart. It has not been tested on a device for this game yet.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sts2-iphone-opengl",
   "proof": "fix",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Slay the Spire 2",
    "Device: iPhone",
    "\\[madeira-d3d12\\]"
   ],
   "none": [
    "rendering-driver",
    "MADEIRA_CHILD_ARGS="
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CHILD_ARGS",
     "value": "SlayTheSpire2.exe --rendering-driver opengl3",
     "plain": "Starts the game with OpenGL graphics instead of Direct3D 12."
    }
   ],
   "min_build": 209,
   "say": "On an iPhone, Slay the Spire 2 used up memory or stopped soon after it started drawing with Direct3D 12. The same iPhone model played it with OpenGL graphics for up to 7 minutes at a time. The line below starts the game with OpenGL. On other iPhone models it has not been tried.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sleeping-dogs-6gb",
   "proof": "fix",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Game in this report: Sleeping Dogs: Definitive Edition",
    "Device: (?:iPhone1[1-5],\\d|iPad1[12],\\d|iPad13,(?:1|2|18|19),|iPad14,[12],|iPad15,[78],)",
    "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira"
   ],
   "none": [
    "mipClampBC=[1-9]"
   ],
   "lines": [
    {
     "key": "swap-mb",
     "value": "8192",
     "plain": "Lets Madeira move up to 8 GB of the game's memory into a file."
    },
    {
     "key": "swap-mode",
     "value": "2",
     "plain": "Puts the game's whole memory blocks into that file, not only the large ones."
    },
    {
     "key": "dxmt",
     "value": "d3d11.mipClampBC=1",
     "plain": "Leaves out the largest size of the game's textures, so they take about a quarter of the memory. Slightly less sharp."
    }
   ],
   "min_build": 0,
   "say": "The game used up the device's memory, so iOS closed Madeira. This device's graphics chip can't read the game's compressed textures, so Madeira unpacks them to 4 to 8 times their size. With the lines below, the same iPhone model played it for 11 minutes without being closed.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "old-gpu-compressed-textures",
   "proof": "fix",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Device: (?:iPhone1[1-5],\\d|iPad1[12],\\d|iPad13,(?:1|2|18|19),|iPad14,[12],|iPad15,[78],)|supportsBCTextureCompression = NO",
    "^Device: |TOTAL logical BC bytes = [1-9]\\d{5,}KB",
    "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira",
    "d3d11_buffer:CreateBuffer live="
   ],
   "none": [
    "MADEIRA_DXMT_BC_ASTC=",
    "mipClampBC=[1-9]",
    "Game in this report: Sleeping Dogs",
    "SpaceEngine",
    "Game in this report: Rocket ?League",
    "\\[game-end\\][^\\n]*Windows error 0xC0000005"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DXMT_BC_ASTC",
     "value": "1",
     "plain": "Keeps the game's compressed textures small on this device's graphics chip. Loading takes longer."
    }
   ],
   "min_build": 232,
   "say": "The game used up the device's memory, so iOS closed Madeira. This device's graphics chip can't read the compressed textures PC games use, so Madeira unpacks them to 4 to 8 times their size. The line below stores them in a small form the chip can read. In one long run of another game (Slime Rancher, iPhone 12 Pro Max) that made 933 MB out of 3734 MB. It has not been tried with this game, and loading takes longer.",
   "evidence": [
    "4 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "memory-kill-no-swap",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira \\| mem-split: donor \\d+/\\d+ MB \\(\\d+ guarded\\), swap file 0 MB"
   ],
   "none": [
    "Game in this report: Project Zomboid",
    "SpaceEngine",
    "game config \\d+ line\\(s\\): [^|]*\\bswap-mb\\b",
    "\\[game-end\\][^\\n]*Windows error 0xC0000005",
    "renderer_dx12\\.jai",
    "last-run-end how=ios-background"
   ],
   "lines": [
    {
     "key": "swap-mb",
     "value": "8192",
     "plain": "Lets Madeira move up to 8 GB of the game's memory into a file on the device's storage, so iOS doesn't close it."
    },
    {
     "key": "swap-mode",
     "value": "2",
     "plain": "Puts the game's whole memory blocks into that file, not only the large ones."
    }
   ],
   "min_build": 0,
   "say": "The game used up the device's memory, so iOS closed Madeira. Madeira's swap file was not in use. The two lines below let Madeira move part of the game's memory into a file. Apply them, then start the game again.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "memory-kill-swap-on-trace",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira \\| mem-split: donor \\d+/\\d+ MB \\(\\d+ guarded\\), swap file [1-9]\\d* MB"
   ],
   "none": [
    "\\[mem-bd\\]",
    "MADEIRA_MEM_BREAKDOWN=1",
    "SpaceEngine",
    "\\[game-end\\][^\\n]*Windows error 0xC0000005",
    "renderer_dx12\\.jai"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_MEM_BREAKDOWN",
     "value": "1",
     "plain": "Records what is filling the memory (graphics or game data) in the log, so the next fix can target it. Logging only."
    }
   ],
   "min_build": 229,
   "say": "The game used up the device's memory even with Madeira's swap file on, so iOS closed Madeira. The log does not say yet what the rest of the memory is. The line below records it. Apply it, play until the game closes again, and send the new report with Get Help.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "small-phone-pool-512",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "iOS memory warning #\\d+: (?:1[5-9]\\d\\d|20\\d\\d) MB in use, [1-4]\\d\\d MB left before iOS ends Madeira \\| mem-split: donor \\d+/\\d+ MB \\(\\d+ guarded\\), swap file \\d+ MB(?:, swap disk \\d+ MB)?, JIT pool (?:\\d\\d?|[12]\\d\\d|3[0-5]\\d)/[78]\\d\\d MB"
   ],
   "none": [
    "\\[jit-pool\\] EXHAUSTED",
    "JIT pool ran out \\d+x",
    "MB used, ran out \\d+x",
    "during: (?:Big Picture|Desktop|Steam)",
    "JIT pool overridden to \\d+MB"
   ],
   "not_for": [
    "rockstar",
    "red dead",
    "rdr2",
    "grand theft",
    "gta",
    "max payne",
    "noire"
   ],
   "lines": [
    {
     "key": "pool",
     "value": "512",
     "plain": "Sets aside 512 MB for translated code instead of 896 MB. The whole amount counts against this phone's memory limit even when the game uses little of it."
    }
   ],
   "min_build": 0,
   "say": "The game came close to this phone's memory limit, where iOS closes Madeira. Madeira had set aside about 896 MB for translated code and the game used well under half of it. The line below sets aside 512 MB instead, which leaves the game up to 384 MB more. Apply it, then start the game again.",
   "evidence": [
    "4 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sod2-cef-arial-font",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "UnrealCEFSubProcess\\.exe",
    "libcef\\.dll\\+0x2212d4f"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_ARIAL_FONT=1",
    "MADEIRA_ARIAL_FONT ?= ?1",
    "\\[fonts\\][^\\n]*\\b(?:[6-9]|\\d\\d) families"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_ARIAL_FONT",
     "value": "1",
     "plain": "Adds the Arial font files to Madeira's Windows fonts folder, which the game's sign-in window looks for."
    }
   ],
   "min_build": 198,
   "say": "The game's sign-in window crashed because it looks for the Arial font and Madeira's Windows folder has none. The line below adds it. Apply it, then start the game again. This fixes that crash only; it has not been confirmed on a device yet, and it does not get past Microsoft's \"are you a robot\" check, so the sign-in may still not finish.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mcd2-cef-pools-refused",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Dungeons-Win64-Shipping\\.exe",
    "\\[jumbo#\\d+\\][^\\n]*size=0x(?:800000000|bffff0000) [^\\n]*st=0xc00000(?:17|18)",
    "Exception: Code: 80000003 Address: [0-9A-Fa-f]+"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_SC_PA_POOLS=2",
    "\\[sc-cef\\] layout 2"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Gives the game's built-in browser a smaller layout for its big memory pools, so they fit in the address space this device has."
    },
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "Dungeons-Win64-Shipping.exe",
     "plain": "Tells Madeira that this program is the one running the game's built-in browser."
    }
   ],
   "min_build": 229,
   "say": "The game's built-in browser asked for several 32 GB memory blocks, got none, and stopped itself. These two lines give it a smaller layout. Try them, then start the game again and send the new report with Get Help. They have not been tested on a device yet, so this may not be the only problem.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "inzoi-cef-pools-refused",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "inZOI-Win64-Shipping\\.exe",
    "\\[jumbo#\\d+\\][^\\n]*size=0xbffff0000 [^\\n]*st=0xc0000017"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_SC_PA_POOLS ?= ?2(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Gives the game's built-in browser a smaller layout for its big memory pools, so they fit in the address space this device has."
    },
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "inZOI-Win64-Shipping.exe",
     "plain": "Tells Madeira that this program is the one running the game's built-in browser."
    },
    {
     "key": "env.MADEIRA_SC2_PA32_ALIGN16",
     "value": "1",
     "plain": "Lets the smaller memory pool sit in a gap that would otherwise not fit."
    }
   ],
   "min_build": 232,
   "say": "The game's built-in browser asked for several 32 GB blocks of address space, and got none. The three lines below keep room for it. They have not been tested on a device for this game yet, so this may not be the only problem.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mw5-clans-cef-pools-refused",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "MechWarrior-Win64-Shipping\\.exe",
    "\\[jumbo#\\d+\\][^\\n]*size=0xbffff0000 [^\\n]*st=0xc0000017"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_SC_PA_POOLS ?= ?2(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Gives the game's built-in browser a smaller layout for its big memory pools, so they fit in the address space this device has."
    },
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "MechWarrior-Win64-Shipping.exe",
     "plain": "Tells Madeira that this program is the one running the game's built-in browser."
    },
    {
     "key": "env.MADEIRA_SC2_PA32_ALIGN16",
     "value": "1",
     "plain": "Lets the smaller memory pool sit in a gap that would otherwise not fit."
    }
   ],
   "min_build": 232,
   "say": "The game's built-in browser asked for several 32 GB blocks of address space, and got none. The three lines below keep room for it. They have not been tested on a device for this game yet, so this may not be the only problem.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "pool-child-reserve-refused",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[pool-child-reserve\\] 0x[0-9a-f]+ bytes not bumped: only the child-boot reserve is left",
    "\\[jit-pool\\] EXHAUSTED \\(image",
    "Kimetsu|Hinokami|Dawn of Defiance|Dawn-of-Defiance|DawnOfDefiance"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_POOL_CHILD_RESERVE=0",
    "\\[pool-reserve-lend\\]"
   ],
   "not_for": [
    "state of decay",
    "halo",
    "poppy"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_POOL_CHILD_RESERVE",
     "value": "0",
     "plain": "Lets the game's own files use the last few MB of translated-code memory that are normally kept back for helper programs."
    }
   ],
   "min_build": 215,
   "say": "Madeira refused to load some of the game's own files because the last 8 MB of translated-code memory is kept back for helper programs, and the files still fitted. The line below stops keeping that back. Try it, then start the game again. It removes this refusal; it is not confirmed that the game then runs.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "pragmata-null-lookup",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "PRAGMATA\\.exe",
    "Address: 144FD3863|unimplemented: ID3D12PipelineState::GetCachedBlob"
   ],
   "none": [
    "d3d12-binding-tier=3"
   ],
   "lines": [
    {
     "key": "d3d12-pso-cached-blob",
     "value": "1",
     "plain": "Answers a graphics question the game asks while preparing its shaders."
    },
    {
     "key": "d3d12-binding-tier",
     "value": "3",
     "plain": "Reports the graphics features this kind of game expects."
    },
    {
     "key": "d3d12-fl-12-1",
     "value": "1",
     "plain": "Reports the graphics level this kind of game expects."
    },
    {
     "key": "d3d12-tile-based",
     "value": "0",
     "plain": "Describes the graphics chip the way a PC card is described."
    },
    {
     "key": "d3d12-tiled-resources",
     "value": "1",
     "plain": "Reports support for a texture feature the game looks for."
    },
    {
     "key": "d3d12-typed-uav-load",
     "value": "1",
     "plain": "Reports support for a texture-reading feature the game looks for."
    }
   ],
   "min_build": 215,
   "say": "PRAGMATA stopped by itself while setting up its graphics. The lines below fixed the same crash in Resident Evil Requiem, which uses the same engine; they are not yet tried on PRAGMATA. Apply them, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "nwjs-chromium-lean",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "--type=(?:cra|gpu|ren|uti)|nw\\.dll",
    "\\[jit-pool\\] EXHAUSTED"
   ],
   "none": [
    "MADEIRA_CHROMIUM_LEAN=1",
    "steamwebhelper",
    "EpicWebHelper",
    "Battle\\.net\\.exe"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CHROMIUM_LEAN",
     "value": "1",
     "plain": "Starts this game with fewer helper programs, so they don't fill translated-code memory."
    },
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Runs the game's large files in place instead of copying them into translated-code memory."
    },
    {
     "key": "pool-split",
     "value": "1",
     "plain": "Lets translated-code memory use the space on both sides of the main thread's stack."
    }
   ],
   "min_build": 232,
   "say": "This game is built on a web browser that starts many helper programs, and together they filled Madeira's translated-code memory. Apply the fix below, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fixed-base-address-taken",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "failed to create main module[^\\n]*status c0000018",
    "ml1034: could NOT reserve the executable window|\\[exe-window\\] could NOT widen the window|\\[win-occupants\\] at image load: 0x14[0-9a-f]{7}\\+"
   ],
   "not_for": [
    "civilization",
    "persona 4",
    "lego"
   ],
   "lines": [],
   "min_build": 0,
   "say": "This game can load at only one place in memory, and that place was taken this time. Closing Madeira and opening it again usually frees it, so try the steps below."
  },
  {
   "id": "alert-lost-wakeup-32bit",
   "proof": "line",
   "when": [
    "stuck",
    "killed",
    "crashed"
   ],
   "all": [
    "\\[waiters\\]  tid=[0-9a-f]+ addr=0x[0-9a-f]*[26ae] age=(?:[3-9][0-9]|[0-9]{3,})s INF w0=0000000[1-9a-f]",
    "game presents \\+0 \\(STALLED"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_ALERT_RECHECK_MS=",
    "\\[woa-lost\\]"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_ALERT_RECHECK_MS",
     "value": "200",
     "plain": "Makes a waiting game thread look again every fifth of a second, so a missed wake-up becomes a short pause instead of a freeze."
    }
   ],
   "min_build": 221,
   "say": "The picture stopped because one of the game's threads is waiting for a signal that never arrived. The line below makes it check again every fifth of a second. Try it, then start the game again. It has not been tested on this game yet, so send a new report if it still freezes.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "pool-short-topup",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Dome Keeper|Dome-Keeper|Dawn of Defiance|Dawn-of-Defiance|DawnOfDefiance",
    "\\[pool-split\\] ml1036 pair placed: [^\\n]*?[ ,](?:[1-7][0-9][0-9]|[1-9][0-9]?)MB in all",
    "\\[jit-pool\\] EXHAUSTED \\(image [^)]*\\): want=0x[0-9a-f]{1,7}\\b"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*\\bpool-mid=",
    "\\[game-cfg\\][^\\n]*\\bpool-low="
   ],
   "lines": [
    {
     "key": "pool-mid",
     "value": "1",
     "plain": "Lets Madeira use the free memory between its two code-memory regions, which the game's small files were refused for lack of."
    },
    {
     "key": "pool-low",
     "value": "1",
     "plain": "Lets Madeira use free memory below the program for a bigger code-memory pool."
    }
   ],
   "min_build": 221,
   "say": "Madeira's translated-code memory for this game came out smaller than usual and ran out while the game was loading its own files. The two lines below let it use free memory it had left over. Try them, then start the game again. They have not been tested on a device, so send a new report if it still stops.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "child-ec-ntdll-fd",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "\\[child-ntdll\\] EC ranges marked for copy",
    "\\[child-end\\] falloutnvlauncher\\.exe status=0xc00000fd lived=0\\.[0-9]+s"
   ],
   "none": [
    "MADEIRA_EC_WOW_NTDLL=1",
    "MADEIRA_EPIC_PROGRAM="
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EC_WOW_NTDLL",
     "value": "1",
     "plain": "Lets the game's 32-bit helper program start; it stopped at once."
    }
   ],
   "min_build": 232,
   "say": "The game's small 32-bit launcher program stopped the moment it started (status 0xC00000FD). The line below lets it start. Try it, then start the game again. It is not tested on a device yet, so this may not be the only problem.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fnv-epic-launcher-skip",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "Epic Games\\\\FalloutNewVegas",
    "\\[child-ntdll\\] EC ranges marked for copy",
    "\\[child-end\\] falloutnvlauncher\\.exe status=0xc00000fd"
   ],
   "none": [
    "MADEIRA_EPIC_PROGRAM="
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EPIC_PROGRAM",
     "value": "FalloutNV.exe",
     "plain": "Starts the game itself instead of its launcher program, which stops at once."
    }
   ],
   "min_build": 218,
   "say": "The launcher that comes with this Epic copy of Fallout: New Vegas stops the moment it starts, so the game never opens. The line below starts the game itself and skips the launcher. Try it, then start the game again. It is not tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-api-direct-no-dock",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[steam-start\\] app=[0-9]+ direct",
    "\\[S_API FAIL\\] SteamAPI_Init\\(\\) failed; (?:create pipe failed|unable to locate a running instance)"
   ],
   "none": [
    "\\[steam-start\\] app=[0-9]+ dock"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game was started on its own, without Steam running, so it could not reach Steam (SteamAPI_Init failed). Starting it through Madeira Dock runs Steam for it."
  },
  {
   "id": "steam-needs-nov-client",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "^(?!\\[guest-log\\])[^\\n]*No SteamUtils011",
    "session-client-adapter=202601"
   ],
   "none": [
    "session-client-adapter=202611"
   ],
   "lines": [],
   "min_build": 229,
   "say": "The game needs a newer Steam client than the one Madeira Dock is using (\"No SteamUtils011\"). The steps below switch to the newer one. This gets past that Steam error; it is not a confirmed fix for the game, which may stop at something else next."
  },
  {
   "id": "drg-dbghelp-loop",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Game in this report: Deep Rock Galactic",
    "unimplemented function dbghelp\\.dll\\.MiniDumpWriteDump"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*\\bdbgcore=",
    "\\[WineProc\\] dbgcore = stub"
   ],
   "lines": [
    {
     "key": "dbgcore",
     "value": "stub",
     "plain": "Gives the game a stand-in for the crash-report library it asks for, so a graphics-driver check no longer loops until the game stops."
    }
   ],
   "min_build": 209,
   "say": "Deep Rock Galactic stopped (code 0xC00000FD) after its graphics add-on asked for a crash-report library that Madeira does not have, about two thousand times. The line below gives it a stand-in. Try it, then start the game again. It has not been tested on a device yet, so send a new report if it still stops.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "streamline-dump-loop",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "unimplemented function dbghelp\\.dll\\.MiniDumpWriteDump|not found for forward 'dbgcore\\.MiniDumpWriteDump'",
    "[Cc]00000[Ff][Dd]"
   ],
   "none": [
    "Game in this report: Deep Rock Galactic",
    "\\[game-cfg\\][^\\n]*\\bdbgcore=",
    "\\[WineProc\\] dbgcore = stub"
   ],
   "lines": [
    {
     "key": "dbgcore",
     "value": "stub",
     "plain": "Gives the game a stand-in for the crash-report library it asks for, so a graphics-driver check no longer loops until the game stops."
    }
   ],
   "min_build": 233,
   "say": "The game stopped (code 0xC00000FD) after one of its files asked for a crash-report library that Madeira does not have, over a thousand times. The line below gives it a stand-in. If \"Report an NVIDIA GPU\" is on for this game, turning it off is another way. It has not been tested on a device yet, so send a new report if it still stops.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "drg-small-phone-memory",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Game in this report: Deep Rock Galactic",
    "iOS memory warning #[0-9]+: [0-9]+ MB in use, [0-9]+ MB left before iOS ends Madeira",
    "^Device: [^\\n]*, [0-9]{4} MB RAM"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*\\bswap-mb=",
    "\\[game-cfg\\][^\\n]*\\bvram-mb="
   ],
   "lines": [
    {
     "key": "pool",
     "value": "640",
     "plain": "Sets aside 640 MB for translated code instead of 896 MB; this game used under half of it."
    },
    {
     "key": "swap-mb",
     "value": "8192",
     "plain": "Lets Madeira move up to 8 GB of the game's memory into a file on the device's storage."
    },
    {
     "key": "swap-mode",
     "value": "2",
     "plain": "Puts the game's whole memory blocks into that file."
    },
    {
     "key": "swap-images",
     "value": "1",
     "plain": "Also puts the game's own program files into that file."
    },
    {
     "key": "vram-mb",
     "value": "768",
     "plain": "Tells the game this device has 768 MB of video memory, so it asks for less."
    },
    {
     "key": "env.MADEIRA_SWAP_MIN_KB",
     "value": "64",
     "plain": "Lets the file take small 64 KB blocks, which this game uses a lot of."
    }
   ],
   "min_build": 209,
   "say": "Deep Rock Galactic reached this device's memory limit, where iOS closes Madeira. The lines below make the game ask for less memory and let Madeira move more of it into a file. Apply them, then start the game again. A 6 GB iPhone ran 9.5 minutes with settings close to these; the exact set has not run on a device, so send a new report if it still closes.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "small-phone-pool-too-small",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "^Device: [^\\n]*, 3\\d{3} MB RAM|hw\\.memsize says 3\\d{3} MB|\\[footprint\\][^\\n]* phys=[3-9]\\d\\d MB [^\\n]* left=1\\d{3} MB",
    "JIT pool overridden to (?:2[5-9]\\d|[34]\\d\\d|50\\d|51[01])MB",
    "\\[jit-pool\\] EXHAUSTED|JIT pool ran out \\d+x"
   ],
   "not_for": [
    "rockstar",
    "red dead",
    "rdr2",
    "grand theft",
    "gta",
    "max payne",
    "noire"
   ],
   "lines": [
    {
     "key": "pool",
     "value": "512",
     "plain": "Sets aside 512 MB for translated code. The size set now is too small for this game, and the normal 896 MB takes over a third of this phone's memory."
    }
   ],
   "min_build": 0,
   "say": "The space for translated code was set too small, and the game ran out of it while loading. The line below gives this game 512 MB, which leaves more of this phone's memory free than the normal 896 MB. Apply it, then close and open Madeira and start the game again.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "small-phone-pool-512-ran-out",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "^Device: [^\\n]*, 3\\d{3} MB RAM|hw\\.memsize says 3\\d{3} MB|\\[footprint\\][^\\n]* phys=[3-9]\\d\\d MB [^\\n]* left=1\\d{3} MB",
    "JIT pool overridden to (?:51[2-9]|5[2-9]\\d|6[0-3]\\d)MB",
    "\\[jit-pool\\] EXHAUSTED|JIT pool ran out \\d+x"
   ],
   "not_for": [
    "rockstar",
    "red dead",
    "rdr2",
    "grand theft",
    "gta",
    "max payne",
    "noire"
   ],
   "lines": [
    {
     "key": "pool",
     "value": "640",
     "plain": "Sets aside 640 MB for translated code, a little more than now, because this game ran out of it."
    }
   ],
   "min_build": 0,
   "say": "The game ran out of space for translated code while loading. The line below gives it 640 MB. Apply it, then close and open Madeira and start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "small-phone-pool-own-too-big",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "iOS memory warning #\\d+: (?:1[5-9]\\d\\d|20\\d\\d) MB in use, [1-4]\\d\\d MB left before iOS ends Madeira[^\\n]*JIT pool (?:\\d\\d?|1\\d\\d|2[0-4]\\d)/(?:6[4-9]\\d|[789]\\d\\d|1[01]\\d\\d) MB",
    "JIT pool overridden to (?:6[4-9]\\d|[789]\\d\\d|1[01]\\d\\d)MB"
   ],
   "none": [
    "\\[jit-pool\\] EXHAUSTED|JIT pool ran out \\d+x",
    "MB used, ran out \\d+x",
    "during: (?:Big Picture|Desktop|Steam)"
   ],
   "not_for": [
    "rockstar",
    "red dead",
    "rdr2",
    "grand theft",
    "gta",
    "max payne",
    "noire"
   ],
   "lines": [
    {
     "key": "pool",
     "value": "512",
     "plain": "Sets aside 512 MB for translated code instead of the bigger size set now. The whole amount counts against this phone's memory limit even when the game uses little of it."
    }
   ],
   "min_build": 0,
   "say": "The game came close to this phone's memory limit, where iOS closes Madeira. The settings set aside far more memory for translated code than this game used. The line below sets aside 512 MB. Apply it, then close and open Madeira and start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "small-phone-textures-clamp",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "d3d11_buffer:CreateBuffer live=",
    "mipClampBC=1\\b",
    "iOS memory warning #\\d+: (?:1[5-9]\\d\\d|20\\d\\d) MB in use, [1-4]\\d\\d MB left before iOS ends Madeira"
   ],
   "none": [
    "MADEIRA_DXMT_BC_ASTC=",
    "MADEIRA_DXMT_ASTC_CLAMP=",
    "Game in this report: Sleeping Dogs",
    "SpaceEngine",
    "Game in this report: Rocket ?League",
    "\\[game-end\\][^\\n]*Windows error 0xC0000005"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DXMT_BC_ASTC",
     "value": "1",
     "plain": "Keeps the game's compressed textures small on this phone's graphics chip. Loading takes longer."
    },
    {
     "key": "env.MADEIRA_DXMT_ASTC_CLAMP",
     "value": "1",
     "plain": "Lets that work together with the smaller-texture setting this game already has."
    }
   ],
   "min_build": 235,
   "say": "The game used up this phone's memory. Its textures are already one size smaller, but this phone's graphics chip still has them unpacked to 4 to 8 times their size. The two lines below keep them small. They have not been tried with this game, and loading takes longer.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "small-phone-textures-stuck-off",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "mipClampBC=1\\b",
    "MADEIRA_DXMT_BC_ASTC ?= ?1",
    "iOS memory warning #\\d+: (?:1[5-9]\\d\\d|20\\d\\d) MB in use, [1-4]\\d\\d MB left before iOS ends Madeira"
   ],
   "none": [
    "MADEIRA_DXMT_ASTC_CLAMP",
    "Game in this report: Sleeping Dogs",
    "SpaceEngine",
    "Game in this report: Rocket ?League",
    "\\[game-end\\][^\\n]*Windows error 0xC0000005"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DXMT_ASTC_CLAMP",
     "value": "1",
     "plain": "Lets this game's two texture settings work together. Until now one switched the other off."
    }
   ],
   "min_build": 235,
   "say": "The game used up this phone's memory. Its settings ask for small textures in two ways, and one switches the other off. The line below lets both work. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "jit-debugger-rx-failed",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Debugger failed to allocate RX memory \\(attempt 0\\)"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Madeira could not get its code memory from the debugger, because the app that switched on JIT stopped answering. This usually happens when Play is pressed more than 30 seconds after JIT was switched on from outside Madeira."
  },
  {
   "id": "re4-vkd3d-sparse",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Resident Evil 4",
    "Failed to get VA for sparse resource",
    "madeira\\.cfg:[^\\n]*\\bd3d12=vkd3d"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Direct3D 12 is set to vkd3d-proton, and the game's memory request for it failed (\"Failed to get VA for sparse resource\"). Madeira's own Direct3D 12 is the default for this game. It is not proven that this fixes it."
  },
  {
   "id": "starsector-screen-dc",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "Couldn't get screen DC!"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_CHILD_DESKTOP_CLASS=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CHILD_DESKTOP_CLASS",
     "value": "1",
     "plain": "Gives the game's helper program the same desktop window classes the main program has, so it can open its window."
    }
   ],
   "min_build": 231,
   "say": "The game's Java program could not get a screen to draw on (\"Couldn't get screen DC\"). The line below gives its helper program a desktop window. Try it, then start the game again. It has not been tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dxvk-no-adapters-d3d11",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "DXVK: No adapters found",
    "Failed to initialize DXVK",
    "d3d11 ?= ?dxvk"
   ],
   "none": [],
   "lines": [],
   "min_build": 231,
   "say": "Direct3D 10/11 is set to \"DXVK on Vulkan (experimental)\". In this run DXVK found no graphics adapter (\"DXVK: No adapters found\") and the game stopped within seconds. Setting it back to DXMT, the default, avoids DXVK."
  },
  {
   "id": "darksiders2-d3dcompiler-47",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Game in this report: Darksiders II(?! *I)",
    "(?:Unhandled page fault on read access to 0+ at address|page fault on read access to 0+ at address) 0*1401EB937"
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_D3DCOMPILER_47",
     "value": "1",
     "plain": "Use Microsoft's own shader compiler file instead of Wine's"
    }
   ],
   "min_build": 229,
   "say": "Darksiders II stopped about 30 seconds in with the same crash address each time. This line is a likely fix, not a proven one: it makes the game use Microsoft's shader compiler file instead of Wine's, which is what fixed a similar Darksiders II crash in Wine. It needs a Microsoft copy of that file on the device, and Madeira's log will say if it found none.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "rimworld-vulkan-moltenvk",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "RimWorld \\(Steam 294100\\)",
    "Unable to find an entry point named 'vkGetInstanceProcAddr'"
   ],
   "none": [],
   "lines": [
    {
     "key": "vulkan",
     "value": "moltenvk",
     "plain": "Use MoltenVK for Vulkan"
    }
   ],
   "min_build": 231,
   "say": "RimWorld stopped because the game looked for a Vulkan function (vkGetInstanceProcAddr) and could not find it. Setting Vulkan to MoltenVK is something to try; it has not been shown to get RimWorld running yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bo3-loading-crash",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Black Ops III|blackops3\\.exe",
    "(?<![1-9A-Fa-f])1412[Cc][Bb]969(?![0-9A-Fa-f])|(?<![1-9A-Fa-f])142[Bb][Cc]4829(?![0-9A-Fa-f])|(?<![1-9A-Fa-f])142[Bb][Cc]4981(?![0-9A-Fa-f])"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Black Ops III crashed while loading its game data. The game's big memory pools run into each other, because Madeira gives them less room than the game expects. Your game files are fine. A fix is written for Madeira 0.3.13 and has been tested on a computer only, not on a phone yet. No game setting cures it before then. In one log from the 0.3.13 test build the fix worked once (the game used 12.7 GB with no recommit)."
  },
  {
   "id": "bo3-loading-swap",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Black Ops III|blackops3\\.exe",
    "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira"
   ],
   "none": [
    "swap-mode ?= ?2\\b",
    "(?<![1-9A-Fa-f])1412[Cc][Bb]969(?![0-9A-Fa-f])|(?<![1-9A-Fa-f])142[Bb][Cc]4829(?![0-9A-Fa-f])|(?<![1-9A-Fa-f])142[Bb][Cc]4981(?![0-9A-Fa-f])"
   ],
   "lines": [
    {
     "key": "swap-mb",
     "value": "8192",
     "plain": "Lets Madeira move up to 8 GB of the game's memory into a file, so iOS is less likely to close it."
    },
    {
     "key": "swap-mode",
     "value": "2",
     "plain": "Puts the game's whole memory blocks into that file, not only the large ones."
    }
   ],
   "min_build": 0,
   "say": "Black Ops III used up the iPhone's memory and iOS closed Madeira. The two lines below let Madeira move part of the game's memory into a file. In one run that was ended by iOS at 8,121 MB with no swap, this is the setting meant for it. Two runs with swap on froze after some minutes, cause not known, so this may not make the game playable.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bo3-steam-pipe",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "BWriteAndReadResult: BReadResult failed",
    "\\[reply-alias\\] tid=\\w+ req=29"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_ALIAS_RELEASE",
     "value": "1",
     "plain": "Makes Madeira forget a memory record when the game gives that memory back, so Steam's answers are not lost."
    }
   ],
   "min_build": 313,
   "say": "Madeira lost one of Steam's answers, and Steam then closed the game. The line below should stop that. In one run on a 0.3.13 test build it worked: the Steam fault was gone and the game reached its title screen. The full code fix is written for Madeira 0.3.14. Apply the line, then start the game again. If other games show both of these lines, the cause is the same in Madeira's code, but the line is untested there, so treat it as a try.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bo3-veh-own-first",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Black Ops III|blackops3\\.exe",
    "\\[wild-exec\\] #1 .*target=00000001[89][0-9A-Fa-f]{7} \\(in no module\\)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_VEH_OWN_FIRST",
     "value": "1",
     "plain": "Makes a thread's own error handler run first, so two checks of the game don't get in each other's way."
    }
   ],
   "min_build": 314,
   "say": "Two parts of the game checked themselves at the same moment and got in each other's way, so it closed. Apply the line below, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bo3-code-room",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Black Ops III|blackops3\\.exe",
    "EXEC ALLOC FAILED[^\\n]*JIT pool exhausted"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Black Ops III ran out of room for the translated code Madeira builds for it, and closed. No game setting gives it more room on this build. In one test a start about 3 minutes after opening Madeira had 352 MB of room and closed while a Zombies map loaded; the next start, about 15 seconds after opening, had 480 MB and ran 271 seconds without a crash. That is one run each, so this may not fix it every time. A fix is written for Madeira 0.3.14 and is not built yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "eac-cannot-start",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Failed to initialize Wine helper buffer|exit_process\\(60105\\)|raw_status=0xeac9|exit_code=0xeac9"
   ],
   "none": [
    "Game in this report: Rocket League",
    "RocketLeague(?:_EAC)?\\.exe"
   ],
   "not_for": [
    "rocket league"
   ],
   "lines": [],
   "min_build": 0,
   "say": "This game starts through Easy Anti-Cheat, which Madeira can't run in this build, so the game can't start. No setting fixes this. Other ways to start some of these games are being tried, but nothing is promised and none has been tested on a device yet."
  },
  {
   "id": "big-exe-pool-copy",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[jit-pool\\] EXHAUSTED \\(image 0x[0-9a-f]+\\+0x[0-9a-f]+\\): want=0x(?:[89a-f][0-9a-f]{6}|[1-9a-f][0-9a-f]{7})\\b"
   ],
   "none": [
    "\\[game-cfg\\] env[^\\n]*MADEIRA_X64_IMAGE_NOCOPY=1",
    "(?:[sS][tT][eE][aA][mM][rR][iI][pP]|unpackgames|RE\\.Requiem\\.Deluxe)"
   ],
   "not_for": [
    "black ops"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Runs the game's large program file in place instead of copying it into translated-code memory."
    },
    {
     "key": "pool-split",
     "value": "1",
     "plain": "Lets translated-code memory use the space on both sides of the main thread's stack."
    }
   ],
   "min_build": 0,
   "say": "The game's program file is very large, and Madeira ran out of room while making its working copy of it. The two lines below run the file in place instead. Apply them, close Madeira fully (swipe it away), open it again, then start the game.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "big-exe-pool-copy-reopen",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[jit-pool\\] EXHAUSTED \\(image 0x[0-9a-f]+\\+0x[0-9a-f]+\\): want=0x(?:[89a-f][0-9a-f]{6}|[1-9a-f][0-9a-f]{7})\\b",
    "^env\\.MADEIRA_X64_IMAGE_NOCOPY = 1\\s*$",
    "^pool-split = 1\\s*$"
   ],
   "none": [
    "\\[game-cfg\\] env[^\\n]*MADEIRA_X64_IMAGE_NOCOPY=1",
    "(?:[sS][tT][eE][aA][mM][rR][iI][pP]|unpackgames|RE\\.Requiem\\.Deluxe)"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game's program file is very large, and Madeira ran out of room while making its working copy of it. The settings that avoid that copy are in this game's config now, but this run started without them. They work only after Madeira is closed and opened again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "godot-opengl-launch-argument",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Unable to initialize Vulkan video driver|Buckshot Roulette\\.exe[\\s\\S]*\\[wild-exec\\][^\\n]*target=0000000000000000|\\[wild-exec\\][^\\n]*target=0000000000000000[\\s\\S]*Buckshot Roulette\\.exe"
   ],
   "none": [
    "--rendering-driver\\s+opengl3|\\\"arguments\\\" : \\\"[^\\\"\\n]*opengl3"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game stopped because it asked for Vulkan, which is off in Madeira. It can draw with OpenGL instead when it is started with the launch argument below. Two players got Buckshot Roulette running this way.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "vulkan-off-null-call",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "^([0-9a-f]{4}):err:module:load_dll \\[dll-missing\\][^\\n]*L\\\"winevulkan\\.dll\\\" status=c0000135[\\s\\S]{0,20000}?^\\1:err:seh:ios_wild_exec_probe \\[wild-exec\\][^\\n]*target=0000000000000000"
   ],
   "none": [
    "rev=vulkan-off-icd-1",
    "Buckshot Roulette\\.exe"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_VULKAN_OFF_ICD",
     "value": "1",
     "plain": "Tells the game there is no Vulkan driver instead of leaving it to call a function that isn't there."
    }
   ],
   "min_build": 231,
   "say": "The game looked for Vulkan, which is off in Madeira, and stopped when it called a function that was not there. The line below gives it a proper \"no Vulkan here\" answer, so it can pick another way to draw. It has not been tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "ace-attorney-gameassembly-hook",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "L\\\"GameAssembly\\.dll\\\" status=c0000135",
    "(?:GK12|gk12)\\.exe"
   ],
   "none": [
    "MADEIRA_X64_HOOK_MIRROR=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_X64_HOOK_MIRROR",
     "value": "1",
     "plain": "Lets the game's program hand Madeira the main file it keeps packed inside itself."
    }
   ],
   "min_build": 232,
   "say": "The game keeps its main file (GameAssembly.dll) packed inside its own program, and Madeira could not see it there, so the game stopped at start. The line below is made for this. It has not been tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unity-pause-holds-lock",
   "proof": "line",
   "when": [
    "stuck"
   ],
   "all": [
    "tid=([0-9a-f]+) HOLDS fexlock[^\\n]*susp=1 [\\s\\S]*tid=\\1 HOLDS fexlock[^\\n]*susp=1 "
   ],
   "none": [
    "MADEIRA_SUSPEND_LOCK_SAFE=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SUSPEND_LOCK_SAFE",
     "value": "1",
     "plain": "Keeps the game's memory cleanup from pausing a thread while it holds a lock every other thread needs."
    }
   ],
   "min_build": 233,
   "say": "The game froze when its own memory cleanup paused a thread that was holding a lock the other threads were waiting for. The line below is made for this freeze. It has not been tested on a device yet.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "map-63gb-chromium",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "address-map=\\[0x[0-9a-f]+,0xfc0000000\\)",
    "\\[brp-contain\\] likely cause: \\d+ large|Game in this report: BeamNG"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "This iPhone or iPad gives Madeira 63 GB of memory addresses. The game's built-in Chromium browser needs several blocks of 32 GB, is refused, and stops the game before its window shows. No game setting changes that. In our logs iOS 26 gives this small amount and iOS 27 gives at least 454 GB. We have no log yet of this game before and after an iOS update.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "wow64-services-missing",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "failed to start L\\\"C:\\\\\\\\+windows\\\\\\\\+syswow64\\\\\\\\+services\\.exe\\\": c0000135"
   ],
   "none": [
    "MADEIRA_SCM_WOW64_NATIVE=1",
    "(?:[sS][tT][eE][aA][mM][rR][iI][pP])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SCM_WOW64_NATIVE",
     "value": "1",
     "plain": "Lets a 32-bit game start Windows' service manager."
    }
   ],
   "min_build": 221,
   "say": "This 32-bit game tried to start Windows' service manager and Madeira looked for it in the wrong folder. The line below starts the right one. This may not be the only thing that stopped the game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "henry-stickmin-air-code",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "HenryStickmin\\.exe",
    "exception 0xc0000005 at 0x0*267b[0-9a-f]{3}\\b"
   ],
   "none": [
    "MADEIRA_WOW_RWX_PLAIN=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WOW_RWX_PLAIN",
     "value": "1",
     "plain": "Keeps the code this game writes while it runs in one plain place, so it isn't lost when the game adds more."
    }
   ],
   "min_build": 231,
   "say": "The game stopped inside code it writes for itself while it runs (Adobe AIR). The line below keeps that code in place. A player got the game to start with it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "self-hook-refused",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Error at hooking API|(?:Steep|Watch_Dogs|Trackmania)\\.exe ended itself with Windows error 0xDEADC0DE"
   ],
   "none": [
    "MADEIRA_SELF_WRITE=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SELF_WRITE",
     "value": "1",
     "plain": "Lets the game change its own copy of a Windows file, as it does on a PC."
    },
    {
     "key": "env.MADEIRA_X64_HOOK_ZONE",
     "value": "1",
     "plain": "Keeps a free spot in memory next to that file for the game's change."
    }
   ],
   "min_build": 231,
   "say": "The game stopped itself with its own error 0xDEADC0DE (\"Error at hooking API\"): it could not change its own copy of a Windows file, which works on a PC. The two lines below allow it. They have not been tested on a device yet.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "gta3-x87-precision",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "gta3\\.exe",
    "[aA]t address:? +0042[aA]703"
   ],
   "none": [
    "FEX_X87REDUCEDPRECISION=0"
   ],
   "lines": [
    {
     "key": "env.FEX_X87REDUCEDPRECISION",
     "value": "0",
     "plain": "Uses exact x87 maths instead of the faster, less exact kind."
    }
   ],
   "min_build": 0,
   "say": "Grand Theft Auto III stopped at the same spot as in other players' reports. One player got it running with the line below, which makes the game's older style of maths exact. We have not tested it ourselves.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "persona5-avx-off",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "P5R\\.exe|p5r\\.exe",
    "EXHAUSTED \\(image 0x140000000\\+0x18133000\\)|(?:entry block: |addr=0*)1405CD556"
   ],
   "none": [
    "MADEIRA_FEX_AVX=[12]",
    "\"avx\" : true",
    "(?:[sS][tT][eE][aA][mM][rR][iI][pP]|unpackgames)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_AVX",
     "value": "1",
     "plain": "Turns on AVX and AVX2, newer processor instructions, for this game."
    }
   ],
   "min_build": 0,
   "say": "With AVX off, Persona 5 Royal stops a few seconds after it starts. The line below turns AVX on for this game. It has not been tested on a device as a line yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "persona5-dead-thread-buffers",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "P5R\\.exe|p5r\\.exe",
    "EXEC ALLOC FAILED even at 0x100000 - JIT pool exhausted"
   ],
   "none": [
    "MADEIRA_FEX_DEAD_THREAD_FREE=1",
    "(?:[sS][tT][eE][aA][mM][rR][iI][pP]|unpackgames)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_DEAD_THREAD_FREE",
     "value": "1",
     "plain": "Gives back the translated-code memory of threads the game has ended."
    }
   ],
   "min_build": 232,
   "say": "Persona 5 Royal ran out of translated-code memory because threads it had ended kept theirs. The line below gives that memory back. It has not been tested on this game yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "jurassic-world-evolution-2-tiled",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "No suitable 3D graphics adapter is available[^\\n]*D3D12_TILED_RESOURCES_TIER: NOT_SUPP|\\[game-end\\][^\\n]*it closed by itself; exit code (?:1|1040045) \\(jwe2\\.exe"
   ],
   "none": [
    "d3d12-tiled-resources=1",
    "(?:[sS][tT][eE][aA][mM][rR][iI][pP]|unpackgames)"
   ],
   "lines": [
    {
     "key": "d3d12-tiled-resources",
     "value": "1",
     "plain": "Reports support for a texture feature the game asks for, and backs it with full memory."
    },
    {
     "key": "pool-split",
     "value": "1",
     "plain": "Lets translated-code memory use the space on both sides of the main thread's stack."
    },
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Runs the game's large program file in place instead of copying it into translated-code memory."
    }
   ],
   "min_build": 0,
   "say": "Jurassic World Evolution 2 closed itself after its graphics check: it asks for a texture feature Madeira leaves off. The lines below turn it on. They have not been tested on a device yet. Apply them, close Madeira fully (swipe it away), open it again, then start the game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-reserved-resource",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "unimplemented: ID3D12Device\\d*::CreateReservedResource"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*d3d12-tiled-resources=1"
   ],
   "lines": [
    {
     "key": "d3d12-tiled-resources",
     "value": "1",
     "plain": "Turns on the kind of texture memory this game asked for."
    }
   ],
   "min_build": 0,
   "say": "The game asked Direct3D 12 for a kind of texture memory (reserved resources) that Madeira leaves off unless a game needs it, and stopped with \"Fatal D3D error\". The line below turns it on. One player's Resident Evil 4 got past this stop with it and met a later crash, so it may not be the only problem.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dead-space-cached-blob",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Dead Space",
    "unimplemented: ID3D12PipelineState::GetCachedBlob"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*d3d12-pso-cached-blob=1"
   ],
   "lines": [
    {
     "key": "d3d12-pso-cached-blob",
     "value": "1",
     "plain": "Answers the game's request for a saved pipeline, so its error box does not come up."
    }
   ],
   "min_build": 0,
   "say": "Dead Space asked for a saved copy of a graphics pipeline, Madeira answered \"Not implemented\", and the game stopped at its own DirectX Error box. The line below makes that request succeed. A black screen can still follow; that second problem has no fix yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-register-spaces",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "a resource declaration this build does not map \\(sm5/dxbc backend"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*dxbc-register-spaces=1"
   ],
   "lines": [
    {
     "key": "dxbc-register-spaces",
     "value": "1",
     "plain": "Reads shaders that keep their data in numbered register spaces."
    }
   ],
   "min_build": 209,
   "say": "Madeira's Direct3D 12 could not read how two of the game's shaders name their data, so the game had nothing to draw with and stopped. The line below turns on that way of naming. A player got Dirt Town running with it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "yakuza-kiwami2-bgra4",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "[Yy]akuza[Kk]iwami2_[Rr]\\.exe",
    "\\[crash-report\\] rax=0000000080004001",
    "0d101073"
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_BGRA4",
     "value": "1",
     "plain": "Allows textures in the 16-bit B4G4R4A4 colour format."
    }
   ],
   "min_build": 234,
   "say": "The game stopped right after Madeira answered \"not implemented\" to it. The numbers left at the crash point to a texture in a 16-bit colour format that Madeira can use only with the line below, new in build 234. It is something to try; it was made for Judgment, from the same studio. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fft-ivalice-256gb-reserve",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "size=0x4003ffffff type=0x2000[^\\n]*(?:st=0x|status=0x?)?c0000017|status=c0000017 hint=0x0 size=0x4003ffffff"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*fft-arena-patch=1"
   ],
   "lines": [
    {
     "key": "oversize-reserve",
     "value": "1",
     "plain": "Answers a request for far too many memory addresses with a smaller block."
    },
    {
     "key": "fft-arena-patch",
     "value": "1",
     "plain": "Makes the game's own memory area fit that smaller block."
    }
   ],
   "min_build": 209,
   "say": "The game asks Windows for one 256 GB block of memory addresses when it starts. iOS can't give that much, so the game closed itself. The two lines below give it a smaller block and tell the game so. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "chromium-room-sudoku-mansion",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Sudoku Mansion",
    "\\[brp-contain\\] likely cause: \\d+ large|\\[jumbo#\\d+\\][^\\n]*size=0x(?:800000000|200000000) [^\\n]*st=0xc00000(?:17|18)"
   ],
   "none": [
    "\\[sc-cef\\] layout 2",
    "address-map=\\[0x[0-9a-f]+,0x[1-9a-f][0-9a-f]{8}\\)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Keeps room for the browser engine's large memory blocks."
    },
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "Sudoku Mansion.exe",
     "plain": "Names the program that runs the browser engine."
    },
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Runs program files in place, which leaves more room."
    }
   ],
   "min_build": 209,
   "say": "The game is built on the Chromium browser engine. It asked for a very large block of memory addresses, was refused, and stopped itself. The lines below keep room for that block. They work for BeamNG.drive, which stops the same way. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "blender-private-dll-folder",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Blender|[Bb]lender\\.exe",
    "\\[dll-missing\\][^\\n]*(?:tbbmalloc|tbb12|openvdb)\\.dll",
    "c0000135|0xC0000135"
   ],
   "none": [
    "MADEIRA_WINSXS_X64_COMCTL ?= ?1",
    "\\[sxs-private-dlls\\]"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WINSXS_X64_COMCTL",
     "value": "1",
     "plain": "Adds the Windows control library Blender asks for, so Windows also finds the DLLs in Blender's own folder."
    }
   ],
   "min_build": 202,
   "say": "Blender did not find its own DLLs. Its program file names two things it needs: a Windows control library and its own DLL folder. The first was missing, so the second was not looked at either. The line below adds the first. It has been tested on a computer, not on an iPhone or iPad.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "chromium-room-r2modman",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "r2modman\\.exe",
    "\\[brp-contain\\] likely cause: \\d+ large|\\[jumbo#\\d+\\][^\\n]*size=0x(?:800000000|200000000) [^\\n]*st=0xc00000(?:17|18)"
   ],
   "none": [
    "\\[sc-cef\\] layout 2",
    "address-map=\\[0x[0-9a-f]+,0x[1-9a-f][0-9a-f]{8}\\)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Keeps room for the browser engine's large memory blocks."
    },
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "r2modman.exe",
     "plain": "Names the program that runs the browser engine."
    },
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Runs program files in place, which leaves more room."
    }
   ],
   "min_build": 209,
   "say": "r2modman is built on the Chromium browser engine. It asked for a very large block of memory addresses, was refused, and stopped itself. The lines below keep room for that block. They work for BeamNG.drive, which stops the same way. It has not been tested on a device for this program.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "halo-mcc-mod-wtsapi32",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Master Chief Collection|MCC-Win64-Shipping",
    "\\[crash-report\\][^\\n]*\\([Ww][Tt][Ss][Aa][Pp][Ii]32\\.dll\\+0x"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game crashed inside WTSAPI32.dll, a file that was added to the game's folder. The game does not come with it; mods use that name to load themselves. Take it out and start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "chromium-room-faceminer",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: FACEMINER",
    "\\[brp-contain\\] likely cause: \\d+ large|\\[jumbo#\\d+\\][^\\n]*size=0x(?:800000000|200000000) [^\\n]*st=0xc00000(?:17|18)"
   ],
   "none": [
    "\\[sc-cef\\] layout 2",
    "address-map=\\[0x[0-9a-f]+,0x[1-9a-f][0-9a-f]{8}\\)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Keeps room for the browser engine's large memory blocks."
    },
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "FACEMINER.exe",
     "plain": "Names the program that runs the browser engine."
    },
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Runs program files in place, which leaves more room."
    }
   ],
   "min_build": 209,
   "say": "The game is built on the Chromium browser engine. It asked for a very large block of memory addresses, was refused, and stopped itself. The lines below keep room for that block. They work for BeamNG.drive, which stops the same way. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "chromium-room-doom-eternal-launcher",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "idTechLauncher\\.exe crashed: exception 0x80000003",
    "\\[brp-contain\\] likely cause: \\d+ large|\\[jumbo#\\d+\\][^\\n]*size=0x(?:800000000|200000000) [^\\n]*st=0xc00000(?:17|18)"
   ],
   "none": [
    "\\[sc-cef\\] layout 2",
    "address-map=\\[0x[0-9a-f]+,0x[1-9a-f][0-9a-f]{8}\\)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Keeps room for the browser engine's large memory blocks."
    },
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "idTechLauncher.exe",
     "plain": "Names the program that runs the browser engine."
    },
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Runs program files in place, which leaves more room."
    }
   ],
   "min_build": 209,
   "say": "The game is built on the Chromium browser engine. It asked for a very large block of memory addresses, was refused, and stopped itself. The lines below keep room for that block. They work for BeamNG.drive, which stops the same way. It has not been tested on a device for this game. What stopped is the game's launcher, not DOOM Eternal itself.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "map-17gb-chromium",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "address-map=\\[0x[0-9a-f]+,0x458000000\\) 17GB",
    "\\[jumbo#\\d+\\][^\\n]*size=0x(?:200000000|800000000) [^\\n]*st=0xc00000(?:17|18)"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "This copy of Madeira gets only 17 GB of memory addresses from iOS, and the game asked for a single block of 8 GB or more that can't fit in it. No setting changes that. It depends on how Madeira was signed: the signing profile needs the \"Extended Virtual Addressing\" entitlement.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "min-memory-box",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "The system does not meet the minimum memory requirement"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*\\btotalphys=",
    "totalphys -> \\d+ MB",
    "\\[totalphys\\] reporting"
   ],
   "lines": [
    {
     "key": "totalphys",
     "value": "8192",
     "plain": "Tells the game this device has 8 GB of memory. Only the number the game reads changes."
    }
   ],
   "min_build": 233,
   "say": "The game closed because it was told this device has less memory than it asks for. The line below makes Madeira report 8 GB. It only changes the number the game sees. It has not been tested on this kind of device yet, so send a new report if it still stops.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "short-map-room",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "address-map=\\[0x[0-9a-f]+,0x71[4-9a-f][0-9a-f]{7}\\)|\\[fex-arena\\] short-map-slot-arena: largest hole ",
    "\\[va-scan\\] FAILED window=0x71[45][0-9a-f]{7}\\.\\.0x7180000000 |\\[callret\\] RESERVE FAILED: [^\\n]* band \\[0x71[45][0-9a-f]{7},|FEXAlloc could not allocate [^\\n]*band=0x71[45]|beside the held 32-bit slot, arena [\\s\\S]*base x\\d+=0x800000 fault=0x800010"
   ],
   "none": [
    "\\[short-map-room\\] rev=",
    "JIT pool overridden to (?:2|3)\\d\\dMB"
   ],
   "lines": [
    {
     "key": "pool",
     "value": "384",
     "plain": "Sets aside 384 MB for translated code instead of 896, which leaves more room for the game."
    },
    {
     "key": "env.MADEIRA_FEX_CALLRET_RESERVE_KB",
     "value": "64",
     "plain": "Gives each thread a smaller table, which leaves more room for the game."
    }
   ],
   "min_build": 305,
   "say": "Memory+ is off in this copy of Madeira, and this 32-bit game ran out of address space before it could open. The two lines below free some of it; they are new and not tested on a device yet. Turning Memory+ on when you sign Madeira is the full way past this.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "memory-plus-off",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "address-map=\\[0x[0-9a-f]+,0x71[0-9a-f]{8}\\)"
   ],
   "none": [
    "increased-memory(?:-limit)?(?:=1|: true)",
    "guest-window-reserve|main-process reserve FAILED"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Memory+ is off in this copy of Madeira, so iOS gives it about half the usual memory and a smaller memory map (454 GB of addresses instead of 512 GB). Many games stop because of that, and no game setting makes up for it. Turning Memory+ on is the first thing to try.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "jit-pool-512-main-settings",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "JIT pool overridden to (?:5\\d\\d|6\\d\\d)MB via madeira\\.cfg pool",
    "\\[jit-pool\\] EXHAUSTED|JIT pool ran out \\d+x|JIT pool exhausted"
   ],
   "none": [
    "JIT pool overridden to \\d+MB via the game's settings",
    "iOS memory warning #\\d+",
    "available=(?:[12]?\\d{3})MB"
   ],
   "not_for": [
    "rockstar",
    "red dead",
    "grand theft",
    "max payne",
    "noire"
   ],
   "lines": [
    {
     "key": "pool",
     "value": "896",
     "plain": "Gives this game Madeira's normal amount of code memory."
    }
   ],
   "min_build": 0,
   "say": "Madeira's main settings file holds a pool line that makes the code memory smaller than normal, and this game ran out of it. The line below gives this game the normal size. Apply it, close Madeira fully, open it again, then start the game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "config-line-semicolon",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "^(?:env\\.)?[A-Za-z][A-Za-z0-9_.-]+ ?= ?[0-9]+;\\s*$"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "At least one line in this game's settings ends with a semicolon. Madeira reads the semicolon as part of the value, so a setting like \"= 1;\" does not turn on.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "installers-used-code-memory",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: ELDEN RING",
    "JIT pool ran out \\d+x",
    "vcredist|VC_redist"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "One-time Visual C++ installers ran in the same session as the game and used part of Madeira's code memory, which then ran out. They are done now, so a fresh start has more room.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "avx-crash-report-bytes",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "illegal instruction|c000001d|C000001D",
    "\\[crash-report\\] code 0x[^\\n]*\\| (?:c5[0-9a-f]{2}|c4[0-9a-f]{2}|62f[0-9a-f])"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_FEX_AVX=[12]",
    "\\[illegal-x64\\] c000001d state\\.rip="
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_AVX",
     "value": "1",
     "plain": "Turns on AVX and AVX2, the processor instructions this program stopped on."
    }
   ],
   "min_build": 0,
   "say": "The program stopped on an AVX instruction, which Madeira leaves off unless a game asks for it. The line below turns AVX on for this game. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mf-reader-0xc00d36bb",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[mf-reader\\] byte stream -> media source \\(source resolver\\) failed hr 0xc00d36bb"
   ],
   "none": [
    "\\[madeira-env\\] game MADEIRA_WG_64BIT=1\\s*$",
    "\\[game-cfg\\][^\\n]*MADEIRA_WG_64BIT=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WG_64BIT",
     "value": "1",
     "plain": "Uses the 64-bit video decoder so the game's videos can play."
    }
   ],
   "min_build": 0,
   "say": "The game could not open one of its videos (Windows video error 0xc00d36bb). A 64-bit game gets Madeira's video decoder only with the line below. It fixed the same error in other games; it has not been tested with this one.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "layer-pixel-format-refused",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "CAMetalLayerInvalid|reason: 'invalid pixel format \\d+'"
   ],
   "none": [],
   "lines": [
    {
     "key": "env.DXMT_LAYER_FORMAT_SAFE",
     "value": "1",
     "plain": "Never hands iOS a screen format it refuses."
    }
   ],
   "min_build": 229,
   "say": "The game asked for a 16-bit colour picture that iOS can't put on the screen, and iOS closed the whole app for it. The line below shows such a picture in a normal colour format instead. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dxmt-texture-refused-older-chip",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Slime Rancher 2",
    "failed assertion `Texture Descriptor Validation",
    "\\\"loadedDirectX\\\" : \\\"[^\\\"]*DX11"
   ],
   "none": [
    "has (?:width|height|depth) of zero"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DXMT_RG32_APPLE9",
     "value": "1",
     "plain": "Stops asking older graphics chips for a texture feature they don't have."
    }
   ],
   "min_build": 0,
   "say": "iOS's graphics system refused a texture the game asked for and closed the game. The report doesn't show which part was refused. The line below avoids one known cause on A16 and older chips, so it is something to try. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dxvk-no-dxgi-factory",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "D3D11CreateDevice: Failed to create a DXGI factory|d3d11: failed to create factory",
    "d3d11 ?= ?dxvk"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Direct3D 10/11 is set to \"DXVK on Vulkan (experimental)\", and in this run DXVK could not start, so the game had no graphics. Setting it back to DXMT, the default, avoids DXVK.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dxvk-failed-init",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Failed to initialize DXVK",
    "d3d11 ?= ?dxvk"
   ],
   "none": [
    "DXVK: No adapters found",
    "D3D11CreateDevice: Failed to create a DXGI factory",
    "d3d11: failed to create factory",
    "fps median"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Direct3D 10/11 is set to \"DXVK on Vulkan (experimental)\", and in this run DXVK could not start (\"Failed to initialize DXVK\"). Setting it back to DXMT, the default, avoids DXVK. The report doesn't show whether anything else stopped the game too.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "crash-bandicoot-mode-list",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "CrashBandicootNSaneTril(?:ogy(?:\\.exe)?)?\\+0x2fef7a"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*DXMT_WSI_MODE_TABLE=1"
   ],
   "lines": [
    {
     "key": "env.DXMT_WSI_MONITOR_IDENTITY",
     "value": "1",
     "plain": "Tells the game which monitor it is on, as Windows does."
    },
    {
     "key": "env.DXMT_WSI_MODE_TABLE",
     "value": "1",
     "plain": "Gives the game the same list of screen modes Windows has."
    }
   ],
   "min_build": 209,
   "say": "The game stops at the same place every time, while it reads a list that is empty. The numbers look like screen sizes, so the two lines below give it the full Windows list of screen modes. That is a guess from the crash, so try it and send a new report if it stops the same way.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sonic-allstars-screen-modes",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "ASN_App_PcDx9_Final\\.exe",
    "at address 0*444442"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_EXTENDED_MODES=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EXTENDED_MODES",
     "value": "1",
     "plain": "Lists larger screen sizes such as 1920x1080 to the game."
    }
   ],
   "min_build": 209,
   "say": "The game stops 1 to 2 seconds in, while it looks through the list of screen sizes. The line below makes Madeira list the larger sizes too. It is something to try, not a proven fix.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "rimworld-vulkan-direct",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: RimWorld",
    "Unable to find an entry point named 'vkGetInstanceProcAddr'"
   ],
   "none": [
    "RimWorld \\(Steam 294100\\)"
   ],
   "lines": [
    {
     "key": "vulkan",
     "value": "moltenvk",
     "plain": "Use MoltenVK for Vulkan"
    }
   ],
   "min_build": 0,
   "say": "RimWorld stopped because the game looked for a Vulkan function (vkGetInstanceProcAddr) and could not find it. Setting Vulkan to MoltenVK is something to try; it has not been shown to get RimWorld running yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "old-blood-compat-context",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "WolfOldBlood_x64\\.exe",
    "ZINK: vkCreateGraphicsPipelines failed|MESA: error: ZINK"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MESA_GL_VERSION_OVERRIDE=4"
   ],
   "lines": [
    {
     "key": "env.MESA_GL_VERSION_OVERRIDE",
     "value": "4.1COMPAT",
     "plain": "Gives the game the older OpenGL functions it looks for."
    }
   ],
   "min_build": 0,
   "say": "The game jumped to an empty address about 3 seconds in, probably an old OpenGL function it never got. On Linux this game needs a compatibility setting for that, and the line below is the same setting. It is something to try. Close Madeira fully and open it again after applying it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "old-unity-mono-write-storm",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[fault-class\\][^\\n]*emulated stores so far",
    "Game in this report: (?:Cuphead|Cities: Skylines)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_X64_RWX_PLAIN="
   ],
   "lines": [
    {
     "key": "env.MADEIRA_X64_RWX_PLAIN",
     "value": "1",
     "plain": "Lets the game write to its script memory directly."
    }
   ],
   "min_build": 0,
   "say": "Madeira had to catch millions of the game's memory writes one by one, which makes it crawl or look frozen. That happens with games on an older Unity version. The line below stops the catching. It has not been tested on a device for this game. If the game locks up at once with it, take it out again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "cities-skylines-skip-launcher",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "exec: \\\"msiexec\\\": executable file not found in %PATH%",
    "Game in this report: Cities: Skylines"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "What stopped is the Paradox launcher, not the game: its installer looks for a Windows program it can't find. Another player got into the game by starting it without the launcher.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "core-keeper-monohacks",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Core Keeper",
    "code=c0000005|0xC0000005|FFFF7001|ffff7001"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*FEX_MONOHACKS=0"
   ],
   "lines": [
    {
     "key": "env.FEX_MONOHACKS",
     "value": "0",
     "plain": "Turns off a speed shortcut for Unity's script engine."
    }
   ],
   "min_build": 0,
   "say": "Core Keeper crashes in a different place almost every time, so the cause isn't known yet. The line below turns off a shortcut for Unity's script engine that could mix up old and new code. It is a test, not a proven fix: try a few starts with it, and take it out if nothing changes.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unity-mono-dispatch-gap",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: (?:PixPhys|Subnautica \\(|Subnautica$|Graveyard Keeper)",
    "mono-2\\.0-bdwgc\\.dll",
    "c0000005|c00000fd|C0000005|C00000FD"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_EMU_DISPATCH_GAP=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EMU_DISPATCH_GAP",
     "value": "1",
     "plain": "Closes a gap that can upset Unity's script engine while threads are paused."
    }
   ],
   "min_build": 231,
   "say": "The game's Unity script engine crashed on memory that was already wrong; the report doesn't show what damaged it. The line below closes a small gap in how threads are paused and is already on for four similar games. It is something to try, not a proven fix.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "spam-unity-vmeta",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: SPAM",
    "Blitter is already initialized"
   ],
   "none": [],
   "lines": [
    {
     "key": "ignore-volatile-metadata",
     "value": "1",
     "plain": "Keeps the game's memory reads and writes in the order a PC uses."
    }
   ],
   "min_build": 0,
   "say": "The game keeps running, but its graphics set-up failed at the start, which leaves the screen without a picture. The line below makes the game's memory order match a PC more closely. Another game with the same sign uses it. It is something to try.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "bioshock-spare-range-off",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "i386 image [^\\n]*window=0x0 reserve=0xc0000017",
    "MADEIRA_WOW_SPILL_CEF ?= ?0\\s*$|\\[game-cfg\\][^\\n]*MADEIRA_WOW_SPILL_CEF=0"
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_WOW_SPILL_CEF",
     "value": "1",
     "plain": "Lets the game use the spare memory range when the usual ones are taken."
    }
   ],
   "min_build": 0,
   "say": "This 32-bit game needs a free 4 GB range of memory addresses. The usual ranges were taken, and a line in its settings (env.MADEIRA_WOW_SPILL_CEF = 0) forbids the spare one. The line below allows it again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "yakuza-kiwami-startup-holds-address",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "YakuzaKiwami_R\\.exe\\\", status c0000018"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*END_PARENT_IN_WAIT=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EXE_WINDOW_END_PARENT_IN_WAIT",
     "value": "1",
     "plain": "Closes the game's starter program so the game can use its place in memory."
    }
   ],
   "min_build": 223,
   "say": "The game can load at only one place in memory, and its starter program (startup.exe) was still sitting there. The line below closes the starter in time. It is in Madeira's own list for this game. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "forza5-near-exec-alloc",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "ForzaHorizon5\\.exe",
    "status=c0000018 hint=0x14[0-9a-f]{7} size=0x1001000 "
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*NEAR_ALLOC=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EXE_WINDOW_NEAR_ALLOC",
     "value": "1",
     "plain": "Gives the game the memory next to its own program when it asks for it."
    }
   ],
   "min_build": 232,
   "say": "The game asked hundreds of times for memory next to its own program and was refused, because Madeira keeps that place for another use. The line below hands it over. It is something to try: the report doesn't prove that this is what crashed the game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "upc-self-hook",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "(?:upc|RidersRepublic|MonsterHunterRise)\\.exe ended itself with Windows error 0xDEADC0DE"
   ],
   "none": [
    "MADEIRA_SELF_WRITE=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SELF_WRITE",
     "value": "1",
     "plain": "Lets the game change its own copy of a Windows file, as it does on a PC."
    },
    {
     "key": "env.MADEIRA_X64_HOOK_ZONE",
     "value": "1",
     "plain": "Keeps a free spot in memory next to that file for the game's change."
    }
   ],
   "min_build": 231,
   "say": "A program this game needs closed itself with its own error 0xDEADC0DE. Programs that do this usually could not change their own copy of a Windows file, which works on a PC. The two lines below allow it. They have not been tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "songs-of-syx-java-kept",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "host-ended result=0 starting=1 \\(during: Songs of Syx"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*DOCK_KEEP_ALIVE"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DOCK_KEEP_ALIVE",
     "value": "SongsOfSyx.exe;javaw.exe;java.exe",
     "plain": "Keeps the session open while these programs are starting or show a window."
    }
   ],
   "min_build": 209,
   "say": "The game's starter program closes as soon as it has started Java, and Steam then thought the game was over, so Madeira ended the session while the game was still loading. The line below makes Madeira wait for the Java program. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "tmodloader-kept",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "host-ended result=0 starting=1 \\(during: tModLoader"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*DOCK_KEEP_ALIVE"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DOCK_KEEP_ALIVE",
     "value": "busybox64.exe;dotnet.exe",
     "plain": "Keeps the session open while these programs are starting or show a window."
    }
   ],
   "min_build": 209,
   "say": "tModLoader starts through a script that closes early, and Steam then thought the game was over, so Madeira ended the session while it was still starting. The line below makes Madeira wait for the script's programs. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steamworks-not-initialized-direct",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[steam-start\\] app=[0-9]+ direct|\\(Steam, started directly\\)|SteamAPI_Init\\(\\) failed",
    "Steamworks is not initialized"
   ],
   "none": [
    "\\[steam-start\\] app=[0-9]+ dock",
    "\\[S_API FAIL\\]",
    "through Madeira Dock"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game was started on its own, without Steam running, so it could not reach Steam (SteamAPI_Init failed). Starting it through Madeira Dock runs Steam for it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "eac-exit-60105",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "start_protected_game\\.exe ended itself with exit code 60105"
   ],
   "none": [
    "Failed to initialize Wine helper buffer|exit_process\\(60105\\)|raw_status=0xeac9|exit_code=0xeac9",
    "Rocket ?League"
   ],
   "not_for": [
    "rocket league"
   ],
   "lines": [],
   "min_build": 0,
   "say": "This game starts through Easy Anti-Cheat, which Madeira can't run in this build, so the game can't start. No setting fixes this. Other ways to start some of these games are being tried, but nothing is promised and none has been tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "valorant-vanguard",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: VALORANT"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "VALORANT needs Riot Vanguard, a Windows driver that can't run in Madeira, so the game can't start here. No setting changes that.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "smapi-installer-no-console",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "SMAPI\\.Installer",
    "Cannot read keys when either application does not have a console"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The SMAPI installer is a text-window program that asks you to press keys, and Madeira started it without a text window, so it stopped. You can put SMAPI in place by hand instead. These are the steps from the Stardew Valley forum; they have not been tested on Madeira.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "smapi-no-console",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "System\\.IO\\.IOException: Invalid access",
    "SMAPI|StardewModdingAPI|Smapi"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*FORCE_CONSOLE=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FORCE_CONSOLE",
     "value": "1",
     "plain": "Gives this text-window program a real console."
    }
   ],
   "min_build": 209,
   "say": "SMAPI is a text-window (console) program, and Madeira started it without one, so one of its first steps was refused and it stopped. The line below asks Madeira to give it a real one. It is something to try and has not been tested. Build 235 and later also carry a fix for this that turns on by itself for SMAPI; it has not been tested on a device either.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mono-bridge-off-storm",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "^mono-bridge ?= ?0\\s*$",
    "SBRW\\.Launcher"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The settings hold the line mono-bridge = 0. It switches off help that Madeira gives .NET programs like this launcher, and without it every small write in the launcher is caught one by one. It is not proven that this ended the game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "hello-neighbor-vram-256",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "HelloNeighborReborn-Win64-Shipping\\.exe crashed",
    "^vram-mb ?= ?256\\s*$"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game crashed while drawing, and its settings hold vram-mb = 256, which allows very little graphics memory. A small limit can make the game's textures fail. Taking the line out is something to try.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "4-elements-bass",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\\"BASS\\.dll\\\" failed to initialize",
    "Game in this report: 4 Elements"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*WINEDLLOVERRIDES"
   ],
   "lines": [
    {
     "key": "env.WINEDLLOVERRIDES",
     "value": "dsdmo=",
     "plain": "Hides the DirectSound effects file from the game."
    }
   ],
   "min_build": 0,
   "say": "The game's sound library (BASS.dll) crashes while it loads, so the game never starts. The line below hides a Windows sound-effects file that the library can use; that cured the same failure in another game on a Mac. It is a test, not a proven fix.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "amelia-10gb-wasm",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Amelia and the Erotic Tentacle",
    "size=0x280000000"
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_CHILD_ARGS",
     "value": "Game.exe --in-process-gpu --disable-features=WebAssemblyTrapHandler",
     "plain": "Starts the game's browser engine without the 10 GB block."
    }
   ],
   "min_build": 215,
   "say": "The game asks again and again for a 10 GB block of memory addresses and never gets it, so it stays on the loading screen. The line below makes its browser engine work without that block. It is something to try, not a proven fix.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "slay-the-spire-java",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Slay the Spire \\(",
    "java\\.lang\\.NullPointerException|EXCEPTION_ACCESS_VIOLATION|NullPointerException"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*_JAVA_OPTIONS",
    "^env\\._JAVA_OPTIONS"
   ],
   "lines": [
    {
     "key": "env._JAVA_OPTIONS",
     "value": "-XX:TieredStopAtLevel=1 -XX:UseAVX=0",
     "plain": "Makes Java use its simpler compiler and no AVX code."
    }
   ],
   "min_build": 0,
   "say": "The game's Java program stopped with an error that differs from run to run, which can happen when Java's own compiled code goes wrong here. The line below makes Java use its simpler compiler. It is a test, not a proven fix.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dock-start-held",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[session-once\\] Dock launch held"
   ],
   "none": [
    "^[^\\n]*\\bended itself with (?:exit code|Windows error)",
    "  ! [^\\n]*\\.exe crashed"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game did not start this time. Madeira runs one Windows session each time it is opened, and one had already run, so it kept this start for the next time you open it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "gta5e-no-launcher",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "ERR_NO_LAUNCHER"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game says it was started without the Rockstar Games Launcher. That happens when Steam is told to start the game's own program instead of the one that opens the launcher.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "rockstar-installer-started-alone",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Unable to install prerequisites, please try reinstalling the game",
    "Rockstar-Games-Launcher\\.exe"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The Rockstar launcher's installer was started on its own, and it could not install what it needs. Started through Steam, Madeira runs that installer the way it expects.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "doom2-wrong-program",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "NoBinarySpecified"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The DOS version's launcher was started without being told which game to run, so it stopped with \"NoBinarySpecified\". Steam's own choice starts the newer version instead.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "doom2016-vulkan-program",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "unimplemented function vulkan-1\\.dll\\.vkCreateInstance",
    "DOOMx64vk\\.exe"
   ],
   "none": [],
   "lines": [
    {
     "key": "gl-backend",
     "value": "wmgl",
     "plain": "Runs the game's OpenGL through Madeira's own translator."
    }
   ],
   "min_build": 0,
   "say": "The Vulkan version of DOOM was started, and Madeira has Vulkan off unless a game asks for it. The OpenGL version is the one Madeira has settings for. Set Steam's own choice and apply the line below. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "doom2016-gl-context",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "wglCreateContextAttribsARB failed",
    "Game in this report: DOOM(?: \\(|$)"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*gl-backend=wmgl"
   ],
   "lines": [
    {
     "key": "gl-backend",
     "value": "wmgl",
     "plain": "Runs the game's OpenGL through Madeira's own translator."
    }
   ],
   "min_build": 0,
   "say": "DOOM could not get the kind of OpenGL it needs, so it stopped itself. The line below uses Madeira's other OpenGL translator, and is in Madeira's own list for this game. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "crossworlds-pool-low",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Sonic Racing: CrossWorlds",
    "EXEC ALLOC FAILED even at 0x100000"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*pool-low=1"
   ],
   "lines": [
    {
     "key": "pool-low",
     "value": "1",
     "plain": "Keeps translated code in a second place, so the main code memory lasts longer."
    }
   ],
   "min_build": 0,
   "say": "Madeira's code memory filled up, so the game was stopped. The line below puts part of that memory in another place, which leaves more for the game. It is something to try: the report doesn't show how much room that place has.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "diva-pool-topup",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Hatsune Miku: Project DIVA",
    "EXEC ALLOC FAILED even at 0x100000"
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_POOL_TOPUP",
     "value": "1",
     "plain": "Fill up Madeira's code memory when it comes out short"
    }
   ],
   "min_build": 235,
   "say": "Madeira's code memory came out small, because the game's program file takes up much of the room, and then it filled up. The line below asks Madeira to fill it up. It is something to try; it has not been tested on a device.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "3dmark-pool-low",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: 3DMark\\b",
    "JIT pool ran out \\d+x|failed \\(error c0000017\\)"
   ],
   "none": [],
   "lines": [
    {
     "key": "pool-low",
     "value": "1",
     "plain": "Keeps translated code in a second place, so the main code memory lasts longer."
    },
    {
     "key": "env.MADEIRA_POOL_LOW_IMAGES",
     "value": "1",
     "plain": "Lets Windows files use that second place too."
    },
    {
     "key": "env.MADEIRA_POOL_RECYCLE_IMAGES",
     "value": "1",
     "plain": "Reuses the memory of programs that have closed."
    }
   ],
   "min_build": 209,
   "say": "3DMark starts about 16 programs side by side, and each one uses some of Madeira's code memory until it is full. The lines below keep part of it elsewhere and reuse what closed programs leave behind. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "riders-pool-big-max",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Riders Republic",
    "RidersRepublic\\.exe\\\"\\) failed \\(error c0000017\\)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*POOL_BIG_MAX"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_POOL_BIG_MAX",
     "value": "3",
     "plain": "Limits how many big pieces of code memory can exist at once."
    }
   ],
   "min_build": 209,
   "say": "Madeira's code memory was full after Ubisoft Connect had started, so the game could not load some of its files. The line below limits how much big code pieces may take. The same player's next run had it and loaded every file.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "palworld-copy-again",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Palworld",
    "Palworld-Win64-Shipping\\.exe",
    "READ of 0x4: NOTHING THERE"
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "0",
     "plain": "Turns the memory-saving setting off for this game."
    },
    {
     "key": "pool-low",
     "value": "1",
     "plain": "Keeps translated code in a second place, so the memory still fits."
    }
   ],
   "min_build": 209,
   "say": "The game reads an empty address and closes at the same place each time. The cause is not known. Both runs had a memory-saving setting on, so the lines below turn it off and save the memory another way. It is a test.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "loader-read-past-pool-gap",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "READ of 0x70[0-9a-f]{2}000000: no Wine view but host-mapped[^\\n]*\\[in the JIT pool RW alias\\]",
    "0\\.2\\.(?:[01]\\d\\d|2[0-2]\\d|23[0-2])\\b"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Madeira itself read past the end of a file while loading the game. Madeira 0.2.233 and newer check for that. Whether it cures this game has not been tested.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unity-512mb-dock",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "hint=0x0 size=0x1ffff000 type=0x2000",
    "0\\.2\\.(?:[01]\\d\\d|2[0-2]\\d|23[0-2])\\b"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Unity asked for a 512 MB block of memory addresses and there was no room for it. Madeira 0.2.233 and newer start such games another way, through Madeira Dock too. It has not been tested on this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dock-steam-client-unknown",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "host-ended result=30",
    "0\\.2\\.(?:[01]\\d\\d|2[0-2]\\d)\\b"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Madeira Dock did not start, because this version of Madeira does not know the Steam version you have. Newer versions of Madeira know newer Steam versions.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "prism-only-exe",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\\"Qt6Core\\.dll\\\" status=c0000135",
    "prismlauncher"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Prism Launcher can't find its own files (Qt6Core.dll and others). They come in the launcher's own download, next to prismlauncher.exe.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-missing-executable",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "launch-client-error=28"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Steam would not start the game because it could not find the game's program file. The download is most likely incomplete.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "gta4-dxvk-mod",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: GTAIV|Grand Theft Auto IV",
    "\\\"winevulkan\\.dll\\\" status=c0000135"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game's folder holds a graphics mod (DXVK, as d3d9.dll) that needs Vulkan. Madeira has no Vulkan for 32-bit games like this one, so the mod crashes.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-api-file-fails",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\\"steam_api64\\.dll\\\" failed to initialize"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game's own Steam file (steam_api64.dll) failed while it was loading, before the game began.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "cry-of-fear-dock",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Cry of Fear",
    "Failed to initalize authentication interface"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Cry of Fear needs Steam running, and it was started on its own.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "smapi-in-place-of-game",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "BadImageFormatException: Could not load file or assembly '[^\\n]*StardewModdingAPI\\.exe"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The mod loader (SMAPI) is not set up right: the program named Stardew Valley.exe tries to load SMAPI as one of its files, and .NET refuses.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "yunyun-chromium-room",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "AA-Launcher\\.exe",
    "\\[brp-contain\\]"
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Prepares blocks of memory addresses for the launcher."
    },
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "AA-Launcher.exe",
     "plain": "Names the program that gets those blocks."
    }
   ],
   "min_build": 209,
   "say": "The game's launcher is a web browser inside, and it stops when it can't get a very large block of memory addresses. The lines below prepare smaller blocks for it. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mcd2-flush-lock",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Minecraft Dungeons II",
    "\\[fexlock\\] STUCK read-wait"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*FLUSH_SELFSHARED=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_FLUSH_SELFSHARED",
     "value": "1",
     "plain": "Skips a clean-up step that can leave the game waiting for itself."
    }
   ],
   "min_build": 229,
   "say": "Two parts of the game wait for each other, so it stands still. The line below skips one step that can cause such a wait. The report doesn't prove that this is the one, so it is something to try.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "katamari-gc-registers",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Once Upon A KATAMARI",
    "write to 0x0f60"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*CTX_CPU_AREA=2"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CTX_CPU_AREA",
     "value": "2",
     "plain": "Gives the game's memory clean-up more exact information."
    }
   ],
   "min_build": 209,
   "say": "The game crashed on memory that was already wrong, and the report doesn't show what damaged it. The line below gives the game's memory clean-up better information about paused threads. It is something to try, not a proven fix.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-offline-first-time",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "network=down request=1 account-saved=0|what it has saved does not list this game"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Steam could not start this game offline, because it has nothing saved for it yet. Steam saves that the first time the game is started while you are online.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "rise-of-eros-denuvo-ac",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "denuvo-anti-cheat-crash-report\\.exe"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game's anti-cheat (Denuvo Anti-Cheat) reports an error and closes the game. Madeira doesn't get around anti-cheat, so no setting fixes this.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "stellar-blade-restart",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Stellar Blade",
    "JIT pool ran out \\d+x"
   ],
   "none": [],
   "lines": [
    {
     "key": "pool-split",
     "value": "1",
     "plain": "Uses two pieces of code memory instead of one."
    },
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Saves code memory by not copying the game's files."
    }
   ],
   "min_build": 209,
   "say": "Madeira's code memory ran out. The two lines below save some of it. Apply them, close Madeira fully, open it again, then start the game. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-api-direct-start",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Steam starts: not used \\(this game starts directly, not through Madeira Dock\\)",
    "\\[S_API FAIL\\] SteamAPI_Init\\(\\) failed; (?:create pipe failed|unable to locate a running instance)"
   ],
   "none": [
    "\\[steam-start\\] app=[0-9]+ "
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game was started on its own, without Steam running, so it could not reach Steam (SteamAPI_Init failed). Starting it through Madeira Dock runs Steam for it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "spelunky2-address-past-end",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Spelunky 2",
    "status=c0000018 hint=0x[1-7][0-9a-f]{10} size=0x2000000 "
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_VA_HINT_PAST_END",
     "value": "1",
     "plain": "Picks another place when the game asks for an address iOS doesn't have."
    }
   ],
   "min_build": 235,
   "say": "Spelunky 2 asks for memory at addresses iOS can't give, is refused, and asks again without end, so it hangs. The line below lets Madeira pick another place for it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "msfs-guard-page",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Microsoft Flight Simulator",
    "code=80000001 addr="
   ],
   "none": [],
   "lines": [
    {
     "key": "env.MADEIRA_GUARD_4K",
     "value": "1",
     "plain": "Protects only the small piece of memory the game asked for."
    }
   ],
   "min_build": 235,
   "say": "The game protects one small piece of memory, and Madeira wrongly protected its neighbours too, so the game stopped on its own data. The line below protects only the piece the game asked for.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "cyberpunk-pool-came-short",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Cyberpunk 2077",
    "The JIT pool [^\\n]*got \\d+ MB instead of \\d+ MB",
    "The JIT pool ran out \\d+x"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "iOS gave Madeira less code memory than it asked for in this start, and the game ran out of it. The amount differs from start to start.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "capcom-arcade-2gb-block",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Capcom Arcade Stadium",
    "\\[jumbo#\\d+\\][^\\n]*size=0x7d000017 [^\\n]*st=0xc0000017"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game asked for one 2 GB block of memory addresses and there was no free piece that large, so it crashed.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "chromium-room-hoyoplay",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "HYP\\.exe ended itself with exit code 2147483651",
    "\\[brp-contain\\] likely cause: \\d+ large|\\[jumbo#\\d+\\][^\\n]*size=0x(?:800000000|200000000) [^\\n]*st=0xc00000(?:17|18)"
   ],
   "none": [
    "\\[sc-cef\\] layout 2",
    "address-map=\\[0x[0-9a-f]+,0x[1-9a-f][0-9a-f]{8}\\)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Keeps room for the browser engine's large memory blocks."
    },
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "HYP.exe",
     "plain": "Names the program that runs the browser engine."
    },
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Runs program files in place, which leaves more room."
    }
   ],
   "min_build": 209,
   "say": "The game is built on the Chromium browser engine. It asked for a very large block of memory addresses, was refused, and stopped itself. The lines below keep room for that block. They work for BeamNG.drive, which stops the same way. It has not been tested on a device for this game. What stopped is the HoYoPlay launcher, not a game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "xbox-exe-still-locked",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Subnautica 2",
    "load_main_exe = 0xc000007b Machine=0x0 chars=0x0"
   ],
   "none": [
    "0\\.2\\.(?:23[4-9]|2[4-9]\\d|[3-9]\\d\\d)|0\\.[3-9]\\.\\d+ \\((?:23[4-9]|2[4-9]\\d|[3-9]\\d\\d)\\)"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Madeira could not read the game's program file. In Xbox copies that file stays locked until the licence is checked, and Madeira does that before the start only from version 0.2.234.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fallout-nv-epic-program",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "FalloutNVLauncher\\.exe",
    "EpicGamesLauncher\\.exe"
   ],
   "none": [
    "MADEIRA_EPIC_PROGRAM"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EPIC_PROGRAM",
     "value": "FalloutNV.exe",
     "plain": "Starts the game itself instead of its launcher."
    }
   ],
   "min_build": 218,
   "say": "Epic's copy of Fallout: New Vegas opens the game's own launcher first, and that launcher stops. The line below starts the game itself instead. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "grip-movies-freeze",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: GRIP",
    "What the player saw: It froze",
    "0\\.2\\.(?:23[1-9]|2[4-9]\\d|[3-9]\\d\\d)|0\\.[3-9]\\.\\d+ \\((?:23[1-9]|2[4-9]\\d|[3-9]\\d\\d)\\)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_OPTIN_DLLS=0"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_OPTIN_DLLS",
     "value": "0",
     "plain": "Turns the Windows movie player files off for this game."
    },
    {
     "key": "env.MADEIRA_WG_64BIT",
     "value": "0",
     "plain": "Turns the 64-bit movie decoder off for this game."
    }
   ],
   "min_build": 209,
   "say": "GRIP can stop drawing a few seconds in. Since build 231 Madeira turns on Windows movie playback for this game, and the one run that ended normally was without it. That is two runs, not proof. The two lines below turn movie playback off again as a test: the intro movies may not show. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "roblox-studio-ram-refused",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "insufficient RAM memory to install Studio"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*totalphys=8192"
   ],
   "lines": [
    {
     "key": "totalphys",
     "value": "8192",
     "plain": "Tells the program the device has 8 GB of memory."
    }
   ],
   "min_build": 209,
   "say": "Roblox Studio's installer refused because Madeira told it the device has too little memory. The line below tells it 8 GB. It changes the number only, not the memory there is, so Studio can still run out later. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sbox-dotnet-failfast",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: s&box",
    "code c0000602"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*DOTNET_EnableWriteXorExecute=0"
   ],
   "lines": [
    {
     "key": "env.DOTNET_EnableWriteXorExecute",
     "value": "0",
     "plain": "Turns off a .NET protection mode for its own generated code."
    }
   ],
   "min_build": 0,
   "say": "The .NET runtime inside s&box stopped itself about a second after it started. The report doesn't say which check failed. The line below turns off a .NET mode that stopped another s&box run on Madeira. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sbox-avx",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: s&box",
    "code[ =]c000001d|support avx instructions"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_FEX_AVX=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_AVX",
     "value": "1",
     "plain": "Shows the game a processor with AVX and AVX2."
    }
   ],
   "min_build": 209,
   "say": "s&box can stop when the processor it sees has no AVX. The line below turns AVX on. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sbox-vulkan-missing",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Borealis\\.Vulkan couldn't start"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*vulkan=kosmickrisp"
   ],
   "lines": [
    {
     "key": "vulkan",
     "value": "kosmickrisp",
     "plain": "Gives the game a Vulkan driver."
    }
   ],
   "min_build": 209,
   "say": "s&box draws only with Vulkan, and it could not start it. The line below gives it a Vulkan driver. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "ff13-video-memory",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: FINAL FANTASY XIII",
    "Could not secure sufficient VRAM"
   ],
   "none": [
    "VideoMemorySize=4096"
   ],
   "lines": [
    {
     "key": "env.WINE_D3D_CONFIG",
     "value": "renderer=no3d,VideoMemorySize=4096",
     "plain": "Reports 4096 MB of video memory to the game's check."
    }
   ],
   "min_build": 0,
   "say": "The game asked how much video memory there is and got too small a number. The line below reports 4096 MB. It changes the number only. Players of this game on another iOS app use the same number. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fm27-game-plugin",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Football Manager 27",
    "game_plugin\\.dll",
    "Unhandled exception code c0000005",
    "0\\.2\\.(?:233 Xbox|23[4-9]|2[4-9]\\d|[3-9]\\d\\d)|0\\.[3-9]\\.\\d+ \\((?:23[4-9]|2[4-9]\\d|[3-9]\\d\\d)\\)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_FWTABLE_TOUCH=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_ZERO_MITIGATION_POLICY",
     "value": "1",
     "plain": "Answers the game's question about Windows security settings with none set."
    },
    {
     "key": "env.MADEIRA_FWTABLE_TOUCH",
     "value": "1",
     "plain": "Checks the game's buffer first when it asks for firmware tables."
    }
   ],
   "min_build": 212,
   "say": "Football Manager 27 used memory it may not and crashed. The cause isn't known. The two lines below change how Madeira answers two questions the game may ask Windows. The first is already in Madeira's own list for this game, the second is a guess. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mcd2-freeze-32gb-pool",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: (?:Minecraft Dungeons II|Dungeons-Win64-Shipping)",
    "\\[alloc-fail\\][^\\n]*status=c0000017[^\\n]*size=0xbffff0000",
    "\\[game-cfg\\]|\\[madeira-env\\]|\\[int3-guest\\]"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_SC_PA_POOLS ?= ?2(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CEF_PA_EXES",
     "value": "Dungeons-Win64-Shipping.exe",
     "plain": "Tells Madeira which program runs the built-in browser."
    },
    {
     "key": "env.MADEIRA_SC2_PA32_ALIGN16",
     "value": "1",
     "plain": "Lets the smaller memory pool sit in a gap that would otherwise not fit."
    },
    {
     "key": "env.MADEIRA_SC_PA_POOLS",
     "value": "2",
     "plain": "Gives the game's built-in browser a smaller layout for its big memory pools."
    }
   ],
   "min_build": 232,
   "say": "The game's built-in browser asked for a 48 GB block of memory, got none and stood still. Madeira's own list for this game has the three lines below, and this run didn't have them all. In another run the same request went through with them. They have not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mcd2-xbox-near-memory",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: [^\\n]*\\(Dungeons-WinGDK-Shipping\\.exe\\)",
    "\\[alloc-fail\\][^\\n]*hint=0x1[0-9a-f]{8} [^\\n]*protect=0x40",
    "AV EXEC of 70[0-9A-F]{8}(?![0-9A-F])"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_EXE_WINDOW_NEAR_ALLOC ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EXE_WINDOW_NEAR_ALLOC",
     "value": "1",
     "plain": "Gives the game the memory next to its own program that it asks for."
    }
   ],
   "min_build": 232,
   "say": "The game asked for memory right next to its own program, was refused every time, and then jumped to a wrong address. The line below gives it that memory. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "emulator-lock-note-past-stack",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Exception: Code: C0000005 Address: [0-9A-F]+58E8 AV READ of [0-9A-F]+000\\b"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_FEXLOCK_WALK_BOUND ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEXLOCK_WALK_BOUND",
     "value": "1",
     "plain": "Stops one of Madeira's own notes from reading past the end of the game's stack."
    }
   ],
   "min_build": 232,
   "say": "Madeira itself crashed the game: a note it keeps read past the end of the game's stack. The line below stops that. Start the game again with it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "ymir-server-no-room",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Ymir",
    "Loading library \\S+ \\(which is needed by[^\\n]*Ymir\\.exe[^\\n]*\\(error c0000017\\)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*pool\\-low ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "pool-low",
     "value": "1",
     "plain": "Keeps translated code in a second place, so the main code memory lasts longer."
    }
   ],
   "min_build": 0,
   "say": "Ymir starts a second copy of itself as its local server, and Madeira's code memory was full by then, so that copy could not start. The line below makes more room. Close Madeira completely and open it again after adding it. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "en-garde-code-memory",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: En Garde!"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*pool\\-low ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Leaves plain game files out of Madeira's code memory."
    },
    {
     "key": "pool-low",
     "value": "1",
     "plain": "Keeps translated code in a second place, so the main code memory lasts longer."
    }
   ],
   "min_build": 209,
   "say": "This game ran very slowly in the reports we have, with little of Madeira's code memory left. The two lines below make more room there. They are something to try; the cause isn't proven. They have not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "portal2-view-spins",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Portal 2"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "If the view spins or jumps to one side when you tap, it is likely the touch pad's pointer mode. This is something to try; the log doesn't show the cause.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "air-ten-frames",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: AIR ",
    "\\[gpu-perf\\][^\\n]*\\((?:8|9|10|11)\\.\\d fps\\)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_PROMOTE_KICK ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_PROMOTE_KICK",
     "value": "1",
     "plain": "Asks the screen for its full speed while the game draws."
    }
   ],
   "min_build": 209,
   "say": "The game was shown about ten times a second while the graphics chip had almost nothing to do. That fits a screen that went to its slowest speed. The line below asks for full speed. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fallout-nv-video-card",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Fallout: New Vegas",
    "at address 00B57AA9|FalloutNV\\.exe\\+0x757aa9"
   ],
   "none": [
    "customDeviceId=0292"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Fallout: New Vegas crashed at a place that is known from its video card check. Showing it an older NVIDIA card got one iPhone past this.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "graveyard-keeper-unity-blocks",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Graveyard Keeper",
    "\\[dll-missing\\][^\\n]*status=c0000017"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_UNITY_SYSTEM_ALLOCATOR ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_UNITY_SYSTEM_ALLOCATOR",
     "value": "1",
     "plain": "Has Unity ask for memory in small pieces."
    }
   ],
   "min_build": 229,
   "say": "The game's Unity engine had reserved so many big blocks that there was no room left to load a Windows file. The line below has it ask for small pieces. That it also stops the crash isn't proven. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "mlp-movie-part",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: My Little Pony: Magic Princess",
    "init_gstreamer_proc Failed to pin module"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_WG_64BIT ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WG_64BIT",
     "value": "1",
     "plain": "Uses Madeira's video part for 64-bit games."
    }
   ],
   "min_build": 209,
   "say": "The part that plays the game's movies could not start. The line below uses Madeira's own one instead. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dark-souls-remastered-image",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: DARK SOULS™?:? ?™?:? REMASTERED"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_X64_IMAGE_NOCOPY ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
     "value": "1",
     "plain": "Leaves plain game files out of Madeira's code memory."
    }
   ],
   "min_build": 209,
   "say": "Why the game stops isn't known. The line below leaves its program file out of Madeira's code memory. Another player's run with it drew at full speed for minutes, and the runs without it never drew. It is something to try.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "yakuza5-avx",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Yakuza 5 Remastered",
    "\\[win-name\\][^\\n]*Fatal error|exited with code|process exit"
   ],
   "none": [
    "\"?avx\"?\"? ?: ?true",
    "\\[\\+\\d{2,}s\\][^\\n]*game shown",
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_FEX_AVX ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_AVX",
     "value": "1",
     "plain": "Tells the game that the processor has AVX."
    }
   ],
   "min_build": 209,
   "say": "The game closed about a second after it started. It needs a processor with AVX, and this run didn't show it one. The line below does. The same player got further with it, but the game may stop at something else next.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-dxbc-slots",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "ml1147 DXBC geometry: [1-9]\\d* mesh pipelines, [1-9]"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_D3D12_DXBC_SLOTS ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_DXBC_SLOTS",
     "value": "1",
     "plain": "Hands the game's older shaders their data in the right place."
    }
   ],
   "min_build": 223,
   "say": "This game uses an older kind of shader with Direct3D 12, and Madeira hands those shaders their data in the wrong place. The game runs and plays sound, but the picture stays black or has parts missing. The line below corrects that. In every log we have of such games the first pictures these shaders draw came out empty. The line itself has not been tested on a device yet.",
   "evidence": [
    "4 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-dxbc-slots-games",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[madeira-d3d12\\]",
    "Game in this report: (?:Dead Space\\b(?![^\\n]*200[89])|Pacific Drive|Hi-Fi RUSH|Kena: Bridge of Spirits|Escape the Backrooms|Shin Megami Tensei V|Sonic Racing: CrossWorlds|Ghost of Tsushima|re7\\b|RESIDENT EVIL 7|ELDEN RING|Marvel[^\\n]{0,2}s Spider-Man Remastered)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_D3D12_DXBC_SLOTS ?= ?1(?![0-9])",
    "ml1147 DXBC geometry: [1-9]\\d* mesh pipelines, [1-9]"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_DXBC_SLOTS",
     "value": "1",
     "plain": "Hands the game's older shaders their data in the right place."
    }
   ],
   "min_build": 223,
   "say": "This game uses an older kind of shader with Direct3D 12, and Madeira hands those shaders their data in the wrong place. The game runs and plays sound, but the picture stays black or has parts missing. The line below corrects that. In every log we have of such games the first pictures these shaders draw came out empty. The line itself has not been tested on a device yet.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-dxbc-draw-236",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "(?:Madeira build|Build): [^\\n]*(?:0\\.2\\.(?:23[6-9]|2[4-9]\\d|[3-9]\\d\\d)\\b|0\\.[3-9]\\.\\d+ \\((?:23[6-9]|2[4-9]\\d|[3-9]\\d\\d)\\))",
    "ml1147 DXBC geometry: [1-9]\\d* mesh pipelines, [1-9]|Game in this report: (?:Dead Space\\b(?![^\\n]*200[89])|Pacific Drive|Hi-Fi RUSH|Kena: Bridge of Spirits|Escape the Backrooms|Shin Megami Tensei V|Sonic Racing: CrossWorlds|Ghost of Tsushima|re7\\b|RESIDENT EVIL 7|ELDEN RING|Marvel[^\\n]{0,2}s Spider-Man Remastered)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_D3D12_ROOT_BUF_LEN ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_ROOT_BUF_LEN",
     "value": "1",
     "plain": "Runs draws that were skipped because a buffer's length wasn't known."
    },
    {
     "key": "env.MADEIRA_D3D12_PLAIN_CUBE",
     "value": "1",
     "plain": "Gives those shaders the right kind of reflection and sky picture."
    }
   ],
   "min_build": 236,
   "say": "Two more repairs for the same older shaders go with it: one runs draws that were skipped, the other fixes reflections and sky. They are off by default and have not been tested on a device yet.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "scott-pilgrim-ubisoft",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Scott Pilgrim vs",
    "\\[wow-window\\] slot 1 [^\\n]*exited\\)|NtTerminateProcess\\+0x3988"
   ],
   "none": [
    "\\[jit-pool\\] EXHAUSTED \\(image",
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_SELF_WRITE ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SELF_WRITE",
     "value": "1",
     "plain": "Lets a program change its own copy of a Windows file, as it does on a PC."
    }
   ],
   "min_build": 229,
   "say": "The game handed over to Ubisoft Connect, and Ubisoft Connect closed itself before it could start the game. It usually does that when it can't change its own copy of a Windows file. The line below allows it. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "shinobi-pause-lock",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: SHINOBI: Art of Vengeance",
    "sync-census\\][^\\n]*thread alerts: \\d wakes/s"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_SUSPEND_LOCK_SAFE ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SUSPEND_LOCK_SAFE",
     "value": "1",
     "plain": "Lets a thread finish with a lock before it is paused."
    }
   ],
   "min_build": 233,
   "say": "The game's threads were all waiting. In other Unity games with this picture a thread had been paused while it held a lock. The line below avoids that. It is something to try; the cause isn't proven. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "subnautica-pause",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Subnautica \\(Subnautica\\.exe\\)",
    "Unhandled exception code c0000005"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_SUSPEND_LOCK_SAFE ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_REAL_SUSPEND",
     "value": "1",
     "plain": "Really stops a paused thread, as on a PC."
    },
    {
     "key": "env.MADEIRA_SUSPEND_LOCK_SAFE",
     "value": "1",
     "plain": "Lets a thread finish with a lock before it is paused."
    }
   ],
   "min_build": 233,
   "say": "The game used an address that makes no sense. In Unity games that can come from the memory clean-up looking at threads that still run. The two lines below stop those threads properly. They are something to try and have not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "tmodloader-dotnet-internal",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: tModLoader",
    "internal error in the \\.NET Runtime"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_X64_RWX_PLAIN ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_X64_RWX_PLAIN",
     "value": "1",
     "plain": "Keeps code that .NET writes in ordinary memory."
    }
   ],
   "min_build": 209,
   "say": "The .NET part of the game stopped with an internal error of its own. The line below changes where the code it writes is kept. It is something to try; the cause isn't proven. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fear-the-spotlight-mono",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Fear the Spotlight"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_WOW_RWX_PLAIN ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WOW_RWX_PLAIN",
     "value": "1",
     "plain": "Keeps code that Unity's Mono writes in ordinary memory."
    }
   ],
   "min_build": 209,
   "say": "Why the game stops isn't known. It is a 32-bit Unity game, and some of those stand still for minutes because every piece of code Unity writes has to be handled by hand. The line below avoids that. It is something to try. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "universe-sandbox-vulkan",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Universe Sandbox",
    "Kernel 'SkinningDense1ComputeKernel' not found"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*vulkan ?= ?moltenvk(?![0-9])"
   ],
   "lines": [
    {
     "key": "vulkan",
     "value": "moltenvk",
     "plain": "Uses the other Vulkan driver."
    }
   ],
   "min_build": 209,
   "say": "One of the game's graphics programs could not be made. The line below switches to the other Vulkan driver, which has what the report shows as refused. It is something to try. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fortune-seller-background",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Fortune Seller",
    "Unhandled exception code c0000005 flags 0 addr 0x61007400610044"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*background\\-run ?= ?0(?![0-9])"
   ],
   "lines": [
    {
     "key": "background-run",
     "value": "0",
     "plain": "Pauses the game when you leave Madeira."
    }
   ],
   "min_build": 209,
   "say": "The game crashed after Madeira had been in the background for a while. The line below pauses the game when you leave Madeira. It is a test: if the crash stays away, running in the background is the reason. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "trust-your-gut-mono",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Trust Your Gut",
    "\\[wild-exec\\][^\\n]*target=0000000000000000"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*FEX_MONOHACKS ?= ?0(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.FEX_MONOHACKS",
     "value": "0",
     "plain": "Turns off a shortcut for Unity's Mono code."
    }
   ],
   "min_build": 0,
   "say": "The game jumped to an empty address. A shortcut Madeira uses for Unity's Mono code is known to run old code sometimes. The line below turns it off. It is something to try. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "farming19-epic-program",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Farming Simulator 19",
    "child exited with code 1\\b"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_EPIC_PROGRAM ?= ?x64/FarmingSimulator2019Game\\.exe(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EPIC_PROGRAM",
     "value": "x64/FarmingSimulator2019Game.exe",
     "plain": "Starts the 64-bit game program at once."
    }
   ],
   "min_build": 218,
   "say": "The game's small start program closed and the game itself never came up. The line below starts the game program directly, with the same Epic sign-in. If it then says that files are missing, send a new report. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "re5-console-load",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Resident [Ee]vil 5 ",
    "\\[srv-req\\][^\\n]*req140="
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game was still starting and very slow: its launcher kept Madeira busy. Starting the game without the launcher takes that away. That it is enough isn't proven.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dirt-town-start-arguments",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Dirt Town Demo",
    "launch-user-arguments-bytes=[1-9]"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_D3D12_DXBC_SLOTS ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "dxbc-register-spaces",
     "value": "1",
     "plain": "Lets shaders through that name their data in a newer way."
    },
    {
     "key": "env.MADEIRA_D3D12_DXBC_SLOTS",
     "value": "1",
     "plain": "Hands the game's older shaders their data in the right place."
    }
   ],
   "min_build": 223,
   "say": "This start had extra launch arguments, and the game may not know them. Clear the launch arguments in Game details, then try the two lines below, which help with its shaders. They are something to try and have not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sonic-shadow-generations-avx",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: SONIC X SHADOW GENERATIONS",
    "process exit exit_code=ffffffff"
   ],
   "none": [
    "\"avx\"? ?: ?true",
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_FEX_AVX ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_AVX",
     "value": "1",
     "plain": "Tells the game that the processor has AVX."
    }
   ],
   "min_build": 209,
   "say": "The game closed itself with its own error (-1) and the log doesn't say why. The line below shows it a processor with AVX, which it may ask for. It is something to try. It has not been tested on a device for this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "heavy-rain-demo-controller",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Heavy Rain Demo"
   ],
   "none": [
    "exit(?:ed with)? code[ =](?:0x35|53)\\b"
   ],
   "lines": [],
   "min_build": 0,
   "say": "This demo may not know the kind of controller Madeira shows it. Other players use keyboard and mouse. It is something to try; the log doesn't show the cause.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "amelia-code-33",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Amelia and the Erotic Tentacle Trap Dungeon",
    "child exited with code 33\\b"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game closed itself with its code 33. Its built-in browser does that once when it thinks its saved data comes from a newer version, and it puts the old data back first. So a second start may just work.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d9-gpu-page-fault",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Device error at frame \\d+:[^\\n]*ErrorPageFault",
    "\\\"graphicsAPI\\\" : \\\"D3D9\\\"",
    "^Device: [^\\n]*iPhone1[1-4],"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*d3d9=wined3d"
   ],
   "lines": [
    {
     "key": "d3d9",
     "value": "wined3d",
     "plain": "Draws Direct3D 9 games through Wine's own translator instead of DXMT."
    },
    {
     "key": "gl-backend",
     "value": "zink",
     "plain": "The OpenGL translator that setting needs."
    }
   ],
   "min_build": 0,
   "say": "The phone's graphics chip hit an error while drawing this game, and iOS then ignored every frame after it, so the picture stopped. The two lines below draw the game another way. Skyrim got past the same error with them on the same kind of phone. Not tested with other games, and it may run slower.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "wined3d-wmgl-gpu-page-fault",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[game-cfg\\][^\\n]*d3d9=wined3d[^\\n]*gl-backend=wmgl",
    "winemetalgl:err: command buffer \\d+ failed: GPU page fault"
   ],
   "none": [],
   "lines": [
    {
     "key": "gl-backend",
     "value": "zink",
     "plain": "Runs OpenGL through Zink instead of WineMetalGL."
    }
   ],
   "min_build": 0,
   "say": "WineMetalGL hit a graphics chip error while drawing this game, and iOS then ignored every frame after it, so the picture stopped. The line below uses the other OpenGL translator. Skyrim ran with it on the same phone without this error in a 60 second log.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "xplane12-vulkan",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "X-Plane failed to initialize Vulkan"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "X-Plane 12 closed itself because it needs more from Vulkan than Madeira has. That is the program's own message, \"X-Plane failed to initialize Vulkan and can't run\". Both of Madeira's Vulkan choices were tried in the reports we have and gave the same message, so there is no setting to change for now.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "dotnet32-icu-data",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "OPGG\\.exe ended itself with exit code 3\\b"
   ],
   "none": [
    "DOTNET_SYSTEM_GLOBALIZATION_USENLS"
   ],
   "lines": [
    {
     "key": "env.DOTNET_SYSTEM_GLOBALIZATION_USENLS",
     "value": "1",
     "plain": "Lets the mod loader's .NET use Windows' own language data."
    }
   ],
   "min_build": 0,
   "say": "The game's mod loader is a 32-bit .NET program, and .NET closes itself when a language data file is missing. Madeira doesn't include that file yet. The line below makes .NET use other data instead and keeps the mods. It has not been tested on a device. The proper fix is written for a coming build.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "still-drawing",
   "proof": "line",
   "when": [
    "stuck"
   ],
   "all": [
    "so far [^\\n]*, [0-2] s frozen mid-play[^\\n]*fps median (?:[2-9]\\d|\\d{3})(?![\\s\\S]*so far )"
   ],
   "none": [
    "iOS memory warning #",
    "Device error at frame",
    "COMMAND BUFFER ENDED IN ERROR",
    "failed: GPU page fault",
    "  ! ",
    "ended itself with exit code"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The report shows the game still drawing frames at 20 per second or more, with almost no freezing, when it was made. So there is no crash or freeze in it to fix. If the picture was black, the controls did nothing or something else was wrong, we need that in words.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "jit-early-pool-late-request",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "(?:Madeira build|Build): [^\\n]*(?:0\\.2\\.(?:23[6-9]|2[4-9]\\d|[3-9]\\d\\d)\\b|0\\.[3-9]\\.\\d+ \\((?:23[6-9]|2[4-9]\\d|[3-9]\\d\\d)\\))",
    "^Device: [^\\n]*, (?:[7-9]\\d{3}|[1-9]\\d{4,}) MB RAM",
    "\\[jit-attach\\] pool request: debugger (?:4[6-9]|[5-9]\\d|\\d{3,}) s after it was first seen[\\s\\S]*(?:Debugger failed to allocate RX memory \\(attempt 0\\)|\\[jit-lost-debugger\\][^\\n]*left without answering)"
   ],
   "none": [
    "Requesting JIT with Built-in StikJIT",
    "MADEIRA_JIT_EARLY_POOL"
   ],
   "lines": [],
   "min_build": 236,
   "say": "JIT was switched on more than 45 seconds before Play, and Madeira's request for JIT memory got no answer. Pressing Play within 20 seconds of switching JIT on avoids most of these. Madeira 236 also has a switch that may help; it has not been run on a device yet."
  },
  {
   "id": "gog-cloud-spelling-236",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck",
    "wrong"
   ],
   "all": [
    "(?:Madeira build|Build): [^\\n]*(?:0\\.2\\.236\\b|0\\.3\\.\\d+ \\(236\\))",
    "\\[gog-cloud\\] app=\\d+ downloaded files=\\d+ backed-up=[1-9]"
   ],
   "none": [
    "\\[gog-cloud\\] setting on=0"
   ],
   "lines": [],
   "min_build": 0,
   "say": "GOG cloud saves have a fault in this build: when a save folder is spelled differently on GOG and on this device (for example Profile and profile), an old cloud save can be written over a newer one on the device. We have switched GOG cloud saves off for this build until the next nightly; it takes effect the next time Madeira starts, and saves on your device stay. Madeira keeps a copy of every save it replaced. This log shows a GOG save download that replaced files."
  },
  {
   "id": "d3d12-indirect-draws",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "ExecuteIndirect: signature with \\d+ argument descs is not implemented"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_D3D12_INDIRECT_EXPAND ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_INDIRECT_EXPAND",
     "value": "1",
     "plain": "Draws the parts of the picture that Madeira leaves out in this game."
    }
   ],
   "min_build": 232,
   "say": "Madeira left out some of this game's draw calls, because the game uses a Direct3D 12 way of drawing Madeira did not have, so parts of the picture can be missing. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-shader-pair-types",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[airconv\\] ps-pair-types NOT FIXED"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_PS_PAIR_TYPES ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_PS_PAIR_TYPES",
     "value": "1",
     "plain": "Lets shaders that hand over numbers in another form work together, so what they draw appears."
    }
   ],
   "min_build": 226,
   "say": "Two of this game's shaders did not fit together on this device, so everything they draw is missing. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d9-shader-pair",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Fragment input\\(s\\) `user\\((?:TEXCOORD|COLOR)\\d+\\)[^\\n]*mismatching vertex shader output type"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_D3D9_VARYINGS ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D9_VARYINGS",
     "value": "1",
     "plain": "Draws objects whose shaders leave a value out, instead of skipping them."
    }
   ],
   "min_build": 304,
   "say": "This older Direct3D 9 game has shaders that leave a value out. Windows reads it as zero; Madeira skipped the object, so it is missing from the picture. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d9-packed-vertex",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "function unpack_fvec4_from_addr, file air_operations\\.cpp"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*DXMT_D3D9_DEC3N_FETCH ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.DXMT_D3D9_DEC3N_FETCH",
     "value": "1",
     "plain": "Reads a packed kind of 3D model data that Madeira stopped on."
    }
   ],
   "min_build": 223,
   "say": "The game stopped because its 3D models use a packed kind of number that Madeira's Direct3D 9 could not read. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "syscall-answer-page",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "prepare_exception_arm64ec \\[rtcs\\] post: code=00000202 addr=0*70[0-9A-Fa-f]{6,}"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_SYSCALL_OUT_GUARD ?= ?1(?![0-9])",
    "game MADEIRA_MCD_FIXES=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SYSCALL_OUT_GUARD",
     "value": "1",
     "plain": "Lets Windows calls write their answer into memory that also holds the game's code."
    }
   ],
   "min_build": 236,
   "say": "The game stopped because a Windows call could not write its answer into memory that also holds the game's own code. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "windows-dispatcher-queue",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "Error initializing dispatcher queue"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_DISPATCHER_QUEUE ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DISPATCHER_QUEUE",
     "value": "1",
     "plain": "Adds a Windows part that this game's start-up asks for."
    }
   ],
   "min_build": 235,
   "say": "The game closed itself during start-up because it could not start a Windows part called the dispatcher queue. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-whole-number-blend",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Blending is enabled for render target \\d+; however, the pixelformat"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-cfg)\\][^\\n]*d3d12-int-rt-noblend ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "d3d12-int-rt-noblend",
     "value": "1",
     "plain": "Ignores a blend setting that Windows ignores too, but that stops the game here."
    }
   ],
   "min_build": 205,
   "say": "The game stopped because it asks for blending on a kind of picture that can't be blended. Windows ignores that; iOS stops the game. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-missing-menus",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "geometry pipeline: missing library \\(stage-in 0 vertex 1 geometry 1 fragment 1\\)"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_GS_EMPTY_STAGEIN ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_GS_EMPTY_STAGEIN",
     "value": "1",
     "plain": "Draws menus and on-screen text that Madeira leaves out in this game."
    }
   ],
   "min_build": 204,
   "say": "Madeira could not build some of the shaders this game draws its menus and on-screen text with, so those parts are missing. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "gpu-stop-empty-pipeline",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[nil-pso-skip\\] nil (?:render|compute) PSO",
    "COMMAND BUFFER ENDED IN ERROR|IOGPUCommandQueueErrorDomain|kIOGPUCommandBufferCallbackError"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_DXMT_NIL_PSO_SKIP ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DXMT_NIL_PSO_SKIP",
     "value": "1",
     "plain": "Skips drawing with a shader that failed to build, which can hang the graphics chip."
    }
   ],
   "min_build": 234,
   "say": "The graphics chip stopped, and one of the game's shaders had failed to build just before. Drawing with such a shader can hang the chip. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-newer-fence",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "\\[madeira-d3d12\\] Fence QueryInterface refused: \\{433685fe-"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_D3D12_FENCE1 ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_FENCE1",
     "value": "1",
     "plain": "Answers a Direct3D 12 question the way Windows does."
    }
   ],
   "min_build": 235,
   "say": "The game asked Direct3D 12 for a newer kind of fence and Madeira said no. Some games stop when that happens. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "windows-empty-answer",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "exception 0xc0000005 at 0x[0-9a-f]+ \\((?:mfplat|mscoree)\\.dll\\+",
    "\\[crash-report\\] access violation: write to 0x0+(?![0-9a-f])"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_WINE_NULL_ARGS ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WINE_NULL_ARGS",
     "value": "1",
     "plain": "Accepts an empty answer box in three Windows calls, as Windows does."
    }
   ],
   "min_build": 235,
   "say": "The game crashed inside a Windows part, while that part wrote an answer the game did not ask for. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fex-interrupt-answer",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "Unknown interrupt: 0x[0-9A-Fa-f]+",
    "exception 0xc000001d|status=0xc000001d|exception code c000001d"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_FEX_INT_AV ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_INT_AV",
     "value": "1",
     "plain": "Gives the game the same answer Windows gives for an unknown interrupt."
    }
   ],
   "min_build": 235,
   "say": "The game used a processor call that Windows answers with one error and Madeira answered with another, and then it stopped on that error. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "big-buffers-fill-32bit",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "\\[mem-census\\]\\s+buffers by size: .*>16M [1-9]\\d{3,}MB",
    "\\[alloc-fail\\] ml814 #\\d+ status=c0000017",
    "\\[wow-census\\]|32-bit guest"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_DXMT_DYN_KEEP_MB ?="
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DXMT_DYN_KEEP_MB",
     "value": "256",
     "plain": "Keeps fewer old copies of the game's largest graphics buffers, so a 32-bit game has room left."
    }
   ],
   "min_build": 217,
   "say": "This 32-bit game ran out of room: old copies of its largest graphics buffers took more than 1 GB of the 4 GB it has. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "picture-in-small-strip",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "\\[tiny-win\\][^\\n]*env\\.MADEIRA_TINY_WINDOW_FIX = 1 would size it to the screen"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_TINY_WINDOW_FIX ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_TINY_WINDOW_FIX",
     "value": "1",
     "plain": "Sizes the game's window to the screen."
    }
   ],
   "min_build": 223,
   "say": "The game draws a full picture into a tiny window, so you see only a small strip of it. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-draw-bundles",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "type 1 is not implemented \\(bundles: off"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_D3D12_BUNDLES ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_BUNDLES",
     "value": "1",
     "plain": "Adds Direct3D 12 draw bundles, which this game uses."
    }
   ],
   "min_build": 236,
   "say": "The game uses a Direct3D 12 feature called bundles, and this build of Madeira has it switched off. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "missing-language-table",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "\\[nls-missing\\] code page \\d+ has no table"
   ],
   "none": [
    "\\[(?:game-cfg|madeira-env|game-fixes-auto)\\][^\\n]*MADEIRA_NLS_EXTRA ?= ?1(?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_NLS_EXTRA",
     "value": "1",
     "plain": "Adds the extra language tables, so text in older encodings can be read."
    }
   ],
   "min_build": 216,
   "say": "The game asked for a language table that Madeira does not carry by default, and could not read text without it. The line below turns on Madeira's repair for this. It has not been tested on a device for this game yet. Apply it, then start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "swap-punch-stall",
   "proof": "fix",
   "when": [
    "stuck",
    "wrong"
   ],
   "all": [
    "F_PUNCHHOLE \\(decommit\\) off=\\d+ len=\\d+ took \\d+ ms \\((?:(?:[3-9]|\\d\\d+) slow|\\d+ slow, max \\d+ ms\\) \\(x(?:[3-9]|\\d\\d+)\\))",
    "swap-mode ?= ?2\\b",
    "(?:Madeira build|Build): [^\\n]*(?:0\\.2\\.(?:23[4-9]|2[4-9]\\d|[3-9]\\d\\d)\\b|0\\.[3-9]\\.\\d+ \\((?:23[4-9]|2[4-9]\\d|[3-9]\\d\\d)\\))"
   ],
   "none": [
    "\\[swap-late\\] on",
    "\\[swap-zero\\]",
    "iOS memory warning #\\d+",
    "Game in this report: Rocket League"
   ],
   "not_for": [
    "Dawn of Defiance"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SWAP_LATE",
     "value": "1",
     "plain": "Keeps the game's memory in RAM and uses storage only when memory runs low."
    }
   ],
   "min_build": 235,
   "say": "The game's swap file made it wait: several times in this run everything stopped for a tenth of a second or more while iOS cleared a small piece of that file. The line below keeps the game's memory in RAM and uses the swap file only when memory runs low. It has not been tested on a device for this game yet; if the game closes by itself with it, take the line out again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "opengl-lost-calls-236",
   "proof": "line",
   "when": [
    "crashed",
    "wrong"
   ],
   "all": [
    "\\[syscall-fault-ret\\] #\\d+ code=c0000005 addr=0x1238 pc=\\S+ \\((?:ext_gl|gl_gl)\\w+",
    "(?:Madeira build|Build): [^\\n]*(?:0\\.2\\.(?:1\\d\\d|2[0-2]\\d|23[0-5])\\b|0\\.3\\.\\d+ \\(23[3-5]\\))"
   ],
   "none": [
    "iOS memory warning #\\d+"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Some of the drawing calls this game made got lost inside Madeira, because iOS cleared a value while the call was being made. A game can crash or draw wrong from that; Buckshot Roulette crashed right after losing one. Madeira 0.2.236 and newer notice it and repeat the call. It has not been tested on a device yet. There is nothing to change in your settings.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "pukey-48gb-update",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[jumbo-limits\\][^\\n]*size=0xc00000000 [^\\n]*st=0xc0000017",
    "PUKEY_GODDESS_SHOT_TRICK"
   ],
   "none": [
    "\\[pukey-va\\] Binned3 at rva",
    "(?:Madeira build|Build): [^\\n]*(?:0\\.2\\.(?:23[4-9]|2[4-9]\\d|[3-9]\\d\\d)\\b|0\\.[3-9]\\.\\d+ \\((?:23[4-9]|2[4-9]\\d|[3-9]\\d\\d)\\))"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game asks Windows for one 48 GB block of memory addresses at start, and your Madeira could not give it one, so nothing was drawn. Madeira 0.2.234 and newer make the game ask for less by themselves. There is nothing to change in your settings. It has not been tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "ue5-48gb-reserve-hold",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[jumbo-limits\\][^\\n]*size=0xc00000000 [^\\n]*st=0xc0000017",
    "\\[va-scan\\] FAILED window=0x[0-9a-f]+\\.\\.0x8000000000 size=0xc00000000"
   ],
   "none": [
    "\\[jumbo-hold\\] rev=jumbo-first",
    "PUKEY_GODDESS_SHOT_TRICK"
   ],
   "lines": [
    {
     "key": "jumbo-mb",
     "value": "49152",
     "plain": "Keeps one 48 GB block of memory addresses free for the game."
    },
    {
     "key": "jumbo-first",
     "value": "1",
     "plain": "Sets that block aside before Madeira takes its own memory range."
    },
    {
     "key": "arena-mb",
     "value": "4096",
     "plain": "Makes Madeira's own memory range smaller, so both fit."
    }
   ],
   "min_build": 216,
   "say": "The game's engine (Unreal Engine 5) asks Windows for one 48 GB block of memory addresses at start. Madeira could not give it one, and the game never drew a picture after that. The lines below set that block aside before anything else uses the space. They have not been tested on a device for this game. If it still stays black, send a new report.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-too-many-open-files",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed",
    "wrong"
   ],
   "all": [
    "TranslateWinErrorToFileIOError: unhandled error 4\\.",
    "\\[io-stuck\\] ---- users=5\\d\\d\\d "
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Steam was downloading a Workshop item made of thousands of small files and ran out of open files, so its downloads kept failing. That this also ended the game isn't proven. A fix that leaves room for more open files is written for a coming Madeira build.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "matben-dbgcore-233",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "^Game in this report: [^\\n]*MATBEN",
    "dbgcore\\.(?:dll\\.)?MiniDumpWriteDump|\\[stack-ovf\\]|code=c00000fd",
    "(?:Madeira build|Build): [^\\n]*0\\.2\\.(?:1\\d\\d|2[0-2]\\d|23[0-2])\\b"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game tried to write its own error report with a Windows file Madeira didn't give it (dbgcore.dll), again and again, until its memory for that ran out. Madeira 0.2.233 and newer give it that file by themselves. That the game then goes on is not proven yet. There is nothing to change in your settings.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "p5r-busy-dead-thread",
   "proof": "line",
   "when": [
    "stuck",
    "crashed",
    "killed",
    "slow"
   ],
   "all": [
    "^Game in this report: [^\\n]*P5R\\.exe",
    "\\[fex-stats\\][^\\n]*real_compile=\\+\\d{6}",
    "game presents \\+0 \\(STALLED"
   ],
   "none": [
    "MADEIRA_TERMINATE_BUSY=1"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game ends one of its own threads, but that thread keeps running inside Madeira. It holds on to the memory for translated code, so the same code is translated again and again and the picture stops for 10 to 40 seconds. A fix for this is written for a coming Madeira build. There is no setting for it today.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "msvcp-calls-itself",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[wild-exec\\][^\\n]*\\(in system DLL (?:MSVCP140|VCRUNTIME140_1)\\.dll \\+0x0 "
   ],
   "none": [
    "\\[app-dll-shadow\\] [^\\n]*vcruntime140\\.dll"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_APP_DLL_SHADOW",
     "value": "vcruntime140.dll",
     "plain": "Uses Madeira's own copy of one Microsoft file (vcruntime140.dll) instead of the one in the game's folder."
    }
   ],
   "min_build": 221,
   "say": "The game brings one of Microsoft's two C++ files and Madeira supplies the other. The two can't call each other, so the game closed. The line below makes both come from Madeira. The same line got Crysis 3 Remastered running; it has not been tried in this game yet.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "finished-uploads-kept",
   "proof": "line",
   "when": [
    "killed",
    "crashed",
    "stuck"
   ],
   "all": [
    "^Game in this report: (?:Denshattack|The Wolf Among Us Remastered|Euro Truck Simulator 2)",
    "iOS memory warning #\\d"
   ],
   "none": [
    "MADEIRA_DXMT_RING_TRIM=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DXMT_RING_TRIM",
     "value": "1",
     "plain": "Frees picture data as soon as the graphics chip has taken its copy."
    }
   ],
   "min_build": 232,
   "say": "The game filled the memory iOS gives Madeira. In this game's earlier logs, 0.8 to 2.6 GB of that was picture data that had already been copied to the graphics chip and was still being kept. The line below frees it early. It has not been tried in this game yet, and loading can take a little longer with it.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "java-no-room-236",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\\\jvm\\.dll\\\" status=c0000017",
    "(?:Madeira build|Build): [^\\n]*(?:0\\.2\\.(?:1\\d\\d|2[0-2]\\d|23[0-5])\\b|0\\.3\\.\\d+ \\(23[3-5]\\))"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game runs on Java, and Madeira found no free addresses for Java's main file (jvm.dll), so the game closed at once. Madeira 0.2.236 also looks in a part of the address space that older builds left out for such files. That this is enough for this game has not been tested.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-api-file-missing",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[dll-missing\\][^\\n]*L\\\"steam_api64\\.dll\\\" status=c0000135",
    "0[xX][Cc]06[Dd]007[Ee]|code c06d007e"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game looked for its own Steam file, steam_api64.dll, did not find it and closed. That file comes with the game, so the download is most likely incomplete.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "re9-ipad-screen-loop",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "^Game in this report: [^\\n]*\\(re9(?:demo)?\\.exe\\)",
    "\\\"resolution\\\" : \\\"(?:640x480|800x600|10\\d\\dx[6-9]\\d\\d|11\\d\\dx[7-9]\\d\\d|1280x(?:7[3-9]\\d|[89]\\d\\d|1\\d{3})|14\\d\\dx(?:9\\d\\d|1\\d{3})|16\\d\\dx1\\d{3}|1920x1[1-4]\\d\\d|20\\d\\dx1[2-5]\\d\\d)\\\"",
    "game presents \\+0 \\(STALLED (?:[2-9]\\d|\\d{3,})\\.\\d s|detach-wait: presents=0 running=1 elapsed=(?:[3-9]\\d|\\d{3,})s"
   ],
   "none": [
    "game presents \\+[1-9]",
    "detach-wait: presents=[1-9]",
    "GPU fault",
    "\\[game-end\\][^\\n]*Windows error 0xC",
    "(?:[sS][tT][eE][aA][mM][rR][iI][pP]|unpackgames|RE\\.Requiem\\.Deluxe)"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game started but never drew a picture. In two iPad reports like this one it was asking for the screen's size over and over without end. It gets past that point on iPhones, where the screen is wider, so a wider picture is worth a try on the iPad. Nobody has tried this yet, so it may not help.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "start-window-off-screen",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[win-pos\\] #\\d+ [^\\n]*vis=\\{32767,32767,[^\\n]*visible=1",
    "class='#32770' text=\\\"[^\\\"\\n]* Configuration\\\""
   ],
   "none": [
    "\\[dlg-onscreen\\][^\\n]*moved to"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game did not freeze. It opened its own start window (the one with resolution and \"Play!\") at a place outside the screen, and it waits there for you to press Play. No setting moves that window in this build, so nothing on your side is wrong.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "linux-steam-closed-at-once",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "\\[linux-steam\\] sysv-semaphores=1",
    "\\[linux-game\\] Steam: no answer; the game was not started"
   ],
   "none": [
    "\\[linux-steam\\] check-failed",
    "(?:Madeira build|Build): [^\\n]*0\\.2\\.(?:30[6-9]|3[1-9]\\d|[4-9]\\d\\d)\\b"
   ],
   "lines": [],
   "min_build": 0,
   "say": "This game starts through Steam for Linux inside Madeira, and Steam closed after about a second, before it could sign in. The black screen is part of the same fault. The fix is part of Madeira 0.3.6 and newer; it has not been confirmed on a device yet. No setting gets past it, and nothing on your side is wrong.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "xbox-hades2-bug-reporter",
   "proof": "line",
   "when": [
    "crashed",
    "stuck",
    "killed"
   ],
   "all": [
    "Target exe: C:\\\\XboxGames\\\\Hades II\\\\F10\\.exe"
   ],
   "none": [
    "(?:Madeira build|Build): [^\\n]*0\\.2\\.(?:30[6-9]|3[1-9]\\d|[4-9]\\d\\d)\\b"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Madeira started the wrong program. F10.exe is Hades II's bug reporter (the small form you saw), not the game. That is Madeira's mistake when it installed the game, not yours. The fix is part of Madeira 0.3.6 and newer; it has not been confirmed on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "witch-trials-ordering",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "manosaba\\.exe",
    "\\[crash-report\\] 64-bit guest, exception 0xc0000005 at \\S+ \\(GameAssembly\\.dll\\+0x"
   ],
   "none": [
    "\\[fex-vmeta\\][^\\n]*cleared"
   ],
   "lines": [
    {
     "key": "ignore-volatile-metadata",
     "value": "1",
     "plain": "Madeira keeps the game's threads in stricter step (a little slower)."
    }
   ],
   "min_build": 0,
   "say": "The game closed while loading because one of its threads read a value that another thread had not filled in yet. The line below makes Madeira keep them in stricter order. It fits what the log shows, but it has not been tested with this game.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "rocket-league-swap-late",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Rocket League",
    "(?:iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira \\| mem-split: donor \\d+/\\d+ MB \\(\\d+ guarded\\), swap file 0 MB|\\[(?:game-cfg|madeira-env)\\][^\\n]*swap-mode ?= ?2\\b|\\[swap\\] ml1257 decommit [^\\n]*\\((?:4096|8192|16384) holes\\))",
    "(?:Madeira build|Build): [^\\n]*(?:0\\.2\\.(?:23[5-9]|2[4-9]\\d|[3-9]\\d\\d)\\b|0\\.[3-9]\\.\\d+ \\((?:23[5-9]|2[4-9]\\d|[3-9]\\d\\d)\\))"
   ],
   "none": [
    "\\[swap-late\\] on",
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_SWAP_LATE ?= ?1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SWAP_LATE",
     "value": "1",
     "plain": "Keeps the game's memory in RAM and uses storage only when memory runs low."
    }
   ],
   "min_build": 235,
   "say": "Rocket League's swap file can make loading take minutes: on a 6 GB iPad with the swap lines the game loaded its shaders in 168 to 240 seconds, where about 2 seconds is normal, and sat with no frames. The line below keeps the game's memory in RAM and uses the swap file only when memory runs low. It has not been tested on a device for this game yet; if the game closes by itself with it, take the line out again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "chromium-sandbox-desktop",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "sandbox\\.cc\\(\\d+\\)\\] Check failed: result == SBOX_ALL_OK"
   ],
   "none": [
    "--no-sandbox"
   ],
   "lines": [],
   "min_build": 0,
   "say": "The game is built on Chromium, a web browser engine, and it closed itself because the browser's own sandbox could not be set up in Madeira. The launch argument below tells it to start without that sandbox. It is a known way past this stop on Wine, but nobody has tried it in Madeira with this game yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "heroes3-gog-xdd",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Heroes of Might and Magic[^\\n]*Heroes3\\.exe",
    "0xc0000409"
   ],
   "none": [],
   "not_for": [],
   "lines": [],
   "min_build": 0,
   "say": "GOG's copy of Heroes 3 draws through a file of its own, xdd.dll, and that file crashes at the start. It is a known problem with Wine, which Madeira is built on. A fix is written for Madeira 0.3.5: the game then uses Madeira's own DirectDraw instead. It has not been tested on a device yet. Your settings are fine, there is nothing to change until then.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "beamng-arm64-program",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: BeamNG",
    "beamng\\.drive\\.arm64\\.exe status=0xc000001d"
   ],
   "none": [
    "MADEIRA_CHILD_SWAP ?= ?BinArm64"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CHILD_SWAP",
     "value": "BinArm64/BeamNG.drive.arm64.exe > Bin64/BeamNG.drive.x64.exe",
     "plain": "Starts the normal Windows program of BeamNG, not its ARM64 one."
    }
   ],
   "min_build": 231,
   "say": "BeamNG started its ARM64 program, which stops at once in Madeira. The line that makes it start the normal program is missing from this game's settings. With that line the same player's game ran.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "sinking-star-e-notimpl",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "renderer_dx12\\.jai:\\d+",
    "0x80004001"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game asked for a DirectX 12 feature that Madeira doesn't have yet, showed its own error box and stopped. The report doesn't say which feature. Madeira 0.3.4 fixes some calls of this kind, so try the game again when it comes out. If it still stops, send a new report from 0.3.5, which will name the missing feature.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unity-gc-scrambled-pointer",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[crash-report\\] 64-bit guest, exception 0xc0000005 at \\S+ \\((?:GameAssembly|UnityPlayer|mono-2\\.0-bdwgc|mono)\\.dll\\+0x",
    "\\[crash-report\\] access violation: (?:read|write) of 0x(?!0000)(?!ffff)(?!3f80000000000010)[0-9a-f]{16}"
   ],
   "none": [
    "\\[getctx-x18\\] rev=",
    "(?:ServantOfTheLake\\.exe)"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_GETCTX_X18",
     "value": "1",
     "plain": "Tells the game's memory cleanup where each of its threads really is."
    },
    {
     "key": "env.MADEIRA_CTX_REFRESH_64",
     "value": "1",
     "plain": "Reads a paused thread's state fresh each time."
    }
   ],
   "min_build": 236,
   "say": "The game closed because it followed an address that held other data, such as text. One thing that does this is the game's own memory cleanup freeing something still in use. The two lines below help that cleanup see every thread. The cause isn't proven for this game, so it is something to try.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "game-folder-msvcrt",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "loader_init \"msvcrt\\.dll\" failed to initialize, aborting"
   ],
   "none": [
    "\\[system-msvcrt\\]",
    "MADEIRA_SYSTEM_MSVCRT ?= ?1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SYSTEM_MSVCRT",
     "value": "1",
     "plain": "Uses Madeira's own msvcrt.dll instead of the old Windows one in the game's folder."
    }
   ],
   "min_build": 310,
   "say": "The game closed before it started, because the msvcrt.dll in its own folder is one from Windows XP and does not start here. Windows never uses such a copy. The line below makes Madeira use its own. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "child-desktop-lost",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[child-desktop\\] [^\\n]*no desktop window \\(status 0xc0000008[^\\n]*retry 0xc0000008 -> top_window=0",
    "CreateWindow failed with error 5|\\[child-end\\] (?!rockstarservice|services|winebrowser|start|cmd|msiexec|googleupdate|battle\\.net|firefox|chrome|setup|vcredist|vc_redist)[^\\n]*\\.exe status=0x(?:1|c0000005|ffffffff) lived=[0-4]\\.\\d+s"
   ],
   "none": [
    "\\[child-desktop-reopen\\]",
    "(?:EOSBootstrapper|eosbootstrapper)\\.exe",
    "\\[game-cfg\\][^\\n]*MADEIRA_CHILD_DESKTOP_REOPEN=1",
    "\\[madeira-env\\] game MADEIRA_CHILD_DESKTOP_REOPEN=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CHILD_DESKTOP_REOPEN",
     "value": "1",
     "plain": "Connects a game that another program started to the desktop again, so it can open its window."
    }
   ],
   "min_build": 217,
   "say": "A starter program opened the game, and the game could not reach the desktop to open its window, so it stopped right away. The line below connects it again. It has not been tried with this game.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d9-fullscreen-desktop-size",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "D3DPRESENT_PARAMETERS: fullscreen \\d+x\\d+@(?:0|60|120) is not an adapter mode"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_D3D9_DESKTOP_MODE=1",
    "\\[madeira-env\\] game MADEIRA_D3D9_DESKTOP_MODE=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D9_DESKTOP_MODE",
     "value": "1",
     "plain": "Lets a DirectX 9 game open full screen at the screen's own size."
    }
   ],
   "min_build": 216,
   "say": "The game asked for full screen at the screen's own size, and that was refused. The line below allows it. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "swap-chain-format-refused",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[swap-retry\\] the window buffer format \\d+ does not exist \\(env\\.MADEIRA_SWAP_RETRY_BGRA8"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_SWAP_RETRY_BGRA8=1",
    "\\[madeira-env\\] game MADEIRA_SWAP_RETRY_BGRA8=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SWAP_RETRY_BGRA8",
     "value": "1",
     "plain": "Opens the window with the usual color format when the game asks for one that does not exist."
    }
   ],
   "min_build": 305,
   "say": "The game asked for a window picture format that does not exist here. The line below uses the usual format instead. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "swap-chain-init-refused",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[swap-init\\] back buffer creation failed: [^\\n]*the game gets the chain anyway"
   ],
   "none": [
    "\\[swap-retry\\] the window buffer format",
    "\\[game-cfg\\][^\\n]*MADEIRA_SWAP_INIT_FAIL=1",
    "\\[madeira-env\\] game MADEIRA_SWAP_INIT_FAIL=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SWAP_INIT_FAIL",
     "value": "1",
     "plain": "Tells the game that its window picture could not be made, so it can try another way."
    }
   ],
   "min_build": 234,
   "say": "The picture for the game window could not be made, and the game was not told. The line below tells it, so it can try another way. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d11-target-over-depth",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[rt-over-depth\\] a render target is larger than the depth buffer: refused"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_D3D11_RT_OVER_DEPTH=1",
    "\\[madeira-env\\] game MADEIRA_D3D11_RT_OVER_DEPTH=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D11_RT_OVER_DEPTH",
     "value": "1",
     "plain": "Draws into a picture that is larger than its depth buffer instead of skipping it."
    }
   ],
   "min_build": 235,
   "say": "The game drew into a picture that is larger than its depth buffer, and that was refused. The line below draws it. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d11-buffer-target-view",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[rtv-fail\\] [^\\n]*env\\.MADEIRA_BUFFER_RTV_EMPTY = 1 answers S_OK"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_BUFFER_RTV_EMPTY=1",
    "\\[madeira-env\\] game MADEIRA_BUFFER_RTV_EMPTY=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_BUFFER_RTV_EMPTY",
     "value": "1",
     "plain": "Accepts a DirectX 11 view that has no counterpart here instead of answering with an error."
    }
   ],
   "min_build": 229,
   "say": "The game asked for a kind of DirectX 11 view that does not exist here, and got an error. The line below accepts the request. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "network-cost-refused",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "connection_profile_GetConnectionCost [^\\n]*stub!"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_NET_CONNECTION_COST=1",
    "\\[madeira-env\\] game MADEIRA_NET_CONNECTION_COST=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_NET_CONNECTION_COST",
     "value": "1",
     "plain": "Answers \"no limit\" when a game asks what the network connection costs."
    }
   ],
   "min_build": 213,
   "say": "The game asked Windows what the network connection costs and stopped when it got no answer. The line below answers it. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3dx9-effect-compiler-missing",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "ID3DXEffectCompiler implementation is only a stub"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_D3DX9_EFFECT_COMPILER=1",
    "\\[madeira-env\\] game MADEIRA_D3DX9_EFFECT_COMPILER=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3DX9_EFFECT_COMPILER",
     "value": "1",
     "plain": "Turns on the DirectX 9 effect compiler that this game uses."
    }
   ],
   "min_build": 305,
   "say": "The game compiles its own DirectX 9 effects, and that part is off unless a game needs it. The line below turns it on. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "metal-texture-too-large",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.DXMT_MTL_TEX_FAIL = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*DXMT_MTL_TEX_FAIL=1",
    "\\[madeira-env\\] game DXMT_MTL_TEX_FAIL=1"
   ],
   "lines": [
    {
     "key": "env.DXMT_MTL_TEX_FAIL",
     "value": "1",
     "plain": "Refuses a texture that is too large for the chip instead of letting it end the game."
    }
   ],
   "min_build": 313,
   "say": "The game asked for a texture larger than any Apple chip can make, and that ends the game. The line below refuses the texture instead. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "memory-page-leftover-guard",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_COMMIT_GUARD_CLEAR = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_COMMIT_GUARD_CLEAR=1",
    "\\[madeira-env\\] game MADEIRA_COMMIT_GUARD_CLEAR=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_COMMIT_GUARD_CLEAR",
     "value": "1",
     "plain": "Clears a leftover memory mark that makes fresh memory unreadable."
    }
   ],
   "min_build": 313,
   "say": "A leftover mark on old memory made new memory of the game unreadable. The line below clears it. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "memory-outside-32bit-window",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_WOW_ALLOC_INSIDE = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_WOW_ALLOC_INSIDE=1",
    "\\[madeira-env\\] game MADEIRA_WOW_ALLOC_INSIDE=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WOW_ALLOC_INSIDE",
     "value": "1",
     "plain": "Keeps the memory of a 32-bit game where the game can reach it."
    }
   ],
   "min_build": 313,
   "say": "This 32-bit game was given memory it cannot reach. The line below keeps its memory in reach. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "memory-ask-never-ends",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_HINT_STORM_N = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_HINT_STORM_N=4096",
    "\\[madeira-env\\] game MADEIRA_HINT_STORM_N=4096"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_HINT_STORM_N",
     "value": "4096",
     "plain": "Gives the game memory at another place after 4096 refusals in a row."
    }
   ],
   "min_build": 313,
   "say": "The game asks for memory at a place that does not exist here, again and again, and never goes on. The line below gives it memory elsewhere. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "opengl-list-missing",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_GL_EMPTY_EXTENSIONS = ",
    "(?:0x|=)80000003"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_GL_EMPTY_EXTENSIONS=1",
    "\\[madeira-env\\] game MADEIRA_GL_EMPTY_EXTENSIONS=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_GL_EMPTY_EXTENSIONS",
     "value": "1",
     "plain": "Answers an empty list when a 64-bit game asks for OpenGL features that are not there."
    }
   ],
   "min_build": 313,
   "say": "The game asked for a list of OpenGL features, got nothing and stopped on it. The line below gives it an empty list. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "processor-id-read",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_EMULATE_MRS = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_EMULATE_MRS=1",
    "\\[madeira-env\\] game MADEIRA_EMULATE_MRS=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_EMULATE_MRS",
     "value": "1",
     "plain": "Answers a program that reads what kind of processor this is."
    }
   ],
   "min_build": 313,
   "say": "The program read a processor register that iOS does not allow, and was stopped for it. The line below answers the read. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "emulator-buffer-full",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_FEX_POOL_NULL = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_FEX_POOL_NULL=1",
    "\\[madeira-env\\] game MADEIRA_FEX_POOL_NULL=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_POOL_NULL",
     "value": "1",
     "plain": "Frees unused working memory of the emulator when it has none left, and tries again."
    }
   ],
   "min_build": 313,
   "say": "The emulator ran out of room for its own work and went on without it, which ends the game. The line below frees unused room and tries again. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "emulator-thread-no-room",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_FEX_THREAD_INIT_NOMEM = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_FEX_THREAD_INIT_NOMEM=1",
    "\\[madeira-env\\] game MADEIRA_FEX_THREAD_INIT_NOMEM=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_THREAD_INIT_NOMEM",
     "value": "1",
     "plain": "Ends only the new thread, not the whole 32-bit game, when there is no room for one more."
    }
   ],
   "min_build": 313,
   "say": "There was no room to start one more thread, and that ended the whole game. The line below ends only that thread. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "emulator-thread-no-cache",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_FEX_INVAL_NULL_THREAD = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_FEX_INVAL_NULL_THREAD=1",
    "\\[madeira-env\\] game MADEIRA_FEX_INVAL_NULL_THREAD=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_INVAL_NULL_THREAD",
     "value": "1",
     "plain": "Skips a thread that has no game code to clean up yet, instead of stopping on it."
    }
   ],
   "min_build": 313,
   "say": "The emulator cleaned up after a thread that was not ready yet, and the game can hang there. The line below skips such a thread. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "zen2-instructions",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_FEX_ZEN2_OPS = ",
    "(?:0x|code=|\\] )c000001d"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_FEX_ZEN2_OPS=1",
    "\\[madeira-env\\] game MADEIRA_FEX_ZEN2_OPS=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_ZEN2_OPS",
     "value": "1",
     "plain": "Runs three newer AMD processor instructions instead of stopping on them."
    }
   ],
   "min_build": 313,
   "say": "The game uses a newer AMD processor instruction that is off unless a game needs it. The line below turns it on. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "clock-read-32bit",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_FEX_WOW64_INT81 = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_FEX_WOW64_INT81=1",
    "\\[madeira-env\\] game MADEIRA_FEX_WOW64_INT81=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_WOW64_INT81",
     "value": "1",
     "plain": "Answers a 32-bit game that reads the clock the way new Windows versions do."
    }
   ],
   "min_build": 313,
   "say": "This 32-bit game reads the clock the way new Windows versions do, and was stopped for it. The line below answers it. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3dx9-volume-from-file",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_D3DX9_VOLUME_RESOURCE = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_D3DX9_VOLUME_RESOURCE=1",
    "\\[madeira-env\\] game MADEIRA_D3DX9_VOLUME_RESOURCE=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3DX9_VOLUME_RESOURCE",
     "value": "1",
     "plain": "Loads 3D textures that are stored inside the game's own program file."
    }
   ],
   "min_build": 313,
   "say": "The game loads a 3D texture from its own program file, and that was refused. The line below loads it. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "font-name-too-long",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_ENUMFONTS_FACENAME = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_ENUMFONTS_FACENAME=1",
    "\\[madeira-env\\] game MADEIRA_ENUMFONTS_FACENAME=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_ENUMFONTS_FACENAME",
     "value": "1",
     "plain": "Shortens a font name that is too long instead of letting it end the program."
    }
   ],
   "min_build": 313,
   "say": "The program asked for a font with a name that is too long, and that ended it. The line below shortens the name. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "account-owner-missing",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_WOW64_TOKEN_NULL_SID = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_WOW64_TOKEN_NULL_SID=1",
    "\\[madeira-env\\] game MADEIRA_WOW64_TOKEN_NULL_SID=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WOW64_TOKEN_NULL_SID",
     "value": "1",
     "plain": "Answers a 32-bit program that asks for account details that are not there."
    }
   ],
   "min_build": 313,
   "say": "This 32-bit program asked Windows for account details that are not there, and was stopped for it. The line below answers it. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "service-old-connection",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_RPC_ASSOC_REBIND = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_RPC_ASSOC_REBIND=1",
    "\\[madeira-env\\] game MADEIRA_RPC_ASSOC_REBIND=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_RPC_ASSOC_REBIND",
     "value": "1",
     "plain": "Connects again when a Windows service was restarted while the game was running."
    }
   ],
   "min_build": 313,
   "say": "A Windows service was started again, and it refused the old connection of the program. The line below makes a new connection. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "signature-root-missing",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_CODESIGN_ROOTS = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_CODESIGN_ROOTS=1",
    "\\[madeira-env\\] game MADEIRA_CODESIGN_ROOTS=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_CODESIGN_ROOTS",
     "value": "1",
     "plain": "Trusts the older VeriSign certificate that Windows trusts for signed programs."
    }
   ],
   "min_build": 313,
   "say": "A signed program was refused because an older certificate that Windows trusts is not in the list here. The line below trusts it for signed programs only. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "file-window-close-crash",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_SHELL32_NAVPANE = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_SHELL32_NAVPANE=1",
    "\\[madeira-env\\] game MADEIRA_SHELL32_NAVPANE=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SHELL32_NAVPANE",
     "value": "1",
     "plain": "Closes a Windows file window without stopping the program."
    }
   ],
   "min_build": 313,
   "say": "The program closed a Windows file window and was stopped for it. The line below lets the window close. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "hlsl-old-pixel-shader",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_HLSL_SM1_TEXLD = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_HLSL_SM1_TEXLD=1",
    "\\[madeira-env\\] game MADEIRA_HLSL_SM1_TEXLD=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_HLSL_SM1_TEXLD",
     "value": "1",
     "plain": "Compiles very old pixel shaders with a newer version when the old one fails."
    }
   ],
   "min_build": 313,
   "say": "A very old kind of shader could not be compiled. The line below compiles it with a newer version. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "hlsl-point-as-name",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_HLSL_POINT_NAME = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_HLSL_POINT_NAME=1",
    "\\[madeira-env\\] game MADEIRA_HLSL_POINT_NAME=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_HLSL_POINT_NAME",
     "value": "1",
     "plain": "Allows shaders that use the word \"point\" as a name."
    }
   ],
   "min_build": 313,
   "say": "A shader uses the word \"point\" as a name, and the compiler refused it. The line below allows it. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "hlsl-keyword-as-name",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_HLSL_KEYWORD_NAMES = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_HLSL_KEYWORD_NAMES=1",
    "\\[madeira-env\\] game MADEIRA_HLSL_KEYWORD_NAMES=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_HLSL_KEYWORD_NAMES",
     "value": "1",
     "plain": "Allows shaders that use words such as \"line\" or \"triangle\" as names."
    }
   ],
   "min_build": 313,
   "say": "A shader uses a reserved word such as \"line\" as a name, and the compiler refused it. The line below allows it. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d12-compressed-copy",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_D3D12_COPY_BC_BLOCKS = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_D3D12_COPY_BC_BLOCKS=1",
    "\\[madeira-env\\] game MADEIRA_D3D12_COPY_BC_BLOCKS=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_D3D12_COPY_BC_BLOCKS",
     "value": "1",
     "plain": "Copies between compressed and normal textures block by block."
    }
   ],
   "min_build": 313,
   "say": "The game copies between a compressed and a normal texture, which does not work as it is. The line below copies it block by block. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "ck3-paradox-launcher-install",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Crusader Kings III",
    "Failed to create wixstdba main window|Failed to install Paradox Launcher"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Crusader Kings III stopped in Paradox's launcher: its installer can't open its window here, so the launcher never installs and closes with exit code 1. Start the game's own program instead, ck3.exe. It hasn't been tested on a device yet. From Madeira 0.3.13 this is picked for you.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "limbo-hlsl-natives",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: [Ll][Ii][Mm][Bb][Oo]\\b",
    "Pixel shader error: [^\\n]*E5\\d{3}: "
   ],
   "none": [
    "MADEIRA_DX_NATIVES ?=? ?1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DX_NATIVES",
     "value": "1",
     "plain": "Uses Microsoft's own DirectX shader files for this game instead of Wine's, which can't read LIMBO's shaders."
    }
   ],
   "min_build": 313,
   "say": "LIMBO stopped because Wine's own shader compiler can't read one of its shaders (the game's box says \"Pixel shader error ... E5000: syntax error\"). LIMBO runs on Microsoft's DirectX shader files instead. In Settings > Runtimes > DirectX extras (per game), tap Download and install once, apply the line below, then start LIMBO again. It hasn't been tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "hlsl-syntax-natives",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "(?:[Pp]ixel|[Vv]ertex|[Ee]ffect|[Ss]hader)[^\\n]{0,80}E5\\d{3}: (?:syntax error|[^\\n]*unexpected)"
   ],
   "none": [
    "Game in this report: [Ll][Ii][Mm][Bb][Oo]\\b",
    "MADEIRA_DX_NATIVES ?=? ?1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DX_NATIVES",
     "value": "1",
     "plain": "Uses Microsoft's own DirectX shader files for this game instead of Wine's. A test: Wine's shader compiler couldn't read one of this game's shaders."
    }
   ],
   "min_build": 313,
   "say": "The game stopped on a shader that Wine's own shader compiler can't read (an \"E5000\" type error). Some games run on Microsoft's DirectX shader files instead. This is a test: in Settings > Runtimes > DirectX extras (per game), tap Download and install once, apply the line below, and start the game again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "unreal-vcrt-arm64-newer",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Microsoft Visual C\\+\\+ 2015-2022 Redistributable \\(arm64\\)"
   ],
   "none": [
    "MADEIRA_VCRT_ARM64_KEY ?= ?14\\.(?:4[5-9]|[5-9]\\d)",
    "\\[vcrt-arm64\\][^\\n]*Version 14\\.5"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_VCRT_ARM64_KEY",
     "value": "14.51.36247",
     "plain": "Tells the game that a newer Visual C++ package (arm64) is installed."
    }
   ],
   "min_build": 0,
   "say": "The game's starter asked for a newer Microsoft Visual C++ package (arm64) and stopped there. Madeira already says that one is installed, but with an older version number than this game seems to want. The line below gives the newer number. It has not been tried on a device yet.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-ceg-service-died",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Steam could not prepare this game's executable for your account \\(code 55\\)",
    "ceg-job-result=55"
   ],
   "none": [
    "MADEIRA_DOCK_CEG_SERVICE_RESTART ?= ?1",
    "ceg-service-restarts="
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DOCK_CEG_SERVICE_RESTART",
     "value": "1",
     "plain": "Starts Steam's Windows service again when it stopped by itself."
    },
    {
     "key": "env.MADEIRA_DOCK_CEG_SCM_RESTART",
     "value": "1",
     "plain": "Starts a fresh Windows service manager when that wasn't enough."
    }
   ],
   "min_build": 229,
   "say": "Steam has to make a copy of this game's program for your account first, and the Windows service that does it didn't answer (code 55). The two lines below make Madeira start that service again when it stops. They have not been tried with this game.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-family-blocked",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "launch-client-error=45\\b"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Steam refused to start this game: its answer was \"parental control blocked\". The Steam Families settings on this account don't allow this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-other-session",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "launch-client-error=35\\b",
    "launch-session-gave-up=|account is playing in another session"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Steam says this account is already playing a game somewhere else, so it refused to start this one. Madeira waited for Steam to end that other game, but it didn't.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-signin-refused",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Steam did not finish signing in|Steam refused this account's saved sign-in",
    "session-connection-result=15\\b"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "Steam refused the saved sign-in of this account (\"access denied\"), so the game couldn't start. Signing in again gives Madeira a new one.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-no-connection",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Steam did not finish signing in",
    "session-connection-result=3\\b",
    "\\[dock-offline\\] [^\\n]*network=up"
   ],
   "none": [
    "address-map=\\[0x[0-9a-f]+,0x71[0-9a-f]{8}\\)"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Madeira couldn't reach Steam: Steam's answer was \"no connection\". Your internet was on, so the network may be blocking Steam, or Steam was down for a moment.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "steam-program-itself",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "own message box \\\"Steam - Fatal Error\\\": \\\"Failed to load steamui\\.dll",
    "\\[WineProc\\] Target exe: [^\\n]*[\\\\/][Ss]team\\.exe\\b"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "You started Steam's own Windows program, and it couldn't load its window. You don't need that program: Madeira signs in to Steam itself and starts Steam games from its library.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "halo-mcc-mod-wtsapi32-refused",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Loading library WTSAPI32\\.dll \\(which is needed by [^\\n]*mcc-win64-shipping\\.exe"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game couldn't start because its WTSAPI32.dll could not be loaded. The game does not come with that file: a mod puts one in the game's folder, and Madeira then takes it instead of its own.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "ff7-rebirth-dx12-2",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "own message box \\\"[^\\\"\\n]*\\\": \\\"DX12 is not supported on your system",
    "D3D12CreateDevice\\([^\\n]*feature level 0xc200"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "This game can't run in Madeira yet. It asks for the newest DirectX 12 level (12_2), and Madeira's DirectX 12 only goes up to 12_0. Your phone isn't at fault, and no setting changes this.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fixed-base-stack-wall",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[fixed-base-check\\] [^\\n]*can load only at [^\\n]*reaches the main thread's stack",
    "failed to create main module[^\\n]*status c0000018"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "This game can't run in Madeira yet. Its program is so large and fixed to one place in memory that it runs into a part iOS always keeps for the app. Opening Madeira again doesn't help, and no setting changes this.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "tabg-launcher-linux",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "TABG_Launcher\\.exe\\+0x[0-9a-f]+\\)[^\\n]*b864010000 ?\\| ?cd80"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "This game can't run in Madeira. Its launcher starts Easy Anti-Cheat, and on anything that isn't a normal Windows PC the launcher makes calls that only Linux answers. An iPhone or iPad doesn't, so it closes. No setting changes this.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "detroit-vulkan-driver",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "DetroitBecomeHuman\\.exe",
    "Your graphics card is not officially supported by Detroit|winevulkan\\.dll\\\" status=c0000135"
   ],
   "none": [
    "(?:^|[\\s#])vulkan ?= ?kosmickrisp"
   ],
   "lines": [
    {
     "key": "vulkan",
     "value": "kosmickrisp",
     "plain": "Uses the other Vulkan driver, which accepts this game's graphics."
    },
    {
     "key": "env.MADEIRA_KK_BG_COMPILE",
     "value": "1",
     "plain": "Prepares the graphics in the background, so the game doesn't have to wait for all of it."
    },
    {
     "key": "env.MADEIRA_VK_GPU_CARD",
     "value": "1",
     "plain": "Shows the game a PC graphics card, so its box may not come up."
    }
   ],
   "min_build": 191,
   "say": "This game draws only with Vulkan. Without a Vulkan driver it closes at the start, and with the usual one (MoltenVK) part of its graphics was refused in other runs. The lines below use the driver that got further in our tests. The first start can take hours, and nobody has reached the game itself yet.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "vulkan-off-game-says-so",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Unable to initialize Vulkan \\(vkCreateInstance failed\\)",
    "winevulkan\\.dll\\\" status=c0000135"
   ],
   "none": [
    "(?:^|[\\s#])vulkan ?= ?(?:moltenvk|kosmickrisp|metalvulkan)"
   ],
   "lines": [
    {
     "key": "vulkan",
     "value": "moltenvk",
     "plain": "Turns Vulkan on for this game."
    }
   ],
   "min_build": 0,
   "say": "The game draws only with Vulkan, and Vulkan is off in Madeira unless a game's settings turn it on. The game said so itself (\"Unable to initialize Vulkan\") and stopped. The line below turns it on. It has not been tried with this game, so another problem may come after it.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "singularity-physx-missing",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Singularity(?:™)?\\b",
    "\\[dll-missing\\][^\\n]*PhysXLoader\\.dll\\\" status=c0000135"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game needs an old NVIDIA part called PhysX and couldn't find it (PhysXLoader.dll), then closed. The game's own installer normally adds it. This may not be the only problem.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "zink-sampler-limit",
   "proof": "line",
   "when": [
    "slow",
    "wrong",
    "crashed",
    "stuck"
   ],
   "all": [
    "Too many (?:vertex|fragment) shader texture samplers"
   ],
   "none": [
    "MADEIRA_ZINK_SAMPLERS_32 ?= ?1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_ZINK_SAMPLERS_32",
     "value": "1",
     "plain": "Lets this OpenGL game use 32 textures in one shader instead of 16."
    }
   ],
   "min_build": 313,
   "say": "One of this game's OpenGL effects needs more textures than Madeira offers it, so the effect is never built and the game tries again on every frame. That can make it very slow. The line below raises the limit. It hasn't been tested on a device yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d-buffers-remade",
   "proof": "line",
   "when": [
    "slow",
    "stuck"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_DXMT_DYN_RESERVE = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_DXMT_DYN_RESERVE=1",
    "\\[madeira-env\\] game MADEIRA_DXMT_DYN_RESERVE=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DXMT_DYN_RESERVE",
     "value": "1",
     "plain": "Keeps up to 48 MB more finished graphics buffers for reuse instead of making new ones."
    }
   ],
   "min_build": 314,
   "say": "The game throws away and remakes thousands of small graphics buffers every second, which costs speed. The line below keeps more of them for reuse. It uses up to 48 MB more memory and has not been tried with this game.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "webview2-cannot-load",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "OutputDebugString[AW]: \"WebView2: CoreWebView2Environment failed when trying to LoadLibrary"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_WEB_WINDOW=1",
    "\\[madeira-env\\] game MADEIRA_WEB_WINDOW=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_WEB_WINDOW",
     "value": "1",
     "plain": "Shows the program's web pages with the web view built into iOS, because Microsoft's can't load here."
    }
   ],
   "min_build": 313,
   "say": "This program shows web pages with Microsoft Edge WebView2, which can't load on an iPhone or iPad. The line below shows them with the web view built into iOS instead. It has not been tested on a device yet, so this may not be the only problem.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "d3d-small-buffers",
   "proof": "line",
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_DXMT_SMALL_BUFFERS = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_DXMT_SMALL_BUFFERS=1",
    "\\[madeira-env\\] game MADEIRA_DXMT_SMALL_BUFFERS=1"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_DXMT_SMALL_BUFFERS",
     "value": "1",
     "plain": "Gives each small graphics buffer only the memory it uses."
    }
   ],
   "min_build": 314,
   "say": "The game holds more than 96 MB of small graphics buffers, and most of that room is empty. The line below gives each one only what it uses, so the game needs less memory. It has not been tried with this game.",
   "evidence": [
    "3 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "blackops2-language-not-in-copy",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "No languages available because no localized assets were found|Could not load default asset 'fonts/720/consolefont'"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game stopped at its start because its language files are missing. Steam does not give every copy every language: some copies include only the languages of the country they were sold in. Pick a language your copy includes and download again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "state-of-decay-2-small-swap",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "Game in this report: State of Decay 2",
    "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira \\| mem-split: donor \\d+/\\d+ MB \\(\\d+ guarded\\), swap file [1-9]\\d* MB"
   ],
   "none": [
    "MADEIRA_SWAP_MIN_KB ?= ?\\d"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_SWAP_MIN_KB",
     "value": "64",
     "plain": "Lets the swap file take small 64 KB blocks too. This game keeps much of its data in small blocks."
    }
   ],
   "min_build": 0,
   "say": "State of Decay 2 used up the iPhone's memory while the world was loading, and iOS most likely closed Madeira. The swap file was on, but it skipped the game's small memory blocks. The line below lets it take those too. It has not been tested in this game yet, and loading may take longer. Apply it, then press Play again.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "state-of-decay-2-sign-in",
   "proof": "line",
   "when": [
    "stuck",
    "crashed"
   ],
   "all": [
    "Game in this report: State of Decay 2",
    "^Program(?:s started)?: [^\\n]*UnrealCEFSubProcess\\.exe",
    "(?:Madeira build|Build): Madeira 0\\.3\\."
   ],
   "none": [
    "SPOP check: Xal",
    "XAL failed to sign in",
    "iOS memory warning"
   ],
   "lines": [],
   "min_build": 0,
   "say": "If State of Decay 2 stops at the Microsoft sign-in, use the Microsoft Authenticator app. A player on Madeira 0.3.13 got past the sign-in that way. Madeira may ask for the sign-in again at every start for now.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "less-memory-inside-app",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "(?:Device: iPhone\\d+,\\d+, iOS Version 2[7-9]\\.[^\\n]*, 11\\d{3} MB RAM|\\[device\\] model=iPhone\\d+,\\d+ [^\\n]*Version 2[7-9]\\.[^\\n]* ram=11\\d{3}MB)",
    "\\[device\\] launch: [^\\n]*512GB available=(?:5[5-9]\\d\\d|60\\d\\d|61[0-4]\\d)MB",
    "(?:iOS memory warning #\\d+: \\d+ MB in use|how=ios-memory)"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "iOS gave this copy of Madeira about 6 GB of memory. Your iPhone model usually gives Madeira 8 GB. In the logs we have from iPhones with 12 GB on iOS 27, the copies with 6 GB ran inside another app. A player who then installed Madeira on its own got 8 GB, and State of Decay 2 reached gameplay.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "code-memory-idle",
   "proof": "line",
   "when": [
    "crashed",
    "killed"
   ],
   "all": [
    "\\[off-fix\\] [^\\n]*\\(env\\.MADEIRA_POOL_ROOM = "
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_POOL_ROOM=[12]",
    "\\[madeira-env\\] game MADEIRA_POOL_ROOM=[12]"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_POOL_ROOM",
     "value": "1",
     "plain": "Gives code memory that nothing uses back to iOS until it is needed."
    }
   ],
   "min_build": 317,
   "say": "The game was close to the memory iOS allows while part of Madeira's own code memory stood unused, and that part counts too. The line below gives it back until it is needed. It has not been tried with this game.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "ea-installer-apc-dropped",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "\\[apc-requeue\\] #\\d+ async I/O APC status=\\w+ for busy thread \\w+ -> dropped, no waiting thread",
    "[Ee][Aa][Aa]pp[Ii]nstaller|INST-14-1603|JunoInitializeSession"
   ],
   "none": [
    "\\[apc-requeue\\] keep-inproc on"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_APC_KEEP_INPROC",
     "value": "1",
     "plain": "Keeps a finished pipe read for the installer's helper program instead of dropping it."
    }
   ],
   "min_build": 317,
   "say": "The EA installer's helper program lost an answer it was waiting for, right before the installer stopped. The line below keeps that answer. It is not proven on a device.",
   "evidence": [
    "2 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fallout76-exe-window",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Fallout ?76|Fallout76\\.exe",
    "Unhandled page fault on execute access to [0-9A-Fa-f]{10,16}"
   ],
   "none": [
    "\\[exe-window\\] widened",
    "Project76_GamePass\\.exe"
   ],
   "lines": [
    {
     "key": "exe-window-mb",
     "value": "176",
     "plain": "Gives the game's program file more room at its fixed address."
    }
   ],
   "min_build": 319,
   "say": "Fallout 76 stopped because part of its program file had no room at the address it needs. The line below gives it more room. It is something to try: it comes from reading Madeira's code and has not been run on a device. From Madeira 0.3.22 on, Madeira does this by itself for the Steam copy (Fallout76.exe).",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fallout76-xbox-exe-window",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Project76_GamePass\\.exe",
    "\\[alloc-fail\\] ml814 #1 status=c0000018 hint=0x14869d000"
   ],
   "none": [
    "\\[exe-window\\] widened"
   ],
   "lines": [
    {
     "key": "exe-window-mb",
     "value": "176",
     "plain": "Gives the game's program file more room at its fixed address."
    }
   ],
   "min_build": 319,
   "say": "Fallout 76 from the Xbox app stopped because part of its program file had no room at the address it needs. The line below gives it more room. It is something to try: it has not been run on a device. This copy also has a second stop (a \"privileged instruction\" error) that this line does not cure and that is still being worked on.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "fallout76-xbox-privileged",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Project76_GamePass\\.exe",
    "[Pp]rivileged instruction at address 0*1420[Ee]12[Aa]6",
    "\\[exe-window\\] widened"
   ],
   "lines": [],
   "min_build": 0,
   "say": "Fallout 76 from the Xbox app stops with a \"privileged instruction\" error. Its program file already has the room it needs, so this is a second problem. It is known and has no fix yet; it is still being worked on."
  },
  {
   "id": "paradox-launcher-own-program",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Failed to install Paradox Launcher|exec: \\\\*\"msiexec\\\\*\": executable file not found in %PATH%",
    "dowser\\.exe"
   ],
   "none": [
    "Game in this report: Cities: Skylines",
    "Game in this report: Crusader Kings III"
   ],
   "lines": [],
   "min_build": 0,
   "say": "What stopped is Paradox's launcher, not the game: it tries to install itself first, and that can't work here. Start the game's own program instead. Other players got into Prison Architect, Hearts of Iron IV and Crusader Kings III this way.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "avx-required-box",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "does not support AVX instruction|CPU needs to support AVX"
   ],
   "none": [
    "\"avx\\\\*\"? ?: ?true",
    "\\[(?:game-cfg|madeira-env)\\][^\\n]*MADEIRA_FEX_AVX ?= ?[12](?![0-9])"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FEX_AVX",
     "value": "1",
     "plain": "Tells the game that the processor has AVX."
    }
   ],
   "min_build": 209,
   "say": "The game asks for a processor with AVX before it starts, and Madeira leaves AVX off unless a game needs it. The line below turns it on for this game. It has not been tested on a device for this game yet.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "enshrouded-kosmickrisp",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Enshrouded",
    "No compatible graphics device found|Graphics_DriverTooOld|Graphics_NoCompatibleDeviceFound"
   ],
   "none": [
    "MADEIRA_VULKAN_LIBRARY=[^\\n]*[Kk]osmic"
   ],
   "lines": [
    {
     "key": "vulkan",
     "value": "kosmickrisp",
     "plain": "Uses the other Vulkan driver, which has what this game asks for."
    },
    {
     "key": "vram-mb",
     "value": "4096",
     "plain": "Leaves more memory for preparing the graphics."
    },
    {
     "key": "swap-mb",
     "value": "4096",
     "plain": "Gives the game a 4 GB swap file."
    },
    {
     "key": "swap-mode",
     "value": "2",
     "plain": "Uses the swap file."
    }
   ],
   "min_build": 234,
   "say": "Enshrouded draws only with Vulkan, and the driver in use (MoltenVK) lacks something it needs, so it closes with this box. With the lines below another iPad reached the game's menu. It may stop again after a few minutes.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "source-vulkan-argument",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "was started with [^\\n]*[ \"]-vulkan",
    "DXVK_D3D9\\.DLL|shaderapivk\\.dll|vulkan-1\\.dll"
   ],
   "none": [],
   "lines": [],
   "min_build": 0,
   "say": "The game was started with -vulkan, which makes it load a Vulkan version of its graphics that can't start here. Without it the game uses Direct3D 9, which works: other runs of Portal 2 played that way.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "rocket-league-swap-floor",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "Game in this report: Rocket ?League",
    "\\[swap\\] coverage=broad min=8192KB",
    "\\[swap-late\\] moved \\d+ MB"
   ],
   "none": [],
   "lines": [
    {
     "key": "swap-min-mb",
     "value": "4",
     "plain": "Lets blocks of 4 MB and more move to storage, not only those of 8 MB."
    }
   ],
   "min_build": 235,
   "say": "Rocket League used up the device's memory, so iOS closed Madeira. An earlier setting of ours kept the game's middle-sized memory blocks, almost 3 GB of them, out of the swap file. The line below lets them in. It has not been tested on a device together with the game's newer loading setting.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "engine-picked-not-automatic",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "^Engine in this run: (Wine Linux|Wine iOS), picked by the player\\. Automatic uses (?!\\1)"
   ],
   "none": [
    "^Engine in this run: Wine Linux, .*Easy Anti-Cheat files: yes"
   ],
   "not_for": [
    "rocket league"
   ],
   "lines": [],
   "min_build": 0,
   "say": "This run was on an engine you picked yourself, not the one Automatic uses for this game, and that may be why it didn't work. If you didn't mean to do that, set Engine back to Automatic. Your log was sent to the team anyway, in case you meant to try this.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  },
  {
   "id": "engine-picked-anticheat",
   "proof": "line",
   "when": [
    "crashed",
    "killed",
    "stuck"
   ],
   "all": [
    "^Engine in this run: Wine Linux, picked by the player\\. Automatic uses Wine iOS .*Easy Anti-Cheat files: yes"
   ],
   "not_for": [
    "rocket league"
   ],
   "lines": [],
   "min_build": 0,
   "say": "This run was on Wine Linux, which you picked yourself. Automatic uses Wine iOS for this game. The game has Easy Anti-Cheat, which Wine iOS can't run, so going back to Automatic may not get it in either. Your log was sent to the team anyway, in case you meant to try this.",
   "evidence": [
    "1 log proof(s) on file in the team's rule table"
   ]
  }
 ]
}
"""##
    // END log-rules.json

    /// One rule as Get Help's table (fixbook/log-rules.json) writes it. Only the fields auto-fix uses.
    struct LogRule: Decodable {
        var id: String
        var proof: String?
        var when: [String]?
        var all: [String]
        var none: [String]?
        var not_for: [String]?
        var lines: [Line]
        /// First build (its last number, 212 = 0.2.212) that reads every switch in `lines`; 0 = any; null = in no build yet.
        var min_build: Int?
        var say: String?
        var reason: String?
        var evidence: [String]?
    }
    private struct LogRuleTable: Decodable { var rules: [LogRule] }

    /// Get Help's log rules as auto-tune rules. Left out (with why): a fix in no build yet (min_build null), a rule
    /// only for endings auto-tune does not see ("stuck"), an id the built-in table has, and anything `validated` refuses.
    /// "stuck" is dropped from `when`; the card's reason is the first sentence of Get Help's plain `say`.
    static func logRules(from data: Data, taken: Set<String>) -> Loaded {
        guard let table = try? JSONDecoder().decode(LogRuleTable.self, from: data) else {
            return Loaded(rules: [], refused: ["the log-rules table is not valid JSON"])
        }
        var converted: [Rule] = [], refused: [String] = []
        for r in table.rules {
            guard let minBuild = r.min_build else { refused.append("\(r.id): its fix is in no build yet"); continue }
            let when = (r.when ?? ["crashed"]).filter(endingNames.contains)
            guard !when.isEmpty else { refused.append("\(r.id): only for endings auto-tune does not see"); continue }
            converted.append(Rule(id: r.id, when: when, all: r.all, none: r.none, lines: r.lines,
                                  fromBuild: minBuild > 0 ? "0.2.\(minBuild)" : nil, untilBuild: nil,
                                  reason: firstSentence(r.say) ?? r.reason ?? "",
                                  evidence: r.evidence ?? [], auto: nil, proof: r.proof ?? "line",
                                  notFor: r.not_for))
        }
        return validated(converted, taken: taken, refused: refused)
    }

    /// "A. B." -> "A."; nil for nil or empty.
    static func firstSentence(_ text: String?) -> String? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        if let r = t.range(of: ". ") { return String(t[..<r.lowerBound]) + "." }
        return t
    }

    // MARK: Builds

    /// The build number in a label or a rule's bound: N of "0.2.N", else the number after the version, as in
    /// "Madeira 0.3.0 (233)", or "build 233"; nil without one. The version's name is never compared.
    static func buildNumber(_ text: String) -> Int? {
        for pattern in [#"\b0\.2\.[1-9]\d{0,4}\b"#, #"\(\d{1,5}\)"#, #"(?i)\bbuild \d{1,5}\b"#] {
            guard let r = text.range(of: pattern, options: .regularExpression) else { continue }
            let digits = text[r].reversed().drop { !$0.isNumber }.prefix { $0.isNumber }
            return Int(String(digits.reversed()))
        }
        return nil
    }

    /// The build label with its number: "Madeira 0.3.0 · 12-24 05:00" -> "Madeira 0.3.0 (233) · 12-24 05:00".
    /// A label that already carries its number, as "0.2.233" does, stays as it is.
    static func numbered(_ label: String, build: String) -> String {
        guard buildNumber(label) == nil, Int(build) != nil else { return label }
        guard let r = label.range(of: #"\d+\.\d+(\.\d+)?"#, options: .regularExpression) else { return "\(label) (\(build))" }
        return label.replacingCharacters(in: r, with: "\(label[r]) (\(build))")
    }

    /// Whether the rule is for this build. A rule with bounds is skipped when the build is unknown.
    static func fits(_ rule: Rule, build current: String) -> Bool {
        guard rule.fromBuild != nil || rule.untilBuild != nil else { return true }
        guard let now = buildNumber(current) else { return false }
        if let f = rule.fromBuild.flatMap(buildNumber), now < f { return false }
        if let u = rule.untilBuild.flatMap(buildNumber), u < now { return false }
        return true
    }

    // MARK: Scanning a run's log

    /// (auto-fix-not-loaded) Wine's line for a program whose one load address is taken (STATUS_CONFLICTING_ADDRESSES).
    static let notLoadedLine = #"failed to create main module for .* status c0000018"#

    /// Which of the rules' patterns showed up in one run's log. Feed it line by line.
    struct Scan {
        private let patterns: [String]
        private let compiled: [NSRegularExpression]
        /// (auto-fix-fast-scan) Which patterns a line can match at all; nil = try every pattern on every line, as before.
        private let finder: WordFinder?
        private(set) var hit: Set<String> = []
        /// (auto-fix-try) The first line that matched each pattern, shortened, for the log line that says why.
        private(set) var sample: [String: String] = [:]
        private(set) var lines = 0

        init(rules: [Rule], fast: Bool = true) {
            var unique: [String] = []
            for rule in rules { for p in rule.all + (rule.none ?? []) where !unique.contains(p) { unique.append(p) } }
            var kept: [String] = [], compiled: [NSRegularExpression] = []
            // (auto-fix-not-loaded) read with the rules' own patterns, for the verdict.
            if !unique.contains(AutoTuneCore.notLoadedLine) { unique.append(AutoTuneCore.notLoadedLine) }
            for p in unique { if let rx = try? NSRegularExpression(pattern: p) { kept.append(p); compiled.append(rx) } }
            patterns = kept; self.compiled = compiled
            finder = fast ? WordFinder(kept.map(AutoTuneCore.neededWords)) : nil
        }

        mutating func feed(_ line: some StringProtocol) {
            lines += 1
            guard hit.count < patterns.count else { return }
            let s = String(line)
            if let finder {   // (auto-fix-fast-scan)
                let tries = finder.candidates(in: s).filter { !hit.contains(patterns[$0]) }
                if tries.isEmpty { return }
                let range = NSRange(s.startIndex..., in: s)
                for i in tries where compiled[i].firstMatch(in: s, options: [], range: range) != nil {
                    hit.insert(patterns[i])
                    sample[patterns[i]] = String(s.prefix(160))
                }
                return
            }
            let range = NSRange(s.startIndex..., in: s)
            for (i, rx) in compiled.enumerated() where !hit.contains(patterns[i]) {
                if rx.firstMatch(in: s, options: [], range: range) != nil {
                    hit.insert(patterns[i])
                    sample[patterns[i]] = String(s.prefix(160))
                }
            }
        }

        /// (auto-fix-try) The log line that shows the rule's sign (its last pattern: the most telling one is written last or alone).
        func line(for rule: Rule) -> String? { rule.all.reversed().compactMap { sample[$0] }.first }

        /// Every `all` line seen and no `none` line.
        func shows(_ rule: Rule) -> Bool {
            rule.all.allSatisfy(hit.contains) && !(rule.none ?? []).contains(where: hit.contains)
        }

        /// (auto-fix-not-loaded) The game's program could not be loaded: its one address was taken in this app run.
        var notLoaded: Bool { hit.contains(AutoTuneCore.notLoadedLine) }

        /// The rule's sign: every `all` line seen (whatever `none` says). The verdict asks this.
        /// (worked-settings) Such a rule has no sign in the log, only a game and a phone: the next run alone judges it.
        func showsSign(_ rule: Rule) -> Bool { rule.players == nil && rule.all.allSatisfy(hit.contains) }
    }

    // MARK: (auto-fix-fast-scan) Which patterns are worth trying on a line

    /// Plain texts of which a line must hold at least one before `pattern` can match it (letter case counts).
    /// Worked out from the pattern itself, so a new rule needs nothing extra. nil = not sure: try it on every line.
    static func neededWords(_ pattern: String) -> [String]? {
        // Anything rare or that changes how the rest is read (flags, \Q..\E, \x, \u, \p, back-references, atomic groups): not sure.
        var chars = Array(pattern.unicodeScalars)[...]
        guard let words = needed(&chars, depth: 0), chars.isEmpty else { return nil }
        return words
    }

    /// One group's (or the whole pattern's) alternatives, up to its ")" or the end.
    private static func needed(_ c: inout ArraySlice<Unicode.Scalar>, depth: Int) -> [String]? {
        var all: [String] = [], sure = true       // over the alternatives: a line needs a word of any one of them
        var best: [String]?                       // the most telling set in this alternative
        var run = String.UnicodeScalarView()      // plain text collected so far
        func offer(_ words: [String]) {
            func least(_ w: [String]) -> Int { w.map(\.utf8.count).min() ?? 0 }
            if !words.isEmpty, least(words) >= 3, least(words) > least(best ?? []) { best = words }
        }
        func endRun() { if !run.isEmpty { offer([String(run)]); run = .init() } }
        func endAlternative() {
            endRun()
            if let best { all += best } else { sure = false }
            best = nil
        }
        /// Reads a quantifier: nil = none, else whether at least one is required.
        func quantifier(_ c: inout ArraySlice<Unicode.Scalar>) -> Bool? {
            guard let q = c.first else { return nil }
            var must: Bool
            switch q {
            case "?", "*": must = false; c.removeFirst()
            case "+": must = true; c.removeFirst()
            case "{":
                guard let end = c.firstIndex(of: "}") else { return false }
                let low = c[c.index(after: c.startIndex)..<end].prefix { $0 != "," }
                must = (Int(String(String.UnicodeScalarView(low))) ?? 0) > 0
                c = c[c.index(after: end)...]
            default: return nil
            }
            if c.first == "?" || c.first == "+" { c.removeFirst() }   // lazy or possessive
            return must
        }
        while let ch = c.first {
            c.removeFirst()
            var literal: Unicode.Scalar?
            switch ch {
            case ")":
                if depth == 0 { return nil }
                endAlternative()
                return sure ? all : []             // [] = read to the end, but nothing is needed
            case "|":
                endAlternative(); continue
            case "(":
                endRun()
                var look = false
                if c.first == "?" {
                    c.removeFirst()
                    guard let kind = c.popFirst() else { return nil }
                    switch kind {
                    case ":": break
                    case "=", "!": look = true
                    case "<":
                        guard let next = c.first, next == "=" || next == "!" else { return nil }
                        c.removeFirst(); look = true
                    default: return nil
                    }
                }
                guard let inner = needed(&c, depth: depth + 1) else { return nil }
                let must = quantifier(&c) ?? true
                if must, !look { offer(inner) }
                continue
            case "[":
                endRun()
                if c.first == "^" { c.removeFirst() }
                if c.first == "]" { return nil }
                var closed = false
                while let x = c.popFirst() {
                    if x == "\\" { _ = c.popFirst() } else if x == "[" || x == "&" { return nil } else if x == "]" { closed = true; break }
                }
                if !closed { return nil }
                _ = quantifier(&c)
                continue
            case ".":
                endRun(); _ = quantifier(&c); continue
            case "^", "$":
                endRun(); continue
            case "\\":
                guard let e = c.popFirst() else { return nil }
                if "dDwWsStrnf".unicodeScalars.contains(e) { endRun(); _ = quantifier(&c); continue }
                if e == "b" || e == "B" { endRun(); continue }
                if e.properties.isAlphabetic || ("0"..."9").contains(e) { return nil }
                literal = e
            default: literal = ch
            }
            guard let literal else { return nil }
            switch quantifier(&c) {
            case nil: run.append(literal)
            case true?: run.append(literal); endRun()
            case false?: endRun()
            }
        }
        if depth > 0 { return nil }
        endAlternative()
        return sure ? all : nil
    }

    /// Finds every needed word in one walk over a line, however many patterns there are (Aho-Corasick on bytes).
    struct WordFinder {
        /// Patterns without a needed word: on every line.
        private let always: [Int]
        private let classOf: [Int]        // byte -> column (0 = in no word)
        private let width: Int
        private var next: [Int32]         // state * width + column -> state
        private var ends: [[Int]]         // state -> patterns whose word ends here
        /// A longer word is cut: its first bytes are just as needed, and the table stays small.
        private static let longest = 12

        init(_ needed: [[String]?]) {
            always = needed.indices.filter { needed[$0] == nil }
            var columns = [Int](repeating: 0, count: 256), count = 1
            let words = needed.enumerated().flatMap { i, w in (w ?? []).map { (i, Array($0.utf8.prefix(Self.longest))) } }
            for (_, w) in words { for b in w where columns[Int(b)] == 0 { columns[Int(b)] = count; count += 1 } }
            classOf = columns; width = count
            next = [Int32](repeating: -1, count: count); ends = [[]]
            for (i, w) in words {
                var at = 0
                for b in w {
                    let slot = at * count + columns[Int(b)]
                    if next[slot] < 0 {
                        next[slot] = Int32(ends.count)
                        ends.append([]); next += [Int32](repeating: -1, count: count)
                    }
                    at = Int(next[slot])
                }
                if !ends[at].contains(i) { ends[at].append(i) }
            }
            // Where a word breaks off, go on with the longest start of another word (breadth first).
            var fail = [Int](repeating: 0, count: ends.count), queue: [Int] = []
            for k in 0..<count { if next[k] < 0 { next[k] = 0 } else { queue.append(Int(next[k])) } }
            var q = 0
            while q < queue.count {
                let at = queue[q]; q += 1
                for i in ends[fail[at]] where !ends[at].contains(i) { ends[at].append(i) }
                for k in 0..<count {
                    let to = Int(next[at * count + k]), other = next[fail[at] * count + k]
                    if to < 0 { next[at * count + k] = other } else { fail[to] = Int(other); queue.append(to) }
                }
            }
        }

        /// The patterns this line could match, in table order.
        func candidates(in line: String) -> [Int] {
            var found = Set<Int>(), at = 0
            for b in line.utf8 {
                at = Int(next[at * width + classOf[Int(b)]])
                if !ends[at].isEmpty { found.formUnion(ends[at]) }
            }
            return found.isEmpty ? always : (found.union(always)).sorted()
        }
    }

    /// The most a scan reads: the last 4 MB of the run.
    static let scanCap = 4 << 20
    /// And, for a run longer than that, its first 256 KB.
    static let headCap = 256 << 10

    /// Reads the run's part of a log: from `offset` to the end, only the last `cap` bytes of it.
    /// A first line cut by the cap is skipped. An offset past the end (another file) reads the last `cap` bytes.
    static func scan(fileAt url: URL, from offset: UInt64, rules: [Rule], cap: Int = scanCap, fast: Bool = true) -> Scan? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        // An offset past the end belongs to another file (the log rotated again): read nothing.
        guard offset <= end else { return nil }
        let runStart = offset
        var start = offset
        var cut = false
        if end - start > UInt64(cap) {
            start = end - UInt64(cap)
            // Cut inside a line, unless the byte before the cut ends one.
            if (try? handle.seek(toOffset: start - 1)) != nil, let before = try? handle.read(upToCount: 1) { cut = before.first != 0x0A }
            else { cut = true }
        }
        var scan = Scan(rules: rules, fast: fast)
        if start == end { return scan }   // nothing written since the run began
        // A long run: its first 256 KB too, where the start-up lines are (for example MADEIRA_FEX_AVX=1),
        // up to its last whole line and never past where the tail begins.
        if start > runStart, (try? handle.seek(toOffset: runStart)) != nil,
           let head = try? handle.read(upToCount: Int(min(UInt64(headCap), start - runStart))),
           let lastNL = head.lastIndex(of: 0x0A) {
            for raw in head[..<lastNL].split(separator: 0x0A) {
                var line = String(decoding: raw, as: UTF8.self)
                if line.hasSuffix("\r") { line.removeLast() }
                if !line.isEmpty { scan.feed(line) }
            }
        }
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.read(upToCount: Int(end - start)) else { return nil }
        var first = true
        for raw in data.split(separator: 0x0A, omittingEmptySubsequences: false) {
            defer { first = false }
            if first && cut { continue }
            var line = String(decoding: raw, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty { continue }
            scan.feed(line)
        }
        return scan
    }

    // MARK: Settings that worked on the same game and phone (worked-settings, Dec 25)

    /// One game on one kind of phone (same chip, same memory), the lines it got a picture with, and for how many players.
    /// No player, report or log.
    struct Worked: Codable, Equatable {
        var game: String               // `gameKey` of its title
        var players: Int
        var gb: Int                    // `memoryClass`
        var devices: [String]          // the models with that chip: "iPhone17,1", "iPhone17,2"
        var min_build: Int             // the oldest build it worked on
        var lines: [String: String]
    }
    struct WorkedFile: Codable, Equatable { var format: Int; var kind: String; var made: String; var entries: [Worked] }

    /// The table as it was when this build was made; the Get Help server has the newest one (RemoteWorked, RemoteRecs.swift).
    /// Made by tools/game-phone/worked.py (project files) from the players' runs; never edit by hand.
    /// It leaves out what the build sets by itself, launch arguments, DLL overrides and paths.
    // BEGIN worked-settings
    static let workedJSON = #"""
{"format": 1, "kind": "worked", "made": "2026-12-28T18:53:14Z", "entries": [
  {"game": "repo", "players": 3, "gb": 12, "devices": ["iPhone19,2", "iPhone19,3", "iPhone19,4", "iPhone19,7", "iPad19,1", "iPad19,2"], "min_build": 306, "lines": {"env.MADEIRA_MZ_VIEW_CHECK": "1"}},
  {"game": "valheim", "players": 3, "gb": 12, "devices": ["iPhone18,1", "iPhone18,2", "iPhone18,4"], "min_build": 304, "lines": {"env.MADEIRA_MZ_VIEW_CHECK": "1"}},
  {"game": "dragonballsparkingzero", "players": 2, "gb": 12, "devices": ["iPhone19,2", "iPhone19,3", "iPhone19,4", "iPhone19,7", "iPad19,1", "iPad19,2"], "min_build": 313, "lines": {"env.MADEIRA_OPTIN_DLLS": "dxva2", "typed-view-align": "4", "typed-view-shadow": "1"}},
  {"game": "halothemasterchiefcollection", "players": 2, "gb": 12, "devices": ["iPhone19,2", "iPhone19,3", "iPhone19,4", "iPhone19,7", "iPad19,1", "iPad19,2"], "min_build": 306, "lines": {"pool-low": "1"}},
  {"game": "repo", "players": 2, "gb": 6, "devices": ["iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5", "iPad15,7", "iPad15,8"], "min_build": 323, "lines": {"env.MADEIRA_MZ_VIEW_CHECK": "1"}},
  {"game": "repo", "players": 2, "gb": 8, "devices": ["iPhone17,1", "iPhone17,2"], "min_build": 313, "lines": {"env.MADEIRA_MZ_VIEW_CHECK": "1"}},
  {"game": "sekiro", "players": 2, "gb": 8, "devices": ["iPad16,3", "iPad16,4", "iPad16,5", "iPad16,6", "iPad16,11"], "min_build": 306, "lines": {"env.MADEIRA_CTX_CPU_AREA": "2", "env.MADEIRA_FREE_DELAY_MS": "2000", "env.MADEIRA_NLS_EXTRA": "1", "env.MADEIRA_WAIT_CHILDREN": "1"}},
  {"game": "sekiroshadowsdietwicegotyedition", "players": 2, "gb": 8, "devices": ["iPhone18,3", "iPhone18,5"], "min_build": 306, "lines": {"env.MADEIRA_CTX_CPU_AREA": "2", "env.MADEIRA_FREE_DELAY_MS": "2000", "env.MADEIRA_NLS_EXTRA": "1", "env.MADEIRA_WAIT_CHILDREN": "1"}},
  {"game": "spiderman", "players": 2, "gb": 8, "devices": ["iPhone17,3", "iPhone17,4", "iPhone17,5"], "min_build": 323, "lines": {"env.MADEIRA_CTX_CPU_AREA": "2", "env.MADEIRA_FREE_DELAY_MS": "2000", "env.MADEIRA_WAIT_CHILDREN": "1", "mip0-full": "1", "quiet-log": "1", "write-buffer-immediate": "1"}},
  {"game": "100orangejuice", "players": 1, "gb": 8, "devices": ["iPhone16,1", "iPhone16,2", "iPad16,1", "iPad16,2"], "min_build": 306, "lines": {"env.MADEIRA_WR_STRIP_NOEXEC": "1"}},
  {"game": "aminima", "players": 1, "gb": 8, "devices": ["iPad13,4", "iPad13,5", "iPad13,6", "iPad13,8", "iPad13,10", "iPad13,11", "iPad13,16", "iPad13,17"], "min_build": 323, "lines": {"env.MADEIRA_CTX_REFRESH_64": "1", "env.MADEIRA_GETCTX_X18": "1"}},
  {"game": "aplaguetaleinnocence", "players": 1, "gb": 6, "devices": ["iPhone14,2", "iPhone14,3", "iPhone14,7", "iPhone14,8", "iPad14,2"], "min_build": 313, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "astroneer", "players": 1, "gb": 6, "devices": ["iPhone13,3", "iPhone13,4", "iPad13,2", "iPad13,19"], "min_build": 323, "lines": {"env.MADEIRA_OPTIN_DLLS": "mfplay", "env.MADEIRA_POOL_ROOM": "1", "env.MADEIRA_WG_64BIT": "1", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "astroneer", "players": 1, "gb": 6, "devices": ["iPhone14,2", "iPhone14,3", "iPhone14,7", "iPhone14,8", "iPad14,2"], "min_build": 323, "lines": {"env.MADEIRA_OPTIN_DLLS": "mfplay", "env.MADEIRA_POOL_ROOM": "1", "env.MADEIRA_WG_64BIT": "1", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "boston", "players": 1, "gb": 12, "devices": ["iPhone19,2", "iPhone19,3", "iPhone19,4", "iPhone19,7", "iPad19,1", "iPad19,2"], "min_build": 313, "lines": {"env.MADEIRA_D3D12_DXBC_SLOTS": "1", "env.MADEIRA_D3D12_PLAIN_CUBE": "1", "env.MADEIRA_D3D12_ROOT_BUF_LEN": "1", "env.MADEIRA_OPTIN_DLLS": "mfplay", "env.MADEIRA_WG_64BIT": "1"}},
  {"game": "celestev20250207", "players": 1, "gb": 4, "devices": ["iPhone12,1", "iPhone12,3", "iPhone12,5", "iPhone12,8", "iPad12,1", "iPad12,2"], "min_build": 323, "lines": {"oversize-reserve": "1"}},
  {"game": "crashmycar", "players": 1, "gb": 8, "devices": ["iPhone16,1", "iPhone16,2", "iPad16,1", "iPad16,2"], "min_build": 323, "lines": {"vulkan": "kosmickrisp"}},
  {"game": "cuphead", "players": 1, "gb": 4, "devices": ["iPhone14,4", "iPhone14,5", "iPhone14,6", "iPad14,1", "iPad14,2"], "min_build": 313, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1", "swap-mb": "2048", "swap-mode": "2"}},
  {"game": "cupheadkryoto1", "players": 1, "gb": 6, "devices": ["iPhone14,2", "iPhone14,3", "iPhone14,7", "iPhone14,8", "iPad14,2"], "min_build": 330, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1"}},
  {"game": "dragnwashv20261113", "players": 1, "gb": 6, "devices": ["iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5", "iPad15,7", "iPad15,8"], "min_build": 330, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1"}},
  {"game": "driftlegends2", "players": 1, "gb": 6, "devices": ["iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5", "iPad15,7", "iPad15,8"], "min_build": 306, "lines": {"swap-mb": "8192", "swap-mode": "2"}},
  {"game": "eldenring", "players": 1, "gb": 8, "devices": ["iPhone18,3", "iPhone18,5"], "min_build": 304, "lines": {"swap-mb": "8192", "swap-mode": "2"}},
  {"game": "enterthegungeon", "players": 1, "gb": 4, "devices": ["iPhone13,1", "iPhone13,2", "iPad13,1", "iPad13,2", "iPad13,18", "iPad13,19"], "min_build": 304, "lines": {"pool": "512", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "fearstofathomwoodburygetaway", "players": 1, "gb": 8, "devices": ["iPhone16,1", "iPhone16,2", "iPad16,1", "iPad16,2"], "min_build": 330, "lines": {"oversize-reserve": "1", "swap-mb": "8192", "swap-mode": "2", "vulkan": "kosmickrisp"}},
  {"game": "fearstofathomwoodburygetaway", "players": 1, "gb": 8, "devices": ["iPhone17,1", "iPhone17,2"], "min_build": 236, "lines": {"swap-mb": "8192", "swap-mode": "2"}},
  {"game": "gamenight", "players": 1, "gb": 8, "devices": ["iPad14,3", "iPad14,4", "iPad14,5", "iPad14,6", "iPad14,8", "iPad14,9", "iPad14,10", "iPad14,11"], "min_build": 306, "lines": {"env.MADEIRA_VULKAN_OFF_ICD": "1"}},
  {"game": "ghostoftsushimadirectorscut", "players": 1, "gb": 12, "devices": ["iPhone19,2", "iPhone19,3", "iPhone19,4", "iPhone19,7", "iPad19,1", "iPad19,2"], "min_build": 323, "lines": {"dxil-tess": "0", "env.MADEIRA_CTX_CPU_AREA": "2", "env.MADEIRA_FREE_DELAY_MS": "2000", "env.MADEIRA_KMT_ADAPTER": "1", "env.MADEIRA_PAD_MODE": "hid", "env.MADEIRA_THREAD_STACK_SPILL": "1", "env.MADEIRA_WAIT_CHILDREN": "1", "ind-count": "6000", "sampler-reduction": "3", "swap-mb": "4096", "typed-view-align": "16", "typed-view-shadow": "1", "view-census": "1"}},
  {"game": "hifirush", "players": 1, "gb": 12, "devices": ["iPhone18,1", "iPhone18,2", "iPhone18,4"], "min_build": 306, "lines": {"env.MADEIRA_SELF_WRITE": "1", "env.MADEIRA_X64_HOOK_ZONE": "1"}},
  {"game": "hifirush", "players": 1, "gb": 16, "devices": ["iPad13,5", "iPad13,7", "iPad13,8", "iPad13,9", "iPad13,10", "iPad13,11"], "min_build": 306, "lines": {"env.MADEIRA_SELF_WRITE": "1", "env.MADEIRA_X64_HOOK_ZONE": "1"}},
  {"game": "johngleep", "players": 1, "gb": 12, "devices": ["iPhone19,2", "iPhone19,3", "iPhone19,4", "iPhone19,7", "iPad19,1", "iPad19,2"], "min_build": 236, "lines": {"env.MADEIRA_VULKAN_OFF_ICD": "1"}},
  {"game": "judgment", "players": 1, "gb": 12, "devices": ["iPhone19,2", "iPhone19,3", "iPhone19,4", "iPhone19,7", "iPad19,1", "iPad19,2"], "min_build": 323, "lines": {"env.MADEIRA_FEX_AVX": "1"}},
  {"game": "melvoridle2arunescapeadventure", "players": 1, "gb": 8, "devices": ["iPhone16,1", "iPhone16,2", "iPad16,1", "iPad16,2"], "min_build": 323, "lines": {"env.DOTNET_EnableWriteXorExecute": "0", "vulkan": "kosmickrisp"}},
  {"game": "melvoridle2arunescapeadventure", "players": 1, "gb": 12, "devices": ["iPhone19,2", "iPhone19,3", "iPhone19,4", "iPhone19,7", "iPad19,1", "iPad19,2"], "min_build": 313, "lines": {"env.MADEIRA_VULKAN_OFF_ICD": "1"}},
  {"game": "misidefull", "players": 1, "gb": 4, "devices": ["iPhone12,1", "iPhone12,3", "iPhone12,5", "iPhone12,8", "iPad12,1", "iPad12,2"], "min_build": 323, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1", "env.MADEIRA_POOL_ROOM": "1", "pool": "512", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "morphoreveriedemo", "players": 1, "gb": 8, "devices": ["iPhone17,1", "iPhone17,2"], "min_build": 330, "lines": {"env.MADEIRA_CTX_REFRESH_64": "1", "env.MADEIRA_GETCTX_X18": "1"}},
  {"game": "natsunoato", "players": 1, "gb": 6, "devices": ["iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5", "iPad15,7", "iPad15,8"], "min_build": 306, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "octopathtraveler", "players": 1, "gb": 6, "devices": ["iPhone14,2", "iPhone14,3", "iPhone14,7", "iPhone14,8", "iPad14,2"], "min_build": 313, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1", "env.MADEIRA_OPTIN_DLLS": "mfplay", "env.MADEIRA_WG_64BIT": "1", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "outlast", "players": 1, "gb": 8, "devices": ["iPad13,4", "iPad13,5", "iPad13,6", "iPad13,8", "iPad13,10", "iPad13,11", "iPad13,16", "iPad13,17"], "min_build": 306, "lines": {"env.MADEIRA_WAIT_CHILDREN": "1"}},
  {"game": "pathogenic", "players": 1, "gb": 8, "devices": ["iPad16,3", "iPad16,4", "iPad16,5", "iPad16,6", "iPad16,11"], "min_build": 236, "lines": {"env.MADEIRA_VULKAN_OFF_ICD": "1"}},
  {"game": "peeltheearthdemo", "players": 1, "gb": 8, "devices": ["iPhone17,1", "iPhone17,2"], "min_build": 306, "lines": {"env.MADEIRA_VULKAN_OFF_ICD": "1"}},
  {"game": "portal", "players": 1, "gb": 4, "devices": ["iPhone13,1", "iPhone13,2", "iPad13,1", "iPad13,2", "iPad13,18", "iPad13,19"], "min_build": 306, "lines": {"pool": "512", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "pukeygoddessshottrick", "players": 1, "gb": 6, "devices": ["iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5", "iPad15,7", "iPad15,8"], "min_build": 330, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1"}},
  {"game": "reanimal", "players": 1, "gb": 16, "devices": ["iPad13,5", "iPad13,7", "iPad13,8", "iPad13,9", "iPad13,10", "iPad13,11"], "min_build": 313, "lines": {"env.MADEIRA_D3D12_WAVESIZE_FIX": "1"}},
  {"game": "residentevil7biohazard", "players": 1, "gb": 6, "devices": ["iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5", "iPad15,7", "iPad15,8"], "min_build": 306, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1", "env.MADEIRA_WG_64BIT": "1", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "riskofrain2", "players": 1, "gb": 6, "devices": ["iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5", "iPad15,7", "iPad15,8"], "min_build": 304, "lines": {"swap-mb": "8192", "swap-mode": "2"}},
  {"game": "rysesonofrome", "players": 1, "gb": 12, "devices": ["iPhone19,2", "iPhone19,3", "iPhone19,4", "iPhone19,7", "iPad19,1", "iPad19,2"], "min_build": 319, "lines": {"env.MADEIRA_WOW_ALLOC_INSIDE": "1"}},
  {"game": "sektori", "players": 1, "gb": 8, "devices": ["iPhone17,3", "iPhone17,4", "iPhone17,5"], "min_build": 236, "lines": {"env.MADEIRA_SUSPEND_LOCK_SAFE": "1"}},
  {"game": "standardprocedures", "players": 1, "gb": 8, "devices": ["iPhone17,1", "iPhone17,2"], "min_build": 306, "lines": {"env.MADEIRA_VULKAN_OFF_ICD": "1"}},
  {"game": "swat4goldedition", "players": 1, "gb": 4, "devices": ["iPhone14,4", "iPhone14,5", "iPhone14,6", "iPad14,1", "iPad14,2"], "min_build": 319, "lines": {"env.MADEIRA_SYSTEM_MSVCRT": "1", "env.MADEIRA_WOW_ALLOC_INSIDE": "1"}},
  {"game": "taikonotatsujinrhythmfestival", "players": 1, "gb": 8, "devices": ["iPhone18,3", "iPhone18,5"], "min_build": 323, "lines": {"env.MADEIRA_WOW_ALLOC_INSIDE": "1"}},
  {"game": "terraria", "players": 1, "gb": 6, "devices": ["iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5", "iPad15,7", "iPad15,8"], "min_build": 306, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "unbeatable", "players": 1, "gb": 8, "devices": ["iPhone17,1", "iPhone17,2"], "min_build": 313, "lines": {"swap-mb": "8192", "swap-mode": "2", "vulkan": "kosmickrisp"}},
  {"game": "uncrashedfpvdronesimulator", "players": 1, "gb": 8, "devices": ["iPhone16,1", "iPhone16,2", "iPad16,1", "iPad16,2"], "min_build": 319, "lines": {"env.MADEIRA_DXMT_DYN_RESERVE": "1", "env.MADEIRA_DXMT_SMALL_BUFFERS": "1", "env.MADEIRA_OPTIN_DLLS": "mfplay", "env.MADEIRA_WG_64BIT": "1", "env.MADEIRA_WR_STRIP_NOEXEC": "1", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "universesandbox", "players": 1, "gb": 6, "devices": ["iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5", "iPad15,7", "iPad15,8"], "min_build": 236, "lines": {"swap-mb": "4096", "swap-mode": "2"}},
  {"game": "wheelworld", "players": 1, "gb": 8, "devices": ["iPhone17,1", "iPhone17,2"], "min_build": 330, "lines": {"env.MADEIRA_POOL_ROOM": "1", "swap-mb": "8192", "swap-mode": "2"}},
  {"game": "wolfensteintheoldblood", "players": 1, "gb": 12, "devices": ["iPhone18,1", "iPhone18,2", "iPhone18,4"], "min_build": 313, "lines": {"env.MESA_GL_VERSION_OVERRIDE": "4.1COMPAT"}},
  {"game": "wrestlingempirelegacy2", "players": 1, "gb": 4, "devices": ["iPhone14,4", "iPhone14,5", "iPhone14,6", "iPad14,1", "iPad14,2"], "min_build": 313, "lines": {"env.MADEIRA_DXMT_BC_ASTC": "1"}},
  {"game": "yokonohanashibuild239006762", "players": 1, "gb": 4, "devices": ["iPhone12,1", "iPhone12,3", "iPhone12,5", "iPhone12,8", "iPad12,1", "iPad12,2"], "min_build": 323, "lines": {"env.MADEIRA_D3D11_NO_VIDEO_DEVICE": "1", "env.MADEIRA_DXMT_BC_ASTC": "1", "env.MADEIRA_POOL_ROOM": "1", "env.MADEIRA_WG_64BIT": "1", "env.MADEIRA_WG_VIDEO_FORMAT": "argb32", "pool": "512", "swap-mb": "8192", "swap-mode": "2"}}
]}
"""#
    // END worked-settings

    /// A title's letters a-z and digits, lower case: "Metro 2033 Redux" = "metro2033redux". "" when it has none.
    static func gameKey(_ title: String) -> String {
        String(String.UnicodeScalarView(title.lowercased().unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) }))
    }

    /// The device's memory as it is sold, from what iOS reports: 7644 MB = 8. The same steps as tools/game-phone/gp_lib.py.
    static func memoryClass(ramMB: Int) -> Int { ramMB < 4500 ? 4 : ramMB < 6500 ? 6 : ramMB < 9000 ? 8 : ramMB < 13000 ? 12 : 16 }

    /// Fed to the scan after a run, so these rules are picked like every other one.
    static func workedLine(title: String) -> String { "[worked-settings] game \(gameKey(title))." }

    /// The entries of a table; nil when it is not one Madeira knows. One bad entry refuses the whole table.
    static func workedFile(from data: Data) -> WorkedFile? {
        guard data.count <= 500_000, let file = try? JSONDecoder().decode(WorkedFile.self, from: data), file.format == 1, file.kind == "worked",
              file.entries.count <= 500, file.entries.allSatisfy({ e in
                  !e.game.isEmpty && e.game == gameKey(e.game) && e.game.count <= 120 && e.players > 0 && e.min_build > 0
                      && !e.devices.isEmpty && !e.lines.isEmpty && e.lines.count <= 20
                      && e.lines.allSatisfy { key, value in
                          key.range(of: #"^[A-Za-z0-9._-]{1,80}$"#, options: .regularExpression) != nil
                              && value.range(of: #"^[A-Za-z0-9._,;+-]{1,40}$"#, options: .regularExpression) != nil
                      }
              }) else { return nil }
        return file
    }

    /// This phone's part of the table as rules, for the end of the rule table (every rule with a log line goes first).
    /// `phone`: what the card calls the device. `plain`: a config line's name for people.
    static func workedRules(_ file: WorkedFile, device: String, ramMB: Int, phone: String, taken: Set<String> = [], plain: (String) -> String? = { _ in nil }) -> Loaded {
        let gb = memoryClass(ramMB: ramMB)
        let rules = file.entries.filter { $0.gb == gb && $0.devices.contains(device) }.map { w in
            let lines = w.lines.sorted { $0.key < $1.key }
            let who = w.players == 1 ? "another player" : "\(w.players) other players"
            return Rule(id: "worked-\(w.game)", when: [Ending.crashed.rawValue, Ending.killed.rawValue],
                        all: ["^\\[worked-settings\\] game \(w.game)\\.$"], none: nil,
                        lines: lines.map { Line(key: $0.key, value: $0.value, plain: plain($0.key) ?? "Worked for \(who) with this game on the same chip and memory.") },
                        fromBuild: "(\(w.min_build))", untilBuild: nil,
                        reason: "This game stopped here, but it ran for \(who) with the same chip and memory as this \(phone), with: "
                            + lines.map { "\($0.key) = \($0.value)" }.joined(separator: "; ") + ".",
                        evidence: ["worked-settings: \(w.players) player(s), same game, chip and memory"], players: w.players)
        }
        return validated(rules, taken: taken)
    }

    // MARK: Choosing a rule

    /// The first rule (table order) for this run that is still worth a try: the ending fits, the log
    /// shows it, it is for this build, it was not tried for this game before, and none of its keys is
    /// set already, by the player or by Get Help.
    /// (auto-fix-log-rules) Also skipped: a rule for a game whose `title` holds a `notFor` word, and a rule whose
    /// every line (key and value) was in a rule this game tried already (two tables can hold the same fix).
    /// (auto-fix-try) And a rule whose every line is on already without a config line (`alreadyOn`: the game's own fixes).
    static func pick(_ rules: [Rule], scan: Scan, ending: Ending, build: String,
                     config: [String: String], getHelpKeys: Set<String>, tried: Set<String>, title: String = "",
                     alreadyOn: (String, String) -> Bool = { _, _ in false }) -> Rule? {
        let triedLines = Set(rules.filter { tried.contains($0.id) }.flatMap { $0.lines.map { $0.key + "=" + $0.value } })
        let game = title.lowercased()
        return rules.first { rule in
            rule.auto != true && rule.when.contains(ending.rawValue) && !tried.contains(rule.id) && fits(rule, build: build)
                && scan.shows(rule)
                && !rule.lines.contains { config[$0.key] != nil || getHelpKeys.contains($0.key) }
                && !(rule.notFor ?? []).contains { !$0.isEmpty && game.contains($0.lowercased()) }
                && !rule.lines.allSatisfy { triedLines.contains($0.key + "=" + $0.value) }
                && !rule.lines.allSatisfy { alreadyOn($0.key, $0.value) }
        }
    }

    // MARK: Per-game state and the verdict

    /// Beside the game's config (<hash>.auto-tune.json).
    struct State: Codable, Equatable {
        /// Found after a run, waiting for the player's "Try it next start" (the card, step 3).
        var offer: String?
        var offerAt: Date?
        /// Applied and waiting to be judged by the next run(s).
        var trial: Trial?
        /// Rules this game tried that came out again: never offered again for it.
        var tried: [String] = []
        /// Rules that stayed.
        var kept: [String] = []
        /// (auto-fix) The rule the last failed run fitted. A rule is offered when the next failed run fits it again
        /// ("died the same way twice"); a run that played clears it.
        var seen: String?
        /// (auto-fix-keep-further) Rules that came out and were written back once (AutoTune.retryOnce): never twice.
        var retried: [String] = []
        /// (auto-fix-try) How far the last failed run got; the trial that follows is measured against it.
        var last: Reach?

        struct Trial: Codable, Equatable {
            var rule: String
            var appliedAt: Date
            /// Runs since Apply too short to judge.
            var unclear: Int = 0
            /// (auto-fix-try) How far the game got before this fix; nil when not known.
            var before: Reach?

            init(rule: String, appliedAt: Date, unclear: Int = 0, before: Reach? = nil) {
                self.rule = rule; self.appliedAt = appliedAt; self.unclear = unclear; self.before = before
            }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                rule = try c.decode(String.self, forKey: .rule)
                appliedAt = try c.decode(Date.self, forKey: .appliedAt)
                unclear = try c.decodeIfPresent(Int.self, forKey: .unclear) ?? 0
                before = try? c.decodeIfPresent(Reach.self, forKey: .before)
            }
        }

        init() {}
        /// Missing fields (a file from an older or newer build) read as empty, so the tried list is never lost.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            offer = try? c.decodeIfPresent(String.self, forKey: .offer)
            offerAt = try? c.decodeIfPresent(Date.self, forKey: .offerAt)
            trial = try? c.decodeIfPresent(Trial.self, forKey: .trial)
            tried = (try? c.decodeIfPresent([String].self, forKey: .tried)) ?? []
            kept = (try? c.decodeIfPresent([String].self, forKey: .kept)) ?? []
            seen = try? c.decodeIfPresent(String.self, forKey: .seen)
            retried = (try? c.decodeIfPresent([String].self, forKey: .retried)) ?? []
            last = try? c.decodeIfPresent(Reach.self, forKey: .last)
        }
    }

    enum Verdict: Equatable {
        /// The game played and the sign is gone: the lines stay.
        case keep
        /// The lines come out again, and why.
        case takeOut(String)
        /// Not enough of a run to judge; ask the next one.
        case wait
    }

    /// A run that counts as "it played": a window showed and it ran this long.
    static let playedSeconds: Double = 60
    /// Short runs in a row before the trial ends without a clear result.
    static let unclearRuns = 3

    /// Judges a trial by the run that just ended (one that started after the Apply).
    /// (auto-fix-keep-further) `keepFurther`: for a rule Madeira applies by itself (`auto`), a run that stopped by
    /// itself still keeps the lines when the log was read, the rule's sign is gone from it and a window showed: the
    /// lines got the game past the wall they are for, and what stopped it now is another wall. Before, any stop took
    /// them out, the old wall came back at the next start, and the lines were never written again
    /// (SONIC X SHADOW GENERATIONS, build 221: 126 s and a window with the lines, 6 s and no window ever after).
    /// Without a window, or with no log read, nothing changes. Off (the default argument): as before.
    /// (auto-fix-try) `byReach`: for any rule, a run that stopped by itself keeps the lines when the rule's sign is gone
    /// and the game got further than before the fix (`Reach.further`). It never keeps them after Madeira itself closed.
    /// (auto-fix-not-loaded) `notLoaded`: a run in which the game's program was never loaded says nothing about the lines, so it
    /// counts as unclear (three in a row still end the trial). Alan Wake Remastered on 0.3.6 lost the line it needed that way.
    static func verdict(_ trial: State.Trial, rule: Rule?, ending: Ending, seconds: Double, windowShown: Bool, scan: Scan?,
                        keepFurther: Bool = false, byReach: Bool = false, notLoaded: Bool = false) -> Verdict {
        guard let rule else { return .takeOut("the rule is not in this build's table any more") }
        switch ending {
        case .crashed:
            if keepFurther, rule.auto == true, windowShown, let scan, !scan.showsSign(rule) { return .keep }
            if byReach, let before = trial.before, let scan, !scan.showsSign(rule),
               Reach(seconds: seconds, windowShown: windowShown).further(than: before) { return .keep }
            if notLoaded, let scan, scan.notLoaded, !scan.showsSign(rule), trial.unclear + 1 < unclearRuns { return .wait }
            return .takeOut("the game still stopped by itself")
        case .killed: return .takeOut("Madeira closed again while the game ran")
        case .played: break
        }
        if let scan, scan.showsSign(rule) { return .takeOut("the same log lines came back") }
        if windowShown && seconds >= playedSeconds { return .keep }
        return trial.unclear + 1 >= unclearRuns ? .takeOut("\(unclearRuns) short runs gave no clear result") : .wait
    }
}
