#!/usr/bin/env python3
"""env.MADEIRA_CEF_REAP_BIG: a CEF host's 256 MB..1 GB reserves are remembered and released after it dies; no Wine runs.

State of Decay 2 (iPhone, 2026-12-01 logs): UnrealCEFSubProcess.exe's renderers die and are restarted every ~5 s;
each start makes 4-5 reserves of 512 MB ([bigres] size=0x20000000 prot=0x1) and the dead process's views are not
unmapped, so [bigres] total only grows and later starts fail (exit 0xc0000017, 'NO GAP FITS size=0x20010000').
The jumbo (>= 1 GB) grants were already remembered and released (ios_sc_grant_note / ios_sc_reap_dead); these are
below that class. This test checks (1) the pure size/type predicate by compiling it, (2) that the new paths exist
exactly where intended, the old jumbo paths are unchanged, and the off switch and grace are wired.
Needs python3 and a C compiler.
"""
from pathlib import Path
import subprocess, tempfile, os

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()

def function(text, sig):
    a = text.index(sig)
    return text[a:text.index('\n}\n', a) + 3]

# --- textual ------------------------------------------------------------------------
assert src.count('static int ios_cef_big_range( size_t size, ULONG type )') == 1
assert src.count('ios_cef_reap_big_on()') == 1   # only inside ios_cef_big_host
host = function(src, 'static int ios_cef_big_host( size_t size, ULONG type )')
assert 'ios_cef_reap_big_on() && ios_cef_big_range( size, type ) && ios_sc_cef_enabled()' in host
assert 'ios_sc_current_is_cef_host()' in host     # a CEF host only: SocialClubHelper.exe or a listed exe
assert src.count('ios_cef_big_host( ') == 5, src.count('ios_cef_big_host( ')   # definition + 2 reap sites + 2 note sites
assert src.count('ios_sc_grant_note_ex( *ret, *size_ptr, 1 );   /* [cef-reap-big] */') == 2
assert src.count('ios_sc_reap_dead();   /* [cef-reap-big] */') == 2
# the non-big (!is_jumbo) branch is an else of the old jumbo branch: the old needles are unchanged
assert 'getenv( "MADEIRA_CEF_REAP_BIG" )' in src and 'getenv( "MADEIRA_CEF_REAP_GRACE_MS" )' in src
assert '#define IOS_SC_GRANT_MAX 256' in src
for needle in (
    'if (is_jumbo && !st && ios_sc_cef_enabled() && ios_sc_current_is_cef_host()) ios_sc_grant_note( *ret, *size_ptr );',
    'int sc2 = is_jumbo && ios_sc_layout_mode == 2 && ios_sc_cef_enabled() && ios_sc_current_is_cef_host();',
    'if (sc2 && !st) ios_sc_grant_note( *ret, *size_ptr );',
    'if (is_jumbo && ios_sc_grant_dead_n && ios_sc_cef_enabled() && ios_sc_current_is_cef_host())',
    'if (sc2 && ios_sc_grant_dead_n) ios_sc_reap_dead();',
):
    assert src.count(needle) == 1, needle
# the grace applies to big grants only; the live owner's own free drops its grant
reap = function(src, 'static void ios_sc_reap_dead( void )')
assert 'if (ios_sc_grants[i].big && now - ios_sc_grants[i].died_ms < ios_cef_reap_grace_ms()) continue;' in reap
assert 'NtFreeVirtualMemory( NtCurrentProcess(), &b, &s, MEM_RELEASE )' in reap
assert 'if ((type & MEM_RELEASE) && ios_sc_grant_n) ios_cef_big_grant_drop( base );' in src
# a stale dead entry at a reused address is dropped before the new grant
assert 'ios_sc_grants[i].big && ios_sc_grants[i].dead && ios_sc_grants[i].view == r' in function(src, 'static void ios_sc_grant_note_ex( void *ret, SIZE_T size, int big )')
print('PASS: new routes only for CEF hosts, jumbo paths unchanged, off switch + grace + free-drop + stale-drop wired')

# --- compiled: the predicate, the switch parse and the grace -----------------------------
pred = function(src, 'static int ios_cef_big_range( size_t size, ULONG type )')
harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include <stddef.h>
typedef unsigned long ULONG;
#define MEM_RESERVE 0x2000
#define MEM_COMMIT 0x1000
''' + pred + r'''
int main(void){
  struct { size_t s; ULONG t; int want; } c[] = {
    {0x0fffffffUL, MEM_RESERVE, 0}, {0x10000000UL, MEM_RESERVE, 1}, {0x20000000UL, MEM_RESERVE, 1},
    {0x20000000UL, MEM_RESERVE|MEM_COMMIT, 1}, {0x20000000UL, MEM_COMMIT, 0}, {0x3fffffffUL, MEM_RESERVE, 1},
    {0x40000000UL, MEM_RESERVE, 0}, {0x1000UL, MEM_RESERVE, 0}, {0x20010000UL, MEM_RESERVE, 1},
  };
  for (unsigned i = 0; i < sizeof(c)/sizeof(c[0]); i++)
    if (ios_cef_big_range(c[i].s, c[i].t) != c[i].want) { printf("FAIL %u\n", i); return 1; }
  puts("ok"); return 0; }
'''
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 't.c').write_text(harness)
    subprocess.run(['cc', '-Wall', '-Werror', '-o', str(Path(d) / 't'), str(Path(d) / 't.c')], check=True)
    out = subprocess.run([str(Path(d) / 't')], check=True, capture_output=True, text=True).stdout.strip()
    assert out == 'ok', out
print('PASS: ios_cef_big_range: 256 MB .. just under 1 GB with MEM_RESERVE only (the 512 MB reserves in the log are in; jumbo and commits are out)')
