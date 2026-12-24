#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_HUNT_DESKTOP_WINDOWS: taps after a launcher hid itself, and web pages under two windows.

fit-hidden: Winios.m's own desktop-fit, placement, visibility and touch-mapping functions, compiled as C++ over small
stand-ins for the layers (needs clang++ or g++).
web-overlap: WebWindow.swift's own mask code over WebWindowCore.swift's WebPlace, drawn with an even-odd stand-in
(needs swiftc).
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
bad = 0


def ok(c, what):
    global bad
    bad += not c
    print(('PASS: ' if c else 'FAIL: ') + what)


def function(s, head):
    a = s.find(head + ' {')
    if a < 0: return ''
    e = s.index('{', a) + 1; n = 1
    while n: n += (s[e] == '{') - (s[e] == '}'); e += 1
    return s[a:e] + '\n'


def fit(t):
    s = (app / 'Winios/Winios.m').read_text(encoding='utf-8')
    code = ''.join(function(s, h) for h in (
        'static int winios_desktop_fit_enabled(void)', 'static BOOL winios_fit_shown_only(void)',
        'static BOOL winios_desktop_fit(NSNumber *key, CAMetalLayer *ml, CGRect c)',
        'static void winios_place_metal_layer(NSNumber *key)',
        'int winios_desktop_point_from_window(double wx, double wy, int *px, int *py)',
        'void winios_window_visibility(HWND hwnd, int visible)'))
    code = code.replace('dispatch_async(dispatch_get_main_queue(), ^{', '{').replace('});', '}')
    code = code.replace('@((uintptr_t)hwnd)', 'number(hwnd)').replace('[g_vulkan_layers containsObject:ml]', 'NO')
    code = re.sub(r'\[(\w+) isEqual:((?:[^][()]|\([^()]*\))+)\]', r'isEqual(\1, \2)', code)
    code = re.sub(r'\[ml\.superlayer convertRect:(\w+) fromLayer:g_compositor_view\.layer\]', r'\1', code)
    code = re.sub(r'\[CATransaction [^]]*\];', '', code)
    code = re.sub(r'for \((NSNumber \*\w+) in g_metal_layers\.allKeys\)', r'for (\1 : keys(g_metal_layers))', code)
    code = re.sub(r'\b(ml|l|wv|cv|key|g_compositor_view|g_layers\[key\])\.(?=[a-zA-Z])', r'\1->', code)
    (t / 'fit.cpp').write_text(r'''
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <vector>
typedef double CGFloat; typedef bool BOOL; typedef uintptr_t HWND;
#define YES true
#define NO false
#define nil nullptr
using std::min;
#define MIN(a, b) ((a) < (b) ? (a) : (b))
struct CGPoint { CGFloat x, y; }; struct CGSize { CGFloat width, height; }; struct CGRect { CGPoint origin; CGSize size; };
static CGPoint CGPointMake(CGFloat x, CGFloat y) { return {x, y}; }
static CGSize CGSizeMake(CGFloat w, CGFloat h) { return {w, h}; }
static CGRect CGRectMake(CGFloat x, CGFloat y, CGFloat w, CGFloat h) { return {{x, y}, {w, h}}; }
static CGRect CGRectInset(CGRect r, CGFloat a, CGFloat b) { return CGRectMake(r.origin.x + a, r.origin.y + b, r.size.width - 2 * a, r.size.height - 2 * b); }
static BOOL CGRectContainsPoint(CGRect r, CGPoint p) { return p.x >= r.origin.x && p.y >= r.origin.y && p.x < r.origin.x + r.size.width && p.y < r.origin.y + r.size.height; }
static BOOL CGRectContainsRect(CGRect r, CGRect c) { return c.origin.x >= r.origin.x && c.origin.y >= r.origin.y && c.origin.x + c.size.width <= r.origin.x + r.size.width && c.origin.y + c.size.height <= r.origin.y + r.size.height; }
static BOOL CGRectEqualToRect(CGRect a, CGRect b) { return CGRectContainsRect(a, b) && CGRectContainsRect(b, a); }
static BOOL CGRectIsEmpty(CGRect r) { return r.size.width <= 0 || r.size.height <= 0; }
struct NSNumber { unsigned long long unsignedLongLongValue; };
static NSNumber *number(uintptr_t v) { static std::map<uintptr_t, NSNumber *> all; auto &n = all[v]; if (!n) n = new NSNumber{v}; return n; }
static BOOL isEqual(NSNumber *a, NSNumber *b) { return a && b && a->unsignedLongLongValue == b->unsignedLongLongValue; }
struct NSValue { CGRect CGRectValue; };
struct CALayer { CGRect frame, bounds; BOOL hidden; void *superlayer; int affineTransform; }; typedef CALayer CAMetalLayer;
struct View { CGRect frame; BOOL hidden; };
static const int CGAffineTransformIdentity = 0;
static void madeira_vulkan_layer_geometry(CALayer *, CGRect, CGSize) {}
static std::map<NSNumber *, CALayer *> g_layers, g_metal_layers;
static std::map<NSNumber *, NSValue *> g_px_rects, g_client_rects;
template <class T> static std::vector<NSNumber *> keys(const T &m) { std::vector<NSNumber *> k; for (auto &e : m) k.push_back(e.first); return k; }
static NSNumber *g_fit_key, *g_game_input_key; static BOOL g_game_input_hidden;
static CGRect g_fit_client_px, g_fit_view_pt;
static CGFloat g_px_to_pt = 0.5; static CGPoint g_desk_origin;
#define WINIOS_PX_TO_PT_Y g_px_to_pt
static View view_, *g_compositor_view = &view_;
static void winios_screen_size(int *w, int *h) { *w = 1408; *h = 648; }
static void winios_sync_metal_hidden(NSNumber *, CALayer *) {}
static void winios_swap_layer_note(NSNumber *, const char *) {}
static void winios_game_cursor_refresh(void) {}
static void winios_place_metal_layer(NSNumber *key);
''' + code + r'''
/* what winios_window_frame does with a window's place and shown state */
static void window(HWND h, CGRect r, BOOL visible) {
    NSNumber *k = number(h);
    if (!g_layers[k]) { g_layers[k] = new CALayer(); g_metal_layers[k] = new CALayer(); g_metal_layers[k]->superlayer = g_layers[k]; }
    g_px_rects[k] = new NSValue{r}; g_client_rects[k] = new NSValue{r};
    g_layers[k]->bounds = CGRectMake(0, 0, r.size.width / 2, r.size.height / 2);
    g_layers[k]->hidden = !visible;
    winios_place_metal_layer(k);
}
static void tap(const char *what) { int x, y; winios_desktop_point_from_window(500, 300, &x, &y); printf("%s %d %d\n", what, x, y); }
int main(void) {
    CGRect launcher = CGRectMake(64, 0, 1280, 800), game = CGRectMake(0, 0, 1408, 648);
    window(1, launcher, YES); tap("launcher");
    window(2, game, YES);
    window(1, launcher, NO); tap("game");             /* the launcher hid itself */
    window(1, launcher, YES); tap("launcher-again");  /* and is back after the game */
    window(1, launcher, NO);
    winios_window_visibility(1, 1); tap("shown-by-parent");
    winios_window_visibility(1, 0); tap("hidden-by-parent");
    CGRect big = CGRectMake(0, 0, 1920, 1080);        /* a game that is fitted itself */
    window(2, big, YES); window(1, launcher, YES); window(1, launcher, NO); tap("fitted-game");
}
''', encoding='utf-8')
    cxx = shutil.which('clang++') or shutil.which('g++')
    subprocess.run([cxx, '-std=c++17', '-w', '-o', str(t / 'fit'), str(t / 'fit.cpp')], check=True)
    def run(**env):
        r = subprocess.run([str(t / 'fit')], env={**os.environ, **env}, capture_output=True, text=True)
        return {l.split()[0]: tuple(map(int, l.split()[1:])) for l in r.stdout.splitlines() if l}
    on, off = run(), run(MADEIRA_HUNT_DESKTOP_WINDOWS='0')
    ok(on['launcher'] == on['launcher-again'] == on['shown-by-parent'] == (1069, 740), f"fit-hidden: a shown launcher larger than the desktop is still fitted {on['launcher']}")
    ok(on['game'] == (1000, 600), f"fit-hidden: a tap in the game after the launcher hid itself lands under the finger {on['game']}, not {off['game']}")
    ok(on['hidden-by-parent'] == (1000, 600), f"fit-hidden: the same when the launcher's parent window is hidden {on['hidden-by-parent']}")
    ok(on['fitted-game'] == (1453, 1000), f"fit-hidden: a game that is fitted itself takes the fit back {on['fitted-game']}")
    ok(off['game'] == (1069, 740), f"fit-hidden: the switch off is as before {off['game']}")


def web(t):
    core = (app / 'WebWindowCore.swift').read_text(encoding='utf-8')
    ui = (app / 'WebWindow.swift').read_text(encoding='utf-8')
    place = function(core, 'struct WebPlace: Equatable')
    cut = function(ui, '    private func cut()').replace('private ', '')
    (t / 'web.swift').write_text('''import Foundation
enum MadeiraConfig { static var on = true; static func flag(_ n: String) -> Bool { on } }
final class UIBezierPath { var rects: [CGRect]; init(rect: CGRect) { rects = [rect] }
    func append(_ o: UIBezierPath) { rects += o.rects }; var cgPath: [CGRect] { rects } }
final class CAShapeLayer { enum Rule { case evenOdd }; var fillRule = Rule.evenOdd; var path: [CGRect] = [] }
final class Layer { var mask: CAShapeLayer? }
final class Box {
    let layer = Layer(); let bounds = CGRect(x: 0, y: 0, width: 400, height: 300); var holes: [CGRect] = []
''' + cut + '''
    /// Core Animation's even-odd mask: the page is drawn where an odd number of the path's rectangles lie.
    func drawn(_ x: Double, _ y: Double) -> Bool {
        guard let m = layer.mask else { return true }
        return m.path.filter { x > $0.minX && x < $0.maxX && y > $0.minY && y < $0.maxY }.count % 2 == 1
    }
    func wrong() -> Int {
        var n = 0
        for x in 0..<400 { for y in 0..<300 {
            let p = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
            if drawn(p.x, p.y) == holes.contains(where: { $0.contains(p) }) { n += 1 }
        } }
        return n
    }
}
''' + place + '''
@main struct Main { static func main() {
    let dialog = CGRect(x: 100, y: 60, width: 200, height: 120), list = CGRect(x: 120, y: 150, width: 90, height: 100)
    let menu = CGRect(x: 150, y: 40, width: 80, height: 240)
    func wrong(_ h: [CGRect]) -> Int { let b = Box(); b.holes = h; b.cut(); return b.wrong() }
    print("one", wrong([dialog])); print("apart", wrong([dialog, CGRect(x: 0, y: 0, width: 50, height: 50)]))
    print("two", wrong([dialog, list])); print("three", wrong([dialog, list, menu])); print("same", wrong([dialog, dialog]))
    print("many", wrong((0..<32).map { CGRect(x: $0 * 7, y: $0 * 5, width: 90, height: 70) }))
    MadeiraConfig.on = false
    print("off", wrong([dialog, list]))
} }
''', encoding='utf-8')
    swiftc = shutil.which('swiftc')
    if not swiftc: print('SKIP: web-overlap: no swiftc'); return
    subprocess.run([swiftc, '-swift-version', '5', '-parse-as-library', '-suppress-warnings', str(t / 'web.swift'), '-o', str(t / 'web')], check=True)
    r = {l.split()[0]: int(l.split()[1]) for l in subprocess.run([str(t / 'web')], capture_output=True, text=True, check=True).stdout.splitlines()}
    ok(r['one'] == r['apart'] == 0, 'web-overlap: one window, or two apart, are cut out of the page')
    ok(r['two'] == 0, f"web-overlap: a dialog and its open list are both cut out, also where they overlap ({r['two']} wrong points)")
    ok(r['three'] == r['same'] == r['many'] == 0, f"web-overlap: three windows, two on the same place, thirty-two ({r['three']}, {r['same']}, {r['many']} wrong points)")
    ok(r['off'] == 90 * 30, f"web-overlap: the switch off is as before ({r['off']} wrong points)")


with tempfile.TemporaryDirectory(prefix='hunt-desktop-windows-') as d:
    fit(Path(d))
    web(Path(d))
sys.exit(bool(bad))
