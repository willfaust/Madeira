// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Drives the production Amazon store against a stand-in for Amazon (tests/host/check-amazon-store.py builds and runs it).
// Arguments: a folder with builds made by the script (<build>/manifest.proto, <build>/files/<sha256>), and a scratch folder.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: What Apple's frameworks do in the app

#if !canImport(ObjectiveC)
func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
#endif
typealias CFString = String
typealias CFData = Data
typealias CFDictionary = [String: Any]
typealias OSStatus = Int32
let errSecSuccess: OSStatus = 0, errSecParam: OSStatus = -50, errSecItemNotFound: OSStatus = -25300
let kSecClass = "class", kSecClassGenericPassword = "genp", kSecAttrService = "svce", kSecAttrAccount = "acct", kSecValueData = "v_Data"
let kSecAttrAccessible = "pdmn", kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly = "cku", kSecAttrSynchronizable = "sync"
let kSecReturnData = "r_Data", kSecMatchLimit = "m_Limit", kSecMatchLimitOne = "m_LimitOne"
let kSecAttrKeyType = "type", kSecAttrKeyTypeRSA = "42", kSecAttrKeyClass = "kcls", kSecAttrKeyClassPublic = "0"
let kSecRandomDefault = 0
func SecRandomCopyBytes(_ rnd: Int, _ count: Int, _ bytes: inout [UInt8]) -> OSStatus { for i in 0..<count { bytes[i] = .random(in: 0...255) }; return 0 }
nonisolated(unsafe) var keychain: [String: [String: Any]] = [:]
func SecItemAdd(_ q: CFDictionary, _ r: Int?) -> OSStatus { keychain[q[kSecAttrService] as! String] = q; return 0 }
func SecItemDelete(_ q: CFDictionary) { keychain[q[kSecAttrService] as! String] = nil }
func SecItemCopyMatching(_ q: CFDictionary, _ r: inout AnyObject?) -> OSStatus {
    guard let data = keychain[q[kSecAttrService] as! String]?[kSecValueData] as? Data else { return errSecItemNotFound }
    r = data as NSData; return 0
}
func tool(_ arguments: [String], input: Data? = nil) -> (Int32, Data) {
    let p = Process(), out = Pipe(), name = NSTemporaryDirectory() + "/amz-" + UUID().uuidString
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = arguments.map { $0 == "@in" ? name : $0 }
    p.standardOutput = out; p.standardError = FileHandle.nullDevice
    if let input { try! input.write(to: URL(fileURLWithPath: name)) }
    try! p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit(); try? FileManager.default.removeItem(atPath: name)
    return (p.terminationStatus, data)
}
struct SecKey { let pkcs1: Data }
enum SecKeyAlgorithm { case rsaSignatureMessagePKCS1v15SHA256 }
func SecKeyCreateWithData(_ d: CFData, _ a: CFDictionary, _ e: Int?) -> SecKey? { SecKey(pkcs1: d) }
func SecKeyVerifySignature(_ k: SecKey, _ a: SecKeyAlgorithm, _ message: CFData, _ signature: CFData, _ e: Int?) -> Bool {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory() + "/amz-key-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let pem = tool(["openssl", "rsa", "-RSAPublicKey_in", "-inform", "DER", "-in", "@in", "-pubout"], input: k.pkcs1).1
    try! pem.write(to: dir.appendingPathComponent("k")); try! signature.write(to: dir.appendingPathComponent("s"))
    return tool(["openssl", "dgst", "-sha256", "-verify", dir.path + "/k", "-signature", dir.path + "/s", "@in"], input: message).0 == 0
}
let COMPRESSION_LZMA = 0
func compression_decode_buffer(_ dst: UnsafeMutablePointer<UInt8>, _ cap: Int, _ src: UnsafePointer<UInt8>, _ n: Int, _ s: Int?, _ a: Int) -> Int {
    let out = tool(["xz", "-dc", "@in"], input: Data(bytes: src, count: n)).1
    out.copyBytes(to: dst, count: min(cap, out.count)); return min(cap, out.count)
}
struct SHA256 {
    private static let k: [UInt32] = {
        var out: [UInt32] = [], n = 2
        while out.count < 64 {
            if !(2..<n).contains(where: { $0 * $0 <= n && n % $0 == 0 }) { let c = cbrt(Double(n)); out.append(UInt32((c - c.rounded(.down)) * 4294967296)) }
            n += 1
        }
        return out
    }()
    private var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private var rest: [UInt8] = [], count: UInt64 = 0
    static func hash(data: Data) -> [UInt8] { var s = SHA256(); s.update(data: data); return s.finalize() }
    mutating func update(data: Data) {
        count += UInt64(data.count); rest += data
        var at = 0
        while rest.count - at >= 64 { block(at); at += 64 }
        rest.removeFirst(at)
    }
    mutating func finalize() -> [UInt8] {
        let bits = count * 8
        rest.append(0x80); while rest.count % 64 != 56 { rest.append(0) }
        rest += (0..<8).map { UInt8(truncatingIfNeeded: bits >> UInt64(56 - 8 * $0)) }
        for at in stride(from: 0, to: rest.count, by: 64) { block(at) }
        return h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> UInt32(24 - 8 * $0)) } }
    }
    private mutating func block(_ at: Int) {
        var w = [UInt32](repeating: 0, count: 64)
        for i in 0..<16 { w[i] = (0..<4).reduce(0) { $0 << 8 | UInt32(rest[at + i * 4 + $1]) } }
        func r(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
        for i in 16..<64 { w[i] = w[i-16] &+ (r(w[i-15], 7) ^ r(w[i-15], 18) ^ w[i-15] >> 3) &+ w[i-7] &+ (r(w[i-2], 17) ^ r(w[i-2], 19) ^ w[i-2] >> 10) }
        var v = h
        for i in 0..<64 {
            let t1 = v[7] &+ (r(v[4], 6) ^ r(v[4], 11) ^ r(v[4], 25)) &+ (v[4] & v[5] ^ ~v[4] & v[6]) &+ Self.k[i] &+ w[i]
            let t2 = (r(v[0], 2) ^ r(v[0], 13) ^ r(v[0], 22)) &+ (v[0] & v[1] ^ v[0] & v[2] ^ v[1] & v[2])
            v = [t1 &+ t2, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
        }
        for i in 0..<8 { h[i] = h[i] &+ v[i] }
    }
}
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T; init(wrappedValue: T) { self.wrappedValue = wrappedValue } }
struct UIBackgroundTaskIdentifier: Equatable { var id = 0; static let invalid = UIBackgroundTaskIdentifier() }
@MainActor final class UIApplication {
    static let shared = UIApplication()
    nonisolated static let didEnterBackgroundNotification = Notification.Name("bg"), didBecomeActiveNotification = Notification.Name("fg")
    var expire: (() -> Void)?
    func beginBackgroundTask(withName: String, expirationHandler: @escaping () -> Void) -> UIBackgroundTaskIdentifier { expire = expirationHandler; return .init(id: 1) }
    func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) { expire = nil }
}

// MARK: The parts of Madeira the store talks to

enum SteamSignIn { static func flag(_ name: String, default fallback: Bool) -> Bool { fallback } }
final class LogStore: @unchecked Sendable {
    static let shared = LogStore(); private let lock = NSLock(); private(set) var lines: [String] = []
    func log(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
}
nonisolated(unsafe) var wine: Int32 = 0
func wine_process_is_running() -> Int32 { wine }
func wineserver_is_running() -> Int32 { 0 }
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
    nonisolated(unsafe) static var drive = URL(fileURLWithPath: "/")
    var current: Int?
    var entries: [String: AmazonInstalledGame] = [:]
    func upsertAmazon(_ game: AmazonInstalledGame, previous: AmazonInstalledGame?, cover: URL?) async { entries[game.productID] = game }
    func removeAmazon(productID: String) { entries[productID] = nil }
    var byHand: String?
    func hasProgram(under folder: String) -> Bool { byHand?.hasPrefix(folder + "/") == true }
}

// MARK: The stand-in for Amazon

/// Every request the store makes ends here; nothing leaves this computer.
final class Amazon: @unchecked Sendable {
    static let shared = Amazon()
    let lock = NSLock()
    var builds = URL(fileURLWithPath: "/")
    var build = "one"               // what GetGameDownload hands out
    var signature = 1               // addresses with another signature answer 403
    var ranges = true               // false: a Range is ignored and the whole file sent
    var expires = "3600"
    var tokenStatus = 200
    var corrupt: Set<String> = []   // files sent damaged once
    var drop = 0                    // file requests that lose their connection
    var stopAfter = Int.max         // file requests after which every one hangs until it is cancelled
    var hangFrom = Int.max          // pieces that start here or later hang until they are cancelled
    var asked: [String] = []
    var fileRequests = 0, fileBytes = 0
    var pieces: [Range<Int>] = []   // the ranges sent since the last reset
    var round = 0                   // an answer to a request from before the last reset is not counted
    func reset() { lock.lock(); asked = []; fileRequests = 0; fileBytes = 0; pieces = []; round += 1; stopAfter = .max; hangFrom = .max; drop = 0; lock.unlock() }

    func answer(_ request: URLRequest) async throws -> (Data, Int) {
        let url = request.url!, target = request.value(forHTTPHeaderField: "X-Amz-Target")?.split(separator: ".").last.map(String.init) ?? url.path
        let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        func json(_ o: Any, _ status: Int = 200) -> (Data, Int) { (try! JSONSerialization.data(withJSONObject: o), status) }
        if url.host != "files.example" { lock.withLock { asked.append(target) } }
        switch target {
        case "/auth/register":
            let auth = body["auth_data"] as! [String: Any], device = body["registration_data"] as! [String: Any]
            let challenge = Data(SHA256.hash(data: Data((auth["code_verifier"] as! String).utf8))).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            guard auth["authorization_code"] as? String == "ANcode" + challenge else { return json(["response": ["error": "no"]], 400) }
            return json(["response": ["success": ["tokens": ["bearer": ["access_token": "Atna|first", "refresh_token": "Atnr|keep", "expires_in": expires]],
                "extensions": ["device_info": ["device_serial_number": device["device_serial"]!], "customer_info": ["user_id": "amzn1.account.X", "given_name": "Purple"]]]]])
        case "/auth/token":
            guard tokenStatus == 200 else { return json(["error": "x"], tokenStatus) }
            return json(["access_token": "Atna|second", "expires_in": 3600])
        case "/auth/deregister": return json([:])
        case "GetEntitlements":
            guard request.value(forHTTPHeaderField: "x-amzn-token")?.hasPrefix("Atna|") == true, (body["hardwareHash"] as? String)?.count == 64 else { return json([:], 401) }
            func e(_ id: String, _ title: String, _ line: String, _ detail: [String: Any] = [:]) -> [String: Any] {
                ["id": "ent-" + id, "product": ["id": id, "title": title, "productLine": line, "productDetail": detail]] }
            if body["nextToken"] is NSNull {
                return json(["entitlements": [e("p.game", "Zed: A Game", "Twitch:FuelGame", ["iconUrl": "https://img.example/a.jpg", "details": ["backgroundUrl1": "https://img.example/w.jpg"]]),
                                              e("p.coins", "Coins", "Twitch:FuelEntitlement")], "nextToken": "2"])
            }
            return json(["entitlements": [e("p.other", "Another Game", "Twitch:FuelGame", ["iconUrl": "http://plain.example/a.jpg"]), e("p.game", "Zed: A Game", "Twitch:FuelGame")]])
        case "GetGameDownload": return json(["versionId": "v-" + build, "downloadUrl": "https://files.example/\(build)?Signature=\(signature)"])
        case "GetLiveVersionIds": return json(["adgProductIdToVersionIdMap": ["p.game": "v-" + build]])
        default: break
        }
        guard url.host == "files.example" else { fatalError("unknown address \(url)") }
        let asks = request.value(forHTTPHeaderField: "Range")?.dropFirst(6).split(separator: "-").compactMap { Int($0) }
        let (hang, lost, round) = lock.withLock { () -> (Bool, Bool, Int) in
            fileRequests += 1
            if drop > 0 { drop -= 1; return (false, true, self.round) }
            return (fileRequests > stopAfter || (asks?.first ?? 0) >= hangFrom, false, self.round)
        }
        func sent(_ bytes: Int, _ piece: Range<Int>? = nil) {
            lock.withLock { if round == self.round { fileBytes += bytes; if let piece { pieces.append(piece) } } }
        }
        if lost { throw AmazonAuthError.network }
        if hang { try? await Task.sleep(nanoseconds: 60_000_000_000); throw CancellationError() }
        await Task.yield()
        if Task.isCancelled { throw CancellationError() }
        guard url.query == "Signature=\(signature)" else { return (Data(), 403) }
        guard var data = try? Data(contentsOf: builds.appendingPathComponent(url.path)) else { return (Data(), 404) }
        if lock.withLock({ corrupt.remove(url.lastPathComponent) }) != nil { data[data.count / 2] ^= 1 }
        if ranges, let asks {
            data = data.subdata(in: asks[0]..<(asks[1] + 1)); sent(data.count, asks[0]..<(asks[1] + 1)); return (data, 206)
        }
        sent(data.count)
        return (data, 200)
    }
}
enum AmazonNetwork {
    static func response(_ r: URLRequest, _ status: Int) -> HTTPURLResponse { HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: nil)! }
    static func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { let (d, s) = try await Amazon.shared.answer(request); return (d, response(request, s)) }
    static func file(for request: URLRequest) async throws -> (URL, HTTPURLResponse) {
        let (d, s) = try await Amazon.shared.answer(request)
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "/amz-file-" + UUID().uuidString); try d.write(to: url)
        return (url, response(request, s))
    }
}

// MARK: The checks

nonisolated(unsafe) var bad = 0
func ok(_ condition: Bool, _ what: String) { print((condition ? "PASS: " : "FAIL: ") + what); if !condition { bad += 1 } }
func threw(_ body: () throws -> Void) -> String? { do { try body(); return nil } catch { return error.localizedDescription } }

@main struct Main {
    @MainActor static func wait(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<6000 { if done() { return }; try? await Task.sleep(nanoseconds: 5_000_000) }
        ok(false, "in time: " + what)
    }
    /// From another thread: post waits for the main queue's observers.
    static func post(_ name: Notification.Name) async { await Task.detached { NotificationCenter.default.post(name: name, object: nil) }.value }
    static func tree(_ root: URL) -> [String: Data] {
        var out: [String: Data] = [:]
        for case let name as String in FileManager.default.enumerator(atPath: root.path) ?? .init() {
            var d: ObjCBool = false; let u = root.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &d), !d.boolValue { out[name] = try! Data(contentsOf: u) }
        }
        return out
    }
    static func expected(_ build: String) -> [String: Data] {
        let list = try! JSONSerialization.jsonObject(with: Data(contentsOf: Amazon.shared.builds.appendingPathComponent(build + "/expect.json"))) as! [String: String]
        return list.mapValues { try! Data(contentsOf: Amazon.shared.builds.appendingPathComponent(build + "/files/" + $0)) }
    }
    @MainActor static func signIn(_ library: AmazonLibrary) async throws {
        let c = URLComponents(url: library.loginURL(), resolvingAgainstBaseURL: false)!
        let challenge = c.queryItems!.first { $0.name == "openid.oa2.code_challenge" }!.value!
        try await library.signIn(code: AmazonAuth.extractCode(from: "https://www.amazon.com/?openid.oa2.authorization_code=ANcode\(challenge)&x=1")!)
    }

    @MainActor static func main() async throws {
        let amazon = Amazon.shared, fm = FileManager.default
        setvbuf(stdout, nil, _IOLBF, 0)
        amazon.builds = URL(fileURLWithPath: CommandLine.arguments[1])
        LibraryModel.drive = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("drive_c")
        try fm.createDirectory(at: LibraryModel.drive, withIntermediateDirectories: true)
        func manifest(_ n: String) -> Data { try! Data(contentsOf: amazon.builds.appendingPathComponent(n)) }

        // The manifest.
        let one = try AmazonManifest.parse(manifest("one/manifest.proto"))
        ok(one.files.count == 7 && one.directories == ["Saves"], "manifest: files and folders of the first package")
        ok(try! AmazonManifest.parse(manifest("plain.proto")).files.count == 7, "manifest: an unpacked one reads too")
        ok(threw { _ = try AmazonManifest.parse(manifest("tampered.proto")) }?.contains("signature") == true, "manifest: a changed one is refused")
        ok(threw { _ = try AmazonManifest.parse(manifest("otherkey.proto")) }?.contains("signature") == true, "manifest: one signed by somebody else is refused")
        for cut in [0, 5, 9, 40, 200] { ok(threw { _ = try AmazonManifest.parse(manifest("one/manifest.proto").prefix(cut)) } != nil, "manifest: cut at \(cut) is refused") }
        ok(threw { _ = try AmazonManifest.parse(manifest("huge-length.proto")) }?.contains("damaged") == true, "manifest: a length past the end is refused")

        // Paths.
        for p in ["..\\x", "a\\..\\..\\b", "/etc/x", "\\x", "C:\\x", "", "a/./b", ".madeira-download\\x", "a\nb"] { ok(AmazonInstall.safeRelativePath(p) == nil, "path refused: \(p.debugDescription)") }
        ok(AmazonInstall.safeRelativePath("Bin\\Sub Folder\\g.exe") == "Bin/Sub Folder/g.exe", "path kept")
        ok(AmazonInstall.folderName(id: "p.game", title: "Zed: A Game").hasPrefix("Zed_A_Game_") && AmazonInstall.folderName(id: "x", title: "日本").hasPrefix("game_"), "folder names")

        // fuel.json.
        let fuel = AmazonLaunch.parse(Data("\u{FEFF}{ // made by hand\n \"Main\": { \"Command\": \"bin/G.exe\", \"Args\": [\"-a\", \"b c\", \"http://x//y\",], /* z */ \"WorkingSubdirOverride\": \"\" }, }".utf8))
        ok(fuel == AmazonLaunch(command: "bin/G.exe", arguments: ["-a", "b c", "http://x//y"], workingSubdirectory: nil), "fuel.json: comments and trailing commas")
        ok(AmazonLaunch.parse(Data("{}".utf8)) == nil, "fuel.json: one without a program")

        // Sign-in addresses.
        ok(AmazonAuth.extractCode(from: " https://www.amazon.com/?a=1&openid.oa2.authorization_code=ABC ") == "ABC", "sign-in: the code from a pasted address")
        for a in ["https://evil.example/?openid.oa2.authorization_code=ABC", "http://www.amazon.com/?openid.oa2.authorization_code=ABC", "https://www.amazon.com/", "ABC"] {
            ok(AmazonAuth.extractCode(from: a) == nil, "sign-in: no code from \(a.prefix(30))")
        }
        ok(!AmazonAuth.isLoginResult(URL(string: "https://www.amazon.com/ap/signin?openid.oa2.authorization_code=A")!), "sign-in: only the end address counts")

        // The account.
        let library = AmazonLibrary.shared
        library.start()
        ok(!library.signedIn && amazon.asked.isEmpty, "signed out: nothing is asked of Amazon")
        amazon.expires = "30"   // the first token is already stale: the library refreshes it
        try await signIn(library)
        ok(library.signedIn && library.accountName == "Purple", "signed in")
        ok(library.owned.map(\.title) == ["Another Game", "Zed: A Game"], "library: games over two pages, by title, no in-game items, no doubles")
        ok(library.game("p.game")?.cover?.absoluteString == "https://img.example/a.jpg" && library.game("p.other")?.cover == nil, "library: the box art, https only")
        ok(amazon.asked.filter { $0 == "/auth/token" }.count == 1, "a stale token is renewed once and kept")
        let item = keychain["madeira.amazon.tokens"]!
        ok(item[kSecAttrAccessible] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly && item[kSecAttrSynchronizable] as? Bool == false, "the tokens are in one device-only Keychain item")

        // A first install that is paused half way, with an expired address, a lost connection and a damaged file.
        let root = LibraryModel.drive.appendingPathComponent("Amazon/" + AmazonInstall.folderName(id: "p.game", title: "Zed: A Game"))
        // The second to fifth piece are asked for together. The fifth never comes; the ones before it are saved all the same.
        let piece = Int(AmazonInstall.pieceBytes), size = expected("one").values.reduce(0) { $0 + $1.count }
        let big = expected("one").values.max { $0.count < $1.count }!
        let part = root.appendingPathComponent(".madeira-download")
        func saved() -> Int {
            let name = (try? fm.contentsOfDirectory(atPath: part.path))?.first { $0.hasPrefix(SHA256.hash(data: big).map { String(format: "%02x", $0) }.joined()) }
            return name.flatMap { AmazonInstall.size(of: part.appendingPathComponent($0)) }.map(Int.init) ?? 0
        }
        amazon.reset(); amazon.hangFrom = 4 * piece
        library.install("p.game")
        await wait("half way") { saved() == 4 * piece }
        library.pause("p.game"); library.install("p.game"); library.pause("p.game")
        await wait("paused") { library.downloads["p.game"]?.state == .paused }
        ok(library.hasPartialDownload("p.game") && library.installed.isEmpty, "paused: the partial files stay, nothing counts as installed")
        amazon.reset(); amazon.drop = 2
        let small = expected("one").first { $0.key.hasSuffix("readme.txt") }!.value
        amazon.corrupt = [SHA256.hash(data: small).map { String(format: "%02x", $0) }.joined()]
        library.install("p.game")
        await wait("installed") { library.downloads["p.game"] == nil }
        ok(tree(root) == expected("one"), "installed: every file, one spelling per folder, no partial files left")
        ok(fm.fileExists(atPath: root.path + "/Saves"), "installed: empty folders too")
        let list = manifest("one/manifest.proto").count, sent = amazon.pieces.sorted { $0.lowerBound < $1.lowerBound }
        ok(sent.first?.lowerBound == 4 * piece && sent.last?.upperBound == big.count && zip(sent, sent.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound },
           "resumed: the big file goes on from the last saved piece, each piece once (\(sent.count) pieces)")
        ok(amazon.fileBytes == size - 4 * piece + small.count + list, "resumed: what was here is not fetched again (\(amazon.fileBytes) of \(size) bytes)")
        let record = library.installed["p.game"]!
        ok(record.programPath == record.folder + "/Bin/Game.exe" && record.arguments == "-w \"two words\"" && record.workingWindowsPath == "C:\\" + record.folder.replacingOccurrences(of: "/", with: "\\") + "\\Bin",
           "what starts the game comes from fuel.json, as spelled on disk")
        ok(LibraryModel.shared.entries["p.game"] == record && !library.updateAvailable("p.game"), "the library entry; no update yet")

        // An update is all or nothing until it is complete.
        amazon.build = "two"; amazon.reset()
        await library.refreshLibrary()
        ok(library.updateAvailable("p.game"), "a new build shows as an update")
        try Data("save".utf8).write(to: root.appendingPathComponent("Saves/mine.sav"))
        amazon.stopAfter = 2; amazon.fileRequests = 0
        library.install("p.game")
        await wait("update half way") { amazon.fileRequests > 2 }
        library.sessionChanged(active: true)
        await wait("update paused") { library.downloads["p.game"]?.state == .paused }
        ok(tree(root).filter { !$0.key.hasPrefix(".madeira-download") && !$0.key.hasPrefix("Saves/") } == expected("one"), "an update that stops half way changes no installed file")
        library.install("p.game")
        ok(library.downloads["p.game"]?.state == .queued, "no download runs while a game does")
        amazon.reset(); amazon.signature = 2; amazon.ranges = false
        library.sessionChanged(active: false)
        await wait("updated") { library.downloads["p.game"] == nil }
        var after = expected("two"); after["Saves/mine.sav"] = Data("save".utf8)
        ok(tree(root) == after, "updated: the new build's files, the old build's leftovers gone, the player's own file kept")
        ok(library.installed["p.game"]?.version == "v-two" && !library.updateAvailable("p.game"), "updated: the new build id")

        // Repair, then a cancelled repair.
        try Data("broken".utf8).write(to: root.appendingPathComponent("Bin/Game.exe")); try fm.removeItem(at: root.appendingPathComponent("Data/readme.txt"))
        amazon.reset(); library.repair("p.game")
        await wait("repaired") { library.downloads["p.game"] == nil }
        ok(tree(root) == after && amazon.fileRequests == 3, "repair: only the two bad files are fetched")
        try fm.removeItem(at: root.appendingPathComponent("Data/readme.txt"))
        amazon.reset(); amazon.stopAfter = 1; library.repair("p.game")
        await wait("repair runs") { amazon.fileRequests > 1 }
        library.cancel("p.game")
        await wait("repair stopped") { !fm.fileExists(atPath: root.path + "/.madeira-download") }
        ok(library.installed["p.game"] != nil && fm.fileExists(atPath: root.path + "/Bin/Game.exe"), "a cancelled repair leaves the game")

        // The background.
        amazon.reset(); amazon.stopAfter = 1; library.repair("p.game")
        await wait("running") { amazon.fileRequests > 1 }
        await post(UIApplication.didEnterBackgroundNotification)
        await wait("asked for time") { UIApplication.shared.expire != nil }
        UIApplication.shared.expire?()
        amazon.reset(); await post(UIApplication.didBecomeActiveNotification)
        await wait("back") { library.downloads["p.game"] == nil }
        ok(tree(root) == after, "a download that iOS stopped in the background goes on by itself")

        // A failure says so and keeps what is there; a first install that is cancelled leaves nothing.
        amazon.build = "missing"; library.install("p.other")
        await wait("failed") { if case .failed? = library.downloads["p.other"]?.state { return true }; return false }
        amazon.build = "unsafe"; library.install("p.other")
        await wait("unsafe") { if case .failed(let m)? = library.downloads["p.other"]?.state { return m.contains("unsafe") }; return false }
        ok(!fm.fileExists(atPath: LibraryModel.drive.path + "/evil.txt"), "a build with a path out of the folder installs nothing")
        amazon.build = "one"; amazon.reset(); amazon.stopAfter = 4; library.install("p.other")
        await wait("other half way") { amazon.fileRequests > 4 }
        library.cancel("p.other")
        let other = LibraryModel.drive.appendingPathComponent("Amazon/" + AmazonInstall.folderName(id: "p.other", title: "Another Game"))
        await wait("other gone") { !fm.fileExists(atPath: other.path) }
        ok(library.downloads["p.other"] == nil && !library.hasPartialDownload("p.other"), "a cancelled first install leaves nothing behind")
        // A folder that was there before, and one the player added to the library by hand, outlive a cancel.
        for byHand in [false, true] {
            if !byHand { try fm.createDirectory(at: other, withIntermediateDirectories: true); try Data("mine".utf8).write(to: other.appendingPathComponent("save.dat")) }
            amazon.reset(); amazon.stopAfter = 4; library.install("p.other")
            await wait("over it") { amazon.fileRequests > 4 }
            if byHand { LibraryModel.shared.byHand = "Amazon/" + other.lastPathComponent + "/Bin/Game.exe" }
            library.cancel("p.other")
            await wait("stopped") { !fm.fileExists(atPath: other.path + "/.madeira-download") }
            ok(fm.fileExists(atPath: other.path) && !library.hasPartialDownload("p.other"), byHand ? "cancel keeps a game added by hand" : "cancel keeps a folder that was there before")
            ok(byHand || fm.fileExists(atPath: other.path + "/save.dat"), "its files are still there")
            LibraryModel.shared.byHand = nil
            if !byHand { try fm.removeItem(at: other) }
        }
        try fm.removeItem(at: other)

        // A sign-in Amazon no longer honours, and signing out.
        library.signOut()
        ok(!library.signedIn && library.owned.isEmpty && keychain.isEmpty && library.installed["p.game"] != nil, "signed out: no tokens, no list, the game stays")
        await wait("told Amazon") { amazon.asked.contains("/auth/deregister") }
        amazon.expires = "30"; amazon.tokenStatus = 500
        try await signIn(library)
        ok(library.signedIn && library.error != nil, "a hiccup at Amazon does not sign the player out")
        amazon.tokenStatus = 400; library.error = nil
        await library.refreshLibrary()
        ok(!library.signedIn && keychain.isEmpty && library.error != nil, "an expired sign-in asks for a new one")
        library.uninstall("p.game")
        ok(!fm.fileExists(atPath: root.path) && library.installed.isEmpty && LibraryModel.shared.entries.isEmpty, "uninstalled: files, record and entry gone")

        // What the log says.
        let log = LogStore.shared.lines.joined(separator: "\n")
        ok(["Atna", "Atnr", "ANcode", "Signature=", "https://", "Purple", "amzn1.account", "ent-p", "files.example"].allSatisfy { !log.contains($0) } && log.contains("[amazon-download] done"),
           "the log names no token, code, address, entitlement or account (\(LogStore.shared.lines.count) lines)")
        print(bad == 0 ? "harness: all passed" : "harness: \(bad) failed"); exit(bad == 0 ? 0 : 1)
    }
}
