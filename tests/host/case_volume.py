"""A temporary folder where names in another case are other names, as on the
device: this Mac's own file system doesn't tell them apart. Used by checks:

    with case_volume.folder() as path: ...
"""
import contextlib
import subprocess
import sys
import tempfile
from pathlib import Path


@contextlib.contextmanager
def folder():
    with tempfile.TemporaryDirectory(prefix='madeira-case-') as tmp:
        if sys.platform != 'darwin':
            yield Path(tmp)
            return
        image, at = tmp + '/v.sparseimage', tmp + '/v'
        subprocess.run(['hdiutil', 'create', '-quiet', '-size', '64m', '-type', 'SPARSE', '-fs', 'Case-sensitive APFS', '-volname', 'madeira-test', image], check=True)
        subprocess.run(['hdiutil', 'attach', '-quiet', '-nobrowse', '-mountpoint', at, image], check=True)
        try:
            yield Path(at)
        finally:
            subprocess.run(['hdiutil', 'detach', '-quiet', '-force', at], check=True)
