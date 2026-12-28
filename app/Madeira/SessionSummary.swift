// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import UIKit

/// (session-summary) One plain line that says how a session ran: frame rate (median, low, share of slow seconds),
/// hitches, memory peak and heat. Step 0 of the auto-tune plan (plans/auto-tune-plan-2026-11-20.md): auto-tune can
/// only suggest a fix for "it played, but badly" once the log says how it played. Our own design.
///
/// Once a second, on the main thread while a game session is up, it reads the frame counter the FPS overlay reads
/// (madeira_shown_frame_count: presented frames without hidden desktop windows), the worst frame interval of that
/// second (madeira_frame_times_us), the memory iOS judges the app on (phys_footprint) and the thermal state. A second
/// with no frame is not counted as slow: under 10 s after the last frame it is a "freeze" second (the game stopped
/// presenting mid-play), later it is "still" (loading, a menu that does not present). Time Madeira is not the active app
/// is counted apart ("away"), and so is a stretch the timer did not run for more than 3 s (a blocked main thread, the app
/// suspended: "unsampled"); neither is ever folded into a frame rate. Frame times come from the layer that presented
/// last (the game's own window in practice). With the frame-time ring off (env.MADEIRA_FRAME_TIMES = 0) the line says
/// "hitches n/a" and no-frame seconds count as still.
/// Every 60 s one `[session-summary] so far` line goes to the log, so a session iOS ends still
/// leaves its numbers in madeira-log.prev.txt; the session's end writes the final line.
///
/// Logs only: nothing on screen, nothing changes in the game. env.MADEIRA_SESSION_SUMMARY = 0 turns it off.
///
/// (summary-speed, rev 1, Dec 22 2026) What the line could not say: why a session was slow. Added, at the END of the
/// line so nothing that reads the older fields changes: how busy the GPU was (median, and the share of moving seconds
/// at 90% or more: a game that sits there is held by the GPU, one that does not is held by the CPU side or a cap),
/// and the seconds spent with iOS Low Power Mode or Madeira's Eco mode on (both move game threads to the slow cores).
/// GPU busy comes from the meter the overlay's GPU field uses (gpu-meter-vk: DXMT, Direct3D 12, MoltenVK and
/// KosmicKrisp); it is kept on for the session, which adds one completion handler per command
/// buffer. Each frame of 250 ms or more also gets its own `[hitch]` line (at most 60 a session) with how long ago it
/// ended, so the 250 ms `[xp]` samples around it (CPU, page-ins, disk reads) can be matched to it.
/// env.MADEIRA_SUMMARY_SPEED = 0 turns all of this off: the line is then exactly the older one.
///
/// (fps-windows, rev 1, Dec 26 2026) One number for a session mixes the menu with the game: many games show 60 fps in the
/// menu and half of that in play. `[fps-windows]` cuts the session into pieces and gives each its own frame rate, its slowest
/// second, and what the picture cost: GPU time and command buffers a frame, and memory. A menu asks for little, a level
/// for a lot, whichever Direct3D or Vulkan way the game draws. Frames that Lossless Scaling or Smooth motion add are taken
/// out and named. Every line holds the whole session, because a long log is sent without its middle. Logs only;
/// env.MADEIRA_FPS_WINDOWS = 0: no such lines.
final class SessionSummary {
    static let shared = SessionSummary()
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_SESSION_SUMMARY") }
    /// (summary-speed) GPU busy, Low Power Mode and Eco seconds in the line, and `[hitch]` lines. 0: none of it.
    static var speedOn: Bool { MadeiraConfig.flag("MADEIRA_SUMMARY_SPEED") }
    /// (summary-speed) True while a session's summary reads the GPU meter: the overlay leaves the meter on then.
    static private(set) var gpuMeterWanted = false
    static let hitchLineMS = 250
    static let maxHitchLines = 60
    /// (hitch-long-frames) How far back the frame times are read: a frame that took up to this long gets its line.
    static let longWindowMS: UInt32 = 60_000

    /// What the numbers are made of; a value type so the host check can feed it seconds directly.
    struct Tally: Equatable {
        static let slowFPS = 20
        static let hitchMS = 100
        static let maxFPS = 240
        /// No frame for longer than this after the last one: still (loading, background), not a freeze.
        static let freezeLimitMS = 10_000

        var seconds = 0            // seconds of the session, from the clock
        var stillSeconds = 0       // no frame, and none for 10 s or more
        var freezeSeconds = 0      // no frame, but there was one less than 10 s ago
        var fpsCounts = [Int](repeating: 0, count: maxFPS + 1)   // moving seconds by frame rate (240 = 240 or more)
        var movingSeconds = 0
        var hitches = 0            // frames of 100 ms or more (a stall counts when the frame that ends it arrives)
        var worstFrameMS = 0
        var memoryPeakMB = 0
        var hotSeconds = 0         // seconds at serious or critical
        var hottest = 0            // ProcessInfo.ThermalState raw value
        var awaySeconds = 0        // Madeira not the active app
        var unsampledSeconds = 0   // the timer did not run for more than 3 s
        var frameTimesAvailable = true
        // (summary-speed) filled by addSpeed; printed only when speedFields is set
        var speedFields = false
        // (window-draws) desktop windows drawn without the frame counter: Steam Big Picture, launchers, installers
        var windowDrawSeconds = 0
        var windowDraws = 0
        var gpuCounts = [Int](repeating: 0, count: 101)   // moving seconds by GPU busy percent
        var gpuSeconds = 0         // moving seconds that had a GPU reading
        var lowPowerSeconds = 0    // iOS Low Power Mode on
        var ecoSeconds = 0         // Madeira's Eco mode on

        /// One sample covering `elapsed` whole seconds (at least 1). `fps` is the rate over that time.
        /// Time that says nothing about how the game ran.
        mutating func addAway(_ span: Int) { seconds += span; awaySeconds += span }
        mutating func addUnsampled(_ span: Int) { seconds += span; unsampledSeconds += span }

        mutating func add(fps: Int, elapsed: Int, hitches newHitches: Int, worstFrameMS worst: Int,
                          sinceLastFrameMS: Int, memoryMB: Int, thermal: Int) {
            let span = max(elapsed, 1)
            seconds += span
            memoryPeakMB = max(memoryPeakMB, memoryMB)
            hottest = max(hottest, thermal)
            if thermal >= 2 { hotSeconds += span }
            hitches += newHitches
            worstFrameMS = max(worstFrameMS, worst)
            guard fps > 0 else {
                if frameTimesAvailable, sinceLastFrameMS < Self.freezeLimitMS, movingSeconds > 0 { freezeSeconds += span } else { stillSeconds += span }
                return
            }
            fpsCounts[min(fps, Self.maxFPS)] += span
            movingSeconds += span
        }

        /// (summary-speed) The same sample's speed facts. `gpuPercent` is nil when no command buffer finished
        /// in the sample (nothing drawn, or a way of drawing the meter does not see); only moving seconds count toward the GPU figures.
        mutating func addSpeed(elapsed: Int, moving: Bool, gpuPercent: Int?, lowPower: Bool, eco: Bool) {
            let span = max(elapsed, 1)
            if lowPower { lowPowerSeconds += span }
            if eco { ecoSeconds += span }
            guard moving, let percent = gpuPercent else { return }
            gpuCounts[min(max(percent, 0), 100)] += span
            gpuSeconds += span
        }

        /// (summary-speed) Median GPU busy percent of the moving seconds that had a reading (nearest rank).
        func gpuMedian() -> Int {
            guard gpuSeconds > 0 else { return 0 }
            let rank = max((gpuSeconds + 1) / 2, 1)
            var seen = 0
            for (percent, count) in gpuCounts.enumerated() {
                seen += count
                if seen >= rank { return percent }
            }
            return 100
        }

        /// (summary-speed) The tail of the line; empty with the switch off.
        func speedTail() -> String {
            guard speedFields else { return "" }
            let power = "; low power mode \(lowPowerSeconds) s, eco \(ecoSeconds) s"
            guard gpuSeconds > 0 else { return "; GPU busy n/a" + power }
            let busySeconds = gpuCounts.suffix(11).reduce(0, +)   // 90 to 100 percent
            let busyShare = (busySeconds * 100 + gpuSeconds / 2) / gpuSeconds
            return "; GPU busy median \(gpuMedian())%, 90% or more \(busyShare)% of the time" + power
        }

        /// (window-draws) Such a session said "0 s with frames" while its window was being drawn and used.
        func windowTail() -> String {
            windowDraws == 0 ? "" : "; desktop windows drawn in \(windowDrawSeconds) s (\(windowDraws) images, not counted as frames)"
        }

        /// The frame rate that `perMille`/1000 of the moving seconds are at or below (nearest rank, integer math).
        func percentile(perMille: Int) -> Int {
            guard movingSeconds > 0 else { return 0 }
            let rank = max((perMille * movingSeconds + 999) / 1000, 1)
            var seen = 0
            for (fps, count) in fpsCounts.enumerated() {
                seen += count
                if seen >= rank { return fps }
            }
            return Self.maxFPS
        }

        var slowSeconds: Int { fpsCounts.prefix(Self.slowFPS).reduce(0, +) }

        static func thermalName(_ raw: Int) -> String {
            ["nominal", "fair", "serious", "critical"][min(max(raw, 0), 3)]
        }

        /// The log line: numbers only, and the title the log already names.
        func line(title: String, final: Bool) -> String {
            let slowShare = movingSeconds == 0 ? 0 : (slowSeconds * 100 + movingSeconds / 2) / movingSeconds
            return "[session-summary] \(final ? "end" : "so far") \(title): \(seconds) s, \(movingSeconds) s with frames, "
                + "\(freezeSeconds) s frozen mid-play, \(stillSeconds) s still, \(awaySeconds) s away, \(unsampledSeconds) s unsampled; "
                + "fps median \(percentile(perMille: 500)), low (the 5% slowest seconds are at or below) \(percentile(perMille: 50)), below \(Self.slowFPS) fps \(slowShare)% of the time; "
                + (frameTimesAvailable ? "\(hitches) hitches (a frame of \(Self.hitchMS) ms or more), worst frame \(worstFrameMS) ms; " : "hitches n/a (frame times off); ")
                + "memory peak \(memoryPeakMB) MB; heat \(Self.thermalName(hottest)), serious or worse \(hotSeconds) s"
                + speedTail() + windowTail()
        }
    }

    private var timer: Timer?
    private var generation = 0
    private var tally = Tally()
    private var title = ""
    private var lastFrames: UInt64 = 0
    private var lastWindowDraws: UInt64 = 0   // (window-draws)
    private var lastTickNS: UInt64 = 0
    private var intervals = [UInt32](repeating: 0, count: 1024)
    private var active = true
    private var resumeNS: UInt64 = 0       // when Madeira last became the active app (0: it never left)
    private var observers: [NSObjectProtocol] = []
    // (summary-speed)
    private var speed = false
    private var lastGPUBusy = 0.0
    private var lastGPUBuffers: UInt64 = 0
    private var hitchLines = 0
    private var windows: Windows?          // (fps-windows) nil: switched off

    /// (fps-windows) The session in at most `maxPieces` pieces of equal length; the length doubles when they run out.
    struct Windows: Equatable {
        static let firstLength = 30
        static let maxPieces = 40
        /// Seconds between two "so far" lines.
        static let lineEvery = 120

        struct Piece: Equatable {
            var seconds = 0            // seconds with frames
            var frames = 0             // frames shown, made ones too
            var made = 0.0             // of those, frames a frame generator added
            var slowest = Int.max      // the slowest second's rate, made frames taken out
            var gpuSeconds = 0.0
            var gpuFrames = 0          // frames of the seconds that had a GPU reading
            var buffers = 0            // GPU command buffers in those seconds
            var memoryMB = 0

            mutating func join(_ other: Piece) {
                seconds += other.seconds; frames += other.frames; made += other.made
                slowest = min(slowest, other.slowest)
                gpuSeconds += other.gpuSeconds; gpuFrames += other.gpuFrames; buffers += other.buffers
                memoryMB = max(memoryMB, other.memoryMB)
            }

            /// "34/20+34 25.1ms 41cb 5210MB": the game's own fps / its slowest second + made frames a second.
            var text: String {
                guard seconds > 0 else { return "-" }
                let own = max(0, Double(frames) - made)
                var out = "\(Int((own / Double(seconds)).rounded()))/\(slowest)"
                if made >= 1 { out += "+\(Int((made / Double(seconds)).rounded()))" }
                if gpuFrames > 0 {
                    out += String(format: " %.1fms", gpuSeconds * 1000 / Double(gpuFrames)) + " \((buffers + gpuFrames / 2) / gpuFrames)cb"
                }
                return out + " \(memoryMB)MB"
            }
        }

        var length = firstLength
        /// MetalFX frame generation is asked for: what it adds is not known here, so the line says so.
        var metalFX = false
        var pieces: [Piece] = []

        /// One sample of `elapsed` seconds that ended `at` seconds into the session (time away included, so pieces stay
        /// on the clock). `ownShare` is the part of the shown frames the game drew itself (1 without a frame generator).
        /// `gpu` is nil without a reading. A game's frames are never folded into a second that had none.
        mutating func add(at: Int, elapsed: Int, frames: Int, ownShare: Double, gpu: (seconds: Double, buffers: Int)?, memoryMB: Int) {
            let span = max(elapsed, 1)
            while (at - 1) / length >= Self.maxPieces { halve() }
            let index = max(at - 1, 0) / length
            while pieces.count <= index { pieces.append(Piece()) }
            var one = Piece()
            one.memoryMB = memoryMB
            if frames > 0 {
                let share = min(max(ownShare, 0), 1)
                one.seconds = span
                one.frames = frames
                one.made = Double(frames) * (1 - share)
                one.slowest = Int((Double(frames) * share / Double(span)).rounded())
                if let gpu {
                    one.gpuSeconds = gpu.seconds
                    // GPU time covers the made frames too, so it is shared over the game's own.
                    one.gpuFrames = max(1, Int((Double(frames) * share).rounded()))
                    one.buffers = gpu.buffers
                }
            }
            pieces[index].join(one)
        }

        private mutating func halve() {
            var joined: [Piece] = []
            for i in stride(from: 0, to: pieces.count, by: 2) {
                var piece = pieces[i]
                if i + 1 < pieces.count { piece.join(pieces[i + 1]) }
                joined.append(piece)
            }
            pieces = joined
            length *= 2
        }

        func line(title: String, final: Bool) -> String {
            "[fps-windows] \(final ? "end" : "so far") \(title): every \(length) s, own fps/slowest second+made, GPU a frame, command buffers a frame, memory"
                + (metalFX ? " (MetalFX frame generation is on: its frames may be counted)" : "") + ": "
                + pieces.map(\.text).joined(separator: " | ")
        }
    }

    /// (fps-windows) `[fps-windows]` lines. 0: none.
    static var windowsOn: Bool { MadeiraConfig.flag("MADEIRA_FPS_WINDOWS") }

    /// (fps-windows) The part of the shown frames the game drew itself: 1 with no frame generator running.
    static func ownShare() -> Double {
        if VideoFrames.running > 0 {
            var game = 0.0, made = 0.0, ms = 0.0
            var why = [CChar](repeating: 0, count: 2)
            guard madeira_vframes_status(&game, &made, &ms, &why, Int32(why.count)) == 3 else { return 1 }
            return ownShare(game: game, made: made)
        }
        if LosslessScaling.running {
            let status = LosslessScaling.engineStatus()
            guard status["state"] == "generating" else { return 1 }
            return ownShare(game: Double(status["game"] ?? "") ?? 0, made: Double(status["generated"] ?? "") ?? 0)
        }
        return 1
    }
    static func ownShare(game: Double, made: Double) -> Double { game > 0 && made > 0 ? game / (game + made) : 1 }

    static func nowNS() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// From a session's start (LibraryModel, beside ThermalPacing.begin). Main thread.
    func begin(title: String) {
        stop(log: true, generation: generation)
        guard Self.enabled else { return }
        generation += 1
        self.title = title.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        tally = Tally()
        speed = Self.speedOn   // (summary-speed) read at each session start
        tally.speedFields = speed
        hitchLines = 0
        windows = Self.windowsOn ? Windows() : nil   // (fps-windows)
        windows?.metalFX = getenv("MADEIRA_FRAMEGEN").map { String(cString: $0) == "1" } ?? false
        if speed {
            Self.gpuMeterWanted = true
            madeira_gpu_total_enable(1)
            resetGPUBaseline()
        }
        hangOn = MadeiraConfig.flag("MADEIRA_HANG_DUMP")
        startedAt = Date(); framelessSeconds = 0; hangReported = false; hangDumps = 0   // (flight-recorder 2) per session
        lastFrames = madeira_shown_frame_count()
        lastWindowDraws = winios_surface_present_count()
        lastTickNS = Self.nowNS(); resumeNS = 0
        active = UIApplication.shared.applicationState == .active
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.sample(); self?.active = false },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.resume() },
        ]
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.sample() }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// From a session's end (LibraryModel, beside ThermalPacing.end). Any thread: the work runs on main, and only
    /// for the session that was running when end was called (a late hop never stops the next session's timer).
    func end() {
        if Thread.isMainThread { stop(log: true, generation: generation); return }
        let expected = generation   // read before the hop: a late hop must not stop the next session
        DispatchQueue.main.async { [self] in stop(log: true, generation: expected) }
    }

    private func stop(log: Bool, generation expected: Int) {
        guard let t = timer, expected == generation else { return }
        t.invalidate()
        timer = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        // (summary-speed) The meter itself is left as it is: the overlay switches it by its own GPU field the next
        // time it appears, changes or goes, and with no game drawing no command buffer reaches it.
        Self.gpuMeterWanted = false
        if log, let windows, !windows.pieces.isEmpty { LogStore.shared.log(windows.line(title: title, final: true)) }
        if log, tally.seconds > 0 { LogStore.shared.log(tally.line(title: title, final: true)) }
    }

    private func sample() {
        let now = Self.nowNS()
        let elapsedNS = now > lastTickNS ? now - lastTickNS : 0
        guard elapsedNS >= 500_000_000 else { return }   // a tick that came early: the next one covers this time too
        let frames = madeira_shown_frame_count()
        let newFrames = frames >= lastFrames ? Int(min(frames - lastFrames, 1_000_000)) : 0
        lastFrames = frames
        let windowDraws = winios_surface_present_count()   // (window-draws)
        if windowDraws > lastWindowDraws {
            tally.windowDraws += Int(min(windowDraws - lastWindowDraws, 1_000_000))
            tally.windowDrawSeconds += 1
        }
        lastWindowDraws = windowDraws
        let previousTick = lastTickNS
        lastTickNS = now
        // Whole seconds this sample stands for: 1 for a normal tick, more when the timer did not run (main thread
        // blocked, app suspended). The rate is frames over the real elapsed time, never folded into one second.
        let span = max(Int((Double(elapsedNS) / 1_000_000_000).rounded()), 1)
        guard active else { tally.addAway(span); resetGPUBaseline(); return }
        guard span <= 3 else {   // never fold a long stretch into one rate
            resetGPUBaseline()
            tally.addUnsampled(span); resumeNS = now   // and no frame across it counts as a hitch
            framelessSeconds = 0   // (flight-recorder 2) a gap the timer missed is not counted as a hang
            return
        }
        let fps = Int((Double(newFrames) * 1_000_000_000 / Double(elapsedNS)).rounded())

        // Hitches: the frames that ENDED since the previous tick. The newest interval ends at the last frame
        // (now - sinceLast); walking back through the intervals gives each one's end. The window must reach back to a
        // long frame's START: with 3 s, a freeze of 3 s or more got no [hitch] line and was not counted (hitch-long-frames).
        var sinceLastUS: UInt32 = 0
        let n = Int(madeira_frame_times_us(&intervals, Int32(intervals.count), speed ? Self.longWindowMS : 3000, &sinceLastUS))
        let count = max(0, min(n, intervals.count))
        var end = now &- UInt64(sinceLastUS) * 1000
        var newHitches = 0, worstUS: UInt32 = 0
        var longFrames: [(ms: Int, agoMS: Int)] = []   // (summary-speed) frames of hitchLineMS or more that ended in this sample
        var i = count - 1
        while i >= 0, end > previousTick {
            let us = intervals[i]
            if end &- UInt64(us) * 1000 < resumeNS { break }   // a frame that spans time away says nothing about the game
            if us < UInt32(Tally.freezeLimitMS * 1000) {   // 10 s or more is "still" in the line, not a hitch
                worstUS = max(worstUS, us)
                if us >= UInt32(Tally.hitchMS * 1000) { newHitches += 1 }
            }
            if speed, us >= UInt32(Self.hitchLineMS * 1000), longFrames.count < 8 {
                longFrames.append((ms: Int(us / 1000), agoMS: Int((now &- end) / 1_000_000)))
            }
            end = end &- UInt64(us) * 1000
            i -= 1
        }
        // A stall still going on raises the worst frame now (under the freeze limit, so not a load); it is counted as
        // a hitch once, when the frame that ends it shows up in the intervals above.
        // The ring is off (env.MADEIRA_FRAME_TIMES = 0) when frames came but it holds none: no hitch data then.
        if newFrames > 0, count == 0, sinceLastUS == 0 { tally.frameTimesAvailable = false }
        // Since the last frame, but never across time away: a frame that came before the return counts from the return.
        let lastFrameNS = now &- UInt64(sinceLastUS) * 1000
        let sinceUS = lastFrameNS < resumeNS ? UInt32(min((now &- resumeNS) / 1000, UInt64(UInt32.max))) : sinceLastUS
        let sinceLastMS = tally.frameTimesAvailable ? Int(sinceUS / 1000) : Int.max
        if newFrames == 0, sinceLastMS >= Tally.hitchMS, sinceLastMS < Tally.freezeLimitMS { worstUS = max(worstUS, sinceUS) }

        var gpuUsed: (seconds: Double, buffers: Int)? = nil   // (fps-windows)
        if speed {   // (summary-speed) before the minute's line below, so the line holds this sample too
            let busy = madeira_gpu_total_busy_seconds(), buffers = madeira_gpu_total_cmdbufs()
            let elapsedSeconds = max(Double(elapsedNS) / 1_000_000_000, 0.001)
            var gpuPercent: Int? = nil
            if buffers > lastGPUBuffers {
                gpuUsed = (max(0, busy - lastGPUBusy), Int(min(buffers - lastGPUBuffers, 1_000_000)))
                gpuPercent = min(100, max(0, Int((max(0, busy - lastGPUBusy) / elapsedSeconds * 100).rounded())))
            }
            lastGPUBusy = busy; lastGPUBuffers = buffers
            tally.addSpeed(elapsed: span, moving: fps > 0, gpuPercent: gpuPercent,
                           lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, eco: madeira_get_eco() != 0)
            for frame in longFrames where hitchLines < Self.maxHitchLines {
                hitchLines += 1
                let gpuText = gpuPercent.map { "\($0)%" } ?? "n/a"
                LogStore.shared.log("[hitch] \(title): a \(frame.ms) ms frame ended \(frame.agoMS) ms before this line; "
                                    + "this second: \(fps) fps, GPU busy \(gpuText), memory \(Self.footprintMB()) MB"
                                    + (frame.ms >= Tally.freezeLimitMS ? " (10 s or more: counted as still, not as a hitch)" : "")
                                    + (hitchLines == Self.maxHitchLines ? " (line \(hitchLines): the limit, no more [hitch] lines this session)" : ""))
            }
        }
        let before = tally.seconds, memoryMB = Self.footprintMB()
        tally.add(fps: fps, elapsed: span, hitches: newHitches, worstFrameMS: Int(worstUS / 1000),
                  sinceLastFrameMS: sinceLastMS, memoryMB: memoryMB,
                  thermal: ProcessInfo.processInfo.thermalState.rawValue)
        if tally.seconds / 60 > before / 60 { LogStore.shared.log(tally.line(title: title, final: false)) }
        if windows != nil {   // (fps-windows)
            windows?.add(at: tally.seconds, elapsed: span, frames: newFrames, ownShare: newFrames > 0 ? Self.ownShare() : 1,
                         gpu: gpuUsed, memoryMB: memoryMB)
            if tally.seconds / Windows.lineEvery > before / Windows.lineEvery, let windows {
                LogStore.shared.log(windows.line(title: title, final: false))
            }
        }
        hangCheck(newFrames: newFrames, span: span)
    }

    // (flight-recorder 2, hang detector) A game that was drawing and then shows no new frame for
    // `hangSeconds` (Madeira in front, timer running): say so in the log and copy the flight recorder's last
    // 60 s there right away, so a hang has its last minute in the log even if it is then swiped away or ended
    // by iOS. Every stall is logged (info, not an error: a loading screen that presents nothing that long counts too);
    // the copy happens at most `maxHangDumps` times per session. "frames again" when it comes back.
    // Not seen: games whose frames madeira_shown_frame_count does not count (they never had a moving second),
    // and a hang that blocks Madeira's own main thread (this timer stops too). Time away and gaps the timer
    // missed reset the count. Off switch: env.MADEIRA_HANG_DUMP = 0 (read at each session start).
    static let hangSeconds = 20
    static let maxHangDumps = 3
    private var hangOn = true
    private var startedAt = Date()
    private var framelessSeconds = 0
    private var hangReported = false
    private var hangDumps = 0

    private func hangCheck(newFrames: Int, span: Int) {
        guard hangOn else { return }
        if newFrames > 0 {
            if hangReported { LogStore.shared.log("[hang] \(title): frames again after \(framelessSeconds) s without one") }
            framelessSeconds = 0; hangReported = false
            return
        }
        guard tally.movingSeconds > 0 else { return }   // it never drew: a start, not a hang
        framelessSeconds += span
        guard !hangReported, framelessSeconds >= Self.hangSeconds else { return }
        hangReported = true
        let dump = hangDumps < Self.maxHangDumps
        if dump { hangDumps += 1 }
        LogStore.shared.log("[hang] \(title): no new frame for \(framelessSeconds) s after it had been drawing"
                            + (dump ? " (#\(hangDumps), flight recorder copied below)" : " (copy limit of \(Self.maxHangDumps) reached)"),
                            level: .info)
        if dump { FlightRecorder.hangDump(started: startedAt, seconds: framelessSeconds) }
    }

    /// Back to the active app: the time away was booked when it resigned and by the samples since; start counting afresh.
    private func resume() {
        guard timer != nil else { return }
        sample()                                   // books the stretch since the last sample as away
        active = true
        lastTickNS = Self.nowNS()
        resumeNS = lastTickNS
        lastFrames = madeira_shown_frame_count()
        framelessSeconds = 0   // (flight-recorder 2) time away is not a hang
        resetGPUBaseline()
    }

    /// (summary-speed) GPU time from before a gap (away, a stretch the timer missed) must not count in the next sample.
    private func resetGPUBaseline() {
        guard speed else { return }
        lastGPUBusy = madeira_gpu_total_busy_seconds(); lastGPUBuffers = madeira_gpu_total_cmdbufs()
    }

    /// phys_footprint, the number iOS ends the app on (as FPSOverlay reads it).
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / (1024 * 1024)) : 0
    }
}
