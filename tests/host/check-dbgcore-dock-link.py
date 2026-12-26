#!/usr/bin/env python3
"""dbgcore-dock-link: madeira_link_dbgcore: its two conditions, read from the source and evaluated, link the stub into
sysx64 in a native ARM64 (Dock) session and into system32 + sysx64 in an ARM64EC one, and nowhere without the setting."""
import pathlib, re, sys
ROOT = pathlib.Path(__file__).resolve().parents[2]
src = (ROOT / "app/Madeira/WineProcessBridge.m").read_text()
body = src[src.index("static void madeira_link_dbgcore("):]; body = body[:body.index("\n}\n")]
dirs = re.search(r"dirs\[2\] = \{ @\"(\w+)\", @\"(\w+)\" \};", body).groups()
want = re.search(r"BOOL want = (.*?);", body).group(1)
cond = re.search(r"if \(want && (.*?) && access\(", body)
bad = 0
def links(ec, setting):
    env = {"use_arm64ec": ec, "wanted": setting}
    py = lambda e: e.replace("madeira_dbgcore_wanted()", "wanted").replace("&&", " and ").replace("||", " or ")
    if not eval(py(want), {}, env): return []
    return [d for i, d in enumerate(dirs) if not cond or eval(py(cond.group(1)), {}, dict(env, i=i))]
for ec, s, exp in ((False, True, ["sysx64"]), (True, True, ["system32", "sysx64"]), (False, False, []), (True, False, [])):
    got = links(ec, s); ok = got == exp; bad += not ok
    print("PASS" if ok else "FAIL", "ARM64EC" if ec else "native ARM64", "stub" if s else "unset", got)
# dbgcore-always: unset or empty = on, 0 and the cfg key turn it off. The real function runs, with its two readers replaced.
import shutil, subprocess, tempfile
fn = src[src.index("static BOOL madeira_dbgcore_wanted(void)\n{"):]; fn = fn[:fn.index("\n}\n") + 3]
cc = shutil.which("clang") or shutil.which("gcc")
if cc:
    with tempfile.TemporaryDirectory() as d:
        c = pathlib.Path(d) / "t.c"
        c.write_text("#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include <strings.h>\ntypedef int BOOL;\n"
                     "static int madeira_cfg_get(const char *k, char *v, size_t n)\n"
                     "{ const char *e = getenv(\"T_CFG\"); if (!e) return 0; snprintf(v, n, \"%s\", e); return 1; }\n"
                     + fn + "int main(void) { return madeira_dbgcore_wanted(); }\n")
        subprocess.run([cc, "-w", "-o", d + "/t", str(c)], check=True)
        for env, exp in (({}, 1), ({"MADEIRA_DBGCORE": ""}, 1), ({"MADEIRA_DBGCORE": "stub"}, 1), ({"MADEIRA_DBGCORE": "0"}, 0),
                         ({"T_CFG": "0"}, 0), ({"T_CFG": "stub", "MADEIRA_DBGCORE": "0"}, 1)):
            got = subprocess.run([d + "/t"], env=env).returncode; ok = got == exp; bad += not ok
            print("PASS" if ok else "FAIL", "wanted with", env or "nothing set", "=", got)
ok = "removeItemAtPath:dst" in body and 'isEqualToString:@"dbgcore-optin.dll"' in body; bad += not ok
print("PASS" if ok else "FAIL", "only our own link is removed")
sys.exit(1 if bad else 0)
