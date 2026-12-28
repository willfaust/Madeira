// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import WebKit

// The Amazon Games section of the library (docs/AMAZON.md): the account's games, their
// download sheet, the Amazon page of an installed game's details, the Settings
// section and the sign-in sheet. The model is AmazonLibrary.swift.

struct AmazonItem: Identifiable {
    let id: String
    var title: String
    var cover: URL?
    var owned: AmazonGame?
    var installed: AmazonInstalledGame?
}

enum AmazonGamesRules {
    /// Installed games and the account's other games, by title, filtered by the search.
    @MainActor static func items(_ amazon: AmazonLibrary, search: String) -> [AmazonItem] {
        var items: [String: AmazonItem] = [:]
        for game in amazon.owned {
            items[game.id] = AmazonItem(id: game.id, title: game.title, cover: game.cover, owned: game)
        }
        for (id, record) in amazon.installed {
            items[id, default: AmazonItem(id: id, title: record.title)].installed = record
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        return items.values
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

extension LibraryModel {
    /// An installed Amazon game's library entry (its Game details page and settings); a
    /// game without one gets a new entry, saved when its details page closes.
    func amazonEntry(_ game: AmazonInstalledGame) -> LibraryEntry {
        if var entry = entries.first(where: { $0.amazonProductID == game.productID }) {
            entry.relativePath = game.programPath
            return entry
        }
        var entry = LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.amazonProductID = game.productID
        entry.arguments = game.arguments
        entry.workingDirectory = game.workingWindowsPath
        entry.folderBytes = game.installBytes
        return entry
    }
}

// MARK: - Library section

struct AmazonGamesSection: View {
    let search: String
    var layout = "cards"
    var width: CGFloat = 390
    /// Opens a game's Game details page (LibraryView's details sheet).
    let open: (LibraryEntry) -> Void
    @ObservedObject private var amazon = AmazonLibrary.shared
    @ObservedObject private var library = LibraryModel.shared
    @AppStorage("madeiraLibraryHideAmazon") private var hidden = false
    @AppStorage("madeiraAmazonShowUninstalled") private var showUninstalled = true
    /// (new-look) The store's page lists games to install first; the installed ones fold away under them (closed at first).
    @AppStorage("madeiraNewLookAmazonShowInstalled") private var showInstalled = false
    /// In the zoomable grid the section sits in a collection view cell: the grid's page attaches AmazonSheets (LibraryGridPage.swift).
    var inGrid = false
    @ObservedObject private var sheets = LibraryStoreSheets.shared

    var body: some View {
        let items = AmazonGamesRules.items(amazon, search: search)
        let mine = items.filter { $0.installed != nil || amazon.downloads[$0.id] != nil }
        let others = items.filter { $0.installed == nil && amazon.downloads[$0.id] == nil }
        // (new-look) Games to install come first (the Library tab already has the installed ones): what is
        // downloading stays on top, the installed games go under Not installed in a group that starts closed.
        let top = mine.filter { amazon.downloads[$0.id] != nil }
        let folded = mine.filter { amazon.downloads[$0.id] == nil }
        let collapsible = SteamGamesSection.collapsible
        VStack(alignment: .leading, spacing: 14) {
            LibrarySectionHeader(title: "Amazon Games", count: mine.count, collapsed: collapsible ? $hidden : nil) {
                if amazon.refreshing { ProgressView().accessibilityLabel("Refreshing Amazon library") }
            }
            if !(hidden && collapsible) {
                if !amazon.signedIn {
                    AmazonSignInCard { sheets.amazonSignIn = true }
                }
                if !top.isEmpty {
                    LibraryCells(items: top, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                } else if amazon.signedIn && !amazon.refreshing && others.isEmpty && folded.isEmpty && search.isEmpty {
                    Text(amazon.libraryUpdated == nil ? "Pull down to load your Amazon library."
                         : "No PC games were found in this Amazon account.").foregroundStyle(.secondary)
                }
                if amazon.signedIn && !others.isEmpty {
                    Button {
                        var instant = Transaction(); instant.disablesAnimations = true; withTransaction(instant) { showUninstalled.toggle() }   // at once (the maintainer, Nov 7)
                    } label: {
                        HStack {
                            Text("Not installed").font(.headline)
                            Text("\(others.count)").font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .rotationEffect(.degrees(showUninstalled ? 90 : 0)).foregroundStyle(.secondary)
                        }.contentShape(Rectangle()).frame(minHeight: 44)
                    }.buttonStyle(.plain)
                        .accessibilityValue(showUninstalled ? "Shown" : "Hidden")
                        .padItem("amazon-not-installed", cornerRadius: 16) { showUninstalled.toggle() }
                    if showUninstalled {
                        LibraryCells(items: others, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
                if !folded.isEmpty {
                    // Nothing to install or download: the installed games just show, with a plain title.
                    let only = top.isEmpty && !(amazon.signedIn && !others.isEmpty)
                    NewLookInstalledHeader(id: "amazon-installed", count: folded.count, open: only ? nil : $showInstalled)
                    if only || showInstalled {
                        LibraryCells(items: folded, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
            }
        }
        .modifier(AmazonSheets(open: open, attached: !inGrid))
    }

    private func cell(_ item: AmazonItem, list: Bool, dense: Bool) -> some View {
        Button {
            if let installed = item.installed, amazon.downloads[item.id] == nil {
                open(library.amazonEntry(installed))
            } else {
                sheets.amazonGame = .init(id: item.id)
            }
        } label: { AmazonGameCell(item: item, list: list, dense: dense) }
            .libraryCardButtonStyle(grid: !list, pad: "amazon:\(item.id)")
    }
}

/// What the Amazon section's page owns: the library's start and its reconcile after every session, the download and
/// sign-in sheets and the error alert. The section attaches it on the original page; the zoomable grid's page attaches it
/// itself, as it does Steam's (a sheet would belong to a collection view cell, which the grid can reuse).
struct AmazonSheets: ViewModifier {
    let open: (LibraryEntry) -> Void
    var attached = true
    @ObservedObject private var amazon = AmazonLibrary.shared
    @ObservedObject private var sheets = LibraryStoreSheets.shared
    @Environment(\.scenePhase) private var scenePhase

    @ViewBuilder func body(content: Content) -> some View {
        if attached {
            content
            // The library reappears after every session: downloads continue then.
            .onAppear { if AmazonLibrary.enabled { amazon.start(); amazon.reconcileSession() } }
            .onChange(of: scenePhase) { _, phase in if phase == .active && AmazonLibrary.enabled { amazon.reconcileSession() } }
            .sheet(item: $sheets.amazonGame) { selection in
                AmazonGameSheet(productID: selection.id) { entry in
                    // Let the download sheet finish dismissing before presenting the details page.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(entry) }
                }
            }
            .sheet(isPresented: $sheets.amazonSignIn) { AmazonSignInView().storePadSheet() }
            .storeAsk(amazon.error != nil) { amazon.error = nil }
            .alert("Amazon Games", isPresented: Binding(get: { amazon.error != nil }, set: { if !$0 { amazon.error = nil } })) {
                Button("OK", role: .cancel) { amazon.error = nil }
            } message: { Text(amazon.error ?? "") }
        } else {
            content
        }
    }
}

/// The signed-out section's invitation to sign in.
struct AmazonSignInCard: View {
    var signIn: () -> Void
    var body: some View {
        Button(action: signIn) {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 30)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sign in to Amazon Games").font(.headline)
                    Text("See your Amazon games here and install them without the Amazon Games app.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }.padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
            .padItem("signin:amazon", cornerRadius: 16, press: signIn)
    }
}

/// A game's artwork: the library entry's cover once installed, else Amazon's.
struct AmazonGameArtwork: View {
    let item: AmazonItem
    @ObservedObject private var library = LibraryModel.shared
    var body: some View {
        if let entry = library.entries.first(where: { $0.amazonProductID == item.id }), entry.coverFile != nil {
            LibraryArtwork(entry: entry)
        } else if LibraryCachedArtwork.enabled {
            // Downsampled, kept in memory and on disk (LibraryCoverCache.swift).
            LibraryCachedArtwork(source: .store("amazon", "\(item.id)", item.cover))
        } else {
            GeometryReader { geometry in
                ZStack {
                    Color(uiColor: .secondarySystemFill)
                    Image(systemName: "gamecontroller.fill").font(.largeTitle).foregroundStyle(.secondary)
                    AsyncImage(url: item.cover) { image in
                        image.resizable().scaledToFill().frame(width: geometry.size.width, height: geometry.size.height).clipped()
                    } placeholder: { Color.clear }
                }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
            }.accessibilityHidden(true)
        }
    }
}

struct AmazonGameCell: View {
    let item: AmazonItem
    var list = false
    var dense = false
    @ObservedObject private var amazon = AmazonLibrary.shared
    @ObservedObject private var library = LibraryModel.shared

    var body: some View {
        let download = amazon.downloads[item.id]
        let entry = library.entries.first { $0.amazonProductID == item.id }
        Group {
            if list && dense {
                HStack(spacing: 10) {
                    AmazonGameArtwork(item: item).frame(width: 28, height: 42).clipShape(RoundedRectangle(cornerRadius: 5))
                    titleRow(.subheadline.weight(.semibold), lines: 1)
                    Spacer(minLength: 6)
                    pills(download, entry).fixedSize()
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            } else if list {
                HStack(spacing: 14) {
                    AmazonGameArtwork(item: item).frame(width: 48, height: 72)
                        .overlay { overlay(download) }.clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 8) {
                        titleRow(.headline, lines: 2)
                        if let download { AmazonDownloadStatus(download: download) } else { pills(nil, entry) }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }.padding(10).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    AmazonGameArtwork(item: item).aspectRatio(2.0 / 3.0, contentMode: .fit)
                        .overlay { overlay(download) }
                        .overlay { if item.installed == nil && download == nil { notDownloaded } }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    titleRow(.subheadline.weight(.semibold), lines: 2)
                    pills(download, entry)
                }.padding(4)
            }
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
        .task(id: entry?.id, priority: .utility) { if let id = entry?.id { await library.refreshMetadata(id) } }
    }

    @ViewBuilder private func pills(_ download: AmazonLibrary.Download?, _ entry: LibraryEntry?) -> some View {
        if let download {
            badge(state(download))
        } else if item.installed != nil, let entry {
            LibraryBadges(entry: entry, note: amazon.updateAvailable(item.id) ? "Update" : nil).foregroundStyle(.secondary)
        } else if item.installed == nil {
            badge("Not installed")
        }
    }

    private func titleRow(_ font: Font, lines: Int) -> some View {
        Text(item.title).font(font).lineLimit(lines)
    }

    private func state(_ download: AmazonLibrary.Download) -> String {
        switch download.state {
        case .queued: return "Waiting"
        case .active: return download.progress.phase == .verifying ? "Checking files" : "Downloading \(Int(download.progress.fraction * 100))%"
        case .paused: return "Paused"
        case .failed: return "Download failed"
        }
    }

    private func badge(_ text: String) -> some View {
        Text(L(text)).font(.caption2.weight(.medium)).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 4)
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(.secondary)
    }

    private var notDownloaded: some View {
        ZStack {
            Color.black.opacity(0.4)
            Image(systemName: "icloud.and.arrow.down").font(.largeTitle.weight(.medium)).foregroundStyle(.white.opacity(0.5))
        }
    }

    @ViewBuilder private func overlay(_ download: AmazonLibrary.Download?) -> some View {
        if let download {
            ZStack {
                Color.black.opacity(0.45)
                switch download.state {
                case .active: ProgressView(value: download.progress.fraction).progressViewStyle(.circular).tint(.white)
                case .queued: Image(systemName: "clock").font(.title2).foregroundStyle(.white)
                case .paused: Image(systemName: "pause.circle.fill").font(.title).foregroundStyle(.white)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.yellow)
                }
            }
        }
    }
}

private func amazonBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

/// Progress, speed and the state of one download.
struct AmazonDownloadStatus: View {
    let download: AmazonLibrary.Download
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: download.progress.fraction)
            Text(caption).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }
    private var caption: String {
        let p = download.progress
        switch download.state {
        case .queued: return "Waiting for the other Amazon download to finish…"
        case .paused: return p.totalBytes > 0 ? "Paused at \(Int(p.fraction * 100))%" : "Paused"
        case .failed(let message): return message
        case .active:
            switch p.phase {
            case .preparing: return "Reading the game's file list…"
            case .verifying: return "Checking installed files… \(Int(p.fraction * 100))%"
            case .finishing: return "Finishing…"
            case .downloading:
                var parts = ["\(Int(p.fraction * 100))%", "\(amazonBytes(p.doneBytes)) of \(amazonBytes(p.totalBytes))"]
                if p.bytesPerSecond > 0 {
                    parts.append("\(amazonBytes(UInt64(p.bytesPerSecond)))/s")
                    let left = Double(p.totalBytes - min(p.doneBytes, p.totalBytes)) / p.bytesPerSecond
                    if left.isFinite, left > 60 { parts.append("about \(Int(left / 60) + 1) min left") }
                }
                return parts.joined(separator: " · ")
            }
        }
    }
}

// MARK: - Download sheet

struct AmazonGameSheet: View {
    let productID: String
    /// Opens the installed game's Game details page (after this sheet closes).
    var open: (LibraryEntry) -> Void
    @ObservedObject private var amazon = AmazonLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var freeSpace: Int64?
    @State private var confirmCancel = false

    var body: some View {
        let item = AmazonGamesRules.items(amazon, search: "").first { $0.id == productID }
        NavigationStack {
            Form {
                if let item {
                    Section {
                        HStack(spacing: 20) {
                            AmazonGameArtwork(item: item).frame(width: 120, height: 180).clipShape(RoundedRectangle(cornerRadius: 14))
                            VStack(alignment: .leading, spacing: 12) {
                                Text(item.title).font(.title2.bold())
                                primaryAction(item)
                                    .padSheet { primaryPress(item)?() }
                            }
                        }.padding(.vertical, 24)
                    }
                    if let download = amazon.downloads[productID] {
                        Section("Download") {
                            AmazonDownloadStatus(download: download)
                            Button("Cancel download", role: .destructive) { confirmCancel = true }
                                .storeAsk(confirmCancel) { confirmCancel = false }
                            if case .failed = download.state {
                                Text("Finished files are kept. Try again to continue where it stopped.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section {
                        if let freeSpace { LabeledContent("Free space on this device", value: ByteCountFormatter.string(fromByteCount: freeSpace, countStyle: .file)) }
                        Text("The game downloads directly from Amazon with your account, into C:\\Amazon. Its size shows once the download starts. Keep Madeira open while it downloads: in the background iOS allows only a short time, then the download pauses and continues when you return. A download also pauses while a game is running.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    ContentUnavailableView("Game unavailable", systemImage: "questionmark.square.dashed",
                                           description: Text("Refresh your Amazon library and try again."))
                }
            }
            .navigationTitle("Amazon Games").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: amazon.downloads[productID]?.state) {
                freeSpace = AmazonInstall.freeSpace(at: URL.documentsDirectory)
            }
            .confirmationDialog(amazon.installed[productID] == nil ? "Cancel this download? Downloaded files are deleted." : "Stop this download?",
                                isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Cancel download", role: .destructive) { amazon.cancel(productID) }
                Button("Keep downloading", role: .cancel) {}
            }
        }
    }

    @ViewBuilder private func primaryAction(_ item: AmazonItem) -> some View {
        if let download = amazon.downloads[productID] {
            switch download.state {
            case .active, .queued:
                Button { amazon.pause(productID) } label: { steamActionLabel("Pause", symbol: "pause.fill") }.buttonStyle(.bordered)
            case .paused:
                Button { amazon.install(productID) } label: { steamActionLabel("Resume", symbol: "arrow.down.circle.fill") }.buttonStyle(.borderedProminent)
            case .failed:
                Button { amazon.install(productID) } label: { steamActionLabel("Try Again", symbol: "arrow.clockwise") }.buttonStyle(.borderedProminent)
            }
        } else if let installed = item.installed {
            Button {
                let entry = LibraryModel.shared.amazonEntry(installed)
                dismiss(); open(entry)
            } label: {
                HStack(spacing: 10) { Image(systemName: "play.fill"); Text("Open").fontWeight(.semibold) }.frame(minWidth: 100, minHeight: 30)
            }.buttonStyle(.borderedProminent)
        } else if item.owned != nil {
            Button { amazon.install(productID) } label: {
                steamActionLabel(amazon.hasPartialDownload(productID) ? "Resume download" : "Install", symbol: "arrow.down.circle.fill")
            }.buttonStyle(.borderedProminent).disabled(!amazon.signedIn)
        }
    }

    /// What A on a controller does on this sheet (PadHighlight.swift): the same as the button above.
    private func primaryPress(_ item: AmazonItem) -> (() -> Void)? {
        if let download = amazon.downloads[productID] {
            switch download.state {
            case .active, .queued:
                return { amazon.pause(productID) }
            case .paused:
                return { amazon.install(productID) }
            case .failed:
                return { amazon.install(productID) }
            }
        } else if let installed = item.installed {
            return { let entry = LibraryModel.shared.amazonEntry(installed); dismiss(); open(entry) }
        } else if item.owned != nil {
            return amazon.signedIn ? { amazon.install(productID) } : nil
        }
        return nil
    }
}

// MARK: - Game details

/// The Amazon section of an Amazon game's Game details page.
struct AmazonEntrySection: View {
    @Binding var entry: LibraryEntry
    /// The game was uninstalled: the page closes without saving.
    var uninstalled: () -> Void
    @ObservedObject private var amazon = AmazonLibrary.shared
    @State private var confirmUninstall = false

    var body: some View {
        let id = entry.amazonProductID ?? ""
        let record = amazon.installed[id]
        let download = amazon.downloads[id]
        Section {
            if !amazon.signedIn {
                Text("Sign in to Amazon Games in Settings › Amazon Games to update or repair this game. It starts without the sign-in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let download {
                AmazonDownloadStatus(download: download)
                switch download.state {
                case .active, .queued: Button("Pause download") { amazon.pause(id) }.padRow("amazon-pause-download") { amazon.pause(id) }
                case .paused, .failed: Button("Resume download") { amazon.install(id) }.padRow("amazon-resume-download") { amazon.install(id) }
                }
            } else if amazon.updateAvailable(id) {
                Button { amazon.install(id) } label: { Label("Update available — download", systemImage: "arrow.down.circle") }
                    .disabled(!amazon.signedIn)
                    .padRow("amazon-update-available-downloa", when: !(!amazon.signedIn)) { amazon.install(id) }
            }
            if download == nil, record != nil {
                Button { amazon.repair(id) } label: { Label("Repair installed files", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(!amazon.signedIn)
                    .padRow("amazon-repair-installed-files", when: !(!amazon.signedIn)) { amazon.repair(id) }
                Text("Checks every installed file against Amazon's current build and downloads what is missing or changed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let record {
                LabeledContent("Build", value: String(record.version.prefix(12)))
            }
            if LibraryEntry.engineChoiceOn, entry.showsEngineChoice, record != nil { EngineChoiceRows(entry: $entry, padID: "amazon-engine") }   // (engine-choice)
            if record != nil, download == nil {
                Button("Uninstall", role: .destructive) { confirmUninstall = true }
                    .storeAsk(confirmUninstall) { confirmUninstall = false }
                    .padRow("amazon-uninstall") { confirmUninstall = true }
            }
        } header: {
            Text("Amazon Games")
        } footer: {
            Text("There is no Amazon Games app in Madeira. A game that asks that app for something, such as online play or Amazon's achievements, may not start or may miss that part.")
        }
        .task(id: id) { await amazon.checkForUpdates([id]) }
        .confirmationDialog("Uninstall \(entry.title)? Its downloaded files are deleted from this device. Saves stored elsewhere are kept.",
                            isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) {
                amazon.uninstall(id)
                uninstalled()
            }
        }
    }
}

// MARK: - Settings

struct AmazonSettingsSection: View {
    let open: (SettingsSheet) -> Void
    @ObservedObject private var amazon = AmazonLibrary.shared
    @State private var confirmSignOut = false

    var body: some View {
        Section {
            if amazon.signedIn {
                LabeledContent("Signed in as", value: amazon.accountName ?? "Amazon account")
                Button("Sign out of Amazon Games", role: .destructive) { confirmSignOut = true }
                    .storeAsk(confirmSignOut) { confirmSignOut = false }
                    .padRow("amazon-sign-out") { confirmSignOut = true }
            } else {
                Button { open(.amazonSignIn) } label: { Label("Sign in to Amazon Games", systemImage: "person.crop.circle.badge.plus") }
                    .padRow("amazon-sign-in") { open(.amazonSignIn) }
            }
        } header: {
            Text("Amazon Games")
        } footer: {
            Text("You sign in on Amazon's own page, and Amazon lists this device as an Amazon Games device. Madeira keeps the sign-in in this device's Keychain, for this device only. Signing out removes it; installed games stay and still start.")
        }
        .onAppear { amazon.start() }
        .confirmationDialog("Sign out of Amazon Games?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { amazon.signOut() }
        }
    }
}

// MARK: - Sign-in

/// Amazon's own login page in a web view. When the login finishes, Amazon sends the page to
/// an address of amazon.com with a one-use code; Madeira stops that navigation, reads the
/// code and signs in. That address can also be pasted, for logins the web view cannot complete.
struct AmazonSignInView: View {
    @ObservedObject private var amazon = AmazonLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var failure: String?
    @State private var pasting = false
    @State private var pasted = ""
    @State private var reload = 0

    var body: some View {
        NavigationStack {
            Group {
                if amazon.signedIn {
                    Form {
                        LabeledContent("Signed in as", value: amazon.accountName ?? "Amazon account")
                        Button("Sign out", role: .destructive) { amazon.signOut() }
                    }
                } else {
                    AmazonLoginWebView(reload: reload) { code in submit(code) }
                        .ignoresSafeArea(edges: .bottom)
                        .overlay {
                            if busy {
                                ProgressView("Signing in…").padding(20)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                            }
                        }
                }
            }
            .navigationTitle("Amazon Games").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if !amazon.signedIn {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button("Paste the sign-in address", systemImage: "doc.on.clipboard") { pasted = ""; pasting = true }
                            Button("Reload", systemImage: "arrow.clockwise") { reload += 1 }
                        } label: { Label("More", systemImage: "ellipsis.circle") }
                    }
                }
            }
            .storeAsk(pasting) { pasting = false }
            .alert("Sign in with an address", isPresented: $pasting) {
                TextField("https://www.amazon.com/?openid…", text: $pasted).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("Sign in") { submit(pasted) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("If you end up on Amazon's home page after signing in, copy the whole address of that page and paste it here.")
            }
            .storeAsk(failure != nil) { failure = nil }
            .alert("Amazon Games", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) { failure = nil; reload += 1 }
            } message: { Text(failure ?? "") }
        }
    }

    private func submit(_ text: String) {
        guard !busy else { return }
        guard let code = AmazonAuth.extractCode(from: text) else {
            failure = "This is not an Amazon sign-in address. Copy the address of the page Amazon opens after you sign in."
            return
        }
        busy = true
        Task {
            do {
                try await amazon.signIn(code: code)
                busy = false
                dismiss()
            } catch {
                busy = false
                failure = error.localizedDescription
            }
        }
    }
}

/// WKWebView with Amazon's login page, in a private (non-persistent) data store. The
/// navigation to the end-of-login address is stopped and handed on.
struct AmazonLoginWebView: UIViewRepresentable {
    var reload: Int
    var onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: AmazonLibrary.shared.loginURL()))
        context.coordinator.loadedReload = reload
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onCode = onCode
        if context.coordinator.loadedReload != reload {
            context.coordinator.loadedReload = reload
            context.coordinator.delivered = false
            view.load(URLRequest(url: AmazonLibrary.shared.loginURL()))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onCode: (String) -> Void
        var loadedReload = 0
        var delivered = false
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url, AmazonAuth.isLoginResult(url) {
                decisionHandler(.cancel)
                deliver(url)
                return
            }
            decisionHandler(.allow)
        }

        /// The page could not load: its address still has the code.
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if let url = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL, AmazonAuth.isLoginResult(url) { deliver(url) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let url = webView.url, AmazonAuth.isLoginResult(url) { deliver(url) }
        }

        private func deliver(_ url: URL) {
            guard !delivered, AmazonAuth.extractCode(from: url.absoluteString) != nil else { return }
            delivered = true
            onCode(url.absoluteString)
        }

        /// Links that open a new window load in this one.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }
    }
}
