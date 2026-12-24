#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(hunt-page-state) Pages that kept showing an old state.

Find on Steam (SteamSearchView's search task) and the Downloads list (NewLookDownloads' compare-and-publish lines)
are cut from the app's source and run with small stand-ins. The pinch on the covers is SwiftUI's own gesture:
STRUCTURE ONLY for that case. Without swiftc the test fails.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
library = (app / 'Library.swift').read_text()
look = (app / 'NewLook.swift').read_text()


def cut(text, start, end):
    assert text.count(start) == 1, start
    i = text.index(start) + len(start)
    return text[i:text.index(end, i)]


search = cut(library, '            .task(id: submitted) {\n', '\n            }\n        }\n    }\n}\n')
publish = cut(look, '        // The badge: every running or waiting download\'s bytes together.\n', '        if badge != self.badge')
publish = publish[publish.index('        let ids = '):]
fixture = r'''
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
enum HuntPageState { static let on = true }
func L(_ s: String) -> String { s }
struct SteamMatch { let name: String }
enum SteamCatalog {
    /// A request that takes a while; cancelled, it throws what URLSession throws (oleb.net/2022/cancellation-forms).
    static func search(_ text: String) async throws -> [SteamMatch] {
        do { try await Task.sleep(nanoseconds: 150_000_000) } catch {
            // URLSessionTask.cancel() returns at once; the task ends a moment later, from the session's own queue (Apple).
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { c.resume() }
            }
            throw URLError(.cancelled)
        }
        if text == "offline" { throw URLError(.notConnectedToInternet) }
        return [SteamMatch(name: text)]
    }
}
@MainActor final class Page {
    var submitted = "", loading = false, error: String?, results: [SteamMatch] = []
    private var running: Task<Void, Never>?
    /// SwiftUI's task(id:): a new id cancels the running task and starts another.
    func submit(_ text: String) { submitted = text; running?.cancel(); running = Task { await self.task() } }
    func settle() async { try? await Task.sleep(nanoseconds: 400_000_000) }
    private func task() async {
SEARCH
    }
}
struct Row: Identifiable { let id: String; let title: String; let done: UInt64; let total: UInt64; let state: String; var phase = "" }
@MainActor final class Downloads {
    var rows: [Row] = []
    func publish(_ list: [Row]) {
PUBLISH
    }
}
@main struct Main {
    @MainActor static func main() async {
        func say(_ name: String, _ ok: Bool) { print((ok ? "PASS: " : "FAIL: ") + name) }
        let page = Page()
        page.submit("Port"); try? await Task.sleep(nanoseconds: 50_000_000)
        page.submit("Portal"); try? await Task.sleep(nanoseconds: 50_000_000)
        let during = page.loading && page.error == nil
        await page.settle()
        say("Find on Steam: a second search leaves no error of the first", during && page.error == nil && !page.loading && page.results.map(\.name) == ["Portal"])
        page.submit("Half"); try? await Task.sleep(nanoseconds: 50_000_000)
        page.submit("  "); await page.settle()
        say("Find on Steam: an empty search ends the spinner and shows no error", !page.loading && page.error == nil)
        page.submit("offline"); await page.settle()
        say("Find on Steam: a real failure is still shown", page.error != nil && !page.loading)
        let list = Downloads()
        func row(_ phase: String, _ done: UInt64, _ total: UInt64, _ title: String = "Portal") -> Row {
            Row(id: "steam:400", title: title, done: done, total: total, state: "Downloading", phase: phase)
        }
        list.publish([row("downloading", 100, 100)]); list.publish([row("finishing", 100, 100)])
        say("Downloads: the last step shows when all bytes are here", list.rows.first?.phase == "finishing")
        list.publish([row("downloading", 0, 0)]); list.publish([row("checking", 0, 0)])
        say("Downloads: the file check shows before its first byte", list.rows.first?.phase == "checking")
        list.publish([row("preparing", 0, 0, "Steam 400")]); list.publish([row("preparing", 0, 900, "Portal")])
        say("Downloads: a name and a size that arrive later show", list.rows.first?.title == "Portal" && list.rows.first?.total == 900)
    }
}
'''.replace('SEARCH', search).replace('PUBLISH', publish)
failures = 0
compiler = os.environ.get('SWIFTC') or shutil.which('swiftc')
assert compiler, 'swiftc is required'
with tempfile.TemporaryDirectory(prefix='hunt-page-state-') as d:
    src = Path(d) / 'Fixture.swift'
    src.write_text(fixture)
    subprocess.run([compiler, '-swift-version', '5', '-parse-as-library', str(src), '-o', str(Path(d) / 'run')], check=True)
    out = subprocess.run([str(Path(d) / 'run')], capture_output=True, text=True, timeout=30)
    print(out.stdout, end='')
    failures += out.stdout.count('FAIL: ') + (out.returncode != 0) + (out.stdout.count('PASS: ') + out.stdout.count('FAIL: ') != 6)

grid = look[look.index('struct NewLookLibraryPage: View'):look.index('@MainActor final class LibrarySelect')]
ok = '@GestureState private var pinching = false' in grid and '.updating($pinching) { _, now, _ in now = true }' in grid \
    and 'if HuntPageState.on, !now, pinch != nil { pinch = nil; pinchEnded = Date() }' in grid
print(('PASS: ' if ok else 'FAIL: ') + 'covers: a pinch that iOS calls off is over (structure only)')
failures += 0 if ok else 1
print('check-hunt-page-state: ' + ('FAIL' if failures else 'PASS'))
sys.exit(1 if failures else 0)
