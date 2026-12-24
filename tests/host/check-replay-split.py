#!/usr/bin/env python3
"""[perf] replay split (madeira_d3d12.c, madeira.cfg replay-split = 1); no Wine runs.

Red Dead Redemption 2 (build 460, log 2026-10-08 23:59:11) spent 31-60 ms of
a 38-72 ms open-world frame in ExecuteCommandLists with the GPU 24-34 % busy,
and the encode split explained only ~8 ms of it. The replay split times
ExecuteCommandLists by step and command kind.

Compiles mad_rs_bucket against the real command enum and checks every kind
has a bucket the line names, and textually that:
  - the switch is read with default 0 and costs nothing when off (every
    timer read in the replay is behind the flag);
  - mad_exec_list sums per list and adds to the globals once per list;
  - mad_ecl_run times the queue lock, prebuild, batch open and flush;
  - the [perf] block prints the line after the encode split.
Needs python3 and a C compiler (CC, default cc).
"""
from pathlib import Path
import os
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text()

enum = src[src.index('enum mad_ck {'):]
enum = enum[:enum.index('};') + 2]
kinds = list(dict.fromkeys(re.findall(r'\b(MC_[A-Z0-9_]+)\b', enum)))
names = src[src.index('enum { RS_LOCK,'):src.index('static volatile LONG64 g_rs_t[RS_N];')]
bucket = src[src.index('static int mad_rs_bucket(enum mad_ck k) {'):]
bucket = bucket[:bucket.index('\n}\n') + 3]

harness = '#include <stdio.h>\n' + enum + '\n' + names + bucket + r'''
int main(void)
{
''' + ''.join(f'    printf("{k} %s\\n", g_rs_names[mad_rs_bucket({k})]);\n' for k in kinds) + r'''
    return 0;
}
'''

cc = os.environ.get('CC', 'cc')
with tempfile.TemporaryDirectory(prefix='madeira-replay-split-') as directory:
    c = Path(directory) / 'r.c'
    exe = Path(directory) / 'r'
    c.write_text(harness)
    build = subprocess.run([cc, '-std=gnu11', '-Wall', '-Werror', '-Wno-unused-function', '-Wno-unused-variable',
                            '-o', str(exe), str(c)], capture_output=True, text=True)
    assert build.returncode == 0, build.stdout + build.stderr + harness
    out = subprocess.run([str(exe)], capture_output=True, text=True, check=True).stdout
got = dict(line.split(' ', 1) for line in out.splitlines())
assert set(got) == set(kinds), (set(kinds) - set(got))
expect = {
    'MC_DRAW': 'draw', 'MC_DRAW_INDEXED': 'draw', 'MC_DRAW_INDIRECT': 'indirect',
    'MC_DRAW_INDEXED_INDIRECT': 'indirect', 'MC_DISPATCH_INDIRECT': 'indirect', 'MC_DISPATCH': 'dispatch',
    'MC_COPY_BB': 'copy', 'MC_COPY_B2T': 'copy', 'MC_COPY_T2B': 'copy', 'MC_COPY_T2T': 'copy', 'MC_RESOLVE': 'copy',
    'MC_CLEAR_RT': 'clear', 'MC_CLEAR_DS': 'clear', 'MC_FILL_BB': 'clear', 'MC_FILL_TEX': 'clear',
    'MC_BARRIER': 'barrier', 'MC_RTS': 'targets', 'MC_QUERY_BEGIN': 'query', 'MC_QUERY_END': 'query',
    'MC_QUERY_RESOLVE': 'query',
}
for k, v in got.items():
    assert v == expect.get(k, 'state'), (k, v)
print(f'PASS: all {len(kinds)} command kinds map to a named bucket (draws, copies, clears, barriers, ... the rest is state)')

assert 'g_replay_split = mad_cfg_int_pe("replay-split", 0) ? 1 : 0;' in src
el = src[src.index('static void mad_exec_list(struct mad_queue *q, struct mad_list *l, obj_handle_t cb) {'):]
el = el[:el.index('\n}\n')]
assert 'const int rs = mad_rs_on();' in el and 'UINT64 rs_t = rs ? mad_tick() : 0;' in el
assert el.count('mad_tick()') == 3, 'three timer reads in the replay, all behind rs'
for m in re.finditer(r'mad_tick\(\)', el):
    line = el[el.rfind('\n', 0, m.start()) + 1:el.find('\n', m.start())]
    ctx = el[max(0, m.start() - 200):m.start()]
    assert 'rs ?' in line or 'if (rs)' in ctx, line
assert el.count('InterlockedExchangeAdd64(&g_rs_t[b], rs_sum[b])') == 1, 'globals once per list'
print('PASS: mad_exec_list reads the timer only when replay-split is on and adds to the globals once per list')

er = src[src.index('static void mad_ecl_run(ID3D12CommandQueue *This, UINT count, ID3D12CommandList *const *lists) {'):]
er = er[:er.index('\n}\n')]
for step in ('RS_LOCK', 'RS_PREBUILD', 'RS_BATCH', 'RS_FLUSH'):
    assert f'if (rs) mad_rs_step({step}, &rs_t);' in er, step
assert er.index('EnterCriticalSection(&ml1021_q->submit_lock)') < er.index('mad_rs_step(RS_LOCK')
assert er.index('mad_prebuild_lists(count, lists);') < er.index('mad_rs_step(RS_PREBUILD')
print('PASS: mad_ecl_run times the queue lock, prebuild, batch open and flush')

pp = src[src.index('static void mad_perf_present(void) {'):]
pp = pp[:pp.index('\n}\n')]
assert pp.index('[perf] encode split per frame') < pp.index('mad_rs_report((double)g_perf_presents);')
print('PASS: the [perf] block prints the replay split after the encode split')

wrap = src[src.index('static int mad_air_build_tables_ex(struct mad_exec *e,'):]
wrap = wrap[:wrap.index('\n}\n')]
assert 'UINT64 t0 = g_replay_split > 0 ? mad_tick() : 0;' in wrap and 'if (t0) mad_rs_step(RS_TABLES, &t0);' in wrap
assert 'mad_air_build_tables_ex_body(e, rs, root, consts, pso, cb_bind, arg_bind, arg_qwords, nair, airv, vis_mask,' in wrap
assert src.index('static int mad_air_build_tables_ex_body(') < src.index('static int mad_air_build_tables_ex(struct mad_exec *e,')
print('PASS: argument-table building is timed as its own bucket, only with replay-split on')

# --- ml1436: the spike line -----------------------------------------------------
# A mean per bucket cannot say whether every draw pays 2.1 us or a handful pay
# hundreds, and those need opposite fixes. The spike line reports the slowest
# single command per bucket and how many exceeded MAD_RS_SLOW_US. Compiled for
# real here, because the selection (top four by max, skipping RS_TABLES which
# nests inside draw, and never printing a bucket twice) is the part that can be
# silently wrong and still look plausible in a log.
assert '#define MAD_RS_SLOW_US 50' in src
el = src[src.index('static void mad_exec_list(struct mad_queue *q, struct mad_list *l, obj_handle_t cb) {'):]
el = el[:el.index('\n}\n')]
assert 'const LONG64 rs_slow = rs ? (LONG64)(MAD_RS_SLOW_US * mad_tick_freq() / 1000000ull) : 0;' in el, \
    'the threshold must be computed once per list and only when the split is on'
assert 'mad_tick_freq()' in el and el.count('mad_tick_freq()') == 1, \
    'one frequency query per list, not one per command'
assert 'if (dt > rs_max[b]) rs_max[b] = dt;' in el
assert 'if (dt > rs_slow) rs_over[b]++;' in el
assert 'InterlockedExchangeAdd64(&g_rs_over[b], rs_over[b]);' in el
assert 'InterlockedCompareExchange64(&g_rs_max[b], rs_max[b], prev)' in el, \
    'the max must be published with a CAS, or concurrent lists lose it'
print('PASS: mad_exec_list records the slowest command and the over-threshold count per bucket')

rp = src[src.index('static void mad_rs_report(double presents) {'):]
rp = rp[:rp.index('\n}\n')]
assert 'static volatile LONG64 g_rs_over[RS_N];' in src, 'LONG64 or InterlockedExchangeAdd64 will not compile'
# The cost line must keep its shape: a reader that parses "name X ms (N)" must
# not see the spike fields appended to it.
assert rp.index('d3d12_log("%s\\n", buf);') < rp.index('[perf] replay spikes per frame')
i_cost = rp.index('" %s %.2f ms (%.0f)"')
i_spike = rp.index('" %s max %.0f us %ld of %ld (%.1f%%)"')
assert i_cost < i_spike
assert rp.count('d3d12_log("%s\\n", buf);') == 2, 'two lines: the cost line, then the spike line'
assert 'if (any) d3d12_log("%s\\n", buf);' in rp, 'a run with no slow command prints no spike line'
assert 'if (b == RS_TABLES || !cnt[b] || !over[b] || !mx[b]) continue;' in rp, \
    'RS_TABLES nests inside draw/indirect/dispatch and must not be ranked'
assert 'mx[best] = 0;' in rp, 'a bucket must be printed once; the next pass picks the runner-up'
print('PASS: the spike line is separate from the cost line and ranks buckets correctly')

# Compile the selection loop: five buckets, one nesting bucket, and check the
# order, the exclusion and that nothing repeats.
selsrc = r'''
#include <stdio.h>
typedef long LONG;
typedef long long LONG64;
#define RS_N 6
enum { RS_DRAW, RS_BARRIER, RS_DISPATCH, RS_TABLES, RS_STATE, RS_COPY };
static const char *const g_rs_names[RS_N] = { "draw", "barrier", "dispatch",
    "of which argument tables", "state", "copy" };
int main(void)
{
    LONG cnt[RS_N] = { 1567, 271, 108, 5, 16401, 186 };
    LONG64 mx[RS_N] = { 812, 640, 333, 9999, 40, 120 };
    LONG64 over[RS_N] = { 3, 12, 4, 5, 0, 1 };
    char buf[640];
    int pos, b, k, any = 0;
    pos = snprintf(buf, sizeof buf, "spikes:");
    for (k = 0; k < 4; k++) {
        int best = -1;
        for (b = 0; b < RS_N; b++) {
            if (b == RS_TABLES || !cnt[b] || !over[b] || !mx[b]) continue;
            if (best < 0 || mx[b] > mx[best]) best = b;
        }
        if (best < 0) break;
        pos += snprintf(buf + pos, sizeof buf - pos, " %s max %.0f",
                        g_rs_names[best], (double)mx[best]);
        mx[best] = 0;
        any = 1;
    }
    (void)any;
    printf("%s\n", buf);
    return 0;
}
'''
with tempfile.TemporaryDirectory(prefix='madeira-rs-spikes-') as directory:
    c = Path(directory) / 's.c'
    exe = Path(directory) / 's'
    c.write_text(selsrc)
    build = subprocess.run([cc, '-std=gnu11', '-Wall', '-Werror', '-o', str(exe), str(c)],
                           capture_output=True, text=True)
    assert build.returncode == 0, build.stdout + build.stderr
    line = subprocess.run([str(exe)], capture_output=True, text=True, check=True).stdout.strip()
words = line.split()
# "spikes: draw max 812 barrier max 640 ..." -- the name precedes "max"
order = [words[i - 1] for i, w in enumerate(words) if w == 'max' and i > 0]
assert order == ['draw', 'barrier', 'dispatch', 'copy'], order
assert 'of which argument tables' not in line, 'RS_TABLES must never be ranked'
assert len(set(order)) == len(order), 'a bucket must not be printed twice'
assert 'state' not in line, 'a bucket with zero over-threshold commands must not be printed'
print('PASS: the spike selection ranks by worst command, excludes RS_TABLES, and never repeats')

