// Shake the device on Settings > Credits and hearts fall over the page. Core Animation draws them;
// they take no touches, use no network and are gone again after about five seconds.
//
//   env.MADEIRA_CREDITS_HEARTS = 0    shaking does nothing (on by default)

import SwiftUI
import UIKit
import CoreMotion

struct CreditsHearts: View {
    /// Read once per start.
    static let enabled = MadeiraConfig.flag("MADEIRA_CREDITS_HEARTS")
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shakes = 0
    @State private var heart = false
    @State private var watch = ShakeWatch()
    @State private var shown = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            FallingHearts(showers: reduceMotion ? 0 : shakes).ignoresSafeArea()
            Text(verbatim: "❤️").font(.system(size: 80)).opacity(heart ? 1 : 0)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { shown = true }
        .onDisappear { shown = false }
        .onChange(of: shown && scenePhase == .active, initial: true) { _, front in
            if front { watch.start { shakes += 1 } } else { watch.stop() }
        }
        .task(id: shakes) {
            // Reduce Motion: one heart fades in and out instead.
            guard shakes > 0, reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.3)) { heart = true }
            try? await Task.sleep(for: .seconds(1.2))
            withAnimation(.easeIn(duration: 0.5)) { heart = false }
        }
    }
}

/// Each change of `showers` lets one more shower go.
private struct FallingHearts: UIViewRepresentable {
    let showers: Int
    func makeUIView(context: Context) -> FallingHeartsView { FallingHeartsView(frame: .zero) }
    func updateUIView(_ view: FallingHeartsView, context: Context) { view.show(showers) }
}

final class FallingHeartsView: UIView {
    /// How long hearts keep coming, and how long the last one is in the air.
    private static let pour = 1.2, fall = 4.0
    private static let atOnce = 3
    private var wanted = 0
    private var shown = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        start()
    }

    func show(_ showers: Int) {
        wanted = showers
        start()
    }

    /// Waits for a size; a shake while three showers are falling adds none.
    private func start() {
        guard wanted != shown, bounds.width > 0 else { return }
        shown = wanted
        guard (layer.sublayers?.count ?? 0) < Self.atOnce else { return }
        let shower = CAEmitterLayer()
        shower.frame = bounds
        shower.emitterShape = .line
        shower.emitterPosition = CGPoint(x: bounds.midX, y: -24)
        shower.emitterSize = CGSize(width: bounds.width, height: 1)
        shower.emitterCells = [Self.heart(bounds.size)]
        shower.beginTime = CACurrentMediaTime()   // or it starts with a sky already full
        layer.addSublayer(shower)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pour) { [weak shower] in shower?.birthRate = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pour + Self.fall) { [weak shower] in shower?.removeFromSuperlayer() }
    }

    /// A heart that has crossed the whole height when its time is up. A screen wider than a phone's
    /// gets more of them, up to twice as many.
    private static func heart(_ size: CGSize) -> CAEmitterCell {
        let text = "❤️" as NSString
        let look: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 34)]
        let image = UIGraphicsImageRenderer(size: text.size(withAttributes: look)).image { _ in text.draw(at: .zero, withAttributes: look) }
        let cell = CAEmitterCell()
        cell.contents = image.cgImage
        cell.contentsScale = image.scale
        cell.birthRate = 22 * Float(min(2, max(1, size.width / 400)))
        cell.lifetime = Float(fall)
        cell.emissionLongitude = .pi   // down, from a line
        cell.emissionRange = .pi / 8
        cell.velocity = size.height * 0.2
        cell.velocityRange = size.height * 0.08
        cell.yAcceleration = size.height * 0.09
        cell.scaleRange = 0.35
        cell.spinRange = 0.8
        return cell
    }
}

/// The device is being shaken: three strong swings to and fro within half a second. Numbers in,
/// answer out: tests/host/check-credits-hearts.py compiles and runs it.
struct ShakeRule {
    /// In g, with the 1 g of gravity in it. Walking and typing stay below.
    static let strong = 1.8
    static let swings = 3
    static let within = 0.5
    /// One shaking arm is one shake: the next counts after this.
    static let rest = 1.0

    private var last = (x: 0.0, y: 0.0, z: 0.0)
    private var times: [Double] = []
    private var quietUntil = -Double.infinity

    /// One reading, `time` in seconds. True when it completes a shake.
    mutating func add(x: Double, y: Double, z: Double, time: Double) -> Bool {
        guard time >= quietUntil, x * x + y * y + z * z >= Self.strong * Self.strong else { return false }
        times.removeAll { time - $0 > Self.within }
        // A swing the same way as the one before is still that one.
        guard times.isEmpty || x * last.x + y * last.y + z * last.z < 0 else { return false }
        last = (x, y, z)
        times.append(time)
        guard times.count >= Self.swings else { return false }
        times = []
        quietUntil = time + Self.rest
        return true
    }
}

/// Reads the accelerometer, only while the Credits page is in front. Not iOS's own shake event: that
/// one was reported missing on iOS 27 (developer.apple.com/forums/thread/841088).
@MainActor private final class ShakeWatch {
    private lazy var motion = CMMotionManager()

    func start(_ onShake: @escaping @MainActor () -> Void) {
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        var rule = ShakeRule()
        motion.accelerometerUpdateInterval = 1.0 / 50
        motion.startAccelerometerUpdates(to: .main) { data, _ in
            guard let data else { return }
            let a = data.acceleration
            if rule.add(x: a.x, y: a.y, z: a.z, time: data.timestamp) { MainActor.assumeIsolated { onShake() } }
        }
    }

    func stop() { motion.stopAccelerometerUpdates() }
}
