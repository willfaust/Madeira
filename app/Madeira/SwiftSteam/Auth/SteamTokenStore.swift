// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Jfishin, 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Derived from Jfishin's Madeira Steam client, used in Madeira with the
// author's permission (see docs/STEAM_SIGNIN.md, "Provenance").

import Foundation
import Security

/// Securely stores Steam authentication tokens in the Keychain
class SteamTokenStore {
    private let serviceName = "madeira.steam.tokens"

    struct StoredTokens: Codable {
        var accountName: String
        var refreshToken: String
        var accessToken: String
        var steamID: UInt64
        var savedAt: Date
    }

    // MARK: - Public API

    /// Save tokens to Keychain
    func saveTokens(accountName: String, refreshToken: String, accessToken: String, steamID: UInt64) {
        let tokens = StoredTokens(
            accountName: accountName,
            refreshToken: refreshToken,
            accessToken: accessToken,
            steamID: steamID,
            savedAt: Date()
        )

        guard let data = try? JSONEncoder().encode(tokens) else {
            SteamLog.trace("Failed to encode tokens for storage")
            return
        }

        // Delete existing entry first
        deleteKeychainItem()

        // Add new entry
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: "steam_tokens",
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecSuccess {
            SteamLog.trace("Tokens saved to Keychain")
        } else {
            SteamLog.trace("Failed to save tokens to Keychain: \(status)")
        }
    }

    /// Load tokens from Keychain
    func loadTokens() -> StoredTokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: "steam_tokens",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let data = result as? Data,
              let tokens = try? JSONDecoder().decode(StoredTokens.self, from: data) else {
            return nil
        }

        return tokens
    }

    /// Clear all stored tokens (sign out)
    func clearTokens() {
        deleteKeychainItem()
        SteamLog.trace("Tokens cleared from Keychain")
    }

    /// Check if we have stored tokens
    var hasTokens: Bool {
        loadTokens() != nil
    }

    // MARK: - Private

    private func deleteKeychainItem() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: "steam_tokens"
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Several Steam accounts (steam-multi-account)
//
// madeira steam-multi-account (camhawk, Dec 2026). Off by default; on with
// `env.MADEIRA_STEAM_MULTI_ACCOUNT = 1`. The item above stays the signed-in
// ("active") account, which everything else in the app reads exactly as before.
// With the switch on, a new sign-in no longer replaces the active account: the
// active one's sign-in is kept in one more Keychain item (same service, same
// this-device-only protection), and Madeira can swap it back in later. Only one
// account is signed in at a time, as Steam allows one session per account.
// Log tag: [steam-account] (counts only, never account names).
enum SteamAccounts {
    /// Settings › Steam › Several Steam accounts (off by default). A madeira.cfg line
    /// `env.MADEIRA_STEAM_MULTI_ACCOUNT = 0/1` wins over the toggle.
    static let settingKey = "steam-multi-account"
    static var enabled: Bool {
        SteamSignIn.flag("MADEIRA_STEAM_MULTI_ACCOUNT", default: UserDefaults.standard.bool(forKey: settingKey))
    }

    private static let serviceName = "madeira.steam.tokens"
    private static let itemName = "steam_tokens.saved"

    /// Steam account names are not case-sensitive.
    static func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }

    /// The other accounts' sign-ins (never the active one), oldest first.
    static func saved() -> [SteamTokenStore.StoredTokens] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: itemName,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let list = try? JSONDecoder().decode([SteamTokenStore.StoredTokens].self, from: data) else { return [] }
        return list
    }

    static var savedNames: [String] { saved().map(\.accountName) }

    @discardableResult
    private static func write(_ list: [SteamTokenStore.StoredTokens]) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: itemName
        ]
        SecItemDelete(base as CFDictionary)
        guard !list.isEmpty else { return true }
        guard let data = try? JSONEncoder().encode(list) else { return false }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// A new sign-in (`incoming`) is about to become the active account: the
    /// active one, when it is another account, is kept; `incoming` leaves the
    /// saved list (it is active from now on).
    static func parkActive(incoming: String) {
        guard enabled else { return }
        var list = saved().filter { !same($0.accountName, incoming) }
        if let active = SteamTokenStore().loadTokens(), !same(active.accountName, incoming) {
            list.removeAll { same($0.accountName, active.accountName) }
            list.append(active)
        }
        write(list)
        SteamLog.event("[steam-account] saved accounts=\(list.count)")
    }

    /// Makes a saved account the active one; the active one is kept in its place.
    /// False (nothing changed) when there is no such account, its sign-in has
    /// expired, or the Keychain did not keep the swap.
    static func switchTo(_ name: String) -> Bool {
        guard enabled else { return false }
        let list = saved()
        guard let target = list.first(where: { same($0.accountName, name) }),
              SteamSignIn.usable(accountName: target.accountName, refreshToken: target.refreshToken, now: Date()) != nil else {
            return false
        }
        let store = SteamTokenStore()
        var others = list.filter { !same($0.accountName, name) }
        if let active = store.loadTokens() {
            others.removeAll { same($0.accountName, active.accountName) }
            others.append(active)
        }
        guard write(others) else { write(list); return false }
        store.saveTokens(accountName: target.accountName, refreshToken: target.refreshToken,
                         accessToken: target.accessToken, steamID: target.steamID)
        guard store.loadTokens()?.refreshToken == target.refreshToken else {
            // The active item did not take the new account: put the list back as it was.
            write(list)
            return false
        }
        return true
    }

    /// Forgets a saved (not active) account's sign-in.
    static func remove(_ name: String) {
        let list = saved().filter { !same($0.accountName, name) }
        write(list)
        SteamLog.event("[steam-account] removed one; saved accounts=\(list.count)")
    }
}
