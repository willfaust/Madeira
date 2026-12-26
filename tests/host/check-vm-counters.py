#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_VM_COUNTERS: a game asking how much memory it uses gets the footprint, not the reserved addresses.

Runs fill_vm_counters of build/ntdll-unix/process_ios.c, cut out of the source, on a made-up Mach task that has
reserved 480 GB and uses 2 GB, then 1 GB.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
text = (root / 'build/ntdll-unix/process_ios.c').read_text(errors='surrogateescape')
start = text.index('void fill_vm_counters(')
part = text[start:text.index('#elif defined(linux)', start)]
code = '''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned long long ULONG64, mach_vm_size_t;
typedef struct { ULONG64 PeakVirtualSize, VirtualSize, PeakWorkingSetSize, WorkingSetSize, PagefileUsage, PeakPagefileUsage; } VM_COUNTERS_EX;
#define max(a,b) ((a) > (b) ? (a) : (b))
#define KERN_SUCCESS 0
#define MACH_TASK_BASIC_INFO 20
#define TASK_VM_INFO 22
typedef unsigned mach_msg_type_number_t; typedef int *task_info_t;
struct mach_task_basic_info { mach_vm_size_t virtual_size, resident_size, resident_size_max; };
typedef struct { mach_vm_size_t phys_footprint; } task_vm_info_data_t;
#define MACH_TASK_BASIC_INFO_COUNT 6
#define TASK_VM_INFO_COUNT 2
static int mach_task_self(void) { return 0; }
static ULONG64 mb = 1 << 20, footprint;
static int refuse;
static int task_info( int task, int flavor, task_info_t out, mach_msg_type_number_t *count )
{
    if (flavor == TASK_VM_INFO) { if (refuse) return 5; ((task_vm_info_data_t *)out)->phys_footprint = footprint; return 0; }
    *(struct mach_task_basic_info *)out = (struct mach_task_basic_info){ 480000 * mb, 1500 * mb, 1800 * mb };
    return 0;
}
''' + part + '''
static void show(void)
{
    VM_COUNTERS_EX c = {0};
    fill_vm_counters( &c, -1 );
    printf( "%llu %llu %llu %llu %llu\\n", c.PagefileUsage / mb, c.PeakPagefileUsage / mb, c.VirtualSize / mb, c.PeakVirtualSize / mb, c.WorkingSetSize / mb );
}
int main(void) { footprint = 2000 * mb; show(); footprint = 1000 * mb; show(); refuse = 1; show(); return 0; }
'''
cc = shutil.which('clang') or shutil.which('cc')
with tempfile.TemporaryDirectory() as d:
    Path(d, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([cc, '-Wall', '-Werror=implicit-function-declaration', '-o', d + '/t', d + '/t.c'], check=True)
    def run(switch):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_VM_COUNTERS'}
        if switch: env['MADEIRA_VM_COUNTERS'] = switch
        return subprocess.run([d + '/t'], env=env, capture_output=True, text=True, check=True).stdout.splitlines()
    old = '480000 0 481500 0 1500'
    assert run(None) == ['2000 2000 3500 3800 1500', '1000 2000 2500 3800 1500', old], run(None)
    assert run('0') == [old] * 3, run('0')
print('PASS: the footprint and its highest value are reported; 0 and a refused query give the old numbers')
