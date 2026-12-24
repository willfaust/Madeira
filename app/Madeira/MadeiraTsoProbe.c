// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * Madeira hardware-TSO probe (fix folder tso-probe). DIAGNOSE ONLY: no game, Wine or FEX code uses it. Off unless
 * madeira.cfg says env.MADEIRA_TSO_PROBE = 1; then it runs once per install, on its own thread at app start.
 *
 * Question: does iOS/iPadOS let an app turn on Apple's per-thread x86 memory ordering (hardware TSO), the way
 * macOS 26.6+/27 does for apps with com.apple.developer.cross-architecture-support?
 * (Apple forum 861018: thread_set_x86_64_compat "enable[s] hardware TSO x86_64 compatibility independently for
 * each calling thread"; the iOS 27.2 SDK marks os_cross_arch_is_supported API_UNAVAILABLE(ios).)
 *
 * Steps, one line each, prefix "[tso-probe]":
 *  1. Device + OS (hw.machine, kern.osversion), JIT state (CS_DEBUGGED).
 *  2. Does our signature carry the entitlement? (csops entitlement blobs, text search).
 *  3. dlsym os_cross_arch_is_supported; call it with OS_CROSS_ARCH_X86_64 (1).
 *  4. Litmus baseline, compat OFF: message-passing test between two threads; counts "saw new flag, old data".
 *     Non-zero = the plain ARM ordering is visible (needed to read step 6).
 *  5. dlsym thread_set_x86_64_compat; call (1) on a fresh thread. If the iOS kernel has no trap -108 it raises
 *     EXC_SYSCALL -> SIGSYS; a SIGSYS handler (installed only around this call) catches it and the line says so.
 *     The "about to call" line is on disk first, so if iOS kills the app instead, the file ends there.
 *  6. Only if step 5 returned KERN_SUCCESS: same litmus with compat ON in both threads. 0 reorders while step 4
 *     had some = hardware TSO really works.
 * Written for Madeira by camhawk's project, Dec 2026.
 */
#include "MadeiraTsoProbe.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include <mach/mach.h>
#include <mach/mach_error.h>

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#define CS_OPS_STATUS 0
#define CS_OPS_ENTITLEMENTS_BLOB 7
#define CS_OPS_DER_ENTITLEMENTS_BLOB 16
#define CS_DEBUGGED 0x10000000

#define ENT_NAME "com.apple.developer.cross-architecture-support"
#define LITMUS_SECONDS 1.0

typedef kern_return_t (*set_compat_fn)(uint32_t);
typedef _Bool (*cross_arch_fn)(uint32_t);

static struct {
  char *p;
  size_t left;
  int fd;
} out;

static void say(const char *fmt, ...) {
  char line[512];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(line, sizeof line - 1, fmt, ap);
  va_end(ap);
  if (n < 0) return;
  if (n > (int)sizeof line - 2) n = (int)sizeof line - 2;
  line[n++] = '\n';
  line[n] = 0;
  if (out.fd >= 0) {
    (void)write(out.fd, line, (size_t)n);
    fsync(out.fd);
  }
  if (out.left > 1) {
    size_t m = (size_t)n < out.left - 1 ? (size_t)n : out.left - 1;
    memcpy(out.p, line, m);
    out.p += m;
    out.left -= m;
    *out.p = 0;
  }
}

static double now_s(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + ts.tv_nsec / 1e9;
}

/* ---- litmus: message passing (MP). Writer: data = i; flag = i. Reader: f = flag; d = data; d < f = reorder.
 * Under TSO (x86 ordering) stores stay in order and loads stay in order, so d >= f always.
 * On plain ARM either pair may be reordered. volatile keeps the compiler from reordering or merging. ---- */
static struct {
  _Alignas(128) volatile uint64_t data;
  _Alignas(128) volatile uint64_t flag;
  _Alignas(128) volatile int stop;
  set_compat_fn compat;  // non-NULL: each litmus thread turns compat on first
  volatile int ready;
} lt;

typedef struct {
  uint64_t iters, reorders;
  kern_return_t kr;
} litmus_res;

static void *litmus_writer(void *arg) {
  litmus_res *r = arg;
  r->kr = lt.compat ? lt.compat(1) : KERN_SUCCESS;
  __atomic_fetch_add(&lt.ready, 1, __ATOMIC_SEQ_CST);
  while (__atomic_load_n(&lt.ready, __ATOMIC_SEQ_CST) < 2) {}
  uint64_t i = 0;
  while (!lt.stop) {
    ++i;
    lt.data = i;
    lt.flag = i;
  }
  r->iters = i;
  if (lt.compat) lt.compat(0);
  return NULL;
}

static void *litmus_reader(void *arg) {
  litmus_res *r = arg;
  r->kr = lt.compat ? lt.compat(1) : KERN_SUCCESS;
  __atomic_fetch_add(&lt.ready, 1, __ATOMIC_SEQ_CST);
  while (__atomic_load_n(&lt.ready, __ATOMIC_SEQ_CST) < 2) {}
  uint64_t n = 0, bad = 0;
  while (!lt.stop) {
    uint64_t f = lt.flag;
    uint64_t d = lt.data;
    if (d < f) ++bad;
    ++n;
  }
  r->iters = n;
  r->reorders = bad;
  if (lt.compat) lt.compat(0);
  return NULL;
}

static int run_litmus(const char *label, set_compat_fn compat, uint64_t *reorders_out) {
  pthread_t w, rd;
  litmus_res wr = {0}, rr = {0};
  lt.data = lt.flag = 0;
  lt.stop = 0;
  lt.ready = 0;
  lt.compat = compat;
  if (pthread_create(&w, NULL, litmus_writer, &wr) || pthread_create(&rd, NULL, litmus_reader, &rr)) {
    say("[tso-probe] litmus %s: FAIL pthread_create", label);
    return 1;
  }
  double t0 = now_s();
  while (now_s() - t0 < LITMUS_SECONDS) usleep(10000);
  lt.stop = 1;
  pthread_join(w, NULL);
  pthread_join(rd, NULL);
  say("[tso-probe] litmus %s: writer %llu stores, reader %llu reads, reorders %llu (compat kr w=0x%x r=0x%x)",
      label, (unsigned long long)wr.iters, (unsigned long long)rr.iters, (unsigned long long)rr.reorders,
      wr.kr, rr.kr);
  *reorders_out = rr.reorders;
  return 0;
}

/* ---- the one risky call, on its own thread with a SIGSYS catcher ---- */
static sigjmp_buf call_jmp;
static volatile int got_sigsys;

static void on_sigsys(int sig) {
  (void)sig;
  got_sigsys = 1;
  siglongjmp(call_jmp, 1);
}

typedef struct {
  set_compat_fn fn;
  kern_return_t on, off;
  int sigsys;
} call_res;

static void *call_thread(void *arg) {
  call_res *c = arg;
  struct sigaction sa, old;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = on_sigsys;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGSYS, &sa, &old);
  got_sigsys = 0;
  if (sigsetjmp(call_jmp, 1) == 0) {
    c->on = c->fn(1);
    c->off = c->fn(0);
  }
  c->sigsys = got_sigsys;
  sigaction(SIGSYS, &old, NULL);
  return NULL;
}

static int has_entitlement(int op, int *found) {
  static uint8_t blob[128 * 1024];
  memset(blob, 0, sizeof blob);
  if (csops(getpid(), (unsigned)op, blob, sizeof blob) != 0) return -1;
  uint32_t len = ((uint32_t)blob[4] << 24) | ((uint32_t)blob[5] << 16) | ((uint32_t)blob[6] << 8) | blob[7];
  if (len > sizeof blob) len = sizeof blob;
  *found = memmem(blob, len, ENT_NAME, strlen(ENT_NAME)) != NULL;
  return (int)len;
}

int madeira_tso_probe(const char *docs_dir, char *buf, size_t len) {
  int fails = 0;
  out.p = buf;
  out.left = len;
  if (len) buf[0] = 0;
  out.fd = -1;
  // Run once per install: if a launch dies at the trap call, the next launch must not die again.
  // Delete Documents/tso-probe.ran (Files app) to run it again.
  if (docs_dir) {
    char mark[1024];
    snprintf(mark, sizeof mark, "%s/tso-probe.ran", docs_dir);
    int m = open(mark, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (m < 0) {
      say("[tso-probe] skipped: already ran (delete Documents/tso-probe.ran to run again; result in tso-probe.txt)");
      return 0;
    }
    fsync(m);
    close(m);
  }
  if (docs_dir) {
    char path[1024];
    snprintf(path, sizeof path, "%s/tso-probe.txt", docs_dir);
    out.fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  }

  // 1. device, OS, JIT
  char machine[64] = "?", osv[64] = "?";
  size_t sz = sizeof machine;
  sysctlbyname("hw.machine", machine, &sz, NULL, 0);
  sz = sizeof osv;
  sysctlbyname("kern.osversion", osv, &sz, NULL, 0);
  uint32_t cs = 0;
  csops(getpid(), CS_OPS_STATUS, &cs, sizeof cs);
  say("[tso-probe] start: device %s, OS build %s, JIT %s (cs 0x%x)", machine, osv,
      (cs & CS_DEBUGGED) ? "on" : "off", cs);

  // 2. entitlement in our own signature
  int f1 = 0, f2 = 0;
  int l1 = has_entitlement(CS_OPS_ENTITLEMENTS_BLOB, &f1);
  int l2 = has_entitlement(CS_OPS_DER_ENTITLEMENTS_BLOB, &f2);
  say("[tso-probe] entitlement %s: %s (xml blob %d bytes, der blob %d bytes)", ENT_NAME,
      (f1 || f2) ? "PRESENT" : "absent", l1, l2);

  // 3. os_cross_arch_is_supported
  cross_arch_fn is_sup = (cross_arch_fn)dlsym(RTLD_DEFAULT, "os_cross_arch_is_supported");
  if (!is_sup) {
    say("[tso-probe] os_cross_arch_is_supported: not found (dlsym: %s)", dlerror());
  } else {
    say("[tso-probe] os_cross_arch_is_supported(X86_64) = %d", (int)is_sup(1));
  }

  // 4. litmus baseline
  uint64_t base_re = 0;
  fails += run_litmus("baseline (compat off)", NULL, &base_re);

  // 5. thread_set_x86_64_compat
  set_compat_fn fn = (set_compat_fn)dlsym(RTLD_DEFAULT, "thread_set_x86_64_compat");
  if (!fn) {
    say("[tso-probe] thread_set_x86_64_compat: not found (dlsym: %s)", dlerror());
    fails++;
  } else {
    say("[tso-probe] about to call thread_set_x86_64_compat(1) on a test thread (if the app closes now, iOS killed it here)");
    call_res c = {fn, -1, -1, 0};
    pthread_t t;
    if (pthread_create(&t, NULL, call_thread, &c) == 0) pthread_join(t, NULL);
    if (c.sigsys) {
      say("[tso-probe] thread_set_x86_64_compat: SIGSYS = trap -108 not in this kernel (EXC_SYSCALL)");
      fails++;
    } else {
      say("[tso-probe] thread_set_x86_64_compat(1) = 0x%x (%s); (0) = 0x%x", c.on, mach_error_string(c.on), c.off);
      if (c.on != KERN_SUCCESS) fails++;
      // 6. litmus with compat on
      else {
        uint64_t on_re = 0;
        fails += run_litmus("compat ON", fn, &on_re);
        if (base_re == 0) say("[tso-probe] verdict: INCONCLUSIVE (baseline showed no reorders)");
        else if (on_re == 0) say("[tso-probe] verdict: HARDWARE TSO WORKS (baseline %llu reorders, compat 0)", (unsigned long long)base_re);
        else { say("[tso-probe] verdict: call succeeded but ordering NOT x86 (%llu reorders)", (unsigned long long)on_re); fails++; }
      }
    }
  }
  say("[tso-probe] done: %d failed step(s)", fails);
  if (out.fd >= 0) close(out.fd);
  return fails;
}
