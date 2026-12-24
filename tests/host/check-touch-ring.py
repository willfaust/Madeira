#!/usr/bin/env python3
"""The radial menu's geometry and touch rules (app/Madeira/TouchRing.swift), compiled with swiftc."""
from pathlib import Path
import os, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'app/Madeira/TouchRing.swift').read_text()
pure = src.split('// MARK: - Pure ring rules', 1)[1].split('// MARK: - The ring on the screen', 1)[0]
tests = r'''

typealias G = TouchRingGeometry
let none = (left: CGFloat(0), right: CGFloat(0), top: CGFloat(0), bottom: CGFloat(0)), notch = (left: CGFloat(59), right: CGFloat(59), top: CGFloat(0), bottom: CGFloat(21))
for (screen, insets) in [(CGSize(width: 874, height: 402), notch), (CGSize(width: 667, height: 375), none), (CGSize(width: 1366, height: 1024), none)] {
    let r = G.radius(screen: screen)
    for x in stride(from: CGFloat(0), through: 1, by: 0.25) { for y in stride(from: CGFloat(0), through: 1, by: 0.25) {
        let c = G.center(handle: CGPoint(x: x * screen.width, y: y * screen.height), screen: screen, radius: r, insets: insets)
        for i in 0..<8 {
            let s = G.slotCenter(i, ring: c, radius: r)
            assert(G.position(of: s, ring: c, radius: r) == i, "a slot's centre is that slot")
            assert(s.x - G.slot / 2 >= insets.left && s.x + G.slot / 2 <= screen.width - insets.right
                && s.y - G.slot / 2 >= insets.top && s.y + G.slot / 2 <= screen.height - insets.bottom, "every slot is on the screen")
        }
        assert(G.position(of: c, ring: c, radius: r) == nil && G.position(of: CGPoint(x: c.x + r * 3, y: c.y), ring: c, radius: r) == nil)
    } }
}
let all = Set(0..<8), o = CGPoint.zero, far = CGPoint(x: 90, y: 0)
var t = TouchRingTouch()
t.began(at: o, position: nil, filled: all); assert(t.isOpen && !t.sticky)
t.moved(to: far, position: 2, filled: all); assert(t.highlighted == 2)
assert(t.ended() == 2 && !t.isOpen, "slide and let go")
t.began(at: o, position: 3, filled: all); t.moved(to: CGPoint(x: 5, y: 0), position: 3, filled: all)
assert(t.highlighted == nil && t.ended() == nil && t.isOpen && t.sticky, "a short press leaves it open")
t.began(at: far, position: 5, filled: all); assert(t.ended() == 5 && !t.isOpen, "a tap chooses")
t.began(at: o, position: nil, filled: all); _ = t.ended(); t.began(at: far, position: nil, filled: all); assert(t.ended() == nil && !t.isOpen, "a tap elsewhere closes")
t.began(at: o, position: nil, filled: all); t.moved(to: far, position: 2, filled: [0]); assert(t.ended() == nil && !t.isOpen, "an empty slot is nothing")
t.began(at: o, position: nil, filled: all); t.moved(to: far, position: 2, filled: all); t.cancelled(); assert(t == TouchRingTouch() && t.ended() == nil, "a touch taken away presses nothing")
print("PASS: radial menu geometry and touches")
'''
with tempfile.TemporaryDirectory(prefix='madeira-touch-') as tmp:
    main, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    main.write_text('import Foundation\n' + pure + tests)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(main), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
