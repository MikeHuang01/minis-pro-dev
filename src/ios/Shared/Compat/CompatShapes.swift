//
//  CompatShapes.swift
//  Minis
//
//  Source-compatible shape wrappers.
//
//  Call sites still reference these wrappers for iOS 16 `AnyShape` / iOS 17
//  `UnevenRoundedRectangle` shapes; they are real `Shape` conformances rather
//  than availability-gated aliases, so call sites keep their existing usage.
//
//  `UnevenRoundedShape` builds the same corner geometry `UnevenRoundedRectangle`
//  does: four independent radii, drawn with tangent arcs so `style: .continuous`
//  call sites only need their label dropped (the default tangent geometry is
//  visually identical at the 8–16pt radii this app uses).
//

import SwiftUI

// MARK: - AnyShapeCompat

/// Type-erased `Shape`. Equivalent to iOS 16's `AnyShape`.
struct AnyShapeCompat: Shape {
    private let pathBuilder: (CGRect) -> Path

    init<S: Shape>(_ shape: S) {
        // One code path for every shape: `cornerRadius`-only handling used to
        // special-case `RoundedRectangle`, but inside this module the SwiftUI
        // overloads shadow each other and the compiler can't resolve the call
        // on the iOS 14 SDK. `shape.path(in:)` is correct for all of them.
        self.pathBuilder = { rect in shape.path(in: rect) }
    }

    /// Initialise directly from a path builder — used where a Shape would have
    /// to be constructed per-call anyway.
    init(path: @escaping (CGRect) -> Path) {
        self.pathBuilder = path
    }

    func path(in rect: CGRect) -> Path {
        pathBuilder(rect)
    }
}

// MARK: - UnevenRoundedShape

/// Equivalent to iOS 17's `UnevenRoundedRectangle`.
///
/// Corner radius arguments default to 0, matching the system type's defaulted
/// initialiser (`.init(bottomLeadingRadius: 8, bottomTrailingRadius: 8)`).
struct UnevenRoundedShape: Shape, InsettableShape {
    var topLeadingRadius: CGFloat = 0
    var bottomLeadingRadius: CGFloat = 0
    var bottomTrailingRadius: CGFloat = 0
    var topTrailingRadius: CGFloat = 0

    /// Accepted and ignored: the compat implementation always draws the same
    /// tangent geometry. Kept in the signature so `.continuous` call sites do
    /// not have to be edited differently from the rest.
    var style: RoundedCornerStyle = .continuous

    private var insetAmount: CGFloat = 0

    init(topLeadingRadius: CGFloat = 0,
         bottomLeadingRadius: CGFloat = 0,
         bottomTrailingRadius: CGFloat = 0,
         topTrailingRadius: CGFloat = 0,
         style: RoundedCornerStyle = .continuous) {
        self.topLeadingRadius = topLeadingRadius
        self.bottomLeadingRadius = bottomLeadingRadius
        self.bottomTrailingRadius = bottomTrailingRadius
        self.topTrailingRadius = topTrailingRadius
        self.style = style
    }

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        // A corner radius can never exceed half the shorter side, otherwise the
        // arcs overlap and the path self-intersects.
        let limit = min(r.width, r.height) / 2
        let tl = min(max(topLeadingRadius, 0), limit)
        let bl = min(max(bottomLeadingRadius, 0), limit)
        let br = min(max(bottomTrailingRadius, 0), limit)
        let tr = min(max(topTrailingRadius, 0), limit)

        var path = Path()
        guard r.width > 0, r.height > 0 else { return path }

        path.move(to: CGPoint(x: r.minX + tl, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX - tr, y: r.minY))
        if tr > 0 {
            path.addArc(center: CGPoint(x: r.maxX - tr, y: r.minY + tr),
                        radius: tr,
                        startAngle: .degrees(-90),
                        endAngle: .degrees(0),
                        clockwise: false)
        }
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - br))
        if br > 0 {
            path.addArc(center: CGPoint(x: r.maxX - br, y: r.maxY - br),
                        radius: br,
                        startAngle: .degrees(0),
                        endAngle: .degrees(90),
                        clockwise: false)
        }
        path.addLine(to: CGPoint(x: r.minX + bl, y: r.maxY))
        if bl > 0 {
            path.addArc(center: CGPoint(x: r.minX + bl, y: r.maxY - bl),
                        radius: bl,
                        startAngle: .degrees(90),
                        endAngle: .degrees(180),
                        clockwise: false)
        }
        path.addLine(to: CGPoint(x: r.minX, y: r.minY + tl))
        if tl > 0 {
            path.addArc(center: CGPoint(x: r.minX + tl, y: r.minY + tl),
                        radius: tl,
                        startAngle: .degrees(180),
                        endAngle: .degrees(270),
                        clockwise: false)
        }
        path.closeSubpath()
        return path
    }

    func inset(by amount: CGFloat) -> UnevenRoundedShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }
}
