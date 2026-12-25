// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// What the shared interface asks of parts this target doesn't have: JIT and its helpers, the
// refresh of a free Apple ID's signing, Wine Linux, Wine's swap tier. The answers are always the
// same ("JIT is on", "there is no Wine Linux"), so that the shared files need no `#if` for them.

import SwiftUI
import os

/// Switches that are off here unless madeira.cfg turns them on (`env.NAME = 1`).
enum EngineDefaults {
    static let off = [
        // Lists, ratings, advice and repairs, all made for the other engine and its options.
        "MADEIRA_AUTO_TUNE", "MADEIRA_FIX_TOGGLES", "MADEIRA_GET_HELP", "MADEIRA_COMPAT_PAGE", "MADEIRA_RUN_BADGE",
        "MADEIRA_REMOTE_RECS", "MADEIRA_SHARED_CONFIGS",
        // Logs that go out by themselves.
        "MADEIRA_LOG_OUTBOX", "MADEIRA_LOG_EVERY_RUN",
        // What the other engine's DXMT, Wine and libraries do, and this one's don't yet.
        "MADEIRA_PAUSE_GAME", "MADEIRA_SCREEN_FX", "MADEIRA_VIDEO_FRAMES", "MADEIRA_METAL_API_MENU", "MADEIRA_WCP_IMPORT",
        "MADEIRA_ENGINE_CHOICE", "MADEIRA_XBOX",
        // The Library's button for JIT.
        "MADEIRA_JIT_BOLT",
    ]
    /// First thing in the app, before anything reads a switch.
    static func apply() { for name in off { setenv(name, "0", 0) } }
}

// MARK: - JIT

/// This engine needs no JIT, so nothing ever waits for it.
enum StikJITHelper {
    struct FixedBaseProgram { let exe: String; let base: UInt, end: UInt }
    enum FixedBaseVerdict { case free, reopen(UInt), never(UInt) }

    static var ready: Bool { true }
    static let poolStallMessage = ""
    static func takePoolStall() -> Bool { false }
    static func takeDetachStall() -> Bool { false }
    static func logBigMappings(_ when: String) {}
    /// Any address below 4 GB and above it is a game's to have here.
    static func fixedBaseProgram(at url: URL) -> FixedBaseProgram? { nil }
    static func fixedBaseVerdict(_ program: FixedBaseProgram, dock: Bool) -> FixedBaseVerdict { .free }
}

final class LibraryJITState: ObservableObject {
    static let shared = LibraryJITState()
    @Published private(set) var enabled = true
    func refresh() {}
}

final class JITCoordinator: ObservableObject {
    struct ConnectionProblem { let message: String }
    static let shared = JITCoordinator()
    let connectionProblem: ConnectionProblem? = nil, showSetup = false
}
func jitConnectionActions(_ problem: JITCoordinator.ConnectionProblem, retry: () -> Void, done: () -> Void) -> EmptyView { EmptyView() }
struct JITFailure: Equatable { let message: String }
struct JITFailureBanner: View {
    let failure: JITFailure
    var body: some View { EmptyView() }
}

@MainActor final class JITNetworkShortcut: ObservableObject {
    static let shared = JITNetworkShortcut()
    let cellularOffOnPurpose = false
    func restoreLeftover() {}
    func handle(_ url: URL) -> Bool { false }
}

// MARK: - Signing, entitlements and the device

/// The device this log is from: what a report is read with.
enum DeviceDiagnostics {
    static func machine() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
    }
    /// Once per app run, on the main thread.
    static func logStartup() {
        let process = ProcessInfo.processInfo, device = UIDevice.current
        LogStore.shared.log("[device] model=\(machine()) idiom=\(device.userInterfaceIdiom == .pad ? "pad" : "phone")\(process.isiOSAppOnMac ? " on-mac=1" : "")"
            + " os=\(device.systemName) \(process.operatingSystemVersionString) ram=\(process.physicalMemory >> 20)MB"
            + " available=\(os_proc_available_memory() >> 20)MB cores=\(process.activeProcessorCount)"
            + " low-power=\(process.isLowPowerModeEnabled ? 1 : 0) thermal=\(DeviceLoadDiagnostics.thermalName(process.thermalState))")
    }
}

struct EntitlementStatus {
    let jitAllowed = true, extendedVA = true
    /// Whether iOS gives this copy more memory than an app has by default (Memory+).
    let increasedMemory: Bool
    static func check() -> EntitlementStatus { EntitlementStatus(increasedMemory: raised) }
    /// Asked once, at the first call: what the app may still take and what it has by then.
    private static let raised: Bool = {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        let limit = UInt64(os_proc_available_memory()) + (ok == KERN_SUCCESS ? info.phys_footprint : 0)
        return limit > ProcessInfo.processInfo.physicalMemory / 2
    }()
}

struct SigningStatus {
    static let current = SigningStatus()
    let known = true, debuggable = true, debugged = false
}

/// The profile a sideloaded copy was installed with (external drives look for its App ID).
struct SigningProfile {
    static let embedded: SigningProfile? = nil
    let appIdentifier: String?
}

@MainActor final class SigningRefresh: ObservableObject {
    static let shared = SigningRefresh()
    nonisolated static let enabled = false, warningEnabled = false
    let weekly = false, expiryText = ""
}
struct SigningRefreshOffer: ViewModifier { func body(content: Content) -> some View { content } }

// MARK: - Wine Linux

final class ObeliskLinuxSession: ObservableObject {
    static let shared = ObeliskLinuxSession()
    static let bundled = false, bundledInThisBuild = false
    static let runtimeState = ""
    static func complete(_ state: String) -> Bool { false }
    static func sessionShownFrames() -> UInt64 { madeira_shown_frame_count() }

    let running = false, isGameSession = false, requiresRestart = false, gameReady = false
    let desktopSize = CGSize.zero, recentMaxFrameMs = 0.0
    let loadingDescription = "", status = ""
    func desktopLayer() -> CALayer? { nil }
    func requestGameStop() {}
    func confirmFirstFrame() {}
    func frameTimes(windowMs: UInt32, capacity: Int) -> (intervals: [Double], sinceLast: Double) { ([], 0) }
}

@MainActor final class LinuxRuntimeModel: ObservableObject {
    enum Phase { case idle, downloading(Double), installing(Double) }
    static let shared = LinuxRuntimeModel()
    let busy = false, phase = Phase.idle
    let status: String? = nil, error: String? = nil
    func download() {}
}

extension LibraryEntry {
    static func engineName(_ engine: String) -> String { GameEngines.name(engine) ?? "Madeira" }
    var automaticEngine: String { defaultEngine }
    var pickedEngine: String? { engine }
    mutating func pickEngine(_ choice: String) { engine = choice == "auto" ? nil : choice }
    func engineWords(scan: Bool) -> String { Self.engineName(effectiveEngine) }
}

/// The page's Engine row: there is one engine.
struct EngineChoiceRows: View {
    @Binding var entry: LibraryEntry
    let padID: String
    var body: some View { EmptyView() }
}
struct LinuxPrefixResetRow: View {
    let key: String
    var body: some View { EmptyView() }
}

// MARK: - Wine's side of the other engine

func madeira_swap_overlay_stats(_ file: UnsafeMutablePointer<UInt64>, _ donated: UnsafeMutablePointer<UInt64>,
                                _ pool: UnsafeMutablePointer<UInt64>, _ guarded: UnsafeMutablePointer<UInt64>) {
    file.pointee = 0; donated.pointee = 0; pool.pointee = 0; guarded.pointee = 0
}
func madeira_swap_disk_mb() -> UInt64 { 0 }
/// Eco mode: this engine's threads are WebKit's.
func madeira_set_eco(_ on: Int32) {}
func madeira_get_eco() -> Int32 { 0 }
func madeira_cpu_clamped_seconds() -> Int32 { 0 }
/// The address space of the app says nothing about a game's.
func jit_task_map_range(_ low: UnsafeMutablePointer<UInt64>, _ high: UnsafeMutablePointer<UInt64>) -> Bool { false }
func madeira_child_report(_ buffer: UnsafeMutablePointer<CChar>, _ size: Int32) -> Int32 { 0 }
func madeira_respawn_guard_reset() {}
func madeira_respawn_guard_image(_ buffer: UnsafeMutablePointer<CChar>, _ size: Int32) -> Int32 { 0 }
func wine_handed_to_steam() -> Int32 { 0 }

// MARK: - Direct3D routes and Vulkan drivers

/// The app has one route for each Direct3D here, and no Vulkan (docs/WEB_ENGINE.md).
enum GraphicsSettings {
    static let hasKosmicKrisp = false
    static func bundled(_ path: String) -> Bool { false }
}
