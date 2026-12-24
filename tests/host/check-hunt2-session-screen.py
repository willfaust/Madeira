#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-session-screen: what the screens show while a session runs. Compiles the real starting screen of a Madeira Dock
start (DockStartScreen.swift), showGameView and setFPS (Library.swift), and the TV's layout (MadeiraApp.swift,
ContentView.swift, GuestDisplay.swift) with stand-ins for SwiftUI, UIKit and the native side, and runs them. Needs swiftc."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
library, screen, content, madeira, guest = [(app / f).read_text() for f in
    ('Library.swift', 'DockStartScreen.swift', 'ContentView.swift', 'MadeiraApp.swift', 'GuestDisplay.swift')]
swiftc = shutil.which('swiftc') or str(Path.home() / 'sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc')
if not os.path.exists(swiftc):
    print('SKIP: no swiftc'); sys.exit(0)


def member(text, start):
    """One brace-matched member."""
    i = text.index(start)
    depth = 0
    for k in range(text.index('{', i), len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1] + '\n'
    raise AssertionError(start)


def later(text, start):
    """The same, empty for the code before the fix."""
    return member(text, start) if start in text else ''


rules = screen[screen.index('// MARK: - Rules'):screen.index('// MARK: - Model')]
dock = member(screen, 'final class DockStartScreen').replace(': ObservableObject', ': @unchecked Sendable').replace('@Published ', '')
# connect() as far as it places the picture: the rest is log lines.
connect = member(madeira, '@MainActor static func connect(')
connect = connect[:connect.index('        LogStore.shared.log(')] + '    }\n'

program = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
func L(_ s: String) -> String { s }
nonisolated(unsafe) var switches: [String: Bool] = [:]
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
enum Level { case info, success, error }
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()
    func log(_ s: String, level: Level = .info) {}
    func setDisplayActive(_ on: Bool) {}
}
enum LogTrail { static func step(_ s: String) {} }
struct Transaction { var disablesAnimations = false }
func withTransaction(_ t: Transaction, _ body: () -> Void) { body() }
// ---- The Dock host's report, and the windows Wine shows
struct HostReport { var fields: [String: String] = [:]; var result: Int?; var failure: String? }
nonisolated(unsafe) var report = HostReport()
struct DockGame { let id: Int }
@MainActor enum MadeiraDock { typealias Report = HostReport; static func pollReport() -> Report { report }; static func cleanup() {} }
@MainActor enum DockInstallers { static var installsOnly = false, finishedAt: Date? }
struct SteamRuntimeFiles { static let windowsRoot = "C:\\Program Files (x86)\\Steam" }
extension SteamLaunchScene.Places { static var standard: Self { Self(clientRoot: SteamRuntimeFiles.windowsRoot) } }
struct winios_census_window { var image: (UInt8, UInt8) = (0, 0); var w: Int32 = 0, h: Int32 = 0, visible: Int32 = 0, presents: UInt32 = 0, metal: Int32 = 0, caption: Int32 = 0; var pid: UInt32 = 0; var hwnd: UInt64 = 0 }
let WINIOS_CENSUS_MAX = 4
func winios_window_census(_ p: UnsafeMutablePointer<winios_census_window>, _ n: Int32) -> Int32 { 0 }
func winios_window_census_enable(_ on: Int32) {}
enum LibraryKeyboard { static func hide() {} }
''' + rules + dock + later(library, 'enum Hunt2SessionScreen {') + r'''
// ---- The library's session
final class ThermalPacing: @unchecked Sendable { static let shared = ThermalPacing(); func userChose() {} }
enum ProMotionIntent { static func supportedMode(_ m: Int) -> Int32 { Int32(m) }; static func apply(mode: Int32) {} }
func madeira_set_vsync_locked(_ m: Int32) {}
struct Entry { var runsOnWineLinux = false }
final class LibraryModel: @unchecked Sendable {
    static let shared = LibraryModel()
    var activeEntry: Entry?, launching = false, launchLogs = false, liveLogs = false, menu = false, launchDismissLogged = false
    var sessionMessage = "", installsRestartReady = false, dockShownMovedAt = Date(), fpsMode = 1
    func saveCurrentProfile() {}
''' + member(library, 'func showGameView(reason') + member(library, 'func setFPS(_ mode') + r'''
}
// ---- UIKit, as far as the TV's picture needs it
@MainActor class UIView {
    var frame = CGRect.zero, isHidden = false, needsLayout = false
    weak var superview: UIView?; weak var controller: UIViewController?; var window: UIWindow?
    var bounds: CGRect { CGRect(origin: .zero, size: frame.size) }
    enum Color { case black }
    var backgroundColor: Color?
    func addSubview(_ v: UIView) { v.superview = self; setNeedsLayout() }
    func removeFromSuperview() { superview = nil }
    func setNeedsLayout() { needsLayout = true }
    func layoutIfNeeded() { if needsLayout { needsLayout = false; controller?.viewDidLayoutSubviews() } }
}
@MainActor class UIViewController {
    var view = UIView()
    init() { view.controller = self; viewDidLoad() }
    func viewDidLoad() {}
    func viewDidLayoutSubviews() {}
}
@MainActor final class UIWindow: UIView {
    let tv: UIWindowScene
    init(windowScene: UIWindowScene) { tv = windowScene; super.init(); frame = windowScene.screen }
    var rootViewController: UIViewController? { didSet { rootViewController?.view.frame = frame; rootViewController?.view.setNeedsLayout() } }
}
@MainActor final class UIWindowScene { let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080) }
@MainActor final class MetalHostView { static let shared = UIView() }
func winios_compositor_set_host(_ v: UnsafeMutableRawPointer, _ external: Int32) {}
nonisolated(unsafe) var guestW: Int32 = 1024, guestH: Int32 = 768
func winios_screen_size(_ w: inout Int32, _ h: inout Int32) { w = guestW; h = guestH }
''' + member(guest, 'enum DisplayMode:') + member(guest, 'enum GameSurfaceLayout {') + \
    member(madeira, 'final class ExternalDisplayController:') + r'''
@MainActor enum ExternalDisplay {
    static var active = false
    static var window: UIWindow?
''' + connect + later(madeira, '@MainActor static func layOut()') + r'''
}
@MainActor final class MetalBackedView {
    static var keyboardTarget: MetalBackedView?, pendingSettle: DispatchWorkItem?
    /// The size of Wine Linux's layer inside the game view (applyDisplayMode).
    var linuxLayer = CGRect.zero
    func applyDisplayMode(reason: String) { linuxLayer = MetalHostView.shared.bounds }
''' + member(content, 'static func refreshDisplayMode(') + r'''
}
let model = LibraryModel.shared, start = DockStartScreen.shared
func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

// Madeira Dock: Show Desktop, then Steam's client crashes before the game.
/// iOS's own layout passes, until nothing asks for one.
@MainActor func iosLays() { let v = ExternalDisplay.window?.rootViewController?.view; while v?.needsLayout == true { v?.layoutIfNeeded() } }
func dockStart() { report = HostReport(); model.launching = true; model.menu = false; start.begin(DockGame(id: 1), at: Date()); start.poll(model, rendered: false) }
dockStart(); start.showDesktop(model); start.poll(model, rendered: false)
check(!model.launching, "Show Desktop shows the desktop")
model.menu = true
report = HostReport(fields: [:], result: 60, failure: "Madeira Dock stopped: Steam's client crashed before the game started.")
start.poll(model, rendered: false)
check(start.failure != nil && model.launching && !model.menu, "dock-words: a start that fails with the desktop shown says so")
start.poll(model, rendered: false)
check(model.launching, "the words stay")
dockStart(); report = HostReport(fields: [:], result: 60, failure: "x"); start.poll(model, rendered: false)
check(start.failure == "x" && model.launching, "the same without Show Desktop, as before")
start.finish(); model.launching = false

// Wine Linux.
model.activeEntry = Entry(runsOnWineLinux: true); model.launching = true; model.sessionMessage = "Starting the game"
model.showGameView(reason: "button")
check(!model.launching && model.sessionMessage.isEmpty, "linux-view: Show Game View leaves no loading words over the game")
model.setFPS(2); check(!model.sessionMessage.isEmpty, "the FPS limit still says that it does nothing there")
wait(4.5); check(model.sessionMessage.isEmpty, "linux-fps: and those words go again")
model.activeEntry = Entry(); model.launching = true; model.sessionMessage = "Close requested."
model.showGameView(reason: "button"); check(model.sessionMessage == "Close requested.", "a Wine iOS session's message is left alone")

// A TV that was there before the game: 1024x768 is what the guest has until a game chooses.
MainActor.assumeIsolated {
    let phone = MetalBackedView(); MetalBackedView.keyboardTarget = phone
    MetalHostView.shared.frame = CGRect(x: 0, y: 0, width: 844, height: 390); phone.applyDisplayMode(reason: "phone")
    ExternalDisplay.connect(UIWindowScene())
}
wait(0.5)
MainActor.assumeIsolated {
    iosLays()
    let host = MetalHostView.shared, phone = MetalBackedView.keyboardTarget!
    check(phone.linuxLayer.size == host.frame.size, "tv-linux: a TV connected during a Wine Linux game: its picture takes the TV's size (\(Int(phone.linuxLayer.width))x\(Int(phone.linuxLayer.height)) in \(Int(host.frame.width))x\(Int(host.frame.height)))")
    guestW = 1408; guestH = 648; MetalBackedView.refreshDisplayMode(reason: "mode-changed")
    iosLays()
    let shape = Double(host.frame.width / host.frame.height)
    check(abs(shape - 1408.0 / 648) < 0.01, String(format: "tv-shape: a 1408x648 game keeps its shape on the TV (%.0fx%.0f)", host.frame.width, host.frame.height))
}
exit(failures == 0 ? 0 : 1)
'''

with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / 'main.swift'
    src.write_text(program)
    exe = Path(tmp) / 'run'
    built = subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', '-o', str(exe), str(src)], capture_output=True, text=True)
    if built.returncode:
        print(built.stderr[-6000:]); print('FAIL build'); sys.exit(1)
    sys.exit(subprocess.run([str(exe)], timeout=120).returncode)
