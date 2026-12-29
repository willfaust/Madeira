#!/usr/bin/env python3
"""[box-route] (env.MADEIRA_BOX_ROUTE, default on): taps on a message box that is painted over the game; no Wine runs.

Resident Evil Requiem (0.3.17, 2026-12-26 12:55 PM MT) raised its own window 0.7 s after its error box opened. Madeira
kept painting the box on top (layers in the order the windows were made), but every tap on it went to the game behind.
Compiles ios_box_over_window from build/wineserver/window_ios.c with stubs and checks which window gets the tap, and
textually that mouse messages pass through it after the hit test and before tap-route.
"""
from pathlib import Path
import subprocess, tempfile

root = Path(__file__).resolve().parents[2]
win = (root / "build/wineserver/window_ios.c").read_text()
queue = (root / "build/wineserver/queue_ios.c").read_text()
i = win.index("user_handle_t ios_box_over_window(")
body = win[i:win.index("\n}\n", i) + 3]
f = queue[queue.index("static user_handle_t find_hardware_message_window("):]
f = f[:f.index("\n}\n")]
assert f.index("win = shallow_window_from_point( desktop, msg->x, msg->y );") < f.index("ios_box_over_window( desktop, win, msg->x, msg->y )") < f.index("ios_tap_route_fallback(")
assert "win->made = ++made;" in win and win.count("->made") == 3
print("ok   the hit test's answer passes through ios_box_over_window")

harness = r'''
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned user_handle_t; typedef unsigned atom_t;
struct list { struct list *next, *prev; };
#define LIST_ENTRY(e, t, f) ((t *)((char *)(e) - offsetof(t, f)))
struct process { int x; }; struct thread { struct process *process; };
struct ratio { int num, den; };
static const struct ratio no_dpi = { 0, 0 };
struct window { struct list entry, children; struct window *parent; struct thread *thread; atom_t class; unsigned style, made; int is_linked, l, t, r, b; user_handle_t handle; };
struct desktop { struct window *top_window; };
#define DIALOG_ATOM 32770
#define WS_DISABLED 0x08000000
#define WS_MINIMIZE 0x20000000
#define WS_VISIBLE 0x10000000
#define NTUSER_OBJ_WINDOW 1
static struct window desk, w[8]; static struct process p1, p2; static struct thread t1 = { &p1 }, t2 = { &p2 };
static void *get_user_object(user_handle_t h, int t) { int i; if (h == desk.handle) return &desk; for (i = 0; i < 8; i++) if (w[i].handle == h) return &w[i]; return NULL; }
static atom_t get_class_atom(atom_t c) { return c; }
static void map_point_raw_to_virt(struct desktop *d, int *x, int *y) {}
static int is_point_in_window(struct window *p, int *x, int *y, struct ratio r) { return (p->style & WS_VISIBLE) && *x >= p->l && *x < p->r && *y >= p->t && *y < p->b; }
''' + body + r'''
#define EXPECT(c, m) do { if (!(c)) { printf("FAIL %s\n", m); return 1; } printf("ok   %s\n", m); } while (0)
static void put(int i, struct thread *t, unsigned cls, unsigned made, int l, int tp, int r, int b) {   /* added at the bottom of the z-order */
    struct window *x = &w[i]; x->handle = 0x100 + i; x->thread = t; x->class = cls; x->made = made; x->style = WS_VISIBLE; x->parent = &desk; x->is_linked = 1;
    x->l = l; x->t = tp; x->r = r; x->b = b;
    x->entry.prev = desk.children.prev; x->entry.next = &desk.children; desk.children.prev->next = &x->entry; desk.children.prev = &x->entry;
}
int main(int argc, char **argv) {
    struct desktop d = { &desk }; desk.handle = 0x20; desk.children.next = desk.children.prev = &desk.children;
    put(0, &t1, 50, 5, 0, 0, 1168, 536);             /* the game, in front */
    put(1, &t1, DIALOG_ATOM, 9, 404, 223, 764, 312); /* its error box, made later */
    put(2, &t1, 51, 10, 0, 0, 1168, 536);            /* another plain window */
    put(3, &t2, DIALOG_ATOM, 11, 0, 0, 300, 200);    /* another program's dialog */
    put(4, &t1, DIALOG_ATOM, 2, 900, 0, 1100, 200);  /* a dialog older than the game window: painted below it */
    if (argc > 1) { EXPECT(!ios_box_over_window(&d, 0x100, 584, 268), argv[1]); return 0; }
    EXPECT(ios_box_over_window(&d, 0x100, 584, 268) == 0x101, "the tap at (584,268) of the log goes to the box");
    EXPECT(!ios_box_over_window(&d, 0x100, 100, 500), "beside the box the game keeps the tap");
    EXPECT(!ios_box_over_window(&d, 0x100, 100, 100), "another program's dialog is left alone");
    EXPECT(!ios_box_over_window(&d, 0x100, 1000, 100), "a dialog made before the game's window is left alone");
    EXPECT(!ios_box_over_window(&d, 0x101, 584, 268), "a hit on the box itself stays");
    EXPECT(!ios_box_over_window(&d, 0, 584, 268) && !ios_box_over_window(&d, 0x20, 584, 268), "no hit, or the desktop: nothing");
    w[1].style |= WS_DISABLED; EXPECT(!ios_box_over_window(&d, 0x100, 584, 268), "a disabled dialog is left alone");
    w[1].style = 0; EXPECT(!ios_box_over_window(&d, 0x100, 584, 268), "a hidden dialog is left alone");
    return 0;
}
'''
with tempfile.TemporaryDirectory() as t:
    c, exe = Path(t, "t.c"), Path(t, "t")
    c.write_text(harness)
    subprocess.run(["cc", "-w", str(c), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True, env={}, timeout=20)
    subprocess.run([str(exe), "off with MADEIRA_BOX_ROUTE = 0"], check=True, env={"MADEIRA_BOX_ROUTE": "0"}, timeout=20)
    subprocess.run([str(exe), "off with MADEIRA_DESKTOP_ZORDER = 1"], check=True, env={"MADEIRA_DESKTOP_ZORDER": "1"}, timeout=20)
print("PASS")
