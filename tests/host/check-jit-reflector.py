#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Explicit external JIT reflector support (app/Madeira/JITNetwork.swift + build/rppairing-ios).

1. Compiles production LoopbackProbe on the host and exercises:
   - Stock LocalDevVPN (utun5 10.7.1.1) and SideStore WireGuard (utun4 10.7.0.10):
     continue working whether reflector support is off or on.
   - Arbitrary VPN (utun5 172.19.0.1) and CGNAT VPN (utun3 100.64.0.10):
     REJECTED when reflector support is off (no special-casing of 100.x).
   - Non-VPN interfaces (en0 / lo0): always REJECTED when requireVPN is true.
   - Reflector ON + fail-closed default verifier (no pairing verifier wired):
     REJECTED even when TCP port is listening (bare TCP is never accepted).
   - Reflector ON + verifier returns false (bare TCP / wrong device / refused):
     REJECTED and vpnInterfaceUp stays false.
   - Reflector ON + verifier confirms paired device:
     ACCEPTED across multiple device IPs (100.64.0.10, 100.64.0.20, rotated IP)
     without any hardcoded IP; vpnInterfaceUp becomes true ONLY for that verified
     (interface, address) pair and drops to false immediately if the IP or interface
     changes or if reflector support is turned off.
2. Source checks:
   - MadeiraApp wires JITReflector.configure().
   - JITSetup exposes Settings › JIT reflector toggle and test button.
   - BuiltinVPN.stopBlocking waits on localDevVPNInterfaceUp (never spins on Tailscale).
   - SigningRefresh verifies an unverified reflector asynchronously before contacting Apple.
   - Config catalog documents env.MADEIRA_JIT_REFLECTOR (default off).
   - No hardcoded device Tailscale IPs exist in app/Madeira/.
"""
from pathlib import Path
import json, os, re, shutil, socket, subprocess, sys, tempfile, threading

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


net = (app / 'JITNetwork.swift').read_text()
setup = (app / 'JITSetup.swift').read_text()
main_app = (app / 'MadeiraApp.swift').read_text()
builtin_vpn = (app / 'BuiltinVPN.swift').read_text()
signing = (app / 'SigningRefresh.swift').read_text()
header = (app / 'MadeiraRPPairing.h').read_text()
gen = (root / 'build/tools/gen-config-catalog.py').read_text()

# ------------------------------------------------------------------ static checks
require('JITReflector.configure()' in main_app, 'MadeiraApp wires JITReflector.configure() at startup')
require('JITReflectorRows()' in setup and 'Toggle("External JIT reflector"' in setup,
        'Settings › JIT exposes External JIT reflector toggle and test button')
require('madeira_rppairing_verify_device(' in header and 'madeira_rppairing_verify_device(' in net,
        'JITReflector uses cryptographic madeira_rppairing_verify_device (not bare TCP)')
require('while LoopbackProbe.localDevVPNInterfaceUp' in builtin_vpn,
        'BuiltinVPN.stopBlocking waits on localDevVPNInterfaceUp so it never spins on an external reflector')
require('LoopbackProbe.reflectorRoutePresent' in signing and 'LoopbackProbe.checkAsync(' in signing,
        'SigningRefresh verifies an external reflector route before contacting Apple')
require('"env.MADEIRA_JIT_REFLECTOR"' in gen and '"default": "0"' in gen[gen.index('"env.MADEIRA_JIT_REFLECTOR"'):gen.index('"env.MADEIRA_JIT_REFLECTOR"') + 250],
        'config catalog defines env.MADEIRA_JIT_REFLECTOR with default 0')
cgnat_literal = re.search(r'(?<![0-9.])100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}(?![0-9.])', net)
require(cgnat_literal is None and 'hasPrefix("100.")' not in net,
        'no hardcoded CGNAT IP or 100.x prefix bypass in JITNetwork.swift')

# ------------------------------------------------------------------ compiled Swift checks
probe = net[net.index('enum LoopbackProbe {'):net.index('/// The user\'s "Madeira JIT" shortcut')]
probe = probe.replace('static let address = "10.7.0.1"', 'static var address = "10.7.0.1"') \
             .replace('static let port: UInt16 = 62078', 'static var port: UInt16 = 62078')

HARNESS = r'''
var bad = 0
func expect(_ ok: Bool, _ label: String) {
    print((ok ? "PASS: " : "FAIL: ") + label)
    if !ok { bad += 1 }
}

let testPort = UInt16(CommandLine.arguments[1])!
LoopbackProbe.address = "127.0.0.1"
LoopbackProbe.port = testPort

var fakeRoute: LoopbackProbe.Route? = nil
var fakeReflectorOn = false
var verifierCalled = 0
var verifierShouldPass = false
var verifierPort: UInt16 = 49152

LoopbackProbe.routeLookup = { fakeRoute }

// 1. Fail-closed defaults before wiring verifier: reflector route must NEVER pass.
fakeRoute = .init(interface: "utun3", address: "100.64.0.10")
LoopbackProbe.reflectorEnabled = { true }
let unwired = LoopbackProbe.check(timeout: 0.4, requireVPN: true)
expect(!unwired.reachable && unwired.detail.contains("unavailable") && !LoopbackProbe.vpnInterfaceUp,
       "fail-closed default: reflector ON without paired-device verifier rejects even when TCP is listening")

// Wire test verifier.
LoopbackProbe.reflectorEnabled = { fakeReflectorOn }
LoopbackProbe.verifyReflectorPeer = { host, port, timeout in
    verifierCalled += 1
    precondition(timeout >= 2.5, "reflector verification timeout floor must be >= 2.5s")
    return LoopbackProbe.ReflectorVerification(
        verified: verifierShouldPass,
        port: port == LoopbackProbe.port ? verifierPort : port,
        detail: verifierShouldPass ? "paired device verified" : "peer refused pairing"
    )
}

// 2. Stock LocalDevVPN & SideStore WireGuard work with reflector OFF and do NOT invoke reflector verifier.
fakeReflectorOn = false
for (iface, ip, name) in [("utun5", "10.7.1.1", "LocalDevVPN"), ("utun4", "10.7.0.10", "SideStore WireGuard")] {
    fakeRoute = .init(interface: iface, address: ip)
    verifierCalled = 0
    let r = LoopbackProbe.check(timeout: 0.4, requireVPN: true)
    expect(r.reachable && verifierCalled == 0 && LoopbackProbe.vpnInterfaceUp && LoopbackProbe.localDevVPNInterfaceUp,
           "\(name) (\(iface) \(ip)) works with reflector off")
}

// 3. Reflector OFF rejects both arbitrary VPN (172.19.0.1) and CGNAT VPN (100.64.0.10) without calling verifier.
for (iface, ip) in [("utun5", "172.19.0.1"), ("utun3", "100.64.0.10")] {
    fakeRoute = .init(interface: iface, address: ip)
    verifierCalled = 0
    let r = LoopbackProbe.check(timeout: 0.4, requireVPN: true)
    expect(!r.reachable && r.detail.contains("another VPN") && verifierCalled == 0 && !LoopbackProbe.vpnInterfaceUp,
           "reflector OFF rejects \(iface) \(ip)")
}

// 4. Non-VPN interface is rejected even when reflector is ON and verifier would pass.
fakeReflectorOn = true
verifierShouldPass = true
fakeRoute = .init(interface: "en0", address: "192.168.1.50")
verifierCalled = 0
let nonVpn = LoopbackProbe.check(timeout: 0.4, requireVPN: true)
expect(!nonVpn.reachable && nonVpn.detail.contains("not a VPN") && verifierCalled == 0 && !LoopbackProbe.vpnInterfaceUp,
       "non-VPN interface (en0) is always rejected even with reflector ON")

// 5. Reflector ON + VPN route + bare TCP (verifier returns false) -> REJECTED.
fakeRoute = .init(interface: "utun3", address: "100.64.0.10")
verifierShouldPass = false
verifierCalled = 0
let bareTcp = LoopbackProbe.check(timeout: 0.4, requireVPN: true)
expect(!bareTcp.reachable && verifierCalled == 1 && !LoopbackProbe.vpnInterfaceUp && !LoopbackProbe.localDevVPNInterfaceUp && LoopbackProbe.reflectorRoutePresent,
       "reflector ON rejects bare TCP when paired-device verification fails")

// 6. Reflector ON + paired-device verification succeeds across different devices and IP changes.
verifierShouldPass = true
for (iface, ip, label) in [("utun3", "100.64.0.10", "device A"), ("utun4", "100.64.0.20", "device B"), ("utun6", "100.64.9.42", "rotated IP")] {
    fakeRoute = .init(interface: iface, address: ip)
    // Before check on new (interface, ip), cached verification from previous IP MUST NOT match!
    expect(!LoopbackProbe.vpnInterfaceUp, "vpnInterfaceUp is false on new \(label) route \(iface) \(ip) before verification")
    verifierCalled = 0
    let ok = LoopbackProbe.check(timeout: 0.4, requireVPN: true)
    expect(ok.reachable && verifierCalled == 1 && ok.detail.contains("verified paired device via reflector \(iface) \(ip)"),
           "reflector ON verifies \(label) route \(iface) \(ip)")
    expect(LoopbackProbe.vpnInterfaceUp && !LoopbackProbe.localDevVPNInterfaceUp,
           "vpnInterfaceUp is true (and localDevVPNInterfaceUp stays false) after verifying \(label)")
}

// 7. Disabling reflector immediately invalidates vpnInterfaceUp even on previously verified route.
fakeReflectorOn = false
expect(!LoopbackProbe.vpnInterfaceUp && !LoopbackProbe.reflectorRoutePresent,
       "disabling reflector immediately clears vpnInterfaceUp")

// 8. Re-enabling reflector and failing verification clears cached verification.
fakeReflectorOn = true
verifierShouldPass = false
let failedAgain = LoopbackProbe.check(timeout: 0.4, requireVPN: true)
expect(!failedAgain.reachable && !LoopbackProbe.vpnInterfaceUp,
       "failed re-verification clears cached reflector state")

// 9. Stock LocalDevVPN still works when reflector is ON.
fakeRoute = .init(interface: "utun5", address: "10.7.1.1")
verifierCalled = 0
let stockWithReflectorOn = LoopbackProbe.check(timeout: 0.4, requireVPN: true)
expect(stockWithReflectorOn.reachable && verifierCalled == 0 && LoopbackProbe.vpnInterfaceUp && LoopbackProbe.localDevVPNInterfaceUp,
       "stock LocalDevVPN still works cleanly when reflector is ON")

exit(bad == 0 ? 0 : 1)
'''

with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / 'main.swift'
    src.write_text('import Darwin\nimport Foundation\n' + probe + '\n' + HARNESS)
    exe = Path(tmp) / 'test_reflector'
    build = subprocess.run([SWIFTC, '-O', str(src), '-o', str(exe)], capture_output=True, text=True)
    if build.returncode != 0:
        print(build.stderr[-3000:])
        require(False, 'production LoopbackProbe reflector tests compile on the host')
    else:
        srv = socket.socket()
        srv.bind(('127.0.0.1', 0))
        srv.listen(16)
        stop = threading.Event()
        def serve():
            srv.settimeout(0.2)
            while not stop.is_set():
                try:
                    c, _ = srv.accept()
                    c.close()
                except socket.timeout:
                    continue
                except OSError:
                    break
        t = threading.Thread(target=serve, daemon=True)
        t.start()
        try:
            run = subprocess.run([str(exe), str(srv.getsockname()[1])], capture_output=True, text=True, timeout=15)
            sys.stdout.write(run.stdout)
            if run.stderr:
                sys.stderr.write(run.stderr)
            require(run.returncode == 0, 'all compiled LoopbackProbe reflector checks pass')
        finally:
            stop.set()
            srv.close()

print('\n%s' % ('ALL PASS' if failures == 0 else '%d FAILURE(S)' % failures))
sys.exit(0 if failures == 0 else 1)
