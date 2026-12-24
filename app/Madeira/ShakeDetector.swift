// Shaking the device, for the page that asks for it. Used by the surprises.
//
//   .background { ShakeDetector { ... } }
//
// iOS sends a shake to the first responder. This view takes that role while its page is on screen,
// unless something else (a text field) has it. It takes no touches and opens no keyboard, and it has
// nothing to undo, so "Shake to Undo" does not come up on its page.

import SwiftUI
import UIKit

struct ShakeDetector: UIViewRepresentable {
    var onShake: () -> Void

    func makeUIView(context: Context) -> ShakeView {
        let view = ShakeView(frame: .zero)
        view.onShake = onShake
        return view
    }

    func updateUIView(_ view: ShakeView, context: Context) { view.onShake = onShake }
}

final class ShakeView: UIView {
    var onShake: (() -> Void)?
    private var waiting = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Back from another app, or a text field on the page is done.
        for name in [UIApplication.didBecomeActiveNotification, UIResponder.keyboardDidHideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(listen), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var canBecomeFirstResponder: Bool { true }
    override var undoManager: UndoManager? { nil }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        listen()
    }

    /// After the current layout pass, and never away from a text field.
    @objc private func listen() {
        guard window != nil, !waiting else { return }
        waiting = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.waiting = false
            guard let window = self.window, !self.isFirstResponder, !Self.typing(in: window) else { return }
            self.becomeFirstResponder()
        }
    }

    private static func typing(in view: UIView) -> Bool {
        if view.isFirstResponder { return view is UIKeyInput }
        return view.subviews.contains { typing(in: $0) }
    }

    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake { onShake?() } else { super.motionEnded(motion, with: event) }
    }
}
