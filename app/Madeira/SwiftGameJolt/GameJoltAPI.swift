// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

// Game Jolt's website API (docs/GAMEJOLT.md). Game Jolt's official Game API has no
// call for a game's builds or downloads, so this uses the website's own JSON, the same
// three requests the Game Jolt website and client make for the Download button:
//   GET  gamejolt.com/site-api/web/discover/games/overview/<game id>   -> builds
//   POST gamejolt.com/site-api/web/discover/games/builds/get-download-url/<build id>
//   GET  the address that answers (gamejolt.net/site-api/gameserver/<token>) -> the file
// No sign-in: only games anyone can download. Requests are spaced at least a second
// apart, a game's answer is kept for ten minutes, and the User-Agent names Madeira.
// Any answer Madeira cannot read becomes a GameJoltAPIError, never a crash.
// `env.MADEIRA_GAMEJOLT = 0` turns it off (GameJoltLibrary.enabled).

enum GameJoltAPIError: LocalizedError {
    case badLink
    case http(Int)
    case invalid(String)
    case noWindowsBuild

    var errorDescription: String? {
        switch self {
        case .badLink: return "That is not a Game Jolt game link. Open the game on gamejolt.com and copy its address (gamejolt.com/games/<name>/<number>)."
        case .http(let code): return "Game Jolt answered with an error (HTTP \(code)). Try again later."
        case .invalid(let what): return "Game Jolt sent something Madeira could not read (\(what)). Its website may have changed."
        case .noWindowsBuild: return "This game has no Windows download on Game Jolt that Madeira can install (.zip, .7z or .exe)."
        }
    }
    var reason: String {
        switch self {
        case .badLink: return "bad-link"
        case .http(let code): return "http-\(code)"
        case .invalid(let what): return "invalid-" + what
        case .noWindowsBuild: return "no-windows-build"
        }
    }
}

struct GameJoltBuild: Codable, Hashable, Sendable {
    var id: Int
    var filename: String
    var size: Int64
    var version: String
    var windows64: Bool
}

struct GameJoltGame: Codable, Identifiable, Hashable, Sendable {
    var id: Int
    var title: String
    var cover: URL?
    var builds: [GameJoltBuild]
}

enum GameJoltFormat {
    /// The game id of a link such as https://gamejolt.com/games/some-name/123456.
    static func gameID(link: String) -> Int? {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text.contains("://") ? text : "https://" + text),
              let host = url.host?.lowercased(), host == "gamejolt.com" || host == "www.gamejolt.com" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 3, parts[0] == "games", let id = Int(parts[2]), id > 0 else { return nil }
        return id
    }

    private static func int(_ any: Any?) -> Int? {
        if let n = any as? Int { return n }
        if let n = any as? Double { return Int(exactly: n.rounded(.towardZero)) }
        if let s = any as? String { return Int(s) }
        return nil
    }
    private static func flag(_ any: Any?) -> Bool {
        if let b = any as? Bool { return b }
        if let n = int(any) { return n != 0 }
        return false
    }

    /// The game and its Windows builds out of the overview answer.
    static func game(id: Int, overview data: Data) throws -> GameJoltGame {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let payload = root["payload"] as? [String: Any] else { throw GameJoltAPIError.invalid("overview") }
        let info = payload["game"] as? [String: Any] ?? [:]
        let title = (info["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cover = ((info["img_thumbnail"] as? String) ?? ((info["header_media_item"] as? [String: Any])?["img_url"] as? String))
            .flatMap { URL(string: $0) }
        let raw = payload["builds"] as? [[String: Any]] ?? []
        var builds: [GameJoltBuild] = []
        for item in raw {
            guard let bid = int(item["id"]), flag(item["os_windows"]) || flag(item["os_windows_64"]) else { continue }
            // Only downloadable builds (not the browser-playable ones).
            if let type = item["type"] as? String, type != "downloadable" { continue }
            let file = item["primary_file"] as? [String: Any] ?? [:]
            builds.append(GameJoltBuild(id: bid, filename: (file["filename"] as? String) ?? "",
                                        size: Int64(int(file["filesize"]) ?? 0),
                                        version: (item["version_number"] as? String) ?? "",
                                        windows64: flag(item["os_windows_64"])))
        }
        return GameJoltGame(id: id, title: title.isEmpty ? "Game Jolt game \(id)" : title, cover: cover, builds: builds)
    }

    /// The build to install: a .zip or .7z before an .exe, a 64-bit one first, then the biggest.
    static func choose(_ builds: [GameJoltBuild]) -> GameJoltBuild? {
        func rank(_ b: GameJoltBuild) -> (Int, Int, Int64)? {
            let name = b.filename.lowercased()
            let kind = name.hasSuffix(".zip") || name.hasSuffix(".7z") ? 0 : (name.hasSuffix(".exe") ? 1 : -1)
            if kind < 0 { return nil }
            return (kind, b.windows64 ? 0 : 1, -b.size)
        }
        return builds.compactMap { b in rank(b).map { (b, $0) } }
            .min { $0.1 < $1.1 }?.0
    }

    /// `payload.url` of an answer.
    static func url(in data: Data) throws -> URL {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let payload = root["payload"] as? [String: Any],
              let text = payload["url"] as? String, let url = URL(string: text), url.scheme == "https" else {
            throw GameJoltAPIError.invalid("download-url")
        }
        return url
    }
}

actor GameJoltAPI {
    static let shared = GameJoltAPI()
    private static let site = "https://gamejolt.com/site-api/web/discover/games/"
    private var lastRequest = Date.distantPast
    private var cache: [Int: (Date, GameJoltGame)] = [:]

    static var userAgent: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return "Madeira/\(version) (+https://github.com/camhoc/Madeira)"
    }

    /// At most one request a second.
    private func pace() async {
        let wait = 1.0 - Date().timeIntervalSince(lastRequest)
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        lastRequest = Date()
    }

    private func send(_ request: URLRequest) async throws -> Data {
        await pace()
        var request = request
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw GameJoltAPIError.http(status) }
        return data
    }

    func game(id: Int) async throws -> GameJoltGame {
        if let (when, game) = cache[id], Date().timeIntervalSince(when) < 600 { return game }
        guard let url = URL(string: Self.site + "overview/\(id)") else { throw GameJoltAPIError.badLink }
        let game = try GameJoltFormat.game(id: id, overview: try await send(URLRequest(url: url)))
        cache[id] = (Date(), game)
        return game
    }

    /// The file's download request for a build.
    func downloadRequest(build: Int) async throws -> URLRequest {
        guard let url = URL(string: Self.site + "builds/get-download-url/\(build)") else { throw GameJoltAPIError.badLink }
        var post = URLRequest(url: url)
        post.httpMethod = "POST"
        post.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        post.httpBody = Data("forceDownload=true".utf8)
        var address = try GameJoltFormat.url(in: try await send(post))
        // The address is either the file or a token page that answers with the file's address.
        if address.path.contains("/site-api/gameserver/") {
            address = try GameJoltFormat.url(in: try await send(URLRequest(url: address)))
        }
        var request = URLRequest(url: address)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }
}
