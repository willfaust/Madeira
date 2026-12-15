#!/usr/bin/env python3
"""Exercise the app's MFPlay alias code and the real per-game config reader on macOS."""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
bridge = (root / "app/Madeira/WineProcessBridge.m").read_text()
start = bridge.index("static void madeira_link_mfplay(")
end = bridge.index("\n}", start) + 2
with tempfile.TemporaryDirectory() as directory:
    base = Path(directory)
    config = base / "game.cfg"
    source = base / "test.m"
    source.write_text('''#import <Foundation/Foundation.h>
#include "madeira_cfg.h"
''' + bridge[start:end] + '''
int main(int argc, char **argv) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *cwd = fm.currentDirectoryPath;
        madeira_link_mfplay(fm, cwd, [cwd stringByAppendingPathComponent:@"bundle"], atoi(argv[1]));
    }
    return 0;
}
''')
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation",
                    "-I", str(root / "build"), str(source), "-o", str(base / "test")], check=True)
    def launch(value, ec=True):
        config.write_text("env.MADEIRA_OPTIN_DLLS = " + value + "\n" if value else "")
        subprocess.run(["./test", str(int(ec))], cwd=base, check=True,
                       env=dict(os.environ, MADEIRA_DOCS_DIR=directory, MADEIRA_CFG_GAME=str(config)))

    dll = base / "bundle/arm64ec-windows/mfplay-optin.dll"
    dll.parent.mkdir(parents=True)
    dll.touch()
    sys32, x64 = [base / "drive_c/windows" / folder / "mfplay.dll" for folder in ("system32", "sysx64")]
    for path in (sys32, x64):
        path.parent.mkdir(parents=True)
    launch("othermfplay")
    assert not any(p.is_symlink() for p in (sys32, x64))
    x64.symlink_to("/old/App.app/arm64ec-windows/mfplay-optin.dll")
    launch("mfplay")
    assert all(p.is_symlink() and p.samefile(dll) for p in (sys32, x64))
    launch("other; MFPLAY.dll", ec=False)
    assert not sys32.is_symlink() and x64.samefile(dll)
    launch("")
    assert not x64.is_symlink()
    sys32.write_text("user file")
    x64.symlink_to("user-link")
    for setting in ("mfplay", ""):
        launch(setting)
        assert sys32.read_text() == "user file" and os.readlink(x64) == "user-link"
    print("PASS: MFPlay activation, architecture, reinstall, cleanup and user files")
