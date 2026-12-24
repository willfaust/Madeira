// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. Changes copyright 2026 Madeira contributors.
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// Taken from https://github.com/tylerkaska112/Porthole (commit 99ec315, app/Sources/Amazon/AmazonAuth.swift) by way of BCD
// by thebcd69 (https://github.com/thebcd69/bcd-games), both GPL-3.0-or-later. Modified for Madeira, December 2026: its own
// Keychain item, never synchronised; the tokens stay in memory after the first read, so a locked device does not look like
// a sign-out; a sign-out during a refresh stays a sign-out; one network door that tells "cancelled" from "no connection".
// See THIRD-PARTY-NOTICES.md.
//
// Amazon Games sign-in (docs/AMAZON.md). The player signs in on Amazon's own page (AmazonSignInView; the password never
// reaches Madeira). The page ends on an address with a one-use code. That code, with a PKCE verifier made on this device,
// registers this device with Amazon the way the Amazon Games app does (and open-source clients such as Nile), which answers
// with an access and a refresh token. They live in the Keychain of this device only. Nothing here logs a token, a code, a
// device serial, an address or an account name.

import CryptoKit
import Foundation
import Security

enum AmazonAuthError: Error, LocalizedError, Equatable {
    case notSignedIn
    case network
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Sign in to Amazon Games first, in Settings › Amazon Games."
        case .network: return "Madeira could not reach Amazon. Check the connection and try again."
        case .rejected(let why): return "Amazon refused the sign-in (\(why)). Sign in again."
        }
    }
    /// For the log: never Amazon's own words.
    var reason: String {
        switch self {
        case .notSignedIn: return "signed-out"
        case .network: return "network"
        case .rejected(let why): return "rejected (\(why))"
        }
    }
}

struct AmazonTokens: Codable, Equatable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    /// The id this device registered under; the entitlement request is bound to it.
    var deviceSerial: String
    var userID: String
    var name: String
}

/// Every request to Amazon goes through here: no cookies and no cache are kept, and a cancelled request is
/// CancellationError (a paused download), any other failure to connect AmazonAuthError.network.
enum AmazonNetwork {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 60 * 60 * 6
        return URLSession(configuration: configuration)
    }()

    static func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw AmazonAuthError.network }
            return (data, http)
        } catch { throw plain(error) }
    }

    /// The answer in a temporary file (the caller moves or deletes it).
    static func file(for request: URLRequest) async throws -> (URL, HTTPURLResponse) {
        do {
            let (file, response) = try await session.download(for: request)
            guard let http = response as? HTTPURLResponse else { try? FileManager.default.removeItem(at: file); throw AmazonAuthError.network }
            return (file, http)
        } catch { throw plain(error) }
    }

    private static func plain(_ error: Error) -> Error {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return CancellationError() }
        // The address in a URLError can carry a signature, so the error itself goes no further.
        return AmazonAuthError.network
    }
}

@MainActor final class AmazonAuth {
    static let shared = AmazonAuth()

    nonisolated static let api = "https://api.amazon.com"
    nonisolated static let appName = "AGSLauncher for Windows"
    nonisolated static let userAgent = "AGSLauncher/1.0.0"
    private let deviceType = "A2UMVHOX7UP4V7"
    private let marketplace = "ATVPDKIKX0DER"
    private let store = AmazonTokenStore()
    private var tokens: AmazonTokens?
    private var loaded = false

    /// What a login in progress needs again when Amazon answers: made fresh each time the login page opens.
    private var pending: (verifier: String, clientID: String, serial: String)?

    private init() {}

    /// The signed-in account's tokens, read from the Keychain once.
    private var current: AmazonTokens? {
        if !loaded {
            tokens = store.load()
            loaded = tokens != nil
        }
        return tokens
    }
    var signedIn: Bool { current != nil }
    /// The account's first name, or nil when Amazon gave none.
    var accountName: String? { current.flatMap { $0.name.isEmpty ? nil : $0.name } }
    /// Tells one account's cached library from another's (hashed before it is written).
    var accountID: String? { current?.userID }

    // MARK: Login page

    /// A new login: a PKCE verifier and a device id are made, and Amazon's login page for them is returned.
    func beginLogin() -> URL {
        var random = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, random.count, &random) != errSecSuccess {
            random = (0..<32).map { _ in UInt8.random(in: 0...255) }   // SystemRandomNumberGenerator: also cryptographic
        }
        let verifier = Self.base64URL(Data(random))
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let serial = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let clientID = Data("\(serial)#\(deviceType)".utf8).map { String(format: "%02x", $0) }.joined()
        pending = (verifier, clientID, serial)
        var c = URLComponents(string: "https://www.amazon.com/ap/signin")!
        c.queryItems = [
            ("openid.ns", "http://specs.openid.net/auth/2.0"),
            ("openid.claimed_id", "http://specs.openid.net/auth/2.0/identifier_select"),
            ("openid.identity", "http://specs.openid.net/auth/2.0/identifier_select"),
            ("openid.mode", "checkid_setup"),
            ("openid.oa2.scope", "device_auth_access"),
            ("openid.ns.oa2", "http://www.amazon.com/ap/ext/oauth/2"),
            ("openid.oa2.response_type", "code"),
            ("openid.oa2.code_challenge_method", "S256"),
            ("openid.oa2.client_id", "device:\(clientID)"),
            ("language", "en_US"),
            ("marketPlaceId", marketplace),
            ("openid.return_to", "https://www.amazon.com"),
            ("openid.pape.max_auth_age", "0"),
            ("openid.assoc_handle", "amzn_sonic_games_launcher"),
            ("pageId", "amzn_sonic_games_launcher"),
            ("openid.oa2.code_challenge", challenge),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        return c.url!
    }

    /// The one-use code in the address Amazon's login ends on, nil when the text is not that address.
    nonisolated static func extractCode(from text: String) -> String? {
        guard let url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host == "www.amazon.com",
              let code = url.queryItems?.first(where: { $0.name == "openid.oa2.authorization_code" })?.value, !code.isEmpty else { return nil }
        return code
    }

    /// True for the address Amazon's login ends on (the page itself is not wanted, only the code in its address).
    nonisolated static func isLoginResult(_ url: URL) -> Bool {
        (url.path.isEmpty || url.path == "/") && extractCode(from: url.absoluteString) != nil
    }

    /// The code from the sign-in page: this device is registered with Amazon and the tokens are kept.
    func finishLogin(code: String) async throws {
        guard let pending else { throw AmazonAuthError.rejected("the sign-in page was not open") }
        let fresh = try await register(code: code, pending: pending)
        tokens = fresh; loaded = true
        self.pending = nil
        let status = store.save(fresh)
        AmazonLog.event("[amazon] signed in" + (status == errSecSuccess ? "" : "; the sign-in could not be kept (keychain \(status))"))
    }

    // MARK: Tokens

    /// A valid access token and the device id it belongs to, refreshed first when it has expired.
    func session() async throws -> (token: String, serial: String) {
        guard var held = current else { throw AmazonAuthError.notSignedIn }
        if held.expiresAt > Date().addingTimeInterval(60) { return (held.accessToken, held.deviceSerial) }
        let refresh = held.refreshToken
        let (json, status) = try await post("/auth/token", body: [
            "source_token": refresh, "source_token_type": "refresh_token", "requested_token_type": "access_token",
            "app_name": Self.appName, "app_version": "1.0.0",
        ])
        // Signed out, or in with another account, while Amazon answered: what it sent belongs to nobody now.
        guard current?.refreshToken == refresh else { throw AmazonAuthError.notSignedIn }
        guard status < 400, let access = json["access_token"] as? String else {
            // A refresh token Amazon no longer honours means a new sign-in; a hiccup is no reason to forget the account.
            if status == 400 || status == 401 { forget(); throw AmazonAuthError.rejected("the saved sign-in expired") }
            throw AmazonError.invalid("Amazon could not renew the sign-in just now (answer \(status)). Try again later.")
        }
        held.accessToken = access
        held.expiresAt = Date().addingTimeInterval(Self.seconds(json["expires_in"]))
        tokens = held
        _ = store.save(held)
        return (held.accessToken, held.deviceSerial)
    }

    /// Forgets the tokens and tells Amazon this device is gone (best effort: the sign-out here happens either way).
    func signOut() {
        if let held = current {
            var request = URLRequest(url: URL(string: Self.api + "/auth/deregister")!)
            request.httpMethod = "POST"
            request.setValue("bearer \(held.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["request_metadata": ["app_name": Self.appName, "app_version": "1.0.0"]])
            request.timeoutInterval = 15
            let farewell = request
            Task { _ = try? await AmazonNetwork.data(for: farewell) }
        }
        forget()
        AmazonLog.event("[amazon] signed out")
    }

    private func forget() {
        store.delete()
        tokens = nil; loaded = false
        pending = nil
    }

    // MARK: Requests

    private func post(_ path: String, body: [String: Any]) async throws -> (json: [String: Any], status: Int) {
        var request = URLRequest(url: URL(string: Self.api + path)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 20
        let (data, response) = try await AmazonNetwork.data(for: request)
        return ((try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:], response.statusCode)
    }

    private func register(code: String, pending: (verifier: String, clientID: String, serial: String)) async throws -> AmazonTokens {
        let (json, status) = try await post("/auth/register", body: [
            "auth_data": [
                "authorization_code": code, "client_domain": "DeviceLegacy", "client_id": pending.clientID,
                "code_algorithm": "SHA-256", "code_verifier": pending.verifier, "use_global_authentication": false,
            ] as [String: Any],
            "registration_data": [
                "app_name": Self.appName, "app_version": "1.0.0", "device_model": "Windows", "device_name": NSNull(),
                "device_serial": pending.serial, "device_type": deviceType, "domain": "Device", "os_version": "10.0.19044.0",
            ] as [String: Any],
            "requested_extensions": ["customer_info", "device_info"],
            "requested_token_type": ["bearer", "mac_dms"],
            "user_context_map": [String: Any](),
        ])
        guard status < 400, let success = (json["response"] as? [String: Any])?["success"] as? [String: Any],
              let bearer = (success["tokens"] as? [String: Any])?["bearer"] as? [String: Any],
              let access = bearer["access_token"] as? String, let refresh = bearer["refresh_token"] as? String else {
            throw AmazonAuthError.rejected("answer \(status)")
        }
        let extensions = success["extensions"] as? [String: Any]
        let customer = extensions?["customer_info"] as? [String: Any]
        let device = extensions?["device_info"] as? [String: Any]
        return AmazonTokens(accessToken: access, refreshToken: refresh, expiresAt: Date().addingTimeInterval(Self.seconds(bearer["expires_in"])),
                            deviceSerial: (device?["device_serial_number"] as? String) ?? pending.serial,
                            userID: (customer?["user_id"] as? String) ?? "", name: (customer?["given_name"] as? String) ?? "")
    }

    private nonisolated static func seconds(_ value: Any?) -> TimeInterval {
        if let n = value as? Double { return n }
        if let s = value as? String, let n = Double(s) { return n }
        return 3600
    }

    private nonisolated static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// The one Keychain item: this device only, readable from the first unlock on (a download goes on with the screen locked), never synchronised or backed up elsewhere.
final class AmazonTokenStore {
    private func base() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "madeira.amazon.tokens",
         kSecAttrAccount as String: "amazon_tokens", kSecAttrSynchronizable as String: false]
    }

    @discardableResult func save(_ tokens: AmazonTokens) -> OSStatus {
        guard let data = try? JSONEncoder().encode(tokens) else { return errSecParam }
        SecItemDelete(base() as CFDictionary)
        var query = base()
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil)
    }

    func load() -> AmazonTokens? {
        var query = base()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(AmazonTokens.self, from: data)
    }

    func delete() { SecItemDelete(base() as CFDictionary) }
}

/// Amazon's lines in the session log: counts, sizes and states only.
enum AmazonLog {
    static func event(_ message: String) { LogStore.shared.log(message) }
}
