//
//  AutoTune.swift
//  Madeira
//
//  (auto-tune) After a game crashes, or Madeira closed while it ran, read that run's log and
//  find one rule (AutoTuneCore) worth a try. Step 2 only gets it ready: the offer is kept for
//  the game and logged, nothing is changed. The card that asks the player ("Try it next
//  start" / "Not now") is step 3 and calls `tryNextStart`. A fix that was tried is judged by
//  the next run: it stays only if the game played and its log lines are gone, else its lines
//  come out again through Get Help's shared Undo.
//
//  Off by default: env.MADEIRA_AUTO_TUNE = 1 turns it on. Needs the log trail (LogTrail, on by
//  default). Every change goes through GetHelp.apply / GetHelp.undoAutoTune (one writer, one record).
//

import Foundation

enum AutoTune {
    // (auto-fix) On by default from 183: it only reads the run's log and keeps an offer; nothing is written until the
    // player taps "Fix this game" (or JITPoolAuto, which has always written by itself, is judged by the next run).
    // env.MADEIRA_AUTO_TUNE = 0 turns all of it off.
    static let enabled = MadeiraConfig.flag("MADEIRA_AUTO_TUNE", fallback: true)
    /// (auto-fix) env.MADEIRA_AUTO_FIX_TWICE = 0: offer a rule the first time a run fits it, not the second.
    static let needTwice = MadeiraConfig.flag("MADEIRA_AUTO_FIX_TWICE", fallback: true)

    /// (auto-fix) When this app process started. The JIT pool is sized once per process, so jit-pool-auto's lines
    /// only take effect after Madeira is reopened: a run in the same process must not judge them. nil if the
    /// kernel does not say (then every later run judges, as before).
    static let processStarted: Date? = {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, kp.kp_proc.p_un.__p_starttime.tv_sec > 0 else { return nil }
        let tv = kp.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000)
    }()

    /// (auto-fix) True when this game tried rule `id` and it came out again (a failed trial, Undo, or the player
    /// took the lines out). JITPoolAuto then does not write the same lines back by itself.
    static func triedAndOut(_ id: String, windowsPath: String) -> Bool {
        enabled && state(windowsPath).tried.contains(id)
    }

    /// (auto-fix-keep-further) env.MADEIRA_AUTO_FIX_KEEP_FURTHER = 1, off by default: the game's own config first,
    /// then this process's environment (game-fixes-auto sets it there for the games it was written for), then
    /// madeira.cfg. Only "1" turns it on; "0" in the game's own config turns it off for that game.
    static func keepFurther(_ windowsPath: String) -> Bool {
        let name = "MADEIRA_AUTO_FIX_KEEP_FURTHER"
        let value = GameProfile(windowsPath: windowsPath).values["env." + name]
            ?? getenv(name).map { String(cString: $0) }
            ?? MadeiraConfig.get("env." + name)
        return value == "1"
    }

    /// (auto-fix-keep-further) JITPoolAuto asks this when rule `id` was tried and came out. With the switch on for
    /// the game, the rule goes back to "not tried" once, so its lines are written again and the next run judges them
    /// by the new verdict (a game whose lines came out before this fix would otherwise never get them back).
    /// False: the switch is off, or the one retry was used.
    static func retryOnce(_ id: String, windowsPath: String, title: String) -> Bool {
        var s = state(windowsPath)
        guard enabled, keepFurther(windowsPath), s.trial == nil, s.tried.contains(id), !s.retried.contains(id) else { return false }
        s.tried.removeAll { $0 == id }
        s.retried.append(id)
        save(s, windowsPath)
        LogStore.shared.log("[auto-fix] rev=keep-further-1 \(title): \(id) came out before; it is tried once more (env.MADEIRA_AUTO_FIX_KEEP_FURTHER = 0 turns this off)")
        return true
    }

    /// (auto-fix-try) env.MADEIRA_AUTO_FIX_TRY = 0: one offer at a time in table order, kept only after 60 s of play, as before.
    /// On: likeliest fix first, kept when the game got further than before it, and the next one is ready as soon as one is
    /// taken out. With env.MADEIRA_AUTO_FIX_SELF (on by default) it also tries, by itself, fixes whose log line is proven but which were not
    /// tested on a device, except AutoTuneCore.neverTry.
    static let tryOn = MadeiraConfig.flag("MADEIRA_AUTO_FIX_TRY", fallback: true)

    private static let queue = DispatchQueue(label: "madeira.auto-tune", qos: .utility)
    /// "<offset> <start time>" in one value, so a reader never pairs one run's offset with another's time.
    private static let markKey = "autoTune.runMark"
    private static func mark() -> (offset: UInt64, at: Double)? {
        guard let parts = UserDefaults.standard.string(forKey: markKey)?.split(separator: " "), parts.count == 2,
              let offset = UInt64(parts[0]), let at = Double(parts[1]), at > 0 else { return nil }
        return (offset, at)
    }

    static var logURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("madeira-log.txt")
    }
    static var previousLogURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("madeira-log.prev.txt")
    }

    /// Beside the game's config: <hash>.auto-tune.json.
    static func stateURL(_ windowsPath: String) -> URL? {
        GameProfile(windowsPath: windowsPath).url?.deletingPathExtension().appendingPathExtension("auto-tune.json")
    }
    static func state(_ windowsPath: String) -> AutoTuneCore.State {
        guard let url = stateURL(windowsPath), let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(AutoTuneCore.State.self, from: data) else { return AutoTuneCore.State() }
        return s
    }
    private static func save(_ s: AutoTuneCore.State, _ windowsPath: String) {
        guard let url = stateURL(windowsPath) else { return }
        if s == AutoTuneCore.State() { try? FileManager.default.removeItem(at: url); return }
        if let data = try? JSONEncoder().encode(s) { try? data.write(to: url, options: .atomic) }
    }

    /// (auto-fix-log-rules, the maintainer Dec 18) Get Help's log rules (fixbook/log-rules.json, copied into this build) join
    /// the built-in table, after it. A rule whose fix is device-proven ("proof": "fix") may be applied by itself
    /// (auto-fix-self); every other one only by the Fix this game tap. env.MADEIRA_AUTO_FIX_LOG_RULES = 0: built-in rules only.
    static let logRulesOn = MadeiraConfig.flag("MADEIRA_AUTO_FIX_LOG_RULES", fallback: true)

    /// (worked-settings, the maintainer Dec 25) Settings that already worked on the same game with the same chip and memory, used after a
    /// game stopped and no log rule fits. Two or more players: tried by itself, like any auto-fix. One player: only the Fix this
    /// game tap applies them. A line in the game's own config or in madeira.cfg always wins. env.MADEIRA_WORKED_SETTINGS = 0: none.
    /// The table is the newest one kept from the Get Help server, else this build's own.
    static let workedOn = MadeiraConfig.flag("MADEIRA_WORKED_SETTINGS", fallback: true)
    private static func workedRules(taken: Set<String>) -> [AutoTuneCore.Rule] {
        guard workedOn else { return [] }
        let own = AutoTuneCore.workedFile(from: Data(AutoTuneCore.workedJSON.utf8)), kept = RemoteWorked.newerThan(own)
        guard let file = kept ?? own else { LogStore.shared.log("[worked-settings] no table this build can read"); return [] }
        let machine = DeviceDiagnostics.machine()
        let worked = AutoTuneCore.workedRules(file, device: machine, ramMB: Int(ProcessInfo.processInfo.physicalMemory >> 20),
                                              phone: machine.hasPrefix("iPad") ? "iPad" : "iPhone", taken: taken)
        for why in worked.refused { LogStore.shared.log("[worked-settings] left out: \(why)") }
        LogStore.shared.log("[worked-settings] \(worked.rules.count) games with settings that worked on this chip and memory (\(worked.rules.filter { ($0.players ?? 0) > 1 }.count) tried by itself); table of \(file.made.prefix(10)), \(kept == nil ? "from this build" : "from the server")")
        return worked.rules
    }

    /// The table, once; refused rules are logged.
    static let rules: [AutoTuneCore.Rule] = {
        let loaded = AutoTuneCore.builtIn
        for why in loaded.refused { LogStore.shared.log("[auto-tune] rule left out: \(why)", level: .error) }
        guard enabled, logRulesOn else { return loaded.rules }
        let logRules = AutoTuneCore.logRules(from: Data(AutoTuneCore.logRulesJSON.utf8), taken: Set(loaded.rules.map(\.id)))
        for why in logRules.refused { LogStore.shared.log("[auto-fix] log rule left out: \(why)") }
        LogStore.shared.log("[auto-fix] \(logRules.rules.count) Get Help log rules loaded (\(logRules.rules.filter(\.tapOnly).count) only by the Fix this game tap)")
        return loaded.rules + (tryOn ? AutoTuneCore.likeliestFirst(logRules.rules) : logRules.rules) + workedRules(taken: Set((loaded.rules + logRules.rules).map(\.id)))
    }()

    // MARK: Hooks (LogTrail)

    /// Play (LogTrail.play), or a session that starts without Play (LogTrail.began, a Madeira Dock
    /// start): where this run starts in madeira-log.txt, and when. LogTrail's open-run marker carries
    /// both too (`markerLines`), so a run Madeira did not live through is found at the next start.
    static func play() {
        guard enabled, let url = logURL else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
        UserDefaults.standard.set("\(size) \(Date().timeIntervalSince1970)", forKey: markKey)
    }

    /// For madeira-trail-open.txt (LogTrail.Session.saveMarker): this run's log position.
    static func markerLines() -> [String] {
        guard enabled, let m = mark() else { return [] }
        // (auto-fix) auto-tune-proc: the app process this run ran in, for a run judged after Madeira is reopened.
        return ["auto-tune-offset=\(m.offset)", "auto-tune-at=\(m.at)"]
            + (processStarted.map { ["auto-tune-proc=\($0.timeIntervalSince1970)"] } ?? [])
    }

    /// This run's start in the log, only when play() marked this run (within 10 s of its start).
    private static func offset(for started: Date) -> UInt64? {
        guard let m = mark(), abs(started.timeIntervalSince1970 - m.at) < 10 else { return nil }
        return m.offset
    }

    /// LogTrail.finished: the run is over and its [game-end] line is written.
    static func ended(title: String, windowsPath: String?, started: Date, seconds: Double, windowShown: Bool, ending: AutoTuneCore.Ending) {
        guard enabled, let windowsPath, !windowsPath.isEmpty, let url = logURL else { return }
        LogStore.shared.flushRepeats()
        guard let offset = offset(for: started) else {
            LogStore.shared.log("[auto-tune] \(title): this run's place in the log is not known; not read")
            return
        }
        // Now, before GetHelpCenter.gameFinished's main-queue block can end Get Help's own check.
        let busy = GetHelp.fixChecks[windowsPath] != nil
        judge(title: title, windowsPath: windowsPath, started: started, seconds: seconds, windowShown: windowShown,
              ending: ending, log: url, offset: offset, getHelpBusy: busy, runProcess: processStarted)
    }

    /// LogTrail.reportLastRun: Madeira closed while the game ran in the foreground; its log is now madeira-log.prev.txt.
    /// `fields`: the open-run marker's lines; its auto-tune-offset / auto-tune-at say where that run starts.
    static func lastRunKilled(title: String, windowsPath: String?, fields: [String: String]) {
        guard enabled, let windowsPath, !windowsPath.isEmpty, let url = previousLogURL else { return }
        guard let offset = fields["auto-tune-offset"].flatMap(UInt64.init), let at = fields["auto-tune-at"].flatMap(Double.init), at > 0 else {
            LogStore.shared.log("[auto-tune] \(title): the last run's place in the log is not known; not read")
            return
        }
        let busy = GetHelp.fixChecks[windowsPath] != nil
        // (launch-logs) reads that log, so not before the library is on screen
        LaunchLogs.whenShown {
            judge(title: title, windowsPath: windowsPath, started: Date(timeIntervalSince1970: at), seconds: 0, windowShown: false,
                  ending: .killed, log: url, offset: offset, getHelpBusy: busy,
                  runProcess: fields["auto-tune-proc"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) })
        }
    }

    private static func judge(title: String, windowsPath: String, started: Date, seconds: Double, windowShown: Bool,
                              ending: AutoTuneCore.Ending, log url: URL, offset: UInt64, getHelpBusy busy: Bool,
                              runProcess: Date?) {
        let rules = Self.rules
        queue.async {
            // (auto-fix-log-rules) Get Help's reports start with "Game in this report: <name>" and some log rules look for it.
            let scan: AutoTuneCore.Scan? = {
                // (auto-fix-fast-scan) 0: every pattern on every line, as before.
                var s = AutoTuneCore.scan(fileAt: url, from: offset, rules: rules, fast: MadeiraConfig.flag("MADEIRA_AUTO_FIX_FAST_SCAN", fallback: true))
                s?.feed("Game in this report: \(title)")
                if workedOn { s?.feed(AutoTuneCore.workedLine(title: title)) }   // (worked-settings)
                // Two rules pick by build from the report's "Build:" line; a run's own part of the log has none.
                if MadeiraConfig.flag("MADEIRA_HELP_SIGNING_TIDY") { s?.feed("Build: \(BuildStamp.text)") }
                // (small-phone-memory) The rules that pick by phone read the report's "Device:" line, which the log itself never has.
                // Fed on 4 GB devices only, so nothing changes for the others.
                if let device = AutoTuneCore.smallDeviceLine(machine: DeviceDiagnostics.machine(), ramMB: Int(ProcessInfo.processInfo.physicalMemory >> 20)),
                   MadeiraConfig.flag("MADEIRA_AUTO_FIX_SMALL_PHONE", fallback: true) { s?.feed(device) }
                return s
            }()
            DispatchQueue.main.async {
                var s = state(windowsPath)
                let record = GetHelp.record(windowsPath)
                var tookOut = false   // (auto-fix-self) this run's verdict took a tried fix out again
                var failedFrom: AutoTuneCore.Reach?   // (auto-fix-try) how far the game got before the fix that was just taken out
                let reach = AutoTuneCore.Reach(seconds: seconds, windowShown: windowShown)
                // 0. The player took the lines out (Undo, Reset, by hand in the record): nothing to judge.
                if let trial = s.trial, !(record.map { GetHelpCore.blocks(of: $0).contains { $0.source == GetHelpCore.Source.autoTune(trial.rule).tag } } ?? false) {
                    s.tried.append(trial.rule); s.trial = nil
                    LogStore.shared.log("[auto-tune] \(trial.rule) for \(title): its lines were taken out already; not judged")
                }
                // 1. A fix that was tried: the run after its Apply judges it.
                // (auto-fix) runProcess: when the app process the judged run ran in started (nil: not known, judge as before).
                if let trial = s.trial, started > trial.appliedAt, rules.first(where: { $0.id == trial.rule })?.auto == true,
                   let runProcess, runProcess <= trial.appliedAt {
                    // (auto-fix) The run was in the app process that wrote the lines: its pool kept the old size.
                    LogStore.shared.log("[auto-fix] \(trial.rule) for \(title): not judged yet; it applies after Madeira is reopened")
                } else if let trial = s.trial, started > trial.appliedAt {
                    let rule = rules.first { $0.id == trial.rule }
                    let further = keepFurther(windowsPath)
                    switch AutoTuneCore.verdict(trial, rule: rule, ending: ending, seconds: seconds, windowShown: windowShown, scan: scan,
                                                keepFurther: further, byReach: tryOn,
                                                notLoaded: MadeiraConfig.flag("MADEIRA_AUTO_FIX_NOT_LOADED", fallback: true)) {   // default on; 0: judged as any other stop
                    case .keep:
                        s.kept.append(trial.rule); s.trial = nil
                        if ending == .crashed, let before = trial.before, rule?.auto != true {
                            // (auto-fix-try)
                            LogStore.shared.log("[auto-fix-try] kept \(trial.rule) for \(title): the game got further (before: \(before.words); now: \(reach.words)) and the rule's log lines are gone; this stop is another problem (env.MADEIRA_AUTO_FIX_TRY = 0 turns this off)")
                        } else if ending == .crashed {
                            // (auto-fix-keep-further) Only the new verdict keeps a rule after a run that stopped by itself.
                            LogStore.shared.log("[auto-tune] rev=keep-further-1 kept \(trial.rule) for \(title): the game stopped by itself after \(Int(seconds)) s, but a window showed and the rule's log lines are gone, so this stop is another problem (env.MADEIRA_AUTO_FIX_KEEP_FURTHER = 0 turns this off)")
                        } else {
                            LogStore.shared.log("[auto-tune] kept \(trial.rule) for \(title): it played \(Int(seconds)) s and the log lines are gone")
                        }
                    case .takeOut(let why):
                        GetHelp.undoAutoTune(windowsPath: windowsPath, title: title, rule: trial.rule)
                        failedFrom = trial.before   // (auto-fix-try)
                        s.tried.append(trial.rule); s.trial = nil
                        tookOut = true; clearSelfNote(windowsPath)   // (auto-fix-self) the card must not name a fix that is out
                        LogStore.shared.log("[auto-tune] took \(trial.rule) out for \(title): \(why)")
                    case .wait:
                        s.trial?.unclear += 1
                        LogStore.shared.log(ending == .crashed
                            ? "[auto-tune] \(trial.rule) for \(title): not judged, the game's program was never loaded in this run (env.MADEIRA_AUTO_FIX_NOT_LOADED = 0 turns this off)"
                            : "[auto-tune] \(trial.rule) for \(title): run too short to judge (\(Int(seconds)) s)")
                    }
                }
                // 2. A new offer, after a crash, when nothing is being tried and Get Help is not checking a fix of its own.
                // An older offer does not outlive a good run or Get Help's own check (the card must not show it then).
                if s.offer != nil, ending == .played || busy { s.offer = nil; s.offerAt = nil }
                if ending == .played { s.seen = nil }
                if tryOn, s.trial == nil, ending == .crashed {   // (auto-fix-try) .killed: how long it ran is not known
                    // After a fix that did not help, the better of the runs with and without it: one that hurt must not lower the bar.
                    if tookOut, let before = failedFrom, !reach.further(than: before) { s.last = before } else { s.last = reach }
                }
                else if ending != .crashed, s.trial == nil { s.last = nil }
                if s.trial == nil, ending != .played, let scan {
                    let helpKeys = record.map { r in
                        GetHelpCore.keys(GetHelpCore.blocks(of: r).filter { !GetHelpCore.Source(tag: $0.source).isAutoTune }.flatMap(\.added))
                    } ?? []
                    let config = GameProfile(windowsPath: windowsPath).values
                    // (worked-settings) Not when the player set one of the lines in madeira.cfg for every game.
                    let usable = rules.filter { rule in rule.players == nil || !rule.lines.contains { MadeiraConfig.get($0.key) != nil } }
                    // (auto-fix-try) A switch this process already has at that value (the game's own fixes, TestDefaults) is no fix to try.
                    let alreadyOn: (String, String) -> Bool = { key, value in
                        tryOn && key.hasPrefix("env.") && getenv(String(key.dropFirst(4))).map { String(cString: $0) } == value
                    }
                    if busy {
                        LogStore.shared.log("[auto-tune] \(title): Get Help is checking a fix of its own; no offer")
                    } else if let rule = AutoTuneCore.pick(usable, scan: scan, ending: ending, build: BuildStamp.text, config: config,
                                                           getHelpKeys: helpKeys, tried: Set(s.tried), title: title, alreadyOn: alreadyOn),
                              (rule.players ?? 1) < 2,   // (worked-settings) two players' settings do not wait for a second failed run
                              needTwice, !(tryOn && tookOut), s.seen != rule.id, s.offer != rule.id {
                        // (auto-fix) First time this run fits the rule: remember it, offer only if the next failed run fits it too.
                        s.seen = rule.id
                        LogStore.shared.log("[auto-fix] \(title): \(rule.id) fits this run; waiting for a second run that fails the same way")
                    } else if let rule = AutoTuneCore.pick(usable, scan: scan, ending: ending, build: BuildStamp.text, config: config,
                                                           getHelpKeys: helpKeys, tried: Set(s.tried), title: title, alreadyOn: alreadyOn) {
                        s.seen = nil
                        s.offer = rule.id; s.offerAt = Date()
                        LogStore.shared.log("[auto-tune] offer ready for \(title): \(rule.id) (\(rule.reason)) would add "
                                            + rule.lines.map { "\($0.key) = \($0.value)" }.joined(separator: "; "))
                        // (auto-fix-self) the maintainer, Dec 11: "I basically just want it to auto-fix things". The offer is
                        // applied at once as a trial (same writer, same record, same Undo), so the next start tries it
                        // and the run after judges it. env.MADEIRA_AUTO_FIX_SELF = 0, or the game's own switch on its
                        // Fixes page, keeps the old way (the player taps Fix this game).
                        // At most selfTries fixes that did not stay per game; after that only the Fix this game tap applies one.
                        // (auto-fix-log-rules) Only a rule whose fix is proven; any other waits for the tap.
                        if tryOn, let line = scan.line(for: rule) {
                            LogStore.shared.log("[auto-fix-try] \(title): why \(rule.id): this run's log has \"\(line)\"")
                        }
                        let byItself = AutoTuneCore.mayTryItself(rule, tryOn: tryOn)
                        if !byItself {
                            LogStore.shared.log("[auto-fix] \(title): \(rule.id) is not tried by itself; only the Fix this game tap applies it")
                        }
                        if selfApplies(windowsPath), s.tried.count < selfTries, byItself {
                            save(s, windowsPath)
                            if tryNextStart(windowsPath: windowsPath, title: title) {
                                s = state(windowsPath)
                                UserDefaults.standard.set(rule.id, forKey: selfNoteKey(windowsPath))
                                LogStore.shared.log("[auto-fix-self] \(title): applied \(rule.id) by itself for the next start")
                            } else {
                                s = state(windowsPath)
                            }
                        }
                    } else {
                        if s.offer != nil { s.offer = nil; s.offerAt = nil }
                        if rules.contains(where: { s.tried.contains($0.id) && $0.when.contains(ending.rawValue) && scan.showsSign($0) }) {
                            LogStore.shared.log("[auto-tune] \(title): the rules for this are used up; Get Help is next")
                        } else {
                            LogStore.shared.log("[auto-tune] \(title): no rule fits this run (\(scan.lines) log lines read)")
                        }
                    }
                }
                save(s, windowsPath)
                // (stopped-fix) The "Stopped" box was set up before this scan finished: let it catch up with the offer.
                // (auto-fix-self) A fix Madeira tried did not help and nothing else is on trial: Get Help opens in place
                // of the Stopped box (the maintainer's plan, Dec 11: "undo if not ... open Get Help").
                let toHelp = tookOut && s.trial == nil && selfApplies(windowsPath)
                MainActor.assumeIsolated {
                    if toHelp { GetHelpCenter.shared.autoFixDidNotHelp(windowsPath) }
                    else { GetHelpCenter.shared.autoTuneJudged(windowsPath) }
                }
            }
        }
    }

    /// (stopped-fix) Posted with the game's windowsPath as object after Fix this game changed its config outside
    /// the game page (the Stopped box), so an open page reloads its config text and does not write the old one back.
    static let configChanged = Notification.Name("madeiraAutoTuneConfigChanged")

    // MARK: The card's buttons (step 3)

    /// "Try it next start": adds the offered rule's lines through Get Help's writer.
    @discardableResult
    static func tryNextStart(windowsPath: String, title: String) -> Bool {
        var s = state(windowsPath)
        guard enabled, s.trial == nil, let id = s.offer, let rule = rules.first(where: { $0.id == id }) else { return false }
        let lines = rule.lines.map { GetHelpCore.ConfigLine(key: $0.key, value: $0.value, plain: $0.plain) }
        s.offer = nil; s.offerAt = nil
        switch GetHelp.apply(lines, windowsPath: windowsPath, title: title, source: .autoTune(rule.id)) {
        case .added:
            s.trial = .init(rule: rule.id, appliedAt: Date(), before: s.last)
            LogStore.shared.log("[auto-tune] trying \(rule.id) for \(title) at the next start")
        case .already, .failed, .removed:
            s.tried.append(rule.id)
            LogStore.shared.log("[auto-tune] \(rule.id) for \(title): nothing was added", level: .error)
        }
        save(s, windowsPath)
        return s.trial != nil
    }

    /// (auto-fix) JITPoolAuto just wrote its two lines (as block "auto-tune:jit-pool-auto", fix auto-lines-record):
    /// the next run judges them like any trial, and they come out again if the game still fails. No-op when
    /// auto-tune is off, a trial runs already, or the record has no such block (step 0 of `judge` then drops the trial).
    static func startTrial(rule id: String, windowsPath: String, title: String) {
        var s = state(windowsPath)
        guard enabled, s.trial == nil, !s.tried.contains(id), rules.contains(where: { $0.id == id }) else { return }
        s.trial = .init(rule: id, appliedAt: Date())
        save(s, windowsPath)
        // (auto-fix-self) JITPoolAuto wrote by itself too: the game page says so, with Undo.
        if selfOn { UserDefaults.standard.set(id, forKey: selfNoteKey(windowsPath)) }
        LogStore.shared.log("[auto-fix] \(title): \(id) will be judged by the next run")
    }

    /// "Not now": the offer goes; the rule may be offered again after another crash like it.
    static func notNow(windowsPath: String) {
        var s = state(windowsPath)
        guard s.offer != nil else { return }
        s.offer = nil; s.offerAt = nil
        save(s, windowsPath)
        LogStore.shared.log("[auto-tune] offer: not now")
    }

    // MARK: Fixes by itself (auto-fix-self)

    /// (auto-fix-self) Global switch, default ON from build 237 (the maintainer's call, Dec 23; off in 201 to 236): a fix
    /// Madeira knows is applied by itself after the second failed run like it (needTwice), instead of waiting for a
    /// tap. env.MADEIRA_AUTO_FIX_SELF = 0: tap only, as before.
    static let selfOn = MadeiraConfig.flag("MADEIRA_AUTO_FIX_SELF", fallback: true)
    /// (auto-fix-self) How many fixes that did not stay Madeira applies by itself for one game before it stops trying.
    static let selfTries = 3
    private static func selfOffKey(_ windowsPath: String) -> String { "autoFixSelf.off." + windowsPath.lowercased() }
    private static func selfNoteKey(_ windowsPath: String) -> String { "autoFixSelf.note." + windowsPath.lowercased() }
    /// This game's own switch (Game details › Fixes › Fix this game automatically). On unless the player turned it off.
    static func selfEnabled(_ windowsPath: String) -> Bool { !UserDefaults.standard.bool(forKey: selfOffKey(windowsPath)) }
    static func setSelfEnabled(_ on: Bool, _ windowsPath: String) {
        UserDefaults.standard.set(!on, forKey: selfOffKey(windowsPath))
        LogStore.shared.log("[auto-fix-self] this game's switch: \(on ? "on" : "off")")
    }
    static func selfApplies(_ windowsPath: String) -> Bool { enabled && selfOn && selfEnabled(windowsPath) }
    /// The rule Madeira applied by itself and has not been seen on the game page yet, with its plain reason, for the
    /// "Madeira fixed something" card. Gone after Undo, a failed trial, or once the player closed the card.
    static func selfNote(_ windowsPath: String) -> AutoTuneCore.Rule? {
        guard let id = UserDefaults.standard.string(forKey: selfNoteKey(windowsPath)),
              !addedLines(windowsPath).isEmpty else { return nil }
        return rules.first { $0.id == id }
    }
    static func clearSelfNote(_ windowsPath: String) { UserDefaults.standard.removeObject(forKey: selfNoteKey(windowsPath)) }

    // MARK: Fix this game (auto-fix)

    /// What one tap on "Fix this game" did.
    enum FixResult: Equatable {
        /// These lines were added to the game's config; the next start tries them.
        case applied([String])
        /// A fix is on trial already: play the game once so it can be judged first.
        case trying(String)
        /// Nothing known to try for this game (Get Help is next).
        case nothing
    }

    /// The offer waiting for this game, if any (what the button would apply).
    static func pendingOffer(_ windowsPath: String) -> AutoTuneCore.Rule? {
        let s = state(windowsPath)
        guard enabled, s.trial == nil, let id = s.offer else { return nil }
        return rules.first { $0.id == id }
    }

    /// One tap: applies the waiting offer through Get Help's shared writer (same record, same Undo), as a trial.
    /// Never applies anything without this tap. The next run judges it; if it fails the same way the lines come out
    /// and the next rule that fits is offered after the following failed run.
    static func fixThisGame(windowsPath: String, title: String) -> FixResult {
        let s = state(windowsPath)
        if let t = s.trial { return .trying(t.rule) }
        guard let rule = pendingOffer(windowsPath) else { return .nothing }
        guard tryNextStart(windowsPath: windowsPath, title: title) else { return .nothing }
        LogStore.shared.log("[auto-fix] \(title): Fix this game applied \(rule.id)")
        if rule.players != nil { UserDefaults.standard.set(rule.id, forKey: selfNoteKey(windowsPath)) }   // (worked-settings) the game page shows the lines, with Undo
        return .applied(rule.lines.map { "\($0.key) = \($0.value)" })
    }

    /// The lines auto-fix / auto-tune added to this game and not yet taken out (for the "what changed" list).
    static func addedLines(_ windowsPath: String) -> [String] {
        guard let record = GetHelp.record(windowsPath) else { return [] }
        return GetHelpCore.blocks(of: record).filter { GetHelpCore.Source(tag: $0.source).isAutoTune }
            .flatMap(\.added).filter { !$0.hasPrefix("#") }
    }

    /// Undo: takes every auto-tune / auto-fix line out again (Get Help's stay), ends the trial and offers nothing
    /// again for the rules that were in. True when something was taken out.
    @discardableResult
    static func undoAutoFix(windowsPath: String, title: String) -> Bool {
        var s = state(windowsPath)
        let record = GetHelp.record(windowsPath)
        let ids = Set((record.map { GetHelpCore.blocks(of: $0) } ?? []).compactMap { b -> String? in
            if case .autoTune(let id) = GetHelpCore.Source(tag: b.source) { return id }; return nil
        })
        let out = GetHelp.undoAutoTune(windowsPath: windowsPath, title: title)
        s.tried.append(contentsOf: ids.filter { !s.tried.contains($0) })
        s.trial = nil; s.offer = nil; s.offerAt = nil; s.seen = nil
        save(s, windowsPath)
        clearSelfNote(windowsPath)   // (auto-fix-self)
        LogStore.shared.log("[auto-fix] \(title): Undo took out \(ids.sorted().joined(separator: ", ")) (\(out ? "lines removed" : "nothing to remove"))")
        return out
    }
}
