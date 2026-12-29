// SPDX-License-Identifier: GPL-3.0-or-later
//
//  StoreArt.swift
//  Madeira
//
//  [store-art] The stores' own pictures (Dec 26 2026).
//
//  - A store's app in the library (Battle.net, the EA app, Epic, GOG Galaxy, itch.io, Rockstar, Steam, Ubisoft Connect)
//    gets that store's cover. It had none: such an entry has no cover file and no Steam match, so
//    LibraryCoverCache.Source.entry gave nil and the card stayed the empty dark one.
//  - Only the installed app, never its installer: an installer's card stays empty, so people know it can go.
//  - The Stores list shows the stores' logos instead of a letter. Xbox's and Amazon's come from Apple's
//    App Store (no logo of theirs is ours to ship); until that has loaded, the letter.
//  - A picture a player chose always wins, and "Use Store Picture" / "Reset Icon" goes back to these.
//    It also outlives the card: removed and added again, a store's app gets the chosen picture back.
//
//  The pictures are drawn by tools/store-art/store-art.js; the logos are from Simple Icons (THIRD-PARTY-NOTICES.md).
//  Off: env.MADEIRA_STORE_ART = 0 (read once, at app start).
//

import UIKit

enum StoreArt {
    static let on = MadeiraConfig.flag("MADEIRA_STORE_ART")

    /// The store whose installed app this program is, by its lowercased path parts; nil for anything else, installers included.
    static func launcher(_ relativePath: String) -> String? {
        let parts = relativePath.lowercased().split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        guard let program = parts.last else { return nil }
        let folder = parts.dropLast().last ?? ""
        switch program {
        // In its own folder only: a Battle.net.exe copied elsewhere (C:\Battle.net.exe) can't start, so it stays empty too.
        case "battle.net.exe", "battle.net launcher.exe": return folder.hasPrefix("battle.net") ? "battle-net" : nil
        case "eadesktop.exe", "ealauncher.exe": return "ea"
        case "epicgameslauncher.exe": return "epic"
        case "galaxyclient.exe": return "gog"
        case "itch.exe": return "itch"
        case "launcher.exe", "launcherpatcher.exe": return Array(parts.dropLast().suffix(2)) == ["rockstar games", "launcher"] ? "rockstar" : nil
        case "steam.exe": return "steam"
        case "ubisoftconnect.exe", "upc.exe": return "ubisoft"
        default: return nil
        }
    }
    static func launcher(_ entry: LibraryEntry) -> String? {
        guard on, entry.desktop != true, entry.steamAppID == nil else { return nil }
        return entry.bigPicture == true ? "steam" : launcher(entry.relativePath)
    }

    private static func bundled(_ name: String, _ type: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: type, subdirectory: "store-art")
    }

    /// The store's cover, for an entry without a picture of its own (a chosen one or a Steam match).
    static func cover(_ entry: LibraryEntry) -> URL? {
        guard entry.coverFile == nil, entry.steamID == nil, let store = launcher(entry) else { return nil }
        return bundled(store + "-cover", "jpg")
    }

    // MARK: A chosen picture outlives its card

    private static func keptName(_ store: String) -> String { "launcher-\(store).jpg" }
    private static func file(_ name: String) -> URL {
        LibraryModel.documents.appendingPathComponent("madeira-art", isDirectory: true).appendingPathComponent(name)
    }

    /// The picture chosen for this store's app before its card was removed.
    static func keptCover(_ entry: LibraryEntry) -> String? {
        guard let store = launcher(entry), FileManager.default.fileExists(atPath: file(keptName(store)).path) else { return nil }
        return keptName(store)
    }

    /// The card is about to be removed: its chosen picture is kept for the next one, or forgotten when it had none.
    static func keepCover(of entry: LibraryEntry) {
        guard let store = launcher(entry) else { return }
        let kept = keptName(store), fm = FileManager.default
        guard let name = entry.coverFile.map({ URL(fileURLWithPath: $0).lastPathComponent }) else {
            try? fm.removeItem(at: file(kept))
            return
        }
        guard name != kept, let data = try? Data(contentsOf: file(name)) else { return }
        try? data.write(to: file(kept), options: .atomic)
        Task { @MainActor in LibraryCoverCache.Source.coverFileChanged(named: kept) }
    }

    // MARK: The Stores list

    /// The store's logo in the app; nil: its letter.
    static func icon(_ store: NewLookStore) -> UIImage? {
        guard on, let url = bundled(store.rawValue + "-icon", "png") else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    /// Microsoft's and Amazon's logos are not in the app (Simple Icons leaves them out as too protected): the picture of the company's own app
    /// on Apple's App Store, fetched once and kept. Xbox: the Xbox app. Amazon Games: Luna Controller (a gamepad), as Amazon
    /// has no Amazon Games app there and Luna is where that library's games are claimed.
    static func appStoreApp(_ store: NewLookStore) -> (id: Int, bundleID: String)? {
        switch store {
        case .xbox: return (736179781, "com.microsoft.smartglass")
        case .amazon: return (1528364633, "com.amazon.peripherals.controller")
        default: return nil
        }
    }
    static func appStoreIcon(_ store: NewLookStore) async -> UIImage? {
        guard on, let wanted = appStoreApp(store) else { return nil }
        let file = LibraryCoverCache.folder.deletingLastPathComponent().appendingPathComponent("madeira-store-icon-\(store.rawValue).jpg")
        if let kept = UIImage(contentsOfFile: file.path) { return kept }
        guard let page = URL(string: "https://itunes.apple.com/lookup?id=\(wanted.id)"),
              let (json, _) = try? await URLSession.shared.data(from: page),
              let picture = appStorePicture(json, bundleID: wanted.bundleID),
              let (data, response) = try? await URLSession.shared.data(from: picture),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 5_000_000,
              let image = UIImage(data: data) else { return nil }
        try? data.write(to: file, options: .atomic)
        return image
    }
    /// The picture's address in Apple's answer; nil when the answer is about any other app.
    static func appStorePicture(_ json: Data, bundleID: String) -> URL? {
        struct Answer: Decodable {
            struct App: Decodable { let bundleId: String; let artworkUrl512: URL }
            let results: [App]
        }
        guard let app = (try? JSONDecoder().decode(Answer.self, from: json))?.results.first,
              app.bundleId == bundleID, app.artworkUrl512.scheme == "https" else { return nil }
        return app.artworkUrl512
    }
}
