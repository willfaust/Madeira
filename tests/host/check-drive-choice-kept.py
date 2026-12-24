#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""drive-choice-kept: Settings changed while a slow external drive is still opening stay as the player left them. The real
ExternalDrives class runs on temporary folders with the stand-ins of check-external-late-drives.py. No network."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]; app = root / 'app/Madeira'
read = lambda p: p.read_text(encoding='utf-8')
stubs = read(Path(__file__).with_name('check-external-late-drives.py')).split("STUBS = r'''")[1].split("'''")[0]
MAIN = r'''
import Foundation
@main struct Main {
    static func main() { setvbuf(stdout, nil, _IOLBF, 0); Task { @MainActor in await go(); exit(0) }; RunLoop.main.run() }
    @MainActor static func go() async {
        let d = ExternalDrives.shared, second = base.appendingPathComponent("second"), third = base.appendingPathComponent("third")
        func say(_ ok: Bool, _ s: String) { print((ok ? "PASS: " : "FAIL: ") + s) }
        func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        @Sendable func off(_ f: @escaping @Sendable () -> Void) async { await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in Thread { f(); c.resume() }.start() } }
        for url in [disk, second, third] { await off { try! ExternalDrives.shared.add(url) } }
        func id(_ name: String) -> UUID { d.folders.first { $0.name == name }!.id }
        func open() -> () async -> Void {
            let before = LogStore.shared.count("links done"); ExternalDrives.mountAllAtLaunch()
            return { while LogStore.shared.count("links done") == before { await nap(0.05) }; await nap(0.1) }
        }
        /// The drives open anew, each slowly; `change` comes from Settings while the first one is at it.
        func reopen(_ change: () -> Void) async {
            for folder in d.folders { try? FileManager.default.moveItem(at: base.appendingPathComponent(folder.name), to: base.appendingPathComponent(folder.name + "-away")) }
            await open()()
            for folder in d.folders { try? FileManager.default.moveItem(at: base.appendingPathComponent(folder.name + "-away"), to: base.appendingPathComponent(folder.name)) }
            delay = 500_000
            let done = open()
            await nap(0.25); change(); await done(); delay = 0
        }
        func saved() -> [ExternalFolder] { (try? JSONDecoder().decode([ExternalFolder].self, from: Data(contentsOf: LibraryModel.documents.appendingPathComponent("madeira-external.json")))) ?? [] }
        MadeiraConfig.off = ["MADEIRA_EXTERNAL_LATE_DRIVES"]
        await reopen { d.setSteamInstalls(id("second")) }
        say(d.folders.first { $0.steamInstalls == true }?.name == "second" && saved().first { $0.steamInstalls == true }?.name == "second", "the place chosen for Steam games stays")
        say(d.mounted.count == 3, "and every drive opens")
        await reopen { d.remove(id("disk")) }
        say(d.folders.map(\.name) == ["second", "third"] && saved().count == 2, "a drive removed while it opened stays removed (\(d.folders.map(\.name).joined(separator: ", ")))")
        say(d.mounted.count == 2 && (try? FileManager.default.destinationOfSymbolicLink(atPath: ExternalDrives.linkRoot.appendingPathComponent("disk").path)) == nil, "with no way left to it, and the others open")
        exit(0)
    }
}
'''
if not shutil.which('swiftc') or not sys.platform.startswith('linux'): print('SKIP: runs on Linux with a Swift compiler'); sys.exit(0)
with tempfile.TemporaryDirectory(prefix='madeira-dck-') as tmp:
    tmp = Path(tmp); ed = read(app / 'ExternalDrives.swift'); work = tmp / 'work'
    parts = {'Drives': 'import Foundation\nimport Glibc\n' + ed[ed.index('struct ExternalFolder: Codable'):ed.index('/// Games already on an external folder: the programs')],
             'Storage': read(app / 'ExternalStorage.swift'), 'KV': read(next(p for p in sorted(app.glob('*.swift')) if 'struct SteamKeyValues' in read(p))), 'Stubs': stubs, 'Main': MAIN}
    for name, text in parts.items(): (tmp / f'{name}.swift').write_text(text, encoding='utf-8')
    for name in ('disk', 'second', 'third', 'Documents/wine/drive_c'): (work / name).mkdir(parents=True)
    built = subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', '-o', str(tmp / 'run')] + [str(tmp / f'{n}.swift') for n in parts], capture_output=True, text=True)
    if built.returncode: print('FAIL: the drive code compiles\n' + built.stderr[-4000:]); sys.exit(1)
    run = subprocess.run([str(tmp / 'run'), str(work)], capture_output=True, text=True, timeout=60, env=dict(os.environ, SWIFT_BACKTRACE='enable=no'))
    print(run.stdout, end='')
    ended = run.returncode == 0 and run.stdout.count('PASS: ') + run.stdout.count('FAIL: ') == 4
    if not ended: print('FAIL: Madeira ended in the middle: ' + (run.stderr.strip().splitlines() or ['no message'])[0][:300])
    ok = ended and 'FAIL: ' not in run.stdout
print('check-drive-choice-kept: ' + ('PASS' if ok else 'FAILED')); sys.exit(not ok)
