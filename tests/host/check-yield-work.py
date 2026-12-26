#!/usr/bin/env python3
"""yield-work: builds NtYieldExecution out of wine/dlls/ntdll/unix/sync.c with stand-ins and runs three patterns.

  load  = Star Wars Battlefront II (2005) loading a level: one or two waits, then a yield
  menu  = the same game in its menu: yields, one wait in about ten
  spin  = yields only
Off (or unset) all three nap as before. On, the load never naps, menu and spin still do."""
import os, re, subprocess, sys, tempfile
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
src = open(os.path.join(ROOT, "wine/dlls/ntdll/unix/sync.c"), encoding="utf-8").read()
bad = []

def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    if not ok: bad.append(what)

flag = re.search(r"static __thread BOOL ios_waited_since_yield;\n", src)
block = re.search(r"/\* yield-work:begin.*?/\* yield-work:end \*/\n", src, re.S)
fn = re.search(r"^NTSTATUS WINAPI NtYieldExecution\(void\)\n\{.*?^\}\n", src, re.S | re.M)
check(bool(flag and block and fn), "the flag, the decision and NtYieldExecution are in sync.c")
for name in ("NtWaitForSingleObject", "NtWaitForMultipleObjects"):
    body = re.search(r"^NTSTATUS WINAPI %s\(.*?^\}\n" % name, src, re.S | re.M)
    check(bool(body) and "ios_waited_since_yield = TRUE;" in body[0], name + " sets the flag")
if bad: sys.exit(1)

C = r"""
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <sched.h>
#include <unistd.h>
#include <sys/resource.h>
#define WINE_IOS 1
#define HAVE_SCHED_YIELD 1
#define WINAPI
#define TRUE 1
#define FALSE 0
#define STATUS_SUCCESS 0
#define STATUS_NO_YIELD_PERFORMED 1
#define MACH_PORT_NULL 0
#define SWITCH_OPTION_NONE 0
#define IOS_ECO_POLL() do {} while (0)
typedef int BOOL; typedef unsigned NTSTATUS;
static long naps, switches; static unsigned long long ios_xp_yield, ios_xp_yield_slept;
static long long now_ns = 1000000000;
static void ios_yield_system_apcs(void) {}
static long long madeira_cfg_int( const char *k, long long d ) { return d; }
static int thread_switch( int a, int b, int c ) { switches++; return 0; }
static int fake_usleep( useconds_t us ) { naps++; now_ns += us * 1000; return 0; }
static int fake_clock( int id, struct timespec *ts ) { ts->tv_sec = now_ns / 1000000000; ts->tv_nsec = now_ns % 1000000000; return 0; }
#define usleep fake_usleep
#define clock_gettime fake_clock
""" + flag[0] + block[0] + fn[0] + r"""
static void run( const char *name, int waits, int every )
{
    int i; naps = 0;
    for (i = 0; i < 20000; i++)
    {
        if (waits && !(i % every)) { ios_waited_since_yield = TRUE; now_ns += waits * 9000; }
        now_ns += 5000;
        NtYieldExecution();
    }
    printf( "%s %ld\n", name, naps );
}
int main(void) { run( "load", 2, 1 ); run( "menu", 1, 10 ); run( "spin", 0, 1 ); return 0; }
"""
with tempfile.TemporaryDirectory() as d:
    open(d + "/t.c", "w").write(C)
    subprocess.run([os.environ.get("CC", "cc"), "-O1", "-w", "-o", d + "/t", d + "/t.c"], check=True)
    def go(v):
        env = {k: x for k, x in os.environ.items() if k != "MADEIRA_YIELD_WORK"}
        if v is not None: env["MADEIRA_YIELD_WORK"] = v
        r = subprocess.run([d + "/t"], env=env, capture_output=True, text=True, check=True)
        return {a: int(b) for a, b in (l.split() for l in r.stdout.splitlines())}, r.stderr
    for v in (None, "0"):
        got, err = go(v)
        check(min(got.values()) > 19000 and "[yield-work]" not in err, "%s: all three nap as before %s" % ("unset" if v is None else "= 0", got))
    got, err = go("1")
    check(got["load"] == 0, "= 1: the load never naps %s" % got)
    check(got["menu"] > 17000 and got["spin"] > 19000, "= 1: menu and empty spin still nap")
    check(err.count("[yield-work] on") == 1, "= 1: says so once in the log")
sys.exit(1 if bad else 0)
