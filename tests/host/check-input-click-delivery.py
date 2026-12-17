#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify click-delivery, WM_MOUSEACTIVATE activation, and direct-launch relative pointer fixes.

Checks:
1. ContentView.swift tmAbsoluteClick() sends `F_MOVE | down | F_ABS`, and a C11
   -Werror harness compiling queue_ios.c's exact MOUSEEVENTF_MOVE coordinate
   resolution verifies that absolute clicks update desktop_shm->cursor instead
   of firing at stale (0, 0) (with a negative control without F_MOVE).
2. message_ios.c passes `internal = TRUE` under `#ifdef WINE_IOS` for real user
   mouse clicks (WM_LBUTTONDOWN/WM_RBUTTONDOWN/WM_MBUTTONDOWN) with a cached
   `MADEIRA_CLICK_ACTIVATE=0` kill switch and a bounded `[click-eat]` diagnostic
   (first 8 failures), verified by compiling the production block in a C11
   -Werror behavioral harness; plus driver_ios.c winios_click_focus() promotes
   direct clicks on an already-active top-level window when foreground is held
   elsewhere.
3. ContentView.swift honors `InputSettings.shared.relative` when
   `desktopMode == false` across touchesBegan/Moved/Ended/Cancelled so direct
   launch routes relative deltas (`F_MOVE` without `F_ABS`) while leaving
   touchPointerMode and default absolute direct-launch intact.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


def extract_brace_block(source, signature):
    start = source.index(signature)
    opening = source.index('{', start)
    depth, end = 1, opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


content_view = (root / 'app/Madeira/ContentView.swift').read_text(encoding='utf-8')
queue_ios = (root / 'build/wineserver/queue_ios.c').read_text(encoding='utf-8')
message_ios = (root / 'build/win32u-unix/message_ios.c').read_text(encoding='utf-8')
driver_ios = (root / 'build/win32u-unix/driver_ios.c').read_text(encoding='utf-8')

# ---------------------------------------------------------------- Check 1: tmAbsoluteClick + queue_ios.c
tm_abs = extract_brace_block(content_view, 'private func tmAbsoluteClick(')
check(
    'postSurfacePointer(x, y, F_MOVE | down | F_ABS)' in tm_abs
    and 'postSurfacePointer(x, y, down | F_ABS)' not in tm_abs,
    'ContentView.tmAbsoluteClick includes F_MOVE on button-down so wineserver updates cursor coordinates',
)

q_start = queue_ios.index('    if (flags & MOUSEEVENTF_MOVE)')
q_end = queue_ios.index('    if ((foreground = get_foreground_thread(', q_start)
queue_coord_logic = queue_ios[q_start:q_end]

# ---------------------------------------------------------------- Check 2: message_ios.c + driver_ios.c
ma_start = message_ios.index('                case MA_ACTIVATE:')
ma_end = message_ios.index('                default:', ma_start)
mouse_activate_case = message_ios[ma_start:ma_end]
check(
    'MADEIRA_CLICK_ACTIVATE' in mouse_activate_case
    and '[click-eat]' in mouse_activate_case
    and '#ifdef WINE_IOS' in mouse_activate_case,
    'message_ios.c guards click activation with WINE_IOS, MADEIRA_CLICK_ACTIVATE, and [click-eat] diagnostic',
)

click_focus_fn = extract_brace_block(driver_ios, 'int winios_click_focus( HWND hwnd, const char *why )')

# ---------------------------------------------------------------- Check 3: Direct-launch relative routing
touch_methods = {
    name: extract_brace_block(content_view, f'override func {name}(')
    for name in ('touchesBegan', 'touchesMoved', 'touchesEnded', 'touchesCancelled')
}
for name, body in touch_methods.items():
    check(
        'if touchPointerMode {' in body
        and 'guard desktopMode || InputSettings.shared.relative else {' in body
        and 'guard desktopMode else {' not in body
        and body.index('if touchPointerMode {') < body.index('guard desktopMode || InputSettings.shared.relative else {'),
        f'ContentView.{name} preserves touchPointerMode and routes relative mode in direct launch',
    )

moved = touch_methods['touchesMoved']
check(
    'if InputSettings.shared.relative {' in moved
    and 'postSurfacePointer(ix, iy, F_MOVE)' in moved
    and 'postSurfaceTouchMove(x, y)' in moved,
    'ContentView.touchesMoved emits relative F_MOVE without F_ABS when relative mode is enabled in direct launch',
)

# ---------------------------------------------------------------- C11 -Werror behavioral harnesses
cc = os.environ.get('CC', 'cc')
if shutil.which(cc) is None:
    print(f'FAIL: C compiler {cc} not found')
    sys.exit(1)

queue_harness = r'''
#include <assert.h>
#include <stdio.h>

#define MOUSEEVENTF_MOVE       0x0001u
#define MOUSEEVENTF_LEFTDOWN   0x0002u
#define MOUSEEVENTF_LEFTUP     0x0004u
#define MOUSEEVENTF_RIGHTDOWN  0x0008u
#define MOUSEEVENTF_RIGHTUP    0x0010u
#define MOUSEEVENTF_MIDDLEDOWN 0x0020u
#define MOUSEEVENTF_MIDDLEUP   0x0040u
#define MOUSEEVENTF_ABSOLUTE   0x8000u

typedef struct { struct { int x, y; } cursor; } desktop_shm_t;
typedef struct { struct { int x, y; unsigned int flags; } mouse; } hw_input_t;

static void resolve_mouse_coords(desktop_shm_t *desktop_shm, const hw_input_t *input,
                                 int *out_x, int *out_y, unsigned int *out_flags) {
    unsigned int flags = input->mouse.flags;
    int x = 0, y = 0;
''' + queue_coord_logic + r'''
    if (flags & MOUSEEVENTF_MOVE) {
        desktop_shm->cursor.x = x;
        desktop_shm->cursor.y = y;
    }
    *out_x = x;
    *out_y = y;
    *out_flags = flags;
}

int main(void) {
    desktop_shm_t shm = {{0, 0}};
    int x = 0, y = 0;
    unsigned int flags = 0;

    // Negative control: without F_MOVE, right-click at (640, 360) hits stale (0, 0).
    hw_input_t broken = {{640, 360, MOUSEEVENTF_RIGHTDOWN | MOUSEEVENTF_ABSOLUTE}};
    resolve_mouse_coords(&shm, &broken, &x, &y, &flags);
    assert(x == 0 && y == 0 && shm.cursor.x == 0 && shm.cursor.y == 0);

    // Fixed tmAbsoluteClick: F_MOVE | F_RDOWN | F_ABS updates cursor and clicks at (640, 360).
    hw_input_t rdown = {{640, 360, MOUSEEVENTF_MOVE | MOUSEEVENTF_RIGHTDOWN | MOUSEEVENTF_ABSOLUTE}};
    resolve_mouse_coords(&shm, &rdown, &x, &y, &flags);
    assert(x == 640 && y == 360 && shm.cursor.x == 640 && shm.cursor.y == 360);
    assert((flags & (MOUSEEVENTF_MOVE | MOUSEEVENTF_RIGHTDOWN)) == (MOUSEEVENTF_MOVE | MOUSEEVENTF_RIGHTDOWN));

    // Following F_RUP | F_ABS lands at the updated (640, 360).
    hw_input_t rup = {{640, 360, MOUSEEVENTF_RIGHTUP | MOUSEEVENTF_ABSOLUTE}};
    resolve_mouse_coords(&shm, &rup, &x, &y, &flags);
    assert(x == 640 && y == 360);

    // Middle click at (220, 180) works the same way.
    hw_input_t mdown = {{220, 180, MOUSEEVENTF_MOVE | MOUSEEVENTF_MIDDLEDOWN | MOUSEEVENTF_ABSOLUTE}};
    resolve_mouse_coords(&shm, &mdown, &x, &y, &flags);
    assert(x == 220 && y == 180 && shm.cursor.x == 220 && shm.cursor.y == 180);

    // Relative delta (F_MOVE without F_ABS) adds to current cursor.
    hw_input_t rel = {{15, -20, MOUSEEVENTF_MOVE}};
    resolve_mouse_coords(&shm, &rel, &x, &y, &flags);
    assert(x == 235 && y == 160);

    puts("PASS: queue_ios.c MOUSEEVENTF_MOVE coordinate preservation verified (including negative control)");
    return 0;
}
'''

activate_harness = r'''
#define WINE_IOS 1
#include <assert.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int BOOL;
typedef unsigned int UINT;
typedef unsigned int DWORD;
typedef long LONG;
typedef void *HWND;
#define TRUE 1
#define FALSE 0
#define MA_ACTIVATE 1
#define WM_LBUTTONDOWN 0x0201u
#define WM_RBUTTONDOWN 0x0204u
#define WM_MBUTTONDOWN 0x0207u
#define WM_XBUTTONDOWN 0x020Bu

typedef struct { HWND hwnd; UINT message; } MSG;

static int fg_calls;
static BOOL last_mouse, last_internal;
static HWND last_hwnd;
static BOOL fg_lock_active;
static BOOL fg_hard_fail;
static int click_eat_logs;

static BOOL set_foreground_window(HWND hwnd, BOOL mouse, BOOL internal) {
    fg_calls++;
    last_hwnd = hwnd;
    last_mouse = mouse;
    last_internal = internal;
    if (fg_hard_fail) return FALSE;
    if (fg_lock_active && !internal) return FALSE;
    return TRUE;
}

static int fake_dprintf(int fd, const char *fmt, ...) {
    char buf[512];
    va_list ap;
    (void)fd;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (strstr(buf, "[click-eat]")) click_eat_logs++;
    return 0;
}
#define dprintf fake_dprintf

static BOOL run_mouse_activate(HWND hwndTop, MSG *msg) {
    BOOL eat_msg = FALSE;
    UINT ret = MA_ACTIVATE;
    switch (ret) {
''' + mouse_activate_case + r'''
    default:
        break;
    }
    return eat_msg;
}

int main(void) {
    HWND top = (HWND)0x10020;
    HWND child = (HWND)0x10024;
    const char *env = getenv("MADEIRA_CLICK_ACTIVATE");
    int disabled = env && env[0] == '0' && !env[1];

    fg_lock_active = TRUE;
    fg_hard_fail = FALSE;

    if (!disabled) {
        // Real user clicks pass internal=TRUE and defeat inter-process foreground lock.
        UINT msgs[] = {WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN};
        for (int i = 0; i < 3; i++) {
            MSG m = {child, msgs[i]};
            BOOL eaten = run_mouse_activate(top, &m);
            assert(eaten == FALSE);
            assert(last_hwnd == top && last_mouse == TRUE && last_internal == TRUE);
        }
        assert(click_eat_logs == 0);

        // WM_XBUTTONDOWN keeps internal=FALSE.
        MSG xm = {child, WM_XBUTTONDOWN};
        BOOL eaten_x = run_mouse_activate(top, &xm);
        assert(eaten_x == TRUE && last_internal == FALSE);
        assert(click_eat_logs == 1);

        // Bounded diagnostic: 20 hard failures log at most 8 total [click-eat] lines.
        fg_hard_fail = TRUE;
        for (int i = 0; i < 20; i++) {
            MSG m = {child, WM_LBUTTONDOWN};
            assert(run_mouse_activate(top, &m) == TRUE);
        }
        assert(click_eat_logs == 8);
        puts("PASS: message_ios.c passes internal=TRUE on real clicks and bounds [click-eat] logs to 8");
    } else {
        // Kill switch MADEIRA_CLICK_ACTIVATE=0 restores upstream internal=FALSE behavior.
        MSG m = {child, WM_LBUTTONDOWN};
        BOOL eaten = run_mouse_activate(top, &m);
        assert(eaten == TRUE && last_internal == FALSE);
        assert(click_eat_logs == 1);
        puts("PASS: MADEIRA_CLICK_ACTIVATE=0 restores upstream internal=FALSE behavior");
    }
    return 0;
}
'''

focus_harness = r'''
#include <assert.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int BOOL;
typedef unsigned int DWORD;
typedef long LONG;
typedef void *HWND;
#define TRUE 1
#define FALSE 0
#define GA_ROOT 2
#define GWL_STYLE (-16)
#define WS_MINIMIZE 0x20000000u
#define WS_DISABLED 0x08000000u
#define GUI_INMENUMODE 0x4u
#define GUI_INMOVESIZE 0x2u

typedef struct {
    DWORD cbSize;
    DWORD flags;
    HWND hwndActive;
    HWND hwndFocus;
} GUITHREADINFO;

static HWND g_root = (HWND)0x20010;
static HWND g_child = (HWND)0x20014;
static HWND g_other = (HWND)0x30000;
static HWND g_fg = NULL;
static HWND g_active = NULL;
static HWND g_focus = NULL;
static int g_fg_calls = 0;
static BOOL g_fg_internal = FALSE;

static DWORD GetCurrentThreadId(void) { return 42; }
static HWND NtUserGetAncestor(HWND hwnd, int flags) {
    (void)flags;
    if (hwnd == g_root || hwnd == g_child) return g_root;
    return hwnd;
}
static DWORD get_window_thread(HWND hwnd, DWORD *pid) {
    (void)hwnd;
    if (pid) *pid = 1;
    return 42;
}
static BOOL NtUserGetGUIThreadInfo(DWORD tid, GUITHREADINFO *info) {
    (void)tid;
    info->flags = 0;
    info->hwndActive = g_active;
    info->hwndFocus = g_focus;
    return TRUE;
}
static DWORD get_window_long(HWND hwnd, int idx) { (void)hwnd; (void)idx; return 0; }
static HWND NtUserGetForegroundWindow(void) { return g_fg; }
static BOOL set_foreground_window(HWND hwnd, BOOL mouse, BOOL internal) {
    (void)mouse;
    g_fg_calls++;
    g_fg_internal = internal;
    g_fg = hwnd;
    return TRUE;
}
static void NtUserSetFocus(HWND hwnd) { g_focus = hwnd; }
static HWND get_focus(void) { return g_focus; }
static LONG InterlockedIncrement(LONG *v) { return ++(*v); }
static int fake_dprintf(int fd, const char *fmt, ...) { (void)fd; (void)fmt; return 0; }
#define dprintf fake_dprintf

''' + click_focus_fn + r'''

int main(void) {
    const char *env = getenv("MADEIRA_CLICK_ACTIVATE");
    int disabled = env && env[0] == '0' && !env[1];

    // Top-level window is active, nobody is foreground, no focus yet.
    g_active = g_root;
    g_fg = NULL;
    g_focus = NULL;
    g_fg_calls = 0;
    assert(winios_click_focus(g_root, "click") == 1);
    assert(g_focus == g_root);
    if (!disabled) {
        assert(g_fg_calls == 1 && g_fg == g_root && g_fg_internal == TRUE);
    } else {
        assert(g_fg_calls == 0 && g_fg == NULL);
    }

    // Child click does not bypass WM_MOUSEACTIVATE to force foreground in winios_click_focus,
    // while still assigning keyboard focus when the active root had none.
    g_fg = g_other;
    g_focus = NULL;
    g_fg_calls = 0;
    assert(winios_click_focus(g_child, "click") == 1);
    assert(g_fg_calls == 0 && g_focus == g_root);

    puts(disabled
         ? "PASS: winios_click_focus respects MADEIRA_CLICK_ACTIVATE=0"
         : "PASS: winios_click_focus promotes direct top-level clicks to foreground and sets focus");
    return 0;
}
'''

with tempfile.TemporaryDirectory(prefix='madeira-click-delivery-') as tmp:
    tmp_path = Path(tmp)
    clean_env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_CLICK_ACTIVATE'}

    for name, src, runs in (
        ('queue_coords', queue_harness, [(clean_env, 'queue_ios.c coordinate harness')]),
        (
            'click_activate',
            activate_harness,
            [
                (clean_env, 'message_ios.c click activation default ON harness'),
                (dict(clean_env, MADEIRA_CLICK_ACTIVATE='0'), 'message_ios.c MADEIRA_CLICK_ACTIVATE=0 kill switch'),
            ],
        ),
        (
            'click_focus',
            focus_harness,
            [
                (clean_env, 'driver_ios.c winios_click_focus default ON harness'),
                (dict(clean_env, MADEIRA_CLICK_ACTIVATE='0'), 'driver_ios.c winios_click_focus MADEIRA_CLICK_ACTIVATE=0'),
            ],
        ),
    ):
        c_file = tmp_path / f'{name}.c'
        exe = tmp_path / name
        c_file.write_text(src, encoding='utf-8')
        comp = subprocess.run(
            [cc, '-std=c11', '-Wall', '-Wextra', '-Werror', str(c_file), '-o', str(exe)],
            capture_output=True,
            text=True,
        )
        if comp.returncode != 0:
            print(f'FAIL: {name} failed to compile:\n{comp.stderr}')
            failures += 1
            continue
        for env, label in runs:
            res = subprocess.run([str(exe)], capture_output=True, text=True, env=env)
            if res.stdout.strip():
                print(res.stdout.strip())
            if res.returncode != 0:
                print(f'FAIL: {label}:\n{res.stderr}')
                failures += 1
            else:
                check(True, label)

print('PASS' if failures == 0 else f'FAIL ({failures})')
sys.exit(1 if failures else 0)
