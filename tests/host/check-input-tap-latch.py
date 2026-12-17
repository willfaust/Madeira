#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 mugnimaestra
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Verify trackpad/key tap frame pacing (Winios.m + ContentView.swift) and virtual
Xbox touch button minimum press latch (TouchGamepad.swift).

Unreal Engine's DeviceButtonState and KiriKiri2/visual-novel key loops require
distinct pressed and released frames. Quick taps (< 30 ms at 30 fps) or
same-frame DOWN + UP drains collapse into a single tick and can drop clicks or
keys.

Checks:
1. Compiles the production Winios.m input ring + winios_drain_input() on host
   (-std=c11 -Wall -Wextra -Werror) and verifies:
   - Back-to-back LEFTDOWN+LEFTUP, RIGHTDOWN+RIGHTUP, MIDDLEDOWN+MIDDLEUP are
     separated across drains by >= 40 ms.
   - Normal held drags (> 40 ms) and MOVE events release with zero added delay.
   - Unrelated button releases are never blocked by another button's down time.
   - Back-to-back WINIOS_EV_KEY DOWN+UP for the same VK splits across drains by
     >= 40 ms while winios_has_pending_paced_input() returns 1.
   - Independent keys are never blocked by another key's down time, and held
     keys (>= 40 ms) release with zero extra delay.
   - MADEIRA_INPUT_TAP_PACE=0 disables both mouse and key release pacing.
2. Compiles TouchGamepad.swift's pure touch state + TouchTapLatch with swiftc
   (skipped gracefully when swiftc is absent) and verifies:
   - Short taps (13 ms) on digital buttons/triggers return a positive remaining
     hold up to the 45 ms minimum window.
   - Normal holds (>= 45 ms) and analog sticks (LS/RS) return 0 remaining hold.
   - Negative/clamped clock deltas never return negative or > minimumHold.
3. Verifies UIKit TouchPadView wires TouchTapLatch on touchesEnded and cancels
   pending latched releases on touchesCancelled/releaseAll/deinit, and verifies
   ContentView.swift schedules delayed release for synthetic trackpad clicks.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


winios = (app / 'Winios/Winios.m').read_text(encoding='utf-8')
content_view = (app / 'ContentView.swift').read_text(encoding='utf-8')
touch_gamepad = (app / 'TouchGamepad.swift').read_text(encoding='utf-8')

queue = winios[winios.index('#define WINIOS_RING_SIZE'):winios.index('static void winios_game_cursor_touch(int x, int y);')]
drain_input = winios[winios.index('static BOOL winios_drain_input(void)'):winios.index('BOOL winios_pProcessEvents(DWORD mask)')]

c_harness = r'''
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stddef.h>
#include <stdlib.h>

typedef int BOOL;
#define TRUE 1
#define FALSE 0

static _Atomic unsigned long test_ns = 1000000000UL;
static double CACurrentMediaTime(void) { return atomic_load(&test_ns) / 1000000000.0; }

struct MouseEv { int x, y; unsigned int flags, data; double at; };
static struct MouseEv mouse_log[128];
static int mouse_n = 0;

struct KeyEv { unsigned short vk; unsigned int flags; double at; };
static struct KeyEv key_log[128];
static int key_n = 0;

static void winios_drv_post_text(unsigned int scalar, unsigned short vk, int shift) {
    (void)scalar; (void)vk; (void)shift;
}
static void winios_drv_post_key(unsigned short vk, unsigned int flags) {
    assert(key_n < 128);
    key_log[key_n++] = (struct KeyEv){vk, flags, CACurrentMediaTime()};
}
static void winios_drv_post_mouse(int x, int y, unsigned int flags, unsigned int data, void *hwnd) {
    (void)hwnd;
    assert(mouse_n < 128);
    mouse_log[mouse_n++] = (struct MouseEv){x, y, flags, data, CACurrentMediaTime()};
}
''' + queue + '\n' + drain_input + r'''
static const unsigned int F_MOVE = 0x0001u;
static const unsigned int F_LDOWN = 0x0002u;
static const unsigned int F_LUP = 0x0004u;
static const unsigned int F_RDOWN = 0x0008u;
static const unsigned int F_RUP = 0x0010u;
static const unsigned int F_MDOWN = 0x0020u;
static const unsigned int F_MUP = 0x0040u;
static const unsigned int F_ABS = 0x8000u;

int main(void) {
    if (getenv("MADEIRA_INPUT_TAP_PACE") && getenv("MADEIRA_INPUT_TAP_PACE")[0] == '0') {
        // Kill switch MADEIRA_INPUT_TAP_PACE=0: both mouse and key taps drain immediately.
        mouse_n = 0;
        key_n = 0;
        atomic_store(&test_ns, 1000000000UL);
        winios_q_push_ev(WINIOS_EV_MOUSE, 500, 400, F_LDOWN, 0);
        winios_q_push_ev(WINIOS_EV_MOUSE, 500, 400, F_LUP, 0);
        winios_q_push_ev(WINIOS_EV_KEY, 0x0D, 0, 0, 0);
        winios_q_push_ev(WINIOS_EV_KEY, 0x0D, 0, KEYEVENTF_KEYUP, 0);
        assert(winios_drain_input() == TRUE);
        assert(mouse_n == 2 && mouse_log[0].flags == F_LDOWN && mouse_log[1].flags == F_LUP);
        assert(key_n == 2 && key_log[0].vk == 0x0D && key_log[0].flags == 0);
        assert(key_log[1].vk == 0x0D && key_log[1].flags == KEYEVENTF_KEYUP);
        assert(winios_has_pending_paced_input() == 0);
        puts("PASS: MADEIRA_INPUT_TAP_PACE=0 disables both mouse and key tap pacing");
        return 0;
    }

    // 1. Back-to-back left click must split across drains by >= 40 ms.
    mouse_n = 0;
    atomic_store(&test_ns, 1000000000UL);
    winios_q_push_ev(WINIOS_EV_MOUSE, 500, 400, F_LDOWN, 0);
    winios_q_push_ev(WINIOS_EV_MOUSE, 500, 400, F_LUP, 0);
    assert(winios_drain_input() == TRUE);
    assert(mouse_n == 1 && mouse_log[0].flags == F_LDOWN);
    assert(winios_has_pending_paced_input() == 1);

    // 20 ms later: still paced, must NOT deliver LUP yet; pending wakeup remains armed.
    atomic_fetch_add(&test_ns, 20000000UL);
    assert(winios_drain_input() == FALSE);
    assert(mouse_n == 1);
    assert(winios_has_pending_paced_input() == 1);

    // 45 ms total after LDOWN: LUP drains cleanly and clears pending wakeup.
    atomic_fetch_add(&test_ns, 25000000UL);
    assert(winios_drain_input() == TRUE);
    assert(mouse_n == 2 && mouse_log[1].flags == F_LUP);
    assert(mouse_log[1].at - mouse_log[0].at >= 0.040);
    assert(winios_has_pending_paced_input() == 0);

    // 2. Right click and middle click follow the same rule.
    mouse_n = 0;
    atomic_store(&test_ns, 2000000000UL);
    winios_q_push_ev(WINIOS_EV_MOUSE, 300, 200, F_RDOWN, 0);
    winios_q_push_ev(WINIOS_EV_MOUSE, 300, 200, F_RUP, 0);
    assert(winios_drain_input() == TRUE && mouse_n == 1 && mouse_log[0].flags == F_RDOWN);
    atomic_fetch_add(&test_ns, 42000000UL);
    assert(winios_drain_input() == TRUE && mouse_n == 2 && mouse_log[1].flags == F_RUP);

    mouse_n = 0;
    atomic_store(&test_ns, 3000000000UL);
    winios_q_push_ev(WINIOS_EV_MOUSE, 300, 200, F_MDOWN, 0);
    winios_q_push_ev(WINIOS_EV_MOUSE, 300, 200, F_MUP, 0);
    assert(winios_drain_input() == TRUE && mouse_n == 1 && mouse_log[0].flags == F_MDOWN);
    atomic_fetch_add(&test_ns, 42000000UL);
    assert(winios_drain_input() == TRUE && mouse_n == 2 && mouse_log[1].flags == F_MUP);

    // 3. Combined MOVE|LEFTDOWN + LEFTUP (touch down/up) also splits across frames.
    mouse_n = 0;
    atomic_store(&test_ns, 4000000000UL);
    winios_q_push_ev(WINIOS_EV_MOUSE, 100, 100, F_MOVE | F_LDOWN | F_ABS, 0);
    winios_q_push_ev(WINIOS_EV_MOUSE, 100, 100, F_LUP | F_ABS, 0);
    assert(winios_drain_input() == TRUE && mouse_n == 1);
    atomic_fetch_add(&test_ns, 41000000UL);
    assert(winios_drain_input() == TRUE && mouse_n == 2 && (mouse_log[1].flags & F_LUP));

    // 4. Held drag (>40ms) releases immediately, and MOVE is never delayed.
    mouse_n = 0;
    atomic_store(&test_ns, 5000000000UL);
    winios_q_push_ev(WINIOS_EV_MOUSE, 10, 10, F_LDOWN, 0);
    winios_q_push_ev(WINIOS_EV_MOUSE, 20, 20, F_MOVE | F_ABS, 0);
    assert(winios_drain_input() == TRUE && mouse_n == 2); // LDOWN + MOVE both delivered
    atomic_fetch_add(&test_ns, 60000000UL);
    winios_q_push_ev(WINIOS_EV_MOUSE, 20, 20, F_LUP, 0);
    assert(winios_drain_input() == TRUE && mouse_n == 3 && mouse_log[2].flags == F_LUP);

    // 5. Unrelated button UP (RIGHTUP right after LEFTDOWN) is NOT blocked.
    mouse_n = 0;
    atomic_store(&test_ns, 6000000000UL);
    winios_q_push_ev(WINIOS_EV_MOUSE, 50, 50, F_LDOWN, 0);
    winios_q_push_ev(WINIOS_EV_MOUSE, 50, 50, F_RUP, 0);
    assert(winios_drain_input() == TRUE && mouse_n == 2);
    assert(winios_has_pending_paced_input() == 0);

    // 6. Flushed tap release followed immediately by cursor move preserves FIFO:
    //    MOVE must NOT overtake paced LUP (zero micro-drag) and drains right after LUP.
    mouse_n = 0;
    atomic_store(&test_ns, 7000000000UL);
    winios_q_push_ev(WINIOS_EV_MOUSE, 100, 100, F_LDOWN, 0);
    winios_q_push_ev(WINIOS_EV_MOUSE, 100, 100, F_LUP, 0);
    winios_q_push_ev(WINIOS_EV_MOUSE, 140, 160, F_MOVE | F_ABS, 0);
    assert(winios_drain_input() == TRUE && mouse_n == 1 && mouse_log[0].flags == F_LDOWN);
    assert(winios_has_pending_paced_input() == 1);
    atomic_fetch_add(&test_ns, 20000000UL);
    assert(winios_drain_input() == FALSE && mouse_n == 1);
    atomic_fetch_add(&test_ns, 25000000UL);
    assert(winios_drain_input() == TRUE && mouse_n == 3);
    assert(mouse_log[1].flags == F_LUP && mouse_log[1].x == 100 && mouse_log[1].y == 100);
    assert(mouse_log[2].flags == (F_MOVE | F_ABS) && mouse_log[2].x == 140 && mouse_log[2].y == 160);
    assert(winios_has_pending_paced_input() == 0);

    // 7. WINIOS_EV_KEY same-key tap splits across drains by >= 40 ms and arms wakeup.
    key_n = 0;
    atomic_store(&test_ns, 8000000000UL);
    winios_q_push_ev(WINIOS_EV_KEY, 0x0D, 0, 0, 0);
    winios_q_push_ev(WINIOS_EV_KEY, 0x0D, 0, KEYEVENTF_KEYUP, 0);
    winios_q_push_ev(WINIOS_EV_KEY, 0x1B, 0, 0, 0);
    assert(winios_drain_input() == TRUE);
    assert(key_n == 1 && key_log[0].vk == 0x0D && key_log[0].flags == 0);
    assert(winios_has_pending_paced_input() == 1);

    atomic_fetch_add(&test_ns, 20000000UL);
    assert(winios_drain_input() == FALSE && key_n == 1);
    assert(winios_has_pending_paced_input() == 1);

    atomic_fetch_add(&test_ns, 25000000UL);
    assert(winios_drain_input() == TRUE && key_n == 3);
    assert(key_log[1].vk == 0x0D && key_log[1].flags == KEYEVENTF_KEYUP);
    assert(key_log[1].at - key_log[0].at >= 0.040);
    assert(key_log[2].vk == 0x1B && key_log[2].flags == 0);
    assert(winios_has_pending_paced_input() == 0);

    // 8. Independent key DOWN/UP is NOT blocked by another key's down time.
    key_n = 0;
    atomic_store(&test_ns, 9000000000UL);
    winios_q_push_ev(WINIOS_EV_KEY, 'A', 0, 0, 0);
    winios_q_push_ev(WINIOS_EV_KEY, 'B', 0, 0, 0);
    winios_q_push_ev(WINIOS_EV_KEY, 'C', 0, KEYEVENTF_KEYUP, 0);
    assert(winios_drain_input() == TRUE && key_n == 3);
    assert(key_log[0].vk == 'A' && key_log[1].vk == 'B' && key_log[2].vk == 'C');
    assert(winios_has_pending_paced_input() == 0);

    // 9. Held key (>= 40 ms) releases immediately with zero extra delay.
    key_n = 0;
    atomic_store(&test_ns, 10000000000UL);
    winios_q_push_ev(WINIOS_EV_KEY, 0x20, 0, 0, 0);
    assert(winios_drain_input() == TRUE && key_n == 1 && key_log[0].vk == 0x20);
    atomic_fetch_add(&test_ns, 60000000UL);
    winios_q_push_ev(WINIOS_EV_KEY, 0x20, 0, KEYEVENTF_KEYUP, 0);
    assert(winios_drain_input() == TRUE && key_n == 2 && key_log[1].flags == KEYEVENTF_KEYUP);
    assert(winios_has_pending_paced_input() == 0);

    puts("PASS: Winios mouse and key tap pacing split quick taps >=40ms without delaying holds, moves, or independent keys");
    return 0;
}
'''

pure_swift = touch_gamepad.split('// MARK: - Pure touch state', 1)[1].split('// MARK: - UIKit touch lifetime', 1)[0]
pure_swift = pure_swift[pure_swift.index('struct GamepadSample'):]

swift_harness = r'''
// Verify TouchTapLatch minimum hold semantics for digital buttons vs analog sticks.
assert(TouchTapLatch.minimumHold >= 0.040 && TouchTapLatch.minimumHold <= 0.060)
for btn in ["A", "B", "X", "Y", "LB", "RB", "Menu", "View", "D↑", "LT", "RT"] {
    let rem13 = TouchTapLatch.remainingHold(action: btn, pressedAt: 10.0, releasedAt: 10.013)
    assert(rem13 > 0.025 && rem13 <= TouchTapLatch.minimumHold, "13ms tap on \(btn) must latch")
    let rem60 = TouchTapLatch.remainingHold(action: btn, pressedAt: 10.0, releasedAt: 10.060)
    assert(rem60 == 0, "60ms hold on \(btn) must release immediately")
    let remNeg = TouchTapLatch.remainingHold(action: btn, pressedAt: 10.0, releasedAt: 9.5)
    assert(remNeg >= 0 && remNeg <= TouchTapLatch.minimumHold, "negative delta clamped")
}
for stick in ["LS", "RS"] {
    assert(TouchTapLatch.remainingHold(action: stick, pressedAt: 10.0, releasedAt: 10.005) == 0,
           "analog stick \(stick) must never latch")
}
print("PASS: TouchTapLatch holds short digital taps to 45ms without latching holds or analog sticks")
'''

with tempfile.TemporaryDirectory(prefix='madeira-input-latch-') as tmp:
    tmp_path = Path(tmp)

    c_src = tmp_path / 'test_winios.c'
    c_exe = tmp_path / 'test_winios'
    c_src.write_text(c_harness, encoding='utf-8')
    comp_c = subprocess.run(
        [os.environ.get('CC', 'cc'), '-std=c11', '-Wall', '-Wextra', '-Werror', '-pthread', str(c_src), '-o', str(c_exe)],
        capture_output=True,
        text=True,
    )
    if comp_c.returncode != 0:
        print('FAIL: Winios C pacing test failed to compile:\n' + comp_c.stderr)
        failures += 1
    else:
        clean_env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_INPUT_TAP_PACE'}
        run_c = subprocess.run([str(c_exe)], capture_output=True, text=True, env=clean_env)
        print(run_c.stdout.strip())
        if run_c.returncode != 0:
            print('FAIL: Winios C pacing test failed:\n' + run_c.stderr)
            failures += 1
        else:
            check(True, 'Winios mouse and key tap pacing C behavioral harness passed')

        run_off = subprocess.run(
            [str(c_exe)],
            capture_output=True,
            text=True,
            env=dict(clean_env, MADEIRA_INPUT_TAP_PACE='0'),
        )
        print(run_off.stdout.strip())
        if run_off.returncode != 0:
            print('FAIL: Winios C kill-switch test failed:\n' + run_off.stderr)
            failures += 1
        else:
            check(True, 'Winios MADEIRA_INPUT_TAP_PACE=0 kill switch C behavioral harness passed')

    swiftc = os.environ.get('SWIFTC', 'swiftc')
    if shutil.which(swiftc) is None:
        print(f'SKIP: {swiftc} not found on PATH; skipping TouchTapLatch Swift behavioral harness')
    else:
        s_src = tmp_path / 'test_latch.swift'
        s_exe = tmp_path / 'test_latch'
        s_src.write_text('import Foundation\n' + pure_swift + '\n' + swift_harness, encoding='utf-8')
        comp_s = subprocess.run(
            [swiftc, str(s_src), '-o', str(s_exe)],
            capture_output=True,
            text=True,
        )
        if comp_s.returncode != 0:
            print('FAIL: TouchTapLatch Swift test failed to compile:\n' + comp_s.stderr)
            failures += 1
        else:
            run_s = subprocess.run([str(s_exe)], capture_output=True, text=True)
            print(run_s.stdout.strip())
            if run_s.returncode != 0:
                print('FAIL: TouchTapLatch Swift test failed:\n' + run_s.stderr)
                failures += 1
            else:
                check(True, 'TouchTapLatch Swift behavioral harness passed')

# Structural wiring checks in UIKit TouchPadView and trackpad ContentView
check(
    'TouchTapLatch.remainingHold(' in touch_gamepad and 'pendingReleases' in touch_gamepad and 'cancel()' in touch_gamepad,
    'TouchPadView wires TouchTapLatch on touchesEnded and cancels pending latches on teardown/cancel',
)
check(
    'postTrackpadClick(' in content_view and 'asyncAfter(deadline: .now() +' in content_view
    and 'flushPendingTrackpadClicks()' in content_view and 'DispatchWorkItem' in content_view,
    'ContentView schedules delayed trackpad click release and flushes pending clicks before cursor movement',
)
driver_ios = (root / 'build/win32u-unix/driver_ios.c').read_text(encoding='utf-8')
message_ios = (root / 'build/win32u-unix/message_ios.c').read_text(encoding='utf-8')
check(
    'winios_has_pending_paced_input' in driver_ios and 'winios_input_wake_thread()' in message_ios,
    'win32u wait_message wakes idle GetMessage threads while Winios has pending paced input',
)

print('PASS' if failures == 0 else f'FAIL ({failures})')
sys.exit(1 if failures else 0)
