#!/usr/bin/env python3
"""mz-view-check: the view test in virtual_ios.c, on the addresses of the case it was written for."""
import pathlib, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
src = (root / "build/ntdll-unix/virtual_ios.c").read_text(encoding="utf-8")
region = src.split("/* mz-view-test:begin")[1].split("*/", 1)[1].split("/* mz-view-test:end */")[0]
code = "#include <stdint.h>\n#include <assert.h>\n" + region + """
int main(void) {
    /* a mapped assembly of 0x20000 bytes, SizeOfImage 0x24000, the next chunk right behind the file */
    assert(!ios_mz_view_reaches(0x7059480000, 0x20000, 0x70594a0000));
    assert(ios_mz_view_reaches(0x7059480000, 0x20000, 0x705949ffff));
    assert(ios_mz_view_reaches(0x7059480000, 0x24000, 0x70594a0000));   /* a real image: its view spans SizeOfImage */
    assert(!ios_mz_view_reaches(0x7059480000, 0x20000, 0x705947ffff));
    assert(!ios_mz_view_reaches(0x7059480000, 0, 0x7059480000));
    return 0;
}
"""
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d) / "t.c"; p.write_text(code)
    subprocess.run(["cc", "-Wall", "-Werror", "-o", d + "/t", str(p)], check=True)
    subprocess.run([d + "/t"], check=True)
at = src.index("struct file_view *mzv = find_view( image_base, 0 );")
assert at < src.index("is OUTSIDE nearest image", at), "the check comes before the range check"
print("PASS: mz-view-check")
