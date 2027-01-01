#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the iOS WM_NCCALCSIZE handler with the WO4 window and ordinary windows."""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
text = (root / "build/win32u-unix/defwnd_ios.c").read_text()
start = text.index("static void handle_nc_calc_size(")
end = text.index("\nLRESULT handle_nc_hit_test(", start)
handler = text[start:end]

stub = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
typedef uint32_t DWORD;
typedef uintptr_t WPARAM;
typedef void *HWND;
typedef struct { int left, top, right, bottom; } RECT;
enum { GWL_STYLE, GWL_EXSTYLE, SM_CXSCREEN, SM_CYSCREEN, SM_CXEDGE, SM_CYEDGE,
       SM_CXVSCROLL, SM_CYHSCROLL };
#define WS_POPUP 0x80000000u
#define WS_CHILD 0x40000000
#define WS_MINIMIZE 0x20000000
#define WS_VISIBLE 0x10000000
#define WS_CAPTION 0x00c00000
#define WS_VSCROLL 0x00200000
#define WS_HSCROLL 0x00100000
#define WS_THICKFRAME 0x00040000
#define WS_EX_CLIENTEDGE 0x200
#define WS_EX_LAYOUTRTL 0x400000
#define WS_EX_LEFTSCROLLBAR 0x4000
#define FALSE 0
#define TRACE(...) ((void)0)
static DWORD style, ex;
static int menu;
static DWORD get_window_long(HWND hwnd, int index) { return index == GWL_STYLE ? style : ex; }
static int get_menu(HWND hwnd) { return menu; }
static int get_menu_bar_height(HWND hwnd, int w, int x, int y) { return 20; }
static int get_system_metrics(int index) {
    return index == SM_CXSCREEN ? 1192 : index == SM_CYSCREEN ? 776 : 2;
}
static void InflateRect(RECT *r, int x, int y) {
    r->left -= x; r->top -= y; r->right += x; r->bottom += y;
}
#define adjust_window_rect(...) ((void)0)
static int presenting(void *hwnd) { return hwnd == (void *)1; }
static int (*winios_swapchain_hwnd)(void *) = presenting;
"""
cases = r"""
static void check(int line, int presents, DWORD s, DWORD e, RECT r, int inset) {
    RECT old = r;
    style = s;
    ex = e;
    handle_nc_calc_size(presents ? (void *)1 : (void *)2, 1, &r);
    if (r.left != old.left + inset || r.top != old.top + inset + 20 * menu ||
        r.right != old.right - inset || r.bottom != old.bottom - inset) {
        fprintf(stderr, "case %d: client = {%d,%d,%d,%d}\n", line, r.left, r.top, r.right, r.bottom);
        exit(1);
    }
}
int main(void) {
    const DWORD popup = 0x94080000, edge = WS_EX_CLIENTEDGE;
    const RECT full = {0, 0, 1192, 776}, small = {0, 0, 800, 600}, offset = {1, 0, 1193, 776};
    check(__LINE__, 1, popup, edge, full, 0);
    winios_swapchain_hwnd = NULL;
    check(__LINE__, 1, popup, edge, full, 2);
    winios_swapchain_hwnd = presenting;
    check(__LINE__, 0, popup, edge, full, 2);
    check(__LINE__, 1, popup, edge, small, 2);
    check(__LINE__, 1, popup, edge, offset, 2);
    check(__LINE__, 1, popup | WS_CHILD, edge, full, 2);
    check(__LINE__, 1, popup | WS_CAPTION, edge, full, 2);
    check(__LINE__, 1, popup | WS_THICKFRAME, edge, full, 2);
    check(__LINE__, 1, popup & ~WS_POPUP, edge, full, 2);
    check(__LINE__, 1, popup, edge | 0x80, full, 2);
    check(__LINE__, 1, popup, 0, full, 0);
    menu = 1;
    check(__LINE__, 1, popup, edge, full, 2);
    return 0;
}
"""
with tempfile.TemporaryDirectory() as tmp:
    c = Path(tmp) / "edge.c"
    c.write_text(stub + handler + cases)
    binary = c.with_suffix("")
    subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Werror",
                    str(c), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
print("ok   fullscreen swapchain edge and ordinary non-client sizing")
