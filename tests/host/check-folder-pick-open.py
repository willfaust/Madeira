#!/usr/bin/env python3
"""folder-pick-open: which App ID the folder picker is told, and that every folder picker of the app asks for it."""
import pathlib, re, shutil, subprocess, sys, tempfile
root = pathlib.Path(__file__).resolve().parents[2] / 'app/Madeira'
src = (root / 'ExternalDrives.swift').read_text()
rule = re.search(r'    nonisolated static func target\(.*?\n    }\n', src, re.S)
assert rule, 'the rule is gone'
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
    main.write_text('enum R {\n' + rule.group(0) + '}\n' + '''
precondition(R.target(appID: "a.b", bundleID: "a.b") == nil)
precondition(R.target(appID: "a.c", bundleID: "a.b") == "a.c")
precondition(R.target(appID: "a.*", bundleID: "a.b") == nil)
precondition(R.target(appID: nil, bundleID: "a.b") == nil)
precondition(R.target(appID: "a.c", bundleID: nil) == nil)
print("rule OK")
''')
    subprocess.run([swiftc, '-o', d + '/t', str(main)], check=True)
    subprocess.run([d + '/t'], check=True)
print('check-folder-pick-open: OK')
