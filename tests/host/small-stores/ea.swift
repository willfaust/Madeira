// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// What a player does with EA downloads, on the real EALibrary and EADownloader (check-ea-download-safe.py).
import Foundation
import FoundationNetworking

extension LibraryModel {
    func upsertEA(_ g: EAInstalledGame, previous: EAInstalledGame?, cover: URL?) async {}
    func removeEA(offerID: String) {}
}
enum EAService { static let port = 3216 }
enum MadeiraDock { static var prefix: URL { testRoot } }
struct SteamInstallValue {
    enum Hive { case machine, user }
    enum Content { case string(String), dword(UInt32) }
    init(hive: Hive, key: String, name: String, data: Content, followsInstall: Bool) {}
}
enum SteamInstallRegistry { static func write(_ v: [SteamInstallValue], prefix: URL) throws -> Int { 0 } }
enum EALicense {
    static func child(of folder: URL, named name: String) -> URL? {
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
enum EADigest {
    static func sha1(_ d: Data) -> Data { d }
    static func sha256(_ d: Data) -> Data { d }
    static func hmacSHA256(key: Data, data: Data) -> Data { data }
}
func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
enum EAHardware { static func profile(drive: URL, gpuVendor: UInt16, gpuDevice: UInt16, avx: Bool) -> EAHardwareProfile { EAHardwareProfile() } }
enum EALog { static func event(_ s: String) { LogStore.shared.log(s) } }
/// EA's account services: one game, whose newest build the test server names.
final class EAAPI: @unchecked Sendable {
    static let shared = EAAPI(), userAgent = "test"
    func account() -> EASession? { EASession(userID: "7", personaID: "7", displayName: "player", accessToken: "", accessExpires: .distantFuture, refreshToken: "") }
    func loginURL(profile: EAHardwareProfile) -> URL { URL(string: storeServer)! }
    func signIn(authorizationCode: String) async throws -> EASession { account()! }
    func signOut() {}
    func ownedGames() async throws -> [EAOwnedGame] { [EAOwnedGame(id: "OFR.1", title: "Game", slug: "game", downloadable: true, contentID: "1", executePath: "Game.exe", steam: true)] }
    func images(slug: String) async -> (cover: URL?, wide: URL?) { (nil, nil) }
    func liveBuild(offerID: String) async throws -> EABuild {
        let (d, _) = try await URLSession.shared.data(from: URL(string: storeServer + "/live")!)
        let id = String(decoding: d, as: UTF8.self)
        return EABuild(buildID: id, version: id, type: "Live", liveDate: nil)
    }
    func downloadURL(offerID: String, buildID: String) async throws -> URL { URL(string: storeServer + "/build/\(buildID).zip")! }
}

setvbuf(stdout, nil, _IOLBF, 0)

@MainActor enum Play {
    static let ea = EALibrary.shared, id = "OFR.1"
    static let game = LibraryModel.drive.appendingPathComponent("Program Files/EA Games/Game", isDirectory: true)
    static func text(_ name: String) -> String { String(((try? Data(contentsOf: game.appendingPathComponent(name))).map { String(decoding: $0.prefix(3), as: UTF8.self) }) ?? "missing") }
    static func idle(_ s: Double = 15) async -> Bool { await Try.until(s) { ea.downloads[id] == nil } }
    static var refused: Bool {   // LibraryDetail.start, launchShortcut
        #if FIXED
        return ea.downloads[id] != nil || ea.updateUnfinished(id)
        #else
        return ea.downloads[id] != nil
        #endif
    }
    static func fresh() async {
        await Try.set("live=1&hold=")
        if ea.installed[id] != nil { ea.uninstall(id) } else { ea.cancel(id) }
        await Try.pause(400)
        ea.install(id); _ = await idle()
    }
    /// An update to build 2, stopped after its first file.
    static func halfUpdate() async {
        await Try.set("live=2&hold=b.dat"); ea.install(id)
        _ = await Try.until { text("a.dat") == "two" }
        ea.pause(id); _ = await Try.until { ea.downloads[id]?.state == .paused }
        await Try.set("hold=")
    }

    static func run() async {
        try? FileManager.default.createDirectory(at: LibraryModel.drive, withIntermediateDirectories: true)
        ea.start(); _ = await Try.until { !ea.owned.isEmpty }
        ea.install(id)
        Try.ok(await idle() && ea.installed[id]?.buildID == "1" && text("a.dat") == "one" && !refused, "a game installs and can be played")

        await halfUpdate()
        Try.ok(text("a.dat") == "two" && text("b.dat") == "one", "an update stops half-way")
        ea.cancel(id); await Try.pause(200)
        Try.ok(refused, "a half-finished update that was cancelled is not started")
        Try.ok(ea.updateAvailable(id), "its page offers to finish it")
        ea.install(id)
        Try.ok(await idle() && text("b.dat") == "two" && !refused && !ea.updateAvailable(id), "finishing it makes it playable")

        await fresh(); await halfUpdate(); await Try.set("live=1"); ea.install(id); _ = await idle()
        Try.ok(text("a.dat") == "one" && text("b.dat") == "one", "resumed after EA went back to the old build: no file of the other build stays")

        await fresh(); ea.repair(id); ea.pause(id); _ = await Try.until { ea.downloads[id]?.state == .paused }; ea.cancel(id)
        Try.ok(!refused, "a repair of the same build that was cancelled does not lock the game")

        ea.uninstall(id); await Try.pause(300)
        await Try.set("hold=b.dat"); ea.install(id); _ = await Try.until { text("a.dat") == "one" }
        ea.cancel(id); ea.sessionChanged(active: true); await Try.set("hold="); await Try.pause(500); ea.sessionChanged(active: false)
        await Try.pause(2000)
        Try.ok(ea.installed[id] == nil && ea.downloads[id] == nil && !FileManager.default.fileExists(atPath: game.path), "a cancelled install does not come back after a game")

        await fresh(); await halfUpdate()   // Madeira is closed here; the next run starts it again
    }
    static func restarted() async {
        ea.start(); _ = await Try.until { !ea.owned.isEmpty }
        Try.ok(ea.installed[id] != nil && refused, "Madeira closed in the middle of an update: the game is not started")
        ea.install(id)
        Try.ok(await idle() && text("a.dat") == "two" && text("b.dat") == "two" && !refused, "the update is finished then")
    }
}
Task { @MainActor in
    if CommandLine.arguments.last == "restarted" { await Play.restarted() } else { await Play.run() }
    exit(0)
}
RunLoop.main.run()
