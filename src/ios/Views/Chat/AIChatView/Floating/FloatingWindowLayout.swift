//
//  FloatingWindowLayout.swift
//  MinisApp
//
//  [FEAT-261108-03] Geometry of the in-app floating windows. [G10] A window
//  is a round icon on a screen edge, or its content's own preview opened
//  over the chat (nothing drawn here then). This file places the icon: which edge, how high, what it keeps clear of (safe
//  area, keyboard, composer, the controls around it, a fold, the other
//  icons), and iPhone Duo's dock slot in its vertical bar.
//
//  Pure value code (CoreGraphics only). An icon is stored as an edge plus a
//  fraction of the usable height, never as an absolute frame, so a keyboard
//  rising or a rotation re-places it by the same rule that placed it.
//  MinisTests/Standalone/FloatingWindowLayoutTests.swift compiles this file
//  on its own.
//

import CoreGraphics
import Foundation

// BEGIN FloatingWindowLayout
enum FloatingEdge: String, Equatable {
    case leading, trailing
}

/// Edge insets without UIKit, so the layout compiles on its own.
struct FloatingInsets: Equatable {
    var top: CGFloat = 0
    var left: CGFloat = 0
    var bottom: CGFloat = 0
    var right: CGFloat = 0
}

/// What a window has to stay clear of, besides the screen edges.
struct FloatingAvoidance: Equatable {
    /// The host window's safe area.
    var safeArea = FloatingInsets()
    /// How far the keyboard reaches up from the bottom of the bounds (0 when hidden).
    var keyboardHeight: CGFloat = 0
    /// The chat composer's height, which sits above the keyboard or the
    /// bottom safe area (0 when no chat is on screen).
    var composerHeight: CGFloat = 0
    /// [FEAT-261108-03 G4] Controls a minimized bubble must never cover, in
    /// host-window coordinates: the scroll-to-top / bottom buttons, the
    /// download and pending-question buttons, the input bar, the keyboard,
    /// the home FAB, the audio PiP capsule and the read-aloud capsule.
    var obstacles: [CGRect] = []
    /// The hinge of a half-folded device (reserved regions of kind
    /// `.division`, see FoldAvoidance), host-window coordinates.
    var folds: [CGRect] = []
    /// [FEAT-261108-03 G12] The chat page's own column, host-window
    /// coordinates (the page reports its frame; nil before it has). With the
    /// session list beside it (iPhone Duo / iPad split view) the icons stay
    /// in this column, not over the list; with iPhone Duo's vertical bar the
    /// column ends where the bar starts. A single-column layout reports the
    /// whole window: no change.
    var column: CGRect?

    /// Height covered at the bottom: the composer on top of whichever is
    /// taller, the keyboard or the home-indicator area.
    var bottomObstruction: CGFloat {
        max(safeArea.bottom, keyboardHeight) + max(0, composerHeight)
    }
}

/// [FEAT-261108-03 G5] iPhone Duo's vertical bar as the chat page sees it:
/// the system puts the page's bars in a column at one side of the window (the
/// outer screen; the inner one in landscape). The system does not expose its
/// items' frames, so the page reports what it knows: its own content frame
/// (the column is the rest of the window on that side) and how many items
/// the column's bottom group shows (read replies, and the scroll jumps /
/// "Questions Waiting" when they are up).
struct FloatingVerticalBar: Equatable {
    /// The chat page's frame, host-window coordinates (the bar is outside it).
    var contentFrame: CGRect
    /// Items in the bar's bottom group (read replies is always there).
    var bottomItems: Int
}

/// [G7] Where one icon wants to be: its edge and height, or the bar slot.
struct FloatingBubblePlacement: Equatable {
    var edge: FloatingEdge
    var yFraction: CGFloat
    var inBarSlot = false
}

enum FloatingWindowLayout {
    /// Gap kept to every edge of the usable area.
    static let margin: CGFloat = 8
    /// Diameter of the icon (a collapsed window).
    static let bubbleSize: CGFloat = 52
    /// [G9] Where an icon the user has not placed asks to sit: the lowest
    /// spot of its edge (just above the tool status bar / input bar, or the
    /// keyboard). Moved up only when something is there. (G7 asked for 0.6
    /// of the height, leaving a wide gap above the composer.)
    static let defaultBubbleYFraction: CGFloat = 1

    /// The rectangle icons may occupy. When the obstructions leave less than
    /// a usable minimum, the composer is ignored first, then the keyboard, so
    /// an icon always has somewhere to go.
    static func usableRect(bounds: CGSize, avoid: FloatingAvoidance) -> CGRect {
        // [G12] Left and right: the safe area, narrowed to the chat page's
        // column when it reports one that can hold an icon.
        var left = avoid.safeArea.left, right = bounds.width - avoid.safeArea.right
        if let c = avoid.column, c.width > 0, c.height > 0 {
            let l = max(left, c.minX), r = min(right, c.maxX)
            if r - l >= bubbleSize + 2 * margin { (left, right) = (l, r) }
        }
        func rect(bottom: CGFloat) -> CGRect {
            // [G9] The bottom edge keeps the icons' own 6 pt gap from what is
            // below (composer, keyboard, home indicator), not the 8 pt margin.
            let x = left + margin
            let y = avoid.safeArea.top + margin
            let w = right - left - 2 * margin
            let h = bounds.height - avoid.safeArea.top - bottom - margin - bubbleGap
            return CGRect(x: x, y: y, width: max(0, w), height: max(0, h))
        }
        let minHeight: CGFloat = 90
        let full = rect(bottom: avoid.bottomObstruction)
        if full.height >= minHeight { return full }
        let noComposer = rect(bottom: max(avoid.safeArea.bottom, avoid.keyboardHeight))
        if noComposer.height >= minHeight { return noComposer }
        return rect(bottom: avoid.safeArea.bottom)
    }

    /// [FEAT-261108-03 G4] Gap a bubble keeps from an obstacle or a fold.
    static let bubbleGap: CGFloat = 6

    /// [G4] The edge a window minimizes to (owner: "prefer the left, it has
    /// more room"): the leading edge - the trailing side has the scroll
    /// buttons, the audio capsule and the right-aligned message actions -
    /// unless the user dragged this window's bubble to the trailing edge
    /// (`preferred`). An edge with no free spot along it (a panel or a fold
    /// covering it) gives way to the other one.
    static func minimizedEdge(preferred: FloatingEdge?, bounds: CGSize, avoid: FloatingAvoidance) -> FloatingEdge {
        let first = preferred ?? .leading
        let other: FloatingEdge = first == .leading ? .trailing : .leading
        if freeBubbleY(edge: first, bounds: bounds, avoid: avoid, wantY: nil) != nil { return first }
        return freeBubbleY(edge: other, bounds: bounds, avoid: avoid, wantY: nil) != nil ? other : first
    }

    /// The bubble on `edge`, its centre at `yFraction` of the usable height
    /// (safe area, keyboard and composer already left out), then moved up or
    /// down - whichever is nearer - off every obstacle and fold that lies
    /// along that edge. With no free spot at all it keeps the asked place.
    static func bubbleFrame(edge: FloatingEdge, yFraction: CGFloat, bounds: CGSize,
                            avoid: FloatingAvoidance) -> CGRect {
        let usable = usableRect(bounds: bounds, avoid: avoid)
        let f = min(max(yFraction, 0), 1)
        let travel = max(0, usable.height - bubbleSize)
        let want = usable.minY + travel * f
        let y = freeBubbleY(edge: edge, bounds: bounds, avoid: avoid, wantY: want) ?? want
        return CGRect(x: bubbleX(edge: edge, usable: usable), y: y, width: bubbleSize, height: bubbleSize)
    }

    private static func bubbleX(edge: FloatingEdge, usable: CGRect) -> CGFloat {
        edge == .leading ? usable.minX : usable.maxX - bubbleSize
    }

    /// [G12] The edge a bubble dragged to `centerX` snaps to: the nearer side
    /// of the chat column (not of the window), so a drop over the session
    /// list lands on the column's leading edge.
    static func dragEdge(centerX: CGFloat, bounds: CGSize, avoid: FloatingAvoidance) -> FloatingEdge {
        centerX < usableRect(bounds: bounds, avoid: avoid).midX ? .leading : .trailing
    }

    /// [G7] Every icon on screen at once (up to three per chat), none on
    /// another: placed one after the other, each keeping clear of those
    /// already placed as of any other obstacle. An icon in iPhone Duo's bar
    /// slot goes first, so the others avoid the slot. Same order in as out.
    static func bubbleFrames(_ bubbles: [FloatingBubblePlacement], bar: FloatingVerticalBar?,
                             bounds: CGSize, avoid: FloatingAvoidance) -> [CGRect] {
        var frames = [CGRect](repeating: .zero, count: bubbles.count)
        var taken: [CGRect] = []
        let order = bubbles.indices.sorted { (bubbles[$0].inBarSlot ? 0 : 1, $0) < (bubbles[$1].inBarSlot ? 0 : 1, $1) }
        for i in order {
            var a = avoid
            a.obstacles += taken
            let b = bubbles[i]
            let f = (b.inBarSlot ? barSlotFrame(bar: bar, bounds: bounds, avoid: a) : nil)
                ?? bubbleFrame(edge: b.edge, yFraction: b.yFraction, bounds: bounds, avoid: a)
            frames[i] = f
            taken.append(f)
        }
        return frames
    }

    // MARK: [G5] The vertical bar's dock slot

    /// Sizes of iPhone Duo's vertical bar, measured on the owner's outer-screen
    /// screenshot (3 px/pt): a single round item (read replies) is ~46 pt; a
    /// group of items is a capsule of ~49 pt per item; groups are ~14 pt apart;
    /// the bottom group ends ~23 pt above the window's bottom edge.
    static let barItemSize: CGFloat = 46
    static let barItemPitch: CGFloat = 49
    static let barGroupGap: CGFloat = 14
    static let barBottomGap: CGFloat = 23

    /// [G12] The widest strip that is still a bar: the measured column is
    /// 79-91 pt; anything wider beside the page is another column (the
    /// session list of a split view, 300+ pt), not the bar.
    static let barColumnMaxWidth: CGFloat = 160

    /// The bar's column: the strip between the page's content and the
    /// window's edge on the wider side (trailing on the outer screen) among
    /// the strips a bar can be. Nil when no strip can hold a bar item.
    static func barColumn(bar: FloatingVerticalBar, bounds: CGSize, safeArea: FloatingInsets) -> CGRect? {
        func fits(_ w: CGFloat) -> Bool { w >= barItemSize && w <= barColumnMaxWidth }
        let trailingWidth = bounds.width - safeArea.right - bar.contentFrame.maxX
        let leadingWidth = bar.contentFrame.minX - safeArea.left
        let trailing = CGRect(x: bar.contentFrame.maxX, y: 0, width: trailingWidth, height: bounds.height)
        let leading = CGRect(x: safeArea.left, y: 0, width: leadingWidth, height: bounds.height)
        switch (fits(trailingWidth), fits(leadingWidth)) {
        case (true, true): return trailingWidth >= leadingWidth ? trailing : leading
        case (true, false): return trailing
        case (false, true): return leading
        case (false, false): return nil
        }
    }

    /// [G5] The minimized bubble's dock slot in the vertical bar: a bar-item
    /// sized disc in the column, right above the bottom group (read replies
    /// at the bottom, the scroll jumps above it when shown), one group gap
    /// apart - where the owner marked it. Nil without a bar, when the column
    /// is too narrow, or when the slot would meet an obstacle (keyboard...)
    /// or a fold: the bubble then follows the edge rules (bubbleFrame).
    static func barSlotFrame(bar: FloatingVerticalBar?, bounds: CGSize, avoid: FloatingAvoidance) -> CGRect? {
        guard let bar, let column = barColumn(bar: bar, bounds: bounds, safeArea: avoid.safeArea) else { return nil }
        let items = max(1, bar.bottomItems)
        let group = items == 1 ? barItemSize : CGFloat(items) * barItemPitch
        let y = bounds.height - barBottomGap - group - barGroupGap - barItemSize
        let slot = CGRect(x: column.midX - barItemSize / 2, y: y, width: barItemSize, height: barItemSize)
        guard slot.minY >= avoid.safeArea.top else { return nil }
        let blocked = (avoid.obstacles + avoid.folds)
            .filter { $0.width > 0 && $0.height > 0 }
            .contains { $0.insetBy(dx: -bubbleGap, dy: -bubbleGap).intersects(slot) }
        return blocked ? nil : slot
    }

    /// [G5] Whether a bubble dropped with its centre at `point` goes into the
    /// slot: dropped in the bar's column.
    static func dropsInBarSlot(_ point: CGPoint, bar: FloatingVerticalBar?, bounds: CGSize,
                               safeArea: FloatingInsets) -> Bool {
        guard let bar, let column = barColumn(bar: bar, bounds: bounds, safeArea: safeArea) else { return false }
        return column.contains(point)
    }

    /// The free y nearest `wantY` (nil: any free y, the top one first) for a
    /// bubble on `edge`, or nil when the whole edge is blocked.
    static func freeBubbleY(edge: FloatingEdge, bounds: CGSize, avoid: FloatingAvoidance,
                            wantY: CGFloat?) -> CGFloat? {
        let usable = usableRect(bounds: bounds, avoid: avoid)
        let lo = usable.minY, hi = usable.minY + max(0, usable.height - bubbleSize)
        let x = bubbleX(edge: edge, usable: usable)
        let blocks = (avoid.obstacles + avoid.folds)
            .filter { $0.width > 0 && $0.height > 0 }
            .map { $0.insetBy(dx: -bubbleGap, dy: -bubbleGap) }
            .filter { $0.minX < x + bubbleSize && $0.maxX > x }
        func free(_ y: CGFloat) -> Bool {
            let r = CGRect(x: x, y: y, width: bubbleSize, height: bubbleSize)
            return !blocks.contains { $0.intersects(r) }
        }
        let want = min(max(wantY ?? lo, lo), hi)
        var candidates = [want, lo, hi]
        for b in blocks { candidates += [b.minY - bubbleSize, b.maxY] }
        return candidates
            .filter { $0 >= lo - 0.01 && $0 <= hi + 0.01 && free($0) }
            .min { abs($0 - want) < abs($1 - want) }
    }

    /// Where along the edge a bubble dropped at `centerY` rests.
    static func bubbleYFraction(centerY: CGFloat, bounds: CGSize, avoid: FloatingAvoidance) -> CGFloat {
        let usable = usableRect(bounds: bounds, avoid: avoid)
        let travel = usable.height - bubbleSize
        guard travel > 0 else { return 0 }
        return min(max((centerY - bubbleSize / 2 - usable.minY) / travel, 0), 1)
    }

}
/// [FEAT-261108-03 D1] Sizes of the floating window's controls, matched to
/// the system Picture in Picture window.
///
/// How they were measured: the owner's device screenshot shows a system PiP
/// window next to ours. The composer's "+" button, 34 pt in code
/// (AIChatView+ComposerControls), spans 102 px there (ring edge to ring
/// edge, pixel scan), so the shot is 3.0 px/pt. On the PiP window (744 px =
/// 248 pt wide) the close button is a 105 px circle (35 pt), the button
/// capsule is 105 px tall (35 pt) and 231 px wide for two buttons (38.5 pt
/// per button), both sit 39 px (13 pt) from the top / side edges, the close
/// glyph is ~35 px (12 pt) and the capsule glyphs ~40 px (13-14 pt), and the
/// window's straight border starts 80 px from each corner (27 pt corner
/// radius). A real system PiP on the vphone was not measured.
enum FloatingChromeMetrics {
    /// [G10] Only the audio bar's play / pause (the long-press preview) uses
    /// these now: the floating frame and its capsule are gone.
    static let buttonDiameter: CGFloat = 35
    static let edgeInset: CGFloat = 13
    /// Apple's minimum touch target; small controls get a bigger hit shape.
    static let minHitTarget: CGFloat = 44

    /// Extra hit margin around a control of `visual` size, so the touch
    /// target is at least `minHitTarget`.
    static func hitOutset(visual: CGFloat) -> CGFloat {
        max(0, (minHitTarget - visual) / 2)
    }
}
// END FloatingWindowLayout

// BEGIN FloatingPullRules
/// [FEAT-261108-03] Phase 1, second delivery: pulling a preview down can
/// shrink it into a floating window. A preview's pull now has three outcomes
/// instead of two:
///   - a short pull springs back;
///   - a pull past the preview's own dismiss distance closes it, as before;
///   - a long pull (past `floatThreshold`) floats it, when floating is
///     allowed (master switch on and a local chat on screen).
/// The close button still closes. With floating not allowed the rule is the
/// old two-way one, unchanged.
///
/// A system sheet (link / HTML preview) decides by itself whether it is
/// dismissed; the pull length at release only picks close or float.
enum FloatingPullRules {
    /// The float distance never goes below this (a short screen, a sheet).
    static let minFloatPull: CGFloat = 200
    /// ...and is this share of the preview's height on a tall one.
    static let floatFraction: CGFloat = 0.28

    static func floatThreshold(containerHeight: CGFloat) -> CGFloat {
        max(minFloatPull, containerHeight * floatFraction)
    }

    enum Outcome: Equatable { case stay, dismiss, float }

    static func outcome(pulled: CGFloat, dismissThreshold: CGFloat,
                        containerHeight: CGFloat, floatAllowed: Bool) -> Outcome {
        if floatAllowed, pulled >= floatThreshold(containerHeight: containerHeight) { return .float }
        return pulled >= dismissThreshold ? .dismiss : .stay
    }

    /// The hint pill shown while pulling: nothing until the pull would close
    /// the preview, then "keep pulling", then "release".
    enum Hint: Equatable { case none, keepPulling, release }

    static func hint(pulled: CGFloat, dismissThreshold: CGFloat,
                     containerHeight: CGFloat, floatAllowed: Bool) -> Hint {
        guard floatAllowed, pulled >= dismissThreshold else { return .none }
        return pulled >= floatThreshold(containerHeight: containerHeight) ? .release : .keepPulling
    }

    /// A system sheet that went away right after a pull ended: float it only
    /// when that pull was long enough and recent (a flick that dismissed the
    /// sheet from a short pull closes it, as before; so does a release that
    /// snapped back, followed later by the close button).
    static let armedLifetime: TimeInterval = 1.5

    static func sheetDismissFloats(armedAt: Date?, now: Date) -> Bool {
        guard let armedAt else { return false }
        let age = now.timeIntervalSince(armedAt)
        return age >= 0 && age <= armedLifetime
    }
}
// END FloatingPullRules
