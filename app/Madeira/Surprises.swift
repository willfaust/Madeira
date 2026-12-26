// The app's spinners are small fireworks (the maintainer, Dec 25 2026: kept from the holiday look, all year).
// Core Animation draws them; they never take a touch and never hold up a start.
//
//   env.MADEIRA_FIREWORK_SPINNER = 0    the normal spinner (on by default)

import SwiftUI
import UIKit

enum Surprises {
    /// Read once per start.
    static let fireworkSpinner = MadeiraConfig.flag("MADEIRA_FIREWORK_SPINNER")

    /// The launch curtain's spinner (Library.swift LaunchCurtain), already moving. Reduce Motion
    /// keeps the normal one.
    @MainActor static func launchSpinner() -> UIView {
        if fireworkSpinner, !UIAccessibility.isReduceMotionEnabled {
            let firework = FireworkView(frame: CGRect(x: 0, y: 0, width: 28, height: 28))
            firework.overrideUserInterfaceStyle = .dark   // the curtain is always dark
            return firework
        }
        let s = UIActivityIndicatorView(style: .medium)
        s.color = .white
        s.startAnimating()
        return s
    }
}

extension View {
    /// Every spinner below this view is a small firework. Bars and rings that show how far something
    /// is stay as they are.
    @ViewBuilder func surpriseSpinner() -> some View {
        if Surprises.fireworkSpinner { progressViewStyle(SurpriseSpinnerStyle()) } else { self }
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
        if configuration.fractionCompleted == nil, !reduceMotion {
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

/// Two bursts of sparks taking turns, every spark in its own colour of the app icon's rainbow (the maintainer's
/// pick, Dec 25 2026). Core Animation draws it outside the app, like the system spinner, so it costs a
/// starting game nothing and keeps moving while the app is busy.
final class FireworkView: UIView {
    private static let period = 1.6
    /// The rainbow in AppIcon-1024.png, clockwise from the top; the light pages' own is a little darker.
    private static let onDark: [UInt32] = [0xD81831, 0xEB7329, 0xF2A934, 0xF5D83D, 0x56E0FC, 0x4AB2F5, 0x3676E4, 0x4E44C8]
    private static let onLight: [UInt32] = [0xD81831, 0xE2601A, 0xE08F10, 0xD3AE00, 0x1FB6D8, 0x2F9BE6, 0x3676E4, 0x4E44C8]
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
        // Each burst is a wide ring with a smaller one between its sparks, in the opposite colours.
        ring(reach: 0.44, turn: 0, colour: 0, delay: 0)
        ring(reach: 0.23, turn: 0.5, colour: 4, delay: 0)
        ring(reach: 0.44, turn: 0.5, colour: 3, delay: Self.period / 2)
        ring(reach: 0.23, turn: 1, colour: 7, delay: Self.period / 2)
    }

    /// One ring: a spark per colour flies out from the middle, fades and starts over. `turn` is in sparks,
    /// `colour` is the colour of the first one.
    private func ring(reach: CGFloat, turn: CGFloat, colour: Int, delay: Double) {
        let colours = traitCollection.userInterfaceStyle == .light ? Self.onLight : Self.onDark
        let side = min(bounds.width, bounds.height)
        let size = max(2.5, side * 0.12)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0, 0]
        fade.keyTimes = [0, 0.45, 0.8, 1]
        let shrink = CAKeyframeAnimation(keyPath: "transform.scale")
        shrink.values = [1, 1, 0.3, 0.3]
        shrink.keyTimes = [0, 0.4, 0.8, 1]
        let begin = CACurrentMediaTime() + delay

        for i in colours.indices {
            let angle = 2 * CGFloat.pi * (CGFloat(i) + turn) / CGFloat(colours.count)
            let end = CGPoint(x: center.x + sin(angle) * side * reach, y: center.y - cos(angle) * side * reach)
            let hex = colours[(i + colour) % colours.count]

            let spark = CALayer()
            spark.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            spark.cornerRadius = size / 2
            spark.position = center
            spark.backgroundColor = UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                                            blue: CGFloat(hex & 0xFF) / 255, alpha: 1).cgColor
            spark.opacity = 0

            let move = CAKeyframeAnimation(keyPath: "position")
            move.values = [NSValue(cgPoint: center), NSValue(cgPoint: end), NSValue(cgPoint: end)]
            move.keyTimes = [0, 0.55, 1]
            move.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .linear)]

            let all = CAAnimationGroup()
            all.animations = [move, fade, shrink]
            all.duration = Self.period
            all.repeatCount = .infinity
            all.beginTime = begin
            all.isRemovedOnCompletion = false   // still there after Madeira was in the background
            spark.add(all, forKey: "burst")
            layer.addSublayer(spark)
        }
    }
}
