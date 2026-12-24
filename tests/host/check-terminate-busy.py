#!/usr/bin/env python3
"""[terminate-busy] A terminated thread that never makes a system call is sent to its end.

Persona 5 Royal (0.2.235, iPhone17,1): tid 01d8 was terminated by 00f0 and kept a core busy to the end of the run, inside
a 64 MB FEX code buffer that could therefore never be given back. The real code is cut out of signal_arm64_ios.c and run
against a pretend Mach thread."""
import shutil, subprocess, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[2]
sig = (root / 'build/ntdll-unix/signal_arm64_ios.c').read_text()
thr = (root / 'build/ntdll-unix/thread_ios.c').read_text()
code = sig[sig.index('/* terminate-busy-pure-begin */'):sig.index('/* [redeliv] guest RIP, env.MADEIRA_FAULT_GUARD_GUEST_RIP = 1')]

look = code[code.index('if (thread_suspend( port )'):code.index('/* Called by NtTerminateThread')]
for word in ('dprintf', 'pthread_mutex_lock', 'malloc', 'usleep', 'getenv'):
    assert word not in look, f'{word} between suspend and resume'
term = thr[thr.index('NTSTATUS WINAPI NtTerminateThread('):thr.index('PsTerminateSystemThread')]
assert 'if (!ret && ios_terminate_busy_on())' in term
assert term.index('SERVER_START_REQ( terminate_thread )') < term.index('ios_terminate_busy_on()')
quit_handler = sig[sig.index('static void quit_handler('):]
assert 'user_mode_abort_thread( 0, get_syscall_frame(' in quit_handler[:900], 'quit_handler no longer ends threads this way'

C = r'''
#include <assert.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef int kern_return_t; typedef unsigned thread_t, mach_msg_type_number_t; typedef void *thread_state_t;
enum { KERN_SUCCESS = 0, ARM_THREAD_STATE64 = 6, ARM_THREAD_STATE64_COUNT = 68 };
typedef struct { uint64_t __x[29], __fp, __lr, __sp, __pc; } arm_thread_state64_t;
#define __darwin_arm_thread_state64_get_pc(s) ((s).__pc)
#define __darwin_arm_thread_state64_get_sp(s) ((s).__sp)
#define __darwin_arm_thread_state64_set_pc_fptr(s, p) ((s).__pc = (uint64_t)(uintptr_t)(p))
#define IOS_TEB_THREAD_DATA_SLOT 15
struct syscall_frame { char pad[0x118]; void *syscall_cfa; };
struct thread_data { char signal_stack[1]; };
struct teb_data { void *cpu_data[16]; void *syscall_table; struct syscall_frame *syscall_frame; };
typedef struct { struct { void *UniqueProcess, *UniqueThread; } ClientId; char pad[64]; char GdiTebBatch[256] __attribute__((aligned(16))); } TEB;
static char kstack_mem[0x4000]; static struct thread_data the_td;
static void *get_kernel_stack(struct thread_data *d) { assert(d == &the_td); return kstack_mem; }
static void user_mode_abort_thread(int s, struct syscall_frame *f) { abort(); }
static struct { thread_t mach_thread; uintptr_t teb; } ios_thread_registry[8];
static int rows; static int ios_thread_registry_count(void) { return rows; }
static int ios_fault_read(uint64_t a, void *b, size_t n) { if (a < 0x10000) return 0; memcpy(b, (void *)(uintptr_t)a, n); return 1; }
#define pthread_mach_thread_np(t) 1u
/* the pretend thread: port 9; port 5 is dead */
static struct syscall_frame *frame; static arm_thread_state64_t now; static uint64_t script[64]; static int step, suspended, ended, lost_sets, sets, busy_lock;
static const uint64_t BUF = 0x1393ec000, SMALL = 0x13f000000, MODULE = 0x127000000;
static int ios_thread_has_ended(unsigned t) { assert(t == 0x1d8); return ended; }
static kern_return_t thread_suspend(thread_t p) { if (p != 9 || ended) return 1; assert(!suspended); suspended = 1;
    if (now.__pc != (uint64_t)(uintptr_t)user_mode_abort_thread && script[step]) now.__pc = script[step++]; return 0; }
static kern_return_t thread_resume(thread_t p) { assert(p == 9 && suspended); suspended = 0;
    if (now.__pc == (uint64_t)(uintptr_t)user_mode_abort_thread) ended = 1; return 0; }
static kern_return_t thread_get_state(thread_t p, int f, thread_state_t s, mach_msg_type_number_t *n) { assert(suspended); memcpy(s, &now, sizeof(now)); return 0; }
static kern_return_t thread_set_state(thread_t p, int f, thread_state_t s, mach_msg_type_number_t n) { assert(suspended); sets++;
    if (lost_sets) { lost_sets--; return 0; }   /* a fault reply puts the old state back */
    memcpy(&now, s, sizeof(now)); assert(now.__x[0] == 0 && now.__x[1] == (uint64_t)(uintptr_t)frame); return 0; }
int ios_tail_carve_lookup_trylock(unsigned long long a, unsigned *i, unsigned long long *b, unsigned long long *s, int *f) {
    if (busy_lock) { busy_lock--; return -1; }
    if (a >= BUF && a < BUF + 0x4000000) { *s = 0x4000000; *f = 0; return 1; }
    if (a >= SMALL && a < SMALL + 0x10000) { *s = 0x10000; *f = 0; return 1; }
    return 0; }
%s
static TEB teb, old; static struct syscall_frame *mkframe(void) { frame = (void *)(kstack_mem + 0x3000); frame->syscall_cfa = kstack_mem + 0x3f00; return frame; }
static void run(const uint64_t *pcs, uint64_t sp) {
    struct teb_data *d = (void *)teb.GdiTebBatch;
    memset(script, 0, sizeof(script)); for (step = 0; pcs[step]; step++) script[step] = pcs[step]; step = 0;
    memset(&now, 0, sizeof(now)); now.__sp = sp; ended = sets = suspended = 0; teb.ClientId.UniqueThread = (void *)0x1d8; d->syscall_frame = mkframe(); d->cpu_data[15] = &the_td;
    ios_thread_registry[0].mach_thread = 5; ios_thread_registry[0].teb = (uintptr_t)&teb;   /* the TEB's earlier owner, gone */
    ios_thread_registry[1].mach_thread = 9; ios_thread_registry[1].teb = (uintptr_t)&teb; rows = 2;
    ios_terminate_busy_thread(0x1d8); assert(!suspended); }
int main(void) {
    const uint64_t guest = 0x70e6d10000;
    assert(!ios_terminate_busy_on());                                   /* off by itself */
    run((uint64_t[]){ 0x13c5d4c4c, 0 }, guest);       assert(ended && sets == 1);      /* Persona 5 Royal's own pc */
    run((uint64_t[]){ MODULE, MODULE, SMALL, BUF + 64, 0 }, guest); assert(ended && sets == 1);  /* in the emulator first */
    run((uint64_t[]){ SMALL, 0 }, guest);             assert(!ended && !sets);         /* only ever elsewhere: never touched */
    run((uint64_t[]){ BUF, 0 }, (uint64_t)(uintptr_t)kstack_mem + 0x100); assert(!ended && !sets);   /* in a system call */
    lost_sets = 1; run((uint64_t[]){ BUF, BUF, 0 }, guest); assert(ended && sets == 2);
    busy_lock = 2; run((uint64_t[]){ BUF, BUF, BUF, 0 }, guest); assert(ended && sets == 1);
    return 0;
}
''' % code
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 't.c').write_text(C)
    cc = shutil.which('clang') or 'cc'
    subprocess.run([cc, '-Wall', '-Werror', '-Wno-unused-variable', '-Wno-unused-function', '-Wno-unused-but-set-variable',
                    '-Wno-nonnull', '-Wno-address', d + '/t.c', '-o', d + '/t'], check=True)
    subprocess.run([d + '/t'], check=True)
print('PASS terminate-busy: a looping terminated thread ends, one in a system call or in host code is left alone')
