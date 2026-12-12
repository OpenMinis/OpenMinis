//
//  MessageListV3Coordinator+PreviewTuck.swift
//  Minis - V3 chat message list (Agent/MessageList/CollectionViewMessageListV3)
//
//  [FEAT-261025-03] With the tool preview thumbnail on the trailing side of
//  the tool status bar, a last line that ends short of the thumbnail runs
//  down beside it: the list's bottom inset gives back the height the
//  thumbnail stands above the status bar.
//
//  Seam: one `extension CollectionViewMessageListV3.Coordinator`, plus the
//  dock the tool bar publishes and the marker the footer's typing indicator
//  carries. Stored state is `previewTuck` in MessageListV3Coordinator.swift.
//
//  File map and split rules: CollectionViewMessageListV3.swift (this folder).
//

import CoreText
import SwiftUI
import UIKit

private let tuckLog = AppLogger(category: "PreviewTuck")

// MARK: - Dock

/// [FEAT-261025-03] Where the tool preview thumbnail rests and how far its
/// top stands above the status bar's. Published by `FloatingToolBar` (in the
/// global space, only while the thumbnail is on the trailing side and shown),
/// shifted into the message list's own space by AIChatView.
///
/// The resting place, not the drawn one: the drag offset is left out, so a
/// drag in progress does not move the list.
struct ToolPreviewDock: Equatable {
    var frame: CGRect
    /// The thumbnail's top above the status bar's top: what the list gives
    /// back beside it.
    var rise: CGFloat
    /// It sits on the right (left-to-right trailing); on the left when
    /// trailing is the left edge (right-to-left).
    var onRight: Bool

    /// The thumbnail in a collapsed bar of `bar`: bottom-aligned, `width`
    /// wide, `sideInset` in from its side, as tall as the bar (it is the
    /// bar's tallest part).
    static func resting(inBar bar: CGRect, onRight: Bool, width: CGFloat, sideInset: CGFloat,
                        statusBarHeight: CGFloat) -> ToolPreviewDock? {
        guard bar.width > width + sideInset, statusBarHeight > 0 else { return nil }
        let x = onRight ? bar.maxX - sideInset - width : bar.minX + sideInset
        return ToolPreviewDock(frame: CGRect(x: x, y: bar.minY, width: width, height: bar.height),
                               rise: max(0, bar.height - statusBarHeight),
                               onRight: onRight)
    }

    func shifted(byX dx: CGFloat) -> ToolPreviewDock {
        var dock = self
        dock.frame.origin.x += dx
        return dock
    }

    /// Clear space between `line` and the thumbnail's edge facing it
    /// (negative: the line runs under it). Physical sides, so right-to-left
    /// text - which ends on the left, where the thumbnail then is - is
    /// measured from its left end.
    func room(forLine line: CGRect) -> CGFloat {
        onRight ? frame.minX - line.maxX : line.minX - frame.maxX
    }
}

struct ToolPreviewDockKey: PreferenceKey {
    static var defaultValue: ToolPreviewDock? = nil
    static func reduce(value: inout ToolPreviewDock?, nextValue: () -> ToolPreviewDock?) {
        value = value ?? nextValue()
    }
}

// MARK: - State

/// [FEAT-261025-03] The tuck's state on the coordinator.
struct PreviewTuckState {
    /// The dock in the list's space; nil = no thumbnail on the trailing side.
    var dock: ToolPreviewDock?
    /// What the bottom inset currently gives back (0 or the dock's rise).
    var applied: CGFloat = 0
    /// A streaming line that grew into the thumbnail took the tuck back; it
    /// stays out for that row until the stream ends, so the reply does not
    /// go down and up again on every line it wraps.
    var heldOutItem: MessageListItem?
    var checkScheduled = false
    var pollScheduled = false
    /// The last line seen (row, top, end) and its last step of growth, to
    /// tell how fast a streaming line grows between two screen updates
    /// (most looks fall between updates and see none).
    var lastLine: (item: MessageListItem, top: CGFloat, end: CGFloat, growth: CGFloat)?
    /// [FIX-261026-03] The tuck was taken back during this reply: tucking
    /// again then waits until the last line has qualified for
    /// `retuckDwell`, so a reply alternating text that reaches the thumbnail
    /// with short rows (tool capsules, the typing indicator) does not go
    /// down and up on every step.
    /// [FIX-261026-11] Only a line that ran into the thumbnail sets it. A
    /// tail that is not a line (the user's message just sent) takes the
    /// tuck back too, but the typing indicator that comes up under it is a
    /// new short row and tucks the first time it is measured.
    var untuckedThisTurn = false
    /// [FIX-261026-08] When it was last taken back: the wait runs from
    /// there, so a line that qualifies long after (the typing indicator
    /// once a slow tool is done) tucks at once.
    var untuckedAt: CFTimeInterval = 0
    var lookScheduled = false
    /// [FIX-261026-08] Tool capsules are kept short of the thumbnail.
    let capsuleCap = ToolCapsuleCap()

    /// The room a line needs: `PreviewTuckRule`.
    /// A line growing within itself changes no row height, so no layout
    /// pass reports it: while a reply streams beside the thumbnail, its
    /// last line is looked at this often (a read, nothing is laid out).
    static let streamingPollInterval: TimeInterval = 0.05
    /// The most a text row may run below its last line (cell and text
    /// insets); more means something else ends the row.
    static let maxTailSlack: CGFloat = 24
    static let glideDuration: CFTimeInterval = 0.2
    /// See `untuckedThisTurn`. Longer than a quick tool call, shorter than
    /// a slow one: a tool that runs for a while tucks beside the thumbnail.
    static let retuckDwell: CFTimeInterval = 1.5
    /// [FIX-261026-08] While a reply is under way, how soon a tail that
    /// could not be measured is looked at again. A running tool lays
    /// nothing out, so no layout pass would bring the look back.
    static let unmeasuredRecheck: TimeInterval = 0.25
}

// BEGIN PreviewTuckRule
/// [FEAT-261025-03] How much clear space between a line's end and the
/// thumbnail lets it tuck. Room is measured to the line's ink.
enum PreviewTuckRule {
    /// Hysteresis for a line that no longer grows (the reply is done, or a
    /// capsule): it needs `enterRoom` of clear space to tuck, and keeps it
    /// while it has `exitRoom` (the safety margin).
    /// [UI-261027-03] Was 24 / 12, measured to the line's typographic end:
    /// a line ending in a full-width full stop (U+3002) was a whole blank em short, and
    /// one that visibly cleared the thumbnail stayed out. Measured to the
    /// ink now, 16 (about one character of the reply's text) still reads as
    /// a deliberate gap, and 8 keeps the text off the thumbnail's edge.
    static let enterRoom: CGFloat = 16
    static let exitRoom: CGFloat = 8
    /// While a reply streams the line grows between two looks at it (a
    /// screen update can add several words), so the room it will have at
    /// the next look is what counts: the room now less the last growth,
    /// at least `streamingMinGrowth`. Entering needs more, so a line does
    /// not tuck just to leave again at the next look. Unchanged by
    /// [UI-261027-03]: the moment the reply ends, the line is judged by
    /// the static values above.
    static let streamingEnterRoom: CGFloat = 48
    static let streamingExitRoom: CGFloat = 12
    static let streamingMinGrowth: CGFloat = 24

    /// `growth`: how far the line grew since the last look (streaming).
    static func shouldTuck(room: CGFloat?, tucked: Bool, heldOut: Bool, streaming: Bool,
                           growth: CGFloat = 0) -> Bool {
        guard let room, !heldOut else { return false }
        guard streaming else { return room >= (tucked ? exitRoom : enterRoom) }
        let next = room - max(growth, streamingMinGrowth)
        return tucked ? next >= streamingExitRoom : room >= streamingEnterRoom && next >= streamingExitRoom
    }
}
// END PreviewTuckRule

/// What ends the list.
enum PreviewTuckTail {
    /// Not measurable now (its row is off screen): keep what is applied.
    case unmeasured
    /// Not a line: a code block, table, image, thinking block, user
    /// message... (what it is, for the log).
    case none(String)
    /// A line - text, the typing indicator, a tool capsule or a folded "Ran
    /// N tools" row - its rect in the collection view's content space with x
    /// in the list's own space. `grows`: a streaming text line, which gets
    /// longer between two looks at it; the others keep their width.
    case line(MessageListItem, CGRect, grows: Bool)
}

// BEGIN TuckInkExtent
/// [UI-261027-03] Where a line's ink starts and ends, in text container
/// space: each visible glyph's own bounds at its position on the line.
/// Blanks, control glyphs and glyphs with no ink add nothing; an attachment
/// (an inline formula) counts with its box.
enum TuckInkExtent {
    /// nil when no glyph of the range has ink; y and height are the
    /// fragment's.
    static func horizontal(ofGlyphs range: NSRange, layoutManager: NSLayoutManager,
                           storage: NSTextStorage, fragment: CGRect) -> CGRect? {
        let string = storage.string as NSString
        var minX = CGFloat.infinity
        var maxX = -CGFloat.infinity
        for index in range.location..<NSMaxRange(range) {
            let property = layoutManager.propertyForGlyph(at: index)
            if property.contains(.null) || property.contains(.controlCharacter) { continue }
            let char = layoutManager.characterIndexForGlyph(at: index)
            guard char < string.length else { continue }
            if let scalar = UnicodeScalar(string.character(at: char)),
               CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            let x = fragment.minX + layoutManager.location(forGlyphAt: index).x
            let box: CGRect
            if storage.attribute(.attachment, at: char, effectiveRange: nil) != nil {
                guard let container = layoutManager.textContainer(forGlyphAt: index, effectiveRange: nil) else { continue }
                box = layoutManager.boundingRect(forGlyphRange: NSRange(location: index, length: 1), in: container)
            } else if let attribute = storage.attribute(.font, at: char, effectiveRange: nil),
                      CFGetTypeID(attribute as CFTypeRef) == CTFontGetTypeID() {
                var glyph = layoutManager.cgGlyph(at: index)
                var bounds = CGRect.zero
                CTFontGetBoundingRectsForGlyphs(attribute as! CTFont, .horizontal, &glyph, &bounds, 1)
                guard !bounds.isNull, bounds.width > 0 else { continue }
                box = bounds.offsetBy(dx: x, dy: 0)
            } else {
                continue
            }
            minX = min(minX, box.minX)
            maxX = max(maxX, box.maxX)
        }
        guard maxX > minX else { return nil }
        return CGRect(x: minX, y: fragment.minY, width: maxX - minX, height: fragment.height)
    }
}
// END TuckInkExtent

// MARK: - Typing indicator marker

/// [FEAT-261025-03] Marks the footer's typing indicator ("Minis is
/// thinking...") as a line the list can measure: SwiftUI text has no UIKit
/// view of its own, this one takes its frame. Draws nothing, takes no touch.
/// [FIX-261026-03] Also on the tool capsule and the folded tool row: their
/// right end decides, like a text line's.
struct TailLineMarker: UIViewRepresentable {
    final class MarkerView: UIView {}

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: MarkerView, context: Context) {}
}

// MARK: - Tool capsule width cap

/// [FIX-261026-08] With the thumbnail on the trailing side, a tool capsule
/// (and a folded "Ran N tools" row) ends `margin` short of it, its title
/// cut with an ellipsis: it never runs under the thumbnail, and as the last
/// line it always has the room to tuck. One per message list, handed to
/// its cells through the environment; nil there (other hosts of the
/// capsule) or with no edge set, the capsule is as before.
final class ToolCapsuleCap: ObservableObject {
    /// The thumbnail's edge facing the list, in window space.
    struct Edge: Equatable {
        var x: CGFloat
        var onRight: Bool
    }

    @Published private(set) var edge: Edge?

    /// How far short of the thumbnail a capsule ends. At least
    /// `PreviewTuckRule.enterRoom`, so a capsule held at the cap still
    /// tucks. [UI-261027-03] Its own value, kept at 24 when the tuck
    /// thresholds came down: the capsule's look did not change.
    static let margin: CGFloat = 24
    /// Never squeezed below this: an icon and a few characters.
    static let minWidth: CGFloat = 96

    func set(_ edge: Edge?) {
        if self.edge != edge { self.edge = edge }
    }
}

private struct ToolCapsuleCapKey: EnvironmentKey {
    static let defaultValue: ToolCapsuleCap? = nil
}

extension EnvironmentValues {
    var toolCapsuleCap: ToolCapsuleCap? {
        get { self[ToolCapsuleCapKey.self] }
        set { self[ToolCapsuleCapKey.self] = newValue }
    }
}

extension View {
    /// [FIX-261026-08] See `ToolCapsuleCap`.
    func toolCapsuleWidthCap() -> some View { modifier(ToolCapsuleWidthCapModifier()) }
}

private struct ToolCapsuleWidthCapModifier: ViewModifier {
    @Environment(\.toolCapsuleCap) private var cap

    func body(content: Content) -> some View {
        if let cap {
            content.modifier(Capped(cap: cap))
        } else {
            content
        }
    }

    private struct Capped: ViewModifier {
        @ObservedObject var cap: ToolCapsuleCap
        /// The capsule's frame in window space. Its starting edge does not
        /// move with its width (it is aligned to that side), so measuring
        /// the capped view does not feed back.
        @State private var frame: CGRect?

        private var maxWidth: CGFloat? {
            guard let edge = cap.edge, let frame else { return nil }
            let room = edge.onRight ? edge.x - frame.minX : frame.maxX - edge.x
            return max(ToolCapsuleCap.minWidth, floor(room - ToolCapsuleCap.margin))
        }

        func body(content: Content) -> some View {
            CappedWidthLayout(maxWidth: maxWidth) { content }
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .global)
                } action: { frame = $0 }
        }
    }
}

/// Proposes at most `maxWidth` to its one subview and takes the subview's
/// size, so a capsule that fits keeps hugging its content (a `frame(maxWidth:)`
/// would stretch it to the cap).
private struct CappedWidthLayout: Layout {
    var maxWidth: CGFloat?

    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        guard let maxWidth else { return proposal }
        var proposal = proposal
        proposal.width = min(proposal.width ?? maxWidth, maxWidth)
        return proposal
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(capped(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

// MARK: - Coordinator

extension CollectionViewMessageListV3.Coordinator {

        /// The dock from updateUIViewController. Called before the bottom
        /// inset is computed there, so a dock that goes away (thumbnail
        /// moved to the leading side, preview closed, tool bar gone) has its
        /// tuck taken back first and the inset agrees.
        func setPreviewDock(_ dock: ToolPreviewDock?, on vc: MessageListViewController) {
            if vc.onListLayout == nil {
                vc.onListLayout = { [weak self] in self?.schedulePreviewTuckCheck() }
            }
            guard dock != previewTuck.dock else { return }
            previewTuck.dock = dock
            if dock == nil {
                previewTuck.capsuleCap.set(nil)
                setPreviewTuck(0, reason: "no dock")
            } else {
                schedulePreviewTuckCheck()
            }
        }

        /// Once per run loop turn, after the layout pass that asked for it.
        func schedulePreviewTuckCheck() {
            guard previewTuck.dock != nil || previewTuck.applied > 0.5,
                  !previewTuck.checkScheduled else { return }
            previewTuck.checkScheduled = true
            DispatchQueue.main.async { [weak self] in self?.evaluatePreviewTuck() }
        }

        private func evaluatePreviewTuck() {
            previewTuck.checkScheduled = false
            guard let cv = viewController?.collectionView, cv.window != nil else { return }
            updateCapsuleCap(in: cv)
            let streaming = vm?.isProcessing == true
            if !streaming {
                previewTuck.heldOutItem = nil
                previewTuck.untuckedThisTurn = false
            }
            let target: CGFloat
            let reason: String
            var ranIntoThumbnail = false
            if let dock = previewTuck.dock, dock.rise > 0.5, !searchHidesComposer {
                switch previewTuckTail(in: cv) {
                case .unmeasured:
                    if streaming && previewTuck.applied < 0.5 {
                        scheduleLook(after: PreviewTuckState.unmeasuredRecheck)
                    }
                    pollWhileStreaming(streaming)
                    return
                case .none(let what):
                    target = 0
                    reason = "tail not a line (\(what))"
                case .line(let item, let line, let grows):
                    if let held = previewTuck.heldOutItem, held != item { previewTuck.heldOutItem = nil }
                    let tucked = previewTuck.applied > 0.5
                    let room = dock.room(forLine: line)
                    let end = dock.onRight ? line.maxX : -line.minX
                    var growth: CGFloat = 0
                    if let last = previewTuck.lastLine, last.item == item, abs(last.top - line.minY) < 1 {
                        let step = end - last.end
                        growth = step > 0.5 ? step : last.growth
                    }
                    previewTuck.lastLine = (item, line.minY, end, growth)
                    // A capsule keeps its width: only a growing line needs
                    // the streaming look-ahead and the per-row hold-out.
                    let tuck = PreviewTuckRule.shouldTuck(room: room, tucked: tucked,
                                                          heldOut: grows && previewTuck.heldOutItem == item,
                                                          streaming: streaming && grows, growth: growth)
                    if tucked && !tuck && streaming && grows { previewTuck.heldOutItem = item }
                    ranIntoThumbnail = tucked && !tuck
                    if tuck && !tucked && streaming && previewTuck.untuckedThisTurn,
                       let wait = retuckWait() {
                        scheduleLook(after: wait)
                        target = 0
                        reason = "room=\(Int(room)) dwell"
                    } else {
                        target = tuck ? dock.rise : 0
                        reason = "room=\(Int(room))"
                    }
                }
            } else {
                target = 0
                reason = "no dock"
            }
            // Under a finger only the inset's growing back is applied (it
            // moves nothing); a shrink could clamp the offset mid-drag, so it
            // waits for the scroll to end.
            if target > previewTuck.applied + 0.5 && (cv.isTracking || cv.isDecelerating) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.schedulePreviewTuckCheck()
                }
                return
            }
            if streaming && ranIntoThumbnail && target < 0.5 && previewTuck.applied > 0.5 {
                previewTuck.untuckedThisTurn = true
                previewTuck.untuckedAt = CACurrentMediaTime()
            }
            setPreviewTuck(target, reason: reason)
            pollWhileStreaming(streaming)
        }

        /// [FIX-261026-08] The thumbnail's edge for the tool capsules, in
        /// window space (where the capsules measure themselves). Looked at
        /// after every layout pass, so a window resize, rotation, screen or
        /// column change moves it.
        private func updateCapsuleCap(in cv: UICollectionView) {
            guard let dock = previewTuck.dock, dock.rise > 0.5, let space = cv.superview else {
                previewTuck.capsuleCap.set(nil)
                return
            }
            let frame = space.convert(dock.frame, to: nil)
            previewTuck.capsuleCap.set(.init(x: dock.onRight ? frame.minX : frame.maxX, onRight: dock.onRight))
        }

        /// [FIX-261026-03] How long to wait before tucking again (nil: it
        /// has waited long enough). [FIX-261026-08] Counted from the last
        /// time the tuck was taken back, not from when the line started to
        /// qualify.
        private func retuckWait() -> CFTimeInterval? {
            let wait = PreviewTuckState.retuckDwell - (CACurrentMediaTime() - previewTuck.untuckedAt)
            return wait > 0.01 ? wait : nil
        }

        /// Nothing may be laid out while the line waits (a tool running), so
        /// the end of the wait is a look of its own.
        private func scheduleLook(after wait: CFTimeInterval) {
            guard !previewTuck.lookScheduled else { return }
            previewTuck.lookScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                self.previewTuck.lookScheduled = false
                self.schedulePreviewTuckCheck()
            }
        }

        /// See `PreviewTuckState.streamingPollInterval`: only while a reply
        /// streams and the inset is given back.
        private func pollWhileStreaming(_ streaming: Bool) {
            guard streaming, previewTuck.applied > 0.5, !previewTuck.pollScheduled else { return }
            previewTuck.pollScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + PreviewTuckState.streamingPollInterval) { [weak self] in
                guard let self else { return }
                self.previewTuck.pollScheduled = false
                self.schedulePreviewTuckCheck()
            }
        }

        /// The last row with a height (an empty footer is laid out at zero),
        /// if it ends in a text line, and that line.
        private func previewTuckTail(in cv: UICollectionView) -> PreviewTuckTail {
            guard cv.numberOfSections > 0, let dataSource else { return .unmeasured }
            var index = cv.numberOfItems(inSection: 0) - 1
            while index >= 0 {
                let path = IndexPath(item: index, section: 0)
                guard let attrs = cv.layoutAttributesForItem(at: path) else { return .unmeasured }
                if attrs.frame.height > 0.5 { break }
                index -= 1
            }
            guard index >= 0 else { return .none("empty list") }
            let path = IndexPath(item: index, section: 0)
            guard let item = dataSource.itemIdentifier(for: path),
                  let attrs = cv.layoutAttributesForItem(at: path) else { return .unmeasured }
            // Text is measured by its last line; the typing indicator, tool
            // capsules and folded tool rows by their marker. Anything else
            // that ends the list (thinking block, user message, cards) has
            // no marker and does not qualify.
            let isText: Bool
            var kind = "\(item)".components(separatedBy: "(").first ?? "row"
            switch item {
            case .assistantFooter, .toolGroup:
                isText = false
            case .assistantHeader:
                // A reply's first moment: its header is laid out before the
                // first block. Keep what is applied until the block is there.
                return .unmeasured
            case .assistantBlock(let messageId, let blockId):
                guard let block = vm?.messages.last(where: { $0.id == messageId })?
                        .blocks.first(where: { $0.id == blockId }) else { return .none("unknown block") }
                isText = block.kind == .text
                kind = "\(block.kind)"
                // [FIX-261026-03] A reply's next text block is laid out a
                // moment before its first characters arrive: keep what is
                // applied, as for the header.
                if isText && block.content.allSatisfy(\.isWhitespace) { return .unmeasured }
            default:
                return .none(kind)
            }
            guard let cell = cv.cellForItem(at: path) else { return .unmeasured }
            let found: (UIView, CGRect)?
            if isText {
                switch Self.lastTextLine(in: cell.contentView) {
                case .noTextYet: return .unmeasured
                case .attachment: return .none("text ends in a block")
                case .line(let view, let rect): found = (view, rect)
                }
            } else {
                found = Self.markedLine(in: cell.contentView)
            }
            guard let found else {
                // [FIX-261026-03] The footer keeps its height for a moment
                // while its typing indicator comes or goes; while a reply is
                // under way it holds nothing else (error, resume and usage
                // rows come after it), so keep what is applied.
                if case .assistantFooter = item, vm?.isProcessing == true { return .unmeasured }
                return .none("\(kind), no marker")
            }
            let (view, rect) = found
            // y in the content space (to compare with the row), x in the
            // list's own space (to compare with the dock).
            let inContent = view.convert(rect, to: cv)
            let inList = view.convert(rect, to: cv.superview)
            let line = CGRect(x: inList.minX, y: inContent.minY, width: inList.width, height: inContent.height)
            guard attrs.frame.maxY - line.maxY <= PreviewTuckState.maxTailSlack else { return .none("row runs on") }
            return .line(item, line, grows: isText)
        }

        private enum TextTail {
            /// The text view has nothing but blanks in it yet.
            case noTextYet
            /// No text view, or the text ends in a block attachment (code
            /// block, table, image, rule). An inline formula is part of a
            /// line.
            case attachment
            case line(UIView, CGRect)
        }

        /// The bottom-most markdown text view's last line, in that view's
        /// coordinates.
        private static func lastTextLine(in root: UIView) -> TextTail {
            var lowest: SelectableMarkdownTextView?
            var lowestBottom = -CGFloat.infinity
            var stack: [UIView] = [root]
            while let view = stack.popLast() {
                if let text = view as? SelectableMarkdownTextView {
                    // Text views inside its attachments are not lines of it.
                    let bottom = text.convert(text.bounds, to: root).maxY
                    if !text.isHidden, bottom > lowestBottom { lowest = text; lowestBottom = bottom }
                    continue
                }
                stack.append(contentsOf: view.subviews)
            }
            guard let text = lowest else { return .attachment }
            let storage = text.textStorage
            let string = storage.string as NSString
            var last = string.length - 1
            while last >= 0, let scalar = UnicodeScalar(string.character(at: last)),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) {
                last -= 1
            }
            guard last >= 0 else { return .noTextYet }
            if let attachment = storage.attribute(.attachment, at: last, effectiveRange: nil) as? NSTextAttachment,
               !(attachment is MathAttachment) {
                return .attachment
            }
            let layoutManager = text.layoutManager
            let glyph = layoutManager.glyphIndexForCharacter(at: last)
            var lineGlyphs = NSRange()
            let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineGlyphs)
            // The ink's horizontal extent; the fragment's height (line
            // spacing included) for where the line ends.
            // [UI-261027-03] Glyph by glyph, not the glyph range's box: that
            // box ends at the last advance, so a closing full stop (U+3002) counted as a
            // whole em though its ink sits in the left third of it.
            let ink = TuckInkExtent.horizontal(ofGlyphs: lineGlyphs, layoutManager: layoutManager,
                                               storage: storage, fragment: fragment)
                ?? layoutManager.boundingRect(forGlyphRange: lineGlyphs, in: text.textContainer)
            let rect = CGRect(x: ink.minX + text.textContainerInset.left,
                              y: fragment.minY + text.textContainerInset.top,
                              width: ink.width, height: fragment.height)
            return .line(text, rect)
        }

        /// The bottom-most `TailLineMarker` in the row.
        private static func markedLine(in root: UIView) -> (UIView, CGRect)? {
            var lowest: UIView?
            var lowestBottom = -CGFloat.infinity
            var stack: [UIView] = [root]
            while let view = stack.popLast() {
                if view is TailLineMarker.MarkerView, !view.isHidden, view.bounds.width > 0 {
                    let bottom = view.convert(view.bounds, to: root).maxY
                    if bottom > lowestBottom { lowest = view; lowestBottom = bottom }
                    continue
                }
                stack.append(contentsOf: view.subviews)
            }
            return lowest.map { ($0, $0.bounds) }
        }

        /// Gives `amount` of the bottom inset back (0: none). A list held at
        /// the bottom stays there, the move shown as a short glide.
        private func setPreviewTuck(_ amount: CGFloat, reason: String) {
            let old = previewTuck.applied
            guard abs(amount - old) > 0.5 else { return }
            previewTuck.applied = amount
            guard let cv = viewController?.collectionView else { return }
            let pinned = scrollMode == .autoScrolling || isNearBottom()
            let oldY = cv.contentOffset.y
            baseBottomInset = max(0, baseBottomInset + old - amount)
            applySubViewportCompensation(caller: "previewTuck")
            if scrollMode != .autoScrolling {
                // Held at the bottom: stay there. Just above it: a smaller
                // inset must not leave the offset past the new end either.
                let maxOffset = max(-cv.adjustedContentInset.top,
                                    cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
                if pinned || cv.contentOffset.y > maxOffset { cv.contentOffset.y = maxOffset }
            }
            syncScrollFlags()
            let dy = oldY - cv.contentOffset.y
            tuckLog.info("[PreviewTuck] \(Int(old))→\(Int(amount)) \(reason) pinned=\(pinned) dy=\(String(format: "%.1f", dy)) base=\(String(format: "%.1f", baseBottomInset))")
            guard abs(dy) > 0.5, abs(dy) < 200, cv.window != nil,
                  !UIAccessibility.isReduceMotionEnabled else { return }
            let glide = CABasicAnimation(keyPath: "bounds.origin")
            glide.isAdditive = true
            glide.fromValue = NSValue(cgPoint: CGPoint(x: 0, y: dy))
            glide.toValue = NSValue(cgPoint: .zero)
            glide.duration = PreviewTuckState.glideDuration
            glide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            // No key: a second change inside the glide adds to the first
            // instead of cutting it off.
            cv.layer.add(glide, forKey: nil)
        }
}
