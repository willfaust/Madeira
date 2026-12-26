// (small-phone-memory, Dec 25 2026) Host test: the 4 GB phone rules in the app's own table and matcher.
// Build: mkdir -p /tmp/t && cp tests/host/small-phone-memory-test.swift /tmp/t/main.swift && swiftc app/Madeira/AutoTuneCore.swift /tmp/t/main.swift -o /tmp/spm && /tmp/spm
// With file names as arguments it prints, for each log, which of these rules fit (4 GB logs start with "4:", others with "x:").
import Foundation
typealias Core = AutoTuneCore
let table = Core.logRules(from: Data(Core.logRulesJSON.utf8), taken: Set(Core.builtIn.rules.map(\.id)))
let all = Core.builtIn.rules + Core.likeliestFirst(table.rules)
let mine = ["small-phone-pool-too-small", "small-phone-pool-512-ran-out", "small-phone-pool-own-too-big", "small-phone-textures-clamp", "small-phone-textures-stuck-off"]
let older = ["jit-pool-cfg-too-small", "jit-pool-own-setting-too-small", "small-phone-pool-512", "old-gpu-compressed-textures", "jit-pool-512-main-settings"]

if CommandLine.arguments.count > 1 {
    let watch = all.filter { (mine + older).contains($0.id) }
    for arg in CommandLine.arguments.dropFirst() {
        guard var s = Core.scan(fileAt: URL(fileURLWithPath: String(arg.dropFirst(2))), from: 0, rules: watch, cap: 1 << 30) else { print(arg, "unreadable"); continue }
        if arg.hasPrefix("4:"), let d = Core.smallDeviceLine(machine: "iPhone12,1", ramMB: 3851) { s.feed(d) }
        print(arg, watch.filter { s.shows($0) }.map(\.id).joined(separator: " "))
    }
    exit(0)
}

var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
check(mine.allSatisfy { id in table.rules.contains { $0.id == id } }, "the app takes all five rules; refused: \(table.refused.filter { $0.contains("small-phone") })")
check(Core.smallDeviceLine(machine: "iPhone12,1", ramMB: 3851) == "Device: iPhone12,1, 3851 MB RAM", "4 GB phone gets the line")
check(Core.smallDeviceLine(machine: "iPhone13,4", ramMB: 5689) == nil && Core.smallDeviceLine(machine: "iPhone17,2", ramMB: 7620) == nil, "6 and 8 GB phones do not")
check(mine.allSatisfy { id in table.rules.first { $0.id == id }.map { Core.mayTryItself($0, tryOn: true) } ?? false }, "auto run may try them by itself")

let ranOut = "[jit-pool] EXHAUSTED (image 0x71edbe0000+0x6ac000): want=0x6b0000 bump=0xd554000/0x10000000 tail_resv=0x2008000 freelist=0"
let warn = "[app] iOS memory warning #1: 1885 MB in use, 462 MB left before iOS ends Madeira | mem-split: donor 0/0 MB (0 guarded), swap file 157 MB, JIT pool 219/892 MB (during: A Game, after x)"
let d11 = "[d3d11] d3d11_buffer:CreateBuffer live=12"
let phone = "Device: iPhone12,1, 3851 MB RAM", big = "Device: iPhone17,2, 7620 MB RAM"
func pick(_ lines: [String], _ ending: Core.Ending = .crashed, config: [String: String] = [:]) -> String? {
    var s = Core.Scan(rules: all); lines.forEach { s.feed($0) }
    return Core.pick(all, scan: s, ending: ending, build: "0.3.8 (308)", config: config, getHelpKeys: [], tried: [])?.id
}
let g256 = "JIT pool overridden to 256MB via madeira.cfg pool", g512 = "JIT pool overridden to 512MB via madeira.cfg pool", g1152 = "JIT pool overridden to 1152MB via madeira.cfg pool"
check(pick([phone, g256, ranOut]) == mine[0], "256 ran out on a 4 GB phone: 512")
check(pick([big, g256, ranOut]) == "jit-pool-cfg-too-small", "256 ran out on an 8 GB phone: still 896")
check(pick([phone, g512, ranOut]) == mine[1], "512 ran out on a 4 GB phone: 640")
check(pick([phone, g1152, warn], .killed) == mine[2], "1152 set, little used, near the limit: 512")
check(pick([phone, g256]) == nil, "256 that held: nothing")
check(pick([phone, g256, ranOut], config: ["pool": "256"]) != mine[0], "a pool line in the game's own config is never overruled by auto run")
let cfg = "[game-cfg] dxmt=d3d11.mipClampBC=1 swap-mb=8192"
let quiet = warn.replacingOccurrences(of: "219/892", with: "219/384")
check(pick([phone, cfg, d11, quiet], .killed) == mine[3], "smaller textures already asked for: both texture lines")
check(pick([phone, cfg + " env.MADEIRA_DXMT_BC_ASTC=1", d11, quiet], .killed, config: ["env.MADEIRA_DXMT_BC_ASTC": "1", "dxmt": "d3d11.mipClampBC=1"]) == mine[4], "both asked for, one cancels the other: the missing line")
check(pick([phone, cfg + " env.MADEIRA_DXMT_BC_ASTC=1 env.MADEIRA_DXMT_ASTC_CLAMP=1", d11, quiet], .killed) != mine[4], "nothing once the line is there")
func fits(_ lines: [String]) -> Bool {   // other memory rules fit these lines too, so not `pick`
    var s = Core.Scan(rules: all); lines.forEach { s.feed($0) }
    return all.contains { $0.id == "small-phone-pool-512" && s.shows($0) }
}
let warn306 = "[app] iOS memory warning #1: 1901 MB in use, 446 MB left before iOS ends Madeira | mem-split: donor 0/0 MB (0 guarded), swap file 0 MB, swap disk 0 MB, JIT pool 322/887 MB (during: A Game, after x)"
check(fits([phone, warn306]), "the warning line of 0.3.x (with swap disk), 322 of 887 MB used: 512")
check(fits([phone, warn306.replacingOccurrences(of: "swap disk 0 MB, ", with: "")]), "the older line still fits")
check(!fits([phone, warn306.replacingOccurrences(of: "322/887", with: "455/887")]), "455 of 887 MB used: not 512")
check(!fits([phone, g512, warn306]), "a start with its own pool line is left alone")
print(bad == 0 ? "ALL PASS" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)
