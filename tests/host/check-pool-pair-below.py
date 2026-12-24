#!/usr/bin/env python3
"""pool-pair-below (opt-in `pool-pair-below = 1`): the JIT pool as region A below the executable window and
region B above it, the window in the hole between them. Model of the census choice with the logged RE Requiem
182 holes, plus text checks on StikJITHelper.swift. No Wine, no device. Needs python3."""
import re, sys
from pathlib import Path
root = Path(__file__).resolve().parents[2]
swift = (root / 'app/Madeira/StikJITHelper.swift').read_text()
MB = 1 << 20
def run_size(avail, wanted, page_fit=False):
    g = 0x4000 if page_fit else 16 * MB
    req = (wanted & ~(g - 1)) if page_fit else ((wanted + g - 1) & ~(g - 1))
    return min(avail & ~(g - 1), req)
def choose(holes, win_base, win_size, pool, ceiling=0x180000000, page_fit=False):
    """holes: [(base,size)] in address order. Returns (A,B) or None as the Swift census would (above-pair ignored)."""
    largest = max(s for _, s in holes)
    single = run_size(largest, pool, page_fit) if largest < pool else pool
    best, pick, win_end = single, None, win_base + win_size
    for rb, rs in holes:
        if rb + rs > win_base: continue
        a = min(run_size(rs, pool, page_fit), pool)
        if a < 64 * MB or a >= pool: continue
        a_end = rb + a
        b = (a_end, rb + rs - a_end)
        for hb, hs in holes:
            if hb > rb and hb < ceiling and min(hb + hs, ceiling) - hb > b[1]:
                b = (hb, min(hb + hs, ceiling) - hb)
        if b[0] < win_end: continue
        bf = run_size(b[1], pool - a, page_fit)
        if bf >= 64 * MB and a + bf >= single + 64 * MB and a + bf > best:
            best, pick = a + bf, ((rb, a), (b[0], bf))
    return pick, single, best
# RE Requiem 182 iPhone, pool-low-margin = 64 run (requirement from the thread): 364MB below, 121MB + 286MB above
holes = [(0x129400000, 364 * MB), (0x164000000, 121 * MB), (0x16e200000, 286 * MB)]
pick, single, best = choose(holes, 0x140000000, 576 * MB, 1152 * MB)
assert pick == ((0x129400000, 352 * MB), (0x16e200000, 272 * MB)), pick
assert single == 352 * MB and best == 624 * MB, (single, best)
# a clear gain: 300 below + 330 above vs single 320 -> A 288 + B 320
pick, single, best = choose([(0x120000000, 300 * MB), (0x16b000000, 330 * MB)], 0x140000000, 128 * MB, 1152 * MB)
assert pick is not None and best == 608 * MB, (pick, best)
pick, single, best = choose([(0x120000000, 400 * MB), (0x16b000000, 60 * MB)], 0x140000000, 128 * MB, 1152 * MB)
assert pick is None, 'an above run under 64MB is no region B'
# no run above the window: nothing to pair with
pick, _, _ = choose([(0x129400000, 364 * MB)], 0x140000000, 576 * MB, 1152 * MB)
assert pick is None
print('PASS: census model: Requiem 182 holes give A 352MB below + B 272MB above (624MB vs 352MB single); small gains and no-B cases stay single')
# text
assert 'pool-pair-below' in swift and 'let pairBelowOn = ["1", "on", "true", "yes"].contains(' in swift, 'opt-in only, default off'
assert 'gapMayHoldWindow: Bool = false' in swift and 'gapMayHoldWindow: pairBelow' in swift
assert swift.count('gapMayHoldWindow') == 4, swift.count('gapMayHoldWindow')
assert 'let gapHitsWindow = !gapMayHoldWindow &&' in swift
assert 'gapHitsWindow' in swift
assert swift.count('if pairA == nil && earlyPoolBase != 0 && windowHeld') == 2
assert 'if pairSingle > poolSize && !(pairBelow && got == pa.base) {' in swift
print('PASS: pool-pair-below is opt-in, the window gap is allowed only for it, existing pair steering unchanged')
