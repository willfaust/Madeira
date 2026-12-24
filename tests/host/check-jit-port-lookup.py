#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""upstream-jit-port-lookup rev 2: the Remote Pairing port is looked up only when 49152 is silent and lockdownd answers.

RemotePairingPort (JITNetwork.swift) is compiled on this host against stand-ins for Bonjour, the loopback probe and the
config, and run: a working device, the switch off, a moved port among other devices' services, no VPN, no service of
this device, and Local Network access refused. Then the call sites and Info.plist are read. Without swiftc only the
sources are checked.
"""
from pathlib import Path
import plistlib, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
ok = True


def check(what, cond):
    global ok
    print(('ok   ' if cond else 'FAIL ') + what)
    ok = ok and bool(cond)


net = (app / 'JITNetwork.swift').read_text()
start = net.index('final class RemotePairingPort:')
cls = net[start:net.index('\n}\n', start) + 3]
setup = (app / 'JITSetup.swift').read_text()
helper = (root / 'app/MadeiraJITHelper/MadeiraJITHelper.swift').read_text()
check('Info.plist allows the browse', '_remotepairing._tcp' in plistlib.loads((app / 'Info.plist').read_bytes())['NSBonjourServices'])
check('both JIT requests carry the port', '.prepare(pairingData: pairing, rsdPort: port)' in setup
      and 'scriptBase64: script.base64EncodedString(), rsdPort: rsdPort)' in setup)
check('the helper passes it to StikJIT, or its default', 'request.rsdPort.map { StikJIT.Configuration(rsdPort: $0) } ?? .default' in helper)
gen = (root / 'build/tools/gen-config-catalog.py').read_text()
check('the catalog has the off line, on by default', re.search(r"OVERLAY\['jit-port-lookup'\] = .*'default': '1'", gen))

STUBS = r'''
import Foundation
#if canImport(Glibc)
import Glibc
func CFAbsoluteTimeGetCurrent() -> Double { Date().timeIntervalSinceReferenceDate }
#endif
let IFF_LOOPBACK: Int32 = 8
class NetService: NSObject {
    static let errorCode = "code"
    let port: Int; let addresses: [Data]?; weak var delegate: NetServiceDelegate?
    init(port: Int, ip: String) {
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); inet_pton(AF_INET, ip, &a.sin_addr)
        self.port = port; addresses = [Data(bytes: &a, count: MemoryLayout<sockaddr_in>.size)]
    }
    func resolve(withTimeout: TimeInterval) { DispatchQueue.main.async { self.delegate?.netServiceDidResolveAddress(self) } }
    func stop() {}
}
protocol NetServiceBrowserDelegate: AnyObject {
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool)
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber])
}
protocol NetServiceDelegate: AnyObject { func netServiceDidResolveAddress(_ sender: NetService) }
class NetServiceBrowser: NSObject {
    static var searches = 0, refused = false, found: [(Int, String)] = []
    weak var delegate: NetServiceBrowserDelegate?
    func searchForServices(ofType: String, inDomain: String) {
        precondition(ofType == "_remotepairing._tcp." && Thread.isMainThread)
        Self.searches += 1
        DispatchQueue.main.async {
            if Self.refused { self.delegate?.netServiceBrowser(self, didNotSearch: [NetService.errorCode: -72008]); return }
            for (port, ip) in Self.found { self.delegate?.netServiceBrowser(self, didFind: NetService(port: port, ip: ip), moreComing: false) }
        }
    }
    func stop() {}
}
enum LoopbackProbe {
    struct Result { let reachable: Bool }
    static var open: Set<UInt16> = [], asked: [UInt16] = []
    static func check(timeout: TimeInterval, port: UInt16 = 62078) -> Result {
        precondition(!Thread.isMainThread); asked.append(port); return Result(reachable: open.contains(port))
    }
}
enum MadeiraConfig {
    static var line: String?
    static func bool(_ key: String, default d: Bool) -> Bool { precondition(key == "jit-port-lookup"); return line.map { $0 == "1" } ?? d }
}
final class LogStore {
    enum Level { case info, error }
    static let shared = LogStore(); var last = ""
    func log(_ s: String, level: Level) { last = s }
}
'''
MAIN = r'''
func ownAddress() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return nil }
    var next = list
    while let e = next {
        if let a = e.pointee.ifa_addr, Int32(a.pointee.sa_family) == AF_INET, Int32(e.pointee.ifa_flags) & IFF_LOOPBACK == 0 {
            var sin = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var text = [CChar](repeating: 0, count: 16); inet_ntop(AF_INET, &sin, &text, 16)
            return String(cString: text)
        }
        next = e.pointee.ifa_next
    }
    return nil
}
func run(_ name: String, open: Set<UInt16>, line: String? = nil, found: [(Int, String)] = [], refused: Bool = false,
         want: UInt16, searches: Int, asked: Int, log: String) {
    LoopbackProbe.open = open; LoopbackProbe.asked = []; MadeiraConfig.line = line; LogStore.shared.last = ""
    NetServiceBrowser.searches = 0; NetServiceBrowser.found = found; NetServiceBrowser.refused = refused
    var got: [UInt16] = []
    RemotePairingPort.resolve(timeout: 0.3) { got.append($0) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    let good = got == [want] && NetServiceBrowser.searches == searches && LoopbackProbe.asked.count == asked
        && (log.isEmpty ? LogStore.shared.last.isEmpty : LogStore.shared.last.contains(log))
    print(good ? "ok   \(name)" : "FAIL \(name): \(got) searches \(NetServiceBrowser.searches) asked \(LoopbackProbe.asked) log \(LogStore.shared.last)")
    if !good { failed = true }
}
var failed = false
run("a device that answers on 49152: no browse, no log line", open: [49152, 62078], want: 49152, searches: 0, asked: 1, log: "")
run("jit-port-lookup = 0: nothing is asked", open: [62078], line: "0", want: 49152, searches: 0, asked: 0, log: "")
run("LocalDevVPN not working: no browse", open: [], want: 49152, searches: 0, asked: 2, log: "")
run("no service of this device: 49152", open: [62078], found: [(50001, "203.0.113.9")], want: 49152, searches: 1, asked: 2,
    log: "49152 (fallback: no service of this device, other devices on 50001)")
run("Local Network access is off: 49152", open: [62078], refused: true, want: 49152, searches: 1, asked: 2, log: "Local Network access is off")
if let me = ownAddress() {
    run("a moved port: this device's, not another's", open: [62078], found: [(50001, "203.0.113.9"), (52682, me)], want: 52682,
        searches: 1, asked: 2, log: "52682 (this device's service, other devices on 50001)")
} else { print("SKIP: this host has no address but loopback") }
exit(failed ? 1 : 0)
'''
if shutil.which('swiftc'):
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / 'main.swift').write_text(STUBS + cls + MAIN)
        built = subprocess.run(['swiftc', '-swift-version', '5', '-o', d + '/t', d + '/main.swift'], capture_output=True, text=True)
        check('RemotePairingPort compiles', built.returncode == 0)
        if built.returncode:
            print(built.stderr[:4000])
        else:
            check('its cases', subprocess.run([d + '/t'], timeout=60).returncode == 0)
else:
    print('SKIP: no swiftc, the lookup was not run')
sys.exit(0 if ok else 1)
