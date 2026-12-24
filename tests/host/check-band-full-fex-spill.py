#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""[fex-spill] env.MADEIRA_BAND_FULL_FEX_SPILL (build/ntdll-unix/virtual_ios.c).

Off by default. With the switch, a NULL-base NtAllocateVirtualMemory request of at most 64 MB with no address
limit that failed with STATUS_NO_MEMORY is retried once with limits inside the FEX arena, top-down, while the
arena keeps env.MADEIRA_BAND_FULL_FEX_KEEP_MB (default 4096) free beyond the tail held for a 32-bit program.

Static anchors only: the switch read and its default, the gates of the retry, the keep rule, the top-down
request inside the arena, the restore on failure, and the single call site right after normal placement.
"""
import re, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
src = (ROOT / 'build/ntdll-unix/virtual_ios.c').read_text(encoding='utf-8', errors='replace')
failures = 0

def check(cond, text):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + text)
    if not cond: failures += 1

def body(start):
    b = src[src.index(start):]
    return b[:b.index('\n}\n')]

en = body('static int ios_fex_spill_enabled(void)')
check('getenv( "MADEIRA_BAND_FULL_FEX_SPILL" )' in en and "v = e && e[0] == '1' && !e[1];" in en,
      'the switch is read once; off by default, only 1 turns it on')
t = body('static NTSTATUS ios_fex_spill_try( void **ret, SIZE_T *size_ptr, ULONG type, ULONG protect, NTSTATUS failed )')
check('if (!ios_fex_spill_enabled() || !lo || hi <= lo || !want || want > max_size) return failed;' in t
      and 'max_size = 0x4000000;' in t,
      'off, without an arena, or above 64 MB the earlier failure is returned unchanged')
check(t.index('if (!ios_fex_spill_enabled()') < t.index('server_enter_uninterrupted_section( &virtual_mutex, &sigset );'),
      'the gate comes before the mutex and the view walk')
check('getenv( "MADEIRA_BAND_FULL_FEX_KEEP_MB" )' in t and ': 4096;' in t
      and 'keep = ((size_t)keep_mb << 20) + ios_fex_arena_tail_hold();' in t
      and 'room = free_est >= keep && free_est - keep >= need;' in t and 'if (!room) return failed;' in t,
      'the spill stops while the keep (default 4096 MB) plus the 32-bit tail are still free')
check(t.count('server_enter_uninterrupted_section( &virtual_mutex, &sigset );') == 1
      and t.count('server_leave_uninterrupted_section( &virtual_mutex, &sigset );') == 1
      and t.index('server_leave_uninterrupted_section') < t.index('allocate_virtual_memory( ret, size_ptr, type | MEM_TOP_DOWN'),
      'the mutex is released before the allocation call takes it again')
check('st = allocate_virtual_memory( ret, size_ptr, type | MEM_TOP_DOWN, protect, lo, hi - 1, 0, 0 );' in t,
      'the retry asks top-down with limits that are exactly the arena (served by fex_arena_covers)')
check(re.search(r'if \(st\)\s*\{\s*\*ret = saved;\s*\*size_ptr = want;\s*return failed;', t) is not None,
      'a failed retry restores the caller values and the first status')
check('"[fex-spill] #%lu the guest\'s address space is full' in t and '"[fex-spill] stopped:' in t,
      'both outcomes are logged as [fex-spill]')
call = ('            if (!ios_steered)\n'
        '                st = allocate_virtual_memory( ret, size_ptr, type, protect, 0, limit, 0, 0 );\n'
        '            /* [fex-spill]: the guest\'s address space is full -- see ios_fex_spill_try */\n'
        '            if (!ios_steered && st == STATUS_NO_MEMORY && !ios_req_hint && !limit)\n'
        '                st = ios_fex_spill_try( ret, size_ptr, type, protect, st );\n')
check(call in src and src.count('ios_fex_spill_try(') == 2,
      'one call site: right after normal placement, only for a hint-less, limit-less STATUS_NO_MEMORY')
check(src.count('ios_arena_guard_enabled()') == 3, 'the arena guard keeps its gates (untouched; the third is the memory query, memory-small-repairs)')

catalog = ROOT / 'app/Madeira/ConfigCatalog.generated.swift'
if catalog.exists():
    text = catalog.read_text(encoding='utf-8')
    if 'key: "env.MADEIRA_BAND_FULL_FEX_SPILL"' not in text:
        print('NOTE: run build/tools/gen-config-catalog.py so Settings lists env.MADEIRA_BAND_FULL_FEX_SPILL')

print(f'check-band-full-fex-spill: {"OK" if not failures else f"{failures} FAILED"}')
sys.exit(1 if failures else 0)
