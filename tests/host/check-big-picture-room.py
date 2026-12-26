#!/usr/bin/env python3
"""[big-picture-room] Steam Big Picture's memory slot: lost once, held from image load at the next launch;
a start that cannot draw stops with words; desktop window drawing is named in the session summary.

The C constructor and the Swift alias hint are cut out of the app's sources and run against a small model of
the address space, in which a 2 GB block of the app's own process lands at the first free place from
0x7000000000 (0.2.236, iPhone19,4, Dec 24 2026). --require-swift fails when there is no swiftc."""
import os, shutil, subprocess, sys, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
src = lambda n: (ROOT / 'app/Madeira' / n).read_text(encoding='utf-8')
bad = 0
def check(ok, what):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + what); bad += not ok
def cut(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]

jit, helper, view, summary = src('JITAllocator.c'), src('StikJITHelper.swift'), src('ContentView.swift'), src('SessionSummary.swift')
if '#define MADEIRA_SC2_SLOT ' not in jit:
    print('FAIL: the slot is not held at image load'); sys.exit(1)
part = cut(jit, '#define MADEIRA_SC2_SLOT ', '/* ml1249: METAL API')

C = r'''
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
#include <stdbool.h>
#include <fcntl.h>
#include <unistd.h>
#include <assert.h>
typedef int kern_return_t; typedef unsigned long vm_address_t, vm_size_t;
enum { KERN_SUCCESS = 0, KERN_INVALID_ADDRESS = 1, KERN_NO_SPACE = 3, VM_FLAGS_FIXED = 0, VM_PROT_NONE = 0 };
static int mach_task_self(void) { return 0; }
static struct { unsigned long a, n; } r[16]; static int rn; static uint64_t map_end = 0x8000000000ull; static int on = 1;
static bool hit(unsigned long a, unsigned long n) { for (int i = 0; i < rn; i++) if (a < r[i].a + r[i].n && r[i].a < a + n) return true; return false; }
static kern_return_t vm_allocate(int t, vm_address_t *a, vm_size_t n, int f)
{ (void)t; (void)f; if (*a + n > map_end) return KERN_INVALID_ADDRESS; if (hit(*a, n)) return KERN_NO_SPACE; r[rn].a = *a; r[rn++].n = n; return 0; }
static kern_return_t vm_protect(int t, vm_address_t a, vm_size_t n, int m, int p) { (void)t; (void)a; (void)n; (void)m; (void)p; return 0; }
static bool jit_task_map_range(uint64_t *l, uint64_t *h) { *l = 0; *h = map_end; return true; }
static int madeira_cfg_bool(const char *k, int d) { assert(!strcmp(k, "env.MADEIRA_BIG_PICTURE_ROOM") && d == 1); return on; }
static int madeira_cfg__dir(char *o, size_t c) { (void)c; strcpy(o, getenv("DOCS")); return 1; }
@PART@
/* a new launch of the app: empty map, the constructor, then the app's own 2 GB block */
static void launch(void)
{ rn = 0; madeira_early_sc2_base = 0; madeira_early_sc2_result = -1; madeira_early_sc2_claim();
  unsigned long a = 0x7000000000ul; while (a + (2ul << 30) <= map_end && hit(a, 2ul << 30)) a += 1ul << 30;
  if (a + (2ul << 30) <= map_end) { r[rn].a = a; r[rn++].n = 2ul << 30; } }
static int slot_at_pool_time(void)
{ vm_address_t a = madeira_early_sc2_take(); if (a == 0x7000000000ul) return 0; a = 0x7000000000ul; return vm_allocate(0, &a, 1ul << 32, 0); }
static bool marker(void) { char p[1024]; madeira_sc2_marker_path(p, sizeof p); return access(p, F_OK) == 0; }
int main(void)
{
    launch(); printf("%d ", slot_at_pool_time());                 /* no marker: lost, as in the log */
    madeira_early_sc2_ask_next_launch(); printf("%d ", marker());
    launch(); printf("%d ", slot_at_pool_time());                 /* held from image load */
    printf("%d %lx ", marker(), madeira_early_sc2_take());        /* used up; one owner */
    launch(); printf("%d ", madeira_early_sc2_status());          /* not asked for */
    madeira_early_sc2_ask_next_launch(); on = 0; launch(); printf("%d ", madeira_early_sc2_status()); on = 1;
    madeira_early_sc2_ask_next_launch(); map_end = 0x7180000000ull; launch(); printf("%d ", madeira_early_sc2_status());
    madeira_early_sc2_ask_next_launch(); map_end = 0xfc0000000ull; launch(); printf("%d\n", madeira_early_sc2_status());
}
'''
with tempfile.TemporaryDirectory() as d:
    d = Path(d); (d / 'docs').mkdir()
    (d / 't.c').write_text(C.replace('@PART@', part))
    b = subprocess.run([os.environ.get('CC', 'cc'), '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Dconstructor(x)=used', '-o', d / 't', d / 't.c'], capture_output=True, text=True)
    out = subprocess.run([d / 't'], capture_output=True, text=True, env={**os.environ, 'DOCS': str(d / 'docs')}).stdout.split() if b.returncode == 0 else b.stderr[-2500:]
    check(out == ['3', '1', '0', '0', '0', '-1', '-1', '-1', '-1'],
          f'lost once (kr=3), held at the next launch, marker used up, one owner, off line, 454 GB and 63 GB maps left alone: {out}')

    swiftc = shutil.which('swiftc')
    if not swiftc:
        print('SKIP: no swiftc'); bad += '--require-swift' in sys.argv
    else:
        hint = cut(helper, '    private static func rwAliasHint()', '    /// [big-picture-room] Set before').replace('private static', 'static').rstrip()
        why = cut(helper, '    static let bigPictureReopenMessage', '    /// Layout 2 only if')
        tally = cut(summary, '    struct Tally: Equatable {', '    private var timer')
        S = r'''
import Foundation
typealias vm_address_t = UInt; typealias vm_size_t = UInt; typealias kern_return_t = Int32
typealias mach_msg_type_number_t = UInt32; typealias mach_port_t = UInt32
let KERN_SUCCESS: Int32 = 0, KERN_NO_SPACE: Int32 = 3, VM_PROT_NONE: Int32 = 0, VM_REGION_BASIC_INFO_64: Int32 = 9, mach_task_self_: UInt32 = 0
struct vm_region_basic_info_data_64_t { var protection: Int32 = 3, max_protection: Int32 = 3 }
nonisolated(unsafe) var held: UInt = 0, kr: Int32 = 0, status: Int32 = -1, asked = 0, freed: [UInt] = [], allocs = 0, setting = "", on = true
func madeira_early_sc2_take() -> UInt { defer { held = 0 }; return held }
func madeira_early_sc2_status() -> Int32 { status }
func madeira_early_sc2_ask_next_launch() { asked += 1 }
func vm_allocate(_ t: UInt32, _ a: inout UInt, _ n: UInt, _ f: Int) -> Int32 { allocs += 1; return kr }
@discardableResult func vm_deallocate(_ t: UInt32, _ a: UInt, _ n: UInt) -> Int32 { freed.append(a); return 0 }
func vm_protect(_ t: UInt32, _ a: UInt, _ n: UInt, _ m: Int32, _ p: Int32) -> Int32 { 0 }
func vm_region_64(_ t: UInt32, _ a: UnsafeMutablePointer<UInt>, _ s: UnsafeMutablePointer<UInt>, _ f: Int32, _ i: UnsafeMutablePointer<Int32>, _ c: UnsafeMutablePointer<UInt32>, _ o: UnsafeMutablePointer<UInt32>) -> Int32 { 0 }
enum MadeiraConfig { static func gameValue(_ k: String) -> String? { setting }; static func get(_ k: String) -> String? { nil }; static func flag(_ k: String) -> Bool { precondition(k == "MADEIRA_BIG_PICTURE_ROOM"); return on } }
final class LogStore: @unchecked Sendable { enum L { case error, info }; static let shared = LogStore(); func log(_ s: String, level: L = .info) {} }
enum H {
    static let scLayout2Alias: UInt = 0x7900000000, scLayout2Hold: UInt = 0x7000000000, scLayout2HoldSize: UInt = 0x100000000
    nonisolated(unsafe) static var scHoldTaken = false
    static func defaultRwAliasHint() -> UInt { 0x7000000000 }
@HINT@
@WHY@
}
enum Sum {
@TALLY@
func run(_ s: String, early: Bool = false, _ k: Int32 = 0, on o: Bool = true) -> String {
    held = early ? 0x7000000000 : 0; setting = s; kr = k; on = o; asked = 0; freed = []; allocs = 0; H.scHoldTaken = false
    let h = H.rwAliasHint(); return "\(String(h, radix: 16)) \(H.scHoldTaken) asked=\(asked) freed=\(freed.count) allocs=\(allocs)"
}
func same(_ a: String, _ b: String, _ w: String) { print(a == b ? "PASS: \(w)" : "FAIL: \(w): \(a)") }
same(run("2"), "7900000000 true asked=0 freed=0 allocs=1", "slot free at Play: as before")
same(run("2", 3), "7000000000 false asked=1 freed=0 allocs=1", "slot lost: the next launch asks early")
same(run("2", 1), "7000000000 false asked=0 freed=0 allocs=1", "slot past the end of the map: nothing asked")
same(run("2", early: true), "7900000000 true asked=1 freed=0 allocs=0", "held since image load: used, asked again")
same(run("", early: true), "7000000000 false asked=0 freed=1 allocs=0", "another game: given back")
same(run("2", 3, on: false), "7000000000 false asked=0 freed=0 allocs=1", "off line: no marker")
let p = H.bigPictureProblem
same("\(p("2", true, 0x8000000000) == nil) \(p("2", false, 0x8000000000) == H.bigPictureReopenMessage) \(p(" 2", false, 0xfc0000000) == H.bigPictureShortMapMessage) \(p("2", true, 0x7180000000) == H.bigPictureShortMapMessage) \(p("", false, 0xfc0000000) == nil) \(p("2", true, nil) == nil)",
     "true true true true true true", "who is stopped, and with which words")
var t = Sum.Tally(); same(t.windowTail(), "", "a game's line is unchanged")
t.windowDraws = 721; t.windowDrawSeconds = 60
same("\(t.line(title: "Big Picture", final: true).hasSuffix("; desktop windows drawn in 60 s (721 images, not counted as frames)"))", "true", "Big Picture's drawing is in the line")
'''
        (d / 'main.swift').write_text(S.replace('@HINT@', hint).replace('@WHY@', why).replace('@TALLY@', tally + '}'))
        b = subprocess.run([swiftc, '-swift-version', '5', '-o', d / 's', d / 'main.swift'], capture_output=True, text=True)
        o = subprocess.run([d / 's'], capture_output=True, text=True).stdout if b.returncode == 0 else b.stderr[-3000:]
        print(o, end=''); check(b.returncode == 0 and o.count('PASS') == 9 and 'FAIL' not in o, 'the Swift side')

req = cut(helper, 'private static func requestPool(', 'let debuggerAttached = isDebuggerAttached()')
check(req.index('_ = rwAliasHint()') < req.index('if bigPictureStart, !early') < req.index('takeShortMapWowHold()'), 'asked after the slot, before the debugger is')
check(view.index('bigPictureStart = profile?.bigPicture == true') < view.index('StikJITHelper.allocatePool(') < view.index('StikJITHelper.bigPictureStart = false'), 'only a Big Picture start is stopped')
sys.exit(1 if bad else 0)
