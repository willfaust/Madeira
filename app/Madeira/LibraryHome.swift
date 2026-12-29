// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 LiamTheAppDev
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Combine
import CoreImage
import SwiftUI
import UIKit

// (library-home) The Library's own look, Dec 25 2026 (the maintainer: "i like the new design let's run it").
//
// The game played last at the top with its wide art, sharp, melting into the same art blurred
// behind rows of games: Jump back in, Pinned games, Runs well on your iPhone, Recently added,
// then each store. A sidebar beside the page on an iPad and on an iPhone on its side; on an
// upright iPhone it slides in from a button and the stores sit in a bar. A game's page has its
// art on top, Play and Get Help side by side, and its settings in a panel (Library.swift).
//
// Settings › Appearance › New Library look turns it off: the grid and the game page are then
// exactly the ones before it. env.MADEIRA_LIBRARY_HOME = 0 takes the look and its setting away.

enum LibraryHome {
    /// Read once. It is built on the grid Library and Apple's stock parts: without either, off.
    static let allowed = MadeiraConfig.flag("MADEIRA_LIBRARY_HOME") && StockApple.on && GridLibrary.enabled && FluxLook.allowed
    /// Settings › Appearance › New Library look. On when it was never set.
    static let key = "madeiraLibraryHome"
    /// The sidebar beside the page, hidden with its button.
    static let sidebarKey = "madeiraLibrarySidebarHidden"
    static var on: Bool {
        allowed && UserDefaults.standard.object(forKey: key) as? Bool ?? true
            && UserDefaults.standard.object(forKey: FluxLook.key) as? Bool ?? true
    }
    /// Behind the rows of the game page's lists, over its art.
    static let row = Color(white: 0.42).opacity(0.34)
    /// A page wide enough for a sidebar or a second column: an iPad, or an iPhone on its side.
    @MainActor static func wide(_ size: CGSize) -> Bool {
        size.width >= 640 && (UIDevice.current.userInterfaceIdiom == .pad || size.width > size.height)
    }
    @MainActor static var deviceName: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
}

// MARK: - What the page shows

@MainActor final class LibraryHomeModel: ObservableObject {
    static let shared = LibraryHomeModel()

    enum Section: Hashable {
        case home, played, runsWell, added, pinned, store(NewLookStore)
        /// Every store without a place of its own in the bar (itch.io, EA, Amazon, games you added).
        case others

        @MainActor var title: String {
            switch self {
            case .home: return L("Library")
            case .played: return L("Last played")
            case .runsWell: return L("Runs well")
            case .added: return L("Recently added")
            case .pinned: return L("Pinned games")
            case .store(let store): return store.name
            case .others: return L("Other")
            }
        }
        /// Picked in the store bar, so the bar shows where you are and no Back is needed.
        var inBar: Bool {
            switch self {
            case .home, .store, .others: return true
            default: return false
            }
        }
    }

    @Published var section = Section.home
    /// The sidebar slid in over the page (an upright iPhone).
    @Published var drawer = false
    /// When each game's folder was made on this device (LibraryReadyGame.id).
    @Published private(set) var added: [String: Date] = [:]
    private var reading = false

    static let barStores: [NewLookStore] = [.steam, .epic, .gog, .xbox]

    func games(_ all: [LibraryReadyGame], in section: Section, pins: [String]) -> [LibraryReadyGame] {
        switch section {
        case .home, .played: return all
        case .runsWell: return all.filter { RunBadge.enabled && RunStatusStore.status($0.entry).tier == .runsWell }
        case .added:
            return all.filter { added[$0.id] != nil }.sorted { added[$0.id]! > added[$1.id]! }
        case .pinned: return pins.compactMap { id in all.first { $0.id == id } }
        case .store(let store): return all.filter { $0.id.hasPrefix(store.prefix) }
        case .others: return all.filter { game in !Self.barStores.contains { game.id.hasPrefix($0.prefix) } }
        }
    }

    /// Reads the date each game's folder was made, off the main thread.
    func readAdded(_ games: [LibraryReadyGame]) {
        guard !reading else { return }
        reading = true
        let drive = LibraryModel.drive
        let folders = games.map { game -> (String, URL) in
            let url = drive.appendingPathComponent(game.entry.relativePath)
            // A Steam game's path is its folder; the others' is their program.
            return (game.id, url.pathExtension.isEmpty || game.id.hasPrefix("steam:") ? url : url.deletingLastPathComponent())
        }
        Task {
            let found = await Task.detached(priority: .utility) { () -> [String: Date] in
                var dates: [String: Date] = [:]
                for (id, url) in folders {
                    if let made = (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path))?[.creationDate] as? Date { dates[id] = made }
                }
                return dates
            }.value
            reading = false
            if found != added { added = found }
        }
    }
}

/// The games pinned to the Library and its sidebar, in the order they were pinned.
@MainActor final class LibraryPins: ObservableObject {
    static let shared = LibraryPins()
    static let key = "madeiraPinnedGames"
    @Published private(set) var ids: [String] = UserDefaults.standard.stringArray(forKey: LibraryPins.key) ?? []

    func pinned(_ id: String) -> Bool { ids.contains(id) }
    func toggle(_ id: String) {
        if let i = ids.firstIndex(of: id) { ids.remove(at: i) } else { ids.append(id) }
        UserDefaults.standard.set(ids, forKey: Self.key)
        LogStore.shared.log("[library-home] pinned games: \(ids.count)")
    }

    /// The id the Library's list gives this game (LibraryReadyGame.all).
    static func id(_ entry: LibraryEntry) -> String {
        if let id = entry.steamAppID { return "steam:\(id)" }
        if let id = entry.epicAppName { return "epic:" + id }
        if let id = entry.gogProductID { return "gog:" + id }
        if let id = entry.itchGameID { return "itch:\(id)" }
        if let id = entry.eaOfferID { return "ea:" + id }
        if let id = entry.amazonProductID { return "amazon:" + id }
        if let id = entry.xboxProductID { return "xbox:" + id }
        return "entry:" + entry.id.uuidString
    }
}

// MARK: - Wide art and logos

extension LibraryCoverCache.Source {
    @MainActor private static func steamAssets(_ id: Int, _ name: (SteamOwnedGame) -> String?, legacy: String) -> [URL] {
        var urls: [URL] = []
        let game = SteamOwnedLibrary.shared.game(id)
        // The name in the game's product info first: newer games publish it only under a hashed folder.
        for app in [id, game?.parentID].compactMap({ $0 }) where app > 0 {
            if let asset = SteamOwnedLibrary.shared.game(app).flatMap(name), SteamGamesRules.safeAssetName(asset),
               let url = URL(string: SteamGamesRules.assetBase + "\(app)/" + asset) { urls.append(url) }
            if let url = URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(app)/\(legacy)"), !urls.contains(url) { urls.append(url) }
        }
        return urls
    }

    /// The game's wide art from Steam, kept with the covers: same memory limit, same disk folder.
    @MainActor static func hero(_ entry: LibraryEntry) -> Self? {
        guard FluxLook.hasHero(entry), let id = entry.steamID ?? entry.steamAppID else { return nil }
        return Self(key: "hero-\(id)", urls: steamAssets(id, { $0.libraryHero }, legacy: "library_hero.jpg"))
    }
    /// The game's name as its own logo, a picture with no background.
    @MainActor static func logo(_ entry: LibraryEntry) -> Self? {
        guard FluxLook.hasHero(entry), let id = entry.steamID ?? entry.steamAppID else { return nil }
        return Self(key: "logo-\(id)", urls: steamAssets(id, { $0.libraryLogo }, legacy: "logo.png"))
    }
}

/// A picture from the cover cache at about the size it is drawn, so wide art shares the covers'
/// memory limit. It never raises that limit (LibraryCachedArtwork.keepAtLeast does, for covers).
struct LibraryHomeArt<Placeholder: View>: View {
    let source: LibraryCoverCache.Source?
    /// Width over height of the picture on Steam's side (3.1 for wide art).
    var shape: CGFloat = 3.1
    /// Fills its frame and is cut to it; else it fits inside, at the bottom left.
    var fill = true
    @ViewBuilder var placeholder: () -> Placeholder
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?
    @State private var shownKey: String?
    @State private var watched: String?

    var body: some View {
        GeometryReader { geo in
            // The cache decodes to 1.5 times the width asked for in height (covers are 2:3).
            let tall = fill ? max(geo.size.height, geo.size.width / shape) : min(geo.size.height, geo.size.width / shape)
            let pixels = Int((tall * scale / 1.5).rounded(.up))
            ZStack(alignment: fill ? .center : .bottomLeading) {
                Color.clear
                if let image, shownKey == source?.key {
                    if fill {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height).clipped()
                    } else {
                        // A dark logo gets a thin light edge, so it reads on dark art.
                        let dark = LibraryHomeInk.dark(image, key: source?.key ?? "")
                        Image(uiImage: image).resizable().scaledToFit()
                            .shadow(color: .white.opacity(dark ? 0.9 : 0), radius: dark ? 0.7 : 0)
                            .shadow(color: .white.opacity(dark ? 0.55 : 0), radius: dark ? 5 : 0)
                            .frame(maxWidth: geo.size.width, maxHeight: geo.size.height, alignment: .bottomLeading)
                    }
                } else {
                    placeholder()
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { watch(source?.key ?? ""); refresh(pixels) }
            .onDisappear { watch(nil); if let source, shownKey != source.key { LibraryCoverCache.shared.withdraw(source) } }
            .onChange(of: pixels) { _, now in refresh(now) }
            .onChange(of: source) { _, _ in if watched != nil { watch(source?.key ?? "") }; refresh(pixels) }
            .onReceive(LibraryCoverCache.shared.updates) { key in if key == source?.key { refresh(pixels) } }
        }
    }

    private func watch(_ key: String?) {
        LibraryCoverCache.shared.watch(key, insteadOf: watched)
        watched = key
    }
    private func refresh(_ pixels: Int) {
        guard let source, pixels > 0 else { image = nil; shownKey = nil; return }
        if let found = LibraryCoverCache.shared.image(for: source, pixelWidth: pixels) {
            image = found.image; shownKey = source.key
        } else if shownKey != source.key {
            image = nil; shownKey = nil
        }
    }
}

/// Whether a logo is drawn in dark ink. Looked at once per logo, on a small copy.
@MainActor enum LibraryHomeInk {
    private static var known: [String: Bool] = [:]
    static func dark(_ image: UIImage, key: String) -> Bool {
        if let known = known[key] { return known }
        let width = 64, height = 32
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let cg = image.cgImage,
                  let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        let dark = drawn && mostlyDark(pixels)
        known[key] = dark
        return dark
    }
    /// A quarter of what is drawn or more is dark. `pixels`: RGBA, premultiplied.
    nonisolated static func mostlyDark(_ pixels: [UInt8]) -> Bool {
        var ink = 0, dark = 0
        for i in stride(from: 0, to: pixels.count - 3, by: 4) where pixels[i + 3] > 128 {
            let light = 0.2126 * Double(pixels[i]) + 0.7152 * Double(pixels[i + 1]) + 0.0722 * Double(pixels[i + 2])
            ink += 1
            if light < 0.3 * Double(pixels[i + 3]) { dark += 1 }
        }
        return ink > 0 && dark * 4 >= ink
    }
}

/// The game's name: its logo, else its title in words.
struct LibraryHomeLogo: View {
    let entry: LibraryEntry
    let size: CGSize
    var font: Font = .largeTitle.bold()
    var body: some View {
        LibraryHomeArt(source: .logo(entry), shape: 1.6, fill: false) {
            Text(entry.title).font(font).lineLimit(2).minimumScaleFactor(0.6)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
        .frame(width: size.width, height: size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.title)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The game's art as a soft wash of its colors. Blurred once, small, and stretched: no blur is
/// worked out while the page scrolls. Steam has no wide art for some games: then it is the cover's.
struct LibraryHomeBlur: View {
    let entry: LibraryEntry
    @State private var image: UIImage?
    @State private var shownKey: String?
    private static let kept: NSCache<NSString, UIImage> = { let kept = NSCache<NSString, UIImage>(); kept.countLimit = 6; return kept }()
    /// Best first.
    private var sources: [LibraryCoverCache.Source] { [.hero(entry), .entry(entry)].compactMap { $0 } }

    var body: some View {
        Color.clear
            .overlay {
                if let image { Image(uiImage: image).resizable().interpolation(.high).scaledToFill() }
            }
            .clipped()
            .onAppear { refresh() }
            .onChange(of: sources) { _, _ in refresh() }
            .onReceive(LibraryCoverCache.shared.updates) { key in
                if shownKey != sources.first?.key, sources.contains(where: { $0.key == key }) { refresh() }
            }
    }

    private func refresh() {
        if !sources.contains(where: { $0.key == shownKey }) { image = nil; shownKey = nil }
        for source in sources where show(source) { return }
    }

    /// False: its picture is not here (yet). It is asked for, and `updates` says when it lands.
    private func show(_ source: LibraryCoverCache.Source) -> Bool {
        if shownKey == source.key { return true }
        if let known = Self.kept.object(forKey: source.key as NSString) { image = known; shownKey = source.key; return true }
        guard let small = LibraryCoverCache.shared.image(for: source, pixelWidth: LibraryCoverCache.step)?.image else { return false }
        let key = source.key
        Task {
            guard let soft = await Task.detached(priority: .userInitiated, operation: { Self.soften(small) }).value else { return }
            Self.kept.setObject(soft, forKey: key as NSString)
            // The wide art, once here, stays: a cover that was blurred later does not replace it.
            if sources.contains(where: { $0.key == key }), shownKey != sources.first?.key { image = soft; shownKey = key }
        }
        return true
    }

    nonisolated private static func soften(_ image: UIImage) -> UIImage? {
        guard let cg = image.cgImage, cg.width > 0 else { return nil }
        let scale = min(1, 160 / CGFloat(cg.width))
        let small = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = small.extent.integral
        let soft = small.clampedToExtent().applyingGaussianBlur(sigma: 7).cropped(to: extent)
        guard let out = CIContext(options: [.cacheIntermediates: false]).createCGImage(soft, from: extent) else { return nil }
        return UIImage(cgImage: out)
    }
}

/// How far the page over the art has scrolled. Only the art listens, not the page.
@MainActor final class LibraryHomeScroll: ObservableObject {
    /// For a page whose art stays put.
    static let still = LibraryHomeScroll()
    @Published var y: CGFloat = 0
    /// Where the game page's settings panel starts, from the top of the screen.
    @Published var panel: CGFloat?
    /// The game page's top row where it was last seen.
    private var last: (y: CGFloat, panel: CGFloat)?

    func follow(_ row: CGRect, rest: CGFloat) {
        last = (min(0, row.minY - rest), row.maxY + 8)
        back()
    }
    func back() {
        guard let last else { return }
        y = last.y; panel = last.panel
    }
}

/// A page opened from a game's page (Display, Advanced, Why this rating): the same soft art behind it.
struct LibraryHomeSubpage: ViewModifier {
    let on: Bool
    let entry: LibraryEntry
    @ViewBuilder func body(content: Content) -> some View {
        if on {
            content
                .scrollContentBackground(.hidden)
                .background {
                    LibraryHomeBackdrop(entry: entry, height: 0, scroll: .still)
                        .overlay(Color.black.opacity(0.4).ignoresSafeArea().allowsHitTesting(false))
                }
                .modifier(StockArtScheme(on: true))
        } else {
            content
        }
    }
}

/// A symbol close to its words: inside a list a Label keeps the list's wide icon column.
struct LibraryHomeLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon; configuration.title }
    }
}

/// Behind the Library and a game's page: the art sharp at the top, melting into the same art
/// blurred and dark. Plain with Reduce Transparency or with Game art behind pages off.
struct LibraryHomeBackdrop: View {
    let entry: LibraryEntry?
    /// How tall the sharp art is, from the top of the screen; 0: only the blurred art.
    let height: CGFloat
    let scroll: LibraryHomeScroll
    /// (game page) A panel behind the settings, from where the scroll says down.
    var panel = false
    @AppStorage(StockApple.artKey) private var artSetting = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The black alone sets the size. In 0.3.11 the art did too: as tall as the screen, it was taller than the
        // page without the tab bar, sat in that page's middle and left a black strip at the bottom.
        Color.black
            .overlay(alignment: .top) {
                ZStack(alignment: .top) {
                    if StockArt.shows(artSetting), !reduceTransparency, let entry {
                        ZStack(alignment: .top) {
                            LibraryHomeBlur(entry: entry).overlay(Color.black.opacity(0.52))
                            if height > 0, let source = LibraryCoverCache.Source.hero(entry) {
                                LibraryHomeMovingArt(source: source, height: height, scroll: scroll)
                            }
                        }
                        .id(entry.id)
                        .transition(reduceMotion ? .identity : .opacity)
                    }
                    if panel { LibraryHomeMovingPanel(scroll: scroll) }
                }
            }
            .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct LibraryHomeMovingArt: View {
    let source: LibraryCoverCache.Source
    let height: CGFloat
    @ObservedObject var scroll: LibraryHomeScroll
    var body: some View {
        LibraryHomeArt(source: source) { Color.clear }
            .overlay {
                // The words and buttons over the art read on any art: dark at the top and on the leading side.
                LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.4))
                LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .leading, endPoint: UnitPoint(x: 0.6, y: 0.5))
                LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .center, endPoint: .bottom)
            }
            .mask {
                LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.62), .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .frame(maxWidth: .infinity).frame(height: height)
            .offset(y: max(-height, scroll.y))
    }
}

private struct LibraryHomeMovingPanel: View {
    @ObservedObject var scroll: LibraryHomeScroll
    var body: some View {
        if let top = scroll.panel {
            let shape = RoundedRectangle(cornerRadius: NewLook.sheetRadius, style: .continuous)
            shape.fill(Color.black.opacity(0.5))
                .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                .padding(.horizontal, 8)
                // Longer than the screen: its lower corners are never seen.
                .padding(.bottom, -48)
                .padding(.top, max(-48, top))
        }
    }
}

/// Glass behind the sidebar, the round buttons and the panels: Apple's on iOS 26, a thin material
/// before that, solid with Reduce Transparency.
struct LibraryHomePanel<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(uiColor: .secondarySystemBackground), in: shape)
                .overlay(shape.strokeBorder(Color(uiColor: .separator), lineWidth: 0.5))
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
        }
    }
}

/// A round button over the art.
struct LibraryHomeRound: View {
    let id: String
    let symbol: String
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .modifier(LibraryHomePanel(shape: Circle()))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .padItem(id, capsule: true, press: action)
    }
}

/// The second button beside Play, on glass.
struct LibraryHomePill: View {
    let id: String
    let title: String
    var symbol: String? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol) }
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
            }
            .fontWeight(.semibold)
            .padding(.horizontal, 20).frame(minHeight: 50)
            .modifier(LibraryHomePanel(shape: Capsule()))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padItem(id, capsule: true, press: action)
    }
}

// MARK: - The Library's first page

struct LibraryHomePage: View {
    let games: [LibraryReadyGame]
    let open: (LibraryEntry) -> Void
    let play: (LibraryEntry) -> Void
    let refresh: (() async -> Void)?
    let top: Int
    let add: () -> Void
    let tab: (NewLookTab) -> Void
    @ObservedObject private var model = LibraryHomeModel.shared
    @ObservedObject private var pins = LibraryPins.shared
    @ObservedObject private var select = LibrarySelect.shared
    @AppStorage(LibraryHome.sidebarKey) private var sidebarHidden = false
    @AppStorage(GridLibrary.perRowKey) private var perRow = 0
    @AppStorage(NewLook.coverWidthKey) private var coverWidth: Double = 104
    @AppStorage(RunBadge.marksKey) private var marks = true
    @AppStorage(StockApple.artKey) private var artSetting = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.newLookHintsInset) private var hintsInset
    @State private var scroll = LibraryHomeScroll()
    @State private var headerHeight: CGFloat = 0
    /// The game a "Stopped" box names, at the top instead of the one played last.
    @State private var pickedID: String?

    private struct Row: Identifiable {
        let id: String
        let title: String
        let section: LibraryHomeModel.Section
        let games: [LibraryReadyGame]
        var wide = false
    }

    private var hero: LibraryReadyGame? { games.first { $0.id == pickedID } ?? games.first }
    /// Covers in a grid: a section of the Library, or picking games to remove.
    private var showsGrid: Bool { model.section != .home || select.selecting }
    private var listed: [LibraryReadyGame] { model.games(games, in: model.section, pins: pins.ids) }

    private var rows: [Row] {
        var rows: [Row] = []
        func row(_ id: String, _ title: String, _ section: LibraryHomeModel.Section, _ games: [LibraryReadyGame], wide: Bool = false) {
            if !games.isEmpty { rows.append(Row(id: id, title: title, section: section, games: Array(games.prefix(12)), wide: wide)) }
        }
        let top = hero?.id
        row("played", L("Jump back in"), .played, games.filter { $0.played != nil && $0.id != top }, wide: true)
        row("pinned", L("Pinned games"), .pinned, model.games(games, in: .pinned, pins: pins.ids))
        row("well", String(format: L("Runs well on your %@"), LibraryHome.deviceName), .runsWell, model.games(games, in: .runsWell, pins: []))
        row("added", L("Recently added"), .added, model.games(games, in: .added, pins: []))
        for store in NewLookStore.allCases { row(store.rawValue, store.name, .store(store), model.games(games, in: .store(store), pins: [])) }
        return rows
    }

    var body: some View {
        GeometryReader { geo in
            let pad = UIDevice.current.userInterfaceIdiom == .pad
            let wide = LibraryHome.wide(geo.size)
            let sidebar = wide && !sidebarHidden
            let whole = CGSize(width: geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing,
                               height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom)
            HStack(spacing: 0) {
                if sidebar {
                    LibraryHomeSidebar(games: games, close: { hideSidebar(true) }, tab: tab, open: open, pinnedRows: false)
                        .modifier(LibraryHomePanel(shape: RoundedRectangle(cornerRadius: NewLook.sheetRadius, style: .continuous)))
                        .frame(width: pad ? 256 : 232)
                        .padding(.leading, pad ? 12 : 0).padding(.vertical, 8)
                        .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
                        .zIndex(1)   // over the bar's shade, which reaches under it
                }
                // An iPhone on its side is low: one bar, and Play beside the name, so the first row clears the tab bar.
                page(wide: wide, sidebar: sidebar, pad: pad, low: wide && !pad && geo.size.width - (sidebar ? 232 : 0) >= 520,
                     sideways: geo.size.width > geo.size.height,
                     rest: geo.frame(in: .global).minY)
            }
            .background {
                LibraryHomeBackdrop(entry: hero?.entry, height: showsGrid ? 0 : (wide ? min(whole.height * (pad ? 0.7 : 1), whole.width / 1.9) : 410),
                                    scroll: scroll)
            }
            // With the sidebar beside the page the tab bar's places are in it.
            .toolbar(sidebar ? .hidden : .automatic, for: .tabBar)
            .onChange(of: wide) { _, now in if now { model.drawer = false } }
        }
        .toolbar(.hidden, for: .navigationBar)
        .modifier(StockArtScheme(on: true))
        .librarySelectHost()
        // Back on the Library: a hand-off to a game page that never opened is dropped.
        .onAppear { RunBadge.autoWhy = nil; RunBadge.autoHelp = nil; model.readAdded(games); stageStoppedGame() }
        // The controller's highlight starts on Play, not on the bar's first button.
        .task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            let pad = PadHighlight.shared
            guard !Task.isCancelled, PadHighlight.enabled, !pad.shown, model.section == .home, pad.page == "library",
                  pad.focus == nil || ["hm-top-side", "fx-side-hide"].contains(pad.focus ?? "") else { return }
            pad.move(to: "hm-top-play", scroll: false)
        }
        .onChange(of: games.map(\.id)) { _, ids in
            model.readAdded(games)
            if let pickedID, !ids.contains(pickedID) { self.pickedID = nil }
        }
        // (stopped-smart) The "<game> Stopped" box names a game: it goes to the top, behind the box.
        .onReceive(GetHelpCenter.shared.$focus) { _ in stageStoppedGame() }
        .onDisappear { PadHighlight.shared.removeGrid("library") }
    }

    private func page(wide: Bool, sidebar: Bool, pad: Bool, low: Bool, sideways: Bool, rest: CGFloat) -> some View {
        let side: CGFloat = pad ? 28 : 16
        let shown = listed
        return ScrollViewReader { reader in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: low ? 12 : 20) {
                    Color.clear.frame(height: 0).id("pad-top")
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { now in
                            let y = min(0, now - rest - headerHeight)
                            if scroll.y != y { scroll.y = y }
                        }
                    if showsGrid {
                        VStack(alignment: .leading, spacing: 16) {
                            if select.selecting { LibrarySelectBar(games: shown) }
                            if shown.isEmpty { Text(emptyText).font(.subheadline).foregroundStyle(.secondary) }
                            grid(shown, columns: columns(pad: pad, sideways: sideways, sidebar: sidebar))
                        }
                        .padding(.horizontal, side)
                    } else {
                        if let hero { heroView(hero, wide: wide, pad: pad, low: low).padding(.horizontal, side) }
                        ForEach(rows) { row in rowView(row, side: side, pad: pad) }
                    }
                }
                .padding(.bottom, 16 + hintsInset)
            }
            .modifier(LibraryHomeRefresh(refresh: refresh))
            .safeAreaInset(edge: .top, spacing: 0) {
                header(wide: wide, sidebar: sidebar, low: low, side: side)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            }
            .onReceive(PadHighlight.shared.scrollRequest) { id in
                withAnimation(PadHighlight.animation) {
                    if let row = Self.row(of: id) { reader.scrollTo("hm-box-" + row, anchor: .center) }
                    else if id.hasPrefix("hm-top-") { reader.scrollTo("pad-top", anchor: .top) }
                    else if !id.hasPrefix("fx-") { reader.scrollTo(id, anchor: .center) }
                }
            }
            // The tab tapped again: the first page, at its top.
            .onChange(of: top) { _, _ in
                pickedID = nil
                if model.section != .home { model.section = .home }
                withAnimation(reduceMotion ? nil : .default) { reader.scrollTo("pad-top", anchor: .top) }
            }
            .onChange(of: model.section) { _, now in
                reader.scrollTo("pad-top", anchor: .top)
                LogStore.shared.log("[library-home] section \(now)")
            }
        }
    }

    // MARK: Bar

    private func hideSidebar(_ hidden: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { sidebarHidden = hidden }
    }

    private func header(wide: Bool, sidebar: Bool, low: Bool, side: CGFloat) -> some View {
        VStack(spacing: 12) {
            // Closer together on an upright iPhone, so the Library's name keeps its room.
            HStack(spacing: wide || low || sidebar ? 12 : 8) {
                if !model.section.inBar, !sidebar {
                    LibraryHomeRound(id: "hm-top-back", symbol: "chevron.backward", label: L("Back")) { model.section = .home }
                } else if !sidebar {
                    LibraryHomeRound(id: "hm-top-side", symbol: "sidebar.leading", label: L("Show the sidebar")) {
                        if wide { hideSidebar(false) } else { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { model.drawer = true } }
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(model.section.title).font(.title.bold()).lineLimit(1).minimumScaleFactor(0.5)
                        .accessibilityAddTraits(.isHeader)
                    if sidebar || showsGrid { Text(verbatim: "\(listed.count)").font(.subheadline).foregroundStyle(.secondary) }
                }
                .shadow(color: .black.opacity(0.5), radius: 6)
                .layoutPriority(1)
                // (library-home-4) Last in line for the room, so Select shows its word whenever that fits.
                if low, !sidebar { storeBar.frame(minWidth: 280).layoutPriority(-1) } else { Spacer(minLength: 0).layoutPriority(-1) }
                LibraryHomeDownloads { tab(.downloads) }
                HStack(spacing: PadTidy.on ? 0 : 4) {
                    if LibrarySelect.enabled && StorageUsage.deleteEnabled { LibrarySelectButton(inBar: true) }
                    Button(action: add) {
                        Image(systemName: "plus").font(.body.weight(.semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(L("Add a Game"))
                    .padItem("hm-top-add", capsule: true, press: add)
                }
                .buttonStyle(.plain)
                .modifier(LibraryHomePanel(shape: Capsule()))
            }
            if !sidebar, !low { storeBar }
        }
        .padding(.horizontal, side).padding(.top, 4).padding(.bottom, 8)
        .background {
            // Covers scroll under the bar: its words still read.
            LinearGradient(colors: [.black.opacity(0.6), .black.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom)
                // From one edge of the screen to the other, under the sidebar too: no ends to see.
                .padding(.leading, sidebar ? -300 : 0)
                .ignoresSafeArea(edges: [.top, .horizontal]).allowsHitTesting(false)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var barSections: [LibraryHomeModel.Section] {
        [.home, .store(.steam), .store(.epic), .store(.gog)]
            + (games.contains { $0.id.hasPrefix(NewLookStore.xbox.prefix) } ? [.store(.xbox)] : []) + [.others]
    }
    /// What the bar marks: a store with no place of its own is under Other.
    private var barPicked: LibraryHomeModel.Section? {
        if case .store(let store) = model.section, !LibraryHomeModel.barStores.contains(store) { return .others }
        return model.section.inBar ? model.section : nil
    }
    private func barTitle(_ section: LibraryHomeModel.Section) -> String {
        switch section {
        case .home: return L("All")
        case .store(.epic): return "Epic"
        default: return section.title
        }
    }
    private func nextSection() { model.section = padNext(barSections, after: barPicked ?? .home) }

    /// Every store in one bar. The controller: D-pad left and right change the store, A and X step to the next.
    private var storeBar: some View {
        HStack(spacing: 0) {
            ForEach(barSections, id: \.self) { section in
                let on = section == barPicked
                Button { model.section = section } label: {
                    Text(barTitle(section)).font(.subheadline.weight(on ? .semibold : .medium)).lineLimit(1).minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background { if on { Capsule().fill(Color.white.opacity(0.22)) } }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(4)
        .frame(maxWidth: 520)
        .modifier(LibraryHomePanel(shape: Capsule()))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Store"))
        .padItem("hm-top-stores", play: { nextSection() }, capsule: true,
                 adjust: { by in model.section = padStep(barSections, from: barPicked ?? .home, by: by) }) { nextSection() }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Top

    private func heroView(_ game: LibraryReadyGame, wide: Bool, pad: Bool, low: Bool) -> some View {
        let flat = !StockArt.shows(artSetting) || LibraryCoverCache.Source.hero(game.entry) == nil
        let lines = low ? AnyLayout(HStackLayout(alignment: .bottom, spacing: 20)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
        return lines {
            HStack(alignment: .bottom, spacing: 16) {
                // No wide art (a game from another store): its cover stands beside its name.
                if flat {
                    LibraryArtwork(entry: game.entry).frame(width: 76, height: 114)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 8) {
                    LibraryHomeLogo(entry: game.entry, size: pad ? CGSize(width: 260, height: 128) : CGSize(width: wide ? 180 : 190, height: wide ? 76 : 96))
                    Text(game.note).font(.subheadline).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                        .shadow(color: .black.opacity(0.5), radius: 4)
                }
            }
            .contentShape(Rectangle())
            .contextMenu { menu(game) }
            HStack(spacing: 12) {
                Button { play(game.entry) } label: {
                    Label(L("Play"), systemImage: "play.fill").fontWeight(.semibold).padding(.horizontal, 12)
                }
                .modifier(LookPlayStyle(overArt: true))
                .padItem("hm-top-play", play: { nextSection() }, menu: { open(game.entry) }, alt: { open(game.entry) }, capsule: true) { play(game.entry) }
                LibraryHomePill(id: "hm-top-open", title: L("Game Page")) { open(game.entry) }
            }
        }
        .padding(.top, wide ? 8 : 12).padding(.bottom, 4)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    // MARK: Rows

    /// A cover in a row: "h-<row>|<game>", so one game can be in several rows.
    private static func padID(_ row: String, _ game: LibraryReadyGame) -> String { "h-" + row + "|" + game.id }
    private static func row(of id: String) -> String? {
        guard id.hasPrefix("h-"), let end = id.firstIndex(of: "|") else { return nil }
        return String(id[id.index(id.startIndex, offsetBy: 2)..<end])
    }

    private func rowView(_ row: Row, side: CGFloat, pad: Bool) -> some View {
        let ids = row.games.map { Self.padID(row.id, $0) }
        let grid = "home-" + row.id
        let card = pad ? CGSize(width: 300, height: 140) : CGSize(width: 250, height: 122)
        let cover = pad ? CGSize(width: 124, height: 186) : CGSize(width: 108, height: 162)
        let step = row.wide ? card.width : cover.width
        return VStack(alignment: .leading, spacing: 4) {
            Button { model.section = row.section } label: {
                HStack(spacing: 8) {
                    Text(row.title).font(.title3.bold()).lineLimit(1).minimumScaleFactor(0.7)
                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .frame(minHeight: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHint(L("Shows all of them"))
            .padItem("hm-row-" + row.id, cornerRadius: 8, opens: true) { model.section = row.section }
            .padding(.horizontal, side)
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    ZStack(alignment: .leading) {
                        // (pad-follow) A place for each game, always there to scroll to. The games' own are not:
                        // the lazy row has only drawn the ones on the screen, under other ids than the highlight's,
                        // and iOS 27 is reported not to reach the rest at all (Apple's forum, thread 848608).
                        if PadFollow.on {
                            HStack(spacing: 12) {
                                ForEach(ids, id: \.self) { Color.clear.frame(width: step, height: 1).id("place-" + $0) }
                            }
                            .allowsHitTesting(false).accessibilityHidden(true)
                        }
                        LazyHStack(spacing: 12) {
                            ForEach(row.games) { game in
                                cell(game, id: Self.padID(row.id, game), grid: grid) {
                                    if row.wide { LibraryHomeCard(game: game).frame(width: card.width, height: card.height) }
                                    else { FluxGridCover(game: game, on: false, marks: RunBadge.enabled && marks).frame(width: cover.width, height: cover.height) }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, side).padding(.vertical, 8)
                }
                .frame(height: (row.wide ? card.height : cover.height) + 16)
                .onReceive(PadHighlight.shared.scrollRequest) { id in
                    if ids.contains(id) { withAnimation(PadHighlight.animation) { reader.scrollTo(PadFollow.on ? "place-" + id : id, anchor: .center) } }
                }
            }
        }
        .id("hm-box-" + row.id)
        .onAppear { PadHighlight.shared.setGrid(grid, ids: ids, columns: ids.count) }
        .onChange(of: ids) { _, now in PadHighlight.shared.setGrid(grid, ids: now, columns: now.count) }
        .onDisappear { PadHighlight.shared.removeGrid(grid) }
    }

    /// A game to press: it starts (or opens, with press to play off), as in the grid before this look.
    private func cell<Art: View>(_ game: LibraryReadyGame, id: String, grid: String, @ViewBuilder art: () -> Art) -> some View {
        Button { press(game) } label: { art() }
            .buttonStyle(LibraryCardButtonStyle())
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
            .librarySelectMark(game)
            .contextMenu { if !select.selecting { menu(game) } }
            // A plays; Menu and Y open the game's page; X changes the store.
            .padItem(id, cornerRadius: 12, grid: grid, play: { nextSection() }, menu: { if !select.selecting { open(game.entry) } },
                     alt: { if !select.selecting { open(game.entry) } }) { press(game) }
    }
    private func press(_ game: LibraryReadyGame) {
        if select.tapped(game) { return }
        if PressToPlay.enabled { play(game.entry) } else { open(game.entry) }
    }

    @ViewBuilder private func menu(_ game: LibraryReadyGame) -> some View {
        Button { play(game.entry) } label: { Label("Play", systemImage: "play.fill") }
        Button { open(game.entry) } label: { Label(L("Game Page"), systemImage: "info.circle") }
        let pinned = pins.pinned(game.id)
        Button { pins.toggle(game.id) } label: { Label(pinned ? L("Unpin") : L("Pin"), systemImage: pinned ? "pin.slash" : "pin") }
        if RunBadge.enabled {
            let status = RunStatusStore.status(game.entry)
            Button { RunBadge.autoWhy = game.entry.id; open(game.entry) } label: { Label(status.tier.word, systemImage: status.tier.symbol) }
        }
        if GetHelp.enabled {
            Button { RunBadge.autoHelp = game.entry.id; open(game.entry) } label: { Label(GetHelp.buttonTitle, systemImage: "questionmark.circle") }
        }
        if select.active, let row = StorageModel.libraryRow(for: game.entry) {
            Button(role: .destructive) { select.ask([row]) } label: { Label(L("Uninstall"), systemImage: "trash") }
        }
    }

    // MARK: Grid

    private func columns(pad: Bool, sideways: Bool, sidebar: Bool) -> Int {
        let whole = GridLibrary.columns(perRow: perRow, coverStep: NewLook.coverStep(coverWidth), pad: pad, sideways: sideways)
        // The sidebar takes a cover's room, so covers keep about their size.
        return sidebar && perRow == 0 ? max(3, whole - 1) : whole
    }

    private func grid(_ shown: [LibraryReadyGame], columns: Int) -> some View {
        let spacing: CGFloat = columns >= 6 ? 12 : 16
        let ids = shown.map(\.padID)
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: columns), spacing: spacing) {
            ForEach(shown, id: \.padID) { game in
                cell(game, id: game.padID, grid: "library") { FluxGridCover(game: game, on: false, marks: RunBadge.enabled && marks) }
            }
        }
        .padding(.vertical, 4)
        .onAppear { PadHighlight.shared.setGrid("library", ids: ids, columns: columns) }
        .onChange(of: ids) { _, now in PadHighlight.shared.setGrid("library", ids: now, columns: columns) }
        .onChange(of: columns) { _, now in PadHighlight.shared.setGrid("library", ids: ids, columns: now) }
    }

    private var emptyText: String {
        switch model.section {
        case .pinned: return L("No pinned games yet. Touch and hold a game, then Pin.")
        case .runsWell: return String(format: L("None of your games has a Runs well result on %@ yet."), LibraryHome.deviceName)
        case .others: return L("No games from other stores installed. Pick All to see every game.")
        default: return String(format: L("No %@ games installed. Pick All to see every game."), model.section.title)
        }
    }

    /// (stopped-smart) Puts the game of the "Stopped" box at the top, once.
    private func stageStoppedGame() {
        guard GetHelp.stoppedSmart, let stop = GetHelpCenter.shared.focus else { return }
        let found = games.first { $0.entry.windowsPath == stop.path && !stop.path.isEmpty } ?? games.first { $0.entry.title == stop.title }
        guard let found else { return }
        _ = GetHelpCenter.shared.takeFocus()
        pickedID = found.id
        if model.section != .home { model.section = .home }
    }
}

private struct LibraryHomeRefresh: ViewModifier {
    let refresh: (() async -> Void)?
    @ViewBuilder func body(content: Content) -> some View {
        if let refresh { content.refreshable { await refresh() } } else { content }
    }
}

/// Downloads, in the bar: how many are there, on a badge.
struct LibraryHomeDownloads: View {
    let open: () -> Void
    @ObservedObject private var downloads = NewLookDownloads.shared
    var body: some View {
        let count = downloads.rows.count
        LibraryHomeRound(id: "hm-top-downloads", symbol: "arrow.down.circle", label: L("Downloads"), action: open)
            .overlay(alignment: .topTrailing) {
                if count > 0 {
                    Text(verbatim: "\(count)").font(.caption2.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 4).frame(minWidth: 18, minHeight: 18)
                        .background(Color.accentColor, in: Capsule())
                        .offset(x: 4, y: -4)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .accessibilityValue(count > 0 ? "\(count)" : "")
    }
}

/// A game played lately: its wide art, its logo and when it was played.
struct LibraryHomeCard: View {
    let game: LibraryReadyGame
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            Color(white: 0.16)
            if let source = LibraryCoverCache.Source.hero(game.entry) {
                LibraryHomeArt(source: source) { LibraryHomeBlur(entry: game.entry) }
            } else {
                LibraryHomeBlur(entry: game.entry)
            }
            LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 8) {
                LibraryHomeLogo(entry: game.entry, size: CGSize(width: 130, height: 48), font: .headline)
                Text(game.when).font(.footnote).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(12)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(game.entry.title)
        .accessibilityValue(game.note)
        .accessibilityHint(PressToPlay.enabled ? L("Starts the game. Touch and hold for more.") : L("Opens the game's page"))
        .accessibilityAddTraits(.isButton)
    }
}

extension LibraryReadyGame {
    /// "Played yesterday", without the store.
    var when: String { note.hasPrefix(store + " · ") ? String(note.dropFirst(store.count + 3)) : note }
}

// MARK: - Sidebar

struct LibraryHomeSidebar: View {
    let games: [LibraryReadyGame]
    let close: () -> Void
    let tab: (NewLookTab) -> Void
    let open: (LibraryEntry) -> Void
    /// The pinned games themselves, as rows (the sidebar over an upright iPhone).
    let pinnedRows: Bool
    /// After a row was picked (the sidebar over the page goes).
    var picked: () -> Void = {}
    @ObservedObject private var model = LibraryHomeModel.shared
    @ObservedObject private var pins = LibraryPins.shared

    var body: some View {
        GeometryReader { geo in
            let low = geo.size.height < 560
            VStack(spacing: 0) {
                HStack {
                    Text(verbatim: "Madeira").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(action: close) {
                        Image(systemName: "sidebar.leading").font(.body.weight(.semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("Hide the sidebar"))
                    .padItem("fx-side-hide", capsule: true, press: close)
                }
                .padding(.leading, 20).padding(.trailing, 8).padding(.top, 8)
                ScrollViewReader { reader in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 2) {
                            places
                            if low { tabs.padding(.top, 12) }
                        }
                        .padding(.horizontal, 8).padding(.bottom, 8)
                    }
                    .onReceive(PadHighlight.shared.scrollRequest) { id in
                        if id.hasPrefix("fx-side-") { withAnimation(PadHighlight.animation) { reader.scrollTo(id, anchor: .center) } }
                    }
                }
                if !low { tabs.padding(.horizontal, 8).padding(.bottom, 12) }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    @ViewBuilder private var places: some View {
        row("home", L("Library"), "square.grid.2x2", count: games.count, section: .home)
        row("played", L("Last played"), "clock", section: .played)
        if RunBadge.enabled { row("well", L("Runs well"), "checkmark.circle", count: model.games(games, in: .runsWell, pins: []).count, section: .runsWell) }
        row("added", L("Recently added"), "calendar.badge.plus", section: .added)
        let pinned = model.games(games, in: .pinned, pins: pins.ids)
        if pinnedRows, !pinned.isEmpty {
            title(L("Pinned games"))
            ForEach(pinned.prefix(8)) { game in
                button("pin-" + game.id, on: false, action: { picked(); open(game.entry) }) {
                    LibraryArtwork(entry: game.entry).frame(width: 28, height: 42)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    Text(game.entry.title).lineLimit(1)
                    Spacer(minLength: 4)
                }
            }
        } else {
            row("pinned", L("Pinned games"), "pin", count: pinned.isEmpty ? nil : pinned.count, section: .pinned)
        }
        title(L("Stores"))
        ForEach(NewLookStore.shown) { store in
            let count = model.games(games, in: .store(store), pins: []).count
            button("store-" + store.rawValue, on: model.section == .store(store), action: { model.section = .store(store); picked() }) {
                NewLookStoreIcon(store: store, size: 26)
                Text(store.name).lineLimit(1)
                Spacer(minLength: 4)
                if count > 0 { Text(verbatim: "\(count)").foregroundStyle(.secondary) }
            }
        }
    }

    private var tabs: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach([NewLookTab.search, .stores, .settings], id: \.self) { item in
                button("tab-\(item)", on: false, action: { picked(); tab(item) }) {
                    icon(item.symbol)
                    Text(item.title)
                    Spacer(minLength: 4)
                }
            }
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).foregroundStyle(Color.accentColor).frame(width: 26).accessibilityHidden(true)
    }
    private func row(_ id: String, _ title: String, _ symbol: String, count: Int? = nil, section: LibraryHomeModel.Section) -> some View {
        button(id, on: model.section == section, action: { model.section = section; picked() }) {
            icon(symbol)
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            if let count { Text(verbatim: "\(count)").foregroundStyle(.secondary) }
        }
    }
    private func button<Label: View>(_ id: String, on: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            HStack(spacing: 12) { label() }
                .fontWeight(on ? .semibold : .regular)
                .padding(.horizontal, 12).frame(minHeight: 44)
                .background { if on { RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.16)) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? .isSelected : [])
        .padItem("fx-side-" + id, cornerRadius: 12, inset: 0, press: action)
    }
}

/// The sidebar over an upright iPhone, above the tab bar too: it slides in from the leading edge
/// and the page behind it dims. A tap beside it, a swipe back, B or any row closes it.
struct LibraryHomeDrawer: View {
    let tab: (NewLookTab) -> Void
    let open: (LibraryEntry) -> Void
    @ObservedObject private var model = LibraryHomeModel.shared
    @ObservedObject private var ready = NewLookGames.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                if model.drawer {
                    Color.black.opacity(0.5).ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { close() }
                        .accessibilityLabel(L("Hide the sidebar")).accessibilityAddTraits(.isButton)
                        .transition(.opacity)
                    LibraryHomeSidebar(games: ready.all, close: { close() }, tab: tab, open: open, pinnedRows: true, picked: { close() })
                        .frame(width: min(300, geo.size.width * 0.78))
                        .background {
                            Color(white: 0.09).opacity(0.94).ignoresSafeArea()
                        }
                        .overlay(alignment: .trailing) { Color.white.opacity(0.12).frame(width: 0.5).ignoresSafeArea() }
                        .gesture(DragGesture(minimumDistance: 24).onEnded { if $0.translation.width < -48 { close() } })
                        .accessibilityAddTraits(.isModal)
                        .padLayer("library-sidebar", start: "fx-side-home", back: { close() })
                        .transition(reduceMotion ? .opacity : .move(edge: .leading))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(model.drawer)
    }

    private func close() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { model.drawer = false }
    }
}

// MARK: - What Steam's store page says about a game

/// A game's short description, release date and controller support, from Steam's public store.
/// Asked once a game, when its page opens, and kept on disk for 30 days. Only the game's App ID
/// is sent. A game with no Steam match has none.
struct LibraryStoreInfo: Codable, Equatable {
    var text: String
    var released: String?
    var controller: Bool
    var read: Date

    nonisolated private static func file(_ id: Int, _ language: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("madeira-store-info", isDirectory: true).appendingPathComponent("\(id)-\(language).json")
    }

    static func load(_ entry: LibraryEntry) async -> LibraryStoreInfo? {
        guard entry.desktop != true, let id = entry.steamID ?? entry.steamAppID, id > 0 else { return nil }
        let language = SteamLanguage.download
        let file = file(id, language)
        let kept = await Task.detached(priority: .userInitiated) {
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(LibraryStoreInfo.self, from: $0) }
        }.value
        if let kept, Date().timeIntervalSince(kept.read) < 30 * 86_400 { return kept }
        var url = URLComponents(string: "https://store.steampowered.com/api/appdetails")!
        url.queryItems = [URLQueryItem(name: "appids", value: "\(id)"), URLQueryItem(name: "l", value: language),
                          URLQueryItem(name: "filters", value: "basic,release_date,controller_support")]
        var request = URLRequest(url: url.url!); request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2_000_000,
              let found = parse(data, id: id) else { return kept }
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(found).write(to: file, options: .atomic)
        }.value
        return found
    }

    nonisolated static func parse(_ data: Data, id: Int, now: Date = Date()) -> LibraryStoreInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let game = (root["\(id)"] as? [String: Any])?["data"] as? [String: Any],
              let text = game["short_description"] as? String else { return nil }
        let date = game["release_date"] as? [String: Any]
        let released = date?["coming_soon"] as? Bool == true ? nil : date?["date"] as? String
        return LibraryStoreInfo(text: String(plain(text).prefix(600)), released: released.flatMap { $0.isEmpty ? nil : $0 },
                                controller: game["controller_support"] as? String != nil, read: now)
    }

    /// Steam writes the text as HTML: its tags out, its few escapes as the characters they stand for.
    nonisolated static func plain(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (code, character) in [("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: code, with: character)
        }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Small facts under a game's name that wrap to the next line.
struct LibraryHomeFlow: Layout {
    var spacing: CGFloat = 12
    var lines: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, width: proposal.width ?? .infinity).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, spot) in zip(subviews, place(subviews, width: bounds.width).spots) {
            view.place(at: CGPoint(x: bounds.minX + spot.minX, y: bounds.minY + spot.minY), proposal: ProposedViewSize(spot.size))
        }
    }
    private func place(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, spots: [CGRect]) {
        var spots: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0, start = 0
        // The items of a line share its middle.
        func end() { for i in start..<spots.count { spots[i].origin.y += (line - spots[i].height) / 2 }; start = spots.count }
        for view in subviews {
            var size = view.sizeThatFits(.unspecified)
            if size.width > width { size = view.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0, x + size.width > width { end(); x = 0; y += line + lines; line = 0 }
            spots.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing; line = max(line, size.height); widest = max(widest, x - spacing)
        }
        end()
        return (CGSize(width: widest, height: y + line), spots)
    }
}

struct LibraryHomeFact: View {
    let symbol: String
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text).lineLimit(1)
        }
        .font(.subheadline).foregroundStyle(.white.opacity(0.9))
        .accessibilityElement(children: .combine)
    }
}
