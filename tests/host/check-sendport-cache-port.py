#!/usr/bin/env python3
"""bcd-sendport-cache-1 (Upstream Madeira #656 by TimmyTurner51, via BCD 0.1.1009 by thebcd69).
1. Compiles the real switch, release_thread_send_port and send_thread_signal cut out of build/wineserver/mach_ios.c
   against stubs and counts Mach calls:
     switch off: one extract + one deallocate per signal, the cache field never written (the old code).
     switch on:  one extract for many signals, no deallocate until ESRCH or release_thread_send_port.
2. With a Wine tree as argument (or ./wine holding server/thread.h): runs tools/patch-wine-wineserver-sendport-cache.py
   on a copy and checks it patches once, is idempotent, and puts ios_send_port last in struct thread.
No Wine runs. Usage: check-sendport-cache-port.py [WINE-DIR]
"""
from pathlib import Path
import subprocess, sys, tempfile, os, shutil

root = Path(__file__).resolve().parents[2]
src = (root / "build/wineserver/mach_ios.c").read_text()
assert src.count("madeira fix-marker: bcd-sendport-cache-1") == 1
a = src.index("static int ios_sendport_cache_on(void)")
b = src.index("#ifdef WINE_IOS", a)
body = src[a:b]
assert "int send_thread_signal(" in body and "void release_thread_send_port(" in body

harness = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
typedef unsigned int mach_port_t; typedef unsigned int mach_msg_type_name_t;
#define MACH_MSG_TYPE_COPY_SEND 19
struct process { int x; };
struct thread { struct process *process; int unix_pid; int unix_tid; unsigned int id; unsigned int ios_send_port; };
static int debug_level;
static int n_extract, n_dealloc, n_kill, kill_fails, extract_fails;
static mach_port_t get_process_port( struct process *p ) { (void)p; return 7; }
static mach_port_t mach_task_self(void) { return 1; }
static int mach_port_extract_right( mach_port_t task, unsigned int name, int how, mach_port_t *port, mach_msg_type_name_t *type )
{ (void)task; (void)how; n_extract++; if (extract_fails) return 1; *port = 1000 + name; *type = 17; return 0; }
static int mach_port_deallocate( mach_port_t task, mach_port_t port ) { (void)task; (void)port; n_dealloc++; return 0; }
static int __pthread_kill( mach_port_t port, int sig ) { (void)port; (void)sig; n_kill++; if (kill_fails) { errno = ESRCH; return -1; } return 0; }
""" + body + r"""
static int fails;
static void expect(const char *what, long got, long want)
{ if (got != want) { fails++; printf("FAIL %s: got %ld want %ld\n", what, got, want); } }
int main(int argc, char **argv)
{
    int on = argc > 1 && !strcmp(argv[1], "on"), i;
    struct process pr = {0};
    struct thread t = { &pr, 55, 9, 0x24, 0 };
    if (on) setenv("MADEIRA_SENDPORT_CACHE", "1", 1); else unsetenv("MADEIRA_SENDPORT_CACHE");
    for (i = 0; i < 100; i++) expect("signal sent", send_thread_signal( &t, 30 ), 1);
    expect("kills", n_kill, 100);
    expect("extracts", n_extract, on ? 1 : 100);
    expect("deallocates", n_dealloc, on ? 0 : 100);
    expect("cached field", t.ios_send_port, on ? 1009 : 0);
    release_thread_send_port( &t );
    expect("release drops the right once", n_dealloc, on ? 1 : 100);
    release_thread_send_port( &t );
    expect("second release does nothing", n_dealloc, on ? 1 : 100);
    /* thread gone: ESRCH marks it dead and (on) frees the cached right */
    n_extract = n_dealloc = n_kill = 0; kill_fails = 1;
    expect("signal to a dead thread fails", send_thread_signal( &t, 30 ), 0);
    expect("marked dead pid", t.unix_pid, -1); expect("marked dead tid", t.unix_tid, -1);
    expect("no right left", t.ios_send_port, 0);
    expect("dead: deallocates", n_dealloc, 1);
    /* a dead thread is not signalled again */
    expect("dead thread skipped", send_thread_signal( &t, 30 ), 0);
    expect("dead: no more kills", n_kill, 1);
    /* extract failure = ESRCH, nothing cached */
    t.unix_pid = 55; t.unix_tid = 9; kill_fails = 0; extract_fails = 1; n_kill = 0;
    expect("extract failure fails", send_thread_signal( &t, 30 ), 0);
    expect("extract failure: no kill", n_kill, 0);
    expect("extract failure: marked dead", t.unix_tid, -1);
    expect("extract failure: nothing cached", t.ios_send_port, 0);
    if (!fails) printf("PASS (%s)\n", on ? "switch on: one extract, cached" : "switch off: old behaviour");
    return fails != 0;
}
"""
rc = 0
with tempfile.TemporaryDirectory() as d:
    c = Path(d) / "h.c"; c.write_text(harness)
    exe = str(Path(d) / "h")
    subprocess.run([os.environ.get("CC", "cc"), "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-fsanitize=address,undefined",
                    str(c), "-o", exe], check=True)
    rc = subprocess.run([exe]).returncode | subprocess.run([exe, "on"]).returncode

    wine = Path(sys.argv[1]) if len(sys.argv) > 1 else root / "wine"
    if (wine / "server/thread.h").exists():
        w = Path(d) / "wine"; (w / "server").mkdir(parents=True)
        for n in ("thread.h", "thread.c"): shutil.copy(wine / "server" / n, w / "server" / n)
        patcher = str(root / "tools/patch-wine-wineserver-sendport-cache.py")
        r1 = subprocess.run([sys.executable, patcher, str(w)], capture_output=True, text=True)
        r2 = subprocess.run([sys.executable, patcher, str(w)], capture_output=True, text=True)
        th = (w / "server/thread.h").read_text(); tc = (w / "server/thread.c").read_text()
        ok = (r1.returncode == 0 and "patched" in r1.stdout and "already patched" in r2.stdout
              and th.count("ios_send_port;") == 1
              and th.index("ios_send_port;") > th.index("ios_ctx_seq;")
              and th[th.index("ios_send_port;"):].lstrip("ios_send_port;").strip().startswith("#endif")
              and tc.count("thread->ios_send_port      = 0;") == 1
              and tc.count("release_thread_send_port( thread );") == 1)
        print("PASS (wine patch script: patches once, idempotent, field last)" if ok else "FAIL wine patch script: " + r1.stdout + r1.stderr)
        rc |= 0 if ok else 1
    else:
        print("SKIP wine patch script check: no server/thread.h under", wine)
sys.exit(rc)
