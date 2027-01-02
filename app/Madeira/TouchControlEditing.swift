// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 thebcd69 (BCD)
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
// Modified for Madeira on 2026-12-26: native TouchControl shapes, transient edit state,
// cancellation handling and a shared scale clamp. Adapted from BCDTouchLive.swift and
// BCDTouchControls.swift, sky9662/bcd-games at 2fa14a0b1fcdd983f51897ff425e5f2c2ecdf917.

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Editor-only state. No selection, gesture baseline or guide enters a saved layout.
struct TouchControlEditState {
    private(set) var selection: Set<UUID> = []
    private(set) var alignmentX: CGFloat?
    private(set) var alignmentY: CGFloat?
    private(set) var pinching = false
    private var dragID: UUID?
    var draggedControlID: UUID? { dragID }
    private(set) var panelResizeControls: [TouchControl]?
    private var dragWasPinched = false
    private var origins: [UUID: CGPoint] = [:]
    private var pinchScales: [UUID: Double] = [:]

    mutating func select(_ ids: Set<UUID>, controls: [TouchControl]) {
        selection = ids.intersection(Set(controls.map(\.id)))
        cancelGestures()
    }

    mutating func cancelGestures() {
        origins = [:]; pinchScales = [:]; dragID = nil
        panelResizeControls = nil
        pinching = false; dragWasPinched = false
        alignmentX = nil; alignmentY = nil
    }

    mutating func setPanelResizing(_ resizing: Bool, controls: [TouchControl]) {
        if !resizing { panelResizeControls = nil }
        else if panelResizeControls == nil { panelResizeControls = controls }
    }

    mutating func beginDrag(_ id: UUID, controls: [TouchControl]) {
        guard !pinching, dragID == nil else { return }
        if !selection.contains(id) { select([id], controls: controls) }
        dragID = id; dragWasPinched = false
        alignmentX = nil; alignmentY = nil
        // A locked member may be selected, but cannot initiate a group move.
        guard controls.first(where: { $0.id == id })?.locked != true else { return }
        origins = Dictionary(uniqueKeysWithValues: controls
            .filter { selection.contains($0.id) && $0.locked != true }
            .map { ($0.id, CGPoint(x: $0.nx, y: $0.ny)) })
    }

    mutating func drag(_ id: UUID, controls: [TouchControl], delta: CGSize,
                       screen: CGSize, sizeScale: Double) -> [TouchControl] {
        guard !pinching, dragID == id, !origins.isEmpty,
              screen.width.isFinite, screen.height.isFinite, screen.width > 0, screen.height > 0,
              delta.width.isFinite, delta.height.isFinite else { return controls }
        let movable = controls.filter { origins[$0.id] != nil && $0.locked != true }
        guard !movable.isEmpty else { return controls }
        let activeOrigins = origins.filter { key, _ in movable.contains { $0.id == key } }
        // One common translation keeps relative positions, even at the screen edge.
        let minDX = activeOrigins.values.map { 0.03 - Double($0.x) }.max()!
        let maxDX = activeOrigins.values.map { 0.97 - Double($0.x) }.min()!
        let minDY = activeOrigins.values.map { 0.03 - Double($0.y) }.max()!
        let maxDY = activeOrigins.values.map { 0.97 - Double($0.y) }.min()!
        guard minDX <= maxDX, minDY <= maxDY else { return controls }
        var dx = min(max(Double(delta.width / screen.width), minDX), maxDX)
        var dy = min(max(Double(delta.height / screen.height), minDY), maxDY)
        let xSnap = Self.snapTranslation(axisX: true, dx: dx, dy: dy, bounds: minDX...maxDX,
            screen: screen, controls: controls, selected: selection, origins: activeOrigins, sizeScale: sizeScale)
        if let xSnap { dx += xSnap.offset }
        let ySnap = Self.snapTranslation(axisX: false, dx: dx, dy: dy, bounds: minDY...maxDY,
            screen: screen, controls: controls, selected: selection, origins: activeOrigins, sizeScale: sizeScale)
        if let ySnap { dy += ySnap.offset }
        alignmentX = xSnap?.line; alignmentY = ySnap?.line
        return controls.map { c in
            guard let origin = activeOrigins[c.id] else { return c }
            var c = c
            c.nx = Double(origin.x) + dx; c.ny = Double(origin.y) + dy
            return c
        }
    }

    mutating func endDrag(_ id: UUID, moved: Bool, controls: [TouchControl]) {
        guard dragID == id else { return }
        let tap = !moved && !dragWasPinched && !pinching
        origins = [:]; dragID = nil
        alignmentX = nil; alignmentY = nil
        if tap { select([id], controls: controls) }
    }

    mutating func pinch(_ factor: Double, controls: [TouchControl]) -> [TouchControl] {
        guard factor.isFinite, factor > 0 else { return controls }
        if !pinching {
            pinching = true; dragWasPinched = true; origins = [:]
            alignmentX = nil; alignmentY = nil
            pinchScales = Dictionary(uniqueKeysWithValues: controls
                .filter { selection.contains($0.id) && $0.locked != true }
                .map { ($0.id, $0.scale) })
        }
        return Self.resized(controls, scales: pinchScales, factor: factor)
    }

    mutating func endPinch() {
        pinchScales = [:]; pinching = false
        // Leave a drag interrupted by the pinch inert until its own end/cancellation.
    }

    static func size(_ c: TouchControl, sizeScale: Double) -> CGSize {
        c.action.controlSize(diameter: CGFloat(64 * c.scale * sizeScale))
    }

    static func frame(_ c: TouchControl, screen: CGSize, sizeScale: Double) -> CGRect {
        let s = size(c, sizeScale: sizeScale)
        return CGRect(x: CGFloat(c.nx) * screen.width - s.width / 2,
                      y: CGFloat(c.ny) * screen.height - s.height / 2, width: s.width, height: s.height)
    }

    static func selected(in rect: CGRect, controls: [TouchControl], screen: CGSize,
                         sizeScale: Double) -> Set<UUID> {
        Set(controls.filter { frame($0, screen: screen, sizeScale: sizeScale).intersects(rect.standardized) }.map(\.id))
    }

    /// Clamp the common multiplier so differently sized members retain their proportions.
    static func resized(_ controls: [TouchControl], scales: [UUID: Double], factor: Double) -> [TouchControl] {
        let editable = controls.filter { scales[$0.id] != nil && $0.locked != true }
        guard factor.isFinite, factor > 0, !editable.isEmpty,
              editable.allSatisfy({ scales[$0.id]!.isFinite && scales[$0.id]! > 0 }) else { return controls }
        let lower = editable.map { 0.5 / scales[$0.id]! }.max()!
        let upper = editable.map { 3.0 / scales[$0.id]! }.min()!
        guard lower <= upper else { return controls }
        let multiplier = min(max(factor, lower), upper)
        return controls.map { c in
            guard c.locked != true, let base = scales[c.id] else { return c }
            var c = c; c.scale = base * multiplier; return c
        }
    }

    // BCD's nearest edge/centre within 7 pt; ignore targets more than 80 pt away
    // on the other axis. Always enabled for one or several selected controls.
    private static func snapTranslation(axisX: Bool, dx: Double, dy: Double,
                                 bounds: ClosedRange<Double>, screen: CGSize,
                                 controls: [TouchControl], selected: Set<UUID>, origins: [UUID: CGPoint], sizeScale: Double)
        -> (offset: Double, line: CGFloat)? {
        let length = Double(axisX ? screen.width : screen.height)
        let otherLength = Double(axisX ? screen.height : screen.width)
        guard length > 0, otherLength > 0 else { return nil }
        let moving = controls.filter { origins[$0.id] != nil }
        let fixed = controls.filter { !selected.contains($0.id) }
        var bestDistance = 7.0
        var best: (offset: Double, line: CGFloat)?
        for m in moving {
            guard let origin = origins[m.id] else { continue }
            let movingSize = size(m, sizeScale: sizeScale)
            let movingCenter = axisX ? (Double(origin.x) + dx) * length : (Double(origin.y) + dy) * length
            let movingCrossCenter = axisX ? (Double(origin.y) + dy) * otherLength
                                          : (Double(origin.x) + dx) * otherLength
            let movingHalf = Double(axisX ? movingSize.width : movingSize.height) / 2
            let movingCrossHalf = Double(axisX ? movingSize.height : movingSize.width) / 2
            for target in fixed {
                let fixedSize = size(target, sizeScale: sizeScale)
                let fixedCenter = (axisX ? target.nx : target.ny) * length
                let fixedCrossCenter = (axisX ? target.ny : target.nx) * otherLength
                let fixedHalf = Double(axisX ? fixedSize.width : fixedSize.height) / 2
                let fixedCrossHalf = Double(axisX ? fixedSize.height : fixedSize.width) / 2
                // Do not snap to a control located far away on the other axis.
                let crossGap = abs(movingCrossCenter - fixedCrossCenter) - movingCrossHalf - fixedCrossHalf
                if crossGap > 80 { continue }
                for source in [movingCenter - movingHalf, movingCenter, movingCenter + movingHalf] {
                    for destination in [fixedCenter - fixedHalf, fixedCenter, fixedCenter + fixedHalf] {
                        let distance = destination - source
                        let normalized = distance / length
                        let translation = (axisX ? dx : dy) + normalized
                        if abs(distance) <= bestDistance && bounds.contains(translation) {
                            bestDistance = abs(distance)
                            best = (normalized, CGFloat(destination))
                        }
                    }
                }
            }
        }
        return best
    }

}
