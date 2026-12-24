#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""workshop-browse-order: in Workshop › Browse only the list chosen last is shown, whichever answer comes first.
load(reset:) is cut out of SteamWorkshop.swift and run against a stand-in Steam. No network."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
text = (root / 'app/Madeira/SteamWorkshop.swift').read_text(encoding='utf-8')
view = text[text.index('struct SteamWorkshopBrowseView: View {'):]
load = view[view.index('    private func load(reset: Bool) async {'):]
load = load[:load.index('\n    }\n') + 7].replace('private func', 'func', 1)
turn = '    var turn = 0\n' if '@State private var turn = 0' in view else ''

MAIN = r'''
import Foundation
var failures = 0, off = false
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failures += 1 } }
enum MadeiraConfig { static func flag(_ name: String) -> Bool { !off } }
struct Slow: Error {}
enum SteamSignIn { static func message(_ error: Error) -> String { "Steam did not answer." } }
enum Order { case trend, recent, search }
struct Item { let id: Int }
struct Page { var items: [Item]; var total: Int }
final class SteamWorkshopModel {
    struct Refused: LocalizedError { var errorDescription: String? }
    var waiting: [Order: CheckedContinuation<Page, Error>] = [:]
    @MainActor func browse(_ app: UInt32, order: Order, text: String, page: UInt32) async throws -> Page {
        try await withCheckedThrowingContinuation { waiting[order] = $0 }
    }
}
@MainActor final class View {
    let model = SteamWorkshopModel(), appID: UInt32 = 1
    var order = Order.trend, search = "", items: [Item] = [], total = 0, page: UInt32 = 0, loading = false, failure: String?
TURN
LOAD
}
@main struct Main {
    /// Trend is asked for, then Most Recent is chosen while the first answer is still on its way.
    @MainActor static func run(trendFirst: Bool, trendFails: Bool) async -> View {
        let view = View()
        let first = Task { await view.load(reset: true) }
        while view.model.waiting[.trend] == nil { await Task.yield() }
        view.order = .recent
        let second = Task { await view.load(reset: true) }
        while view.model.waiting[.recent] == nil { await Task.yield() }
        func answer(_ order: Order) async {
            if order == .recent { view.model.waiting[.recent]!.resume(returning: Page(items: [Item(id: 7), Item(id: 8)], total: 2)); await second.value }
            else {
                if trendFails { view.model.waiting[.trend]!.resume(throwing: Slow()) }
                else { view.model.waiting[.trend]!.resume(returning: Page(items: [Item(id: 1), Item(id: 2)], total: 90)) }
                await first.value
            }
        }
        await answer(trendFirst ? .trend : .recent)
        if trendFirst, !off { check(view.loading && view.items.isEmpty, "the old answer is dropped and the new list still loads") }
        await answer(trendFirst ? .recent : .trend)
        return view
    }
    @MainActor static func main() async {
        for trendFirst in [true, false] {
            let view = await run(trendFirst: trendFirst, trendFails: false)
            check(view.items.map(\.id) == [7, 8] && view.total == 2 && !view.loading, "only the list chosen last (old answer \(trendFirst ? "first" : "last")): \(view.items.map(\.id)) of \(view.total)")
        }
        let failed = await run(trendFirst: false, trendFails: true)
        check(failed.failure == nil && failed.items.map(\.id) == [7, 8], "an error of the old list is not shown over the new one")
        off = true
        let old = await run(trendFirst: true, trendFails: false)
        check(old.items.count == 4, "switched off: as before")
        exit(failures == 0 ? 0 : 1)
    }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    source = Path(tmp) / 'browse.swift'
    source.write_text(MAIN.replace('TURN\n', turn).replace('LOAD\n', load), encoding='utf-8')
    built = subprocess.run([os.environ.get('SWIFTC') or shutil.which('swiftc'), '-swift-version', '5', '-parse-as-library', str(source), '-o', tmp + '/check'],
                           capture_output=True, text=True)
    if built.returncode:
        print('FAIL: the Browse code compiles\n' + '\n'.join(l for l in built.stderr.splitlines() if 'error' in l)); sys.exit(1)
    code = subprocess.run([tmp + '/check']).returncode
print('check-workshop-browse-order: ' + ('PASS' if code == 0 else 'FAILED'))
sys.exit(1 if code else 0)
