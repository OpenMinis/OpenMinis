//
//  FoldAvoidance.swift
//  Minis
//
//  [UI-261024-01] Keeps a floating control group off the hinge of a
//  half-folded iPhone Duo.
//

import SwiftUI

/// [UI-261024-01] Moves the view it modifies off a *division* reserved region
/// (the hinge of a half-folded iPhone Duo) by a small offset.
///
/// iOS 27.1 reports the fold as a reserved region of kind `.division`. When
/// the active region overlaps this view, the view is offset just far enough
/// to clear it: towards the trailing side for a vertical fold (book posture),
/// downwards for a horizontal one (tabletop posture). Only small moves are
/// made - if clearing the fold would take more than `maxShift`, the view
/// stays where it is rather than jumping across the screen, so controls keep
/// their place relative to the content in every posture. Scrolling content
/// is not shifted; only the floating controls carry this modifier.
///
/// The frame of the region comes in the view's own coordinate space with
/// layout direction mirrored, so "trailing" is +x in a right-to-left layout
/// too. Below iOS 27.1, or with no active fold, this is a no-op.
struct FoldAvoidance: ViewModifier {
    /// The largest offset made to clear the fold, in points.
    var maxShift: CGFloat = 96

    @State private var shift: CGSize = .zero

    func body(content: Content) -> some View {
        // The offset is applied first and the measuring reader after it:
        // `.offset` moves the drawing, not the layout frame, so the reader
        // keeps measuring the UNshifted place. Measuring the shifted one would
        // feed back - clear of the fold, the shift would drop to zero, and the
        // group would oscillate.
        content
            .offset(shift)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { shift = Self.shift(in: proxy, maxShift: maxShift) }
                        .onChange(of: Self.shift(in: proxy, maxShift: maxShift)) { new in
                            withAnimation(.easeInOut(duration: 0.25)) { shift = new }
                        }
                }
            }
    }

    private static func shift(in proxy: GeometryProxy, maxShift: CGFloat) -> CGSize {
        guard #available(iOS 27.1, *) else { return .zero }
        let own = CGRect(origin: .zero, size: proxy.size)
        let folds = proxy.reservedRegions(kind: .division).filter(\.isActive).map(\.frame)
        return clearance(of: own, from: folds, maxShift: maxShift)
    }

    // BEGIN clearance
    /// The offset that moves `own` off every fold it overlaps: a fold taller
    /// than wide (book posture) pushes it to the trailing (+x) side, a fold
    /// wider than tall (tabletop) pushes it down (+y). Zero when nothing
    /// overlaps, or when clearing would take more than `maxShift`.
    static func clearance(of own: CGRect, from folds: [CGRect], maxShift: CGFloat) -> CGSize {
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        for fold in folds where fold.intersects(own) {
            if fold.height >= fold.width {
                dx = max(dx, fold.maxX - own.minX)
            } else {
                dy = max(dy, fold.maxY - own.minY)
            }
        }
        if dx > maxShift { dx = 0 }
        if dy > maxShift { dy = 0 }
        return CGSize(width: dx, height: dy)
    }
    // END clearance
}

extension View {
    /// [UI-261024-01] See `FoldAvoidance`.
    func avoidingFold(maxShift: CGFloat = 96) -> some View {
        modifier(FoldAvoidance(maxShift: maxShift))
    }
}
