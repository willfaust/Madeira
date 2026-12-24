// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import UIKit
import Combine

// (christmas-snow) The Christmas look, on by itself on December 24 and 25 where the device is,
// every year: snow falls behind the Library and the starting screen, piles up on the store row,
// Play, Game Page and every cover, slides off on a fast scroll or a shake, and each cover has a
// string of lights under its snow. The snowflake button in the Library's bar turns it off (for
// that Christmas), or only the snow or the lights, and sets the snow's speed.
//
// Cost: the flakes and the lights' twinkle are Core Animation's own (an emitter layer and two
// opacity animations a cover), drawn outside the app's process; Madeira runs no timer for them.
// Nothing falls or twinkles with Reduce Motion, in Low Power Mode, when the device is hot, in
// the background, or while a game runs. Outside the two days (and the day before) none of this
// is in the pages at all.
//
// Off: env.MADEIRA_CHRISTMAS_LOOK = 0. To see it on any day: env.MADEIRA_CHRISTMAS_PREVIEW = 1.

// host-test-begin (Foundation only: tests/host/check-christmas-snow.py compiles and runs this part)
enum ChristmasDays {
    private static func monthDay(_ date: Date, _ zone: TimeZone) -> DateComponents {
        // Always the Gregorian calendar: a device set to the Buddhist or Japanese one has the same December 24.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.dateComponents([.year, .month, .day], from: date)
    }

    /// December 24, 12:00 AM, to the end of December 25, where the device is.
    static func contains(_ date: Date, in zone: TimeZone) -> Bool {
        let d = monthDay(date, zone)
        return d.month == 12 && (d.day == 24 || d.day == 25)
    }

    /// The Christmas a "turned off" is for: it comes on again the next year.
    static func year(_ date: Date, in zone: TimeZone) -> Int { monthDay(date, zone).year ?? 0 }

    /// The two days, or the day before: a Madeira opened then may still be open at midnight.
    static func near(_ date: Date, in zone: TimeZone) -> Bool {
        contains(date, in: zone) || contains(date.addingTimeInterval(86_400), in: zone)
    }

    /// A steady number from a game's id: the same at every start (hashValue is not), so a
    /// cover keeps its own snow and lights.
    static func seed(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return hash
    }

    /// How many different piles and strings there are; a cover gets one by its id.
    static let variants = 12
    static func variant(_ text: String) -> Int { Int(seed(text) % UInt64(variants)) }

    /// The pile on a ledge, 0 to 1, `elapsed` seconds after it was cleared: a little is there at once.
    static func pile(elapsed: Double, grow: Double) -> Double {
        guard grow > 0 else { return 1 }
        return 0.25 + 0.75 * min(1, max(0, elapsed / grow))
    }
}

/// Numbers that look random and are the same every time for one seed.
struct ChristmasRandom {
    private var state: UInt64
    init(_ seed: Int) { state = UInt64(truncatingIfNeeded: seed) &* 0x9E3779B97F4A7C15 &+ 0x1234567 }
    /// 0 up to (not including) 1.
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double((state >> 33) & 0xFFFFFF) / Double(0x1000000)
    }
    mutating func next(_ low: Double, _ high: Double) -> Double { low + (high - low) * next() }
}
// host-test-end

enum ChristmasLook {
    /// env.MADEIRA_CHRISTMAS_LOOK = 0 takes the whole look and its button away. Read at app start.
    static let allowed = MadeiraConfig.flag("MADEIRA_CHRISTMAS_LOOK")
    /// env.MADEIRA_CHRISTMAS_PREVIEW = 1 shows it on any day. Read at app start.
    static let preview = MadeiraConfig.flag("MADEIRA_CHRISTMAS_PREVIEW", fallback: false)
    /// Fixed for the whole run, so the pages keep their shape when midnight passes. False for
    /// most of the year, and then no page carries any of this.
    static let wired = allowed && (preview || ChristmasDays.near(Date(), in: TimeZone.current))

    /// The year the player turned the look off in (0: never).
    static let offYearKey = "madeiraChristmasOffYear"
    static let snowKey = "madeiraChristmasSnow"
    static let lightsKey = "madeiraChristmasLights"
    /// 0 slow, 1 normal, 2 fast.
    static let speedKey = "madeiraChristmasSnowSpeed"

    static func speedFactor(_ speed: Int) -> CGFloat { speed <= 0 ? 0.6 : (speed == 1 ? 1 : 1.7) }
    /// Seconds for a cleared ledge to fill up again.
    static func growSeconds(_ speed: Int) -> Double { speed <= 0 ? 150 : (speed == 1 ? 90 : 45) }

    /// A shake (or the button's "Shake off the snow"): every ledge drops its pile.
    static let cleared = Notification.Name("madeiraChristmasSnowCleared")
    /// When the piles were last cleared everywhere (main thread only).
    static var lastClear: CFTimeInterval = CACurrentMediaTime()

    static func clear() {
        lastClear = CACurrentMediaTime()
        NotificationCenter.default.post(name: cleared, object: nil)
        LogStore.shared.log("[christmas-snow] cleared")
    }
}

/// What the look depends on, read when it changes: the day, Low Power Mode and heat, a game running.
@MainActor final class ChristmasState: ObservableObject {
    static let shared = ChristmasState()
    /// December 24 or 25 right now (or the preview), and not switched off in madeira.cfg.
    @Published private(set) var today = false
    @Published private(set) var year = 0
    /// Low Power Mode, or the device is hot: nothing moves.
    @Published private(set) var calm = false
    /// A game is starting or running.
    @Published private(set) var gameOn = false
    private var bag: [AnyCancellable] = []

    private init() {
        refresh()
        let names: [Notification.Name] = [
            UIApplication.didBecomeActiveNotification,
            UIApplication.significantTimeChangeNotification,   // midnight
            Notification.Name.NSCalendarDayChanged,
            Notification.Name.NSProcessInfoPowerStateDidChange,
            ProcessInfo.thermalStateDidChangeNotification,
        ]
        for name in names {
            NotificationCenter.default.publisher(for: name).receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.refresh() }
                .store(in: &bag)
        }
        let model = LibraryModel.shared
        model.$current.map { $0 != nil }
            .combineLatest(model.$launching, model.$preparing.map { $0 != nil })
            .map { $0 || $1 || $2 }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] on in self?.gameOn = on }
            .store(in: &bag)
        LogStore.shared.log("[christmas-snow] wired=\(ChristmasLook.wired ? 1 : 0) today=\(today ? 1 : 0) preview=\(ChristmasLook.preview ? 1 : 0)")
    }

    private func refresh() {
        let now = Date()
        let zone = TimeZone.current
        let on = ChristmasLook.allowed && (ChristmasLook.preview || ChristmasDays.contains(now, in: zone))
        if on != today { today = on }
        let thisYear = ChristmasDays.year(now, in: zone)
        if thisYear != year { year = thisYear }
        let info = ProcessInfo.processInfo
        let quiet = info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
        if quiet != calm { calm = quiet }
    }
}

// MARK: - Falling snow

/// Snow falling behind a page: the Library, or (`starting`) the starting screen. It takes no
/// touches and VoiceOver does not see it. On the Library it also listens for a shake.
struct ChristmasSnowfall: View {
    var starting = false
    @ObservedObject private var state = ChristmasState.shared
    @AppStorage(ChristmasLook.offYearKey) private var offYear = 0
    @AppStorage(ChristmasLook.snowKey) private var snow = true
    @AppStorage(ChristmasLook.speedKey) private var speed = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// This page is the one on screen.
    @State private var shown = false

    var body: some View {
        let look = state.today && offYear != state.year
        let moving = look && !reduceMotion && !state.calm
        // The Library's snow stops while a game starts or runs; the starting screen has its own.
        let falling = moving && snow && (starting || !state.gameOn)
        ZStack {
            if falling {
                ChristmasSnowfallLayer(running: shown && scenePhase == .active, speed: speed)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .accessibilityHidden(true)
        .background {
            // Only the page on screen listens: on Credits a shake is for the hearts.
            if moving, snow, shown, !starting { ShakeDetector { ChristmasLook.clear() } }
        }
        .onAppear { shown = true }
        .onDisappear { shown = false }
    }
}

private struct ChristmasSnowfallLayer: UIViewRepresentable {
    let running: Bool
    let speed: Int
    func makeUIView(context: Context) -> ChristmasSnowfallView { ChristmasSnowfallView(frame: .zero) }
    func updateUIView(_ view: ChristmasSnowfallView, context: Context) { view.set(running: running, speed: speed) }
}

/// The flakes: one emitter layer, three sizes of flake (far, middle, near). Core Animation moves them.
final class ChristmasSnowfallView: UIView {
    override class var layerClass: AnyClass { CAEmitterLayer.self }
    private var built = CGSize.zero
    private var builtSpeed = -1
    private var running = false
    private var speed = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// A soft white dot, drawn once.
    static let flake: UIImage = {
        let side: CGFloat = 12
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            let colors = [UIColor.white.cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray
            let stops: [CGFloat] = [0.35, 1]
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: stops) else { return }
            let middle = CGPoint(x: side / 2, y: side / 2)
            context.cgContext.drawRadialGradient(gradient, startCenter: middle, startRadius: 0, endCenter: middle, endRadius: side / 2, options: [])
        }
    }()

    func set(running: Bool, speed: Int) {
        self.running = running
        self.speed = speed
        if speed != builtSpeed { setNeedsLayout() }
        (layer as? CAEmitterLayer)?.birthRate = running ? 1 : 0
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0, let emitter = layer as? CAEmitterLayer else { return }
        guard size != built || speed != builtSpeed else { return }
        built = size
        builtSpeed = speed
        emitter.emitterShape = .line
        emitter.emitterPosition = CGPoint(x: size.width / 2, y: -12)
        emitter.emitterSize = CGSize(width: size.width + 40, height: 1)
        emitter.emitterCells = Self.cells(size, factor: ChristmasLook.speedFactor(speed))
        // As if it had been snowing for a while: flakes are over the whole page at once.
        emitter.beginTime = CACurrentMediaTime() - 30
        emitter.birthRate = running ? 1 : 0
    }

    /// About 230 flakes on an iPhone at the normal speed; a wider screen gets more, up to 2.5 times.
    private static func cells(_ size: CGSize, factor: CGFloat) -> [CAEmitterCell] {
        let wide = Float(min(2.5, max(1, size.width / 400)))
        func cell(_ fall: CGFloat, _ scale: CGFloat, _ alpha: CGFloat, _ perSecond: Float) -> CAEmitterCell {
            let speed = fall * factor
            let c = CAEmitterCell()
            c.contents = flake.cgImage
            c.contentsScale = flake.scale
            c.birthRate = perSecond * wide * Float(factor)
            c.lifetime = Float((size.height + 40) / (speed * 0.8))
            c.emissionLongitude = .pi   // down, from a line over the top edge
            c.emissionRange = .pi / 10
            c.velocity = speed
            c.velocityRange = speed * 0.2
            c.xAcceleration = 1.5
            c.scale = scale
            c.scaleRange = scale * 0.3
            c.color = UIColor(white: 1, alpha: alpha).cgColor
            c.alphaRange = 0.15
            return c
        }
        return [cell(26, 0.22, 0.5, 3), cell(42, 0.34, 0.75, 2.4), cell(64, 0.5, 0.92, 1.3)]
    }
}

// MARK: - Snow and lights on a ledge

extension View {
    /// Snow piled on this view's top edge and, with `lights`, a string of lights under the snow.
    /// `seed` picks which pile and string (a game's id: every cover its own). `inset` keeps the
    /// pile off rounded corners. Outside Christmas the view is returned as it is.
    @ViewBuilder func christmasLedge(inset: CGFloat = 7, depth: CGFloat = 10, lights: Bool = false, seed: String = "") -> some View {
        if ChristmasLook.wired {
            modifier(ChristmasLedge(inset: inset, depth: depth, lights: lights, seed: seed))
        } else {
            self
        }
    }
}

struct ChristmasLedge: ViewModifier {
    let inset: CGFloat
    let depth: CGFloat
    let lights: Bool
    let seed: String
    @ObservedObject private var state = ChristmasState.shared
    @AppStorage(ChristmasLook.offYearKey) private var offYear = 0
    @AppStorage(ChristmasLook.snowKey) private var snow = true
    @AppStorage(ChristmasLook.lightsKey) private var lightsOn = true
    @AppStorage(ChristmasLook.speedKey) private var speed = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let look = state.today && offYear != state.year
        let showSnow = look && snow
        let showLights = look && lights && lightsOn
        let room = ChristmasArt.room(depth)
        return content.overlay(alignment: .top) {
            if showSnow || showLights {
                ChristmasLedgeLayer(look: ChristmasLedgeView.Look(inset: inset, depth: depth, snow: showSnow, lights: showLights,
                                                                  moving: !reduceMotion && !state.calm && !state.gameOn,
                                                                  variant: ChristmasDays.variant(seed), speed: speed))
                    .frame(height: room + ChristmasArt.lightsHeight)
                    .offset(y: -room)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct ChristmasLedgeLayer: UIViewRepresentable {
    let look: ChristmasLedgeView.Look
    func makeUIView(context: Context) -> ChristmasLedgeView { ChristmasLedgeView(frame: .zero) }
    func updateUIView(_ view: ChristmasLedgeView, context: Context) { view.apply(look) }
}

/// One ledge's snow and lights: four small pictures (the pile, the wire with its unlit bulbs, and
/// the lit bulbs in two groups that take turns). The pictures are shared between ledges of one
/// width and kind, so a long library costs no more memory than a short one.
final class ChristmasLedgeView: UIView {
    struct Look: Equatable {
        var inset: CGFloat = 7
        var depth: CGFloat = 10
        var snow = true
        var lights = false
        var moving = true
        var variant = 0
        var speed = 1
    }

    private var look = Look()
    private var drawnLook: Look?
    private var drawnWidth: CGFloat = 0
    private let cap = CALayer()
    private let wire = CALayer()
    private let litA = CALayer()
    private let litB = CALayer()
    private var scrollWatch: NSKeyValueObservation?
    private var lastOffset: CGFloat = 0
    private var lastTime: CFTimeInterval = 0
    private var lastShed: CFTimeInterval = 0
    /// When this ledge last dropped its own pile.
    private var clearedAt: CFTimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        let still: [String: CAAction] = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
                                         "opacity": NSNull(), "transform": NSNull(), "hidden": NSNull()]
        for part in [wire, litA, litB, cap] {
            part.actions = still
            layer.addSublayer(part)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(clearedEverywhere), name: ChristmasLook.cleared, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(wake), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func apply(_ new: Look) {
        guard new != look else { return }
        look = new
        setNeedsLayout()
    }

    private var ledgeY: CGFloat { ChristmasArt.room(look.depth) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 2 * look.inset + 12 else { return }
        if drawnLook != look || abs(drawnWidth - width) > 0.5 {
            drawnLook = look
            drawnWidth = width
            draw(width)
        }
        settle()
    }

    private func draw(_ width: CGFloat) {
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let room = ledgeY
        cap.isHidden = !look.snow
        if look.snow {
            let image = ChristmasArt.cap(width: width, depth: look.depth, inset: look.inset, variant: look.variant, scale: scale)
            cap.contents = image.cgImage
            cap.contentsScale = image.scale
            // The pile grows and shrinks from the ledge: its anchor is the middle of its foot.
            cap.anchorPoint = CGPoint(x: 0.5, y: 1)
            cap.bounds = CGRect(x: 0, y: 0, width: width, height: room + 2)
            cap.position = CGPoint(x: width / 2, y: room + 2)
        }
        for part in [wire, litA, litB] { part.isHidden = !look.lights }
        if look.lights {
            let frame = CGRect(x: 0, y: room - 1, width: width, height: ChristmasArt.lightsHeight)
            let pictures: [(CALayer, ChristmasArt.Bulbs)] = [(wire, .unlit), (litA, .litEven), (litB, .litOdd)]
            for (part, kind) in pictures {
                let image = ChristmasArt.lights(width: width, variant: look.variant, kind: kind, scale: scale)
                part.contents = image.cgImage
                part.contentsScale = image.scale
                part.frame = frame
            }
        }
    }

    /// The pile at its right height and the lights twinkling (or all lit and still), from now on.
    private func settle() {
        guard window != nil else { return }
        let moving = look.moving
        litA.removeAnimation(forKey: "twinkle")
        litB.removeAnimation(forKey: "twinkle")
        if look.lights, moving {
            // Each string has its own pace, so the covers do not blink together.
            let pace = 1.1 + 0.14 * Double(look.variant % 5)
            for (part, late) in [(litA, false), (litB, true)] {
                let twinkle = CABasicAnimation(keyPath: "opacity")
                twinkle.fromValue = 1
                twinkle.toValue = 0.12
                twinkle.duration = pace
                twinkle.autoreverses = true
                twinkle.repeatCount = .infinity
                twinkle.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                if late { twinkle.timeOffset = pace }
                part.add(twinkle, forKey: "twinkle")
            }
        }
        cap.removeAnimation(forKey: "pile")
        guard look.snow, moving else { return }
        let grow = ChristmasLook.growSeconds(look.speed)
        let elapsed = CACurrentMediaTime() - max(ChristmasLook.lastClear, clearedAt)
        let level = ChristmasDays.pile(elapsed: elapsed, grow: grow)
        guard level < 1 else { return }
        let rise = CABasicAnimation(keyPath: "transform.scale.y")
        rise.fromValue = level
        rise.toValue = 1
        rise.duration = max(0.1, grow - elapsed)
        cap.add(rise, forKey: "pile")
    }

    @objc private func wake() { settle() }

    @objc private func clearedEverywhere() { shed() }

    /// The pile drops off: it shrinks to almost nothing, its snow falls down over what is below,
    /// and it builds up again.
    private func shed() {
        guard look.snow, look.moving, window != nil, bounds.width > 2 * look.inset + 12 else { return }
        let now = CACurrentMediaTime()
        let shown = (cap.presentation()?.value(forKeyPath: "transform.scale.y") as? NSNumber)?.doubleValue ?? 1
        lastShed = now
        clearedAt = now
        let low = ChristmasDays.pile(elapsed: 0, grow: 1)
        let grow = ChristmasLook.growSeconds(look.speed)
        let drop = CABasicAnimation(keyPath: "transform.scale.y")
        drop.fromValue = shown
        drop.toValue = low
        drop.duration = 0.28
        drop.timingFunction = CAMediaTimingFunction(name: .easeIn)
        let rise = CABasicAnimation(keyPath: "transform.scale.y")
        rise.fromValue = low
        rise.toValue = 1
        rise.beginTime = 0.28
        rise.duration = grow
        let both = CAAnimationGroup()
        both.animations = [drop, rise]
        both.duration = 0.28 + grow
        cap.add(both, forKey: "pile")
        if shown > low + 0.1 { burst(CGFloat(shown)) }
    }

    /// The snow that falls off: a short burst of flakes along the ledge, gone in under two seconds.
    private func burst(_ amount: CGFloat) {
        let width = bounds.width - 2 * look.inset
        let emitter = CAEmitterLayer()
        emitter.emitterShape = .line
        emitter.emitterPosition = CGPoint(x: bounds.midX, y: ledgeY - look.depth * 0.4)
        emitter.emitterSize = CGSize(width: width, height: 1)
        emitter.beginTime = CACurrentMediaTime()
        let cell = CAEmitterCell()
        cell.contents = ChristmasSnowfallView.flake.cgImage
        cell.contentsScale = ChristmasSnowfallView.flake.scale
        cell.birthRate = Float(max(4, width / 9 * amount) / 0.15)
        cell.lifetime = 1.1
        cell.lifetimeRange = 0.35
        cell.emissionLongitude = -CGFloat.pi / 2   // up and out, then gravity takes it
        cell.emissionRange = CGFloat.pi
        cell.velocity = 34
        cell.velocityRange = 26
        cell.yAcceleration = 520
        cell.scale = 0.4
        cell.scaleRange = 0.2
        cell.alphaSpeed = -0.75
        emitter.emitterCells = [cell]
        layer.addSublayer(emitter)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak emitter] in emitter?.birthRate = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.9) { [weak emitter] in emitter?.removeFromSuperlayer() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scrollWatch = nil
        guard window != nil else { return }
        setNeedsLayout()
        // The list this ledge scrolls in: a fast flick shakes its snow off.
        var above = superview
        while let view = above, !(view is UIScrollView) { above = view.superview }
        guard let scroll = above as? UIScrollView else { return }
        lastOffset = scroll.contentOffset.y
        lastTime = CACurrentMediaTime()
        scrollWatch = scroll.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
            self?.scrolled(to: scroll.contentOffset.y)
        }
    }

    private func scrolled(to offset: CGFloat) {
        let now = CACurrentMediaTime()
        let passed = now - lastTime
        let moved = abs(offset - lastOffset)
        lastOffset = offset
        lastTime = now
        // Faster than 1,500 points a second, and not again for a moment.
        guard passed > 0.004, passed < 0.1, moved / CGFloat(passed) > 1500, now - lastShed > 1.2 else { return }
        shed()
    }
}

// MARK: - The pictures

/// The pile and the lights, drawn once for each width and kind and kept (about 40 KB each).
enum ChristmasArt {
    enum Bulbs: Int { case unlit, litEven, litOdd }

    /// The height kept over the ledge for the pile (a tall lump is 1.3 times `depth`).
    static func room(_ depth: CGFloat) -> CGFloat { (depth * 1.3).rounded(.up) }
    /// The height under the ledge's top edge for the wire, the bulbs and their glow.
    static let lightsHeight: CGFloat = 22

    private static let kept: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 160
        return cache
    }()

    private static func picture(_ key: String, _ size: CGSize, _ scale: CGFloat, _ draw: @escaping (CGContext) -> Void) -> UIImage {
        if let image = kept.object(forKey: key as NSString) { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { draw($0.cgContext) }
        kept.setObject(image, forKey: key as NSString)
        return image
    }

    /// Snow lying on a ledge `width` wide: lumps of different heights, bare stretches, and for
    /// one variant in six almost nothing. The foot of the picture is the ledge.
    static func cap(width: CGFloat, depth: CGFloat, inset: CGFloat, variant: Int, scale: CGFloat) -> UIImage {
        let room = ChristmasArt.room(depth)
        let size = CGSize(width: width, height: room + 2)
        let key = "cap-\(Int(width * 4))-\(Int(depth * 4))-\(Int(inset * 4))-\(variant)-\(Int(scale))"
        return picture(key, size, scale) { context in
            var random = ChristmasRandom(variant &* 7919 &+ 17)
            let foot = size.height
            let left = inset
            let right = width - inset
            let fullness: CGFloat = variant % 6 == 5 ? 0.22 : CGFloat(random.next(0.55, 1.05))
            // The tops of the lumps, left to right.
            var tops: [CGPoint] = []
            var x = left
            var bare = 0
            while true {
                x += CGFloat(random.next(8, 17))
                if x > right - 5 { break }
                let edge = min(1, min(x - left, right - x) / 14)
                var height = depth * fullness * CGFloat(random.next(0.4, 1.25)) * edge
                if bare > 0 {
                    bare -= 1
                    height = depth * 0.07
                } else if random.next() < 0.16 {
                    bare = random.next() < 0.5 ? 1 : 2
                    height = depth * 0.07
                }
                tops.append(CGPoint(x: x, y: foot - min(height, room - 1)))
            }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: left, y: foot))
            var last = CGPoint(x: left, y: foot)
            for top in tops {
                let middle = CGPoint(x: (last.x + top.x) / 2, y: (last.y + top.y) / 2)
                path.addQuadCurve(to: middle, control: last)
                last = top
            }
            let end = CGPoint(x: right, y: foot)
            path.addQuadCurve(to: CGPoint(x: (last.x + end.x) / 2, y: (last.y + end.y) / 2), control: last)
            path.addLine(to: end)
            path.closeSubpath()
            context.addPath(path)
            context.clip()
            // White on top, a little blue in the foot: snow in shade.
            let colors = [UIColor.white.cgColor,
                          UIColor(red: 0.96, green: 0.98, blue: 1, alpha: 1).cgColor,
                          UIColor(red: 0.81, green: 0.89, blue: 0.97, alpha: 1).cgColor] as CFArray
            let stops: [CGFloat] = [0, 0.6, 1]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: stops) {
                context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: foot - room), end: CGPoint(x: 0, y: foot), options: [])
            }
        }
    }

    private static let bulbColors: [UIColor] = [
        UIColor(red: 1, green: 0.35, blue: 0.31, alpha: 1),
        UIColor(red: 1, green: 0.79, blue: 0.29, alpha: 1),
        UIColor(red: 0.31, green: 0.85, blue: 0.42, alpha: 1),
        UIColor(red: 0.31, green: 0.62, blue: 1, alpha: 1),
        UIColor(red: 1, green: 0.48, blue: 0.82, alpha: 1),
    ]

    /// A string of lights hung by hand: the wire sags by different amounts between its pins, the
    /// bulbs are not evenly apart and each hangs at its own angle. `kind` picks the wire with its
    /// unlit bulbs, or the glow of every second bulb.
    static func lights(width: CGFloat, variant: Int, kind: Bulbs, scale: CGFloat) -> UIImage {
        let size = CGSize(width: width, height: ChristmasArt.lightsHeight)
        let key = "lights-\(Int(width * 4))-\(variant)-\(kind.rawValue)-\(Int(scale))"
        return picture(key, size, scale) { context in
            var random = ChristmasRandom(variant &* 104_729 &+ 5)
            let left: CGFloat = 5
            let right = width - 5
            // The pins the wire hangs from, and how far it sags between them.
            var pins: [CGPoint] = [CGPoint(x: left, y: CGFloat(random.next(1.5, 3)))]
            var sags: [CGFloat] = []
            while let pin = pins.last, pin.x < right - 1 {
                var x = pin.x + CGFloat(random.next(20, 42))
                if x > right - 12 { x = right }
                pins.append(CGPoint(x: x, y: CGFloat(random.next(1.5, 3.5))))
                sags.append(CGFloat(random.next(2, 6.5)))
            }
            /// The wire's height at `x`.
            func wireY(_ x: CGFloat) -> CGFloat {
                for index in sags.indices {
                    let a = pins[index], b = pins[index + 1]
                    guard x <= b.x, b.x > a.x else { continue }
                    let t = max(0, (x - a.x) / (b.x - a.x))
                    let low = (a.y + b.y) / 2 + sags[index] * 2
                    return (1 - t) * (1 - t) * a.y + 2 * (1 - t) * t * low + t * t * b.y
                }
                return pins.last?.y ?? 2
            }
            if kind == .unlit {
                let wire = CGMutablePath()
                wire.move(to: pins[0])
                for index in sags.indices {
                    let a = pins[index], b = pins[index + 1]
                    wire.addQuadCurve(to: b, control: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 + sags[index] * 2))
                }
                context.addPath(wire)
                context.setStrokeColor(UIColor(white: 0.08, alpha: 0.9).cgColor)
                context.setLineWidth(0.8)
                context.strokePath()
            }
            // The bulbs: about one every 15 points, each a little off its place.
            let count = max(3, Int((right - left - 8) / 15))
            let step = (right - left - 8) / CGFloat(count)
            let firstColor = variant % bulbColors.count
            for index in 0..<count {
                let x = left + 4 + step * (CGFloat(index) + 0.5) + CGFloat(random.next(-3.5, 3.5))
                let tilt = CGFloat(random.next(-0.5, 0.5))
                let long = CGFloat(random.next(4.8, 6))
                let skip = random.next() < 0.07   // a bulb that is missing
                let color = bulbColors[(firstColor + index + (random.next() < 0.2 ? 2 : 0)) % bulbColors.count]
                if skip { continue }
                let top = CGPoint(x: x, y: wireY(x))
                context.saveGState()
                context.translateBy(x: top.x, y: top.y)
                context.rotate(by: tilt)
                let bulb = CGRect(x: -2.1, y: 1.6, width: 4.2, height: long)
                switch kind {
                case .unlit:
                    context.setFillColor(UIColor(white: 0.1, alpha: 1).cgColor)
                    context.fill(CGRect(x: -1.1, y: 0, width: 2.2, height: 2))
                    context.setFillColor(color.withAlphaComponent(0.5).cgColor)
                    context.fillEllipse(in: bulb)
                case .litEven, .litOdd:
                    guard (index % 2 == 0) == (kind == .litEven) else { break }
                    let middle = CGPoint(x: 0, y: 1.6 + long / 2)
                    let glow = [color.withAlphaComponent(0.55).cgColor, color.withAlphaComponent(0).cgColor] as CFArray
                    let stops: [CGFloat] = [0, 1]
                    if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: glow, locations: stops) {
                        context.drawRadialGradient(gradient, startCenter: middle, startRadius: 0, endCenter: middle, endRadius: 8, options: [])
                    }
                    context.setFillColor(color.cgColor)
                    context.fillEllipse(in: bulb)
                    context.setFillColor(UIColor(white: 1, alpha: 0.8).cgColor)
                    context.fillEllipse(in: CGRect(x: -1.3, y: 2.6, width: 1.4, height: 1.4))
                }
                context.restoreGState()
            }
        }
    }
}

// MARK: - The button in the Library's bar

/// The snowflake in the Library's bar, on December 24 and 25: the look on or off (for this
/// Christmas), the snow and the lights each, the snow's speed, and "Shake off the snow".
struct ChristmasMenu: View {
    @ObservedObject private var state = ChristmasState.shared
    @AppStorage(ChristmasLook.offYearKey) private var offYear = 0
    @AppStorage(ChristmasLook.snowKey) private var snow = true
    @AppStorage(ChristmasLook.lightsKey) private var lights = true
    @AppStorage(ChristmasLook.speedKey) private var speed = 1

    var body: some View {
        if state.today {
            Menu {
                Toggle(L("Christmas look"), isOn: Binding(get: { offYear != state.year },
                                                           set: { offYear = $0 ? 0 : state.year }))
                if offYear != state.year {
                    Toggle(L("Snow"), isOn: $snow)
                    Toggle(L("Lights"), isOn: $lights)
                    Picker(L("Snow speed"), selection: $speed) {
                        Text(L("Slow")).tag(0)
                        Text(L("Normal")).tag(1)
                        Text(L("Fast")).tag(2)
                    }
                    Button { ChristmasLook.clear() } label: { Label(L("Shake off the snow"), systemImage: "wind") }
                }
            } label: {
                Label(L("Christmas"), systemImage: "snowflake")
            }
        }
    }
}
