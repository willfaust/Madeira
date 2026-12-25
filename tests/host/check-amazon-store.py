#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host checks for the Amazon Games store (docs/AMAZON.md). Never contacts Amazon.

1. The source: licence headers and credits, the Xcode project, every screen that
   lists stores, the Keychain item, nothing private in a log line.
2. The behaviour: builds the production store (sign-in, service calls, manifest,
   downloads, library) with stand-ins for Apple's frameworks and for Amazon
   (tests/host/amazon_store_harness.swift) and drives sign-in, install, pause,
   update, repair, cancel, uninstall and sign-out with made-up builds signed
   with a key made for the run.
Needs swiftc, openssl and python3; without swiftc only part 1 runs.
"""
from pathlib import Path
import base64, hashlib, json, lzma, os, re, shutil, struct, subprocess, sys, tempfile
from targets import main_project

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += not condition


read = lambda name: (app / name).read_text(encoding='utf-8')
adapted = ['SwiftAmazon/AmazonAuth.swift', 'SwiftAmazon/AmazonAPI.swift', 'SwiftAmazon/AmazonManifest.swift']
sources = adapted + ['AmazonLibrary.swift', 'AmazonGames.swift']
project = main_project((app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text())
for name in sources:
    text = read(name)
    require(text.startswith('// SPDX-License-Identifier: GPL-3.0-or-later'), f'{name}: licence header')
    require(project.count(f'/* {name} in Sources */') == 2, f'{name}: in the Xcode project sources')
    code = '\n'.join(l for l in text.splitlines() if not l.lstrip().startswith('//'))
    require('BCD' not in code and 'thebcd69' not in code, f'{name}: no outside project named in the code or its texts')
    for line in code.splitlines():
        if 'AmazonLog.event' in line and re.search(r'\\\((?:\w+\.)*(token|accessToken|refreshToken|code|serial|url|base|name|accountName|userID|entitlement\w*)\b', line):
            require(False, f'{name}: nothing private in a log line: {line.strip()[:90]}')
for name in adapted:
    head = read(name)[:1500]
    require('The Porthole authors' in head and 'commit 99ec315' in head and 'thebcd69' in head and 'Modified' in head, f'{name}: credits its origin and says what changed')
notices = (root / 'THIRD-PARTY-NOTICES.md').read_text(encoding='utf-8')
require('app/Madeira/SwiftAmazon/' in notices, 'THIRD-PARTY-NOTICES.md names the Amazon files')
key = re.search(r'amazonPublicKey = Data\(base64Encoded: """\n(.*?)"""', read(adapted[2]), re.S).group(1)
require(hashlib.sha256(base64.b64decode(re.sub(r'[\s\\]', '', key))).hexdigest() == 'de41d1ea6d6f2f542adaf512f20282412ed344868f7c61e174e5a83b901a0c43', 'the manifest key is the one Amazon signs with (as in Nile and Porthole)')

library, look, pages, storage, content = map(read, ['Library.swift', 'NewLook.swift', 'SettingsPages.swift', 'StorageManager.swift', 'ContentView.swift'])
for text, what, needles in [
    (library, 'Library', ['var amazonProductID: String?', 'entry.amazonProductID != nil && $0.amazonProductID == entry.amazonProductID', 'func upsertAmazon(', 'func removeAmazon(',
                          'AmazonEntrySection(entry: $entry)', 'if AmazonLibrary.shared.downloads[product] != nil {', '"itch", "amazon", "users"]']),
    (look, 'Stores, Downloads and Search', ['case .amazon: AmazonGamesSection(search: ""', 'case .amazon: AmazonLibrary.shared.pause(row.key)', 'case .amazon: AmazonLibrary.shared.install(row.key)',
                                            'case .amazon: AmazonLibrary.shared.cancel(row.key)', 'AmazonGameSheet(productID: game.key, open: opened)', 'case .amazon: return AmazonLibrary.enabled',
                                            '&& entry.amazonProductID == nil']),
    (pages, 'Settings', ['case .amazon: AmazonSettingsSection(open: { sheet = $0 })', 'case .amazonSignIn: AmazonSignInView()', '.ea, .amazon, .xbox]']),
    (storage, 'Storage', ['case amazon(String)', '"amazon/"', 'AmazonLibrary.shared.uninstall(key)', 'e.amazonProductID == nil', '("Amazon Games", AmazonLibrary.installRoot)']),
    (content, 'ContentView', ['AmazonLibrary.shared.sessionChanged(active: true)', 'case .amazonSignIn: AmazonSignInView()', 'entry.amazonProductID != nil { startWineLinuxCustomEntry(entry); return }']),
    (read('SteamGames.swift'), 'pull to refresh', ['AmazonLibrary.shared.refreshLibrary(interactive: true)']),
    (read('BatchMove.swift'), 'Move to', ['AmazonLibrary.shared.installed[id] != nil']),
    (read('GameSetupShare.swift'), 'shared setups leave the id out', ['"amazonProductID"']),
    (read('ConfigCatalog.generated.swift'), 'All settings', ['key: "env.MADEIRA_AMAZON"']),
    (read('AmazonGames.swift'), 'the sign-in page', ['config.websiteDataStore = .nonPersistent()', 'decisionHandler(.cancel)']),
    (read(adapted[0]), 'the Keychain item', ['kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly', 'kSecAttrSynchronizable as String: false'])]:
    for needle in needles:
        require(needle in text, f'{what}: {needle}')
require('SteamSignIn.flag("MADEIRA_AMAZON", default: true)' in read('AmazonLibrary.swift'), 'on by default, off with env.MADEIRA_AMAZON = 0')
docs = (root / 'docs/AMAZON.md').read_text(encoding='utf-8')
require('Porthole' in docs and 'env.MADEIRA_AMAZON = 0' in docs and 'check-amazon-store.py' in docs, 'docs/AMAZON.md: origin, off line, this check')

if not os.path.exists(SWIFTC) or not shutil.which('openssl'):
    print('SKIP: the behaviour part needs swiftc and openssl'); sys.exit(bool(failures))


# Made-up builds in Amazon's own format.
def varint(n):
    out = b''
    while True:
        out += bytes([n & 127 | (128 if n > 127 else 0)]); n >>= 7
        if not n: return out
def num(field, n): return varint(field << 3) + varint(n)
def data(field, b): return varint(field << 3 | 2) + varint(len(b)) + b
def signed(raw, key, packed=True):
    (tmp / 'raw').write_bytes(raw)
    sig = subprocess.run(['openssl', 'dgst', '-sha256', '-sign', str(key), str(tmp / 'raw')], capture_output=True, check=True).stdout
    header = data(1, num(1, 1 if packed else 0)) + data(3, num(1, 0) + data(2, sig))
    return struct.pack('>I', len(header)) + header + (lzma.compress(raw) if packed else raw)
def build(name, files, expect, dirs=()):
    folder = tmp / 'builds' / name; (folder / 'files').mkdir(parents=True)
    package, names = data(1, b'game'), {}
    for path, body in files:
        digest = hashlib.sha256(body).digest(); (folder / 'files' / digest.hex()).write_bytes(body); names[path] = digest.hex()
        package += data(2, data(1, path.encode()) + data(2, b'0644') + num(3, len(body)) + data(5, num(1, 0) + data(2, digest)))
    for d in dirs: package += data(3, data(1, d.encode()))
    raw = data(1, package) + data(1, data(1, b'second') + data(2, data(1, b'ignored')))
    (folder / 'manifest.proto').write_bytes(signed(raw, key1))
    (folder / 'expect.json').write_text(json.dumps({new: names[old] for old, new in expect.items()}))
    return raw


with tempfile.TemporaryDirectory() as d:
    tmp = Path(d); (tmp / 'builds').mkdir()
    key1, key2 = tmp / 'k1.pem', tmp / 'k2.pem'
    for k in (key1, key2): subprocess.run(['openssl', 'genrsa', '-out', str(k), '2048'], capture_output=True, check=True)
    public = subprocess.run(['openssl', 'rsa', '-in', str(key1), '-pubout', '-outform', 'DER'], capture_output=True, check=True).stdout
    big = b''.join(hashlib.sha256(bytes([i % 251, i // 251])).digest() for i in range(20000))     # 640 KB: ten pieces of the harness's size
    fuel = b'{ "SchemaVersion": 2, "Main": { "Command": ".\\\\bin\\\\game.exe", "Args": ["-w", "two words"], "WorkingSubdirOverride": "BIN" } }'
    same = b'the same text twice'
    one = [('fuel.json', fuel), ('Bin\\Game.exe', b'MZ one' * 900), ('Data\\big.pak', big), ('Data\\readme.txt', b'read me' * 500), ('data\\copy1.txt', same), ('DATA\\copy2.txt', same), ('empty.dat', b'')]
    raw = build('one', one, {'fuel.json': 'fuel.json', 'Bin\\Game.exe': 'Bin/Game.exe', 'Data\\big.pak': 'Data/big.pak', 'Data\\readme.txt': 'Data/readme.txt',
                             'data\\copy1.txt': 'Data/copy1.txt', 'DATA\\copy2.txt': 'Data/copy2.txt', 'empty.dat': 'empty.dat'}, ['Saves'])
    two = [('fuel.json', fuel), ('Bin\\Game.exe', b'MZ two' * 900), ('Data\\big.pak', big[:-32] + bytes(32)), ('Data\\readme.txt', b'read me' * 500), ('Data\\Copy1.txt', same + b'!'), ('new.txt', b'new')]
    build('two', two, {'fuel.json': 'fuel.json', 'Bin\\Game.exe': 'Bin/Game.exe', 'Data\\big.pak': 'Data/big.pak', 'Data\\readme.txt': 'Data/readme.txt',
                       'Data\\Copy1.txt': 'Data/Copy1.txt', 'new.txt': 'new.txt'}, ['Saves'])
    build('unsafe', [('..\\..\\evil.txt', b'no')], {})
    good = signed(raw, key1, packed=False)
    (tmp / 'builds/plain.proto').write_bytes(good)
    (tmp / 'builds/tampered.proto').write_bytes(good.replace(b'fuel.json', b'evil.json'))
    (tmp / 'builds/otherkey.proto').write_bytes(signed(raw, key2))
    (tmp / 'builds/huge-length.proto').write_bytes(signed(varint(1 << 3 | 2) + varint(2 ** 63 + 5) + b'abc', key1))

    # The production files, with small pieces, short waits, the run's own key and the stand-ins instead of Apple's frameworks.
    swift = []
    def swap(text, old, new):
        global failures
        if old not in text: require(False, 'harness: source changed near ' + old[:60])
        return text.replace(old, new)
    for name in sources[:-1]:
        text = re.sub(r'^import (CryptoKit|Security|Compression|UIKit)\n', '', read(name), flags=re.M)
        text = text.replace('import Foundation\n', 'import Foundation\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n')
        if name.endswith('AmazonAuth.swift'):
            at = text.index('enum AmazonNetwork {'); text = text[:at] + text[text.index('\n}\n', at) + 3:]
        if name.endswith('AmazonAPI.swift'):
            text = swap(text, 'pieceBytes: UInt64 = 16 * 1024 * 1024', 'pieceBytes: UInt64 = 64 * 1024')
            text = swap(text, 'retryDelay: UInt64 = 1_000_000_000', 'retryDelay: UInt64 = 1_000_000')
            at = text.index('        guard let values = try? url.resourceValues'); text = text[:at] + '        return 1 << 40\n' + text[text.index('    }\n', text.index('return max(important', at)):]
        if name.endswith('AmazonManifest.swift'):
            text = re.sub(r'(amazonPublicKey = Data\(base64Encoded: """\n).*?(\n\s*""")', lambda m: m.group(1) + '        ' + base64.b64encode(public).decode() + m.group(2), text, flags=re.S)
        out = tmp / Path(name).name; out.write_text(text); swift.append(str(out))
    binary = tmp / 'amazon'
    made = subprocess.run([SWIFTC, '-swift-version', '5', '-o', str(binary), str(root / 'tests/host/amazon_store_harness.swift')] + swift, capture_output=True, text=True)
    if made.returncode:
        print('FAIL: the harness does not build\n' + '\n'.join(l for l in made.stderr.splitlines() if 'error' in l)[:4000]); sys.exit(1)
    env = dict(os.environ, HOME=str(tmp / 'home'), XDG_DATA_HOME=str(tmp / 'home/data'), CFFIXED_USER_HOME=str(tmp / 'home')); (tmp / 'home').mkdir()
    try:
        ran = subprocess.run([str(binary), str(tmp / 'builds'), str(tmp / 'scratch')], capture_output=True, text=True, env=env, timeout=150)
        print(ran.stdout + ran.stderr[-1500:]); failures += ran.returncode != 0
    except subprocess.TimeoutExpired as e:
        print((e.stdout or b'').decode()); require(False, 'the harness ended in time')

print('\nAll Amazon store checks passed.' if failures == 0 else f'\n{failures} Amazon store check(s) failed.')
sys.exit(1 if failures else 0)
