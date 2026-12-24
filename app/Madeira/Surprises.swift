// Small surprises on certain days. They look only at the device's own date, use no network,
// never take a touch and never hold up a start.
//
//   env.MADEIRA_NEW_YEAR_SPINNER = 0    no fireworks at all: not on January 1, not at Christmas (on by default)
//   env.MADEIRA_NEW_YEAR_SKY = 0        no soft fireworks behind a starting game (on by default)
//   surprise-preview = new-year         show it on any day, from the next time Madeira is opened

import SwiftUI
import UIKit

/// Which day it is, as far as the surprises care. Foundation only: tests/host/check-surprises.py runs it.
enum SurpriseDay: String {
    case newYear = "new-year"

    /// The surprise for `date` where the device is. Always the Gregorian calendar: a device set to
    /// the Buddhist or Japanese one has the same January 1.
    static func on(_ date: Date, in zone: TimeZone) -> SurpriseDay? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let d = calendar.dateComponents([.month, .day], from: date)
        switch (d.month, d.day) {
        case (1, 1): return .newYear
        default: return nil
        }
    }

    /// December 25 to January 1: a Madeira opened then may still be open at midnight on New Year's.
    static func nearNewYear(_ date: Date, in zone: TimeZone) -> Bool {
        (0...7).contains { on(date.addingTimeInterval(Double($0) * 86_400), in: zone) == .newYear }
    }
}

enum Surprises {
    /// The day picked with surprise-preview, read once per start.
    static let preview = SurpriseDay(rawValue: MadeiraConfig.get("surprise-preview") ?? "")

    static var today: SurpriseDay? { preview ?? SurpriseDay.on(Date(), in: .current) }

    /// Read once per start. False for most of the year, and then no spinner is touched at all.
    static let newYearSpinner = MadeiraConfig.flag("MADEIRA_NEW_YEAR_SPINNER")
        && (preview == .newYear || SurpriseDay.nearNewYear(Date(), in: .current) || ChristmasLook.wired)

    /// December 24 and 25 with the Christmas look on: turning the look off takes its fireworks too.
    @MainActor static var christmasNow: Bool {
        ChristmasLook.wired && ChristmasState.shared.today
            && UserDefaults.standard.integer(forKey: ChristmasLook.offYearKey) != ChristmasState.shared.year
    }

    /// The spinner is a firework right now. Reduce Motion keeps the normal one.
    @MainActor static var fireworkNow: Bool {
        newYearSpinner && (today == .newYear || christmasNow) && !UIAccessibility.isReduceMotionEnabled
    }

    private static let sky = MadeiraConfig.flag("MADEIRA_NEW_YEAR_SKY")

    /// Soft fireworks behind a starting game. Not in Low Power Mode or on a hot device.
    @MainActor static var skyNow: Bool {
        sky && fireworkNow && !ProcessInfo.processInfo.isLowPowerModeEnabled
            && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    /// The launch curtain's spinner (Library.swift LaunchCurtain), already moving. `screen` is the
    /// curtain's size: the soft fireworks come and go with the spinner, behind it.
    @MainActor static func launchSpinner(on screen: CGSize) -> UIView {
        if fireworkNow {
            let main = FireworkView(frame: CGRect(x: 0, y: 0, width: 28, height: 28))
            guard skyNow else { return main }
            let both = UIView(frame: main.frame)
            both.isUserInteractionEnabled = false
            both.addSubview(NewYearSkyView(frame: CGRect(x: 14 - screen.width / 2, y: 14 - screen.height / 2,
                                                         width: screen.width, height: screen.height)))
            both.addSubview(main)
            return both
        }
        let s = UIActivityIndicatorView(style: .medium)
        s.color = .white
        s.startAnimating()
        return s
    }
}

extension View {
    /// Every spinner below this view turns into a small firework on January 1 and at Christmas. Bars and rings that
    /// show how far something is stay as they are.
    @ViewBuilder func surpriseSpinner() -> some View {
        // Fixed for the whole run, so the view below keeps its identity when midnight passes.
        if Surprises.newYearSpinner { progressViewStyle(SurpriseSpinnerStyle()) } else { self }
    }
}

struct SurpriseSpinnerStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View { SurpriseSpinner(configuration: configuration) }
}

private struct SurpriseSpinner: View {
    let configuration: ProgressViewStyleConfiguration
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlSize) private var controlSize

    var body: some View {
        if configuration.fractionCompleted == nil, !reduceMotion, Surprises.fireworkNow {
            VStack(spacing: 8) {
                // The system spinner's own sizes, so nothing around it moves.
                Firework().frame(width: side, height: side)
                    .accessibilityElement()
                    .accessibilityLabel(L("In progress"))
                configuration.label.foregroundStyle(.secondary)
            }
        } else {
            ProgressView(configuration)
        }
    }

    private var side: CGFloat {
        switch controlSize {
        case .large, .extraLarge: return 37
        default: return 20
        }
    }
}

private struct Firework: UIViewRepresentable {
    func makeUIView(context: Context) -> FireworkView { FireworkView() }
    func updateUIView(_ view: FireworkView, context: Context) {}
}

/// Two bursts of sparks taking turns. Core Animation draws it outside the app, like the system
/// spinner, so it costs a starting game nothing and keeps moving while the app is busy.
final class FireworkView: UIView {
    private static let period = 1.6
    private static let sparks = 8
    private var built = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != built, bounds.width > 0 else { return }
        built = bounds.size
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        // Each burst is a wide ring with a smaller one between its sparks.
        let between = .pi / CGFloat(Self.sparks)
        burst(.systemOrange, reach: 0.44, turn: 0, delay: 0)
        burst(.systemOrange, reach: 0.24, turn: between, delay: 0)
        burst(.systemPink, reach: 0.40, turn: between, delay: Self.period / 2)
        burst(.systemPink, reach: 0.20, turn: 0, delay: Self.period / 2)
    }

    private func burst(_ color: UIColor, reach: CGFloat, turn: CGFloat, delay: Double) {
        let side = min(bounds.width, bounds.height)
        layer.addSublayer(fireworkRing(color, in: bounds, sparks: Self.sparks, size: max(2.5, side * 0.12),
                                       reach: side * reach, turn: turn, period: Self.period, delay: delay))
    }
}

/// The soft fireworks behind a starting game (LibraryHUD), gone with the starting screen.
struct NewYearSky: UIViewRepresentable {
    func makeUIView(context: Context) -> NewYearSkyView { NewYearSkyView() }
    func updateUIView(_ view: NewYearSkyView, context: Context) {}
}

/// Five soft bursts taking turns above and below the steps (left and right of them on a wide
/// screen), at 30 pictures a second. Core Animation draws it outside the app, like FireworkView.
final class NewYearSkyView: UIView {
    private static let period = 5.0
    private static let spots: [(along: CGFloat, across: CGFloat, size: CGFloat, color: UIColor)] = [
        (0.15, 0.24, 1.0, .systemOrange), (0.85, 0.76, 0.9, .systemPink), (0.12, 0.76, 0.8, .systemYellow),
        (0.88, 0.25, 1.0, .systemPurple), (0.20, 0.52, 0.7, .systemTeal),
    ]
    private var built = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != built, bounds.width > 0 else { return }
        built = bounds.size
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        layer.opacity = 0.65
        let wide = bounds.width > bounds.height
        for (i, spot) in Self.spots.enumerated() {
            let reach = min(70, min(bounds.width, bounds.height) * 0.14) * spot.size
            let x = bounds.width * (wide ? spot.along : spot.across), y = bounds.height * (wide ? spot.across : spot.along)
            let box = CGRect(x: x - reach, y: y - reach, width: reach * 2, height: reach * 2)
            let delay = Self.period / Double(Self.spots.count) * Double(i)
            for (part, sparks) in [(1.0, 12), (0.55, 8)] {
                layer.addSublayer(fireworkRing(spot.color, in: box, sparks: sparks, size: 5.5, reach: reach * part, turn: 0,
                                               period: Self.period, share: 0.5, delay: delay, slow: true))
            }
        }
    }
}

/// One ring of sparks that flies out from the middle of `box`, fades and starts over every `period`
/// seconds. `share` is how much of the period it takes; the rest of it nothing shows.
private func fireworkRing(_ color: UIColor, in box: CGRect, sparks: Int, size: CGFloat, reach: CGFloat, turn: CGFloat,
                          period: Double, share: Double = 1, delay: Double, slow: Bool = false) -> CALayer {
    let ring = CAReplicatorLayer()
    ring.frame = box
    ring.instanceCount = sparks
    ring.instanceTransform = CATransform3DMakeRotation(2 * .pi / CGFloat(sparks), 0, 0, 1)
    ring.transform = CATransform3DMakeRotation(turn, 0, 0, 1)

    let spark = CALayer()
    let center = CGPoint(x: box.width / 2, y: box.height / 2)
    spark.bounds = CGRect(x: 0, y: 0, width: size, height: size)
    spark.cornerRadius = size / 2
    spark.position = center
    spark.backgroundColor = color.cgColor
    spark.opacity = 0

    let times = { (parts: [Double]) in parts.map { NSNumber(value: $0 * share) } + [1] }
    let move = CAKeyframeAnimation(keyPath: "position.y")
    move.values = [center.y, center.y - reach, center.y - reach]
    move.keyTimes = times([0, 0.55])
    move.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .linear)]
    let fade = CAKeyframeAnimation(keyPath: "opacity")
    fade.values = [1, 1, 0, 0]
    fade.keyTimes = times([0, 0.45, 0.8])
    let shrink = CAKeyframeAnimation(keyPath: "transform.scale")
    shrink.values = [1, 1, 0.3, 0.3]
    shrink.keyTimes = times([0, 0.4, 0.8])

    let all = CAAnimationGroup()
    all.animations = [move, fade, shrink]
    all.duration = period
    all.repeatCount = .infinity
    all.beginTime = CACurrentMediaTime() + delay
    all.isRemovedOnCompletion = false   // still there after Madeira was in the background
    if slow { all.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30) }
    spark.add(all, forKey: "burst")
    ring.addSublayer(spark)
    return ring
}
