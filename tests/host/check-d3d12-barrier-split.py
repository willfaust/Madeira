#!/usr/bin/env python3
"""barrier-render = 2 (barrier-split): the real exec_bip_mark, exec_bip_report and the head of exec_begin_render from
madeira_d3d12.c, compiled with stand-ins and run: which draws get a new render pass after a ResourceBarrier."""
import os, re, subprocess, sys, tempfile
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
src = open(os.path.join(ROOT, 'madeira-d3d12/src/pe/madeira_d3d12.c'), encoding='utf-8').read()


def func(head):
    i = src.index(head); j = src.index('\n}\n', i) + 3
    return src[i:j]


begin = src[src.index('static int exec_begin_render(struct mad_exec *e) {'):]
begin = begin[:begin.index('    exec_end(e);\n') + len('    exec_end(e);\n')] + '    e->renc = ++e->renc_seq; e->pass_draws = 0; return 1;\n}\n'
begin = begin.replace('struct WMTRenderPassInfo rpi;', '')
case = src[src.index('        case MC_BARRIER:   /* ml1091;'):]
load = re.search(r'long long br = .*?;.*?;', case).group(0)
eager = re.search(r'            if \(e\.cenc \|\| e\.benc \|\| \((g_barrier_render == 1) && e\.renc\)\)', case)
assert eager and '(!e.f6_enc_synced || g_barrier_render == 1)' in case, 'value 2 must not close a pass at the barrier itself'
C = r'''
#include <stdio.h>
#include <string.h>
typedef unsigned UINT; typedef unsigned char UINT8; typedef int LONG;
#define InterlockedIncrement(p) (++*(p))
enum { BC_RAR, BC_RAW_ATT, BC_RAW_COPY, BC_RAW_UAV, BC_ALL, BC_NONE = 255 };
struct mad_resource { int x; }; struct mad_pso { char vs_name[64], ps_name[64]; };
struct mad_cmd { struct { struct { unsigned n; struct mad_resource *res[8]; UINT8 cls[8], cls_noref; } barrier; } u; };
struct mad_exec { unsigned renc, renc_seq, pass_draws, enc_nrt, cur, rp_from, f7_next_rts, bip_cls, bip_att, same;
  struct mad_resource *enc_rt[8], *enc_depth; const struct mad_pso *pso, *bip_pso; };
static int g_barrier_render, logon, lines, ends; static volatile LONG g_bip_split, g_pass_reused, g_pass_end_rts, g_barrier_renc_closed;
static int mad_bip_log_on(void) { return logon; }
static long long mad_cfg_int_pe(const char *k, int d) { (void)k; return d; }
#define d3d12_log(...) (lines++, snprintf(last, sizeof last, __VA_ARGS__))
static char last[2000];
static int exec_same_targets(struct mad_exec *e) { return e->renc && e->same; }
static void exec_end(struct mad_exec *e) { if (e->renc) ends++; e->renc = 0; }
''' + func('static void exec_bip_mark(') + func('static void exec_bip_report(') + begin.replace('UINT i, w = 0, h = 0;', '').replace('unsigned k;', '', 1).replace('int attachless = 0;', '') + r'''
static struct mad_pso A = { "VSa", "PSa" }, B = { "VSb", "PSb" }; static struct mad_resource rt;
static void draw(struct mad_exec *e, struct mad_pso *p) { e->pso = p; exec_begin_render(e); e->pass_draws++; }
/* draw, barrier of a class, draw to the same targets (same = 1) or others: passes ended */
static int run(int mode, int log, int cls, int same) {
  struct mad_exec e; struct mad_cmd c; memset(&e, 0, sizeof e); memset(&c, 0, sizeof c);
  g_barrier_render = mode; logon = log; ends = lines = 0; last[0] = 0; e.same = same; e.enc_nrt = 1; e.enc_rt[0] = &rt;
  c.u.barrier.n = 1; c.u.barrier.res[0] = &rt; c.u.barrier.cls[0] = (UINT8)cls; c.u.barrier.cls_noref = BC_NONE;
  draw(&e, &A); if (cls >= 0) exec_bip_mark(&e, &c); draw(&e, &B); draw(&e, &B); return ends;
}
#define T(x) do { if (!(x)) { printf("FAIL %s\n", #x); return 1; } } while (0)
int main(void) {
  int k; (void)mad_cfg_int_pe;
  for (k = BC_RAW_ATT; k <= BC_ALL; k++) { T(run(2, 1, k, 1) == 1); T(run(2, 0, k, 1) == 1); T(lines == 0); T(run(0, 1, k, 1) == 0); }
  T(run(2, 1, BC_RAW_UAV, 1) == 1 && strstr(last, "'VSa|PSa' then 'VSb|PSb'") && strstr(last, "closed and opened again"));
  T(run(0, 1, BC_RAW_UAV, 1) == 0 && strstr(last, "stayed open"));
  T(run(2, 1, BC_RAR, 1) == 0); T(run(2, 1, -1, 1) == 0);      /* read-to-read, no barrier: one pass */
  k = g_bip_split; T(run(2, 1, BC_RAW_UAV, 0) == 2 && g_bip_split == k);   /* other targets: the passes end as before, no extra one */
  puts("PASS"); return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    open(d + '/t.c', 'w').write(C)
    subprocess.run([os.environ.get('CC', 'cc'), '-w', '-o', d + '/t', d + '/t.c'], check=True)
    out = subprocess.run([d + '/t'], capture_output=True, text=True)
print(out.stdout.strip()); assert 'br == 2 ? 2 : br ? 1 : 0' in load, load
sys.exit(out.returncode)
