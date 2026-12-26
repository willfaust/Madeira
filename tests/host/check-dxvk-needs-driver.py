#!/usr/bin/env python3
"""dxvk-needs-driver: d3d11 = dxvk without a driver DXVK can use must leave the session on DXMT."""
import pathlib, subprocess, sys, tempfile

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2])
src = (root / "app/Madeira/WineProcessBridge.m").read_text(encoding="utf-8")
start = src.find("static BOOL madeira_dxvk_lacks_driver(void)")
if start < 0: start = src.index("static BOOL madeira_d3d11_dxvk_wanted(void)")
end = src.index("\n}\n", src.index("static BOOL madeira_d3d12_vkd3d_wanted(void)")) + 3
code = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
typedef int BOOL;
#define YES 1
#define NO 0
static const char *cfg[8][2]; static int n;
static BOOL madeira_cfg_get( const char *k, char *out, size_t len )
{
    for (int i = 0; i < n; i++) if (!strcmp( cfg[i][0], k )) { snprintf( out, len, "%s", cfg[i][1] ); return YES; }
    return NO;
}
''' + src[start:end] + r'''
int main( int argc, char **argv )
{
    for (int i = 1; i + 1 < argc; i += 2) { cfg[n][0] = argv[i]; cfg[n++][1] = argv[i + 1]; }
    printf( "%d%d\n", madeira_d3d11_dxvk_wanted(), madeira_d3d12_vkd3d_wanted() );
    return 0;
}
'''
D = ["d3d11", "dxvk"]
cases = [  # settings, environment, "DXVK wanted" + "vkd3d wanted"
    (D, {}, "00"),                                          # Ori, log 3DE0677E
    (D + ["vulkan", "moltenvk"], {}, "00"),                 # Ori, log 5BCFB52D
    (D + ["vulkan", "kosmickrisp"], {}, "11"),
    (D + ["vulkan", "metalvulkan"], {}, "11"),
    (D + ["vulkan", "gl/other.dylib"], {}, "11"),
    (D + ["d3d11-package", "dxvk-1.10"], {}, "11"),
    (D + ["vulkan", "moltenvk", "d3d12", "vkd3d"], {}, "01"),
    (D + ["env.MADEIRA_DXVK_NEEDS_DRIVER", "0"], {}, "11"),
    (D, {"MADEIRA_DXVK_NEEDS_DRIVER": "0"}, "11"),
    ([], {}, "00"),
    (["d3d12", "vkd3d"], {}, "01"),
]
with tempfile.TemporaryDirectory() as d:
    c, exe = pathlib.Path(d, "t.c"), pathlib.Path(d, "t")
    c.write_text(code)
    subprocess.run(["cc", "-w", "-o", str(exe), str(c)], check=True)
    for args, env, want in cases:
        got = subprocess.run([str(exe), *args], env=env, capture_output=True, text=True).stdout.strip()
        if got != want: sys.exit(f"FAIL: {args} {env}: {got}, want {want}")
print("PASS: dxvk-needs-driver")
