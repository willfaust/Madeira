#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Library scrolling (env.MADEIRA_LIBRARY_SMOOTH_SCROLL): the 120 Hz request is on, a Steam card gets its state from the
section, and the App ID look-ups that replace the searches give the search's answer after every kind of change.

Compiles the app's own look-ups and card state with stand-ins for the models. Needs swiftc (SWIFTC=...)."""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

APP = Path(__file__).resolve().parents[2] / 'app/Madeira'
text = {n: (APP / f'{n}.swift').read_text() for n in ('InteractionFrameRate', 'Library', 'SteamOwnedLibrary', 'SteamGames')}
bad = 0


def check(ok, what):
    global bad
    print(('ok   ' if ok else 'FAIL ') + what)
    bad += not ok


def cut(name, start, end):
    s = text[name]
    i = s.find(start)
    j = s.find(end, i)
    if i < 0 or j < 0:
        print(f'FAIL {name}.swift has no "{start.strip()}"')
        sys.exit(1)
    return s[i:j + len(end)]


rate, games = text['InteractionFrameRate'], text['SteamGames']
check('static let smoothScroll = MadeiraConfig.flag("MADEIRA_LIBRARY_SMOOTH_SCROLL")' in rate and
      'static var switchedOn: Bool { smoothScroll ||' in rate, 'the 120 Hz request is on unless the off line is set')
began = cut('InteractionFrameRate', 'func touchesBegan(_ touches: [any LiveTouch]', '\n    }\n')
check('if Self.gameRunning { return }' in began.split('\n')[1], "a running game's touches are left alone")
cell = cut('SteamGames', 'struct SteamGameCell: View {', '\n}\n')
check('@ObservedObject' not in cell and 'let state: CardState' in cell, 'a card watches no model of its own')
section = cut('SteamGames', 'struct SteamGamesSection: View {', '\n}\n')
check(all(f'@ObservedObject private var {v}.shared' in section for v in
          ('model = SteamGamesModel', 'steam = SteamOwnedLibrary', 'library = LibraryModel')) and
      'SteamGameCell(item: item, state: .now(item)' in section and 'SteamGameLiveCell(' in section,
      'the section watches the three models and hands each card its state; the old card is the off line')

driver = '''
struct InteractionFrameRate { nonisolated(unsafe) static var smoothScroll = true }
struct DockGame { var installed = true }
struct LibraryEntry { let id: Int; var steamAppID: Int? }
struct SteamPlaytime {}
struct SteamOwnedGame { let id: Int; var tag: Int; var launches: [Int]? = nil }
enum ManifestKeep { static func isBroken(_ id: Int) -> Bool { id == 7 } }
enum SteamGamesRules {
    struct Item { let id: Int; var installed: DockGame? = DockGame() }
    enum Transfer { case active }
    enum Status { case needsRepair, installed, updateAvailable }
    static func status(installed: DockGame?, transfer: Transfer?, updateAvailable: Bool) -> Status { updateAvailable ? .updateAvailable : .installed }
}
@MainActor final class SteamGamesModel { static let shared = SteamGamesModel(); var builds = [3: 5]; var branches: [Int: String] = [:] }
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
''' + cut('Library', '    @Published var entries: [LibraryEntry] = []', '\n    }\n').replace('@Published ', '') + '''}
@MainActor final class SteamOwnedLibrary {
    static let shared = SteamOwnedLibrary()
    struct Download { var transfer: SteamGamesRules.Transfer { .active } }
    var downloads: [Int: Download] = [:]
    var playtime: [Int: SteamPlaytime] = [:]
    var ownedRevision = 0
    var owned: [SteamOwnedGame] = [] { didSet { ownedRevision &+= 1 } }
    var otherGames: [SteamOwnedGame] = [] { didSet { ownedRevision &+= 1 } }
    var listed: [SteamOwnedGame] { otherGames.isEmpty ? owned : owned + otherGames }
    func updateAvailable(appID: Int, installedBuild: Int?, installedBranch: String?) -> Bool { installedBuild == 5 }
''' + cut('SteamOwnedLibrary', '    /// The first record of each app in `listed`', '\n    }\n') + '''}
enum Card {
''' + cut('SteamGames', '    struct CardState {', '\n    }\n') + '''}
@main struct Main {
    @MainActor static func main() {
        var random = SystemRandomNumberGenerator(), wrong = 0
        let steam = SteamOwnedLibrary.shared, library = LibraryModel.shared
        func game() -> SteamOwnedGame { SteamOwnedGame(id: Int.random(in: 0..<40, using: &random), tag: Int.random(in: 0..<1_000_000, using: &random)) }
        for round in 0..<3000 {
            switch round % 6 {
            case 0: steam.owned = (0..<Int.random(in: 0..<30, using: &random)).map { _ in game() }
            case 1: if !steam.owned.isEmpty { steam.owned[0].tag = -round }
            case 2: steam.otherGames = (0..<Int.random(in: 0..<6, using: &random)).map { _ in game() }
            case 3: library.entries = (0..<Int.random(in: 0..<30, using: &random)).map { LibraryEntry(id: $0 + round * 100, steamAppID: Bool.random() ? $0 % 11 : nil) }
            case 4: if !library.entries.isEmpty { library.entries.removeFirst() }
            default: library.entries.append(LibraryEntry(id: -round, steamAppID: 12))
            }
            for id in 0..<40 {
                let search = steam.owned.first { $0.id == id } ?? steam.otherGames.first { $0.id == id }
                InteractionFrameRate.smoothScroll = true
                if steam.game(id)?.tag != search?.tag { wrong += 1 }
                InteractionFrameRate.smoothScroll = false
                if steam.game(id)?.tag != search?.tag { wrong += 1 }
                if library.entry(steamAppID: id)?.id != library.entries.first(where: { $0.steamAppID == id })?.id { wrong += 1 }
            }
        }
        InteractionFrameRate.smoothScroll = true
        steam.owned = [SteamOwnedGame(id: 3, tag: 1, launches: [1])]
        library.entries = [LibraryEntry(id: 9, steamAppID: 3)]
        let three = Card.CardState.now(SteamGamesRules.Item(id: 3)), seven = Card.CardState.now(SteamGamesRules.Item(id: 7))
        if three.status != .updateAvailable || three.entry?.id != 9 || three.build != 5 || !three.launchesKnown { wrong += 1 }
        if seven.status != .needsRepair || seven.entry != nil || seven.launchesKnown { wrong += 1 }
        print("wrong \\(wrong)")
    }
}
'''
swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not swiftc:
    print('FAIL swiftc not found')
    sys.exit(1)
with tempfile.TemporaryDirectory() as d:
    source, program = Path(d) / 'check.swift', Path(d) / 'check'
    source.write_text(driver)
    built = subprocess.run([swiftc, '-parse-as-library', '-O', str(source), '-o', str(program)], capture_output=True, text=True)
    if built.returncode:
        print(built.stderr[-3000:])
    out = subprocess.run([str(program)], capture_output=True, text=True).stdout.strip() if not built.returncode else 'not compiled'
check(out == 'wrong 0', f'the look-ups and the card state give the searches\' answers ({out})')
print('check-library-smooth-scroll:', 'FAILED' if bad else 'passed')
sys.exit(bool(bad))
