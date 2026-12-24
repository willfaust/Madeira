// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// What a player does with itch.io and Game Jolt downloads, on the real libraries (check-itch-download-safe.py).
import Foundation
import FoundationNetworking

enum GameMover { static let keepsSettings = true }
extension LibraryModel {
    func upsertItch(_ g: ItchInstalledGame, cover: URL?, setupFinished: Bool = false) async {}
    func removeItch(gameID: Int) {}
    func upsertGameJolt(title: String, programPath: String, previous: String?, installBytes: Int64, cover: URL?) async {}
    func removeGameJolt(programPath: String) {}
}
enum ItchKeyStore {
    static func load() -> String? { ProcessInfo.processInfo.environment["STORE_TEST_KEY"] }
    @discardableResult static func save(_ key: String) -> Bool { true }
    static func delete() {}
}

setvbuf(stdout, nil, _IOLBF, 0)

@MainActor enum Play {
    static let itch = ItchLibrary.shared, jolt = GameJoltLibrary.shared, fm = FileManager.default
    static func there(_ path: String) -> Bool { fm.fileExists(atPath: LibraryModel.drive.appendingPathComponent(path).path) }
    static func paused(_ id: Int) async -> Bool { await Try.until { itch.downloads[id]?.state == .paused } }
    static func done(_ id: Int, _ s: Double = 15) async -> Bool { await Try.until(s) { itch.downloads[id] == nil && itch.installed[id] != nil } }
    static func failed(_ id: Int) -> String? { if case .failed(let why)? = itch.downloads[id]?.state { return why }; return nil }

    static func run() async {
        try? fm.createDirectory(at: LibraryModel.drive, withIntermediateDirectories: true)
        itch.start()
        _ = await Try.until { itch.accountName != nil && itch.libraryUpdated != nil }

        // Game 1: one .zip with the game in it.
        await Try.set("hold=half"); itch.install(1)
        _ = await Try.until { (itch.downloads[1]?.progress.doneBytes ?? 0) > 0 }
        itch.pause(1); itch.install(1); await Try.set("hold=")
        Try.ok(await done(1, 6), "Resume pressed while the pause had not finished goes on")
        itch.cancel(1); itch.uninstall(1); await Try.pause(500)

        await Try.set("hold=half"); itch.install(1)
        _ = await Try.until { (itch.downloads[1]?.progress.doneBytes ?? 0) > 0 }
        await Try.toBackground()
        UIApplication.shared.expire?(); NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await Try.set("hold=")
        Try.ok(await done(1, 6), "paused by iOS in the background, it goes on when Madeira is back")
        itch.cancel(1); itch.uninstall(1); await Try.pause(500)

        // The archive has 4 MB: 12 MB are enough at the start, and still are once 2 of the 4 are here.
        testFree = 13_000_000
        await Try.set("hold=half"); itch.install(1)
        _ = await Try.until { (itch.downloads[1]?.progress.doneBytes ?? 0) >= 2_000_000 }
        itch.pause(1); _ = await paused(1)
        testFree -= 2_000_000; await Try.set("hold="); itch.install(1)
        _ = await Try.until { failed(1) != nil || itch.installed[1] != nil }
        Try.ok(itch.installed[1] != nil, "a paused download goes on with the space it had at the start" + (failed(1).map { " (\($0.prefix(40)))" } ?? ""))
        testFree = 5_000_000; itch.cancel(1); itch.uninstall(1); await Try.pause(500); itch.install(1)
        _ = await Try.until { failed(1) != nil || itch.installed[1] != nil }
        Try.ok(failed(1)?.hasPrefix("Not enough free space") == true, "too little space is still refused")
        testFree = 1 << 40; itch.cancel(1); await Try.pause(300)

        await Try.set("hold=half"); itch.install(1)
        _ = await Try.until { (itch.downloads[1]?.progress.doneBytes ?? 0) > 0 }
        itch.pause(1); itch.sessionChanged(active: true); _ = await paused(1); await Try.set("hold="); itch.sessionChanged(active: false)
        await Try.pause(1500)
        Try.ok(itch.downloads[1]?.state == .paused, "a download paused just before a game stays paused after it")
        itch.cancel(1); await Try.pause(300)

        // Game 2: a .zip that holds the game's real archive.
        let inner = LibraryModel.drive.appendingPathComponent("itch/Nested/..madeira-inner.unpacking")
        await Try.set("clear=1"); itch.install(2)
        _ = await Try.until { fm.fileExists(atPath: inner.path) }
        itch.pause(2); let stopped = await paused(2)
        itch.install(2)
        let whole = await done(2, 40), asked = await Try.count("nested.zip")
        Try.ok(stopped && whole && asked == 1 && there("itch/Nested/Nested.exe") && !there("itch/Nested/inner.zip"), "a pause while the archive inside unpacks does not download it again (downloads: \(asked))")
        itch.uninstall(2); await Try.pause(500)
        itch.install(2); _ = await Try.until { fm.fileExists(atPath: inner.path) }
        itch.pause(2); _ = await paused(2); itch.cancel(2); await Try.pause(500)
        Try.ok(!there("itch/Nested") && itch.installed[2] == nil, "cancelled there, nothing of the game stays")

        await Try.set("down=1"); itch.install(3)
        _ = await Try.until { failed(3) != nil }
        Try.ok(failed(3)?.contains("no Windows download") == false, "itch.io not answering is not called a missing Windows download (\(failed(3)?.prefix(50) ?? "-"))")
        await Try.set("down="); itch.cancel(3)

        // Game Jolt: the same archive.
        await Try.set("clear=1")
        let gjInner = LibraryModel.drive.appendingPathComponent("gamejolt/Jolt/..madeira-inner.unpacking")
        jolt.add(link: "https://gamejolt.com/games/jolt/9")
        _ = await Try.until { fm.fileExists(atPath: gjInner.path) }
        jolt.cancel(); _ = await Try.until { !jolt.busy }
        jolt.add(link: "https://gamejolt.com/games/jolt/9"); _ = await Try.until(40) { !jolt.busy }
        let times = await Try.count("nested.zip")
        Try.ok(jolt.installed[9] != nil && times == 1, "Game Jolt: cancelled while unpacking and added again, it is not downloaded again (downloads: \(times))" + (jolt.failure.map { " \($0)" } ?? ""))
        jolt.uninstall(9); await Try.pause(500)
        await Try.set("cut=1"); testFree = 13_000_000 
        jolt.add(link: "https://gamejolt.com/games/small/8"); _ = await Try.until { !jolt.busy }
        await Try.set("cut="); testFree -= 2_000_000
        jolt.add(link: "https://gamejolt.com/games/small/8"); _ = await Try.until { !jolt.busy }
        Try.ok(jolt.installed[8] != nil, "Game Jolt: a download the connection cut goes on with the space it had" + (jolt.failure.map { " (\($0.prefix(40)))" } ?? ""))
        testFree = 1 << 40

        // A free game added by its link.
        itch.add(ItchOwnedGame(id: 50, title: "Added", cover: nil, downloadKeyID: 0))
    }

    /// Madeira starts while itch.io cannot be reached; the connection comes later.
    static func offline() async {
        itch.start(); await Try.pause(1000)
        Try.ok(itch.signedIn && itch.game(1) != nil && itch.game(50) != nil, "started offline: the library and the added game are listed")
        await Try.set("down=")
        await itch.refreshLibrary(interactive: false)
        Try.ok(itch.game(1) != nil && itch.game(50) != nil, "refreshed once online: the added game is still listed")
        itch.add(ItchOwnedGame(id: 51, title: "Second", cover: nil, downloadKeyID: 0))
    }
    static func later() async {
        itch.start(); _ = await Try.until { itch.accountName != nil && itch.game(1) != nil }
        Try.ok(itch.game(51) != nil && itch.game(50) != nil, "a game added then is there at the next start, with the one before")
    }
}
Task { @MainActor in
    switch CommandLine.arguments.last { case "offline": await Play.offline(); case "later": await Play.later(); default: await Play.run() }
    exit(0)
}
RunLoop.main.run()
