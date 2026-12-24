#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Makes app/Madeira/aspect-mods.json, the list behind the aspect ratio card on a game's Mods page.

The list comes from AnyAspectRatioDecky/catalog.json in TLin-Y's SteamAnyAspectRatioMods (MIT, Copyright (c)
2026 TLin-Y; it covers the list, and each mod keeps its own author's licence). No mod goes into the app.

  git clone --filter=blob:none --no-checkout https://github.com/TLin-Y/SteamAnyAspectRatioMods <clone>
  python3 -I build/tools/gen-aspect-mods.py --clone <clone> --archives <empty folder>

Every archive is downloaded once into --archives, checked against the catalog's SHA-256 and measured. Each .asi and
text file is also searched for words that go with a game's protection; a mod that has them and is on neither list
below stops the run, so a new version is read by a person first. No archive is ever run.
"""
import argparse, concurrent.futures, hashlib, json, pathlib, re, subprocess, sys, urllib.parse, urllib.request, zipfile

PROJECT = 'TLin-Y/SteamAnyAspectRatioMods'

# Mods that turn a game's own protection off, or start it without its anti-cheat. Never listed.
PROTECTION = {
    'elden-ring-ultrawide-fix': 'puts another program in place of the Easy Anti-Cheat launcher',
    'ace-combat-8-wings-of-theve': 'puts another program in place of the Easy Anti-Cheat launcher',
    'dbxv2fix': 'only loads when the game starts without Easy Anti-Cheat',
    'dark-souls-iii': "blocks the game's connection to its online service",
    'doa6fix': 'DisableAntiTamper',
    'ninja-gaiden-sigma-mcfix': 'disables anti-tamper (module check)',
    'ninja-gaiden-sigma-2': 'disables anti-tamper (module check)',
    'ninja-gaiden-3-mcfix': 'disables anti-tamper (module check)',
    'dragons-dogma-2': 'DD2_Compat.asi: IntegrityCheckBypass',
    'monster-hunter-wilds': 'MHWilds_Compat.asi: IntegrityCheckBypass',
    'pragmata': 'PRAGMATA_Compat.asi: IntegrityCheckBypass',
    'resident-evil-requiem': 'RE9_Compat.asi: IntegrityCheckBypass',
}
# Mods that bring the game's own data or program with them, or need another program installed first.
OTHER = {
    'undertale': "replaces data.win, the whole game's data",
    'plants-vs-zombies-widescreen': "replaces the game's program and main.pak",
    'syberiatwbfix': 'brings MelonLoader, which needs the .NET 6 runtime installed and has a program of its own',
}
# Games with online play or anti-cheat: a replaced file can get the player banned.
ONLINE = {
    'virtua-fighter-5-revo-world-stage': 'an online game (the catalog itself says offline only)',
    'futuresoldierfix': 'PunkBuster',
    'daemon-x-machina-titanic-scion-widescreen-fix': 'online co-op',
    # On Steam's page (store categories and text, read 2026-12-23).
    'dragonsword-awakening': 'online co-op',
    'resident-evil-3': 'comes with Resident Evil Resistance, online PvP',
    'sekirofix': 'online messages and bloodstains',
    'dddafix': 'pawns shared online',
    # Steam says "Multi-player" and not whether that is online, or shows no page.
    'the-adventures-of-elliot-the-millennium-tales': 'multiplayer, kind not given',
    'dragontweak-yakuza-0': 'multiplayer, kind not given',
    'dragontweak-yakuza-kiwami-legacy': 'multiplayer, kind not given',
    'dragontweak-yakuza-kiwami-2': 'multiplayer, kind not given',
    'doaxvvprismfix': 'no Steam page to check',
    # Known for online play. Some of them have no online category on Steam, so they stay out by name.
    'deathstrandingdcfix': "other players' structures",
    'deathstranding2fix': "other players' structures",
    **dict.fromkeys('''
        absolumfix binarydomainfix code-vein dark-souls-remastered-fov-crop-fix devil-may-cry-5 doa5lrfix dw3re
        dynasty-warriors-7-xtreme-legends-definitive-edition dynasty-warriors-8-empires
        dynasty-warriors-8-xtreme-legends-complete-edition dynasty-warriors-9 dynasty-warriors-9-empires
        final-fantasy-xv-windows-edition god-eater-2-rage-burst god-eater-3 god-eater-resurrection gbfrelinkfix injustice-2
        mgsvfix mgsdeltafix monster-hunter-rise monster-hunter-world mortal-kombat-1 mortal-kombat-11
        naruto-shippuden-ultimate-ninja-storm-4 naruto-x-boruto-ultimate-ninja-storm-connections nioh-complete-edition
        nioh2fix nioh3fix one-piece-pirate-warriors-3 oppw4fix palworld re5fix riseoftheroninfix samurai-warriors-4-dx
        samurai-warriors-4-ii samurai-warriors-5 sonic-racing-crossworlds stranger-of-paradise-final-fantasy-origin tekken-7
        tekken-8 the-king-of-fighters-xv warriors-orochi-3-ultimate warriors-orochi-4-ultimate watchdogsfix wildheartsfix
        wolongfix dragontweak-yakuza-0-director-s-cut
    '''.split(), 'online play'),
}
# The words were read and are harmless.
READ = {
    'apollo-justice-ace-attorney-trilogy': 'says it never changes game code',
    'p3rfix': '"tampering with mouse unregister" is its own mouse fix',
}
WORDS = re.compile(rb'tamper|integrity ?check|anti-?cheat|anti-?debug|denuvo|arxan|easyanti|battleye|module check|start_protected|for drm')
# Tags that ask the player to do something (AspectCard.note in AspectModsView.swift).
NOTES = {'set-window-mode', 'launcher-1920x1080-high', 'press-f9-to-zoom'}


def words(path):
    found = set()
    with zipfile.ZipFile(path) as z:
        for info in z.infolist():
            if info.filename.lower().endswith(('.asi', '.ini', '.md', '.txt')) and 'MelonLoader' not in info.filename:
                data = z.read(info)
                for text in (data.lower(), data.replace(b'\0', b'').lower()):
                    found |= {w.decode() for w in WORDS.findall(text)}
    return found


def fetch(entry, commit, folder):
    file = folder / (entry['id'] + '.zip')
    if not file.exists():
        url = f"https://raw.githubusercontent.com/{PROJECT}/{commit}/{urllib.parse.quote(entry['source']['path'])}"
        with urllib.request.urlopen(url, timeout=60) as r:
            file.write_bytes(r.read())
    data = file.read_bytes()
    if hashlib.sha256(data).hexdigest() != entry['source']['sha256']:
        sys.exit(f"{entry['id']}: not the archive the catalog names")
    return entry['id'], len(data), words(file)


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--clone', required=True)
    p.add_argument('--archives', required=True, type=pathlib.Path)
    p.add_argument('--commit', default='HEAD')
    a = p.parse_args()
    git = lambda *args: subprocess.run(['git', '-C', a.clone, *args], check=True, capture_output=True, text=True).stdout
    commit = git('rev-parse', a.commit).strip()
    catalog = json.loads(git('show', commit + ':AnyAspectRatioDecky/catalog.json'))
    if catalog['schema_version'] != 3:
        sys.exit('the catalog has a new format: read it first')
    ids = {m['id'] for m in catalog['mods']}
    for name, table in (('PROTECTION', PROTECTION), ('OTHER', OTHER), ('ONLINE', ONLINE), ('READ', READ)):
        if set(table) - ids:
            sys.exit(f'{name} names a mod the catalog no longer has: {sorted(set(table) - ids)}')
    left_out = {**PROTECTION, **OTHER, **ONLINE}
    keep = []
    for m in catalog['mods']:
        if m['id'] in left_out or m['steam_app_id'] in ('', '0'):
            continue   # app 0: a game that is not on Steam
        if m.get('offline_only') or m.get('launcher_replacement') or m.get('manual') or m['source']['kind'] != 'archive' or m['source'].get('archive_root'):
            sys.exit(f"{m['id']}: offline_only, launcher_replacement, manual or a new kind of source; read it first")
        keep.append(m)
    a.archives.mkdir(parents=True, exist_ok=True)
    with concurrent.futures.ThreadPoolExecutor(6) as pool:
        got = {i: (size, found) for i, size, found in pool.map(lambda m: fetch(m, commit, a.archives), keep)}
    new = {i: sorted(f) for i, (_, f) in got.items() if f and i not in READ}
    if new:
        sys.exit(f"these name a game's protection; read them first: {new}")
    mods = []
    for m in keep:
        source = m['source']
        out = {'id': m['id'], 'app': int(m['steam_app_id']), 'title': m['name'],
               'author': ', '.join(c['name'] for c in m.get('credits') or catalog['default_credits']),
               'path': source['path'], 'bytes': got[m['id']][0], 'sha256': source['sha256'], 'files': m['files'],
               'programs': [m['executable'], *m.get('executable_alternatives', [])],
               'dlls': sorted({d.strip().lower() for o in m['wine_dll_overrides'] for d in o.split('=')[0].split(',')})}
        if any(o.split('=')[1] != 'n,b' for o in m['wine_dll_overrides']):
            sys.exit(f"{m['id']}: a DLL order other than n,b")
        if source.get('destination'):
            out['folder'] = source['destination']
        if m.get('ini_file'):
            out['ini'] = m['ini_file']
        if m.get('ini_resolution'):
            out['sizes'] = m['ini_resolution']
        if m.get('ini_resolution_strings'):
            sys.exit(f"{m['id']}: a size written as one text; AspectIni has no rule for it")
        if m.get('mirror_destinations'):
            out['copies'] = m['mirror_destinations']
        if NOTES & set(m.get('display_tags', [])):
            out['notes'] = sorted(NOTES & set(m['display_tags']))
        mods.append(out)
    mods.sort(key=lambda m: m['title'].lower())
    if len({m['app'] for m in mods}) != len(mods):
        sys.exit('two mods for one game')
    target = pathlib.Path(__file__).resolve().parents[2] / 'app/Madeira/aspect-mods.json'
    lines = ',\n'.join(json.dumps(m, ensure_ascii=False) for m in mods)
    target.write_text('{"commit": "%s", "mods": [\n%s\n]}\n' % (commit, lines), encoding='utf-8')
    print(f"{len(mods)} mods of {len(catalog['mods'])}; left out: {len(PROTECTION)} protection, {len(OTHER)} other, "
          f"{len(ONLINE)} online, {sum(m['steam_app_id'] in ('', '0') for m in catalog['mods'])} not on Steam")


if __name__ == '__main__':
    main()
