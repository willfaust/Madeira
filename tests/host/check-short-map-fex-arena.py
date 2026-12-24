#!/usr/bin/env python3
"""short-map-fex-arena: who gets the small arena, and that the older layouts do not change.

Compiles the two pure rules and the 32-bit emulator's band selector itself (cut out of rpmalloc.c) against a fake
address map, and runs the selector on the maps seen in player logs."""
import re, subprocess, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[2]
v = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
r = (root / 'FEX/External/rpmalloc/rpmalloc/rpmalloc.c').read_text()
pure = v[v.index('/* short-map-fex-arena-pure-begin */'):v.index('/* short-map-fex-arena-pure-end */')]
start = r.index('typedef PVOID(WINAPI* ios_valloc2_t)')
sel = r[start:r.index('os_mmap(size_t size', start)]
sel = sel[:sel.rindex('#endif')]
size = re.search(r'static unsigned long long ios_short_map_arena_size\(.*?\n}\n', v, re.S).group(0)
C = r'''
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <assert.h>
#define WINAPI
#define NTAPI
typedef void *PVOID, *HANDLE, *HMODULE; typedef size_t SIZE_T; typedef uint32_t ULONG; typedef int32_t LONG;
typedef uintptr_t ULONG_PTR; typedef uint32_t *PULONG;
typedef struct { void *lpMaximumApplicationAddress; } SYSTEM_INFO;
typedef struct { PVOID LowestStartingAddress, HighestEndingAddress; SIZE_T Alignment; } MEM_ADDRESS_REQUIREMENTS;
typedef struct { int Type; PVOID Pointer; } MEM_EXTENDED_PARAMETER;
enum { MemExtendedParameterAddressRequirements = 1, MEM_RESERVE = 0x2000, MEM_RELEASE = 0x8000, PAGE_NOACCESS = 1 };
#define IOS_FEX_ARENA_MIN 0x40000000ull
#define IOS_FEX_ARENA_MIN_SHORT 0x20000000ull
uintptr_t ios_fex_band_base, ios_fex_band_end; char ios_va_log[4096]; int ios_va_log_len;
static uintptr_t ok_lo, ok_hi, arena_lo, arena_hi; static int queries, on = 1;
static void GetSystemInfo(SYSTEM_INFO *s) { s->lpMaximumApplicationAddress = 0; }
static HANDLE GetStdHandle(unsigned long n) { return 0; }
static int WriteFile(HANDLE h, const void *b, unsigned long n, unsigned long *w, void *o) { return 0; }
static HANDLE GetCurrentProcess(void) { return (HANDLE)-1; }
static int VirtualFree(void *p, SIZE_T s, int t) { return 1; }
%s
%s
static LONG query(HANDLE h, ULONG c, PVOID out, ULONG size, PULONG ret) {
    uintptr_t *a = out; int give = on && ios_fex_arena_is_short(arena_lo, arena_hi);
    assert(c == 1011 && size == 16 && h == (HANDLE)-1); queries++;
    a[0] = give ? arena_lo : 0; a[1] = give ? arena_hi : 0; return 0;
}
static HMODULE GetModuleHandleW(const void *n) { return (HMODULE)1; }
static void *GetProcAddress(HMODULE m, const char *n) { assert(!strcmp(n, "NtQueryInformationProcess")); return (void *)query; }
%s
static PVOID va2(HANDLE h, PVOID a, SIZE_T s, ULONG t, ULONG p, MEM_EXTENDED_PARAMETER *e, ULONG n) {
    MEM_ADDRESS_REQUIREMENTS *q = e->Pointer; uintptr_t lo = (uintptr_t)q->LowestStartingAddress, hi = (uintptr_t)q->HighestEndingAddress;
    if (lo < ok_lo) lo = ok_lo; if (hi > ok_hi) hi = ok_hi;
    return lo < hi && hi - lo >= s ? (PVOID)lo : 0;
}
static void run(uintptr_t l, uintptr_t h, uintptr_t al, uintptr_t ah) {
    ok_lo = l; ok_hi = h; arena_lo = al; arena_hi = ah; ios_fex_band_base = ios_fex_band_end = 0; ios_va_log_len = 0; queries = 0;
    ios_fex_band_select(va2);
}
int main(void) {
    /* 512 GB map: its own band, nothing asked */
    run(0x7c00000000, 0x7fffffffff, 0x7c00000000, 0x8000000000);
    assert(ios_fex_band_base == 0x7c00000000 && ios_fex_band_end == 0x7fffffffff && !queries);
    /* 63 GB map: the 48 GB slice, nothing asked */
    run(0xc00000000, 0xfc0000000, 0xc00000000, 0xe00000000);
    assert(ios_fex_band_base == 0xc00000000 && !queries);
    /* 454 GB map, Isaac on 235: no band before, the 704 MB arena now */
    run(0, 0, 0x7154000000, 0x7180000000);
    assert(ios_fex_band_base == 0x7154000000 && ios_fex_band_end == 0x717fffffff && queries == 1);
    assert(!strstr(ios_va_log, "NO BAND"));
    /* switched off, or no arena at all: the old end */
    on = 0; run(0, 0, 0x7154000000, 0x7180000000); assert(!ios_fex_band_base && strstr(ios_va_log, "NO BAND"));
    on = 1; run(0, 0, 0, 0); assert(!ios_fex_band_base && strstr(ios_va_log, "NO BAND"));
    /* an arena inside the hardware band is served by [wow-band], never through this */
    run(0, 0, 0x7d00000000, 0x8000000000); assert(!ios_fex_band_base);
    /* the ARM64EC side's minimum */
    assert(ios_fex_arena_min_size(1, 0x7154000000, 0x7180000000) <= 0x2c000000);
    assert(ios_fex_arena_min_size(0, 0x7154000000, 0x7180000000) == 0x40000000);
    assert(ios_fex_arena_min_size(1, 0x7c00000000, 0x8000000000) == 0x40000000);
    /* every arena the slot-arena step can publish passes the minimum (from short-map-slot-arena-floor) */
    for (unsigned long long mb = 0; mb <= 4096; mb += 16) {
        unsigned long long n = ios_short_map_arena_size(mb << 20), end = 0x7180000000;
        assert(!n || n >= ios_fex_arena_min_size(1, end - n, end));
    }
    assert(ios_short_map_arena_size(1152ull << 20) == 704ull << 20);   /* Isaac's hole on 235 */
    return 0;
}
''' % (pure, size, re.sub(r'L"ntdll\.dll"', '"ntdll.dll"', sel))
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 't.c').write_text(C)
    subprocess.run(['cc', '-w', d + '/t.c', '-o', d + '/t'], check=True)
    subprocess.run([d + '/t'], check=True)
pe = (root / 'wine/dlls/ntdll/signal_arm64ec.c').read_text()
assert 'arena_params.min_size ? arena_params.min_size : 0x40000000ull' in pe
assert 'ProcessWineIosFexArena = 1011' in (root / 'wine/include/winternl.h').read_text()
print('PASS: the 454 GB map gets its arena, the other maps are unchanged')
