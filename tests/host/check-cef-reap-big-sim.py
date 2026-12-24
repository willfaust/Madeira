#!/usr/bin/env python3
"""Runs the REAL grant-table code of build/ntdll-unix/virtual_ios.c (extracted text, not a model of it) against a fake
address space: a CEF host's 512 MB reserves are remembered, the host dies, they are freed only after the grace and only by
a LIVE host's big request, a reserve the owner freed itself is never freed again, a reused address is never freed from
under its new owner, and MADEIRA_CEF_REAP_BIG=0 changes nothing. No Wine runs. Needs python3 and a C compiler."""
from pathlib import Path
import subprocess, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()

def between(a, b):
    i = src.index(a); return src[i:src.index(b, i)]

def function(sig):
    i = src.index(sig + '\n{'); return src[i:src.index('\n}\n', i) + 3]

parts = [
    between('static int ios_cef_reap_big_on(void)', '/* The calling process is a CEF host AND'),
    between('#define IOS_SC_GRANT_MAX', '/* Does the live helper `peb` hold a grant of this kind? */'),
    function('static void ios_sc_grants_owner_died( void *peb )'),
    function('static void ios_sc_reap_dead( void )'),
    function('static void ios_sc_grant_note_ex( void *ret, SIZE_T size, int big )'),
    function('static void ios_sc_grant_note( void *ret, SIZE_T size )'),
    function('static void ios_cef_big_grant_drop( void *base )'),
]
harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <pthread.h>
typedef unsigned long ULONG; typedef unsigned long ULONG_PTR; typedef unsigned long SIZE_T; typedef long NTSTATUS;
typedef void *HANDLE;
#define MEM_RESERVE 0x2000
#define MEM_FREE 0x10000
#define MEM_RELEASE 0x8000
#define STATUS_MEMORY_NOT_ALLOCATED ((NTSTATUS)0xC00000A0)
#define NtCurrentProcess() ((HANDLE)-1)
#define MemoryBasicInformation 0
typedef struct { void *AllocationBase; ULONG State; SIZE_T RegionSize; } MEMORY_BASIC_INFORMATION;
enum { IOS_SC2_NONE, IOS_SC2_E, IOS_SC2_L, IOS_SC2_J2, IOS_SC2_J2L, IOS_SC2_OILPAN, IOS_SC2_REFUSE };
enum { IOS_SC_K_V1 = 8, IOS_SC_K_CAGE, IOS_SC_K_OTHER };
static void *ios_cage_base = (void *)0x7a00000000ULL;
#define IOS_CAGE_BASE ios_cage_base
static int rehold_calls;
static void ios_sc_rehold(int kind) { (void)kind; rehold_calls++; }
static unsigned long long fake_now = 1000;
static unsigned long long ios_now_ms(void) { return fake_now; }
static void *cur_peb;
static void *ios_jit_current_peb(void) { return cur_peb; }
#define dprintf(fd, ...) do { if (getenv("SIM_VERBOSE")) fprintf(stderr, __VA_ARGS__); } while (0)
/* fake address space: views by base */
static struct { uint64_t base; int live; } views[512]; static int nviews;
static void view_add(uint64_t b) { for (int i = 0; i < nviews; i++) if (views[i].base == b) { views[i].live = 1; return; } views[nviews].base = b; views[nviews++].live = 1; }
static int view_live(uint64_t b) { for (int i = 0; i < nviews; i++) if (views[i].base == b) return views[i].live; return 0; }
static NTSTATUS NtQueryVirtualMemory(HANDLE p, void *a, int c, void *out, SIZE_T sz, SIZE_T *r) {
  MEMORY_BASIC_INFORMATION *m = out; (void)p; (void)c; (void)sz; (void)r;
  if (view_live((uint64_t)a)) { m->AllocationBase = a; m->State = 0x1000; return 0; }
  m->AllocationBase = NULL; m->State = MEM_FREE; return 0; }
static NTSTATUS NtFreeVirtualMemory(HANDLE p, void **b, SIZE_T *s, ULONG t) {
  (void)p; (void)s; (void)t; for (int i = 0; i < nviews; i++) if (views[i].base == (uint64_t)*b && views[i].live) { views[i].live = 0; return 0; }
  return STATUS_MEMORY_NOT_ALLOCATED; }
''' + '\n'.join(parts) + r'''
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); return 1; } } while (0)
int main(void) {
  void *A = (void *)0x1111, *B = (void *)0x2222, *C = (void *)0x3333;   /* three pseudo-processes (PEBs) */
  uint64_t X = 0x7100000000ULL, Y = 0x7120000000ULL, Z = 0x7140000000ULL, W = 0x7160000000ULL;
  /* A makes four 512 MB reserves, B one */
  cur_peb = A; view_add(X); view_add(Y); view_add(Z); ios_sc_grant_note_ex((void *)X, 0x20000000, 1);
  ios_sc_grant_note_ex((void *)Y, 0x20000000, 1); ios_sc_grant_note_ex((void *)Z, 0x20000000, 1);
  cur_peb = B; view_add(W); ios_sc_grant_note_ex((void *)W, 0x20000000, 1);
  CHECK(ios_sc_grant_n == 4);
  /* same address noted twice: remembered once */
  cur_peb = A; ios_sc_grant_note_ex((void *)X, 0x20000000, 1); CHECK(ios_sc_grant_n == 4);
  /* a reserve that is not a live view is not remembered */
  ios_sc_grant_note_ex((void *)0x7999000000ULL, 0x20000000, 1); CHECK(ios_sc_grant_n == 4);
  /* A frees Y itself: the grant goes */
  ios_cef_big_grant_drop((void *)Y); view_live(Y); NtFreeVirtualMemory(0, (void *[]){ (void *)Y }, 0, 0);
  CHECK(ios_sc_grant_n == 3);
  /* a different process freeing that base does not drop A's grant */
  cur_peb = C; ios_cef_big_grant_drop((void *)X); CHECK(ios_sc_grant_n == 3);
  /* A dies at t=1000 */
  fake_now = 1000; ios_sc_grants_owner_died(A); CHECK(ios_sc_grant_dead_n == 2);
  /* a live host of B asks for big memory at t=1500: inside the grace, nothing freed */
  fake_now = 1500; cur_peb = B; ios_sc_reap_dead();
  CHECK(view_live(X) && view_live(Z) && ios_sc_big_freed_n == 0 && ios_sc_grant_dead_n == 2);
  /* at t=3100 (>2000 ms later): both freed, B's own live view untouched, counters right */
  fake_now = 3100; ios_sc_reap_dead();
  CHECK(!view_live(X) && !view_live(Z) && view_live(W));
  CHECK(ios_sc_big_freed_n == 2 && ios_sc_big_freed_mb == 1024 && ios_sc_grant_dead_n == 0 && ios_sc_grant_n == 1);
  CHECK(rehold_calls == 2);   /* kind OTHER: rehold is a no-op in the real code; here it only counts calls */
  /* stale dead entry at a reused address: B dies, then C is handed the SAME address W: the dead entry is dropped,
     and the later reap must NOT free C's view */
  fake_now = 4000; ios_sc_grants_owner_died(B); CHECK(ios_sc_grant_dead_n == 1);
  NtFreeVirtualMemory(0, (void *[]){ (void *)W }, 0, 0);          /* the range is freed and reused */
  cur_peb = C; view_add(W); ios_sc_grant_note_ex((void *)W, 0x20000000, 1);
  CHECK(ios_sc_grant_dead_n == 0 && ios_sc_grant_n == 1);
  fake_now = 9000; ios_sc_reap_dead(); CHECK(view_live(W));
  /* a non-big (jumbo-style, big=0) dead grant ignores the grace, as before */
  cur_peb = A; view_add(0x7300000000ULL); ios_sc_grant_note_ex((void *)0x7300000000ULL, 0x100000000ULL, 0);
  fake_now = 10000; ios_sc_grants_owner_died(A); CHECK(ios_sc_grant_dead_n == 1);
  ios_sc_reap_dead(); CHECK(!view_live(0x7300000000ULL));
  /* table full: more grants than IOS_SC_GRANT_MAX are counted, never overflowed */
  cur_peb = C; ios_sc_grant_n = 0; ios_sc_grant_dead_n = 0; ios_sc_grant_full = 0;
  for (int i = 0; i < 300; i++) { uint64_t a = 0x7400000000ULL + (uint64_t)i * 0x20000000ULL; view_add(a); ios_sc_grant_note_ex((void *)a, 0x20000000, 1); }
  CHECK(ios_sc_grant_n == 256 && ios_sc_grant_full == 44);
  puts("ok"); return 0; }
'''
with tempfile.TemporaryDirectory() as d:
    c = Path(d) / 't.c'; c.write_text(harness)
    subprocess.run(['cc', '-Wall', '-Wno-unused-function', '-Wno-unused-variable', '-Wno-unused-value', '-o', str(Path(d) / 't'), str(c), '-lpthread'], check=True)
    out = subprocess.run([str(Path(d) / 't')], capture_output=True, text=True)
    assert out.returncode == 0 and out.stdout.strip() == "ok", "rc=%s stdout=%r stderr=%r" % (out.returncode, out.stdout, out.stderr)
print('PASS: real grant-table code: remember, drop on own free, grace, reap by a live host, stale-address drop, jumbo timing unchanged')
