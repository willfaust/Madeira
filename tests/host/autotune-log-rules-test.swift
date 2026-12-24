// (auto-fix-log-rules, Dec 18 2026) Host test for Get Help's log rules in auto-tune. Foundation only.
// Build: mkdir -p /tmp/t && cp tests/host/autotune-log-rules-test.swift /tmp/t/main.swift && swiftc -O app/Madeira/AutoTuneCore.swift /tmp/t/main.swift -o /tmp/atlr && /tmp/atlr [log files...]
// With log files: also prints which rules each log shows (a real-log check, no pass/fail).
import Foundation

var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }

let builtIn = AutoTuneCore.builtIn
check(builtIn.refused.isEmpty && builtIn.rules.count == 3, "built-in table unchanged (3 rules, none refused)")
check(builtIn.rules.allSatisfy { !$0.tapOnly }, "built-in rules are not tap-only (proof nil)")

let data = Data(AutoTuneCore.logRulesJSON.utf8)
let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
let rawRules = (raw?["rules"] as? [[String: Any]]) ?? []
check(!rawRules.isEmpty, "embedded log-rules.json parses (\(rawRules.count) rules)")
let loaded = AutoTuneCore.logRules(from: data, taken: Set(builtIn.rules.map(\.id)))
for why in loaded.refused { print("  left out: \(why)") }
check(loaded.rules.count + loaded.refused.count == rawRules.count, "every table rule is either loaded or left out with a reason")
let okReasons = ["its fix is in no build yet", "only for endings auto-tune does not see"]
// A say-only rule (steps for the player, "lines": []) has nothing to add to a config, so auto-fix leaves it out.
let sayOnly = Set(rawRules.filter { ($0["lines"] as? [Any])?.isEmpty == true }.compactMap { $0["id"] as? String })
check(loaded.refused.allSatisfy { r in okReasons.contains { r.hasSuffix($0) } || (r.hasSuffix(": no config line") && sayOnly.contains(String(r.dropLast(": no config line".count)))) },
      "nothing left out for a bad pattern, key or value (every regex compiles in NSRegularExpression)")
for (label, want) in [("Madeira Nightly 0.2.233 · 12-23 05:43", 233), ("Madeira 0.3.0 (233) · 12-24 05:00", 233), ("v0.3.1 (237)", 237),
                      ("0.2.48", 48), ("Madeira 0.3.0 · 12-24 05:00", nil), ("", nil)] as [(String, Int?)] {
    check(AutoTuneCore.buildNumber(label) == want, "build number of \"\(label)\"")
}
check(AutoTuneCore.numbered("Madeira 0.3.0 · 12-24 05:00", build: "233") == "Madeira 0.3.0 (233) · 12-24 05:00", "0.3.0 gets its build number")
check(AutoTuneCore.numbered("Madeira Nightly 0.2.233 · 12-23", build: "233") == "Madeira Nightly 0.2.233 · 12-23", "0.2.233 stays as it is")
if var bounded = builtIn.rules.first {
    bounded.fromBuild = "0.2.236"; bounded.untilBuild = nil
    check(!AutoTuneCore.fits(bounded, build: "Madeira 0.3.0 (233)"), "0.3.0 (233) is older than a rule for 236")
    check(AutoTuneCore.fits(bounded, build: "Madeira 0.3.1 (237)"), "0.3.1 (237) is newer than a rule for 236")
}
for r in rawRules {
    let id = r["id"] as? String ?? "?"
    let inBuild = !(r["min_build"] is NSNull) && r["min_build"] != nil
    let loadedRule = loaded.rules.first { $0.id == id }
    if !inBuild { check(loadedRule == nil, "\(id): min_build null, not loaded"); continue }
    guard let rule = loadedRule else { continue }
    let proof = r["proof"] as? String
    check(rule.tapOnly == (proof != "fix"), "\(id): proof \(proof ?? "nil") -> \(rule.tapOnly ? "tap only" : "may apply by itself")")
    check(!rule.when.contains("stuck") && !rule.when.isEmpty, "\(id): endings \(rule.when)")
    let mb = r["min_build"] as? Int ?? 0
    check(rule.fromBuild == (mb > 0 ? "0.2.\(mb)" : nil), "\(id): fromBuild \(rule.fromBuild ?? "any")")
    check(!rule.reason.isEmpty && !rule.evidence.isEmpty, "\(id): has a reason and evidence")
}

func scan(_ lines: [String], _ rules: [AutoTuneCore.Rule]) -> AutoTuneCore.Scan {
    var s = AutoTuneCore.Scan(rules: rules)
    for l in lines { s.feed(l) }
    return s
}
let all = builtIn.rules + loaded.rules
let nightly215 = "Madeira Nightly 0.2.215 · 12-17 20:10"

// dotnet-gc-region: proven, any build, not for Baldur's Gate.
let gc = ["Process terminated. GC heap initialization failed with error 0x8007000E"]
let s1 = scan(gc, all)
check(AutoTuneCore.pick(all, scan: s1, ending: .crashed, build: nightly215, config: [:], getHelpKeys: [], tried: [], title: "Stardew Valley")?.id == "dotnet-gc-region",
      "dotnet-gc-region picked for a .NET game")
check(AutoTuneCore.pick(all, scan: s1, ending: .crashed, build: nightly215, config: [:], getHelpKeys: [], tried: [], title: "Baldur's Gate 3")?.id != "dotnet-gc-region",
      "not_for: dotnet-gc-region not picked for Baldur's Gate 3")
check(AutoTuneCore.pick(all, scan: s1, ending: .crashed, build: nightly215, config: ["env.DOTNET_GCRegionRange": "1"], getHelpKeys: [], tried: [], title: "X") == nil,
      "a key already in the game's config blocks the rule")
check(AutoTuneCore.pick(all, scan: s1, ending: .played, build: nightly215, config: [:], getHelpKeys: [], tried: [], title: "X") == nil,
      "never picked after a run that played")

// bo3-kernelbase-null-call: proven, min_build 209.
if loaded.rules.contains(where: { $0.id == "bo3-kernelbase-null-call" }) {
    let bo3 = ["Load module blackops3.exe", "  CALL blackops3.exe+0x212d84c -> 0"]
    let s2 = scan(bo3, all)
    check(AutoTuneCore.pick(all, scan: s2, ending: .crashed, build: nightly215, config: [:], getHelpKeys: [], tried: [])?.id == "bo3-kernelbase-null-call",
          "min_build 209: picked on 0.2.215")
    check(AutoTuneCore.pick(all, scan: s2, ending: .crashed, build: "Madeira Nightly 0.2.205 · x", config: [:], getHelpKeys: [], tried: []) == nil,
          "min_build 209: not picked on 0.2.205")
}

// vex-opcode-avx-off (tap only) holds the same line as built-in avx-vex-illegal: not offered again once that was tried.
if let vex = loaded.rules.first(where: { $0.id == "vex-opcode-avx-off" }) {
    check(vex.tapOnly, "vex-opcode-avx-off is tap only")
    let v = ["[illegal-x64] c000001d state.rip=1401234567 bytes(-16..+31, rip is 17th)=00 11 22 33 44 55 66 77 88 99 aa bb cc dd ee ff c5 f8 77 00"]
    let s3 = scan(v, all)
    check(AutoTuneCore.pick(all, scan: s3, ending: .crashed, build: nightly215, config: [:], getHelpKeys: [], tried: [])?.id == "vex-opcode-avx-off",
          "vex-opcode-avx-off picked from its line")
    check(AutoTuneCore.pick(all, scan: s3, ending: .crashed, build: nightly215, config: [:], getHelpKeys: [], tried: ["avx-vex-illegal"]) == nil,
          "same fix (env.MADEIRA_FEX_AVX = 1) not offered again after avx-vex-illegal was tried")
}

// "Game in this report: <name>" (fed by AutoTune.judge) lets the report-shaped rules match.
if loaded.rules.contains(where: { $0.id == "zomboid-memory-no-swap" }) {
    let z = ["iOS memory warning #2: 7900 MB in use, 120 MB left before iOS ends Madeira | mem-split: donor 0/0 MB (0 guarded), swap file 0 MB",
             "Game in this report: Project Zomboid"]
    let s4 = scan(z, all)
    let p = AutoTuneCore.pick(all, scan: s4, ending: .killed, build: nightly215, config: [:], getHelpKeys: [], tried: [])
    check(p?.id == "zomboid-memory-no-swap" && p?.tapOnly == true, "zomboid-memory-no-swap matches with the title line, tap only")
}

// The verdict is unchanged: a log rule that was applied comes out again when its lines come back.
if let mono = loaded.rules.first(where: { $0.id == "unity-mono-swap-loop" }) {
    let line = ["[lse-fex-stats] swaps=12 cas=0 same-value-unprotected=1234567 x"]
    let s5 = scan(line, all)
    let t = AutoTuneCore.State.Trial(rule: mono.id, appliedAt: Date())
    check(AutoTuneCore.verdict(t, rule: mono, ending: .played, seconds: 120, windowShown: true, scan: s5) == .takeOut("the same log lines came back"),
          "trial: same lines back -> taken out")
    check(AutoTuneCore.verdict(t, rule: mono, ending: .played, seconds: 120, windowShown: true, scan: scan([], all)) == .keep,
          "trial: played and lines gone -> kept")
}

// (auto-fix-keep-further) A rule Madeira applies by itself stays after a stop when its sign is gone and a window showed.
if let pool = builtIn.rules.first(where: { $0.id == "jit-pool-auto" }) {
    let t = AutoTuneCore.State.Trial(rule: pool.id, appliedAt: Date())
    let gone = scan(["err:module:map_image_into_view failed to set 60000020 protection on L\"sonic_generations.exe\" section .text, noexec filesystem?"], builtIn.rules)
    let back = scan(["[jit-pool] EXHAUSTED (image 0x71e6de0000+0x18bb000): want=0x18c0000 bump=0x182d0000/0x1e320000 tail_resv=0x400c000 freelist=1"], builtIn.rules)
    let out = AutoTuneCore.Verdict.takeOut("the game still stopped by itself")
    check(AutoTuneCore.verdict(t, rule: pool, ending: .crashed, seconds: 126, windowShown: true, scan: gone) == out,
          "keep-further off: a stop takes the lines out, as before")
    check(AutoTuneCore.verdict(t, rule: pool, ending: .crashed, seconds: 126, windowShown: true, scan: gone, keepFurther: true) == .keep,
          "keep-further on: stopped, window shown, sign gone -> kept")
    check(AutoTuneCore.verdict(t, rule: pool, ending: .crashed, seconds: 6, windowShown: false, scan: gone, keepFurther: true) == out,
          "keep-further on: no window -> taken out")
    check(AutoTuneCore.verdict(t, rule: pool, ending: .crashed, seconds: 126, windowShown: true, scan: back, keepFurther: true) == out,
          "keep-further on: the pool ran out again -> taken out")
    check(AutoTuneCore.verdict(t, rule: pool, ending: .crashed, seconds: 126, windowShown: true, scan: nil, keepFurther: true) == out,
          "keep-further on: log not read -> taken out")
    check(AutoTuneCore.verdict(t, rule: pool, ending: .killed, seconds: 0, windowShown: false, scan: gone, keepFurther: true)
            == .takeOut("Madeira closed again while the game ran"), "keep-further on: Madeira closed -> taken out, as before")
    var manual = pool; manual.auto = nil
    check(AutoTuneCore.verdict(t, rule: manual, ending: .crashed, seconds: 126, windowShown: true, scan: gone, keepFurther: true) == out,
          "keep-further on: a rule the player tapped is judged as before")
    let old = try? JSONDecoder().decode(AutoTuneCore.State.self, from: Data(#"{"tried":["jit-pool-auto"],"kept":[]}"#.utf8))
    check(old?.tried == ["jit-pool-auto"] && old?.retried == [], "an older state file reads with an empty retried list")
}

check(AutoTuneCore.firstSentence("A fix. Then more.") == "A fix." && AutoTuneCore.firstSentence(nil) == nil, "firstSentence")

// Real logs (optional): which rules each one shows.
for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path)
    guard var s = AutoTuneCore.scan(fileAt: url, from: 0, rules: all) else { print("LOG \(path): unreadable"); continue }
    let name = url.lastPathComponent
    s.feed("Game in this report: \(name)")
    let shown = all.filter { s.shows($0) }.map { $0.id + ($0.tapOnly ? "(tap)" : "(self)") }
    print("LOG \(name): \(shown.isEmpty ? "-" : shown.joined(separator: ", "))")
}

print(bad == 0 ? "ALL PASS" : "\(bad) FAILED")
exit(bad == 0 ? 0 : 1)
