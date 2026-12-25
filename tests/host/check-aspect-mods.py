#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Game details > Mods: the aspect ratio card (AspectMods.swift, AspectModsView.swift, aspect-mods.json).

Source checks (every host): the list (one mod per game, safe paths, no Steam file or program, https and one fixed
commit, nothing gen-aspect-mods.py leaves out), the project, the off switch and the texts in six languages.

Swift fixture (skipped without a compiler, required with --require-swift): a made-up mod through Add, a new size,
off, Remove, a wrong file and a clash. With --archives <folder> (gen-aspect-mods.py fills it) every listed mod's real
archive goes through the same steps; nothing in an archive is run.
"""
from pathlib import Path
import argparse, hashlib, importlib.util, json, re, shutil, subprocess, sys, tempfile, zipfile
from targets import main_project

parser = argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
parser.add_argument('--archives')
args = parser.parse_args()
sys.dont_write_bytecode = True
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += not condition


read = lambda path: path.read_text(encoding='utf-8')
core, card, page = read(app / 'AspectMods.swift'), read(app / 'AspectModsView.swift'), read(app / 'ModsView.swift')
archive, library = read(app / 'ModsArchive.swift'), read(app / 'Library.swift')
project = main_project(read(app.parent / 'Madeira.xcodeproj/project.pbxproj'))
data = json.loads(read(app / 'aspect-mods.json'))
mods = data['mods']
spec = importlib.util.spec_from_file_location('gen', root / 'build/tools/gen-aspect-mods.py')
gen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gen)

# 1. The list.
check(re.fullmatch('[0-9a-f]{40}', data['commit']) and len(mods) > 100, f'{len(mods)} mods at one fixed commit')
check(len({m['app'] for m in mods}) == len({m['id'] for m in mods}) == len(mods), 'one mod per game')
check(all(re.fullmatch('[0-9a-f]{64}', m['sha256']) and 0 < m['bytes'] < 200 << 20 and m['path'].endswith('.zip') for m in mods), 'each has its archive, size and SHA-256')
check(not {m['id'] for m in mods} & {*gen.PROTECTION, *gen.OTHER, *gen.ONLINE}, "no mod that skips a game's protection, brings the game's data or is for an online game")
paths = [p for m in mods for p in [m['path'], *m['files'], *m['programs'], *m.get('copies', []), *([m['ini']] if 'ini' in m else [])]]
check(all(p and not p.startswith('/') and '\\' not in p and ':' not in p and '..' not in p.split('/') for p in paths), 'every path stays inside its folder')
check(not any(re.search(r'(^|/)(steam_api|steamclient|tier0_s|vstdlib_s|gameoverlay)|\.(exe|bat|cmd|msi)$', f, re.I) for m in mods for f in m['files']), "no Steam file and no program among the files")
check(all('ini' in m and m['ini'] in m['files'] for m in mods if 'sizes' in m) and {s['kind'] for m in mods for s in m.get('sizes', [])} <= {'pixels', 'ratio'}, 'a size goes into a settings file the mod brings')
check({n for m in mods for n in m.get('notes', [])} <= set(re.findall(r'case "([a-z0-9-]+)": Text', card)), 'every note has its text')

# 2. The app.
for name, lines in (('AspectMods.swift', 4), ('AspectModsView.swift', 4), ('aspect-mods.json', 4)):
    check(sum(name in line for line in project.splitlines()) == lines, f'{name} is in the Xcode project')
check(core.index('try verify(archive, mod)') < core.index('try unpack(archive, files)'), 'the archive is checked before it is unpacked')
check('MadeiraConfig.flag("MADEIRA_ASPECT_MODS")' in card and 'env.MADEIRA_ASPECT_MODS' in read(root / 'build/tools/gen-config-catalog.py'), 'its off switch is env.MADEIRA_ASPECT_MODS = 0')
check('steamAppID: entry.runsOnWineLinux ? nil : entry.steamAppID, screen: ResolutionChoices.effective(entry.resolution)' in library, "the game's Steam number and size, not on Wine Linux")
check('AspectMods.remove(mod, store: store)' in page and 'mods.filter { $0.aspect == nil }' in page, 'Remove asks first, and the mod is not listed twice')
check(not re.search('BCD|bcd69', card + page + json.dumps(mods)), 'nothing shown names another app')
check(not re.search(r'^import (SwiftUI|UIKit)', core, re.M), 'AspectMods.swift is Foundation only')
strings_file = app / 'Localizable.xcstrings'
if strings_file.exists():
    strings = json.loads(read(strings_file))['strings']
    keys = {re.sub(r'\\\((?:[^()]|\([^()]*\))*\)', '%@', k) for k in re.findall(r'(?:Text|Label)\("((?:[^"\\]|\\\((?:[^()]|\([^()]*\))*\))*)"', card)}
    missing = [k for k in sorted(keys) for l in ('de', 'es', 'ko', 'pt-BR', 'ru', 'zh-Hans')
               if not strings.get(k, {}).get('localizations', {}).get(l, {}).get('stringUnit', {}).get('value')]
    check(len(keys) > 12 and not missing, f'{len(keys)} texts in six languages' + (f' (missing: {missing[:4]})' if missing else ''))
else:
    print('SKIP: no Localizable.xcstrings here')

# 3. The Swift fixture.
compiler = shutil.which('swiftc')
if not compiler or not shutil.which('unzip'):
    print('SKIP: needs swiftc and unzip')
    failures += args.require_swift
else:
    with tempfile.TemporaryDirectory(prefix='madeira-aspect-') as directory:
        work = Path(directory)
        with zipfile.ZipFile(work / 'small.zip', 'w') as z:
            for name, text in (('dinput8.dll', 'proxy'), ('Fix.asi', 'plugin'), ('readme.txt', 'read me'),
                               ('Fix.ini', '[Resolution]\r\nWidth = 1280 ; px\r\nHeight = 800\r\n[Shape]\r\nX=16.0\r\nY=9.0\r\n')):
                z.writestr(name, text)
        packed = (work / 'small.zip').read_bytes()
        small = {'id': 'small', 'app': 1, 'title': 'Small Fix', 'author': 'Someone', 'path': 'Small/small.zip', 'bytes': len(packed),
                 'sha256': hashlib.sha256(packed).hexdigest(), 'files': ['Bin/dinput8.dll', 'Bin/Fix.asi', 'Bin/Fix.ini'], 'folder': 'Bin',
                 'programs': ['Bin/other.exe', 'Bin/Game.exe'], 'dlls': ['dinput8'], 'ini': 'Bin/Fix.ini', 'copies': ['Remaster/Bin', 'Not/There'],
                 'sizes': [{'section': 'Resolution', 'width': 'Width', 'height': 'Height', 'kind': 'pixels'},
                           {'section': 'Shape', 'width': 'X', 'height': 'Y', 'kind': 'ratio'}]}
        (work / 'small.json').write_text(json.dumps({'commit': 'x', 'mods': [small, {**small, 'id': 'newer'}]}))
        build = subprocess.run([compiler, '-O', '-swift-version', '5', str(app / 'ModsCore.swift'), str(app / 'AspectMods.swift'),
                                str(root / 'tests/host/aspect-mods/main.swift'), '-o', str(work / 'aspect')], capture_output=True, text=True)
        check(build.returncode == 0, 'the fixture compiles' + ('' if build.returncode == 0 else '\n' + build.stderr[-3000:]))
        runs = [('a made-up mod', work / 'small.json', 'small')]
        if args.archives:
            for part in range(4):
                (work / f'part{part}').mkdir()
                (work / f'part{part}.json').write_text(json.dumps({**data, 'mods': mods[part::4]}))
                runs.append((f'the real archives, part {part + 1} of 4', work / f'part{part}.json', str(Path(args.archives).resolve())))
        started = [(label, what, subprocess.Popen([str(work / 'aspect'), str(path), str(path.with_suffix('') if what != 'small' else work), what],
                                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True))
                   for label, path, what in (runs if build.returncode == 0 else [])]
        for label, what, process in started:
            out = process.communicate(timeout=900)[0]
            print(''.join(f'  {line}\n' for line in out.splitlines() if not line.startswith('PASS') or what != 'small'), end='')
            check(process.returncode == 0 and 'ALL PASS' in out, f"{label}: {out.count('PASS: ')} checks pass")

print('FAIL' if failures else 'PASS')
sys.exit(1 if failures else 0)
