#!/usr/bin/env python3
"""extra-modules (restart batch 5): the switch env.MADEIRA_EXTRA_MODULES = 0 must give games the 184 set.
Checks the app source wiring, the catalog entry, the name lists, and runs split-extra-modules.sh on a scratch farm."""
import os, re, shutil, subprocess, sys, tempfile
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
fails = []
def check(ok, what):
    print(("PASS " if ok else "FAIL ") + what)
    if not ok: fails.append(what)

src = open(os.path.join(ROOT, "app/Madeira/WineProcessBridge.m")).read()
check(src.count('isEqualToString:@"extra-modules"]) continue;') == 3, "all three farm passes skip the extra-modules folder")
check("static void madeira_link_extra_modules(" in src and "madeira_link_extra_modules(fm, prefix, bundlePath, use_arm64ec, extra_on);" in src,
      "extras pass is defined and called")
i_farm = src.find('"[WineProc] Farm %s: %d links -> %s\\n"')
i_call = src.find("madeira_link_extra_modules(fm, prefix, bundlePath, use_arm64ec, extra_on);")
i_main = src.find("__wine_main(argc, argv);")
check(0 < i_farm < i_call < i_main, "extras pass runs after the farm passes and before __wine_main")
check(re.search(r'getenv\("MADEIRA_EXTRA_MODULES"\)', src) and 'madeira_cfg_get("env.MADEIRA_EXTRA_MODULES"' in src,
      "switch is read from the game's environment and madeira.cfg")
blk = src[i_call - 900:i_call]
check('setenv("WINEDLLPATH", bundlePath.UTF8String, 1);' in blk, "switch off resets WINEDLLPATH to the bundle only")

cat = open(os.path.join(ROOT, "build/tools/gen-config-catalog.py")).read()
check('"env.MADEIRA_EXTRA_MODULES"' in cat, "catalog entry exists")

def names(p):
    return [l.strip() for l in open(os.path.join(ROOT, p)) if l.strip() and not l.startswith("#")]
base, extra = set(names("build/wine-pe/arm64ec-base-184.txt")), names("build/wine-pe/extra-modules.txt")
check(len(base) == 423, "184 base list has 423 names (%d)" % len(base))
check(not (base & set(extra)), "no extra name is in the 184 set")
check(all(n == n.lower() for n in extra), "extra names are lowercase (Wine looks builtins up lowercased)")

# scratch run of the split script
with tempfile.TemporaryDirectory() as t:
    for d in ("build/wine-pe", "app/Madeira/arm64ec-windows"):
        os.makedirs(os.path.join(t, d))
    for f in ("split-extra-modules.sh", "extra-modules.txt", "arm64ec-base-184.txt"):
        shutil.copy(os.path.join(ROOT, "build/wine-pe", f), os.path.join(t, "build/wine-pe", f))
    farm = os.path.join(t, "app/Madeira/arm64ec-windows")
    for n in ["ntdll.dll", "kernelbase.dll", "quartz.dll", "msiexec.exe", "newfix-only.dll"]:
        open(os.path.join(farm, n), "w").write("x")
    sh = os.path.join(t, "build/wine-pe/split-extra-modules.sh")
    r = subprocess.run(["bash", sh, "--check"], capture_output=True, text=True)
    check(r.returncode == 0 and "would move 2" in r.stdout and os.path.exists(os.path.join(farm, "quartz.dll")),
          "--check reports 2 and moves nothing")
    r = subprocess.run(["bash", sh], capture_output=True, text=True)
    dest = os.path.join(farm, "extra-modules/arm64ec-windows")
    check(r.returncode == 0 and sorted(os.listdir(dest)) == ["msiexec.exe", "quartz.dll"], "moves exactly the listed extras")
    check(os.path.exists(os.path.join(farm, "ntdll.dll")) and os.path.exists(os.path.join(farm, "newfix-only.dll")),
          "184 files and unlisted files stay in the farm")
    check("newfix-only.dll" in r.stdout, "unlisted non-184 file is reported")
    r = subprocess.run(["bash", sh], capture_output=True, text=True)
    check(r.returncode == 0 and "moved 0, already split 2" in r.stdout, "second run changes nothing")
    open(os.path.join(farm, "quartz.dll"), "w").write("y")
    r = subprocess.run(["bash", sh], capture_output=True, text=True)
    check(r.returncode != 0, "a name in both places stops the script")

print("check-extra-modules: %d failure(s)" % len(fails))
sys.exit(1 if fails else 0)
