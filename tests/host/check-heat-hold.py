#!/usr/bin/env python3
"""heat-hold and power-notice: the rules, run on the host.

C: ios_clamp_step / madeira_cpu_clamped_seconds from build/ntdll-unix/server_ios.c, compiled and fed 250 ms samples.
Swift (skipped without swiftc): HeatHold and PowerNoticeRule from app/Madeira/FPSOverlay.swift (heat-hold-begin/end).
Text: the off lines, the notice in the session view and the bridging header.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
server = (root / 'build/ntdll-unix/server_ios.c').read_text()
overlay = (root / 'app/Madeira/FPSOverlay.swift').read_text()
library = (root / 'app/Madeira/Library.swift').read_text()
failed = 0


def check(name, ok):
    global failed
    print(('ok    ' if ok else 'FAIL  ') + name)
    failed += not ok


start = server.index('static volatile int ios_clamp_secs;')
end = server.index('\n}\n', server.index('int madeira_cpu_clamped_seconds( void )')) + 3
C = r'''
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
static uint64_t clock_ns = 1000000000ull; static int logs;
static uint64_t ios_bg_now_ns( void ) { return clock_ns; }
static void wine_log_write( const char *f, ... ) { logs++; }
''' + server[start:end] + r'''
static void run( double secs, double p, double e, double ghz )
{
    int i; for (i = 0; i < secs * 4; i++) { clock_ns += 250000000ull; ios_clamp_step( clock_ns, "t", 250, p * 250, e * 250, ghz ); }
}
#define T(name, c) printf( "%s  C: %s (%d s)\n", (c) ? "ok  " : "FAIL", name, madeira_cpu_clamped_seconds() )
int main(void)
{
    run( 20, 1.5, 0.5, 3.0 );  T( "fast cores at 3 GHz: no clamp", madeira_cpu_clamped_seconds() == 0 && !logs );
    run( 20, 0.0, 2.2, 0.0 );  T( "Waterpark Simulator 216, no P time: clamp", madeira_cpu_clamped_seconds() >= 15 && logs == 1 );
    run( 10, 1.5, 0.5, 3.0 );  T( "back at 3 GHz: over", madeira_cpu_clamped_seconds() == 0 && logs == 2 );
    run( 20, 0.6, 2.4, 1.31 ); T( "Resident Evil 6 221, P at 1.31 GHz: clamp", madeira_cpu_clamped_seconds() >= 15 );
    clock_ns += 60000000000ull; T( "sampler silent for a minute: not known", madeira_cpu_clamped_seconds() == 0 );
    run( 10, 0.1, 0.4, 1.31 ); T( "light load at a low clock: no clamp", madeira_cpu_clamped_seconds() == 0 );
    run( 20, 0.0, 2.2, 0.0 );  ios_clamp_step( clock_ns, "t", 30000, 0, 0, 0 );
    T( "a 30 s gap: starts over", madeira_cpu_clamped_seconds() == 0 );
    return 0;
}
'''

S = 'import Foundation\n' + overlay[overlay.index('// heat-hold-begin'):overlay.index('// heat-hold-end')] + r'''
func check(_ name: String, _ ok: Bool) { print((ok ? "ok    " : "FAIL  ") + "Swift: " + name) }
let swinging = [60, 58, 41, 36, 60, 44, 38, 57, 45, 40]                      // averages in the high 40s
func feed(_ h: inout HeatHold, _ fps: [Int], _ seconds: Int, serious: Bool = false, clamped: Bool = false,
          caps: [Int] = [40, 30]) -> [HeatHold.Step] {
    (0..<seconds).map { h.step(fps: fps[$0 % fps.count], serious: serious, clamped: clamped, caps: caps) }.filter { $0 != .none }
}
var h = HeatHold()
check("cool and swinging: never", feed(&h, swinging, 300).isEmpty)
h = HeatHold()
check("hot but holding 60: never", feed(&h, [60, 59, 60, 58], 300, serious: true).isEmpty)
h = HeatHold()
check("hot, steady 37 (its own cap): never", feed(&h, [37, 36, 37], 300, serious: true).isEmpty)
h = HeatHold()
check("hot, swinging around 22, under every cap: never", feed(&h, [15, 30, 20, 25], 300, serious: true).isEmpty)
h = HeatHold()
check("hot, swinging around 55: 40 would cost over a fifth, never", feed(&h, [60, 60, 60, 60, 45, 50], 300, serious: true).isEmpty)
h = HeatHold()
check("hot and swinging: nothing before 20 s", feed(&h, swinging, 19, serious: true).isEmpty)
check("then holds 40", feed(&h, [40], 1, serious: true) == [.hold(40)] && h.held == 40)
check("steady at 40 while hot: stays", feed(&h, [40, 40, 39], 200, serious: true).isEmpty)
check("cool for 29 s: stays", feed(&h, [40], 29).isEmpty)
check("cool for 30 s: lets go", feed(&h, [40], 1) == [.release] && h.held == nil)
_ = feed(&h, swinging, 20, serious: true)
check("second hold is kept twice as long", feed(&h, [40], 119).isEmpty && feed(&h, [40], 1) == [.release])
h = HeatHold(); _ = feed(&h, swinging, 20, serious: true)
check("still swinging around 34 at the 40 cap: down to 30", feed(&h, [40, 31, 36, 30], 40, serious: true) == [.hold(30)])
h = HeatHold()
check("no 40 cap (60 Hz screen), around 34: 30", feed(&h, [40, 31, 36, 30], 20, serious: true, caps: [30]) == [.hold(30)])
h = HeatHold()
check("no 40 cap, high 40s: 30 would cost too much, never", feed(&h, swinging, 300, serious: true, caps: [30]).isEmpty)
h = HeatHold()
check("clamped at a nominal state: holds too", feed(&h, swinging, 20, clamped: true) == [.hold(40)])
check("held by the clamp alone: tries the full rate after 5 min", feed(&h, [40], 299, clamped: true).isEmpty
      && feed(&h, [40], 1, clamped: true) == [.release])
h = HeatHold(); _ = feed(&h, swinging, 15, serious: true); _ = h.step(fps: 0, serious: true, clamped: false, caps: [40, 30])
check("a second without a frame (loading) starts the count over", feed(&h, swinging, 19, serious: true).isEmpty)

func told(_ r: inout PowerNoticeRule, _ fps: Int, _ seconds: Int, low: Bool = false, eco: Bool = false, target: Int = 60) -> [PowerNoticeRule.Cause] {
    (0..<seconds).compactMap { _ in r.step(fps: fps, target: target, lowPower: low, eco: eco) }
}
var r = PowerNoticeRule()
check("no mode on: silent", told(&r, 20, 100).isEmpty)
check("Low Power Mode at 59 fps: silent", told(&r, 59, 100, low: true).isEmpty)
check("Low Power Mode at 26 fps: once", told(&r, 26, 300, low: true) == [.lowPower])
check("then Eco mode at 26 fps: once", told(&r, 26, 300, eco: true) == [.eco])
check("30 fps at a 30 FPS limit: silent", { var q = PowerNoticeRule(); return told(&q, 30, 100, low: true, target: 30).isEmpty }())
check("loading screens (no frames): silent", { var q = PowerNoticeRule(); return told(&q, 0, 100, low: true).isEmpty }())
'''

with tempfile.TemporaryDirectory() as tmp:
    def run(cmd):
        global failed
        out = subprocess.run(cmd, capture_output=True, text=True)
        print(out.stdout, end='')
        if out.returncode:
            print(out.stderr[-3000:])
        failed += out.stdout.count('FAIL') + bool(out.returncode)
        return not out.returncode
    c = Path(tmp) / 'clamp.c'; c.write_text(C)
    if run(['cc', '-Wall', '-Wno-unused-parameter', '-o', f'{tmp}/clamp', str(c)]):
        run([f'{tmp}/clamp'])
    swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc') or '/root/.local/share/swiftly/bin/swiftc'
    if os.path.exists(swiftc):
        s = Path(tmp) / 'main.swift'; s.write_text(S)
        if run([swiftc, '-swift-version', '5', '-o', f'{tmp}/rules', str(s)]):
            run([f'{tmp}/rules'])
    else:
        print('skip  Swift rules: no swiftc')

check('text: one off line reaches the hold', 'guard MadeiraConfig.flag("MADEIRA_THERMAL_CAP") else { return .off }' in overlay)
check('text: the notice has its own off line', 'MadeiraConfig.flag("MADEIRA_POWER_NOTICE")' in overlay)
check('text: a cap chosen by the player ends the hold', library.count('ThermalPacing.shared.userChose()') == 1
      and 'guard !handsOff else { return }' in overlay)
check('text: the notice and the menu row are on screen', 'HeatPowerToast(maxWidth:' in library and library.count('HeatHoldRow()') == 2)
check('text: the sampler feeds the clamp', server.count('ios_clamp_step( ios_bg_now_ns(), wall, dt_ms') == 1)
check('text: the app can call it', 'int madeira_cpu_clamped_seconds(void);'
      in (root / 'app/Madeira/Madeira-Bridging-Header.h').read_text())
print('FAILED' if failed else 'PASSED')
sys.exit(bool(failed))
