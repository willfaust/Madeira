// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import WebKit

// The library's Xbox section, a game's download sheet, its Game details
// section, Settings › Xbox and the sign-in sheet.

/// One game in the section: owned/Game Pass, installed by Madeira, or both.
struct XboxItem: Identifiable {
    let id: String
    var title: String
    var cover: URL?
    var owned: XboxOwnedGame?
    var installed: XboxInstalledGame?
}

enum XboxGamesRules {
    /// Installed games and the account's other games, by title, filtered by the search.
    @MainActor static func items(_ xbox: XboxLibrary, search: String) -> [XboxItem] {
        var items: [String: XboxItem] = [:]
        for game in xbox.owned {
            items[game.productId] = XboxItem(id: game.productId, title: game.title, cover: game.cover, owned: game)
        }
        for (pid, record) in xbox.installed {
            items[pid, default: XboxItem(id: pid, title: record.title)].installed = record
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        return items.values
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

extension LibraryModel {
    /// An installed Xbox game's library entry (its Game details page and settings).
    func xboxEntry(_ game: XboxInstalledGame) -> LibraryEntry {
        if var entry = entries.first(where: { $0.xboxProductID == game.productId }) {
            entry.relativePath = game.programPath
            return entry
        }
        var entry = LibraryEntry(title: game.title, relativePath: game.programPath, bits: 0)
        entry.xboxProductID = game.productId
        entry.folderBytes = game.installBytes
        return entry
    }
}

private func xboxBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

// MARK: - Library section

struct XboxGamesSection: View {
    let search: String
    var layout = "cards"
    var width: CGFloat = 390
    /// Opens a game's Game details page (LibraryView's details sheet).
    let open: (LibraryEntry) -> Void
    @ObservedObject private var xbox = XboxLibrary.shared
    @ObservedObject private var library = LibraryModel.shared
    @AppStorage("madeiraLibraryHideXbox") private var hidden = false
    @AppStorage("madeiraXboxShowUninstalled") private var showUninstalled = true
    var inGrid = false
    @ObservedObject private var sheets = LibraryStoreSheets.shared

    var body: some View {
        let items = XboxGamesRules.items(xbox, search: search)
        let mine = items.filter { $0.installed != nil || xbox.downloads[$0.id] != nil }
        let others = items.filter { $0.installed == nil && xbox.downloads[$0.id] == nil }
        let collapsible = SteamGamesSection.collapsible
        VStack(alignment: .leading, spacing: 14) {
            LibrarySectionHeader(title: "Xbox", count: mine.count, collapsed: collapsible ? $hidden : nil) {
                if xbox.refreshing { ProgressView().accessibilityLabel("Refreshing Xbox library") }
            }
            if !(hidden && collapsible) {
                if !xbox.signedIn {
                    XboxSignInCard { sheets.xboxSignIn = true }
                }
                if !mine.isEmpty {
                    LibraryCells(items: mine, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                } else if xbox.signedIn && !xbox.refreshing && others.isEmpty && search.isEmpty {
                    Text(xbox.libraryUpdated == nil ? "Pull down to load your Xbox library."
                         : "No Xbox PC games were found in this account.").foregroundStyle(.secondary)
                }
                if xbox.signedIn && !others.isEmpty {
                    Button {
                        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.2)) { showUninstalled.toggle() }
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
                    if showUninstalled {
                        LibraryCells(items: others, layout: layout, width: width) { item, list, dense in cell(item, list: list, dense: dense) }
                    }
                }
            }
        }
        .modifier(XboxSheets(open: open, attached: !inGrid))
    }

    private func cell(_ item: XboxItem, list: Bool, dense: Bool) -> some View {
        Button {
            if let installed = item.installed, xbox.downloads[item.id] == nil {
                open(library.xboxEntry(installed))
            } else {
                sheets.xboxGame = .init(id: item.id)
            }
        } label: { XboxGameCell(item: item, list: list, dense: dense) }
            .libraryCardButtonStyle(grid: !list)
    }
}

struct XboxSheets: ViewModifier {
    let open: (LibraryEntry) -> Void
    var attached = true
    @ObservedObject private var xbox = XboxLibrary.shared
    @ObservedObject private var sheets = LibraryStoreSheets.shared
    @Environment(\.scenePhase) private var scenePhase

    @ViewBuilder func body(content: Content) -> some View {
        if attached {
            content
                .onAppear { if XboxLibrary.enabled { xbox.start(); xbox.reconcileSession() } }
                .onChange(of: scenePhase) { _, phase in if phase == .active && XboxLibrary.enabled { xbox.reconcileSession() } }
                .sheet(item: $sheets.xboxGame) { selection in
                    XboxGameSheet(productId: selection.id) { entry in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(entry) }
                    }
                }
                .sheet(isPresented: $sheets.xboxSignIn) { XboxSignInView().storePadSheet() }
                .storeAsk(xbox.error != nil) { xbox.error = nil }
                .alert("Xbox", isPresented: Binding(get: { xbox.error != nil }, set: { if !$0 { xbox.error = nil } })) {
                    Button("OK", role: .cancel) { xbox.error = nil }
                } message: { Text(xbox.error ?? "") }
        } else {
            content
        }
    }
}

/// The signed-out section's invitation to sign in.
struct XboxSignInCard: View {
    var signIn: () -> Void
    var body: some View {
        Button(action: signIn) {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 30)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sign in to Xbox").font(.headline)
                    Text("See your Xbox & Game Pass PC games here and install them via Xodus without leaving Madeira.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }.padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
    }
}

/// A game's artwork: the library entry's cover once installed, else Xbox's.
struct XboxGameArtwork: View {
    let item: XboxItem
    @ObservedObject private var library = LibraryModel.shared
    var body: some View {
        if let entry = library.entries.first(where: { $0.xboxProductID == item.id }), entry.coverFile != nil {
            LibraryArtwork(entry: entry)
        } else {
            GeometryReader { geometry in
                ZStack {
                    Color(uiColor: .secondarySystemFill)
                    Image(systemName: "xbox.logo").font(.largeTitle).foregroundStyle(.secondary)
                    AsyncImage(url: item.cover) { image in
                        image.resizable().scaledToFill().frame(width: geometry.size.width, height: geometry.size.height).clipped()
                    } placeholder: { Color.clear }
                }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
            }.accessibilityHidden(true)
        }
    }
}

struct XboxGameCell: View {
    let item: XboxItem
    var list = false
    var dense = false
    @ObservedObject private var xbox = XboxLibrary.shared
    @ObservedObject private var library = LibraryModel.shared

    var body: some View {
        let download = xbox.downloads[item.id]
        let entry = library.entries.first { $0.xboxProductID == item.id }
        Group {
            if list && dense {
                HStack(spacing: 10) {
                    XboxGameArtwork(item: item).frame(width: 28, height: 42).clipShape(RoundedRectangle(cornerRadius: 5))
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 6)
                    pills(download, entry).fixedSize()
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            } else if list {
                HStack(spacing: 14) {
                    XboxGameArtwork(item: item).frame(width: 48, height: 72)
                        .overlay { overlay(download) }.clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.title).font(.headline).lineLimit(2)
                        if let download { XboxDownloadStatus(download: download) } else { pills(nil, entry) }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }.padding(10).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    XboxGameArtwork(item: item).aspectRatio(2.0 / 3.0, contentMode: .fit)
                        .overlay { overlay(download) }
                        .overlay { if item.installed == nil && download == nil { notDownloaded } }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    pills(download, entry)
                }.padding(4)
            }
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
        .task(id: entry?.id, priority: .utility) { if let id = entry?.id { await library.refreshMetadata(id) } }
    }

    @ViewBuilder private func pills(_ download: XboxLibrary.Download?, _ entry: LibraryEntry?) -> some View {
        if let download {
            badge(state(download))
        } else if item.installed != nil, let entry {
            LibraryBadges(entry: entry).foregroundStyle(.secondary)
        } else if item.installed == nil {
            badge(item.owned?.isGamePass == true ? "Game Pass" : "Not installed")
        }
    }

    private func state(_ download: XboxLibrary.Download) -> String {
        switch download.state {
        case .queued: return "Waiting"
        case .active: return download.progress.totalBytes > 0 ? "Downloading \(Int(download.progress.fraction * 100))%" : download.progress.status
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

    @ViewBuilder private func overlay(_ download: XboxLibrary.Download?) -> some View {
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

/// Progress and state of one Xbox MSIXVC download.
struct XboxDownloadStatus: View {
    let download: XboxLibrary.Download
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: download.progress.fraction)
            Text(caption).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }
    private var caption: String {
        let p = download.progress
        switch download.state {
        case .queued: return "Waiting to start…"
        case .paused: return p.totalBytes > 0 ? "Paused at \(Int(p.fraction * 100))%" : "Paused"
        case .failed(let message): return message
        case .active:
            if p.totalBytes > 0 {
                return "\(Int(p.fraction * 100))% · \(xboxBytes(p.doneBytes)) of \(xboxBytes(p.totalBytes))"
            }
            return p.status
        }
    }
}

// MARK: - Download sheet

struct XboxGameSheet: View {
    let productId: String
    var open: (LibraryEntry) -> Void
    @ObservedObject private var xbox = XboxLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var freeSpace: Int64?
    @State private var confirmCancel = false

    var body: some View {
        let item = XboxGamesRules.items(xbox, search: "").first { $0.id == productId }
        NavigationStack {
            Form {
                if let item {
                    Section {
                        HStack(spacing: 20) {
                            XboxGameArtwork(item: item).frame(width: 120, height: 180).clipShape(RoundedRectangle(cornerRadius: 14))
                            VStack(alignment: .leading, spacing: 12) {
                                Text(item.title).font(.title2.bold())
                                primaryAction(item)
                                    .modifier(XboxPadSheet { primaryPress(item)?() })
                            }
                        }.padding(.vertical, 24)
                    }
                    if let download = xbox.downloads[productId] {
                        Section("Download") {
                            XboxDownloadStatus(download: download)
                            Button("Cancel download", role: .destructive) { confirmCancel = true }
                                .storeAsk(confirmCancel) { confirmCancel = false }
                        }
                    }
                    Section {
                        if let freeSpace { LabeledContent("Free space on this device", value: ByteCountFormatter.string(fromByteCount: freeSpace, countStyle: .file)) }
                        Text("Games download directly from Xbox Live via Xodus and extract into C:\\XboxGames.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    ContentUnavailableView("Game unavailable", systemImage: "questionmark.square.dashed",
                                           description: Text("Refresh your Xbox library and try again."))
                }
            }
            .navigationTitle("Xbox").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: xbox.downloads[productId]?.state) {
                freeSpace = EpicDownloader.freeSpace(at: URL.documentsDirectory)
            }
            .confirmationDialog("Cancel this download? Downloaded files are deleted.",
                                isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Cancel download", role: .destructive) { xbox.cancel(productId) }
                Button("Keep downloading", role: .cancel) {}
            }
        }
    }

    /// (store-pad-popups) What the controller's A does: the main button.
    private func primaryPress(_ item: XboxItem) -> (() -> Void)? {
        if let download = xbox.downloads[productId] {
            switch download.state {
            case .active, .queued: return { xbox.pause(productId) }
            case .paused, .failed: return { xbox.install(productId) }
            }
        }
        if let installed = item.installed { return { let entry = LibraryModel.shared.xboxEntry(installed); dismiss(); open(entry) } }
        return item.owned != nil && xbox.signedIn ? { xbox.install(productId) } : nil
    }

    @ViewBuilder private func primaryAction(_ item: XboxItem) -> some View {
        if let download = xbox.downloads[productId] {
            switch download.state {
            case .active, .queued:
                Button { xbox.pause(productId) } label: { steamActionLabel("Pause", symbol: "pause.fill") }.buttonStyle(.bordered)
            case .paused:
                Button { xbox.install(productId) } label: { steamActionLabel("Resume", symbol: "arrow.down.circle.fill") }.buttonStyle(.borderedProminent)
            case .failed:
                Button { xbox.install(productId) } label: { steamActionLabel("Try Again", symbol: "arrow.clockwise") }.buttonStyle(.borderedProminent)
            }
        } else if let installed = item.installed {
            Button {
                let entry = LibraryModel.shared.xboxEntry(installed)
                dismiss(); open(entry)
            } label: {
                HStack(spacing: 10) { Image(systemName: "play.fill"); Text("Open").fontWeight(.semibold) }.frame(minWidth: 100, minHeight: 30)
            }.buttonStyle(.borderedProminent)
        } else if item.owned != nil {
            Button { xbox.install(productId) } label: {
                steamActionLabel("Install", symbol: "arrow.down.circle.fill")
            }.buttonStyle(.borderedProminent).disabled(!xbox.signedIn)
        }
    }
}

/// (store-pad-popups) The layer the other stores' sheets have.
private struct XboxPadSheet: ViewModifier {
    let accept: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if StorePadPopups.on { content.padSheet(accept: accept) } else { content }
    }
}

// MARK: - Game details

struct XboxEntrySection: View {
    @Binding var entry: LibraryEntry
    var uninstalled: () -> Void
    @ObservedObject private var xbox = XboxLibrary.shared
    @State private var confirmUninstall = false

    var body: some View {
        let pid = entry.xboxProductID ?? ""
        let record = xbox.installed[pid]
        let download = xbox.downloads[pid]
        Section {
            if !xbox.signedIn {
                Text("Sign in to Xbox in Settings › Xbox to download or update games.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let download {
                XboxDownloadStatus(download: download)
                switch download.state {
                case .active, .queued: Button("Pause download") { xbox.pause(pid) }
                case .paused, .failed: Button("Resume download") { xbox.install(pid) }
                }
            }
            LabeledContent("Product ID", value: pid)
            if record != nil, download == nil {
                Button("Uninstall", role: .destructive) { confirmUninstall = true }
                    .padRow("xbox-uninstall", when: StorePadPopups.on) { confirmUninstall = true }
                    .storeAsk(confirmUninstall) { confirmUninstall = false }
            }
        } header: {
            Text("Xbox")
        } footer: {
            Text("Installed from Xbox Live / Microsoft Store via Xodus.")
        }
        .confirmationDialog("Uninstall \(entry.title)? Its downloaded files are deleted from this device.",
                            isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("Uninstall", role: .destructive) {
                xbox.uninstall(pid)
                uninstalled()
            }
        }
    }
}

// MARK: - Settings

struct XboxSettingsSection: View {
    let open: (SettingsSheet) -> Void
    @ObservedObject private var xbox = XboxLibrary.shared
    @State private var confirmSignOut = false

    var body: some View {
        Section {
            if xbox.signedIn {
                LabeledContent("Signed in as", value: xbox.accountName ?? "Xbox account")
                LabeledContent("Subscription", value: xbox.subscriptionName ?? "None")
                Button("Sign out of Xbox", role: .destructive) { confirmSignOut = true }
                    .padRow("xbox-sign-out", when: StorePadPopups.on) { confirmSignOut = true }
                    .storeAsk(confirmSignOut) { confirmSignOut = false }
            } else {
                Button { open(.xboxSignIn) } label: { Label("Sign in to Xbox", systemImage: "person.crop.circle.badge.plus") }
                    .padRow("xbox-sign-in", when: StorePadPopups.on) { open(.xboxSignIn) }
            }
        } header: {
            Text("Xbox")
        } footer: {
            Text("Madeira keeps your Xbox / Microsoft account tokens inside this device's app container via Xodus. Signing out removes them; installed games stay.")
        }
        .onAppear { xbox.start() }
        .confirmationDialog("Sign out of Xbox?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { xbox.signOut() }
        }
    }
}

// MARK: - Sign-in

struct XboxSignInView: View {
    @ObservedObject private var xbox = XboxLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var failure: String?
    @State private var reload = 0

    var body: some View {
        NavigationStack {
            Group {
                if xbox.signedIn {
                    Form {
                        LabeledContent("Signed in as", value: xbox.accountName ?? "Xbox account")
                        Button("Sign out", role: .destructive) { xbox.signOut() }
                    }
                } else {
                    XboxLoginWebView(reload: reload, loginURL: xbox.loginURL()) { json, finish, webView in
                        handleToken(json, finish: finish, webView: webView)
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .overlay {
                        if busy {
                            ProgressView("Signing in…").padding(20)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }
            }
            .navigationTitle("Xbox").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if !xbox.signedIn {
                    ToolbarItem(placement: .primaryAction) {
                        Button { reload += 1 } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    }
                }
            }
            .storeAsk(failure != nil) { failure = nil }
            .alert("Xbox", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) { failure = nil; reload += 1 }
            } message: { Text(failure ?? "") }
        }
    }

    private func handleToken(_ json: String, finish: Bool, webView: WKWebView) {
        guard !busy else { return }
        busy = true
        Task {
            do {
                switch try await xbox.exchangeDAToken(json, finish: finish) {
                case .signedIn:
                    await xbox.completeSignIn()
                    busy = false
                    dismiss()
                case .inlineAuth(let url):
                    busy = false
                    webView.load(URLRequest(url: url))
                }
            } catch {
                busy = false
                failure = error.localizedDescription
            }
        }
    }
}

/// WKWebView replicating Xodus's CloudExperienceHost TokenBroker login flow.
struct XboxLoginWebView: UIViewRepresentable {
    var reload: Int
    var loginURL: URL
    var onToken: (String, Bool, WKWebView) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(loginURL: loginURL, onToken: onToken) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let contentController = config.userContentController
        contentController.add(context.coordinator, name: "xodusIpc")
        let initScript = WKUserScript(
            source: "window.external = { notify: function(msg) { window.webkit.messageHandlers.xodusIpc.postMessage(msg); } };",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        contentController.addUserScript(initScript)

        let view = WKWebView(frame: .zero, configuration: config)
        view.customUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; MSAppHost/3.0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/70.0.3538.102 Safari/537.36 Edge/18.26100"
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        context.coordinator.webView = view
        loadLogin(in: view, url: loginURL)
        context.coordinator.loadedReload = reload
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onToken = onToken
        if context.coordinator.loadedReload != reload {
            context.coordinator.loadedReload = reload
            context.coordinator.finishStage = false
            loadLogin(in: view, url: loginURL)
        }
    }

    private func loadLogin(in webView: WKWebView, url: URL) {
        var req = URLRequest(url: url)
        req.setValue(#"{"PrivatePropertyBag":1,"PasswordlessConnect":1,"PreferAssociate":1,"ChromelessUI":0}"#, forHTTPHeaderField: "cxh-capabilities")
        req.setValue(UUID().uuidString, forHTTPHeaderField: "cxh-correlationId")
        req.setValue("55", forHTTPHeaderField: "cxh-msaBinaryVersion")
        req.setValue("3", forHTTPHeaderField: "cxh-identityClientBinaryVersion")
        req.setValue(#"{"platformId":2,"majorVersion":10,"minorVersion":0,"buildNumber":26100}"#, forHTTPHeaderField: "cxh-osVersionInfo")
        req.setValue("CloudExperienceHost.Platform.DESKTOP", forHTTPHeaderField: "cxh-platform")
        req.setValue("TokenBroker", forHTTPHeaderField: "cxh-protocol")
        req.setValue("TokenBroker", forHTTPHeaderField: "cxh-source")
        req.setValue("CloudExperienceHost", forHTTPHeaderField: "hostApp")
        webView.load(req)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let loginURL: URL
        var onToken: (String, Bool, WKWebView) -> Void
        var loadedReload = 0
        var finishStage = false
        weak var webView: WKWebView?

        init(loginURL: URL, onToken: @escaping (String, Bool, WKWebView) -> Void) {
            self.loginURL = loginURL
            self.onToken = onToken
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? String,
                  let data = body.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let webView else { return }

            if obj["sDAToken"] != nil {
                let stage = finishStage
                finishStage = true
                onToken(body, stage, webView)
                return
            }

            if let msgType = obj["type"] as? String, msgType == "invoke",
               let value = obj["value"] as? [String: Any],
               let name = value["name"] as? String, name == "CloudExperienceHost.getContext",
               let ctx = value["context"] as? String {
                let reply: [String: Any] = [
                    "type": "callback",
                    "value": [
                        "name": "CloudExperienceHost.getContext",
                        "args": [
                            "CloudExperienceHost",
                            "TokenBroker",
                            "TokenBroker",
                            #"{"PrivatePropertyBag":1,"PasswordlessConnect":1,"PreferAssociate":1,"ChromelessUI":0}"#
                        ],
                        "context": ctx
                    ]
                ]
                if let replyData = try? JSONSerialization.data(withJSONObject: reply),
                   let replyStr = String(data: replyData, encoding: .utf8),
                   let escapedData = try? JSONSerialization.data(withJSONObject: [replyStr]),
                   let escapedArray = String(data: escapedData, encoding: .utf8) {
                    let arg = escapedArray.dropFirst().dropLast()
                    webView.evaluateJavaScript(#"window["CloudExperienceHost.Bridge.dispatchMessage"](\#(arg))"#)
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let url = webView.url?.absoluteString,
                  url.hasPrefix("https://login.live.com/ppsecure/post.srf") else { return }
            webView.evaluateJavaScript("if (typeof ServerData !== 'undefined') { window.external.notify(JSON.stringify(ServerData)); }")
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }
    }
}
