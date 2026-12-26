// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// Codable messages shared by Madeira and its JIT helper extension. Each travels as JSON
/// in an extension request's item (userInfo[itemKey]), to the helper and back.
struct MadeiraJITRequest: Codable, Sendable {
    static let itemKey = "madeira-jit-request"

    enum Operation: String, Codable, Sendable {
        case prepare
        case enable
        case resetDDI
        /// ml1310: report what the extension's own process may map (read-only probe).
        case probe
        /// self-reopen: open Madeira again once its process has ended.
        case reopen
    }

    let operation: Operation
    let targetPID: Int32?
    let pairingData: Data?
    let scriptBase64: String?
    /// This device's Remote Pairing port (RemotePairingPort, JITNetwork.swift); nil means
    /// StikJIT's default, 49152.
    var rsdPort: UInt16? = nil
    /// `.reopen`: the app to open, by the bundle ID it has in this installation.
    var bundleID: String? = nil

    static func prepare(pairingData: Data, rsdPort: UInt16? = nil) -> MadeiraJITRequest {
        MadeiraJITRequest(operation: .prepare, targetPID: nil,
                          pairingData: pairingData, scriptBase64: nil, rsdPort: rsdPort)
    }

    static func enable(targetPID: Int32, pairingData: Data,
                       scriptBase64: String, rsdPort: UInt16? = nil) -> MadeiraJITRequest {
        MadeiraJITRequest(operation: .enable, targetPID: targetPID,
                          pairingData: pairingData, scriptBase64: scriptBase64, rsdPort: rsdPort)
    }

    static var resetDDI: MadeiraJITRequest {
        MadeiraJITRequest(operation: .resetDDI, targetPID: nil,
                          pairingData: nil, scriptBase64: nil)
    }

    static var probe: MadeiraJITRequest {
        MadeiraJITRequest(operation: .probe, targetPID: nil,
                          pairingData: nil, scriptBase64: nil)
    }

    static func reopen(pid: Int32, bundleID: String, pairingData: Data, rsdPort: UInt16) -> MadeiraJITRequest {
        MadeiraJITRequest(operation: .reopen, targetPID: pid, pairingData: pairingData,
                          scriptBase64: nil, rsdPort: rsdPort, bundleID: bundleID)
    }

    /// The Darwin notification the helper posts when it is connected and Madeira (`pid`) may end.
    static func reopenReadyName(pid: Int32, bundleID: String) -> String {
        "\(bundleID).reopen-ready.\(pid)"
    }

    struct Response: Codable, Sendable {
        static let itemKey = "madeira-jit-response"
        let success: Bool
        let message: String
        let txmPresent: Bool?
    }
}
