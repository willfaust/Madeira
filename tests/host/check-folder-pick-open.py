#!/usr/bin/env python3
"""folder-pick-open: which App ID the folder picker is told, and that every folder picker of the app asks for it."""
import pathlib, re, shutil, subprocess, sys, tempfile
root = pathlib.Path(__file__).resolve().parents[2] / 'app/Madeira'
src = (root / 'ExternalDrives.swift').read_text()
rule = re.search(r'    nonisolated static func target\(.*?\n    }\n', src, re.S)
assert rule, 'the rule is gone'
signed = re.search(r'    nonisolated static func signedAppID\(.*?\n    }\n', src, re.S)
assert signed, 'the signature rule is gone (folder-pick-signed)'
begin = src[src.index('static func begin()'):src.index('static func end()')]
assert 'signedAppID(signature:' in begin and begin.count('LogStore.shared.log("[folder-pick]') == 2, 'begin() must ask the signature and always log'
for name in ('ExternalDrives.swift', 'AutoTest.swift'):
    text = (root / name).read_text()
    state = re.search(r'\.fileImporter\(isPresented: \$(\w+), allowedContentTypes: \[\.folder\]\)', text).group(1)
    sets = re.findall(r'(FolderPickIdentity\.begin\(\); )?' + state + r' = true', text)
    assert sets and all(sets), f'{name}: a picker opens without begin()'
    assert re.search(r'onChange\(of: ' + state + r'\).*FolderPickIdentity\.end\(\)', text), f'{name}: no end()'
swiftc = shutil.which('swiftc') or next((p for p in ('/root/tools/swift/usr/bin/swiftc', '/root/.local/share/swiftly/bin/swiftc') if pathlib.Path(p).exists()), None)
if not swiftc:
    print('check-folder-pick-open: source OK, rule not run (no swiftc)'); sys.exit(0)
with tempfile.TemporaryDirectory() as d:
    main = pathlib.Path(d) / 'main.swift'
    main.write_text('enum R {\n' + rule.group(0) + signed.group(0) + '}\n' + '''
precondition(R.target(appID: "a.b", bundleID: "a.b") == nil)
precondition(R.target(appID: "a.c", bundleID: "a.b") == "a.c")
precondition(R.target(appID: "a.*", bundleID: "a.b") == nil)
precondition(R.target(appID: nil, bundleID: "a.b") == nil)
precondition(R.target(appID: "a.c", bundleID: nil) == nil)
let sig: [String: Any] = ["application-identifier": "ABCDE12345.a.c"]
precondition(R.signedAppID(signature: sig, profile: nil) == "a.c")                 // no profile in the app: this was the gap
precondition(R.signedAppID(signature: sig, profile: "a.b") == "a.c")               // iOS goes by the signature
precondition(R.signedAppID(signature: ["application-identifier": "ABCDE12345.*"], profile: "a.d") == "a.d")
precondition(R.signedAppID(signature: ["application-identifier": "ABCDE12345"], profile: nil) == nil)
precondition(R.signedAppID(signature: [:], profile: "a.d") == "a.d" && R.signedAppID(signature: nil, profile: nil) == nil)
precondition(R.target(appID: R.signedAppID(signature: sig, profile: nil), bundleID: "a.c") == nil)
print("rule OK")
''')
    subprocess.run([swiftc, '-o', d + '/t', str(main)], check=True)
    subprocess.run([d + '/t'], check=True)
print('check-folder-pick-open: OK')
