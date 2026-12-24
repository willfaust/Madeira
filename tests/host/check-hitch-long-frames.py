#!/usr/bin/env python3
"""hitch-long-frames: the session summary's own loop (cut from SessionSummary.swift) over made-up frame times.
A freeze of 3 s or more must give one long-frame entry and one hitch; one of 10 s or more an entry but no hitch;
with MADEIRA_SUMMARY_SPEED off the older 3 s window stays. Needs swiftc; without it the source is only read."""
import pathlib, re, shutil, subprocess, sys, tempfile
ROOT = pathlib.Path(__file__).resolve().parents[2]
src = (ROOT / "app/Madeira/SessionSummary.swift").read_text()
loop = src[src.index("        var sinceLastUS: UInt32 = 0\n"):src.index("        // A stall still going on raises the worst frame")]
consts = "\n".join(re.search(r"static let %s\b.*" % n, src).group(0) for n in ("hitchLineMS", "longWindowMS"))
tally = "\n".join(re.search(r"static let %s\b.*" % n, src).group(0) for n in ("hitchMS", "freezeLimitMS"))
swift = shutil.which("swiftc") or "/root/.local/share/swiftly/bin/swiftc"
if not pathlib.Path(swift).exists():
    print("SKIP the run: no swiftc"); sys.exit(0 if "speed ? Self.longWindowMS : 3000" in loop else 1)
prog = """
var marks: [UInt64] = []
var clock: UInt64 = 0
// the same walk as madeira_frame_times_us (Winios.m), one layer
func madeira_frame_times_us(_ out: inout [UInt32], _ max: Int32, _ windowMS: UInt32, _ since: inout UInt32) -> Int32 {
    since = 0
    guard var prev = marks.last else { return 0 }
    since = UInt32((clock - prev) / 1000)
    var got: [UInt32] = []
    for t in marks.dropLast().reversed() where got.count < Int(max) {
        if clock - t > UInt64(windowMS) * 1_000_000 { break }
        got.append(UInt32((prev - t) / 1000)); prev = t
    }
    for (i, v) in got.reversed().enumerated() { out[i] = v }
    return Int32(got.count)
}
struct S {
    enum Tally { TALLY }
    CONSTS
    var intervals = [UInt32](repeating: 0, count: 1024)
    mutating func sample(now: UInt64, previousTick: UInt64, resumeNS: UInt64, speed: Bool) -> (hitches: Int, worstMS: Int, long: [Int]) {
LOOP
        return (newHitches, Int(worstUS / 1000), longFrames.map { $0.ms })
    }
}
func run(_ freezeMS: UInt64, speed: Bool = true, resumeMS: UInt64 = 0) -> (hitches: Int, worstMS: Int, long: [Int]) {
    marks = []; var t: UInt64 = 1_000_000_000
    for _ in 0..<300 { marks.append(t); t += 16_000_000 }
    t = marks.last! + freezeMS * 1_000_000
    for _ in 0..<20 { marks.append(t); t += 16_000_000 }
    var s = S(), total = (hitches: 0, worstMS: 0, long: [Int]())
    var tick: UInt64 = 1_500_000_000
    while tick < marks.last! + 3_000_000_000 {
        let all = marks; clock = tick + 1_000_000_000
        marks = all.filter { $0 <= clock }
        let r = s.sample(now: clock, previousTick: tick, resumeNS: resumeMS * 1_000_000, speed: speed)
        marks = all; tick = clock
        total.hitches += r.hitches; total.worstMS = max(total.worstMS, r.worstMS); total.long += r.long
    }
    return total
}
var bad = 0
func check(_ name: String, _ got: (hitches: Int, worstMS: Int, long: [Int]), _ h: Int, _ w: Int, _ l: [Int]) {
    let ok = got.hitches == h && got.worstMS == w && got.long == l
    print(ok ? "PASS" : "FAIL", name, got); if !ok { bad += 1 }
}
check("smooth", run(16), 0, 16, [])
check("2.3 s freeze", run(2316), 1, 2316, [2316])
check("5.8 s freeze", run(5824), 1, 5824, [5824])
check("9.8 s freeze", run(9844), 1, 9844, [9844])
check("14 s without a frame: a line, no hitch", run(14000), 0, 16, [14000])
check("70 s is past the window", run(70000), 0, 16, [])
check("switch off: the older window", run(5824, speed: false), 0, 16, [])
check("a freeze across time away is left out", run(5824, resumeMS: 7000), 0, 16, [])
if bad > 0 { fatalError("\\(bad) failed") }
"""
prog = prog.replace("TALLY }", tally + " }").replace("CONSTS", consts).replace("LOOP", loop)
with tempfile.TemporaryDirectory() as d:
    f = pathlib.Path(d, "main.swift"); f.write_text(prog)
    c = subprocess.run([swift, "-o", d + "/t", str(f)], capture_output=True, text=True)
    if c.returncode: print("FAIL compile\n" + c.stderr[-3000:]); sys.exit(1)
    r = subprocess.run([d + "/t"], capture_output=True, text=True)
    print(r.stdout, end=""); sys.exit(1 if r.returncode or "FAIL" in r.stdout else 0)
