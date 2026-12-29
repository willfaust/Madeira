#!/usr/bin/env python3
"""eco-notice-slow: runs the real PowerNoticeRule from FPSOverlay.swift. Usage: check-eco-notice-slow.py [repo] (needs swiftc)."""
import pathlib, re, subprocess, sys, tempfile
repo = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2])
src = (repo / "app/Madeira/FPSOverlay.swift").read_text()
rule = re.search(r"struct PowerNoticeRule: Equatable \{.*?\n\}\n", src, re.S).group(0)
main = rule + r'''
func run(_ s: [Int], eco: Bool = true, low: Bool = false) -> Int? {
    var r = PowerNoticeRule(); var hit: Int?
    for (i, f) in s.enumerated() where r.step(fps: f, target: 60, lowPower: low, eco: eco) != nil { precondition(hit == nil, "told twice"); hit = i }
    return hit
}
var bad = 0
func check(_ name: String, _ ok: Bool) { print(ok ? "ok  " : "FAIL", name); if !ok { bad += 1 } }
func rep(_ a: [Int], _ n: Int) -> [Int] { Array(repeating: a, count: n).flatMap { $0 } }
check("3 fps with empty seconds between (BeamNG, 0.3.6) gets the notice", run(rep([4, 3, 0, 5, 2, 0, 0, 6], 6)) != nil)
check("a steady 20 fps gets it after 15 seconds", run(rep([20], 30)) == 14)
check("60 fps gets none", run(rep([60], 60)) == nil)
check("a loading screen with a frame now and then gets none", run(rep([1] + rep([0], 10), 40)) == nil)
check("nothing without either mode", run(rep([4, 0], 60), eco: false) == nil)
check("Low Power Mode works the same way", run(rep([4, 0], 60), eco: false, low: true) != nil)
print(bad == 0 ? "PASS" : "FAILED"); if bad > 0 { fatalError() }
'''
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d) / "main.swift"; p.write_text(main)
    subprocess.run(["swiftc", "-o", d + "/t", str(p)], check=True)
    sys.exit(1 if subprocess.run([d + "/t"]).returncode else 0)
