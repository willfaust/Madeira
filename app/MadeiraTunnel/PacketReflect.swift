// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// (builtin-vpn) The one rule of Madeira's own tunnel: a packet this device sends to 10.7.0.1 is handed back
/// to this device as if 10.7.0.1 had sent it. The device's own services (lockdownd on 62078, the JIT debug
/// port) then answer, and the answer takes the same turn back to the program that asked.
///
/// The turn is a swap of the IPv4 source and destination addresses and nothing else. The IPv4 header checksum
/// and the TCP/UDP checksum (its pseudo header holds both addresses) are sums, so exchanging two terms leaves
/// them as they were: no checksum is recomputed. Ports, flags and payload are untouched.
///
/// Foundation only, so a host check can run it. Our own design.
enum PacketReflect {
    /// 10.7.0.1, the address JIT setup reaches (LoopbackProbe.address).
    static let target: [UInt8] = [10, 7, 0, 1]

    /// The packet with its two addresses exchanged, or nil (the packet is dropped) when it is not an IPv4
    /// packet to the target, is shorter than its own header says, or has a header length below 20.
    static func reflect(_ packet: Data) -> Data? {
        guard packet.count >= 20 else { return nil }
        let bytes = [UInt8](packet)
        guard bytes[0] >> 4 == 4, Int(bytes[0] & 0x0f) * 4 >= 20 else { return nil }
        let total = Int(bytes[2]) << 8 | Int(bytes[3])
        guard total >= 20, total <= bytes.count else { return nil }
        guard Array(bytes[16..<20]) == target else { return nil }
        var out = bytes
        for i in 0..<4 { out.swapAt(12 + i, 16 + i) }
        return Data(out)
    }
}
