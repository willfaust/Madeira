#!/usr/bin/env python3
"""x64-image-auto-run: a pure-x64 image that fits the pool's free total but no single free run gets no copy.

Persona 5 Royal, build 233: a 320 + 288 MB pool, 399 MB free, P5R.exe 385 MB, bump 0xcc98000:
"[jit-pool] EXHAUSTED (image 0x140000000+0x18133000): want=0x18138000 bump=0xcc98000/0x2695c000
tail_resv=0x1004000 freelist=0", c0000017. The rule in ios_x64_image_auto_nocopy only
compared the image with the free total. Compiles the real functions and runs them on the logged numbers.
Needs python3 and a C compiler."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
native = (root / 'build/ntdll-unix/virtual_ios.c').read_text()


def function(signature):
    start = native.index(signature)
    return native[start:native.index('\n}', start) + 2] + '\n'


prog = r'''
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
static const char *fake_run, *fake_auto;
static const char *getenv( const char *n )
{ return !strcmp( n, "MADEIRA_X64_IMAGE_AUTO_RUN" ) ? fake_run : !strcmp( n, "MADEIRA_X64_IMAGE_NOCOPY_AUTO" ) ? fake_auto : 0; }
#define IOS_POOL_BIG_MIN (64u * 1024 * 1024)
#define dprintf(fd, ...) printf(__VA_ARGS__)
static pthread_mutex_t ios_pool_lock = PTHREAD_MUTEX_INITIALIZER;
static size_t ios_jit_hole_off_eff, ios_jit_hole_end_eff, ios_jit_hole2_off, ios_jit_hole2_end;
static size_t ios_pool_big_size, jit_pool_offset, ios_jit_tail_reserved;
static int ios_pool_big_taken, ios_pool_free_count;
static struct { size_t off, size; } ios_pool_freelist[8];
size_t ios_jit_pool_size_global;
static size_t ios_pool_child_limit( size_t l ) { return l > 0x800000 ? l - 0x800000 : 1; }
''' + function('static size_t ios_pool_hole_head_place(') + function('static size_t ios_pool_holes_head_place(') + \
    native[native.index('#define IOS_X64_IMAGE_RUN_SLACK'):].split('\n', 1)[0] + '\n' + \
    function('static int ios_x64_image_no_run(') + function('static int ios_x64_image_auto_run_enabled(') + \
    function('static int ios_x64_image_auto_nocopy(') + r'''
/* the allocator's own test for a head allocation */
static int copy_fits( size_t want )
{
    size_t c = ios_pool_holes_head_place( jit_pool_offset, want, ios_jit_hole_off_eff, ios_jit_hole_end_eff,
                                          ios_jit_hole2_off, ios_jit_hole2_end );
    return c + want <= ios_pool_child_limit( ios_jit_pool_size_global - ios_jit_tail_reserved );
}
static int bad;
#define T(what, got, want) do { int g = (got); if (g != (want)) { printf("FAIL %s: %d\n", what, g); bad = 1; } } while (0)
int main( int argc, char **argv )
{
    const size_t p5r = 0x18133000;
    int on = argc >= 2 && !strcmp( argv[1], "1" ), i, compared = 0, refused = 0;   /* 235: off unless 1 */
    if (argc >= 2) fake_run = argv[1];
    /* the logged pool */
    ios_jit_pool_size_global = 0x2695c000; jit_pool_offset = 0xcc98000; ios_jit_tail_reserved = 0x1004000;
    ios_jit_hole_off_eff = 0x14000000; ios_jit_hole_end_eff = 0x1495c000;
    T( "the logged copy fails", copy_fits( 0x18138000 ), 0 );
    T( "Persona 5 Royal", ios_x64_image_auto_nocopy( p5r ), on );
    if (!on) return bad;
    T( "an image under 64 MB is left alone", ios_x64_image_auto_nocopy( 0x3f00000 ), 0 );
    T( "a 200 MB image fits above the hole", ios_x64_image_auto_nocopy( 0xc800000 ), 0 );
    T( "larger than everything free", ios_x64_image_auto_nocopy( 0x20000000 ), 1 );
    /* a freed range or the big slot that holds it keeps the copy */
    ios_pool_free_count = 1; ios_pool_freelist[0].size = p5r + 0x10000;
    T( "a freed range holds it", ios_x64_image_auto_nocopy( p5r ), 0 );
    ios_pool_freelist[0].size = 0x100000;
    ios_pool_big_size = 0x19000000;
    T( "the big slot holds it", ios_x64_image_auto_nocopy( p5r ), 0 );
    ios_pool_big_taken = 1;
    T( "the big slot is taken", ios_x64_image_auto_nocopy( p5r ), 1 );
    /* one 896 MB run: nothing changes */
    ios_pool_big_size = 0; ios_pool_free_count = 0;
    ios_jit_hole_off_eff = ios_jit_hole_end_eff = 0; ios_jit_pool_size_global = 0x38000000;
    T( "an unsplit pool with room", ios_x64_image_auto_nocopy( p5r ), 0 );
    /* never "no copy" while the allocator could still place the copy (outside the slack), over many layouts */
    for (i = 0; i < 200000; i++)
    {
        size_t img = 0x4000000 + (size_t)(i * 7919u % 9000) * 0xd000, want = ((img + 0x3fff) & ~(size_t)0x3fff);
        ios_jit_pool_size_global = 0x14000000 + (size_t)(i * 31u % 97) * 0x800000;
        jit_pool_offset = (size_t)(i * 131u % 89) * 0x400000;
        ios_jit_hole_off_eff = 0x8000000 + (size_t)(i % 13) * 0x1000000;
        ios_jit_hole_end_eff = ios_jit_hole_off_eff + (size_t)(i % 7) * 0x400000;
        if (jit_pool_offset > ios_jit_hole_off_eff && jit_pool_offset < ios_jit_hole_end_eff) continue;
        if (jit_pool_offset + ios_jit_tail_reserved >= ios_jit_pool_size_global) continue;
        if (img > ios_jit_pool_size_global - jit_pool_offset - ios_jit_tail_reserved) continue;   /* the 233 rule */
        {
            int fits = copy_fits( want + IOS_X64_IMAGE_RUN_SLACK );
            if (!compared++ && !freopen( "/dev/null", "w", stdout )) return 1;   /* one log line per refusal */
            refused += !fits;
            if (ios_x64_image_auto_nocopy( img ) != !fits) { fprintf( stderr, "FAIL layout %d\n", i ); return 1; }
        }
    }
    fprintf( stderr, "%d layouts, %d without a run\n", compared, refused );
    return bad || compared < 10000 || refused < 1000;
}
'''
with tempfile.TemporaryDirectory() as d:
    src, exe = Path(d) / 't.c', Path(d) / 't'
    src.write_text(prog)
    subprocess.run(['cc', '-std=gnu11', '-O1', '-Wall', '-Wextra', '-Werror', '-fsanitize=undefined', '-pthread',
                    '-o', str(exe), str(src)], check=True)
    for args in (['1'], ['0'], []):
        r = subprocess.run([str(exe), *args], capture_output=True, text=True)
        assert r.returncode == 0, (args, r.stdout[-2000:], r.stderr)
        print('PASS:', 'MADEIRA_X64_IMAGE_AUTO_RUN unset (off from 235) keeps the 233 rule' if not args else 'MADEIRA_X64_IMAGE_AUTO_RUN = 0 keeps the 233 rule' if args == ['0'] else
              'no copy exactly when no free run, freed range or big slot holds the image: ' + r.stderr.strip())

auto = function('static int ios_x64_image_auto_nocopy(')
assert 'ios_x64_image_auto_run_enabled() && ios_x64_image_no_run( image_size, pool - tail )' in auto
gen = (root / 'build/tools/gen-config-catalog.py').read_text()
assert '"env.MADEIRA_X64_IMAGE_AUTO_RUN"' in gen, 'catalog row'
print('PASS: x64-image-auto-run')
