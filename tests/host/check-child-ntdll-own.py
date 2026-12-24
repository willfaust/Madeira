#!/usr/bin/env python3
"""A starting process always ends up on its own ntdll copy (child-ntdll-own); no Wine runs.

OMORI, 0.2.225 on iPhone12,1: start.exe ran on the first process's ntdll copy, read PEB.Ldr as NULL there and died
holding that process's loader lock. Compiles from build/ntdll-unix/virtual_ios.c the lock helpers, the slot block of
ios_jit_add_mapping and the slot block of ios_jit_copy_module_for_child, and from loader_ios.c the check after the copy:
  - with the switch on, image loads and starting processes that register at the same time never lose an entry;
  - the check copies again when the entry is missing, gives up after three more copies, and only logs with the switch off.
Needs python3 and a C compiler.
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
native = (root / 'build/ntdll-unix/virtual_ios.c').read_text(errors='surrogateescape')
loader = (root / 'build/ntdll-unix/loader_ios.c').read_text(errors='surrogateescape')


def cut(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i)] + end


helpers = cut(native, 'static pthread_mutex_t ios_jit_map_slot_lock', 'pthread_mutex_unlock( &ios_jit_map_slot_lock );\n}\n')
struct = cut(native, 'struct ios_jit_mapping {', '\n};\n')
present = cut(native, 'int ios_jit_child_copy_present(', '\n}\n')
add = cut(native, '        int slot = -1;\n        unsigned char is_fex = ios_image_is_fex( pe_base, size );',
          '        ios_jit_map_slot_leave( locked );\n        if (is_fex)')[:-len('        if (is_fex)')]
child = cut(native, '        int slot = -1, si;\n        unsigned char is_fex', '        ios_jit_map_slot_leave( locked );\n')
check = cut(loader, '            if (!copy_failed)\n            {\n                extern int ios_jit_child_copy_present', '\n            }\n')

code = r'''
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#define IOS_JIT_MAX_MAPPINGS 2048
#define IOS_JIT_MAX_CODE_RANGES 96
''' + struct + r'''
static struct ios_jit_mapping ios_jit_mappings[IOS_JIT_MAX_MAPPINGS];
static int ios_jit_mapping_count;
static unsigned char ios_image_is_fex( const void *b, size_t s ) { (void)b; (void)s; return 0; }
static void *ios_jit_current_peb(void) { return (void *)1; }
''' + helpers + r'''
static struct ios_jit_mapping parent;
static void add( void *pe_base, void *jit_base, size_t size )
{
    int i;
''' + add + r'''
}
static void child( void *child_peb, char *rx_dest )
{
    struct ios_jit_mapping *m = &parent;
    uint64_t pe_image_base = 0; intptr_t child_delta = 0;
''' + child + r'''
}
''' + present + r'''
#define ROUNDS 3000
static pthread_barrier_t bar;
static void *loads( void *arg )
{
    int r; (void)arg;
    for (r = 0; r < ROUNDS; r++)
    {
        pthread_barrier_wait( &bar );
        add( (void *)(uintptr_t)(0x10000000 + r * 0x1000), (void *)0x5000, 0x1000 );
        pthread_barrier_wait( &bar );
    }
    return NULL;
}
static int race(void)
{
    pthread_t t; int r, i, lost = 0;
    pthread_barrier_init( &bar, NULL, 2 );
    pthread_create( &t, NULL, loads, NULL );
    for (r = 0; r < ROUNDS; r++)
    {
        void *peb = (void *)(uintptr_t)(0x900000 + r * 0x4000); int img = 0;
        /* one tombstone, as after a process exit: both sides want it */
        memset( ios_jit_mappings, 0, sizeof(ios_jit_mappings[0]) * 8 );
        for (i = 0; i < 4; i++) if (i != 2) { ios_jit_mappings[i].pe_base = (void *)(uintptr_t)(0x1000 * (i + 1)); ios_jit_mappings[i].size = 0x1000; }
        ios_jit_mapping_count = 4;
        pthread_barrier_wait( &bar );
        child( peb, (char *)0x7000 );
        pthread_barrier_wait( &bar );
        for (i = 0; i < ios_jit_mapping_count; i++)
            if (ios_jit_mappings[i].pe_base == (void *)(uintptr_t)(0x10000000 + r * 0x1000) && !ios_jit_mappings[i].owner_peb
                && ios_jit_mappings[i].jit_base == (void *)0x5000) img = 1;
        if (!img || !ios_jit_child_copy_present( (void *)0x70000100, peb )) lost++;
    }
    pthread_join( t, NULL );
    return lost;
}
static int copies, appear_at;
static void *pLdrInitializeThunk = (void *)0x70000100;
int ios_jit_copy_module_for_child( void *a, void *peb ) { (void)a; if (++copies == appear_at) child( peb, (char *)0x7000 ); return 0; }
static int after_copy( void *child_peb )
{
    int copy_failed = 0;
''' + check + r'''
    return copy_failed;
}
static void reset( int at ) { memset( ios_jit_mappings, 0, sizeof(ios_jit_mappings) ); ios_jit_mapping_count = 0; copies = 0; appear_at = at; }
int main(void)
{
    int off, on, bad = 0;
    parent.pe_base = (void *)0x70000000; parent.size = 0x110000;
    unsetenv( "MADEIRA_CHILD_NTDLL_OWN" ); off = race();
    setenv( "MADEIRA_CHILD_NTDLL_OWN", "1", 1 ); on = race();
    printf( "lost entries in %d rounds: off %d, on %d\n", ROUNDS, off, on );
    if (on) bad = 1;
#define EXPECT(c) do { if (!(c)) { printf( "FAIL %s\n", #c ); bad = 1; } } while (0)
    reset( 1 ); child( (void *)0x42, (char *)0x7000 ); EXPECT( after_copy( (void *)0x42 ) == 0 && copies == 0 );
    reset( 2 ); EXPECT( after_copy( (void *)0x42 ) == 0 && copies == 2 );
    reset( 99 ); EXPECT( after_copy( (void *)0x42 ) == 1 && copies == 3 );
    setenv( "MADEIRA_CHILD_NTDLL_OWN", "0", 1 );
    reset( 1 ); EXPECT( after_copy( (void *)0x42 ) == 0 && copies == 0 );
    return bad;
}
'''
with tempfile.TemporaryDirectory() as tmp:
    src, exe = os.path.join(tmp, 't.c'), os.path.join(tmp, 't')
    Path(src).write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC', 'cc'), '-O1', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function', '-pthread', '-o', exe, src], check=True)
    subprocess.run([exe], check=True, timeout=120)
print('PASS check-child-ntdll-own')
