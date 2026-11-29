#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""The [perf] report window must close itself, whichever clock it measures with.

mad_perf_present() reports once per window and then has to reset the window, or
the report stops being a window at all. That reset was deleted once in a
downstream tree while an unrelated census was added to the same block, and the
result was silent and total:

  * the elapsed time grew without bound, so `wall >= 5.0` became true at the
    first report and STAYED true, and the whole [perf] block reprinted on every
    Present() while holding the perf lock -- about 15 formatted writes per frame,
    225 KB/s, a 248 MB log in 19 minutes;
  * every "per frame" value became one frame divided by the lifetime present
    count (up to 68,000) and printed 0.0, while the hitch census printed
    `frames 1` with p50 = p99 = worst, so no hitch could be reported at all.

Nothing in the numbers themselves said so, which is why this is a static check.

It is written against the invariant rather than one implementation: whatever
clock `wall` is derived from must be reassigned inside the report branch, and
the present count must be cleared there too. Both the single-clock form
(`wall` from g_perf_t0) and a dedicated window clock pass; deleting the reset in
either form fails.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
src = (ROOT / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(encoding='utf-8', errors='replace')
failures = 0


def check(cond, text):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + text)
    if not cond:
        failures += 1


start = src.index('static void mad_perf_present(void) {')
end = src.index('\nstatic void ', start + 10)
fn = src[start:end]

# Exactly one window check: two report branches would mean one of them keeps a
# counter the other does not reset.
checks = re.findall(r'if \(wall >= [0-9.]+\)', fn)
check(len(checks) == 1, f'exactly one `wall >= N` report branch (found {len(checks)})')

# Which clock does `wall` measure with? That is the clock the report must reset.
walls = [l.strip() for l in fn.splitlines() if re.match(r'\s*wall =', l)]
check(bool(walls), 'mad_perf_present derives `wall`')
clocks = set()
for w in walls:
    clocks.update(re.findall(r'g_perf_[a-z0-9_]+', w))
check(len(clocks) == 1,
      f'`wall` is derived from exactly one counter (found {sorted(clocks) or "none"})')

if clocks:
    clock = clocks.pop()
    branch_at = fn.index(checks[0])
    body = fn[branch_at:]
    # The reset must be a real assignment inside the branch, not a same-line
    # initialiser somewhere above it.
    resets = re.findall(rf'{re.escape(clock)}\s*=\s*now\.QuadPart', body)
    check(bool(resets),
          f'the report branch reassigns the clock it measures with ({clock} = now.QuadPart)')
    check(re.search(r'g_perf_presents\s*=\s*0;', body) is not None,
          'the report branch clears g_perf_presents')
    check(re.search(r'g_perf_(cbs|gpu_sum|gpu_union|wait_s)', body) is not None,
          'the report branch clears the per-window counters it reports')
    log_at = body.find('ml1108')
    reset_at = body.find(f'{clock} = now.QuadPart')
    check(log_at >= 0 and reset_at >= 0 and log_at < reset_at,
          'the ml1108 report is emitted BEFORE the counters are cleared')
    # A reset placed after mad_perf_unlock() would run outside the lock and race
    # the next presenter.
    unlock_at = fn.rindex('mad_perf_unlock();')
    check(branch_at < unlock_at,
          'the report branch closes before the perf lock is released')

print(f'check-d3d12-perf-window: {"OK" if not failures else f"{failures} FAILED"}')
sys.exit(1 if failures else 0)
