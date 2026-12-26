#!/usr/bin/env python3
"""The "Memory+ is off" notice (EntitlementChecker.swift, MemoryPlusNotice): shown only on a copy that is
really signed without Increased Memory Limit, once per app run, and Play always goes on from it.
The rule is compiled from the app's own source; the wiring is read. Needs swiftc (or $SWIFTC)."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
source = (app / 'EntitlementChecker.swift').read_text(encoding='utf-8')
content = (app / 'ContentView.swift').read_text(encoding='utf-8')
fails = 0


def ok(good, what):
    global fails
    print(('PASS: ' if good else 'FAIL: ') + what)
    fails += not good


rule = re.search(r'    static func due\(.*?\n    \}\n', source, re.S)
ok(rule is not None, 'the rule is there')
ok(content.count('LibraryView(play: { playFromLibrary($0) }') == 1, 'Play in the library goes through the notice')
play = re.search(r'private func playFromLibrary.*?\n    \}\n', content, re.S)
ok(play is not None and 'MemoryPlusNotice.take()' in play.group(0) and 'else { launchLibraryEntry(entry) }' in play.group(0),
   'without the notice the game starts at once')
ok(content.count('playFromLibrary(') == 2, 'shortcuts, test runs and held games do not ask')
host = source[source.index('struct MemoryPlusNoticeHost'):source.index('struct MemoryPlusSteps')]
ok(host.count('start(entry)') == 3, 'Play, Play and Don\'t Show Again and the steps page all start the game')
ok('MADEIRA_MEMORY_PLUS_NOTICE' in source, 'the off switch is read')

swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
if rule and os.path.exists(swiftc):
    test = 'enum N {\n' + rule.group(0) + '''}
var bad = 0
for bits in 0..<64 {
    let b = (0..<6).map { bits >> $0 & 1 == 1 }
    let got = N.due(enabled: b[0], readable: b[1], increasedMemory: b[2], onMac: b[3], hidden: b[4], shownThisRun: b[5])
    if got != (bits == 0b000011) { bad += 1; print("wrong for", b) }
}
print(bad == 0 ? "RULE OK" : "RULE BAD")
'''
    with tempfile.TemporaryDirectory() as folder:
        file = Path(folder) / 'main.swift'
        file.write_text(test)
        build = subprocess.run([swiftc, '-o', folder + '/t', str(file)], capture_output=True, text=True)
        run = subprocess.run([folder + '/t'], capture_output=True, text=True) if build.returncode == 0 else build
        ok('RULE OK' in run.stdout, 'only switch on + readable + no Memory+ asks (all 64 cases)' + run.stderr[-400:])
else:
    print('SKIP: swiftc not found, the rule was not run')

print('FAIL' if fails else 'PASS')
sys.exit(1 if fails else 0)
