// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI

// Settings › Game compatibility (compat-page, Dec 23 2026): every game our own records have a
// result for, how it ran, and the build it was seen on.
//
// The list is run-status.json, the file behind the "Does it run?" status labels (RunStatus.swift):
// written by scripts/make-run-status.py from scripts/run-results.txt, bundled with the app. A game
// that is not in it is "Not tested yet"; the page never guesses. It sends nothing and asks no server.
// A result's `source` (where the proof is) is for the PC side and is not shown.
//
//   env.MADEIRA_COMPAT_PAGE = 0       no Game compatibility page in Settings (on by default)

enum CompatibilityPage {
    static let enabled = MadeiraConfig.flag("MADEIRA_COMPAT_PAGE")
    /// No page over an empty list (a missing or broken run-status.json).
    static var shown: Bool { enabled && !(RunStatusStore.file?.games.isEmpty ?? true) }

    struct Row: Identifiable {
        let id: String
        let title: String
        /// The result for this kind of device, picked as the game page's label picks it.
        let status: RunStatus
        /// The title in search words.
        let words: String
    }

    static let rows: [Row] = (RunStatusStore.file?.games ?? []).compactMap { game in
        guard let key = game.keys.first else { return nil }
        return Row(id: key, title: game.title, status: RunStatusStore.status(of: game), words: words(game.title))
    }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

    /// Lower case, no accents, and a space for every sign, so "nier automata" finds "NieR:Automata".
    static func words(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    /// The games of one rating (nil: all) whose title has every word of `search`.
    static func find(_ search: String, tier: RunTier?) -> [Row] {
        let wanted = words(search).split(separator: " ")
        return rows.filter { row in
            (tier == nil || row.status.tier == tier) && wanted.allSatisfy { row.words.contains($0) }
        }
    }
}

/// The page's sections, inside the Settings page's own Form (SettingsPageView).
struct CompatibilitySection: View {
    @State private var search = ""
    /// RunTier.rawValue, or "" for every rating.
    @State private var tier = ""
    @FocusState private var typing: Bool

    /// The ratings that can be in the list. "Not tested yet" is a game that is not in it.
    private static let tiers = RunTier.allCases.filter { $0 != .notTested }

    var body: some View {
        let found = CompatibilityPage.find(search, tier: RunTier(rawValue: tier))
        Section {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L("Search games"), text: $search)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($typing)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("Clear search"))
                }
            }
            .padRow("compat-search") { typing = true }
            Picker(L("Show"), selection: $tier) {
                Text(L("All results")).tag("")
                ForEach(Self.tiers, id: \.self) { Label($0.word, systemImage: $0.symbol).tag($0.rawValue) }
            }
            .padPicker("compat-tier", $tier, [""] + Self.tiers.map(\.rawValue))
        } footer: {
            Text(L("How each game ran when it was tested, and on which build. A newer build or another device can run it better or worse."))
        }
        Section {
            ForEach(found) { row in
                CompatibilityRow(row: row)
                    // A does nothing here; the highlight walks the rows so the list scrolls.
                    .padRow("compat-" + row.id) {}
            }
            if found.isEmpty {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tier.isEmpty ? RunTier.notTested.word : L("No games here"))
                        Text(tier.isEmpty ? RunTier.notTested.meaning : L("No game with this rating matches your search."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: RunTier.notTested.symbol).foregroundStyle(.gray)
                }
                .padRow("compat-none") {}
            }
        } header: {
            Text(String(format: L("Games: %d"), found.count))
        }
        Section {
            ForEach(Self.tiers + [.notTested], id: \.self) { tier in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tier.word)
                        Text(tier.meaning).font(.footnote).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: tier.symbol).foregroundStyle(tier.color)
                }
                .accessibilityElement(children: .combine)
                .padRow("compat-key-" + tier.rawValue) {}
            }
        } header: {
            Text(L("What the ratings mean"))
        } footer: {
            Text(String(format: L("A game that is not listed has not been tested yet. List made %@."), RunStatusStore.file?.generated ?? "?"))
        }
        .onAppear { LogStore.shared.log("[compat-page] \(CompatibilityPage.rows.count) games listed") }
    }
}

/// One game: its rating's symbol, its name, the rating with device and build, and what was seen.
struct CompatibilityRow: View {
    let row: CompatibilityPage.Row

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: row.status.tier.symbol).foregroundStyle(row.status.tier.color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.headline)
                Text(row.status.tier.word + " · " + tested).font(.subheadline).foregroundStyle(.secondary)
                if let result = row.status.result {
                    Text(result.summary).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var tested: String {
        guard let result = row.status.result else { return "" }
        let device = result.device == "unknown" ? L("device not recorded") : String(format: L("On %@"), L(result.device))
        return device + " · " + String(format: L("tested on %@"), result.build)
    }
}
