#!/usr/bin/env python3
"""Madeira's own VPN for JIT (builtin-vpn, test builds only); no device runs.

1. Source: the extension is built and embedded, asks for the packet tunnel permission in its own signature and in
   the app's, and is signed with it by package-ipa.sh; Enable JIT tries it before the loopback check, whose own
   steps (shortcut, LocalDevVPN) are unchanged; it is stopped once the JIT memory is mapped and after a failure.
2. Swift, compiled on this host: PacketReflect turns a TCP packet round with both checksums still right and drops
   the rest; SignedEntitlements reads a signed program's permission, sees one that was removed, and never calls an
   unreadable file "removed".
"""
from pathlib import Path
import os, plistlib, shutil, struct, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += not condition


KEY, TUNNEL = 'com.apple.developer.networking.networkextension', 'packet-tunnel-provider'
project = (app / 'Madeira.xcodeproj/project.pbxproj').read_text()
setup = (app / 'Madeira/JITSetup.swift').read_text()
content = (app / 'Madeira/ContentView.swift').read_text()
provider = (app / 'MadeiraTunnel/MadeiraTunnelProvider.swift').read_text()
info = plistlib.loads((app / 'MadeiraTunnel/Info.plist').read_bytes())
for name in ('MadeiraTunnel/MadeiraTunnel.entitlements', 'Madeira/Madeira.entitlements'):
    require(plistlib.loads((app / name).read_bytes()).get(KEY) == [TUNNEL], f'{name} asks for the packet tunnel and no other extension')
require(info['NSExtension'] == {'NSExtensionPointIdentifier': 'com.apple.networkextension.packet-tunnel',
                                'NSExtensionPrincipalClass': '$(PRODUCT_MODULE_NAME).MadeiraTunnelProvider'}
        and 'final class MadeiraTunnelProvider: NEPacketTunnelProvider' in provider, 'the extension names its provider class')
for line in ('MadeiraTunnel.appex in Embed Foundation Extensions */,', 'BuiltinVPN.swift in Sources */,',
             'SignedEntitlements.swift in Sources */,', 'PacketReflect.swift in Sources */,'):
    require(line in project, 'the Xcode project has ' + line.split(' */')[0])
package = (root / 'tools/build/package-ipa.sh').read_text()
require(package.index('MadeiraTunnel.entitlements') < package.index('--entitlements "$ROOT/app/Madeira/Madeira.entitlements"'),
        'package-ipa.sh signs the extension with its own entitlements, before the app')
enable = setup[setup.index('    func enable(completion:'):setup.index('    private func ensureLoopback(')]
require(enable.index('BuiltinVPN.shared.prepare') < enable.index('ensureLoopback(then:'), "Enable JIT tries Madeira's own VPN first")
require('if case .failure = result { BuiltinVPN.shared.stop() }' in enable, 'a failed Enable JIT stops it')
require('JITNetworkShortcut.restoreBlocking()\n            BuiltinVPN.stopBlocking()' in content, 'it is stopped once the debugger has left')
vpn = (app / 'Madeira/BuiltinVPN.swift').read_text()
require('static let offered = signing.app.tunnelAllowed == true && signing.tunnel?.tunnelAllowed == true' in vpn
        and 'enabled = offered && MadeiraConfig.flag("MADEIRA_BUILTIN_VPN")' in vpn
        and 'guard enabled else { proceed(); return }' in vpn, 'on only where the signature kept the permission: elsewhere Enable JIT goes straight on')
require('if before.reachable, await adoptRunning() {' in vpn, 'a tunnel left on by an earlier start is taken over, so it gets stopped')
prepare, test = vpn[vpn.index('func prepare('):vpn.index('func test(')], vpn[vpn.index('func test('):vpn.index('func openLoopback(')]
require('Task.sleep' in test and 'Task.sleep' not in prepare, 'only the test button waits a second, never Enable JIT')
require(vpn.count('try await start(manager)') == 2, 'a start that fails at once is tried once more, and only once')
require('if BuiltinVPN.offered { BuiltinVPNRows() }' in setup, 'a copy without it shows no VPN rows')
require('"10.7.0.1", subnetMask: "255.255.255.255"' in provider and 'excludedRoutes = [.default()]' in provider,
        'only 10.7.0.1 goes into the tunnel')

TEST = r'''
import Foundation
var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
func sum(_ b: [UInt8]) -> Int { var s = 0; var i = 0
    while i < b.count { s += Int(b[i]) << 8 | (i + 1 < b.count ? Int(b[i + 1]) : 0); i += 2 }
    while s > 0xffff { s = (s & 0xffff) + (s >> 16) }; return s }
func tcpSum(_ p: [UInt8]) -> Int { let n = p.count - 20; return sum(Array(p[12..<20]) + [0, 6, UInt8(n >> 8), UInt8(n & 255)] + Array(p[20...])) }
var p: [UInt8] = [0x45,0,0,44, 0,1,0x40,0, 64,6,0,0, 10,7,1,1, 10,7,0,1] + [0xC0,1,0xF2,0x7E, 0,0,0,9, 0,0,0,0, 0x60,2,0xFF,0xFF, 0,0,0,0, 2,4,5,0x78]
let h = 0xffff - sum(Array(p[0..<20])); p[10] = UInt8(h >> 8); p[11] = UInt8(h & 255)
let t = 0xffff - tcpSum(p); p[36] = UInt8(t >> 8); p[37] = UInt8(t & 255)
let out = PacketReflect.reflect(Data(p)).map { [UInt8]($0) } ?? []
check(out.count == p.count && Array(out[12..<20]) == [10,7,0,1, 10,7,1,1], "a packet to 10.7.0.1 comes back from 10.7.0.1")
check(!out.isEmpty && sum(Array(out[0..<20])) == 0xffff && tcpSum(out) == 0xffff, "IP and TCP checksums are still right")
check(PacketReflect.reflect((Data([0]) + Data(p)).dropFirst()) == Data(out), "a slice of a larger buffer works too")
var other = p; other[19] = 9
check(PacketReflect.reflect(Data(other)) == nil && PacketReflect.reflect(Data(p[0..<30])) == nil && PacketReflect.reflect(Data()) == nil,
      "another address, a cut packet and an empty one are dropped")
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
func read(_ name: String) -> SignedEntitlements { SignedEntitlements(bundle: dir.appendingPathComponent(name), executable: "exe") }
check(read("kept").tunnelAllowed == true, "a signature with the permission: kept")
check(read("kept").summary(bundleID: "app.x") == "signed=yes profile=yes app-id=match", "the log line names no team or identifier")
check(read("kept").summary(bundleID: "app.y").hasSuffix("app-id=differs"), "an App ID that is not the bundle's is told")
check(read("removed").tunnelAllowed == false, "a signature without it: removed")
check(read("bare").tunnelAllowed == false, "a signature with no entitlements: removed")
for name in ["unsigned", "cut", "text", "missing"] { check(read(name).tunnelAllowed == nil, "\(name): nothing is claimed") }
exit(bad == 0 ? 0 : 1)
'''


def macho(entitlements, signed=True, cut=False):
    blobs = [(0, struct.pack('>II', 0xfade0c02, 8))]
    if entitlements is not None:
        xml = plistlib.dumps(entitlements)
        blobs.append((5, struct.pack('>II', 0xfade7171, 8 + len(xml)) + xml))
    index, body, at = b'', b'', 12 + 8 * len(blobs)
    for kind, blob in blobs:
        index += struct.pack('>II', kind, at + len(body)); body += blob
    signature = struct.pack('>III', 0xfade0cc0, at + len(body), len(blobs)) + index + body
    commands = struct.pack('<II', 0x1b, 24) + bytes(16)
    offset = 32 + len(commands) + 16
    if signed: commands += struct.pack('<IIII', 0x1d, 16, offset, len(signature))
    head = struct.pack('<8I', 0xfeedfacf, 0x100000c, 0, 2, 2 if signed else 1, len(commands), 0, 0)
    data = (head + commands).ljust(offset, b'\0') + signature
    return data[:-40] if cut else data


if not Path(SWIFTC).exists():
    print('SKIP: no swiftc'); sys.exit(1 if failures or '--require-swift' in sys.argv else 0)
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    good = {KEY: [TUNNEL], 'application-identifier': 'TEAM.app.x'}
    files = {'kept': macho(good), 'removed': macho({'application-identifier': 'TEAM.app.x'}), 'bare': macho(None),
             'unsigned': macho(good, signed=False), 'cut': macho(good, cut=True), 'text': b'not a program'}
    for name, data in files.items():
        (tmp / name).mkdir(); (tmp / name / 'exe').write_bytes(data)
    (tmp / 'kept/embedded.mobileprovision').write_bytes(b'\x30\x82cms' + plistlib.dumps({'Entitlements': good}) + b'\0sig')
    (tmp / 'main.swift').write_text(TEST)
    built = subprocess.run([SWIFTC, '-swift-version', '5', tmp / 'main.swift', app / 'MadeiraTunnel/PacketReflect.swift',
                            app / 'Madeira/SignedEntitlements.swift', '-o', tmp / 'test'], capture_output=True, text=True)
    require(built.returncode == 0, 'the two production files compile' + built.stderr[-2000:])
    if built.returncode == 0: failures += subprocess.run([tmp / 'test', tmp]).returncode != 0
sys.exit(1 if failures else 0)
