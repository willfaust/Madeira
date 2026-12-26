// (small-phone-memory, Dec 25 2026) Host test: the pool a 4 GB device asks for after an early end (JITPoolSmall).
// Build: mkdir -p /tmp/t2 && cp tests/host/small-phone-pool-test.swift /tmp/t2/main.swift && swiftc app/Madeira/JITPoolMeter.swift /tmp/t2/main.swift -o /tmp/spp && /tmp/spp
import Foundation
typealias P = JITPoolSmall
var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
let suite = "small-phone-pool-test"
UserDefaults.standard.removePersistentDomain(forName: suite)
P.defaults = UserDefaults(suiteName: suite)!
let mb: (Int) -> String = { "0x" + String($0 << 20, radix: 16) }

/// One start: asks for the pool, feeds lines like the ones in player logs, returns the size asked for.
@discardableResult
func run(_ path: String, got: Int? = nil, images: Int, seconds: Double, out: Bool = false, closed: Bool) -> (asked: Int, note: String?) {
    JITPoolMeter.reset()
    let start = P.begin(windowsPath: path, standard: 896, now: Date().addingTimeInterval(-seconds))
    let size = got ?? start.poolMB
    JITPoolMeter.note("[10:00:00.000] [OK] JIT pool: RX=0x148000000, RW=0x7000000000, size=\(size)MB")
    JITPoolMeter.note("[jit-pool] image 0x1+0x1 (a.dll) → pool 0x2 used=\(mb(images / 2))/\(mb(size)) tramp+0x4000")
    JITPoolMeter.note("[jit-pool] image 0x1+0x1 (b.dll) → pool 0x2 used=\(mb(images))/\(mb(size)) tramp+0x4000")
    if out { JITPoolMeter.note("[jit-pool] EXHAUSTED (image 0x71e5100000+0x367000): want=0x36c000 bump=\(mb(images))/\(mb(size)) tail_resv=0x300c000 freelist=1") }
    if seconds >= 60 { JITPoolMeter.note("[pool-warmer] cycle=30 touched=1 pages (head=\(mb(images))/\(mb(size)) tail=0x1000000/\(mb(size)))") }
    return (start.poolMB, closed ? P.lastRunClosed(windowsPath: path) : nil)
}

check(P.applies(ramMB: 3851) && P.applies(ramMB: 3700) && !P.applies(ramMB: 5689) && !P.applies(ramMB: 7620) && !P.applies(ramMB: 2900), "4 GB devices only")
check(P.leavesOut(["Grand Theft Auto V", "C:\\x"]) && P.leavesOut(["x", "C:\\Rockstar Games\\a.exe"]) && !P.leavesOut(["Vagante", "C:\\Games\\Vagante\\vagante.exe"]), "Rockstar's games keep their size")

let a = "C:\\Games\\Early\\early.exe"
var r = run(a, got: 887, images: 180, seconds: 20, closed: true)
check(r.asked == 896 && r.note != nil, "first start asks for 896; an early end is noted")
r = run(a, images: 180, seconds: 700, closed: false)
check(r.asked == 512, "the next start asks for 512")
check(run(a, images: 180, seconds: 20, closed: true).asked == 512 && run(a, images: 180, seconds: 700, closed: false).asked == 512, "512 stays after a good run and one early end")

let b = "C:\\Games\\Robber\\r.exe"   // One-armed robber: 455 to 504 MB of images
run(b, images: 200, seconds: 20, closed: true)
check(run(b, images: 480, seconds: 40, out: true, closed: true).asked == 512, "512 tried and it ran out")
check(run(b, images: 480, seconds: 40, closed: true).asked == 640, "then 640")
check(run(b, images: 630, seconds: 40, out: true, closed: true).asked == 640, "640 ran out")
check(run(b, images: 700, seconds: 20, closed: true).asked == 896 && run(b, images: 200, seconds: 20, closed: true).asked == 896, "then 896 for good")

let c = "C:\\Games\\Big\\big.exe"
run(c, images: 470, seconds: 20, closed: true)
check(run(c, images: 470, seconds: 20, closed: true).asked == 896, "a game with 470 MB of images keeps 896 after an early end")

let d = "C:\\Games\\Works\\works.exe"
run(d, images: 354, seconds: 420, closed: false)
run(d, images: 354, seconds: 20, closed: true)
check(run(d, images: 354, seconds: 20, closed: false).asked == 896, "a game that ran five minutes at 896 is never made smaller")

let e = "C:\\Games\\NoHelp\\n.exe"
for _ in 0..<3 { run(e, images: 100, seconds: 20, closed: true) }
check(run(e, images: 100, seconds: 20, closed: true).asked == 896, "two early ends at 512: 896 again, for good")
check(run(e, images: 100, seconds: 20, closed: true).asked == 896, "and it stays there")

let f = "C:\\Games\\Quit\\q.exe"
run(f, images: 100, seconds: 20, closed: false)
check(run(f, images: 100, seconds: 20, closed: false).asked == 896, "a run that ended normally changes nothing")
run(f, got: 512, images: 100, seconds: 20, closed: true)
check(run(f, images: 100, seconds: 20, closed: false).asked == 896, "a pool iOS had already made small changes nothing")

_ = P.begin(windowsPath: nil, standard: 896)
check(!P.smallNow, "a start that is left out (own pool line, other device, switched off) has no smaller pool")
JITPoolMeter.note("[jit-pool] image 0x1+0x1 (z.dll) → pool 0x2 used=\(mb(300))/\(mb(896)) tramp+0x4000")
check(P.load().count == 6, "and is not measured")
check(P.load()[a.lowercased()]?.sizeMB == 512, "the choice is kept between starts")
UserDefaults.standard.removePersistentDomain(forName: suite)
print(bad == 0 ? "ALL PASS" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)
