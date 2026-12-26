#!/usr/bin/env python3
"""Host check for jit-wireguard: without LocalDevVPN (gone from the App Store) Madeira's JIT pages, errors and buttons name
WireGuard and show its steps; with LocalDevVPN installed, or env.MADEIRA_JIT_WIREGUARD = 0, every text is what it was.
Compiles the real JITVPN, JITHelp and LoopbackProbe.Route code with stand-ins for UIKit. Not a run on a device."""
import json, os, re, shutil, subprocess, sys, tempfile
root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
app = root + "/app/Madeira/"
read = lambda f: open(app + f, encoding="utf-8").read()
setup, net, onboarding, signing = read("JITSetup.swift"), read("JITNetwork.swift"), read("Onboarding.swift"), read("SigningRefresh.swift")
fails = 0


def ok(c, m):
    global fails
    print(("PASS " if c else "FAIL ") + m)
    fails += not c


def cut(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


ok("JITShortcutFile.url != nil, !JITVPN.usesWireGuard" in onboarding, "the LocalDevVPN-only shortcut page is skipped with WireGuard")
ok("if JITVPN.usesWireGuard { wireGuardPage } else { localDevVPNInstallPage }" in onboarding, "first-run setup shows WireGuard's page instead of the dead App Store link")
ok("LocalDevVPN.open()" not in signing and "message = Self.unreachableWords" in signing, "the signing refresh uses the same choice")
ok("if !(JITVPN.usesWireGuard && JITCoordinator.shared.showSetup)" in setup, "no button that does nothing while JIT setup is already open")

strings = json.loads(read("Localizable.xcstrings"))["strings"]
langs = {"de", "es", "ko", "pt-BR", "ru", "zh-Hans"}
steps = re.findall(r'^        "(.+)",$', cut(setup, "    static let steps = [", "    ]\n"), re.M)
ok(len(steps) == 5 and all(langs <= set(strings.get(s, {}).get("localizations", {})) for s in steps), "five steps, each in six languages")
pairs = re.findall(r'JITVPN\.words\("((?:[^"\\]|\\.)*)",\s*"((?:[^"\\]|\\.)*)"\)', setup)
missing = [w for l, w in pairs if l in strings and w not in strings]
ok(len(pairs) == 8 and not missing, "every WireGuard text is translated where LocalDevVPN's was %s" % missing)

swiftc = shutil.which("swiftc") or "/root/.local/share/swiftly/bin/swiftc"
if not os.path.exists(swiftc):
    print("SKIP swiftc not found: compiled part"); sys.exit(1 if fails else 0)
source = r'''
import Foundation
func L(_ s: String) -> String { s }
final class LogStore { static let shared = LogStore(); func log(_ s: String) {} }
enum MadeiraConfig { static func flag(_ n: String) -> Bool { !(n == "MADEIRA_JIT_WIREGUARD" && CommandLine.arguments.contains("off")) } }
@MainActor final class UIApplication {
    static let shared = UIApplication(); static var opened: [String] = []
    func open(_ u: URL) { Self.opened.append(u.absoluteString) }
}
@MainActor final class JITCoordinator { static let shared = JITCoordinator(); var showSetup = false }
@MainActor enum LocalDevVPN {
    nonisolated static var isInstalled: Bool { CommandLine.arguments.contains("ldv") }
    nonisolated static var actionTitle: String { isInstalled ? "Connect LocalDevVPN" : "Get LocalDevVPN" }
    static var opened = 0
    static func open() { opened += 1 }
}
struct LoopbackProbe {
''' + cut(net, "    struct Route {", "    private static func target(") + "}\n" \
    + cut(setup, "enum JITVPN {", "/// The WireGuard steps as rows") .replace("    static func openAppStore", "    @MainActor static func openAppStore") \
    + cut(setup, "enum JITHelp {", "struct JITHelpView") + r'''
@main struct Main { @MainActor static func main() {
    JITVPN.open()
    let help = JITHelp.sections
    let text = help.flatMap(\.steps).joined(separator: "\n")
    let route = { (a: String) in LoopbackProbe.Route(interface: "utun4", address: a).isLocalDevVPN }
    print(JITVPN.usesWireGuard, JITVPN.actionTitle, JITVPN.words("ldv", "wg"), JITCoordinator.shared.showSetup, LocalDevVPN.opened,
          help.count, help[0].title, text.contains("LocalDevVPN"), text.contains("WireGuard"),
          route("10.7.0.10"), route("10.7.1.1"), route("172.19.0.1"), separator: "|")
} }
'''
with tempfile.TemporaryDirectory() as d:
    open(d + "/t.swift", "w").write(source)
    r = subprocess.run([swiftc, "-parse-as-library", "-swift-version", "5", "-o", d + "/t", d + "/t.swift"], capture_output=True, text=True)
    ok(r.returncode == 0, "the real JITVPN, JITHelp and Route code compiles " + r.stderr[-1500:] * (r.returncode != 0))
    if r.returncode == 0:
        run = lambda *a: subprocess.run([d + "/t", *a], capture_output=True, text=True).stdout.strip()
        routes = "|true|true|false"
        ok(run() == "true|Set Up WireGuard|wg|true|0|5|Set up WireGuard|false|true" + routes, "without LocalDevVPN: WireGuard's words, steps first in Help with JIT, the button opens JIT setup; WireGuard's 10.7.0.10 counts as the JIT VPN: " + run())
        old = "false|%s LocalDevVPN|ldv|false|1|4|JIT is off or not found|true|false" + routes
        ok(run("ldv") == old % "Connect", "with LocalDevVPN installed: as before: " + run("ldv"))
        ok(run("off") == old % "Get", "env.MADEIRA_JIT_WIREGUARD = 0: as before: " + run("off"))
print("fails: %d" % fails)
sys.exit(1 if fails else 0)
