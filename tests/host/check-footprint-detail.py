#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""upstream-footprint-log rev 2: the memory log's extra lines are log only and leave the old lines alone.

The switch is compiled on this host (unset and 1 = on, 0 = off). The rest is read from the source: every addition is
behind the switch, the walk itself makes no extra kernel call, the host port is given back, and the lines other tools
read keep their text.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
ok = True


def check(what, cond):
    global ok
    print(('ok   ' if cond else 'FAIL ') + what)
    ok = ok and bool(cond)


start = src.index('static int ios_footprint_detail( void )')
body = src[start:src.index('\n}\n', start) + 3]
cc = shutil.which('cc') or shutil.which('clang')
if cc:
    with tempfile.TemporaryDirectory() as d:
        c = Path(d) / 't.c'
        c.write_text('#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n' + body
                     + 'int main(void) { return printf("%d", ios_footprint_detail()) < 0; }\n')
        subprocess.run([cc, str(c), '-o', d + '/t'], check=True)
        for value, want in ((None, '1'), ('1', '1'), ('0', '0')):
            env = {} if value is None else {'MADEIRA_FOOTPRINT_DETAIL': value}
            check(f'switch {value} -> {want}', subprocess.run([d + '/t'], env=env, capture_output=True, text=True).stdout == want)
warmer = src[src.index('static void *ios_pool_warmer_thread( void *arg )\n{'):]
warmer = warmer[:warmer.index('\n}\n')]
phone = warmer[warmer.index('if (ios_footprint_detail())'):warmer.index('[footprint] rev=detail-2') + 500]
check('the phone line gives its host port back', phone.count('mach_host_self()') == 1 and 'mach_port_deallocate( mach_task_self(), host )' in phone)
check('the map walk asks the switch once', warmer.count('const int fp_detail = ios_footprint_detail();') == 1)
check('both additions to the walk are behind it', len(re.findall(r'if \(fp_detail\)\n', warmer)) == 2)
check('pages of the swap file are not counted', warmer.count('!info.external_pager') == 2)
check('the old line keeps its text', '"[phys-map] bands rev=ml360 (dirty/res MB):"' in warmer)
gen = (root / 'build/tools/gen-config-catalog.py').read_text()
check('the catalog has the off line', "OVERLAY['env.MADEIRA_FOOTPRINT_DETAIL']" in gen)
sys.exit(0 if ok else 1)
