import SwiftUI
import UIKit
import CryptoKit
import QuartzCore
import os

/// Frame-rate intent for the ProMotion panel. CAMetalLayer presents alone
/// don't express one: iOS parks the display at 60Hz and only promotes on
/// touch (observed 2026-07-05: MAX mode ran 60 except ~119 bursts while
/// touching). An active CADisplayLink with a preferredFrameRateRange is the
/// documented way for present-driven Metal apps to hold the panel higher.
/// The tick itself does nothing.
///
/// Default (as on main): armed only outside the 60 and 30 caps, i.e. for
/// MAX and RAW, where the game is meant to run above 60, and for the 40 cap,
/// whose 25ms spacing needs the 120Hz grid (at 60Hz it would land on 33.3ms).
///
/// Opt-in `env.MADEIRA_PROMOTE = 1` (Settings > Display and Graphics > Hold the display
/// at its maximum rate) also arms it in the 60 cap. The panel rate is the
/// grid a present snaps to: the 60 cap is a minimum spacing between
/// presentations (afterMinimumDuration), and a drawable becomes visible at
/// a vblank, never between two. With the panel parked at 60Hz a frame
/// ready at 17-25ms waits for the 33.3ms vblank, so a 20ms pipeline reports
/// 30 FPS; at 120Hz the same frame lands at 25ms (40 FPS). The cap itself is
/// unchanged, but the panel runs at 120Hz for the whole session, which
/// costs power, so it is not the default. The 30 cap keeps a 60Hz intent
/// (33.3ms is an exact multiple of 16.67ms).
final class ProMotionIntent {
    static let shared = ProMotionIntent()
    private var link: CADisplayLink?
    private var activeMax: Float = 0

    /// Honest report of what the panel can do, for the native `[frame]` line.
    static var panelMaxFPS: Int { UIScreen.main.maximumFramesPerSecond }

    /// The opt-in above; read when a session's pacing is applied.
    static var holdMaximum: Bool { MadeiraConfig.flag("MADEIRA_PROMOTE", fallback: false) }

    /// ml2020: hold the panel at 60 Hz under the 60 and 30 caps too. Without any
    /// display link a ProMotion iPhone lets the panel idle once nothing drives
    /// it: a 32-bit title under the 60 cap presented at a steady 9.9 FPS with
    /// the GPU 1% busy, every frame parked 80 ms in nextDrawable (the compositor
    /// handing drawables back at the idle rate), 43 FPS while the user's touches
    /// kept the panel up (device logs 2026-10-25, `[gpu-perf] ml1254`). A 60 Hz
    /// range is the smallest intent that keeps the compositor at the cap's own
    /// grid. `env.MADEIRA_PANEL_IDLE = 1` restores the old behaviour (no link
    /// under the 60 and 30 caps).
    static var panelFloor: Bool { !MadeiraConfig.flag("MADEIRA_PANEL_IDLE", fallback: false) }

    /// Whether DXMT has the 30 FPS cap (vsync mode 3) and the display-rate
    /// hook. Both arrive with willfaust/dxmt#1; without it mode 3 would run
    /// uncapped, so the 30 choice is offered only when this is true.
    static var has30Cap: Bool = {
        madeira_set_display_max_fps(Int32(panelMaxFPS), 0)
        return madeira_dxmt_has_display_pacing() != 0
    }()

    /// Whether the 40 FPS cap (vsync mode 4) is offered: DXMT must have it
    /// (madeira_dxmt_has_40_cap; without it mode 4 would present uncapped) and
    /// the panel must reach 120 Hz, because 25 ms is three refreshes at 120 Hz
    /// but rounds to 33 ms at 60 Hz. maxHz(for:) holds the panel at its maximum
    /// while it runs.
    static var has40Cap: Bool { madeira_dxmt_has_40_cap() != 0 && panelMaxFPS >= 120 }

    /// The pacing mode a saved FPS limit runs as: 30 and 40 run as 60 when
    /// they are not offered.
    static func supportedMode(_ mode: Int) -> Int32 {
        if mode == 3 && !has30Cap { return 1 }
        if mode == 4 && !has40Cap { return 1 }
        return Int32(mode)
    }

    /// `maxHz` 0 means "tear it down".
    func setActive(_ active: Bool, maxHz: Int = ProMotionIntent.panelMaxFPS) {
        let want = Float(max(maxHz, 0))
        if active && want > 0 {
            if link != nil && activeMax == want { return }
            link?.invalidate()
            let l = CADisplayLink(target: self, selector: #selector(tick))
            // `minimum` must not exceed the panel's own maximum or CoreAnimation
            // clamps the whole range away (a 60Hz device asked for min 60 /
            // max 120 gets nothing useful).
            let lo = Float(min(60, maxHz))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: lo, maximum: want, preferred: want)
            l.add(to: .main, forMode: .common)
            link = l
            activeMax = want
            displaySyncApplied = false; armedAt = 0; tickStart = 0   // ml2021: per arming
            autoKick = false; autoKickSettled = false; idleSpans = 0   // promote-kick-auto: per arming
            fputs("[promote] display link armed preferred=\(Int(want))Hz panel_max=\(ProMotionIntent.panelMaxFPS)Hz\n", stderr)
            // ml2020: stderr written before Wine starts is not in the exported log; say it there too
            LogStore.shared.log("[promote] display link armed min=\(Int(lo))Hz preferred=\(Int(want))Hz panel_max=\(ProMotionIntent.panelMaxFPS)Hz")
        } else {
            if link != nil { fputs("[promote] display link released\n", stderr) }
            if link != nil { LogStore.shared.log("[promote] display link released") }
            link?.invalidate()
            link = nil
            activeMax = 0
        }
    }

    /// The intent that belongs to a given pacing mode (0 = none). See the type comment.
    static func maxHz(for mode: Int32) -> Int {
        if VideoFrames.running > 0 { return panelMaxFPS }                    // video-frames: room for the pictures between, under any cap
        if LosslessScaling.running { return panelMaxFPS }                   // lossless-scaling: the same, for its frames
        let floor = panelFloor ? min(60, panelMaxFPS) : 0                 // ml2020: see panelFloor
        if mode == 3 { return holdMaximum ? min(60, panelMaxFPS) : floor }   // 30 cap
        if mode == 1 { return holdMaximum ? panelMaxFPS : floor }            // 60 cap
        return panelMaxFPS                                                    // MAX, RAW, 40 cap
    }

    /// Arms or releases the link for `mode` and publishes the rates to DXMT.
    static func apply(mode: Int32) {
        var hz = maxHz(for: mode)
        // The game's own env.MADEIRA_PROMOTE line: a session applies its pacing before the env lines are exported.
        if mode == 1, MadeiraConfig.flag("MADEIRA_APP_ODDS_236"), let v = MadeiraConfig.gameValue("env.MADEIRA_PROMOTE"),
           !["0", "off", "no", "false"].contains(v.lowercased()) { hz = panelMaxFPS }
        LogStore.shared.log("[promote] pacing mode \(mode): display intent \(hz) Hz (panel max \(panelMaxFPS), hold-maximum \(holdMaximum), floor \(panelFloor))")
        shared.setActive(hz > 0, maxHz: hz)
        madeira_set_display_max_fps(Int32(panelMaxFPS), Int32(hz))
    }

    /// ml2021: what the link actually runs at. Log 71 ran with the 120 Hz link armed and
    /// the title still parked 80 ms a frame in nextDrawable, so whether the panel follows
    /// the intent at all is the open question; every 10 s the exported log gets the tick
    /// count, the mean interval and the longest one.
    private var tickCount = 0
    private var tickStart: CFTimeInterval = 0
    private var tickLast: CFTimeInterval = 0
    private var tickMaxGap: CFTimeInterval = 0
    /// ml1304: the link ticks whether or not the title draws. A deadlocked title
    /// (2026-11-26: Steam's overlay renderer stalled the present path) kept this
    /// reporter printing a healthy "60.0 Hz" for 300 s while `presents` never moved,
    /// so the one line that described the frame loop said it was fine. Track the
    /// game's own present counter here and say so when it stops advancing.
    private var tickPresents: UInt64 = 0
    private var tickPresentsChangedAt: CFTimeInterval = 0
    private var tickStallLogged = false
    /// ml2021 (opt-in, env.MADEIRA_PROMOTE_KICK = 1): a one-pixel layer whose opacity
    /// alternates every tick, so each tick commits a CoreAnimation transaction. The
    /// DXMT note of 2026-07-03 found that this device's compositor completes our
    /// layer's presentations only when something else makes it composite; if the
    /// drawable waits fall with this on, that is what the display link alone does not do.
    private var kickLayer: CALayer?
    private var kickOn = false
    static var kickEnabled: Bool { MadeiraConfig.flag("MADEIRA_PROMOTE_KICK", fallback: false) }
    /// promote-kick-auto: a link that ticks at 60 Hz beside a game that is shown 8 to 12 times a second for 20 s is the
    /// panel's idle rate (10 Hz), not a slow game. Then the kick is tried by itself for 10 s and kept only if the game is
    /// shown clearly more often. Off: MADEIRA_PROMOTE_KICK_AUTO = 0.
    static var kickAutoAllowed: Bool { MadeiraConfig.flag("MADEIRA_PROMOTE_KICK_AUTO", fallback: true) }
    private var autoKick = false, autoKickSettled = false
    private var idleSpans = 0
    private var idleFPS = 0.0

    private func judgeAutoKick(linkHz: Double, gameFPS: Double) {
        guard ProMotionIntent.kickAutoAllowed, !ProMotionIntent.kickEnabled, !autoKickSettled else { return }
        if autoKick {
            autoKickSettled = true
            let helped = gameFPS >= idleFPS * 1.5
            if !helped { autoKick = false }
            LogStore.shared.log(String(format: "[promote] kick tried: game shown %.1f times a second before, %.1f with it: %@",
                                       idleFPS, gameFPS, helped ? "kept" : "taken off again, the screen's idle rate is not the reason"))
            return
        }
        idleSpans = linkHz >= 50 && gameFPS >= 8 && gameFPS <= 12 ? idleSpans + 1 : 0
        if idleSpans >= 2 {
            autoKick = true
            idleFPS = gameFPS
            LogStore.shared.log(String(format: "[promote] the link runs at %.1f Hz but the game is shown %.1f times a second: trying a transaction per tick", linkHz, gameFPS))
        }
    }

    /// ml2021: env.MADEIRA_DISPLAY_SYNC applied to the game's layer once the session's
    /// environment is exported (the link is armed a few ms BEFORE the game's config lines
    /// are, so log 77's "= 1" run never saw it: the layer kept displaySyncEnabled=false from
    /// app start). Applied from the first tick a second after arming, once per arming.
    private var displaySyncApplied = false
    private var armedAt: CFTimeInterval = 0
    private func applyDisplaySync(now: CFTimeInterval) {
        guard !displaySyncApplied, now - armedAt >= 1 else { return }
        displaySyncApplied = true
        let layer = MetalHostView.shared.metalLayer
        let sel = NSSelectorFromString("setDisplaySyncEnabled:")
        guard layer.responds(to: sel) else { return }
        let on = MadeiraConfig.flag("MADEIRA_DISPLAY_SYNC", fallback: false)
        layer.perform(sel, with: NSNumber(value: on))
        LogStore.shared.log("[promote] game layer displaySyncEnabled=\(on ? "true (env.MADEIRA_DISPLAY_SYNC = 1)" : "false (default; env.MADEIRA_DISPLAY_SYNC = 1 keeps display sync)")")
    }

    @objc private func tick(_ sender: CADisplayLink) {
        let now = sender.timestamp
        if armedAt == 0 { armedAt = now }
        applyDisplaySync(now: now)
        if tickStart == 0 { tickStart = now; tickLast = now; tickCount = 0; tickMaxGap = 0 }
        else {
            tickMaxGap = max(tickMaxGap, now - tickLast)
            tickLast = now
        }
        tickCount += 1
        let span = now - tickStart
        if span >= 10 {
            let hz = Double(tickCount - 1) / span
            // ml1304: the tick count above describes the display LINK, which keeps
            // running when the title is dead. Report the title's own present counter
            // beside it, so "60.0 Hz" can never again describe a frozen game.
            let presents = madeira_shown_frame_count()
            let dPresents = presents &- tickPresents
            // fps-stall (port of willfaust/Madeira#636, TimmyTurner51): env.MADEIRA_FPS_STALL = 0 turns the stall
            // readout and the [stall] line off; the present count is still logged.
            if dPresents > 0 || tickPresentsChangedAt == 0 || !madeiraFPSStallOn {
                tickPresentsChangedAt = now
                tickStallLogged = false
            }
            let stalledFor = dPresents == 0 ? now - tickPresentsChangedAt : 0
            tickPresents = presents
            let stallNote = stalledFor >= 2
                ? String(format: " (STALLED %.1f s: the link is live, the title is not presenting)", stalledFor)
                : ""
            LogStore.shared.log(String(format: "[promote] link ran %d ticks in %.1f s = %.1f Hz (mean %.1f ms, longest gap %.1f ms, target %.0f ms) | game presents +%llu%@",
                                       tickCount, span, hz, span * 1000 / Double(max(1, tickCount - 1)), tickMaxGap * 1000,
                                       (sender.targetTimestamp - sender.timestamp) * 1000,
                                       UInt64(dPresents), stallNote))
            judgeAutoKick(linkHz: hz, gameFPS: Double(dPresents) / span)
            if stalledFor >= 10 && !tickStallLogged {
                tickStallLogged = true
                LogStore.shared.log(String(format: "[stall] ml1304 the title has presented nothing for %.1f s while the link still ticks at %.1f Hz; FPS readings from the link are meaningless while this holds", stalledFor, hz))
            }
            tickStart = now; tickCount = 1; tickMaxGap = 0
        }
        if ProMotionIntent.kickEnabled || autoKick { kick() }
    }

    private func kick() {
        if kickLayer == nil {
            guard let window = UIApplication.shared.phoneScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) ?? UIApplication.shared.phoneScenes
                .compactMap({ $0 as? UIWindowScene }).flatMap({ $0.windows }).first else { return }
            let l = CALayer()
            l.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            l.backgroundColor = UIColor.black.cgColor
            l.opacity = 0.01
            window.layer.addSublayer(l)
            kickLayer = l
            LogStore.shared.log("[promote] kick layer added (\(ProMotionIntent.kickEnabled ? "env.MADEIRA_PROMOTE_KICK = 1" : "by itself")): a transaction per tick")
        }
        kickOn.toggle()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        kickLayer?.opacity = kickOn ? 0.02 : 0.01
        CATransaction.commit()
    }
}

// heat-hold-begin: plain Swift, no UIKit (tests/host/check-heat-hold.py runs it on the host)
/// (heat-hold) Decides when a hot device's game is held at a lower, even frame rate. Fed once a second.
///
/// It steps in only when all of this held for the last `window` seconds: the device was hot, the game drew every
/// second, and its rate SWUNG (the gap between its slow and fast seconds is `swing` fps or more) around an average
/// that a lower cap costs at most a fifth of. A game that holds its rate while hot, or runs below every cap, is left
/// alone. It lets go once the device has been cool for `cool` seconds, and holds longer each time it had to step in
/// again, so the rate does not flip back and forth.
struct HeatHold: Equatable {
    enum Step: Equatable { case none, hold(Int), release }
    static let window = 20
    static let swing = 6
    static let cool = 30
    static let minHold = 60
    /// Held only because iOS kept the fast cores back (thermal state fine): try the full rate again after this long.
    static let probe = 300

    private(set) var held: Int?
    private(set) var recent: [Int] = []     // fps of the last seconds, only while hot and drawing
    private(set) var heldSeconds = 0
    private var coolSeconds = 0
    private var patience = 1                // doubles after each release, up to 8

    /// Average without the two slowest seconds (one loading hitch is not a slow game), and the slow and fast ends.
    static func shape(_ fps: [Int]) -> (average: Double, low: Int, high: Int) {
        let kept = fps.sorted().dropFirst(2)
        guard let first = kept.first, let last = kept.last else { return (0, 0, 0) }
        return (Double(kept.reduce(0, +)) / Double(kept.count), first, last)
    }

    /// `serious`: iOS reports serious or critical. `clamped`: iOS keeps the fast cores back (madeira_cpu_clamped_seconds).
    /// `caps`: the caps on offer below the session's own, highest first.
    mutating func step(fps: Int, serious: Bool, clamped: Bool, caps: [Int]) -> Step {
        let hot = serious || clamped
        if held != nil {
            heldSeconds += 1
            coolSeconds = hot ? 0 : coolSeconds + 1
            let cooled = coolSeconds >= Self.cool && heldSeconds >= Self.minHold * patience
            let probing = !serious && heldSeconds >= Self.probe * patience
            if cooled || probing {
                held = nil; heldSeconds = 0; coolSeconds = 0; recent = []
                patience = min(patience * 2, 8)
                return .release
            }
        }
        guard hot, fps > 0 else { recent = []; return .none }
        recent.append(fps)
        if recent.count > Self.window { recent.removeFirst() }
        guard recent.count == Self.window else { return .none }
        let (average, low, high) = Self.shape(recent)
        guard high - low >= Self.swing,
              let cap = caps.first(where: { $0 < (held ?? .max) && average >= Double($0) && average <= Double($0) * 1.25 })
        else { return .none }
        held = cap; heldSeconds = 0; coolSeconds = 0; recent = []
        return .hold(cap)
    }

    /// The timer did not run, or Madeira was not the active app: nothing known about these seconds.
    mutating func skip() { recent = []; coolSeconds = 0 }
}

/// (power-notice) Says once a session that Low Power Mode or Eco mode is what slows the game: only after `window`
/// seconds of drawing with the mode on and an average under 9/10 of the rate it may run at.
/// (eco-notice-slow) A second without a new frame is passed over, not a fresh start: a game at 3 fps has many of them,
/// and they kept the notice away from the very games that needed it. Only `gap` such seconds in a row (a loading
/// screen, which Eco mode is meant for) start the count again.
struct PowerNoticeRule: Equatable {
    enum Cause: String, Equatable { case lowPower = "Low Power Mode", eco = "Eco mode" }
    static let window = 15
    static let gap = 10
    private var recent: [Int] = []
    private var empty = 0
    private var last: Cause?
    private var told: [Cause] = []

    mutating func step(fps: Int, target: Int, lowPower: Bool, eco: Bool) -> Cause? {
        let cause: Cause? = lowPower ? .lowPower : eco ? .eco : nil
        if cause != last { recent = []; empty = 0; last = cause }
        guard let cause, !told.contains(cause) else { recent = []; return nil }
        guard fps > 0 else {
            empty += 1
            if empty >= Self.gap { recent = [] }
            return nil
        }
        empty = 0
        recent.append(fps)
        if recent.count > Self.window { recent.removeFirst() }
        guard recent.count == Self.window,
              recent.reduce(0, +) * 10 < target * 9 * Self.window else { return nil }
        told.append(cause); recent = []
        return cause
    }

    mutating func skip() { recent = []; empty = 0 }
}
// heat-hold-end

/// Heat and power while a game session runs, looked at once a second.
///
/// (heat-hold, Dec 22 2026) A hot device clocks its CPU down, and iOS may take the fast cores away altogether, so a
/// game that held 60 swings between 60 and the 30s. By itself (on by default), Madeira then holds it at 40 (30 where
/// 40 is not offered) as HeatHold decides: only a game that is already swinging, at a cost of at most a fifth of its
/// average, and only until the device has cooled. "Hot" is iOS's thermal state serious or critical, or the clamp the
/// [xp] sampler sees (the fast cores withheld or pinned at their lowest clock under load), which iOS also applies while
/// it still reports nominal. Madeira lowers no setting in the game and saves nothing.
/// A cap chosen during the session (the HUD pill, the in-game menu, a tap on the notice) wins: from then on the
/// session is left alone.
///   env.MADEIRA_THERMAL_CAP = 0   off
///   env.MADEIRA_THERMAL_CAP = 1   the older opt-in rule: always the lower cap at serious or critical, until nominal
/// On by default: env.MADEIRA_POWER_NOTICE = 0 turns off the Low Power Mode / Eco mode notice (PowerNoticeRule).
/// Log tags: [thermal-cap], [power-notice].
final class ThermalPacing: ObservableObject {
    static let shared = ThermalPacing()
    enum Rule { case off, auto, always }
    /// Read each time it is needed: a game's own config lines are exported a moment after the session begins.
    static var rule: Rule {
        guard MadeiraConfig.flag("MADEIRA_THERMAL_CAP") else { return .off }
        return MadeiraConfig.flag("MADEIRA_THERMAL_CAP", fallback: false) ? .always : .auto
    }
    static var noticeOn: Bool { MadeiraConfig.flag("MADEIRA_POWER_NOTICE") }

    struct Notice: Equatable {
        enum Tap: Equatable { case undoHold, ecoOff, dismiss }
        let text: String
        let symbol: String
        let tap: Tap
    }
    /// On screen over the game for `noticeSeconds`, then gone.
    @Published private(set) var notice: Notice?
    /// The cap being held for heat right now, for the in-game menu's row.
    @Published private(set) var heldFPS: Int?
    private static let noticeSeconds = 12.0

    private var timer: Timer?
    private var restoreMode: Int32?
    private var ourMode: Int32 = -1
    private var handsOff = false            // the player chose a cap this session
    private var hold = HeatHold()
    private var power = PowerNoticeRule()
    private var lastFrames: UInt64 = 0
    private var lastTickNS: UInt64 = 0
    private var alwaysState: ProcessInfo.ThermalState?
    private var lowPowerLogged: Bool?       // so a log says when Low Power Mode changed mid-session
    private var ecoLogged = false           // and when Eco mode did (eco-notice-slow)

    /// From a session's start, after its pacing is applied. Main thread.
    func begin() {
        stop()
        handsOff = false; hold = HeatHold(); power = PowerNoticeRule(); alwaysState = nil; lowPowerLogged = nil; ecoLogged = false
        lastFrames = madeira_shown_frame_count(); lastTickNS = SessionSummary.nowNS()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// From a session's end. Any thread: a late hop never stops the next session's timer.
    func end() {
        if Thread.isMainThread { stop(); return }
        let ending = timer
        DispatchQueue.main.async { [self] in if timer === ending { stop() } }
    }

    private func stop() {
        timer?.invalidate(); timer = nil
        restoreMode = nil; ourMode = -1
        notice = nil; heldFPS = nil
    }

    /// The session's cap was changed by hand: leave it alone from now on.
    func userChose() {
        handsOff = true
        restoreMode = nil; ourMode = -1; heldFPS = nil
        if notice?.tap == .undoHold { notice = nil }
    }

    /// A tap on the notice, or the in-game menu's button.
    func tapNotice() {
        guard let notice else { return }
        self.notice = nil
        switch notice.tap {
        case .undoHold: undoHold()
        case .ecoOff:
            madeira_set_eco(0)
            LogStore.shared.log("[power-notice] tapped: Eco mode off for this session")
        case .dismiss: break
        }
    }

    /// Back to the session's own frame rate, and no more holds this session.
    func undoHold() {
        if let restore = restoreMode, madeira_get_vsync_locked() == ourMode { apply(restore) }
        LogStore.shared.log("[thermal-cap] the player went back to the session's own rate: left alone from now on")
        userChose()
    }

    private func apply(_ mode: Int32) {
        madeira_set_vsync_locked(mode)
        ProMotionIntent.apply(mode: mode)
    }

    private func show(_ new: Notice) {
        notice = new
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.noticeSeconds) { [weak self] in
            if self?.notice == new { self?.notice = nil }
        }
    }

    private func tick() {
        let now = SessionSummary.nowNS()
        let elapsed = now > lastTickNS ? now - lastTickNS : 0
        guard elapsed >= 500_000_000 else { return }
        let frames = madeira_shown_frame_count()
        let new = frames >= lastFrames ? min(frames - lastFrames, 1_000_000) : 0
        lastFrames = frames; lastTickNS = now
        guard elapsed <= 3_000_000_000, UIApplication.shared.applicationState == .active else {
            hold.skip(); power.skip(); return
        }
        let fps = Int((Double(new) * 1_000_000_000 / Double(elapsed)).rounded())
        let state = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let eco = madeira_get_eco() != 0
        let mode = madeira_get_vsync_locked()
        if lowPowerLogged != lowPower {
            if lowPowerLogged != nil || lowPower { LogStore.shared.log("[power-notice] Low Power Mode is \(lowPower ? "on" : "off")") }
            lowPowerLogged = lowPower
        }

        // The power governor switches Eco mode many times a minute by itself: not the player's to turn off.
        let ecoByHand = eco && getenv("MADEIRA_POWER_GOV_MW") == nil
        if ecoLogged != ecoByHand {
            LogStore.shared.log("[power-notice] Eco mode is \(ecoByHand ? "on: the game's threads are kept on the slow cores" : "off") rev=eco-notice-slow-1")
            ecoLogged = ecoByHand
        }
        let target = mode == 3 ? 30 : mode == 4 ? 40 : 60
        if let cause = power.step(fps: fps, target: target, lowPower: lowPower, eco: ecoByHand) { powerNotice(cause, fps: fps) }

        guard !handsOff else { return }
        switch Self.rule {
        case .off: if heldFPS != nil { release(why: "env.MADEIRA_THERMAL_CAP = 0") }
        case .always: if state != alwaysState { alwaysState = state; evaluateAlways(state) }
        case .auto:
            // The slow cores are the player's own choice in both modes, so only real heat counts then.
            let clamped = !lowPower && !eco && madeira_cpu_clamped_seconds() >= 10
            holdStep(fps: fps, mode: mode, state: state, clamped: clamped)
        }
    }

    private func powerNotice(_ cause: PowerNoticeRule.Cause, fps: Int) {
        LogStore.shared.log("[power-notice] \(cause.rawValue) is on and the game runs at \(fps) fps\(Self.noticeOn ? "" : " (notice off: env.MADEIRA_POWER_NOTICE)")")
        guard Self.noticeOn else { return }
        switch cause {
        case .lowPower:
            show(Notice(text: L("Low Power Mode is on, so games run slower. You can turn it off in Settings › Battery."),
                        symbol: "battery.25percent", tap: .dismiss))
        case .eco:
            show(Notice(text: L("Eco mode is on, so games run slower. Tap to turn it off."), symbol: "leaf", tap: .ecoOff))
        }
    }

    /// Only the 60 cap (the default) is held: MAX, RAW, 40 and 30 were picked for this game.
    private func holdStep(fps: Int, mode: Int32, state: ProcessInfo.ThermalState, clamped: Bool) {
        if restoreMode != nil {
            guard mode == ourMode else { userChose(); return }   // changed somewhere else
        } else {
            // Generated frames ignore the caps, so holding would change nothing there.
            guard mode == 1, !MadeiraConfig.flag("MADEIRA_FRAMEGEN", fallback: false) else { return }
        }
        var caps: [Int] = []
        if ProMotionIntent.has40Cap { caps.append(40) }
        if ProMotionIntent.has30Cap { caps.append(30) }
        let average = hold.recent.isEmpty ? fps : hold.recent.reduce(0, +) / hold.recent.count
        switch hold.step(fps: fps, serious: state == .serious || state == .critical, clamped: clamped, caps: caps) {
        case .none: break
        case .release: release(why: "cooler, or time to try the full rate again")
        case .hold(let cap):
            if restoreMode == nil { restoreMode = mode }
            ourMode = cap == 40 ? 4 : 3
            apply(ourMode)
            heldFPS = cap
            LogStore.shared.log("[thermal-cap] hold \(cap) FPS: the game swung around \(average) fps for \(HeatHold.window) s, "
                                + "thermal \(DeviceLoadDiagnostics.thermalName(state)), fast cores held back \(clamped ? 1 : 0) "
                                + "(env.MADEIRA_THERMAL_CAP = 0 turns this off)")
            show(Notice(text: String(format: L("Your device is hot, so Madeira holds a steady %lld FPS. Tap to go back."), cap),
                        symbol: "thermometer.high", tap: .undoHold))
        }
    }

    private func release(why: String) {
        guard let restore = restoreMode else { return }
        if madeira_get_vsync_locked() == ourMode { apply(restore) }
        LogStore.shared.log("[thermal-cap] hold ended (\(why)): back to the session's mode \(restore)")
        restoreMode = nil; ourMode = -1; heldFPS = nil
        if notice?.tap == .undoHold { notice = nil }
    }

    /// env.MADEIRA_THERMAL_CAP = 1.
    private func evaluateAlways(_ state: ProcessInfo.ThermalState) {
        let current = madeira_get_vsync_locked()
        if let restore = restoreMode {
            guard current == ourMode else { userChose(); return }
            guard state == .nominal else { return }
            apply(restore)
            LogStore.shared.log("[thermal-cap] nominal again: back to the session's mode \(restore)")
            restoreMode = nil; ourMode = -1
            return
        }
        guard state == .serious || state == .critical else { return }
        let target: Int32 = ProMotionIntent.has40Cap ? 4 : ProMotionIntent.has30Cap ? 3 : -1
        guard target >= 0, current == 1 || current == 0 || current == 2 else {
            LogStore.shared.log("[thermal-cap] hot, but mode \(current) is kept (no lower cap offered, or already capped)")
            return
        }
        restoreMode = current; ourMode = target
        apply(target)
        LogStore.shared.log("[thermal-cap] \(state == .critical ? "critical" : "serious"): mode \(current) -> \(target == 4 ? "40" : "30") FPS cap")
    }
}

/// The heat and power notice over the game: one tap acts on it (or dismisses it), and it goes away by itself.
struct HeatPowerToast: View {
    @ObservedObject private var pacing = ThermalPacing.shared
    let maxWidth: CGFloat

    var body: some View {
        if let notice = pacing.notice {
            Button { ThermalPacing.shared.tapNotice() } label: {
                Label(notice.text, systemImage: notice.symbol)
                    .font(.caption).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: maxWidth)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .transition(.opacity)
        }
    }
}

/// Under the in-game menu's FPS limit while a hold is on: the limit still shows the player's own choice.
struct HeatHoldRow: View {
    @ObservedObject private var pacing = ThermalPacing.shared

    var body: some View {
        if let fps = pacing.heldFPS {
            HStack {
                Text(String(format: L("Held at %lld FPS while your device is hot"), fps)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("Stop")) { ThermalPacing.shared.undoHold() }.font(.caption)
            }.padRow("ss-heat", when: PadSessionMenu.on) { ThermalPacing.shared.undoHold() }
        }
    }
}

/// Small overlay shown over the Metal render view. Reads DXMT's present
/// counter at 100ms intervals into a 5s rolling buffer, displays current
/// count + smoothed FPS computed over an adaptive window.
///
/// Adaptive display logic:
///   - Backend always samples every 100ms (50 samples in the 5s buffer).
///   - Displayed FPS uses a window long enough to contain ≥ ~3 frame samples,
///     so the readout is stable at any rate. At 60fps the window is ~100ms;
///     at 1fps it's ~3s.
///   - Display value refreshes every 250ms regardless.
///   - Tap to hide.
/// fps-stall (port of willfaust/Madeira#636): read once; env.MADEIRA_FPS_STALL = 0 = no STALL readout.
private let madeiraFPSStallOn = MadeiraConfig.flag("MADEIRA_FPS_STALL")

/// capture-dx12-note: frame capture is a test tool, so its button is there only in a copy signed with one of the
/// maintainer's two app IDs (kept as SHA-256: the IDs are not in the source). env.MADEIRA_CAPTURE_OWN_ONLY = 0
/// shows it in any copy, for when a player is asked for a capture.
enum CaptureTool {
    static let ownIDs: Set<String> = [IPadTestHooks.iPadBundleIDHash,
                                      "4aba22b18ae8e5966d19f6aa82dbb38cc8483ff0410bbcb39dc1e26dd9b55229"]
    static func isOwn(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return ownIDs.contains(SHA256.hash(data: Data(bundleID.utf8)).map { String(format: "%02x", $0) }.joined())
    }
    static let shown = isOwn(Bundle.main.bundleIdentifier) || !MadeiraConfig.flag("MADEIRA_CAPTURE_OWN_ONLY")
}

struct FPSOverlay: View {
    /// Compact = landscape side-bar variant: FPS + pacing pill stacked
    /// vertically, no present counter (fits a ~120pt pillarbox bar).
    var compact: Bool = false
    @State private var presentCount: UInt64 = 0
    @State private var fps: Double = 0
    /// ml1304: seconds since the title last presented. The pill's figures all come
    /// from the present path, so a stalled title otherwise shows its last values
    /// forever (60 FPS beside a 13 s frame). The stall replaces the frame rate.
    @State private var stalledFor: Double = 0
    @State private var lastPresentAt: Date? = nil
    @State private var visible: Bool = true
    @State private var timer: Timer? = nil
    @State private var displayTimer: Timer? = nil
    /// Mirrors DXMT's g_madeira_vsync_mode (read per present, live-safe).
    /// 1 = locked 60, 0 = display max (120 ProMotion), 2 = raw (frame-skip
    /// mailbox — game unthrottled, panel shows ≤ display rate), 3 = locked 30
    /// (added 2026-09-15, same afterMinimumDuration mechanism as 60 — see
    /// winemetal_unix.c's _MTLCommandBuffer_presentDrawable), 4 = locked 40
    /// (willfaust/dxmt#14; offered on 120Hz panels only).
    @State private var vsyncMode: Int32 = 1
    /// Ring buffer of (timestamp, count) pairs, 100ms cadence, 5s window.
    @State private var samples: [(t: CFAbsoluteTime, c: UInt64)] = []
    private let bufferCapacity = 50  // 5s @ 100ms
    /// ml606: live phys_footprint in MB, refreshed on the 250ms display tick.
    @State private var memMB: Int = 0
    @State private var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    /// iOS sent a memory warning (UIApplication.didReceiveMemoryWarningNotification) in the last
    /// 10 s: memoryWarningUntil is when it stops counting, checked on the 250ms display tick.
    @State private var memoryWarning = false
    @State private var memoryWarningUntil: CFAbsoluteTime = 0

    /// How much more phys_footprint iOS allows before it jetsams Madeira. The limit
    /// depends on the device and the entitlements (4096 MB on older devices, about
    /// 8 GB on an 8 GB iPad with the increased-memory-limit entitlement), so it is
    /// read, not assumed: os_proc_available_memory() is the headroom the kernel
    /// judges against, and phys_footprint plus it is the real limit.
    @State private var memHeadroomMB: Int = 0
    /// Used only where os_proc_available_memory() answers 0 (no limit known).
    private static let fallbackLimitMB = 4096

    private func readHeadroomMB(footprintMB: Int) -> Int {
        let available = Int(os_proc_available_memory() >> 20)
        return available > 0 ? available : Self.fallbackLimitMB - footprintMB
    }

    /// The jetsam limit this device and signature give Madeira, in MB.
    private var memLimitMB: Int { memMB + memHeadroomMB }

    private func readFootprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    /// Headroom-based, because the absolute number means nothing without the
    /// ceiling: green >768MB free, yellow >384MB, orange >128MB, red below.
    private var memColor: Color {
        let free = memHeadroomMB
        if memMB == 0 { return .secondary }
        if free > 768 { return .green }
        if free > 384 { return .yellow }
        if free > 128 { return .orange }
        return .red
    }

    var body: some View {
        Group {
            if visible && compact {
                VStack(spacing: 4) {
                    Text(stalledFor >= 2 ? String(format: "STALL %.0fs", stalledFor) : String(format: "%.1f", fps))
                        .foregroundColor(stalledFor >= 2 ? .red : fpsColor)
                    pacingPill
                    if CaptureTool.shown { capturePill }
                    ecoPill
                    fencePill
                    memoryPill
                    thermalPill
                }
                .font(.system(.caption, design: .monospaced))
                .padding(6)
                .background(Color.black.opacity(0.55))
                .cornerRadius(6)
            } else if visible {
                HStack(spacing: 8) {
                    // ml606: live phys_footprint — the SAME number jetsam kills on.
                    // ml605 died at 4080MB against a 4096MB limit with no warning
                    // of any kind in the log, so having it on screen turns "it
                    // vanished" into "we watched it climb".
                    // Footprint / limit: the limit is this device's (memLimitMB), not a fixed 4096.
                    Text(memHeadroomMB > 0 ? "\(memMB)/\(memLimitMB)MB" : "\(memMB)MB")
                        .foregroundColor(memColor)
                        .frame(width: 104, alignment: .trailing)
                    Text("|")
                        .foregroundColor(.secondary)
                    Text("Present:")
                        .foregroundColor(.secondary)
                    Text("\(presentCount)")
                        .foregroundColor(.primary)
                    Text("|")
                        .foregroundColor(.secondary)
                    Text("FPS:")
                        .foregroundColor(.secondary)
                    Text(stalledFor >= 2 ? String(format: "STALL %.0fs", stalledFor) : String(format: "%.1f", fps))
                        .foregroundColor(stalledFor >= 2 ? .red : fpsColor)
                        .frame(width: 56, alignment: .trailing)
                    pacingPill
                    if CaptureTool.shown { capturePill }
                    ecoPill
                    fencePill
                    memoryPill
                    thermalPill
                }
                .font(.system(.caption, design: .monospaced))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.55))
                .cornerRadius(6)
            } else {
                Circle()
                    .fill(memoryLowNow ? Color.orange : Color.black.opacity(0.3))
                    .frame(width: 12, height: 12)
            }
        }
        .onTapGesture { visible.toggle() }
        .onAppear { startTimers() }
        .onDisappear { stopTimers() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            memoryWarningUntil = CFAbsoluteTimeGetCurrent() + 10
            memoryWarning = true
        }
    }

    /// Pacing pill, cycles 60 → MAX(n) → RAW → 30 → 40 → 60. Shared by the wide
    /// (portrait) and compact (landscape bar) overlay variants.
    ///   60: presents paced to exactly 60Hz.
    ///   MAX(n): free-run to display refresh; n = current cap
    ///     (120 = ProMotion; 60 = thermal/LPM capped).
    ///   RAW: game unthrottled (frame-skip mailbox) — FPS readout =
    ///     raw stack throughput.
    ///   30: presents paced to exactly 30Hz — device feedback (2026-09-15)
    ///     asked for a cap below 60 (thermal/battery headroom); appended
    ///     rather than reordering the existing three so a saved/expected
    ///     cycle position never silently changes meaning. Offered only when
    ///     DXMT has the 30 cap (ProMotionIntent.has30Cap); else RAW → 60.
    ///   40: presents paced to 40Hz on a 120Hz panel, offered only when DXMT
    ///     has the 40 cap (ProMotionIntent.has40Cap).
    private var pacingPill: some View {
        Text(pillLabel)
            .foregroundColor(pillColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 4)
                .stroke(pillColor, lineWidth: 1))
            .onTapGesture {
                vsyncMode = Self.nextVsyncMode(vsyncMode)
                fputs("[hud] tap fps-cap -> \(pillLabel(for: vsyncMode))\n", stderr)
                ThermalPacing.shared.userChose()
                madeira_set_vsync_locked(vsyncMode)
                if !ObeliskLinuxSession.shared.isGameSession { ProMotionIntent.apply(mode: vsyncMode) }
            }
    }

    private static func nextVsyncMode(_ mode: Int32) -> Int32 {
        switch mode {
        case 1: return 0    // 60 -> MAX
        case 0: return 2    // MAX -> RAW
        case 2: return ProMotionIntent.has30Cap ? 3 : ProMotionIntent.has40Cap ? 4 : 1   // RAW -> 30, 40 or 60
        case 3: return ProMotionIntent.has40Cap ? 4 : 1   // 30 -> 40 (when offered) or 60
        default: return 1   // 40 -> 60
        }
    }

    /// ml1098: one tap = capture the next frame (every render pass's attachments
    /// to Documents/capture/, plus the full draw-dump in the log). The pill
    /// flashes for a second so a tap is visibly taken.
    @State private var captureFlash = false
    @State private var captureRefused = false   // capture-dx12-note: not a Direct3D game
    private var capturePill: some View {
        Text(captureRefused ? "DX only" : "CAP")
            .foregroundColor(captureFlash ? .black : .cyan)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(captureFlash ? Color.cyan : Color.clear)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.cyan, lineWidth: 1))
            .onTapGesture {
                if MadeiraConfig.flag("MADEIRA_CAPTURE_DX12_NOTE") && madeira_capture_ready() == 0 {
                    LogStore.shared.log("[capture] not taken: no Direct3D 9-12 frame in the last 5 s")
                    captureRefused = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { captureRefused = false }
                    return
                }
                madeira_capture_request(1)
                captureFlash = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { captureFlash = false }
            }
    }

    /// ml1133: ECO. The SoC clamps the CPU clock once ~250 J of CPU energy has
    /// been spent above ~2.3 W, and a loading screen at full clock spends nearly
    /// all of it before gameplay starts. ECO on = guest threads run at a low QoS
    /// class (efficiency cores, lower clocks): loading is slower but keeps the
    /// budget for gameplay. Turn it off once in game. Green = on.
    @State private var ecoOn = madeira_get_eco() != 0
    private var ecoPill: some View {
        Text("ECO")
            .foregroundColor(ecoOn ? .black : .green)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(ecoOn ? Color.green : Color.clear)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.green, lineWidth: 1))
            .onTapGesture {
                ecoOn.toggle()
                madeira_set_eco(ecoOn ? 1 : 0)
            }
    }

    /// ml1136: GPU encoder-sync mode, switchable live for in-place A/B tests.
    /// F1 = every encoder waits for the one before (accurate, default),
    /// F6 = barrier-driven, F5 = render passes wait at the fragment stage,
    /// F0 = no fences at all (diagnostic ceiling; expect flicker).
    // ml1137: the overlay view is recreated on layout changes, which reset a plain
    // @State to the config value (ph-rdr93: taps re-requested F6 three times).
    // The mode lives in a static so it survives, and @State mirrors it for redraws.
    @State private var fenceMode: Int = FPSOverlayFenceMode.current
    private var fencePill: some View {
        let color: Color = fenceMode == 1 ? .white : fenceMode == 6 ? .purple : fenceMode == 5 ? .blue : .red
        return Text("F\(fenceMode)")
            .foregroundColor(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(color, lineWidth: 1))
            .onTapGesture {
                fenceMode = FPSOverlayFenceMode.current
                fenceMode = fenceMode == 1 ? 6 : fenceMode == 6 ? 5 : fenceMode == 5 ? 0 : 1
                FPSOverlayFenceMode.current = fenceMode
                madeira_set_fence_mode(Int32(fenceMode == 0 ? 7 : fenceMode))
            }
    }

    @ViewBuilder
    private var thermalPill: some View {
        if thermalState == .serious || thermalState == .critical {
            let isCritical = thermalState == .critical
            Text(isCritical ? "CRIT" : "HOT")
                .foregroundColor(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(isCritical ? Color.red : Color.orange)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(isCritical ? Color.red : Color.orange, lineWidth: 1))
        }
    }

    /// The jetsam warning: iOS ends Madeira at its memory limit (memLimitMB) and sends a memory warning before that
    /// (in the logs at about 670 to 820 MB left). True from 384 MB of headroom (memColor's
    /// orange and red tiers) and for 10 s after an iOS memory warning. The collapsed dot
    /// turns orange too, so the warning shows when the readout is hidden.
    private var memoryLowNow: Bool { Self.lowMemPillEnabled && (memoryWarning || (memMB > 0 && memHeadroomMB <= 384)) }

    /// Off with `env.MADEIRA_LOW_MEM_PILL = 0`.
    private static var lowMemPillEnabled: Bool { SteamSignIn.flag("MADEIRA_LOW_MEM_PILL", default: true) }

    @ViewBuilder
    private var memoryPill: some View {
        if memoryLowNow {
            let critical = memMB > 0 && memHeadroomMB <= 128
            Text(critical ? "MEM!" : "LOW MEM")
                .foregroundColor(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(critical ? Color.red : Color.orange)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(critical ? Color.red : Color.orange, lineWidth: 1))
                .accessibilityLabel("Memory is low. iOS may close Madeira.")
        }
    }

    private func pillLabel(for mode: Int32) -> String {
        switch mode {
        case 1: return "60"
        case 3: return "30"
        case 4: return "40"
        case 0: return "MAX(\(UIScreen.main.maximumFramesPerSecond))"
        default: return "RAW"
        }
    }

    private var pillLabel: String { pillLabel(for: vsyncMode) }

    private var pillColor: Color {
        switch vsyncMode {
        case 1: return .cyan
        case 3, 4: return .indigo
        case 0: return .pink
        default: return .orange
        }
    }

    private var fpsColor: Color {
        if fps >= 50 { return .green }
        if fps >= 30 { return .yellow }
        if fps >= 1  { return .orange }
        if fps > 0   { return Color(red: 1.0, green: 0.4, blue: 0.2) }
        return .secondary
    }

    private func startTimers() {
        stopTimers()
        let now = CFAbsoluteTimeGetCurrent()
        let c = ObeliskLinuxSession.sessionShownFrames()
        samples = [(now, c)]
        presentCount = c
        vsyncMode = madeira_get_vsync_locked()
        if !ObeliskLinuxSession.shared.isGameSession { ProMotionIntent.apply(mode: vsyncMode) }

        // 100ms sampling — keeps the buffer fresh
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            let t = CFAbsoluteTimeGetCurrent()
            let cur = ObeliskLinuxSession.sessionShownFrames()
            // ml1304: only a changing counter means the title is drawing.
            if cur != presentCount { lastPresentAt = Date() }
            stalledFor = madeiraFPSStallOn ? (lastPresentAt.map { Date().timeIntervalSince($0) } ?? 0) : 0
            samples.append((t, cur))
            if samples.count > bufferCapacity { samples.removeFirst() }
            presentCount = cur
        }

        // 250ms display refresh — computes adaptive-window FPS
        memMB = readFootprintMB()
        memHeadroomMB = readHeadroomMB(footprintMB: memMB)
        displayTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            fps = computeAdaptiveFPS()
            // ml606: piggybacks on the existing tick, so it costs one extra
            // task_info per 250ms and no additional SwiftUI invalidation.
            memMB = readFootprintMB()
            memHeadroomMB = readHeadroomMB(footprintMB: memMB)
            thermalState = ProcessInfo.processInfo.thermalState
            if memoryWarning && CFAbsoluteTimeGetCurrent() > memoryWarningUntil { memoryWarning = false }
        }
    }

    private func stopTimers() {
        timer?.invalidate()
        timer = nil
        displayTimer?.invalidate()
        displayTimer = nil
    }

    /// Compute FPS over an adaptive window: starting from the newest sample,
    /// walk backwards until the window holds ≥3 presents AND spans ≥1s (or we
    /// hit buffer start). The 1s minimum matters: with 100ms sampling, a
    /// short window quantizes the readout to presents/0.2s = multiples of
    /// 5.0 — at a true ~19 FPS it displayed a rock-steady "20.0" (4 presents
    /// per 0.2s) with "dips" to 15.0, which read as an artificial frame lock
    /// (2026-07-04, cost a day of pacing-hunt confusion). ≥1s gives 1-FPS
    /// resolution; still responsive for a debug readout.
    private func computeAdaptiveFPS() -> Double {
        guard samples.count >= 2 else { return 0 }
        let latest = samples.last!
        // Walk backwards
        var oldest = samples[0]
        for i in (0..<samples.count).reversed() {
            let candidate = samples[i]
            let delta = latest.c &- candidate.c
            let span = latest.t - candidate.t
            if delta >= 3 && span >= 1.0 {
                oldest = candidate
                break
            }
            oldest = candidate
        }
        let dt = latest.t - oldest.t
        let dc = latest.c &- oldest.c
        guard dt > 0.0001 else { return 0 }
        return Double(dc) / dt
    }
}

/// ml1137: process-wide fence-mode display state for the overlay pill.
enum FPSOverlayFenceMode {
    static var current: Int = Int(MadeiraConfig.gameValue("fence-chain") ?? MadeiraConfig.get("fence-chain") ?? "1") ?? 1
}
