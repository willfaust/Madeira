#!/usr/bin/env python3
"""ow2-screen: Overwatch gets a 16:9 screen of at least 720 lines and no Direct3D 12 (env.MADEIRA_WIDE_MONITOR = 720 and
env.MADEIRA_DLL_OFF = Overwatch.exe:d3d12), in its own, Battle.net's and the installer's lists only. The name match of
loadorder.c is compiled and run."""
import pathlib, re, shutil, subprocess, sys, tempfile

root = pathlib.Path(__file__).resolve().parents[2]
lists = (root / 'app/Madeira/GameRecommendations.swift').read_text(encoding='utf-8')
c = (root / 'wine/dlls/ntdll/unix/loadorder.c').read_text(encoding='utf-8')
display = (root / 'app/Madeira/GuestDisplay.swift').read_text(encoding='utf-8')
LINES = ('env.MADEIRA_WIDE_MONITOR = 720', 'env.MADEIRA_DLL_OFF = Overwatch.exe:d3d12')

have = [m[1] for m in re.finditer(r'id: "([^"]+)", title: "[^"]*", version: \d+,\s*config: """(.*?)"""', lists, re.S) if all(l in m[2] for l in LINES)]
assert sorted(have) == ['battle-net', 'battle-net-setup', 'overwatch-2'], have
assert all(lists.count(l + '\n') == 3 for l in LINES), 'another list has the lines too'
print('PASS: only Overwatch, Battle.net and its installer (version 4) have both lines')
for ident in have:
    body = re.search(r'id: "%s", title: "[^"]*", version: (?!1,)\d+,\s*config: """(.*?)"""' % ident, lists, re.S)[1]
    assert 'env.MADEIRA_POOL_B_HOLD_NEXT = 1' in body, ident
print('PASS: all three keep room for the split pool from the next start of Madeira')

# The size rule, on the sizes GuestDisplay.swift lists.
sizes = [tuple(map(int, p)) for p in re.findall(r'\((\d+), (\d+)\)', re.search(r'static let widescreen = (.*)', display)[1])]
rule = re.search(r'guard p.count == 2, p\[0\] > 0, p\[1\] > 0, p\[0\] \* 900 < p\[1\] \* 1584 else \{ return value \}', display)
assert rule and 'widescreen.filter { $0.1 >= minLines }.min { abs($0.0 * $0.1 - pixels) < abs($1.0 * $1.1 - pixels) }!' in display
def size(w, h, lines):
    return (w, h) if w * 900 >= h * 1584 else min((s for s in sizes if s[1] >= lines), key=lambda s: abs(s[0] * s[1] - w * h))
assert size(944, 656, 0) == (960, 540) and size(944, 656, 720) == size(1152, 800, 720) == (1280, 720)
assert size(1408, 648, 720) == (1408, 648) and size(1920, 1080, 720) == (1920, 1080), "an iPhone's default and a 16:9 size stay"
print('PASS: 944x656 and 1152x800 start as 1280x720; wide sizes are unchanged')

fn = re.search(r'static BOOL dll_off_for_program\(.*?\n}\n', c, re.S)[0]
use = c[c.index('enum loadorder get_load_order('):]
assert use.index('getenv( "MADEIRA_DLL_OFF" )') < use.index('/* first explicit module name */') and 'ret = LO_DISABLED;' in use
cc = shutil.which('cc') or shutil.which('clang')
if not cc: sys.exit('no C compiler')
prog = '''#include <stdio.h>
typedef unsigned short WCHAR; typedef int BOOL;
#define TRUE 1
#define FALSE 0
''' + fn + '''
static int t( const char *list, const char *path, const char *dll ) {
    WCHAR p[128], d[64]; unsigned n = 0, i = 0;
    for (; path[n]; n++) p[n] = path[n];
    for (; dll[i]; i++) d[i] = dll[i];
    d[i] = 0;
    return dll_off_for_program( list, p, n, d ); }
int main(void) {
    const char *l = "Overwatch.exe:d3d12", *ow = "C:\\\\Program Files (x86)\\\\Overwatch\\\\_retail_\\\\Overwatch.exe";
    int bad = 0;
#define T(x) if (!(x)) { bad = 1; printf( "FAIL %s\\n", #x ); }
    T( t( l, ow, "d3d12" ) ) T( t( l, ow, "D3D12" ) ) T( t( "a.exe:b; Overwatch.exe:d3d12;c.exe:d", ow, "d3d12" ) )
    T( !t( l, ow, "d3d12core" ) ) T( !t( l, ow, "d3d1" ) ) T( !t( l, ow, "d3d11" ) )
    T( !t( l, "C:\\\\x\\\\Battle.net.exe", "d3d12" ) ) T( !t( l, "C:\\\\x\\\\MyOverwatch.exe", "d3d12" ) ) T( !t( l, "C:\\\\x\\\\Overwatch.exe2", "d3d12" ) )
    T( !t( "", ow, "d3d12" ) ) T( !t( "Overwatch.exe", ow, "d3d12" ) ) T( !t( "Overwatch.exe:", ow, "d3d12" ) ) T( !t( l, "", "d3d12" ) ) T( !t( l, "C:\\\\", "d3d12" ) )
    return bad; }
'''
with tempfile.TemporaryDirectory() as d:
    src = pathlib.Path(d, 't.c'); src.write_text(prog, encoding='utf-8')
    subprocess.run([cc, '-Wall', '-Werror', '-fsanitize=address,undefined', str(src), '-o', d + '/t'], check=True)
    subprocess.run([d + '/t'], check=True)
print('PASS: MADEIRA_DLL_OFF names one DLL of one program, no partial names, off when empty')
