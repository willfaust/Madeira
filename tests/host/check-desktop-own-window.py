#!/usr/bin/env python3
"""desktop-own-window: win32u's real get_win_ptr() and is_desktop_window(), with the handle table and the thread info stubbed.

Python on purpose: it cuts the two C functions out of the source, as the other checks here do.
"""
import pathlib, re, subprocess, sys, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
src = (root / 'wine/dlls/win32u/window.c').read_text(errors='replace')

def cut(head):
    start = src.index(head)
    return src[start:src.index('\n}\n', start) + 3]

C = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
typedef void *HWND; typedef int BOOL; typedef struct { int x; } WND;
#define TRUE 1
#define FALSE 0
#define HIWORD(h) ((unsigned)(((uintptr_t)(h) >> 16) & 0xffff))
#define LOWORD(h) ((unsigned)((uintptr_t)(h) & 0xffff))
#define NTUSER_OBJ_WINDOW 1
#define WND_OTHER_PROCESS ((WND *)1)
#define WND_DESKTOP ((WND *)2)
struct user_thread_info { HWND top_window, msg_window; } info = { (HWND)0x10020, (HWND)0x10022 };
static struct user_thread_info *get_user_thread_info(void) { return &info; }
static WND mine; static int own_desktop;
static void *get_user_handle_ptr( HWND h, int type )
{
    if (h == (HWND)0x20050) return &mine;                                  /* a window of this program */
    if (h == (HWND)0x30050) return WND_OTHER_PROCESS;                      /* a window of another program */
    if (h == info.top_window || h == info.msg_window) return own_desktop ? NULL : WND_OTHER_PROCESS;
    return NULL;                                                          /* no such window */
}
''' + cut('BOOL is_desktop_window( HWND hwnd )') + cut('WND *get_win_ptr( HWND hwnd )') + r'''
static const char *n( WND *w ) { return !w ? "none" : w == WND_OTHER_PROCESS ? "other" : w == WND_DESKTOP ? "desktop" : "own"; }
int main(void)
{
    for (own_desktop = 0; own_desktop < 2; own_desktop++)
        printf( "%s %s %s %s %s %s\n", n(get_win_ptr((HWND)0x10020)), n(get_win_ptr((HWND)0x10022)), n(get_win_ptr((HWND)0x20050)),
                n(get_win_ptr((HWND)0x30050)), n(get_win_ptr((HWND)0x40050)), n(get_win_ptr(0)) );
    return 0;
}
'''
same = 'desktop desktop own other none none'
with tempfile.TemporaryDirectory() as tmp:
    c, exe = pathlib.Path(tmp, 't.c'), pathlib.Path(tmp, 't')
    c.write_text(C)
    subprocess.run(['cc', '-Wall', '-DWINE_IOS', '-o', exe, c], check=True)
    for value, want in (('', [same, same]), ('1', [same, same]), ('0', [same, 'none none own other none none'])):
        env = {'MADEIRA_DESKTOP_OWN_WINDOW': value} if value else {}
        run = subprocess.run([exe], env=env, capture_output=True, text=True, check=True)
        assert run.stdout.splitlines() == want, (value, run.stdout, want)
        assert run.stderr.count('[desktop-own]') == (value != '0'), (value, run.stderr)
print('desktop-own-window: PASS')
