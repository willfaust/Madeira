#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.DXMT_D3D9_DEC3N_FETCH is on unless it is 0: dec3n_fetch_on() is cut out of the source and run."""
import os, re, shutil, subprocess, sys, tempfile
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import dxmt_patched
src = (dxmt_patched.root() / 'dxmt/src/airconv/air_operations.cpp').read_text()
fn = re.search(r'static bool dec3n_fetch_on\(\) \{.*?\n\}\n', src, re.S).group(0)
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.cpp').write_text('#include <cstdio>\n#include <cstdlib>\n' + fn + 'int main() { printf("%d", dec3n_fetch_on()); }\n')
    subprocess.run([shutil.which('c++') or 'c++', '-o', f'{t}/t', f'{t}/t.cpp'], check=True)
    env = {k: v for k, v in os.environ.items() if k != 'DXMT_D3D9_DEC3N_FETCH'}
    run = lambda **e: subprocess.run([f'{t}/t'], env={**env, **e}, capture_output=True, text=True).stdout
    got = run(), run(DXMT_D3D9_DEC3N_FETCH='1'), run(DXMT_D3D9_DEC3N_FETCH='0')
use = src.index('dec3n_fetch_on()', src.index(fn) + len(fn))
ok = got == ('1', '1', '0') and 'Int1010102Normalized' in src[use - 300:use + 600]
print('PASS' if ok else 'FAIL', got)
sys.exit(not ok)
