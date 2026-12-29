// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import NetworkExtension

/// (builtin-vpn) Madeira's own packet tunnel, started only by BuiltinVPN.swift. It does what LocalDevVPN's loopback
/// does for JIT and nothing more: it claims one address, 10.7.0.1, and turns every packet sent there back at this
/// device (PacketReflect.swift). Every other address keeps its normal route, so no other traffic enters it.
final class MadeiraTunnelProvider: NEPacketTunnelProvider {
    /// This device's address inside the tunnel. LoopbackProbe accepts a VPN interface whose address starts 10.7.
    private static let deviceAddress = "10.7.1.1"
    private let lock = NSLock()
    private var running = false
    private var received = 0
    private var turned = 0

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // There is no server. The "remote" is this device, never 10.7.0.1: iOS may keep its route out of the tunnel.
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: Self.deviceAddress)
        let ipv4 = NEIPv4Settings(addresses: [Self.deviceAddress], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: "255.255.255.255")]
        ipv4.excludedRoutes = [.default()]
        settings.ipv4Settings = ipv4
        settings.mtu = 1400
        setTunnelNetworkSettings(settings) { [weak self] error in
            if error == nil, let self {
                self.lock.withLock { self.running = true }
                self.pump()
            }
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        lock.withLock { running = false }
        completionHandler()
    }

    /// The app asks after a connection: how many packets came in, and how many were turned back.
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let text = lock.withLock { "running=\(running ? 1 : 0) in=\(received) turned=\(turned)" }
        completionHandler?(Data(text.utf8))
    }

    private func pump() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, self.lock.withLock({ self.running }) else { return }
            var out: [Data] = [], outProtocols: [NSNumber] = []
            for (packet, family) in zip(packets, protocols) {
                if let back = PacketReflect.reflect(packet) { out.append(back); outProtocols.append(family) }
            }
            self.lock.withLock { self.received += packets.count; self.turned += out.count }
            if !out.isEmpty { self.packetFlow.writePackets(out, withProtocols: outProtocols) }
            self.pump()
        }
    }
}
