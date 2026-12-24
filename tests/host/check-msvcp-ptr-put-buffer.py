#!/usr/bin/env python3
"""std::ostream << pointer with a locale that groups digits: the text must fit num_put's buffer.

Takes the real separator loop of num_put_char__Iput and the real buffer size of the three do_put functions for
pointers out of wine/dlls/msvcp90/locale.c and runs them on a 16-digit pointer with guard bytes behind the buffer."""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path
src = (Path(__file__).resolve().parents[2] / 'wine/dlls/msvcp90/locale.c').read_text(encoding='utf-8', errors='replace')
sizes = [int(n) for n in re.findall(r'char tmp\[(\d+)\];[^\n]*\n(?:[^\n}]*\n){1,4}?[^\n]*sprintf\(tmp, "%p", v\)', src)]
if len(sizes) != 3:
    sys.exit(f'FAIL: expected 3 pointer do_put functions, found {len(sizes)}')
start = src.index('num_put_char__Iput(const num_put *this')
loop = src[src.index('    for(p=buf+count-1;', start):src.index('MSVCP_basic_string_char_dtor(&grouping_bstr);', start)]
cc = shutil.which('clang') or shutil.which('gcc')
if not cc:
    sys.exit('FAIL: no C compiler')
code = r'''
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static void put(int size, const char *grouping, const char *want)
{
    char buf[128], *p, sep = ',';
    memset(buf, 0x5a, sizeof(buf));
    int cur_group = 0, group_size = 0;
    size_t count = snprintf(buf, size, "%016llX", 0x708B066140ull);
''' + loop + r'''
    if (count != strlen(want) || memcmp(buf, want, count)) { printf("got %.*s\n", (int)count, buf); exit(1); }
    for (p = buf + size; p < buf + sizeof(buf); p++) if (*p != 0x5a) { printf("overflow\n"); exit(2); }
}
int main(int argc, char **argv)
{
    int size = atoi(argv[1]);
    put(size, "", "000000708B066140");
    put(size, "\3", "0,000,007,08B,066,140");
    put(size, "\1", "0,0,0,0,0,0,7,0,8,B,0,6,6,1,4,0");
    return 0;
}
'''
fails = 0
with tempfile.TemporaryDirectory() as t:
    (Path(t) / 'a.c').write_text(code)
    subprocess.run([cc, '-w', t + '/a.c', '-o', t + '/a'], check=True)
    run = lambda n: subprocess.run([t + '/a', str(n)], capture_output=True, text=True)
    for name, n in zip(('char', 'wchar_t', 'unsigned short'), sizes):
        r = run(n); ok = r.returncode == 0; fails += not ok
        print(('PASS' if ok else 'FAIL') + f': {name}: a grouped 16-digit pointer fits {n} bytes')
    ok = run(17).returncode == 2; fails += not ok
    print(('PASS' if ok else 'FAIL') + ': the old 17 bytes are caught by this check')
sys.exit(1 if fails else 0)
