// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// What a player does with GOG downloads, on the real GOGLibrary, GOGAPI and GOGDownloader (check-gog-download-safe.py).
import Foundation
import FoundationNetworking

setvbuf(stdout, nil, _IOLBF, 0)

@MainActor enum Play {
    static let gog = GOGLibrary.shared, id = "100"
    static let game = LibraryModel.drive.appendingPathComponent("GOG Games/Game", isDirectory: true)
    static func ok(_ c: Bool, _ what: String) { print((c ? "PASS: " : "FAIL: ") + what) }
    static func set(_ q: String) async { _ = try? await URLSession.shared.data(from: URL(string: server + "/ctl?" + q)!) }
    static func text(_ name: String) -> String { String(((try? String(contentsOf: game.appendingPathComponent(name), encoding: .utf8)) ?? "missing").prefix(4)) }
    static func until(_ seconds: Double = 12, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if done() { return true }; try? await Task.sleep(nanoseconds: 5_000_000) }
        return done()
    }
    static func idle(_ seconds: Double = 12) async -> Bool { await until(seconds) { gog.downloads[id] == nil } }
    static func post(_ n: Notification.Name) async { await Task.detached { NotificationCenter.default.post(name: n, object: nil) }.value }
    /// Whether Play refuses the game (LibraryDetail.start, launchShortcut).
    static var refused: Bool {
        #if FIXED
        return gog.downloads[id] != nil || gog.updateUnfinished(id)
        #else
        return gog.downloads[id] != nil
        #endif
    }
    static func fresh() async {   // build 1 installed, nothing running
        await set("latest=1&hold=&expire=0&failrenew=0")
        if gog.downloads[id] != nil { gog.cancel(id); _ = await until { gog.downloads[id] == nil } }
        try? await Task.sleep(nanoseconds: 300_000_000)
        gog.error = nil
        gog.install(id); _ = await idle()
        gog.repair(id); _ = await idle()
    }
    /// An update to build 2, stopped after its first file.
    static func halfUpdate() async {
        await set("latest=2&hold=b.dat")
        gog.install(id)
        _ = await until { text("a.dat") == "two " }
        gog.pause(id)
        _ = await until { gog.downloads[id]?.state == .paused }
        await set("hold=")
    }

    static func run() async {
        try? FileManager.default.createDirectory(at: LibraryModel.drive, withIntermediateDirectories: true)
        gog.start()
        do { try await gog.signIn(code: "abcdefghijklmnopqrstuvwxyz") } catch { ok(false, "sign in: \(error)"); return }
        gog.install(id)
        ok(await idle() && gog.installed[id] != nil && text("a.dat") == "one ", "a game installs")

        await halfUpdate()
        ok(gog.downloads[id]?.state == .paused && text("a.dat") == "two " && text("b.dat") == "one ", "an update stops half-way")
        await set("latest=1")   // GOG took build 2 back
        gog.install(id); _ = await idle()
        ok(text("a.dat") == "one " && text("b.dat") == "one ", "resumed after GOG went back to the old build: no file of the other build stays")

        await fresh(); await halfUpdate()
        gog.cancel(id); try? await Task.sleep(nanoseconds: 200_000_000)
        ok(refused, "a half-finished update that was cancelled is not started")
        ok(gog.updateAvailable(id), "its page offers to finish it")
        gog.install(id)
        ok(await idle() && text("a.dat") == "two " && text("b.dat") == "two " && !refused, "finishing it makes it playable")

        await fresh()
        await set("latest=2&hold=b.dat"); gog.install(id); _ = await until { text("a.dat") == "two " }
        gog.pause(id); gog.install(id); await set("hold=")
        ok(await idle(4) && text("b.dat") == "two ", "Resume pressed while the pause had not finished goes on")

        await fresh()
        await set("latest=2&hold=b.dat"); gog.install(id); _ = await until { text("a.dat") == "two " }
        await post(UIApplication.didEnterBackgroundNotification)
        _ = await until { BackgroundRun.shared.expire != nil }
        BackgroundRun.shared.expire?(); NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await set("hold=")
        ok(await idle(4) && text("b.dat") == "two ", "paused by iOS in the background, it goes on when Madeira is back")

        await fresh()
        try? Data("bad ".utf8 + Data(count: 6000)).write(to: game.appendingPathComponent("a.dat"))
        let size = (try? FileManager.default.attributesOfItem(atPath: game.appendingPathComponent("a.dat").path)[.size] as? NSNumber)?.intValue
        gog.repair(id); gog.pause(id); _ = await until { gog.downloads[id]?.state == .paused }
        gog.sessionChanged(active: true); gog.install(id); gog.sessionChanged(active: false)
        ok(await idle() && size == 6004 && text("a.dat") == "one ", "a repair resumed right after a game still repairs")

        await fresh()
        try? Data("bad".utf8).write(to: game.appendingPathComponent("a.dat")); try? Data("bad".utf8).write(to: game.appendingPathComponent("b.dat"))
        await set("hold=b.dat"); gog.repair(id); _ = await until { text("a.dat") == "one " }
        gog.cancel(id); await set("hold="); try? await Task.sleep(nanoseconds: 300_000_000)
        ok(!refused && !gog.updateAvailable(id), "a cancelled repair of the same build does not lock the game")

        await fresh()
        GOGCloud.shared.isBusy = true
        gog.uninstall(id)
        ok(gog.installed[id] != nil && gog.error != nil, "an uninstall that a save sync blocks says so")
        GOGCloud.shared.isBusy = false; gog.error = nil

        await fresh()
        await set("latest=2&hold=b.dat"); gog.install(id); _ = await until { text("a.dat") == "two " }
        gog.sessionChanged(active: true); _ = await until { gog.downloads[id]?.state == .paused }
        await set("hold=")
        GOGCloud.shared.isBusy = true; gog.sessionChanged(active: false); GOGCloud.shared.isBusy = false
        ok(await idle(9) && gog.error == nil, "after a game, a save check only delays the download")

        await fresh()
        await set("latest=2&expire=1&failrenew=1"); gog.install(id)
        ok(await idle(20) && text("b.dat") == "two ", "new addresses that the first request did not get are asked for again")

        await fresh()
        let junk = game.appendingPathComponent("junk", isDirectory: true)
        try? FileManager.default.createDirectory(at: junk, withIntermediateDirectories: true)
        for n in 0..<30000 { FileManager.default.createFile(atPath: junk.appendingPathComponent("\(n)").path, contents: nil) }
        gog.uninstall(id); gog.install(id)
        _ = await idle(20); try? await Task.sleep(nanoseconds: 1_500_000_000)
        ok(gog.installed[id] != nil && text("a.dat") == "one " && text("b.dat") == "one " && text("game.exe") == "MZ o", "installed again right after an uninstall: every file is there")

        gog.uninstall(id); try? await Task.sleep(nanoseconds: 1_500_000_000)
        await set("hold=b.dat"); gog.install(id); _ = await until { text("a.dat") == "one " }
        gog.cancel(id); gog.sessionChanged(active: true); await set("hold="); try? await Task.sleep(nanoseconds: 300_000_000); gog.sessionChanged(active: false)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        ok(gog.installed[id] == nil && gog.downloads[id] == nil && !FileManager.default.fileExists(atPath: game.path), "a cancelled install does not come back after a game")
    }
}
Task { @MainActor in await Play.run(); exit(0) }
RunLoop.main.run()
