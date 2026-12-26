// SPDX-License-Identifier: GPL-3.0-or-later
// Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
import Foundation
import SwiftUI
import Darwin
import QuartzCore
import UniformTypeIdentifiers

/// Linux probes and library game sessions hosted in the native Madeira interface.
final class ObeliskLinuxSession: ObservableObject {
    enum Mode: String { case diagnostic, notepad, game }
    static let shared = ObeliskLinuxSession()
    /// `bundled`, read once: the app bundle does not change while it runs (LibraryEntry.runsOnWineLinux).
    static let bundledInThisBuild: Bool = bundled
    static var bundled: Bool {
        guard let folder = Bundle.main.privateFrameworksURL else { return false }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("ObeliskCore.framework/ObeliskCore").path)
            && Bundle.main.url(forResource: "obelisk-guestfiles", withExtension: nil) != nil
    }
    @Published private(set) var status = "Not started"
    @Published private(set) var output = ""
    @Published private(set) var running = false
    @Published private(set) var requiresRestart = false
    @Published var showDesktop = false
    @Published private(set) var mode: Mode = .diagnostic
    @Published private(set) var windowsCreated: UInt32 = 0
    @Published private(set) var presentations: UInt32 = 0
    @Published private(set) var buffersAttached: UInt32 = 0
    /// The WSD desktop size: 1280x720 for the probes, the game's own resolution for a game.
    @Published private(set) var desktopSize = CGSize(width: 1280, height: 720)
    /// The library title of the running game (mode .game).
    @Published private(set) var gameTitle = ""
    var isGameSession: Bool { mode == .game && requiresRestart }
    var shownFrames: UInt64 { core?.shownFrames() ?? 0 }
    var gameFrames: UInt64 { core?.renderedFrames() ?? 0 }
    var gameReady: Bool { gameFrames > 0 }
    static func sessionShownFrames() -> UInt64 {
        shared.isGameSession ? shared.gameFrames : madeira_shown_frame_count()
    }
    private var linuxPointer = CGPoint.zero
    private var linuxKeys = Set<Int32>()
    private(set) var recentMaxFrameMs = 0.0
    private var activeSwapMiB = 0
    /// (linux-ram-budget) LKD_RAM_BUDGET_MB this session started with (4500 = stock).
    private var activeRamBudgetMiB = 4500
    private var core: Core?
    /// The running game's prefix key (mode .game).
    private var gameKey: String?
    private var logURL: URL?
    private var timer: Timer?
    private var loadingProgress = LinuxLaunchProgress()
    private var loadingLog: FileHandle?
    var loadingDescription: String { loadingProgress.current.label }

    private func markLoading(_ stage: LinuxLaunchProgress.Stage) {
        guard loadingProgress.mark(stage) else { return }
        publishLoadingStage()
    }
    private func publishLoadingStage() {
        status = loadingProgress.current.label
        if LibraryModel.shared.activeEntry?.runsOnWineLinux == true && LibraryModel.shared.launching {
            LibraryModel.shared.sessionMessage = status
        }
        loadingProgress.current.key.withCString { core?.setStage($0) }
        LogStore.shared.log("[obelisk-linux-loading] stage=\(loadingProgress.current.key)")
        writeResult(exitCode: nil, verified: false)
    }
    func confirmFirstFrame() {
        // A GDI launcher (including EAC) is not the game’s rendered surface.
        if isGameSession {
            if loadingProgress.confirmRenderedFrames(gameFrames) { publishLoadingStage() }
        } else if shownFrames > 0 { markLoading(.frames) }
    }
    private func readLoadingLog() {
        guard let logURL else { return }
        if loadingLog == nil { loadingLog = try? FileHandle(forReadingFrom: logURL) }
        if let data = try? loadingLog?.read(upToCount: 256 * 1024), !data.isEmpty,
           loadingProgress.consume(data) { publishLoadingStage() }
        confirmFirstFrame()
        // The game's raw log can contain credentials. The UI shows only fixed
        // milestone labels; it never reproduces arbitrary engine/game lines.
        output = loadingProgress.observed.map(\.label).joined(separator: "\n")
    }

    private typealias Done = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void
    private struct Core {
        typealias Version = @convention(c) () -> UInt32
        typealias Arena = @convention(c) (UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<CChar>?, Int) -> UnsafePointer<CChar>?
        typealias Run = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<UnsafePointer<CChar>?>?, Int32, Done?, UnsafeMutableRawPointer?) -> Int32
        typealias Probe = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32
        typealias DisplayStart = @convention(c) (UnsafePointer<CChar>?, Int32, Int32) -> Int32
        typealias Layer = @convention(c) () -> UnsafeMutableRawPointer?
        typealias Touch = @convention(c) (Int32, Double, Double) -> Void
        typealias RightClick = @convention(c) (Double, Double) -> Void
        typealias Scroll = @convention(c) (Int32, Double, Double, Double, Double) -> Void
        typealias TypeText = @convention(c) (UInt32, Int32, UnsafePointer<CChar>?) -> Void
        typealias Key = @convention(c) (UInt32, Int32, UInt32) -> Void
        typealias Release = @convention(c) () -> Void
        typealias Stats = @convention(c) (UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Void
        typealias ServerStart = @convention(c) (UnsafePointer<CChar>?) -> Int32
        typealias RenderStart = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
        typealias Void0 = @convention(c) () -> Void
        typealias SizeSetter = @convention(c) (Int) -> Void
        typealias Cleanup = @convention(c) (@convention(c) () -> Void) -> Void
        typealias StageSetter = @convention(c) (UnsafePointer<CChar>?) -> Void
        typealias IntSetter = @convention(c) (Int32) -> Void
        typealias HostMode = @convention(c) () -> Int32
        typealias HostState = @convention(c) (Int32, Int32, UInt16, UInt8, UInt8, Int16, Int16, Int16, Int16) -> Void
        typealias Count = @convention(c) () -> UInt64
        typealias Frames = @convention(c) (UnsafeMutablePointer<Double>?, UInt32, UInt32, UnsafeMutablePointer<Double>?) -> UInt32
        typealias Pointer = @convention(c) (Double, Double, UInt32, UInt32) -> Void
        let handle: UnsafeMutableRawPointer
        let arena: Arena
        let run: Run
        let probe: Probe
        let displayStart: DisplayStart
        let layer: Layer
        let touch: Touch
        let rightClick: RightClick
        let scroll: Scroll
        let typeText: TypeText
        let key: Key
        let release: Release
        let stats: Stats
        // ABI 3: game route (ADR-0036).
        let renderStart: RenderStart
        let inputStart: ServerStart
        let metalCountersInstall: Void0
        let setCodeCacheMax: SizeSetter
        let setExitCleanup: Cleanup
        let setStage: StageSetter
        let setThermal: IntSetter
        let hostMode: HostMode
        let hostState: HostState
        let shownFrames: Count
        let renderedFrames: Count
        let maxFrame: Count
        let frameTimes: Frames
        let pointer: Pointer

        init() throws {
            guard let path = Bundle.main.privateFrameworksURL?.appendingPathComponent("ObeliskCore.framework/ObeliskCore").path,
                  let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
                throw Failure.message("The Obelisk iOS framework is not bundled in this build.")
            }
            func symbol<T>(_ name: String, _: T.Type) throws -> T {
                guard let p = dlsym(handle, name) else { throw Failure.message("Missing Obelisk API: \(name)") }
                return unsafeBitCast(p, to: T.self)
            }
            // Retain the image for the lifetime of the app, including after exit.
            self.handle = handle
            let version = try symbol("md_obelisk_abi_version", Version.self)
            guard version() == 5 else { throw Failure.message("Unsupported Obelisk core ABI (\(version()), expected 5).") }
            arena = try symbol("md_obelisk_arena_open", Arena.self)
            run = try symbol("md_obelisk_run", Run.self)
            probe = try symbol("md_obelisk_jit_probe", Probe.self)
            displayStart = try symbol("md_obelisk_display_start", DisplayStart.self)
            layer = try symbol("md_obelisk_display_layer", Layer.self)
            touch = try symbol("md_obelisk_display_touch", Touch.self)
            rightClick = try symbol("md_obelisk_display_right_click", RightClick.self)
            scroll = try symbol("md_obelisk_display_scroll", Scroll.self)
            typeText = try symbol("md_obelisk_display_type", TypeText.self)
            key = try symbol("md_obelisk_display_key", Key.self)
            release = try symbol("md_obelisk_display_release_keys", Release.self)
            stats = try symbol("md_obelisk_display_stats", Stats.self)
            renderStart = try symbol("md_obelisk_render_start", RenderStart.self)
            inputStart = try symbol("md_obelisk_input_start", ServerStart.self)
            metalCountersInstall = try symbol("md_obelisk_metal_counters_install", Void0.self)
            setCodeCacheMax = try symbol("md_obelisk_set_code_cache_max", SizeSetter.self)
            setExitCleanup = try symbol("md_obelisk_set_exit_cleanup", Cleanup.self)
            setStage = try symbol("md_obelisk_set_stage", StageSetter.self)
            setThermal = try symbol("md_obelisk_set_thermal", IntSetter.self)
            hostMode = try symbol("md_obelisk_input_use_host_state", HostMode.self)
            hostState = try symbol("md_obelisk_input_set_host_state", HostState.self)
            shownFrames = try symbol("md_obelisk_display_shown_frames", Count.self)
            renderedFrames = try symbol("md_obelisk_display_rendered_frames", Count.self)
            maxFrame = try symbol("md_obelisk_display_take_max_frame_ns", Count.self)
            frameTimes = try symbol("md_obelisk_display_copy_frame_times", Frames.self)
            pointer = try symbol("md_obelisk_display_pointer", Pointer.self)
        }
    }

    private enum Failure: LocalizedError {
        case message(String)
        var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
    }

    func start(mode: Mode = .diagnostic) {
        guard !running, !requiresRestart else { return }
        guard LibraryModel.shared.current == nil, LibraryModel.sessionsThisRun == 0,
              !StikJITHelper.poolTaken, wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            status = "Restart Madeira before testing Linux. Wine iOS has already used this app process."
            return
        }
        guard jit_check_debugged() else {
            status = "Enable JIT for Madeira Test, then run this test again."
            return
        }
        let loaded: Core
        do { loaded = try Core() } catch { status = error.localizedDescription; return }
        core = loaded
        self.mode = mode
        running = true
        output = ""
        status = "Preparing the separate Linux environment…"
        // Lock out every native Wine route before any background work begins.
        requiresRestart = true
        let socketDirectory: String?
        do {
            if mode == .notepad {
                let directory = try Self.prepareSocketDirectory()
                let result = directory.withCString { loaded.displayStart($0, 1280, 720) }
                guard result == 0 else { throw Failure.message("Linux window server failed to start (\(result)). Restart Madeira.") }
                socketDirectory = directory
                showDesktop = true
            } else { socketDirectory = nil }
        } catch {
            running = false
            status = error.localizedDescription
            writeResult(exitCode: nil, verified: false)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let paths = try Self.prepareRootfs()
                DispatchQueue.main.async {
                    self.logURL = paths.log
                    self.status = "Preparing Linux JIT memory…"
                    self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.refreshOutput() }
                }
                // Match ObeliskHello: prepare the region, open the arena, then
                // detach before entering FEX/Linux. Do not start Wine iOS here.
                StikJITHelper.contiguousOnly = true
                guard let pool = StikJITHelper.allocatePool(poolSize: 256 * 1024 * 1024) else {
                    throw Failure.message(StikJITHelper.poolFailure ?? "Linux JIT pool allocation failed.")
                }
                guard StikJITHelper.poolHole == nil, StikJITHelper.poolHole2 == nil else {
                    throw Failure.message("This Linux probe needs a contiguous JIT pool. Restart with split-pool options disabled.")
                }
                // ObeliskHello, iPhone 15 Pro Max, 8 Nov: a region at or above 64 GiB (0x1000000000)
                // faulted on its first instruction in 4 of 4 runs. Refuse it before FEX uses it.
                guard UInt(bitPattern: pool.rx) < 0x10_0000_0000 else {
                    throw Failure.message(String(format: "The Linux JIT pool landed at 0x%lx, above 64 GiB, where JIT code does not run. Restart Madeira.", UInt(bitPattern: pool.rx)))
                }
                var details = [CChar](repeating: 0, count: 1024)
                if let error = loaded.arena(pool.rx, pool.size, &details, details.count) {
                    throw Failure.message(String(cString: error) + ": " + String(cString: details))
                }
                LogStore.shared.log("[obelisk-linux] arena ready; detaching StikDebug")
                StikJITHelper.detachDebugger()
                LogStore.shared.log("[obelisk-linux] debugger detached; checking JIT execution")
                guard loaded.probe(pool.rx, pool.rw) == 42 else {
                    throw Failure.message("Linux JIT execution probe did not return 42.")
                }
                LogStore.shared.log("[obelisk-linux] JIT execution verified (42); starting Linux")
                // Only Linux's persistent home is mounted. No native Wine prefix,
                // game installation, account store or authentication file is mounted.
                guard !paths.home.path.contains(":"), !paths.home.path.contains(";") else {
                    throw Failure.message("The Linux home path contains a mount separator.")
                }
                var mounts = "/home/user=\(paths.home.path)"
                if let socketDirectory { mounts += ";/run/obelisk=\(socketDirectory)" }
                setenv("FEXDARWIN_BIND", mounts, 1)
                unsetenv("FEXDARWIN_ROOT_RO")
                unsetenv("OBH_NO_ARENA")
                unsetenv("OBH_TRACE_SIGNALS")
                unsetenv("OBH_FEX_CONFIG")
                setenv("FEXDARWIN_TRACE", mode == .diagnostic ? "1" : "0", 1)
                let command = mode == .diagnostic
                    ? "/opt/wine/bin/wine --version && /opt/wine/bin/wine cmd /c ver; rc=$?; /opt/wine/bin/wineserver -k; exit $rc"
                    : "/opt/wine/bin/wine notepad; rc=$?; /opt/wine/bin/wineserver -k; exit $rc"
                let args = ["/bin/sh", "-c", "export USER=user LOGNAME=user WSD_SOCKET=/run/obelisk/wsd.sock WINEDLLOVERRIDES='mscoree,mshtml=;winemenubuilder.exe=d'; " + command]
                let strings = args.map { strdup($0)! }
                defer { strings.forEach { free($0) } }
                var argv: [UnsafePointer<CChar>?] = strings.map { UnsafePointer($0) }
                argv.append(nil)
                DispatchQueue.main.async {
                    self.status = mode == .diagnostic ? "Running Wine Linux: version and Windows cmd…" : "Starting Notepad through Wine Linux…"
                }
                let result = paths.root.path.withCString { root in
                    paths.log.path.withCString { log in
                        argv.withUnsafeBufferPointer { buffer in
                            loaded.run(root, log, buffer.baseAddress, 0, { _, status in
                                DispatchQueue.main.async { ObeliskLinuxSession.shared.finished(status) }
                            }, nil)
                        }
                    }
                }
                guard result == 0 else { throw Failure.message("Linux engine refused to start (\(result)).") }
            } catch {
                DispatchQueue.main.async {
                    self.running = false
                    self.timer?.invalidate(); self.timer = nil
                    self.status = error.localizedDescription + " Restart Madeira before another session."
                    self.refreshOutput()
                    self.writeResult(exitCode: nil, verified: false)
                }
            }
        }
    }

    @MainActor private func finished(_ code: Int32) {
        if mode == .game { readLoadingLog() }
        try? loadingLog?.close(); loadingLog = nil
        running = false
        timer?.invalidate(); timer = nil
        refreshOutput()
        let passed = code == 0 && (mode == .diagnostic ? commandMarkersFound() : windowsCreated > 0 && presentations > 0)
        if mode == .game { showDesktop = false }
        if mode == .game {
            status = "\(gameTitle) (Wine Linux) ended with status \(code). Restart Madeira before another session."
            gameFinished()
        } else if mode == .notepad {
            status = "Linux Notepad ended with status \(code). Restart before another session."
        } else {
            status = passed ? "Wine Linux passed: version and Windows cmd returned successfully. Restart before another session."
                : "Linux test ended with status \(code). Check the output below. Restart before another session."
        }
        LogStore.shared.log("[obelisk-linux] diagnostic exit=\(code) verified=\(passed)")
        writeResult(exitCode: code, verified: passed)
    }

    private func commandMarkersFound() -> Bool {
        guard let url = logURL, let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        var carry = Data(), version = false, windows = false
        while let chunk = try? file.read(upToCount: 32 * 1024), !chunk.isEmpty {
            carry.append(chunk)
            version = version || carry.range(of: Data("wine-".utf8)) != nil
            windows = windows || carry.range(of: Data("Microsoft Windows".utf8)) != nil
            if version && windows { return true }
            carry = Data(carry.suffix(64))
        }
        return false
    }

    private func writeResult(exitCode: Int32?, verified: Bool) {
        var result: [String: Any] = ["backend": "wine-linux", "mode": mode.rawValue, "verified": verified,
                                    "wsd_windows_created": windowsCreated, "wsd_presentations": presentations,
                                    "wsd_buffers_attached": buffersAttached,
                                    "status": status, "restart_required": requiresRestart,
                                    "confirmed_frames": shownFrames, "rendered_game_frames": gameFrames, "max_frame_ms": recentMaxFrameMs,
                                    "swap_mib": activeSwapMiB,
                                    "ram_budget_mib": activeRamBudgetMiB,
                                    "loading_stage": loadingProgress.current.key,
                                    "loading_observed": loadingProgress.observed.map(\.key)]
        result["state"] = running ? "running" : (exitCode == nil ? "failed" : "finished")
        if let exitCode { result["exit_code"] = Int(exitCode) }
        if let logURL { result["log_file"] = logURL.lastPathComponent }
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: LibraryModel.documents.appendingPathComponent("obelisk-linux-result.json"), options: .atomic)
        }
    }

    func refreshOutput() {
        if mode != .diagnostic, let core {
            var windows: UInt32 = 0, presents: UInt32 = 0, buffers: UInt32 = 0
            core.stats(&windows, &presents, &buffers)
            recentMaxFrameMs = Double(core.maxFrame()) / 1e6
            if windows != windowsCreated || presents != presentations || buffers != buffersAttached {
                if mode != .game && running && presentations == 0 && presents > 0 {
                    status = "Wine Linux is displaying windows. Close Notepad to finish."
                }
                windowsCreated = windows; presentations = presents; buffersAttached = buffers
                writeResult(exitCode: nil, verified: false)
            }
        }
        if mode == .game { readLoadingLog(); return }
        guard let url = logURL, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
        output = String(decoding: data.suffix(64 * 1024), as: UTF8.self).components(separatedBy: .newlines)
            .filter { !$0.uppercased().contains("AUTH_" + "PASSWORD") }.joined(separator: "\n")
    }

    func desktopLayer() -> CAMetalLayer? {
        guard let pointer = core?.layer() else { return nil }
        return Unmanaged<CAMetalLayer>.fromOpaque(pointer).takeUnretainedValue()
    }
    func touch(_ phase: Int32, _ point: CGPoint) { core?.touch(phase, Double(point.x), Double(point.y)) }
    func rightClick(_ point: CGPoint) { core?.rightClick(Double(point.x), Double(point.y)) }
    func scroll(_ phase: Int32, _ point: CGPoint, _ delta: CGPoint) { core?.scroll(phase, Double(point.x), Double(point.y), Double(delta.x), Double(delta.y)) }
    func typeText(code: UInt32, shift: Bool = false, text: String? = nil) {
        if let text { text.withCString { core?.typeText(code, shift ? 1 : 0, $0) } }
        else { core?.typeText(code, shift ? 1 : 0, nil) }
    }
    func key(code: UInt32, down: Bool, modifiers: UInt32) { core?.key(code, down ? 1 : 0, modifiers) }
    func releaseKeys() { core?.release() }

    func frameTimes(windowMs: UInt32, capacity: Int) -> (intervals: [Double], sinceLast: Double) {
        guard let core else { return ([], 0) }
        var values = [Double](repeating: 0, count: max(1, min(capacity, 2048)))
        var since = 0.0
        let count = values.withUnsafeMutableBufferPointer { core.frameTimes($0.baseAddress, UInt32($0.count), windowMs, &since) }
        return (Array(values.prefix(Int(count))), since)
    }

    @MainActor private func installSessionInput(_ loaded: Core) {
        linuxPointer = CGPoint(x: desktopSize.width / 2, y: desktopSize.height / 2)
        SessionInput.install(key: { vk, down in DispatchQueue.main.async { self.routeKey(vk, down: down != 0) } },
            pointer: { x, y, flags, data in DispatchQueue.main.async { self.routePointer(x, y, flags, data) } },
            text: { scalar, vk, shift in DispatchQueue.main.async {
                guard let scalar = UnicodeScalar(scalar) else { return }
                self.typeText(code: Self.macKey(vk) ?? 0xff, shift: shift != 0, text: String(scalar))
            } }, cancel: {
                // (hunt2-linux-keys) Text goes out at once here, so none waits; letting go of every key dropped the ones still held.
                if !Hunt2LinuxKeys.on { DispatchQueue.main.async { self.releaseKeys() } }
            })
        GamepadInput.shared.setLinuxOutput { slot, state in
            loaded.hostState(slot, Int32(state?.connected ?? 0), state?.buttons ?? 0,
                             state?.left_trigger ?? 0, state?.right_trigger ?? 0,
                             state?.lx ?? 0, state?.ly ?? 0, state?.rx ?? 0, state?.ry ?? 0)
        }
    }
    @MainActor private func endSessionInput() {
        releaseKeys(); linuxKeys.removeAll()
        SessionInput.install(key: nil, pointer: nil, text: nil, cancel: nil)
        GamepadInput.shared.setLinuxOutput(nil)
    }
    private func routeKey(_ vk: Int32, down: Bool) {
        guard let code = Self.macKey(vk) else { return }
        if down { linuxKeys.insert(vk) } else { linuxKeys.remove(vk) }
        var modifiers: UInt32 = 0
        if !linuxKeys.isDisjoint(with: [0x10,0xa0,0xa1]) { modifiers |= 2 }
        if !linuxKeys.isDisjoint(with: [0x11,0xa2,0xa3]) { modifiers |= 4 }
        if !linuxKeys.isDisjoint(with: [0x12,0xa4,0xa5]) { modifiers |= 8 }
        if !linuxKeys.isDisjoint(with: [0x5b,0x5c]) { modifiers |= 16 }
        key(code: code, down: down, modifiers: modifiers)
    }
    private static func macKey(_ vk: Int32) -> UInt32? {
        if (0x30...0x5a).contains(vk), let scalar = UnicodeScalar(UInt32(vk)),
           let value = ObeliskKeyMap.key(for: Character(String(scalar))) { return value.code }
        if (0x70...0x7b).contains(vk) { return ObeliskKeyMap.key(forHIDUsage: Int(vk - 0x70 + 0x3a)) }
        let codes: [Int32: UInt32] = [8:0x33,9:0x30,13:0x24,27:0x35,32:0x31,
            0x10:0x38,0xa0:0x38,0xa1:0x3c,0x11:0x3b,0xa2:0x3b,0xa3:0x3e,
            0x12:0x3a,0xa4:0x3a,0xa5:0x3d,0x5b:0x37,0x5c:0x36,
            0x25:0x7b,0x26:0x7e,0x27:0x7c,0x28:0x7d,0x2d:0x72,0x2e:0x75,0x24:0x73,0x23:0x77,
            0x21:0x74,0x22:0x79,0xba:0x29,0xbb:0x18,0xbc:0x2b,0xbd:0x1b,
            0xbe:0x2f,0xbf:0x2c,0xc0:0x32,0xdb:0x21,0xdc:0x2a,0xdd:0x1e,0xde:0x27]
        if let code = codes[vk] { return code }
        // (hunt2-linux-keys) The keys the table lacked, through the map the Linux desktop's own keyboard uses.
        let usages: [Int32: Int] = [0x14:0x39,0x2c:0x46,0x91:0x47,0x13:0x48,0x90:0x53,0x6f:0x54,0x6a:0x55,0x6d:0x56,0x6b:0x57,
            0x61:0x59,0x62:0x5a,0x63:0x5b,0x64:0x5c,0x65:0x5d,0x66:0x5e,0x67:0x5f,0x68:0x60,0x69:0x61,0x60:0x62,0x6e:0x63,0xe2:0x64]
        guard Hunt2LinuxKeys.on, let usage = usages[vk] else { return nil }
        return ObeliskKeyMap.key(forHIDUsage: usage)
    }
    private func routePointer(_ x: Int32, _ y: Int32, _ flags: UInt32, _ data: UInt32) {
        if flags & 0x8000 != 0 { linuxPointer = CGPoint(x: Int(x), y: Int(y)) }
        else if flags & 1 != 0 { linuxPointer.x += CGFloat(x); linuxPointer.y += CGFloat(y) }
        linuxPointer.x = min(max(linuxPointer.x, 0), desktopSize.width - 1)
        linuxPointer.y = min(max(linuxPointer.y, 0), desktopSize.height - 1)
        core?.pointer(Double(linuxPointer.x), Double(linuxPointer.y), flags, data)
    }

    private static func prepareSocketDirectory() throws -> String {
        var path = NSTemporaryDirectory()
        if path.hasPrefix("/private/var/") { path.removeFirst(8) }
        let directory = URL(fileURLWithPath: path).appendingPathComponent("ol", isDirectory: true)
        guard (directory.path + "/wsd.sock").utf8.count < 104 else { throw Failure.message("The Linux window socket path is too long.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory.path
    }

    private static func prepareRootfs() throws -> (root: URL, home: URL, log: URL) {
        let fm = FileManager.default
        guard let source = Bundle.main.url(forResource: "obelisk-guestfiles", withExtension: nil),
              let version = try? String(contentsOf: source.appendingPathComponent("runtime-id.txt"), encoding: .utf8) else {
            throw Failure.message("The Linux guest runtime is missing from this build.")
        }
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ObeliskLinux", isDirectory: true)
        let root = base.appendingPathComponent("rootfs", isDirectory: true)
        let home = base.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let stamp = root.appendingPathComponent(".runtime-id")
        if (try? String(contentsOf: stamp, encoding: .utf8)) != version {
            // Only this generated root is replaced. The Linux home/prefix survives.
            if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
            for folder in ["usr/bin", "usr/lib/x86_64-linux-gnu", "usr/lib64", "tmp", "etc", "proc", "dev", "home/user", "opt"] {
                try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            for (path, target) in ["bin": "usr/bin", "lib": "usr/lib", "lib64": "usr/lib64",
                                    "usr/bin/sh": "dash", "usr/lib64/ld-linux-x86-64.so.2": "../lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"] {
                try fm.createSymbolicLink(atPath: root.appendingPathComponent(path).path, withDestinationPath: target)
            }
            let binaries = ["dash", "true", "uname", "cat"]
            let libraries = ["libc.so.6", "ld-linux-x86-64.so.2", "libm.so.6", "libgcc_s.so.1", "libfreetype.so.6", "libz.so.1", "libbz2.so.1.0", "libpng16.so.16", "libbrotlidec.so.1", "libbrotlicommon.so.1"]
            for name in binaries + libraries {
                let target = root.appendingPathComponent((binaries.contains(name) ? "usr/bin/" : "usr/lib/x86_64-linux-gnu/") + name)
                try fm.copyItem(at: source.appendingPathComponent(name), to: target)
            }
            try fm.copyItem(at: source.appendingPathComponent("wine"), to: root.appendingPathComponent("opt/wine"))
            try "root:x:0:0:root:/root:/bin/sh\nuser:x:1000:1000:user:/home/user:/bin/sh\n".write(to: root.appendingPathComponent("etc/passwd"), atomically: true, encoding: .utf8)
            // iOS strips executable bits from non-Mach-O bundled assets.
            if let items = fm.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
                for case let url as URL in items {
                    if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true {
                        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
                    }
                }
            }
            try version.write(to: stamp, atomically: true, encoding: .utf8)
        }
        try fm.createDirectory(at: root.appendingPathComponent("run/obelisk"), withIntermediateDirectories: true)
        let logs = LibraryModel.documents.appendingPathComponent("logs", isDirectory: true)
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        return (root, home, logs.appendingPathComponent("obelisk-linux-\(UUID().uuidString).log"))
    }
}

// MARK: - Game route (ADR-0036)

/// What a Wine Linux game launch needs, worked out by ContentView from the library entry.
struct ObeliskLinuxGame {
    /// Stable key for the game's Linux prefix (the Epic app name, else the entry id).
    let key: String
    let title: String
    /// The game's install folder on the host, mounted read-only at /opt/game.
    let folder: URL
    /// The program inside that folder, with "/" separators ("Binaries/Win64/RocketLeague_EAC.exe").
    let program: String
    /// Guest arguments, one per element. They may hold a one-use Epic code: never logged.
    var arguments: [String]
    /// WSD desktop size.
    let width: Int
    let height: Int
    /// JIT arena size in MiB.
    let arenaMB: Int
    /// Local test build (EA games): the EA app's environment for the guest, a .reg file for the
    /// Linux prefix, a host folder of licences copied into it and a link from the prefix's drive_c
    /// path of the install (relative, forward slashes) to /opt/game. Holds tokens: never logged.
    var environment: [String: String] = [:]
    var registry: String? = nil
    var licenseFolder: URL? = nil
    var driveCLink: String? = nil
    /// (linux-steam-start) A Steam game: what the guest's Steam part needs. Holds a sign-in: never logged.
    var steam: ObeliskLinuxSteam? = nil
}

/// (linux-steam-start) A Steam game on Wine Linux. Valve's own Linux client (from the Voile release the player
/// downloaded) runs in the guest beside the game, inside tools/obelisk/steam-guest/madeira-steam-guest: it signs in
/// with the player's own Steam sign-in and must say that the account owns the game before the game starts. The game
/// reaches it through Proton's steam.exe and lsteamclient, both already in the bundled Linux Wine. Easy Anti-Cheat
/// then runs its own Linux part, unmodified, as on a Steam Deck. Nothing here answers for Steam or for the anti-cheat.
struct ObeliskLinuxSteam {
    let appID: Int
    /// The launch entry's working folder inside the game folder: nil is the program's own folder, "" the game folder.
    let workingFolder: String?
    /// Madeira Dock's one-use sign-in envelope (MadeiraDock.envelope).
    var envelope: Data

    /// The Steam games this start is written for, with the argument each needs to draw with Direct3D 11: the
    /// engine's iOS renderer is DXMT, which has no Direct3D 12. Every other Steam game is refused.
    static let games: [Int: [String]] = [
        553850: ["--use-d3d11"],  // Helldivers 2
        924970: ["-dx11"],        // Back 4 Blood
    ]

    /// On by default (the maintainer's OK for 236). env.MADEIRA_LINUX_STEAM = 0 in madeira.cfg turns this start off.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_LINUX_STEAM", fallback: true) }
    static func handles(_ appID: Int?) -> Bool { enabled && appID.map { games[$0] != nil } == true }

    /// The status file of madeira-steam-guest in words, or nil while all is well.
    static func problem(_ text: String, title: String) -> String? {
        guard text.hasPrefix("stopped"), let code = Int(text.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        switch code {
        case 30: return "The Steam client in the installed Linux runtime is not one Madeira knows. Download the Linux runtime again in Settings › Runtimes › Wine Linux, then start \(title) again."
        case 33, 37: return "Steam did not take the saved sign-in. Sign in to Steam again in Madeira, then start \(title) again."
        case 34: return "Steam did not confirm in 90 seconds that this account is online and owns \(title). Check the connection and the signed-in account, then try again."
        case 35: return "Steam's Linux client closed before it could sign in, so \(title) was not started. Restart Madeira and try once more. If it happens again, open Get Help: the log now names the step that failed."
        case 38: return "Steam did not hand out the ownership ticket for \(title). Try again in a few minutes."
        default: return "Steam could not start on the Linux engine (code \(code))."
        }
    }
}

extension ObeliskLinuxSession {
    /// Copied by cable (tools/obelisk/install-linux-runtime.py): Obelisk's Debian rootfs and, per game,
    /// a Linux Wine prefix. Each copy has a state file that reads "complète" once sizes were checked.
    static var linuxSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ObeliskLinux", isDirectory: true)
    }
    static var runtimeRoot: URL { linuxSupport.appendingPathComponent("runtime/root", isDirectory: true) }
    static var runtimeState: URL { linuxSupport.appendingPathComponent("runtime/root.etat") }
    static func gameHome(_ key: String) -> URL { linuxSupport.appendingPathComponent("games/\(key)", isDirectory: true) }
    static func prefixState(_ key: String) -> URL { gameHome(key).appendingPathComponent("prefix.etat") }
    static func complete(_ state: URL) -> Bool { ((try? String(contentsOf: state, encoding: .utf8)) ?? "").hasPrefix("complète") }

    /// Why this game cannot start under Wine Linux yet, or nil.
    static func missing(for game: ObeliskLinuxGame) -> String? {
        let fm = FileManager.default
        if !bundled { return "This build of Madeira has no Wine Linux engine." }
        if !fm.fileExists(atPath: game.folder.appendingPathComponent(game.program).path) {
            return "\(game.program) is missing from the game folder."
        }
        if !complete(runtimeState) { return "The Linux runtime is not installed. Install it in Settings › Runtimes › Wine Linux." }
        // (linux-engine-183) The engine and the runtime must be from the same release: with another one Rocket League
        // stopped on its first picture (22 Nov). A runtime copied by cable names no release and is left alone.
        let state = (try? String(contentsOf: runtimeState, encoding: .utf8)) ?? ""
        if let have = state.split(separator: " ").first(where: { $0.hasPrefix("v26.") }),
           have.compare(LinuxRuntimeRelease.pinned.version, options: .numeric) == .orderedAscending {
            return "This Madeira needs the Linux runtime \(LinuxRuntimeRelease.pinned.version), and \(have) is installed. Download it again in Settings › Runtimes › Wine Linux. Your games and their saves stay."
        }
        // No prefix yet: Wine makes a new one on the first start (launchScript). A copy by cable that
        // did not finish is refused instead of being mixed with a new prefix.
        if fm.fileExists(atPath: prefixState(game.key).path), !complete(prefixState(game.key)) {
            return "The Linux prefix for \(game.title) was not copied completely. Copy it again with tools/obelisk/install-linux-runtime.py, or reset it in Game details."
        }
        if game.steam != nil, !steamPartsPresent {
            return "The installed Linux runtime has no Steam parts yet. Download it again in Settings › Runtimes › Wine Linux, then start \(game.title) again."
        }
        return LinuxSwapSettings.selected().refusal(available: LinuxSwapSettings.freeBytes(at: linuxSupport))
    }

    /// (linux-steam-start) Valve's client files, kept from the runtime download (LinuxRuntimeInstaller.relativePath).
    static var steamParts: URL { linuxSupport.appendingPathComponent("runtime/steam", isDirectory: true) }
    static var steamPartsPresent: Bool {
        ["linux64/steamclient.so", "steamclient.dll", "steamclient64.dll"].allSatisfy {
            FileManager.default.fileExists(atPath: steamParts.appendingPathComponent($0).path)
        }
    }

    /// Puts the Steam part of a start into the guest home: the small program that runs Valve's client, the game's id
    /// and working folder, and the sign-in (mode 0600; the program deletes it before reading it).
    private static func stageSteam(_ steam: ObeliskLinuxSteam, home: URL) throws {
        let fm = FileManager.default
        guard let source = Bundle.main.url(forResource: "obelisk-guestfiles", withExtension: nil)?.appendingPathComponent("madeira-steam-guest"),
              fm.fileExists(atPath: source.path) else {
            throw Failure.message("This build of Madeira has no Steam part for Wine Linux.")
        }
        removeSteamHandoff(home)
        let program = home.appendingPathComponent(".obelisk-steam-guest")
        try? fm.removeItem(at: program)
        try fm.copyItem(at: source, to: program)
        chmod(program.path, 0o755)
        let folder = steam.workingFolder.map { $0.isEmpty ? "/opt/game" : "/opt/game/" + $0 } ?? ""
        try writePrivate(Data("\(steam.appID)\n\(folder)\n".utf8), to: home.appendingPathComponent(".obelisk-steam"))
        try writePrivate(steam.envelope, to: home.appendingPathComponent(".obelisk-steam-auth"))
    }

    private static func removeSteamHandoff(_ home: URL) {
        for name in [".obelisk-steam-auth", ".obelisk-steam", ".obelisk-steam-status", ".obelisk-steam-status.new"] {
            unlink(home.appendingPathComponent(name).path)
        }
    }

    private static func writePrivate(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.message("A Linux start file was refused (\(errno)).") }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        fsync(fd); close(fd)
        guard written == data.count else { unlink(url.path); throw Failure.message("A Linux start file was not fully written.") }
    }

    /// The guest script: reads its arguments from a private file, deletes it, starts Wine,
    /// then waits for the app's stop request (Wine's launcher may exit while the game runs).
    private static let launchScript = """
    #!/bin/sh
    set +x
    set -u
    args_file=/home/user/.obelisk-args
    stop_file=/home/user/.obelisk-stop
    exe=$1
    [ -f "$args_file" ] || { echo "[linux-game] arguments missing" >&2; exit 2; }
    set --
    while IFS= read -r arg; do set -- "$@" "$arg"; done < "$args_file"
    rm -f -- "$args_file"
    [ ! -e "$args_file" ] || { echo "[linux-game] arguments not deleted" >&2; exit 2; }
    echo "[linux-game] $# arguments read and deleted" >&2
    export USER=user LOGNAME=user LANG=en_US.UTF-8 WINEARCH=win64 WINEPREFIX=/home/user/prefix
    export WINEDLLOVERRIDES='mscoree,mshtml=;winemenubuilder.exe=d;d3d11,dxgi,d3d12=n'
    export VTEST_SOCKET_NAME=/run/obelisk/vtest.sock NPT_DEBUG=force_vtest WSD_SOCKET=/run/obelisk/wsd.sock
    export TZ=${TZ:-CET-1CEST,M3.5.0,M10.5.0/3}
    if [ ! -f "$WINEPREFIX/system.reg" ]; then
        # First start of this game under Wine Linux: Wine makes its prefix, then Neptune's guest
        # DLLs from the runtime (copied to the home by the app) replace Wine's own d3d11/dxgi/d3d12.
        echo "[linux-game] stage=prefix-create" >&2
        /opt/wine/bin/wine wineboot -i || { echo "[linux-game] wineboot failed" >&2; exit 3; }
        /opt/wine/bin/wineserver -w
        # The registry files can land after wineserver -w returns (seen on iPhone, 29 Nov 2026).
        n=0; while [ ! -f "$WINEPREFIX/system.reg" ] && [ $n -lt 60 ]; do sleep 1; n=$((n+1)); done
        mkdir -p "$WINEPREFIX/drive_c/windows/system32"
        for dll in /home/user/.obelisk-neptune/*.dll; do
            [ -f "$dll" ] && cp -f "$dll" "$WINEPREFIX/drive_c/windows/system32/"
        done
        [ -f "$WINEPREFIX/system.reg" ] || { echo "[linux-game] prefix not created" >&2; exit 3; }
        echo "complète créée par Wine $(date -u +%Y-%m-%dT%H:%M:%SZ)" > /home/user/prefix.etat
        echo "[linux-game] prefix created" >&2
    fi
    # Local test build: what an EA game needs (written by the app, read once, deleted).
    if [ -f /home/user/.obelisk-env ]; then
        . /home/user/.obelisk-env; rm -f /home/user/.obelisk-env
        echo "[linux-game] EA environment read and deleted" >&2
    fi
    if [ -f /home/user/.obelisk-ea.reg ]; then
        /opt/wine/bin/wine regedit /S 'Z:/home/user/.obelisk-ea.reg' && echo "[linux-game] EA registry imported" >&2
        rm -f /home/user/.obelisk-ea.reg
    fi
    if [ -d /home/user/.obelisk-ea-license ]; then
        lic="$WINEPREFIX/drive_c/ProgramData/Electronic Arts/EA Services/License"
        mkdir -p "$lic" && cp -f /home/user/.obelisk-ea-license/* "$lic/" 2>/dev/null
        rm -rf /home/user/.obelisk-ea-license
        echo "[linux-game] EA licences copied" >&2
    fi
    if [ -f /home/user/.obelisk-drivec-link ]; then
        link="$WINEPREFIX/drive_c/$(cat /home/user/.obelisk-drivec-link)"
        mkdir -p "$(dirname "$link")"; rm -rf "$link"; ln -s /opt/game "$link"
        rm -f /home/user/.obelisk-drivec-link
        echo "[linux-game] install folder linked into drive_c" >&2
    fi
    cd "$(dirname "$exe")"
    # (linux-steam-start) A Steam game: Valve's own Linux client signs in beside the game and must say the account
    # owns it before the game starts; the game then starts through Proton's steam.exe, which leads to that client.
    if [ -f /home/user/.obelisk-steam ]; then
        app= folder=
        { read -r app; read -r folder; } < /home/user/.obelisk-steam
        rm -f /home/user/.obelisk-steam
        [ -z "$folder" ] || cd "$folder" || exit 4
        steam="$WINEPREFIX/drive_c/Program Files (x86)/Steam"
        mkdir -p "$steam" /home/user/.steam
        cp -u /opt/steam/steamclient.dll /opt/steam/steamclient64.dll "$steam/" || exit 4
        rm -rf /home/user/.steam/sdk64
        ln -s /opt/steam/linux64 /home/user/.steam/sdk64
        export Steam3Master=127.0.0.1:41001 SteamClientService=127.0.0.1:41002
        state=/home/user/.obelisk-steam-status
        /home/user/.obelisk-steam-guest /opt/steam/linux64/steamclient.so "$app" /home/user/.obelisk-steam-auth "$state" "$stop_file" &
        guest=$!
        echo "[linux-game] stage=steam" >&2
        while [ ! -s "$state" ] && kill -0 "$guest" 2>/dev/null && [ ! -e "$stop_file" ]; do sleep 1; done
        rm -f /home/user/.obelisk-steam-auth
        # (linux-steam-pipe) Valve's client can end the program without a word: say so for the app.
        [ -s "$state" ] || [ -e "$stop_file" ] || echo "stopped 35" > "$state"
        if [ "$(cat "$state" 2>/dev/null)" != ready ]; then
            echo "[linux-game] Steam: $(cat "$state" 2>/dev/null || echo "no answer"); the game was not started" >&2
            /opt/wine/bin/wineserver -k
            exit 4
        fi
        export SteamAppId="$app" SteamGameId="$app" SteamOS=1
        set -- "$exe" "$@"
        exe='C:\\windows\\system32\\steam.exe'
    fi
    # (linux-steam-pipe) Only now: this server stays until a Windows program has come and gone. Started before the
    # Steam part, it outlived a refused start, and the engine then never told the app that the session was over.
    /opt/wine/bin/wineserver -p0
    /opt/wine/bin/wine "$exe" "$@" &
    game=$!
    set --
    echo "[linux-game] stage=game" >&2
    status=
    while :; do
        if [ -z "$status" ] && ! kill -0 "$game" 2>/dev/null; then
            wait "$game"; status=$?
            echo "[linux-game] launcher ended, status $status; waiting for the stop request" >&2
        fi
        if [ -e "$stop_file" ]; then /opt/wine/bin/wineserver -k; break; fi
        sleep 15
    done
    exit "${status:-0}"
    """

    /// (linux-engine-183) The installed runtime's own Linux Wine, the one its DLLs were built with, else the bundled
    /// one. As in twentyrru's madeira-linux 0.2.183-eac (User-8753102, GPL-3.0). fileExists, not isExecutableFile:
    /// access(X_OK) fails in the app's data container. env.MADEIRA_LINUX_RUNTIME_WINE = 0: always the bundled Wine.
    private static var runtimeWine: URL? {
        let wine = linuxSupport.appendingPathComponent("runtime/wine", isDirectory: true)
        guard MadeiraConfig.flag("MADEIRA_LINUX_RUNTIME_WINE", fallback: true),
              FileManager.default.fileExists(atPath: wine.appendingPathComponent("bin/wineserver").path) else { return nil }
        return wine
    }

    /// Wine from the runtime when it has one, else from the bundle (the same build as the diagnostic), copied once to
    /// Application Support.
    private static func prepareWine() throws -> URL {
        if let wine = runtimeWine { LogStore.shared.log("[obelisk-linux] Wine: the runtime's own"); return wine }
        LogStore.shared.log("[obelisk-linux] Wine: the bundled one")
        let fm = FileManager.default
        guard let source = Bundle.main.url(forResource: "obelisk-guestfiles", withExtension: nil),
              let version = try? String(contentsOf: source.appendingPathComponent("runtime-id.txt"), encoding: .utf8) else {
            throw Failure.message("The Linux guest runtime is missing from this build.")
        }
        let wine = linuxSupport.appendingPathComponent("wine", isDirectory: true)
        let stamp = linuxSupport.appendingPathComponent("wine.runtime-id")
        if (try? String(contentsOf: stamp, encoding: .utf8)) != version || !fm.fileExists(atPath: wine.path) {
            if fm.fileExists(atPath: wine.path) { try fm.removeItem(at: wine) }
            try fm.createDirectory(at: linuxSupport, withIntermediateDirectories: true)
            try fm.copyItem(at: source.appendingPathComponent("wine"), to: wine)
            if let items = fm.enumerator(at: wine, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]) {
                for case let url as URL in items {
                    let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                    if values.isSymbolicLink != true && values.isDirectory != true { chmod(url.path, 0o755) }
                }
            }
            try version.write(to: stamp, atomically: true, encoding: .utf8)
        }
        return wine
    }

    /// devicectl drops links whose target holds "..": the copy script lists them in .obelisk-liens
    /// (path TAB target); they are made again once per completed copy (as ObeliskHello does).
    private static func applyLinks(in dir: URL, state: URL) throws {
        let fm = FileManager.default
        let stamp = dir.appendingPathComponent(".obelisk-liens.fait")
        let current = (try? String(contentsOf: state, encoding: .utf8)) ?? ""
        if (try? String(contentsOf: stamp, encoding: .utf8)) == current { return }
        guard let list = try? String(contentsOf: dir.appendingPathComponent(".obelisk-liens"), encoding: .utf8) else {
            try current.write(to: stamp, atomically: true, encoding: .utf8); return
        }
        for line in list.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].hasPrefix("/"), !parts[0].split(separator: "/").contains("..") else { continue }
            let path = dir.appendingPathComponent(parts[0])
            var st = stat()
            if lstat(path.path, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFDIR { continue }
                try fm.removeItem(at: path)
            }
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: path.path, withDestinationPath: parts[1])
        }
        try current.write(to: stamp, atomically: true, encoding: .utf8)
    }

    /// The guest side of Neptune (d3d11, dxgi, d3d12) must match the runtime's nptunix and the host
    /// vtest server. A prefix that Obelisk updated on the Mac carries another version's frontends:
    /// on 22 Nov, v26.3.0-26 DLLs against the v26.3.0-25 stack presented 2 images and got 1 "shown"
    /// event back, and Rocket League stopped on its first image. As Obelisk does, the runtime's own
    /// unmodified copies (runtime/windows, copied with the rootfs) are put in the prefix before a launch.
    /// For a game without a prefix yet: the launch script copies these into the new prefix.
    private static func stageNeptuneFrontends(in home: URL) throws {
        let fm = FileManager.default
        let source = linuxSupport.appendingPathComponent("runtime/windows", isDirectory: true)
        let staged = home.appendingPathComponent(".obelisk-neptune", isDirectory: true)
        try? fm.removeItem(at: staged)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        for name in (try? fm.contentsOfDirectory(atPath: source.path)) ?? [] where name.lowercased().hasSuffix(".dll") {
            try fm.copyItem(at: source.appendingPathComponent(name), to: staged.appendingPathComponent(name))
        }
    }

    /// Game details › Reset Linux prefix: the prefix is moved aside (prefix.old-<date>), not deleted,
    /// and the next start makes a new one.
    static func resetPrefix(_ key: String) throws -> String {
        let fm = FileManager.default
        let home = gameHome(key)
        let prefix = home.appendingPathComponent("prefix", isDirectory: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let aside = home.appendingPathComponent("prefix.old-\(stamp)", isDirectory: true)
        if fm.fileExists(atPath: prefix.path) { try fm.moveItem(at: prefix, to: aside) }
        try? fm.removeItem(at: prefixState(key))
        LogStore.shared.log("[obelisk-linux] prefix of \(key) moved aside to \(aside.lastPathComponent)")
        return aside.lastPathComponent
    }

    private static func installNeptuneFrontends(into prefix: URL) throws {
        let fm = FileManager.default
        let source = linuxSupport.appendingPathComponent("runtime/windows", isDirectory: true)
        guard let names = try? fm.contentsOfDirectory(atPath: source.path) else { return }
        let system32 = prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
        for name in names where name.lowercased().hasSuffix(".dll") {
            let from = source.appendingPathComponent(name), to = system32.appendingPathComponent(name)
            if fm.contentsEqual(atPath: from.path, andPath: to.path) { continue }
            if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
            try fm.copyItem(at: from, to: to)
            LogStore.shared.log("[obelisk-linux] Neptune frontend \(name) installed from the runtime")
        }
    }

    /// Writes the guest arguments to a 0600 file created exclusively; the guest script deletes it.
    /// Local test build: the EA files the launch script picks up (see launchScript).
    private static func writeGuestExtras(_ game: ObeliskLinuxGame, home: URL) throws {
        let fm = FileManager.default
        for name in [".obelisk-env", ".obelisk-ea.reg", ".obelisk-ea-license", ".obelisk-drivec-link"] {
            try? fm.removeItem(at: home.appendingPathComponent(name))
        }
        if !game.environment.isEmpty {
            let lines = game.environment.sorted { $0.key < $1.key }.map { name, value in
                "export \(name)='" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }
            try writeArguments(lines, to: home.appendingPathComponent(".obelisk-env"))
        }
        if let registry = game.registry {
            try registry.write(to: home.appendingPathComponent(".obelisk-ea.reg"), atomically: true, encoding: .utf8)
        }
        if let licenses = game.licenseFolder, fm.fileExists(atPath: licenses.path) {
            try fm.copyItem(at: licenses, to: home.appendingPathComponent(".obelisk-ea-license"))
        }
        if let link = game.driveCLink {
            try link.write(to: home.appendingPathComponent(".obelisk-drivec-link"), atomically: true, encoding: .utf8)
        }
    }

    private static func writeArguments(_ arguments: [String], to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        var data = Data(arguments.map { $0.replacingOccurrences(of: "\n", with: " ") + "\n" }.joined().utf8)
        defer { data.resetBytes(in: 0..<data.count) }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.message("The guest arguments file was refused (\(errno)).") }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        fsync(fd); close(fd)
        guard written == data.count else { try? FileManager.default.removeItem(at: url); throw Failure.message("The guest arguments were not fully written.") }
    }

    /// (linux-ram-budget) LKD_RAM_BUDGET_MB is how much of the guest's memory LKD keeps in plain RAM before
    /// it sends new ranges to the swap file (voile-patches/lkd-ram-budget.patch, ADR-0026). The stock 4500 MiB
    /// was tuned on an iPhone with a ~6.6 GB limit; on a 6 GB device (limit ~4.1 GB) the guest can never
    /// reach it, so nothing goes to the swap file before iOS ends Madeira (iPad15,7 on 215:
    /// "iOS memory warning #1: 3278 MB in use, 817 MB left"). This game's own config:
    ///   env.MADEIRA_LINUX_RAM_BUDGET = auto   measured limit minus ADR-0026's costs (1310 before the game,
    ///                                         700 Metal, 500 margin), between 768 and 4500 MiB
    ///   env.MADEIRA_LINUX_RAM_BUDGET = <MiB>  that value (256 or more)
    ///   unset or 0                            stock 4500 (unchanged behaviour)
    static func ramBudgetMiB(for entry: LibraryEntry) -> (mib: Int, note: String) {
        let stock = 4500
        guard let raw = MadeiraConfig.parse((entry.gameConfigText ?? "") + "\n" + GameProfile(windowsPath: entry.windowsPath).text)["env.MADEIRA_LINUX_RAM_BUDGET"]?
                .trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty,
              !["0", "off", "no", "false"].contains(raw) else { return (stock, "stock") }
        if let value = Int(raw), value >= 256 { return (value, "game config \(value) MiB") }
        let footprint = Memory.footprintMB, available = Memory.availableMB
        let limit = footprint + available
        guard footprint > 0, available > 0 else { return (stock, "auto: memory not readable, stock kept") }
        let budget = min(stock, max(768, limit - 1310 - 700 - 500))
        return (budget, "auto: limit \(limit) MB (in use \(footprint) + left \(available)) minus 2510")
    }

    /// (linux-profile-trace) Rocket League on Wine Linux stalls before its first frame on 225 (iPad15,7,
    /// player reports Dec 21: `images/s=0` for 60 s, `tampons_code/s=0`, ~20,000 `défauts/s`, memory flat at
    /// 2144 Mio, no error line). FEXDARWIN_PROFILE=1 is the engine's own profile switch (fexdarwin HitchLog:
    /// any value but "0"); it logs per process CPU, syscalls, JIT time and SMC faults, which says where the
    /// time goes. Trace only: it changes nothing the game does. On by default for Rocket League ("Sugar"),
    /// the game it was written for; off for every other game. This game's own config:
    ///   env.MADEIRA_LINUX_PROFILE_TRACE = 0   off
    ///   env.MADEIRA_LINUX_PROFILE_TRACE = 1   on for this game
    static func profileTrace(for entry: LibraryEntry, key: String) -> (on: Bool, note: String) {
        let config = MadeiraConfig.parse((entry.gameConfigText ?? "") + "\n" + GameProfile(windowsPath: entry.windowsPath).text)
        if let raw = config["env.MADEIRA_LINUX_PROFILE_TRACE"]?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty {
            let on = !["0", "off", "no", "false"].contains(raw)
            return (on, "game config")
        }
        let on = key == "Sugar"
        return (on, on ? "default for Rocket League" : "default off")
    }

    /// (linux-auto-windows) Why a game set to Wine Linux should start on Wine iOS instead, or nil.
    /// App feature, on by default; env.MADEIRA_LINUX_AUTO_WINDOWS = 0 (madeira.cfg or the game's own
    /// config) keeps Wine Linux. Two cases:
    /// 1. The address map is the small one (ends at or below 64 GB: no extended virtual addressing, see
    ///    EntitlementChecker.addressMap). The engine's own notes (fex-ios.patch, OBH_LOOKUP_VM_GB) record
    ///    clone() refusals for lack of address space on a ~63 GB map. A 512 GB map is NOT switched, even
    ///    when the extended-virtual-addressing entitlement reads false (iPad15,7, 221: `address-map=
    ///    [0x104468000,0x8000000000) 512GB increased-memory=1 extended-va=0`).
    /// 2. The game's own config turns anti-cheat off (env.MADEIRA_LINUX_NOEAC = 1): Wine Linux is only
    ///    needed for Easy Anti-Cheat, and Wine iOS starts the game's no-anti-cheat program itself
    ///    (LibraryEntry.epicAntiCheatOffProgram). Wine iOS is the only engine with Rocket League frames on
    ///    record (216, 170 s at 60 fps); Wine Linux has none.
    static func windowsEngineReason(for entry: LibraryEntry) -> (player: String, log: String)? {
        if let small = smallMapReason(for: entry) { return small }
        guard MadeiraConfig.flag("MADEIRA_LINUX_AUTO_WINDOWS", fallback: true) else { return nil }
        let config = MadeiraConfig.parse((entry.gameConfigText ?? "") + "\n" + GameProfile(windowsPath: entry.windowsPath).text)
        func isOn(_ key: String) -> Bool? {
            guard let raw = config[key]?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return nil }
            return !["0", "off", "no", "false"].contains(raw)
        }
        if isOn("env.MADEIRA_LINUX_AUTO_WINDOWS") == false { return nil }
        if isOn("env.MADEIRA_LINUX_NOEAC") == true, let app = entry.epicAppName, LibraryEntry.epicAntiCheatOffProgram[app] != nil {
            return ("Anti-cheat is off for \(entry.title), so it does not need Wine Linux. It now starts on Wine iOS without anti-cheat (offline modes only). You can change it back in the game's details under Engine.",
                    "anti-cheat is off in the game's config (env.MADEIRA_LINUX_NOEAC = 1)")
        }
        return nil
    }

    /// The first of those two cases alone: this device's address map is too small for Wine Linux. nil also when
    /// env.MADEIRA_LINUX_AUTO_WINDOWS = 0 says to start it anyway.
    static func smallMapReason(for entry: LibraryEntry) -> (player: String, log: String)? {
        guard MadeiraConfig.flag("MADEIRA_LINUX_AUTO_WINDOWS", fallback: true) else { return nil }
        var low: UInt64 = 0, high: UInt64 = 0
        guard jit_task_map_range(&low, &high), high > 0, high <= 0x10_0000_0000 else { return nil }
        let config = MadeiraConfig.parse((entry.gameConfigText ?? "") + "\n" + GameProfile(windowsPath: entry.windowsPath).text)
        if let raw = config["env.MADEIRA_LINUX_AUTO_WINDOWS"]?.trimmingCharacters(in: .whitespaces).lowercased(),
           ["0", "off", "no", "false"].contains(raw) { return nil }
        return ("This device gives Madeira the small memory map (\(high >> 30) GB, no extended virtual addressing). Wine Linux needs the larger one, so \(entry.title) now starts on Wine iOS. Anti-cheat (online play) needs Wine Linux. You can change it back in the game's details under Engine.",
                String(format: "address map ends at 0x%llx (%llu GB, the small map)", high, high >> 30))
    }

    /// Settings validated by ObeliskHello's Rocket League runs on iPhone (16 Nov, HANDOFF and ADR-0026 to 0032).
    private static func applyGameEnvironment(ramBudgetMiB: Int = 4500) {
        for (key, value) in [
            ("LKD_SWAP_MIN_MB", "1"), ("LKD_RAM_BUDGET_MB", String(ramBudgetMiB)), ("OBH_RAM_BUDGET_MENU_MB", "0"),
            ("OBH_JIT_PARK_FUTEX", "1"), ("OBH_CONTEXT_CAPS", "4"), ("OBH_GAME_GENERATION", "1"),
            ("OBH_LOOKUP_VM_GB", "4"), ("OBH_FEX_CONFIG", "MULTIBLOCK=1"), ("OBH_MULTIBLOCK_GAME_ONLY", "1"),
            ("OBH_SMC_GAME_NONE", "1"), ("OBH_JIT_PARK_LAZY", "1"), ("OBH_JIT_PARK_NTSYNC", "1"),
            ("LKD_FS_CACHE", "1"), ("FEXDARWIN_ROOT_RO", "1"),
        ] { setenv(key, value, 1) }
        for key in ["OBH_PROFILE", "LKD_FS_STATS", "FEXDARWIN_GUARD_EXCLUDE", "OBH_UNCAPPED", "OBH_NO_ARENA", "OBH_TRACE_SIGNALS"] { unsetenv(key) }
    }

    /// Starts a library game under Wine Linux. Called by ContentView with JIT enabled and before any
    /// Wine iOS session or pool in this app run; the app must restart before another session.
    @MainActor func startGame(_ game: ObeliskLinuxGame, entry: LibraryEntry) {
        let swap = LinuxSwapSettings.selected()
        guard !running, !requiresRestart else { return }
        guard LibraryModel.shared.current == nil, LibraryModel.sessionsThisRun == 0,
              !StikJITHelper.poolTaken, wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            status = "Restart Madeira before starting a Wine Linux game. Wine iOS has already used this app process."
            return
        }
        if let problem = Self.missing(for: game) { status = problem; return }
        guard jit_check_debugged() else { status = "Enable JIT, then start the game again."; return }
        let loaded: Core
        do { loaded = try Core() } catch { status = error.localizedDescription; return }
        guard let dxmt = Bundle.main.privateFrameworksURL?.appendingPathComponent("DXMTNative.framework/DXMTNative"),
              FileManager.default.fileExists(atPath: dxmt.path) else {
            status = "DXMTNative.framework is missing from this build."; return
        }
        core = loaded
        mode = .game
        gameTitle = game.title
        loadingProgress = LinuxLaunchProgress()
        try? loadingLog?.close(); loadingLog = nil
        gameKey = game.key
        activeSwapMiB = swap.mebibytes
        let ramBudget = Self.ramBudgetMiB(for: entry)
        activeRamBudgetMiB = ramBudget.mib
        let ramBudgetMiB = ramBudget.mib
        let profileTrace = Self.profileTrace(for: entry, key: game.key)
        if ramBudget.note != "stock" {
            LogStore.shared.log("[linux-ram-budget] LKD_RAM_BUDGET_MB=\(ramBudget.mib) (\(ramBudget.note)); off: env.MADEIRA_LINUX_RAM_BUDGET = 0")
        }
        desktopSize = CGSize(width: game.width, height: game.height)
        running = true
        output = ""
        requiresRestart = true
        status = "Preparing \(game.title) under Wine Linux…"
        let socketDirectory: String
        do {
            guard loaded.hostMode() == 0 else { throw Failure.message("The Linux input server was already initialized. Restart Madeira.") }
            installSessionInput(loaded)
            LibraryModel.shared.begin(entry)
            markLoading(.preparing)
            GamepadInput.shared.beginPadSession()
            GamepadInput.shared.reserveSessionSlot(touchControls: TouchControlsModel.shared.offersControllerInput)
            socketDirectory = try Self.prepareSocketDirectory()
            var rc = socketDirectory.withCString { loaded.displayStart($0, Int32(game.width), Int32(game.height)) }
            guard rc == 0 else { throw Failure.message("The Linux window server failed to start (\(rc)).") }
            loaded.metalCountersInstall()
            rc = socketDirectory.withCString { dir in dxmt.path.withCString { loaded.renderStart(dir, $0) } }
            guard rc == 0 else { throw Failure.message("The Linux renderer failed to start (\(rc)).") }
            rc = socketDirectory.withCString { loaded.inputStart($0) }
            guard rc == 0 else { throw Failure.message("The Linux controller server failed to start (\(rc)).") }
        } catch {
            running = false
            status = error.localizedDescription + " Restart Madeira."
            endSessionInput()
            LibraryModel.shared.launchFailed(status)
            writeResult(exitCode: nil, verified: false)
            return
        }
        UIApplication.shared.isIdleTimerDisabled = true
        showDesktop = false
        var arguments = game.arguments
        DispatchQueue.global(qos: .userInitiated).async {
            defer { for i in arguments.indices { arguments[i] = "" } }
            do {
                let fm = FileManager.default
                let home = Self.gameHome(game.key)
                try Self.applyLinks(in: Self.runtimeRoot, state: Self.runtimeState)
                DispatchQueue.main.async { self.markLoading(.runtime) }
                try fm.createDirectory(at: home, withIntermediateDirectories: true)
                if fm.fileExists(atPath: home.appendingPathComponent("prefix/system.reg").path) {
                    try Self.applyLinks(in: home.appendingPathComponent("prefix"), state: Self.prefixState(game.key))
                    try Self.installNeptuneFrontends(into: home.appendingPathComponent("prefix"))
                } else {
                    try Self.stageNeptuneFrontends(in: home)
                    LogStore.shared.log("[obelisk-linux] no Linux prefix for \(game.key) yet: Wine makes one on this start")
                }
                let wine = try Self.prepareWine()
                DispatchQueue.main.async { self.markLoading(.prefix) }
                let script = home.appendingPathComponent(".obelisk-launch")
                try? fm.removeItem(at: script)
                try Self.launchScript.write(to: script, atomically: true, encoding: .utf8)
                chmod(script.path, 0o755)
                try? fm.removeItem(at: home.appendingPathComponent(".obelisk-stop"))
                try Self.writeArguments(arguments, to: home.appendingPathComponent(".obelisk-args"))
                try Self.writeGuestExtras(game, home: home)
                if let steam = game.steam { try Self.stageSteam(steam, home: home) } else { Self.removeSteamHandoff(home) }
                let logs = LibraryModel.documents.appendingPathComponent("logs", isDirectory: true)
                try fm.createDirectory(at: logs, withIntermediateDirectories: true)
                let log = logs.appendingPathComponent("obelisk-linux-game-\(UUID().uuidString).log")
                DispatchQueue.main.async {
                    self.logURL = log
                    self.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
                        loaded.setThermal(Int32(ProcessInfo.processInfo.thermalState.rawValue))
                        self.refreshOutput()
                    }
                }
                for path in [wine.path, home.path, game.folder.path, socketDirectory] where path.contains(";") || path.contains("=") {
                    throw Failure.message("A Linux mount path contains a separator: \(path)")
                }
                // (linux-steam-start) /opt/steam only for a Steam game. /opt/obelisk is not mounted: it is for a client outside the guest.
                let steamBind = game.steam == nil ? "" : ";/opt/steam=\(Self.steamParts.path):ro"
                setenv("FEXDARWIN_BIND", "/opt/wine=\(wine.path):ro;/home/user=\(home.path);/opt/game=\(game.folder.path):ro;/run/obelisk=\(socketDirectory)" + steamBind, 1)
                Self.applyGameEnvironment(ramBudgetMiB: ramBudgetMiB)
                setenv("FEXDARWIN_TRACE", "0", 1)
                // (linux-profile-trace) the engine's own per-process profile (CPU, syscalls, JIT, SMC faults),
                // written to the Wine Linux game log that Get Help reports carry (help-linux-log).
                if profileTrace.on { setenv("FEXDARWIN_PROFILE", "1", 1) } else { unsetenv("FEXDARWIN_PROFILE") }
                LogStore.shared.log("[linux-profile-trace] FEXDARWIN_PROFILE=\(profileTrace.on ? 1 : 0) (\(profileTrace.note)); off: env.MADEIRA_LINUX_PROFILE_TRACE = 0")

                StikJITHelper.contiguousOnly = true

                guard let pool = StikJITHelper.allocatePool(poolSize: game.arenaMB << 20) else {
                    throw Failure.message(StikJITHelper.poolFailure ?? "Linux JIT pool allocation failed.")
                }
                guard StikJITHelper.poolHole == nil, StikJITHelper.poolHole2 == nil else {
                    throw Failure.message("Wine Linux needs a contiguous JIT pool. Restart with split-pool options disabled.")
                }
                guard UInt(bitPattern: pool.rx) < 0x10_0000_0000 else {
                    throw Failure.message(String(format: "The JIT pool landed at 0x%lx, above 64 GiB, where JIT code does not run. Restart Madeira.", UInt(bitPattern: pool.rx)))
                }
                var details = [CChar](repeating: 0, count: 1024)
                if let error = loaded.arena(pool.rx, pool.size, &details, details.count) {
                    throw Failure.message(String(cString: error) + ": " + String(cString: details))
                }
                DispatchQueue.main.async { self.markLoading(.arena) }
                StikJITHelper.detachDebugger()
                guard loaded.probe(pool.rx, pool.rw) == 42 else { throw Failure.message("The Linux JIT probe did not return 42.") }
                // 16 Nov: 192 MiB per code buffer; 384 MiB no longer fitted in a fragmented arena.
                loaded.setCodeCacheMax(192 << 20)
                loaded.setExitCleanup { ObeliskLinuxSession.removeGameArguments() }
                "launch".withCString { loaded.setStage($0) }
                // 28 Nov: donated memory (MadeiraMemoryHost) as the swap tier's first stage; with
                // swap Off it is the only one. Pages it cannot cover go to the file or stay in RAM.
                let donorMiB = LinuxDonorSettings.selected().mebibytes
                var donorBytes: UInt64 = 0
                if donorMiB > 0 {
                    var base: UInt64 = 0
                    donorBytes = ObeliskLinuxDonorStart(donorMiB, &base)
                    if donorBytes > 0 { setenv("LKD_SWAP_DONOR", String(format: "%llx:%llx", base, donorBytes), 1) }
                    else { unsetenv("LKD_SWAP_DONOR") }
                    LogStore.shared.log("[obelisk-linux] donor pool: \(donorBytes >> 20) of \(donorMiB) MiB donated")
                } else {
                    unsetenv("LKD_SWAP_DONOR")
                }
                LogStore.shared.log("[obelisk-linux] game=\(game.key) arena=\(game.arenaMB)MB swap=\(swap.mebibytes)MiB donor=\(donorBytes >> 20)MiB ram_budget=\(ramBudgetMiB)MiB starting")
                let argv = ["/bin/sh", "/home/user/.obelisk-launch", "/opt/game/" + game.program]
                let strings = argv.map { strdup($0)! }
                defer { strings.forEach { free($0) } }
                var cArgs: [UnsafePointer<CChar>?] = strings.map { UnsafePointer($0) }
                cArgs.append(nil)
                let result = Self.runtimeRoot.path.withCString { root in
                    log.path.withCString { logPath in
                        cArgs.withUnsafeBufferPointer { buffer in
                            loaded.run(root, logPath, buffer.baseAddress, Int32(swap.mebibytes), { _, status in
                                DispatchQueue.main.async { ObeliskLinuxSession.shared.finished(status) }
                            }, nil)
                        }
                    }
                }
                guard result == 0 else { throw Failure.message("The Linux engine refused to start (\(result)).") }
            } catch {
                Self.removeGameArguments()
                DispatchQueue.main.async {
                    self.running = false
                    self.showDesktop = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.timer?.invalidate(); self.timer = nil
                    self.status = error.localizedDescription + " Restart Madeira before another session."
                    self.endSessionInput()
                    LibraryModel.shared.launchFailed(self.status)
                    self.writeResult(exitCode: nil, verified: false)
                    if game.steam != nil { SteamOwnedLibrary.shared.dockEnded() }   // (linux-steam-start)
                }
            }
        }
    }

    /// Asks the guest script to stop Wine. If the game has not exited 20 s later, the app exits.
    func requestGameStop() {
        guard mode == .game, running, let key = currentGameKey else { return }
        FileManager.default.createFile(atPath: Self.gameHome(key).appendingPathComponent(".obelisk-stop").path, contents: nil)
        status = "Stopping \(gameTitle)…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            guard self.running else { return }
            Self.removeGameArguments()
            LogStore.shared.log("[obelisk-linux] the game did not exit 20 s after the stop request: exiting Madeira")
            exit(0)
        }
    }

    private var currentGameKey: String? { gameKey }

    /// Deletes the files made for one start that the guest did not take: on every end of a session and once when the app
    /// opens (MadeiraApp). env.MADEIRA_LINUX_START_TIDY = 0: the arguments and the Steam file only, at the end of a session.
    static let startFiles = [".obelisk-args", ".obelisk-steam-auth", ".obelisk-steam", ".obelisk-env", ".obelisk-ea.reg", ".obelisk-ea-license"]
    static func removeGameArguments() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: linuxSupport.appendingPathComponent("games").path) else { return }
        let files = MadeiraConfig.flag("MADEIRA_LINUX_START_TIDY") ? startFiles : Array(startFiles.prefix(2))
        for name in names {
            for file in files {
                let path = gameHome(name).appendingPathComponent(file).path
                // unlink takes a file or a link; only the licence folder is left for removeItem.
                if unlink(path) != 0, errno != ENOENT { try? FileManager.default.removeItem(atPath: path) }
            }
        }
    }

    @MainActor fileprivate func gameFinished() {
        endSessionInput()
        LibraryModel.shared.finishLinuxSession()
        UIApplication.shared.isIdleTimerDisabled = false
        Self.removeGameArguments()
        // (linux-steam-start) why Steam stopped the start, in words; the app's own Steam connection may come back.
        if let key = currentGameKey, key.hasPrefix("steam-") {
            let state = (try? String(contentsOf: Self.gameHome(key).appendingPathComponent(".obelisk-steam-status"), encoding: .utf8)) ?? ""
            LogStore.shared.log("[linux-steam] ended, Steam said: \(state.isEmpty ? "nothing" : state.trimmingCharacters(in: .newlines))")
            if let words = ObeliskLinuxSteam.problem(state, title: gameTitle) { LibraryModel.shared.error = words }
            SteamOwnedLibrary.shared.dockEnded()
        }
    }
}

/// Settings › Runtimes › Wine Linux › Download: Voile from Zagrios's GitHub release (LinuxRuntimeInstaller.swift).
@MainActor final class LinuxRuntimeModel: ObservableObject {
    static let shared = LinuxRuntimeModel()

    enum Phase: Equatable {
        case idle
        case checking
        case downloading(Double)
        case installing(Double)
    }

    @Published private(set) var phase: Phase = .idle
    @Published var error: String?
    @Published private(set) var release = LinuxRuntimeRelease.pinned
    /// Bumped when a runtime was installed, so the settings page reads its state again.
    @Published private(set) var generation = 0
    private var observation: NSKeyValueObservation?
    var busy: Bool { phase != .idle }

    private func log(_ line: String) { LogStore.shared.log("[linux-runtime] " + line) }

    var status: String? {
        switch phase {
        case .idle: return nil
        case .checking: return "Looking for the runtime release…"
        case .downloading(let f):
            let total = Double(release.size) / 1_000_000
            return "Downloading… \(Int((f * total).rounded())) of \(Int(total.rounded())) MB"
        case .installing(let f): return "Installing… \(Int((f * 100).rounded()))%"
        }
    }

    /// runtime/linux-runtime.json in Madeira's repository, else the pin.
    private func refreshRelease() async {
        do {
            var request = URLRequest(url: LinuxRuntimeRelease.feed)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 15
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LinuxRuntimeError.message("no feed") }
            let found = try JSONDecoder().decode(LinuxRuntimeRelease.self, from: data)
            guard found.sha256.count == 64, found.url.scheme == "https" else { throw LinuxRuntimeError.message("bad feed") }
            release = found
        } catch {
            release = .pinned
            log("feed unavailable (\(error.localizedDescription)): using the pinned \(LinuxRuntimeRelease.pinned.version)")
        }
    }

    private func prepareFolder(needing bytes: Int64) throws -> URL {
        let support = ObeliskLinuxSession.linuxSupport
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var url = support; try url.setResourceValues(values)
        let free = try support.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
        guard free > bytes else {
            throw LinuxRuntimeError.message(String(format: "The Linux runtime needs %.1f GB of free space while it installs (about 1.9 GB once installed).", Double(bytes) / 1e9))
        }
        return support
    }

    func download() {
        guard !busy else { return }
        error = nil
        phase = .checking
        Task {
            await refreshRelease()
            let release = self.release
            let support: URL
            do { support = try prepareFolder(needing: release.size + 2_600_000_000) }
            catch { fail(error); return }
            log("download \(release.version) \(release.url.absoluteString)")
            phase = .downloading(0)
            let archive = support.appendingPathComponent("runtime-download.tar.xz")
            let task = URLSession.shared.downloadTask(with: release.url) { temp, response, failure in
                var moved: Error? = failure
                if failure == nil, let temp {
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        moved = LinuxRuntimeError.message("GitHub answered \(http.statusCode).")
                    } else {
                        try? FileManager.default.removeItem(at: archive)
                        do { try FileManager.default.moveItem(at: temp, to: archive) } catch { moved = error }
                    }
                }
                let outcome = moved
                Task { @MainActor in
                    let model = LinuxRuntimeModel.shared
                    model.observation = nil
                    if let outcome { model.fail(outcome); try? FileManager.default.removeItem(at: archive); return }
                    model.install(archive: archive, accepted: [release], removeAfter: true, scoped: false)
                }
            }
            observation = task.progress.observe(\.fractionCompleted) { progress, _ in
                let f = progress.fractionCompleted
                Task { @MainActor in
                    let model = LinuxRuntimeModel.shared
                    if case .downloading = model.phase { model.phase = .downloading(f) }
                }
            }
            task.resume()
        }
    }

    /// A voile-<version>.tar.xz the player downloaded from the release page (Files).
    func install(file: URL) {
        guard !busy else { return }
        error = nil
        phase = .checking
        Task {
            await refreshRelease()
            do { _ = try prepareFolder(needing: 2_600_000_000) } catch { fail(error); return }
            var accepted = [release]
            if release != .pinned { accepted.append(.pinned) }
            install(archive: file, accepted: accepted, removeAfter: false, scoped: file.startAccessingSecurityScopedResource())
        }
    }

    private func install(archive: URL, accepted: [LinuxRuntimeRelease], removeAfter: Bool, scoped: Bool) {
        phase = .installing(0)
        let support = ObeliskLinuxSession.linuxSupport
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let staging = support.appendingPathComponent("runtime.partial", isDirectory: true)
            let runtime = support.appendingPathComponent("runtime", isDirectory: true)
            defer {
                if scoped { archive.stopAccessingSecurityScopedResource() }
                if removeAfter { try? fm.removeItem(at: archive) }
            }
            do {
                let digest = try LinuxRuntimeInstaller.sha256(of: archive)
                guard let release = accepted.first(where: { $0.sha256 == digest }) else {
                    let names = accepted.map(\.version).joined(separator: " or ")
                    throw LinuxRuntimeError.message("This file is not Voile \(names). Download voile-\(accepted[0].version).tar.xz from the release page.")
                }
                try? fm.removeItem(at: staging)
                let size = Double(max((try? fm.attributesOfItem(atPath: archive.path)[.size] as? Int64) ?? release.size, 1))
                var last = -1
                let result = try LinuxRuntimeInstaller.unpack(tarXZ: archive, into: staging) { read in
                    let percent = min(99, Int(Double(read) * 100 / size))
                    guard percent != last else { return }
                    last = percent
                    Task { @MainActor in LinuxRuntimeModel.shared.phase = .installing(Double(percent) / 100) }
                }
                if fm.fileExists(atPath: runtime.path) { try fm.removeItem(at: runtime) }
                try fm.moveItem(at: staging, to: runtime)
                let stamp = ISO8601DateFormatter().string(from: Date())
                try "complète \(stamp) \(release.version) \(result.files) fichiers \(result.links) liens (téléchargé)\n"
                    .write(to: runtime.appendingPathComponent("root.etat"), atomically: true, encoding: .utf8)
                await MainActor.run { LinuxRuntimeModel.shared.installed(release, result) }
            } catch {
                try? fm.removeItem(at: staging)
                await MainActor.run { LinuxRuntimeModel.shared.fail(error) }
            }
        }
    }

    private func installed(_ release: LinuxRuntimeRelease, _ result: LinuxRuntimeInstaller.Result) {
        phase = .idle
        generation += 1
        log("installed \(release.version) files=\(result.files) links=\(result.links)")
    }

    private func fail(_ failure: Error) {
        phase = .idle
        error = (failure as? LocalizedError)?.errorDescription ?? failure.localizedDescription
        log("failed: \(error ?? "")")
    }
}

/// Settings › Runtimes › Wine Linux, presented like Madeira's other runtimes: what is installed,
/// install, remove. The diagnostics (wine --version, Notepad) moved under their own page.
struct ObeliskLinuxSettingsSection: View {
    @ObservedObject private var session = ObeliskLinuxSession.shared
    @ObservedObject private var runtime = LinuxRuntimeModel.shared
    @State private var importing = false
    @State private var installed = ObeliskLinuxSession.complete(ObeliskLinuxSession.runtimeState)
    @State private var confirmRemove = false
    @State private var removeError: String?
    @AppStorage(LinuxSwapSettings.key) private var swapGiB = LinuxSwapPolicy.defaultGiB
    @AppStorage(LinuxDonorSettings.key) private var donorGiB = 0
    @State private var freeStorage: Int64?

    /// The runtime's version (runtime.json copied with the rootfs) and copy date (state file).
    private var statusText: String {
        guard installed else { return "Not installed" }
        let base = ObeliskLinuxSession.linuxSupport.appendingPathComponent("runtime")
        let version = (try? Data(contentsOf: base.appendingPathComponent("runtime.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { $0["version"] as? String }
        return "Installed" + (version.map { " (\($0))" } ?? "")
    }

    var body: some View {
        Section {
            LabeledContent("Linux runtime", value: statusText)
            Picker("Swap", selection: $swapGiB) {
                ForEach(LinuxSwapPolicy.choices, id: \.self) { size in
                    Text(size == 0 ? "Off" : "\(size) GiB").tag(size)
                }
            }.disabled(session.running || session.requiresRestart)
            Text(swapStorageText).font(.caption).foregroundStyle(.secondary)
            Text("The swap file is sparse but can grow up to the selected size. Off may increase memory pressure; compare device results before choosing it for a game.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Donated memory", selection: $donorGiB) {
                ForEach(LinuxDonorSettings.choices, id: \.self) { size in
                    Text(size == 0 ? "Off" : "\(size) GiB").tag(size)
                }
            }.disabled(session.running || session.requiresRestart)
            Text("Memory a Madeira extension gives the game before the swap file, at RAM speed and outside the app's memory limit (Madeira's donor pool). It uses the phone's free RAM: for 12 GB iPhones. With Swap Off it replaces the swap file; what it cannot cover stays in RAM.")
                .font(.caption).foregroundStyle(.secondary)
            if let removeError { Text(removeError).font(.caption).foregroundStyle(.red) }
            if let text = runtime.status { Text(text).font(.caption) }
            if case .downloading(let f) = runtime.phase { ProgressView(value: f) }
            if case .installing(let f) = runtime.phase { ProgressView(value: f) }
            if let error = runtime.error { Text(error).font(.caption).foregroundStyle(.red) }
            if !session.running && !session.requiresRestart && !runtime.busy {
                Button { runtime.download() } label: {
                    Label(installed ? "Download again" : "Download and install", systemImage: "arrow.down.circle")
                }
                Button { importing = true } label: { Label("Install from a file…", systemImage: "folder") }
                    .presents(PresentOnce.on) { importer($0) }
                Link(destination: runtime.release.page) {
                    Label("Voile \(runtime.release.version) on GitHub", systemImage: "arrow.up.right.square")
                }
                Text("The runtime is Voile \(runtime.release.version) by Zagrios, the one Obelisk uses on macOS: Madeira downloads it from its GitHub release (about 506 MB, about 1.9 GB once installed). You can also download voile-\(runtime.release.version).tar.xz from that page yourself and pick it with Install from a file.")
                    .font(.caption).foregroundStyle(.secondary)
                if installed {
                    Button("Remove the runtime", role: .destructive) { confirmRemove = true }
                        .storeAsk(confirmRemove) { confirmRemove = false }
                }
            }
            NavigationLink("Diagnostics") { ObeliskLinuxDiagnosticsView() }
        } header: {
            Text("Wine Linux · Experimental")
        } footer: {
            Text("Wine Linux runs a game in a Linux environment (Obelisk's engine: LKD, FEX and Linux Wine), with its anti-cheat, from its own Linux prefix. Choose it per game: open the game's page, then Advanced › Launch › Engine. Automatic picks the engine for you. Games Wine Linux can't start say why there. Madeira has to restart before switching engines.")
        }
        .presents(!PresentOnce.on) { importer($0) }
        .onChange(of: runtime.generation) { _, _ in
            installed = ObeliskLinuxSession.complete(ObeliskLinuxSession.runtimeState)
        }
        .confirmationDialog("Remove the Linux runtime?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { remove() }
        } message: {
            Text("Games set to Wine Linux cannot start until it is installed again. Each game's Linux prefix (its settings and saves) is kept.")
        }
        .onAppear {
            installed = ObeliskLinuxSession.complete(ObeliskLinuxSession.runtimeState)
            swapGiB = LinuxSwapPolicy(swapGiB).gibibytes
            freeStorage = LinuxSwapSettings.freeBytes(at: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
        }
        .onChange(of: swapGiB) { _, _ in
            freeStorage = LinuxSwapSettings.freeBytes(at: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
        }
    }

    /// The Files picker of "Install from a file…", on that row (PresentOnce).
    private func importer(_ row: some View) -> some View {
        row.fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { runtime.install(file: url) }
        }
    }

    private var swapStorageText: String {
        let free = freeStorage.map { String(format: "%.1f GiB free", Double($0) / 1_073_741_824) } ?? "Free storage unavailable"
        let policy = LinuxSwapPolicy(swapGiB)
        return free + (policy.gibibytes == 0 ? " · no swap file" : " · at least \(policy.gibibytes + 4) GiB required")
    }

    private func remove() {
        let fm = FileManager.default
        do {
            for name in ["runtime", "wine", "wine.runtime-id"] {
                let url = ObeliskLinuxSession.linuxSupport.appendingPathComponent(name)
                if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            }
            removeError = nil
        } catch { removeError = error.localizedDescription }
        installed = ObeliskLinuxSession.complete(ObeliskLinuxSession.runtimeState)
    }
}

/// The 21 Nov probes: wine --version and cmd, then Notepad through WSD.
struct ObeliskLinuxDiagnosticsView: View {
    @ObservedObject private var session = ObeliskLinuxSession.shared
    var body: some View {
        Form {
            Section {
                Button("Test Wine Linux") { session.start() }
                    .disabled(session.running || session.requiresRestart)
                Button("Notepad · Wine Linux") { session.start(mode: .notepad) }
                    .disabled(session.running || session.requiresRestart)
                if session.mode != .diagnostic && session.requiresRestart {
                    Button("Show Linux desktop") { session.showDesktop = true }
                }
                if session.running { ProgressView() }
                Text(session.status).font(.footnote)
                if !session.output.isEmpty {
                    NavigationLink("Linux test output") {
                        ScrollView { Text(session.output).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
                            .navigationTitle("Wine Linux output")
                    }
                }
            } footer: {
                Text("Each test uses the small runtime bundled with this build and a separate Linux prefix. Madeira has to restart after a test.")
            }
        }
        .navigationTitle("Wine Linux diagnostics")
        .fullScreenCover(isPresented: Binding(get: { session.showDesktop && session.mode == .notepad },
                                              set: { session.showDesktop = $0 })) { ObeliskLinuxDesktopView() }
    }
}

/// Game details › Reset Linux prefix: moves the game's Linux prefix aside; the next start makes a new one.
struct LinuxPrefixResetRow: View {
    let key: String
    @ObservedObject private var session = ObeliskLinuxSession.shared
    @State private var confirm = false
    @State private var note: String?

    var body: some View {
        Group {
            Button("Reset Linux prefix", role: .destructive) { confirm = true }
                .storeAsk(confirm) { confirm = false }
                .disabled(session.running || !FileManager.default.fileExists(atPath: ObeliskLinuxSession.gameHome(key).appendingPathComponent("prefix").path))
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .confirmationDialog("Reset the Linux prefix?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Reset", role: .destructive) {
                do { note = "Moved aside as \(try ObeliskLinuxSession.resetPrefix(key)). The next start makes a new prefix." }
                catch { note = error.localizedDescription }
            }
        } message: {
            Text("The current prefix (Windows settings and saves kept in it) is moved aside, not deleted. The next start under Wine Linux makes a new one.")
        }
    }
}

// MARK: - (engine-choice) The Engine choice on every game's page

extension LibraryEntry {
    /// Steam games Wine Linux can start, by App ID (ContentView.startWineLinuxSteamEntry). Empty with
    /// env.MADEIRA_LINUX_STEAM = 0.
    static let wineLinuxSteamApps: Set<Int> = ObeliskLinuxSteam.enabled ? Set(ObeliskLinuxSteam.games.keys) : []

    static func engineName(_ engine: String) -> String { GameEngines.name(engine) ?? (engine == "linux" ? "Wine Linux" : "Wine iOS") }   // (engine-switch)

    /// The engine Automatic starts this game on, on this device and with this game's config.
    var automaticEngine: String {
        defaultEngine == "linux" && ObeliskLinuxSession.windowsEngineReason(for: self) != nil ? "ios" : defaultEngine
    }
    /// The engine the player chose, or nil (Automatic, or Madeira moved the game itself).
    var pickedEngine: String? { engineBy == "madeira" ? nil : engine }
    /// The picker's value: "auto", "ios" or "linux".
    mutating func pickEngine(_ choice: String) {
        engine = choice == "auto" ? nil : choice
        engineBy = choice == "auto" ? nil : "player"
    }

    /// Why Wine Linux cannot start this game, or nil. The Engine rows show it instead of a choice that would do nothing.
    @MainActor var wineLinuxBlocked: String? {
        if xboxNeedsWineIOS { return L("Xbox games start only on Wine iOS, where Madeira gets their licence from Xbox.") }
        if let appID = steamAppID, !Self.wineLinuxSteamApps.contains(appID) {
            return L("Steam games start through Madeira Dock, which runs only on Wine iOS, so Wine Linux can't start this game yet.")
        }
        if let app = epicAppName {
            guard let record = EpicLibrary.shared.installed[app] else { return L("Install the game first to choose its engine.") }
            if record.requiresOwnershipToken { return L("Epic asks this game for an ownership check that Wine Linux can't pass on yet.") }
        }
        if let offer = eaOfferID, EALibrary.shared.installed[offer] == nil { return L("Install the game first to choose its engine.") }
        // The bundled Linux Wine has x86_64-windows only (no i386-windows), so a 32-bit program cannot load.
        if bits == 32 { return L("This is a 32-bit game. Wine Linux in this Madeira runs 64-bit games only.") }
        if steamAppID == nil, epicAppName == nil, eaOfferID == nil, wineLinuxCustomFolderAndProgram == nil {
            return L("Wine Linux needs the game in a folder of its own, not directly on C:.")
        }
        if ObeliskLinuxSession.smallMapReason(for: self) != nil {
            return L("This device gives Madeira too little address space for Wine Linux.")
        }
        return nil
    }
    /// The Linux prefix this game uses (ContentView's start functions).
    var wineLinuxPrefixKey: String {
        if let app = epicAppName { return app }
        if let offer = eaOfferID { return "ea-" + EALibrary.safeName(offer) }
        if let appID = steamAppID { return "steam-\(appID)" }
        return wineLinuxCustomKey
    }

    /// "Wine Linux, picked by the player. Automatic uses Wine iOS for this game. Easy Anti-Cheat files: no."
    /// The words are read by Get Help's rules engine-picked-*: keep them in step (fixbook/log-rules.json).
    /// `scan`: look for the anti-cheat files (only when the pick is not Automatic's engine).
    func engineWords(scan: Bool) -> String {
        let ran = runsOnWineLinux ? "linux" : "ios", auto = automaticEngine
        let who: String
        if engine == nil { who = "chosen by Automatic" }
        else if engineBy == "madeira" { who = "chosen by Madeira for this device or config" }
        else if engineBy == "player" || engine == "linux" { who = "picked by the player" }
        else { who = "kept from an older Madeira" }
        var words = "\(Self.engineName(ran)), \(who). Automatic uses \(Self.engineName(auto)) for this game."
        if scan, ran != auto { words += " Easy Anti-Cheat files: \(hasEasyAntiCheatFiles ? "yes" : "no")." }
        return words
    }
}

/// Game page › Advanced › Launch › Engine (and the Epic and EA pages): Automatic or one engine for this game,
/// or, where Wine Linux cannot start the game, the engine it uses and why there is no choice.
struct EngineChoiceRows: View {
    @Binding var entry: LibraryEntry
    let padID: String
    @State private var antiCheat = false

    private var choice: Binding<String> {
        Binding(get: { entry.shownEngineChoice }, set: { new in   // (engine-switch) a stored engine this build lacks shows as Automatic
            guard new != entry.shownEngineChoice else { return }
            entry.pickEngine(new)
            LogStore.shared.log("[engine-choice] \(entry.title): set to \(new == "auto" ? "Automatic" : LibraryEntry.engineName(new)); Automatic uses \(LibraryEntry.engineName(entry.automaticEngine))")
        })
    }

    var body: some View {
        let auto = GameEngines.automatic?.info.id ?? entry.automaticEngine
        let automatic = L("Automatic") + " (" + LibraryEntry.engineName(auto) + ")"
        // (engine-switch) the engines that registered themselves; none in a build without one, and then
        // every row below is as it was.
        let extras = GameEngines.all.map(\.info)
        let linux = ObeliskLinuxSession.bundledInThisBuild
        let linuxWhy = linux ? entry.wineLinuxBlocked : nil
        // Wine Linux is offered where it can start the game (or is already this game's pick).
        let linuxOffered = linux && (linuxWhy == nil || entry.pickedEngine == "linux")
        if extras.isEmpty, let why = linuxWhy, entry.pickedEngine != "linux" {
            LabeledContent("Engine") { Text(verbatim: LibraryEntry.engineName(entry.effectiveEngine == "linux" ? auto : entry.effectiveEngine)) }
            note(why)
        } else {
            Picker("Engine", selection: choice) {
                Text(verbatim: automatic).tag("auto")
                if GameEngines.wineIOSInThisBuild { Text(verbatim: "Wine iOS").tag("ios") }
                if linuxOffered { Text(verbatim: "Wine Linux").tag("linux") }
                ForEach(extras, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
            }
            .padPicker(padID, choice, ["auto"] + (GameEngines.wineIOSInThisBuild ? ["ios"] : []) + (linuxOffered ? ["linux"] : []) + extras.map(\.id))
            .onAppear { antiCheat = entry.hasEasyAntiCheatFiles }
            if let outside = entry.outsideEngine {
                // (engine-switch) this game starts on a registered engine: its own notes, none of Wine Linux's.
                if let why = OutsideEngineSession.blocked(entry, engine: outside) { note(why) }
                if !outside.info.note.isEmpty { note(outside.info.note) }
                if !outside.info.needsJIT { note(L("This engine does not need JIT.")) }
                if outside.info.ownPrefix { note(L("The game gets its own Windows folders on this engine, so settings and saves from another engine are not there.")) }
                if outside.info.restartToSwitch { note(L("Madeira has to restart before switching engines.")) }
            } else if !linux {
                note(L("Madeira picks the engine that suits this game. Choose one yourself only to try something."))
            } else if let why = linuxWhy {
                note(why)
            } else if entry.pickedEngine == nil {
                note(L("Madeira picks the engine that suits this game. Choose one yourself only to try something."))
            } else if entry.pickedEngine == "linux", auto == "ios" {
                note(antiCheat
                     ? L("Your own pick. This game has Easy Anti-Cheat, which only Wine Linux can run, but Wine Linux is experimental and the game may still not start.")
                     : L("Not recommended for this game. This is your own pick: if the game doesn't start, set Engine back to Automatic."))
            } else if entry.pickedEngine != auto {
                note(L("This is your own pick. Automatic uses the other engine for this game."))
            }
            if entry.pickedEngine == nil, auto == "ios", antiCheat {
                note(L("Easy Anti-Cheat files were found in this game's folder. Only Wine Linux can run them; it is experimental."))
            }
            if entry.runsOnWineLinux, entry.outsideEngine == nil {
                note(L("Wine Linux is made for 64-bit DirectX 11 and 12 games. The game gets its own Linux prefix, so settings and saves from Wine iOS are not there. Start options are not used."))
                LinuxPrefixResetRow(key: entry.wineLinuxPrefixKey)
            }
            if entry.outsideEngine == nil, linux { note(L("Madeira has to restart before switching engines.")) }
        }
    }
    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(.caption).foregroundStyle(.secondary)
    }
}
