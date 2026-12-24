// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// Stand-ins for what the itch.io, Game Jolt and EA libraries use of iOS and of the rest of the app, for
// tests/host/check-itch-download-safe.py and check-ea-download-safe.py.
import Foundation
import FoundationNetworking

let storeServer = ProcessInfo.processInfo.environment["STORE_TEST_SERVER"]!
let testRoot = URL(fileURLWithPath: ProcessInfo.processInfo.environment["STORE_TEST_ROOT"]!, isDirectory: true)
/// The free space the device says it has.
nonisolated(unsafe) var testFree: Int64 = 1 << 40

struct SHA256 {   // names accounts and builds, nothing more
    static func hash(data: Data) -> [UInt8] {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in data { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return (0..<8).map { UInt8(truncatingIfNeeded: h >> (8 * UInt64($0))) }
    }
}
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T; init(wrappedValue: T) { self.wrappedValue = wrappedValue } }
struct UIBackgroundTaskIdentifier: Equatable { var n: Int; static let invalid = UIBackgroundTaskIdentifier(n: 0) }
@MainActor final class UIApplication {
    static let shared = UIApplication()
    nonisolated static let didEnterBackgroundNotification = Notification.Name("background"), didBecomeActiveNotification = Notification.Name("active")
    var expire: (() -> Void)?
    func beginBackgroundTask(withName: String, expirationHandler: @escaping () -> Void) -> UIBackgroundTaskIdentifier { expire = expirationHandler; return .init(n: 1) }
    func endBackgroundTask(_ t: UIBackgroundTaskIdentifier) {}
}
enum SteamSignIn {
    static func flag(_ name: String, default value: Bool) -> Bool { ProcessInfo.processInfo.environment[name].map { $0 != "0" } ?? value }
}
enum MadeiraConfig { static func flag(_ name: String, fallback: Bool) -> Bool { SteamSignIn.flag(name, default: fallback) } }
enum StoreDownloadSafe { static var on: Bool { SteamSignIn.flag("MADEIRA_STORE_DOWNLOAD_SAFE", default: true) } }
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()
    func log(_ s: String) { if ProcessInfo.processInfo.environment["STORE_TEST_LOG"] != nil { print(s) } }
}
func wineserver_is_running() -> Int32 { 0 }
func wine_process_is_running() -> Int32 { 0 }
struct LibraryEntry { var itchGameID: Int?, relativePath = "" }
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
    nonisolated static var drive: URL { testRoot.appendingPathComponent("drive_c", isDirectory: true) }
    var current: UUID?
    var entries: [LibraryEntry] = []
}

@MainActor enum Try {
    static func ok(_ c: Bool, _ what: String) { print((c ? "PASS: " : "FAIL: ") + what) }
    static func set(_ q: String) async { _ = try? await URLSession.shared.data(from: URL(string: storeServer + "/ctl?" + q)!) }
    static func count(_ name: String) async -> Int {
        guard let (d, _) = try? await URLSession.shared.data(from: URL(string: storeServer + "/count?name=" + name)!) else { return -1 }
        return Int(String(decoding: d, as: UTF8.self)) ?? -1
    }
    static func until(_ seconds: Double = 15, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if done() { return true }; try? await Task.sleep(nanoseconds: 3_000_000) }
        return done()
    }
    static func pause(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
    static func toBackground() async {
        await Task.detached { NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil) }.value
        _ = await until(3) { UIApplication.shared.expire != nil }
    }
}
extension URL { static var documentsDirectory: URL { testRoot } }
extension URLError { var downloadTaskResumeData: Data? { nil } }
