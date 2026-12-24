// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// Stand-ins for what GOGLibrary.swift, GOGAPI.swift and GOGDownloader.swift use of iOS and of the rest of the app, for
// tests/host/check-gog-download-safe.py. The hashes come from check-gog-cloud.py's shim.
import Foundation
import FoundationNetworking
import zlib

let server = ProcessInfo.processInfo.environment["GOG_TEST_SERVER"]!
let testRoot = URL(fileURLWithPath: ProcessInfo.processInfo.environment["GOG_TEST_ROOT"]!, isDirectory: true)

func inflateRaw(_ src: UnsafePointer<UInt8>, _ n: Int, _ dst: UnsafeMutablePointer<UInt8>, _ cap: Int) -> Int {
    var s = z_stream()
    guard inflateInit2_(&s, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return 0 }
    defer { inflateEnd(&s) }
    s.next_in = UnsafeMutablePointer(mutating: src); s.avail_in = uInt(n); s.next_out = dst; s.avail_out = uInt(cap)
    let r = inflate(&s, Z_FINISH)
    return r == Z_STREAM_END ? cap - Int(s.avail_out) : 0
}
let COMPRESSION_ZLIB = 0
func compression_decode_buffer(_ d: UnsafeMutablePointer<UInt8>, _ n: Int, _ s: UnsafePointer<UInt8>, _ m: Int, _ x: Int?, _ a: Int) -> Int { inflateRaw(s, m, d, n) }
extension NSData {
    enum Algorithm { case zlib }
    func decompressed(using: Algorithm) throws -> NSData { throw CocoaError(.featureUnsupported) }   // the service here sends plain JSON
}
struct SHA256 { static func hash(data: Data) -> [UInt8] { Insecure.SHA1.hash(data: data) } }   // names the cache's account, nothing more

protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T; init(wrappedValue: T) { self.wrappedValue = wrappedValue } }
enum UIApplication {
    static let didEnterBackgroundNotification = Notification.Name("background"), didBecomeActiveNotification = Notification.Name("active")
}
@MainActor final class BackgroundRun {
    struct Token {}
    static let shared = BackgroundRun()
    var expire: (() -> Void)?
    func beginTask(_ name: String, expiration: @escaping () -> Void) -> Token { expire = expiration; return Token() }
    func endTask(_ token: Token) { expire = nil }
}
enum SteamSignIn {
    static func flag(_ name: String, default value: Bool) -> Bool { ProcessInfo.processInfo.environment[name].map { $0 != "0" } ?? value }
}
enum StoreDownloadSafe { static var on: Bool { SteamSignIn.flag("MADEIRA_STORE_DOWNLOAD_SAFE", default: true) } }
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()
    func log(_ s: String) { if ProcessInfo.processInfo.environment["GOG_TEST_LOG"] != nil { print(s) } }
}
enum GOGTokenStore {
    nonisolated(unsafe) static var session: GOGSession?
    static func load() -> GOGSession? { session }
    @discardableResult static func save(_ s: GOGSession) -> Bool { session = s; return true }
    static func delete() { session = nil }
}
func wineserver_is_running() -> Int32 { 0 }
func wine_process_is_running() -> Int32 { 0 }
struct LibraryEntry {
    var desktop: Bool?, gogProductID: String?, relativePath = ""
    static func folder(of p: String) -> String { p }
}
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
    nonisolated static var drive: URL { testRoot.appendingPathComponent("drive_c", isDirectory: true) }
    var current: UUID?
    func upsertGOG(_ game: GOGInstalledGame, previous: GOGInstalledGame?, cover: URL?) async {}
    func removeGOG(productID: String) {}
}
@MainActor final class GOGCloud {
    static let shared = GOGCloud()
    var isBusy = false
    func startupCheck() {}
    func forget(_ id: String) {}
}
enum DockInstallers { static let bundleHasMsiexec = false }
struct SteamInstallValue {
    enum Hive { case machine, user }
    enum Content { case string(String), dword(UInt32) }
    init(hive: Hive, key: String, name: String, data: Content, followsInstall: Bool) {}
}
enum SteamInstallRegistry { static func write(_ v: [SteamInstallValue], prefix: URL) throws -> Int { 0 } }
