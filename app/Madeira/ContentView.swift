import SwiftUI
import UIKit
import QuartzCore
import Metal
import os.log

// 2026-07-03 window-hosted Metal layer.
//
// The presenting CAMetalLayer must NOT be a SwiftUI-hosted view's backing
// layer: on iOS 26/27, SwiftUI's hosting intermittently routes such layers
// through an indirect/snapshot path where direct Metal presentations are
// silently dropped — presented drawables complete with presentedTime==0
// (measured), the screen freezes on stale content, and only full-tree
// re-renders (screenshots) reveal new frames. Which path a given run gets
// appeared random — the "sometimes rendering starts at present #9,
// sometimes never" lottery.
//
// So the layer now lives in MetalHostView, a raw UIView added directly to
// the UIWindow (classic game setup, no SwiftUI management). The SwiftUI-
// hosted MetalBackedView remains as a transparent layout placeholder that
// tracks geometry and handles touch input. The host view sits on top of
// the window but has interaction disabled, so touches fall through to the
// SwiftUI hierarchy (and thus to the placeholder's touch handlers).

/// Raw window-level host for the presenting CAMetalLayer.
final class MetalHostView: UIView {
    // Process-lifetime singleton. The CAMetalLayer is registered with DXMT's
    // swapchain exactly once; if the host were recreated on view teardown
    // (rotation, re-attach) DXMT would keep presenting to the DEAD layer —
    // black surface both ways (2026-07-05 landscape regression). One host,
    // one layer, forever; only its FRAME is re-parented/resized.
    static let shared = MetalHostView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))

    override class var layerClass: AnyClass { return CAMetalLayer.self }
    var metalLayer: CAMetalLayer { return layer as! CAMetalLayer }
    override init(frame: CGRect) {
        super.init(frame: frame)
        GamepadEventClaim.install(on: self)
        isUserInteractionEnabled = false   // touches fall through to SwiftUI
        backgroundColor = .black
        contentScaleFactor = UIScreen.main.scale
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        #if !MADEIRA_WEB_ENGINE
        // 2026-07-03 MeloNX trick: displaySyncEnabled is macOS-public but
        // exists as PRIVATE API on iOS. Disabling it takes our presents out
        // of the display-sync scheduling machinery — the thing that has been
        // silently dropping them (presentedTime==0 on all but occasional
        // frames) at our sub-1Hz game present cadence. MeloNX (shipping
        // Switch emulator) sets exactly this pair on its layer.
        // ml2021 A/B (env.MADEIRA_DISPLAY_SYNC = 1): leave the layer in display-sync
        // scheduling. Log 74 ran a 32-bit title with the 120 Hz link honoured (the link
        // itself ticked at 120 Hz) and still parked 18-72 ms a frame in nextDrawable with
        // the GPU idle; a layer taken OUT of display sync is one of the two remaining
        // suspects for drawables that come back late (the other is MADEIRA_PROMOTE_KICK).
        let syncSel = NSSelectorFromString("setDisplaySyncEnabled:")
        if MadeiraConfig.flag("MADEIRA_DISPLAY_SYNC", fallback: false) {
            LogStore.shared.log("MetalLayer: displaySyncEnabled left on (env.MADEIRA_DISPLAY_SYNC = 1)")
        } else if metalLayer.responds(to: syncSel) {
            metalLayer.perform(syncSel, with: NSNumber(value: false))
            LogStore.shared.log("MetalLayer: displaySyncEnabled=false (private API, MeloNX pattern)")
        }
        /* ml651: was hardcoded 60, which contradicted everything around it —
         * FPSOverlay asks the display link for CAFrameRateRange(preferred: 120)
         * while this declared the surface a 60Hz one. Track the screen instead.
         *
         * ⚠️ HYPOTHESIS, NOT A DIAGNOSIS. displaySyncEnabled=false directly above
         * takes our presents out of display-sync scheduling, so this nominal
         * value may well be inert. It is one line and it removes a genuine
         * contradiction; if the A/B shows nothing, the cap is elsewhere and we
         * have eliminated it rather than argued about it. */
        let fpsSel = NSSelectorFromString("setNominalFramesPerSecond:")
        if metalLayer.responds(to: fpsSel) {
            let hz = UIScreen.main.maximumFramesPerSecond
            metalLayer.perform(fpsSel, with: hz as NSNumber)
            LogStore.shared.log("MetalLayer: ml651 nominalFPS=\(hz) (was hardcoded 60; "
                                + "display link asks preferred=120)")
        }
        #else
        #if SIDELOAD   // (interfaces Apple doesn't document: docs/WEB_ENGINE.md)
        // 2026-07-03 MeloNX trick: displaySyncEnabled is macOS-public but
        // exists as PRIVATE API on iOS. Disabling it takes our presents out
        // of the display-sync scheduling machinery — the thing that has been
        // silently dropping them (presentedTime==0 on all but occasional
        // frames) at our sub-1Hz game present cadence. MeloNX (shipping
        // Switch emulator) sets exactly this pair on its layer.
        // ml2021 A/B (env.MADEIRA_DISPLAY_SYNC = 1): leave the layer in display-sync
        // scheduling. Log 74 ran a 32-bit title with the 120 Hz link honoured (the link
        // itself ticked at 120 Hz) and still parked 18-72 ms a frame in nextDrawable with
        // the GPU idle; a layer taken OUT of display sync is one of the two remaining
        // suspects for drawables that come back late (the other is MADEIRA_PROMOTE_KICK).
        let syncSel = NSSelectorFromString("setDisplaySyncEnabled:")
        if MadeiraConfig.flag("MADEIRA_DISPLAY_SYNC", fallback: false) {
            LogStore.shared.log("MetalLayer: displaySyncEnabled left on (env.MADEIRA_DISPLAY_SYNC = 1)")
        } else if metalLayer.responds(to: syncSel) {
            metalLayer.perform(syncSel, with: NSNumber(value: false))
            LogStore.shared.log("MetalLayer: displaySyncEnabled=false (private API, MeloNX pattern)")
        }
        /* ml651: was hardcoded 60, which contradicted everything around it —
         * FPSOverlay asks the display link for CAFrameRateRange(preferred: 120)
         * while this declared the surface a 60Hz one. Track the screen instead.
         *
         * ⚠️ HYPOTHESIS, NOT A DIAGNOSIS. displaySyncEnabled=false directly above
         * takes our presents out of display-sync scheduling, so this nominal
         * value may well be inert. It is one line and it removes a genuine
         * contradiction; if the A/B shows nothing, the cap is elsewhere and we
         * have eliminated it rather than argued about it. */
        let fpsSel = NSSelectorFromString("setNominalFramesPerSecond:")
        if metalLayer.responds(to: fpsSel) {
            let hz = UIScreen.main.maximumFramesPerSecond
            metalLayer.perform(fpsSel, with: hz as NSNumber)
            LogStore.shared.log("MetalLayer: ml651 nominalFPS=\(hz) (was hardcoded 60; "
                                + "display link asks preferred=120)")
        }
        #endif
        #endif
        UIApplication.shared.isIdleTimerDisabled = true
        // Set once so DXMT's swapchain setup never blocks on a zero-sized
        // layer. After this, DXMT's setProps is the ONLY drawableSize
        // writer — per-layout rewrites from the app were a second writer
        // fighting it (pool churn on every SwiftUI layout pass).
        metalLayer.drawableSize = CGSize(width: 800, height: 600)
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Touches on the game view outside the on-screen controls reach the program as
/// a mouse. Some games (Dark Souls Remastered) switch to keyboard and mouse
/// prompts on any mouse event and then ignore the controller, so a stray tap
/// next to a touch button costs the player the controller. MADEIRA_TOUCH_MOUSE
/// (madeira.cfg `env.NAME`, else the process environment): "1" always sends
/// them (the previous behaviour), "0" never does, and by default they are not
/// sent while the landscape overlay shows at least one controller mapping,
/// unless touch is set to work as a trackpad. A hardware mouse or trackpad is
/// not affected.
///
/// madeira-bcd: the game's own file (Game details › This game's config) is
/// read first, as for the pad mode, so a per-game line applies. And by
/// default a desktop (Dock) session keeps touches as the mouse: there the
/// pointer is how windows are used. Build 433, Grand Theft Auto V through the
/// Rockstar Games Launcher: with the Xbox layout shown every tap on the game
/// was dropped, so its window never got the click that would also have
/// brought it to the front (log 2026-10-07 19:27).
@MainActor enum TouchMouseGate {
    enum Mode: String { case auto, on, off }
    static let mode: Mode = {
        let v = MadeiraConfig.gameValue("env.MADEIRA_TOUCH_MOUSE")
            ?? MadeiraConfig.get("env.MADEIRA_TOUCH_MOUSE")  // 1: touches always reach the program as a mouse, 0: never; default: not while touch controller mappings are shown
            ?? ProcessInfo.processInfo.environment["MADEIRA_TOUCH_MOUSE"]
        let m: Mode = v == "1" ? .on : (v == "0" ? .off : .auto)
        LogStore.shared.log("[touch-mouse] mode=\(m.rawValue)")
        return m
    }()
    /// Set by TouchControlsOverlay.configureGamepad: the landscape overlay is
    /// visible, not editing, and has at least one controller mapping.
    static var padOverlay = false
    static func suppressing(touchpad: Bool, desktop: Bool) -> Bool {
        switch mode {
        case .on: return false
        case .off: return true
        case .auto: return padOverlay && !touchpad && !desktop
        }
    }
}

// SwiftUI-hosted placeholder: geometry + touch input only.
final class MetalBackedView: UIView {
    private static var layerRegistered = false

    // Hardware keyboard bridge: the view becomes first responder so the iOS
    // software keyboard appears, and each typed character is forwarded to
    // Wine as a virtual-key sequence (winios_post_key → send_hardware_message
    // → WM_KEYDOWN/WM_CHAR). Lets the user type into Windows dialogs (e.g.
    // Run) directly instead of relying on the browse list.
    static weak var keyboardTarget: MetalBackedView?
    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? {
        let command = UIKeyCommand(input: "v", modifierFlags: .command, action: #selector(paste(_:)))
        command.wantsPriorityOverSystemBehavior = true
        return [command]
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return HardwareInput.shared.canPaste && UIPasteboard.general.hasStrings }
        return super.canPerformAction(action, withSender: sender)
    }
    override func paste(_ sender: Any?) {
        HardwareInput.shared.pasteClipboard()
    }

    static func toggleKeyboard() {
        guard let v = keyboardTarget else { return }
        if v.isFirstResponder { v.resignFirstResponder() }
        else { v.becomeFirstResponder() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        GamepadEventClaim.install(on: self)
        // Multi-touch REQUIRED: with it off, a fast double-tap's second
        // touch (landing before the first lift is processed) is silently
        // swallowed — drag-arm never fired (2026-07-06). Two-finger
        // scroll/right-click need it too.
        self.isMultipleTouchEnabled = true
        self.isUserInteractionEnabled = true
        self.backgroundColor = .clear
        // Hardware mouse/trackpad: hide the system pointer over the surface and
        // carry indirect-pointer motion (HardwareInput.swift). No-op with
        // MADEIRA_HWINPUT=0.
        PointerFallback.install(on: self)
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        GamepadEventClaim.install(on: self)
        PointerFallback.install(on: self)
    }

    // Visibility-stall postmortem (2026-07-03): the intermittent "presents
    // count but the screen stays black until a bg/fg or screenshot" state
    // was probed exhaustively — drawable leaks, present pacing, panel idle,
    // SwiftUI hosting, display-sync, CADisplayLink, transaction nudges and
    // view re-attach kicks were all eliminated (none changed it; only true
    // scene-level lifecycle events land pending frames, ~1-2 each). The one
    // robust correlate is present cadence: 60 FPS content always displays,
    // ~1 FPS content mostly doesn't. Resolution path: raise game FPS (perf
    // work), with a steady-rate re-present in DXMT as fallback insurance.

    /// The guest surface's size in guest pixels: the virtual monitor win32u
    /// reports right now (GuestDisplay.swift). A game's ChangeDisplaySettings
    /// really resizes it, so it is read back on every use rather than taken
    /// from MADEIRA_SCREEN_W/H once; a mode change re-lays-out through
    /// `observeModeChanges`. It is 1024x768 unless a session chose otherwise.
    func guestSize() -> CGSize {
        if ObeliskLinuxSession.shared.isGameSession { return ObeliskLinuxSession.shared.desktopSize }
        Self.observeModeChanges()
        var w: Int32 = 0, h: Int32 = 0
        winios_screen_size(&w, &h)
        guard w > 0, h > 0 else { return CGSize(width: 1024, height: 768) }
        return CGSize(width: CGFloat(w), height: CGFloat(h))
    }

    /// Windows screen coordinates represented by the fullscreen game layer.
    /// A windowed game's client can be smaller than its rendered backbuffer.
    func pointerRect() -> CGRect {
        if ObeliskLinuxSession.shared.isGameSession { return CGRect(origin: .zero, size: guestSize()) }
        var x: Int32 = 0, y: Int32 = 0, w: Int32 = 0, h: Int32 = 0
        if winios_game_client_rect(&x, &y, &w, &h) != 0 {
            return CGRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h))
        }
        return CGRect(origin: .zero, size: guestSize())
    }

    /// The layout used for the presented layer and for touch mapping: a
    /// library session's Aspect & scaling choice (LibraryModel.displayMode);
    /// Fit everywhere else, which is what the developer interface always did.
    private func effectiveDisplayMode() -> DisplayMode {
        let library = LibraryModel.shared
        return library.current != nil ? library.displayMode : .fit
    }

    /// The presented drawable's size, or `.zero` until this session has
    /// presented into it (before that it is the 800x600 seed or the last
    /// session's size, and Aspect would letterbox against the wrong shape).
    private func drawableAspect() -> CGSize {
        if ObeliskLinuxSession.shared.isGameSession { return ObeliskLinuxSession.shared.desktopSize }
        guard madeira_frame_count() != Self.presentCountAtLaunch else { return .zero }
        let d = MetalHostView.shared.metalLayer.drawableSize
        return (d.width > 0 && d.height > 0) ? d : .zero
    }

    /// The present counter when the current library session started (see
    /// drawableAspect); LibraryModel.begin sets it.
    static var presentCountAtLaunch: UInt64 = 0
    /// (no-input-hint) When a finger last came down on the game.
    static var lastTouchDown = Date.distantPast

    /// The rect (view-local points) the guest surface occupies. The
    /// window-level host view gets THIS frame, not our full bounds, and touch
    /// mapping uses the same rect, so letterboxing, cropping and stretching
    /// never skew input.
    private func gameRect() -> CGRect {
        let r = GameSurfaceLayout.rect(guest: guestSize(), aspect: drawableAspect(),
                                       bounds: bounds, mode: effectiveDisplayMode())
        let base = CGRect(x: r.minX, y: r.minY, width: max(r.width, 1), height: max(r.height, 1))
        return ExternalDisplay.active ? base : Magnifier.shared.state.rect(base: base)   // (magnifier) at 1x, the default, base itself
    }

    private static var drawableObservation: NSKeyValueObservation?
    private static var pendingSettle: DispatchWorkItem?
    private static var lastApplied = ""

    /// Sizes the presented layer's host view to gameRect(). `[display] apply`
    /// is logged when the result changes.
    private func applyDisplayMode(reason: String) {
        guard let w = window else { return }
        let r = gameRect()
        let host = MetalHostView.shared
        if !ExternalDisplay.active { host.frame = convert(r, to: w) }
        if ObeliskLinuxSession.shared.isGameSession, let desktop = ObeliskLinuxSession.shared.desktopLayer() {
            // The process-lifetime raw window host owns the presenting WSD layer.
            // SwiftUI placeholders may disappear without detaching a new owner's layer.
            if desktop.superlayer !== host.layer { host.layer.addSublayer(desktop) }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            desktop.frame = host.bounds
            desktop.contentsScale = w.screen.scale
            CATransaction.commit()
        }
        // The desktop compositor lays the guest display out in the same rect,
        // so Aspect / Fill / Stretch / Fit apply to desktop sessions as well.
        winios_set_desktop_rect(r.minX - bounds.minX, r.minY - bounds.minY, r.width, r.height, 1)
        let guest = guestSize(), mode = effectiveDisplayMode()
        let line = String(format: "mode=%@ guest=%.0fx%.0f bounds=%.0fx%.0f -> rect=(%.0f,%.0f %.0fx%.0f)",
                          mode.rawValue, guest.width, guest.height, bounds.width, bounds.height,
                          r.minX, r.minY, r.width, r.height)
        if line != Self.lastApplied {
            Self.lastApplied = line
            fputs("[display] apply reason=\(reason) \(line)\n", stderr)
        }
    }

    /// Re-applies the layout to the live view now and once more ~0.3 s later:
    /// UIKit reports pre-rotation bounds while a rotation is still animating,
    /// and DXMT may not have published the new drawable size yet. A burst of
    /// triggers collapses into one trailing re-apply.
    static func refreshDisplayMode(reason: String = "refresh") {
        if Hunt2SessionScreen.on { MainActor.assumeIsolated { ExternalDisplay.layOut() } }   // (hunt2-session-screen) the TV's picture first
        keyboardTarget?.applyDisplayMode(reason: reason)
        pendingSettle?.cancel()
        let item = DispatchWorkItem { keyboardTarget?.applyDisplayMode(reason: "settle:\(reason)") }
        pendingSettle = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    /// Guest mode changes (IOSDisplayShim posts them on the main queue) and
    /// device rotation re-lay-out the surface. Idempotent, app lifetime.
    private static let observers: [NSObjectProtocol] = [
        NotificationCenter.default.addObserver(forName: .MadeiraDisplayModeChanged, object: nil, queue: .main) { _ in
            MetalBackedView.refreshDisplayMode(reason: "mode-changed")
        },
        NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { _ in
            MetalBackedView.refreshDisplayMode(reason: "orientation")
        },
    ]
    static func observeModeChanges() { _ = observers }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let w = window else { return }   // detach: leave the host be
        MetalBackedView.keyboardTarget = self  // keyboard button targets the live view
        // SwiftUI ancestors attach gesture recognizers that can delay or
        // cancel raw touch delivery (double-tap timing is exactly what
        // they punish). Defuse them for our subtree.
        var v: UIView? = self
        while let s = v {
            s.gestureRecognizers?.forEach {
                $0.cancelsTouchesInView = false
                $0.delaysTouchesBegan = false
                $0.delaysTouchesEnded = false
            }
            v = s.superview
        }
        installPencilMouse()
        let host = MetalHostView.shared
        if host.superview !== w && !ExternalDisplay.active {
            host.removeFromSuperview()
            w.addSubview(host)
        }
        applyDisplayMode(reason: "attach")
        // S2 desktop mode: the winios compositor renders the wine virtual
        // desktop aspect-fit inside THIS placeholder's area, exactly like
        // the games' Metal layer — never over the whole phone screen.
        let full = convert(bounds, to: w)
        winios_set_compositor_frame(full.minX, full.minY, full.width, full.height)
        if !Self.layerRegistered && !ObeliskLinuxSession.shared.isGameSession {
            Self.layerRegistered = true
            madeira_display_set_layer(host.metalLayer)
            // DXMT writes drawableSize off the main thread; Aspect and Fill
            // height follow it, so a change re-lays-out on the main queue.
            Self.drawableObservation = host.metalLayer.observe(\.drawableSize, options: [.new]) { _, _ in
                DispatchQueue.main.async { MetalBackedView.refreshDisplayMode(reason: "drawable") }
            }
            LogStore.shared.log("MetalLayer registered with DXMT shim (window-hosted singleton)", level: .success)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let w = window {
            applyDisplayMode(reason: "layout")
            let full = convert(bounds, to: w)
            winios_set_compositor_frame(full.minX, full.minY, full.width, full.height)
        }
    }

    // Map a touch in view-local points to guest pixels through the same
    // GameSurfaceLayout math that sizes the presented layer, then post to
    // winios.drv. Off-surface touches (letterbox, Fill's cropped margin)
    // clamp to the nearest edge.
    private func mapTouch(_ touch: UITouch) -> (Int32, Int32) {
        mapPoint(touch.location(in: self))
    }

    /// Same mapping for any point (a multi-finger midpoint, a touch's down
    /// point). In a desktop session the compositor letterboxes the desktop in
    /// its own frame, so it does the mapping.
    func mapPoint(_ p: CGPoint) -> (Int32, Int32) {
        if desktopMode {
            let w = convert(p, to: nil)
            var px: Int32 = 0, py: Int32 = 0
            _ = winios_desktop_point_from_window(Double(w.x), Double(w.y), &px, &py)
            Self.cursor = CGPoint(x: CGFloat(px), y: CGFloat(py))   // keep the trackpad cursor in step
            return (px, py)
        }
        let client = pointerRect()
        let g = GameSurfaceLayout.map(point: p, guest: client.size, bounds: gameRect(), mode: .stretch)
        return (Int32(client.minX + g.x), Int32(client.minY + g.y))
    }

    // ==================================================================
    // Touch pointer mode (InputSettings.touchMode), in direct and desktop
    // sessions alike:
    //   one-finger tap        — left click where the finger is
    //   hold (0.25 s) or move — left button down at the touch point, drag, lift
    //   two / three-finger tap — right / middle click at the fingers' midpoint
    //   two-finger drag       — scroll wheel
    // The drawn cursor jumps to the finger at once; nothing is posted until
    // the gesture resolves, so a multi-finger tap never leaves a stray click.
    // ==================================================================
    private var tmDownPoints: [ObjectIdentifier: CGPoint] = [:]
    private var tmGestureDownPoint = CGPoint.zero
    private var tmPeak = 0
    private var tmResolved = false
    private var tmDragTouch: UITouch?
    private var tmSlopBroken = false
    private var tmGeneration = 0
    private var tmTwoFingerLastY: CGFloat = 0
    private var tmScrollAccum: CGFloat = 0
    private static let tmHoldDelay: TimeInterval = 0.25
    private static let tmSlop: CGFloat = 10
    private let F_MDOWN: UInt32 = 0x20, F_MUP: UInt32 = 0x40

    private var touchPointerMode: Bool { InputSettings.shared.touchMode }

    private func tmResetGesture() {
        tmDownPoints.removeAll()
        tmGestureDownPoint = .zero
        tmPeak = 0
        tmResolved = false
        tmDragTouch = nil
        tmSlopBroken = false
        tmGeneration += 1
        tmTwoFingerLastY = 0
        tmScrollAccum = 0
    }

    /// Midpoint of every finger's down point this gesture.
    private func tmMidpoint() -> CGPoint {
        guard !tmDownPoints.isEmpty else { return tmGestureDownPoint }
        let pts = Array(tmDownPoints.values)
        let n = CGFloat(pts.count)
        return CGPoint(x: pts.reduce(0) { $0 + $1.x } / n, y: pts.reduce(0) { $0 + $1.y } / n)
    }

    private func tmCommitDrag(_ t: UITouch) {
        guard !tmResolved else { return }
        tmResolved = true
        tmDragTouch = t
        let (x, y) = mapPoint(tmGestureDownPoint)
        flushTapUp()
        postSurfaceTouchDown(x, y)
    }

    /// Right/middle click at a guest position: winios_post_touch_* are
    /// left-button only, so these go through winios_pointer with ABSOLUTE.
    private func tmAbsoluteClick(down: UInt32, up: UInt32, at p: CGPoint) {
        let (x, y) = mapPoint(p)
        tapClick(pre: premoveAt(x, y),
                 down: { $0.postSurfacePointer(x, y, down | $0.F_ABS) },
                 up: { $0.postSurfacePointer(x, y, up | $0.F_ABS) })
    }

    // tap-click-hold: a tap click (Touch mode tap, trackpad tap, two- and
    // three-finger taps, Pencil squeeze) sent its press and release back to
    // back, in the same microsecond. A game that samples the mouse once per
    // frame never sees the button down: in Dave the Diver (Unity, reads the
    // mouse by raw input) a Touch-mode tap moved the pointer onto "Settings"
    // and highlighted it, but nothing opened (0.2.97 log 2026-11-24 10:00:
    // `post_touch_down x=576 y=556` and `post_touch_up x=576 y=556` on
    // adjacent lines). The release is now held back for the same minimum
    // hold the on-screen keys use (env.MADEIRA_TOUCH_KEY_MIN_HOLD_MS, 60 ms
    // by default). Off: `env.MADEIRA_TAP_CLICK_HOLD = 0` (game config or
    // madeira.cfg) sends the release at once, as before.
    private var pendingTapUp: ((MetalBackedView) -> Void)?
    private var tapUpToken = 0
    private static var tapHoldLogged = 0

    private static func tapClickHold() -> Double {
        let on = MadeiraConfig.gameValue("env.MADEIRA_TAP_CLICK_HOLD").map { $0 != "0" }
            ?? MadeiraConfig.flag("MADEIRA_TAP_CLICK_HOLD")
        return on ? TouchControlButton.minimumHold : 0
    }

    /// Press now, release after the minimum hold. A release still held back
    /// is sent first, so presses and releases never interleave.
    private func tapClick(pre: ((MetalBackedView) -> Void)? = nil,
                          down: @escaping (MetalBackedView) -> Void, up: @escaping (MetalBackedView) -> Void) {
        flushTapUp()
        let lead = pre == nil ? 0 : Self.tapPremove()
        guard lead > 0, let pre else { pressAndRelease(down: down, up: up); return }
        // tap-premove: the pointer arrives first, the press follows after `lead` seconds.
        pre(self)
        pendingTapDown = down
        pendingTapUp = up
        tapUpToken &+= 1
        let token = tapUpToken
        if Self.tapPremoveLogged < 5 {
            Self.tapPremoveLogged += 1
            fputs("[tap-premove] move first, press after \(Int(lead * 1000)) ms\n", stderr)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + lead) { [self] in
            guard tapUpToken == token, let dn = pendingTapDown, let release = pendingTapUp else { return }
            pendingTapDown = nil
            pendingTapUp = nil
            tapUpToken &+= 1
            pressAndRelease(down: dn, up: release)
        }
    }

    /// tap-premove: a Touch-mode tap sent the pointer jump and the press in ONE event
    /// (`winios_post_touch_down`: MOVE|LEFTDOWN|ABSOLUTE; Dave the Diver 0.2.100 log:
    /// `[rawinput-probe] mouse packet #1 usButtonFlags=0x1 lLastX=576 lLastY=556`), and a
    /// 0.35 s hold on the same spot opened Settings (packet #3: lLastX=0, pointer already
    /// there). Cause unproven; the game may need to see the pointer arrive before the press.
    /// The tap now moves first and presses `env.MADEIRA_TAP_PREMOVE_MS` later (default 80).
    /// Off: `env.MADEIRA_TAP_PREMOVE_MS = 0`.
    private static var tapPremoveLogged = 0

    /// pointer-premove (R-W1): trackpad taps, two-finger right click and Touch-mode
    /// right/middle taps (tmAbsoluteClick) sent the pointer jump and the press back
    /// to back; only the Touch-mode left tap moved first. Off: `env.MADEIRA_POINTER_PREMOVE = 0`
    /// (game config or madeira.cfg). Lead time is the same env.MADEIRA_TAP_PREMOVE_MS.
    private static func pointerPremoveOn() -> Bool {
        MadeiraConfig.gameValue("env.MADEIRA_POINTER_PREMOVE").map { $0 != "0" }
            ?? MadeiraConfig.flag("MADEIRA_POINTER_PREMOVE")
    }
    private func premoveAt(_ x: Int32, _ y: Int32) -> ((MetalBackedView) -> Void)? {
        guard Self.pointerPremoveOn(), !autoLook else { return nil }
        return { $0.postSurfacePointer(x, y, $0.F_MOVE | $0.F_ABS) }
    }
    private static func tapPremove() -> Double {
        let raw = MadeiraConfig.gameValue("env.MADEIRA_TAP_PREMOVE_MS") ?? MadeiraConfig.get("env.MADEIRA_TAP_PREMOVE_MS")
        let ms = raw.flatMap(Double.init) ?? 80
        return max(0, min(ms, 500)) / 1000
    }

    // drag-premove (Balatro, Dec 18; CAUSE UNPROVEN): an Absolute-mode finger-down sent the
    // pointer jump and the left press in ONE event (`winios_post_touch_down`:
    // MOVE|LEFTDOWN|ABSOLUTE), and so did a Touch-mode drag start. A game that works out what is
    // under the pointer once per frame (Balatro picks the card it hovered last frame) sees the
    // press before the pointer has arrived, so a drag only works after a tap has moved the
    // pointer there first (Discord report, Dec 17, 212/215). Now the pointer moves first and the
    // press follows `env.MADEIRA_DRAG_PREMOVE_MS` later; finger moves in between are held and
    // sent after the press. Default 0 = off (the old single event). Same idea as tap-premove.
    private var dragPremoveDown: (Int32, Int32)?
    private var dragPremoveLast: (Int32, Int32)?
    private var dragPremoveToken = 0
    private static var dragPremoveLogged = 0
    private static func dragPremove() -> Double {
        let raw = MadeiraConfig.early("MADEIRA_DRAG_PREMOVE_MS", old: MadeiraConfig.gameValue("env.MADEIRA_DRAG_PREMOVE_MS") ?? MadeiraConfig.get("env.MADEIRA_DRAG_PREMOVE_MS"))   // (early-config-lines) the fix for Balatro is on in the environment only
        let ms = raw.flatMap(Double.init) ?? 0
        return max(0, min(ms, 300)) / 1000
    }
    /// Sends a press still held back by drag-premove (then the last held move). Safe to call any time.
    private func flushDragPremove() {
        guard let down = dragPremoveDown else { return }
        dragPremoveDown = nil
        dragPremoveToken &+= 1
        postSurfaceTouchDown(down.0, down.1)
        if let last = dragPremoveLast { postSurfaceTouchMove(last.0, last.1) }
        dragPremoveLast = nil
    }

    private func pressAndRelease(down: (MetalBackedView) -> Void, up: @escaping (MetalBackedView) -> Void) {
        down(self)
        let hold = Self.tapClickHold()
        if Self.tapHoldLogged < 5 {
            Self.tapHoldLogged += 1
            fputs("[tap-click-hold] release after \(Int(hold * 1000)) ms\n", stderr)
        }
        guard hold > 0 else { up(self); return }
        pendingTapUp = up
        tapUpToken &+= 1
        let token = tapUpToken
        // Strong self: the release must be sent even if the view goes away.
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { [self] in
            guard tapUpToken == token else { return }
            flushTapUp()
        }
    }

    private var pendingTapDown: ((MetalBackedView) -> Void)?

    private func flushTapUp() {
        if let dn = pendingTapDown { pendingTapDown = nil; dn(self) }   // a waiting press goes out before its release
        guard let up = pendingTapUp else { return }
        pendingTapUp = nil
        tapUpToken &+= 1
        up(self)
    }

    // ==================================================================
    // Apple Pencil as a mouse (madeira.cfg or a game's own config:
    // `pencil-mouse = 1`). Off by default.
    //   Pencil touching the glass — already a left press/drag/release through
    //                               the touch paths above, unchanged
    //   Pencil hovering above it  — moves the pointer, no button pressed
    //   Pencil Pro squeeze        — right click where the Pencil is
    // A hovering Pencil is told apart from a mouse or trackpad by its height
    // (UIHoverGestureRecognizer.zOffset > 0), the same test HardwareInput's
    // pointer hover uses to ignore it. Skipped in mouse-look (relative) mode,
    // where the pointer position is not what the program reads.
    // ==================================================================
    private var pencilMouseOn = false
    private var pencilHover: UIHoverGestureRecognizer?
    private var pencilInteraction: UIPencilInteraction?
    private var pencilLastPoint: CGPoint?

    /// Read at every attach, so a game's own `pencil-mouse` line applies to that game.
    private static func pencilMouseWanted() -> Bool {
        let v = MadeiraConfig.gameValue("pencil-mouse") ?? MadeiraConfig.get("pencil-mouse")
        return ["1", "on", "true", "yes"].contains(v ?? "")
    }

    private func installPencilMouse() {
        pencilMouseOn = Self.pencilMouseWanted()
        if pencilHover == nil {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(pencilHovered(_:)))
            addGestureRecognizer(hover)
            pencilHover = hover
            let interaction = UIPencilInteraction()
            interaction.delegate = self
            addInteraction(interaction)
            pencilInteraction = interaction
        }
        if pencilMouseOn {
            LogStore.shared.log("[pencil] the Apple Pencil is a mouse (hover moves the pointer, squeeze: right click)")
        }
    }

    @objc private func pencilHovered(_ g: UIHoverGestureRecognizer) {
        guard pencilMouseOn, !InputSettings.shared.relative else { return }
        // Pencil only: mouse and trackpad hover have no height.
        guard #available(iOS 16.1, *), g.zOffset > 0 else { return }
        guard g.state == .began || g.state == .changed else { return }
        let p = g.location(in: self)
        pencilLastPoint = p
        movePencilPointer(to: p)
    }

    private func movePencilPointer(to p: CGPoint) {
        let (x, y) = mapPoint(p)
        if touchPointerMode { winios_cursor_move(x, y) }   // the drawn cursor follows the Pencil
        if desktopMode {
            postPointer(F_MOVE | F_ABS)                     // mapPoint left the cursor at (x, y)
        } else {
            postSurfacePointer(x, y, F_MOVE | F_ABS)
        }
    }

    fileprivate func pencilSqueezed(at hover: CGPoint?) {
        guard pencilMouseOn, !InputSettings.shared.relative,
              let p = hover ?? pencilLastPoint else { return }
        pencilLastPoint = p
        tmAbsoluteClick(down: F_RDOWN, up: F_RUP, at: p)
    }

    private func touchModeBegan(_ touches: Set<UITouch>) {
        guard !tmResolved else { return }   // a finger joining mid-drag changes nothing
        for t in touches where tmDownPoints[ObjectIdentifier(t)] == nil {
            tmDownPoints[ObjectIdentifier(t)] = t.location(in: self)
        }
        tmPeak = max(tmPeak, tmDownPoints.count)
        if tmDownPoints.count == 1, let t = touches.first {
            tmGestureDownPoint = t.location(in: self)
            let (x, y) = mapPoint(tmGestureDownPoint)
            winios_cursor_move(x, y)
            if Self.dragPremove() > 0 { postSurfaceTouchMove(x, y) }   // drag-premove
            tmGeneration += 1
            let gen = tmGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.tmHoldDelay) { [weak self, weak t] in
                guard let self, let t, self.tmGeneration == gen, !self.tmResolved,
                      self.tmDownPoints.count == 1 else { return }
                self.tmCommitDrag(t)
            }
        } else {
            // A second or third finger: only a multi-finger tap is possible now.
            tmGeneration += 1
        }
    }

    private func touchModeMoved(_ touches: Set<UITouch>, _ event: UIEvent?) {
        let active = activeTouches(event)
        if !tmResolved, tmDownPoints.count == 2, active.count == 2 {
            let avg = avgPoint(active)
            if tmTwoFingerLastY == 0 { tmTwoFingerLastY = avg.y }
            let dy = avg.y - tmTwoFingerLastY
            if abs(dy) > 2 { tmSlopBroken = true }
            tmTwoFingerLastY = avg.y
            tmScrollAccum += dy
            let (mx, my) = mapPoint(avg)
            while tmScrollAccum <= -14 { tmScrollAccum += 14
                postSurfacePointer(mx, my, F_WHEEL, data: UInt32(bitPattern: Int32(-120))) }
            while tmScrollAccum >= 14 { tmScrollAccum -= 14
                postSurfacePointer(mx, my, F_WHEEL, data: UInt32(bitPattern: Int32(120))) }
            return
        }
        for t in touches {
            guard let down = tmDownPoints[ObjectIdentifier(t)] else { continue }
            let p = t.location(in: self)
            if tmResolved {
                guard t === tmDragTouch else { continue }
                let (x, y) = mapPoint(p)
                postSurfaceTouchMove(x, y)
                continue
            }
            guard tmDownPoints.count == 1 else {
                if hypot(p.x - down.x, p.y - down.y) > Self.tmSlop { tmSlopBroken = true }
                continue
            }
            if hypot(p.x - down.x, p.y - down.y) > Self.tmSlop {
                tmSlopBroken = true
                tmCommitDrag(t)                  // button down at the ORIGINAL point
                let (x, y) = mapPoint(p)
                postSurfaceTouchMove(x, y)
            }
        }
    }

    private func touchModeEnded(_ touches: Set<UITouch>, _ event: UIEvent?) {
        if tmResolved, let d = tmDragTouch, touches.contains(d) {
            let (x, y) = mapPoint(d.location(in: self))
            postSurfaceTouchUp(x, y)
            tmResetGesture()
            return
        }
        guard !tmResolved else { return }
        guard activeTouches(event).isEmpty else { return }   // wait for every finger
        let peak = tmPeak, mid = tmMidpoint(), brokeSlop = tmSlopBroken
        tmResetGesture()
        guard !brokeSlop else { return }
        switch peak {
        case 1:
            let (x, y) = mapPoint(mid)
            tapClick(pre: { $0.postSurfaceTouchMove(x, y) },
                     down: { $0.postSurfaceTouchDown(x, y) }, up: { $0.postSurfaceTouchUp(x, y) })
        case 2: tmAbsoluteClick(down: F_RDOWN, up: F_RUP, at: mid)
        case 3: tmAbsoluteClick(down: F_MDOWN, up: F_MUP, at: mid)
        default: break
        }
    }

    private func touchModeCancelled(_ touches: Set<UITouch>) {
        if tmResolved, let d = tmDragTouch, touches.contains(d) {
            let (x, y) = mapPoint(d.location(in: self))
            postSurfaceTouchUp(x, y)   // never leave the button held
            tmResetGesture()
            return
        }
        if !tmResolved { tmResetGesture() }
    }

    // ==================================================================
    // S2 desktop mode: trackpad-style pointer.
    //   one finger move       — cursor moves relative (like a laptop pad)
    //   single tap            — left click
    //   double tap            — double click (two rapid clicks)
    //   double tap + hold     — drag (button held while moving), lift = drop
    //   two-finger drag       — scroll wheel
    //   two-finger tap        — right click
    // Cursor position lives here (desktop px); wine + the rendered arrow
    // follow via winios_pointer / winios_cursor_move.
    // ==================================================================
    // Internal, not private: a hardware mouse moves the same desktop cursor
    // (HardwareInput.followDesktopCursor). ml1157: it starts at the centre of
    // whatever desktop size was launched (static, so it is first read at the
    // first use -- after MADEIRA_SCREEN_* are set).
    static var cursor = CGPoint(
        x: CGFloat(getenv("MADEIRA_SCREEN_W").flatMap { Int(String(cString: $0)) } ?? 960) / 2,
        y: CGFloat(getenv("MADEIRA_SCREEN_H").flatMap { Int(String(cString: $0)) } ?? 540) / 2)
    private var lastPanPoint = CGPoint.zero
    private var touchStartPoint = CGPoint.zero
    private var touchStartTime: TimeInterval = 0
    private var movedBeyondSlop = false
    private var dragActive = false
    private var autoLook = false             // trackpad-auto-look: this touch turns a camera (HardwareInput.programLooks)
    private var dragTouch: UITouch?          // the finger that owns the drag
    private var touchGeneration = 0          // invalidates pending long-press timers
    private var twoFingerActive = false
    private var twoFingerMoved = false
    private var twoFingerStartTime: TimeInterval = 0
    private var lastTwoFingerY: CGFloat = 0
    private var scrollAccum: CGFloat = 0
    // ml641: relative motion is scaled by a float sensitivity, so the integer
    // delta we hand to wine loses a fraction every event. At low sensitivity
    // that truncation is the whole signal — carry the remainder or slow drags
    // simply do nothing.
    private var relCarryX: CGFloat = 0
    private var relCarryY: CGFloat = 0

    private let F_MOVE: UInt32 = 0x1, F_LDOWN: UInt32 = 0x2, F_LUP: UInt32 = 0x4
    private let F_RDOWN: UInt32 = 0x8, F_RUP: UInt32 = 0x10
    private let F_WHEEL: UInt32 = 0x800, F_ABS: UInt32 = 0x8000

    #if MADEIRA_WEB_ENGINE
    /// Whether a finger moves the pointer as on a trackpad. Without a desktop
    /// one is the pointer, where it touches, unless Relative was chosen.
    private var usesTrackpad: Bool { desktopMode || InputSettings.shared.relative }
    #endif
    private var desktopMode: Bool {
        guard let v = getenv("MADEIRA_DESKTOP") else { return false }
        return v.pointee == 49  // '1'
    }
    private func envInt(_ name: String, _ def: Int) -> Int {
        guard let v = getenv(name), let i = Int(String(cString: v)) else { return def }
        return i
    }
    /// trackpad-click-sync: a trackpad press (tap click, long-press drag,
    /// two-finger right click) carried no position, so Wine pressed at ITS
    /// cursor, which nothing had moved yet: the first taps of a Dock session
    /// clicked at (0,0) while the drawn trackpad cursor sat at the centre
    /// (0.2.97 logs Megabonk 21-51-09 / DaveTheDiver 22-04-07:
    /// `drv_post_mouse hwnd=0x0 flags=0x2 x=576 y=400` then
    /// `[srv-input] btn msg=0x201 at (0,0)`). Each press is now preceded by one
    /// absolute move to `Self.cursor`, so it lands where the cursor is drawn.
    /// Off: `env.MADEIRA_TRACKPAD_CLICK_SYNC = 0` (game config or madeira.cfg).
    /// Read at each press (presses are rare), so a game's own line applies
    /// to that game without restarting Madeira.
    private static func trackpadClickSync() -> Bool {
        MadeiraConfig.gameValue("env.MADEIRA_TRACKPAD_CLICK_SYNC").map { $0 != "0" }
            ?? MadeiraConfig.flag("MADEIRA_TRACKPAD_CLICK_SYNC")
    }
    private static var trackpadClickSyncLogged = 0
    /// raw-abs-delta: see postPointer. Default OFF (a raw-mouse 3D game would see its camera jump on a touch-pad
    /// tap); `env.MADEIRA_RAW_ABS_DELTA = 1` in the game's config (Batman: Arkham Asylum) or madeira.cfg turns it on.
    /// Even then it only acts while the program has raw mouse input registered.
    private static func rawAbsDelta() -> Bool {
        MadeiraConfig.gameValue("env.MADEIRA_RAW_ABS_DELTA").map { $0 == "1" }
            ?? MadeiraConfig.flag("MADEIRA_RAW_ABS_DELTA", fallback: false)
    }
    private static var rawAbsDeltaLogged = 0

    private func postPointer(_ flags: UInt32, data: Int32 = 0) {
        if flags & (F_LDOWN | F_RDOWN) != 0, !autoLook, Self.trackpadClickSync() {
            if Self.trackpadClickSyncLogged < 5 {
                Self.trackpadClickSyncLogged += 1
                fputs("[trackpad-click-sync] press at cursor \(Int32(Self.cursor.x)),\(Int32(Self.cursor.y))\n", stderr)
            }
            postSurfacePointer(Int32(Self.cursor.x), Int32(Self.cursor.y), F_MOVE | F_ABS)
            // raw-abs-delta: a program that keeps its own cursor from raw input (Batman: Arkham
            // Asylum) gets a raw packet for the absolute move above only when Wine's cursor
            // was not already there (the server sends x - cursor.x), so the game's cursor can
            // drift from Wine's and the tap misses (183 log: packets #1/#2 lLastX=0 lLastY=0).
            // Re-sync: home it with one big negative step, walk it to the cursor with one
            // positive step, then press.
            if Self.rawAbsDelta(), HardwareInput.shared.readsRawMouse,
               !HardwareInput.shared.hardwareOwnsRelativeMotion {
                let x = Int32(Self.cursor.x), y = Int32(Self.cursor.y)
                if Self.rawAbsDeltaLogged < 5 {
                    Self.rawAbsDeltaLogged += 1
                    fputs("[raw-abs-delta] home then +\(x),\(y) before press\n", stderr)
                }
                postSurfacePointer(-30000, -30000, F_MOVE)
                postSurfacePointer(x, y, F_MOVE)
                postSurfacePointer(x, y, F_MOVE | F_ABS) // put Wine's own cursor back
            }
        }
        // The touch pad's clicks follow the game's "swap left and right buttons".
        postSurfacePointer(Int32(Self.cursor.x), Int32(Self.cursor.y), MouseTuning.current.swapped(flags), data: UInt32(bitPattern: data))
    }

    private func postSurfacePointer(_ x: Int32, _ y: Int32, _ flags: UInt32, data: UInt32 = 0) {
        guard let event = HardwareInput.shared.surfacePointerEvent(x: x, y: y, flags: flags, data: data) else { return }
        SessionInput.pointer(event.x, event.y, event.flags, event.data)
    }

    /// direct-relative-touch: a direct (non-Dock) session with "Relative" pointer mode on
    /// sends finger motion as scaled deltas (sensRel * speed), like the Dock path, instead of
    /// absolute positions. Absolute positions against a game that locks the cursor become huge,
    /// position-dependent deltas that ignore sensRel (player report: finger camera far too
    /// sensitive, sensRel 0.01 no effect). Off: env.MADEIRA_DIRECT_RELATIVE_TOUCH = 0.
    private func directRelativeTouch() -> Bool {
        guard InputSettings.shared.relative else { return false }
        return MadeiraConfig.gameValue("env.MADEIRA_DIRECT_RELATIVE_TOUCH").map { $0 != "0" }
            ?? MadeiraConfig.flag("MADEIRA_DIRECT_RELATIVE_TOUCH")
    }
    private var directRelLast: CGPoint = .zero
    /// The one finger driving a relative camera; decided at touch-down so a mode change mid-touch cannot strand a button.
    private weak var directRelTouch: UITouch?
    /// (hunt-game-fingers) The one finger a direct game's touch follows, and the others down with it, which do nothing until they lift.
    private weak var directOwner: UITouch?
    private var directExtra: Set<ObjectIdentifier> = []
    private func directBegan(_ touches: Set<UITouch>) -> UITouch? {
        guard HuntGameFingers.on else { return touches.first }
        for t in touches { directExtra.remove(ObjectIdentifier(t)) }
        if directOwner == nil || directOwner?.phase == .ended || directOwner?.phase == .cancelled { directOwner = touches.first }
        else { for t in touches { directExtra.insert(ObjectIdentifier(t)) }; return nil }
        for t in touches where t !== directOwner { directExtra.insert(ObjectIdentifier(t)) }
        return directOwner
    }
    private func directTouch(_ touches: Set<UITouch>, lifted: Bool = false) -> UITouch? {
        guard HuntGameFingers.on else { return touches.first }
        let own = touches.first { !directExtra.contains(ObjectIdentifier($0)) }
        if lifted {
            for t in touches { directExtra.remove(ObjectIdentifier(t)) }
            if own != nil { directOwner = nil }
        }
        return own
    }
    /// touch-look-speed: with env.MADEIRA_TOUCH_ACCEL = 1 a quick swipe turns the camera further than a slow one over the
    /// same distance: 1x up to 200 points a second, rising evenly to 2.5x at 1,200. Off by default: every swipe counts the
    /// same. The idea and the figures are from BCD (thebcd69/bcd-games) and sky9662; written for Madeira 2026-12-24.
    private var touchAccel = false
    private var accelAt: TimeInterval = 0
    static func touchGain(distance: CGFloat, seconds: TimeInterval) -> CGFloat {
        guard distance > 0, seconds > 0, seconds < 0.25 else { return 1 }   // the first move after a rest counts as slow
        let speed = distance / CGFloat(seconds)
        return 1 + 1.5 * min(max((speed - 200) / 1000, 0), 1)
    }
    private func lookGain(_ t: UITouch, _ dx: CGFloat, _ dy: CGFloat) -> CGFloat {
        guard touchAccel else { return 1 }
        defer { accelAt = t.timestamp }
        return Self.touchGain(distance: hypot(dx, dy), seconds: t.timestamp - accelAt)
    }
    private var directRelLogged = false
    private func directRelativeMove(_ t: UITouch) {
        let p = t.location(in: self)
        let dx = p.x - directRelLast.x, dy = p.y - directRelLast.y
        directRelLast = p
        let tuning = MouseTuning.current
        let sens = CGFloat(InputSettings.shared.sensRel * tuning.speed) * lookGain(t, dx, dy)
        relCarryX += dx * sens
        relCarryY += dy * sens * CGFloat(tuning.yFactor)
        let ix = Int32(max(-30000, min(30000, relCarryX)))
        let iy = Int32(max(-30000, min(30000, relCarryY)))
        relCarryX -= CGFloat(ix)
        relCarryY -= CGFloat(iy)
        if !directRelLogged {
            directRelLogged = true
            fputs("[direct-relative-touch] deltas scaled by sensRel \(InputSettings.shared.sensRel)\n", stderr)
        }
        if ix != 0 || iy != 0 { postSurfacePointer(ix, iy, F_MOVE) }
    }

    private func postSurfaceTouchDown(_ x: Int32, _ y: Int32) {
        if HardwareInput.shared.hardwareOwnsRelativeMotion {
            postSurfacePointer(x, y, F_MOVE | F_LDOWN | F_ABS)
        } else {
            SessionInput.touchDown(x, y)
        }
    }

    private func postSurfaceTouchMove(_ x: Int32, _ y: Int32) {
        if HardwareInput.shared.hardwareOwnsRelativeMotion {
            postSurfacePointer(x, y, F_MOVE | F_ABS)
        } else {
            SessionInput.touchMove(x, y)
        }
    }

    private func postSurfaceTouchUp(_ x: Int32, _ y: Int32) {
        if HardwareInput.shared.hardwareOwnsRelativeMotion {
            postSurfacePointer(x, y, F_LUP | F_ABS)
        } else {
            SessionInput.touchUp(x, y)
        }
    }
    private func avgPoint(_ touches: [UITouch]) -> CGPoint {
        var x: CGFloat = 0, y: CGFloat = 0
        for t in touches { let p = t.location(in: self); x += p.x; y += p.y }
        let n = CGFloat(max(touches.count, 1))
        return CGPoint(x: x / n, y: y / n)
    }
    private func activeTouches(_ event: UIEvent?) -> [UITouch] {
        // This view's own fingers: allTouches also holds those on the on-screen controls (another window).
        (TouchPadRelease.on ? event?.touches(for: self) ?? [] : event?.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
    }

    // Direct touches that began while TouchMouseGate was suppressing stay
    // swallowed until they lift, so a change of the gate never leaves a button held.
    private var tmgSwallowed: Set<ObjectIdentifier> = []
    /// Returns the touches that should still be handled (nil = nothing left).
    private func tmgFilter(_ touches: Set<UITouch>, _ phase: UITouch.Phase) -> Set<UITouch>? {
        if phase == .began {
            _ = TouchMouseGate.mode   // logs the mode once
            #if !MADEIRA_WEB_ENGINE
            guard TouchMouseGate.suppressing(touchpad: touchPointerMode, desktop: desktopMode) else { return touches }
            #else
            guard TouchMouseGate.suppressing(touchpad: touchPointerMode, desktop: usesTrackpad) else { return touches }
            #endif
            let direct = touches.filter { $0.type == .direct }
            guard !direct.isEmpty else { return touches }
            for t in direct { tmgSwallowed.insert(ObjectIdentifier(t)) }
            let rest = touches.subtracting(direct)
            return rest.isEmpty ? nil : rest
        }
        guard !tmgSwallowed.isEmpty else { return touches }
        let mine = touches.filter { tmgSwallowed.contains(ObjectIdentifier($0)) }
        guard !mine.isEmpty else { return touches }
        if phase == .ended || phase == .cancelled {
            for t in mine { tmgSwallowed.remove(ObjectIdentifier(t)) }
        }
        let rest = touches.subtracting(mine)
        return rest.isEmpty ? nil : rest
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        Self.lastTouchDown = Date()   // (no-input-hint)
        if TouchAutoHide.shared.hidden { TouchAutoHide.shared.shown() }   // (touch-auto-hide)
        touchAccel = MadeiraConfig.flag("MADEIRA_TOUCH_ACCEL", fallback: false)   // (touch-look-speed)
        flushTapUp()   // tap-click-hold: a new finger never moves a held click
        if HardwareInput.shared.interceptTouches(touches, event, .began) { return }
        guard let touches = tmgFilter(touches, .began) else { return }
        if touchPointerMode { touchModeBegan(touches); return }
        #if !MADEIRA_WEB_ENGINE
        guard desktopMode else {
            guard let t = directBegan(touches) else { return }   // (hunt-game-fingers)
            if directRelTouch != nil { return }   // a second finger never steals the camera
            if directRelativeTouch() { directRelTouch = t; directRelLast = t.location(in: self); relCarryX = 0; relCarryY = 0; return }
            let (x, y) = mapTouch(t)
            flushDragPremove()
            let lead = Self.dragPremove()
            guard lead > 0 else { postSurfaceTouchDown(x, y); return }
            // drag-premove: the pointer arrives first, the press follows after `lead` seconds.
            postSurfaceTouchMove(x, y)
            dragPremoveDown = (x, y)
            dragPremoveLast = nil
            dragPremoveToken &+= 1
            let token = dragPremoveToken
            if Self.dragPremoveLogged < 5 {
                Self.dragPremoveLogged += 1
                fputs("[drag-premove] move first, press after \(Int(lead * 1000)) ms\n", stderr)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + lead) { [self] in
                guard dragPremoveToken == token else { return }
                flushDragPremove()
            }
            return
        }
        #else
        guard usesTrackpad else {
            guard let t = touches.first else { return }
            let (x, y) = mapTouch(t)
            postSurfaceTouchDown(x, y)
            return
        }
        #endif
        let now = Date().timeIntervalSinceReferenceDate
        let active = activeTouches(event)
        touchGeneration += 1
        if active.count >= 2 {
            if TouchPadRelease.on, dragActive { return }   // the first finger's drag goes on; the lift paths know about the extra finger
            twoFingerActive = true
            twoFingerMoved = false
            twoFingerStartTime = now
            lastTwoFingerY = avgPoint(active).y
            scrollAccum = 0
            return
        }
        guard let t = touches.first else { return }
        let p = t.location(in: self)
        touchStartPoint = p
        lastPanPoint = p
        touchStartTime = now
        movedBeyondSlop = false
        relCarryX = 0; relCarryY = 0   // ml641: never carry motion across a lift
        autoLook = !InputSettings.shared.relative && HardwareInput.shared.programLooks
        // long-press → drag: hold still for 0.5s, haptic confirms, then move
        // the window; release drops. (Replaced double-tap-hold — it raced
        // Windows' double-click detection: wine saw WM_LBUTTONDBLCLK.)
        let gen = touchGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.touchGeneration == gen, !self.dragActive,
                  !self.movedBeyondSlop, !self.twoFingerActive,
                  // ml643: in mouse-look the finger is the CAMERA, not a pointer.
                  // Holding still to line up a shot must not press the mouse.
                  !InputSettings.shared.relative else { return }
            self.dragActive = true
            self.dragTouch = t
            self.flushTapUp()
            self.postPointer(self.F_LDOWN)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            fputs("[trackpad] long-press drag armed\n", stderr)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if HardwareInput.shared.interceptTouches(touches, event, .moved) { return }
        guard let touches = tmgFilter(touches, .moved) else { return }
        if touchPointerMode { touchModeMoved(touches, event); return }
        #if !MADEIRA_WEB_ENGINE
        guard desktopMode else {
            if let d = directRelTouch { if touches.contains(d) { directRelativeMove(d) }; return }
            guard let t = directTouch(touches) else { return }   // (hunt-game-fingers)
            let (x, y) = mapTouch(t)
            if dragPremoveDown != nil { dragPremoveLast = (x, y); return }   // drag-premove: sent after the press
            postSurfaceTouchMove(x, y)
            return
        }
        #else
        guard usesTrackpad else {
            guard let t = touches.first else { return }
            let (x, y) = mapTouch(t)
            postSurfaceTouchMove(x, y)
            return
        }
        #endif
        let active = activeTouches(event)
        if twoFingerActive {
            guard active.count >= 2 else { return }
            let avg = avgPoint(active)
            let dy = avg.y - lastTwoFingerY
            lastTwoFingerY = avg.y
            if abs(dy) > 2 { twoFingerMoved = true }
            scrollAccum += dy
            // 14pt of finger travel = one wheel notch. ml641 flipped the sign:
            // on a touchscreen the content follows the finger, so dragging UP
            // scrolls DOWN through the document. It was mouse-wheel sense before.
            while scrollAccum <= -14 { scrollAccum += 14; postPointer(F_WHEEL, data: -120) }
            while scrollAccum >= 14 { scrollAccum -= 14; postPointer(F_WHEEL, data: 120) }
            return
        }
        let t: UITouch
        if dragActive, let d = dragTouch {
            guard touches.contains(d) else { return }  // only the old tap finger moved
            t = d
        } else {
            guard let f = touches.first else { return }
            t = f
        }
        let p = t.location(in: self)
        let dx = p.x - lastPanPoint.x, dy = p.y - lastPanPoint.y
        lastPanPoint = p
        if hypot(p.x - touchStartPoint.x, p.y - touchStartPoint.y) > 10 { movedBeyondSlop = true }

        /* ml641 RELATIVE (mouse-look) MODE.
         *
         * Absolute input is what made the camera spin. We post a POSITION; wine
         * turns it into the delta the game reads as
         *     x - desktop_shm->cursor.x            (queue_ios.c:2290)
         * A game that locks the cursor calls ClipCursor, and update_desktop_cursor_pos
         * then CLAMPS desktop_shm->cursor into that rect, pinning it. Our own
         * Self.cursor keeps wandering across the full 1024x768, so the subtraction
         * yields (wandering - pinned): a huge delta that never converges and is
         * re-sent on every event. Spin rate depends on WHERE the finger is, not how
         * fast it moves.
         *
         * Posting device motion instead makes that impossible to reproduce: wine
         * computes cursor.x + dx, so the delta is exactly dx no matter what the
         * game does to the cursor. No F_ABS, and Self.cursor is deliberately not
         * touched — in this mode it has no meaning.
         *
         * Sign follows PUBG/Fortnite: drag right -> view turns right -> the world
         * slides left, so a target to the RIGHT of the crosshair is pulled onto it
         * by dragging RIGHT. That is the same sign as a mouse. Negate both terms
         * for content-drag (finger-follows-world) feel. */
        if InputSettings.shared.relative || autoLook {
            let tuning = MouseTuning.current
            let sens = CGFloat(InputSettings.shared.sensRel * tuning.speed) * lookGain(t, dx, dy)
            relCarryX += dx * sens
            relCarryY += dy * sens * CGFloat(tuning.yFactor)
            let ix = Int32(max(-30000, min(30000, relCarryX)))
            let iy = Int32(max(-30000, min(30000, relCarryY)))
            relCarryX -= CGFloat(ix)
            relCarryY -= CGFloat(iy)
            if ix != 0 || iy != 0 { postSurfacePointer(ix, iy, F_MOVE) }
            return
        }

        let sens = CGFloat(InputSettings.shared.sensAbs * MouseTuning.current.speed)   // desktop px per view pt
        // The live desktop size: a program's display-mode change resizes it.
        var deskW: Int32 = 0, deskH: Int32 = 0
        winios_screen_size(&deskW, &deskH)
        let maxX = CGFloat(max(Int(deskW), 1) - 1)
        let maxY = CGFloat(max(Int(deskH), 1) - 1)
        Self.cursor.x = min(max(Self.cursor.x + dx * sens, 0), maxX)
        Self.cursor.y = min(max(Self.cursor.y + dy * sens, 0), maxY)
        postPointer(F_MOVE | F_ABS)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if HardwareInput.shared.interceptTouches(touches, event, .ended) { return }
        guard let touches = tmgFilter(touches, .ended) else { return }
        if touchPointerMode { touchModeEnded(touches, event); return }
        #if !MADEIRA_WEB_ENGINE
        guard desktopMode else {
            guard let t = directTouch(touches, lifted: true) else { return }   // (hunt-game-fingers)
            if let d = directRelTouch { if touches.contains(d) { directRelTouch = nil; relCarryX = 0; relCarryY = 0 }; return }
            let (x, y) = mapTouch(t)
            if dragPremoveDown != nil {
                // drag-premove: a lift inside the lead is a tap; press now, release after the tap hold.
                pressAndRelease(down: { $0.flushDragPremove() }, up: { $0.postSurfaceTouchUp(x, y) })
                return
            }
            postSurfaceTouchUp(x, y)
            return
        }
        #else
        guard usesTrackpad else {
            guard let t = touches.first else { return }
            let (x, y) = mapTouch(t)
            postSurfaceTouchUp(x, y)
            return
        }
        #endif
        let now = Date().timeIntervalSinceReferenceDate
        if twoFingerActive {
            if activeTouches(event).isEmpty {
                if !twoFingerMoved && now - twoFingerStartTime < 0.40
                    && !InputSettings.shared.relative {   // ml643: see touchesBegan
                    tapClick(pre: premoveAt(Int32(Self.cursor.x), Int32(Self.cursor.y)),
                             down: { $0.postPointer($0.F_RDOWN) }, up: { $0.postPointer($0.F_RUP) })
                }
                twoFingerActive = false
            }
            return
        }
        touchGeneration += 1   // cancel any pending long-press
        if dragActive {
            if let d = dragTouch, !touches.contains(d) {
                fputs("[trackpad] ended: non-drag finger up (drag continues)\n", stderr)
                return
            }
            fputs("[trackpad] ended: drag drop\n", stderr)
            postPointer(F_LUP)
            dragActive = false
            dragTouch = nil
            // An extra finger still down does nothing until it lifts.
            if TouchPadRelease.on, !activeTouches(event).isEmpty { twoFingerActive = true; twoFingerMoved = true }
            return
        }
        // stationary release before the 0.5s drag threshold = click.
        // ml643: NOT in relative mode — every small aim adjustment would fire the
        // weapon. Left/right click are on-screen buttons there instead.
        if !movedBeyondSlop && now - touchStartTime < 0.5 && !InputSettings.shared.relative {
            fputs("[trackpad] ended: click\n", stderr)
            tapClick(pre: premoveAt(Int32(Self.cursor.x), Int32(Self.cursor.y)),
                     down: { $0.postPointer($0.F_LDOWN) }, up: { $0.postPointer($0.F_LUP) })
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if HardwareInput.shared.interceptTouches(touches, event, .cancelled) { return }
        guard let touches = tmgFilter(touches, .cancelled) else { return }
        if touchPointerMode { touchModeCancelled(touches); return }
        #if !MADEIRA_WEB_ENGINE
        guard desktopMode else {
            guard let t = directTouch(touches, lifted: true) else { return }   // (hunt-game-fingers)
            if let d = directRelTouch { if touches.contains(d) { directRelTouch = nil; relCarryX = 0; relCarryY = 0 }; return }
            let (x, y) = mapTouch(t)
            if dragPremoveDown != nil {
                // drag-premove: a lift inside the lead is a tap; press now, release after the tap hold.
                pressAndRelease(down: { $0.flushDragPremove() }, up: { $0.postSurfaceTouchUp(x, y) })
                return
            }
            postSurfaceTouchUp(x, y)
            return
        }
        #else
        guard usesTrackpad else {
            guard let t = touches.first else { return }
            let (x, y) = mapTouch(t)
            postSurfaceTouchUp(x, y)
            return
        }
        #endif
        fputs("[trackpad] CANCELLED (dragActive=\(dragActive))\n", stderr)
        touchGeneration += 1
        if dragActive { postPointer(F_LUP); dragActive = false }
        dragTouch = nil
        twoFingerActive = false
    }
}

/// Apple Pencil Pro squeeze (see "Apple Pencil as a mouse" in MetalBackedView).
extension MetalBackedView: UIPencilInteractionDelegate {
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        // One right click per squeeze, on release.
        guard squeeze.phase == .ended else { return }
        pencilSqueezed(at: squeeze.hoverPose?.location)
    }
}

/// Arrow-key button with press/hold/release semantics. DragGesture with
/// zero minimum distance fires onChanged at touch-down (key down once)
/// and onEnded at lift (key up) — unlike Button, which only taps.
struct HoldKeyView: View {
    let label: String
    let vk: Int32
    var big = false   // landscape D-pad: thumb-sized
    @State private var isDown = false

    var body: some View {
        Text(label)
            .font(.system(size: big ? 22 : 14, weight: .semibold, design: .monospaced))
            .foregroundColor(.white)
            .frame(minWidth: big ? 56 : 34, minHeight: big ? 56 : 30)
            .background(Color.white.opacity(isDown ? 0.35 : 0.15))
            .cornerRadius(big ? 12 : 6)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if HuntGameFingers.on, UIApplication.shared.applicationState != .active { return }
                        if !isDown {
                            isDown = true
                            SessionInput.key(vk, 1)
                        }
                    }
                    .onEnded { _ in
                        isDown = false
                        SessionInput.key(vk, 0)
                    }
            )
            .onDisappear { letGo() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in letGo() }
    }

    /// (hunt-game-fingers) The key's view went, or the app is being left, with the finger still down: no onEnded comes.
    private func letGo() {
        guard HuntGameFingers.on, isDown else { return }
        isDown = false
        SessionInput.key(vk, 0)
    }
}

/// Shared state for the expanded thumbstick pad. The pad cannot be drawn by
/// SwiftUI in place: the game surface is a raw window-level UIView
/// (MetalHostView.shared) sitting ABOVE the entire SwiftUI hierarchy, so a
/// SwiftUI pad centred on the key row gets sliced off wherever it overlaps —
/// no zIndex can fix that, because zIndex only orders siblings *within*
/// SwiftUI. So the pad is hosted in the window too, added after (and thus
/// above) the Metal view, and driven from the SwiftUI button through this.
final class JoystickPadState: ObservableObject {
    static let shared = JoystickPadState()
    @Published var held = false
    @Published var dir: Int = -1
    @Published var center: CGPoint = .zero      // window coordinates
    var owner: UUID?                            // (hunt-game-fingers) the stick button on screen
    /// ml641: driven by the pointer panel. The pad is NOT a sibling of the key
    /// row — it lives in its own UIWindow one level up (that is the whole point
    /// of this class), so the row's .transition(.opacity) cannot reach it and it
    /// stayed visible while every other button faded. It has to fade itself.
    @Published var hidden = false
}

/// Window-level host for the pad. Transparent and non-interactive: the
/// SwiftUI button keeps the gesture, this only draws.
enum JoystickPadHost {
    /// Own UIWindow, one level above the app's. Being a sibling subview of
    /// MetalHostView is NOT enough: that view re-adds itself to the window on
    /// every didMoveToWindow (rotation, re-attach) and DXMT/CoreAnimation can
    /// reorder around it, so any subview ordering we impose is only true until
    /// the next layout. A higher windowLevel cannot be undone by anything
    /// inside the app window, so the pad is unconditionally on top.
    ///
    /// Deliberately NOT solved by changing the game surface: the CAMetalLayer
    /// is window-level precisely because SwiftUI hosting silently dropped
    /// presents on iOS 26/27 (see MetalHostView) — that is a rendering
    /// correctness fix and must not be traded away for z-ordering.
    private static var overlay: PassthroughWindow?

    static func attach(to scene: UIWindowScene) {
        if overlay == nil {
            let w = PassthroughWindow(windowScene: scene)
            w.windowLevel = .normal + 100
            w.backgroundColor = .clear
            w.isHidden = false                 // never becomes key: see PassthroughWindow
            let host = UIHostingController(rootView: JoystickPadOverlay())
            host.view.backgroundColor = .clear
            host.view.isUserInteractionEnabled = false
            w.rootViewController = host
            PointerLock.register(host)
            overlay = w
        }
        overlay?.frame = scene.coordinateSpace.bounds
    }
}

/// Transparent, fully click-through window: hitTest always returns nil, so
/// touches fall through to the app window underneath and the pad can never
/// steal input from the game surface or the SwiftUI controls.
final class PassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

/// The expanded pad, drawn in window space at the button's location.
struct JoystickPadOverlay: View {
    @ObservedObject private var s = JoystickPadState.shared

    var body: some View {
        GeometryReader { _ in
            // THE one and only joystick face — idle ring and expanded pad are
            // the same view, never two that swap. That identity is what makes
            // it seamless: the diameter and the knob offset are plain animated
            // properties, so releasing lets the knob spring back to centre and
            // keep wiggling after the ring has already shrunk. Two faces
            // cross-fading (one in the button, one here) cannot do that — the
            // wiggle dies with the copy that gets faded out.
            //
            // Fixed-size box at a CONSTANT offset. Deliberately not
            // .position() + .transition(.scale): .position expands the view to
            // fill the parent (so a .center anchor means mid-screen), and an
            // offset that changes in the same transaction as `held` gets
            // animated too — which is what made the pad fly in from the top.
            // Here the only animatable quantities belong to the face itself.
            JoystickFace(held: s.held, dir: s.dir)
                .frame(width: JoystickFace.padRadius * 2,
                       height: JoystickFace.padRadius * 2)
                .offset(x: s.center.x - JoystickFace.padRadius,
                        y: s.center.y - JoystickFace.padRadius)
                .opacity(s.center == .zero ? 0 : 1)
        }
        // MUST ignore the safe area. s.center comes from the button's .global
        // frame, which is measured from the WINDOW origin; without this the
        // overlay's hosting view is inset by the safe area, the offset above
        // is measured from below the status bar, and the pad lands ~59pt too
        // low — roughly one pad radius, which is exactly why it appeared to
        // sit under the game strip instead of centred on the button.
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .opacity(s.hidden ? 0 : 1)
        .animation(.easeInOut(duration: 0.28), value: s.hidden)
        .animation(.spring(response: 0.32, dampingFraction: 0.62), value: s.held)
        .animation(.spring(response: 0.22, dampingFraction: 0.58), value: s.dir)
    }
}

/// The joystick face itself, shared by the in-row idle ring and the expanded
/// window-level pad so both look identical and animate the same way.
struct JoystickFace: View {
    var held: Bool
    var dir: Int
    /// ml646: the portrait pad grows out of a key-sized ring when you hold it.
    /// An overlay stick is a PERMANENT control — it must be full size at rest
    /// with only the knob moving, so size is decoupled from press here rather
    /// than faked by passing held:true (which would also kill the knob travel
    /// and the press styling).
    var alwaysExpanded = false
    /// SF Symbol naming what this stick drives (ControlAction.stickGlyph), so a
    /// WASD stick and an arrow-key stick differ at a glance. At rest it is drawn
    /// on the knob in the middle of the ring and travels with it; a ring at idle
    /// size shows the glyph alone, where a knob plus a symbol would be a smudge.
    /// nil (the portrait pad) draws the face exactly as before.
    var glyph: String?
    /// false: the caller puts the glass behind this face itself. The overlay
    /// stick draws the face at pad size and scales it to the control; glass
    /// under that scaleEffect is drawn off-centre from the ring and knob.
    var glass = true
    private var expanded: Bool { held || alwaysExpanded }

    static let idleDiameter: CGFloat = 22
    static let padRadius: CGFloat = 58
    private var idleDiameter: CGFloat { Self.idleDiameter }
    private var padRadius: CGFloat { Self.padRadius }
    private let knobTravelRatio: CGFloat = 0.30

    private func knobOffset(_ d: CGFloat) -> CGSize {
        guard dir >= 0, expanded else { return .zero }
        let travel = d * knobTravelRatio
        let a = Double(dir) * 45.0 * .pi / 180.0
        return CGSize(width: travel * CGFloat(sin(a)), height: -travel * CGFloat(cos(a)))
    }

    var body: some View {
        let d = expanded ? padRadius * 2 : idleDiameter
        let face = ZStack {
            Circle().strokeBorder(Color.white.opacity(0.55), lineWidth: expanded ? 2 : 1.5)
            if let g = glyph, !expanded {
                Image(systemName: g)
                    .font(.system(size: d * 0.62, weight: .medium))
                    .foregroundColor(.white)
                    .opacity(0.95)
            }
            Circle()
                .fill(Color.white)
                .frame(width: d * 0.42, height: d * 0.42)
                .overlay(
                    // Roundness cue. It reads at key size but turns into a
                    // smudge on the big pad, so it fades out as the ring
                    // springs open rather than scaling up with it.
                    Circle()
                        .trim(from: 0.55, to: 0.70)
                        .stroke(Color.black.opacity(0.38),
                                style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                        .padding(d * 0.075)
                        .opacity(expanded ? 0 : 1)
                )
                .overlay {
                    // Dark on the white knob, inside its rim: it reads at rest and
                    // follows the knob when the stick is deflected.
                    if let g = glyph, expanded {
                        Image(systemName: g)
                            .font(.system(size: d * 0.22, weight: .semibold))
                            .foregroundColor(.black)
                            .opacity(0.62)
                    }
                }
                .offset(knobOffset(d))
                // A glyph-bearing ring at idle size shows the glyph instead of the knob.
                .opacity(glyph == nil || expanded ? 1 : 0)
        }
        .frame(width: d, height: d)
        // The ring, glyph and knob are the glass's content, not siblings of it:
        // an overlay stick sits in the controls' GlassEffectContainer, which
        // composites every glass over its siblings and blurred the knob.
        if glass {
            face.glassFace(GlassShape(circle: true))
        } else {
            face
        }
    }
}

/// On-screen thumbstick. Idle it is a key-sized ring with a white knob;
/// press and hold and it expands into a pad you can steer. Travel snaps to
/// eight d-pad directions, each mapped to the arrow keys Windows games
/// already understand — diagonals simply hold two keys at once — so this
/// needs no new input path: it posts through the same winios_post_key queue
/// as the key buttons, and key state is edge-triggered (only the keys that
/// actually changed are sent on each snap).
///
/// The pad expands DOWNWARD. It must never grow up into the game strip:
/// that surface is a raw window-level UIView (MetalHostView.shared) drawn
/// over SwiftUI, so anything overlapping it is simply covered.
struct JoystickKeyView: View {
    @State private var held = false
    @State private var dir: Int = -1        // -1 = centred, else 0=up then clockwise
    @State private var center: CGPoint = .zero
    @State private var hosted = false       // overlay window up: it draws the face
    @State private var id = UUID()

    private let deadzone: CGFloat = 14      // pt of travel before a direction registers

    private let vkUp: Int32 = 0x26, vkRight: Int32 = 0x27
    private let vkDown: Int32 = 0x28, vkLeft: Int32 = 0x25

    private func keys(for d: Int) -> [Int32] {
        switch d {
        case 0: return [vkUp]
        case 1: return [vkUp, vkRight]
        case 2: return [vkRight]
        case 3: return [vkDown, vkRight]
        case 4: return [vkDown]
        case 5: return [vkDown, vkLeft]
        case 6: return [vkLeft]
        case 7: return [vkUp, vkLeft]
        default: return []
        }
    }

    /// Release what is no longer held, press what newly is — never a blanket
    /// release/re-press, which would make a held direction stutter as the
    /// thumb wanders inside one sector.
    private func apply(_ next: Int) {
        guard next != dir else { return }
        let old = Set(keys(for: dir)), new = Set(keys(for: next))
        for vk in old.subtracting(new) { SessionInput.key(vk, 0) }
        for vk in new.subtracting(old) { SessionInput.key(vk, 1) }
        dir = next
        JoystickPadState.shared.dir = next
    }

    private func snap(_ t: CGSize) -> Int {
        let d = (t.width * t.width + t.height * t.height).squareRoot()
        if d < deadzone { return -1 }
        // Screen y grows downward; measure clockwise from "up".
        var a = atan2(t.width, -t.height) * 180 / .pi
        if a < 0 { a += 360 }
        return Int((a + 22.5) / 45.0) % 8
    }

    var body: some View {
        // The idle ring lives in the row (inset inside the 34x30 button so it
        // has breathing room). The EXPANDED pad is drawn by the window-level
        // host at this same centre — see JoystickPadState — so it springs out
        // of the button in place and is never clipped by the game surface.
        Color.clear
            .frame(width: 34, height: 30)
            .background(Color.white.opacity(held ? 0.30 : 0.15))
            .cornerRadius(6)
            .overlay { if !hosted { JoystickFace(held: false, dir: -1) } }
            .background(
                GeometryReader { geo in
                    Color.clear.onAppear {
                        center = CGPoint(x: geo.frame(in: .global).midX,
                                         y: geo.frame(in: .global).midY)
                        JoystickPadState.shared.center = center
                        JoystickPadState.shared.owner = id
                        if let scene = UIApplication.shared.phoneScenes
                            .compactMap({ $0 as? UIWindowScene }).first {
                            JoystickPadHost.attach(to: scene)
                            hosted = true
                        }
                    }
                    .onChange(of: geo.frame(in: .global)) { _, f in
                        center = CGPoint(x: f.midX, y: f.midY)
                        JoystickPadState.shared.center = center
                    }
                }
            )
            .animation(.spring(response: 0.32, dampingFraction: 0.62), value: held)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if HuntGameFingers.on, UIApplication.shared.applicationState != .active { return }
                        if !held {
                            held = true
                            if let scene = UIApplication.shared.phoneScenes
                                .compactMap({ $0 as? UIWindowScene }).first {
                                JoystickPadHost.attach(to: scene)
                            }
                            JoystickPadState.shared.center = center
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.62)) {
                                JoystickPadState.shared.held = true
                            }
                        }
                        apply(snap(g.translation))
                    }
                    .onEnded { _ in
                        apply(-1)                        // releases every held arrow
                        held = false
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.62)) {
                            JoystickPadState.shared.held = false
                        }
                    }
            )
            .onDisappear {
                letGo()
                // The ring is drawn in a window of its own, which would keep it over the game or the library.
                if HuntGameFingers.on, JoystickPadState.shared.owner == id { JoystickPadState.shared.center = .zero }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in letGo() }
    }

    /// (hunt-game-fingers) As HoldKeyView.letGo: the arrows go up when no onEnded comes.
    private func letGo() {
        guard HuntGameFingers.on, held else { return }
        apply(-1)
        held = false
        JoystickPadState.shared.held = false
    }
}

/// touch-dpad8: face of the one-piece 8-way D-pad. Eight arrows around the centre
/// (the diagonals a little smaller, as on Anji Mito's picture); the direction the
/// thumb is in is lit. `sector` is TouchPadAction.dpad8Sector, -1 = none.
struct Dpad8Face: View {
    let sector: Int
    let diameter: CGFloat

    /// env.MADEIRA_TOUCH_DPAD8 = 0 takes "8-way" out of the Controller list. App feature: on by default.
    static var offered: Bool { MadeiraConfig.flag("MADEIRA_TOUCH_DPAD8", fallback: true) }

    var body: some View {
        ZStack {
            ForEach(0..<8, id: \.self) { k in
                let diagonal = k % 2 == 1
                Image(systemName: "arrowtriangle.up.fill")
                    .font(.system(size: diameter * (diagonal ? 0.15 : 0.19), weight: .semibold))
                    .foregroundStyle(.white.opacity(k == sector ? 1.0 : 0.6))
                    .scaleEffect(k == sector ? 1.18 : 1.0)
                    .offset(y: -diameter * (diagonal ? 0.33 : 0.34))
                    .rotationEffect(.degrees(Double(k) * 45))
            }
            Circle().fill(.white.opacity(sector >= 0 ? 0.30 : 0.16))
                .frame(width: diameter * 0.16, height: diameter * 0.16)
        }
        .frame(width: diameter, height: diameter)
        .accessibilityElement()
        .accessibilityLabel("8-way D-pad")
    }
}

// SwiftUI wrapper around the placeholder view.
// iOS software-keyboard → Wine key events. Each character is mapped to a
// US-layout virtual-key (+ shift where needed) and posted as a down/up pair;
// the message queue's ToUnicode then produces the right WM_CHAR. Paths need
// the full symbol set (":" "\" "-" "." "_"), so the table is comprehensive.
extension MetalBackedView: UIKeyInput {
    var hasText: Bool { false }

    static func vkForChar(_ ch: Character) -> (Int32, Bool)? {
        PasteText.key(for: ch)
    }

    func insertText(_ text: String) {
        // A hardware keyboard's presses reach Wine raw (HardwareInput); UIKit
        // also delivers them here as text, which would type every key twice.
        if HardwareInput.shared.handlesTyping { return }
        HardwareInput.shared.cancelPaste()
        for ch in text {
            guard let (vk, shift) = MetalBackedView.vkForChar(ch) else { continue }
            if shift { SessionInput.key(0x10, 1) }   // VK_SHIFT down
            SessionInput.key(vk, 1)
            SessionInput.key(vk, 0)
            if shift { SessionInput.key(0x10, 0) }    // VK_SHIFT up
        }
    }

    func deleteBackward() {
        if HardwareInput.shared.handlesTyping { return }
        HardwareInput.shared.cancelPaste()
        SessionInput.key(0x08, 1)   // VK_BACK down
        SessionInput.key(0x08, 0)
    }

    // Traits: keep iOS from rewriting path characters.
    var keyboardType: UIKeyboardType { get { .asciiCapable } set {} }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
}

/// Pointer settings, persisted to the app container.
///
/// ml641. Two independent sensitivities, because the two modes mean different
/// things and a single slider would fight itself:
///   • absolute  — trackpad gain, desktop px per view pt. This IS the old
///     hardcoded `sens = 2.0`, so the default reproduces today's desktop feel
///     exactly.
///   • relative  — mouse counts per view pt for mouse-look. What the right value
///     is depends on the GAME's own sensitivity and FOV, which we cannot see, so
///     it has to be calibrated by hand once. See the comment in touchesMoved.
///
/// Stored as JSON in Documents/ rather than UserDefaults: that is the container
/// we already know survives reinstall (verified), and it can be pulled and
/// edited with the same devicectl command we use for the log.
final class InputSettings: ObservableObject {
    static let shared = InputSettings()

    @Published var relative: Bool  = false { didSet { save() } }
    @Published var sensAbs:  Double = 2.0  { didSet { save() } }
    @Published var sensRel:  Double = 2.0  { didSet { save() } }
    /// Touch pointer mode (MetalBackedView.touchModeBegan): tap to click where
    /// the finger is, hold or move to drag. Checked before `relative`; the
    /// library's pointer picker keeps the two mutually exclusive.
    @Published var touchMode = false { didSet { save() } }
    #if !MADEIRA_WEB_ENGINE
    /// ml649: heavy diagnostics. Default OFF so the shipped default is the fast
    /// path; flip it on only when a run needs to be explainable.
    @Published var diagnostics = false { didSet { madeira_set_diag_enabled(diagnostics ? 1 : 0); save() } }
    #else
    /// Extended logging: Wine's warnings and what the engine does, for a run that has to
    /// be explained (engine/host/Launch.swift). Off by default: it takes time.
    @Published var diagnostics = false { didSet { save() } }
    #endif
    /// Hardware mouse gain (HardwareInput): counts per reported unit. 1.0 passes
    /// the device's deltas through unchanged.
    @Published var sensMouse: Double = 1.0 { didSet { save() } }
    /// Drop AssistiveTouch's synthesised clicks while a hardware mouse is live
    /// (HardwareInput.shouldIgnore). `"ignoreTouchesWithMouse": false` in
    /// madeira-input.json turns the filter off.
    @Published var ignoreTouchesWithMouse = true { didSet { save() } }
    /// "Right stick controls mouse" (HardwareInput.swift, PadStickMouse). Off by
    /// default: a program that reads the controller already gets the stick.
    @Published var padRightStickMouse = false { didSet { save() } }
    /// On the Wine desktop a keyboard's Command acts as Control in shortcuts (DesktopKeys.postedKey).
    /// Off by default: Command is Windows' key as before.
    @Published var commandIsControl = false { didSet { save() } }

    /// didSet fires for assignments made in init() because the properties are
    /// already initialised by then; without this the first launch would write
    /// the defaults back over a file it had only half-read.
    private var loading = false

    private static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("madeira-input.json")
    }

    private init() {
        loading = true
        if let d = try? Data(contentsOf: Self.url),
           let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
            relative = j["relative"] as? Bool   ?? false
            sensAbs  = j["sensAbs"]  as? Double ?? 2.0
            sensRel  = j["sensRel"]  as? Double ?? 2.0
            touchMode = j["touchMode"] as? Bool ?? false
            diagnostics = j["diagnostics"] as? Bool ?? false
            sensMouse = j["sensMouse"] as? Double ?? 1.0
            ignoreTouchesWithMouse = j["ignoreTouchesWithMouse"] as? Bool ?? true
            padRightStickMouse = j["padRightStickMouse"] as? Bool ?? false
            commandIsControl = j["commandIsControl"] as? Bool ?? false
        }
        loading = false
        #if !MADEIRA_WEB_ENGINE
        madeira_set_diag_enabled(diagnostics ? 1 : 0)   // push the restored value down
        #endif
    }

    private func save() {
        guard !loading else { return }
        let j: [String: Any] = ["relative": relative, "sensAbs": sensAbs, "sensRel": sensRel, "diagnostics": diagnostics,
                                "sensMouse": sensMouse, "ignoreTouchesWithMouse": ignoreTouchesWithMouse,
                                "padRightStickMouse": padRightStickMouse, "commandIsControl": commandIsControl,
                                "touchMode": touchMode]
        guard let d = try? JSONSerialization.data(withJSONObject: j) else { return }
        try? d.write(to: Self.url, options: .atomic)
    }
}

struct MadeiraMetalView: UIViewRepresentable {
    func makeUIView(context: Context) -> MetalBackedView {
        return MetalBackedView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    }
    func updateUIView(_ uiView: MetalBackedView, context: Context) {}
}

struct ContentView: View {
    /// iOS 26 and later blur content under the navigation bar themselves.
    private static var systemScrollEdge: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }
    @State private var devSheet: SettingsSheet?
    @StateObject private var logStore = LogStore.shared
    #if !MADEIRA_WEB_ENGINE
    @StateObject private var jitCoordinator = JITCoordinator.shared
    @State private var jitStatus: JITStatus = .unknown
    /// Play without JIT: the start that waits for Enable JIT (jitReadyForLaunch).
    @State private var launchAfterJIT: (() -> Void)?
    @State private var entitlements: EntitlementStatus?
    @State private var debuggerAttached = isDebuggerAttached()
    #endif
    @ObservedObject private var input = InputSettings.shared
    @State private var pointerPanel = false
    @State private var desktopSizeTick = 0   // ml1157: bumps after a Resolution pick
    @Namespace private var pointerNS
    /// The library front end (Library.swift). When it is the chosen interface it
    /// replaces both bodies below, and a running library session gets the
    /// full-screen `sessionBody`.
    @ObservedObject private var library = LibraryModel.shared
    /// ADR-0036: a Wine Linux game's surface, presented over the library.
    @ObservedObject private var obeliskLinux = ObeliskLinuxSession.shared
    /// "Use New Interface" (actionButtons) applies at the next start.
    @State private var showFrontendRestart = false
    #if !MADEIRA_WEB_ENGINE

    enum JITStatus {
        case unknown
        case testing
        case available
        case mappingOnly
        case unavailable
    }
    #endif

    var body: some View {
        /* ml658: was NavigationView, which is deprecated and — the reason this
         * matters — defaults to a SPLIT VIEW on iPad. TARGETED_DEVICE_FAMILY is
         * "1,2", so iPad is a shipping target, and the whole UI was being forced
         * into a sidebar/detail arrangement it was never laid out for.
         * NavigationStack is single-column on every device. Safe here: there are
         * no NavigationLinks anywhere in the app, so nothing depended on the
         * two-column selection behaviour. */
        // The library's tab bar holds a page stack per tab (Library.swift newLookBody), and a stack
        // inside a stack breaks Back: the library is not put inside this one.
        // Sessions and the developer screen keep it.
        ContentNavigation(stack: !(library.enabled && library.current == nil)) {
            Group {
                #if !MADEIRA_WEB_ENGINE
                if library.enabled && library.current != nil {
                    sessionBody
                        .navigationBarHidden(true)
                } else if library.enabled {
                    LibraryView(play: { launchLibraryEntry($0) }, enableJIT: enableJIT,
                                startDock: { startDock($0, compactPool: $1) })
                } else {
                    developerBody
                }
                #else
                if library.enabled && library.current != nil {
                    sessionBody
                        .navigationBarHidden(true)
                } else if library.enabled {
                    LibraryView(play: { launchLibraryEntry($0) }, enableJIT: {}, startDock: { game, _ in startDock(game) })
                } else {
                    developerBody
                }
                #endif
            }
            .navigationTitle("Madeira")
            .navigationBarTitleDisplayMode(.inline)

            .toolbarBackground(.regularMaterial, for: .navigationBar)
            // The library keeps a material bar only before iOS 26. From iOS 26 the
            // system draws its soft scroll edge effect instead: content scrolls
            // under the title, the buttons and the search field behind a
            // progressive blur (as in the App Store), with no hard edge.
            .toolbarBackground(library.enabled && !Self.systemScrollEdge ? .visible : .automatic, for: .navigationBar)
        }
            #if !MADEIRA_WEB_ENGINE
            // A second session cannot start in this process; offer to close Madeira.
            .alert(library.restartEntry != nil && MadeiraConfig.flag("MADEIRA_SWIPE_AWAY") ? "Ready to Start" : "Restart Madeira", isPresented: Binding(get: { library.restartNotice != nil },
                                                            set: { if !$0 { library.restartNotice = nil } })) {
                // env.MADEIRA_SWIPE_AWAY = 0 restores the old Close Madeira button (exit(0)).
                // Only the held-game notice (it has a game to start); other notices keep Close Madeira.
                if library.restartEntry != nil && MadeiraConfig.flag("MADEIRA_SWIPE_AWAY") {
                    Button("OK", role: .cancel) {
                        // The game is remembered now; the next app run starts it by itself.
                        if let id = library.restartEntry {
                            NextLibraryGame.set(id)
                            LogStore.shared.log("[session-once] the next app run starts the held game (the player swipes Madeira away)")
                        }
                        library.restartNotice = nil; library.restartEntry = nil
                    }
                } else {
                    Button("Close Madeira") {
                        LogStore.shared.log("[session-once] closed by the user for a restart")
                        if let id = library.restartEntry {
                            NextLibraryGame.set(id)
                            LogStore.shared.log("[session-once] the next app run starts the held game")
                        }
                        exit(0)
                    }
                    Button("Later", role: .cancel) { library.restartNotice = nil; library.restartEntry = nil }
                }
            } message: { Text(library.restartNotice ?? "") }
            // A Steam game started without Madeira Dock handed itself to Steam and quit.
            .alert("Download the Linux runtime?", isPresented: Binding(get: { linuxRuntimeNeeded != nil },
                                                                     set: { if !$0 { linuxRuntimeNeeded = nil } }),
                   presenting: linuxRuntimeNeeded) { entry in
                Button("Download") {
                    LinuxRuntimeModel.shared.download()
                    Task { @MainActor in library.error = "The Linux runtime is downloading. Settings › Runtimes › Wine Linux shows the progress. Press Play again when it is done." }
                }
                Button("Use Wine iOS for this game") {
                    var changed = entry
                    // (engine-choice) back to Automatic where that is Wine iOS, else the player's own pick
                    changed.pickEngine(changed.defaultEngine == "ios" ? "auto" : "ios")
                    if GamePageSave.on { library.changedOutsidePage(changed.id) }   // (hunt2-page-save)
                    library.save(changed)
                    Task { @MainActor in launchLibraryEntry(changed) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { entry in
                Text("\(entry.title) starts on Wine Linux, which needs a Linux runtime (about \(LinuxRuntimeRelease.pinned.size / 1_000_000) MB download) before its first start.")
            }
            // (linux-auto-windows) Play moved this game to Wine iOS: say why, then start it.
            .alert("Starting on Wine iOS", isPresented: Binding(get: { engineSwitched != nil },
                                                               set: { if !$0 { engineSwitched = nil } }),
                   presenting: engineSwitched) { item in
                Button("Play") {
                    let entry = item.entry
                    engineSwitched = nil
                    Task { @MainActor in launchLibraryEntry(entry) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { item in
                Text(item.message)
            }
            #endif
            .alert("This game needs Steam", isPresented: Binding(get: { library.steamNeeded != nil },
                                                                 set: { if !$0 { library.steamNeeded = nil } })) {
                if let hint = library.steamNeeded, hint.canSwitch {
                    Button("Use Madeira Dock") { library.useMadeiraDock(hint.id); library.steamNeeded = nil }
                    Button("Not now", role: .cancel) { library.steamNeeded = nil }
                } else {
                    Button("OK", role: .cancel) { library.steamNeeded = nil }
                }
            } message: { Text(library.steamNeeded?.message ?? "") }
            .modifier(SteamClientNeedSheet(need: $steamClientNeed) { launchLibraryEntry($0, again: true) })
            .modifier(SteamWebHelperNeedSheet(need: $steamWebHelperNeed) { launchLibraryEntry($0, again: true) })
            #if !MADEIRA_WEB_ENGINE
            // CS_DEBUGGED without a debugger (JIT enabled outside Madeira): offer Madeira's own request.
            .alert("Enable JIT", isPresented: Binding(get: { library.jitNotice != nil },
                                                      set: { if !$0 { library.jitNotice = nil } })) {
                Button("Enable JIT") { library.jitNotice = nil; enableJIT() }
                Button("Later", role: .cancel) { library.jitNotice = nil }
            } message: { Text(library.jitNotice ?? "") }
            .sheet(isPresented: $jitCoordinator.showSetup) { JITSetupView() }
            #endif
            // A Steam game's saves may not be the latest (cloudClear).
            .alert(library.cloudNotice?.title ?? "Steam Cloud", isPresented: Binding(get: { library.cloudNotice != nil },
                                                                                     set: { if !$0 { library.cloudNotice = nil } })) {
                if let notice = library.cloudNotice {
                    switch notice.kind {
                    case .syncing: Button("Wait and sync") { library.cloudNotice = nil; cloudWait(notice.appID) }
                    case .unchecked: Button("Try Again") { library.cloudNotice = nil; cloudWait(notice.appID) }
                    case .conflict:
                        Button("Choose") {
                            library.cloudNotice = nil; library.cloudRetry = nil
                            library.showDetail = library.entries.first { $0.steamAppID == notice.appID }?.id
                        }
                    }
                    Button("Launch anyway") {
                        LogStore.shared.log("[steam-cloud] app=\(notice.appID) before-play: launched anyway")
                        library.cloudNotice = nil; library.cloudBypass = notice.appID
                        let retry = library.cloudRetry; library.cloudRetry = nil; retry?()
                    }
                    Button("Cancel", role: .cancel) { library.cloudNotice = nil; library.cloudRetry = nil }
                }
            } message: { Text(library.cloudNotice?.message ?? "") }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                library.refreshFlag()
                if library.enabled && library.current == nil { MetalHostView.shared.isHidden = true }
            }
            .onAppear {
                #if !MADEIRA_WEB_ENGINE
                jit_install_trap_handler()
                entitlements = EntitlementStatus.check()
                logEntitlementStatus()
                #endif
                logStore.log("[build] \(BuildStamp.text)")
                if let id = GetHelp.playerID { logStore.log("[player-id] \(id)") }
                #if MADEIRA_WEB_ENGINE
                #if DEBUG
                startFromCommandLine()
                #endif
                #endif
                DeviceDiagnostics.logStartup()
                DockOffline.begin()
                FrontendChoice.logStartup()
                DeviceLoadDiagnostics.start()
                // Madeira Dock: an unconsumed sign-in transfer from an earlier run goes.
                if wine_process_is_running() == 0 { MadeiraDock.cleanup() }
                // madeira-bcd: the Dock's Reset sets the VC++ markers back to a new prefix's
                // values, read from the bundled prefix template (DockReset.swift).
                DockReset.baselineProvider = { DockReset.templateRegistry { madeira_extract_prefix_tgz($0, $1) } }
            }
            .onReceive(NotificationCenter.default.publisher(for: SteamSignIn.didChange)) { _ in
                if !SteamSignIn.isSignedIn { MadeiraDock.cleanup() }
            }
            // A Home Screen shortcut (madeira://play?exe=...) starts its library entry,
            // now or, from a cold start, once the library is up.
            // @Published sends in willSet: the new value is not stored yet when these run, so
            // launchPendingShortcut read nil and started nothing (ipad-hook-launch: "launch <appid>: done",
            // no game, 183-188). Run it one main-loop turn later, once the value is set.
            .onReceive(ShortcutRouter.shared.$pendingExe) { v in if v != nil { DispatchQueue.main.async { launchPendingShortcut() } } }
            .onReceive(ShortcutRouter.shared.$pendingSteam) { v in   // (ipad-test-hooks)
                if let v {
                    LogStore.shared.log("[ipad-hooks] launch request for Steam app \(v) reached the library view")
                    DispatchQueue.main.async { launchPendingShortcut() }
                }
            }
            .onChange(of: library.enabled) { _, _ in launchPendingShortcut() }
            // (auto-test) The Test Run pill over a test game and the countdown before the next one (AutoTest.swift).
            .modifier(AutoTestOverlay())
    }

    /// The developer interface. Orientation comes from the view's own shape, not
    /// verticalSizeClass: iPad is .regular in BOTH orientations, so the size-class
    /// test kept the portrait tooling (badges, buttons, log) on screen after
    /// rotating. On iPad the keyboard is excluded from the measurement, otherwise
    /// raising it in portrait would make the view wider than tall; an iPhone's
    /// keyboard never does, so there the portrait layout still makes room for it.
    private var developerBody: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            Group {
                if landscape {
                    landscapeBody
                } else {
                    portraitBody
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // Rotation destroys/recreates the UIViewRepresentable across
            // this if/else (two SwiftUI identities) — HARMLESS since
            // 2026-07-05: MetalHostView is a process-lifetime singleton;
            // a fresh placeholder only re-parents the same CAMetalLayer.
            .navigationBarHidden(landscape)
            // ml1157: landscape is the desktop, edge to edge -- no status bar
            // over its top rows, and the home indicator fades out.
            .statusBarHidden(landscape)
            .persistentSystemOverlays(landscape ? .hidden : .automatic)
            // The landscape controls window re-frames to the rotated scene.
            .onChange(of: landscape) { _, _ in TouchControlsHost.attach() }
        }
        .ignoresSafeArea(UIDevice.current.userInterfaceIdiom == .pad ? .keyboard : [])
    }

    /// A library session: the game full screen in either orientation, with the
    /// library's menu button, starting screen and in-game menu drawn above it by
    /// TouchControlsOverlay (LibraryHUD), in the window above the game surface.
    private var sessionBody: some View {
        ZStack {
            Color.black
            MadeiraMetalView()
                .onAppear { TouchControlsHost.attach() }
                .onReceive(NotificationCenter.default.publisher(
                    for: UIDevice.orientationDidChangeNotification)) { _ in
                    TouchControlsHost.attach()   // re-frame to the new bounds
                }
        }
        // The game view's own size changes whenever the scene rotates, including a rotation the app
        // asked for itself (Landscape when a game starts), which posts no device-orientation
        // notification while the phone is held upright. Re-frame the controls window then too.
        .background(GeometryReader { g in
            Color.clear.onChange(of: g.size) { _, _ in
                if TouchControlsHost.followsScene { TouchControlsHost.attach() }
                TouchControlsHost.refitWhenSettled()   // (controls-refit)
            }
        })
        .ignoresSafeArea()
        .background(Color.black)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }

    /// Portrait: classic tooling layout — header, badges, 240pt game strip,
    /// key row, action buttons, log console.
    private var portraitBody: some View {
        VStack(spacing: 0) {
            // Readouts sit ABOVE the game strip, closest to the surface they
            // describe: entitlement indicators, then the present/FPS readout,
            // then the surface itself. (Only the KEY row stays below — it is
            // input, not instrumentation.)
            //
            // NOTE: the surface is a raw window-level view positioned over the
            // placeholder (MetalHostView.shared), so SwiftUI content laid "on
            // top" of the strip is covered — these rows must be siblings above
            // it, never overlays on it.
            #if !MADEIRA_WEB_ENGINE
            if let ents = entitlements {
                entitlementBadges(ents)
            }
            #else
            deviceRow
            #endif
            HStack(spacing: 6) {
                FPSOverlay()
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 4)
            MadeiraMetalView()
                .frame(height: 240)
                .background(Color.black)
                .onAppear { TouchControlsHost.attach() }
                .onReceive(NotificationCenter.default.publisher(
                    for: UIDevice.orientationDidChangeNotification)) { _ in
                    TouchControlsHost.attach()   // re-frame to the new bounds
                }
            HStack(spacing: 6) {
                if pointerPanel {
                    // The cursor button has slid to the leftmost slot and become
                    // the close control; matchedGeometryEffect animates the slide.
                    pointerToggleButton
                    pointerModeToggle
                    pointerSensSlider
                } else {
                    Group {
                        keyButton("⏎", vk: 0x0D)   // VK_RETURN
                        keyButton("␣", vk: 0x20)   // VK_SPACE
                        keyButton("Esc", vk: 0x1B) // VK_ESCAPE
                        Button { MetalBackedView.toggleKeyboard() } label: {
                            Text("⌨").font(.system(size: 20))
                                .frame(minWidth: 40, minHeight: 32)
                                .background(Color.secondary.opacity(0.25))
                                .cornerRadius(6)
                        }
                        JoystickKeyView()
                    }
                    .transition(.opacity)
                    pointerToggleButton
                    diagToggleButton
                    Spacer()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            // The expanded pad overflows this row; without a raised zIndex the
            // later VStack siblings (action buttons, log) would draw over it.
            .zIndex(10)
            // Mouse gain, pointer lock and "Right stick controls mouse" while the
            // pointer panel is open and such a device is attached, plus the
            // iPhone AssistiveTouch hint (HardwareInput.swift).
            HardwareInputSettings(open: pointerPanel)
            Divider()
            actionButtons
            Divider()
            logConsole
        }
    }

    /// Landscape: game mode. Full-height 4:3 surface centered (aspect-fit
    /// happens in MetalBackedView); ALL controls live in the pillarbox
    /// bars left/right of the game — the window-level surface would cover
    /// anything drawn over the game area itself. No header/log/nav chrome.
    private var landscapeBody: some View {
        GeometryReader { geo in
            let gameW = min(geo.size.width, geo.size.height * 4.0 / 3.0)
            let barW = max((geo.size.width - gameW) / 2.0, 44)
            ZStack {
                Color.black
                MadeiraMetalView()
                    // A launch straight into landscape never shows the portrait
                    // layout, which is otherwise what creates the controls window
                    // (its top bar carries the keyboard button here).
                    .onAppear { TouchControlsHost.attach() }
                // Controls removed for now (ml586): game-only landscape.
                // The FPS readout stays, pinned in the right pillarbox bar —
                // the window-level surface covers anything drawn over the
                // game area itself, so it cannot ride on the game view.
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    VStack {
                        FPSOverlay(compact: true)
                        Spacer()
                    }
                    .frame(width: barW)
                }
            }
        }
        .ignoresSafeArea()
        .background(Color.black)
    }

    /// Hold-to-press key: VK down on touch, VK up on release — for keys
    /// games treat as held (arrows). Same winios queue as keyButton.
    private func holdKeyButton(_ label: String, vk: Int32, big: Bool = false) -> some View {
        HoldKeyView(label: label, vk: vk, big: big)
    }

    /// Small on-screen key: posts VK down, then up 60ms later, through the
    /// winios input queue (same path as touch→mouse).
    // ml641 pointer panel ------------------------------------------------
    private var pointerToggleButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.28)) { pointerPanel.toggle() }
            // The window-level pad fades itself; see JoystickPadState.hidden.
            JoystickPadState.shared.hidden = pointerPanel
        } label: {
            Image(systemName: pointerPanel ? "xmark" : "cursorarrow")
                .font(.system(size: 17, weight: .medium))
                .frame(minWidth: 40, minHeight: 32)
                .background(Color.secondary.opacity(0.25))
                .cornerRadius(6)
        }
        .matchedGeometryEffect(id: "pointerBtn", in: pointerNS)
        .iconLabel(pointerPanel ? "Hide pointer controls" : "Pointer controls")
    }

    /// ml649: heavy diagnostics on/off, live. Stroke icon, dimmed when quiet —
    /// same visual language as the controls-visibility button.
    private var diagToggleButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            input.diagnostics.toggle()
        } label: {
            Image(systemName: "ladybug")
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(.white.opacity(input.diagnostics ? 1.0 : 0.35))
                .frame(minWidth: 40, minHeight: 32)
                .background(Color.secondary.opacity(0.25))
                .cornerRadius(6)
        }
        .iconLabel(input.diagnostics ? "Turn diagnostics off" : "Turn diagnostics on")
        .buttonStyle(.plain)
    }

    private var pointerModeToggle: some View {
        Button {
            // Touch mode is chosen in the library; this button leaves it for Absolute.
            if input.touchMode { input.touchMode = false; input.relative = false }
            else { input.relative.toggle() }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Text(input.touchMode ? "Touch" : input.relative ? "Relative" : "Absolute")
                .font(.system(size: 13, weight: .semibold))
                .frame(minWidth: 82, minHeight: 32)
                .background((input.relative ? Color.accentColor : Color.secondary).opacity(0.28))
                .cornerRadius(6)
        }
        .transition(.opacity)
    }

    /// One slider bound to whichever mode is live, so the two values are edited
    /// independently and both persist.
    private var pointerSensSlider: some View {
        HStack(spacing: 8) {
            Slider(value: input.relative ? $input.sensRel : $input.sensAbs, in: 0.10...8.0)
            Text(String(format: "%.2f", input.relative ? input.sensRel : input.sensAbs))
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
        .frame(maxWidth: .infinity)
        .transition(.opacity)
    }

    /// ml896: NOT a Button. A Button's press highlight is an implicit animation,
    /// and SwiftUI renders animations on its AsyncRenderer thread, which needs a
    /// CAPresentationModifierGroup, whose shared memory comes from a tagged
    /// purgable vm_allocate that fails once a game is running (three crash
    /// reports, all in commitAsyncValues force-unwrapping that nil). HoldKeyView
    /// changes only a colour with no animation, so it stays on the main-thread
    /// render path the rest of this UI already uses for minutes without harm.
    /// Down at touch, up at lift, which is also the correct key semantics.
    private func keyButton(_ label: String, vk: Int32) -> some View {
        HoldKeyView(label: label, vk: vk)
    }

    #if !MADEIRA_WEB_ENGINE
    private func entitlementBadges(_ ents: EntitlementStatus) -> some View {
        HStack(spacing: 8) {
            // Live debugger/JIT state, not the (macOS-only, never granted on
            // iOS) allow-jit entitlement the old badge checked.
            entitlementBadge("JIT", granted: debuggerAttached)
            entitlementBadge("Memory+", granted: ents.increasedMemory)
            entitlementBadge("64-bit VA", granted: ents.extendedVA)
            Spacer()
            // Device model rides in this row (the old standalone statusHeader
            // row above it spent ~50pt of vertical space on nothing else).
            VStack(alignment: .trailing, spacing: 0) {
                Text("Device")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(deviceInfo)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                // Which build is installed (BuildStamp, Library.swift).
                if BuildStamp.visible {
                    Text(BuildStamp.text)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Color(.systemGray2))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            debuggerAttached = isDebuggerAttached()
        }
    }

    private func entitlementBadge(_ label: String, granted: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundColor(granted ? .green : .orange)
                .font(.caption2)
            Text(label)
                .font(.caption2)
                .foregroundColor(granted ? .primary : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(granted ? Color.green.opacity(0.1) : Color.orange.opacity(0.1))
        )
    }

    private func logEntitlementStatus() {
        guard let ents = entitlements else { return }
        logStore.log("Checking entitlements...")
        // quiet-false-errors: allow-jit is a macOS entitlement iOS never grants (see
        // entitlementBadges), so "false" is every player's normal state, not JIT off; at [ERR]
        // it was GET-HELP-LOGS-88 and read as "half the players have JIT off". JIT itself is
        // the live debugger check. env.MADEIRA_QUIET_FALSE_ERRORS = 0 puts it back to [ERR].
        logStore.log("  allow-jit: \(ents.jitAllowed)" + (ents.jitAllowed ? "" : " (macOS-only, normal on iOS)"),
                     level: ents.jitAllowed ? .success : (StikJITHelper.quietFalseErrors ? .info : .error))
        logStore.log("  increased-memory-limit: \(ents.increasedMemory)", level: ents.increasedMemory ? .success : .debug)
        logStore.log("  extended-virtual-addressing: \(ents.extendedVA)", level: ents.extendedVA ? .success : .debug)
        // The memory limit is the entitlement a session needs; the address map may
        // be the standard 63 GB one.
        if !ents.increasedMemory {
            logStore.log("  Tip: Use GetMoreRam to add increased-memory-limit", level: .info)
        }
    }
    #else
    /// The device and the build, over the developer interface.
    private var deviceRow: some View {
        HStack(spacing: 8) {
            Text(deviceInfo)
                .font(.caption2)
                .foregroundColor(.secondary)
            Spacer()
            if BuildStamp.visible {
                Text(BuildStamp.text)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Color(.systemGray2))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }
    #endif

    private var actionButtons: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                if SteamSignIn.isEnabled {
                    Button("Steam sign-in") { devSheet = .steamSignIn }
                        .buttonStyle(.bordered)
                }
                if MadeiraDock.enabled {
                    Button("Madeira Dock") { devSheet = .dock }
                        .buttonStyle(.bordered)
                }
                Button("All settings") { devSheet = .allSettings }
                    .buttonStyle(.bordered)
                #if !MADEIRA_WEB_ENGINE
                Button("Enable JIT") {
                    enableJIT()
                }
                .buttonStyle(.borderedProminent)

                Button("Steam Testing") {
                    // Steam S3 first boot: virtual desktop (Steam needs a
                    // window manager) + services.exe (SCM → rpcss for Steam's
                    // COM, the chain proven in the rpcss milestone) + steam.exe
                    // itself, all launched by C:\steam-launch.bat (pushed to
                    // the prefix). Batch avoids quote-escaping hell; combase's
                    // 5s OpenSCManager retry covers the services-vs-steam race.
                    // Steam install = CrossOver copy at C:\Program Files (x86)\
                    // Steam (all boot binaries verified x86-64; steamwebhelper
                    // /libcef = 209MB → watch pool: first webhelper may fit,
                    // multiples need .text sharing). Flags: -no-cef-sandbox
                    // (sandbox can't work in Wine), -cef-disable-gpu (software
                    // render), -console (Steam's own log → our stderr). Steam
                    // WILL try to self-update through our GnuTLS stack — that
                    // attempt is itself an informative S0 re-test.
                    let deskW = 1024, deskH = 768
                    // ml589: find Steam and (re)write the launch batch. Returns
                    // false — having logged why — when there is nothing to run.
                    guard prepareSteamLaunch() else { return }
                    // ml590 STEP 1 (one-run phase check, NOT a timing measurement):
                    // arm the ml578 sock-wire probe. It answers exactly one
                    // question — does today's ~1s CM failure reach the same TLS
                    // phase ml578 did (ServerHello -> client Finished -> server
                    // encrypted records), or does it die earlier?
                    //
                    // Its numbers are NOT trustworthy as timings: no monotonic
                    // clock, a getpeername() before EVERY send/recv even after the
                    // 12-line budget is spent, and synchronous dprintf() on a path
                    // whose whole ping budget is 1000ms — it perturbs what it
                    // measures, which is why ml579 gated it off. Step 2 replaces it
                    // with a per-socket timeline (cached peer, generation counter,
                    // one line at close) that can be trusted for timing.
                    //
                    // COLD LAUNCH REQUIRED: ios_sock_wire() latches this env into a
                    // static on its FIRST call (socket.c:842), so if any earlier
                    // Wine session in this app process already touched a socket the
                    // flag is stuck off. Force-quit, launch, press this first.
                    // ml591: the phase question is ANSWERED, so the per-event
                    // probe goes back off — it distorts the very budget step 2
                    // measures. [sock-tl] replaces it and needs no env var.
                    unsetenv("MADEIRA_SOCK_WIRE")
                    // ml594 A/B: post-login hang = FEX optimizer NONTERMINATION.
                    // Chrome_InProcRendererThread (wtid 0208) sampled 9x at
                    // 97-100% CPU (cpu=277 -> 918, run=1) inside
                    // DeadFlagCalculationEliminination::ProcessBlock while EVERY
                    // other thread sat at cpu=0 and Steam presented ZERO further
                    // frames. One CompileBlock entered that pass and never came
                    // back, and the thread holds a fexlock read ref, so it can
                    // stall other FEX threads too. NOT a network/cryptnet/wineserver
                    // wait — our new guards never fired.
                    //
                    // FEX_O0 disables the default x87 + dead-flag passes
                    // (FEXCore/Source/Interface/IR/PassManager.cpp:70). Slower, but
                    // if the hang disappears the pass is convicted and the next step
                    // is disabling ONLY CreateDeadFlagCalculationEliminination().
                    // ml596: FEX_O0 has NEVER ACTUALLY BEEN TESTED, and my earlier
                    // comment here blaming it for an execute fault was WRONG.
                    // ml595 died because the JIT pool never existed: all three
                    // placement attempts returned 0x7000000000 (the forbidden guest
                    // 64G window), we logged "continuing without it", and Wine then
                    // ran with `pool not initialised` -- so LdrInitializeThunk stayed
                    // at its PE address 0x71ffd77654 instead of being redirected into
                    // the pool (a healthy run logs `redirected PC 0x71ffd77654 ->
                    // 0x12078f654`). The execute fault was the guaranteed consequence
                    // of launching without the execution substrate, and pool placement
                    // happens HERE in Swift before FEX reads any env var -- FEX_O0
                    // cannot influence it. (Caught by Sol.)
                    //
                    // Convict the dead-flag pass with a targeted FEX build that
                    // disables ONLY CreateDeadFlagCalculationEliminination(); broad O0
                    // also drops the x87 pass and proves less. unsetenv keeps a stale
                    // value from a previous launch out of play.
                    unsetenv("FEX_O0")
                    // ml597 A/B: remove ONLY DeadFlagCalculationEliminination, the pass
                    // the renderer thread was pinned inside during the ml594 hang.
                    // Everything else in the pipeline (incl. x87) stays exactly as in a
                    // known-good run, so a result here implicates or clears this one pass.
                    // The [dfe-guard] bounds ship active in BOTH arms — if the pass is
                    // exonerated and the hang recurs, they still name the failure mode.
                    // ml598 ISOLATION RUN: gate OFF, same rebuilt FEX.
                    // ml597 crashed with c000001d (ILLEGAL INSTRUCTION) after the
                    // desktop came up, but that run changed TWO things at once: my
                    // DFE gate AND ~107 lines of FEX source committed today that had
                    // never been built — the shipped xtajit64.dll dated Aug 6 while
                    // Core.cpp/IosJitAlias.cpp/TSOHandlerConfig.h and a net rewrite of
                    // WinAPI/IO.cpp were newer. Any of those can produce a
                    // miscompilation-shaped fault, so ml597 convicts nothing.
                    //   crashes again -> the REBUILD is at fault, DFE still untested
                    //   runs fine     -> disabling DFE is what breaks it
                    unsetenv("MADEIRA_NO_DFE")
                    // ml599: name the pass that corrupts the IR list.
                    //
                    // ml598 settled the mechanism: FEX hangs walking a block
                    // BACKWARDS because the intrusive Previous chain never reaches
                    // CodeBegin. Two passes make that assumption —
                    // DeadFlagCalculationEliminination::ProcessBlock and
                    // ConstrainedRAPass::Run — and the store-page freeze was the
                    // second one (PC pinned inside libarm64ecfex.dll RVA
                    // 0x100b0c-0x100cdc, all within ConstrainedRAPass::Run, for
                    // minutes at ~100% CPU while frames stayed at 4,114).
                    //
                    // Both now validate the block BEFORE touching it and repair the
                    // Previous chain from the forward chain when that is intact, so
                    // the hang should be gone either way. This var adds the sweep
                    // that reports WHICH pass first breaks the list, so the run also
                    // produces the root cause and not just the containment.
                    // ml601: SWEEP OFF. Two runs checked 118M and 47M blocks and found
                    // corruption exactly once (block 260, ml599b) — the after-every-pass
                    // sweep is not earning its cost, and it taxes every large compile.
                    // The unconditional parts STAY ON regardless of this variable: the
                    // cheap backward check at DFE and RA entry, the repair, and the
                    // bounded-walk guards. Only the attribution sweep is disabled.
                    // Set it again for a run that is specifically hunting the corrupter.
                    unsetenv("MADEIRA_IR_TOPO")
                    // ml623: TARGETED IR/RA CAPTURE for the ULTRAKILL Mono wall.
                    //
                    // FEX miscompiles ONE instruction in Mono's x86-64 emitter:
                    //   mono-2.0-bdwgc.dll+0x4db25b   mov byte ptr [rcx+2], al
                    // With RCX=0x7040140010 (valid, a fresh RWX code buffer) and AL=0x4c,
                    // it emitted `movz w6,#0x44 ; orr x8,x8,x6 ; dmb ish ; strb w8,[x6,xzr]`
                    // -- the address register still held the IMMEDIATE because the
                    // `add x6, x0, #2` that BOTH sibling branches emit was never generated,
                    // so the store landed on 0x44.
                    //
                    // This prints that instruction's IR after the frontend and after every
                    // pass, plus the emitted host bytes. The last stage at which the address
                    // computation still exists names the culprit: frontend/decoder, a named
                    // pass, RA liveness, or the ARM emitter.
                    //
                    // Compile-time only, capped at 4 captures. Unset it for a normal run.
                    setenv("MADEIRA_IRCAP_RVA", "0x4db25b", 1)
                    setenv("MADEIRA_IRCAP_MODULE", "mono-2.0-bdwgc.dll", 1)
                    setenv("MADEIRA_EXE", "explorer.exe", 1)
                    setenv("MADEIRA_ARGS",
                           "/desktop=shell,\(deskW)x\(deskH) cmd /c C:\\steam-launch.bat", 1)
                    setenv("MADEIRA_DESKTOP", "1", 1)
                    setenv("MADEIRA_SCREEN_W", String(deskW), 1)
                    setenv("MADEIRA_SCREEN_H", String(deskH), 1)
                    winios_display_mode_changed(Int32(deskW), Int32(deskH))
                    // ml371: surfdump ground truth — the "frozen desktop"
                    // question (fresh pixels never presented vs nothing
                    // painting upstream) is undecidable from the log alone
                    // because the [winios] present line caps at 12.
                    // ml556: surface PNG dumping also off for the clean baseline —
                    // it encodes a PNG on the present path. Restore "1" to re-enable.
                    unsetenv("MADEIRA_DUMP_SURFACES")
                    // ml493: bursts of N CONSECUTIVE frames per window. The
                    // login window's black regions change every frame, which
                    // the 2s-throttled first/latest dump can never show —
                    // adjacent frames are the only way to measure what moves.
                    setenv("MADEIRA_SURF_SEQ", "10", 1)
                    // ml515: SRCWATCH RE-ENABLED, now hooked in the MACH
                    // exception handler (where guest faults are actually
                    // delivered) instead of segv_handler. It consumes its own
                    // faults BEFORE every other classification and marks them
                    // handled via the canonical thread_set_state path, so a
                    // protection fault can no longer reach the guest as an AV.
                    // ml514 hooked the wrong path: 0 faults, black window 2/2.
                    /* ml530 (#78): srcwatch subject = the assembled steamui JS buffer, not the
                     // render bitmap. "1" would mean the legacy render subject, and the
                     // watch arms only ONCE — so with both call sites live, whichever ran
                     // first would silently win and the other would never arm at all.
                     //
                     // Target: V8 reports `SyntaxError: Invalid or unexpected token` on
                     // steamui JS that our file reads deliver byte-perfect (ml489: 73/73
                     // MATCH, the failing file 100% verified through NtReadFile). That is
                     // the DOMINANT Steam variance — 27 of 45 attempts stall right after
                     // BrowserReady because the UI script never parses — and the same
                     // corrupter family as the render glitch, so it buys both. */
                    /* ml533: back to the RENDER subject — the js subject is structurally
                    // blocked (the failing steamui files are read through a reused 64KB
                    // chunk buffer, so no assembled buffer exists in our view). The render
                    // watch now names the CALLER via the guest return address at [RSP],
                    // which is what the block-granular RIP could never do. */
                    // ml556 CLEAN-BASELINE TEST: srcwatch OFF.
                    //
                    // It write-protects the render bitmap and takes a Mach fault
                    // per page ON THE RENDER HOT PATH, and the correlation across
                    // this session is stark:
                    //     attributions 1824/2370/426/2721 -> run dies at 36-52 s
                    //     attributions 0/0/0              -> run reaches 94-106 s
                    // Runs carrying our instrumentation die in roughly half the
                    // time. Before attributing the crash to Steam or to FEX we owe
                    // ourselves the one-variable control: does it still crash with
                    // the probe off? Re-enable by restoring "render".
                    // ml574: arm the dead-release detector in wineserver.
                    // O(n) walk of object_list on every release_object — slow by
                    // design, diagnostic only. Set to "0" to disarm.
                    // ml579: DISABLED. It walks the global wineserver object list on
                    // EVERY release_object() — O(n) in the single-threaded server. It
                    // already caught the free_async_queue over-release (ml574) and that
                    // fix is shipped; leaving the detector armed just starves the server,
                    // and Steam allows each CM ping only 1000 ms. Set to "1" to re-arm.
                    setenv("MADEIRA_DEAD_RELEASE", "0", 1)
                    setenv("MADEIRA_SRCWATCH", "off", 1)
                    // ml548: restrict srcwatch to the row band where displacement
                    // was actually MEASURED, so the 400-attribution budget is not
                    // spent on the full-frame clear (which touches every page
                    // first and made the content painters invisible in ml517).
                    // Band from ml543 frame 009: the Steam logo core landed at
                    // (96,188) instead of (350,188) — exactly -254 px, one tile
                    // pitch — so rows 150..230 bracket the displaced element.
                    // ml550: was "150,230" — chosen for the SPLASH logo. On a
                    // login-window run that band produced ZERO attributions
                    // (426 on the splash run), because nothing painted there.
                    // Widen to most of the surface so the watch follows whatever
                    // the frame actually draws; the per-page budget still bounds
                    // the fault cost.
                    setenv("MADEIRA_SRCWATCH_ROWS", "0,400", 1)
                    // ml527 (#82 RETEST, ONE VARIABLE): run V8 with its JIT on.
                    //
                    // ml526's phase timeline made the case concrete — of ~39s to
                    // the login window, the single biggest block is 13.0s of
                    // BrowserReady -> GetDesiredSteamUIWindows, i.e. Steam's UI
                    // JavaScript booting, and interpreted V8 costs 5-20x there.
                    //
                    // #82 convicted jitless-off because both trial runs parked
                    // CrBrowserMain shortly after BrowserReady (ml474b +104s,
                    // ml475 +4s). ⚠️ Both ran with StikDebug attached and
                    // spinning, when every trap was a round-trip to a starved
                    // debugger — the overhead that made webhelper bring-up 89s
                    // instead of 9s (b439be6). V8's JIT emits runtime x86, the
                    // heaviest trap/compile workload in the process, so it is
                    // exactly what that overhead punished worst. The verdict may
                    // not survive early detach.
                    //
                    // ⛔ VERDICT (ml527, 2 runs): #82 SURVIVES early detach — jitless
                    // stays ON. Both jitless-off runs died in the SAME window ml474b
                    // and ml475 died in: right after BrowserReady, before
                    // GetDesiredSteamUIWindows was ever reached (13:20:19 and
                    // 13:22:45), so 4/4 across two completely different debugger
                    // regimes. The failure MODE changed — a c0000005 ->
                    // chrome_elf.dll+0xd4153 -> ffff7001 Crashpad termination rather
                    // than #82's park in NtWaitForAlertByThreadId — but the window is
                    // identical, and jitless-ON reaches the login window repeatedly
                    // through that same window.
                    //
                    // No consolation prize either: BrowserReady took 12s and 10s with
                    // the JIT on vs 8-11s (median 9s) with it off, because V8's JIT
                    // emits runtime x86 that FEX must then compile. So the debugger
                    // overhead was NOT what convicted jitless-off, and the 13s of
                    // Steam UI JavaScript stays unmeasured — neither run survived to
                    // reach it.
                    //
                    // Flip to "0" only alongside a fix for the post-BrowserReady death.
                    setenv("MADEIRA_JITLESS", "1", 1)
                    // ml514 note (kept for the record): The ml514 watch
                    // armed correctly (76 pages protected) but logged ZERO
                    // faults and produced an all-black window on two runs: the
                    // hook went in the BSD segv_handler, while guest faults in
                    // this port are handled IN-MACH by the exception server, so
                    // the protection fault was delivered to the guest as an AV
                    // and killed Chromium's paint. A probe must never break the
                    // path it measures. To revive it, hook the Mach exception
                    // server (where ios_emulate_unaligned_guest_access already
                    // runs), not segv_handler, and re-enable this env var.
                    // ml502 sentinel: DELIBERATELY NOT ENABLED. It stamps
                    // magenta into currently-black pixels, and on windows
                    // Chromium does not fully rewrite it SURVIVES and reaches
                    // the screen (console 0x200bc hit untouched=177891 in one
                    // round). It answered its question in ml503/ml504 —
                    // untouched=0 on the login window proved Chromium writes
                    // every pixel — so it must not ship enabled. Re-enable
                    // with MADEIRA_SURF_SENTINEL=1 if the question returns.
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                #else
                Button("Steam (Windows client)") {
                    // The client itself, from the prefix, on a desktop: C:\\steam-launch.bat starts it.
                    let (deskW, deskH) = configuredDesktopSize(default: (1024, 768))
                    guard prepareSteamLaunch() else { return }
                    setenv("MADEIRA_EXE", "explorer.exe", 1)
                    setenv("MADEIRA_ARGS", "/desktop=shell,\(deskW)x\(deskH) cmd /c C:\\steam-launch.bat", 1)
                    setenv("MADEIRA_DESKTOP", "1", 1)
                    setenv("MADEIRA_SCREEN_W", String(deskW), 1)
                    setenv("MADEIRA_SCREEN_H", String(deskH), 1)
                    winios_display_mode_changed(Int32(deskW), Int32(deskH))
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                #endif

                resolutionPicker

                Button("Wine Virtual Desktop") {
                    // S3-pre R2v2: raw rpcss.exe CANNOT run standalone —
                    // its wmain unconditionally StartServiceCtrlDispatcherW's
                    // (rpcss_main.c:282), which RPCs back to the SCM; without
                    // services.exe it raised + wedged in
                    // service_run_main_thread, and explorer's
                    // CoRegisterClassObject wedged behind it (seq-3680 run).
                    // Proper bootstrap: explorer's cmdline child = services.exe
                    // (SCM host, windows-subsystem = no console). It creates
                    // \pipe\svcctl early, runs auto-start services (MountMgr/
                    // Eventlog/NDIS/nsiproxy/PlugPlay — winedevice/plugplay
                    // are bundled; failures tolerated), and combase's
                    // start_rpcss then demand-starts RpcSs through the SCM
                    // with a 30s start-pending wait → rpcss runs as services'
                    // child (3-deep tree, proven depth) with a proper
                    // dispatcher connection → epmapper up → real COM.
                    // Known risk: if shellwindows_init beats services.exe's
                    // RPC_Init, OpenSCManager fails → watch whether that
                    // fails fast or hits the RaiseException→CS wedge again.
                    // ml1127: `desktop-size = WxH` in madeira.cfg (the Resolution
                    // menu writes it). ml1157/ml1172: otherwise the screen's own
                    // shape (ResolutionChoices), so the desktop fills a landscape
                    // screen with no bars.
                    let (deskW, deskH) = configuredDesktopSize(default: ResolutionChoices.defaultSize())
                    setenv("MADEIRA_EXE", "explorer.exe", 1)
                    #if !MADEIRA_WEB_ENGINE
                    setenv("MADEIRA_ARGS",
                           "/desktop=shell,\(deskW)x\(deskH) C:\\windows\\system32\\services.exe", 1)
                    #else
                    setenv("MADEIRA_ARGS",
                           "/desktop=shell,\(deskW)x\(deskH)", 1)
                    #endif
                    setenv("MADEIRA_DESKTOP", "1", 1)
                    setenv("MADEIRA_SCREEN_W", String(deskW), 1)
                    setenv("MADEIRA_SCREEN_H", String(deskH), 1)
                    winios_display_mode_changed(Int32(deskW), Int32(deskH))
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.mint)

                #if !MADEIRA_WEB_ENGINE
                // ml741: Stray (UE4). Launch the shipping binary DIRECTLY rather
                // than Stray.exe -- the launcher builds its child's command line
                // itself and passed only "Hk_project", so Unreal picked its
                // default RHI. That default is DX12 for this title and we only
                // implement D3D11, which is why the first run sat on an
                // unsignalled event for 97s at startup instead of failing loudly.
                //
                // Args are overridable at runtime from Documents/madeira-args.txt
                // so UE4 flags can be tried without a rebuild; the string below is
                // the default when that file is absent.
                Button("Stray (UE4, -dx11)") {
                    setenv("MADEIRA_EXE",
                           "C:\\Program Files\\Stray\\Hk_project\\Binaries\\Win64\\Stray-Win64-Shipping.exe", 1)
                    var args = "Hk_project -dx11 -windowed"
                    if let txt = MadeiraConfig.get("args") {
                        let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !v.isEmpty { args = v }
                    }
                    setenv("MADEIRA_ARGS", args, 1)
                    unsetenv("MADEIRA_DESKTOP")
                    logStore.log("Stray: args = \(args)")
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)

                // Valley of the Ancient (UE5). Like Stray, the LAUNCHER builds its
                // own child command line and passes only the project name, so any
                // flag we want has to go on the shipping binary directly. Measured
                // from a real run: AncientGame.exe spawns
                //   AncientGame-Win64-Shipping.exe ValleyoftheAncient
                // and nothing else, which is why the launcher is skipped here.
                //
                // Flags come from Documents/madeira-valley-args.txt so a UE switch
                // can be tried without rebuilding and reinstalling. The default
                // carries -ansimalloc because the first two runs both died with
                //   FMallocBinned2 Attempt to free an unrecognized block 885560000
                // at the same address, before any RHI work. Selecting a different
                // allocator says whether that is Binned2's own bookkeeping or a
                // genuine bad free; delete the flag to reproduce the fatal.
                Button("Valley of the Ancient (UE5)") {
                    setenv("MADEIRA_EXE",
                           "C:\\Program Files\\Valley of the Ancient - DX12\\ValleyoftheAncient\\Binaries\\Win64\\AncientGame-Win64-Shipping.exe", 1)
                    var args = "ValleyoftheAncient -windowed -ansimalloc"
                    if let txt = MadeiraConfig.get("valley-args") {
                        let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !v.isEmpty { args = v }
                    }
                    setenv("MADEIRA_ARGS", args, 1)
                    unsetenv("MADEIRA_DESKTOP")
                    logStore.log("Valley: args = \(args)")
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.mint)

                Button("Thumper (standalone)") {
                    // Game lives at Documents/wine/drive_c/Program Files/Thumper/
                    // (copied into the prefix by hand during development).
                    setenv("MADEIRA_EXE",
                           "C:\\Program Files\\Thumper\\THUMPER_win10.exe", 1)
                    unsetenv("MADEIRA_ARGS")
                    unsetenv("MADEIRA_DESKTOP")
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.pink)

                Button("x64 DX11 cube") {
                    setenv("MADEIRA_EXE", "cube-x64.exe", 1)
                    unsetenv("MADEIRA_ARGS")
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)

                // madeira-d3d12 M2: an x86-64 guest driving the ARM64EC D3D12
                // runtime. Creates device/queue/allocator/list/fence, records
                // and closes an empty list, executes it, signals a fence and
                // wakes an event waiter, plus the refusal cases. Prints a build
                // marker naming which architecture it actually reached, which
                // states the loader question as evidence rather than assumption.
                // The visible one: an x86-64 Windows program drawing a rotating
                // cube through our D3D12 interfaces and presenting into the
                // host window. Shaders are still matched fixtures rather than
                // runtime-converted DXIL, which the window title states.
                Button("D3D12 cube") {
                    setenv("MADEIRA_EXE", "d3d12-cube-x64.exe", 1)
                    unsetenv("MADEIRA_ARGS")
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)

                Button("D3D12 M2 ABI") {
                    setenv("MADEIRA_EXE", "d3d12-m2-x64.exe", 1)
                    unsetenv("MADEIRA_ARGS")
                    unsetenv("MADEIRA_DESKTOP")
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)

                // ml731c: one-second check of the Windows clock contract
                // (GetTickCount64 / system time / unbiased interrupt time /
                // QueryPerformanceCounter). Verifying this by hand previously
                // cost a five-minute game run plus a control-log comparison,
                // and the game is too unstable to serve as a measuring tool.
                // Each clock is checked separately so a partial failure names
                // itself: QPC passing alone is the shared-page signature.
                Button("x64 clock test") {
                    setenv("MADEIRA_EXE", "clocktest-x64.exe", 1)
                    unsetenv("MADEIRA_ARGS")
                    unsetenv("MADEIRA_DESKTOP")
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)

                // ml1131: per-call cost of the imports the game's critical threads
                // live in (GetLastError, QPC, SetEvent, critical sections, heap,
                // event ping-pong, contended sections). Results in the log and in
                // C:\calltest.txt.
                Button("x64 call cost") {
                    setenv("MADEIRA_EXE", "calltest-x64.exe", 1)
                    unsetenv("MADEIRA_ARGS")
                    unsetenv("MADEIRA_DESKTOP")
                    runWineFullSequence()
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)

                Button("arm64 DX11 cube") {
                    runTriangleTest()
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                #else
                Button("Wine configuration") {
                    setenv("MADEIRA_EXE", "winecfg.exe", 1)
                    unsetenv("MADEIRA_ARGS")
                    setenv("MADEIRA_DESKTOP", "1", 1)
                    runWineFullSequence()
                }
                .buttonStyle(.bordered)
                #endif

                Button("Clear Log") {
                    logStore.clear()
                }
                .buttonStyle(.bordered)
                .tint(.red)

                // Back to the library interface (FrontendChoice), at the next start.
                Button("Use New Interface") {
                    FrontendChoice.choose(new: true)
                    showFrontendRestart = true
                }
                .buttonStyle(.bordered)
                .tint(.indigo)
            }
            .padding()
        }
        .alert("Restart Madeira", isPresented: $showFrontendRestart) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Close Madeira from the app switcher and open it again to use the new interface.")
        }
        // One sheet for the strip, not one per button: a sheet attached to a
        // button closed again whenever this often-redrawn screen rebuilt it.
        .sheet(item: $devSheet) { sheet in
            switch sheet {
            case .steamSignIn: SteamSignInView()
            case .gogSignIn: GOGSignInView()
            case .epicSignIn: EpicSignInView()
            case .eaSignIn: EASignInView()
            case .amazonSignIn: AmazonSignInView()
            case .xboxSignIn: XboxSignInView()
            #if !MADEIRA_WEB_ENGINE
            case .dock: MadeiraDockView { startDock($0, compactPool: $1) }
            #else
            case .dock: MadeiraDockView { game, _ in startDock(game) }
            #endif
            case .allSettings: AllSettingsView()
            case .storageDelete: EmptyView()
            }
        }
    }
    #if !MADEIRA_WEB_ENGINE

    private func runTriangleTest() {
        logStore.log("D3D11 triangle test: full sequence", level: .info)
        // Reuse the existing full Wine sequence but target triangle.exe.
        // WineProcessBridge has the program baked in for now — to flip it
        // requires a signature change. For this iteration we rely on the
        // build's WineProcessBridge.m pointing at triangle.exe.
        runWineFullSequence()
    }
    #endif

    private var logConsole: some View {
        let entries = logStore.entries.sorted(by: { $0.lastTimestamp > $1.lastTimestamp })
        return List(entries) { entry in
            HStack(alignment: .top, spacing: 8) {
                // Timestamp of LAST occurrence
                Text(timeString(entry.lastTimestamp))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(width: 64, alignment: .leading)
                // Level chip
                Text(entry.level.rawValue)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(colorForLevel(entry.level))
                    .frame(width: 28, alignment: .leading)
                // Last raw message (the most recent line that matched this signature)
                Text(entry.lastRaw)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                // Count badge (only if count > 1)
                if entry.count > 1 {
                    Text("×\(entry.count)")
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.2))
                        .cornerRadius(4)
                        .foregroundColor(.secondary)
                }
            }
            .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
        }
        .listStyle(.plain)
    }

    // ml540: ONE formatter for the whole app, built once on first use.
    //
    // This used to construct a fresh DateFormatter on every call — once per log
    // row per body evaluation — and each new instance opens ICU underneath
    // (udat_open -> SimpleDateFormat::initialize). That is not just wasteful,
    // it is where ml539 died: after Wine's main thread exited, ICU ran
    // _platform_strcmp on a pointer into that dead thread's stack (x0 sat 0x68C
    // below its recorded tsd_base) and took the whole app down. A single
    // long-lived formatter does the ICU open ONCE, at first log render, long
    // before Wine exists.
    private static let hhmmss: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // Main-thread only (SwiftUI body evaluation) — DateFormatter is not safe to
    // share across threads.
    private func timeString(_ date: Date) -> String {
        ContentView.hhmmss.string(from: date)
    }

    #if !MADEIRA_WEB_ENGINE
    private var statusColor: Color {
        switch jitStatus {
        case .unknown: return .gray
        case .testing: return .yellow
        case .available: return .green
        case .mappingOnly: return .orange
        case .unavailable: return .red
        }
    }

    private var statusText: String {
        switch jitStatus {
        case .unknown: return "Not tested"
        case .testing: return "Testing..."
        case .available: return "Available"
        case .mappingOnly: return "Needs debugger"
        case .unavailable: return "Unavailable"
        }
    }

    #endif
    private var deviceInfo: String {
        var sysinfo = utsname()
        uname(&sysinfo)
        let machine = withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
        return machine
    }

    private func colorForLevel(_ level: LogStore.LogEntry.Level) -> Color {
        switch level {
        case .info: return .blue
        case .success: return .green
        case .error: return .red
        case .debug: return .gray
        }
    }
    #if !MADEIRA_WEB_ENGINE

    private func runJITTest() {
        jitStatus = .testing
        logStore.log("Starting JIT test...")

        DispatchQueue.global(qos: .userInitiated).async {
            let result = jit_test_execute()

            DispatchQueue.main.async {
                switch result {
                case 42:
                    jitStatus = .available
                    logStore.log("JIT is fully functional!", level: .success)
                case -2:
                    jitStatus = .unavailable
                    logStore.log("CS_DEBUGGED not set. Use StikDebug to enable JIT for this app.", level: .error)
                    DispatchQueue.global(qos: .userInitiated).async {
                        let mappingOk = jit_test_mapping()
                        DispatchQueue.main.async {
                            if mappingOk {
                                jitStatus = .mappingOnly
                                logStore.log("Dual mapping works. Enable JIT via StikDebug to unlock execution.", level: .success)
                            }
                        }
                    }
                case -3:
                    jitStatus = .unavailable
                    logStore.log("Fault loop detected — try 'Test JIT (Alt)' for debugger-allocated memory", level: .error)
                default:
                    jitStatus = .unavailable
                    logStore.log("JIT test failed with result: \(result)", level: .error)
                }
            }
        }
    }

    private func runJITTestStrategy2() {
        jitStatus = .testing
        logStore.log("Starting JIT test (Strategy 2: debugger-allocated RX)...")

        DispatchQueue.global(qos: .userInitiated).async {
            let result = jit_test_execute_strategy2()

            DispatchQueue.main.async {
                switch result {
                case 42:
                    jitStatus = .available
                    logStore.log("JIT is fully functional (strategy 2)!", level: .success)
                case -2:
                    jitStatus = .unavailable
                    logStore.log("CS_DEBUGGED not set. Use StikDebug to enable JIT.", level: .error)
                case -3:
                    jitStatus = .unavailable
                    logStore.log("Fault loop — debugger-allocated pages also rejected", level: .error)
                default:
                    jitStatus = .unavailable
                    logStore.log("Strategy 2 failed with result: \(result)", level: .error)
                }
            }
        }
    }

    private func runFEXTest() {
        guard !ObeliskLinuxSession.shared.requiresRestart else {
            logStore.log("Restart Madeira before using the native FEX test after Linux.", level: .error)
            return
        }
        logStore.log("Starting FEX-Emu integration test...")
        jitStatus = .testing

        // Set up FEX log callback
        fex_set_log_callback { msg in
            if let msg = msg {
                let str = String(cString: msg)
                DispatchQueue.main.async {
                    LogStore.shared.log(str, level: .debug)
                }
            }
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let result = fex_test_execute()

            DispatchQueue.main.async {
                switch result {
                case 42:
                    jitStatus = .available
                    logStore.log("FEX-Emu test PASSED: x86-64 code returned 42!", level: .success)
                case -1:
                    jitStatus = .unavailable
                    logStore.log("FEX-Emu test FAILED (init/setup error)", level: .error)
                default:
                    jitStatus = .unavailable
                    logStore.log("FEX-Emu test returned \(result)", level: .error)
                }
            }
        }
    }

    /// A JIT failure goes where the player can act on it: the Settings › JIT row, or a top banner
    /// (JITFailure, JITSetup.swift). env.MADEIRA_JIT_ERROR_ROW = 0 keeps the library's alert.
    private func reportJITFailure(_ message: String, fix: String?, problem: JITCoordinator.ConnectionProblem?) {
        guard MadeiraConfig.flag("MADEIRA_JIT_ERROR_ROW") else { library.error = message; return }
        library.retryJIT = { enableJIT() }
        library.jitFailure = JITFailure(message: message, fix: fix, problem: problem)
    }

    private func enableJIT() {
        library.jitFailure = nil
        // Explains why JIT cannot be enabled on a copy signed without get-task-allow; 0 opens StikDebug regardless.
        // A debugger can attach only to a process whose signature carries
        // get-task-allow (a development signature). A copy signed with a
        // distribution or enterprise certificate lacks it, StikDebug can never
        // attach, and CS_DEBUGGED never appears however often this is tapped.
        if !SigningStatus.current.debuggable, MadeiraConfig.flag("MADEIRA_JIT_SIGNING_CHECK") {
            jitStatus = .unavailable
            logStore.log(String(format: "[jit-signing] get-task-allow is missing (cs-flags=0x%x): no debugger can attach to this copy, "
                                + "so JIT cannot be enabled. Reinstall Madeira with a development certificate.",
                                SigningStatus.current.flags), level: .error)
            if library.enabled {
                reportJITFailure(SigningStatus.notDebuggableMessage, fix: "Reinstall Madeira with a development certificate.", problem: nil)
            }
            launchAfterJITEnded(started: false)
            return
        }
        jitStatus = .testing
        logStore.log("Requesting JIT with \(jitCoordinator.resolvedMethod.title)...")

        jitCoordinator.enable { result in
            switch result {
            case .success:
                jitStatus = .available
                logStore.log("JIT enabled! Debugger attached.", level: .success)
                launchAfterJITEnded(started: true)
            case .failure(let failure):
                launchAfterJITEnded(started: false)
                if let coordinatorError = failure as? JITCoordinator.CoordinatorError,
                   case .setupRequired = coordinatorError {
                    jitStatus = .unknown
                    // (hunt-launch-end) The JIT setup sheet is up: Play's starting screen, a window above it, goes.
                    if HuntLaunchEnd.on { library.preparing = nil }
                    return
                }
                jitStatus = .unavailable
                logStore.log("Failed to enable JIT: \(failure.localizedDescription)", level: .error)
                if library.enabled {
                    let problem = jitCoordinator.connectionProblem.flatMap { $0.message == failure.localizedDescription ? $0 : nil }
                    reportJITFailure(failure.localizedDescription, fix: nil, problem: problem)
                }
            }
        }
    }

    /// Enable JIT finished: a Play that waited for it starts its game, only when the
    /// debugger is attached (so the start cannot ask for JIT again) and nothing else
    /// started meanwhile. A failure drops it: a later Enable JIT starts no game.
    private func launchAfterJITEnded(started: Bool) {
        guard let launch = launchAfterJIT else { return }
        launchAfterJIT = nil
        library.startingJIT = nil
        guard started, StikJITHelper.ready, library.current == nil, wine_process_is_running() == 0 else {
            logStore.log("[jit-on-play] JIT did not come on: the game was not started")
            // A failure has its own error; this one closes the details page as well.
            if started, library.current == nil { library.error = "JIT is on, but the game could not start. Tap Play again." }
            return
        }
        logStore.log("[jit-on-play] JIT is on: starting the game")
        launch()
    }

    /// Whether a launch may ask for the JIT pool. In the library, `then` makes Play
    /// enable JIT itself (the same flow as Enable JIT, LocalDevVPN and the Madeira JIT
    /// shortcut included) and start the game once the debugger is attached; that also
    /// covers CS_DEBUGGED set with no debugger attached (JIT enabled from StikDebug's
    /// own list, which attaches and leaves). Without `then`, the library offers
    /// Madeira's Enable JIT instead of starting a launch that cannot get its pool.
    private func jitReadyForLaunch(inLibrary: Bool, entry: UUID? = nil, then launch: (() -> Void)? = nil) -> Bool {
        if StikJITHelper.ready { return true }
        if inLibrary, let launch {
            logStore.log("[jit-on-play] JIT is not on: enabling it, then starting the game")
            launchAfterJIT = launch
            library.startingJIT = entry
            if jitStatus != .testing { enableJIT() }   // a second Play while it runs only replaces the game
            return false
        }
        if StikJITHelper.flaggedWithoutDebugger {
            logStore.log("[jit-debugger] launch held: CS_DEBUGGED is set but no debugger is attached; "
                         + "JIT has to be enabled again from Madeira", level: .error)
            if inLibrary { library.jitNotice = StikJITHelper.noDebuggerMessage }
        } else {
            logStore.log("JIT not enabled. Press 'Enable JIT' first.", level: .error)
            if inLibrary { library.error = "Enable JIT before playing." }
        }
        return false
    }
    #else
    private func jitReadyForLaunch(inLibrary: Bool, entry: UUID? = nil, then launch: (() -> Void)? = nil) -> Bool { true }
    #endif

    /// Whether a Steam game may start as far as its Steam Cloud saves go. If a sync
    /// is running, the last check failed or never ran, or saves wait for a choice,
    /// an alert asks first; `retry` starts the game again from there. A check that
    /// is only old is repeated first, without asking.
    private func cloudClear(_ appID: Int, name: String, retry: @escaping () -> Void) -> Bool {
        guard library.enabled else { return true }
        if library.cloudBypass == appID { library.cloudBypass = nil; return true }
        guard let hold = SteamOwnedLibrary.shared.cloudHold(appID) else { return true }
        library.cloudRetry = retry
        if hold == .stale { cloudWait(appID); return false }
        // The game's own check is running: Play waits for it a short while, then asks.
        if hold == .syncing, SteamOwnedLibrary.shared.cloudCheckOnly(appID) {
            LogStore.shared.log("[steam-cloud] app=\(appID) before-play: waiting for the running check")
            cloudWait(appID, patience: 20); return false
        }
        LogStore.shared.log("[steam-cloud] app=\(appID) before-play: held \(hold)")
        library.cloudNotice = cloudNotice(appID, name: name, hold: hold)
        return false
    }

    private func cloudNotice(_ appID: Int, name: String, hold: SteamOwnedLibrary.CloudHold) -> LibraryModel.CloudNotice {
        switch hold {
        case .syncing, .stale:
            return .init(appID: appID, kind: .syncing, title: "Steam Cloud is still syncing",
                         message: "\(name)'s saves are still being checked or downloaded. Starting now may leave you on older saves.")
        case .unchecked(let why):
            return .init(appID: appID, kind: .unchecked, title: "Steam Cloud could not be checked",
                         message: "Madeira does not know whether \(name)'s saves on this device are the latest."
                            + (why.map { " (\($0))" } ?? "") + " If another device has newer saves, starting now means choosing between them later.")
        case .conflict(let count):
            return .init(appID: appID, kind: .conflict, title: "Saves differ from Steam Cloud",
                         message: "\(count) of \(name)'s save\(count == 1 ? "" : "s") differ\(count == 1 ? "s" : "") between this device and Steam Cloud. Choose which to keep on the game's page, or start with this device's saves.")
        }
    }

    /// Syncs the game's saves, then starts it; if the saves are still not settled, asks again.
    private func cloudWait(_ appID: Int, patience: Int = 120) {
        guard SteamOwnedLibrary.shared.cloudWaitingFor == nil else { return }
        let name = MadeiraDock.games(drive: MadeiraDock.drive).first { $0.id == appID }?.name ?? "This game"
        Task { @MainActor in
            let hold = await SteamOwnedLibrary.shared.settleCloud(appID, patience: patience)
            guard !StartStopClean.on || library.current == nil else { library.cloudRetry = nil; return }   // another game started while it synced
            if let hold {
                library.cloudNotice = cloudNotice(appID, name: name, hold: hold)
            } else {
                let retry = library.cloudRetry; library.cloudRetry = nil; retry?()
            }
        }
    }

    /// A Home Screen shortcut waiting for the library (a link opened at a cold start
    /// arrives before the library is up).
    /// Then the Steam game the last run's game asked to start (NextSteamApp), or else the
    /// game whose Play the last run held for a restart (NextLibraryGame).
    private func launchPendingShortcut() {
        guard library.enabled, library.current == nil else {
            // (reached-gameplay) a hook launch must never wait silently (pendingSteam is only ever set by the iPad test hooks).
            if let waiting = ShortcutRouter.shared.pendingSteam {
                LogStore.shared.log("[ipad-hooks] launch of Steam app \(waiting) is waiting: library.enabled=\(library.enabled) game running=\(library.current != nil)")
            }
            return
        }
        // (ipad-test-hooks) madeira://launch?steam=<appid>: only ever set on the iPad test build (IPadTestHooks.handle).
        if let appID = ShortcutRouter.shared.pendingSteam {
            ShortcutRouter.shared.pendingSteam = nil
            _ = NextSteamApp.take(); _ = NextLibraryGame.take()
            guard let entry = library.entries.first(where: { $0.steamAppID == appID }) else {
                LogStore.shared.log("[ipad-hooks] launch: Steam app \(appID) is not in the library: not started", level: .error); return
            }
            LogStore.shared.log("[ipad-hooks] launch: starting Steam app \(appID) (\(entry.title))")
            launchLibraryEntry(entry)
            // (reached-gameplay) say 6 s later whether a session really started (JIT, Steam Cloud and drive holds end a start quietly).
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                LogStore.shared.log("[ipad-hooks] launch check 6 s after Play: game running=\(library.current != nil) jit=\(StikJITHelper.ready) "
                    + "error=\(library.error ?? "none")")
            }
            return
        }
        if let exe = ShortcutRouter.shared.pendingExe {
            ShortcutRouter.shared.pendingExe = nil
            #if !MADEIRA_WEB_ENGINE
            _ = NextSteamApp.take(); _ = NextLibraryGame.take()
            launchShortcut(exe); return
            #else
            launchShortcut(exe)
            #endif
        }
        #if !MADEIRA_WEB_ENGINE
        guard LibraryModel.sessionsThisRun == 0 else { return }
        let heldGame = NextLibraryGame.take()
        if let appID = NextSteamApp.take() {
            guard let entry = library.entries.first(where: { $0.steamAppID == appID }) else {
                LogStore.shared.log("[dock-steam-run] app \(appID) is not in the library: not started", level: .error); return
            }
            LogStore.shared.log("[dock-steam-run] starting app \(appID), which the last run's game asked for")
            launchLibraryEntry(entry); return
        }
        guard let heldGame else { return }
        guard let entry = library.entries.first(where: { $0.id == heldGame }) else {
            LogStore.shared.log("[session-once] the game held for the restart is no longer in the library: not started", level: .error); return
        }
        LogStore.shared.log("[session-once] starting \(entry.title), which Play asked for before the restart")
        launchLibraryEntry(entry)
        #endif
    }

    /// A Home Screen shortcut starts a game that is in the library, by its Windows
    /// path. A link names any path, so one for a program not in the library starts
    /// nothing: add it to the library first.
    private func launchShortcut(_ exe: String) {
        let key = exe.lowercased()
        if let entry = library.entries.first(where: { $0.desktop != true && $0.windowsPath.lowercased() == key }) {
            // The same check as Play on the game's page (LibraryDetail.start).
            if StartStopClean.on, entry.steamAppID.map({ SteamOwnedLibrary.shared.downloads[$0] != nil
                || Hunt2HeldStart.on && StoreDownloadSafe.on && SteamOwnedLibrary.shared.hasPartialDownload($0) }) == true   // (hunt2-held-start)
                || entry.epicAppName.map({ EpicLibrary.shared.downloads[$0] != nil || EpicLibrary.shared.updateUnfinished($0) }) == true
                || entry.gogProductID.map({ GOGLibrary.shared.downloads[$0] != nil || GOGLibrary.shared.updateUnfinished($0) }) == true
                || entry.eaOfferID.map({ EALibrary.shared.downloads[$0] != nil || EALibrary.shared.updateUnfinished($0) }) == true
                || entry.amazonProductID.map({ AmazonLibrary.shared.downloads[$0] != nil }) == true
                || entry.itchGameID.map({ ItchLibrary.shared.downloads[$0] != nil }) == true {
                LogStore.shared.log("[shortcut] \(exe) has an unfinished download: not started", level: .error)
                library.error = L("This game's download has not finished. Resume it and wait for it to complete before playing.")
                return
            }
            launchLibraryEntry(entry); return
        }
        LogStore.shared.log("[shortcut] \(exe) is not in the library: not started", level: .error)
        library.error = "This shortcut's game is not in the library. Add it to the library, then use the shortcut again."
    }

    /// Steam games the install check has already run for in this app run (launchLibraryEntry):
    /// each game is checked once, whatever the answer (a warning, fine, or not checked).
    @State private var installChecked: Set<Int> = []
    /// (external-late-drives) Play is opening the game's drive (a second Play waits for it).
    @State private var driveOpening = false
    /// The game whose install check is walking its folder now (a second Play waits for it).
    @State private var installCheckRunning: Int?
    /// (linux-default) A game that starts on Wine Linux by default, waiting for the Linux runtime.
    @State private var linuxRuntimeNeeded: LibraryEntry?
    /// (linux-auto-windows) A game Play just moved from Wine Linux to Wine iOS, and why.
    private struct EngineSwitch { let entry: LibraryEntry; let message: String }
    @State private var engineSwitched: EngineSwitch?
    /// (dock-client-need) Steam games already checked in this app run, whether a check is running, and the game held.
    @State private var clientNeedChecked: Set<Int> = []
    @State private var clientNeedRunning = false
    @State private var steamClientNeed: SteamClientNeed?
    /// (dock-web-helper) Games already asked about Steam's web component in this app run, and the game held for it.
    @State private var webHelperAsked: Set<Int> = []
    @State private var steamWebHelperNeed: SteamWebHelperNeed?

    /// Play in the library (Library.swift): checks that a session can start,
    /// applies the entry's launch profile and runs the same full sequence as the
    /// developer interface's buttons.
    /// `again`: the same Play going on after the Steam install check (no second "play" step).
    private func launchLibraryEntry(_ entry: LibraryEntry, again: Bool = false) {
        guard !GameMover.shared.isMoving(entry) else {
            LogStore.shared.log("[move] \(entry.title) not started: its files are being moved")
            library.error = L("This game is being moved. Play it when the move has finished.")
            return
        }
        guard !ObeliskLinuxSession.shared.requiresRestart else {
            library.restartNotice = "Restart Madeira before switching from Linux to Wine iOS."
            return
        }
        // (play-once) The install check ends by calling this function again for the same Play.
        // LogTrail.play then ran twice: two "[step] ... play" lines, and LogRuns closed the first
        // run record as "did not start", so every such log listed a run that never existed.
        // env.MADEIRA_PLAY_ONCE = 0 counts it twice again.
        if !again || !MadeiraConfig.flag("MADEIRA_PLAY_ONCE") {
            LogTrail.play(entry)   // madeira-log-trail: the start steps count from here
        }
        // (external-late-drives) A game on a drive plugged in after Madeira opened: open the drive first, then go on
        // with this Play. A drive that is not there says so. env.MADEIRA_EXTERNAL_LATE_DRIVES = 0: straight on.
        if !again, ExternalDrives.lateDrives, ExternalDrives.driveName(library: entry.relativePath) != nil {
            guard !driveOpening else { return }
            driveOpening = true
            Task { @MainActor in
                let problem = await ExternalDrives.openNow(entry.relativePath, why: "Play")
                driveOpening = false
                if let problem {
                    library.error = problem
                    logStore.log("[launch-preflight] profile validation failed: \(problem)", level: .error)
                    return
                }
                launchLibraryEntry(entry, again: true)
            }
            return
        }
        // madeira-bcd: a game seen for the first time starts with Madeira's recommended
        // settings (GameRecommendationsApply.swift).
        var entry = entry
        let isNew = !library.entries.contains { $0.id == entry.id }
        if GameRecommendations.prepare(&entry, new: isNew) { library.save(entry) }
        // (engine-switch) a game set to an engine that registered itself (a jitless engine) starts there.
        // JIT is asked for only if that engine says it needs it. No engine registered: never taken.
        if let outside = entry.outsideEngine {
            if outside.info.needsJIT {
                guard jitReadyForLaunch(inLibrary: true, entry: entry.id, then: { launchLibraryEntry(entry, again: true) }) else { return }
            }
            if let problem = OutsideEngineSession.shared.start(entry, on: outside) {
                library.preparing = nil
                library.error = problem + (entry.pickedEngine == outside.info.id ? " " + L("Set Engine back to Automatic in this game's page, Advanced › Launch.") : "")
                logStore.log("[engine-switch] \(entry.title): not started on \(outside.info.id): \(problem)", level: .error)
            }
            return
        }
        #if !MADEIRA_WEB_ENGINE
        // (linux-auto-windows) a game set to Wine Linux on a device or config Wine Linux cannot serve is
        // set to Wine iOS, and the player is told why before it starts (ObeliskLinuxSession.windowsEngineReason).
        if entry.runsOnWineLinux, let why = ObeliskLinuxSession.windowsEngineReason(for: entry) {
            entry.engine = "ios"
            entry.engineBy = "madeira"   // (engine-choice) not the player's pick
            library.save(entry)
            LogStore.shared.log("[linux-auto-windows] \(entry.title): set to Wine iOS: \(why.log); off: env.MADEIRA_LINUX_AUTO_WINDOWS = 0")
            library.preparing = nil   // the starting screen would cover the question
            engineSwitched = EngineSwitch(entry: entry, message: why.player)
            return
        }
        // ADR-0036: a game set to Wine Linux takes its own route (ObeliskLinux.swift), JIT first.
        if entry.runsOnWineLinux {
            guard ObeliskLinuxSession.bundled else {
                library.error = "This build of Madeira has no Wine Linux engine. Set the game back to Wine iOS."; return
            }
            // (engine-choice) a stored Wine Linux choice for a game that engine cannot start: say why.
            if LibraryEntry.engineChoiceOn, let why = entry.wineLinuxBlocked {
                library.error = why + " " + L("Set Engine back to Automatic in this game's page, Advanced › Launch."); return
            }
            // (linux-default) first start without the runtime: offer the download instead of an error.
            if entry.defaultsToWineLinux || LibraryEntry.engineChoiceOn, !ObeliskLinuxSession.complete(ObeliskLinuxSession.runtimeState) {
                library.preparing = nil   // the starting screen would cover the question
                linuxRuntimeNeeded = entry; return
            }
            guard jitReadyForLaunch(inLibrary: true, entry: entry.id, then: { startWineLinuxEntry(asStored(entry)) }) else { return }   // (hunt2-held-start)
            startWineLinuxEntry(entry)
            return
        }
        #endif
        // A Steam game starts through Madeira Dock with its own launch profile (SteamGames.swift),
        // unless its Game details page chose "The game": then its own program starts below, like
        // any library game (SteamDirectStart).
        if let appID = entry.steamAppID, !entry.startsSteamGameDirectly {
            guard let game = MadeiraDock.games(drive: MadeiraDock.drive).first(where: { $0.id == appID }) else {
                library.error = "Steam no longer lists this game as installed. Refresh the library and try again."; return
            }
            LogStore.shared.log("[steam-games] play app=\(appID)")
            // (steam-update-trace) Dec 21 2026, Black Ops III player run on 0.2.216: Valve's client in
            // Madeira Dock refused the launch with 19 (update required) -- `[dock-report] launch-update-wait=19`,
            // retries 1..3, no install-record write after sign-in, 22 min waited, game never started. What
            // Madeira's own library knew about this install at Play is in no log; this line says it. Log only.
            // On for a game: env.MADEIRA_STEAM_UPDATE_TRACE = 1 in its own config (default off).
            if MadeiraConfig.parse((entry.gameConfigText ?? "") + "\n" + GameProfile(windowsPath: entry.windowsPath).text)["env.MADEIRA_STEAM_UPDATE_TRACE"] == "1"
                || MadeiraConfig.flag("MADEIRA_STEAM_UPDATE_TRACE", fallback: false) {
                let owned = SteamOwnedLibrary.shared, model = SteamGamesModel.shared
                let branch = model.branches[appID]
                let latest = owned.game(appID)?.buildID(branch: branch)
                LogStore.shared.log("[steam-update-trace] app=\(appID) fully-installed=\(game.installed ? 1 : 0) "
                    + "managed=\(SteamInstallPaths.isManaged(library: game.library) ? 1 : 0) "
                    + "record-build=\(model.builds[appID].map(String.init) ?? "-") branch=\(branch ?? "public") "
                    + "steam-build=\(latest.map(String.init) ?? "-") "
                    + "update-available=\(owned.updateAvailable(appID: appID, installedBuild: model.builds[appID], installedBranch: branch) ? 1 : 0) "
                    + "depots=\(model.depots[appID]?.count ?? 0) downloading=\(owned.downloads[appID] != nil ? 1 : 0) "
                    + "signed-in=\(owned.signedIn ? 1 : 0) library-enabled=\(SteamOwnedLibrary.enabled ? 1 : 0)")
            }
            // madeira-install-check: the install record says much more is installed than the
            // folder holds (a game copied from a PC mid-update, an unfinished copy, a missing
            // folder). The folder walk runs off the main actor (at most 2 s), once per game per
            // app run; then Play continues by itself, or warns, and pressing Play again starts
            // it anyway. Off: env.MADEIRA_INSTALL_CHECK = 0.
            if MadeiraConfig.flag("MADEIRA_INSTALL_CHECK"), !installChecked.contains(appID) {
                guard installCheckRunning == nil else {
                    LogStore.shared.log("[install-check] app=\(appID) Play ignored: a check is running"); return
                }
                installCheckRunning = appID
                let steamApps = MadeiraDock.drive.appendingPathComponent(game.library, isDirectory: true)
                let installDir = game.installDir, checked = entry
                Task {
                    let answer = await Task.detached(priority: .userInitiated) {
                        SteamInstallFiles.installCheck(appID: appID, installDir: installDir, steamApps: steamApps)
                    }.value
                    installCheckRunning = nil
                    installChecked.insert(appID)
                    switch answer {
                    case .short(let gap):
                        let gb = { (bytes: Int64) in String(format: "%.1f", Double(bytes) / 1_000_000_000) }
                        LogStore.shared.log("[install-check] app=\(appID) record=\(gap.recorded) found=\(gap.found) missing=\(gap.missing)")
                        library.error = "\(checked.title) may be missing files. Steam's record lists \(gb(gap.recorded)) GB installed, but the game's folder holds \(gb(gap.found)) GB. "
                            + "In the game's page, choose Repair installed files (or Steam's Verify integrity of game files), then play again. Press Play again to start it anyway."
                    case .notChecked(let why):
                        LogStore.shared.log("[install-check] app=\(appID) not checked: \(why)")
                        launchLibraryEntry(checked, again: true)
                    case .fine:
                        launchLibraryEntry(checked, again: true)
                    }
                }
                return
            }
            // (dock-client-need) The game's steam_api asks for an interface the installed Steam client lacks (Path of
            // Exile 2: "No SteamUtils011"): offer the newer client before anything starts, once per game per app run.
            // Not once a session ran: files cannot be replaced then, and the start is held for a restart below.
            // Off: env.MADEIRA_DOCK_CLIENT_NEED = 0.
            if SteamRuntimeFiles.needEnabled, !clientNeedChecked.contains(appID), LibraryModel.sessionsThisRun == 0,
               wine_process_is_running() == 0, wineserver_is_running() == 0 {
                guard !clientNeedRunning else {
                    LogStore.shared.log("[dock-client-need] app=\(appID) Play ignored: a check is running"); return
                }
                clientNeedRunning = true
                let drive = MadeiraDock.drive, checked = entry
                let folder = drive.appendingPathComponent(game.library + "/common/" + game.installDir)
                Task { @MainActor in
                    let missing = await Task.detached(priority: .userInitiated) {
                        SteamRuntimeFiles.missingInterface(gameFolder: folder, drive: drive)
                    }.value
                    clientNeedRunning = false
                    clientNeedChecked.insert(appID)
                    guard let missing else { launchLibraryEntry(checked, again: true); return }
                    LogStore.shared.log("[dock-client-need] app=\(appID) asks for \(missing), which the installed Steam client lacks: build \(SteamRuntimeFiles.newest.id) offered")
                    library.preparing = nil
                    steamClientNeed = SteamClientNeed(entry: checked)
                }
                return
            }
            // (dock-web-helper) A game that needs ISteamHTMLSurface (Company of Heroes 2) and no web helper in the drive: offer
            // the download before anything starts, once per game per app run. Off: env.MADEIRA_DOCK_WEB_HELPER = 0.
            if !webHelperAsked.contains(appID), LibraryModel.sessionsThisRun == 0,
               wine_process_is_running() == 0, wineserver_is_running() == 0, entry.wantsSteamWebHelper {
                webHelperAsked.insert(appID)
                let drive = MadeiraDock.drive, build = (SteamRuntimeFiles.installedBuild(drive: drive) ?? SteamRuntimeFiles.january).id
                if SteamWebHelper.installed(drive: drive) != build, !SteamWebHelper.bigPictureHas(drive: drive) {
                    LogStore.shared.log("[dock-web-helper] app=\(appID) needs Steam's web helper for build \(build), not in the drive: download offered")
                    library.preparing = nil
                    steamWebHelperNeed = SteamWebHelperNeed(entry: entry, build: build)
                    return
                }
            }
            // madeira-bcd: the game's own options (AVX, NVIDIA, Wine's C++ runtime, its
            // config file) -- this path never reached BCDLaunch, so a Steam game ran without them.
            ModInstaller.restoreConfigLines(entry)   // (hunt-mods-files) before the config is read
            BCDLaunch.applyLibrary(entry)
            #if !MADEIRA_WEB_ENGINE
            startDock(game, compactPool: MadeiraDockModel.shared.compactPool, profile: entry)
            #else
            startDock(game, profile: entry)
            #endif
            return
        }
        if let appID = entry.steamAppID {
            guard cloudClear(appID, name: entry.title, retry: { launchLibraryEntry(asStored(entry)) }) else { return }   // (hunt2-held-start)
            guard entry.steamProgram?.isEmpty == false else {
                library.error = "Choose the program to start in Game details › Steam › Program."; return
            }
            LogStore.shared.log("[steam-start] app=\(appID) direct source=\(entry.steamProgramSource ?? "-") " +
                                "args=\(entry.launchArguments.isEmpty ? 0 : 1) folder=\(entry.steamWorkingWindowsPath == nil ? "program" : "steam")")
        }
        #if !MADEIRA_WEB_ENGINE
        // One Wine session per app run (see LibraryModel.sessionsThisRun). First, so a start
        // stopped from the starting screen, whose game may still be closing, says to restart.
        if LibraryModel.sessionsThisRun > 0, MadeiraConfig.flag("MADEIRA_ONE_SESSION_PER_RUN") {
            LogStore.shared.log("[session-once] launch held: \(LibraryModel.sessionsThisRun) session(s) already ran in this app run")
            library.holdForRestart(entry); return
        }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, library.current == nil else {
            library.error = "A session is already running."; return
        }
        // The same precondition runWineFullSequence checks: the JIT pool is
        // taken at launch, through the debugger. Without it, Play enables JIT and
        // continues from here once it is on.
        // The Madeira JIT shortcut turns Cellular Data off until the game's JIT memory is set up, so a store's
        // sign-in has to come before it (startLibraryEntry asks for JIT after it).
        let signInFirst = StartStopClean.on && JITNetworkShortcut.shared.enabled && JITNetworkShortcut.shared.cellularOnly
            && (entry.epicAppName != nil || entry.eaOfferID != nil || entry.xboxProductID != nil)
        if !signInFirst {
            guard jitReadyForLaunch(inLibrary: true, entry: entry.id, then: { startLibraryEntry(asStored(entry)) }) else { return }   // (hunt2-held-start)
        }
        #endif
        startLibraryEntry(entry)
    }

    /// (hunt2-held-start) A Play that waited (JIT, Steam Cloud) starts the game as it is set now: its page can be used meanwhile.
    private func asStored(_ entry: LibraryEntry) -> LibraryEntry {
        guard Hunt2HeldStart.on else { return entry }
        return library.entries.first { $0.id == entry.id } ?? entry
    }
    /// The same for a Madeira Dock start, whose own options were set before it waited.
    private func asStoredForDock(_ profile: LibraryEntry?) -> LibraryEntry? {
        guard Hunt2HeldStart.on, let profile else { return profile }
        let entry = asStored(profile)
        ModInstaller.restoreConfigLines(entry)
        BCDLaunch.applyLibrary(entry)
        return entry
    }

    #if !MADEIRA_WEB_ENGINE
    /// ADR-0036: an Epic game under Wine Linux. Its install folder is mounted read-only in the
    /// guest, its own Linux prefix is used, and it starts with its anti-cheat
    /// (LibraryEntry.wineLinuxEpicProgram). Only Epic games for now.
    private func startWineLinuxEntry(_ entry: LibraryEntry) {
        // (engine-choice) GOG, itch.io and Amazon games start like a game added by hand: no store sign-in is needed.
        if entry.isAddedByHand || entry.gogProductID != nil || entry.itchGameID != nil || entry.amazonProductID != nil { startWineLinuxCustomEntry(entry); return }
        if entry.eaOfferID != nil { startWineLinuxEAEntry(entry); return }
        if ObeliskLinuxSteam.handles(entry.steamAppID) { startWineLinuxSteamEntry(entry); return }   // (linux-steam-start)
        guard let app = entry.epicAppName, let record = EpicLibrary.shared.installed[app] else {
            library.error = "Wine Linux can't start this game yet. Set Engine back to Automatic."; return
        }
        guard !record.requiresOwnershipToken else {
            library.error = "This Epic game needs an ownership token, which Wine Linux does not pass yet."; return
        }
        let size = entry.resolution.split(separator: "x").compactMap { Int($0) }
        // (linux-noeac) env.MADEIRA_LINUX_NOEAC = 1 in this game's own config: start the game's official
        // no-anti-cheat program (LibraryEntry.epicAntiCheatOffProgram, offline modes only) in the folder of
        // the Wine Linux program, instead of the program that starts Easy Anti-Cheat. For players whose
        // device cannot give EAC its address range (no extended virtual addressing). Off by default.
        var program = LibraryEntry.wineLinuxEpicProgram[app] ?? record.launchExe
        if let noEac = MadeiraConfig.parse((entry.gameConfigText ?? "") + "\n" + GameProfile(windowsPath: entry.windowsPath).text)["env.MADEIRA_LINUX_NOEAC"],
           !["", "0", "off", "no", "false"].contains(noEac.trimmingCharacters(in: .whitespaces).lowercased()),
           let offProgram = LibraryEntry.epicAntiCheatOffProgram[app] {
            let folder = (program as NSString).deletingLastPathComponent
            program = folder.isEmpty ? offProgram : folder + "/" + offProgram
            logStore.log("[linux-noeac] \(app): starting \(program) (no anti-cheat, offline modes only); off: env.MADEIRA_LINUX_NOEAC = 0")
        }
        var game = ObeliskLinuxGame(
            key: app, title: entry.title,
            folder: LibraryModel.drive.appendingPathComponent(record.folder, isDirectory: true),
            program: program,
            arguments: [], width: size.count == 2 ? size[0] : 1280, height: size.count == 2 ? size[1] : 720,
            arenaMB: 768)
        if let problem = ObeliskLinuxSession.missing(for: game) { library.error = problem; return }
        logStore.log("[obelisk-linux] play \(app) program=\(game.program)")
        Task { @MainActor in
            do {
                game.arguments = try await EpicLibrary.shared.launchArgumentList(appName: app)
            } catch {
                library.error = "Epic sign-in arguments failed: \(error.localizedDescription)"; return
            }
            ObeliskLinuxSession.shared.startGame(game, entry: entry)
            game.arguments = []
            if !ObeliskLinuxSession.shared.running { library.error = ObeliskLinuxSession.shared.status }
        }
    }

    /// Local test build: a game added by hand under Wine Linux. Its top folder under drive_c is
    /// mounted read-only at /opt/game, it gets its own Linux prefix (made by Wine on the first
    /// start) and its Launch arguments, split on spaces with "double quotes" kept together.
    private func startWineLinuxCustomEntry(_ entry: LibraryEntry) {
        guard let split = entry.wineLinuxCustomFolderAndProgram else {
            library.error = "Wine Linux needs the program inside a folder of C:\\ (not at its root)."; return
        }
        let size = entry.resolution.split(separator: "x").compactMap { Int($0) }
        let game = ObeliskLinuxGame(
            key: entry.wineLinuxCustomKey, title: entry.title,
            folder: LibraryModel.drive.appendingPathComponent(split.folder, isDirectory: true),
            program: split.program,
            arguments: Self.splitLinuxArguments(entry.arguments),
            width: size.count == 2 ? size[0] : 1280, height: size.count == 2 ? size[1] : 720,
            arenaMB: 768)
        if let problem = ObeliskLinuxSession.missing(for: game) { library.error = problem; return }
        logStore.log("[obelisk-linux] play custom \(entry.title) folder=\(split.folder) program=\(split.program) args=\(game.arguments.count)")
        ObeliskLinuxSession.shared.startGame(game, entry: entry)
        if !ObeliskLinuxSession.shared.running { library.error = ObeliskLinuxSession.shared.status }
    }

    /// Local test build: an EA game under Wine Linux. EALibrary.prepareLaunch does what it does for
    /// Wine iOS (licence for this machine, sign-in, the EA app's environment, the local service on
    /// 127.0.0.1, which the guest's loopback reaches); the guest then gets that environment, the
    /// licences, the EA registry keys and its install folder linked at its drive_c path.
    /// Unverified: the licence is bound to the hardware Madeira's Wine iOS reports.
    private func startWineLinuxEAEntry(_ entry: LibraryEntry) {
        guard let id = entry.eaOfferID, let record = EALibrary.shared.installed[id] else {
            library.error = "This EA game is not installed."; return
        }
        Task { @MainActor in
            do { try await EALibrary.shared.prepareLaunch(entry) } catch {
                library.error = "This EA game could not be prepared: \(error.localizedDescription)"; return
            }
            var environment: [String: String] = [:]
            for name in EALibrary.environmentNames { if let value = getenv(name) { environment[name] = String(cString: value) } }
            let installPath = record.windowsInstallPath.replacingOccurrences(of: "\\", with: "\\\\") + "\\\\"
            var registry = "REGEDIT4\r\n\r\n"
            registry += "[HKEY_LOCAL_MACHINE\\Software\\Electronic Arts\\EA Desktop]\r\n\"InstallSuccessful\"=\"true\"\r\n\r\n"
            registry += "[HKEY_LOCAL_MACHINE\\Software\\Electronic Arts\\Origin]\r\n\"InstallSuccessful\"=\"true\"\r\n"
            registry += "\"ClientPath\"=\"C:\\\\Windows\\\\System32\\\\conhost.exe\"\r\n\r\n"
            if let key = record.registryKey, let name = record.registryValue, !key.isEmpty {
                registry += "[HKEY_LOCAL_MACHINE\\\(key)]\r\n\"\(name)\"=\"\(installPath)\"\r\n\r\n"
                registry += "[HKEY_LOCAL_MACHINE\\Software\\WOW6432Node\\\(key.lowercased().hasPrefix("software\\") ? String(key.dropFirst(9)) : key)]\r\n\"\(name)\"=\"\(installPath)\"\r\n\r\n"
            }
            let size = entry.resolution.split(separator: "x").compactMap { Int($0) }
            var game = ObeliskLinuxGame(
                key: "ea-" + EALibrary.safeName(id), title: entry.title,
                folder: LibraryModel.drive.appendingPathComponent(record.folder, isDirectory: true),
                program: record.launchExe,
                arguments: Self.splitLinuxArguments(record.arguments + " " + entry.arguments),
                width: size.count == 2 ? size[0] : 1280, height: size.count == 2 ? size[1] : 720,
                arenaMB: 768)
            game.environment = environment
            game.registry = registry
            game.licenseFolder = LibraryModel.drive.appendingPathComponent(EALicense.relativeFolder, isDirectory: true)
            game.driveCLink = record.folder
            if let problem = ObeliskLinuxSession.missing(for: game) { library.error = problem; return }
            logStore.log("[obelisk-linux] play EA \(id) folder=\(record.folder) program=\(record.launchExe) env=\(environment.count)")
            ObeliskLinuxSession.shared.startGame(game, entry: entry)
            game.environment = [:]
            if !ObeliskLinuxSession.shared.running { library.error = ObeliskLinuxSession.shared.status }
        }
    }

    private static func splitLinuxArguments(_ line: String) -> [String] {
        var out: [String] = [], current = "", quoted = false, started = false
        for c in line {
            if c == "\"" { quoted.toggle(); started = true }
            else if c.isWhitespace && !quoted { if started { out.append(current); current = ""; started = false } }
            else { current.append(c); started = true }
        }
        if started { out.append(current) }
        return out
    }

    /// The rest of Play, with JIT on: checks the entry's launch profile and starts it.
    #else
    #if DEBUG
    /// A debug build started with MADEIRA_RUN (a path under drive_c, or "desktop") starts that
    /// program at once, with MADEIRA_RUN_ARGS; several, with | between them, one after the other.
    /// dock:ID is an installed Steam game, through Madeira Dock.
    /// MADEIRA_RUN_SIZE=1024x768 is its screen; MADEIRA_RUN_KEYS=VK.S.EVERY.N presses a
    /// key S seconds after the start, N times. MADEIRA_RUN_TURNS=DX.MOVES.S.EVERY.N turns the
    /// camera: S seconds after the start MOVES relative mouse moves of DX, N times, the other way each time.
    private func startFromCommandLine() {
        guard let paths = getenv("MADEIRA_RUN").map({ String(cString: $0).split(separator: "|").map(String.init) }), !paths.isEmpty else { return }
        unsetenv("MADEIRA_RUN")
        library.enabled = true
        OnboardingModel.shared.presented = false
        let keys = (getenv("MADEIRA_RUN_KEYS").map { String(cString: $0) } ?? "").split(separator: ".").compactMap { Int32($0) }
        if keys.count == 4 {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Int(keys[1])))
                for _ in 0..<keys[3] {
                    winios_post_key(keys[0], 1)
                    try? await Task.sleep(for: .milliseconds(100))
                    winios_post_key(keys[0], 0)
                    logStore.log("[run] key \(keys[0])")
                    try? await Task.sleep(for: .seconds(Int(keys[2])))
                }
            }
        }
        // (so that each run turns the same way, back and forth)
        let turn = (getenv("MADEIRA_RUN_TURNS").map { String(cString: $0) } ?? "").split(separator: ".").compactMap { Int32($0) }
        if turn.count == 5 {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Int(turn[2])))
                for n in 0..<turn[4] {
                    logStore.log("[run] turn \(n + 1)")
                    for _ in 0..<turn[1] {
                        winios_pointer(n % 2 == 0 ? turn[0] : -turn[0], 0, 0x1, 0)
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                    try? await Task.sleep(for: .seconds(Int(turn[3])))
                }
            }
        }
        Task { @MainActor in
            for path in paths {
                try? await Task.sleep(for: .seconds(1))
                if path.hasPrefix("dock:") { // (an installed Steam game, by its number)
                    let id = Int(path.dropFirst(5))
                    guard let game = MadeiraDock.games(drive: MadeiraDock.drive).first(where: { $0.id == id }) else {
                        logStore.log("[run] no \(path)", level: .error)
                        continue
                    }
                    startDock(game, profile: library.entries.first { $0.steamAppID == id })
                    try? await Task.sleep(for: .seconds(2))
                    while library.current != nil || wineserver_is_running() != 0 { try? await Task.sleep(for: .milliseconds(200)) }
                    continue
                }
                var entry = LibraryEntry(title: (path as NSString).lastPathComponent, relativePath: path, bits: 64)
                entry.arguments = getenv("MADEIRA_RUN_ARGS").map { String(cString: $0) } ?? ""
                if path == "desktop" { entry.relativePath = "windows/system32/explorer.exe"; entry.desktop = true }
                if let size = getenv("MADEIRA_RUN_SIZE") { entry.resolution = String(cString: size) }
                entry.configureLaunch()
                library.begin(entry, remember: false)
                runWineFullSequence(profile: entry)
                while library.current != nil || wineserver_is_running() != 0 { try? await Task.sleep(for: .milliseconds(200)) }
            }
        }
    }
    #endif

    /// The rest of Play: checks the entry's launch profile and starts it.
    #endif
    /// An Epic game first gets Epic's sign-in arguments with a fresh one-use code
    /// (EpicLibrary.launchArguments), for this launch only. An EA game first gets its
    /// licence, the EA app's environment and Madeira's stand-in for the EA app's local
    /// service (EALibrary.prepareLaunch); every other launch starts without that environment.
    private func startLibraryEntry(_ entry: LibraryEntry, epicReady: Bool = false, eaReady: Bool = false, xboxReady: Bool = false) {
        // A store's sign-in or licence takes a while, and another Play may have started a game meanwhile.
        guard !StartStopClean.on || library.current == nil && wine_process_is_running() == 0 && wineserver_is_running() == 0 else {
            LogStore.shared.log("[launch-preflight] \(entry.title) not started: a game already started while it was getting ready")
            return
        }
        guard !EpicCloud.shared.isBusy else {
            library.error = "Wait for Epic Cloud save sync to finish before starting a game."
            return
        }
        guard !GOGCloud.shared.isBusy else {
            library.error = "Wait for GOG cloud save sync to finish before starting a game."
            return
        }
        // A move may have begun while the start waited for JIT or a drive.
        guard !GameMover.shared.isMoving(entry) else {
            LogStore.shared.log("[move] \(entry.title) not started: its files are being moved")
            library.error = L("This game is being moved. Play it when the move has finished.")
            return
        }
        // [fixed-base-check] Before any store sign-in is asked for this start.
        if !epicReady, !eaReady, let program = StikJITHelper.fixedBaseProgram(at: LibraryModel.drive.appendingPathComponent(entry.relativePath)),
           library.holdForFixedBase(entry, programs: [program], dock: false) { return }
        if entry.eaOfferID == nil { EALibrary.clearEnvironment() }
        if entry.xboxProductID == nil { XboxLibrary.clearEnvironment() } else { XboxLibrary.shared.prepareLaunch(entry) }
        // xbox-launch-unlock: an Xbox game's licence is checked with the player's Xbox account on every Play,
        // and only then are its encrypted files unlocked for this session (XboxLibrary.unlockForLaunch).
        if let product = entry.xboxProductID, !xboxReady {
            Task { @MainActor in
                do {
                    try await XboxLibrary.shared.unlockForLaunch(entry)
                    startLibraryEntry(entry, epicReady: epicReady, eaReady: eaReady, xboxReady: true)
                } catch {
                    LogStore.shared.log("[xbox-launch] product=\(product) not started: \(error.localizedDescription)", level: .error)
                    library.error = "This Xbox game was not started because its licence could not be checked with your Xbox account: \(error.localizedDescription)"
                }
            }
            return
        }
        if let offer = entry.eaOfferID, !eaReady {
            Task { @MainActor in
                do {
                    try await EALibrary.shared.prepareLaunch(entry)
                    startLibraryEntry(entry, epicReady: epicReady, eaReady: true, xboxReady: xboxReady)
                } catch {
                    LogStore.shared.log("[ea-launch] offer=\(offer) not started: \(error.localizedDescription)", level: .error)
                    library.error = "This EA game could not be prepared: \(error.localizedDescription)"
                }
            }
            return
        }
        if let app = entry.epicAppName, !epicReady {
            Task { @MainActor in
                do {
                    let arguments = try await EpicLibrary.shared.launchArguments(appName: app)
                    LibraryEntry.setTransientArguments(arguments, for: entry.id)
                    startLibraryEntry(entry, epicReady: true, xboxReady: xboxReady)
                } catch {
                    LogStore.shared.log("[epic-launch] app=\(app) not started: no sign-in arguments", level: .error)
                    library.error = "This Epic game could not get its sign-in from Epic: \(error.localizedDescription)"
                }
            }
            return
        }
        guard jitReadyForLaunch(inLibrary: true, entry: entry.id, then: {
            // JIT can take longer than an unlocked Xbox game stays unlocked without a session (2 minutes).
            startLibraryEntry(asStored(entry), epicReady: true, eaReady: true, xboxReady: XboxLibrary.shared.isUnlocked(entry))
        }) else { return }
        // ml2021: Big Picture's batch exists only once written; the preflight checks the file.
        if entry.bigPicture == true, !LibraryEntry.writeBigPictureBatch() {
            library.error = "Big Picture needs Madeira Dock's Steam components (Settings › Steam) to start from."
            return
        }
        // A GOG game's install-script registry values (The Witcher's launcher needs its
        // InstallFolder), for its own entry or a program added from its folder.
        GOGLibrary.shared.writeInstallScriptRegistry(for: entry)
        // madeira-rockstar-pipe: the Rockstar launcher's service wait (Epic and other library copies of Rockstar games); off unless the game's list sets it.
        RockstarPipeTimeout.write(prefix: MadeiraDock.prefix, gameConfig: GameProfile(windowsPath: entry.windowsPath).text, label: "library=\(entry.id)")
        // madeira-ue-ini-seed: an Unreal game's Engine.ini [SystemSettings]; off unless the game's config sets it.
        UnrealIniSeed.write(prefix: MadeiraDock.prefix, gameConfig: GameProfile(windowsPath: entry.windowsPath).text, label: "library=\(entry.id)",
                            game: entry.windowsPath.split(separator: "\\").last.map(String.init) ?? "")
        if entry.gogProductID != nil {
            // A GOG game: its redistributable installers still to run, before the game
            // (from the services batch), and GOG's game services while it runs.
            LibraryEntry.setGOGSetup(GOGLibrary.shared.setupBatch(for: entry), for: entry.id)
            GOGGalaxy.shared.prepare(entry)
        }
        // (physx-parts) NVIDIA's PhysX installers before the game, once per prefix, only when the game's own config
        // has env.MADEIRA_PHYSX = 1 or env.MADEIRA_PHYSX_LEGACY = 1 (both OFF by default). Without the lines nothing changes.
        do {
            let gogLines = entry.gogProductID != nil ? LibraryEntry.gogSetup(for: entry.id) : nil
            if let physx = PhysXInstaller.setupBatch(gameConfig: GameProfile(windowsPath: entry.windowsPath).text, drive: LibraryModel.drive,
                                                     hasMsiexec: DockInstallers.bundleHasMsiexec,
                                                     log: { LogStore.shared.log("[physx-parts] library=\(entry.id) " + $0) }) {
                LibraryEntry.setGOGSetup([gogLines, physx].compactMap { $0 }.joined(separator: "\r\n"), for: entry.id)
            } else if entry.gogProductID == nil, LibraryEntry.gogSetup(for: entry.id) != nil {
                LibraryEntry.setGOGSetup(nil, for: entry.id)   // PhysX lines of an earlier start of this entry
            }
        }
        do { if entry.desktop != true { _ = try LibraryModel.executable(entry.launchRelativePath) }; try entry.validate() }
        catch {
            LibraryEntry.setTransientArguments(nil, for: entry.id)
            library.error = error.localizedDescription
            logStore.log("[launch-preflight] profile validation failed: \(error.localizedDescription)", level: .error)
            GOGGalaxy.shared.stop()
            return
        }
        // launchArguments carries the whole ml1163 command (explorer's /desktop=, the quoted
        // program, its arguments); validate() and the bridge's tokenizer take 4 KB.
        guard entry.launchWindowsPath.utf8.count < 1024, entry.launchArguments.utf8.count < 4096 else {
            LibraryEntry.setTransientArguments(nil, for: entry.id)
            GOGGalaxy.shared.stop()
            library.error = "The executable path or launch arguments are too long."; return
        }
        entry.configureLaunch()
        // madeira-bcd: the game's own options (LibraryBCD.swift).
        ModInstaller.restoreConfigLines(entry)   // (hunt-mods-files) before the config is read
        BCDLaunch.applyLibrary(entry)
        exportBCDDesktopProfile(entry)
        // This run's log under the program's name too (Documents/logs). A Steam game started
        // through Madeira Dock above gets its own from ntdll, once Valve's client starts it.
        let program = entry.desktop == true ? "explorer.exe"
            : entry.launchWindowsPath.split(separator: "\\").last.map(String.init) ?? entry.launchWindowsPath
        LogStore.shared.startSessionLog(program: program)
        HardwareInput.shared.gameSessionStarted()
        library.begin(entry)
        runWineFullSequence(profile: entry)
    }

    /// madeira-bcd: LibraryPrefs' AVX, NVIDIA and Wine C++ runtime switches for a
    /// library launch, set again after LibraryEntry.applyEnvironment (which unsets
    /// what its own fields do not choose). For the Desktop entry too: Game details
    /// writes them for every entry, and BCDLaunch.applyLibrary clears them there.
    static func reassertBCDSwitches(_ entry: LibraryEntry) {
        let path = entry.windowsPath
        var on: [String] = []
        #if !MADEIRA_WEB_ENGINE
        if LibraryPrefs.avx(path) { setenv("MADEIRA_FEX_AVX", "1", 1); on.append("avx") }
        #endif
        if LibraryPrefs.wineVCRT(path) { setenv("MADEIRA_WINE_VCRT", "1", 1); on.append("wine-vcrt") }
        let card = GPUCards.card(LibraryPrefs.gpuCard(path))
        if LibraryPrefs.nvidia(path), card == nil {
            setenv("DXMT_ENABLE_NVEXT", "1", 1)
            setenv("DXMT_WSI_MONITOR_IDENTITY", "1", 1)
            setenv("DXMT_WSI_MODE_TABLE", "1", 1)
            if entry.desktop == true, getenv("MADEIRA_DXMT_EXTRA") == nil { setenv("MADEIRA_DXMT_EXTRA", "dxgi.customDeviceId=2544", 1) }
            on.append("nvidia")
        }
        // "Graphics card the game sees" replaces the NVIDIA switch (BCDLaunch.applyExtras);
        // applyEnvironment unset its NVAPI and monitor switches. The Desktop entry gets
        // the card's DXMT options here, as it gets the switch's device id above.
        if let card {
            let metalName = MTLCreateSystemDefaultDevice()?.name
            for (name, value) in GPUCards.environment(card, metalName: metalName) {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
            if entry.desktop == true {   // applyLibrary left the Desktop entry without any
                setenv("MADEIRA_DXMT_EXTRA", GPUCards.dxmtOptions(card, metalName: metalName).joined(separator: ";"), 1)
            }
            on.append("gpu-card=\(card.id)")
        }
        if !on.isEmpty { LogStore.shared.log("[compat] game switches: \(on.joined(separator: " "))") }
    }

    /// madeira-bcd: the Desktop entry's own file (Game details writes every entry's
    /// options to GameProfiles.swift files); BCDLaunch.applyLibrary leaves the
    /// Desktop without one, so it is exported here, before the session starts.
    private func exportBCDDesktopProfile(_ entry: LibraryEntry) {
        guard entry.desktop == true else { return }
        let file = GameProfile(windowsPath: entry.windowsPath)
        guard file.hasSettings, let url = file.url else { return }
        setenv("MADEIRA_CFG_GAME", url.path, 1)
        logStore.log("[compat] Desktop: its own settings file \(url.lastPathComponent)")
    }

    /// Full sequence: allocate JIT pool, start wineserver, start Wine.
    /// Debugger stays attached during PE loading so mprotect_exec can use BRK
    /// to prepare code pages. Detach happens after Wine finishes + recovery.
    /// `profile` is a library entry whose launch profile applies to this run.
    private func runWineFullSequence(profile: LibraryEntry? = nil) {
        #if !MADEIRA_WEB_ENGINE
        guard !ObeliskLinuxSession.shared.requiresRestart else {
            logStore.log("Restart Madeira before switching from the Linux test to Wine iOS.", level: .error)
            if profile != nil { LibraryModel.shared.launchFailed("Restart Madeira before switching back to Wine iOS.") }
            return
        }
        guard jit_check_debugged() else {
            logStore.log("JIT not enabled. Press 'Enable JIT' first.", level: .error)
            unsetenv("MADEIRA_BEPINEX_DIRS")   // [bepinex-auto] a Dock start's folder list must not reach the next launch
            if profile != nil { LibraryModel.shared.launchFailed() }
            return
        }
        #endif
        // Steam downloads wait for the session, and the app's own Steam connection closes
        // before Valve's client signs in with the same account (SteamOwnedLibrary).
        SteamOwnedLibrary.shared.sessionChanged(active: true)
        GOGLibrary.shared.sessionChanged(active: true)
        ItchLibrary.shared.sessionChanged(active: true)
        EpicLibrary.shared.sessionChanged(active: true)
        EALibrary.shared.sessionChanged(active: true)
        AmazonLibrary.shared.sessionChanged(active: true)
        /* ml1095: one config file. Written once from any legacy madeira-*.txt. */
        MadeiraConfig.migrateLegacy { self.logStore.log($0) }
        MadeiraConfig.deleteLegacyFiles { self.logStore.log($0) }   /* ml1096: the old files go once the cfg exists */
        /* (steam-pin-cfg) before any steam.exe starts: env.MADEIRA_STEAM_PIN_CLIENT = 0 turns it off. */
        SteamRuntimeFiles.syncPinCfg(prefix: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!.appendingPathComponent("wine").path,
                                     enabled: MadeiraConfig.flag("MADEIRA_STEAM_PIN_CLIENT", fallback: true),
                                     log: { self.logStore.log($0) })
        /* ml2100: XInput (default) or the HID controller; before the wineserver starts. */
        GamepadInput.sessionGameFolder = profile.flatMap {
            GamepadInput.gameFolder(relativePath: $0.relativePath, startsDirectly: $0.startsSteamGameDirectly, drive: LibraryModel.drive)
        }
        GamepadInput.shared.beginPadSession()
        /* ml1990: player 1 exists before the game enumerates XInput. */
        GamepadInput.shared.reserveSessionSlot(touchControls: TouchControlsModel.shared.offersControllerInput)
        if MadeiraConfig.present {
            let cfg = MadeiraConfig.all().sorted { $0.key < $1.key }
            logStore.log("madeira.cfg: " + (cfg.isEmpty ? "(empty)" : cfg.map { "\($0.key)=\($0.value)" }.joined(separator: " ")))
        } else {
            logStore.log("madeira.cfg absent: legacy madeira-*.txt files apply")
        }

        logStore.log("Running full Wine sequence...")
        #if !MADEIRA_WEB_ENGINE
        // Stop on the starting screen ends the library's session at once; this start must not go on to Wine then.
        let sessionID = LibraryModel.shared.current
        func stopped() -> Bool {
            guard StartStopClean.on, sessionID != nil else { return false }
            return DispatchQueue.main.sync { LibraryModel.shared.current != sessionID }
        }
        DeviceDiagnostics.logLaunch()
        MadeiraExtensionProbe.runIfRequested()   /* ml1310: env.MADEIRA_EXT_PROBE = 1 only */
        #endif

        #if !MADEIRA_WEB_ENGINE
        // Start a main thread heartbeat to diagnose hang
        var heartbeatCount = 0
        let heartbeat = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            heartbeatCount += 1
            os_log("[HEARTBEAT] main thread alive #%d", heartbeatCount)
        }

        // Pause UI flushing — prevents ALL SwiftUI re-renders during Wine execution,
        // so zero main thread hang time accumulates while debugger is attached
        #else
        // The log's lines are shown again when the session is over: a session
        // writes many, and each would redraw the interface.
        #endif
        logStore.uiPaused = true
        #if !MADEIRA_WEB_ENGINE

        // Suppress os_log from wineserver — hundreds of messages/sec cause os_log buffer
        // contention that blocks the main thread RunLoop, triggering iOS hang detection
        ws_log_quiet = 1
        #endif

        DispatchQueue.global(qos: .userInitiated).async {
            // A library entry's launch profile (executable, arguments, x87
            // precision, frame limit).
            // short-map-fex-arena: StikJITHelper.takeShortMapWowHold reads this before the JIT pool is made.
            if profile?.bits == 32 { setenv("MADEIRA_LAUNCH_32BIT", "1", 1) } else { unsetenv("MADEIRA_LAUNCH_32BIT") }
            if let profile {
                profile.applyEnvironment()
                // madeira-bcd: applyEnvironment sets or unsets AVX and "Report an NVIDIA
                // GPU" from the entry's own fields; BCDLaunch.applyExtras exported the
                // game's LibraryPrefs switches before, on the main thread (Game details
                // writes those). Either one turns a switch on.
                Self.reassertBCDSwitches(profile)
                GameOnlyProbes.apply(profile)   // (game-only-probes) other games' log-only probes off
                logStore.log("[launch-route] library profile applied")
                // madeira-bcd: a Dock session of one-time installs runs without the game's
                // address-space holds, which leave its 32-bit setups no room.
                let dropped = DockInstallers.applyInstallSessionConfig()
                if !dropped.isEmpty {
                    logStore.log("[dock-installers] this session of one-time installs leaves out the game's " +
                                 dropped.sorted().joined(separator: ", ") + " (MADEIRA_DOCK_INSTALL_LAYOUT=0 keeps them)")
                }
            } else {
                _ = try? MadeiraConfig.applyGame(nil)   // no library game: no game's own lines
                GameOnlyProbes.apply(nil)               // (game-only-probes) clears a library launch's probe switches
            }

            #if !MADEIRA_WEB_ENGINE
            // [exe-window-auto] A library launch (not Dock) measures the game's own fixed-base
            // exe too, so the window is widened before the pool is placed. METAPHOR.exe (333 MB,
            // base 0x140000000) got "failed to create main module c0000018" without this.
            // Dock sets exeWindowAutoMB before this point; an explicit exe-window-mb still wins.
            if let profile, StikJITHelper.exeWindowAutoMB == 0 {
                // [exe-window-auto] folder fix: a Steam entry's relativePath is already the game's
                // folder (".../steamapps/common/Denshattack"), so dropping its last part scanned
                // every installed game and sized the window for another game's exe (Denshattack,
                // 0.2.26: METAPHOR.exe -> 336MB window, pool 656MB, directml.dll out of memory).
                // Drop the last part only when it is the .exe itself, and never scan a folder that
                // holds several games (steamapps/common, steamapps, Steam, Program Files).
                let parts = profile.relativePath.split(separator: "/").map(String.init)
                let rel = (!profile.startsSteamGameDirectly && (parts.last?.lowercased().hasSuffix(".exe") ?? false))
                    ? parts.dropLast().joined(separator: "/")
                    : profile.relativePath
                let top = (rel.split(separator: "/").last.map(String.init) ?? "").lowercased()
                let sharedFolder = rel.isEmpty || ["common", "steamapps", "steam", "program files", "program files (x86)", "games"].contains(top)
                let exeFolder = LibraryModel.drive.appendingPathComponent(rel)
                if sharedFolder {
                    logStore.log("[exe-window-auto] skipped: \(rel.isEmpty ? "the drive" : rel) holds more than one game")
                } else if let need = StikJITHelper.fixedBaseWindowMB(in: exeFolder) {
                    StikJITHelper.exeWindowAutoMB = need.mb
                    logStore.log("[exe-window-auto] \(need.exe) is a fixed-base image ending \(need.mb)MB above 0x140000000: "
                        + "the executable window is widened to \(need.mb)MB for this session (exe-window-mb in the game's file overrides)")
                }
            }

            // Step 1: Allocate JIT pool (BRK suspends entire process)
            // 128 MB was enough for cube but Thumper exhausts it (more PE
            // copies + larger FEX block cache). Desktop mode holds the
            // session's aarch64 image set AND every child's x64 set AND the
            // FEX code buffers in ONE pool: Thumper-under-desktop hit 199MB
            // of image copies alone (2026-07-06), leaving the FEX tail carve
            // colliding with the head. 384 MB fits both plus slack; the pool
            // is dual-map + NO_FOOTPRINT so unwritten pages cost nothing.
            //
            // 2026-07-10 (Steam S3): 384 MB is VIRTUAL-exhausted by Steam's
            // pseudo-process fan-out — steam.exe + services + rpcss + cmd +
            // conhost + steamerrorreporter64 each copy their whole DLL set
            // (owner-keyed, no .text sharing yet) → 138 image copies hit
            // ~365 MB and the crash reporter's ntdll can't fit → the load
            // fails and execution BUS-faults on the un-committed image. Since
            // the pool is jetsam-exempt + demand-committed (unwritten pages
            // cost nothing), raising the VIRTUAL cap is a cheap, safe unblock.
            // 640 MB clears the current fan-out with headroom to reach the
            // ole32 delay-load (FEX riprel probe) and beyond. The real fix for
            // the PHYSICAL duplication is .text sharing (deferred project).
            //
            // 2026-07-10 pm (task #34 / CEF): 896 MB — libcef.dll's 212MB
            // pool copy EXHAUSTED 640 (bump 412MB + no contiguous 212MB →
            // libcef load degraded → init CHECK). Pure-x64 skip-copy was
            // trialed and reverted (broke x18-trampoline layout, ml68);
            // until skip-copy or .text sharing lands, buy headroom. Virtual
            // is jetsam-exempt; the copy itself is ~212MB real RSS when
            // written.
            // 2026-08-01 (ml364): 1152 MB — ml363 died at MSM depth on pool
            // EXHAUSTION (bump 858MB, freelist 0, tail-reserve 64MB) when
            // Chrome's in-proc GPU thread requested a doubled 32MB EC code
            // buffer; the fallback landed non-executable in the guest band and
            // FEX scribbled through a garbage CodeBuffer. NOTE the jetsam
            // ledger note above is STALE: the pool was never exempt and
            // arrives FULLY DIRTY from StikDebug's TXM blessing writes, so
            // this +256MB costs +256MB of the 4096MB budget up front. The
            // ml362/ml363 footprint work (peak 3804→3190) is what pays for
            // it. The real fix for both sides is still .text sharing.
            // 2026-08-01 (ml367): back to 896 MB. ml364 needed 1152 because the
            // shipped PE DLLs carried DWARF debug sections (llvm-mingw links
            // -Wl,-debug:dwarf) and the pool copies the ENTIRE image, so 42% of
            // every copy was debug info with no runtime purpose. Stripping them
            // (llvm-strip --strip-debug over the bundle) drops projected peak
            // pool use 894 -> ~653 MB, so 896 restores the ml364-equivalent
            // headroom (~243 MB) while returning 256 MB of footprint — the pool
            // is dirty from birth, so its SIZE is what costs, not its usage.
            // KEEP ios_usable_va_floor PAIRED: 896MB -> 0x7038000000.
            // 2026-08-02 (ml421): 1024 MB. ml420 (post-#69-fix, deepest run yet:
            // cycle 41) refilled the stripped 896 pool anyway — head 768MB of
            // copies + 176MB tail of EC code buffers collided; the doubled 32MB
            // GPU-thread buffer was refused and the ml361/ml363 ClearCache
            // wild-write returned (now also honestly REFUSED unix-side,
            // rev=ml421). +128MB is the depth lever that fits under jetsam:
            // ml420 peaked 3837 phys; 3837+128=3965 < 4096. Tight — if jetsam
            // returns, the durable fix is .text sharing, not more pool.
            // 2026-08-02 (ml423): BACK to 896. Jetsam DID return — ml422 died a
            // silent EXC_RESOURCE kill at 2.5min (peak 3904, log stops mid-line),
            // exactly the predicted cost of the +128MB dirty-at-birth pool.
            // ml421's honest EC_CODE refusal makes pool exhaustion GRACEFUL now
            // (ctor halving, worst case one thread's 0xdead fault) while jetsam
            // kills the whole app — 896 + graceful degradation strictly beats
            // 1024 + jetsam roulette. Durable fix remains .text sharing.
            // KEEP ios_usable_va_floor PAIRED: 896MB -> 0x7038000000.
            // 2026-08-03 (ml458): STAY at 896 — growth is closed for good.
            // jetsam killed 1024 twice (ml422 peak 3904) and the no-footprint
            // exemption is unreachable: all four (entry-flags, owner) variants
            // return kr=4, and the plain ones expose why — the named entry
            // covers 16KB of the 896MB object, i.e. the kernel wants an entry
            // naming the WHOLE object, which we can never build over memory
            // whose object StikDebug created. Pool stays dirty-from-birth and
            // jetsam-counted, so SIZE is the cost and 896 is the ceiling.
            // ⛔ ml457 re-trialed pure-x64 skip-copy (already dead per ml68
            // above) and it failed again for a different reason: x64 guest
            // RIPs ARE pool-copy aliases, so the copy is the execution
            // substrate — steam.exe died in seconds. Do not try a third time.
            // The remaining levers are USE-side: the 276MB of duplicate copies
            // (.text sharing) and the 214MB tail of EC code buffers.
            // ml668: RUNTIME-SELECTABLE. 896 stays the default and the only
            // value proven for Steam/CEF. 384 is the direct-game experiment:
            // the last good Book of the Dead run used ~139MB of head + ~48MB
            // of tail, so 384 leaves ~197MB of observed slack while returning
            // ~512MB of footprint -- and the pool is dirty from birth, so its
            // SIZE is the cost, not its usage. The VA floor is no longer a
            // hand-paired constant (ml668 derives it from the pool actually
            // allocated), so changing this is now a one-line change.
            // Override lives in Documents/madeira-pool.txt (a bare number of MB)
            // so it can be swapped between runs without a rebuild, and deleting
            // the file reverts to the proven default. Clamped to sane values --
            // a typo here would otherwise move the VA floor with it.
            // Madeira Dock: a Dock launch may opt in to a compact pool (only that
            // launch; off by default). madeira.cfg pool below still wins.
            let dockLaunch = MadeiraDock.takeLaunchRequest()
            // A Dock session publishes no fixed Steam game identity to its guests
            // (WineProcessBridge.m): Valve's client runs in the host and gives each
            // game its own. Every other launch clears the flag and is unchanged.
            // env.MADEIRA_DOCK_CLEAR_STEAM_ID = 0 keeps the fixed identity (A/B).
            if dockLaunch.dock && SteamSignIn.flag("MADEIRA_DOCK_CLEAR_STEAM_ID", default: true) {
                setenv("MADEIRA_DOCK_SESSION", "1", 1)
            } else {
                unsetenv("MADEIRA_DOCK_SESSION")
            }
            // A Dock session runs Valve's client headless, with no Chromium, so
            // nothing claims the 8 GB V8 cage holdback (virtual_ios.c). Let ntdll
            // hand it to the allocator when the guest band runs out. madeira.cfg
            // env.MADEIRA_CAGE_RELEASE, exported later, wins.
            if dockLaunch.dock {
                setenv("MADEIRA_CAGE_RELEASE", "1", 1)
            } else {
                unsetenv("MADEIRA_CAGE_RELEASE")
            }
            var poolSizeMB = DockPerformancePolicy.sessionPoolMB(standard: 896, dock: dockLaunch.dock, compact: dockLaunch.compact)
            if poolSizeMB != 896 { logStore.log("[dock-pool] compact JIT pool \(poolSizeMB)MB for this Dock launch") }
            // madeira.cfg pool: the JIT pool size in MB (256 to 1152); wins over the size above. The game's own file wins over madeira.cfg, so a game can size the pool to fit a free run above its executable window and pair it with pool-low.
            let gamePool = MadeiraConfig.gameValue("pool")
            if let txt = gamePool ?? MadeiraConfig.get("pool"),
               let mb = Int(txt.trimmingCharacters(in: .whitespacesAndNewlines)),
               mb >= 256, mb <= 1152 {
                poolSizeMB = mb
                logStore.log("JIT pool overridden to \(mb)MB via \(gamePool != nil ? "the game's settings" : "madeira.cfg") pool")
            }
            // (pool-fit) env.MADEIRA_POOL_FIT = 1 in a game's own config: a pool sized to what this game used in
            // its last runs (JITPoolFit, JITPoolMeter.swift), because the whole pool counts against the memory
            // limit whether it is used or not. Off by default. A pool line, pool-low and Dock's compact pool keep
            // their own size; a start without a library entry is not measured.
            do {
                let fitOn = MadeiraConfig.early("MADEIRA_POOL_FIT", old: MadeiraConfig.flag("MADEIRA_POOL_FIT", fallback: false) ? "1" : "0")
                    .map { !["0", "off", "no", "false"].contains($0.lowercased()) } ?? false   // (early-config-lines) the game's own line too
                let poolLow = (MadeiraConfig.gameValue("pool-low") ?? MadeiraConfig.get("pool-low") ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
                let fitKey = profile.flatMap { $0.desktop == true ? nil
                    : JITPoolFit.key(windowsPath: $0.windowsPath, steamAppID: $0.steamAppID, dock: dockLaunch.dock) }
                JITPoolFit.say = { [logStore] in logStore.log($0) }
                let fit = JITPoolFit.begin(key: fitKey, standard: 896, ownSize: poolSizeMB != 896 || poolLow, enabled: fitOn)
                if let line = fit.log { logStore.log(line) }
                if fitOn, poolSizeMB == 896, !poolLow { poolSizeMB = fit.poolMB }
            }
            // ml694: W^X A/B switch. Documents/madeira-wx.txt containing "0"
            // disables page demotion for the SAME binary, so the on/off
            // comparison needs one rebuild, not two. The previous gate read
            // container paths that can never exist, so it silently forced
            // ENABLED and no A/B was actually possible.
            if let txt = MadeiraConfig.get("wx") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                setenv("MADEIRA_WX", v, 1)
                logStore.log("W^X override: MADEIRA_WX=\(v) via madeira.cfg wx")
            }
            #else
            // In a Dock session Valve's client gives each game it starts its own Steam
            // identity: the launch publishes none (engine/host/Launch.swift).
            if MadeiraDock.takeLaunchRequest() { setenv("MADEIRA_DOCK_SESSION", "1", 1) } else { unsetenv("MADEIRA_DOCK_SESSION") }
            #endif

            #if !MADEIRA_WEB_ENGINE
            // ml727: wine-mono backpatcher bridge A/B. Documents/madeira-mono-bridge.txt
            // == "1" sets MADEIRA_WINEMONO_BRIDGE, which arms FEX's Mono code-patching
            // optimisation for wine-mono (recognised since ml712 but activation left
            // opt-in because the bridge reclassifies an XCHG from a true atomic exchange
            // into an alias-directed plain write).
            //
            // Worth arming here: the dominant fault site emits SWPAL, which is exactly
            // what FEX generates for a guest XCHG, and the patching XCHGs sit inside
            // libmono -- so the bridge's "RIP must lie inside Mono" test should pass.
            if let txt = MadeiraConfig.get("mono-bridge") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty {
                    setenv("MADEIRA_WINEMONO_BRIDGE", v, 1)
                    logStore.log("Mono bridge: MADEIRA_WINEMONO_BRIDGE=\(v) via madeira.cfg mono-bridge")
                }
            }

            // ml716: syscall-frame context A/B. Documents/madeira-ctx-frame.txt == "1"
            // makes ios_fill_thread_context() report a thread parked inside a syscall
            // using its saved Wine syscall frame (TEB+0x378) instead of the Mach-O
            // registers it happens to be executing. Off by default; native code reads
            // only the environment variable.
            if let txt = MadeiraConfig.get("ctx-frame") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty {
                    setenv("MADEIRA_CTX_FRAME", v, 1)
                    logStore.log("Context source: MADEIRA_CTX_FRAME=\(v) via madeira.cfg ctx-frame")
                }
            }

            // ml744: DXMT options passthrough. Documents/madeira-dxmt.txt is copied
            // verbatim into DXMT_CONFIG, which the renderer's config parser reads as
            #else
            // DXMT options: madeira.cfg's `dxmt` goes into DXMT_CONFIG, which the renderer's config parser reads as
            #endif
            // inline "key=value" lines, so options can be tried without a rebuild.
            // d3d11.mipClampBC=N is the one that matters for memory: this GPU cannot
            // sample BC, so those textures are expanded to uncompressed and cost 2-8x
            // their shipped size.
            // DXMT splits DXMT_CONFIG on ";" only and a newline is not whitespace to
            // its line parser, so the options are joined with ";" (ml1095: "a=b;c=d"
            // on one line). A library game's own dxmt options come after madeira.cfg's.
            // ml1255: "#" pieces (comments) are dropped; DXMT skips them anyway, but
            // they would count against its length limit below.
            var dxmtOptions: [String] = []
            for (source, txt) in [("madeira.cfg dxmt", MadeiraConfig.get("dxmt")), ("the game's config", MadeiraConfig.gameValue("dxmt"))] {
                let parts = (txt ?? "").split(whereSeparator: { $0 == ";" || $0.isNewline })
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
                if !parts.isEmpty {
                    dxmtOptions += parts
                    logStore.log("DXMT config: \(parts.joined(separator: ";")) via \(source) (\(parts.count) option\(parts.count == 1 ? "" : "s"))")
                }
            }
            // MetalFX spatial upscaling (metalfx-upscale; Game details › MetalFX
            // upscaling writes it to the game's own lines). The D3D12 runtime reads
            // the key itself; D3D11 games get DXMT's MetalFX swapchain at the same
            // factor (DXMT takes 1 to 2).
            if let txt = MadeiraConfig.gameValue("metalfx-upscale") ?? MadeiraConfig.get("metalfx-upscale"),
               let factor = Double(txt), factor >= 1.1 {
                setenv("DXMT_METALFX_SPATIAL_SWAPCHAIN", "1", 1)
                dxmtOptions.append("d3d11.metalSpatialUpscaleFactor=\(min(factor, 2))")
                logStore.log("MetalFX upscaling: \(txt)x via metalfx-upscale")
            } else {
                unsetenv("DXMT_METALFX_SPATIAL_SWAPCHAIN")
            }
            // A library entry's "Report an NVIDIA GPU" (LibraryEntry.applyEnvironment):
            // DXGI's device id is the GeForce RTX 3060 win32u registers as the
            // display adapter (sysparams_ios.c), so every API names one GPU.
            if profile?.reportNVIDIA == true {
                dxmtOptions.append("dxgi.customDeviceId=2544")
                logStore.log("DXMT config: dxgi.customDeviceId=2544 via Report an NVIDIA GPU")
            }
            // DXMT's memory census reports from the encode thread several times a second in a
            // 64-bit game (a third of a log, and its scans on the frame path). DXMT throttles
            // it to one report every 10 s by default only in its 32-bit build; turn that on for
            // every session unless madeira.cfg sets env.DXMT_CENSUS_THROTTLE itself.
            if MadeiraConfig.get("env.DXMT_CENSUS_THROTTLE") == nil && getenv("DXMT_CENSUS_THROTTLE") == nil {
                setenv("DXMT_CENSUS_THROTTLE", "1", 0)
            }
            // madeira-bcd: the game's options from BCDLaunch.applyExtras (LibraryPrefs'
            // NVIDIA device id), last, as before the merge. An option whose key is already
            // set above is replaced, not repeated: DXMT reads at most 259 characters.
            if let c = getenv("MADEIRA_DXMT_EXTRA") {
                let extra = String(cString: c).split(whereSeparator: { $0 == ";" || $0.isNewline })
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
                for option in extra {
                    let key = option.split(separator: "=", maxSplits: 1).first.map(String.init) ?? option
                    dxmtOptions.removeAll { ($0.split(separator: "=", maxSplits: 1).first.map(String.init) ?? $0) == key }
                    dxmtOptions.append(option)
                }
                if !extra.isEmpty { logStore.log("DXMT config: \(extra.joined(separator: ";")) via the game's settings") }
            }
            // Past DXMT's limit (below) every option is lost; the adapter names (a chosen
            // graphics card's, GPUCards.swift) go first, as the ids are what a game's table
            // reads: DXGI's, then Direct3D 9's (older games read the name more often).
            for key in GPUCards.nameKeys where dxmtOptions.joined(separator: ";").utf16.count > 259 {
                let before = dxmtOptions.count
                dxmtOptions.removeAll { GPUCards.optionKey($0) == key }
                if dxmtOptions.count != before {
                    logStore.log("DXMT config: \(key) left out, to stay within DXMT's 259 characters", level: .error)
                }
            }
            // Unset otherwise, so a previous session's options in this app process do not apply.
            if !dxmtOptions.isEmpty { setenv("DXMT_CONFIG", dxmtOptions.joined(separator: ";"), 1) } else { unsetenv("DXMT_CONFIG") }
            #if !MADEIRA_WEB_ENGINE
            // ml1255: DXMT reads the variable into a MAX_PATH buffer (util_env.cpp
            // getEnvVar); from a longer value it gets nothing, and every option is lost.
            let dxmtLength = dxmtOptions.joined(separator: ";").utf16.count
            if dxmtLength > 259 {
                logStore.log("DXMT config is \(dxmtLength) characters; DXMT reads at most 259 and drops ALL of it -- shorten the dxmt lines of madeira.cfg and the game's config", level: .error)
            }

            // D3D9 frontend for 32-bit programs. The i386 d3d9.dll is DXMT's thin
            // shim; unset (the default) or "emulated", it forwards every export to
            // d3d9-emulated.dll, DXMT's D3D9 frontend built for i386 and translated
            // by FEX like the program. "native" makes the shim bind its unix side
            // and run the frontend as native ARM64 code in libdxmt_combined.a.
            // Only the i386 shim reads those two; 64-bit programs are unaffected.
            // "wined3d" replaces DXMT for 32- and 64-bit programs alike: Wine's own
            // d3d9 (shipped as d3d9-wined3d.dll) on wined3d's OpenGL renderer, i.e.
            // opengl32 and the winios WGL driver on Zink/MoltenVK (gl-backend = zink).
            // WineProcessBridge.m re-points the session's d3d9.dll links to it.
            if let txt = MadeiraConfig.get("d3d9") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty {
                    setenv("MADEIRA_D3D9", v, 1)
                    logStore.log("D3D9 frontend: MADEIRA_D3D9=\(v) via madeira.cfg d3d9")
                }
            }

            // ml734: Theorafile call tracer. Documents/madeira-tf-trace.txt == "1"
            // redirects libtheorafile's tf_* exports through wrappers in
            // tftrace-x64.dll that call the original and report the RETURN
            // value. The intro decodes and plays, the stream reaches a clean
            // end of file, the decoder stops reading -- and the game never
            // leaves VideoContext. File EOF is not decoder EOS, and a call
            // count cannot tell "tf_eos returns false forever" from "it returns
            // true and the managed side ignores it". Only the return value can.
            if let txt = MadeiraConfig.get("tf-trace") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty {
                    setenv("MADEIRA_TF_TRACE", v, 1)
                    logStore.log("Theorafile tracer: MADEIRA_TF_TRACE=\(v) via madeira.cfg tf-trace")
                }
            }

            // ml731: Windows shared-data clock A/B. Documents/madeira-usd-time.txt == "1"
            // makes wineserver update KUSER_SHARED_DATA's SystemTime, InterruptTime
            // and TickCount again. Without it those stay frozen at their init values,
            // so GetTickCount/Environment.TickCount/DateTime.UtcNow never advance and
            // every time-gated transition in a managed game waits forever while the
            // renderer keeps drawing. Opt-in only because the old code claimed the
            // write faulted; this should become unconditional once proven.
            if let txt = MadeiraConfig.get("usd-time") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty {
                    setenv("MADEIRA_USD_TIME", v, 1)
                    logStore.log("Shared-data clock: MADEIRA_USD_TIME=\(v) via madeira.cfg usd-time")
                }
            }

            // ml730: REAL thread suspension A/B. Documents/madeira-real-suspend.txt == "1"
            // makes a Wine suspend actually stop the Mach thread and keep it stopped
            // until the matching resume, instead of only snapshotting its registers
            // and bumping a counter while the target keeps running.
            //
            // Off by default and reversible on purpose: wineserver is a thread inside
            // this same Mach process and shares the allocator with the guest, so truly
            // freezing a thread that holds the malloc lock or FEX's CodeInvalidationMutex
            // can deadlock whoever suspended it. Windows apps tolerate preemptive suspend
            // because the suspender does not share their heap; here it does.
            // madeira-bcd: per game too (BCDLaunch.realSuspend: the game's switch, then
            // madeira.cfg, then on for a Unity IL2CPP game). Unset otherwise, so an
            // earlier session's choice in this app run does not carry over.
            if let rs = BCDLaunch.realSuspend(profile) {
                setenv("MADEIRA_REAL_SUSPEND", rs.value, 1)
                logStore.log("Thread suspension: MADEIRA_REAL_SUSPEND=\(rs.value) via \(rs.source)")
            } else {
                unsetenv("MADEIRA_REAL_SUSPEND")
            }

            // ml713: Mono suspend-policy A/B. Documents/madeira-mono-suspend.txt
            // containing "preemptive" (or "coop"/"hybrid") sets MONO_THREADS_SUSPEND
            // for wine-mono, so the comparison needs no rebuild.
            //
            // EXPERIMENT, NOT A FIX, and deliberately not a default. Marvel Cosmic
            // Invasion deadlocks with one thread owning a Mono critical section while
            // looping on mono_lls_find/usleep waiting for a thread-info record, and six
            // threads queued behind that section. Preemptive suspend would sidestep the
            // handshake -- but it needs SuspendThread + GetThreadContext to yield a
            // coherent x86-64 context for a guest thread stopped anywhere, including
            // mid-JIT-block, and that path has never been exercised under FEX. It may
            // trade a deadlock for a worse failure. If it does get in-game, that is NOT
            // evidence for any particular theory of the deadlock.
            if let txt = MadeiraConfig.get("mono-suspend") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty {
                    setenv("MONO_THREADS_SUSPEND", v, 1)
                    logStore.log("Mono suspend policy: MONO_THREADS_SUSPEND=\(v) via madeira.cfg mono-suspend")
                }
            }

            winios_phase("pool-alloc-begin")
            StikJITHelper.logBigMappings("before pool request")   // [big-map] log only (env.MADEIRA_BIG_MAP = 0 = off)
            logStore.log("Allocating \(poolSizeMB)MB JIT pool (BRK will suspend process)...")
            let t0 = CFAbsoluteTimeGetCurrent()
            StikJITHelper.markPoolRequest(open: true)   // [jit-lost-debugger]
            let pool = StikJITHelper.allocatePool(poolSize: poolSizeMB * 1024 * 1024)
            StikJITHelper.markPoolRequest(open: false)
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            winios_phase("pool-ready")
            logStore.log("BRK suspension lasted \(String(format: "%.2f", elapsed))s")

            // Arena carver self-test. Documents/madeira-arena-test.txt holds
            // "churn:N", "ramp:N" or "random:N". Deliberately a SEPARATE file
            // from madeira-arena.txt: a test that only runs when the feature is
            // enabled cannot be used to decide whether to enable it.
            if let txt = MadeiraConfig.get("arena-test") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty {
                    setenv("MADEIRA_ARENA_TEST", v, 1)
                    logStore.log("arena carver self-test: \(v)", level: .success)
                }
            }

            // ml787: deterministic call-ret allocation failure injection.
            // Documents/madeira-fexfail.txt holds "reserve:N" or "commit:N".
            // The containment path it exercises only occurs naturally when a
            // title exhausts the emulator's address band, and only the reserve
            // half occurs at all -- an untested cleanup path is an assumption,
            // so this makes both reproducible on demand. Absent the file
            // nothing is injected.
            if let txt = MadeiraConfig.get("fexfail") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty {
                    setenv("MADEIRA_FEX_FAIL_CALLRET", v, 1)
                    logStore.log("call-ret failure injection: \(v) via madeira.cfg fexfail", level: .error)
                }
            }

            // ml762: remote Metal backend. Documents/madeira-remote.txt holds
            // "<host-ip> <token>" and routes winemetal to a Metal daemon on that
            // host instead of the local device. The mode is decided ONCE per
            // process: flipping it later would leave handles from two address
            // spaces alive at the same time, which is precisely what the handle
            // tag exists to make impossible.
            if let txt = MadeiraConfig.get("remote") {
                let parts = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                                .split(separator: " ", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    setenv("DXMT_REMOTE_METAL", parts[0], 1)
                    setenv("RMETAL_TOKEN", parts[1], 1)
                    logStore.log("remote Metal: host=\(parts[0]) via madeira.cfg remote", level: .success)
                } else if !parts.isEmpty {
                    logStore.log("madeira.cfg remote needs '<host-ip> <token>'", level: .error)
                }
            }

            // madeira-d3d12: M1 shader-converter gate, in-app.
            // Documents/madeira-d3d12.txt == "1" runs the same canary that
            // passes standalone on macOS and over SSH on this device, but from
            // inside Madeira -- which is the only way to test bundling, signing
            // and dlopen under the app's own sandbox. Results go to the log.
            // Reports its decision either way. A gate that stays silent when it
            // declines to run is indistinguishable from one that never executed,
            // which cost a device run to work out.
            if let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let raw = MadeiraConfig.get("d3d12")   /* ml1095 */
                let val = raw ?? ""
                if val == "1" {
                    let dir = Bundle.main.bundlePath + "/d3d12"
                    let dylib = dir + "/libmetalirconverter.dylib"
                    let haveDylib = FileManager.default.fileExists(atPath: dylib)
                    let transcript = d.appendingPathComponent("madeira-d3d12-canary.log").path
                    logStore.log("madeira-d3d12: running the M1 canary in-app (dylib present: \(haveDylib))", level: .info)
                    let fails = madeira_d3d12_canary_run_log(
                        dir, dylib, nil, transcript,
                        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "?")
                    if fails == 0 {
                        logStore.log("madeira-d3d12: M1 canary PASSED in-app (transcript: madeira-d3d12-canary.log)", level: .success)
                    } else {
                        logStore.log("madeira-d3d12: M1 canary FAILED (\(fails) checks)", level: .error)
                    }
                } else {
                    logStore.log("madeira-d3d12: gate off (madeira.cfg d3d12 \(raw == nil ? "unset" : "= '\(val)'"))", level: .debug)
                }
            }

            // ml821: coalesced remote messages. Documents/madeira-remote-batch.txt
            // == "1" makes the pre-submission flush send many buffer ranges per
            // round trip and drains autorelease pools in one call. It is OPT-IN
            // because the measurement it is meant to improve needs a matched
            // baseline: with the file absent the process behaves exactly as
            // ml820 did. Round-trip COUNT is the cost being attacked -- one
            // gameplay frame spent 369 ms of 524 ms on 2,197 serialized calls.
            if let txt = MadeiraConfig.get("remote-batch"),
               txt.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                setenv("DXMT_REMOTE_BATCH", "1", 1)
                logStore.log("remote Metal: message coalescing ON via madeira.cfg remote-batch", level: .success)
            }

            // ml761: top-level API census. Documents/madeira-apicensus.txt == "1"
            // counts every call across the PE->unix winemetal boundary and
            // classifies each as producer, consumer, lifetime, query, sync,
            // presentation or bulk-memory. Needed because a packed command
            // batch carries GUEST handles -- raw pointer casts, meaningless on
            // another machine -- so every handle producer and consumer has to
            // be redirected together.
            if let txt = MadeiraConfig.get("apicensus") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                setenv("DXMT_API_CENSUS", v, 1)
                logStore.log("API census: DXMT_API_CENSUS=\(v) via madeira.cfg apicensus")
            }

            // ml760: shadow-pack mode. Documents/madeira-shadow.txt == "1" packs
            // and validates every real render batch into the remote wire format,
            // then discards it and renders locally as normal. Exercises the
            // packer against live traffic where being wrong costs nothing. The
            // check that matters is packed counts equalling census counts: a
            // silently skipped command would otherwise surface as a subtly wrong
            // frame on another machine.
            if let txt = MadeiraConfig.get("shadow") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                setenv("DXMT_SHADOW_PACK", v, 1)
                logStore.log("shadow pack: DXMT_SHADOW_PACK=\(v) via madeira.cfg shadow")
            }

            // ml758: wmtcmd census. Documents/madeira-census.txt == "1" counts
            // which of the 59 render/compute/blit command types a workload
            // actually emits, and how large their sidecar data gets. Needed
            // before serialising wmtcmd_* for the remote Metal transport --
            // building a schema for all 59 on speculation would be weeks of
            // work for commands no title may ever issue.
            if let txt = MadeiraConfig.get("census") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                setenv("DXMT_CMD_CENSUS", v, 1)
                logStore.log("wmtcmd census: DXMT_CMD_CENSUS=\(v) via madeira.cfg census")
            }

            // ml757: FEX arena placeholder. Documents/madeira-arena.txt == "1"
            // makes Wine reserve FEX's host arena before any PE loads. OFF by
            // default: FEX still selects its own band, and on hardware that
            // band IS the reservation, so enabling it starves FEX and kills
            // x64 before the first window. Proven correct on the research VM
            // (8GB held, 0 of 123 guest images inside it) -- turn on only once
            // FEX consumes WINE_IOS_FEX_ARENA_BASE/SIZE instead of choosing.
            if let txt = MadeiraConfig.get("arena") {
                let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                setenv("MADEIRA_FEX_ARENA", v, 1)
                logStore.log("FEX arena placeholder: MADEIRA_FEX_ARENA=\(v) via madeira.cfg arena")
            }

            // ml748: W^X A/B probe. Documents/madeira-wxprobe.txt == "1" runs it.
            // Loading xtajit64.dll faults writing its .rdata on the jailbroken
            // research VM and not on this phone, with CS_DEBUGGED live in both,
            // so attachment is not the variable. Either the VM is stricter than
            // real hardware (its patchVmMapProtect() was removed, and that is
            // what forces W to stick on file-backed pages), or hardware masks a
            // genuine bug and the loader must stop holding RWX over image pages.
            // Reasoning cannot separate those; the SAME build reporting on both
            // machines can. Runs here because it needs the real container, the
            // real sandbox and a live cs_wx_enabled map -- a standalone binary
            // over SSH already answered this wrongly once.
            if let txt = MadeiraConfig.get("wxprobe"),
               txt.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                logStore.log("W^X probe armed via madeira.cfg wxprobe", level: .success)
                jit_wx_probe()
            }

            if let pool = pool {
                logStore.log("JIT pool: RX=\(String(format: "%p", Int(bitPattern: pool.rx))), RW=\(String(format: "%p", Int(bitPattern: pool.rw))), size=\(pool.size / 1024 / 1024)MB", level: .success)
                setenv("WINE_IOS_JIT_RX", String(format: "%lx", Int(bitPattern: pool.rx)), 1)
                setenv("WINE_IOS_JIT_RW", String(format: "%lx", Int(bitPattern: pool.rw)), 1)
                setenv("WINE_IOS_JIT_SIZE", String(format: "%lx", pool.size), 1)
                // madeira-bcd split pool (pool-split = 1): the pool offsets between its two
                // debugger regions, which ntdll never hands out (StikJITHelper.poolHole).
                if let hole = StikJITHelper.poolHole {
                    setenv("WINE_IOS_JIT_HOLE", String(format: "%lx:%lx", hole.off, hole.end), 1)
                } else {
                    unsetenv("WINE_IOS_JIT_HOLE")
                }
                // madeira-bcd pool-mid (pool-mid = 1): the second hole, when a free run
                // between the split regions became a third region (StikJITHelper.poolHole2).
                if let hole2 = StikJITHelper.poolHole2 {
                    setenv("WINE_IOS_JIT_HOLE2", String(format: "%lx:%lx", hole2.off, hole2.end), 1)
                } else {
                    unsetenv("WINE_IOS_JIT_HOLE2")
                }
                // madeira-bcd pool-low (pool-low = 1): region C below the executable window,
                // RW alias at the pool's distance; ntdll carves FEX's code buffers from it
                // first (StikJITHelper.poolLow).
                if let low = StikJITHelper.poolLow {
                    setenv("WINE_IOS_JIT_TAIL_REGION", String(format: "%lx:%lx", low.rx, low.size), 1)
                    logStore.log(String(format: "[pool-low] WINE_IOS_JIT_TAIL_REGION=%lx:%lx (%ldMB for FEX code buffers)",
                                        low.rx, low.size, low.size >> 20), level: .success)
                } else {
                    unsetenv("WINE_IOS_JIT_TAIL_REGION")
                }
                // [pool-final] log only: what the game really got. The "no hole fits ... SHRINKING" line is written before
                // the second region is added, so it also shows on launches that end with a full pool.
                let holes = [StikJITHelper.poolHole, StikJITHelper.poolHole2].compactMap { $0 }.reduce(0) { $0 + $1.end - $1.off }
                let lowMB = (StikJITHelper.poolLow?.size ?? 0) >> 20
                let spanMB = (pool.size - holes) >> 20
                logStore.log("[pool-final] rev=pool-topup-1 asked \(poolSizeMB)MB, got \(spanMB + lowMB)MB"
                    + (lowMB > 0 ? " (\(spanMB)MB in the pool, \(lowMB)MB below the window)" : ""))
            } else {
                // ml596: ABORT. "Continuing without it" produced ml595 — a run that
                // looked like an ARM64EC/optimizer regression but was only Wine
                // executing with no JIT pool, and it cost a diagnostic cycle plus a
                // wrong conclusion I wrote into the source. A run without the pool can
                // only manufacture misleading secondary crashes, so refuse to start one.
                logStore.log("JIT pool allocation FAILED — not starting Wine.", level: .error)
                // The reason allocatePool recorded (no debugger, placement, alias);
                // the lines above this one in the log carry the detail.
                let reason = StikJITHelper.poolFailure
                logStore.log("  " + (reason ?? "No reason was recorded; see the pool lines above."), level: .info)
                logStore.uiPaused = false
                // A library session that never started returns to the library.
                let offerJIT = reason == StikJITHelper.noDebuggerMessage || reason == StikJITHelper.lostDebuggerMessage
                    || reason == StikJITHelper.earlyPoolMessage
                DispatchQueue.main.async {
                    LibraryModel.shared.launchFailed(reason, offerJIT: offerJIT)
                    if HuntLaunchEnd.on, dockLaunch.dock { MadeiraDockModel.shared.startFailed() }   // (hunt-launch-end)
                    // No game: put back the Cellular Data and VPN that the Madeira JIT shortcut changed.
                    JITNetworkShortcut.shared.restoreIfNeeded {}
                }
                return
            }

            // Step 1b (ml524, #67): DETACH THE DEBUGGER NOW, while the VM map is small.
            //
            // Every ~54s whole-app stall coincides with StikDebug DEPARTING — clean
            // exit(0) and jetsam-kill alike (12:07:43 exit(0) -> GAP 54.0s at 12:07:49;
            // 12:13:58 cpulimit kill -> GAP 53.8s starting 64ms BEFORE the kill log).
            // Departure is the trigger; the manner of death is irrelevant. StikDebug
            // burns its 48s-CPU-per-60s budget in ~52s every single run, so an
            // UNCONTROLLED departure mid-game is guaranteed. Detaching here pays the
            // cost ONCE, at a moment we choose, before anything is on screen.
            //
            // Why it may also be CHEAPER here: on attach the kernel unnests the DYLD
            // shared region in OUR map ("increases system memory footprint until the
            // target exits"), so teardown plausibly scales with VM-map complexity —
            // and right now the map is a fraction of what it becomes under Steam
            // (91 threads / 2512MB). The [early-detach] timing below tests exactly that.
            //
            // Safe NOW and not before: ml522/ml523 made US the task-level Mach handler
            // for bad-access + bad-instruction + breakpoint, so the fault backstop that
            // used to require a live debugger (madeira-jit.js: "NEVER detach here ... every
            // later escalated fault parks its thread forever", the ml345 wedge) is ours.
            // And all executable memory already comes from the pool granted above —
            // virtual_ios.c copies every PE .text into it rather than mprotecting,
            // because iOS/TXM blocks mprotect(PROT_EXEC) outright.
            //
            // ORDERING MATTERS: our task-port claim installs at wine's first thread
            // setup, which is AFTER this point, so this BRK still reaches StikDebug.
            // Flip to false to A/B against the old attached-for-the-whole-run behaviour.
            let earlyDetach = true
            if earlyDetach, pool != nil {
                let dt0 = CFAbsoluteTimeGetCurrent()
                StikJITHelper.detachDebugger()
                let dms = (CFAbsoluteTimeGetCurrent() - dt0) * 1000.0
                logStore.log(String(format: "[early-detach] rev=ml524 took %.0f ms", dms),
                             level: dms > 5000 ? .error : .success)
            } else if !earlyDetach {
                logStore.log("[early-detach] rev=ml524 DISABLED — debugger stays attached all run")
            }

            winios_phase("detach-done")

            // The Madeira JIT shortcut turned Cellular Data off or connected LocalDevVPN
            // for this JIT (JITNetwork.swift). The pool is mapped and the debugger is
            // gone, so put them back now: running the shortcut leaves Madeira for a
            // moment, which is safe only before Wine starts drawing.
            JITNetworkShortcut.restoreBlocking()

            func giveUp() {
                logStore.log("[launch] stopped on the starting screen: Wine is not started")
                DispatchQueue.main.async {
                    ws_log_quiet = 0
                    logStore.uiPaused = false
                    heartbeat.invalidate()
                    if dockLaunch.dock { MadeiraDock.cleanup(); SteamOwnedLibrary.shared.dockEnded() }
                }
            }
            if stopped() { giveUp(); return }

            // Step 2: Start wineserver
            self.startWineserver()
            winios_phase("wineserver-up")

            // Step 3: Start Wine.

            // Wine starts as soon as the wineserver has finished starting up (its registry
            // is loaded), normally within tens of milliseconds, instead of after a fixed
            // 2 s pause. 0 restores the fixed pause.
            if MadeiraConfig.flag("MADEIRA_FAST_SERVER_START") {
                let waitStart = CFAbsoluteTimeGetCurrent()
                while wineserver_is_ready() == 0, wineserver_is_running() != 0, CFAbsoluteTimeGetCurrent() - waitStart < 2.0 {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                logStore.log(String(format: "[launch] wineserver ready after %.0f ms", (CFAbsoluteTimeGetCurrent() - waitStart) * 1000))
            } else {
                Thread.sleep(forTimeInterval: 2.0)
            }
            if stopped() { wineserver_stop(); giveUp(); return }
            winios_phase("wine-start")
            self.startWineProcess()

            // Step 4: Wait for Wine to finish instead of fixed timer
            // Poll wine_process_is_running() — it clears when __wine_main returns
            // For real games this never returns (message loop runs forever), so
            // the cap is what matters. After detach, the dual-mapped JIT pool
            // keeps existing blocks executable; only NEW BRK-based compiles
            // fail.
            //
            // 2026-05-13 first-frame: Thumper splash renders at ~50s but JIT is
            // STILL compiling new FMOD blocks 3M log lines later — audio init
            // is huge (~14k unique RIPs in fmod64.dll alone). Bumped to 300s
            // to let FMOD finish init before debugger detach; otherwise main
            // game loop never engages because Present is gated on audio ready.
            logStore.log("Waiting for Wine to finish PE loading...")
            // 2026-07-03 early detach: attached-mode runs the whole guest
            // ~2x slower (measured 1.2s → 0.74s per present at detach) and
            // on iOS 27 presented frames only reliably reach glass after
            // detach. Post-detach is safe now: trap-mode JIT writes go via
            // the Mach emulator (no debugger), pool pages are pre-executable
            // (dual map), page0 runs once on the first thread, and a
            // post-detach compile was observed working (real_compiles
            // 7093→7094, no faults). So: detach once the game is actually
            // presenting (present #2 = first post-splash frame) plus a
            // settle window, instead of waiting out the full 1200s cap.
            let maxWait = 1200.0  // hard safety cap (unchanged)
            // 2026-07-03 second iteration: detach on present #1 (splash shown)
            // instead of #2. The 3-minute splash-hold is the game loading —
            // running it detached should roughly halve it. Riskier than #2
            // (thousands of load-time compiles + worker-thread spawns happen
            // post-detach) but all known dependencies are covered: trap-mode
            // writes, pre-executable pool, page0 once-guard.
            let settleAfterFirstPresent = 20.0
            var presentingSince: CFAbsoluteTime? = nil
            let pollStart = CFAbsoluteTimeGetCurrent()
            var lastHeartbeat = CFAbsoluteTimeGetCurrent()
            while wine_process_is_running() != 0 {
                Thread.sleep(forTimeInterval: 0.25)
                let now = CFAbsoluteTimeGetCurrent()
                // Diagnostic heartbeat: 2026-07-03's detach-at-#1 run never
                // triggered despite presents visibly counting — log what this
                // loop actually observes so that can't happen silently again.
                if now - lastHeartbeat > 30 {
                    lastHeartbeat = now
                    logStore.log("detach-wait: presents=\(madeira_frame_count()) running=\(wine_process_is_running()) elapsed=\(Int(now - pollStart))s")
                }
                // Task #25: the present heuristic is meaningless in desktop
                // mode — ANY child presenting (cube, a game window) trips it
                // mid-session, and later program launches still need the
                // attached-debugger facilities. Desktop sessions stay
                // attached until the desktop exits (or the safety cap).
                let isDesktopSession = getenv("MADEIRA_DESKTOP").map { $0.pointee == 49 } ?? false
                if !isDesktopSession {
                    if presentingSince == nil && madeira_frame_count() >= 1 {
                        presentingSince = now
                        logStore.log("Game is presenting (#1, splash) — early detach in \(Int(settleAfterFirstPresent))s")
                    }
                    if let t = presentingSince, now - t > settleAfterFirstPresent {
                        logStore.log("Early detach: game presenting and settled", level: .success)
                        break
                    }
                }
                if now - pollStart > maxWait {
                    logStore.log("Wine still running after \(Int(maxWait))s, proceeding with detach", level: .error)
                    break
                }
            }
            let wineElapsed = CFAbsoluteTimeGetCurrent() - pollStart
            logStore.log("Wine finished after \(String(format: "%.1f", wineElapsed))s")

            // Step 5: Resume UI + os_log, give main thread time to recover before detach
            DispatchQueue.main.async {
                ws_log_quiet = 0
                logStore.uiPaused = false
            }
            Thread.sleep(forTimeInterval: 2.0)

            // Step 6: Detach debugger — main thread should have zero accumulated hang time
            logStore.log("Detaching debugger...")
            StikJITHelper.detachDebugger()

            DispatchQueue.main.async {
                heartbeat.invalidate()
                if wine_process_is_running() == 0 { LibraryModel.shared.launchFailed() }
            }
            #else

            startWineserver()
            // Ready within tens of milliseconds, or seconds for a prefix that's new.
            let asked = CFAbsoluteTimeGetCurrent()
            while wineserver_is_ready() == 0, wineserver_is_running() != 0, CFAbsoluteTimeGetCurrent() - asked < 60 {
                Thread.sleep(forTimeInterval: 0.01)
            }
            logStore.log(String(format: "[launch] ready after %.0f ms", (CFAbsoluteTimeGetCurrent() - asked) * 1000))
            winios_phase("wine-start")
            startWineProcess()
            let started = CFAbsoluteTimeGetCurrent()
            while wine_process_is_running() != 0 { Thread.sleep(forTimeInterval: 0.25) }
            logStore.log(String(format: "The session ended after %.1f s", CFAbsoluteTimeGetCurrent() - started))
            DispatchQueue.main.async {
                logStore.uiPaused = false
                LibraryModel.shared.launchFailed()   // (only one that never got under way)
            }
            #endif
        }
    }

    /// A Dock start is between its first check and its session (startDock's Task).
    @State private var dockStarting = false

    /// Madeira Dock: hand the stored sign-in to the host once, point it at the game and
    /// start the normal session with explorer's virtual desktop running dockhost.exe.
    /// Nothing is handed over unless JIT is ready and no session runs.
    /// From the library (Settings › Steam › Madeira Dock) the start is a library
    /// session: the library's one-session-per-run rule applies first, failures
    /// show in the library, and the session gets the full-screen game view.
    /// `profile` is a Steam game's library entry (its Game details page): the
    /// session then takes that entry's display, performance and on-screen settings.
    #if !MADEIRA_WEB_ENGINE
    private func startDock(_ game: DockGame, compactPool: Bool, profile: LibraryEntry? = nil) {
        guard !ObeliskLinuxSession.shared.requiresRestart else {
            library.restartNotice = "Restart Madeira before switching from Linux to Wine iOS."
            return
        }
        let inLibrary = library.enabled
        guard jitReadyForLaunch(inLibrary: inLibrary, entry: profile?.id,
                                then: { startDock(game, compactPool: compactPool, profile: asStoredForDock(profile)) }) else { return }   // (hunt2-held-start)
        // steam-multi-account (env.MADEIRA_STEAM_MULTI_ACCOUNT = 1): a game only another saved
        // account owns starts as that account; it becomes the signed-in one before Steam Cloud's
        // check and the sign-in handoff below. No-op when the switch is off.
        if let problem = SteamOwnedLibrary.shared.useOwner(of: game.id) {
            logStore.log("[steam-account] Dock start held: could not switch to the game's owner account", level: .error)
            if inLibrary { library.error = problem }
            MadeiraDockModel.shared.status = problem
            return
        }
        guard cloudClear(game.id, name: game.name, retry: { startDock(game, compactPool: compactPool, profile: asStoredForDock(profile)) }) else { return }   // (hunt2-held-start)
        // First, so a start stopped from the starting screen, whose game may still be
        // closing, says to restart Madeira.
        if inLibrary, LibraryModel.sessionsThisRun > 0, MadeiraConfig.flag("MADEIRA_ONE_SESSION_PER_RUN") {
            LogStore.shared.log("[session-once] Dock launch held: \(LibraryModel.sessionsThisRun) session(s) already ran in this app run")
            library.holdForRestart(profile)
            return
        }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, !inLibrary || library.current == nil else {
            logStore.log("[madeira-dock] a session already ran in this app run; restart Madeira first", level: .error)
            if inLibrary { library.error = "A session is already running." }
            return
        }
        func fail(_ error: Error) {
            MadeiraDock.cleanup()
            SteamOwnedLibrary.shared.dockEnded()
            if HuntLaunchEnd.on { StikJITHelper.exeWindowAutoMB = 0 }   // (hunt-launch-end) measured for this game only
            MadeiraDockModel.shared.status = error.localizedDescription
            logStore.log("[madeira-dock] not started: \(error.localizedDescription)", level: .error)
            if inLibrary { library.error = error.localizedDescription }
        }
        do {
            try MadeiraDock.validate(game, drive: MadeiraDock.drive)
            try profile?.validate()
            guard SteamSignIn.isSignedIn else { throw DockError.message("Sign in to Steam in Madeira before starting Dock.") }
        } catch { fail(error); return }
        // Only one sign-in of the account may be online: the app's own Steam connection
        // (library, playtime, downloads) logs off and its socket closes before the sign-in
        // is handed to Valve's client, and it stays off until the Dock session has ended
        // (SteamOwnedLibrary.prepareDock / dockEnded, SteamConnectionGate).
        // A second Start meanwhile would fail below and delete the first one's sign-in transfer.
        guard !dockStarting else {
            logStore.log("[madeira-dock] app \(game.id): a start is already getting ready; this one is ignored")
            return
        }
        dockStarting = true
        Task { @MainActor in
            defer { dockStarting = false }
            // Resolve the original config.launch key before closing the native connection.
            // A filtered launch array can start at 1 (or have gaps); its offset is not the key.
            // Without a choice (no configuration to be had, or no entry whose .exe is on disk:
            // a launcher started through a .bat, say) it is key 0, which every Dock start
            // used before; Dock stops at once if Steam names that entry missing.
            // [start-scan] (Left 4 Dead 2, 0.2.96): three starts stopped after the cloud check
            // with no "launch option" line and a frozen start counter. Each step below is now
            // logged with its time, and the exe-window walk (every file of the install folder,
            // on the main thread) runs off the main thread with a file and time limit.
            // Off switch: env.MADEIRA_START_SCAN_BG = 0 (the old main-thread walk, no limits).
            let startScanBG = MadeiraConfig.flag("MADEIRA_START_SCAN_BG")
            var stepClock = Date()
            func stepMS() -> Int { let ms = Int(Date().timeIntervalSince(stepClock) * 1000); stepClock = Date(); return ms }
            if startScanBG { LogStore.shared.log("[start-scan] app=\(game.id) launch configuration: asking") }
            let options = await SteamOwnedLibrary.shared.launchOptions(appID: game.id)
            if startScanBG { LogStore.shared.log("[start-scan] app=\(game.id) launch configuration: \(options.map { "\($0.count) entries" } ?? "none") in \(stepMS()) ms") }
            let installFolder = MadeiraDock.drive.appendingPathComponent(game.library + "/common/" + game.installDir)
            let branch = SteamInstallFiles.betaKey(appID: game.id, steamApps: MadeiraDock.drive.appendingPathComponent(game.library))
            let steamEntry = options.flatMap { SteamDirectStart.choose($0, installFolder: installFolder, branch: branch) }
            if let branch { LogStore.shared.log("[madeira-dock] branch \(branch) launch entry \(steamEntry?.launchIndex.map { String($0) } ?? "none")") }
            var chosen = steamEntry?.launchIndex
            // (dock-eac-entry-2) Halo MCC: ask Valve's client for the game's own no-EAC launch entry (DockStartProgram.eacOfflineEntry).
            // Off: env.MADEIRA_DOCK_EAC_ENTRY = 0.
            if let list = options, DockStartProgram.eacOfflineEntry[game.id] != nil {
                // Only Windows entries outside beta branches may be picked (same filter as SteamDirectStart.choose).
                let entries = list.filter { $0.betaKey.isEmpty && ($0.oslist.isEmpty || $0.oslist.lowercased().contains("windows")) }
                    .map { (index: $0.index, executable: $0.executable) }
                let described = list.map { "\($0.index.map { String($0) } ?? "-"):\($0.executable) args=\($0.arguments.isEmpty ? "-" : $0.arguments) type=\($0.type.isEmpty ? "-" : $0.type)" }
                if let index = DockStartProgram.eacOfflineEntryIndex(game.id, entries: entries) {
                    chosen = index
                    LogStore.shared.log("[dock-eac-entry] app=\(game.id) launch option \(index) (the game without Easy Anti-Cheat, offline only); entries: \(described.joined(separator: " | ")) (env.MADEIRA_DOCK_EAC_ENTRY = 0 turns it off)")
                } else {
                    LogStore.shared.log("[dock-eac-entry] app=\(game.id) no entry used (switch off or no entry names the game exe); entries: \(described.joined(separator: " | "))")
                }
            }
            // (dock-launch-entry-fallback) With no entry that is an .exe on disk (tModLoader: its only
            // non-beta Windows entry is start-tModLoader.bat), the default was entry 0, which can be a
            // beta-branch entry whose program is not installed (Steam: "missing executable ...
            // tModLoader.exe", launch-client-error=28). Take the best Windows entry outside beta
            // branches instead. Off: env.MADEIRA_DOCK_LAUNCH_FALLBACK = 0.
            if chosen == nil, MadeiraConfig.flag("MADEIRA_DOCK_LAUNCH_FALLBACK"),
               let list = options, let alternative = SteamDirectStart.dockFallbackIndex(list) {
                chosen = alternative
                LogStore.shared.log("[dock-launch-fallback] app=\(game.id) no entry was an .exe on disk: launch option \(alternative) (Windows, not a beta branch)")
            }
            if startScanBG {
                var entryText = "none"
                if let entry = steamEntry {
                    var index = "-"
                    if let launchIndex = entry.launchIndex { index = String(launchIndex) }
                    entryText = entry.program + " index=" + index
                }
                LogStore.shared.log("[start-scan] app=\(game.id) entry: \(entryText) in \(stepMS()) ms; exe-window walk starting")
            }
            // madeira-bcd exe-window-mb: measure the game's own fixed-base exe now, so the
            // JIT pool is placed above it (StikJITHelper.allocatePool reads this once).
            let windowNeed: (mb: Int, exe: String)?
            if startScanBG {
                let walk = await Task.detached(priority: .userInitiated) {
                    StikJITHelper.fixedBaseWindowWalk(in: installFolder, limited: true)
                }.value
                windowNeed = walk.need
                // [fixed-base-check] The program Steam starts, the game's largest exe, and the one the window is widened for.
                if inLibrary, let profile {
                    var programs = [StikJITHelper.FixedBaseProgram]()
                    if let started = steamEntry.flatMap({ StikJITHelper.fixedBaseProgram(at: installFolder.appendingPathComponent($0.program)) }) { programs.append(started) }
                    if let main = walk.main, !programs.contains(main) { programs.append(main) }
                    if let need = walk.need, !programs.contains(where: { $0.exe == need.exe }) {
                        programs.append(.init(exe: need.exe, base: 0x140000000, end: 0x140000000 + UInt(need.mb) << 20))
                    }
                    if library.holdForFixedBase(profile, programs: programs, dock: true) { return }
                }
                LogStore.shared.log("[start-scan] app=\(game.id) exe-window walk: \(walk.summary) in \(stepMS()) ms")
            } else {
                windowNeed = StikJITHelper.fixedBaseWindowMB(in: installFolder)
            }
            if let need = windowNeed {
                StikJITHelper.exeWindowAutoMB = need.mb
                LogStore.shared.log("[exe-window] \(need.exe) is a fixed-base image ending \(need.mb)MB above 0x140000000: "
                    + "the executable window is widened to \(need.mb)MB for this session (exe-window-mb in the game's file overrides)")
            } else {
                StikJITHelper.exeWindowAutoMB = 0
            }
            // [stale-start] Black Ops III (311210) writes blackops3.start into its folder at start
            // and deletes it on a clean exit. Left over from a run that was force-closed or
            // crashed, it makes the next start ask "start in Safe Mode?" (proven on 0.2.83:
            // the lookup found it, "ret 0", and the box followed), and that box cannot be
            // answered by touch yet. No game is running here (checked above), so a marker
            // that exists now is stale. Off switch: env.MADEIRA_STALE_START_CLEAR = 0 in madeira.cfg.
            if game.id == 311210, MadeiraConfig.flag("MADEIRA_STALE_START_CLEAR") {
                let marker = installFolder.appendingPathComponent("blackops3.start")
                if FileManager.default.fileExists(atPath: marker.path) {
                    do {
                        try FileManager.default.removeItem(at: marker)
                        LogStore.shared.log("[stale-start] removed blackops3.start left by the last run (it was not closed cleanly), so the game does not ask about Safe Mode")
                    } catch {
                        LogStore.shared.log("[stale-start] could not remove blackops3.start: \(error.localizedDescription)", level: .error)
                    }
                }
            }
            // [l4d2-workshop-sync] Left 4 Dead 2 (550): Steam downloads new Workshop add-ons to
            // <library>/workshop/content/550/<id>/*.vpk, but the game only lists vpks in
            // left4dead2/addons/workshop/<id>.vpk, and the game's own copy step writes 0 bytes here
            // (0.2.100 iPad: 0-byte ugc\download\*.vpk.download.z; a hand-copied vpk showed up ticked in
            // Add-ons). Copy each missing vpk across before the game starts. Skips a file that already
            // has the source's size. Off switch: env.MADEIRA_L4D2_WORKSHOP_SYNC = 0 in madeira.cfg.
            if game.id == 550, MadeiraConfig.flag("MADEIRA_L4D2_WORKSHOP_SYNC") {
                let content = MadeiraDock.drive.appendingPathComponent(game.library + "/workshop/content/550")
                let target = installFolder.appendingPathComponent("left4dead2/addons/workshop")
                // Off the main actor: a vpk can be 200 MB. Each file is copied to a .madeira-tmp name and
                // then moved, so a killed copy never leaves a truncated .vpk that counts as present.
                let result = await Task.detached(priority: .userInitiated) { () -> (copied: Int, present: Int, failed: Int, errors: [String]) in
                    let fm = FileManager.default
                    var copied = 0, present = 0, failed = 0
                    var errors: [String] = []
                    func size(_ url: URL) -> Int64? {
                        ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
                    }
                    guard let ids = try? fm.contentsOfDirectory(atPath: content.path) else { return (0, 0, 0, []) }
                    try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                    for id in ids where !id.isEmpty && id.allSatisfy({ $0.isASCII && $0.isNumber }) {
                        let folder = content.appendingPathComponent(id)
                        guard let files = try? fm.contentsOfDirectory(atPath: folder.path) else { continue }
                        // One vpk per item is the normal case; with several, number the extras.
                        for (i, name) in files.filter({ $0.lowercased().hasSuffix(".vpk") }).sorted().enumerated() {
                            let source = folder.appendingPathComponent(name)
                            let dest = target.appendingPathComponent(i == 0 ? "\(id).vpk" : "\(id)_\(i).vpk")
                            let tmp = target.appendingPathComponent(dest.lastPathComponent + ".madeira-tmp")
                            // Present = same size as the source; a 0-byte or older/smaller copy is replaced.
                            if let have = size(dest), have > 0, have == size(source) { present += 1; continue }
                            do {
                                try? fm.removeItem(at: tmp)
                                try fm.copyItem(at: source, to: tmp)
                                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                                try fm.moveItem(at: tmp, to: dest)
                                copied += 1
                            } catch {
                                failed += 1
                                try? fm.removeItem(at: tmp)
                                errors.append("could not copy \(id)/\(name): \(error.localizedDescription)")
                            }
                        }
                    }
                    return (copied, present, failed, errors)
                }.value
                for message in result.errors { LogStore.shared.log("[l4d2-workshop-sync] \(message)", level: .error) }
                LogStore.shared.log("[l4d2-workshop-sync] workshop content folder \(content.path): copied \(result.copied), already present \(result.present), failed \(result.failed)")
            }
            let launchOption = chosen ?? 0
            LogStore.shared.log("[madeira-dock] launch option \(launchOption)\(chosen == nil ? " (none chosen: the default)" : "")")
            await SteamOwnedLibrary.shared.prepareDock()
            do {
                // The launch state may have changed while the connection closed.
                guard StikJITHelper.ready, wine_process_is_running() == 0, wineserver_is_running() == 0,
                      !inLibrary || library.current == nil else {
                    throw DockError.message("The launch state changed. Enable JIT and try again.")
                }
                guard let signIn = SteamSignIn.credentialsForDock() else {
                    throw DockError.message("Sign in to Steam in Madeira before starting Dock.")
                }
                try MadeiraDock.writeHandoff(account: signIn.accountName, token: signIn.refreshToken, appID: game.id)
            } catch { fail(error); return }
            // unity-dock-allocator: -systemallocator for a Unity game that needs it (env.MADEIRA_UNITY_SYSTEM_ALLOCATOR).
            let unityArguments = LibraryEntry.dockArguments(LaunchArgumentText.plain(profile?.arguments ?? ""), folder: installFolder,
                                                            program: DockStartProgram.chosen(game.id) ?? steamEntry?.program,
                                                            own: profile?.ownLine(LibraryEntry.unityAllocatorKey))
            if let note = unityArguments.note {
                LogStore.shared.log("[unity-system-allocator] \(note) (off: env.MADEIRA_UNITY_SYSTEM_ALLOCATOR = 0)")
            }
            MadeiraDock.configure(game, launchOption: launchOption, arguments: unityArguments.text)
            // "Steam starts" (DockStartProgram): the chosen program takes the place of the
            // one Steam's launch entry names, or the kept launcher goes back. No session runs.
            let picked = DockStartProgram.chosen(game.id)
            let program = DockStartProgram.usable(picked, launcher: steamEntry?.program ?? "",
                                                  keepLauncher: MadeiraConfig.flag("MADEIRA_DOCK_KEEP_LAUNCHER"))
            if let picked, program == nil {
                logStore.log("[dock-start-program] app=\(game.id) program=\(picked) not used: the game needs its own launcher "
                             + "(off: env.MADEIRA_DOCK_KEEP_LAUNCHER = 0)")
            }
            if let launcher = steamEntry?.program {
                let outcome = DockStartProgram.apply(launcher: launcher, program: program, folder: installFolder,
                                                   dllLinks: MadeiraConfig.flag("MADEIRA_DOCK_START_DLL_LINKS"),
                                                   unityData: MadeiraConfig.flag("MADEIRA_DOCK_START_UNITY_DATA"))
                if case .failed(let why) = outcome {
                    logStore.log("[dock-start-program] app=\(game.id) launcher=\(launcher) program=\(program ?? "steam") failed: \(why)", level: .error)
                } else if outcome != .unchanged || program != nil {
                    logStore.log("[dock-start-program] app=\(game.id) launcher=\(launcher) program=\(program ?? "steam") \(outcome)")
                }
            } else if program != nil {
                logStore.log("[dock-start-program] app=\(game.id) program=\(program ?? "") not used: Steam's launch entry is not known", level: .error)
            }
            // The game's one-time installs (its Steam install script) run first, in the same
            // session. No session runs yet, so the registry files can be read and written.
            // madeira-bcd: they run in a session of their own (DockInstallers.installsOnly), and
            // a Reset takes out what they installed; the other games share those installs.
            RockstarPipeTimeout.write(prefix: MadeiraDock.prefix, gameConfig: profile.map { GameProfile(windowsPath: $0.windowsPath).text } ?? "",
                                      label: "app=\(game.id)")
            UnrealIniSeed.write(prefix: MadeiraDock.prefix, gameConfig: profile.map { GameProfile(windowsPath: $0.windowsPath).text } ?? "",
                                label: "app=\(game.id)", game: "steam:\(game.id)")
            DockInstallers.prepare(game, drive: MadeiraDock.drive, prefix: MadeiraDock.prefix,
                                   others: MadeiraDock.games(drive: MadeiraDock.drive))
            // The game's own registry seeds (env.MADEIRA_REG_SEED), still with no session running.
            let seedEntry: String = profile?.gameConfigText ?? ""
            let seedFile: String = profile.map { GameProfile(windowsPath: $0.windowsPath).text } ?? ""
            RegistrySeed.apply(configText: seedEntry + "\n" + seedFile, prefix: MadeiraDock.prefix, app: game.id)
            // (dx-natives-from-game) Microsoft's d3dx DLLs out of the game's own DirectX folder; nothing unless its config names one.
            DXNativesFromGame.prepare(game: MadeiraDock.drive.appendingPathComponent(game.library + "/common/" + game.installDir, isDirectory: true),
                                      gameConfig: seedFile, label: "app=\(game.id)")
            // madeira-game-cfg-seed: values in the game's own .cfg file; nothing unless the game's config sets env.MADEIRA_GAME_CFG_SEED.
            GameCfgSeed.write(folder: MadeiraDock.drive.appendingPathComponent(game.library + "/common/" + game.installDir, isDirectory: true),
                              user: SteamCloudPaths.userFolder(drive: MadeiraDock.prefix.appendingPathComponent("drive_c", isDirectory: true))?.url,
                              gameConfig: seedFile, label: "app=\(game.id)")
            if DockInstallers.installsOnly {
                // No host runs in this session: nothing will take the sign-in transfer.
                MadeiraDock.cleanup()
                logStore.log("[madeira-dock] app \(game.id): this session runs only the one-time installs; the host starts after a restart")
                // The launch leaves out the game's address-space holds (DockInstallers.applyInstallSessionConfig).
                setenv("MADEIRA_DOCK_INSTALLS_SESSION", "1", 1)
            } else {
                unsetenv("MADEIRA_DOCK_INSTALLS_SESSION")
            }
            // ml2020: a launcher's own automatic-start service needs a service manager in the
            // game session, which the host starts when asked (DockGameSession: the game's
            // MADEIRA_DOCK_GAME_SCM, else the prefix's system.reg decides). Decided here, before
            // the session, because such a session must also leave madsync (below).
            let scm = DockGameSession.decide(prefix: MadeiraDock.prefix,
                                             gameConfig: profile.map { GameProfile(windowsPath: $0.windowsPath).text },
                                             thirdPartyInstalls: DockInstallers.thirdPartyInstalls)
            setenv("MADEIRA_DOCK_GAME_SCM", scm.exported, 1)
            logStore.log(scm.logLine)
            let scmServerSync = DockGameSession.serverSyncOff(scm, madsyncConfigured: DockInstallers.madsyncConfigured)
            // ml2020: a 32-bit program behind a 64-bit launcher chain needs its 4 GB guest window
            // late in the session, when the launcher's browser helper has taken most of the map
            // (two device runs found no slot). ntdll holds one placeholder at session start.
            // env.MADEIRA_WOW_HOLD_WINDOWS in madeira.cfg or the game's file, exported after this, wins.
            let gameFolder = MadeiraDock.drive.appendingPathComponent(game.library + "/common/" + game.installDir, isDirectory: true)
            if DockGameSession.has32BitProgram(in: gameFolder, machine: DockInstallers.machine) {
                setenv("MADEIRA_WOW_HOLD_WINDOWS", "1", 1)
                logStore.log("[dock-wow] the game's folder holds a 32-bit program: one guest-window placeholder is held from session start (MADEIRA_WOW_HOLD_WINDOWS=1)")
                // The held window goes only to the game's own 32-bit programs: Valve's 32-bit client service,
                // demand-started seconds into the session once a CEG game installed it, took it and the game
                // found no slot (2026-11-02). A program from elsewhere still gets any other free slot.
                if MadeiraConfig.flag("MADEIRA_WOW_HOLD_FOR_GAME") {   // 0: any 32-bit program may take the held window, as before 2026-11-02
                    setenv("MADEIRA_WOW_HOLD_FOR", game.windowsInstallPath + "\\", 1)
                } else {
                    unsetenv("MADEIRA_WOW_HOLD_FOR")
                }
            } else {
                unsetenv("MADEIRA_WOW_HOLD_WINDOWS")
                unsetenv("MADEIRA_WOW_HOLD_FOR")
            }
            // A 64-bit title beside its 32-bit helpers: its memory takes donor RAM first even while
            // a 32-bit program is in the session (virtual_ios.c ios_swap_x64_policy, swap-x64 unset).
            // env.MADEIRA_DOCK_X64_TITLE = 0 leaves the swap file first, as before 2026-10-28.
            if MadeiraConfig.flag("MADEIRA_DOCK_X64_TITLE"),   // 0: a 32-bit helper in the game's folder keeps the 64-bit title's memory on the swap file first
               DockGameSession.largestProgramMachine(in: gameFolder, machine: DockInstallers.machine) == 0x8664 {
                setenv("MADEIRA_SWAP_X64_TITLE", "1", 1)
                logStore.log("[dock-wow] the game's largest program is 64-bit: its memory takes donor RAM first, then the swap file (MADEIRA_SWAP_X64_TITLE=1; env.MADEIRA_DOCK_X64_TITLE = 0 keeps the file first)")
            } else {
                unsetenv("MADEIRA_SWAP_X64_TITLE")
            }
            // Only a start that runs installers, or one that starts the service manager, turns
            // madsync off, for its own session (build/madsync/madsync.c reads
            // MADEIRA_MADSYNC_SESSION once, when the server starts).
            if DockInstallers.serverSync || scmServerSync {
                setenv("MADEIRA_MADSYNC_SESSION", "0", 1)
                logStore.log(DockInstallers.serverSync
                    ? "[dock-installers] this session runs one-time installs: madsync off for this session only (MADEIRA_MADSYNC_SESSION=0)"
                    : "[dock-game-scm] this session starts the service manager: madsync off for this session only (MADEIRA_MADSYNC_SESSION=0; env.MADEIRA_DOCK_GAME_SCM_SERVER_SYNC = 0 keeps madsync)")
                // A game session that gives madsync up for the service manager runs fastsync, which
                // leaves every object's state with the server, instead of Wine's standard sync: a
                // job-system game otherwise sent ~33,000 waits and wakes a second to the server
                // (device log 2026-10-28). A game's own fastsync switch, when set, is kept.
                if scmServerSync, !DockInstallers.serverSync, getenv("MADEIRA_FASTSYNC") == nil,
                   MadeiraConfig.flag("MADEIRA_DOCK_GAME_SCM_FASTSYNC") {   // 0: such a session runs Wine's standard sync, as before 2026-10-28
                    setenv("MADEIRA_FASTSYNC", "auto", 1)
                    logStore.log("[dock-game-scm] fastsync for this session in madsync's place (MADEIRA_FASTSYNC=auto; env.MADEIRA_DOCK_GAME_SCM_FASTSYNC = 0 keeps Wine's standard sync)")
                }
            } else {
                unsetenv("MADEIRA_MADSYNC_SESSION")
            }
            // A game whose install script runs a shared launcher's installer (Ubisoft Connect) runs that
            // launcher in its session, so it gets the launcher's lines (DockInstallers.sharedLauncherInstallers);
            // a start without one clears them. madeira.cfg's and the game's own lines are exported later and win.
            for name in DockInstallers.sharedLauncherSessionNames where DockInstallers.launcherSessionEnv[name] == nil { unsetenv(name) }
            for (name, value) in DockInstallers.launcherSessionEnv.sorted(by: { $0.key < $1.key }) {
                setenv(name, value, 1)
                logStore.log("[dock-installers] the game's install script runs a shared launcher: \(name)=\(value) for this session")
            }
            // A Dock session starts 64-bit (explorer, then the host), but the programs it starts
            // later are often 32-bit: one-time installers and the 32-bit games Valve's client
            // launches. win32u decides once, when the session's first program initialises it,
            // whether the GDI handle table is a section that every 32-bit program can map inside
            // its own guest window (wine dlls/win32u/gdiobj.c, gdi_shared_use_section). Left to
            // that default, a Dock session's table is private host memory, and 32-bit gdi32
            // truncates its address and faults on its first GDI handle. The regular launch path
            // is unchanged; env.MADEIRA_GDI_SHARED_SECTION = 0 in madeira.cfg, exported after
            // this, keeps the default for Dock sessions too.
            setenv("MADEIRA_GDI_SHARED_SECTION", "1", 1)
            // [bepinex-auto] This session's program is explorer.exe; Valve's client starts the game later from
            // its own folder. The bridge looks in these folders (the one holding Steam's launch program, which
            // a chosen "Steam starts" program takes the place of, then the install folder) for a BepInEx install
            // and adds winhttp=n,b to WINEDLLOVERRIDES for this session; it clears the variable when it has read
            // it (and runWineFullSequence clears it when the session cannot start).
            // env.MADEIRA_BEPINEX_AUTO = 0 leaves it out: in madeira.cfg, or in the game's file for a library start.
            if DockInstallers.installsOnly {
                unsetenv("MADEIRA_BEPINEX_DIRS")
            } else {
                var bepinexDirs = [gameFolder.path]
                if let launchProgram = steamEntry?.program {
                    let parts = launchProgram.replacingOccurrences(of: "\\", with: "/").split(separator: "/").dropLast()
                    if !parts.isEmpty {
                        bepinexDirs.insert(gameFolder.appendingPathComponent(parts.joined(separator: "/"), isDirectory: true).path, at: 0)
                    }
                }
                setenv("MADEIRA_BEPINEX_DIRS", bepinexDirs.joined(separator: "\n"), 1)
            }
            // ml1185: without desktop-size or a game's Resolution, this screen's shape
            // (ml1172's default: 1408x648 on a 19.5:9 iPhone, 1152x800 on an 11-inch
            // iPad), as every library entry defaults to; a fixed 1280x720 left bars
            // above and below on an iPad.
            var (width, height) = ResolutionChoices.defaultSize()
            if let txt = MadeiraConfig.get("desktop-size") {
                let p = txt.lowercased().split(separator: "x").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if p.count == 2, p[0] >= 640, p[1] >= 360, p[0] <= 3840, p[1] <= 2160 { width = p[0]; height = p[1] }
            }
            // A Steam game's own Resolution (validated above) sizes its Dock desktop.
            if let size = profile.map({ $0.launchResolution })?.split(separator: "x").compactMap({ Int($0) }), size.count == 2 {
                width = size[0]; height = size[1]
            }
            setenv("MADEIRA_EXE", "explorer.exe", 1)
            setenv("MADEIRA_ARGS", MadeiraDock.launchArguments(width: width, height: height, installers: DockInstallers.script,
                                                               host: !DockInstallers.installsOnly), 1)
            setenv("MADEIRA_DESKTOP", "1", 1)
            setenv("MADEIRA_SCREEN_W", String(width), 1)
            setenv("MADEIRA_SCREEN_H", String(height), 1)
            // The compositor and touch mapping read the published size
            // (winios_screen_size), which a program's display-mode change moves;
            // start this session from its own desktop size, not a previous one.
            winios_display_mode_changed(Int32(width), Int32(height))
            MadeiraDock.requestLaunch(compactPool: compactPool)
            if !DockInstallers.installsOnly {
                logStore.log("[madeira-dock] starting the host for app \(game.id); Valve's client authenticates and authorizes the launch")
            }
            MadeiraDockModel.shared.watchReport()
            if inLibrary {
                if let profile { library.begin(profile, dock: game) }
                else { library.begin(.dockSession(title: game.name, width: width, height: height), remember: false, dock: game) }
            }
            runWineFullSequence(profile: profile)
        }
    }
    #else
    private func startDock(_ game: DockGame, profile: LibraryEntry? = nil) {
        let inLibrary = library.enabled
        guard cloudClear(game.id, name: game.name, retry: { startDock(game, profile: asStoredForDock(profile)) }) else { return }
        // A second Start meanwhile would fail below and delete the first one's sign-in transfer.
        guard !dockStarting else {
            logStore.log("[madeira-dock] app \(game.id): a start is already getting ready; this one is ignored")
            return
        }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, !inLibrary || library.current == nil else {
            logStore.log("[madeira-dock] a session is already running", level: .error)
            if inLibrary { library.error = "A session is already running." }
            return
        }
        func fail(_ error: Error) {
            MadeiraDock.cleanup()
            SteamOwnedLibrary.shared.dockEnded()
            MadeiraDockModel.shared.status = error.localizedDescription
            logStore.log("[madeira-dock] not started: \(error.localizedDescription)", level: .error)
            if inLibrary { library.error = error.localizedDescription }
        }
        do {
            try MadeiraDock.validate(game, drive: MadeiraDock.drive)
            try profile?.validate()
            guard SteamSignIn.isSignedIn else { throw DockError.message("Sign in to Steam in Madeira before starting Dock.") }
        } catch { fail(error); return }
        // Only one sign-in of the account may be online: the app's own Steam connection
        // (library, playtime, downloads) logs off and its socket closes before the sign-in
        // is handed to Valve's client, and it stays off until the Dock session has ended
        // (SteamOwnedLibrary.prepareDock / dockEnded, SteamConnectionGate).
        dockStarting = true
        Task { @MainActor in
            defer { dockStarting = false }
            // Resolve the original config.launch key before closing the native connection.
            // A filtered launch array can start at 1 (or have gaps); its offset is not the key.
            // Without a choice (no configuration to be had, or no entry whose .exe is on disk:
            // a launcher started through a .bat, say) it is key 0, which every Dock start
            // used before; Dock stops at once if Steam names that entry missing.
            let options = await SteamOwnedLibrary.shared.launchOptions(appID: game.id)
            let installFolder = MadeiraDock.drive.appendingPathComponent(game.library + "/common/" + game.installDir)
            let branch = SteamInstallFiles.betaKey(appID: game.id, steamApps: MadeiraDock.drive.appendingPathComponent(game.library))
            let steamEntry = options.flatMap { SteamDirectStart.choose($0, installFolder: installFolder, branch: branch) }
            if let branch { LogStore.shared.log("[madeira-dock] branch \(branch) launch entry \(steamEntry?.launchIndex.map { String($0) } ?? "none")") }
            var chosen = steamEntry?.launchIndex
            // (dock-eac-entry-2) Halo MCC: ask Valve's client for the game's own no-EAC launch entry (DockStartProgram.eacOfflineEntry).
            // Off: env.MADEIRA_DOCK_EAC_ENTRY = 0.
            if let list = options, DockStartProgram.eacOfflineEntry[game.id] != nil {
                // Only Windows entries outside beta branches may be picked (same filter as SteamDirectStart.choose).
                let entries = list.filter { $0.betaKey.isEmpty && ($0.oslist.isEmpty || $0.oslist.lowercased().contains("windows")) }
                    .map { (index: $0.index, executable: $0.executable) }
                let described = list.map { "\($0.index.map { String($0) } ?? "-"):\($0.executable) args=\($0.arguments.isEmpty ? "-" : $0.arguments) type=\($0.type.isEmpty ? "-" : $0.type)" }
                if let index = DockStartProgram.eacOfflineEntryIndex(game.id, entries: entries) {
                    chosen = index
                    LogStore.shared.log("[dock-eac-entry] app=\(game.id) launch option \(index) (the game without Easy Anti-Cheat, offline only); entries: \(described.joined(separator: " | ")) (env.MADEIRA_DOCK_EAC_ENTRY = 0 turns it off)")
                } else {
                    LogStore.shared.log("[dock-eac-entry] app=\(game.id) no entry used (switch off or no entry names the game exe); entries: \(described.joined(separator: " | "))")
                }
            }
            // (dock-launch-entry-fallback) With no entry that is an .exe on disk (tModLoader: its only
            // non-beta Windows entry is start-tModLoader.bat), the default was entry 0, which can be a
            // beta-branch entry whose program is not installed (Steam: "missing executable ...
            // tModLoader.exe", launch-client-error=28). Take the best Windows entry outside beta
            // branches instead. Off: env.MADEIRA_DOCK_LAUNCH_FALLBACK = 0.
            if chosen == nil, MadeiraConfig.flag("MADEIRA_DOCK_LAUNCH_FALLBACK"),
               let list = options, let alternative = SteamDirectStart.dockFallbackIndex(list) {
                chosen = alternative
                LogStore.shared.log("[dock-launch-fallback] app=\(game.id) no entry was an .exe on disk: launch option \(alternative) (Windows, not a beta branch)")
            }
            let launchOption = chosen ?? 0
            LogStore.shared.log("[madeira-dock] launch option \(launchOption)\(chosen == nil ? " (none chosen: the default)" : "")")
            await SteamOwnedLibrary.shared.prepareDock()
            do {
                // The launch state may have changed while the connection closed.
                guard wine_process_is_running() == 0, wineserver_is_running() == 0,
                      !inLibrary || library.current == nil else {
                    throw DockError.message("The launch state changed. Try again.")
                }
                guard let signIn = SteamSignIn.credentialsForDock() else {
                    throw DockError.message("Sign in to Steam in Madeira before starting Dock.")
                }
                try MadeiraDock.writeHandoff(account: signIn.accountName, token: signIn.refreshToken, appID: game.id)
            } catch { fail(error); return }
            // unity-dock-allocator: -systemallocator for a Unity game that needs it (env.MADEIRA_UNITY_SYSTEM_ALLOCATOR).
            let unityArguments = LibraryEntry.dockArguments(LaunchArgumentText.plain(profile?.arguments ?? ""), folder: installFolder,
                                                            program: DockStartProgram.chosen(game.id) ?? steamEntry?.program,
                                                            own: profile?.ownLine(LibraryEntry.unityAllocatorKey))
            if let note = unityArguments.note {
                LogStore.shared.log("[unity-system-allocator] \(note) (off: env.MADEIRA_UNITY_SYSTEM_ALLOCATOR = 0)")
            }
            MadeiraDock.configure(game, launchOption: launchOption, arguments: unityArguments.text)
            // "Steam starts" (DockStartProgram): the chosen program takes the place of the
            // one Steam's launch entry names, or the kept launcher goes back. No session runs.
            let picked = DockStartProgram.chosen(game.id)
            let program = DockStartProgram.usable(picked, launcher: steamEntry?.program ?? "",
                                                  keepLauncher: MadeiraConfig.flag("MADEIRA_DOCK_KEEP_LAUNCHER"))
            if let picked, program == nil {
                logStore.log("[dock-start-program] app=\(game.id) program=\(picked) not used: the game needs its own launcher "
                             + "(off: env.MADEIRA_DOCK_KEEP_LAUNCHER = 0)")
            }
            if let launcher = steamEntry?.program {
                let outcome = DockStartProgram.apply(launcher: launcher, program: program, folder: installFolder,
                                                   dllLinks: MadeiraConfig.flag("MADEIRA_DOCK_START_DLL_LINKS"),
                                                   unityData: MadeiraConfig.flag("MADEIRA_DOCK_START_UNITY_DATA"))
                if case .failed(let why) = outcome {
                    logStore.log("[dock-start-program] app=\(game.id) launcher=\(launcher) program=\(program ?? "steam") failed: \(why)", level: .error)
                } else if outcome != .unchanged || program != nil {
                    logStore.log("[dock-start-program] app=\(game.id) launcher=\(launcher) program=\(program ?? "steam") \(outcome)")
                }
            } else if program != nil {
                logStore.log("[dock-start-program] app=\(game.id) program=\(program ?? "") not used: Steam's launch entry is not known", level: .error)
            }
            // The game's one-time installs (its Steam install script) run first, in the same
            // session. No session runs yet, so the registry files can be read and written.
            // madeira-bcd: they run in a session of their own (DockInstallers.installsOnly), and
            // a Reset takes out what they installed; the other games share those installs.
            DockInstallers.prepare(game, drive: MadeiraDock.drive, prefix: MadeiraDock.prefix,
                                   others: MadeiraDock.games(drive: MadeiraDock.drive))
            if DockInstallers.installsOnly {
                // No host runs in this session: nothing will take the sign-in transfer.
                MadeiraDock.cleanup()
                logStore.log("[madeira-dock] app \(game.id): this session runs only the one-time installs; the next start runs the host")
                // The launch leaves out the game's address-space holds (DockInstallers.applyInstallSessionConfig).
                setenv("MADEIRA_DOCK_INSTALLS_SESSION", "1", 1)
            } else {
                unsetenv("MADEIRA_DOCK_INSTALLS_SESSION")
            }
            // ml2020: a launcher's own automatic-start service needs a service manager in the
            // game session, which the host starts when asked (DockGameSession: the game's
            // MADEIRA_DOCK_GAME_SCM, else the prefix's system.reg decides). Decided here, before
            // the session, because such a session must also leave madsync (below).
            let scm = DockGameSession.decide(prefix: MadeiraDock.prefix,
                                             gameConfig: profile.map { GameProfile(windowsPath: $0.windowsPath).text },
                                             thirdPartyInstalls: DockInstallers.thirdPartyInstalls)
            setenv("MADEIRA_DOCK_GAME_SCM", scm.exported, 1)
            logStore.log(scm.logLine)
            // What this game's own lines have written before it starts, with no session running yet.
            UnrealIniSeed.write(prefix: MadeiraDock.prefix, gameConfig: profile.map { GameProfile(windowsPath: $0.windowsPath).text } ?? "",
                                label: "app=\(game.id)", game: "steam:\(game.id)")
            // The game's own registry seeds (env.MADEIRA_REG_SEED), still with no session running.
            let seedEntry: String = profile?.gameConfigText ?? ""
            let seedFile: String = profile.map { GameProfile(windowsPath: $0.windowsPath).text } ?? ""
            RegistrySeed.apply(configText: seedEntry + "\n" + seedFile, prefix: MadeiraDock.prefix, app: game.id)
            // (dx-natives-from-game) Microsoft's d3dx DLLs out of the game's own DirectX folder; nothing unless its config names one.
            DXNativesFromGame.prepare(game: MadeiraDock.drive.appendingPathComponent(game.library + "/common/" + game.installDir, isDirectory: true),
                                      gameConfig: seedFile, label: "app=\(game.id)")
            // madeira-game-cfg-seed: values in the game's own .cfg file; nothing unless the game's config sets env.MADEIRA_GAME_CFG_SEED.
            GameCfgSeed.write(folder: MadeiraDock.drive.appendingPathComponent(game.library + "/common/" + game.installDir, isDirectory: true),
                              user: SteamCloudPaths.userFolder(drive: MadeiraDock.prefix.appendingPathComponent("drive_c", isDirectory: true))?.url,
                              gameConfig: seedFile, label: "app=\(game.id)")

            // ml1185: without desktop-size or a game's Resolution, this screen's shape
            // (ml1172's default: 1408x648 on a 19.5:9 iPhone, 1152x800 on an 11-inch
            // iPad), as every library entry defaults to; a fixed 1280x720 left bars
            // above and below on an iPad.
            var (width, height) = ResolutionChoices.defaultSize()
            if let txt = MadeiraConfig.get("desktop-size") {
                let p = txt.lowercased().split(separator: "x").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if p.count == 2, p[0] >= 640, p[1] >= 360, p[0] <= 3840, p[1] <= 2160 { width = p[0]; height = p[1] }
            }
            // A Steam game's own Resolution (validated above) sizes its Dock desktop.
            if let size = profile?.resolution.split(separator: "x").compactMap({ Int($0) }), size.count == 2 {
                width = size[0]; height = size[1]
            }
            setenv("MADEIRA_EXE", "explorer.exe", 1)
            setenv("MADEIRA_ARGS", MadeiraDock.launchArguments(width: width, height: height, installers: DockInstallers.script,
                                                               host: !DockInstallers.installsOnly), 1)
            setenv("MADEIRA_DESKTOP", "1", 1)
            setenv("MADEIRA_SCREEN_W", String(width), 1)
            setenv("MADEIRA_SCREEN_H", String(height), 1)
            // The compositor and touch mapping read the published size
            // (winios_screen_size), which a program's display-mode change moves;
            // start this session from its own desktop size, not a previous one.
            winios_display_mode_changed(Int32(width), Int32(height))
            MadeiraDock.requestLaunch()
            if !DockInstallers.installsOnly {
                logStore.log("[madeira-dock] starting the host for app \(game.id); Valve's client authenticates and authorizes the launch")
            }
            MadeiraDockModel.shared.watchReport()
            if inLibrary {
                if let profile { library.begin(profile, dock: game) }
                else { library.begin(.dockSession(title: game.name, width: width, height: height), remember: false, dock: game) }
            }
            runWineFullSequence(profile: profile)
        }
    }
    #endif

    #if !MADEIRA_WEB_ENGINE
    /// (linux-steam-start) A Steam game under Wine Linux, only for ObeliskLinuxSteam.games. The program is Steam's own
    /// default launch entry (the one that starts Easy Anti-Cheat), as on Wine iOS. As for Madeira Dock, the app's own
    /// Steam connection closes first and the player's sign-in goes to Valve's client for this start only.
    private func startWineLinuxSteamEntry(_ entry: LibraryEntry) {
        guard let appID = entry.steamAppID, let added = ObeliskLinuxSteam.games[appID] else { return }
        guard let installed = MadeiraDock.games(drive: MadeiraDock.drive).first(where: { $0.id == appID }), installed.installed else {
            library.error = "Steam no longer lists this game as installed. Refresh the library and try again."; return
        }
        guard SteamSignIn.isSignedIn else { library.error = "Sign in to Steam in Madeira before starting this game."; return }
        let folder = MadeiraDock.drive.appendingPathComponent(installed.library + "/common/" + installed.installDir, isDirectory: true)
        Task { @MainActor in
            guard let options = await SteamOwnedLibrary.shared.launchOptions(appID: appID),
                  let choice = SteamDirectStart.choose(options, installFolder: folder) else {
                library.error = "Steam's launch settings for \(entry.title) could not be read. Check the connection and try again."; return
            }
            let size = entry.resolution.split(separator: "x").compactMap { Int($0) }
            var arguments = Self.splitLinuxArguments(choice.arguments + " " + LaunchArgumentText.plain(entry.arguments))
            for argument in added where !arguments.contains(argument) { arguments.append(argument) }
            var game = ObeliskLinuxGame(
                key: "steam-\(appID)", title: entry.title, folder: folder, program: choice.program, arguments: arguments,
                width: size.count == 2 ? size[0] : 1280, height: size.count == 2 ? size[1] : 720, arenaMB: 768)
            game.steam = ObeliskLinuxSteam(appID: appID, workingFolder: choice.folder, envelope: Data())
            if let problem = ObeliskLinuxSession.missing(for: game) { library.error = problem; return }
            await SteamOwnedLibrary.shared.prepareDock()
            do {
                guard let signIn = SteamSignIn.credentialsForDock() else {
                    throw DockError.message("Sign in to Steam in Madeira before starting this game.")
                }
                game.steam?.envelope = try MadeiraDock.envelope(account: signIn.accountName, token: signIn.refreshToken,
                                                               steamID: MadeiraDock.subject(signIn.refreshToken), appID: appID)
            } catch {
                SteamOwnedLibrary.shared.dockEnded()
                library.error = error.localizedDescription; return
            }
            logStore.log("[linux-steam] play app=\(appID) entry=\(choice.launchIndex.map { String($0) } ?? "-") program=\(choice.program) added=\(added.joined(separator: " ")); off: env.MADEIRA_LINUX_STEAM = 0")
            ObeliskLinuxSession.shared.startGame(game, entry: entry)
            game.steam = nil
            if !ObeliskLinuxSession.shared.running {
                SteamOwnedLibrary.shared.dockEnded()
                library.error = ObeliskLinuxSession.shared.status
            }
        }
    }
    #endif

    /// ml589: locate an installed Steam inside the prefix and (re)generate
    /// C:\steam-launch.bat to match. Returns false, having logged the reason,
    /// when there is nothing runnable.
    ///
    /// Generating the batch here fixes a gap that only showed on FRESH prefixes:
    /// steam-launch.bat was never part of prefix-template.tar.gz, it had only
    /// ever been hand-pushed to the dev device, so a new install ran
    /// `cmd /c C:\steam-launch.bat` against a file that did not exist.
    ///
    /// The generated batch launches steam.exe DIRECTLY rather than through
    /// start.exe. That wrapper's teardown is what killed services.exe's RPC
    /// listener in every broken run (ml579/580/584/585) and took the Start menu
    /// with it; launching directly also keeps cmd+conhost alive for the session.
    private func prepareSteamLaunch() -> Bool {
        let fm = FileManager.default
        let prefix = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("wine").path

        // (windows dir, unix dir) — Steam installs to Program Files (x86) by
        // default, but honour a 64-bit-tree install too.
        let candidates = [
            ("C:\\Program Files (x86)\\Steam", "\(prefix)/drive_c/Program Files (x86)/Steam"),
            ("C:\\Program Files\\Steam",       "\(prefix)/drive_c/Program Files/Steam"),
        ]

        guard let (winDir, _) = candidates.first(where: {
            fm.fileExists(atPath: "\($0.1)/steam.exe")
        }) else {
            logStore.log("Steam is not installed in this prefix.", level: .error)
            logStore.log("  Searched: Program Files (x86)\\Steam and Program Files\\Steam", level: .info)
            #if !MADEIRA_WEB_ENGINE
            logStore.log("  Valve's SteamSetup.exe cannot be used to install it here: the", level: .info)
            logStore.log("  installer AND the Steam.exe it lays down are 32-bit x86, and this", level: .info)
            logStore.log("  build runs x86-64 only (ARM64EC + FEX, no 32-bit emulator).", level: .info)
            logStore.log("  Copy an existing 64-bit Steam folder into the prefix instead.", level: .info)
            #endif
            return false
        }

        // (steam-pin-client) A desktop start of steam.exe lets Valve's bootstrapper move the client
        // Madeira Dock loads to a newer build, which Dock then refuses (code 30, "does not support
        // this Steam client build"; 49 kept reports Nov 22-27, client built Nov 13 2026). While the
        // folder's steamclient64.dll is the exact pinned build, the bootstrapper is told to leave
        // it alone. env.MADEIRA_STEAM_PIN_CLIENT = 0 starts steam.exe as before.
        let steamUnix = candidates.first(where: { $0.0 == winDir })!.1
        let pinClient = MadeiraConfig.flag("MADEIRA_STEAM_PIN_CLIENT", fallback: true)
            && SteamRuntimeFiles.isPinnedClient(atPath: "\(steamUnix)/steamclient64.dll")
        if pinClient { logStore.log("[steam-pin-client] the pinned Steam client is kept: no bootstrap update this run") }
        let pinFlags = pinClient ? " -nobootstrapperupdate" : ""

        let bat = """
        @echo off\r
        rem Generated by Madeira (ml589) — do not hand-edit; rewritten every launch.\r
        #if !MADEIRA_WEB_ENGINE
        start "" "C:\\windows\\system32\\services.exe"\r
        #endif
        cd /d "\(winDir)"\r
        "\(winDir)\\steam.exe" -no-cef-sandbox -cef-disable-gpu -console -nocrashmonitor\(pinFlags) -cef-disable-features=SegmentationPlatform,OptimizationTargetPrediction,OptimizationHints\r
        """

        let batPath = "\(prefix)/drive_c/steam-launch.bat"
        do {
            try bat.write(toFile: batPath, atomically: true, encoding: .utf8)
        } catch {
            logStore.log("Could not write steam-launch.bat: \(error.localizedDescription)", level: .error)
            return false
        }
        logStore.log("Steam found at \(winDir)", level: .success)
        return true
    }

    /// ml1127: `desktop-size = WxH` from madeira.cfg, or `def` when absent or out of range.
    /// ml1157: the desktop resolution menu. Saves `desktop-size` to madeira.cfg;
    /// Wine reads it once per app launch, so while it runs the choice waits for
    /// the next launch (the label says so).
    /// ml1172: the choices are the library's (ResolutionChoices), grouped.
    private var resolutionPicker: some View {
        let _ = desktopSizeTick   // re-read the file after a pick
        let (cw, ch) = configuredDesktopSize(default: ResolutionChoices.defaultSize())
        let groups = ResolutionChoices.groups()
        let custom = ResolutionChoices.extra("\(cw)x\(ch)", in: groups, note: "madeira.cfg")
        let pending = wine_process_is_running() != 0
        let pick = { (p: ResolutionChoices.Choice) in
            Button {
                MadeiraConfig.set("desktop-size", p.value)
                desktopSizeTick += 1
            } label: {
                if p.w == cw && p.h == ch { Label(p.label, systemImage: "checkmark") } else { Text(p.label) }
            }
        }
        return Menu {
            ForEach(groups, id: \.title) { group in
                Section(group.title) { ForEach(group.choices, id: \.value) { pick($0) } }
            }
            if let custom { pick(custom) }
        } label: {
            Label("\(cw)×\(ch)" + (pending ? " · next launch" : ""), systemImage: "rectangle.dashed")
        }
        .buttonStyle(.bordered)
    }

    private func configuredDesktopSize(default def: (Int, Int)) -> (Int, Int) {
        if let txt = MadeiraConfig.get("desktop-size") {
            let p = txt.lowercased().split(separator: "x").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if p.count == 2, p[0] >= 640, p[1] >= 360, p[0] <= 3840, p[1] <= 2160 { return (p[0], p[1]) }
        }
        return def
    }

    private func startWineserver() {
        logStore.log("Starting wineserver...")

        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let winePrefixPath = documentsPath.appendingPathComponent("wine").path

        logStore.log("Wine prefix: \(winePrefixPath)")

        // Link external drives before the server lists dosdevices.
        // MADEIRA (external-mount-wait): reopening a saved drive can block for good when its
        // file provider does not answer (Fallout: New Vegas on 0.2.77: no line after
        // "Wine prefix:" for 58 s, Wine never started). Reopen them on their own thread and
        // wait at most 10 s; a drive still opening then is simply missing for this run.
        // env.MADEIRA_EXTERNAL_MOUNT_WAIT = 0 restores the old wait-forever call.
        if MadeiraConfig.flag("MADEIRA_EXTERNAL_MOUNT_WAIT", fallback: true) {
            let mountStart = CFAbsoluteTimeGetCurrent()
            let mounted = DispatchSemaphore(value: 0)
            let mount = { ExternalDrives.shared.mountAll(); mounted.signal() }
            let mountThread = Thread { mount() }
            mountThread.name = "madeira.external-mount"
            mountThread.start()
            if mounted.wait(timeout: .now() + 10) == .timedOut {
                logStore.log("[external] drives still opening after 10 s: Wine starts without them (env.MADEIRA_EXTERNAL_MOUNT_WAIT = 0 waits)", level: .error)
            } else {
                logStore.log(String(format: "[external] drives opened in %.0f ms", (CFAbsoluteTimeGetCurrent() - mountStart) * 1000.0))
            }
        } else {
            ExternalDrives.shared.mountAll()
        }
        /* (steam-update-hold) drives are open (or given up) and Valve's client is not running yet.
           env.MADEIRA_STEAM_UPDATE_HOLD = 1 turns it on; 0 (the default) puts changed records back. */
        MadeiraDock.syncUpdateHold(drive: MadeiraDock.drive,
                                   enabled: MadeiraConfig.flag("MADEIRA_STEAM_UPDATE_HOLD", fallback: false),
                                   log: { self.logStore.log($0) })
        let result = wineserver_start(winePrefixPath)
        if result == 0 {
            logStore.log("Wineserver thread launched successfully", level: .success)
        } else {
            logStore.log("Failed to start wineserver (error: \(result))", level: .error)
        }
    }

    private func startWineProcess() {
        logStore.log("Starting Wine process...")

        if wineserver_is_running() == 0 {
            logStore.log("Wineserver not running! Start it first.", level: .error)
            return
        }

        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let winePrefixPath = documentsPath.appendingPathComponent("wine").path

        // Call synchronously — caller already waited for wineserver to be ready
        let result = wine_process_start(winePrefixPath)
        if result == 0 {
            logStore.log("Wine process thread launched", level: .success)
        } else {
            logStore.log("Failed to start Wine process (error: \(result))", level: .error)
        }
    }

    #if !MADEIRA_WEB_ENGINE
    private func testDualMapping() {
        logStore.log("Testing dual-mapped memory properties...")

        DispatchQueue.global(qos: .userInitiated).async {
            testDualMappingImpl()
        }
    }

    private func testDualMappingImpl() {
        logStore.log("Creating 64KB dual-mapped region...")

        guard let region = jit_region_create(65536) else {
            logStore.log("Failed to create dual-mapped region", level: .error)
            return
        }

        let rwPtr = jit_region_rw_ptr(region)
        let rxPtr = jit_region_rx_ptr(region)
        let size = jit_region_size(region)

        logStore.log("Region created: size=\(size)")
        logStore.log("  RW ptr: \(String(format: "%p", Int(bitPattern: rwPtr)))")
        logStore.log("  RX ptr: \(String(format: "%p", Int(bitPattern: rxPtr)))")

        // Test 1: Write to RW, verify readable from RX
        let testPattern: UInt32 = 0xDEADBEEF
        rwPtr?.assumingMemoryBound(to: UInt32.self).pointee = testPattern
        let readBack = rxPtr?.assumingMemoryBound(to: UInt32.self).pointee

        if readBack == testPattern {
            logStore.log("Dual mapping verified: write to RW visible from RX", level: .success)
        } else {
            logStore.log("Dual mapping FAILED: wrote \(String(format: "0x%X", testPattern)), read \(String(format: "0x%X", readBack ?? 0))", level: .error)
        }

        // Test 2: Verify RW and RX are at different virtual addresses
        if rwPtr != rxPtr {
            logStore.log("Distinct virtual addresses confirmed (RW != RX)", level: .success)
        } else {
            logStore.log("WARNING: RW and RX are at the same address", level: .error)
        }

        jit_region_destroy(region)
        logStore.log("Region destroyed. Dual mapping test complete.")
    }
    #endif
}
#if !MADEIRA_WEB_ENGINE

struct SetupGuideView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {   /* ml658: see the note on the main body */
            List {
                Section("Requirements") {
                    guideRow(
                        icon: "cpu",
                        title: "JIT Compilation",
                        detail: "Required for x86 code translation. On iOS 26, StikDebug must stay attached — assign the 'universal' or 'MeloNX' JIT script to Madeira in StikDebug."
                    )
                    guideRow(
                        icon: "memorychip",
                        title: "Increased Memory Limit",
                        detail: "Raises the Jetsam memory threshold. Included in the app entitlements. If not detected, use GetMoreRam to inject it."
                    )
                    guideRow(
                        icon: "arrow.up.left.and.arrow.down.right",
                        title: "Extended Virtual Addressing",
                        detail: "Expands virtual address space to ~64GB. Required for large games. Must be injected via GetMoreRam (free accounts can't provision this)."
                    )
                }

                Section("Setup Steps") {
                    stepRow(number: 1, text: "Install Madeira via SideStore or Xcode")
                    stepRow(number: 2, text: "Install GetMoreRam and run it to inject memory entitlements into your App ID")
                    stepRow(number: 3, text: "Reinstall Madeira with the same IPA to apply injected entitlements")
                    stepRow(number: 4, text: "In StikDebug, assign the 'universal' JIT script to Madeira and launch it")
                    stepRow(number: 5, text: "Launch Madeira and tap 'Test JIT' to verify")
                }

                Section("About") {
                    Text("Madeira is a proof-of-concept for running x86 Windows games on iOS using FEX-Emu, Wine, and Metal-based graphics translation.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Setup Guide")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func guideRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundColor(.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline).fontWeight(.medium)
                Text(detail).font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func stepRow(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.caption).fontWeight(.bold)
                .foregroundColor(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.accentColor))
            Text(text)
                .font(.subheadline)
        }
        .padding(.vertical, 2)
    }
}
#endif

// ============================================================================
// ml643 — LANDSCAPE TOUCH CONTROLS (pass 1: overlay, editor, persistence)
//
// This is the L2 layer from reference_swiftui_liquid_glass_ux_layers.md: glass
// elements composited over the game canvas, repositionable.
//
// 🔑 Everything here MUST live in its own UIWindow. MetalHostView is a raw
// window-level UIView above the whole SwiftUI hierarchy, so a control drawn in
// the normal content tree gets sliced off wherever it overlaps the game surface
// — and zIndex cannot fix that, because zIndex only orders siblings *within*
// SwiftUI. Same reason JoystickPadHost exists; see its comment.
// ============================================================================

/// What a control does when pressed. Codable with associated values so the
/// whole layout round-trips through JSON.
enum ControlAction: Codable, Equatable, Hashable {
    case none
    case key(Int32)          // Windows virtual-key code
    case mouseLeft
    case mouseRight
    case mouseMiddle         // held down and up like the other buttons
    case scrollUp            // one wheel notch a press, repeating while held
    case scrollDown
    case joystickWASD        // renders as a stick, posts W/A/S/D
    case joystickArrows      // renders as a stick, posts the arrow keys
    case keyboardToggle      // raises the iOS keyboard, as in portrait
    case pad(String)         // ml1930: touch gamepad action, preserving saved layout names.

    /// The four keys a stick drives, up/right/down/left. nil for non-sticks.
    var stickKeys: [Int32]? {
        switch self {
        case .joystickWASD:   return [0x57, 0x44, 0x53, 0x41]   // W D S A
        case .joystickArrows: return [0x26, 0x27, 0x28, 0x25]   // up right down left
        default: return nil
        }
    }
    /// SF Symbol drawn in the middle of a key stick's face. WASD and the arrow
    /// keys share one control (`.dirStick`) and would draw the same ring, so a
    /// user could not tell them apart without pressing one. nil for every other
    /// control, including the controller sticks, which carry their own label.
    var stickGlyph: String? {
        switch self {
        case .joystickWASD:   return "keyboard"
        case .joystickArrows: return "arrow.up.and.down.and.arrow.left.and.right"
        default:              return nil
        }
    }
    /// MOUSEEVENTF_WHEEL's data for one notch of a scroll action: +120 is away from the
    /// user (up), -120 toward them. 0 for every other action.
    var wheelDelta: UInt32 {
        switch self {
        case .scrollUp:   return 120
        case .scrollDown: return UInt32(bitPattern: -120)
        default:          return 0
        }
    }
    var isPad: Bool { if case .pad = self { return true }; return false }
    /// Pure mouse actions: the Mouse tab of the mapping panel lists these.
    var isMouseAction: Bool {
        switch self {
        case .mouseLeft, .mouseRight, .mouseMiddle, .scrollUp, .scrollDown: return true
        default: return false
        }
    }
    var padName: String? { if case .pad(let name) = self { return name }; return nil }
    var isPadStick: Bool { padName == "LS" || padName == "RS" }
    /// touch-dpad8: the one-piece 8-way D-pad (TouchPadAction.dpad8).
    var isPadDpad8: Bool { padName == TouchPadAction.dpad8 }

    // ------------------------------------------------------------------
    // HOW A VIRTUAL CONTROLLER BUTTON IS DRAWN. The shape is part of the
    // button's identity: a wide rounded rectangle says "shoulder", a capsule
    // says "system", a coloured circle says "face", so a layout reads without
    // its labels. Saved layouts keep their names ("Menu", "View", "D↑"); only
    // the drawing changes.
    // ------------------------------------------------------------------
    enum PadFace { case round, wide, capsule, small }

    var padFace: PadFace? {
        guard let n = padName else { return nil }
        switch n {
        case "LB", "RB", "LT", "RT": return .wide
        case "Menu", "View":         return .capsule
        case "L3", "R3":             return .small
        default:                     return .round
        }
    }
    /// SF Symbol drawn instead of a label: the four D-pad directions.
    var padGlyph: String? {
        switch padName {
        case "D↑": return "arrowtriangle.up.fill"
        case "D↓": return "arrowtriangle.down.fill"
        case "D←": return "arrowtriangle.left.fill"
        case "D→": return "arrowtriangle.right.fill"
        default:   return nil
        }
    }
    /// The text drawn on the control. Menu/View are the XInput names the
    /// layout stores; the buttons themselves read START/SELECT.
    var padFaceLabel: String {
        switch padName {
        case "Menu": return "START"
        case "View": return "SELECT"
        default:     return label
        }
    }
    /// Drawn size, given the layout's diameter for a round button. Shoulders
    /// are wide, Start/Select are small pills, stick clicks are small circles.
    func controlSize(diameter d: CGFloat) -> CGSize {
        switch padFace {
        case .wide:    return CGSize(width: d * 1.6, height: d * 0.74)
        case .capsule: return CGSize(width: d * 1.2, height: d * 0.5)
        case .small:   return CGSize(width: d * 0.8, height: d * 0.8)
        default:       return CGSize(width: d, height: d)
        }
    }

    var label: String {
        switch self {
        case .none:            return "—"
        case .mouseLeft:       return "L"
        case .mouseRight:      return "R"
        case .mouseMiddle:     return "M"
        case .scrollUp:        return "Sc▲"
        case .scrollDown:      return "Sc▼"
        case .keyboardToggle:  return "⌨"
        case .joystickWASD:    return "WASD"
        case .joystickArrows:  return "↕"
        case .pad(let n):      return n == TouchPadAction.dpad8 ? "D-pad" : n
        case .key(let vk):     return ControlAction.keyLabel(vk)
        }
    }

    /// Minimal for pass 1 — the full VK table arrives with the mapping panel.
    static func keyLabel(_ vk: Int32) -> String {
        switch vk {
        case 0x0D: return "⏎"
        case 0x20: return "␣"
        case 0x1B: return "Esc"
        case 0x09: return "⇥"
        case 0x10: return "⇧"
        case 0x11: return "Ctl"
        case 0x12: return "Alt"
        case 0x25: return "←"
        case 0x26: return "↑"
        case 0x27: return "→"
        case 0x28: return "↓"
        default:
            if vk >= 0x30, vk <= 0x5A, let u = UnicodeScalar(UInt32(vk)) {
                return String(Character(u))
            }
            return String(format: "%02X", vk)
        }
    }
}

/// One on-screen control.
///
/// Position is NORMALISED (0–1 of the screen), never points: the device gets
/// rotated and the logical surface can change size, and a layout stored in
/// absolute coordinates scatters the first time either happens.
struct TouchControl: Codable, Identifiable, Equatable {
    var id = UUID()
    var nx: Double = 0.5
    var ny: Double = 0.5
    var scale: Double = 1.0
    var action: ControlAction = .mouseLeft   // usable the moment it is created
    /// A physical controller input that also performs this control's key or
    /// mouse action when the game runs in keyboard-and-mouse controller mode
    /// (PadKeyboardMouse): "A", "RT", "D↑", ...; "LS"/"RS" for a key stick.
    /// Optional, so layouts saved before it existed still decode.
    var padBinding: String?
    /// Locked in place: the editor selects it but will not move or resize it.
    var locked: Bool?
    /// Holding this button turns gyro aim on (gyro "Active" = a touch Gyro button).
    /// Key, mouse or None actions only. nil = off; old layouts decode.
    var gyroHold: Bool?
    /// Latch: a tap holds the key or mouse button down, the next tap lets go
    /// (sprint, crouch, aim). nil = off; old layouts decode.
    var latch: Bool?
    /// A second key or mouse button pressed and released together with `action`
    /// (Shift+Click, Ctrl+Space). nil = none.
    var extra: ControlAction?
    /// How see-through the button is, 0.2...1 (nil = 1). env.MADEIRA_BUTTON_STYLE = 0 ignores it.
    var opacity: Double?
    /// Button colour as "RRGGBB" (nil = the usual look). Same switch.
    var tint: String?
    /// (button-drag) Key or mouse buttons: while the finger is down, moving it moves the
    /// mouse too, so one finger can press L and drag. nil = off; old layouts decode.
    /// env.MADEIRA_BUTTON_DRAG = 1 offers and honours it (off by default).
    var dragMouse: Bool?
    /// (button-drag) Mouse speed for that drag, 0.25...3 (nil = 1).
    var dragSpeed: Double?
    /// (touch-rapid) Rapid fire: while held, a key or mouse button is pressed and released this
    /// many times a second (TouchRapidFire). nil = off; old layouts decode.
    var rapid: Double?
    /// (touch-long-press) Seconds the finger must stay down before the button is held; a shorter
    /// touch sends one tap when it lifts (TouchLongPress). nil = off; old layouts decode.
    var longPress: Double?
}

// MARK: - Rapid fire (pure; also compiled by tests/host/check-touch-rapid.py)
/// touch-rapid (Dec 22 2026, Discord player Sambecat: "holding acts as multiple presses", for guns
/// in Left 4 Dead 2 that fire once per click; the maintainer's go). A key or mouse touch button with Rapid
/// fire on is pressed and released `rate` times a second while the finger stays down, and the same
/// finger can keep dragging the mouse (Drag moves the mouse). The first press goes out at once;
/// lifting the finger always ends with the button up. With Latch also on, one tap starts the
/// repeating and the next tap stops it. Controller buttons already repeat through the game's own
/// Turbo setting (PadAssist.swift), so they are not offered this.
/// Off: env.MADEIRA_TOUCH_RAPID = 0 hides the option and saved ones act as plain buttons.
enum TouchRapidFire {
    static let minRate = 2.0, maxRate = 15.0, defaultRate = 8.0
    /// Shortest down or up phase, about one frame at 30 fps, so a game that reads the key
    /// state once a frame (GetAsyncKeyState, DirectInput device state) sees every press and
    /// every release. Caps the real rate near 14.7 a second.
    static let minPhase = 0.034
    /// The stored rate clamped to the slider's range, or nil when rapid fire is off.
    static func rate(_ stored: Double?) -> Double? {
        guard let r = stored, r.isFinite, r > 0 else { return nil }
        return min(maxRate, max(minRate, r))
    }
    /// Seconds the button stays down, then up, in each press.
    static func phase(rate: Double) -> Double {
        guard rate.isFinite, rate > 0 else { return 0.5 / defaultRate }
        return max(minPhase, 0.5 / rate)
    }
}
// MARK: - End rapid fire

enum ButtonStyleOptions {
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_BUTTON_STYLE") }
    static let swatches: [(name: String, hex: String)] = [
        ("Red", "E0473E"), ("Orange", "F08A24"), ("Yellow", "F5C32C"), ("Green", "5CC24D"),
        ("Blue", "3D87EB"), ("Purple", "8E5BD6"), ("Pink", "E86AA6"), ("White", "F2F2F7"),
    ]
    static func color(_ hex: String?) -> Color? {
        guard enabled, let h = hex, h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return Color(red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255, blue: Double(v & 255) / 255)
    }
}

final class TouchControlsModel: ObservableObject {
    static let shared = TouchControlsModel()
    static let baseDiameter: CGFloat = 64
    /// (shared-layout-keep) A library game's own layout is on screen (LibraryModel.begin to finish). It was written
    /// over the shared layout file, which finish() alone put right: a Madeira closed with a game running kept that
    /// game's buttons as everyone's. The file now stays the player's, and the game keeps its own in its entry.
    static var holdsGameLayout = false

    @Published var controls: [TouchControl] = [] { didSet { save() } }
    @Published var visible = true               { didSet { save() } }
    @Published var snapToGrid = false
    @Published var hapticsEnabled = true        { didSet { save(); saveHaptics() } }
    @Published var editing = false {            // transient, never persisted
        didSet {
            // ml1970: an ended edit is written back to the custom layout it came from.
            if !oldValue && editing { editBaseline = controls; editZoneBaseline = GestureZonesModel.shared.zones }
            if oldValue && !editing {
                ControlPresetsModel.shared.editingEnded(baseline: editBaseline, zoneBaseline: editZoneBaseline)
                if Self.holdsGameLayout { DispatchQueue.main.async { LibraryModel.shared.saveCurrentProfile() } }   // (shared-layout-keep) the edit is the game's at once
                if offlineEdit { OfflineLayoutEdit.finish() }   // (layout-manager)
            }
        }
    }
    @Published var selected: UUID?              // transient
    /// ml1970: the named layout (TouchControlPresets.swift) these controls were
    /// loaded from; nil for controls no layout holds.
    @Published var layoutID: String?            { didSet { save() } }
    /// ml1970: no controls file existed at launch, so the built-in controller
    /// layout may be applied once (ControlPresetsModel.applyDefaultIfNeeded).
    var needsDefaultLayout = false
    private var editBaseline: [TouchControl] = []
    /// (layout-manager) A layout is being edited outside a game (OfflineLayoutEdit): the
    /// overlay draws over a dark screen as if a game were running. Transient.
    @Published var offlineEdit = false
    private var editZoneBaseline: [GestureZone] = []

    /// One size for the whole layout (0.5...2), multiplying each control's own
    /// pinch `scale`. A library entry keeps its own (Control size) and sets it
    /// for its session; transient, so the developer interface stays at 1.
    @Published var sizeScale: Double = 1.0

    /// A control's drawn diameter. The view, the hit test and the mapping
    /// panel's placement all use it, so the touch region and the pixels agree.
    static func diameter(_ c: TouchControl) -> CGFloat {
        baseDiameter * CGFloat(c.scale) * CGFloat(shared.sizeScale)
    }
    /// The drawn frame: the diameter for round controls, the pad button's own
    /// shape otherwise (ControlAction.controlSize).
    static func size(_ c: TouchControl) -> CGSize { c.action.controlSize(diameter: diameter(c)) }

    private var loading = false
    private static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("madeira-controls.json")
    }

    /// `layout` is optional so files written before it existed still decode.
    private struct Saved: Codable { var controls: [TouchControl]; var visible: Bool; var layout: String?; var haptics: Bool? }

    private init() {
        loading = true
        if let d = try? Data(contentsOf: Self.url),
           let s = try? JSONDecoder().decode(Saved.self, from: d) {
            controls = s.controls
            visible  = s.visible
            layoutID = s.layout
            hapticsEnabled = s.haptics ?? true
        }
        needsDefaultLayout = !FileManager.default.fileExists(atPath: Self.url.path)
        loading = false
    }

    private func save() {
        guard !loading, !Self.holdsGameLayout, !(TouchPadRelease.on && offlineEdit) else { return }
        guard let d = try? JSONEncoder().encode(Saved(controls: controls, visible: visible, layout: layoutID, haptics: hapticsEnabled))
        else { return }
        try? d.write(to: Self.url, options: .atomic)
    }
    /// (hunt-touch-feel) While save() holds back a game's layout, the haptics choice alone, which no game has of its own.
    private func saveHaptics() {
        guard !loading, HuntTouchFeel.on, Self.holdsGameLayout || offlineEdit else { return }
        var s = Saved(controls: [], visible: true)
        if let d = try? Data(contentsOf: Self.url) {
            guard let old = try? JSONDecoder().decode(Saved.self, from: d) else { return }
            s = old
        }
        s.haptics = hapticsEnabled
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: Self.url, options: .atomic) }
    }

    /// ml1990: touch controls will feed player 1 this session (visible
    /// controller mappings, or the built-in a user without controls is about to get with MADEIRA_CONTROLS_XBOX_DEFAULT=1).
    var offersControllerInput: Bool {
        visible && (controls.contains { $0.action.padName.map(TouchPadAction.supported) ?? false }
                    || ControlPresetsModel.shared.defaultPending)
    }

    func index(of id: UUID?) -> Int? {
        guard let id else { return nil }
        return controls.firstIndex { $0.id == id }
    }

    /// ml644: does this WINDOW point land on something interactive?
    ///
    /// Hit-test geometrically, never by walking the UIView hierarchy. SwiftUI
    /// does not back each Button with its own UIView — the entire overlay is one
    /// _UIHostingView and taps are routed by SwiftUI's own gesture machinery. So
    /// `super.hitTest` returns that same hosting view for EVERY point, buttons
    /// included, and ml643's "is it the root view?" test therefore rejected every
    /// touch in the window. Nothing responded, and edit mode — whose branch
    /// captured everything — could never be entered to mask it.
    /// `topBar: false` in a library session, where LibraryHUD replaces the bar.
    func hitsInteractive(_ p: CGPoint, in bounds: CGRect, topBar: Bool = true) -> Bool {
        // Top bar: two 44pt buttons 10pt apart in play mode, centred, 10pt down,
        // plus the layout menu while touch controls are on (ml1970), plus the
        // keyboard button.
        // Padded generously; a few points of slop costs nothing and a missed tap
        // costs a build.
        let buttons: CGFloat = (TouchControlsOverlay.showsLayoutMenu(self) ? 3 : 2) + 1
        let barW: CGFloat = buttons * 44 + (buttons - 1) * 10
        if topBar, CGRect(x: bounds.midX - barW / 2 - 10, y: 0,
                          width: barW + 20, height: 68).contains(p) { return true }
        guard visible else { return false }
        for c in controls {
            let r = Self.diameter(c) / 2
            let cx = CGFloat(c.nx) * bounds.width
            let cy = CGFloat(c.ny) * bounds.height
            if hypot(p.x - cx, p.y - cy) <= r { return true }
            // LB, RB, LT, RT, Start and Select are drawn wider than the circle: their ends count too.
            let s = Self.size(c)
            if TouchPadRelease.on, s.width > s.height, abs(p.x - cx) <= s.width / 2, abs(p.y - cy) <= s.height / 2 { return true }
        }
        return GestureZonesModel.shared.contains(p, in: bounds)
    }
}

/// touch-auto-hide: the touch controls go away after a time without a finger on them, and the next touch on the game brings
/// them back. That touch still reaches the game. "Never" is the start value, and then no timer is made.
/// Off for good, whatever is chosen: env.MADEIRA_TOUCH_AUTO_HIDE = 0. The idea is from BCD (thebcd69/bcd-games); written
/// for Madeira 2026-12-24. Main thread.
final class TouchAutoHide: ObservableObject {
    static let shared = TouchAutoHide()
    static let choices = [0, 5, 10, 30, 60]
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_TOUCH_AUTO_HIDE") }
    @Published private(set) var hidden = false
    /// Seconds without a finger on a control; 0 is never.
    @Published var seconds = UserDefaults.standard.integer(forKey: "touchAutoHideSeconds") {
        didSet { UserDefaults.standard.set(seconds, forKey: "touchAutoHideSeconds"); shown() }
    }
    private var timer: Timer?
    private var fingers = 0
    /// Something wants the controls (a touch on the game, the menu, a changed choice): show them and count again.
    func shown() {
        if hidden { hidden = false }
        count()
    }
    /// The controls' window had a touch; `down` fingers are still on it.
    func touched(down: Int) {
        guard seconds > 0 else { return }
        fingers = down
        count()
    }
    private func count() {
        timer?.invalidate(); timer = nil
        guard seconds > 0, fingers == 0, Self.enabled else { return }
        let next = Timer(timeInterval: Double(seconds), repeats: false) { [weak self] _ in
            guard let self, self.fingers == 0, self.seconds > 0 else { return }
            // Only over a running game: the editor and the menus keep them.
            if LibraryModel.shared.current != nil, !LibraryModel.shared.blocksGameplayTouch, !TouchControlsModel.shared.editing {
                self.hidden = true
            } else { self.count() }
        }
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }
}

/// (touch-auto-hide) The choice, in both in-game menus.
struct TouchAutoHidePicker: View {
    @ObservedObject private var model = TouchAutoHide.shared
    var body: some View {
        if TouchAutoHide.enabled {
            LabeledContent("Hide when not used") {
                Picker("Hide when not used", selection: $model.seconds) {
                    ForEach(TouchAutoHide.choices, id: \.self) { Text($0 == 0 ? L("Never") : "\($0) s").tag($0) }
                }.labelsHidden()
            }
        }
    }
}

/// Click-through EXCEPT where a control actually is.
///
/// PassthroughWindow (the joystick pad's) returns nil unconditionally because it
/// only ever draws. This one has to take input, so it discriminates: a hit that
/// lands on the hosting root view means empty space, and empty space belongs to
/// the game underneath — mouse-look must keep working between the buttons.
final class ControlsWindow: UIWindow {
    override func sendEvent(_ event: UIEvent) {
        if event.type == .touches, TouchAutoHide.shared.seconds > 0 {   // (touch-auto-hide)
            let down = (event.touches(for: self) ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
            TouchAutoHide.shared.touched(down: down.count)
        }
        super.sendEvent(event)
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let m = TouchControlsModel.shared
        // Edit mode owns the whole screen: drags and the scale pinch must not
        // leak through and swing the camera while you are arranging buttons.
        if m.editing { return super.hitTest(point, with: event) }
        // ml1970: the layout menu and its dialogs are UIKit presentations
        // outside the hosting view (an alert's dimming view covers the screen).
        // While one is up it takes the touches it covers; otherwise its buttons
        // would be dead wherever they are not over the top bar or a control.
        if ControlPresetsModel.enabled, let root = rootViewController?.view,
           let hit = super.hitTest(point, with: event), hit !== self, !hit.isDescendant(of: root) { return hit }
        // A library session (Library.swift), in either orientation: its in-game
        // menu and starting screen take every touch; otherwise only its menu
        // button, its performance overlay and the touch controls do.
        let library = LibraryModel.shared
        // A Play getting ready: its starting screen takes every touch.
        if library.preparing != nil { return super.hitTest(point, with: event) }
        // The library itself, between sessions (a start that did not happen): nothing here.
        if library.enabled && library.current == nil { return nil }
        if library.current != nil {
            if library.menu || library.launching || library.menuButtonRect.contains(point) ||
                (library.performance && library.performanceRect.contains(point)) {
                return super.hitTest(point, with: event)
            }
            if TouchAutoHide.shared.hidden { return nil }   // (touch-auto-hide) nothing is drawn: the game takes it
            guard m.hitsInteractive(point, in: bounds, topBar: false) else { return nil }
            return super.hitTest(point, with: event)
        }
        // Portrait draws nothing here, so it must consume nothing.
        guard bounds.width > bounds.height else { return nil }
        guard m.hitsInteractive(point, in: bounds) else { return nil }
        return super.hitTest(point, with: event)
    }
}

/// The controls window's hosting controller answers orientation questions the way the app
/// does (GameOrientation.mask), so a second window never allows portrait while a game is locked
/// to landscape. env.MADEIRA_OVERLAY_FOLLOW_SCENE = 0: the plain hosting controller, as before.
final class ControlsHostController<Content: View>: UIHostingController<Content> {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        TouchControlsHost.followsScene ? GameOrientation.mask : super.supportedInterfaceOrientations
    }
    /// iOS/iPadOS 26 (TN3192): while a game is locked to landscape, ask the system to keep the
    /// interface orientation where it is. The system may still not honour it.
    @available(iOS 26.0, *)
    override var prefersInterfaceOrientationLocked: Bool {
        TouchControlsHost.followsScene && GameOrientation.mask == .landscape
    }
}

enum TouchControlsHost {
    private static var window: ControlsWindow?
    /// env.MADEIRA_OVERLAY_FOLLOW_SCENE = 0 turns off the three overlay-follows-rotation changes.
    static var followsScene: Bool { MadeiraConfig.flag("MADEIRA_OVERLAY_FOLLOW_SCENE") }
    private static weak var hostController: UIViewController?
    /// Tells the system the controls window's controller changed its orientation-lock preference.
    static func refreshOrientationLock() {
        guard followsScene, #available(iOS 26.0, *) else { return }
        hostController?.setNeedsUpdateOfPrefersInterfaceOrientationLocked()
    }

    /// controls-refit: while an iPhone Duo folds or unfolds, or a window is being resized, iOS can still give the old size
    /// when the game's view changes, and the buttons stayed where they were. Looked at once more after it has settled, and
    /// moved only when the sizes differ. Off: env.MADEIRA_CONTROLS_REFIT = 0. The idea is from BCD (thebcd69/bcd-games);
    /// written for Madeira 2026-12-24.
    static func refitWhenSettled() {
        guard MadeiraConfig.flag("MADEIRA_CONTROLS_REFIT") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard let window, let scene = window.windowScene, window.frame != scene.coordinateSpace.bounds else { return }
            fputs("[controls-refit] the buttons' window had the size from before the change\n", stderr)
            attach()
        }
    }

    static func attach() {
        let scenes = UIApplication.shared.phoneScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive })
                        ?? scenes.first else { return }
        if window == nil {
            // ml644: orientationDidChangeNotification is NOT posted unless
            // generation has been switched on, so without this the overlay would
            // keep a portrait-sized frame after the first rotation.
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            let w = ControlsWindow(windowScene: scene)
            // Above the joystick pad's +100. A higher windowLevel is the only
            // ordering nothing inside the app window can undo.
            w.windowLevel = .normal + 101
            w.backgroundColor = .clear
            w.isHidden = false        // deliberately never made key
            let host = ControlsHostController(rootView: TouchControlsOverlay())
            host.view.backgroundColor = .clear
            // The controls are white glyphs on glass; in Light Mode the glass turned
            // light and the glyphs vanished. Keep this window dark in either mode.
            host.overrideUserInterfaceStyle = .dark
            w.overrideUserInterfaceStyle = .dark
            w.rootViewController = host
            PointerLock.register(host)
            hostController = host
            window = w
        }
        window?.frame = scene.coordinateSpace.bounds
        fputs("[controls] ml644 overlay attached frame=\(window?.frame ?? .zero) " +
              "controls=\(TouchControlsModel.shared.controls.count)\n", stderr)
    }
}

struct TouchControlsOverlay: View {
    @ObservedObject private var m = TouchControlsModel.shared
    @ObservedObject private var library = LibraryModel.shared
    @ObservedObject private var zones = GestureZonesModel.shared
    @ObservedObject private var autoHide = TouchAutoHide.shared
    @State private var pinchBase: Double?
    @GestureState private var pinching = false   // (hunt-game-fingers)

    var body: some View {
        GeometryReader { geo in
            // Landscape only; portrait keeps the existing key row and joystick.
            // A library session is full screen in either orientation, and its
            // HUD (menu button, starting screen, in-game menu) replaces the top
            // bar; the controls hide while its menu or starting screen is up.
            let session = library.current != nil || library.preparing != nil || m.offlineEdit
            let landscape = geo.size.width > geo.size.height || session
            ZStack(alignment: .top) {
                if m.offlineEdit {
                    // (layout-manager) No game behind the editor: a dark screen, and a note in portrait.
                    Color.black.opacity(0.92).ignoresSafeArea()
                    if geo.size.width < geo.size.height {
                        Text("Turn your device sideways to see the layout as it is in a game.")
                            .font(.footnote).foregroundStyle(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .padding(.bottom, 40)
                            .allowsHitTesting(false)
                    }
                }
                // The library between sessions (the window came up for a start that did not
                // happen) draws nothing over the library's own screens.
                if landscape && !(library.enabled && !session && !m.editing) {
                    if m.editing {
                        Color.clear.contentShape(editorCanvas(geo.size, top: geo.safeAreaInsets.top))
                            .onTapGesture { m.selected = nil; zones.selected = nil }
                    }
                    if (m.visible || m.editing) && !library.blocksGameplayTouch && !(autoHide.hidden && !m.editing) {
                        if GestureZonesModel.enabled {
                            GestureZonesLayer(screen: geo.size, editing: m.editing)
                        }
                        controls(geo.size, session: session)
                        if GestureZonesModel.enabled && TouchRingModel.enabled && !m.editing {
                            TouchRingLayer(screen: geo.size, opacity: session ? library.opacity : 1)
                        }
                    }
                    if session && !m.editing { LibraryHUD() } else { topBar(top: geo.safeAreaInsets.top) }
                    if m.editing, let i = m.index(of: m.selected) {
                        MappingPanel(control: m.controls[i], screen: geo.size).id(m.controls[i].id)
                    } else if m.editing, let i = zones.index(of: zones.selected) {
                        GestureZonePanel(zone: zones.zones[i], screen: geo.size)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .contentShape(Rectangle())
            .gesture(scalePinch, including: m.editing ? .all : .subviews)
            // (hunt-game-fingers) A cancelled pinch has no onEnded; its @GestureState goes back all the same.
            .onChange(of: pinching) { _, on in if !on, HuntGameFingers.on { pinchBase = nil; zones.pinch(nil) } }
            .onAppear { applyDefaultLayout(geo); configureGamepad(landscape: landscape) }
            .onChange(of: geo.size) { _, _ in applyDefaultLayout(geo); configureGamepad(landscape: landscape) }
            .onChange(of: m.controls) { _, _ in configureGamepad(landscape: landscape) }
            .onChange(of: m.visible) { _, _ in configureGamepad(landscape: landscape) }
            .onChange(of: zones.padZoneIDs) { _, _ in configureGamepad(landscape: landscape) }
            .onChange(of: m.selected) { _, new in if new != nil { zones.selected = nil } }
            .onChange(of: m.editing) { _, _ in configureGamepad(landscape: landscape) }
            .onChange(of: library.blocksGameplayTouch) { _, _ in autoHide.shown(); configureGamepad(landscape: landscape) }
            .onDisappear { GamepadInput.shared.configureTouch(controls: []); TouchMouseGate.padOverlay = false }
        }
        .ignoresSafeArea()
        .statusBarHidden(library.current != nil)
        .persistentSystemOverlays(library.current != nil ? .hidden : .automatic)
        .surpriseSpinner()   // the starting screen's spinners too (Surprises.swift)
    }

    /// The dismissal gesture must never take a control's drag on iOS 26.
    ///
    /// Nor a tap meant for the top bar or the open panel: on iOS 26 this tap
    /// recognises together with a button drawn over it, so the bar's "+" added a
    /// control and the same tap selected nothing again (no panel opened), and the
    /// panel's own options lost taps to it. Only Done seemed to work, because
    /// clearing the selection is what Done does anyway. The bar's strip (the
    /// same 68 pt hitsInteractive gives it) and the panel are left out.
    private func editorCanvas(_ screen: CGSize, top: CGFloat) -> Path {
        var area = Path(CGRect(origin: .zero, size: screen))
        area = area.subtracting(Path(CGRect(x: 0, y: 0, width: screen.width, height: 68 + top)))
        // The open panel's place comes from the same arithmetic that places it,
        // not from a measured frame: publishing a measured frame back into the
        // model re-rendered the whole overlay from inside its own layout.
        if let i = m.index(of: m.selected) {
            area = area.subtracting(Path(MappingPanel.frame(control: m.controls[i], screen: screen)
                .insetBy(dx: -4, dy: -4)))
        } else if GestureZonesModel.enabled, let i = zones.index(of: zones.selected) {
            area = area.subtracting(Path(GestureZonePanel.column(zone: zones.zones[i], screen: screen)))
        }
        for control in m.controls {
            let size = TouchControlsModel.size(control)
            let frame = CGRect(x: CGFloat(control.nx) * screen.width - size.width / 2,
                               y: CGFloat(control.ny) * screen.height - size.height / 2,
                               width: size.width, height: size.height)
            area = area.subtracting(Path(frame))
        }
        if GestureZonesModel.enabled {
            for zone in zones.zones { area = area.subtracting(Path(zone.rect(in: screen))) }
        }
        return area
    }

    /// Every control in ONE GlassEffectContainer: on iOS 26 the system merges
    /// glass shapes that come within `spacing` of each other, so a D-pad cross
    /// or a face diamond pinched tight reads as one piece of glass and a button
    /// dragged next to another flows into it. 12 pt: the built-in layout's
    /// neighbours sit further apart than that, so nothing merges until it is
    /// moved almost touching. Before 26 the same views stack as plain material.
    @ViewBuilder private func controls(_ screen: CGSize, session: Bool) -> some View {
        // A library session's Control opacity; full while editing. The opacity
        // goes on the whole group, not on each button: inside a
        // GlassEffectContainer the glass is rendered by the container as one
        // layer over its children, so a button's own .opacity faded its label and
        // left the glass as it was (the Opacity slider seemed to do nothing).
        let opacity = session && !m.editing ? library.opacity : 1
        let buttons = ForEach(m.controls) { c in
            TouchControlButton(control: c, screen: screen)
        }
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 12) {
                ZStack { buttons }
                    .frame(width: screen.width, height: screen.height, alignment: .topLeading)
            }
            .opacity(opacity)
        } else {
            buttons.opacity(opacity)
        }
    }

    private func configureGamepad(landscape: Bool) {
        let ids = landscape && m.visible
            ? m.controls.filter { $0.action.padName.map(TouchPadAction.supported) ?? false }.map(\.id)
                + (GestureZonesModel.enabled ? zones.zones.filter(\.feedsPad).map(\.id) : []) : []
        // Menus and the control editor keep the pad connected but take no input (#204);
        // a touch that misses the controls is no mouse only while they do (#150).
        let accepting = !m.editing && !library.blocksGameplayTouch
        GamepadInput.shared.configureTouch(controls: Set(ids), acceptingInput: accepting)
        TouchMouseGate.padOverlay = accepting && !ids.isEmpty
    }

    /// ml1970: with MADEIRA_CONTROLS_XBOX_DEFAULT=1, a user with no controls file gets the built-in controller
    /// layout on the first landscape overlay, laid out for this screen (never over an existing controls file).
    private func applyDefaultLayout(_ geo: GeometryProxy) {
        guard m.needsDefaultLayout, geo.size.width > geo.size.height else { return }
        let i = geo.safeAreaInsets
        ControlPresetsModel.shared.applyDefaultIfNeeded(screen: ControlPresetScreen(
            width: Double(geo.size.width), height: Double(geo.size.height),
            left: Double(i.leading), right: Double(i.trailing),
            top: Double(i.top), bottom: Double(i.bottom)))
    }

    /// ml1970: while editing, a Done button ends the edit (keeping it in the
    /// active custom layout) in place of the checkmark, and the show/hide glyph
    /// is hidden. MADEIRA_CONTROLS_EDITOR_DONE=0 restores the previous bar.
    static let editorDone = GamepadInput.flag("MADEIRA_CONTROLS_EDITOR_DONE")

    /// ml1970: the layout menu, offered only while touch controls are shown.
    static func showsLayoutMenu(_ m: TouchControlsModel) -> Bool {
        ControlPresetsModel.enabled && m.visible && !m.editing
    }

    /// `top` is the safe-area inset: in portrait the bar would sit behind the Dynamic Island.
    private func topBar(top: CGFloat) -> some View {
        HStack(spacing: 10) {
            if m.editing && Self.editorDone {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.22)) {
                        m.selected = nil
                        m.editing = false
                    }
                } label: {
                    Text("Done")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 44)
                        .background(GlassShape())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Done editing controls")
            } else {
                // The iOS keyboard for the game, as ⌨ in the portrait key row.
                glassButton("keyboard") { MetalBackedView.toggleKeyboard() }
                glassButton("gamecontroller", dim: !m.visible) { m.visible.toggle() }
                if Self.showsLayoutMenu(m) {
                    ControlLayoutMenu()
                        .transition(.opacity.combined(with: .scale))
                }
                glassButton(m.editing ? "checkmark" : "pencil") {
                    m.editing.toggle()
                    if !m.editing { m.selected = nil }
                }
            }
            if m.editing {
                glassButton(m.snapToGrid ? "circle.grid.2x2.fill" : "circle.grid.2x2") {
                    m.snapToGrid.toggle()
                }
                .transition(.opacity.combined(with: .scale))
                glassButton(m.hapticsEnabled ? "iphone.radiowaves.left.and.right" : "iphone.slash") {
                    m.hapticsEnabled.toggle()
                }
                .transition(.opacity.combined(with: .scale))
                glassButton("plus") {
                    var c = TouchControl()
                    // Stagger, so repeated adds do not stack invisibly.
                    c.nx = 0.5 + Double(m.controls.count % 3) * 0.06
                    c.ny = 0.5 + Double(m.controls.count % 2) * 0.06
                    m.controls.append(c)
                    m.selected = c.id
                }
                .transition(.opacity.combined(with: .scale))
                if GestureZonesModel.enabled {
                    // A gesture zone (GestureZones.swift).
                    glassButton("rectangle.dashed") {
                        m.selected = nil
                        GestureZonesModel.shared.add()
                    }
                    .transition(.opacity.combined(with: .scale))
                }
            }
        }
        .padding(.top, 10 + top)
        .animation(.easeInOut(duration: 0.22), value: m.editing)
    }

    /// Pinch anywhere scales the SELECTED control. With nothing selected it does
    /// nothing rather than guessing which one you meant.
    private var scalePinch: some Gesture {
        MagnificationGesture()
            .updating($pinching) { _, on, _ in on = true }
            .onChanged { v in
                if m.editing, zones.selected != nil { zones.pinch(Double(v)); return }
                guard m.editing, let i = m.index(of: m.selected), m.controls[i].locked != true else { return }
                if pinchBase == nil { pinchBase = m.controls[i].scale }
                m.controls[i].scale = min(max((pinchBase ?? 1) * Double(v), 0.5), 3.0)
            }
            .onEnded { _ in pinchBase = nil; zones.pinch(nil) }
    }

    private func glassButton(_ system: String, dim: Bool = false,
                             _ action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.easeInOut(duration: 0.22)) { action() }
        } label: {
            // Stroke only — never a .fill variant.
            Image(systemName: system)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.white.opacity(dim ? 0.35 : 1.0))
                .frame(width: 44, height: 44)
                .background(GlassShape(circle: true))
        }
        .buttonStyle(.plain)
        .iconLabel(Self.glassLabel(system))
    }

    /// VoiceOver names for the strip's icon-only buttons, keyed by the symbol each state draws.
    private static func glassLabel(_ symbol: String) -> String {
        switch symbol {
        case "keyboard": return "Keyboard"
        case "gamecontroller": return "Show or hide touch controls"
        case "checkmark": return "Done editing controls"
        case "pencil": return "Edit touch controls"
        case "circle.grid.2x2": return "Snap to grid, off"
        case "circle.grid.2x2.fill": return "Snap to grid, on"
        case "iphone.radiowaves.left.and.right": return "Haptic feedback, on"
        case "iphone.slash": return "Haptic feedback, off"
        case "plus": return "Add button"
        case "rectangle.dashed": return "Add gesture zone"
        default: return symbol
        }
    }
}

/// Shared glass backing, with the pre-26 fallback the codebase already uses.
/// A circle, a capsule or a rounded rectangle; `tint` colours the glass itself
/// (the four face buttons), so the colour is a hue on the material rather than
/// an opaque disc. Inside a GlassEffectContainer these merge when they come
/// close, which is what makes a tight D-pad or face diamond read as one piece.
struct GlassShape: View {
    var circle = false
    var capsule = false
    var cornerRadius: CGFloat = 18
    var tint: Color? = nil
    /// The touch controls' Solid button style (TouchControlStyle): a plain opaque
    /// disc in place of the glass, the tint as its colour.
    var solid = false
    fileprivate var shape: AnyShape {
        if circle { return AnyShape(Circle()) }
        if capsule { return AnyShape(Capsule()) }
        return AnyShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
    var body: some View {
        Color.clear.glassFace(self)
    }
}

extension View {
    /// Glass BEHIND this view, with the view as the glass's content. Inside a
    /// GlassEffectContainer every glass effect is composited together as one
    /// layer over the container's other children, so a label that is merely a
    /// sibling of its glass ends up blurred underneath it; a label that is the
    /// glass view's own content is drawn on top, as the system's buttons are.
    @ViewBuilder func glassFace(_ g: GlassShape) -> some View {
        if g.solid {
            self.background(g.shape.fill(g.tint ?? TouchControlStyle.solidFill))
        } else if #available(iOS 26.0, *) {
            if let tint = g.tint {
                self.glassEffect(.regular.tint(tint.opacity(0.55)), in: g.shape)
            } else {
                self.glassEffect(.regular, in: g.shape)
            }
        } else {
            self.background {
                g.shape.fill(.ultraThinMaterial)
                if let tint = g.tint { g.shape.fill(tint.opacity(0.35)) }
            }
        }
    }
}

/// The touch controls' button style, remembered for every game: "glass" (the
/// system's Liquid Glass, as before) or "solid" (an opaque disc, no glass;
/// the Opacity slider still fades the whole set). Chosen in the in-game menu
/// and in Settings › Appearance. The overlay's top bar stays glass.
enum TouchControlStyle {
    static let key = "madeiraControlsStyle"
    static let styles: [(id: String, name: String)] = [("glass", "Glass"), ("solid", "Solid")]
    static let solidFill = Color(red: 0.17, green: 0.17, blue: 0.19)
    static func isSolid(_ style: String) -> Bool { style == "solid" }
}

extension ControlAction {
    /// Xbox face colours. Everything else is uncoloured: a wash of tint on every
    /// button would make the four that mean something unreadable.
    var padTint: Color? {
        switch padName {
        case "A": return Color(red: 0.36, green: 0.76, blue: 0.30)
        case "B": return Color(red: 0.88, green: 0.28, blue: 0.24)
        case "X": return Color(red: 0.24, green: 0.53, blue: 0.92)
        case "Y": return Color(red: 0.96, green: 0.76, blue: 0.16)
        default:  return nil
        }
    }
}

struct TouchControlButton: View {
    let control: TouchControl
    let screen: CGSize
    @ObservedObject private var m = TouchControlsModel.shared
    @AppStorage(TouchControlStyle.key) private var style = "glass"
    @State private var isDown = false
    @State private var dragBase: CGPoint?
    @State private var dragStart: CGPoint?   // (hunt-game-fingers)
    @State private var stickDir: Int = -1
    @State private var padVector = CGSize.zero
    /// When the current press went down, and the action whose release is being
    /// held back to the minimum hold (TouchControlButton.minimumHold).
    @State private var downAt: CFTimeInterval = 0
    @State private var heldAction: ControlAction?
    /// Latch buttons: held until the next tap.
    @State private var latched = false
    /// env.MADEIRA_BUTTON_LATCH = 0: Latch and the second action are ignored and not offered.
    static var latchEnabled: Bool { MadeiraConfig.flag("MADEIRA_BUTTON_LATCH") }
    private var extraAction: ControlAction? {
        guard Self.latchEnabled, let e = control.extra else { return nil }
        switch e { case .key, .mouseLeft, .mouseRight, .mouseMiddle: return e; default: return nil }
    }
    /// pad-latch: Latch on controller buttons (A, LB, RT, D↑, Start...). App feature, on by default;
    /// env.MADEIRA_PAD_LATCH = 0 hides it and saved ones act as plain buttons.
    static var padLatchEnabled: Bool { latchEnabled && MadeiraConfig.flag("MADEIRA_PAD_LATCH", fallback: true) }
    private var canLatch: Bool {
        switch control.action { case .key, .mouseLeft, .mouseRight, .mouseMiddle: return Self.latchEnabled; default: return false }
    }
    private func sendAll(down: Bool) {
        send(control.action, down: down)
        if let e = extraAction { send(e, down: down) }
    }
    @State private var holdToken = 0
    /// (touch-rapid) The repeat loop runs while this token is current; whether it is running,
    /// and whether its button is down right now.
    @State private var rapidToken = 0
    @State private var rapidRunning = false
    @State private var rapidPressed = false
    /// (touch-rapid) env.MADEIRA_TOUCH_RAPID = 0: Rapid fire is not offered and saved ones act as plain buttons.
    static var rapidEnabled: Bool { MadeiraConfig.flag("MADEIRA_TOUCH_RAPID", fallback: true) }
    private var rapidRate: Double? {
        guard Self.rapidEnabled else { return nil }
        switch control.action {
        case .key, .mouseLeft, .mouseRight, .mouseMiddle: return TouchRapidFire.rate(control.rapid)
        default: return nil
        }
    }
    /// (touch-rapid) Presses at once, then up and down every phase until stopRapid.
    private func startRapid(_ rate: Double) {
        releaseHeldNow()                 // a release still held back from the last press goes first
        rapidToken &+= 1
        rapidRunning = true
        LogStore.shared.log("[ctl-rapid] on action=\(control.action.label) rate=\(Int(rate))")
        rapidStep(rapidToken, down: true, phase: TouchRapidFire.phase(rate: rate))
    }
    private func rapidStep(_ token: Int, down: Bool, phase: Double) {
        guard rapidToken == token, rapidRunning else { return }
        rapidPressed = down
        if down { downAt = CACurrentMediaTime() }
        sendAll(down: down)
        DispatchQueue.main.asyncAfter(deadline: .now() + phase) {
            rapidStep(token, down: !down, phase: phase)
        }
    }
    /// (touch-rapid) Ends the loop with the button up. `immediate`: no minimum hold
    /// (removed control, edit mode, app leaving the foreground).
    private func stopRapid(immediate: Bool) {
        guard rapidRunning else { return }
        rapidRunning = false
        rapidToken &+= 1
        let wasDown = rapidPressed
        rapidPressed = false
        LogStore.shared.log("[ctl-rapid] off action=\(control.action.label)")
        guard wasDown else { return }
        if immediate { sendAll(down: false) } else { releaseAfterMinimumHold() }
    }
    /// (touch-long-press) env.MADEIRA_TOUCH_LONG_PRESS = 0: the delay is not offered and saved ones act as plain buttons.
    static var longPressEnabled: Bool { MadeiraConfig.flag("MADEIRA_TOUCH_LONG_PRESS", fallback: true) }
    /// Buttons that can take a delay: keys, mouse buttons, scroll and controller buttons. Not sticks,
    /// D-pad rollers or the keyboard button.
    static func canLongPress(_ action: ControlAction) -> Bool {
        guard longPressEnabled else { return false }
        switch action {
        case .key, .mouseLeft, .mouseRight, .mouseMiddle, .scrollUp, .scrollDown: return true
        case .pad(let name): return TouchPadAction.latchable(name)
        default: return false
        }
    }
    private var longDelay: Double? { Self.canLongPress(control.action) ? TouchLongPress.delay(control.longPress) : nil }
    @State private var long = TouchLongPress()
    /// (touch-long-press) A key or mouse button with a delay. A latched one is let go by the next
    /// touch at once; otherwise nothing is sent until the delay has passed (hold) or the lift (tap).
    private func longPress(_ down: Bool, delay: Double) {
        if down {
            if latched {
                latched = false
                if rapidRunning { stopRapid(immediate: false) } else { sendAll(down: false) }
                LogStore.shared.log("[ctl-latch] off action=\(control.action.label)")
                return
            }
            let token = long.down()
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if long.due(token) { startLongHold() }
            }
            return
        }
        switch long.up() {
        case .none: break
        case .tap:
            pressNow()
            releaseAfterMinimumHold(max(TouchLongPress.tapHold, Self.minimumHold))
            LogStore.shared.log("[ctl-long] tap action=\(control.action.label)")
        case .release:
            if latched { break }                 // Latch keeps it down until the next touch
            if rapidRunning { stopRapid(immediate: false) } else { releaseAfterMinimumHold() }
        }
    }
    private func startLongHold() {
        if m.hapticsEnabled { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        if canLatch, control.latch == true { latched = true }
        if let r = rapidRate { startRapid(r) } else { pressNow() }
        LogStore.shared.log("[ctl-long] hold action=\(control.action.label)\(latched ? " latch" : "")")
    }
    private func pressNow() {
        releaseHeldNow()                         // a release still held back from the last tap goes first
        downAt = CACurrentMediaTime()
        sendAll(down: true)
    }
    /// (touch-long-press) Forgets a touch being timed and lets go of a plain long hold. Called before
    /// releaseLatch and stopRapid, which let go of a latched or repeating one.
    private func cancelLong(_ action: ControlAction? = nil) {
        guard long.cancel(), !latched, !rapidRunning else { return }
        send(action ?? control.action, down: false)
        if let e = extraAction { send(e, down: false) }
    }
    /// (button-drag) Where the finger was at the last drag step, and the fraction of a mouse count not sent yet.
    @State private var dragLast: CGSize?
    @State private var dragCarryX = 0.0
    @State private var dragCarryY = 0.0
    /// (button-drag) env.MADEIRA_BUTTON_DRAG = 1: "Drag moves the mouse" is offered and honoured. Off by default.
    static var dragEnabled: Bool { MadeiraConfig.flag("MADEIRA_BUTTON_DRAG", fallback: true) }
    private var dragMoves: Bool {
        guard Self.dragEnabled, control.dragMouse == true else { return false }
        switch control.action { case .key, .mouseLeft, .mouseRight, .mouseMiddle: return true; default: return false }
    }
    /// (button-drag) The finger's movement since the last step becomes relative mouse motion,
    /// the same way a Look zone moves the mouse, while the button stays down.
    private func dragMouse(_ t: CGSize) {
        let last = dragLast ?? t
        dragLast = t
        let tuning = MouseTuning.current
        let k = 2 * min(3, max(0.25, control.dragSpeed ?? 1)) * tuning.speed
        dragCarryX += Double(t.width - last.width) * k
        dragCarryY += Double(t.height - last.height) * k * tuning.yFactor
        let dx = dragCarryX.rounded(.towardZero), dy = dragCarryY.rounded(.towardZero)
        dragCarryX -= dx; dragCarryY -= dy
        if dx != 0 || dy != 0 { HardwareInput.shared.postRelative(Int32(dx), Int32(dy)) }
    }
    /// A held scroll button repeats while this token is current (a release or a removed control bumps it).
    @State private var scrollToken = 0

    private var solid: Bool { TouchControlStyle.isSolid(style) }
    private var customTint: Color? { ButtonStyleOptions.color(control.tint) }
    /// Resting opacity; in edit mode never below 0.5 so a faint button can still be found and grabbed.
    private var restOpacity: Double {
        guard ButtonStyleOptions.enabled, let o = control.opacity else { return 1 }
        let v = min(1, max(0.2, o))
        return m.editing ? max(0.5, v) : v
    }
    private var diameter: CGFloat { TouchControlsModel.diameter(control) }
    private var size: CGSize { TouchControlsModel.size(control) }
    private var isStick: Bool { control.action.stickKeys != nil || control.action.isPadStick || control.action.isPadDpad8 }
    private var isSelected: Bool { m.editing && m.selected == control.id }

    /// The resting outline and the edit-mode selection ring, in the shape the
    /// control actually has.
    private var outline: AnyShape {
        switch control.action.padFace {
        case .some(.wide):    return AnyShape(RoundedRectangle(cornerRadius: size.height * 0.30))
        case .some(.capsule): return AnyShape(Capsule())
        default:              return AnyShape(Circle())
        }
    }

    /// A controller button: coloured circle (A/B/X/Y), arrow (D-pad), wide
    /// shoulder (LB/RB/LT/RT), START/SELECT pill, small L3/R3.
    @ViewBuilder private var padFace: some View {
        let a = control.action
        switch a.padFace ?? .round {
        case .round:
            Group {
                if let g = a.padGlyph {
                    Image(systemName: g)
                        .font(.system(size: size.height * 0.40, weight: .semibold))
                        .foregroundStyle(.white.opacity(isDown ? 1.0 : 0.88))
                } else {
                    Text(a.padFaceLabel)
                        .font(.system(size: size.height * (a.padFaceLabel.count > 2 ? 0.24 : 0.40), weight: .semibold))
                        .foregroundStyle(.white.opacity(isDown ? 1.0 : 0.92))
                }
            }
            .frame(width: size.width, height: size.height)
            .glassFace(GlassShape(circle: true, tint: customTint ?? a.padTint, solid: solid))
        case .small:
            Text(a.padFaceLabel)
                .font(.system(size: size.height * 0.36, weight: .semibold))
                .foregroundStyle(.white.opacity(isDown ? 1.0 : 0.85))
                .frame(width: size.width, height: size.height)
                .glassFace(GlassShape(circle: true, tint: customTint, solid: solid))
        case .wide:
            Text(a.padFaceLabel)
                .font(.system(size: size.height * 0.42, weight: .semibold))
                .foregroundStyle(.white.opacity(isDown ? 1.0 : 0.88))
                .frame(width: size.width, height: size.height)
                .glassFace(GlassShape(cornerRadius: size.height * 0.30, tint: customTint, solid: solid))
        case .capsule:
            Text(a.padFaceLabel)
                .font(.system(size: size.height * 0.40, weight: .semibold))
                .kerning(0.6)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .foregroundStyle(.white.opacity(isDown ? 1.0 : 0.85))
                .frame(width: size.width, height: size.height)
                .glassFace(GlassShape(capsule: true, tint: customTint, solid: solid))
        }
    }

    var body: some View {
        ZStack {
            if control.action.isPadStick {
                ZStack {
                    Circle().fill(.white.opacity(isDown ? 0.55 : 0.25))
                        .frame(width: diameter * 0.42, height: diameter * 0.42)
                        .offset(x: padVector.width * diameter * 0.29, y: padVector.height * diameter * 0.29)
                    Text(control.action.label).font(.caption).foregroundStyle(.white.opacity(0.8))
                }
                .frame(width: diameter, height: diameter)
                .glassFace(GlassShape(circle: true, solid: solid))
            } else if control.action.isPadDpad8 {
                Dpad8Face(sector: isDown ? TouchPadAction.dpad8Sector(x: Double(padVector.width),
                                                                      y: Double(-padVector.height)) : -1,
                          diameter: diameter)
                    .frame(width: diameter, height: diameter)
                    .glassFace(GlassShape(circle: true, tint: customTint, solid: solid))
            } else if control.action.stickKeys != nil {
                // Reuse the portrait pad's face so both look and animate the
                // same; scale it to whatever size this control was pinched to.
                // The glass goes on at the control's real size, outside the
                // scaleEffect, so it stays centred on the ring and knob.
                JoystickFace(held: isDown, dir: stickDir, alwaysExpanded: true,
                              glyph: control.action.stickGlyph, glass: false)
                    .frame(width: JoystickFace.padRadius * 2,
                           height: JoystickFace.padRadius * 2)
                    .scaleEffect(diameter / (JoystickFace.padRadius * 2))
                    .frame(width: diameter, height: diameter)
                    .glassFace(GlassShape(circle: true, solid: solid))
            } else if control.action.isPad {
                padFace
            } else {
                // The label is the glass's content (see glassFace), so it is drawn
                // on top of the glass rather than blurred underneath it.
                Text(control.action.label)
                    .font(.system(size: diameter * (control.action.label.count > 2 ? 0.22 : 0.34),
                                  weight: .medium))
                    .foregroundStyle(.white.opacity(isDown || latched ? 1.0 : 0.85))
                    .frame(width: size.width, height: size.height)
                    .glassFace(GlassShape(circle: true, tint: customTint, solid: solid))
                    .overlay(Circle().stroke(.white.opacity(latched ? 0.9 : 0), lineWidth: 2.5))
            }
        }
        .frame(width: size.width, height: size.height)
        .opacity(restOpacity)
        .overlay(outline.stroke(.white.opacity(isSelected ? 0.95
                                               : (isStick ? 0 : 0.28)),
                                lineWidth: isSelected ? 2 : 1))
        // A stick must not shrink under the thumb; only round buttons do that.
        .scaleEffect(!isStick && isDown ? 0.92 : 1.0)
        // ml890: no press animation. Pressing the on-screen Enter key killed the
        // whole process with a SwiftUI trap on com.apple.SwiftUI.AsyncRenderer
        // (DisplayList.ViewUpdater.ViewCache.commitAsyncValues) while this
        // glass control animated its press; the state change now applies at once.
        // ml646: the springy knob, same curve as the portrait pad overlay.
        .animation(.spring(response: 0.22, dampingFraction: 0.58), value: stickDir)
        .overlay(alignment: .topTrailing) {
            if isSelected && control.locked != true && !MappingPanel.higEnabled {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    m.controls.removeAll { $0.id == control.id }
                    m.selected = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(.red.opacity(0.85)))
                }
                .buttonStyle(.plain)
                .offset(x: 8, y: -8)
            }
        }
        .overlay {
            if let action = control.action.padName, !m.editing {
                TouchPadSurface(control: control.id, action: action,
                                latch: Self.padLatchEnabled && control.latch == true,
                                screen: screen,   // (hunt-touch-feel)
                                longDelay: longDelay) { vector, down in
                    padVector = vector; isDown = down
                }
            }
        }
        .onDisappear {
            if control.action.isPad { padVector = .zero; isDown = false }
            GyroTouchGate.shared.set(control.id, false)
            cancelLong()                 // (touch-long-press) nor one being timed or held
            releaseInterrupted()
            releaseLatch()
            stopRapid(immediate: true)   // (touch-rapid) nor a repeating one
            releaseHeldNow()             // never leave a key down behind a removed control
            scrollToken &+= 1            // nor a scroll repeating
        }
        // The app leaving the foreground or the screen changing must not leave a latched key down.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            cancelLong(); releaseInterrupted(); releaseLatch(); stopRapid(immediate: true)
        }
        .onChange(of: screen) { _, _ in cancelLong(); releaseLatch(); stopRapid(immediate: true) }
        .onChange(of: m.editing) { _, _ in cancelLong(); releaseInterrupted(); releaseLatch(); stopRapid(immediate: true); if control.action.isPad { padVector = .zero; isDown = false } }
        .onChange(of: screen) { _, _ in if control.action.isPad { padVector = .zero; isDown = false } }
        .onChange(of: control.action) { old, new in
            cancelLong(old)
            if rapidRunning {            // (touch-rapid) the old action's repeat ends with it up
                rapidRunning = false; rapidToken &+= 1; latched = false
                if rapidPressed { rapidPressed = false; send(old, down: false); if let e = extraAction { send(e, down: false) } }
            } else if latched { latched = false; send(old, down: false); if let e = extraAction { send(e, down: false) } }
            if old.isPad || new.isPad { padVector = .zero; isDown = false }
        }
        .onChange(of: control.rapid) { _, _ in cancelLong(); releaseLatch(); stopRapid(immediate: true) }
        .onChange(of: control.longPress) { _, _ in cancelLong(); releaseLatch(); stopRapid(immediate: true) }
        // A gyro button never stays on behind edit mode or a changed action.
        .onChange(of: m.editing) { _, _ in GyroTouchGate.shared.set(control.id, false) }
        .onChange(of: control.action) { _, _ in GyroTouchGate.shared.set(control.id, false) }
        .position(x: CGFloat(control.nx) * screen.width,
                  y: CGFloat(control.ny) * screen.height)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if m.editing {
                        m.selected = control.id
                        guard control.locked != true, let i = m.index(of: control.id) else { return }
                        // (hunt-game-fingers) A cancelled drag has no onEnded: a drag from another point starts anew.
                        if HuntGameFingers.on, dragStart != v.startLocation { dragStart = v.startLocation; dragBase = nil }
                        if dragBase == nil { dragBase = CGPoint(x: control.nx, y: control.ny) }
                        let b = dragBase ?? .zero
                        m.controls[i].nx = min(max(b.x + Double(v.translation.width  / screen.width),  0.03), 0.97)
                        m.controls[i].ny = min(max(b.y + Double(v.translation.height / screen.height), 0.03), 0.97)
                    } else if TouchPadRelease.on, UIApplication.shared.applicationState != .active {
                        // The app is being left: a drag step now would press again with no lift to follow.
                    } else if let q = control.action.stickKeys {
                        isDown = true
                        applyStick(snap(v.translation), q)
                    } else if !isDown {
                        isDown = true
                        press(true)
                        if dragMoves {
                            dragLast = v.translation; dragCarryX = 0; dragCarryY = 0
                            LogStore.shared.log("[ctl-button-drag] down action=\(control.action.label)")
                        }
                    } else if dragMoves {
                        dragMouse(v.translation)
                    }
                }
                .onEnded { _ in
                    dragBase = nil; dragStart = nil
                    if m.editing {
                        guard let i = m.index(of: control.id) else { return }
                        if m.snapToGrid {
                            let step: Double = 0.02
                            let snappedX = (m.controls[i].nx / step).rounded() * step
                            let snappedY = (m.controls[i].ny / step).rounded() * step
                            m.controls[i].nx = min(max(snappedX, 0.03), 0.97)
                            m.controls[i].ny = min(max(snappedY, 0.03), 0.97)
                        }
                    } else if let q = control.action.stickKeys {
                        applyStick(-1, q)          // release every held direction
                        isDown = false
                    } else if isDown {
                        isDown = false
                        dragLast = nil
                        press(false)
                    }
                },
            including: control.action.isPad && !m.editing ? .subviews : .all
        )
    }

    /// 8-way snap. Screen y grows downward, so measure clockwise from "up".
    private func snap(_ t: CGSize) -> Int {
        let d = (t.width * t.width + t.height * t.height).squareRoot()
        if d < diameter * 0.22 { return -1 }        // deadzone scales with the control
        var a = atan2(t.width, -t.height) * 180 / .pi
        if a < 0 { a += 360 }
        return Int((a + 22.5) / 45.0) % 8
    }

    private func stickKeys(_ d: Int, _ q: [Int32]) -> [Int32] {
        switch d {
        case 0: return [q[0]]
        case 1: return [q[0], q[1]]
        case 2: return [q[1]]
        case 3: return [q[2], q[1]]
        case 4: return [q[2]]
        case 5: return [q[2], q[3]]
        case 6: return [q[3]]
        case 7: return [q[0], q[3]]
        default: return []
        }
    }

    /// Release what is no longer held, press what newly is. A blanket
    /// release/re-press would make a held direction stutter as the thumb
    /// wanders inside one sector.
    private func applyStick(_ next: Int, _ q: [Int32]) {
        guard next != stickDir else { return }
        let old = Set(stickKeys(stickDir, q)), new = Set(stickKeys(next, q))
        let owner = control.id.uuidString   // (hunt2-shared-holds)
        for vk in old.subtracting(new) { SharedHolds.key(vk, false, by: owner) }
        for vk in new.subtracting(old) { SharedHolds.key(vk, true, by: owner) }
        if stickDir == -1, next != -1, TouchControlsModel.shared.hapticsEnabled {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        stickDir = next
    }

    /// Haptic on the DOWN edge only — a held movement key would otherwise buzz
    /// continuously for as long as you walk.
    ///
    /// A key or mouse button stays down for at least `minimumHold`. A quick tap
    /// otherwise put its press and its release into the same input drain, and a
    /// game that reads key state once a frame (GetAsyncKeyState, DirectInput's
    /// device state, many engines' input polling) never saw the key down: the tap
    /// buzzed but did nothing, and only a long hold registered (0.2.0 reports).
    private func press(_ down: Bool) {
        if control.gyroHold == true, MadeiraConfig.flag("MADEIRA_GYRO_BUTTONS") {
            GyroTouchGate.shared.set(control.id, down)
        }
        if down && TouchControlsModel.shared.hapticsEnabled {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        switch control.action {
        case .scrollUp, .scrollDown:
            scrollToken &+= 1
            if down {
                send(control.action, down: true)      // one notch a tap
                scrollRepeat(scrollToken, after: longDelay ?? 0.4)   // (touch-long-press) or the button's own delay
            }
        case .key, .mouseLeft, .mouseRight, .mouseMiddle:
            if let d = longDelay { longPress(down, delay: d); return }   // (touch-long-press)
            if canLatch, control.latch == true {
                guard down else { return }         // the lift does nothing; the next tap lets go
                latched.toggle()
                if let r = rapidRate {             // (touch-rapid) Latch + Rapid fire: tap starts, tap stops
                    if latched { startRapid(r) } else { stopRapid(immediate: false) }
                } else {
                    sendAll(down: latched)
                }
                LogStore.shared.log("[ctl-latch] \(latched ? "on" : "off") action=\(control.action.label)")
                return
            }
            if let r = rapidRate {                 // (touch-rapid) repeats while the finger is down
                if down { startRapid(r) } else { stopRapid(immediate: false) }
                return
            }
            if down {
                releaseHeldNow()         // a new tap while the last one is held back: release it first
                downAt = CACurrentMediaTime()
                sendAll(down: true)
                return
            }
            releaseAfterMinimumHold()
        case .keyboardToggle:
            if down { MetalBackedView.toggleKeyboard() }
        case .none, .joystickWASD, .joystickArrows:
            break                                              // sticks drive themselves
        case .pad:
            break     // TouchPadSurface owns pad presses and cancellation.
        }
    }

    private func send(_ action: ControlAction, down: Bool) {
        let owner = control.id.uuidString   // (hunt2-shared-holds)
        switch action {
        case .key(let vk):
            SharedHolds.key(vk, down, by: owner)
        case .mouseLeft:
            SharedHolds.button(MouseTuning.current.swapped(down ? 0x0002 : 0x0004), down, by: owner)   // LEFTDOWN / LEFTUP
        case .mouseRight:
            SharedHolds.button(MouseTuning.current.swapped(down ? 0x0008 : 0x0010), down, by: owner)   // RIGHTDOWN / RIGHTUP
        case .mouseMiddle:
            SharedHolds.button(down ? 0x0020 : 0x0040, down, by: owner)   // MIDDLEDOWN / MIDDLEUP
        case .scrollUp, .scrollDown:
            if down { SessionInput.pointer(0, 0, 0x0800, action.wheelDelta) }   // one WHEEL notch
        default:
            break
        }
    }

    /// While a scroll button stays down, another notch every 0.1 s after `delay`.
    private func scrollRepeat(_ token: Int, after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard scrollToken == token else { return }
            send(control.action, down: true)
            scrollRepeat(token, after: 0.1)
        }
    }

    /// Lets go of the current press once it has been down for `minimumHold`.
    private func releaseAfterMinimumHold(_ minimum: Double = TouchControlButton.minimumHold) {
        let left = minimum - (CACurrentMediaTime() - downAt)
        guard left > 0 else { sendAll(down: false); return }
        let token = holdToken &+ 1
        holdToken = token; heldAction = control.action
        DispatchQueue.main.asyncAfter(deadline: .now() + left) {
            // A newer press (or a removed control) has already sent this release.
            guard holdToken == token, let action = heldAction else { return }
            heldAction = nil
            send(action, down: false)
            if let e = extraAction { send(e, down: false) }
        }
    }

    /// Sends a release that is being held back, at once; the delayed one then
    /// finds its token stale and does nothing.
    private func releaseHeldNow() {
        guard let action = heldAction else { return }
        heldAction = nil
        holdToken &+= 1
        send(action, down: false)
        if let e = extraAction { send(e, down: false) }
    }

    /// Lets go of a press whose lift never comes: SwiftUI does not call onEnded for a gesture it
    /// cancels (the menu removed the control, or the app is being left).
    private func releaseInterrupted() {
        guard TouchPadRelease.on, isDown, !control.action.isPad else { return }
        isDown = false
        dragLast = nil
        scrollToken &+= 1
        if control.gyroHold == true { GyroTouchGate.shared.set(control.id, false) }
        if let q = control.action.stickKeys { applyStick(-1, q); return }
        switch control.action {
        case .key, .mouseLeft, .mouseRight, .mouseMiddle:
            // Latched and repeating buttons have their own release.
            if !(canLatch && control.latch == true), rapidRate == nil { sendAll(down: false) }
        default:
            break
        }
    }

    /// Lets go of a latched button (removed control, edit mode, layout change).
    private func releaseLatch() {
        guard latched else { return }
        latched = false
        if rapidRunning { stopRapid(immediate: true) } else { sendAll(down: false) }
        LogStore.shared.log("[ctl-latch] off (released) action=\(control.action.label)")
    }

    /// The shortest press a touch key or mouse button sends:
    /// `env.MADEIRA_TOUCH_KEY_MIN_HOLD_MS` in milliseconds (0 to 500; a game's
    /// own config can set it), 60 ms by default, about two frames at 30 fps.
    /// 0: a release is sent the moment the finger lifts, as before. Returned in
    /// seconds. The session's environment comes first: it already holds
    /// madeira.cfg's value with the game's own line exported over it.
    static var minimumHold: Double {
        let raw = getenv("MADEIRA_TOUCH_KEY_MIN_HOLD_MS").map { String(cString: $0) }
            ?? MadeiraConfig.get("env.MADEIRA_TOUCH_KEY_MIN_HOLD_MS")
        let ms = raw.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 60
        return Double(min(max(ms, 0), 500)) / 1000
    }
}

/// ml645 — the mapping panel. Shown for the selected control in edit mode.
struct MappingPanel: View {
    let control: TouchControl
    let screen: CGSize
    @ObservedObject private var m = TouchControlsModel.shared
    @ObservedObject private var library = LibraryModel.shared
    @State private var tab: Int                   // 0 keyboard, 1 controller, 2 mouse
    @State private var resizeDiameter: CGFloat?
    @State private var speedDraft: Double = 1
    @State private var stickSpeedDraft: Double = 1
    /// (button-size-tools) The typed size dialog.
    @State private var askSize = false
    @State private var sizeText = ""

    init(control: TouchControl, screen: CGSize) {
        self.control = control
        self.screen = screen
        _tab = State(initialValue: control.action.isMouseAction ? 2 : 0)
        hig = Self.higEnabled
    }

    /// The panel in Apple's type styles with 44 pt rows, a Delete Button row and one scrolling
    /// page (env.MADEIRA_CONTROL_PANEL_HIG = 0 keeps the compact panel below, as it was).
    private let hig: Bool   // read once when the panel opens
    static var higEnabled: Bool { MadeiraConfig.flag("MADEIRA_CONTROL_PANEL_HIG") }

    var body: some View {
        if hig { higBody } else { classicBody }
    }

    private var higBody: some View {
        ScrollView {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Picker("Input", selection: $tab) {
                        Text("Keyboard").tag(0)
                        Text("Controller").tag(1)
                        Text("Mouse").tag(2)
                    }
                    .pickerStyle(.segmented)
                    Button {
                        if let i = m.index(of: control.id) { m.controls[i].locked = control.locked == true ? nil : true }
                    } label: {
                        Image(systemName: control.locked == true ? "lock.fill" : "lock.open")
                            .font(.body)
                            .foregroundStyle(control.locked == true ? Color.primary : Color.secondary)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(control.locked == true ? "Unlock control" : "Lock control")
                }
                .padding(.horizontal, 10).padding(.top, 6)
                HStack(spacing: 8) {
                    Text("Size").font(.subheadline)
                    Slider(value: Binding(get: { control.scale }, set: { value in
                        if let i = m.index(of: control.id), m.controls[i].locked != true {
                            m.controls[i].scale = value
                        }
                    }), in: 0.5...3.0, onEditingChanged: { resizing in
                        if resizing {
                            if resizeDiameter == nil { resizeDiameter = TouchControlsModel.diameter(control) }
                        } else if resizeDiameter != nil {
                            DispatchQueue.main.async { resizeDiameter = nil }
                        }
                    })
                        .id(control.id)
                        .disabled(control.locked == true)
                        .accessibilityLabel("Control size")
                        .accessibilityValue("\(Int(control.scale * 100)) percent")
                    Text("\(Int(control.scale * 100))%")
                        .font(.subheadline.monospacedDigit())
                        .frame(width: 52, alignment: .trailing)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                if Self.sizeToolsEnabled { sizeTools.padding(.horizontal, 12).frame(minHeight: 44) }
                Divider()
                LayerButtons { mv in if let i = m.index(of: control.id) { mv.apply(&m.controls, i) } }
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                if control.locked != true {
                    Button(role: .destructive) {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        m.controls.removeAll { $0.id == control.id }
                        m.selected = nil
                    } label: {
                        Text("Delete Button")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.red))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                }
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    optionsSection
                    (tab == 0 ? AnyView(keyboardTab) : tab == 1 ? AnyView(controllerTab) : AnyView(mouseTab))
                }
                .padding(10)
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .frame(width: layout.size.width, height: layout.size.height)
        .background(GlassShape())
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.18), lineWidth: 1))
        .contentShape(Rectangle())
        .position(layout.center)
    }

    private var classicBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                tabButton(0, "keyboard")
                tabButton(1, "gamecontroller")
                tabButton(2, "computermouse", label: "Mouse")
                Button {
                    if let i = m.index(of: control.id) { m.controls[i].locked = control.locked == true ? nil : true }
                } label: {
                    Image(systemName: control.locked == true ? "lock.fill" : "lock.open")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(.white.opacity(control.locked == true ? 1.0 : 0.38))
                        .frame(width: 44, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(control.locked == true ? "Unlock control" : "Lock control")
            }
            HStack(spacing: 8) {
                Text("Size").font(.system(size: 12))
                Slider(value: Binding(get: { control.scale }, set: { value in
                    if let i = m.index(of: control.id), m.controls[i].locked != true {
                        m.controls[i].scale = value
                    }
                }), in: 0.5...3.0, onEditingChanged: { resizing in
                    if resizing {
                        if resizeDiameter == nil { resizeDiameter = TouchControlsModel.diameter(control) }
                    } else if resizeDiameter != nil {
                        // Let the slider finish tracking before the panel moves.
                        DispatchQueue.main.async { resizeDiameter = nil }
                    }
                })
                    .id(control.id)
                    .disabled(control.locked == true)
                    .accessibilityLabel("Control size")
                    .accessibilityValue("\(Int(control.scale * 100)) percent")
                Text("\(Int(control.scale * 100))%")
                    .font(.system(size: 12).monospacedDigit())
                    .frame(width: 42, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .foregroundStyle(.white)
            if Self.sizeToolsEnabled {
                sizeTools.padding(.horizontal, 12).frame(minHeight: 36).foregroundStyle(.white)
            }
            Rectangle().fill(.white.opacity(0.15)).frame(height: 1)
            LayerButtons { mv in if let i = m.index(of: control.id) { mv.apply(&m.controls, i) } }
                .padding(.horizontal, 10)
            Rectangle().fill(.white.opacity(0.15)).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    optionsSection
                    (tab == 0 ? AnyView(keyboardTab) : tab == 1 ? AnyView(controllerTab) : AnyView(mouseTab))
                }
                .padding(10)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .background(GlassShape())
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.18), lineWidth: 1))
        // Panel gaps must not dismiss the selection beneath them: the editor's
        // dismissal area leaves the panel out (MappingPanel.frame). No tap gesture
        // of its own here; on iOS 26 one took taps from the panel's buttons.
        .contentShape(Rectangle())
        .position(layout.center)
    }

    // MARK: (button-size-tools) exact size, same size as another button, duplicate

    /// env.MADEIRA_BUTTON_SIZE_TOOLS = 1: a typed size, "Same size as" and Duplicate under the Size
    /// slider. Off by default; nothing about a layout changes until one is used.
    static var sizeToolsEnabled: Bool { MadeiraConfig.flag("MADEIRA_BUTTON_SIZE_TOOLS", fallback: true) }

    private var sizeTools: some View {
        HStack(spacing: 8) {
            Button {
                sizeText = String(Int((control.scale * 100).rounded()))
                askSize = true
            } label: {
                Label("Type size", systemImage: "number")
                    .font(hig ? .subheadline : .system(size: 12))
            }
            .buttonStyle(.plain)
            .disabled(control.locked == true)
            Spacer()
            Menu {
                let others = m.controls.filter { $0.id != control.id }
                ForEach(others) { o in
                    Button("\(o.action.label)  \(Int((o.scale * 100).rounded()))%") { setScale(o.scale, log: "same-as") }
                }
                if !others.isEmpty {
                    Divider()
                    Button("Give every button this size") {
                        let v = control.scale
                        for i in m.controls.indices where m.controls[i].locked != true { m.controls[i].scale = v }
                        LogStore.shared.log("[ctl-size-tools] all=\(Int(v * 100))%")
                    }
                }
            } label: {
                Label("Same size as", systemImage: "equal.square")
                    .font(hig ? .subheadline : .system(size: 12))
            }
            .disabled(control.locked == true || m.controls.count < 2)
            Button {
                guard let i = m.index(of: control.id) else { return }
                var copy = m.controls[i]
                copy.id = UUID()
                copy.locked = nil
                copy.nx = min(max(copy.nx + 0.06, 0.03), 0.97)
                copy.ny = min(max(copy.ny + (copy.nx >= 0.97 ? 0.08 : 0), 0.03), 0.97)
                m.controls.append(copy)
                m.selected = copy.id
                LogStore.shared.log("[ctl-size-tools] duplicate action=\(copy.action.label)")
            } label: {
                Image(systemName: "plus.square.on.square")
                    .font(hig ? .body : .system(size: 14))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Duplicate button")
        }
        .alert("Button size", isPresented: $askSize) {
            TextField("Percent", text: $sizeText).keyboardType(.numberPad)
            Button("Set") {
                let digits = sizeText.filter(\.isNumber)
                if let n = Int(digits) { setScale(Double(min(max(n, 50), 300)) / 100, log: "typed") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("50 to 300 percent.")
        }
    }

    private func setScale(_ v: Double, log how: String) {
        guard let i = m.index(of: control.id), m.controls[i].locked != true else { return }
        m.controls[i].scale = min(max(v, 0.5), 3.0)
        LogStore.shared.log("[ctl-size-tools] \(how)=\(Int((v * 100).rounded()))%")
    }

    /// Captions: the system's secondary label colour (the panel is dark), not white at 45%.
    private var captionStyle: AnyShapeStyle { hig ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white.opacity(0.45)) }

    struct Placement { var center: CGPoint; var size: CGSize }

    /// Where the panel for `control` sits at rest, for the editor's dismissal area.
    static func frame(control: TouchControl, screen: CGSize) -> CGRect {
        let p = placement(control: control, screen: screen, radius: TouchControlsModel.diameter(control) / 2)
        return CGRect(x: p.center.x - p.size.width / 2, y: p.center.y - p.size.height / 2,
                      width: p.size.width, height: p.size.height)
    }

    /// ml646: the panel must NEVER sit under the control it is editing.
    ///
    /// The old version only tried below/above and then clamped, which on a
    /// 390pt-tall landscape phone silently put the panel right on top of any
    /// control near the middle: 240 of panel + 64 of control + gaps does not fit
    /// in 390 either way, so the clamp was the only thing deciding placement.
    ///
    /// Try each side in turn, at shrinking sizes, and take the first that fits
    /// on the screen along the axis it separates on. Clamping the OTHER axis is
    /// then always safe — below/above are separated vertically, so no horizontal
    /// clamp can reintroduce an overlap, and vice versa.
    private var layout: Placement {
        Self.placement(control: control, screen: screen,
                       radius: (resizeDiameter ?? TouchControlsModel.diameter(control)) / 2)
    }

    static func placement(control: TouchControl, screen: CGSize, radius r: CGFloat) -> Placement {
        let cx = CGFloat(control.nx) * screen.width
        let cy = CGFloat(control.ny) * screen.height
        let gap: CGFloat = 14, edge: CGFloat = 8

        // The type-styled panel scrolls, so it keeps beside-the-button placement at these sizes.
        let sizes = higEnabled
            ? [CGSize(width: 340, height: 300), CGSize(width: 300, height: 240), CGSize(width: 264, height: 190)]
            : [CGSize(width: 340, height: 236), CGSize(width: 300, height: 196), CGSize(width: 264, height: 164)]
        for size in sizes {
            let clampX = min(max(cx, size.width  / 2 + edge), screen.width  - size.width  / 2 - edge)
            let clampY = min(max(cy, size.height / 2 + edge), screen.height - size.height / 2 - edge)
            if cy + r + gap + size.height <= screen.height - edge {
                return Placement(center: CGPoint(x: clampX, y: cy + r + gap + size.height / 2), size: size)
            }
            if cy - r - gap - size.height >= edge {
                return Placement(center: CGPoint(x: clampX, y: cy - r - gap - size.height / 2), size: size)
            }
            if cx + r + gap + size.width <= screen.width - edge {
                return Placement(center: CGPoint(x: cx + r + gap + size.width / 2, y: clampY), size: size)
            }
            if cx - r - gap - size.width >= edge {
                return Placement(center: CGPoint(x: cx - r - gap - size.width / 2, y: clampY), size: size)
            }
        }
        // Nothing fits alongside — smallest panel, corner furthest from the
        // control, so it still cannot cover it.
        let size = sizes[2]
        return Placement(
            center: CGPoint(x: cx < screen.width  / 2 ? screen.width  - size.width  / 2 - edge
                                                      : size.width  / 2 + edge,
                            y: cy < screen.height / 2 ? screen.height - size.height / 2 - edge
                                                      : size.height / 2 + edge),
            size: size)
    }

    private func tabButton(_ i: Int, _ icon: String, label: String? = nil) -> some View {
        Button { tab = i } label: {
            Image(systemName: icon)                       // stroke, not filled
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(.white.opacity(tab == i ? 1.0 : 0.38))
                .frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label ?? (i == 0 ? "Keyboard" : "Controller"))
    }

    // ---- catalogues ----
    private var letters: [(String, ControlAction)] {
        (0x41...0x5A).map { (String(UnicodeScalar(UInt8($0))), ControlAction.key(Int32($0))) }
    }
    private var digits: [(String, ControlAction)] {
        (0x30...0x39).map { (String(UnicodeScalar(UInt8($0))), ControlAction.key(Int32($0))) }
    }
    private var fkeys: [(String, ControlAction)] {
        (0...11).map { ("F\($0 + 1)", ControlAction.key(Int32(0x70 + $0))) }
    }
    private var numpad: [(String, ControlAction)] {
        (0...9).map { ("N\($0)", ControlAction.key(Int32(0x60 + $0))) }
        + [("N*", .key(0x6A)), ("N+", .key(0x6B)), ("N−", .key(0x6D)),
           ("N.", .key(0x6E)), ("N/", .key(0x6F))]
    }

    /// Per-button options above the action pages. Not for controller-pad buttons (the pad
    /// surface owns those presses).
    @ViewBuilder private var optionsSection: some View {
        if hasButtonOptions {
            VStack(alignment: .leading, spacing: 4) {
                Text("Button options")
                    .font(hig ? .footnote.weight(.semibold) : .system(size: 10, weight: .semibold))
                    .foregroundStyle(captionStyle)
                if ButtonStyleOptions.enabled, control.action.stickKeys == nil, !control.action.isPadStick {
                    HStack {
                        Text("Opacity").font(hig ? .subheadline : .system(size: 12))
                        Slider(value: Binding(get: { control.opacity ?? 1 },
                                              set: { v in if let i = m.index(of: control.id) { m.controls[i].opacity = v >= 0.98 ? nil : v } }),
                               in: 0.2...1)
                    }
                    .frame(minHeight: hig ? 44 : 0)
                    HStack(spacing: 8) {
                        Text("Colour").font(hig ? .subheadline : .system(size: 12))
                        Spacer()
                        Button { if let i = m.index(of: control.id) { m.controls[i].tint = nil } } label: {
                            Image(systemName: control.tint == nil ? "circle.slash.fill" : "circle.slash")
                                .frame(width: 26, height: 26)
                        }.buttonStyle(.plain).accessibilityLabel("Default colour")
                        ForEach(ButtonStyleOptions.swatches, id: \.hex) { sw in
                            Button { if let i = m.index(of: control.id) { m.controls[i].tint = sw.hex } } label: {
                                Circle().fill(ButtonStyleOptions.color(sw.hex) ?? .gray)
                                    .frame(width: 22, height: 22)
                                    .overlay(Circle().stroke(.white, lineWidth: control.tint == sw.hex ? 2 : 0))
                                    .frame(width: 26, height: 26)
                            }.buttonStyle(.plain).accessibilityLabel(sw.name)
                        }
                    }
                    .frame(minHeight: hig ? 44 : 0)
                }
                if TouchControlButton.padLatchEnabled, let n = control.action.padName, TouchPadAction.latchable(n) {
                    optionToggle("Latch (tap on, tap off)", control.latch ?? false) { on in
                        if let i = m.index(of: control.id) { m.controls[i].latch = on ? true : nil }
                    }
                }
                if TouchControlButton.latchEnabled {
                    switch control.action {
                    case .key, .mouseLeft, .mouseRight, .mouseMiddle:
                        optionToggle("Latch (tap on, tap off)", control.latch ?? false) { on in
                            if let i = m.index(of: control.id) { m.controls[i].latch = on ? true : nil }
                        }
                        HStack {
                            Text("Also press").font(hig ? .subheadline : .system(size: 12))
                            Spacer()
                            Menu {
                                Button("None") { if let i = m.index(of: control.id) { m.controls[i].extra = nil } }
                                ForEach([("Shift", ControlAction.key(0x10)), ("Ctrl", .key(0x11)), ("Alt", .key(0x12)),
                                         ("Space", .key(0x20)), ("L click", .mouseLeft), ("R click", .mouseRight)], id: \.0) { item in
                                    Button(item.0) { if let i = m.index(of: control.id) { m.controls[i].extra = item.1 } }
                                }
                            } label: {
                                Text(control.extra.map { $0.label } ?? "None").font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(Capsule().fill(.white.opacity(0.15)))
                            }
                        }
                        .frame(minHeight: hig ? 44 : 0)
                    default: EmptyView()
                    }
                }
                if TouchControlButton.dragEnabled {
                    switch control.action {
                    case .key, .mouseLeft, .mouseRight, .mouseMiddle:
                        optionToggle("Drag moves the mouse", control.dragMouse ?? false) { on in
                            if let i = m.index(of: control.id) { m.controls[i].dragMouse = on ? true : nil }
                        }
                        if control.dragMouse == true {
                            HStack {
                                Text("Drag speed").font(hig ? .subheadline : .system(size: 12))
                                Slider(value: Binding(get: { control.dragSpeed ?? 1 },
                                                      set: { v in if let i = m.index(of: control.id) { m.controls[i].dragSpeed = abs(v - 1) < 0.02 ? nil : v } }),
                                       in: 0.25...3)
                                Text("\(Int(((control.dragSpeed ?? 1) * 100).rounded()))%")
                                    .font(hig ? .subheadline.monospacedDigit() : .system(size: 12).monospacedDigit())
                                    .frame(width: 44, alignment: .trailing)
                            }
                            .frame(minHeight: hig ? 44 : 0)
                            Text("Hold the button and slide your finger: the button stays pressed while the mouse moves.")
                                .font(hig ? .caption : .system(size: 10))
                                .foregroundStyle(captionStyle)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    default: EmptyView()
                    }
                }
                if TouchControlButton.rapidEnabled {
                    switch control.action {
                    case .key, .mouseLeft, .mouseRight, .mouseMiddle:
                        optionToggle("Rapid fire (hold repeats)", TouchRapidFire.rate(control.rapid) != nil) { on in
                            if let i = m.index(of: control.id) { m.controls[i].rapid = on ? TouchRapidFire.defaultRate : nil }
                        }
                        if let r = TouchRapidFire.rate(control.rapid) {
                            HStack {
                                Text("Presses a second").font(hig ? .subheadline : .system(size: 12))
                                Slider(value: Binding(get: { r },
                                                      set: { v in if let i = m.index(of: control.id) { m.controls[i].rapid = v.rounded() } }),
                                       in: TouchRapidFire.minRate...TouchRapidFire.maxRate, step: 1)
                                Text("\(Int(r))")
                                    .font(hig ? .subheadline.monospacedDigit() : .system(size: 12).monospacedDigit())
                                    .frame(width: 44, alignment: .trailing)
                            }
                            .frame(minHeight: hig ? 44 : 0)
                            Text("Holding the button presses it again and again. With Latch on, one tap starts it and the next tap stops it.")
                                .font(hig ? .caption : .system(size: 10))
                                .foregroundStyle(captionStyle)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    default: EmptyView()
                    }
                }
                if TouchControlButton.canLongPress(control.action) { longPressRow }
                if MadeiraConfig.flag("MADEIRA_GYRO_BUTTONS"), !control.action.isPad, !control.action.isPadStick,
                   control.action.stickKeys == nil {
                    optionToggle("Gyro button (hold to aim)", control.gyroHold ?? false) { on in
                        if let i = m.index(of: control.id) { m.controls[i].gyroHold = on ? true : nil }
                    }
                }
            }
        }
    }

    /// (touch-long-press) The delay slider; all the way left is Off.
    @ViewBuilder private var longPressRow: some View {
        let delay = TouchLongPress.delay(control.longPress)
        let shown = delay.map { String(format: "%.2f s", $0) } ?? "Off"
        let scrolls = control.action == .scrollUp || control.action == .scrollDown
        let note: LocalizedStringKey = scrolls
            ? "A tap scrolls once. Hold this long and it keeps scrolling."
            : "A quick tap sends one short press when you lift. Hold this long and it becomes a held press. Latch and Rapid fire start at the long press too."
        HStack {
            Text("Long press delay").font(hig ? .subheadline : .system(size: 12))
            Slider(value: Binding<Double>(get: { delay ?? 0 }, set: { v in setLongPress(v) }),
                   in: 0...TouchLongPress.maxDelay, step: TouchLongPress.step)
                .accessibilityLabel("Long press delay")
                .accessibilityValue(shown)
            Text(shown)
                .font(hig ? .subheadline.monospacedDigit() : .system(size: 12).monospacedDigit())
                .frame(width: 52, alignment: .trailing)
        }
        .frame(minHeight: hig ? 44 : 0)
        if delay != nil {
            Text(note)
                .font(hig ? .caption : .system(size: 10))
                .foregroundStyle(captionStyle)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    private func setLongPress(_ seconds: Double) {
        guard let i = m.index(of: control.id) else { return }
        m.controls[i].longPress = TouchLongPress.delay((seconds * 20).rounded() / 20)
    }

    /// Whether any option below would show (no empty header when every switch is off).
    private var hasButtonOptions: Bool {
        let a = control.action
        if a == .keyboardToggle { return false }
        let style = ButtonStyleOptions.enabled && a.stickKeys == nil && !a.isPadStick
        var latch = false
        switch a { case .key, .mouseLeft, .mouseRight, .mouseMiddle: latch = TouchControlButton.latchEnabled; default: break }
        if let n = a.padName, TouchPadAction.latchable(n) { latch = TouchControlButton.padLatchEnabled }
        let gyro = MadeiraConfig.flag("MADEIRA_GYRO_BUTTONS") && !a.isPad && !a.isPadStick && a.stickKeys == nil
        var drag = false
        switch a { case .key, .mouseLeft, .mouseRight, .mouseMiddle: drag = TouchControlButton.dragEnabled; default: break }
        var rapid = false
        switch a { case .key, .mouseLeft, .mouseRight, .mouseMiddle: rapid = TouchControlButton.rapidEnabled; default: break }
        return style || latch || gyro || drag || rapid || TouchControlButton.canLongPress(a)
    }

    private func optionToggle(_ title: String, _ on: Bool, _ set: @escaping (Bool) -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { on }, set: set))
            .font(hig ? .subheadline : .system(size: 12))
            .frame(minHeight: hig ? 44 : 0)
    }

    private var keyboardTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            if GamepadInput.keyboardMouseAvailable, !control.action.isPad, control.action != .none, control.action != .keyboardToggle {
                bindingSection
            }
            section("Sticks & special", [
                ("WASD", .joystickWASD), ("Arrows", .joystickArrows),
                ("Keyboard", .keyboardToggle), ("None", .none),
            ])
            section("Letters", letters)
            section("Numbers", digits)
            section("Function", fkeys)
            section("Modifiers & editing", [
                ("Esc", .key(0x1B)), ("Tab", .key(0x09)), ("Caps", .key(0x14)),
                ("Shift", .key(0x10)), ("Ctrl", .key(0x11)), ("Alt", .key(0x12)),
                ("Space", .key(0x20)), ("Enter", .key(0x0D)), ("Bksp", .key(0x08)),
                ("Win", .key(0x5B)),
            ])
            section("Navigation", [
                ("←", .key(0x25)), ("↑", .key(0x26)), ("→", .key(0x27)), ("↓", .key(0x28)),
                ("Ins", .key(0x2D)), ("Del", .key(0x2E)), ("Home", .key(0x24)),
                ("End", .key(0x23)), ("PgUp", .key(0x21)), ("PgDn", .key(0x22)),
            ])
            section("Symbols", [
                ("-", .key(0xBD)), ("=", .key(0xBB)), ("[", .key(0xDB)), ("]", .key(0xDD)),
                ("\\", .key(0xDC)), (";", .key(0xBA)), ("'", .key(0xDE)), (",", .key(0xBC)),
                (".", .key(0xBE)), ("/", .key(0xBF)), ("`", .key(0xC0)),
            ])
            section("Numpad", numpad)
        }
    }

    private var mouseTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            section("Mouse", [
                ("L click", .mouseLeft), ("R click", .mouseRight), ("M click", .mouseMiddle),
                ("Scroll up", .scrollUp), ("Scroll down", .scrollDown),
            ])
            if let game = library.activeEntry, library.current != nil {
                mouseSettings(game)
            }
        }
    }

    /// The running game's Controls > Mouse settings: the same LibraryEntry fields (and so the
    /// same env.MADEIRA_MOUSE_* lines) that Game details > Controls > Mouse writes.
    private func mouseSettings(_ game: LibraryEntry) -> some View {
        func store(_ change: (inout LibraryEntry) -> Void) {
            guard var e = library.activeEntry else { return }
            // (hunt2-page-save) The stored entry has what was chosen in this session (Screen effects, Smooth motion, Aspect); this copy does not.
            if GamePageSave.on, var stored = library.entries.first(where: { $0.id == e.id }) {
                change(&stored); library.save(stored); change(&e); library.activeEntry = e
                return
            }
            change(&e)
            // A Dock start from Settings is no library entry: saving it would add one.
            if !GamePageCurrent.on || library.entries.contains(where: { $0.id == e.id }) { library.save(e) }
            library.activeEntry = e
        }
        func speedRow(_ title: String, _ draft: Binding<Double>, _ commit: @escaping (Double?) -> Void) -> some View {
            HStack(spacing: 8) {
                Text(title).font(hig ? .footnote : .system(size: 12)).frame(width: 96, alignment: .leading)
                Slider(value: draft, in: 0.25...3, step: 0.05) { editing in
                    if !editing { commit(abs(draft.wrappedValue - 1) < 0.01 ? nil : draft.wrappedValue) }
                }
                Text("\(Int((draft.wrappedValue * 100).rounded()))%")
                    .font(hig ? .footnote.monospacedDigit() : .system(size: 12).monospacedDigit()).frame(width: hig ? 48 : 42, alignment: .trailing)
            }
            .frame(minHeight: hig ? 44 : 0)
        }
        func toggleRow(_ title: String, _ on: Bool, _ set: @escaping (Bool) -> Void) -> some View {
            Toggle(title, isOn: Binding(get: { on }, set: set))
                .font(hig ? .subheadline : .system(size: 12))
                .frame(minHeight: hig ? 44 : 0)
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text("This game's mouse settings")
                .font(hig ? .footnote.weight(.semibold) : .system(size: 10, weight: .semibold))
                .foregroundStyle(captionStyle)
            speedRow("Mouse speed", $speedDraft) { v in store { $0.mouseSpeed = v } }
            speedRow("Stick speed", $stickSpeedDraft) { v in store { $0.stickMouseSpeed = v } }
            toggleRow("Invert Y", game.mouseInvertY ?? false) { v in store { $0.mouseInvertY = v ? true : nil } }
            toggleRow("Swap left and right", game.mouseSwapButtons ?? false) { v in store { $0.mouseSwapButtons = v ? true : nil } }
            Text("Applies next time the game starts.")
                .font(hig ? .footnote : .system(size: 10))
                .foregroundStyle(captionStyle)
        }
        .foregroundStyle(.white)
        .onAppear {
            speedDraft = game.mouseSpeed ?? 1
            stickSpeedDraft = game.stickMouseSpeed ?? 1
        }
    }

    private var controllerTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Controller controls feed XInput player 1. LS and RS are analogue sticks; "
                 + "LT and RT are full-press triggers. Touch and physical controls can be used together.")
                .font(hig ? .footnote : .system(size: 11))
                .foregroundStyle(.orange.opacity(0.95))
                .fixedSize(horizontal: false, vertical: true)
            section("Face", [("A", .pad("A")), ("B", .pad("B")), ("X", .pad("X")), ("Y", .pad("Y"))])
            section("D-pad", [("D↑", .pad("D↑")), ("D↓", .pad("D↓")),
                              ("D←", .pad("D←")), ("D→", .pad("D→"))]
                             + (Dpad8Face.offered ? [("8-way", .pad(TouchPadAction.dpad8))] : []))
            section("Bumpers & triggers", [("LB", .pad("LB")), ("RB", .pad("RB")),
                                           ("LT", .pad("LT")), ("RT", .pad("RT"))])
            section("Sticks", [("LS", .pad("LS")), ("RS", .pad("RS")),
                               ("L3", .pad("L3")), ("R3", .pad("R3"))])
            // Start and Select are XInput's Menu and View; the layout keeps the
            // XInput names, the chips and the buttons read Start/Select.
            section("System", [("Start", .pad("Menu")), ("Select", .pad("View")),
                               ("Guide", .pad("Guide"))])
        }
    }

    /// Keyboard-and-mouse controller mode: which physical input performs this
    /// control's action. A key stick binds to a stick; everything else to a
    /// button or trigger. The chosen chip is highlighted; tapping it again clears.
    private var bindingSection: some View {
        let names = control.action.stickKeys != nil ? PadBindings.stickNames : PadBindings.buttonNames
        return VStack(alignment: .leading, spacing: 6) {
            Text("Controller button for this action (keyboard & mouse mode)")
                .font(hig ? .footnote.weight(.semibold) : .system(size: 10, weight: .semibold))
                .foregroundStyle(captionStyle)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: hig ? 56 : 48), spacing: 6)], spacing: 6) {
                ForEach(names, id: \.self) { name in
                    let on = control.padBinding == name
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        if let i = m.index(of: control.id) { m.controls[i].padBinding = on ? nil : name }
                    } label: {
                        Text(name == "Menu" ? "Start" : name == "View" ? "Select" : name)
                            .font(hig ? .footnote.weight(.medium) : .system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.55)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: hig ? 44 : 30)
                            .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color.accentColor.opacity(0.6) : .white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func section(_ title: String, _ items: [(String, ControlAction)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(hig ? .footnote.weight(.semibold) : .system(size: 10, weight: .semibold))
                .foregroundStyle(captionStyle)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: hig ? 56 : 48), spacing: 6)], spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                    chip(it.0, it.1)
                }
            }
        }
    }

    private func chip(_ label: String, _ action: ControlAction) -> some View {
        let on = control.action == action
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if let i = m.index(of: control.id) { m.controls[i].action = action }
        } label: {
            Text(label)
                .font(hig ? .footnote.weight(.medium) : .system(size: 12, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.55)
                .foregroundStyle(.white.opacity(action.isPad ? 0.55 : 1.0))
                .frame(maxWidth: .infinity, minHeight: hig ? 44 : 30)
                .background(RoundedRectangle(cornerRadius: 7)
                    .fill(.white.opacity(on ? 0.36 : 0.12)))
        }
        .buttonStyle(.plain)
    }
}

/// (new-look) The app's navigation stack, or none: the new-look library's tab bar has one per
/// tab (ContentView.body). The alerts, sheets and start-up work sit outside this, so switching
/// it never runs them again.
private struct ContentNavigation<Content: View>: View {
    let stack: Bool
    @ViewBuilder var content: Content
    var body: some View {
        if stack { NavigationStack { content } } else { content }
    }
}
