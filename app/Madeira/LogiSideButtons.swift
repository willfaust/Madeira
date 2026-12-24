import Foundation

// Side buttons (Mouse 4 / Mouse 5) of Logitech mice, with their real press and release.
//
// Several Logitech mice (Signature M650, MX Anywhere 3, ...) use a held side button for their own
// scroll gesture. Until software asks otherwise, the mouse sends nothing when a side button goes down
// and a short click once it is let go, so GameController can only ever report that click. The mouse
// itself must be told to report the button: Logitech's HID++ 2.0 feature 0x1B04 "diverts" a control,
// and the mouse then sends every press and release. Linux does the same for the M650
// (hid-logitech-hidpp, "fix Signature M650 side button timing").
//
// Over Bluetooth LE the HID++ messages travel on Logitech's own service, which iOS leaves open to apps.
// Only the two side buttons are diverted; motion, the other buttons and the wheel stay with
// GameController. The diversion is temporary: it is undone when the app goes to the background, and
// the mouse forgets it when it is switched off or reconnects.

// MARK: - HID++ messages (pure: no Bluetooth, tested on a computer)

/// The conversation with one mouse. Not thread-safe: use it from one queue.
final class HIDPPSideButtons {
    static let back: UInt16 = 0x53
    static let forward: UInt16 = 0x56
    /// A message is 18 bytes: feature index, function (high nibble) and software id, 16 of parameters.
    static let frameLength = 18
    /// Marks our requests. The mouse's own events carry 0.
    private static let softwareID: UInt8 = 0x05
    private static let reprogControls: UInt16 = 0x1B04
    private static let wirelessStatus: UInt16 = 0x1D4B
    private static let divertable: UInt8 = 0x20

    private let send: ([UInt8]) -> Void
    private let log: (String) -> Void
    private let after: (Double, @escaping () -> Void) -> Void
    /// The side buttons held now, as control ids.
    private let held: (Set<UInt16>) -> Void

    private var pending: (feature: UInt8, function: UInt8, id: Int, done: ([UInt8]?) -> Void)?
    private var requestID = 0
    private var controlsIndex: UInt8 = 0
    private var statusIndex: UInt8 = 0
    private(set) var diverted: Set<UInt16> = []

    init(send: @escaping ([UInt8]) -> Void, log: @escaping (String) -> Void,
         after: @escaping (Double, @escaping () -> Void) -> Void, held: @escaping (Set<UInt16>) -> Void) {
        self.send = send
        self.log = log
        self.after = after
        self.held = held
    }

    /// Ask the mouse to report its side buttons. Also starts over after a reconnect.
    func begin() {
        pending = nil
        diverted = []
        held([])
        findFeature(Self.wirelessStatus) { [weak self] status in
            self?.statusIndex = status
            self?.findFeature(Self.reprogControls) { index in
                guard let self else { return }
                self.controlsIndex = index
                guard index != 0 else { return self.log("no reprogrammable buttons; side buttons unchanged") }
                self.request(index, 0, []) { reply in
                    self.readControl(0, of: Int(reply?.first ?? 0), found: [])
                }
            }
        }
    }

    /// Give the side buttons back to the mouse. Does not wait for answers.
    func stop() {
        pending = nil
        for cid in diverted.sorted() { transmit(controlsIndex, 3, Self.reporting(cid, divert: false)) }
        if !diverted.isEmpty { log("side buttons handed back to the mouse") }
        diverted = []
        held([])
    }

    func received(_ bytes: [UInt8]) {
        guard bytes.count >= 2 else { return }
        if bytes[0] == 0xFF {       // error: feature index, function and software id, code
            guard let p = pending, bytes.count >= 4, bytes[1] == p.feature,
                  bytes[2] == p.function << 4 | Self.softwareID else { return }
            log("the mouse refused feature \(p.feature) function \(p.function): error \(bytes[3])")
            return finish(nil)
        }
        let params = Array(bytes[2...])
        let function = bytes[1] >> 4, software = bytes[1] & 0x0F
        if software == Self.softwareID {
            if let p = pending, p.feature == bytes[0], p.function == function { finish(params) }
            return
        }
        guard software == 0 else { return }     // an answer to someone else
        if bytes[0] == statusIndex, statusIndex != 0, function == 0, params.count >= 2, params[1] == 1 {
            log("the mouse reconnected; asking again")
            begin()
        } else if bytes[0] == controlsIndex, function == 0, !diverted.isEmpty {
            // Every diverted control held now, up to four, 0 for none.
            var now: Set<UInt16> = []
            for i in stride(from: 0, to: min(8, params.count - params.count % 2), by: 2) {
                now.insert(UInt16(params[i]) << 8 | UInt16(params[i + 1]))
            }
            held(now.intersection(diverted))
        }
    }

    private static func reporting(_ cid: UInt16, divert: Bool) -> [UInt8] {
        [UInt8(cid >> 8), UInt8(cid & 0xFF), divert ? 0x03 : 0x02]      // bit 1: the divert bit (bit 0) counts
    }

    private func findFeature(_ id: UInt16, _ done: @escaping (UInt8) -> Void) {
        request(0, 0, [UInt8(id >> 8), UInt8(id & 0xFF)]) { done($0?.first ?? 0) }
    }

    private func readControl(_ i: Int, of count: Int, found: [UInt16]) {
        guard i < count else {
            if found.isEmpty { log("the side buttons can't be reported by this mouse (\(count) controls)") }
            return divert(found)
        }
        request(controlsIndex, 1, [UInt8(i)]) { [weak self] r in
            var found = found
            if let r, r.count >= 5 {
                let cid = UInt16(r[0]) << 8 | UInt16(r[1])
                if cid == Self.back || cid == Self.forward, r[4] & Self.divertable != 0 { found.append(cid) }
            }
            self?.readControl(i + 1, of: count, found: found)
        }
    }

    private func divert(_ cids: [UInt16]) {
        guard let cid = cids.first else {
            if !diverted.isEmpty { log("side buttons report press and release (\(diverted.count) of 2)") }
            return
        }
        request(controlsIndex, 3, Self.reporting(cid, divert: true)) { [weak self] reply in
            if reply != nil { self?.diverted.insert(cid) }
            self?.divert(Array(cids.dropFirst()))
        }
    }

    private func request(_ feature: UInt8, _ function: UInt8, _ params: [UInt8], retry: Bool = true,
                         _ done: @escaping ([UInt8]?) -> Void) {
        requestID += 1
        let id = requestID
        pending = (feature, function, id, done)
        transmit(feature, function, params)
        after(1.0) { [weak self] in
            guard let self, self.pending?.id == id else { return }
            if retry { return self.request(feature, function, params, retry: false, done) }
            self.log("no answer to feature \(feature) function \(function)")
            self.finish(nil)
        }
    }

    private func finish(_ reply: [UInt8]?) {
        let p = pending
        pending = nil
        p?.done(reply)
    }

    private func transmit(_ feature: UInt8, _ function: UInt8, _ params: [UInt8]) {
        let frame = [feature, function << 4 | Self.softwareID] + params
        send(frame + [UInt8](repeating: 0, count: Self.frameLength - frame.count))
    }
}

// MARK: - Bluetooth

#if canImport(CoreBluetooth) && canImport(UIKit)
import CoreBluetooth
import UIKit

/// Finds the Logitech mouse iOS already holds connected and runs `HIDPPSideButtons` on it.
/// Everything except `start` runs on the queue given to it.
final class LogiSideButtons: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    /// `held` nil: the mouse is gone. The id stays the same for one mouse until then.
    typealias Report = (_ id: ObjectIdentifier, _ held: Set<MouseButton>?) -> Void

    private static let service = CBUUID(string: "00010000-0000-1000-8000-011F2000046D")
    private static let channel = CBUUID(string: "00010001-0000-1000-8000-011F2000046D")
    private static let lookups = [service, CBUUID(string: "180A"), CBUUID(string: "180F")]

    private let queue: DispatchQueue
    private let report: Report
    private var central: CBCentralManager?
    private var mice: [UUID: CBPeripheral] = [:]
    private var talks: [UUID: HIDPPSideButtons] = [:]
    private var inBackground = false

    init(queue: DispatchQueue, report: @escaping Report) {
        self.queue = queue
        self.report = report
        super.init()
        let nc = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                // sync: the messages must be queued before the app is suspended.
                queue.sync {
                    self?.inBackground = true
                    self?.talks.values.forEach { $0.stop() }
                }
            }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            queue.async {
                self?.inBackground = false
                self?.talks.values.forEach { $0.begin() }
                self?.look()
            }
        }
    }

    static func isLogitech(_ name: String?) -> Bool {
        guard let name = name?.lowercased() else { return false }
        return name.hasPrefix("logi") || name.hasPrefix("mx ")
    }

    /// A Logitech mouse is connected. The first call makes iOS ask for Bluetooth permission. Any thread.
    func start() {
        // Without the usage text iOS ends the app at the first Bluetooth call.
        guard Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil else {
            return log("off: this build has no Bluetooth usage text")
        }
        queue.async { [self] in
            if central == nil {
                central = CBCentralManager(delegate: self, queue: queue,
                                           options: [CBCentralManagerOptionShowPowerAlertKey: false])
            } else {
                look()
                for (id, talk) in talks {
                    log("\(mice[id]?.name ?? "?"): \(talk.diverted.count) of 2 side buttons report press and release")
                }
            }
        }
    }

    private func log(_ s: String) { fputs("[side-buttons] \(s)\n", stderr) }

    private func look() {
        guard let central, central.state == .poweredOn, !inBackground else { return }
        for service in Self.lookups {
            for p in central.retrieveConnectedPeripherals(withServices: [service])
            where mice[p.identifier] == nil && Self.isLogitech(p.name) {
                log("found \(p.name ?? "?")")
                mice[p.identifier] = p
                p.delegate = self
                central.connect(p)
            }
        }
        if mice.isEmpty { log("no Logitech mouse on Bluetooth LE (a USB receiver can't be reached)") }
    }

    private func drop(_ id: UUID) {
        if let talk = talks.removeValue(forKey: id) { report(ObjectIdentifier(talk), nil) }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("bluetooth state=\(central.state.rawValue) allowed=\(CBCentralManager.authorization == .allowedAlways)")
        if central.state == .poweredOn { return look() }
        for id in Array(talks.keys) { drop(id) }
        mice.removeAll()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("could not open \(peripheral.name ?? "?"): \(error?.localizedDescription ?? "?")")
        mice[peripheral.identifier] = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        log("\(peripheral.name ?? "?") disconnected")
        drop(peripheral.identifier)
        // Stands until the mouse wakes up; the set up then runs again.
        if mice[peripheral.identifier] != nil { central.connect(peripheral) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            return log("\(peripheral.name ?? "?") has no HID++ service; side buttons unchanged")
        }
        peripheral.discoverCharacteristics([Self.channel], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let channel = service.characteristics?.first(where: { $0.uuid == Self.channel }) else {
            return log("\(peripheral.name ?? "?") has no HID++ channel; side buttons unchanged")
        }
        peripheral.setNotifyValue(true, for: channel)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor channel: CBCharacteristic, error: Error?) {
        guard channel.isNotifying else {
            return log("\(peripheral.name ?? "?") did not open its channel: \(error?.localizedDescription ?? "?")")
        }
        drop(peripheral.identifier)
        weak var made: HIDPPSideButtons?
        let talk = HIDPPSideButtons(
            send: { [weak peripheral] in peripheral?.writeValue(Data($0), for: channel, type: .withResponse) },
            log: { [weak self] in self?.log($0) },
            after: { [queue] seconds, work in queue.asyncAfter(deadline: .now() + seconds, execute: work) },
            held: { [weak self] cids in
                guard let made else { return }
                var buttons: Set<MouseButton> = []
                if cids.contains(HIDPPSideButtons.back) { buttons.insert(.x1) }
                if cids.contains(HIDPPSideButtons.forward) { buttons.insert(.x2) }
                self?.report(ObjectIdentifier(made), buttons)
            })
        made = talk
        talks[peripheral.identifier] = talk
        if !inBackground { talk.begin() }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor channel: CBCharacteristic, error: Error?) {
        guard let data = channel.value else { return }
        talks[peripheral.identifier]?.received([UInt8](data))
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor channel: CBCharacteristic, error: Error?) {
        if let error { log("write failed: \(error.localizedDescription)") }
    }
}
#endif
