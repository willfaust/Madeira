#!/usr/bin/env python3
"""icu-data: the app carries the data file that Wine's icu.dll needs, and it is the right one.

Runs tools/stage-icu-data.sh into a scratch folder, then checks the file against wine/libs/icucommon: the version in
the item names must be the version the DLL was built with, and the item .NET asks for at start must be there."""
import pathlib, re, struct, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
fails = 0


def check(name, ok):
    global fails
    print(("PASS  " if ok else "FAIL  ") + name)
    fails += not ok


def items(data):
    header = struct.unpack_from("<H", data, 0)[0]
    count = struct.unpack_from("<I", data, header)[0]
    out = []
    for i in range(count):
        at = header + struct.unpack_from("<I", data, header + 4 + 8 * i)[0]
        out.append(data[at:data.index(b"\0", at)].decode("ascii"))
    return out


with tempfile.TemporaryDirectory() as tmp:
    run = [str(ROOT / "tools/stage-icu-data.sh"), tmp]
    first = subprocess.run(run, capture_output=True, text=True)
    second = subprocess.run(run, capture_output=True, text=True)
    staged = pathlib.Path(tmp, "icudtl.dat")
    check("the stage script puts the file in place", first.returncode == 0 and staged.is_file())
    check("a second run leaves it alone", second.returncode == 0 and "already in place" in second.stdout)
    data = staged.read_bytes() if staged.is_file() else b""

if data:
    header = (ROOT / "wine/libs/icucommon/unicode/uvernum.h").read_text()
    version = re.search(r'#define U_ICU_VERSION_SHORT "(\d+)"', header).group(1)
    names = items(data)
    check("it is an ICU common data file", data[2:4] == b"\xda\x27" and data[12:16] == b"CmnD")
    check(f"its items belong to ICU {version}, the version in wine/libs", names[0].startswith(f"icudt{version}l/"))
    check("supplementalData.res is in it (.NET reads the CLDR version there at start)",
          f"icudt{version}l/supplementalData.res" in names)

putil = (ROOT / "wine/libs/icucommon/putil.cpp").read_text()
check("ICU looks in WINEDATADIR\\nls", 'L"WINEDATADIR"' in putil and 'data_dir = "nls"' in putil)
build = (ROOT / "tools/build-ipa.sh").read_text()
check("tools/build-ipa.sh runs the stage script", "tools/stage-icu-data.sh" in build)
sys.exit(1 if fails else 0)
