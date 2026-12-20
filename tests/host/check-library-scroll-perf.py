#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Mugni Hadi
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host checks for default-arm library scrolling performance optimizations."""
from pathlib import Path
import sys

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


def between(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


steam_owned = (app / 'SteamOwnedLibrary.swift').read_text()
steam_games = (app / 'SteamGames.swift').read_text()
library = (app / 'Library.swift').read_text()
deferred = (app / 'DeferredMainWork.swift').read_text()
frame_rate = (app / 'InteractionFrameRate.swift').read_text()

# 1. O(1) dictionary indexes
require('private var ownedByID: [Int: SteamOwnedGame] = [:]' in steam_owned
        and 'rebuildOwnedIndex()' in steam_owned
        and 'func game(_ appID: Int) -> SteamOwnedGame? { ownedByID[appID] }' in steam_owned,
        'SteamOwnedLibrary: O(1) ownedByID dictionary index for game(_:)')

require('private(set) var entriesBySteamAppID: [Int: LibraryEntry] = [:]' in library
        and 'rebuildSteamEntryIndex()' in library
        and 'entries = doc.entries\n                rebuildSteamEntryIndex()' in library,
        'LibraryModel: O(1) entriesBySteamAppID index initialized on load and didSet')

# 2. Avoid repeated SteamGamesRules.items sorts on hasInstalled / shown & narrow SteamGameCell observation
section = between(steam_games, 'struct SteamGamesSection: View {', 'struct SteamSignInCard: View {')
require('LibraryGridSteamItems.items(installed: SteamGamesModel.shared.games, owned: owned, search: "")' in section
        and 'let total = SteamGamesModel.shared.games.count + (library ? account.owned.count : 0)' in section,
        'SteamGamesSection: memoized hasInstalled and O(1) shown')

cell = between(steam_games, 'struct SteamGameCell: View {', '/// Progress, speed and the state of one download.')
require('@ObservedObject' not in cell and 'library.entries.first' not in cell,
        'SteamGameCell: no singleton @ObservedObject subscriptions or linear entry scan')

# 3. Default-arm scroll phase tracking + DeferredMainWork observable scroll state
require('final class ScrollActivity: ObservableObject' in deferred
        and 'let scrollState = ScrollActivity()' in deferred
        and 'guard !scrollState.active else { return }' in deferred,
        'DeferredMainWork: publishes ScrollActivity transitions without duplicate emissions')

tracker = between(library, 'private struct LibraryScrollPhaseTracker: ViewModifier {', 'struct LibraryBadges: View {')
require('if #available(iOS 18.0, *)' in tracker and '.onScrollPhaseChange' in tracker
        and 'DeferredMainWork.shared.beginScroll()' in tracker
        and 'DeferredMainWork.shared.endScroll()' in tracker,
        'LibraryView: #available(iOS 18.0, *) onScrollPhaseChange hook drives DeferredMainWork')

require('.modifier(LibraryScrollPhaseTracker())' in library,
        'LibraryView: default ScrollView attaches LibraryScrollPhaseTracker')

# 4. AmbientGlow scroll-pause, 1x drawingGroup wash, gated Anchor<CGRect>, off-main AmbientArtwork
ambient_glow = between(library, 'struct AmbientGlow: View {', '/// What a card\'s glow is made of:')
require('scrollState = DeferredMainWork.shared.scrollState' in ambient_glow
        and 'let paused = reduceMotion || scrollState.active' in ambient_glow
        and 'turned = layer(' not in ambient_glow and 'mirrored = layer(' not in ambient_glow,
        'AmbientGlow: pauses TimelineView while scrolling and uses single base wash')

press = between(library, 'struct LibraryCardArtworkPress: ViewModifier {', 'private struct LibraryScrollPhaseTracker:')
require('settings.mode == .original ? [glow(pressed, $0)] : []' in press,
        'LibraryCardArtworkPress: gates Anchor<CGRect> emission on settings.mode == .original')

artwork = between(library, 'enum AmbientArtwork {', '/// Whether the app\'s liquid metal is on:')
require('c.countLimit = 128' in artwork and 'c.totalCostLimit = 8 * 1024 * 1024' in artwork
        and 'Task.detached(priority: .utility)' in artwork
        and 'CGImageSourceCreateThumbnailAtIndex' in artwork
        and 'UIGraphicsImageRenderer' not in artwork,
        'AmbientArtwork: bounded NSCache and off-main ImageIO thumbnail decoding')

# 5. ProMotion 120 Hz on default arm & zero-allocation touchesDownCount
require('static var switchedOn: Bool { true }' in frame_rate,
        'InteractionFrameRate: enabled across both default SwiftUI and zoomable grids')

touches_count = between(frame_rate, 'var touchesDownCount: Int {', 'private func settle() {')
require('.compactMap' not in touches_count and '.filter' not in touches_count,
        'InteractionFrameRate: zero-allocation touchesDownCount loop')

if failures:
    print(f'check-library-scroll-perf: {failures} FAILED')
    sys.exit(1)
print('check-library-scroll-perf: PASS')
