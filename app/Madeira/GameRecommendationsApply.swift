//
//  GameRecommendationsApply.swift
//  Madeira
//
//  madeira-bcd: writes GameRecommendations.swift's lists into a game's
//  settings (owner's decision, 2026-10-09).
//
//  The first time Madeira sees a game it has a recommendation for (a Steam
//  download finishing, the library opening or saving the game, Game details
//  opening, a start):
//    - with nothing of its own yet (no config file, no lines in upstream's
//      `config` field), a game new to the library gets its whole
//      recommendation, and one already in the library the config file only:
//      its fields and switches (resolution, FPS limit, AVX ...) stay the
//      player's until Reset to Recommended;
//    - with a config of its own, it keeps it, and only Reset to Recommended
//      replaces it.
//  A config Madeira wrote that nobody has changed since follows a newer
//  version of its list (the config file only); one the player changed, or
//  emptied, is never written again by itself. "Reset to Recommended" at the
//  bottom of the game's settings writes the whole recommendation again,
//  whatever the game holds; for a game without one it empties the game's
//  config. A game without a list of its own, and the Desktop, gets the
//  standard list (owner's decisions, 2026-10-12), which a list for the game
//  replaces later as on first sight while nobody has changed the file.
//
//  The config file and the switches LibraryPrefs keeps belong to the game's
//  Windows path. A library entry's own fields (fastsync, FPS limit,
//  resolution, scaling) are written with them, or later for an entry new to
//  the library.
//

import Foundation

extension GameRecommendations {
    /// What Madeira did for which game: [lowercased Windows path: "<id>#<version>#<file hash>"
    /// for a recommendation it wrote, "" for a game that kept its own config].
    private static let appliedKey = "madeira.recommended.applied"

    private enum Write: String { case firstSight = "first sight", updated, reset }

    /// The recommendation for a game in drive_c: a program, or a Steam game's install folder.
    /// A game Madeira has no list for gets the standard one; a path that names nothing, none.
    static func recommendation(windowsPath: String, steamAppID: Int?) -> GameRecommendation? {
        var base = match(windowsPath: windowsPath, steamAppID: steamAppID, fileExists: driveFileExists)
        if base == nil {
            let parts = windowsPath.replacingOccurrences(of: "/", with: "\\").split(separator: "\\")
            // [engine-presets] a game with no list of its own gets its engine's preset when its folder shows one, else the standard list.
            if parts.count > 1 { base = enginePreset(windowsPath: windowsPath, fileExists: driveFileExists) ?? standard }
        }
        // (ported-lists) A ported list is as weak as the standard list: a remote list for the game's App ID wins.
        if isPorted(base), let remote = RemoteRecs.replacement(base: standard, steamAppID: steamAppID) { return remote }
        // (hunt-lists-drives) An engine's preset is as weak: it stands in for the standard list, not for a list of the game's own.
        if base?.id.hasPrefix("engine-") == true, MadeiraConfig.flag("MADEIRA_HUNT_LISTS_DRIVES"),
           let remote = RemoteRecs.replacement(base: standard, steamAppID: steamAppID) { return remote }
        // (remote-recs) A newer list for the game from the signed file the Get Help server serves (RemoteRecs.swift).
        return RemoteRecs.replacement(base: base, steamAppID: steamAppID) ?? base
    }

    /// [engine-presets] The preset of the engine a game's folder shows, for a game with no list of its own that
    /// Madeira has not written anything for yet (no mark) or wrote an engine preset for before. A game that has a
    /// mark of its own (the standard list, a game's list, "" for a config of its own) never gets one, so a game
    /// already in the library keeps what it runs with. Off switches (madeira.cfg): env.MADEIRA_ENGINE_PRESETS = 0
    /// for all, env.MADEIRA_ENGINE_PRESET_<UNITY|MONO|DOTNET|JVM> = 0 for one; with a switch off the preset is not
    /// offered and a config still exactly as an engine preset wrote it goes back to the standard list.
    static func enginePreset(windowsPath: String, fileExists: (String) -> Bool) -> GameRecommendation? {
        let mark = marks[windowsPath.lowercased()]
        guard mark == nil || mark?.hasPrefix("engine-") == true else { return nil }
        guard MadeiraConfig.flag("MADEIRA_ENGINE_PRESETS") else { return nil }
        // Written before: the same engine, without looking at the folder again.
        let written = mark.flatMap { m in Engine(rawValue: String(m.dropFirst("engine-".count).prefix { $0 != "#" })) }
        guard let engine = written ?? self.engine(windowsPath: windowsPath, fileExists: fileExists),
              MadeiraConfig.flag(engine.switchName) else { return nil }
        return enginePreset(engine)
    }

    /// (epic-program-1) Fallout: New Vegas from Epic: the game program instead of Epic's launcher.
    static let falloutNewVegasEpic = GameRecommendation(
        id: "fallout-new-vegas-epic", title: "Fallout: New Vegas", version: 1,
        config: """
        # Madeira's recommended settings for Fallout: New Vegas (Epic).
        # Reset to Recommended, at the bottom of the game's settings, brings them back.
        env.MADEIRA_EC_HOOK_TRACE = 0
        env.MADEIRA_EPIC_PROGRAM = FalloutNV.exe
        """,
        olderNvidia: true)

    /// (dead-space-pso-blob) Dead Space (2023): answer GetCachedBlob (the "DirectX Error" box is
    /// gone in a player's build 221 log). Version 2 (dead-space-black-probe): the game draws but the
    /// screen stays black; d3d12-black-probe logs where the picture is lost. Log lines only.
    static let deadSpace2023 = GameRecommendation(
        id: "dead-space-2023", title: "Dead Space", version: 2,
        config: """
        # Madeira's recommended settings for Dead Space (2023).
        # Reset to Recommended, at the bottom of the game's settings, brings them back.
        env.MADEIRA_EC_HOOK_TRACE = 0
        d3d12-pso-cached-blob = 1
        d3d12-black-probe = 1
        """)

    /// A library entry's recommendation: the Desktop's is the standard list.
    static func recommendation(for entry: LibraryEntry) -> GameRecommendation? {
        if entry.desktop == true { return standard }
        // (duet-lists, Dec 23 2026) In every build: players on public builds stopped at the walls these two answer (Dead Space:
        // "unimplemented: ID3D12PipelineState::GetCachedBlob", then its DirectX Error box). Test builds only before.
        if entry.epicAppName == "5daeb974a22a435988892319b3a4f476" { return falloutNewVegasEpic }
        if entry.steamAppID == 1693980 { return deadSpace2023 }
        // (rocket-league-epic-list) Epic starts Rocket League through Launcher.exe, a name the program table cannot hold.
        if entry.epicAppName == rocketLeagueEpicAppName, rocketLeagueEnabled { return rocketLeagueEpic }
        let rec = recommendation(windowsPath: entry.windowsPath, steamAppID: entry.steamAppID)
        // (shared-configs) A game with only the standard list takes the settings other players
        // said work for it, once approved (SharedConfigs.swift). A list of its own always wins.
        if rec?.id == standard.id || rec?.id.hasPrefix("engine-") == true || isPorted(rec),   // (ported-lists) a shared list wins over a ported one
           let shared = SharedConfigs.recommendation(title: entry.title) { return shared }
        return rec
    }

    /// A library entry's recommendation, when one is due (see above). `new`: the entry
    /// is not in the library yet; it then also takes the fields of a list written for
    /// its game before (for an entry since removed). True when the entry's own fields
    /// changed, so the caller saves the entry.
    @discardableResult
    static func prepare(_ entry: inout LibraryEntry, new: Bool = false) -> Bool {
        let moved = BattleNet.moveOverwatchCard(&entry)   // (ow2-launcher-card)
        return prepareList(&entry, new: new) || moved
    }

    private static func prepareList(_ entry: inout LibraryEntry, new: Bool) -> Bool {
        stripLauncherNoCopy(windowsPath: entry.windowsPath, title: entry.title, rec: recommendation(for: entry))
        if let found = due(entry.windowsPath, recommendation(for: entry), ownLines: entry.config, title: entry.title),
           put(found.rec, to: entry.windowsPath, found.kind, title: entry.title, switches: new), found.kind == .firstSight {
            // A game already in the library keeps its own fields and switches (resolution,
            // FPS limit, AVX ...): the player may have set them. It gets the config file only;
            // Reset to Recommended brings the rest.
            guard new else {
                LogStore.shared.log("[recommended] \(entry.title): \(found.rec.id) v\(found.rec.version) config only; "
                                    + "the entry keeps its own fields and switches")
                return false
            }
            takeEntryFields(found.rec, &entry)
            return true
        }
        // After an update too: a new entry takes the list now recorded for its path.
        guard new, let mark = marks[entry.windowsPath.lowercased()], !mark.isEmpty,
              let rec = recommendation(for: entry), mark.hasPrefix(rec.id + "#") else { return false }
        takeEntryFields(rec, &entry)
        LogStore.shared.log("[recommended] \(entry.title): \(rec.id) v\(rec.version) fields for a new library entry")
        return true
    }

    /// [cyberpunk-strip-nocopy] Cyberpunk 2077's launcher (redprelauncher.exe) faults in PocoFoundation.dll
    /// (0xc0000005, read of 0x4) when its config carries `env.MADEIRA_X64_IMAGE_NOCOPY = 1` next to the pool lines
    /// (0.2.181 iPad16,8 log 14:12; 0.2.180 retests of Nov 28 the same). JITPoolAuto adds that line to any game whose
    /// JIT pool ran out, so a Cyberpunk config can still hold it from before list v2 (which has no NOCOPY and sets
    /// env.MADEIRA_JIT_POOL_AUTO = 0). For the Cyberpunk list only, and only when the config has the v2 pool lines
    /// (`pool-low = 1`), this removes that one line and sets MADEIRA_JIT_POOL_AUTO = 0 when the game has no value
    /// for it, so the auto-fixer does not write it back. Off (madeira.cfg): env.MADEIRA_STRIP_LAUNCHER_NOCOPY = 0.
    /// A NOCOPY line the player wrote on purpose is removed too: set the switch to 0 to keep it.
    static func stripLauncherNoCopy(windowsPath: String, title: String, rec: GameRecommendation?) {
        guard rec?.id == "cyberpunk-2077", MadeiraConfig.flag("MADEIRA_STRIP_LAUNCHER_NOCOPY") else { return }
        let file = GameProfile(windowsPath: windowsPath)
        let text = file.text
        let values = GameProfile.parse(text)
        guard values["pool-low"] == "1", values["env.MADEIRA_X64_IMAGE_NOCOPY"] == "1" else { return }
        // 183 review fix: spaces, tabs and a CRLF line end all count, so a line written by hand is matched too.
        var lines = text.components(separatedBy: "\n").filter {
            $0.filter { !$0.isWhitespace } != "env.MADEIRA_X64_IMAGE_NOCOPY=1"
        }
        if values["env.MADEIRA_JIT_POOL_AUTO"] == nil {
            while lines.last == "" { lines.removeLast() }
            lines.append("env.MADEIRA_JIT_POOL_AUTO = 0")
        }
        let out = lines.joined(separator: "\n")
        file.text = out
        // 183 review fix: check the parsed value, not the text, so a comment that names the key is no false error.
        guard GameProfile.parse(file.text)["env.MADEIRA_X64_IMAGE_NOCOPY"] != "1" else {
            LogStore.shared.log("[strip-nocopy] \(title): could not rewrite its config", level: .error)
            return
        }
        LogStore.shared.log("[strip-nocopy] \(title): removed env.MADEIRA_X64_IMAGE_NOCOPY = 1 (it crashes the launcher with the pool lines); off: env.MADEIRA_STRIP_LAUNCHER_NOCOPY = 0")
    }

    /// Game details › Reset to Recommended. Returns what was written; nil when the
    /// game has no recommendation and its config was emptied.
    @discardableResult
    static func reset(_ entry: inout LibraryEntry) -> GameRecommendation? {
        entry.config = nil
        RecommendedMerge.forget(windowsPath: entry.windowsPath)   // (recommended-merge) the list itself is written now
        guard let rec = recommendation(for: entry) else { clear(entry.windowsPath, title: entry.title); return nil }
        put(rec, to: entry.windowsPath, .reset, title: entry.title)
        takeEntryFields(rec, &entry)
        return rec
    }

    /// (shared-configs) Undo on "Madeira used shared settings": the standard list goes back, and
    /// the game keeps it as its own, so the shared list is never written again by itself
    /// (Reset to Recommended still brings it back).
    static func undoShared(windowsPath: String, title: String) {
        GameProfile(windowsPath: windowsPath).text = standard.fileText
        setMark("", windowsPath)
        LogStore.shared.log("[shared-configs] \(title): undo, standard list back; the shared list is one Reset to Recommended away")
    }

    /// The line under Reset to Recommended. `desktop`: the Desktop entry's page.
    static func note(_ rec: GameRecommendation?, desktop: Bool = false) -> String {
        guard let rec else { return "Madeira has no recommended settings for this game yet; resetting empties this game's config." }
        let lines = GameProfile.parse(rec.fileText).count
        if rec.id == standard.id {
            return (desktop ? "Madeira recommends its standard settings for the Desktop: "
                            : "Madeira has no list for this game yet, so it recommends its standard settings: ")
                + "\(lines) config line\(lines == 1 ? "" : "s") (the emulator's code-patch report off, without which many games "
                + "close at start). Resetting replaces "
                + (desktop ? "the Desktop's" : "this game's") + " config with them."
        }
        if SharedConfigs.isShared(rec) {
            return "Settings other players said work for \(rec.title), approved by Madeira: \(lines) config lines. "
                + "Resetting replaces this game's config with them."
        }
        let summary = rec.switchSummary
        let switches = summary.isEmpty ? "" : "; " + summary
        if isPorted(rec) {   // (ported-lists)
            return "Suggested settings for \(rec.title), not yet tested on Madeira: \(lines) config lines\(switches). Resetting replaces this game's config and these switches with them."
        }
        return "Madeira's recommended settings for \(rec.title): \(lines) config lines\(switches). Resetting replaces this game's config and these switches with them."
    }

    /// The question before a reset.
    static func question(_ rec: GameRecommendation?, desktop: Bool = false) -> String {
        guard let rec else { return "Madeira has no recommended settings for this game yet. Empty this game's config?" }
        if rec.id == standard.id {
            return "Replace \(desktop ? "the Desktop's" : "this game's") config with Madeira's standard settings? Changes you made to it are lost."
        }
        return "Replace this game's config and switches with Madeira's recommended settings for \(rec.title)? Changes you made to them are lost."
    }

    // MARK: -

    /// (recommended-after-get-help) What Madeira or Get Help added to the end of a config: from the first
    /// "# Get Help added these" or "# Added by Madeira:" comment to the end, kept exactly as it is (a line the
    /// player typed below that comment included). `base` is what stands above it, trailing blank lines dropped.
    /// A config with no such comment is all `base`, unchanged.
    static func splitAdded(_ text: String) -> (base: String, tail: String) {
        var rows = text.components(separatedBy: "\n")
        if rows.last == "" { rows.removeLast() }
        guard let i = rows.firstIndex(where: { isAddedHeader($0) }) else { return (text, "") }
        var head = Array(rows[..<i])
        while let last = head.last, last.trimmingCharacters(in: .whitespaces).isEmpty { head.removeLast() }
        return (head.isEmpty ? "" : head.joined(separator: "\n") + "\n", rows[i...].joined(separator: "\n") + "\n")
    }

    private static func isAddedHeader(_ row: String) -> Bool {
        let r = row.trimmingCharacters(in: .whitespaces)
        // (auto-lines-record) The record's auto-tune header is Madeira's tail too, like "# Added by Madeira:".
        return r.hasPrefix("# Get Help added these") || r.hasPrefix("# Added by Madeira:") || r.hasPrefix(GetHelpCore.autoTuneHeaderPrefix)
            // (hunt2-config-lines) A fix switched on from the game's page too: it kept newer lists out of the config.
            || (r.hasPrefix(GameFixToggles.header) && MadeiraConfig.flag("MADEIRA_HUNT2_CONFIG_LINES"))
    }

    private static func due(_ windowsPath: String, _ found: GameRecommendation?, ownLines: String?,
                            title: String) -> (rec: GameRecommendation, kind: Write)? {
        let mark = marks[windowsPath.lowercased()]
        guard let rec = found else { return nil }
        // (ported-lists) A ported list (not yet tested on Madeira) never replaces or adds to what a game has: a game
        // Madeira wrote the standard list or an engine preset for keeps it, and a config of the player's is not
        // merged into. Only a config a ported list itself wrote, unchanged, follows a newer version of that list.
        // Reset to Recommended is how a player takes the list.
        if isPorted(rec), let mark, !mark.hasPrefix(portedPrefix) { return nil }
        let text = GameProfile(windowsPath: windowsPath).text
        // (recommended-after-get-help) Get Help's and Madeira's own additions at the end do not count as the
        // player's config: the list is compared and written without them, and they are put back after it.
        let (base, tail) = splitAdded(text)
        if mark == "" {
            // Kept its own config at first sight. When all that is in it is Madeira's or Get Help's additions,
            // nothing of the player's is there to protect: the list is written as on first sight. A config the
            // player emptied has no additions and stays empty.
            guard base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (ownLines ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // (recommended-merge) Its own config: the lines of the list it lacks are added once per list version.
                RecommendedMerge.merge(rec, windowsPath: windowsPath, title: title, ownLines: ownLines, alreadyAtThisVersion: false)
                return nil
            }
            LogStore.shared.log("[recommended] \(title): only Get Help's or Madeira's own lines in the config; \(rec.id) v\(rec.version) goes in above them")
            return (rec: rec, kind: .firstSight)
        }
        if let mark {
            // Written before: a newer list replaces it while the file above the additions is exactly what was written.
            guard mark != stamp(rec), mark.hasSuffix("#" + fileHash(base)) else {
                // (recommended-merge) The player changed the file (or it is this list version already): missing lines only.
                if isPorted(rec) { return nil }   // (ported-lists) nothing is merged into a player's config
                RecommendedMerge.merge(rec, windowsPath: windowsPath, title: title, ownLines: ownLines,
                                       alreadyAtThisVersion: mark == stamp(rec),
                                       writtenVersion: mark.hasPrefix(rec.id + "#") ? mark.split(separator: "#").dropFirst().first.flatMap { Int($0) } : nil)
                return nil
            }
            // The standard list gives way to the game's own list as on first sight, switches too.
            let fromStandard = (mark.hasPrefix(standard.id + "#") || mark.hasPrefix("engine-"))
                && rec.id != standard.id && !rec.id.hasPrefix("engine-")
            return (rec: rec, kind: fromStandard ? Write.firstSight : Write.updated)
        }
        if !(base + (ownLines ?? "")).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // First seen with a config of its own: it stays, now and later.
            setMark("", windowsPath)
            LogStore.shared.log("[recommended] \(title): keeps its own config; \(rec.id) v\(rec.version) is one Reset to Recommended away")
            if isPorted(rec) { return nil }   // (ported-lists) nothing is merged into a player's config
            RecommendedMerge.merge(rec, windowsPath: windowsPath, title: title, ownLines: ownLines, alreadyAtThisVersion: false)   // (recommended-merge)
            return nil
        }
        return (rec: rec, kind: .firstSight)
    }

    /// The config file, and on first sight or a reset the switches LibraryPrefs keeps for
    /// the game's path: AVX, NVIDIA, the older NVIDIA card and Wine's C++ runtime.
    @discardableResult
    private static func put(_ rec: GameRecommendation, to windowsPath: String, _ kind: Write, title: String,
                            switches: Bool = true) -> Bool {
        let file = GameProfile(windowsPath: windowsPath)
        // (recommended-after-get-help) Madeira's and Get Help's additions stay, below the list. A reset writes the list alone.
        let tail = kind == .reset ? "" : splitAdded(file.text).tail
        // (rocket-league-swap-floor) A kept line the list names as wrong is put right too: it stands below the list, so it would win.
        let kept = RecommendedMerge.enabled ? RecommendedMerge.correcting(rec.wrongLines, recommended: rec.fileText, in: tail).text : tail
        let want = kept.isEmpty ? rec.fileText : rec.fileText + "\n" + kept
        file.text = want
        guard file.text == want else {
            LogStore.shared.log("[recommended] \(title): could not write \(rec.id)", level: .error)
            return false
        }
        if kind != .updated && switches {
            if let on = rec.avx { LibraryPrefs.setAVX(on, for: windowsPath) }
            if let on = rec.nvidia { LibraryPrefs.setNvidia(on, for: windowsPath) }
            if let on = rec.olderNvidia { LibraryPrefs.setOlderNvidia(on, for: windowsPath) }
            if let on = rec.wineVCRT { LibraryPrefs.setWineVCRT(on, for: windowsPath) }
        }
        setMark(stamp(rec), windowsPath)
        LogStore.shared.log("[recommended] \(title): \(rec.id) v\(rec.version) written (\(kind.rawValue))")
        // (shared-configs) Written by itself: ask Keep or Undo (SharedConfigsNotice).
        if kind != .reset, SharedConfigs.isShared(rec) { SharedConfigs.applied(title: title, windowsPath: windowsPath) }
        return true
    }

    private static func clear(_ windowsPath: String, title: String) {
        GameProfile(windowsPath: windowsPath).text = ""
        setMark(nil, windowsPath)
        LogStore.shared.log("[recommended] \(title): none for this game; its config was emptied (reset)")
    }

    /// The switches a library entry keeps itself.
    private static func takeEntryFields(_ rec: GameRecommendation, _ entry: inout LibraryEntry) {
        if let on = rec.fastSync { entry.fastSync = on }
        if let on = rec.semaphoreFastPath { entry.semaphoreFastPath = on }
        if let mode = rec.fpsMode { entry.fpsMode = mode }
        if let size = rec.resolution {
            // This screen's shape at 720 lines; a screen whose default has them keeps its own.
            // Foldables: a foldable stores the token and resolves it for the screen the game starts on.
            if size != GameRecommendation.screen720 { entry.resolution = size }
            else if ResolutionChoices.severalScreens { entry.resolution = ResolutionChoices.screen720Token }
            else if let lines720 = ResolutionChoices.screen720Value { entry.resolution = lines720 }
        }
        if let mode = rec.display { entry.display = mode == DisplayMode.fit.rawValue ? nil : mode }
        if let mode = rec.launchMode { entry.launchMode = mode == "desktop" ? mode : nil }
        if let on = rec.startServices { entry.startServices = on ? true : nil }
        if let args = rec.programArgumentsHere { entry.arguments = args }   // (phone-list-lines) an iPhone takes phoneProgramArguments
        // (grounded-direct-start) "The game" starts this program without Steam; Steam games only, and only when
        // the program is in the install folder (a missing one leaves Madeira Dock). Off: env.MADEIRA_REC_STEAM_DIRECT = 0.
        if let program = rec.steamDirectProgram, entry.steamAppID != nil, SteamSignIn.flag("MADEIRA_REC_STEAM_DIRECT", default: true) {
            let root = LibraryEntry.hostURL(ofWindowsPath: entry.windowsPath)
            if let root, let spelled = SteamDirectStart.onDisk(program, in: root, directory: false) {
                entry.steamStart = SteamDirectStart.mode
                entry.steamProgram = spelled   // as spelt on disk
                entry.steamProgramSource = "choice"
                entry.steamProgramArguments = nil
                entry.steamProgramFolder = nil
                LogStore.shared.log("[recommended] \(entry.title): starts \(program) directly (Start with: The game)")
            } else {
                LogStore.shared.log("[recommended] \(entry.title): \(program) not in the install folder; Madeira Dock stays")
            }
        }
    }

    private static var marks: [String: String] {
        (UserDefaults.standard.dictionary(forKey: appliedKey) as? [String: String]) ?? [:]
    }

    private static func setMark(_ value: String?, _ windowsPath: String) {
        var all = marks
        all[windowsPath.lowercased()] = value
        UserDefaults.standard.set(all, forKey: appliedKey)
    }

    private static func stamp(_ rec: GameRecommendation) -> String { "\(rec.id)#\(rec.version)#\(fileHash(rec.fileText))" }

    private static func fileHash(_ text: String) -> String { String(LibraryPrefs.stableHash(text), radix: 16) }

    /// Whether a C:\ path exists in drive_c; the name's case does not matter, as on Windows.
    static func driveFileExists(_ windowsPath: String) -> Bool {
        let path = windowsPath.replacingOccurrences(of: "\\", with: "/")
        guard path.lowercased().hasPrefix("c:/") else { return false }
        let url = LibraryModel.drive.appendingPathComponent(String(path.dropFirst(3)))
        let name = url.lastPathComponent.lowercased()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return names.contains { $0.lowercased() == name }
    }
}
