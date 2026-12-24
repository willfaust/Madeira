// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import UIKit

/// (key-bar) A bar of keys floating over the running game, opened from the session menu's "Key bar" tile:
/// Esc, Alt+Tab, Alt+Enter, the Windows key, Insert, Ctrl/Alt/Shift as latches, the editing keys and F1-F12.
/// It needs no iOS keyboard (the keyboard's own extra row has the same keys). It never takes the keyboard
/// or touch focus from the game: the window cannot become key and passes every touch outside the bar
/// through. It closes when the session menu opens, when the player quits and when the session ends.
/// Off by default; env.MADEIRA_KEY_BAR = 1 shows the bar. Our own design.
enum LibraryKeyBar {
    static var window: UIWindow?
    static var visible: Bool { window != nil }
    private static var held = Set<Int32>()

    static func toggle() { visible ? hide() : show() }

    static func show() {
        guard DesktopKeys.barEnabled, window == nil,
              let scene = UIApplication.shared.phoneScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) else { return }
        let w = KeyBarWindow(windowScene: scene)
        w.windowLevel = .normal + 101; w.backgroundColor = .clear
        // The bar's window sits above the game's, so its root controller answers the system-UI questions
        // (status bar, home indicator, edge gestures, orientation, pointer lock) with the game window's answers.
        let controller = KeyBarController(); controller.view.backgroundColor = .clear
        controller.game = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
        w.rootViewController = controller
        let bar = makeBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            bar.bottomAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            bar.heightAnchor.constraint(equalToConstant: 56),
        ])
        w.isHidden = false
        window = w
        LogStore.shared.log("[key-bar] shown")
    }

    static func hide() {
        guard window != nil else { return }
        // (hunt-session-keys) Through SessionInput, as the touch controls and the keyboard.
        for code in held { HuntSessionKeys.post(code, 0) }
        held.removeAll()
        window?.isHidden = true
        window = nil
        LogStore.shared.log("[key-bar] hidden")
    }

    private static func makeBar() -> UIView {
        let box = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))
        box.layer.cornerRadius = 14; box.clipsToBounds = true
        let close = UIButton(type: .system)
        close.configuration = .filled()
        close.setImage(UIImage(systemName: "xmark"), for: .normal)
        close.accessibilityLabel = L("Close key bar")
        close.translatesAutoresizingMaskIntoConstraints = false
        close.addAction(UIAction { _ in hide() }, for: .touchUpInside)
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsHorizontalScrollIndicator = false
        let row = UIStackView(); row.axis = .horizontal; row.spacing = 6; row.translatesAutoresizingMaskIntoConstraints = false
        for (title, code) in DesktopKeys.bar {
            let button = UIButton(type: .system); button.configuration = .tinted(); button.setTitle(title, for: .normal)
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
            button.addAction(UIAction { [weak button] _ in
                if DesktopKeys.modifiers.contains(code) {
                    if held.contains(code) { held.remove(code); HuntSessionKeys.post(code, 0) }
                    else { held.insert(code); HuntSessionKeys.post(code, 1) }
                    button?.isSelected = held.contains(code)
                } else if let chord = DesktopKeys.chord(code) {
                    for (key, down) in DesktopKeys.chordEvents(chord, held: held) { HuntSessionKeys.post(key, Int32(down)) }
                } else {
                    HuntSessionKeys.post(code, 1); HuntSessionKeys.post(code, 0)
                }
            }, for: .touchUpInside)
            row.addArrangedSubview(button)
        }
        scroll.addSubview(row)
        box.contentView.addSubview(close); box.contentView.addSubview(scroll)
        NSLayoutConstraint.activate([
            close.leadingAnchor.constraint(equalTo: box.contentView.leadingAnchor, constant: 6),
            close.centerYAnchor.constraint(equalTo: box.contentView.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 44), close.heightAnchor.constraint(equalToConstant: 44),
            scroll.leadingAnchor.constraint(equalTo: close.trailingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: box.contentView.trailingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: box.contentView.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: box.contentView.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: 44),
        ])
        return box
    }
}

/// Mirrors the game window's controller for everything iOS asks the top window about.
final class KeyBarController: UIViewController {
    weak var game: UIViewController?
    override var prefersStatusBarHidden: Bool { game?.prefersStatusBarHidden ?? false }
    override var preferredStatusBarStyle: UIStatusBarStyle { game?.preferredStatusBarStyle ?? .default }
    override var prefersHomeIndicatorAutoHidden: Bool { game?.prefersHomeIndicatorAutoHidden ?? false }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { game?.preferredScreenEdgesDeferringSystemGestures ?? [] }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { game?.supportedInterfaceOrientations ?? .all }
    override var prefersPointerLocked: Bool { game?.prefersPointerLocked ?? false }
}

/// Never the key window (the game keeps keyboard focus); only the bar itself takes touches.
final class KeyBarWindow: UIWindow {
    override var canBecomeKey: Bool { false }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === rootViewController?.view || hit === self ? nil : hit
    }
}
