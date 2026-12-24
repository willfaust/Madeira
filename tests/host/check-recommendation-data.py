#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Copyright 2026 thebcd69 (BCD). BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
# Written by MrBouza with Claude, 2026-12-22, for Madeira.
"""(bcd-lists) BCD's tested lists in GameRecommendations.bcdTitles.

- The table is what build/tools/gen-bcd-recommendations.py writes from BCD's data (no hand edits), and the data is
  BCD's recommendations.json version 102, unchanged.
- No entry names a Steam App ID, a folder under steamapps\\common or a program that a list of Madeira's own names, and
  none is named twice in the table: Madeira's own lists always win, and a game gets one BCD list at most.
- Ids are unique, start "bcd-", and clash with none of Madeira's.
- Every active line is a key Madeira reads (the settings catalog) or a plain env.NAME; madeira-bcd's dxgi-src.dll /
  d3d11-src.dll switches never appear, and no list overrides Social Club's DLLs.
- The table is searched after steamTitles in both places a game is recognised, and its header has BCD's credit line.
"""
import hashlib, json, re, subprocess, sys
from pathlib import Path

root = Path(__file__).resolve().parents[2]
src = (root / "app/Madeira/GameRecommendations.swift").read_text()
catalog = set(re.findall(r'key: "([^"]+)"', (root / "app/Madeira/ConfigCatalog.generated.swift").read_text()))
data = json.loads((root / "build/bcd-recommendations/recommendations.json").read_text())
fails = []


def check(cond, what):
    print(("PASS: " if cond else "FAIL: ") + what)
    if not cond:
        fails.append(what)


r = subprocess.run([sys.executable, str(root / "build/tools/gen-bcd-recommendations.py"), "--check"],
                   capture_output=True, text=True)
check(r.returncode == 0, "bcdTitles is the generator's output " + r.stdout.strip())
check(data.get("format") == 1 and data.get("version") == 102 and data.get("generated") == "2026-12-14"
      and len(data.get("rules", [])) == 451, "BCD's recommendations.json version 102, 451 lists")

begin = src.index("// MARK: BCD's tested lists")
end = src.index("// MARK: end of BCD's tested lists")
table, own = src[begin:end], src[:begin] + src[end:]
check("Includes work from BCD by thebcd69\n/// (https://github.com/thebcd69/bcd-games)" in table, "BCD's credit line")

entries = re.findall(r'SteamTitle\(appIDs: \[([^\]]*)\], folders: (\[[^\]]*\]),\n\s+programs: (\[[^\]]*\]), '
                     r'steamPrograms: (\[[^\]]*\]),\n\s+list: GameRecommendation\(\n\s+id: "([^"]+)"', table)
check(len(entries) == table.count("SteamTitle(") and len(entries) >= 30, "%d BCD lists parsed" % len(entries))

own_ids = set(re.findall(r'id: "([^"]+)"', own))
own_apps = {int(x) for x in re.findall(r"\d+", " ".join(re.findall(r"appIDs: \[([^\]]*)\]", own)))}
own_apps |= {int(x) for x in re.findall(r"AppIDs?(?::\s*Set<Int>)?\s*=\s*\[?([\d, ]+)", own) for x in re.findall(r"\d+", x)}
own_apps |= {int(x) for x in re.findall(r"steamAppID == (\d+)", own)}
own_folders = set(re.findall(r'"([^"]+)"', " ".join(re.findall(r"folders: \[([^\]]*)\]", own))))
own_folders |= set(re.findall(r'(?:installFolder|steamFolder) == "([^"]+)"', own))
own_programs = {p.lower() for p in re.findall(r'"([^"\\]+\.exe)"', own)}

seen_ids, seen_apps, seen_folders, seen_progs, clash = set(), set(), set(), set(), []
for apps, folders, progs, sprogs, ident in entries:
    a = {int(x) for x in re.findall(r"\d+", apps)}
    f = set(json.loads(folders))
    p = set(json.loads(progs)) | set(json.loads(sprogs))
    if not ident.startswith("port-") or ident in seen_ids or ident in own_ids:
        clash.append(("id", ident))
    if a & own_apps or f & own_folders or p & own_programs:
        clash.append(("Madeira's own list", ident))
    if a & seen_apps or f & seen_folders or p & seen_progs:
        clash.append(("twice in the table", ident))
    if not (a or f or p):
        clash.append(("recognised by nothing", ident))
    seen_ids.add(ident); seen_apps |= a; seen_folders |= f; seen_progs |= p
check(not clash, "each BCD list names its own game only, after Madeira's lists " + str(clash[:5]))

bad = []
for line in re.findall(r"^ {12}([^#\s\"][^\n]*)$", table, re.M):
    if " = " not in line:
        continue
    key = line.split("=", 1)[0].strip()
    plain_env = key.startswith("env.") and not re.match(r"env\.(MADEIRA|DXMT|MYTHIC|BCD|OBH)_", key)
    if key in ("env.MADEIRA_DXGI_SRC", "env.MADEIRA_D3D11_SRC") or not (key in catalog or plain_env) \
            or (key == "env.WINEDLLOVERRIDES" and "socialclub" in line.lower()):
        bad.append(line)
check(not bad, "every active line is read by Madeira, no dxgi-src/d3d11-src, no Social Club override " + str(bad[:5]))

check('}?.list ?? portedTitles.first { title in\n' in src
      and "if let list = portedTitles.first(where: { $0.programs.contains(last) || (inSteam && $0.steamPrograms.contains(last)) })?.list {" in src
      and src.index("portedTitles.first(where:") > src.index("steamTitles.first(where:"),
      "bcdTitles is searched after steamTitles, by Steam game and by program")

# (ported-lists, Madeira 2026-12-22) what a player sees and what may be written.
apply = (root / "app/Madeira/GameRecommendationsApply.swift").read_text()
shown = [l for l in re.findall(r"^ {12,16}(\S[^\n]*)$", table, re.M)]
check(not [l for l in shown if re.search(r"bcd|thebcd69", l, re.I)] and '"bcd-' not in table,
      "no list's config text or id names the project it came from (credit is in the source header)")
trace = re.compile(r"TRACE|CENSUS|_LOG\b|_LOG_|GUEST_LOG|_SCAN\b|_DUMP|DUMP_|_PROBE|_STATS\b|^env\.WINEDEBUG$|^view-census$")
on = [l for l in shown if " = " in l and not l.startswith("#") and trace.search(l.split("=", 1)[0].strip())
      and l.split("=", 1)[1].strip() not in ("0", "off")]
check(not on, "no list turns a trace or log on " + str(on[:5]))
check("not read by this Madeira build" not in table, "no list with a line Madeira does not read (incomplete rules are held)")
held = (root / "build/bcd-recommendations/held.tsv").read_text().splitlines()[1:]
why = {}
for h in held:
    why[h.split("\t")[2]] = why.get(h.split("\t")[2], 0) + 1
check(set(why) <= {"skip", "incomplete", "untried", "empty"} and not {h.split("\t")[0] for h in held} & {e[4][5:] for e in entries},
      "held.tsv says why each rule was left out, and none of them is in the table " + str(sorted(why.items())))
check("if isPorted(rec), let mark, !mark.hasPrefix(portedPrefix) { return nil }" in apply
      and apply.count("if isPorted(rec) { return nil }   // (ported-lists) nothing is merged into a player's config") == 2,
      "a ported list is never written over, or merged into, a config that is there")
check("if isPorted(base), let remote = RemoteRecs.replacement(base: standard, steamAppID: steamAppID) { return remote }" in apply
      and '|| isPorted(rec),' in apply, "a remote or shared list wins over a ported one")
check('MadeiraConfig.flag("MADEIRA_PORTED_LISTS") ? bcdTitles : []' in src, "off switch: env.MADEIRA_PORTED_LISTS = 0")

sys.exit(1 if fails else 0)
