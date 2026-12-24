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

    // MARK: Get Help's log rules (auto-fix-log-rules, Dec 18)

    /// (auto-fix-log-rules) Get Help's table, as it was when this build was made. Copied in by
    /// tools/autofix/sync_log_rules.py (project files) from fixbook/log-rules.json; never edit by hand.
    // BEGIN log-rules.json
    static let logRulesJSON = ##"""
{
 "_note": "Log line -> fix rules (Dec 16 2026, thread 'Make Get Help turn on fixes from log lines'). HAND-MADE, not generated. One table, two readers: the Get Help server (get-help-server/out/log-rules.json is a copy; test/log-rules-test.mjs fails if they differ) and later the in-app auto-fix (same shape as fix auto-fix-rules-candidates: id/when/all/none/lines/reason/evidence). A rule fires when EVERY 'all' regex and NO 'none' regex matches the report text. Lines go only into that game's own config. 'proof': 'fix' = the fix was device-tested against this exact line; 'line' = the line is proven to be the wall but the fix is untested there (Get Help offers it with Apply/Undo; the app must never auto-apply these). min_build: first build that reads the switch; null = in no build yet (rule stays off, Get Help only says a fix is waiting). Patterns were checked against the failing log AND the fixed log (Madeira's hint lines often quote the fix line, see the Dec 11 lesson).",
 "rules": [
  {
   "id": "msiexec64-missing",
   "fix": "msiexec64-bundle",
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
   "say_waiting": "A 64-bit installer this game runs (for example .NET) hung because Madeira is missing the 64-bit Windows installer program. A fix is written and waiting for a Madeira build; this game can't finish that install until then.",
   "reason": "x64 MSI installers start system32\\msiexec.exe, which our bundle only has as 32-bit, so the install waits forever.",
   "evidence": [
    "a player log,4.txt (s&box, 0.2.212, iPhone19,4, a Get Help report): line 186 'wine: failed to start L\"C:\\\\windows\\\\system32\\\\msiexec.exe\": c0000135' and line 21 'msiexec.exe ended itself with Windows error 0xC0000135', then '[dock-installers] still running 1/1 program=dotnetruntime1100 after 601 s'. Fix untested."
   ]
  },
  {
   "id": "dotnet-gc-region",
   "fix": "goals-gc-region",
   "proof": "fix",
   "when": [
    "crashed"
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
   "reason": "The game's .NET runtime tried to reserve more memory space than iOS allows.",
   "evidence": [
    "Slay the Spire 2 device-tested Nov 7 with both lines (Sentry GET-HELP-LOGS-56); GOALS GET-HELP-LOGS-14T same line. Not for Baldur's Gate 3's launcher (different reserve). Full notes: fix auto-fix-rules-candidates/rules-candidates.json"
   ]
  },
  {
   "id": "dotnet-wxe-assert",
   "fix": "auto-fix-rules-candidates",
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
   "reason": "The game's .NET runtime stopped on an internal check a few seconds after start.",
   "evidence": [
    "Emuera pair in uploads/hearth/880de4fb-d82f-4de4-82b0-c999e3beedea: run with the assert stopped at 4 s; run with the line stayed up 578 s (a drawn window not proven)."
   ]
  },
  {
   "id": "unity-mono-swap-loop",
   "fix": "lse-swp-fex",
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
   "reason": "Same-value swap loop on unprotected code pages.",
   "evidence": [
    "The Escapists 2: before uploads/hearth/66b68bff (same-value-unprotected=8386660, 10 s frozen), after uploads/hearth/640c1b1b with SMC_HOT_PAGE=0 (0, fps median 60). =4 does not help (9133e5fa)."
   ]
  },
  {
   "id": "unity-video-0xc00d36bb",
   "fix": "silksong-wg64-list",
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
   "reason": "Unity video playback fails in our media stack; the 64-bit decoder path fixes it.",
   "evidence": [
    "Silksong 0.2.183 iPad: '0xc00d36bb' then black; with the 3 lines, opening scene at 60 FPS and 0 error lines (silksong-cult-videolines-183-2026-11-30.zip). Same 3 lines are Planet Crafter's recommendation in 181. Same error line in A.A.U. Black Site (uploads/hearth/a0559fa8, 205), Hollow Knight (e0d7443b), Library of Ruina, White Knuckle: untested there (reports/fix-reuse-2026-12-15/REPORT.md)."
   ]
  },
  {
   "id": "d3d12-dual-source-blend",
   "fix": "d3d12-dxil-dual-source",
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
   "reason": "Metal refuses the shader without dual-source output index(1).",
   "evidence": [
    "Written for RuneScape Dragonwilds and The Complex (same madeira-d3d12 line). Lunar Eclipse has the same line (sentry/since-nov22-2026-11-24/all/d63edd04acd1432ea79870aa92d5a8d1/report.txt): untested there."
   ]
  },
  {
   "id": "dsound-div-zero",
   "fix": "dsound-listener-lock",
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
   "reason": "Wine's dsound mixer divides by the sound buffer's block size, which was 0.",
   "evidence": [
    "Fallout: New Vegas, 0.2.212 iPhone18,1 and 0.2.215 iPad15,4 (a player log, 215_Fallout-New-Vegas_2026-12-18_a7d6cbd7.txt, _05d67673, _3ada359d): '[crash-report] 32-bit guest, exception 0xc0000094 at 0x7b06ebc8 (DSOUND.dll+0xebc8)'. 215's i386 dsound.dll at 0x1000ebc8 = 'div DWORD PTR [esp+0x34]' (istride = pwfx->nBlockAlign) in mixer.c get_samples looping branch; 0.2.181 runs hit the same divide at DSOUND+0xeac5. LISTENER_LOCK = 1 alone did NOT stop it (a7d6cbd7 and 05d67673 ran with it). Dec 20 daily run, 0.2.221 iPhone18,1 with both lines (daily/2026-12-20/a player log): 8 '[dsound-guard] skip buffer 45E2EF40: pwfx 02C78F60 tag 0 ch 0 rate 0 align 0 bits 0 buflen 47654 freq 32000 state 1 flags 0x302b0' lines (format fields change between lines = the format memory was freed and reused while the buffer was still playing), no c0000094, 180 s, Quit with exit code 0. One run. Both switch names are in 215's dsound.dll (strings checked Dec 18)."
   ]
  },
  {
   "id": "dsound-null-call",
   "fix": "dsound-free-quarantine",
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
   "min_build": null,
   "say": "The game's sound mixer crashed on a sound whose memory had already been freed. The lines below turn on our sound-mixer fixes for that.",
   "say_waiting": "The game's sound mixer crashed on a sound whose memory had already been freed. A fix is written and waiting for a Madeira build.",
   "reason": "A released DirectSound buffer was still being mixed; its function pointer was NULL.",
   "evidence": [
    "Fallout: New Vegas, 0.2.221 iPhone18,1, Get Help report d2c4d4ca (daily/2026-12-20/gethelp/2026-12-20/): '[crash-report] 32-bit guest, exception 0xc0000005 at 0x00000000, thread 0x160, process FalloutNV.exe' with '(scan) 0x7ae1ebe9 (DSOUND.dll+0xebe9)' and buflen 0000ba26 on the stack, with LISTENER_LOCK + ZERO_ALIGN_GUARD on. Patterns hit only this report of 591 Get Help reports (212-221). Fix untested."
   ]
  },
  {
   "id": "pvz-fusion-jit-pool-full",
   "fix": "game-pool-512",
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
   "reason": "PvZ Fusion (MelonLoader) filled a 256 MB JIT pool (player madeira.cfg pool = 256); code allocation failed and the game ended 0xC000012D. The game's own pool line wins over madeira.cfg (MadeiraConfig.gameValue(\"pool\"), already in 212: its log line says 'via madeira.cfg pool' vs 'the game's settings'). 512, not the 896 default, because the reports come from 3.8 GB iPhone12,1.",
   "evidence": [
    "a player log (PvZ Fusion 4.0.5.2 MelonLoader, 0.2.212, iPhone12,1 3851 MB, Get Help report): line 28 'JIT pool: 256 MB, peak use 256 MB of 256 MB', line 95 'JIT pool overridden to 256MB via madeira.cfg pool', 'E 24 [code-buffer] rev=ml364 EXEC ALLOC FAILED even at 0x100000 - JIT pool exhausted; forcing honest fault at 0xdead', line 252 '[exit-report] status=0xc000012d'. Fix untested on device."
   ]
  },
  {
   "id": "zomboid-memory-no-swap",
   "fix": "zomboid-swap-v4",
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
   "reason": "World load climbs to the iOS memory limit with no swap file in use (swap file 0 MB).",
   "evidence": [
    "a player log (212, player iPhone18,1): '[05:16:49.660] [INFO] [app] iOS memory warning #1: 6555 MB in use, 1636 MB left before iOS ends Madeira | mem-split: donor 0/0 MB (0 guarded), swap file 0 MB, JIT pool 352/717 MB', log ends 05:17:38; next start '[last-run] Madeira closed while Project Zomboid was running ... (it never got back to the library)'.",
    "a player log (202, the maintainer's iPhone): same warning line x8 with 'swap file 0 MB', last fpMB=8179, log ends. Same lines cut A.A.U.'s footprint from 8190 to ~5.9 GB (aau-black-site.notes.md). Untested on Zomboid."
   ]
  },
  {
   "id": "metal-rg32-ulong-atomics",
   "fix": "d3d12-rg32-atomic-apple9",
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
   "say_waiting": "The game crashed when iOS's graphics system refused a texture it asked for: this iPhone's graphics chip doesn't have a feature Madeira asked for. A fix is written and waiting for a Madeira build.",
   "reason": "madeira_d3d12 gives RG32Uint UAV textures 64-bit atomic usage on every GPU; A15/A16 (Apple8, not Mac) have no 64-bit texture atomics and Metal aborts at texture creation.",
   "evidence": [
    "a player log (212, player iPhone14,3 = A15, Get Help): L225 '-[MTLTextureDescriptorInternal validateWithDevice:]:1421: failed assertion `Texture Descriptor Validation', then on the same thread 'Exception: Code: 80000101' and 'NtRaiseException Unhandled exception code c0000005 flags 0 addr 0x30', '[child-end] factorygamesteam-win64-shipping.exe status=0xc0000005 lived=153.50s'. The reason line after the assertion is cut from the report, so the ulong-atomics reason is a lead (MoltenVK issue 2414 has the same abort), not proven. Fix untested."
   ]
  },
  {
   "id": "vex-opcode-avx-off",
   "fix": "avx-switch",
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
   "reason": "A 64-bit program hit a VEX-encoded (AVX) instruction with AVX off: c000001d with c4/c5 at the faulting RIP.",
   "evidence": [
    "a player log (215, iPad16,8): '[illegal-x64] c000001d state.rip=12c7c3673 bytes(-16..+31, rip is 17th)=56 41 55 41 54 56 57 55 53 48 81 ec 48 0b 00 00 c5 f8 29 b4 24 30 0b 00 00' (c5 f8 29 = vmovaps), '[game-cfg] env.MADEIRA_EC_HOOK_TRACE=0 ... oversize-reserve=1' (no AVX). Same in 9ef3eb07. Pattern checked on all 212/215 reports: 2 hits, both these; Denuvo service (8b at RIP) and Mirror's Edge (RIP 0) do not match. AVX line untested on this game (Call of Duty's own anti-cheat may still stop it)."
   ]
  },
  {
   "id": "jit-pool-cfg-too-small",
   "fix": "pool-setting",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "JIT pool overridden to (?:2[5-9]\\d|[34]\\d\\d)MB via madeira\\.cfg pool",
    "\\[jit-pool\\] EXHAUSTED \\(image"
   ],
   "none": [
    "JIT pool overridden to \\d+MB via the game's settings"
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
   "reason": "A 'pool = 256..499' line in madeira.cfg shrank the JIT pool; the game's DLL copies then exhausted it.",
   "evidence": [
    "a player log (212, iPhone12,1): 'JIT pool overridden to 256MB via madeira.cfg pool', '[jit-pool] EXHAUSTED (image 0x71efc00000+0x240000): want=0x248000 bump=0xd784000/0x10000000 tail_resv=0x2008000 freelist=0 — FAILING the load (x18)', then USER32/VERSION/... 'failed (error c0000017)' and RiseOfEros.exe 0xC0000135. Same in 5 more Rise of Eros logs. Pattern checked on all 212/215 reports: 6 hits, all Rise of Eros. Untested whether 896 fits that player's iPhone 11 (4 GB)."
   ]
  },
  {
   "id": "bo3-kernelbase-null-call",
   "fix": "bo3-recommended-list",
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
    }
   ],
   "min_build": 209,
   "say": "Black Ops III closed during its start-up check: it looked for a Windows system function in a list that was in a different order than on Windows, found nothing and crashed. Apply the fix below (Black Ops III's recommended lines), then start the game again.",
   "reason": "BO3's start-up check walks the first loaded module's exports (kernelbase in ARM64EC, 1435 names), matches none, and calls the NULL result (call r10 at blackops3.exe+0x212d849). LDR_WINDOWS_ORDER (Windows module order) and KB_STUBS (full export list) got the owner's runs past it since 0.2.84.",
   "evidence": [
    "a player log (BO3, 0.2.215, iPad14,5 7517 MB, player Get Help report, config only EC_HOOK_TRACE + auto-tune NOCOPY + pool-split): '[fatal-probe]   sp+000: CALL blackops3.exe+0x212d84c', 'Rdi=000000000000059B', 'Rax=C5109281492F21F2', '00fc:err:seh:NtRaiseException Unhandled exception code c0000005 flags 0 addr 0x0', '[child-end] blackops3.exe status=0xc0000005 lived=19.30s'. Same call r10=0 at blackops3.exe+0x212d849 with rdi=0x59b and rax=0xc5109281492f21f2 as the Nov 20 0.2.54 [null-call] log (fix bo3-kernelbase-stubs/README.md). Fixed-run check: a player log and a player log (both with LDR_WINDOWS_ORDER=1 + KB_STUBS=1) have 0 lines with 212d84c or Rdi=...59B and reach frames / the ~30-50 s self-quit."
   ]
  },
  {
   "id": "bo3-exe-pool-copy-full",
   "fix": "bo3-recommended-list",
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
    }
   ],
   "min_build": 209,
   "say": "Black Ops III's program file is very large (471 MB) and there was no single free space big enough to copy it into Madeira's translated-code memory, so it could not start. Apply the fix below (Black Ops III's recommended lines), then start the game again.",
   "reason": "blackops3.exe is 0x1d75bc00 bytes; a split JIT pool (A+B around the main stack) has no contiguous run that size once helpers used part of A. NOCOPY runs it at its PE address; the next run on the same iPad had no EXHAUSTED. LDR_WINDOWS_ORDER + KB_STUBS are added because that next run then hit the kernelbase null call.",
   "evidence": [
    "a player log (BO3, 0.2.215, iPad14,5, player Get Help report): '[jit-pool] EXHAUSTED (image 0x7059470000+0x1d75bc00): want=0x1d760000 bump=0xfb8c000/0x374cc000 tail_resv=0x300c000 freelist=20', 'wine: failed to start L\"C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\Call of Duty Black Ops III\\\\blackops3.exe\": c0000017' (split pool A 544 MB + B 320 MB; helpers had used 251 MB of A, so no 471 MB run was left). Next run on the same iPad with NOCOPY + pool-split: '[x64-image] ...blackops3.exe 0x7057000000+0x1d75c000 mapped without a pool copy', no EXHAUSTED (then the null call above, which LDR_WINDOWS_ORDER + KB_STUBS cover)."
   ]
  },
  {
   "id": "short-map-wow-slot",
   "fix": "short-map-wow-slot",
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
   "lines": [
    {
     "key": "env.MADEIRA_SHORT_MAP_WOW_SLOT",
     "value": "1",
     "plain": "Keeps a block of memory space free for this game's 32-bit program, which this device's smaller memory map otherwise leaves no room for."
    }
   ],
   "min_build": 216,
   "say": "This game's 32-bit program could not start because this device's memory map is smaller than usual and Madeira's own code memory sat in the only place it fits. Apply the fix below, then start the game again.",
   "say_waiting": "This game's 32-bit program could not start because this device's memory map is smaller than usual and Madeira's own code memory sits in the only place it fits. A fix is written and waiting for a Madeira build; until then this game can't start on this device.",
   "reason": "On a 454 GB address map (ends 0x7180000000) the JIT pool's RW alias takes the only 4 GB slot a 32-bit guest window can use, and the free-VA rule refuses a window anyway.",
   "evidence": [
    "a player log (Isaac, 215, iPhone18,1): 'address-map=[0x104acc000,0x7180000000) 454GB', 'JIT pool: RX=0x148000000, RW=0x7000000000, size=890MB', '[wow-window] SHORT MAP: the map ends at 0x7180000000, no slot fits above the floor', \"[Wine child] BOOT FAILED at stage 'guest-window-reserve': guest window reserve returned 0xc0000017\", Dock code 45. Same in 215 FEZ (iPad8,9) and 4 Peeping Dorm Manager logs (iPhone17,3, 'main-process reserve FAILED 0xc0000017'). Patterns match exactly these 6 of the 149 Dec 18 212/215 Get Help logs. Fix untested."
   ]
  },
  {
   "id": "d3d12-wavesize",
   "fix": "d3d12-wavesize",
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
   "say_waiting": "Some of this game's graphics shaders could not be converted for the iPhone/iPad GPU because they ask for a specific GPU wave size. A fix is written and waiting for a Madeira build.",
   "reason": "Apple's Metal Shader Converter refuses a DXIL shader with a [WaveSize] attribute (IRErrorCodeUnsupportedWaveSize = 6 in metal_irconverter.h); the pipeline is never made. Apple GPUs run 32-wide, so the fix drops a WaveSize that allows 32 and converts again. Whether the refused shaders cause the black screen is NOT proven.",
   "evidence": [
    "discord/scan-2026-12-18/files/tekken8_carbinae_TEKKEN_8_log.txt and a player log (TEKKEN 8, 212, iPad16,3, black screen): '[madeira-d3d12] CS conversion failed: compile/link failed (dxil backend, code 6); 64004 bytes, head 44584243 02b63057 c63d11f6 9c38858f (x4)'. Code 6 = IRErrorCodeUnsupportedWaveSize (7th entry of enum IRErrorCode, madeira-d3d12/third_party/metal-shader-converter/include/metal_irconverter/metal_irconverter.h). Pattern matches exactly the 8 TEKKEN 8 reports among the 149 Dec 18 212/215 Get Help logs, no other game. Fix untested."
   ]
  },
  {
   "id": "witcher3-32gb-reserve-half",
   "fix": "witcher3-jumbo-half",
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
   "reason": "witcher3.exe reserves 0x800000000 (32 GB, MEM_RESERVE, PAGE_READONLY) with no address; the guest window's biggest hole is ~7 GB, so it fails with c0000017 and the game writes through the NULL result ~0.2 s later. MADEIRA_JUMBO_HALF (in 212 and 215 source) gives a power-of-two reserve-only request that found no hole half its size at a half-aligned slot below 0x7c00000000; the logs show slot 0x7800000000+16GB CLEAR. Untested on device; a commit past 16 GB would fault. Discord tip 'Witcher 3: 32 GB memory reservation fails on small devices; reserving half works' (INDEX.md line 282).",
   "evidence": [
    "a player log (212, iPhone18,3, DX11 exe): '[jumbo-limits] NtAllocateVirtualMemory zero_bits=0x0 limit=0x0 hint=0x0 size=0x800000000 type=0x2000 protect=0x2 st=0xc0000017', '[slot#2] 0x7800000000+16GB CLEAR (jumbo reserve failed)', then 'wine: Unhandled page fault on write access to 0000000000000000 at address 000000014179AD70'. Same in _fe8a1d73 (DX12 exe, crash at witcher3.exe+0x1840250). Pattern checked on all 149 Dec 18 212/215 Get Help reports and the 396 automatic reports: the full rule hits only these 2 Witcher 3 logs; the 32 GB jumbo-limits line alone also appears in 3 Yakuza Kiwami 2 (215) logs, left out until that game is checked. Fix untested."
   ]
  },
  {
   "id": "mcd-startup-code-202",
   "fix": "mcd-ntdll-guards",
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
   "reason": "Without env.MADEIRA_MCD_FIXES the game raises exception 0x202 at a 0x70xxxxxxxx address and dies unhandled a few seconds in. mcd-ntdll-guards (port of zeolsas's willfaust/Madeira PR #677) guards ntdll token/protect outputs; the mcd_protect_impl code is in 212 (its log line shows in 212 runs with the switch on).",
   "evidence": [
    "a player log and _40ce9195.txt (0.2.212, iPhone17,2 7621 MB, game config without MCD_FIXES): 'D 100 Exception: Code: 202 Address: 704D412000', '0100:err:seh:NtRaiseException Unhandled exception code b763000 flags 0 addr 0x704d412000'. Same wall in zeo's 203 iPad log games/minecraft-dungeons/logs/2026-12-15-zeo-ipad15-3-b203.txt ('Unhandled exception code 1aa3000 flags 0 addr 0x70479d2000'). Fixed-run check: _03b800c4, _443a0681, _82393945 (same device and build, '[madeira-env] game MADEIRA_MCD_FIXES=1') have 0 lines matching 'Code: 202' or 'addr 0x70' and run on to the next wall (CreateSwapChain fatal / exe+0x76188a null read, exit 3). So proof 'fix' = this line goes away; the game does NOT reach its window yet."
   ]
  },
  {
   "id": "yakuza-kiwami2-32gb-reserve-half",
   "fix": "yakuza-kiwami2-jumbo-half",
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
   "reason": "YakuzaKiwami2_R.exe (Steam 3717340) reserves 0x800000000 (32 GB, MEM_RESERVE) with no address. Without oversize-reserve it fails (c0000017) and the game writes to NULL+0xC0000000 (rbx=rdi=0xc0000000) at +0x242a619. With oversize-reserve = 1 + oversize-reserve-min-mb the real part is 1024 MB and the game's commit at exactly +1024 MB fails (0xc0000019), then it writes there at +0x1e2d43a. So the game needs more than 1 GB of the block real. MADEIRA_JUMBO_HALF (in 212 and 215 source, per the Witcher 3 thread) serves a power-of-two reserve-only request with half its size at a half-aligned slot below 0x7c00000000; these logs show slot 0x7800000000+16GB CLEAR. oversize-reserve = 0 so the 1 GB path does not take the request first (order of the two paths in 215 not read; source is on the PC). Untested on device; a commit past 16 GB would fault.",
   "evidence": [
    "a player log (215, iPhone16,2): '[jumbo#1] ... size=0x800000000 (32768 MB) hint=0x0 -> 0x0 st=0xc0000017', '[slot#2] 0x7800000000+16GB CLEAR (jumbo reserve failed)', then 'wine: Unhandled page fault on write access to 00000000C0000000 at address 000000014242A619'. Same in _74250814 and _77e4e430.",
    "a player log (215, config has oversize-reserve = 1, oversize-reserve-min-mb = 16384): '[oversize] ml1298 commit 0x7098000000+0x40000 failed (0xc0000019): 1024 MB into the reserve at 0x7058000000, past its real 1024 MB', then 'wine: Unhandled page fault on write access to 0000007098000000 at address 0000000141E2D43A'. Same in _84fc5f9a and _d7357a18.",
    "Not covered: _66ab6508/_f83d97b9 (one run, 23:08, no reserve failure): c000001d at a JIT address then int3 at YakuzaKiwami2_R.exe+0x1efee30 with rax=0x80004001 (E_NOTIMPL); cause unproven. _cf508d90/_de9e4226 (one run): no crash line in the excerpt."
   ]
  },
  {
   "id": "wow-image-heal-rwx-refused",
   "fix": "heal-host-page-prot-off (config only, existing switch ml-erE251)",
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
    "^(?:Madeira build|Build): (?:Madeira(?: Nightly)? |v)(?:0\\.2\\.(?:219|2[2-9][0-9])\\b|0\\.3\\.\\d+ \\((?:219|2[2-9][0-9])\\))"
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
   "reason": "A 32-bit game DLL (FFXIII: bink2w32.dll in DllMain) writes to its own WRITECOPY data page (Wine vprot 0x29, wants prot 3). Its 16 KB host page also holds an exec page (vprot 0x25), so heal-host-prot (ml-erE251, default on) asks mprotect for the union, 7 (RWX); the region's max protection is 3 (no X), so iOS refuses with EACCES (errno 13) and the write becomes c0000005. With env.MADEIRA_HEAL_HOST_PAGE_PROT = 0 the heal asks for the faulting page's own prot 3, which the region allows. The switch is read in the same function that prints the [heal-host-prot] ml-erE251 line, so any build that logs that line (212 does) has the off line. Side effect: the whole 16 KB host page becomes writable, as it was before ml-erE251. Untested on device. (Dec 21: this rule is for builds before 219; builds 219+ get ffxiii-wr-strip-noexec, the code fix for the same log lines.)",
   "evidence": [
    "a player log (212, iPhone18,3, 32-bit ffxiiiimg.exe): '[heal-host-prot] ml-erE251 wr-strip addr=0x717aa21000 4K-page prot=3 host-page prot=7: using the host-page prot', 'bus_handler [wr-strip] mprotect(0x717aa20000, 7) FAILED errno=13', '[bus-rgn]   region=0x717a9e0000+0x44000 prot=1 max=3', 'loader_init \"bink2w32.dll\" failed to initialize, aborting'. Same in _c5de7a34 (addr 0x717a681000). Pattern checked on all 149 Get Help reports and the 396 automatic reports of Dec 18: hits only these 2 FFXIII logs. Older FFXIII report (Discord Nov 20, build 0.2.0, before ml-erE251) got past this to the game's 'Could not secure sufficient VRAM' box, so this is likely a regression from ml-erE251 (unproven: no 0.2.0 log saved)."
   ]
  },
  {
   "id": "poppy-main-exe-child-reserve",
   "fix": "poppy-amelia-demonslayer-pool (config only)",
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
   "reason": "The 79 MB exe copy fails only because of the 8 MB child-boot reserve (halo-pool-child-reserve, env.MADEIRA_POOL_CHILD_RESERVE, default 8 MB). Code (215 source, virtual_ios.c): limit = jit_pool_size - tail_resv - reserve; head place jumps the main-stack hole. From the log: limit 0x37754000-0xb010000 = 0x2c744000, minus 8 MB = 0x2bf44000; bump 0x250bc000 + want 0x4f24000 crosses the hole [0x26000000,0x27754000), so it is placed at 0x27754000 and ends at 0x2c678000: over the limit with the reserve by 0x734000 (7.2 MB), under it without by 0xcc000 (0.8 MB). Thin margin: a launch with more head use can still fail. Poppy has no Chromium child (the reserve exists for Halo's). Unproven on device.",
   "evidence": [
    "a player log (Poppy Playtime, 0.2.212, iPhone14,3 5639 MB, player Get Help report): '[pool-split] JIT pool = RX [0x148000000,0x16e000000) 608MB + [0x16f754000,0x17f754000) 256MB as one 864MB span; pool offsets [0x26000000,0x27754000) (23MB, the main thread's stack) are never handed out', '[jit-pool] EXHAUSTED (image 0x7093a30000+0x4f20000): want=0x4f24000 bump=0x250bc000/0x37754000 tail_resv=0xb010000 freelist=0 — FAILING the load (was: silent BUS loop) (x2)', '[main-exe] virtual_map_module = 0xc0000017 Machine=0x8664 chars=0x22', '[child-end] poppy_playtime-win64-shipping.exe status=0xc0000017 lived=0.07s'. Same run in a6a7e9a0 and f2089301 (same report sent 3 times). The reserve is in 215: '[pool-child-reserve] 8 MB of the head/tail gap kept for child ntdll boot' (215_LEGOBatmanLotDK-Win64-Shipping_2026-12-18_234f047c.txt). Fix untested on device."
   ]
  },
  {
   "id": "amelia-nwjs-many-processes",
   "fix": "poppy-amelia-demonslayer-pool (config only)",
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
   "reason": "Proven: the pool head was full (bump 0x28120000 + want 0x134000 > limit 0x37944000 - tail 0xf020000 - 8 MB child reserve = 0x28124000) in the run where Game.exe started 10 times; the runs with Game.exe 2x peaked at 315 and 517 MB with no EXHAUSTED. Online (CrossOver NW.js guide, rayriffy.com/garden/nwjs-crossover-macos): --in-process-gpu is the fix for NW.js games under Wine. UNPROVEN: that the extra Game.exe were GPU-process restarts (the condensed report has no --type= lines) and that --in-process-gpu cuts them on Madeira.",
   "evidence": [
    "a player log (0.2.212, iPhone16,2 7655 MB, player report): 'Programs started: ... Game.exe (10x)', '[jit-pool] EXHAUSTED (image 0x71ba7f0000+0x130000): want=0x134000 bump=0x28120000/0x37944000 tail_resv=0xf020000 freelist=1 — FAILING the load (was: silent BUS loop) (x55)', 'Loading library winmm.dll (which is needed by L\"C:\\\\windows\\\\system32\\\\comctl32.dll\") failed (error c0000017)', Game.exe 0xC06D007E / 0xC0000135. Same run in 7a52e184. Runs without it: 4f4478bc (212, Game.exe 2x, peak 315 MB) and 215 0f94085b (Game.exe 2x, peak 517 MB), 0 EXHAUSTED. Fix untested on device."
   ]
  },
  {
   "id": "demon-slayer-pool-pair-below",
   "fix": "pool-pair-below-wins",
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
     "plain": "Lets translated-code memory use the space on both sides of the main thread's stack.",
     "min_build": 0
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
   "say_waiting": "Madeira's translated-code memory was only about 450-490 MB for this game, so system files stopped loading. A fix is waiting for the next Madeira build.",
   "reason": "The split pool took two runs above the exe window (160+288 / 192+272 MB) while a 304-336 MB run below the window went unused: pool-pair-below is tried only when no pair above exists (StikJITHelper.swift 215, 'if pairA == nil && pairBelowOn'). pool-pair-below-wins lets the below pair replace a smaller above pair; model (fix pool-pair-below-wins/test) gives 624 / 576 MB, more with pool-mid. pool-pair-below + pool-mid worked on RE Requiem 188 iPhone ('[pool-pair-below] A=0x12e10c000+272MB below the window, B=0x16b814000+320MB above it, total=592MB', games/pages/resident-evil-requiem.notes.md). Untested for this game.",
   "evidence": [
    "a player log (0.2.215, iPhone18,1 11722 MB, player report): '[pool-split] ml1036 pair above the window: A=0x161000000+192MB B=0x16e0a0000+272MB total=464MB (single best was 304MB at 0x12c118000, below the window, where the pool cannot split; ...', 'ml1036 pair: plugged lower run 0x12c118000+318MB', '[jit-pool] EXHAUSTED (image 0x71e6e60000+0x18bb000): want=0x18c0000 bump=0x18034000/0x1e0a0000 tail_resv=0x400c000 freelist=1 — FAILING the load (x4)', APK-Win64-Shipping.exe 0xFFFFFFFF. a player log 'A=0x161000000+160MB B=0x16db10000+288MB total=448MB (single best was 336MB at 0x12afbc000, below the window ...', 'The JIT pool ran out 53x', dhcpcsvc/secur32/ole32 'failed (error c0000017)', APK-Win64-Shipping.exe 0xC0000005. Fix untested on device."
   ]
  },
  {
   "id": "exe-window-carve-lego-batman",
   "fix": "exe-window-carve",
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
     "plain": "Keeps the memory space the game's 388 MB program file must load into, so nothing else takes it first."
    }
   ],
   "min_build": 216,
   "say": "The game's program file (388 MB) has to load at one fixed address, and something else took part of that space first. Apply the fix below, then close Madeira fully (swipe it away), open it again and start this game first.",
   "say_waiting": "The game's program file (388 MB) has to load at one fixed address, and something else took part of that space first. A fix is waiting for the next Madeira build. Until then, close Madeira fully (swipe it away), open it again and start this game first.",
   "reason": "LotDK's exe is 388 MB, relocations stripped (charact 0x23), base 0x140000000. Madeira unmaps its early placeholder above the 128 MB window before widening the window, and a 4 MB malloc region took 0x148000000. exe-window-carve keeps the window's part of the placeholder instead (fix exe-window-carve). Whether the region was taken in the gap or after an earlier launch in the same app run is unproven. Untested on device.",
   "evidence": [
    "a player log (0.2.215, iPhone17,3): '[exe-window] could NOT widen the window to 400MB (kr=3): something already holds [0x148000000,0x159000000)', '[exe-window] ml-er4: first blocker in [0x148000000,0x159000000): region 0x148000000+4096KB prot=3/7 user_tag=2 share=2', 'ml985: preferred base 0x140000000+0x18389000 REFUSED status=0xc0000018 ... charact=0x23', 'wine: failed to create main module ... status c0000018'."
   ]
  },
  {
   "id": "bioshock-freed-view-read",
   "fix": "config-only (existing switch MADEIRA_FREE_DELAY_MS)",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "Bioshock\\.exe\\+0x3f158d",
    "access violation: read of 0x06325d88"
   ],
   "none": [
    "MADEIRA_FREE_DELAY_MS"
   ],
   "lines": [
    {
     "key": "env.MADEIRA_FREE_DELAY_MS",
     "value": "5000",
     "plain": "Memory BioShock gives back stays readable for 5 seconds, so the game's late read of a block it already freed does not crash."
    }
   ],
   "min_build": 218,
   "say": "BioShock reads a 4 MB block of memory about 2 seconds after it gave that block back, and that read crashed it before its window showed. Apply the fix below, which keeps freed blocks readable for a few seconds, then start the game again. If it still closes, send a new report.",
   "reason": "Game thread creates a 0x411000 view, frees it ~1.9 s later, then reads inside it at Bioshock.exe+0x3f158d. MADEIRA_FREE_DELAY_MS keeps whole-view releases of private 1-16 MB allocations mapped for N ms (Ghost of Tsushima hold, 2000 tested there). 5000 gives margin over the 1.9-1.92 s gap. Untested on BioShock. The -dx9 crash at +0x3f1749 is not covered (cause unproven).",
   "evidence": [
    "games/bioshock/logs/221_BioShock-2007_iPhone18-1_2026-12-20.txt (221, iPhone18,1, free-origin32 on): '[fault-rgn]   history: view 0x7a06130000+0x411000 protect=0x23 DELETED by tid 00fc 1920 ms ago', '... CREATED by tid 00fc 2661 ms ago', crash '[crash-report] 32-bit guest, exception 0xc0000005 at 0x10cf158d (Bioshock.exe+0x3f158d)' / 'access violation: read of 0x06325d88' (inside that view). Same in a player log (216, DELETED 1904 ms ago) and all 3 no-dx9 212 Get Help reports."
   ]
  },
  {
   "id": "launcher-exits-child-runs",
   "fix": "daily-1220-lists (config only, existing switch MADEIRA_WAIT_CHILDREN)",
   "proof": "line",
   "when": [
    "crashed",
    "stuck"
   ],
   "all": [
    "\\[WineProc\\] the main process exited while \\d+ child process\\(es\\) it started still run \\((?:(?:services|rpcss|conhost|dockhost|steamservice|steam|steamwebhelper|crashpad_handler|unitycrashhandler64|unitycrashhandler32)\\.exe )*(?!(?:services|rpcss|conhost|dockhost|steamservice|steam|steamwebhelper|crashpad_handler|unitycrashhandler64|unitycrashhandler32)\\.exe[ )])[^ )]+\\.exe"
   ],
   "none": [
    "\\[game-cfg\\][^\\n]*MADEIRA_WAIT_CHILDREN=1"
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
   "reason": "Proven per log: '[WineProc] the main process exited while N child process(es) it started still run (<game child>); the session ends with it'. That the game then runs is not device-tested.",
   "evidence": [
    "daily/2026-12-20/a player log (216, iPhone18,1): '... still run (plutonium-launcher-win32.exe); the session ends with it'",
    "daily/2026-12-20/logs/A-Simple-Life-with-My-Unobtrusive-Sister_auto-logs_766E88FC.txt (216, iPad17,1): Game.exe starts bin\\nw.exe and exits; '... still run (nw.exe)'",
    "daily/2026-12-20/a player log (221): '... still run (services.exe dungeons-win64-shipping.exe)'",
    "Pattern checked on all 249 Dec 20 daily-run logs: 8 hits (the 3 above, Game.exe of the same itch game, RobloxStudioInstaller, Saint Seiya Soldiers' Soul, fut12go x2); the 25 logs whose only children are services/rpcss/conhost/dockhost/steamservice are left out."
   ]
  },
  {
   "id": "dotnet-wb-patch-assert",
   "fix": "daily-1220-lists (s&box list v2; config only)",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "0xf0f0f0f0f0f0f0f0 == \\*\\(UINT64\\*\\)patchLocation"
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
   "reason": "Proven wall: 'CLR: Assert failure ... 0xf0f0f0f0f0f0f0f0 == *(UINT64*)patchLocation. File: ...writebarriermanager.cpp:402', c0000602. Same file's other placeholder assert (rule dotnet-wxe-assert) went away with this line; for this assert the line is untested.",
   "evidence": [
    "daily/2026-12-20/a player log (216, s&box): the assert after the installers pass. Pattern checked on all 249 Dec 20 logs: 1 hit (this one)."
   ]
  },
  {
   "id": "cpu-count-override-random-fail",
   "fix": "cpu-count-random (config only until the build with it is out)",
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
   "reason": "Proven in the source and in 4 Forza Horizon 5 player reports on 212 (fix cpu-count-random README): with a CPU count override below the host core count, RtlGenRandom's query is sized for the override but the host returns data for its own count (STATUS_INFO_LENGTH_MISMATCH), the call returns FALSE and Steam's tier0 asserts at platform.cpp line 1026. Any Steam game can hit it. Fix on by default in rev 2 (queued); the Automatic setting works now.",
   "evidence": [
    "a player log, defadb52.txt, f8353dd0.txt (0.2.212 Forza Horizon 5 player reports): '\"cpuCount\" : 6' in the game entry and 'OutputDebugStringA: \"src\\\\tier0\\\\platform.cpp (1026) : Fatal assert; application exiting.\"'. The fourth report (cdc585f1) has no cpuCount line and is not matched."
   ],
   "say_waiting": "This game has its CPU cores reported set to a number below what the device really has, which makes Windows' random-number call fail, so Steam stops itself (the log has \"Fatal assert; application exiting\"). Open Game details for this game, set CPU cores reported back to Automatic, and start the game again; that works on your Madeira.",
   "lead_when_held": true
  },
  {
   "id": "servant-lake-unity-vmeta",
   "fix": "ignore-volatile-metadata (existing per-game switch, [fex-vmeta], in every build since 184)",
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
   "reason": "UnityPlayer.dll (16580 entries) and GameAssembly.dll (2562) carry PE volatile metadata, so FEX orders only the listed accesses and runs the rest relaxed. Every run on 215 and 221 fails early in IL2CPP code in a different way (RankException, IndexOutOfRangeException 'index + length > size' and 'outside the bounds', read of 0x11, execute of a heap address), then Unity's URP Blitter init throws every frame (cursor only). Different random failures in the same place fit relaxed ordering (precedent: CS2 tier0 CTSQueue, fixed by stripping metadata, our cs2-volatile-metadata). ignore-volatile-metadata = 1 clears the metadata so FEX's TSO covers the whole image. UNTESTED on this game.",
   "evidence": [
    "a player log (221, iPad16,8, a player): line 12481 'D 100 Loaded volatile metadata for 71EF640000: 16580 entries' (UnityPlayer.dll at 71EF640000, line 12479), line 13879 'D 100 Loaded volatile metadata for 71E9660000: 2562 entries' (GameAssembly.dll, line 13878), line 1980/12399 'FEX: TSO config tso=true halfbar=true', line 17026 '[guest-log] #3 tid=0100 IndexOutOfRangeException: Index was outside the bounds of the array.', line 17045 '[guest-log] #4 tid=0100 Exception: Blitter is already initialized.'",
    "a player log line 18038 'IndexOutOfRangeException: index + length > size' then line 18086 Blitter.",
    "a player log c4ef1ac7/d4308b5d 'RankException: Only single dimension arrays are supported here.' then Blitter; 1226905c/5f2f6d26 'page fault on execute access to 0000007081d81280' from GameAssembly.dll+0x5bf49b; auto-crash 4bd122af 'read access to 0000000000000011 at address 00000071EA971FC9'."
   ]
  },
  {
   "id": "spaceengine-old-opengl-zink",
   "fix": "wmgl-4-8-1",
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
   "reason": "The game's own log says its OpenGL version is too old on Zink (4.1 core).",
   "evidence": [
    "a player log (216, iPad15,7): '[guest-log] #5 tid=00f8 [MT] CRITICAL ERROR: Old OpenGL version (4.1 (Core Profile) Mesa 25.0.7).' then a 'Critical error' box, exit 0.",
    "Same player, same build, with env.MADEIRA_GL_BACKEND = wmgl (SpaceEngine.exe-2026-12-19_22-33-07.txt): 'wmgl: test context says A16 GPU (WineMetalGL) | 4.6.0 WineMetalGL Core Profile', game log 'Renderer: A16 GPU (WineMetalGL)', no Old OpenGL line, catalogs load."
   ]
  },
  {
   "id": "spaceengine-memory-trace",
   "fix": "mem-breakdown",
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
     "min_build": 0,
     "plain": "Lets Madeira move up to 8 GB of the game's memory into a file."
    },
    {
     "key": "swap-mode",
     "value": "2",
     "min_build": 0,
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
   "reason": "With WineMetalGL and swap on, SpaceEngine still reaches the ~4 GB iPad limit before a frame (221, Dec 20, 5 runs); the cause is unknown, the mem-breakdown trace (223+) records it.",
   "evidence": [
    "a player log (221, iPad15,7, wmgl + swap-mb 8192): '[12:06:18.516] [INFO] [app] iOS memory warning #1: 3313 MB in use, 780 MB left before iOS ends Madeira | mem-split: donor 0/0 MB (0 guarded), swap file 1316 MB', fpMB 3786, log ends 12:06:19.",
    "a player log '[16:06:33.649] ... iOS memory warning #1: 3384 MB in use, 711 MB left' (ram-reserve-mb 3072, BC_ASTC 255), peak 3941, no frames."
   ]
  },
  {
   "id": "ffxiii-wr-strip-noexec",
   "fix": "wr-strip-noexec (code fix in builds 219+, off unless the game's config turns it on)",
   "proof": "line",
   "when": [
    "crashed"
   ],
   "all": [
    "\\[heal-host-prot\\] ml-erE251 wr-strip [^\\n]*4K-page prot=3 host-page prot=7",
    "\\[wr-strip\\] mprotect\\([^)]*, 7\\) FAILED errno=13",
    "^(?:Madeira build|Build): (?:Madeira(?: Nightly)? |v)(?:0\\.2\\.(?:219|2[2-9][0-9])\\b|0\\.3\\.\\d+ \\((?:219|2[2-9][0-9])\\))"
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
   "say_waiting": "The game stopped while loading one of its own files (bink2w32.dll) at start, because Madeira asked this device for memory with a permission it refuses.",
   "lead_when_held": true,
   "reason": "The log lines show the failed request: heal-host-prot asks mprotect for 7 (read, write, execute) on a 16 KB host page whose region allows at most 3, iOS answers errno 13, and bink2w32.dll fails to initialize. env.MADEIRA_WR_STRIP_NOEXEC = 1 (fix wr-strip-noexec, in builds 219 and newer, in the public build 224 OFF unless the game's config sets it per builds/224 VERIFIED.md) retries once with read and write when the region's maximum has no execute. Not device-tested; the fix is NOT turned on by itself in any public build. (Dec 21, from the build thread's code read of 224, not yet seen in a log: with MADEIRA_GAME_FIXES_AUTO on, 224 may turn this switch on by itself for FFXIII and log '[game-fixes-auto] for this game ON: ... MADEIRA_WR_STRIP_NOEXEC=1'; then the rule stays quiet so the report goes to the team.)",
   "evidence": [
    "a player log (216, iPhone19,4, ffxiiiimg.exe): '[heal-host-prot] ml-erE251 wr-strip addr=0x727b2e1000 4K-page prot=3 host-page prot=7', '[wr-strip] mprotect(0x727b2e0000, 7) FAILED errno=13 — falling to AV', 'loader_init \"bink2w32.dll\" failed to initialize, aborting'; a player log (221) has the same mprotect line."
   ]
  },
  {
   "id": "pacific-drive-dx12-black",
   "fix": "pacific-drive-dx11 (config only, existing switch MADEIRA_CHILD_ARGS; the game's own -dx11 launch option)",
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
   "reason": "Player report (llama, Discord #game-compatibility, Dec 21, 221, iPhone19,3): black screen unless -dx11, 20-25 fps with -dx11. llama's 221 log shows the DX12 run through madeira-d3d12 ('device created: madeira-d3d12') presenting frames, so the cause of the black screen is unproven. The line works through MADEIRA_CHILD_ARGS (ntdll, in 221) and is not device-tested in this form; the same -dx11 typed as Steam's launch option is what the player tested. Builds after 221 add it to Pacific Drive's recommended list (fix pacific-drive-dx11).",
   "evidence": [
    "games/pacific-drive/a player log (221, iPhone19,3): PenDriverPro.exe starts 'PenDriverPro\\Binaries\\Win64\\PenDriverPro-Win64-Shipping.exe' with no -dx11; '[madeira-d3d12] device created: madeira-d3d12 M2 Dec 19 2026'; same lines in llama-221-iphone19-3-dx12_report_05E3AB65.txt. Discord post https://discord.com/channels/1547691914373898270/1584475862017904730."
   ]
  }
 ],
 "not_ruled": {
  "_note": "Build 212's 15 new switches (Dec 16): none has a log line that proves a game needs it, so none is a rule. Re-check when a log shows the symptom.",
  "env.MADEIRA_MCD_FIXES": "Minecraft Dungeons only, by game name; no log line recorded.",
  "env.MADEIRA_FWTABLE_TOUCH": "experimental (BO3/OW2/RE Requiem anti-tamper); no proving line.",
  "env.MADEIRA_EC_STALE_NOEXEC": "experimental OW2; README says it may do nothing.",
  "env.MADEIRA_FEX_UNITY_PLAYER": "README second pass: likely changes nothing (PR #6150); no proving line.",
  "env.MADEIRA_FEX_JIT_EXIT_STACK_RESET": "upstream port, cause unproven, fix prints no line.",
  "env.MADEIRA_FEX_MMX_PUNPCKL_M32": "upstream port, no Madeira log shows the fault.",
  "env.MADEIRA_FEX_ZEN2_OPS": "CANDIDATE: would fire on an illegal-instruction stop at opcode 0F 01 FC/FA/FB (CLZERO/MONITORX/MWAITX), but no log of ours shows one, so the pattern is untested.",
  "env.MADEIRA_FEX_RPM_THREAD_LOCK": "upstream gives no log line; cause unproven.",
  "env.MADEIRA_SECTION_DEFER_PROT": "no game or line ties a crash to it.",
  "env.MADEIRA_STEAM_UPDATE_HOLD": "madeira.cfg (global) switch, not a per-game line.",
  "env.MADEIRA_RECORD_READBACK": "log only.",
  "env.MADEIRA_MACHINE_QUERY_LOG": "log only.",
  "env.MADEIRA_GAMEDIR_DLL_LOG": "log only.",
  "env.MADEIRA_KEY_BAR": "app feature, not a fix.",
  "env.MADEIRA_WILL_IT_RUN": "app feature, not a fix.",
  "mcd-list-v2 (env.MADEIRA_OPTIN_DLLS = mfplay, MADEIRA_WG_64BIT = 1, MADEIRA_X64_IMAGE_NOCOPY = 1 for Minecraft Dungeons)": "Not a rule: Dungeons 212 runs with MCD_FIXES = 1 log 'L\"mfplay.dll\" status=c0000135' then 'D3DRHI->GetFactory()->CreateSwapChain(...) failed' (03b800c4, 443a0681), but no line proves mfplay causes the swap-chain fatal. The lines go in the game's recommended list v2 instead (fix mcd-list-v2, from PR #677's tested list).",
  "bioshock-3f1749-dx9": "BioShock -dx9 crash at Bioshock.exe+0x3f1749 (read 0xca63cf50, esi=c69fe000): cause unproven, no rule (Dec 20)."
 }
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

    /// Which of the rules' patterns showed up in one run's log. Feed it line by line.
    struct Scan {
        private let patterns: [String]
        private let compiled: [NSRegularExpression]
        private(set) var hit: Set<String> = []
        private(set) var lines = 0

        init(rules: [Rule]) {
            var unique: [String] = []
            for rule in rules { for p in rule.all + (rule.none ?? []) where !unique.contains(p) { unique.append(p) } }
            var kept: [String] = [], compiled: [NSRegularExpression] = []
            for p in unique { if let rx = try? NSRegularExpression(pattern: p) { kept.append(p); compiled.append(rx) } }
            patterns = kept; self.compiled = compiled
        }

        mutating func feed(_ line: some StringProtocol) {
            lines += 1
            guard hit.count < patterns.count else { return }
            let s = String(line)
            let range = NSRange(s.startIndex..., in: s)
            for (i, rx) in compiled.enumerated() where !hit.contains(patterns[i]) {
                if rx.firstMatch(in: s, options: [], range: range) != nil { hit.insert(patterns[i]) }
            }
        }

        /// Every `all` line seen and no `none` line.
        func shows(_ rule: Rule) -> Bool {
            rule.all.allSatisfy(hit.contains) && !(rule.none ?? []).contains(where: hit.contains)
        }

        /// The rule's sign: every `all` line seen (whatever `none` says). The verdict asks this.
        func showsSign(_ rule: Rule) -> Bool { rule.all.allSatisfy(hit.contains) }
    }

    /// The most a scan reads: the last 4 MB of the run.
    static let scanCap = 4 << 20
    /// And, for a run longer than that, its first 256 KB.
    static let headCap = 256 << 10

    /// Reads the run's part of a log: from `offset` to the end, only the last `cap` bytes of it.
    /// A first line cut by the cap is skipped. An offset past the end (another file) reads the last `cap` bytes.
    static func scan(fileAt url: URL, from offset: UInt64, rules: [Rule], cap: Int = scanCap) -> Scan? {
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
        var scan = Scan(rules: rules)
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

    // MARK: Choosing a rule

    /// The first rule (table order) for this run that is still worth a try: the ending fits, the log
    /// shows it, it is for this build, it was not tried for this game before, and none of its keys is
    /// set already, by the player or by Get Help.
    /// (auto-fix-log-rules) Also skipped: a rule for a game whose `title` holds a `notFor` word, and a rule whose
    /// every line (key and value) was in a rule this game tried already (two tables can hold the same fix).
    static func pick(_ rules: [Rule], scan: Scan, ending: Ending, build: String,
                     config: [String: String], getHelpKeys: Set<String>, tried: Set<String>, title: String = "") -> Rule? {
        let triedLines = Set(rules.filter { tried.contains($0.id) }.flatMap { $0.lines.map { $0.key + "=" + $0.value } })
        let game = title.lowercased()
        return rules.first { rule in
            rule.auto != true && rule.when.contains(ending.rawValue) && !tried.contains(rule.id) && fits(rule, build: build)
                && scan.shows(rule)
                && !rule.lines.contains { config[$0.key] != nil || getHelpKeys.contains($0.key) }
                && !(rule.notFor ?? []).contains { !$0.isEmpty && game.contains($0.lowercased()) }
                && !rule.lines.allSatisfy { triedLines.contains($0.key + "=" + $0.value) }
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

        struct Trial: Codable, Equatable {
            var rule: String
            var appliedAt: Date
            /// Runs since Apply too short to judge.
            var unclear: Int = 0

            init(rule: String, appliedAt: Date, unclear: Int = 0) { self.rule = rule; self.appliedAt = appliedAt; self.unclear = unclear }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                rule = try c.decode(String.self, forKey: .rule)
                appliedAt = try c.decode(Date.self, forKey: .appliedAt)
                unclear = try c.decodeIfPresent(Int.self, forKey: .unclear) ?? 0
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
    static func verdict(_ trial: State.Trial, rule: Rule?, ending: Ending, seconds: Double, windowShown: Bool, scan: Scan?,
                        keepFurther: Bool = false) -> Verdict {
        guard let rule else { return .takeOut("the rule is not in this build's table any more") }
        switch ending {
        case .crashed:
            if keepFurther, rule.auto == true, windowShown, let scan, !scan.showsSign(rule) { return .keep }
            return .takeOut("the game still stopped by itself")
        case .killed: return .takeOut("Madeira closed again while the game ran")
        case .played: break
        }
        if let scan, scan.showsSign(rule) { return .takeOut("the same log lines came back") }
        if windowShown && seconds >= playedSeconds { return .keep }
        return trial.unclear + 1 >= unclearRuns ? .takeOut("\(unclearRuns) short runs gave no clear result") : .wait
    }
}
