#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Copyright 2026 thebcd69 (BCD). BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
# Ported from BCD (https://github.com/thebcd69/bcd-games, BCD 0.1.1014, tests/host/check-d3d8-to-d3d9.py and
# check-cnc-ddraw.py). Modified by MrBouza, 2026-12-22, for Madeira: one static check of the whole route.
"""The Direct3D 8 and DirectDraw routes (env.MADEIRA_D3D8 = d3d9, env.MADEIRA_DDRAW = cnc).

- third-party/d3d8to9 and third-party/cnc-ddraw are the upstream files byte for byte (their SHA256SUMS);
- build/wine-i386/build.sh runs both build scripts for a full build only, and neither failure stops it;
- the i386 cache key covers the vendored sources;
- WineProcessBridge.m links them only for the two exact values, after the syswow64 farm, in the i386 block;
- the settings catalog lists both switches, and the licences and the BCD credit are where they belong.
"""
import hashlib, os, re, sys

R = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
fails = []


def read(p):
    with open(os.path.join(R, p), encoding="utf-8") as f:
        return f.read()


def check(ok, what):
    if not ok:
        fails.append(what)


def sums(folder, skip_dirs=()):
    base = os.path.join(R, folder)
    listed = {}
    for line in read(os.path.join(folder, "SHA256SUMS")).splitlines():
        digest, name = line.split(None, 1)
        listed[name.strip()] = digest
    found = {}
    for root, dirs, files in os.walk(base):
        dirs[:] = [d for d in dirs if os.path.relpath(os.path.join(root, d), base) not in skip_dirs]
        for f in files:
            rel = "./" + os.path.relpath(os.path.join(root, f), base)
            if f in ("SHA256SUMS", "BCD-SOURCE.txt"):
                continue
            with open(os.path.join(root, f), "rb") as h:
                found[rel] = hashlib.sha256(h.read()).hexdigest()
    check(found == listed, f"{folder}: files differ from SHA256SUMS "
          f"(missing {sorted(set(listed) - set(found))[:5]}, extra {sorted(set(found) - set(listed))[:5]}, "
          f"changed {sorted(k for k in found.keys() & listed.keys() if found[k] != listed[k])[:5]})")


sums("third-party/d3d8to9")
sums("third-party/cnc-ddraw", skip_dirs=("bcd",))
check(os.path.isfile(os.path.join(R, "third-party/cnc-ddraw/bcd/ddraw_dx1.h")), "cnc-ddraw: bcd/ddraw_dx1.h missing")

build = read("build/wine-i386/build.sh")
for name in ("build-d3d8to9.sh", "build-cnc-ddraw.sh"):
    p = os.path.join(R, "build/wine-i386", name)
    check(os.access(p, os.X_OK), f"build/wine-i386/{name} is not executable")
    check(re.search(r'"\$R/build/wine-i386/' + re.escape(name) + r'" \|\| true', build) is not None,
          f"build.sh does not run {name} without stopping on its failure")
hook = build.find("build-d3d8to9.sh")
check(hook > build.find("installed DXMT i386") > 0, "the routes are built before DXMT's d3d9.dll is installed")
check('if [ $# -eq 0 ] && [ "${MADEIRA_WOW_ROUTES:-1}" != 0 ]' in build, "the routes are not limited to a full build")

wf = read(".github/workflows/build.yml")
key = next((l for l in wf.splitlines() if "key=i386-windows-" in l), "")
for src in ("third-party/cnc-ddraw/**", "third-party/d3d8to9/**"):
    check(src in key, f"the i386 cache key does not cover {src}")

bridge = read("app/Madeira/WineProcessBridge.m")
m = re.search(r"static void madeira_link_wow_routes\(.*?\n}\n", bridge, re.S)
check(m is not None, "madeira_link_wow_routes is missing")
if m:
    body = m.group(0)
    for env, value, target, source in (("MADEIRA_D3D8", "d3d9", "d3d8.dll", "d3d8to9.dll"),
                                       ("MADEIRA_DDRAW", "cnc", "ddraw.dll", "cnc-ddraw.dll")):
        check(f'{{ "{env}", "{value}", "{target}", "{source}"' in body, f"route {env} = {value} -> {source} missing")
        check(f'getenv("{env}")' in body, f"{env} is not read with a literal getenv (the catalog would miss it)")
    check("strcmp(v, routes[i].value) != 0) continue" in body, "a value other than the exact one is not ignored")
    check("rename(temp, link)" in body and "access(source, R_OK)" in body,
          "the link is not made atomically, or a missing DLL is not checked")
    check(bridge.find("static void madeira_link_wow_routes") < bridge.find("madeira_link_wow_routes(prefix, bundlePath)"),
          "madeira_link_wow_routes is used before it is defined")
block = re.search(r"if \(has_i386_set\) \{\n(.*?)\n            \}", bridge, re.S)
check(block is not None and block.group(1).find("madeira_link_syswow64(") <
      block.group(1).find("madeira_link_wow_routes(prefix, bundlePath)") >= 0,
      "the routes are not linked inside the i386 block after madeira_link_syswow64")

cat = read("app/Madeira/ConfigCatalog.generated.swift")
for env in ("MADEIRA_D3D8", "MADEIRA_DDRAW"):
    check(f'key: "env.{env}"' in cat, f"the settings catalog does not list env.{env}")

for lic in ("MIT-cnc-ddraw.txt", "BSD-2-d3d8to9.txt"):
    check(os.path.isfile(os.path.join(R, "LICENSES", lic)), f"LICENSES/{lic} missing")
    check(os.path.isfile(os.path.join(R, "app/Madeira/legal/LICENSES", lic)), f"app/Madeira/legal/LICENSES/{lic} missing")
credit = "Includes work from BCD by thebcd69 (https://github.com/thebcd69/bcd-games)"
# The notice bundled in the IPA (app/Madeira/legal/) carries no BCD name: players see it, and "no BCD in anything players see" stands.
# The credit is kept in the source tree notice, which ships with every build's source zip.
for notices in ("THIRD-PARTY-NOTICES.md",):
    text = read(notices)
    check(credit in text, f"{notices} lacks BCD's credit line")
    check("**cnc-ddraw**" in text and "**d3d8to9**" in text, f"{notices} lacks the cnc-ddraw or d3d8to9 row")

if fails:
    for f in fails:
        print("FAIL:", f)
    sys.exit(1)
print("wow-routes: d3d8to9 and cnc-ddraw sources, build hook, cache key, bridge links, catalog and notices OK")
