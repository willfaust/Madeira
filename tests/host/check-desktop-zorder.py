#!/usr/bin/env python3
"""desktop-zorder: the Wine desktop's window layers follow Wine's window order.

Runs winios_paint_order from driver_ios.c on random window trees and compares it
with a plain recursive painter, then checks the wiring on both sides.
"""
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
driver = (ROOT / "build/win32u-unix/driver_ios.c").read_text()
app = (ROOT / "app/Madeira/Winios/Winios.m").read_text()
part = driver[driver.index("static void winios_paint_order("):driver.index("/* desktop-zorder-paint: end */")]

HARNESS = r'''
#include <stdio.h>
''' + part + r'''
int main(void)
{
    static int parent[8192];
    static unsigned int work[3 * 8192];
    unsigned int n, i;
    while (scanf("%u", &n) == 1)
    {
        for (i = 0; i < n; i++) if (scanf("%d", &parent[i]) != 1) return 1;
        winios_paint_order(parent, n, work, work + n, work + 2 * n);
        for (i = 0; i < n; i++) printf("%u ", work[2 * n + i]);
        printf("\n");
    }
    return 0;
}
'''


def tree(rng, n):
    """A preorder list of parent indexes, siblings front to back."""
    parent, path = [], []
    for i in range(n):
        path = path[:rng.randint(0, len(path))]
        parent.append(path[-1] if path else -1)
        path.append(i)
    return parent


def painter(parent):
    kids = {}
    for i, p in enumerate(parent):
        kids.setdefault(p, []).append(i)
    pos = [0] * len(parent)
    at = 0
    todo = list(kids.get(-1, []))      # the last one is furthest back
    while todo:
        i = todo.pop()
        pos[i] = at
        at += 1
        todo.extend(kids.get(i, []))
    return pos


cc = shutil.which("clang") or shutil.which("cc")
if not cc:
    print("SKIP: no C compiler")
    sys.exit(0)
rng = random.Random(1)
cases = [[], [-1], [-1, -1, -1], [-1, 0, 0, -1, 3]] + [tree(rng, rng.randint(1, 60)) for _ in range(300)] + [tree(rng, 8192)]
with tempfile.TemporaryDirectory(prefix="madeira-zorder-") as d:
    src, exe = Path(d) / "t.c", Path(d) / "t"
    src.write_text(HARNESS)
    subprocess.run([cc, "-Wall", "-Wextra", "-Werror", str(src), "-o", str(exe)], check=True)
    text = "\n".join(" ".join(map(str, [len(c)] + c)) for c in cases) + "\n"
    out = subprocess.run([str(exe)], input=text, capture_output=True, text=True, check=True).stdout.split("\n")
for case, line in zip(cases, out):
    assert list(map(int, line.split())) == painter(case), case[:60]
# Studio's case: a menu shown again (front), its main window with a 3D child, the desktop's own bar behind
assert painter([-1, -1, 1, -1]) == [3, 1, 2, 0]

callback = driver[driver.index("static void winios_drv_window_pos_changed("):]
assert "winios_zorder_enabled())\n        winios_drv_note_order();" in callback
assert "winios_window_order && e && e[0] == '1'" in driver, "off unless the switch is 1"
assert "if (seq < applied) return;" in app
assert "l.zPosition = g_window_order[key].doubleValue;" in app
assert app.index("void winios_window_order(") < app.index("static CALayer *winios_layer_for(HWND hwnd, bool create) {")
print(f"PASS: desktop-zorder ({len(cases)} window trees)")
