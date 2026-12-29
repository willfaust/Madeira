#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""[gpu-meter-vk] one GPU busy figure for DXMT, Direct3D 12, MoltenVK and KosmicKrisp games.

Compiles the meter out of Winios/MetalBackgroundGate.m with a plain C compiler and runs it, then checks that the
overlay and the session summary read the combined figure and that the KosmicKrisp patch calls the same function.
"""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
gate = (ROOT / 'app/Madeira/Winios/MetalBackgroundGate.m').read_text()
failures = 0

def check(cond, text):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + text)
    if not cond: failures += 1

block = gate[gate.index('/* ---- (gpu-meter-vk)'):gate.index('/* The wrapped -commit: the original of the nearest')]
note = block[block.index('static void vkm_note_commit('):block.index('/* What the overlay and the session summary read')]
c = re.sub(r'static double vkm_now\(void\) \{.*?\n\}\n', 'static double test_now = 100;\nstatic double vkm_now(void) { return test_now; }\n', block.replace(note, ''), flags=re.S)
main = r'''
static double dx_s; static uint64_t dx_n; static int dx_on, dladdr_calls;
void madeira_gpu_meter_enable(int on) { dx_on = on; }
double madeira_gpu_meter_busy_seconds(void) { return dx_s; }
uint64_t madeira_gpu_meter_cmdbufs(void) { return dx_n; }
#define T(x) do { if (!(x)) { printf("line %d: %s\n", __LINE__, #x); return 1; } } while (0)
#define NEAR(a, b) do { double v = (a) - (b); T(v < 1e-9 && v > -1e-9); } while (0)
int main(int argc, char **argv) {
    if (argc > 1) {   /* switched off */
        setenv("MADEIRA_GPU_METER_VK", "0", 1); madeira_gpu_total_enable(1);
        T(dx_on == 1 && !vkm_attach); madeira_vk_gpu_interval(1, 2); NEAR(madeira_gpu_total_busy_seconds(), 0);
        dx_s = 3; dx_n = 2; NEAR(madeira_gpu_total_busy_seconds(), 3); T(madeira_gpu_total_cmdbufs() == 2); return 0;
    }
    unsetenv("MADEIRA_GPU_METER_VK");   /* on by default */
    madeira_vk_gpu_interval(1, 2); NEAR(madeira_gpu_total_busy_seconds(), 0);       /* nobody reads: nothing counted */
    madeira_gpu_total_enable(1); T(dx_on == 1 && vkm_attach);
    madeira_vk_gpu_interval(10, 11); madeira_vk_gpu_interval(10.5, 11.5);            /* overlap counts once */
    madeira_vk_gpu_interval(10.2, 11.2); madeira_vk_gpu_interval(0, 5); madeira_vk_gpu_interval(12, 12);
    NEAR(madeira_gpu_total_busy_seconds(), 1.5); T(madeira_gpu_total_cmdbufs() == 3);
    NEAR(madeira_gpu_total_busy_seconds(), 1.5);                                     /* a second reader adds nothing */
    dx_s = 0.25; dx_n = 7; madeira_vk_gpu_interval(13, 14);                          /* both moved: DXMT's, once */
    NEAR(madeira_gpu_total_busy_seconds(), 1.75); T(madeira_gpu_total_cmdbufs() == 10 && !vkm_attach);
    madeira_vk_gpu_interval(15, 16); NEAR(madeira_gpu_total_busy_seconds(), 1.75);   /* a second reader right after: still DXMT's */
    T(madeira_gpu_total_cmdbufs() == 10 && !vkm_attach);
    test_now += 3; NEAR(madeira_gpu_total_busy_seconds(), 1.75); T(vkm_attach);      /* DXMT stopped: count here again */
    madeira_vk_gpu_interval(20, 20.5); NEAR(madeira_gpu_total_busy_seconds(), 2.25);
    T(!vkm_caller_is_ui((void *)0x1000) && !vkm_caller_is_ui((void *)0x1000) && dladdr_calls == 1);
    T(vkm_caller_is_ui((void *)0x2004) && vkm_caller_is_ui((void *)0x2004) && dladdr_calls == 2);
    madeira_gpu_total_enable(0); T(dx_on == 0 && !vkm_attach);
    madeira_vk_gpu_interval(30, 31); NEAR(madeira_gpu_total_busy_seconds(), 2.25);
    return 0;
}
'''
head = '''#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
typedef int os_unfair_lock;
#define OS_UNFAIR_LOCK_INIT 0
static void os_unfair_lock_lock(os_unfair_lock *l) { if (*l) abort(); *l = 1; }
static void os_unfair_lock_unlock(os_unfair_lock *l) { *l = 0; }
static int mbg_caller_is_renderbox(void *ra);
'''
cc = shutil.which('clang') or shutil.which('cc') or shutil.which('gcc')
check(bool(cc), 'a C compiler is there')
if cc:
    with tempfile.TemporaryDirectory() as d:
        f = Path(d) / 'm.c'
        f.write_text(head + c + main + 'static int mbg_caller_is_renderbox(void *ra) { dladdr_calls++; return ra == (void *)0x2004; }\n')
        r = subprocess.run([cc, '-std=gnu11', '-Wall', '-Werror', str(f), '-o', d + '/m'], capture_output=True, text=True)
        check(r.returncode == 0, 'the meter compiles ' + r.stderr[:600])
        if r.returncode == 0:
            for args, what in ([], 'on: union, one of two meters, UI left out'), (['off'], 'MADEIRA_GPU_METER_VK = 0 (off): only winemetal counts'):
                r = subprocess.run([d + '/m'] + args, capture_output=True, text=True)
                check(r.returncode == 0, what + ' ' + r.stdout.strip())
commit = gate[gate.index('static void mbg_commit('):gate.index('static void mbg_wrap(')]
check(commit.index('mbg_wait()') < commit.index('vkm_note_commit(self') < commit.index('if (orig)'), 'the handler is attached before the real -commit')
for name in 'Library.swift', 'SessionSummary.swift':
    check('madeira_gpu_meter_' not in (ROOT / 'app/Madeira' / name).read_text(), name + ' reads the combined figure')
kk = (ROOT / 'build/mesa-ios/patches/kosmickrisp-ios-0042-gpu-interval.patch').read_text()
check('extern void madeira_vk_gpu_interval(double start, double end)' in kk and 'weak_import' in kk
      and re.search(r'void madeira_vk_gpu_interval\(double start, double end\)', gate) is not None, 'KosmicKrisp calls it, weak, with the same arguments')
sys.exit(1 if failures else 0)
