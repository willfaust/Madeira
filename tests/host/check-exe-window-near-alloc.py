#!/usr/bin/env python3
"""Executable memory a program asks for inside the held window; no Wine runs.

Age of Empires III: DE (0.2.225, iPad13,11) asked 505 times for 16 MB of RWX memory
above its exe; the held window [0x140000000,0x148000000) was the only room within
2 GB, so its stub landed at 0x70585a0000 and jumped to 0x703dc58e73 (0xC0000005).
Compiles virtual_ios.c's window code against a fake vm_deallocate and checks, with
the addresses of that log, when env.MADEIRA_EXE_WINDOW_NEAR_ALLOC releases it.
Needs python3 and a C compiler (CC, default cc).
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()

start = src.index('static uint64_t ios_exe_win_base, ios_exe_win_size;')
commit = src.index('void ios_exe_win_commit_claim( void *base, size_t size, int mapped )\n{')
chunk = src[start:src.index('\n}\n', commit) + 3]

harness = r'''
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <stdarg.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <sys/mman.h>
typedef int kern_return_t;
typedef uintptr_t vm_address_t;
typedef size_t vm_size_t;
#define KERN_SUCCESS 0
static int ios_mem_small_repairs(void) { return 1; }
/* ios_exe_win_handoff_enabled (#240) rounds the hand-off size as virtual_ios.c does. */
#define ROUND_SIZE(addr, size, mask) ((((size_t)(size)) + ((uintptr_t)(addr) & (mask)) + (mask)) & ~(size_t)(mask))
static const uintptr_t host_page_mask = 0x3fff;
static unsigned mach_task_self(void) { return 1; }
static int dealloc_n; static vm_address_t dealloc_addr; static vm_size_t dealloc_size;
static kern_return_t vm_deallocate(unsigned task, vm_address_t a, vm_size_t s)
{ (void)task; dealloc_n++; dealloc_addr = a; dealloc_size = s; return KERN_SUCCESS; }
static int release_notes;
static void ios_va_release_note(void) { release_notes++; }
static char out[1 << 16]; static size_t outn;
static int fake_dprintf(int fd, const char *f, ...)
{ va_list ap; int w; (void)fd; va_start(ap, f); w = vsnprintf(out + outn, sizeof out - outn, f, ap); va_end(ap); if (w > 0) outn += w; return w; }
#define dprintf fake_dprintf
''' + chunk + r'''
#undef dprintf
static void *anon_mmap_tryfixed(void *start, size_t size, int prot, int flags)
{ (void)size; (void)prot; (void)flags; return start; }

#define ASK ((const void *)0x140690000ull)
#define EXE ((const void *)0x140000000ull)
#define CHECK(c) do { if (!(c)) { printf("%s\nFAIL: %s: line %d: %s\n", out, s, __LINE__, #c); return 1; } } while (0)
int main(int argc, char **argv)
{
    const char *s = argc > 1 ? argv[1] : "";
    setenv("WINE_IOS_EXE_WINDOW", "140000000:8000000", 1);
    if (!strcmp(s, "off")) {
        ios_exe_win_near_request = 1;
        CHECK(ios_exe_win_claim(ASK, 0x1010000) == 0 && !dealloc_n && ios_exe_win_state == 1);
        CHECK(strstr(out, "ml977: NOT releasing the window for 0x140690000+0x1010000"));
    } else {
        /* an image or data map (flag clear) keeps the 64 MB floor */
        CHECK(ios_exe_win_claim(EXE, 0x3b8c000) == 0 && !dealloc_n);
        ios_exe_win_near_request = 1;
        CHECK(ios_exe_win_claim(ASK, 0x10000) == 0 && !dealloc_n);                    /* small hook page */
        CHECK(ios_exe_win_claim((void *)0x147690000ull, 0x1010000) == 0 && !dealloc_n); /* crosses the end */
        CHECK(ios_exe_win_claim(ASK, 0x1010000) == 1);
        CHECK(dealloc_n == 1 && dealloc_addr == 0x140000000ull && dealloc_size == 0x8000000);
        CHECK(ios_exe_win_state == 0 && ios_exewin_st == IOS_EXEWIN_FREE && release_notes == 1);
        /* once released it is never deallocated again: the program's memory lives there */
        CHECK(ios_exe_win_claim((void *)0x1416a0000ull, 0x1010000) == 0);
        CHECK(ios_exe_win_claim((void *)0x142000000ull, 0x5000000) == 0);
        ios_exe_win_near_request = 0;
        CHECK(ios_exe_win_claim(EXE, 0x7528000) == 0 && dealloc_n == 1);
    }
    printf("PASS: %s\n", s);
    return 0;
}
'''

cc = os.environ.get('CC', 'cc')
with tempfile.TemporaryDirectory(prefix='madeira-near-alloc-') as directory:
    c = Path(directory) / 'g.c'
    exe = Path(directory) / 'g'
    c.write_text(harness)
    build = subprocess.run([cc, '-std=gnu11', '-Wall', '-Werror', '-Wno-unused-function', '-Wno-unused-variable',
                            '-Wno-misleading-indentation',
                            '-fsanitize=address,undefined', '-o', str(exe), str(c), '-lpthread'],
                           capture_output=True, text=True)
    assert build.returncode == 0, build.stdout + build.stderr
    for scenario, value in (('off', None), ('off', '0'), ('on', '1')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_EXE_WINDOW_NEAR_ALLOC'}
        if value: env['MADEIRA_EXE_WINDOW_NEAR_ALLOC'] = value
        run = subprocess.run([str(exe), scenario], capture_output=True, text=True, env=env)
        print(run.stdout, end='')
        assert run.returncode == 0, (scenario, value, run.stdout + run.stderr)

body = src[src.rindex('static NTSTATUS allocate_virtual_memory('):]
body = body[:body.index('\n}\n')]
at = [body.index(x) for x in ('server_enter_uninterrupted_section( &virtual_mutex',
                              'ios_exe_win_near_request = base && (type & MEM_RESERVE) && (vprot & VPROT_EXEC);',
                              'status = map_view( &view, base, size', 'ios_exe_win_near_request = 0;')]
assert at == sorted(at), 'the flag is set under virtual_mutex around map_view only'
print('PASS: allocate_virtual_memory sets the flag under virtual_mutex around its map_view')
