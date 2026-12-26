// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// (builtin-vpn) What an app or an extension was really signed with, read from its own files: the entitlements in
/// the program's code signature, and the ones its provisioning profile grants. A signing app may drop an
/// entitlement from an extension without a word; this is how Madeira can tell. Foundation only, so a host check
/// runs it.
struct SignedEntitlements {
    static let networkExtension = "com.apple.developer.networking.networkextension"
    static let packetTunnel = "packet-tunnel-provider"

    /// nil when the program holds no signature that could be read: that proves nothing.
    let signed: [String: Any]?
    /// nil without an embedded.mobileprovision: normal for an extension under some signers.
    let profile: [String: Any]?

    init(bundle: URL, executable: String) {
        signed = (try? Data(contentsOf: bundle.appendingPathComponent(executable), options: .alwaysMapped))
            .flatMap(Self.entitlements(machO:))
        profile = (try? Data(contentsOf: bundle.appendingPathComponent("embedded.mobileprovision")))
            .flatMap(Self.entitlements(mobileprovision:))
    }

    /// Whether the signature carries the packet tunnel permission; nil when it could not be read.
    var tunnelAllowed: Bool? { signed.map(Self.hasTunnel) }

    static func hasTunnel(_ entitlements: [String: Any]) -> Bool {
        (entitlements[networkExtension] as? [String])?.contains(packetTunnel) ?? false
    }

    /// For the log: "signed=yes profile=yes app-id=match". No identifier or team is named.
    func summary(bundleID: String?) -> String {
        func word(_ value: [String: Any]?) -> String { value.map { Self.hasTunnel($0) ? "yes" : "no" } ?? "unreadable" }
        // "ABCDE12345.com.example.app": the App ID is what follows the team.
        let appID = (signed?["application-identifier"] as? String)?.split(separator: ".", maxSplits: 1).last.map(String.init)
        let match = appID.map { $0 == bundleID ? "match" : "differs" } ?? "none"
        return "signed=\(word(signed)) profile=\(profile == nil ? "none" : word(profile)) app-id=\(match)"
    }

    /// The XML entitlements (magic fade7171) in a 64-bit Mach-O's embedded signature (magic fade0cc0).
    static func entitlements(machO data: Data) -> [String: Any]? {
        func word(_ at: Int, big: Bool) -> Int? {
            guard at >= 0, at + 4 <= data.count else { return nil }
            let b = data.startIndex + at
            let bytes = (0..<4).map { Int(data[b + $0]) }
            return (big ? bytes : bytes.reversed()).reduce(0) { $0 << 8 | $1 }
        }
        guard word(0, big: false) == 0xfeedfacf, let commands = word(16, big: false) else { return nil }
        var at = 32
        for _ in 0..<commands {
            guard let kind = word(at, big: false), let size = word(at + 4, big: false), size >= 8 else { return nil }
            if kind == 0x1d {   // LC_CODE_SIGNATURE
                guard let start = word(at + 8, big: false), word(start, big: true) == 0xfade0cc0,
                      let blobs = word(start + 8, big: true), blobs < 64 else { return nil }
                for i in 0..<blobs {
                    guard let offset = word(start + 12 + i * 8 + 4, big: true) else { return nil }
                    let blob = start + offset
                    guard word(blob, big: true) == 0xfade7171 else { continue }
                    guard let length = word(blob + 4, big: true), length >= 8, blob + length <= data.count else { return nil }
                    return plist(data.subdata(in: data.startIndex + blob + 8 ..< data.startIndex + blob + length))
                }
                return [:]   // signed, with no entitlements at all
            }
            at += size
        }
        return nil
    }

    /// The profile's Entitlements: a plist inside a CMS envelope.
    static func entitlements(mobileprovision data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        return plist(data.subdata(in: start.lowerBound..<end.upperBound))?["Entitlements"] as? [String: Any]
    }

    private static func plist(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }
}
