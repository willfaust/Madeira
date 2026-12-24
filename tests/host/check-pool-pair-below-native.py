#!/usr/bin/env python3
"""pool-pair-below native side: ios_jit_rx_in_pool (virtual_ios.c) is the range test minus the hole(s); the sites the
laptop review named use it. Compiles the production helper + IOS_POOL_IN_HOLE with a mock; textual checks on the sites.
Run from a tree that has build/ntdll-unix and FEX (0.2.180 layout, patch applied). Needs python3 and a C compiler."""
import subprocess, sys, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[2]
v = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
sig = (root / 'build/ntdll-unix/signal_arm64_ios.c').read_text()
srv = (root / 'build/ntdll-unix/server_ios.c').read_text()
fex = (root / 'FEX/FEXCore/Source/Utils/ArchHelpers/Arm64.cpp').read_text()
mac = v[v.index('#define IOS_POOL_IN_HOLE(o)'):]
mac = mac[:mac.index('\n\n')]
fn = v[v.index('int ios_jit_rx_in_pool( uintptr_t a )'):]
fn = fn[:fn.index('\nunsigned long long ios_last_footprint_mb')]
prog = '''#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
static size_t ios_jit_hole_off, ios_jit_hole_end, ios_jit_hole2_off, ios_jit_hole2_end;
void *ios_jit_rx_base_global; size_t ios_jit_pool_size_global;
''' + mac + '\n' + fn + '''
int main(void) {
    ios_jit_rx_base_global = (void *)0x129400000ul; ios_jit_pool_size_global = 0x56800000ul;   /* 1384MB span */
    uintptr_t rx = 0x129400000ul;
    /* no hole: exactly the old test */
    if (!ios_jit_rx_in_pool(rx) || !ios_jit_rx_in_pool(rx + 0x567fffffUL) || ios_jit_rx_in_pool(rx - 1) || ios_jit_rx_in_pool(rx + 0x56800000UL)) return 1;
    /* hole [364MB, 364MB+738MB): the exe window at 0x140000000 is inside it */
    ios_jit_hole_off = 364ul << 20; ios_jit_hole_end = (364ul + 738ul) << 20;
    if (ios_jit_rx_in_pool(0x140000000ul)) return 2;
    if (ios_jit_rx_in_pool(0x164000000ul)) return 3;
    if (!ios_jit_rx_in_pool(rx + (100ul << 20))) return 4;
    if (!ios_jit_rx_in_pool(rx + ios_jit_hole_end) || !ios_jit_rx_in_pool(rx + ios_jit_pool_size_global - 1)) return 5;
    if (ios_jit_rx_in_pool(rx + ios_jit_hole_off) || !ios_jit_rx_in_pool(rx + ios_jit_hole_off - 1)) return 6;
    /* pool-mid hole 2 */
    ios_jit_hole_end = (364ul + 500ul) << 20; ios_jit_hole2_off = (364ul + 621ul) << 20; ios_jit_hole2_end = (364ul + 738ul) << 20;
    if (ios_jit_rx_in_pool(rx + ios_jit_hole2_off) || !ios_jit_rx_in_pool(rx + ios_jit_hole_end + 1)) return 7;
    puts("ok"); return 0;
}
'''
with tempfile.TemporaryDirectory() as t:
    c = Path(t) / 'p.c'; c.write_text(prog); exe = Path(t) / 'p'
    r = subprocess.run(['cc', '-O1', '-g', '-fsanitize=address,undefined', '-o', str(exe), str(c)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    r = subprocess.run([str(exe)], capture_output=True, text=True)
    assert r.returncode == 0 and 'ok' in r.stdout, (r.returncode, r.stdout, r.stderr)
print('PASS: ios_jit_rx_in_pool = the old range test without a hole; the exe window and the hole edges are not pool with one')
assert sig.count('ios_jit_rx_in_pool(') >= 8, sig.count('ios_jit_rx_in_pool(')
for old in ['(addr >= rx && addr - rx < size) || ios_jit_low_contains( addr )', '(rx && addr >= rx && addr - rx < ios_jit_pool_size_global) || ios_jit_low_contains( addr )',
            'fault_addr >= rx && fault_addr < rx + sz)) || in_low']:
    assert old not in sig, old
assert 'ios_jit_rx_in_pool( addr )' in srv and 'addr >= rx && addr - rx < size)\n    {' not in srv
assert 'WINE_IOS_JIT_HOLE2' in fex and '|| InHole)' in fex
print('PASS: ios_write_alias, ios_alias_write_is_trapped, the store emulator, exec-fault branches, server reply alias and FEX atomic alias test the hole')
