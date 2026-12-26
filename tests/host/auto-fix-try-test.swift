// (auto-fix-try, Dec 24 2026) Host test: which fix auto-fix tries first, what it never tries by itself, and when it keeps one.
// Build: mkdir -p /tmp/t && cp tests/host/auto-fix-try-test.swift /tmp/t/main.swift && swiftc app/Madeira/AutoTuneCore.swift /tmp/t/main.swift -o /tmp/aft && /tmp/aft
import Foundation

var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
typealias Core = AutoTuneCore

func rule(_ id: String, _ all: [String], _ key: String = "env.MADEIRA_X", proof: String? = "line") -> Core.Rule {
    Core.Rule(id: id, when: ["crashed"], all: all, none: nil, lines: [.init(key: key, value: "1", plain: "p")], fromBuild: nil, untilBuild: nil,
              reason: "r", evidence: ["e"], proof: proof)
}
func scan(_ lines: [String], _ rules: [Core.Rule]) -> Core.Scan { var s = Core.Scan(rules: rules); lines.forEach { s.feed($0) }; return s }

// Order: proven, then more log lines asked for, then the table.
let one = rule("one", ["a"]), two = rule("two", ["a", "b"], "env.MADEIRA_Y"), proven = rule("proven", ["a"], "env.MADEIRA_Z", proof: "fix"), late = rule("late", ["a"], "env.MADEIRA_W")
let sorted = Core.likeliestFirst([one, late, two, proven])
check(sorted.map(\.id) == ["proven", "two", "one", "late"], "likeliest first: \(sorted.map(\.id))")
let s = scan(["xx a 1", "yy b 2"], sorted)
func pick(_ tried: Set<String>, on: @escaping (String, String) -> Bool = { _, _ in false }) -> String? {
    Core.pick(sorted, scan: s, ending: .crashed, build: "0.3.4 (304)", config: [:], getHelpKeys: [], tried: tried, alreadyOn: on)?.id
}
check(pick([]) == "proven" && pick(["proven"]) == "two" && pick(["proven", "two"]) == "one" && pick(["proven", "two", "one", "late"]) == nil, "one after another, then none left")
check(pick([]) { k, _ in k == "env.MADEIRA_Z" } == "two", "a switch that is on already is not tried")
check(s.line(for: two) == "yy b 2", "the log line that shows the sign is kept")

// Never by itself.
check(Core.mayTryItself(proven, tryOn: false) && !Core.mayTryItself(one, tryOn: false) && Core.mayTryItself(one, tryOn: true), "off: proven fixes only; on: log-line fixes too")
for key in ["env.MADEIRA_CHILD_ARGS", "swap-mb", "vulkan", "gl-backend", "env.WINEDLLOVERRIDES", "env.MADEIRA_JIT_SHORTCUT", "env.MADEIRA_KILLLIST",
            "eco", "env.MADEIRA_POOL_HEAD_RESERVE_MB", "env.MADEIRA_AUDIO_MAX_CHANNELS", "default-buffer-swap", "fence-chain", "env.MADEIRA_IR_NO_BOUNDS_CHECK",
            "pso-parallel", "pso-lazy", "env.MADEIRA_CHILD_OWN_NTDLL", "env.MADEIRA_HEAL_OWNER", "env.MADEIRA_NTDLL_SYNC", "env.MADEIRA_SC_CEF_FLAGS"] {
    check(!Core.mayTryItself(rule("k", ["a"], key), tryOn: true), "never tried by itself: \(key)")
}

// Kept only if the game got further and the sign is gone.
let before = Core.Reach(seconds: 10, windowShown: false)
let trial = Core.State.Trial(rule: "one", appliedAt: Date(), before: before)
let clean = scan(["nothing"], sorted), same = scan(["xx a 1"], sorted)
func verdict(_ sec: Double, _ window: Bool, _ sc: Core.Scan?, _ end: Core.Ending = .crashed, on: Bool = true, _ t: Core.State.Trial = trial) -> Core.Verdict {
    Core.verdict(t, rule: one, ending: end, seconds: sec, windowShown: window, scan: sc, byReach: on)
}
func out(_ v: Core.Verdict) -> Bool { if case .takeOut = v { return true }; return false }
check(verdict(12, true, clean) == .keep, "a window where there was none: kept")
check(verdict(45, false, clean) == .keep, "45 s after 10 s: kept")
check(out(verdict(15, false, clean)), "15 s after 10 s: taken out")
check(out(verdict(90, true, same)), "the log line is still there: taken out")
check(out(verdict(90, true, nil)), "no log read: taken out")
check(out(verdict(90, true, clean, .killed)), "Madeira closed: taken out")
check(out(verdict(90, true, clean, on: false)), "switch off: any stop takes it out, as before")
check(out(verdict(90, true, clean, .crashed, .init(rule: "one", appliedAt: Date()))), "no run to compare with: taken out")
check(verdict(90, true, clean, .played) == .keep && verdict(20, true, clean, .played) == .wait, "a run that played is judged as before")
check(!Core.Reach(seconds: 200, windowShown: false).further(than: .init(seconds: 20, windowShown: true)), "a lost window is never further")
check(!Core.Reach(seconds: 230, windowShown: true).further(than: .init(seconds: 200, windowShown: true)), "230 s after 200 s is not further")

// (auto-fix-not-loaded) The game's program never loaded: Alan Wake Remastered, 0.3.6, the run after msvcp-calls-itself was applied.
let wild = rule("one", ["wild-exec"])
let never = scan([#"wine: failed to create main module for L"C:\\Program Files\\Epic Games\\AlanWakeRemastered\\Game_f_x64_EOS.exe", status c0000018"#], [wild])
let neverAndSign = scan(["[wild-exec] #1", #"wine: failed to create main module for L"C:\\g.exe", status c0000018"#], [wild])
let otherStatus = scan([#"wine: failed to create main module for L"C:\\g.exe", status c0000135"#], [wild])
func loaded(_ s: Core.Scan, unclear: Int = 0, on: Bool = true) -> Core.Verdict {
    var t = Core.State.Trial(rule: "one", appliedAt: Date()); t.unclear = unclear
    return Core.verdict(t, rule: wild, ending: .crashed, seconds: 6, windowShown: false, scan: s, keepFurther: true, byReach: true, notLoaded: on)
}
check(never.notLoaded && !otherStatus.notLoaded, "the line is read, for that status only")
check(loaded(never) == .wait && loaded(never, unclear: 1) == .wait, "never loaded: the fix stays for the next run")
check(out(loaded(never, unclear: 2)), "three such runs in a row end the trial")
check(out(loaded(neverAndSign)) && out(loaded(otherStatus)), "the rule's own sign, or another load error: taken out")
check(out(loaded(never, on: false)), "switch off: taken out, as before")

// State files from before this change still read, and new fields survive a round trip.
let old = #"{"tried":["x"],"kept":[],"trial":{"rule":"one","appliedAt":0}}"#
let st = try? JSONDecoder().decode(Core.State.self, from: Data(old.utf8))
check(st?.tried == ["x"] && st?.trial?.rule == "one" && st?.trial?.before == nil && st?.last == nil, "an older state file reads")
if var n = st { n.trial?.before = before; n.last = before
    let back = (try? JSONEncoder().encode(n)).flatMap { try? JSONDecoder().decode(Core.State.self, from: $0) }
    check(back == n, "the new fields are kept in the file") }

// The shipped table: every log-line rule is in one of the two groups, and there are some of each.
let table = Core.logRules(from: Data(Core.logRulesJSON.utf8), taken: Set(Core.builtIn.rules.map(\.id))).rules
let itself = table.filter { Core.mayTryItself($0, tryOn: true) }
print("table: \(table.count) rules, \(itself.count) may be tried by themselves, \(table.count - itself.count) only by the tap")
check(!itself.isEmpty && itself.count < table.count, "the shipped table has both kinds")
print(bad == 0 ? "ALL PASS" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)
