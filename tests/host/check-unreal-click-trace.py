#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_UNREAL_CLICK_TRACE: the log names the condition that stops a click in FNaF Remake Maps.

Runs build/win32u-unix/unreal_click_trace.h on a made-up copy of the game's memory, laid out the way the program was
read under desktop Wine (Play works; without a mouse device the menu is dead), at its linked address and at another one.
"""
from pathlib import Path
import shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
msg = (root / 'build/win32u-unix/message_ios.c').read_text(errors='surrogateescape')
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uintptr_t ULONG_PTR;
#include "unreal_click_trace.h"
#define SIZE 0x04000000u
static unsigned char *mem; static unsigned bad;
static int uct_read( ULONG_PTR window, unsigned int addr, void *out, unsigned int size )
{
    if (addr < 0x10000 || addr > SIZE - size) { bad++; return 0; }
    memcpy( out, (char *)window + addr, size ); return 1;
}
static unsigned base;
static void put( unsigned a, unsigned v ) { memcpy( mem + a, &v, 4 ); }
static void glob( unsigned va, unsigned v ) { put( va - 0x400000 + base, v ); }
enum { APP = 0x3000000, SLATE = 0x3001000, ENGINE = 0x3002000, CLIENT = 0x3003000, VIEW = 0x3004000, GAME = 0x3005000,
       LIST = 0x3006000, PLAYER = 0x3007000, PC = 0x3008000, ELEMS = 0x3009000, PATH = 0x300a000, REF = 0x300b000,
       WIDGET = 0x300c000, CHUNKS = 0x300d000, ITEMS = 0x300e000, OBJ = 0x3010000 };
static void good( unsigned at )
{
    memset( mem, 0, SIZE ); base = at;
    put( base + 0x3c, 0x118 ); put( base + 0x118, 0x4550 ); put( base + 0x120, 0x5ca05b49 );
    put( base + 0x168, 0x025ae000 ); put( base + 0x170, 0x024201c3 );
    glob( 0x0270cdac, APP ); glob( 0x0271358c, SLATE ); glob( 0x027b5198, ENGINE );
    put( APP + 0x58, 0x0100 );                                       /* attached, not raw */
    put( SLATE + 0x1f8, ELEMS ); put( SLATE + 0x1fc, 2 ); put( SLATE + 0x204, 2 ); put( SLATE + 0x128, 2 );
    put( ELEMS + 0x24, 0 ); put( ELEMS + 0x28, 10 ); put( ELEMS + 0x2c, PATH ); put( ELEMS + 0x30, 5 );
    put( PATH + 32, WIDGET ); put( PATH + 36, REF ); put( REF + 4, 3 ); put( WIDGET, 0x01f75580 - 0x400000 + base );
    put( ENGINE + 0x564, CLIENT ); put( CLIENT + 0x6c, VIEW ); put( VIEW + 0x13c, 106 ); put( VIEW + 0x140, 176 );
    put( VIEW + 0x198, WIDGET ); put( CLIENT + 0x58, GAME ); put( GAME + 0x24, LIST ); put( GAME + 0x28, 1 );
    put( LIST, PLAYER ); put( PLAYER + 0x20, PC ); put( PC + 0x2d0, PLAYER ); put( PC + 0x400, 0x5500002f );
    put( PC + 0x40c, 1 ); put( PC + 0x420, 0x10002 ); put( PC + 0x424, 77 );
    glob( 0x0270b214, 0x20000 ); glob( 0x0270b208, CHUNKS ); put( CHUNKS + 4, ITEMS );
    put( ITEMS + 0x20, OBJ ); put( ITEMS + 0x2c, 77 ); put( OBJ, 0x0222a100 - 0x400000 + base );
}
static void show( const char *name )
{
    struct uct_state s;
    if (!uct_is_program( (ULONG_PTR)mem, base )) { printf( "%s: not the program\n", name ); return; }
    uct_sample( (ULONG_PTR)mem, base, &s );
    printf( "%s: mouse=%u raw=%u at=(%d,%d) widgets=%u top=%x flags=%x keys=%u kind=%x | %s\n", name, s.attached, s.raw,
            s.x, s.y, s.path, s.last_vtable, s.flags, s.keys, s.hover_vtable, s.gate );
}
int main(void)
{
    struct uct_state a, b;
    unsigned at;
    mem = malloc( SIZE );
    for (at = 0x400000; at <= 0x600000; at += 0x200000) { good( at ); show( "good" ); }
    good( 0x400000 ); put( APP + 0x58, 0 ); put( PC + 0x420, -1 ); put( PC + 0x424, 0 ); show( "no mouse" );
    good( 0x400000 ); put( VIEW + 0x13c, -1 ); show( "no position" );
    good( 0x400000 ); put( PC + 0x424, 0 ); show( "no object" );
    good( 0x400000 ); put( ITEMS + 0x2c, 78 ); show( "old object" );
    good( 0x400000 ); put( ITEMS + 0x24, 0x20000000 ); show( "dying object" );
    good( 0x400000 ); put( PC + 0x424, 0 ); put( ELEMS + 0x30, 0 ); show( "no hover" );
    good( 0x400000 ); put( PC + 0x424, 0 ); put( REF + 4, 0 ); show( "widget gone" );
    good( 0x400000 ); put( PC + 0x424, 0 ); put( VIEW + 0x198, WIDGET + 0x100 ); show( "other widget" );
    good( 0x400000 ); put( PC + 0x400, 0x27 ); put( PC + 0x424, 0 ); show( "no mouse-over" );
    good( 0x400000 ); put( PC + 0x400, 0x2d ); show( "clicks off" );
    good( 0x400000 ); put( PC + 0x40c, 0 ); show( "no keys" );
    good( 0x400000 ); put( PC + 0x2d0, 0 ); show( "loading" );
    good( 0x400000 ); put( 0x400120, 1 ); show( "other program" );
    good( 0x400000 ); uct_sample( (ULONG_PTR)mem, base, &a ); put( VIEW + 0x13c, 9 ); uct_sample( (ULONG_PTR)mem, base, &b );
    printf( "moved: same=%d\n", uct_same( &a, &b ) );
    put( APP + 0x58, 0x0101 ); uct_sample( (ULONG_PTR)mem, base, &b ); printf( "raw: same=%d\n", uct_same( &a, &b ) );
    /* every pointer wrong in turn: no crash, a gate is always named */
    { static const unsigned at[] = { SLATE + 0x1f8, SLATE + 0x1fc, SLATE + 0x214, ELEMS + 0x2c, ELEMS + 0x30, PATH + 32, PATH + 36, ENGINE + 0x564,
        CLIENT + 0x6c, CLIENT + 0x58, GAME + 0x24, LIST, PLAYER + 0x20, PC + 0x420, CHUNKS + 4, ITEMS + 0x20 };
      unsigned i, ok = 0; for (i = 0; i < sizeof(at) / sizeof(*at); i++) { good( 0x400000 ); put( at[i], 0xfffffff0 ); uct_sample( (ULONG_PTR)mem, base, &a ); ok += a.gate != 0; }
      printf( "wild: %u of %u\n", ok, i ); }
    return 0;
}
'''
none = 'nothing under the pointer: '
want = '''good: mouse=1 raw=0 at=(106,176) widgets=5 top=1f75580 flags=2f keys=1 kind=222a100 | none (a click counts now)
good: mouse=1 raw=0 at=(106,176) widgets=5 top=1f75580 flags=2f keys=1 kind=222a100 | none (a click counts now)
no mouse: mouse=0 raw=0 at=(106,176) widgets=5 top=1f75580 flags=2f keys=1 kind=0 | the game thinks no mouse is attached
no position: mouse=1 raw=0 at=(-1,176) widgets=5 top=1f75580 flags=2f keys=1 kind=222a100 | the game has no pointer position
'''
P = "mouse=1 raw=0 at=(106,176) widgets=5 top=1f75580 flags=2f keys=1 kind=0 | " + none
want += ''.join(f"{n}: {P}the game's picture is hovered, its look-up found no object\n" for n in ('no object', 'old object', 'dying object'))
want += f'''no hover: {P.replace('widgets=5 top=1f75580', 'widgets=0 top=0')}no widget is hovered
widget gone: {P.replace('top=1f75580', 'top=0')}no widget is hovered
other widget: {P}another widget is over the game
no mouse-over: mouse=1 raw=0 at=(106,176) widgets=5 top=1f75580 flags=27 keys=1 kind=0 | none (it looks up the object at the click)
clicks off: mouse=1 raw=0 at=(106,176) widgets=5 top=1f75580 flags=2d keys=1 kind=222a100 | the menu has click events off
no keys: mouse=1 raw=0 at=(106,176) widgets=5 top=1f75580 flags=2f keys=0 kind=222a100 | no button counts as a click
loading: mouse=1 raw=0 at=(106,176) widgets=5 top=1f75580 flags=0 keys=0 kind=0 | no player controller
other program: not the program
moved: same=1
raw: same=0
wild: 16 of 16
'''
cc = shutil.which('cc') or shutil.which('gcc') or shutil.which('clang')
if not cc: sys.exit('SKIP: no C compiler')
bad = []
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 't.c').write_text(code)
    subprocess.run([cc, '-O1', '-Wall', '-Wno-unused', '-I', str(root / 'build/win32u-unix'), '-o', d + '/t', d + '/t.c'], check=True)
    got = subprocess.run([d + '/t'], capture_output=True, text=True, check=True).stdout
for w, g in zip(want.splitlines(), got.splitlines() + [''] * 40):
    if w != g: bad.append(f'want {w}\n     got  {g}')
if len(want.splitlines()) != len(got.splitlines()): bad.append('number of lines')
for text, n in (('ios_unreal_click_trace( NULL );', 1), ('if (remove) ios_unreal_click_trace( msg );', 1),
                ('on = e && e[0] == \'1\';\n    }\n    if (!on ||', 1)):
    if msg.count(text) != n: bad.append(f'message_ios.c: {text!r} {msg.count(text)} times')
print('\n'.join('FAIL ' + b for b in bad) or 'PASS: the log names the condition that stops a click, in this program only')
sys.exit(bool(bad))
