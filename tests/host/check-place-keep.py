#!/usr/bin/env python3
"""[place-keep] env.MADEIRA_PLACE_PROOF_KEEP = 1 (build/ntdll-unix/virtual_ios.c); no Wine runs.

Compiles the production proof and walk (the harness of check-place-proof.py) and
runs random reservations and releases against the fake task map:
  - on: after every release the proof's gap is never below the map's real largest
    gap, so no ask that would fit is refused without a walk;
  - on: a full map with a release between any two asks walks once per 8 s, and a
    release that really opens a large gap lets the next ask in;
  - unset: the same sequence walks for every ask, as before;
and textually that unmap_area measures after its last unmap on both ways out and
the refused asks' log lines are thinned only through ios_place_quiet.
Needs python3 and a C compiler (CC, default cc).
"""
from pathlib import Path
import os
import subprocess
import tempfile

here = Path(__file__).resolve()
base = here.with_name('check-place-proof.py').read_text()
ns = {'__file__': str(here.with_name('check-place-proof.py')), '__name__': 'proof'}
exec(compile(base[:base.index('with tempfile.TemporaryDirectory()')], 'check-place-proof.py', 'exec'), ns)
harness, src = ns['harness'], ns['src']

harness = harness[:harness.index('static int fails;')].replace('map[64]', 'map[4096]') + r'''
static int fails;
#define CHECK(c) do { if (!(c)) { fprintf( stderr, "FAIL line %d: %s\n", __LINE__, #c ); fails++; } } while (0)
static uint64_t largest( void )
{
    uint64_t end = 0, best = 0;
    int i;
    for (i = 0; i < nmap; i++)
    {
        if (end && map[i].base > end && map[i].base - end > best) best = map[i].base - end;
        end = map[i].base + map[i].size;
    }
    if (CEIL - end > best) best = CEIL - end;
    return best;
}
/* what unmap_area does around its munmap */
static void release( uint64_t base, uint64_t size )
{
    unsigned long before = ios_va_release_epoch;
    int i;
    if (!ios_place_release_is_fresh( (void *)base, size )) ios_va_release_note();
    for (i = 0; i < nmap; i++)
        if (map[i].base <= base && base + size <= map[i].base + map[i].size)
        {
            uint64_t b = map[i].base, s = map[i].size;
            map_del( b );
            if (base > b) map_add( b, base - b );
            if (base + size < b + s) map_add( base + size, b + s - base - size );
            break;
        }
    ios_place_keep_proof( (void *)base, size, before );
}
#define MB (1ull << 20)
int main( int argc, char **argv )
{
    int on = argc > 1, round, i;
    unsigned long walks = 0, kept = 0;
    (void)argv;
    srand( 7 );
    /* full map: 1 MB blocks 0..3 MB apart below a 600 MB one, nothing at the top */
    {
        uint64_t a = 0x100000000ull;
        for (i = 0; i < 1500; i++) { map_add( a, MB ); a += MB + (rand() % 4) * MB; }
        map_add( a, 600 * MB ); a += 600 * MB;
        map_add( a, CEIL - a );
    }
    for (round = 0; round < 4000; round++)
    {
        unsigned long before = walk_calls;
        uint64_t real;
        i = 1 + rand() % (nmap - 3);                                 /* never the two large ones */
        if (map[i].size <= MB)
        {
            uint64_t b = map[i].base, part = map[i].size == MB && rand() % 3 ? MB : MB / 2;
            release( b, part );
            real = largest();
            if (ios_place_proof_ns && ios_place_proof_epoch == ios_va_release_epoch)
            { kept++; CHECK( ios_place_proof_gap >= real ); }
            if (rand() % 8) { map_add( b, part ); ios_place_note_new( (void *)b, part ); }
        }
        CHECK( ios_ml1027_place( 0x80000000, 3 ) == MAP_FAILED );    /* mimalloc's 2 GB */
        if (walk_calls - before > 300) walks++;
        fake_ns += 1000000;                                          /* 1 ms a round: 4 s in all */
        if (fails) return 1;
    }
    if (on) { CHECK( walks == 1 ); CHECK( kept > 3000 ); }
    else CHECK( walks > 3900 );
    /* the 600 MB block goes: 512 MB fits now, and 2 GB still does not */
    release( map[nmap - 2].base, 600 * MB );
    CHECK( ios_ml1027_place( 0x80000000, 3 ) == MAP_FAILED );
    CHECK( ios_ml1027_place( 512 * MB, 3 ) != MAP_FAILED );
    if (!fails) printf( "PASS: %s, 4000 asks on a full map with a release before each: %lu walks\n", on ? "on" : "unset", walks );
    return fails != 0;
}
'''

with tempfile.TemporaryDirectory() as tmp:
    c = Path(tmp) / 'keep.c'
    c.write_text(harness)
    exe = Path(tmp) / 'keep'
    subprocess.run([os.environ.get('CC', 'cc'), '-std=gnu11', '-O1', '-Wall', '-Werror', '-Wno-unused-function',
                    str(c), '-o', str(exe)], check=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith('MADEIRA_PLACE_PROOF')}
    for args, extra in ((['on'], {'MADEIRA_PLACE_PROOF_KEEP': '1'}), ([], {})):
        out = subprocess.run([str(exe)] + args, capture_output=True, text=True, env=dict(env, **extra))
        print(out.stdout.strip() or out.stderr.strip()[-600:])
        assert out.returncode == 0, out.stderr[-600:]

unmap = src[src.index('static void unmap_area( void *start, size_t size )\n{'):]
unmap = unmap[:unmap.index('\n}\n')]
assert unmap.count('ios_place_keep_proof( rel_start, rel_size, rel_epoch );') == 2
assert unmap.rindex('munmap( start') < unmap.rindex('ios_place_keep_proof(')
assert 'if (st && ios_place_quiet())' in src
print('PASS: unmap_area measures the gap after its last unmap, on both ways out')
