#!/usr/bin/env python3
"""optin-stock-always: the three stock DLLs are built as -optin files, wanted before the link loop, and off with the list's 0."""
import re
from pathlib import Path
root = Path(__file__).resolve().parents[2]
s = (root / 'app/Madeira/WineProcessBridge.m').read_text()
f = s[s.index('static void madeira_link_optin_dlls('):]
f = f[:f.index('\n}\n')]
m = re.search(r'if \(!optList \|\| !\*optList \|\| !off\) \[wanted addObjectsFromArray:@\[ (.*?) \]\];', f)
names = re.findall(r'@"(\w+)"', m.group(1))
assert names == ['xpsprint', 'avicap32', 'ntdsapi'] and m.start() < f.index('for (NSString *file in ecFiles)', f.index('optDirs'))
built = re.search(r'NAMES="\$\{OPTIN_NAMES:-(.*?)\}"', (root / 'build/wine-pe/build-optin-dlls.sh').read_text()).group(1).split()
for n in names:
    assert n in built, n
    assert (root / 'wine/dlls' / n / 'Makefile.in').exists(), n
print('PASS: optin-stock-always')
