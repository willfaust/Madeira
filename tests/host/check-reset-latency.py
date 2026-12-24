#!/usr/bin/env python3
"""[perf] ml1437 reset latency (madeira_d3d12.c, replay-split = 1); no Wine runs.

list_Reset blocks until the submission worker has replayed a list: 5.5 ms median
per frame in Forza Horizon 6, 9.47 ms in the heaviest window. The existing
ml1120 line reports the WAIT, which says a replay is late but not why, and the
two causes need opposite fixes:

  - the game resets a list microseconds after submitting it, so the worker never
    had a chance       -> drain the queue on the waiting thread (work stealing);
  - the list is a whole frame old, so the worker is behind the submit rate
                       -> add throughput or buffering depth.

So the age of the submission at the moment of the wait is the decisive number,
and the check pins the three ways this measurement can be silently wrong:

1. the stamp must be taken where the worker is actually handed the list (the
   same place `inflight` is incremented), or "age" means something else;
2. measurement must be gated on replay-split, so the default path is unchanged;
3. the blocked figure must be READ BEFORE the counters are cleared. This check
   exists because the first version of this change read it after the clear and
   would have printed a confident 0.00 ms -- the same class of bug as the ml1430
   report-window regression, and invisible in a log that otherwise looks right.
"""
import re
from pathlib import Path

root = Path(__file__).resolve().parents[2]
src = (root / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text()

failures = []


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + (f" -- {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(name)


# 1. the field, with the reason it exists
list_struct = src[src.index('struct mad_list {'):]
list_struct = list_struct[:list_struct.index('\n};')]
check("struct mad_list carries the submission stamp", 'UINT64 sub_tick;' in list_struct)

# 2. the stamp is taken at the hand-off: same statement sequence as inflight++
enq = src[src.index('static void STDMETHODCALLTYPE queue_ExecuteCommandLists'):]
enq = enq[:enq.index('\n}\n')]
check("the stamp accompanies the inflight increment",
      'InterlockedIncrement(&l->inflight);\n                l->sub_tick = mad_tick();' in enq,
      "the stamp must be taken where the worker is handed the list")
check("inflight is incremented once", enq.count('InterlockedIncrement(&l->inflight)') == 1)

# 3. gated on replay-split
wait = src[src.index('static void mad_list_wait_idle(struct mad_list *l) {'):]
wait = wait[:wait.index('\n}\n')]
check("the age is only measured when replay-split is on",
      'if (g_replay_split > 0 && l->sub_tick)' in wait)
check("a never-submitted list cannot report a bogus age", 'l->sub_tick' in wait.split('{')[1])

# 4. max published with a CAS, or concurrent lists lose it
check("the max age is published with a CAS",
      'InterlockedCompareExchange64(&g_reset_age_max' in wait)
check("the sum and count are accumulated", 'g_reset_age_ticks' in wait and 'g_reset_age_n' in wait)

# 5. THE ORDER BUG. Everything in this block must be read before the clear.
clear_stmt = 'g_perf_worker_ticks = g_perf_drain_ticks = g_perf_resetwait_ticks = g_perf_waitjob_ticks = 0;'
i_read = src.find('LONG64 blocked = g_perf_resetwait_ticks;')
i_clear = src.find(clear_stmt)
check("the blocked figure is read before the counters are cleared",
      i_read >= 0 and i_clear >= 0 and i_read < i_clear,
      f"read at {i_read}, cleared at {i_clear}; reading after the clear prints 0.00 ms")

# The clear must still happen exactly once per window, or the next window inherits
# this one's numbers (the ml1430 failure mode in the other direction).
check("the counters are cleared once per report", src.count(
    'g_perf_worker_ticks = g_perf_drain_ticks = g_perf_resetwait_ticks = g_perf_waitjob_ticks = 0;') == 1)

# 6. a separate log line, so the ml1120 readers keep parsing
i1120 = src.index('[perf] ml1120 async per frame')
i1437 = src.index('[perf] ml1437 reset latency per frame')
check("the new line is separate from ml1120", i1120 < i1437)
line = src[i1437:src.index(');', i1437)]
for field in ('%.1f waits', 'submission age %.2f ms', 'max %.2f ms', 'blocked %.2f ms', '%% of age'):
    check(f"the line reports {field.split('%')[0].strip() or field}", field in line)

# 7. divide-by-zero: with no waits in a window the age mean must not be computed.
check("the age mean is guarded on a nonzero count", 'if (an)' in src[i1437 - 400:i1437 + 200])
check("the ratio is guarded on a nonzero age", 'at ? 100.0 *' in line)

if failures:
    print(f"\n{len(failures)} check(s) failed: {', '.join(failures)}")
    raise SystemExit(1)
print("\nPASS: the reset-latency measurement is stamped at hand-off, gated, CAS-published,"
      " read before the clear, and reported on its own line")
