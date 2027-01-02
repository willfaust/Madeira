// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Fixed editor-panel anchors; changing position never changes the edited view's identity.
enum ControlEditorPanelLayout {
    private static let edge: CGFloat = 8
    private static let toolbarBottom: CGFloat = 78

    static func single(screen: CGSize, controlX: CGFloat, height: CGFloat) -> CGRect {
        let size = panelSize(screen: screen, height: height)
        return anchor(screen: screen, size: size, left: controlX >= screen.width / 2, bottom: false)
    }

    static func group(screen: CGSize, controls: [CGRect], dragged: CGRect?) -> CGRect {
        let size = panelSize(screen: screen, height: 96)
        let middle = screen.width / 2
        let bounds = controls.reduce(CGRect.null) { $0.union($1) }
        let centerX = bounds.isNull ? middle : bounds.midX
        let preferLeft = (dragged?.midX ?? centerX) >= middle
        let crossesMiddle = controls.contains { $0.midX < middle }
            && controls.contains { $0.midX >= middle }
        guard crossesMiddle else {
            return anchor(screen: screen, size: size, left: preferLeft, bottom: false)
        }

        // While dragging, keep the panel on the opposite side of the active button.
        // Otherwise compare fixed corners, counting each selected button equally.
        // Stable candidate order breaks ties without following tiny geometry changes.
        let sides = dragged == nil ? [preferLeft, !preferLeft] : [preferLeft]
        var best = anchor(screen: screen, size: size, left: preferLeft, bottom: false)
        var bestCost = overlap(best, controls: controls)
        for left in sides {
            for bottom in [false, true] {
                let candidate = anchor(screen: screen, size: size, left: left, bottom: bottom)
                let cost = overlap(candidate, controls: controls)
                if cost < bestCost - 0.05 { best = candidate; bestCost = cost }
            }
        }
        return best
    }

    private static func panelSize(screen: CGSize, height: CGFloat) -> CGSize {
        let width = min(340, max(0, (screen.width - 3 * edge) / 2))
        let top = min(toolbarBottom, max(0, screen.height - edge))
        return CGSize(width: width, height: min(height, max(0, screen.height - top - edge)))
    }

    private static func anchor(screen: CGSize, size: CGSize, left: Bool, bottom: Bool) -> CGRect {
        let x = left ? min(edge, max(0, screen.width - size.width))
            : max(0, screen.width - edge - size.width)
        let top = min(toolbarBottom, max(0, screen.height - edge))
        let y = bottom ? max(top, screen.height - edge - size.height) : top
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private static func overlap(_ panel: CGRect, controls: [CGRect]) -> CGFloat {
        controls.reduce(0) { total, control in
            let hit = panel.intersection(control.insetBy(dx: -4, dy: -4))
            guard !hit.isNull, control.width > 0, control.height > 0 else { return total }
            return total + hit.width * hit.height / (control.width * control.height)
        }
    }
}
