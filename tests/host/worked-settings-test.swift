// (worked-settings, Dec 25 2026) Host test: settings that worked on the same game and phone, used by auto-fix.
// Build: mkdir -p /tmp/w && cp tests/host/worked-settings-test.swift /tmp/w/main.swift && swiftc app/Madeira/AutoTuneCore.swift /tmp/w/main.swift -o /tmp/wst && /tmp/wst
import Foundation

var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
typealias Core = AutoTuneCore

let table = #"""
[{"game": "metro2033redux", "device": "iPhone17,1", "players": 1, "lines": {"env.MADEIRA_B": "1", "env.MADEIRA_A": "2"}},
 {"game": "twogame", "device": "iPhone17,1", "players": 2, "lines": {"env.MADEIRA_C": "1"}},
 {"game": "swapgame", "device": "iPhone17,1", "players": 5, "lines": {"swap-mb": "8192"}},
 {"game": "metro2033redux", "device": "iPad14,5", "players": 3, "lines": {"env.MADEIRA_D": "1"}}]
"""#
let loaded = Core.workedRules(from: Data(table.utf8), device: "iPhone17,1", phone: "iPhone")
check(loaded.refused.isEmpty && loaded.rules.map(\.id) == ["worked-metro2033redux", "worked-twogame", "worked-swapgame"], "only this device model's entries: \(loaded.rules.map(\.id)) \(loaded.refused)")
let one = loaded.rules[0], two = loaded.rules[1], swap = loaded.rules[2]
check(one.reason == "This game stopped here, but it ran for another player on the same iPhone with: env.MADEIRA_A = 2; env.MADEIRA_B = 1.", one.reason)
check(!Core.mayTryItself(one, tryOn: true) && !Core.mayTryItself(one, tryOn: false), "one player: never by itself")
check(Core.mayTryItself(two, tryOn: true) && Core.mayTryItself(two, tryOn: false), "two players: by itself")
check(!Core.mayTryItself(swap, tryOn: true), "never-try settings: not by itself, however many players")

// A log rule goes first; the game's title picks the entry.
let logRule = Core.Rule(id: "log", when: ["crashed"], all: ["boom"], none: nil, lines: [.init(key: "env.MADEIRA_X", value: "1", plain: "p")], fromBuild: nil, untilBuild: nil, reason: "r", evidence: ["e"], proof: "line")
let rules = [logRule] + loaded.rules
func scan(_ title: String, _ lines: [String] = [], fast: Bool = true) -> Core.Scan {
    var s = Core.Scan(rules: rules, fast: fast); (lines + ["Game in this report: \(title)", Core.workedLine(title: title)]).forEach { s.feed($0) }; return s
}
func pick(_ s: Core.Scan, _ ending: Core.Ending = .crashed, config: [String: String] = [:], help: Set<String> = [], tried: Set<String> = []) -> String? {
    Core.pick(rules, scan: s, ending: ending, build: "0.3.12 (312)", config: config, getHelpKeys: help, tried: tried)?.id
}
for fast in [true, false] {
    check(pick(scan("Metro 2033™ Redux", fast: fast)) == one.id && pick(scan("Metro 2033 Redux", fast: fast), .killed) == one.id, "found by title after a stop, fast scan \(fast)")
}
check(pick(scan("Metro 2033")) == nil && pick(scan("Metro 2033 Redux 2")) == nil && pick(scan("地铁")) == nil, "another game gets nothing")
check(pick(scan("Metro 2033 Redux", ["boom"])) == "log" && pick(scan("Metro 2033 Redux", ["boom"]), tried: ["log"]) == one.id, "a log rule goes first")
check(pick(scan("Metro 2033 Redux"), .played) == nil, "a game that played gets nothing")
check(pick(scan("Metro 2033 Redux"), config: ["env.MADEIRA_B": "0"]) == nil && pick(scan("Metro 2033 Redux"), help: ["env.MADEIRA_A"]) == nil, "the player's own line, or Get Help's, wins")
check(pick(scan("Metro 2033 Redux"), tried: [one.id]) == nil, "taken out once: not offered again")

// The next run judges it, with no sign to look for.
let trial = Core.State.Trial(rule: one.id, appliedAt: Date(), before: .init(seconds: 5, windowShown: false)), s = scan("Metro 2033 Redux")
func judge(_ e: Core.Ending, _ sec: Double, _ window: Bool) -> Core.Verdict { Core.verdict(trial, rule: one, ending: e, seconds: sec, windowShown: window, scan: s, byReach: true) }
check(judge(.played, 90, true) == .keep, "it played: kept")
check(judge(.crashed, 90, true) == .keep, "it got further: kept")
if case .takeOut = judge(.crashed, 5, false) { check(true, "stopped the same way: taken out") } else { check(false, "stopped the same way: taken out") }
if case .takeOut = judge(.killed, 90, true) { check(true, "Madeira closed: taken out") } else { check(false, "Madeira closed: taken out") }
check(judge(.played, 10, true) == .wait, "a short run: wait")

// The table this build ships.
let shipped = try! JSONDecoder().decode([Core.Worked].self, from: Data(Core.workedJSON.utf8))
let devices = Set(shipped.map(\.device))
var count = 0
for d in devices {
    let l = Core.workedRules(from: Data(Core.workedJSON.utf8), device: d, phone: "iPhone", taken: Set(Core.builtIn.rules.map(\.id)))
    check(l.refused.isEmpty, "shipped rules for \(d) are whole \(l.refused)"); count += l.rules.count
    for r in l.rules where (r.players ?? 0) > 1 { check(Core.mayTryItself(r, tryOn: true), "\(r.id): no never-try setting") }
}
check(count == shipped.count, "every shipped entry is a rule (\(count) of \(shipped.count))")
let raw = try! JSONSerialization.jsonObject(with: Data(Core.workedJSON.utf8)) as! [[String: Any]]
check(raw.allSatisfy { Set($0.keys) == ["game", "device", "players", "lines"] } && shipped.allSatisfy { w in
    w.device.range(of: #"^(iPhone|iPad)\d+,\d+$"#, options: .regularExpression) != nil && !w.lines.contains { $0.value.contains("/") || $0.value.contains("\\") || $0.value.contains("@") }
}, "nothing but game, device model, a count and lines")
print(bad == 0 ? "ALL PASS" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)
