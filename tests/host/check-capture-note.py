#!/usr/bin/env python3
"""capture-dx12-note: "Capture the next frame" says so when no Direct3D 12 game is drawing,
and is there only in a copy signed with one of the two app IDs kept as hashes.
Compiles the app's own request / ready / op 0 code against a stand-in clock and checks both buttons use it."""
import pathlib, re, subprocess, sys, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
c = (root / "dxmt/src/winemetal/unix/winemetal_unix.c").read_text(errors="replace")
bad = 0
def ok(name, good):
    global bad
    print(("ok   " if good else "FAIL ") + name); bad += not good
top = re.search(r"static volatile int g_madeira_capture_req;.*?\nvoid madeira_capture_request\(int frames\) \{.*?\n\}\n", c, re.S)
op0 = re.search(r"static NTSTATUS _madeira_ctl\(void \*args\) \{.*?  case 0: (\{.*?\n  \})\n", c, re.S)
ok("the capture code is where it was", bool(top and op0))
ok("madeira_capture_ready exists", "int madeira_capture_ready(void)" in c)
if not bad:
    src = """#include <stdint.h>
#include <stdio.h>
static uint64_t now; enum { CLOCK_UPTIME_RAW }; static uint64_t clock_gettime_nsec_np(int c) { (void)c; return now; }
struct madeira_ctl_args { uint32_t op, ret; };
""" + top.group(0) + "static unsigned present(void) { struct madeira_ctl_args x = {0, 0}, *a = &x; do " + op0.group(1) + """ while (0); return x.ret; }
#define S 1000000000ull
int main(void) { int bad = 0;
#define OK(n, b) do { int g = (b); printf("%s%s\\n", g ? "ok   " : "FAIL ", n); bad += !g; } while (0)
  now = 100 * S; OK("Direct3D 11 game: not ready", !madeira_capture_ready());
  OK("first Direct3D 12 frame asks and gets nothing", present() == 0); OK("then ready", madeira_capture_ready());
  madeira_capture_request(1); OK("a request reaches the next frame", present() == 1); OK("once", present() == 0);
  now += 4 * S; OK("still ready after 4 s without a frame", madeira_capture_ready());
  now += 2 * S; OK("not ready after 6 s (game ended)", !madeira_capture_ready());
  return bad; }
"""
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "t.c"; p.write_text(src)
        subprocess.run(["cc", "-Wall", "-o", d + "/t", str(p)], check=True)
        bad += subprocess.run([d + "/t"], stderr=subprocess.DEVNULL).returncode
for f in ("Library.swift", "FPSOverlay.swift"):
    s = (root / "app/Madeira" / f).read_text()
    a, b = s.find("madeira_capture_ready() == 0"), s.find("madeira_capture_request(1)")
    ok(f + " asks before it requests", 0 <= a < b)
    ok(f + " has the off line", 'MadeiraConfig.flag("MADEIRA_CAPTURE_DX12_NOTE")' in s)
o, l = ((root / "app/Madeira" / f).read_text() for f in ("FPSOverlay.swift", "Library.swift"))
ok("the button is only for the two app IDs", "static let shown = isOwn(Bundle.main.bundleIdentifier) || !MadeiraConfig.flag(\"MADEIRA_CAPTURE_OWN_ONLY\")" in o)
ok("the overlay hides both CAP pills", len(re.findall(r"\bcapturePill\b", o)) == 3 and o.count("if CaptureTool.shown { capturePill }") == 2)
ok("the menu hides the button and its note", bool(re.search(r"if CaptureTool\.shown \{\n +Button\(\"Capture the next frame\".*?if captureRefused \{.*?\n                \}\n            \}\n            LabeledContent\(\"GPU sync\"", l, re.S)))
ok("the app IDs are hashes only", len(re.findall(r'"[0-9a-f]{64}"', o)) == 1 and not re.search(r'"app\.[a-z0-9]+\.[a-z0-9]+"', o + l))
ok("the app can see the call", "int madeira_capture_ready(void);" in (root / "app/Madeira/Madeira-Bridging-Header.h").read_text())
sys.exit(1 if bad else 0)
