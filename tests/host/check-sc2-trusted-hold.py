#!/usr/bin/env python3
"""env.MADEIRA_SC2_TRUSTED_HOLD: layout 2 keeps [0x7300000000, +1 GB) for V8's 1 GB at a 4 GB boundary; no Wine runs.

GTA V Enhanced (221, iPhone18,2, 2026-12-21 03:57): SocialClubHelper.exe asked for 0x40000000 at hint
0x35cb00000000, "[jumbo] ml2020 ... aligned walk found nothing after 12 tries" because 241 MB lay at
0x7300000000, and the helper left with 0xE0000008. Compiles the production hold / unhold / rehold / ask
code against a fake kernel map and checks the wiring. Needs python3 and a C compiler.
"""
from pathlib import Path
import re, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()

def function(sig):
    a = src.index(sig + '\n{')
    return src[a:src.index('\n}\n', a) + 3]

route = function('static int ios_sc2_route( void *hint, SIZE_T size, ULONG type, ULONG protect, void **pick, SIZE_T *sz, NTSTATUS *st )')
assert route.index('ios_sc2_trusted_ask(') < route.index('ios_sc2_pa16_on()') < route.index('ios_sc2_unhold( k )')
init = src[src.index('    ios_sc2_boot_holds();\n'):]
assert init.index('ios_wow_session_start();') < init.index('ios_sc2_trusted_boot_hold();'), 'guest windows go first'
assert src.count('ios_sc2_trusted_boot_hold();') == 1

macros = '\n'.join(re.findall(r'#define IOS_SC2_\w+ .*', src[src.index('#define IOS_SC2_POOL_REAL'):src.index('enum { IOS_SC2_NONE')]))
decl = src[src.index('enum { IOS_SC2_NONE, IOS_SC2_E,'):src.index('static uint64_t ios_sc2_floor')]
rehold = function('static void ios_sc_rehold( int kind )')
rehold = rehold[:rehold.index('    else if (kind == IOS_SC_K_V1)')] + '}\n'
harness = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint64_t mach_vm_address_t, mach_vm_size_t; typedef int kern_return_t;
typedef int vm_region_basic_info_data_64_t_; typedef unsigned mach_msg_type_number_t; typedef int mach_port_t;
typedef struct { int protection; } vm_region_basic_info_data_64_t; typedef void *vm_region_info_t;
enum { KERN_SUCCESS, KERN_NO_SPACE = 3, VM_FLAGS_FIXED = 0, MEMORY_OBJECT_NULL = 0, PROT_NONE = 0, VM_PROT_NONE = 0,
       VM_PROT_ALL = 7, VM_INHERIT_COPY = 1, VM_REGION_BASIC_INFO_COUNT_64 = 1, VM_REGION_BASIC_INFO_64 = 9, MACH_PORT_NULL = 0 };
#define mach_task_self() 0
static uint64_t mb[64], ms[64]; static int mn;
static int mach_vm_map( int t, uint64_t *a, uint64_t s, int m, int f, int o, int off, int c, int p, int mp, int inh )
{ for (int i = 0; i < mn; i++) if (*a < mb[i] + ms[i] && mb[i] < *a + s) return KERN_NO_SPACE;
  mb[mn] = *a; ms[mn++] = s; return 0; }
static int mach_vm_deallocate( int t, uint64_t a, uint64_t s )
{ for (int i = 0; i < mn; i++) if (mb[i] == a && ms[i] == s) { mn--; mb[i] = mb[mn]; ms[i] = ms[mn]; return 0; } abort(); }
static int mach_vm_region( int t, uint64_t *a, uint64_t *s, int f, void *i, unsigned *c, int *o ) { return 1; }
static void ios_va_release_note(void) {}
#define dprintf(fd, ...) printf(__VA_ARGS__)
static int ios_sc_layout_mode;
''' + macros + '\n' + decl + function('static int ios_sc2_hold( int k )') + function('static void ios_sc2_unhold( int k )') \
  + function('static int ios_sc2_trusted_ask( uint64_t size, uint64_t hint, unsigned held )') \
  + function('static void ios_sc2_trusted_boot_hold(void)') + rehold + r'''
#define CHECK(c) do { if (!(c)) { printf( "FAIL line %d: %s\n", __LINE__, #c ); return 1; } } while (0)
#define BIT (1u << IOS_SC2_TRUSTED)
int main(void)
{
    const uint64_t GB = 1ull << 30, hint = 0x35cb00000000ull; uint64_t a = 0x7300000000ull; int k;
    ios_sc_layout_mode = 2;
    ios_sc2_trusted_boot_hold(); CHECK( !mn && !ios_sc2_held );                       /* default off */
    setenv( "MADEIRA_SC2_TRUSTED_HOLD", "0", 1 ); ios_sc2_trusted_boot_hold(); CHECK( !mn );
    setenv( "MADEIRA_SC2_TRUSTED_HOLD", "1", 1 );
    ios_sc_layout_mode = 1; ios_sc2_trusted_boot_hold(); CHECK( !mn );                /* layout 2 only */
    ios_sc_layout_mode = 2;
    CHECK( !mach_vm_map( 0, &a, 0xf158000, 0,0,0,0,0,0,0,0 ) );                       /* taken: as before */
    ios_sc2_trusted_boot_hold(); CHECK( mn == 1 && !ios_sc2_held && !ios_sc2_trusted_ask( GB, hint, ios_sc2_held ) );
    mn = 0;
    for (k = IOS_SC2_E; k <= IOS_SC2_OILPAN; k++) CHECK( ios_sc2_hold( k ) );         /* overlaps no other slot */
    a = 0x7200000000ull; CHECK( !mach_vm_map( 0, &a, 4 * GB, 0,0,0,0,0,0,0,0 ) );     /* nor the guest window */
    ios_sc2_trusted_boot_hold(); CHECK( ios_sc2_held & BIT );
    a = 0x7300000000ull; CHECK( mach_vm_map( 0, &a, 0xf158000, 0,0,0,0,0,0,0,0 ) );   /* the 241 MB block cannot land */
    CHECK( ios_sc2_trusted_ask( GB, hint, ios_sc2_held ) );
    CHECK( !ios_sc2_trusted_ask( GB, 0, ios_sc2_held ) && !ios_sc2_trusted_ask( GB, hint + 0x10000, ios_sc2_held ) );
    CHECK( !ios_sc2_trusted_ask( 5 * GB - 0x10000, hint, ios_sc2_held ) && !ios_sc2_trusted_ask( 4 * GB, hint, ios_sc2_held ) );
    ios_sc2_unhold( IOS_SC2_TRUSTED );                                                /* granted */
    CHECK( !ios_sc2_trusted_ask( GB, hint, ios_sc2_held ) );                          /* once */
    ios_sc_rehold( IOS_SC2_TRUSTED ); CHECK( ios_sc2_trusted_ask( GB, hint, ios_sc2_held ) );   /* the next helper */
    puts( "ok" ); return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 't.c').write_text(harness)
    subprocess.run(['cc', '-Wall', '-Wno-unused', '-Werror', '-o', d + '/t', d + '/t.c'], check=True)
    r = subprocess.run([d + '/t'], capture_output=True, text=True)
    assert r.returncode == 0 and r.stdout.endswith('ok\n'), r.stdout
print('PASS: trusted-range slot: off by default, layout 2 only, exact ask only, reheld for the next helper, a taken range changes nothing')
