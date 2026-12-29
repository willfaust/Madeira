// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
import UIKit
import QuartzCore

/// A finger that starts on a plain button belongs to ControlsWindow until
/// lift, including time spent in the gaps. Other touches keep their UIKit view.
@MainActor final class TouchSlide {
    @MainActor private struct Press {
        let control: TouchControl
        let extra: ControlAction?
        let owner = UUID()
        let began = CACurrentMediaTime()
        let light = CALayer()

        func send(_ down: Bool) {
            if let pad = control.action.padName {
                GamepadInput.shared.touch(owner: owner, control: control.id,
                                          value: down ? TouchPadAction.sample(pad) : nil)
            } else {
                TouchControlButton.send(control.action, down: down, owner: owner.uuidString)
                if let extra { TouchControlButton.send(extra, down: down, owner: owner.uuidString) }
            }
        }
    }

    private var contacts = MDSlideContacts()
    private var buttons: [MDSlideButton] = []
    private var controls: [TouchControl] = []
    private var screen = CGSize.zero
    private var scale = 1.0
    private var presses: [Int: Press] = [:]

    // Sticks, the combined D-pad, scroll repeat, drag-to-look and buttons with
    // their own timing or toggle gestures keep their existing handlers.
    private static func eligible(_ c: TouchControl) -> Bool {
        guard c.latch != true, c.gyroHold != true, c.dragMouse != true,
              (c.rapid ?? 0) <= 0, (c.longPress ?? 0) <= 0 else { return false }
        switch c.action {
        case .key, .mouseLeft, .mouseRight, .mouseMiddle: return true
        case .pad(let name): return TouchPadAction.latchable(name)
        default: return false
        }
    }

    func accepts(_ point: CGPoint, in size: CGSize) -> Bool {
        let model = TouchControlsModel.shared
        guard model.slideBetweenButtons, model.visible, !model.editing,
              !TouchRingModel.shared.touch.sticky else { return false }
        if screen != size || scale != model.sizeScale || controls != model.controls {
            reset()
            screen = size
            scale = model.sizeScale
            controls = model.controls
            buttons = controls.map { c in
                let s = TouchControlsModel.size(c)
                let corner = s.height * (c.action.padFace == .wide ? 0.30 : 0.50)
                return md_slide_button(c.nx * Double(size.width), c.ny * Double(size.height),
                                       Double(s.width), Double(s.height), Double(corner), Self.eligible(c))
            }
        }
        return target(point) >= 0
    }

    private func target(_ p: CGPoint) -> Int32 {
        md_slide_hit(buttons, buttons.count, Double(p.x), Double(p.y))
    }

    func handle(_ event: UIEvent, in window: UIWindow) {
        guard !buttons.isEmpty, let touches = event.touches(for: window) else { return }
        let model = TouchControlsModel.shared
        guard UIApplication.shared.applicationState == .active, screen == window.bounds.size,
              model.slideBetweenButtons, model.visible, !model.editing,
              scale == model.sizeScale, controls == model.controls,
              !LibraryModel.shared.blocksGameplayTouch, !TouchAutoHide.shared.hidden else {
            reset()
            return
        }
        let count = buttons.count
        var changed = false
        var began = false
        for touch in touches {
            let phase = touch.phase
            guard phase == .began || phase == .moved || phase == .ended || phase == .cancelled else { continue }
            // Only our hit test may enroll a finger. A gesture that starts on
            // the game or on a stick cannot press buttons by crossing them.
            let ending = phase == .ended || phase == .cancelled
            guard ending || touch.view === window else { continue }
            let index = ending ? -1 : target(touch.location(in: window))
            let id = UInt(bitPattern: ObjectIdentifier(touch))
            if md_slide_stage(&contacts, &buttons, count, id, index, phase == .began, ending, phase == .ended) {
                changed = true
                if phase == .began { began = true }
            }
        }
        guard changed else { return }

        // Send every up before any down. In particular, never hold Gas and
        // Brake together when one sample jumps straight across the gap.
        var downs: [Int] = []
        for i in buttons.indices {
            let edge = md_slide_commit(&buttons[i])
            if edge < 0 { lift(i, physical: edge == -2) }
            if edge > 0 { downs.append(i) }
        }
        for i in downs { press(i, in: window) }
        if began && !downs.isEmpty && model.hapticsEnabled {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func press(_ i: Int, in window: UIWindow) {
        release(i) // a new tap overtook the minimum hold of the last one
        let c = controls[i], b = buttons[i]
        let press = Press(control: c, extra: TouchControlButton.extraAction(for: c))
        presses[i] = press
        press.send(true)
        let light = press.light
        light.frame = CGRect(x: b.x - b.halfWidth, y: b.y - b.halfHeight,
                             width: 2 * b.halfWidth, height: 2 * b.halfHeight)
        light.cornerRadius = CGFloat(b.corner)
        light.backgroundColor = UIColor.white.withAlphaComponent(0.22).cgColor
        window.layer.addSublayer(light)
    }

    private func lift(_ i: Int, physical: Bool) {
        guard let press = presses[i] else { return }
        guard physical else { release(i); return }
        let minimum = press.control.action.isPad ? GamepadInput.touchMinimumHold : TouchControlButton.minimumHold
        let remaining = minimum - (CACurrentMediaTime() - press.began)
        guard remaining > 0 else { release(i); return }
        press.light.removeFromSuperlayer()
        let owner = press.owner
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self, self.presses[i]?.owner == owner else { return }
            self.release(i)
        }
    }

    private func release(_ i: Int) {
        guard let press = presses.removeValue(forKey: i) else { return }
        press.light.removeFromSuperlayer()
        press.send(false)
    }

    func reset() {
        for i in Array(presses.keys) { release(i) }
        contacts = MDSlideContacts()
        buttons.removeAll()
        controls.removeAll()
        screen = .zero
    }
}
