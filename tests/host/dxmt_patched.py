# SPDX-License-Identifier: GPL-3.0-or-later
"""root(): a folder like this repository's root whose dxmt/ holds every patch of build/dxmt-patches, for host tests that read
DXMT's source. A checkout that build scripts have already patched is used as it is; otherwise the sources are copied to a
temporary folder (removed at exit) and build/dxmt-patches/apply.sh patches the copy. The checkout itself is not changed."""
import atexit, os, shutil, subprocess, sys, tempfile
from pathlib import Path
_root = None
def root():
    global _root
    if _root: return _root
    here = Path(__file__).resolve().parents[2]
    if os.environ.get('DXMT_ROOT'):   # a tree patched once for a whole run of tests
        _root = Path(os.environ['DXMT_ROOT']); return _root
    t = Path(tempfile.mkdtemp(prefix='dxmt-patched-')); atexit.register(shutil.rmtree, t, True)
    shutil.copytree(here / 'build/dxmt-patches', t / 'build/dxmt-patches')
    shutil.copytree(here / 'dxmt', t / 'dxmt', symlinks=True, ignore=shutil.ignore_patterns('.git', 'build'))
    r = subprocess.run(['bash', str(t / 'build/dxmt-patches/apply.sh')], capture_output=True, text=True,
                       env={**os.environ, 'GIT_CEILING_DIRECTORIES': str(t.parent)})
    if r.returncode: sys.exit('build/dxmt-patches do not apply:\n' + r.stdout[-400:] + r.stderr[-400:])
    for p in here.iterdir():
        if not (t / p.name).exists(): (t / p.name).symlink_to(p)
    _root = t
    return t
