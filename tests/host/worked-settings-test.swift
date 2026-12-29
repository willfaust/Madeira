// (worked-settings, Dec 25 2026) Host test: settings that worked on the same game and phone, used by auto-fix.
// Build: mkdir -p /tmp/w && cp tests/host/worked-settings-test.swift /tmp/w/main.swift && swiftc app/Madeira/AutoTuneCore.swift /tmp/w/main.swift -o /tmp/wst && /tmp/wst
import Foundation

var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
typealias Core = AutoTuneCore

func file(_ entries: String, kind: String = "worked") -> Data { Data(#"{"format": 1, "kind": "\#(kind)", "made": "2026-12-25T10:00:00Z", "entries": [\#(entries)]}"#.utf8) }
func entry(_ game: String, _ players: Int, _ lines: String, devices: String = #""iPhone17,1", "iPhone17,2""#, gb: Int = 8, build: Int = 306) -> String {
    #"{"game": "\#(game)", "players": \#(players), "gb": \#(gb), "devices": [\#(devices)], "min_build": \#(build), "lines": {\#(lines)}}"#
}
let table = Core.workedFile(from: file([entry("metro2033redux", 1, #""env.MADEIRA_B": "1", "env.MADEIRA_A": "2""#), entry("twogame", 2, #""env.MADEIRA_C": "1""#), entry("swapgame", 5, #""swap-mb": "8192""#),
    entry("bigram", 3, #""env.MADEIRA_D": "1""#, gb: 16), entry("otherchip", 3, #""env.MADEIRA_D": "1""#, devices: #""iPad14,5""#), entry("newgame", 1, #""env.MADEIRA_E": "1""#, build: 999)].joined(separator: ",")))!
let loaded = Core.workedRules(table, device: "iPhone17,1", ramMB: 7644, phone: "iPhone")
check(loaded.refused.isEmpty && loaded.rules.map(\.id) == ["worked-metro2033redux", "worked-twogame", "worked-swapgame", "worked-newgame"], "only this chip and memory: \(loaded.rules.map(\.id)) \(loaded.refused)")
check(Core.workedRules(table, device: "iPhone17,2", ramMB: 7622, phone: "iPhone").rules == loaded.rules, "the bigger model with the same chip and memory gets the same")
check([3851, 5914, 7455, 11695, 15497].map(Core.memoryClass) == [4, 6, 8, 12, 16], "memory as sold, from what iOS reports")
for (what, bad) in [("a path", entry("g", 1, #""x": "C:/a""#)), ("a line break", entry("g", 1, #""x": "a\\nb""#)), ("a key with a space", entry("g", 1, #""a b": "1""#)), ("no line", entry("g", 1, "")),
                    ("no device", entry("g", 1, #""x": "1""#, devices: "")), ("a title that is no key", entry("My Game", 1, #""x": "1""#))] {
    check(Core.workedFile(from: file(entry("ok", 1, #""x": "1""#) + "," + bad)) == nil, "\(what) refuses the whole table")
}
check(Core.workedFile(from: file(entry("g", 1, #""x": "1""#), kind: "recs")) == nil, "another kind of file is refused")
check(Core.workedFile(from: file(""))?.entries.isEmpty == true, "an empty table is a table (the server's off)")
let one = loaded.rules[0], two = loaded.rules[1], swap = loaded.rules[2]
check(one.reason == "This game stopped here, but it ran for another player with the same chip and memory as this iPhone, with: env.MADEIRA_A = 2; env.MADEIRA_B = 1.", one.reason)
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

check(Core.pick(rules, scan: scan("New Game"), ending: .crashed, build: "0.3.12 (312)", config: [:], getHelpKeys: [], tried: []) == nil, "not on a build older than the ones it worked on")

// The table this build ships.
let shipped = Core.workedFile(from: Data(Core.workedJSON.utf8))
check(shipped != nil, "the shipped table is whole")
var used = Set<String>()
for (d, gb) in Set((shipped?.entries ?? []).flatMap { e in e.devices.map { "\($0) \(e.gb)" } }).map({ ($0.split(separator: " ")[0], Int($0.split(separator: " ")[1])!) }) {
    let l = Core.workedRules(shipped!, device: String(d), ramMB: gb * 950, phone: "iPhone", taken: Set(Core.builtIn.rules.map(\.id)))
    if !l.refused.isEmpty { check(false, "\(d): \(l.refused)") }
    for r in l.rules { used.insert(r.id); if (r.players ?? 0) > 1 { check(Core.mayTryItself(r, tryOn: true), "\(r.id): no never-try setting") } }
}
check(used == Set((shipped?.entries ?? []).map { "worked-" + $0.game }), "every shipped entry is a rule somewhere (\(used.count))")
let raw = (try! JSONSerialization.jsonObject(with: Data(Core.workedJSON.utf8)) as! [String: Any])["entries"] as! [[String: Any]]
check(raw.allSatisfy { Set($0.keys) == ["game", "players", "gb", "devices", "min_build", "lines"] }, "nothing but game, player count, memory, models, build and lines")
print(bad == 0 ? "ALL PASS" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)
