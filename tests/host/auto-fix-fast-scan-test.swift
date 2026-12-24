// (auto-fix-fast-scan, Dec 24 2026) Host test: the fast scan finds exactly what the old one finds. Foundation only.
// Build: mkdir -p /tmp/t && cp tests/host/auto-fix-fast-scan-test.swift /tmp/t/main.swift && swiftc -O app/Madeira/AutoTuneCore.swift /tmp/t/main.swift -o /tmp/affs && /tmp/affs [log files...]
// With log files: also reads each one both ways and compares hits, first matching lines and line counts.
import Foundation

var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
func words(_ p: String) -> [String]? { AutoTuneCore.neededWords(p) }

check(words(#"GC heap initialization failed"#) == ["GC heap initialization failed"], "plain text")
check(words(#"\[jit-pool\] EXHAUSTED \d+ MB"#) == ["[jit-pool] EXHAUSTED "], "escaped brackets, stops at a class")
check(words(#"(?:Madeira build|Build): 0"#) == ["Madeira build", "Build"], "one word per alternative")
check(words(#"alpha|beta"#) == ["alpha", "beta"] && words(#"alpha|\d+"#) == nil, "an alternative without a word: every line")
check(words(#"abc(?:long optional text)?def"#) == ["abc"] && words(#"abcd*e"#) == ["abc"], "optional parts are not needed")
check(words(#"abc(?!not this long text)"#) == ["abc"] && words(#"(?<!not this text)abc"#) == ["abc"], "look-arounds are not needed")
check(words(#"(?i)steam"#) == nil && words(#"(\w+) same \1"#) == nil && words(#"\Qa.b\E"#) == nil, "flags, back-references, quoting: every line")
check(words(#"x{0,3}[abc]long"#) == ["long"] && words(#"(?:abcdef){0,2}xyz"#) == ["xyz"] && words(#"(?:abcdef){2}x"#) == ["abcdef"], "counts")
check(words(#"ab"#) == nil && words("") == nil, "too short to be worth it")

let builtIn = AutoTuneCore.builtIn.rules
let rules = builtIn + AutoTuneCore.logRules(from: Data(AutoTuneCore.logRulesJSON.utf8), taken: Set(builtIn.map(\.id))).rules
let patterns = Set(rules.flatMap { $0.all + ($0.none ?? []) })
let every = patterns.filter { words($0) == nil }.count
check(every * 10 < patterns.count, "\(patterns.count) patterns, \(every) still tried on every line")

/// Lines made from the patterns' own words, whole, cut short and glued together: both ways must agree on every one.
var lines: [String] = []
for p in patterns {
    for w in words(p) ?? [] {
        lines.append(w); lines.append(String(w.dropLast())); lines.append("x" + w + w); lines.append(w.uppercased())
    }
    lines.append(p); lines.append(p.replacingOccurrences(of: "\\", with: ""))
}
let single = lines
for (i, l) in single.prefix(single.count / 2).enumerated() { lines.append(l + " " + single[single.count - 1 - i]) }
var a = AutoTuneCore.Scan(rules: rules, fast: true), b = AutoTuneCore.Scan(rules: rules, fast: false)
for l in lines { a.feed(l); b.feed(l) }
check(a.hit == b.hit && a.sample == b.sample && a.lines == b.lines && a.hit.count > 100, "\(lines.count) made-up lines: the same \(a.hit.count) patterns, each by the same first line")

var files = 0, total = 0, old = 0.0, new = 0.0
for f in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: f)
    var t = Date(); guard let x = AutoTuneCore.scan(fileAt: url, from: 0, rules: rules, fast: true) else { continue }; new += Date().timeIntervalSince(t)
    t = Date(); let y = AutoTuneCore.scan(fileAt: url, from: 0, rules: rules, fast: false); old += Date().timeIntervalSince(t)
    files += 1; total += x.lines
    if x.hit != y?.hit || x.sample != y?.sample || x.lines != y?.lines { check(false, "same result for \(f)") }
}
if files > 0 { print(String(format: "%d logs, %d lines: old way %.1f s, fast way %.1f s", files, total, old, new)) }
print(bad == 0 ? "ALL PASS" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)
