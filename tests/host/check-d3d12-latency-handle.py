#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_D3D12_LATENCY_HANDLE: a game may close the frame latency handle it was given.

Runs swap_GetFrameLatencyWaitableObject and the CloseHandle of swap_Release, cut out of madeira_d3d12.c, over a small
handle table that reuses numbers as Windows does.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
s = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(head, must=1):
    if not must and s.count(head) != 1: return ''
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
close = '        if (s->latency_event) CloseHandle(s->latency_event);\n'
assert s.count(close) == 1
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STDMETHODCALLTYPE
#define TRUE 1
#define FALSE 0
#define DUPLICATE_SAME_ACCESS 2
#define d3d12_log(...) ((void)0)
typedef void *HANDLE; typedef unsigned DWORD; typedef struct { int x; } IDXGISwapChain4;
static DWORD GetEnvironmentVariableA(const char *n, char *v, DWORD z) { const char *e = getenv(n); if (!e) return 0; strncpy(v, e, z); return strlen(e); }
struct mad_swapchain { int x; HANDLE latency_event; };
/* handle number -> object; the lowest free number is given out next */
static int H[32], objs;
static HANDLE put(int o) { int i = 1; while (H[i]) i++; H[i] = o; return (HANDLE)(intptr_t)(i * 4); }
static int obj(HANDLE h) { return h ? H[(intptr_t)h / 4] : 0; }
static HANDLE CreateEventW(void *a, int m, int set, void *n) { return put(++objs); }
static int CloseHandle(HANDLE h) { int ok = !!obj(h); H[(intptr_t)h / 4] = 0; return ok; }
static HANDLE GetCurrentProcess(void) { return (HANDLE)-1; }
static int DuplicateHandle(HANDLE p, HANDLE h, HANDLE q, HANDLE *out, DWORD a, int i, DWORD o) { if (!obj(h)) return 0; *out = put(obj(h)); return 1; }
''' + func('static int mad_latency_dup_on(void) {', 0) + func('static HANDLE STDMETHODCALLTYPE swap_GetFrameLatencyWaitableObject(') + r'''
int main(void) {
    struct mad_swapchain sc = { 0 }, *s = &sc; HANDLE a = swap_GetFrameLatencyWaitableObject((IDXGISwapChain4 *)s), b, other; int ev = obj(a), mine;
    CloseHandle(a);                                   /* the game is done with it: ResizeBuffers, or shutting down */
    other = CreateEventW(0, 0, 0, 0); mine = obj(other);   /* another thread makes an event */
    b = swap_GetFrameLatencyWaitableObject((IDXGISwapChain4 *)s);
    printf("second handle %s, ", obj(b) == ev ? "waits on the swapchain" : obj(b) == mine ? "is another object" : "is dead");
    if (b != other) CloseHandle(b);
''' + close + r'''
    printf("the other event is %s after the swapchain's Release\n", obj(other) == mine ? "alive" : "CLOSED");
    return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, want, what in ((None, "second handle waits on the swapchain, the other event is alive after the swapchain's Release", 'unset: the game closes its own copy'),
                              ('0', "second handle is another object, the other event is CLOSED after the swapchain's Release", '0: the runtime handle itself, as before')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_D3D12_LATENCY_HANDLE'}
        if value: env['MADEIRA_D3D12_LATENCY_HANDLE'] = value
        r = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=60)
        got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
        bad += got != want
        print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
sys.exit(bool(bad))
