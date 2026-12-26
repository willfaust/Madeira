#!/usr/bin/env python3
"""dotnet-room: the two .NET lines are set by the map's end, a game's own line wins, ours are taken back at the next start."""
import subprocess, tempfile
from pathlib import Path
s = (Path(__file__).resolve().parents[2] / 'app/Madeira/WineProcessBridge.m').read_text()
i = s.index('static void madeira_dotnet_room(void)\n')
fn = s[i:s.index('\n}\n', i) + 3]
assert s.index('madeira_dotnet_room();', i) > s.index('[madeira-env] game %s=%s'), 'after the game lines'
C = '''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdbool.h>
#undef NDEBUG
#include <assert.h>
static uint64_t top;
static bool jit_task_map_range(uint64_t *l, uint64_t *h) { *l = 0x100000000ull; *h = top; return top != 0; }
''' + fn + '''
#define R "DOTNET_GCRegionRange"
#define X "DOTNET_EnableWriteXorExecute"
static int is(const char *n, const char *v) { const char *e = getenv(n); return v ? e && !strcmp(e, v) : !e; }
int main(void) {
    top = 0x8000000000ull; madeira_dotnet_room(); assert(is(R, "400000000") && is(X, "0"));
    top = 0xfc0000000ull; madeira_dotnet_room(); assert(is(R, "80000000") && is(X, "0"));
    top = 0x7180000000ull; madeira_dotnet_room(); assert(is(R, "40000000"));
    top = 0x458000000ull; madeira_dotnet_room(); assert(is(R, "40000000"));
    setenv("MADEIRA_DOTNET_ROOM", "0", 1); madeira_dotnet_room(); assert(is(R, 0) && is(X, 0));
    unsetenv("MADEIRA_DOTNET_ROOM"); top = 0x8000000000ull;
    setenv(R, "80000000", 1); setenv(X, "1", 1); madeira_dotnet_room(); assert(is(R, "80000000") && is(X, "1"));
    madeira_dotnet_room(); assert(is(R, "80000000") && is(X, "1"));
    unsetenv(R); unsetenv(X); setenv("DOTNET_GCHeapHardLimit", "1C0000000", 1);
    madeira_dotnet_room(); assert(is(R, 0) && is(X, "0"));
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    f = Path(d) / 't.c'
    f.write_text(C)
    subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', str(f), '-o', d + '/t'], check=True)
    subprocess.run([d + '/t'], check=True)
print('PASS: dotnet-room')
