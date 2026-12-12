import UIKit
import os

/// A custom UICollectionViewLayout for the chat message list that maintains
/// cached cell heights across layout invalidation cycles.
///
/// Unlike `UICollectionViewCompositionalLayout`, this layout **never discards
/// cached heights for off-screen cells** during invalidation. This eliminates
/// the contentSize collapse-rebuild cycle that causes scroll jitter and
/// scrollbar flickering during streaming updates.
///
/// Cells self-size via `preferredLayoutAttributesFitting` on first appearance.
/// Once a cell's height is known, it's cached and reused until explicitly
/// invalidated (e.g., the streaming cell changes height).
final class MessageListLayout: UICollectionViewLayout {
    /// Default estimated height for cells that haven't been measured yet.
    var estimatedItemHeight: CGFloat = 200

    /// Per-item estimated heights based on content analysis (text length, role, etc.).
    /// These are cheaper than full UIHostingConfiguration rendering but much more
    /// accurate than the single `estimatedItemHeight` constant, reducing the
    /// contentSize error that causes visible blank gaps during fast scrolling.
    private var estimatedHeights: [Int: CGFloat] = [:]

    /// Pre-calculated heights from NSAttributedString.boundingRect() for completed
    /// text blocks. More accurate than estimatedHeights (within ~8px) but cheaper
    /// than full UIHostingConfiguration rendering. Set during snapshot application
    /// for blocks that have a cachedAttributedString.
    private var precalcHeights: [Int: CGFloat] = [:]

    func setEstimatedHeight(_ height: CGFloat, at index: Int) {
        // Don't overwrite if we already have a real measured height.
        guard heightCache[index] == nil else { return }
        estimatedHeights[index] = height
    }

    func setPrecalcHeight(_ height: CGFloat, at index: Int) {
        // Don't overwrite if we already have a real measured height.
        guard heightCache[index] == nil else { return }
        precalcHeights[index] = height
    }

    /// [T-stream-precalc-freeze] Drop a precalc that no longer describes the
    /// row - used for rows of a message that is still growing, whose content
    /// outruns any height computed at snapshot time.
    func clearPrecalcHeight(at index: Int) {
        precalcHeights.removeValue(forKey: index)
    }

    /// When true, ALL self-sizing invalidation is deferred (heights stored in
    /// `deferredHeights`). Set by the Coordinator when `scrollMode == .userBrowsing`
    /// to cover the entire browse period — not just the moments where UIKit reports
    /// `isTracking` / `isDecelerating`, which have brief gaps (e.g. between finger
    /// lift and deceleration start) that let height changes slip through.
    var deferSelfSizing: Bool = false

    /// When true, `invalidationContext` will NOT set `contentOffsetAdjustment`.
    /// Used during capture-restore layout flushes where the caller handles
    /// offset preservation manually.
    var suppressContentOffsetAdjustment: Bool = false

    /// Index of the actively streaming cell (set by Coordinator).
    /// Used to skip contentOffsetAdjustment for this cell — its growth
    /// at the bottom edge should not push the user's scroll position.
    /// Item index spans of EVERY assistant message actively receiving content.
    /// [T-stream-hover-earlier-streaming] Historically a single `Int?` for the
    /// LAST assistant message with `index >= si` semantics. But with
    /// queued-turn interrupts more than one message streams at once (an
    /// earlier turn's tool blocks keep flushing output while the newest turn
    /// streams text). Cells of an EARLIER streaming message then counted as
    /// "not streaming" in `isStreamingCell`, so each content flush took the
    /// visible-cell contentOffsetAdjustment below — dragging a hovering
    /// reader's viewport down by the growth delta on every flush ("can't
    /// hover on the earlier streaming message"). Ranges are sorted ascending;
    /// the LAST range keeps the historical open-ended tail semantics.
    ///
    /// [T-streamingcellranges-async-render-race] THREAD SAFETY: this array is
    /// written on the main thread (applySnapshot) but read from `prepare()` /
    /// `invalidationContext(forPreferredLayoutAttributes:)`, which UIKit +
    /// SwiftUI can invoke on a SECONDARY async-render/layout thread (the
    /// crashing Thread 15 in crash-20260722-100621: SwiftUICore render →
    /// CoreFoundation runloop → layout). A Swift `Array` is a value type but
    /// its heap backing buffer is NOT safe for concurrent read+write: a
    /// full-array replacement on main while a background layout iterates it
    /// (`.contains`, `index >=`) races the buffer's release, dereferencing
    /// freed memory → SIGSEGV, and the retain/release churn shows up as the
    /// main-thread AttributeGraph/objc_destroyWeak hangs in crash-...-100532.
    /// The old `Int?` was immune (trivial value; a torn read is at worst a
    /// stale Int). Guard every access with an unfair lock so reads copy a
    /// consistent snapshot and the write is atomic w.r.t. those reads.
    /// [T-user-ask-toggle-drift] Item whose top must stay put while the user
    /// expands or collapses it in place (set by the Coordinator for a moment
    /// around a user toggle). The visible-cell compensation below would
    /// otherwise turn its growth into "content below stays, cell grows
    /// upward". Read from `invalidationContext`, which can run off-main, so
    /// it shares `_streamingLock`.
    private var _topAnchoredIndex: Int?
    var topAnchoredIndex: Int? {
        get {
            os_unfair_lock_lock(&_streamingLock)
            defer { os_unfair_lock_unlock(&_streamingLock) }
            return _topAnchoredIndex
        }
        set {
            os_unfair_lock_lock(&_streamingLock)
            _topAnchoredIndex = newValue
            os_unfair_lock_unlock(&_streamingLock)
        }
    }

    private var _streamingCellRanges: [Range<Int>] = []
    private var _streamingLock = os_unfair_lock_s()

    var streamingCellRanges: [Range<Int>] {
        get {
            os_unfair_lock_lock(&_streamingLock)
            defer { os_unfair_lock_unlock(&_streamingLock) }
            return _streamingCellRanges
        }
        set {
            os_unfair_lock_lock(&_streamingLock)
            _streamingCellRanges = newValue
            os_unfair_lock_unlock(&_streamingLock)
        }
    }

    /// Compat signal for "is anything streaming right now" (grow-animation
    /// gate in MessageListInfrastructure). Reads as the tail streaming
    /// message's first item, matching the old single-index meaning.
    var streamingCellIndex: Int? {
        os_unfair_lock_lock(&_streamingLock)
        defer { os_unfair_lock_unlock(&_streamingLock) }
        return _streamingCellRanges.last?.lowerBound
    }

    /// True while the list is auto-scroll-pinned to the bottom (scrollMode ==
    /// .autoScrolling), set by the Coordinator. When pinned, a streaming cell's
    /// growth SHOULD adjust the content offset by the growth delta — that keeps
    /// the bottom edge of the content glued to the viewport bottom IN THE SAME
    /// layout pass, so newly streamed lines rise smoothly from the bottom
    /// instead of the content snapping taller and an after-the-fact scroll
    /// chasing it ("grow-then-catch-up" jitter). In browse mode this stays
    /// false and streaming growth must NOT push the user's position.
    /// [T-ios-stream-natural-transitions]
    var isAutoScrollPinning: Bool = false

    /// Vertical spacing between cells.
    var itemSpacing: CGFloat = 0

    /// Cached heights keyed by item index. Persists across invalidation cycles.
    private var heightCache: [Int: CGFloat] = [:]

    /// Indices where GeometryReader has reported a precise height.
    /// When set, UIKit self-sizing (`preferredLayoutAttributesFitting`)
    /// is completely ignored for that index — GeometryReader is the
    /// single source of truth.  This breaks the oscillation loop where
    /// GeometryReader and UIKit disagree (e.g. empty footer: GR=4pt,
    /// UIKit=157pt due to invisible .sheet/.contextMenu modifiers).
    private var geometryReaderConfirmed: Set<Int> = []

    /// [T-ios-scroll-decel-height-drift] Real measured heights keyed by a
    /// stable content key (messageId+blockId), NOT by item index. The
    /// index-keyed `heightCache` is the live source of truth, but it is keyed
    /// by position: when the Coordinator rebuilds estimates for a fresh
    /// snapshot (or a cell that was never on-screen scrolls into view) the
    /// per-index entry can be absent, so the cell lands at its rough
    /// `estimatedHeights` value and then jumps to the real height on first
    /// self-size — the decel "settle jitter" we instrumented. This map
    /// remembers the last real height UIKit measured for a given content key
    /// (paired with the width it was measured at) so the Coordinator can seed
    /// `precalcHeight` with a near-exact value on re-entry. NO measurement is
    /// performed here — we only cache the height UIKit already computed in
    /// `invalidationContext`, so this cannot reintroduce the historical
    /// sizeThatFits→fillLayoutHole typesetter feedback loop (01939f73 /
    /// 34143a73). Cleared with the index caches on session change.
    private var measuredHeightByContentKey: [String: (height: CGFloat, width: CGFloat)] = [:]

    /// Index → content key for the current snapshot, set by the Coordinator
    /// during snapshot application. Lets `invalidationContext` (which only
    /// knows the item index) write the measured height back under the stable
    /// content key.
    private var contentKeyByIndex: [Int: String] = [:]

    /// Computed layout attributes for all items.
    private var itemAttributes: [UICollectionViewLayoutAttributes] = []

    deinit {
        // [INV-261109-03] Releasing this array crashed on an element whose
        // isa read "MUTX": the object had been freed elsewhere and its block
        // reused. Before the array goes, check every element's class bits
        // (raw loads: no retain, no message) and record a foreign one, so the
        // next such crash leaves which element and what now occupies it.
        // Logging only; the release that follows is unchanged.
        let expected = UInt(bitPattern: unsafeBitCast(UICollectionViewLayoutAttributes.self as AnyClass,
                                                      to: UnsafeRawPointer.self))
        let found = itemAttributes.withUnsafeBufferPointer { buf -> LayoutAttributesAudit.Result? in
            guard let base = buf.baseAddress else { return nil }
            return LayoutAttributesAudit.scan(elements: UnsafeRawPointer(base), count: buf.count, expectedClass: expected)
        }
        guard let found, !found.bad.isEmpty else { return }
        let first = found.bad[0]
        CrashBreadcrumbs.record("layout.attrs_bad",
                                detail: "n=\(found.badCount)/\(found.checked) idx=\(first.index) obj=0x\(String(first.address, radix: 16)) isa=0x\(String(first.isa, radix: 16))")
        let detail = found.bad.map {
            "idx=\($0.index) obj=0x\(String($0.address, radix: 16)) isa=0x\(String($0.isa, radix: 16)) words=\(LayoutAttributesAudit.words(at: $0.address))"
        }.joined(separator: " | ")
        AppLogger(category: "LayoutAudit").fault("[INV-261109-03] MessageListLayout deinit: \(found.badCount) of \(found.checked) attributes are no longer UICollectionViewLayoutAttributes :: \(detail)")
    }

    /// Total content height (sum of all item heights).
    private var totalHeight: CGFloat = 0

    /// [T-new-session-first-block-jump] Net height change self-sizing has
    /// reported since the last `prepare()`, so `totalHeight` plus this is the
    /// content height those corrections produce, before the next re-flow.
    private var heightDeltaSincePrepare: CGFloat = 0

    /// Number of items at last prepare() call — used to detect insertions.
    private var lastItemCount: Int = 0

    // MARK: - Core Layout

    override var collectionViewContentSize: CGSize {
        let width = collectionView?.bounds.width ?? 0
        return CGSize(width: width, height: totalHeight)
    }

    override func prepare() {
        let t0 = CACurrentMediaTime()
        super.prepare()
        guard let cv = collectionView else { return }

        let sectionCount = cv.numberOfSections
        let itemCount = sectionCount > 0 ? cv.numberOfItems(inSection: 0) : 0
        let width = cv.bounds.width
        guard width > 0 else {
            AppLogger(category: "ScrollDiag").info("[ScrollDiag][prepare] SKIP width=0 bounds=\(cv.bounds) itemCount=\(itemCount)")
            return
        }

        itemAttributes.removeAll(keepingCapacity: true)
        itemAttributes.reserveCapacity(itemCount)

        var y: CGFloat = 0
        // [T-queued-candidate-spacing] True while the row being laid out is a
        // hugging footer the row above gave its gap up for.
        var gapWithheld = false
        for i in 0..<itemCount {
            let ip = IndexPath(item: i, section: 0)
            let attrs = UICollectionViewLayoutAttributes(forCellWith: ip)
            let h: CGFloat
            if let cached = heightCache[i] {
                h = cached
            } else if let precalc = precalcHeights[i] {
                h = precalc
            } else if let est = estimatedHeights[i] {
                h = est
            } else {
                h = estimatedItemHeight
            }
            attrs.frame = CGRect(x: 0, y: y, width: width, height: h)
            itemAttributes.append(attrs)
            y += h
            // [T-ios-footer-hug] Suppress the inter-cell spacing when the NEXT
            // cell is this message's assistantFooter (content key prefix "f:").
            // The footer (meta-info row) should hug the last content block
            // rather than float 8pt below it. Only the block→footer gap is
            // zeroed — every other inter-cell gap (incl. tool-block capsules)
            // keeps its full itemSpacing, so this cannot regress tool spacing.
            // CONTENT-AWARE POLICY (user report 2026-07-21): hug ONLY when the
            // footer shows the quiet meta/usage row (or nothing). Prominent
            // footer content — typing indicator, error banner, resume banner —
            // keeps the full itemSpacing (footerHugByIndex, set by the
            // Coordinator which can see message/vm state). The isStreamingCell
            // check is the timing-robust belt-and-suspenders for the typing
            // indicator: streamingCellRanges updates continuously mid-stream,
            // while the hug flag only refreshes on snapshot applies.
            let isLast = (i + 1 == itemCount)
            let nextIsFooter = !isLast
                && (contentKeyByIndex[i + 1]?.hasPrefix("f:") ?? false)
                && (footerHugByIndex[i + 1] ?? true)
                && !isStreamingCell(i + 1)
            // Add trailing spacing unless (a) this is the last cell (no cell
            // follows), (b) the next cell is this message's footer, or (c) this
            // cell is zero-height (an empty text block renders nothing — its
            // trailing gap would double the spacing between its neighbors).
            // [T-ios-empty-textblock-gap]
            // [T-queued-candidate-spacing] ... except an EMPTY hugging footer,
            // which hands on the gap the row above withheld for it: without
            // that, whatever follows it (a queued candidate, the next user
            // bubble) touched the reply. The rule is MessageRowGap.
            y += MessageRowGap.after(height: h, isLast: isLast, nextIsHuggingFooter: nextIsFooter,
                                     gapWithheldBefore: gapWithheld, spacing: itemSpacing)
            gapWithheld = nextIsFooter && h > 0
        }
        totalHeight = y
        heightDeltaSincePrepare = 0
        lastItemCount = itemCount
        // [ScrollStall] prepare() runs on every invalidateLayout; on long
        // sessions iterating the full itemCount can show up as scroll hitches.
        let elapsed = (CACurrentMediaTime() - t0) * 1000
        Self.prepareCallCount &+= 1
        #if DEBUG
        // [T-ios-scroll-metrics-ring] Record every full re-flow.
        ScrollMetricsRecorder.shared.record(
            kind: "prepare", a: Double(itemCount), b: totalHeight,
            offset: Double(collectionView?.contentOffset.y ?? 0),
            note: String(format: "%.1fms", elapsed))
        #endif
        if elapsed >= 5 {
            AppLogger(category: "ScrollStall").debug("[prepare] #\(Self.prepareCallCount) \(String(format: "%.1f", elapsed))ms items=\(itemCount) totalH=\(String(format: "%.0f", totalHeight)) cacheHits=\(self.heightCache.count) precalc=\(self.precalcHeights.count) est=\(self.estimatedHeights.count)")
        }
    }
    /// Counter for prepare() calls — useful to see invalidate frequency
    /// during scroll. Process-global because prepare() runs across multiple
    /// MessageListLayout instances on session switches; we just want a
    /// monotonic id in logs to count fires per second.
    private static var prepareCallCount: Int = 0

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        // Return cells in the visible rect plus half-a-screen above and below.
        // A full screen caused too many UIHostingConfiguration cells to be created
        // simultaneously during fast scrolling, each triggering self-sizing that
        // invalidates layout — halving the margin significantly reduces hitch rate.
        let t0 = CACurrentMediaTime()
        guard !itemAttributes.isEmpty else { return nil }

        let prefetchMargin = rect.height * 0.5
        let expandedRect = CGRect(
            x: rect.minX,
            y: rect.minY - prefetchMargin,
            width: rect.width,
            height: rect.height + prefetchMargin * 2
        )

        var result: [UICollectionViewLayoutAttributes] = []
        for attrs in itemAttributes {
            if attrs.frame.maxY < expandedRect.minY { continue }
            if attrs.frame.minY > expandedRect.maxY { break }
            result.append(attrs)
        }

        // [ScrollStall] Sampled rate-limited log. Every 1s we emit one summary
        // line giving fire count + slowest one. Helps see whether this fn's
        // O(itemCount) walk is the hitch source on 100+ item sessions.
        Self.lafeCallCount &+= 1
        let elapsed = (CACurrentMediaTime() - t0) * 1000
        if elapsed > Self.lafeSlowest { Self.lafeSlowest = elapsed }
        let now = CACurrentMediaTime()
        if now - Self.lafeLastFlush > 1.0 {
            AppLogger(category: "ScrollStall").debug("[LAFE] last1s fires=\(Self.lafeCallCount - Self.lafeBaseCount) slowest=\(String(format: "%.2f", Self.lafeSlowest))ms items=\(self.itemAttributes.count) returned=\(result.count)")
            Self.lafeBaseCount = Self.lafeCallCount
            Self.lafeSlowest = 0
            Self.lafeLastFlush = now
        }

        return result
    }
    private static var lafeCallCount = 0
    private static var lafeBaseCount = 0
    private static var lafeSlowest: Double = 0
    private static var lafeLastFlush: CFTimeInterval = 0

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.item < itemAttributes.count else { return nil }
        return itemAttributes[indexPath.item]
    }

    // MARK: - Self-Sizing Support

    /// Heights measured by preferredLayoutAttributesFitting while the user
    /// was scrolling.  Stored here (not in heightCache) so prepare() keeps
    /// using the old height → contentSize stays frozen.  Applied on thaw
    /// via `applyDeferredHeights()`.
    private var deferredHeights: [Int: CGFloat] = [:]

    /// Number of pending deferred heights (for diagnostics).
    var deferredHeightCount: Int { deferredHeights.count }

    /// Move deferred heights into the real cache.  Call after scrolling ends.
    /// Only writes if the cache doesn't already have a value (GeometryReader
    /// may have reported a more precise height while we were deferring).
    func applyDeferredHeights() {
        guard !deferredHeights.isEmpty else { return }
        // [SettleJitter] Evidence log: classify every deferred correction by
        // where it sits relative to the viewport and how big the delta is.
        // Corrections ABOVE the viewport are the H1 suspect — after the settle
        // re-flow the offset is restored numerically, so any above-viewport
        // height change shifts the visible content by the summed delta.
        let viewportTop = collectionView?.contentOffset.y ?? 0
        let viewportBottom = viewportTop + (collectionView?.bounds.height ?? 0)
        var aboveSum: CGFloat = 0, insideSum: CGFloat = 0, dropped = 0
        var detail: [String] = []
        for (idx, h) in deferredHeights {
            let old = heightCache[idx] ?? precalcHeights[idx] ?? estimatedHeights[idx] ?? estimatedItemHeight
            // [T-ios-deferred-shrink-dropped] Apply the deferred height even when
            // a cached one already exists.
            //
            // The two ends of this mechanism used to contradict each other.
            // `shouldInvalidateLayout` only DEFERS a height when
            // `heightCache[index] != nil` (a cell with no cache is allowed
            // straight through), yet this loop only APPLIED one when
            // `heightCache[idx] == nil`. Those conditions are mutually
            // exclusive, so every deferred entry was counted as `dropped` and
            // discarded — a cell that shrank while the user was browsing kept
            // its taller frame until something else happened to invalidate it.
            //
            // Applying on thaw is the safe moment by construction: this runs
            // after scrolling ends, which is precisely the point the deferral
            // was waiting for. The GeometryReader concern the old guard cites is
            // moot — `setCachedHeight` (its only writer) has no callers, so
            // `geometryReaderConfirmed` is always empty.
            if heightCache[idx] == nil || abs((heightCache[idx] ?? 0) - h) > 0.5 {
                heightCache[idx] = h
                let delta = h - old
                let frame = idx < itemAttributes.count ? itemAttributes[idx].frame : .zero
                let pos: String
                if frame.maxY <= viewportTop { pos = "above"; aboveSum += delta }
                else if frame.minY < viewportBottom { pos = "inside"; insideSum += delta }
                else { pos = "below" }
                if abs(delta) > 0.5 {
                    detail.append("idx\(idx) \(pos) \(String(format: "%+.1f", delta)) (\(String(format: "%.0f", old))→\(String(format: "%.0f", h)))")
                }
                #if DEBUG
                // [T-ios-scroll-metrics-ring]
                ScrollMetricsRecorder.shared.record(
                    kind: "flush", idx: idx, a: old, b: h,
                    key: String(contentKeyByIndex[idx]?.prefix(2) ?? ""),
                    pos: pos, offset: viewportTop,
                    tag: metricsTagByIndex[idx] ?? "")
                #endif
            } else {
                dropped += 1
            }
        }
        if !detail.isEmpty || dropped > 0 {
            AppLogger(category: "SettleJitter").info("[SettleJitter][flush] n=\(deferredHeights.count) dropped=\(dropped) aboveΣ=\(String(format: "%+.1f", aboveSum)) insideΣ=\(String(format: "%+.1f", insideSum)) :: \(detail.prefix(12).joined(separator: " | "))")
        }
        deferredHeights.removeAll()
    }

    override func shouldInvalidateLayout(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> Bool {
        let index = preferredAttributes.indexPath.item
        let preferred = preferredAttributes.size.height
        let original = originalAttributes.size.height

        // While the user is browsing (scrollMode == .userBrowsing), defer
        // self-sizing for cells that already have a cached height — prevents
        // content jumps from height changes in off-screen cells.
        // BUT allow first-time measurement (no cached height) so newly
        // scrolled-into-view cells render at correct size immediately
        // instead of being truncated to the estimated height.
        if deferSelfSizing {
            let hasCached = heightCache[index] != nil
            if hasCached {
                // Cell is growing (streaming text) — allow it through so the
                // content doesn't overflow the frozen cell frame and overlap
                // adjacent cells. Only defer shrinking or stable cells.
                if preferred <= original + 0.5 {
                    // Shrinking or stable — defer the update.
                    if abs(preferred - original) > 0.5 {
                        deferredHeights[index] = preferred
                    }
                    // [T-video-squish-evidence] Only worth a line when a REAL
                    // correction is being parked (large deltas are the media
                    // placeholder→loaded case). Token-by-token streaming
                    // produces sub-30pt shrinks constantly; those stay quiet.
                    if abs(preferred - original) > 30 {
                        AppLogger(category: "CellSizing").info("[CellSizing][DEFER-PARKED] idx=\(index) pref=\(String(format: "%.0f", preferred)) orig=\(String(format: "%.0f", original)) — deferSelfSizing, not growing, correction parked")
                    }
                    return false
                }
                // Growing while deferred + has cache — allow through
            } else {
                // First measurement (no cached height) — allow it through
                // so the cell isn't truncated when scrolled into view.
            }
        }

        // If GeometryReader has confirmed this cell's height, completely
        // ignore UIKit self-sizing.  GR is the source of truth — UIKit's
        // systemLayoutSizeFitting often disagrees (e.g. invisible .sheet/
        // .contextMenu modifiers inflate the measured height), causing an
        // infinite oscillation loop.
        if geometryReaderConfirmed.contains(index) {
            // [T-video-squish-evidence] This is the exit that can silently
            // discard a media placeholder→loaded growth: GR confirmed the
            // 200pt height BEFORE the thumbnail landed, and now the real
            // 437pt measurement is ignored as "GR already knows". Log it
            // only for large deltas so streaming stays quiet.
            if abs(preferred - original) > 30 {
                AppLogger(category: "CellSizing").info("[CellSizing][GR-IGNORED] idx=\(index) pref=\(String(format: "%.0f", preferred)) orig=\(String(format: "%.0f", original)) — geometryReaderConfirmed, self-sizing discarded")
            }
            return false
        }

        let delta = abs(preferred - original)

        let shouldInvalidate: Bool
        if heightCache[index] != nil {
            shouldInvalidate = delta > 2
        } else {
            shouldInvalidate = delta > 0.5
        }
        // Streaming produces deltas in the 20–100pt range every token, so the
        // old "> 20" gate fired ~once per token. Restrict to genuinely large
        // height jumps (image attachment placeholder→loaded, etc.).
        if shouldInvalidate && delta > 100 {
            AppLogger(category: "CellSizing").info("[CellSizing] INVALIDATE idx=\(index) delta=\(String(format: "%.0f", delta)) est=\(String(format: "%.0f", original)) → pref=\(String(format: "%.0f", preferred)) cached=\(heightCache[index] != nil)")
        }
        // [ScrollStall] Per-second invalidation summary keyed by idx —
        // identifies cells that flap (re-invalidate repeatedly during scroll).
        if shouldInvalidate {
            Self.invIdxCounts[index, default: 0] += 1
            let now = CACurrentMediaTime()
            if now - Self.invLastFlush > 1.0 {
                let total = Self.invIdxCounts.values.reduce(0, +)
                let top = Self.invIdxCounts.sorted { $0.value > $1.value }.prefix(5)
                let topStr = top.map { "idx\($0.key)×\($0.value)" }.joined(separator: " ")
                if total > 0 {
                    AppLogger(category: "ScrollStall").debug("[INV] last1s=\(total) cells top: \(topStr)")
                }
                Self.invIdxCounts.removeAll(keepingCapacity: true)
                Self.invLastFlush = now
            }
        }
        return shouldInvalidate
    }
    private static var invIdxCounts: [Int: Int] = [:]
    private static var invLastFlush: CFTimeInterval = 0

    override func invalidationContext(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
        let ctx = super.invalidationContext(
            forPreferredLayoutAttributes: preferredAttributes,
            withOriginalAttributes: originalAttributes
        )

        let index = preferredAttributes.indexPath.item
        let oldHeight = originalAttributes.size.height
        let newHeight = preferredAttributes.size.height
        let delta = newHeight - oldHeight

        // [SettleJitter] Capture the estimate source BEFORE the heightCache
        // write below overwrites it — attributes which estimator produced the
        // wrong height (pre = precalc/memo seed, est = coarse heuristic).
        let estimateSrc = heightCache[index] != nil ? "cache"
            : (precalcHeights[index] != nil ? "pre"
            : (estimatedHeights[index] != nil ? "est" : "def"))

        // Cache the new height. prepare() will use this to compute correct totalHeight.
        heightCache[index] = newHeight
        heightDeltaSincePrepare += delta

        // [SettleJitter] Evidence log (H2): a correction passing through DURING
        // deceleration gets NO contentOffsetAdjustment (the !isDecelerating
        // guard below skips compensation to protect momentum), so an
        // above/inside-viewport height change shifts visible content mid-glide.
        if let cv = collectionView {
            let cellTop = originalAttributes.frame.minY
            let viewportTop = cv.contentOffset.y
            let pos = originalAttributes.frame.maxY <= viewportTop ? "above"
                : (cellTop < viewportTop + cv.bounds.height ? "inside" : "below")
            #if DEBUG
            let phase = cv.isDecelerating ? "decel" : (cv.isTracking ? "drag" : "idle")
            // [T-ios-scroll-metrics-ring] Record EVERY correction (no threshold)
            // so the full delta distribution — including negatives and sub-2pt
            // values the log gate hides — is retrievable via debug.scrollMetrics.
            ScrollMetricsRecorder.shared.record(
                kind: "inv", idx: index, a: oldHeight, b: newHeight,
                key: contentKeyByIndex[index] ?? "",
                src: estimateSrc, pos: pos, offset: viewportTop, note: phase,
                tag: metricsTagByIndex[index] ?? "")
            #endif
            if cv.isDecelerating, abs(delta) > 2 {
                AppLogger(category: "SettleJitter").info("[SettleJitter][decel-inv] idx=\(index) \(pos) Δ\(String(format: "%+.1f", delta)) (\(String(format: "%.0f", oldHeight))→\(String(format: "%.0f", newHeight))) key=\(contentKeyByIndex[index]?.prefix(2) ?? "??") src=\(estimateSrc) offset=\(String(format: "%.0f", viewportTop))")
            }
        }

        // NOTE: the content-keyed height memo (for scroll-reentry seeding) is
        // written from the cell's own self-size path
        // (SelfSizingCell.preferredLayoutAttributesFitting → recordMeasuredHeight),
        // NOT here. invalidationContext doesn't fire for stable cells during
        // browse/decel and has no streaming-exclusion context, so writing the
        // memo here could capture a mid-stream height. See [T-ios-scroll-decel-height-drift].

        // If the resized cell is above the current viewport, shift the offset
        // so the visible content stays in place.
        // Skip the adjustment while the user is actively scrolling (tracking
        // or decelerating) — UIKit applies contentOffsetAdjustment directly
        // inside the layout cycle, bypassing scrollViewDidScroll, which
        // disrupts the natural deceleration momentum and causes visible jitter.
        if let cv = collectionView, !cv.isTracking, !cv.isDecelerating, !suppressContentOffsetAdjustment {
            let cellTop = originalAttributes.frame.minY
            let cellBottom = originalAttributes.frame.maxY
            let viewportTop = cv.contentOffset.y
            let viewportBottom = viewportTop + cv.bounds.height
            if cellTop < viewportTop && cellBottom <= viewportTop {
                // Cell entirely above viewport — always adjust to keep
                // visible content in place.
                ctx.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
            } else if cellTop >= viewportTop && cellTop < viewportBottom && !isStreamingCell(index)
                        && !ToggleAnchorMath.skipsVisibleCompensation(index: index, anchored: topAnchoredIndex) {
                // Cell is visible and NOT the actively streaming cell —
                // adjust offset so content below doesn't jump (e.g. image
                // finished loading and changed the cell's height).
                ctx.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
            } else if isStreamingCell(index) && isAutoScrollPinning && delta > 0 {
                // [T-ios-stream-natural-transitions] Actively streaming cell
                // growing at the bottom WHILE pinned to bottom: adjust the
                // offset by the growth delta IN THIS SAME layout pass so the
                // content's bottom edge stays glued to the viewport bottom.
                // The new lines then rise smoothly from the bottom instead of
                // the content snapping taller and the contentSize-KVO scroll
                // chasing it a frame later (the "grow-then-catch-up" jitter).
                // Browse mode keeps the historical skip (isAutoScrollPinning
                // is false), so streaming growth never yanks a reading user.
                //
                // [T-new-session-first-block-jump] Only the part of the growth
                // that pushes the content's bottom past the pin line. Content
                // shorter than the viewport (a new session's first reply) sits
                // at the top with nothing glued to the bottom: adding the full
                // delta pushed the user bubble and reply up by it for one
                // frame, until the bottom pin clamped the offset back to the
                // top limit (offset -116 -> -98 -> -116 on device, an 18pt jump
                // when the first thinking block replaced the typing row).
                let pinLine = viewportTop + cv.bounds.height - cv.adjustedContentInset.bottom
                let glue = StreamGrowthPin.offsetAdjustment(
                    delta: delta, contentBottomAfter: totalHeight + heightDeltaSincePrepare, pinLine: pinLine)
                if glue > 0 {
                    ctx.contentOffsetAdjustment = CGPoint(x: 0, y: glue)
                }
            }
        }

        // [T-ios-footer-float-firstlayout] First-entry footer-float fix.
        // When a cell measured TALLER than its estimate during the initial
        // snapshot layout (suppressContentOffsetAdjustment == true), UIKit
        // updates that cell but the cells BELOW it (notably the message footer)
        // can keep their pre-growth frames until an unrelated scroll forces a
        // full prepare() — the footer visibly hangs in the middle of the grown
        // block, then snaps down on first scroll.
        //
        // Fix: request one coalesced full re-layout so prepare() re-flows every
        // cell's y from the updated heightCache. Guarded to avoid an O(n²)
        // avalanche when N cells each correct during load:
        //   • only while suppressing (first snapshot settle), not steady state
        //   • only on a REAL height change (|delta| > 0.5) — both growth (footer
        //     hangs inside the grown block) and shrink (a stale-tall seed, e.g.
        //     a footer that once measured with transient content, leaves a
        //     phantom gap; frames below must be pulled up) need the re-flow
        //   • NOT for streaming cells (their position is owned by the pin logic)
        //   • coalesced: at most one invalidate scheduled per runloop tick, and
        //     re-armed only after it fires — so a burst of corrections collapses
        //     into a single prepare(), not one per cell.
        //
        // [T-ios-steadystate-reflow-gap] The `suppressContentOffsetAdjustment`
        // gate above restricted this re-flow to the FIRST snapshot settle. In
        // steady state (the user scrolling through an already-loaded session)
        // the exact same staleness is reachable, and it is worse there because
        // the frames that go stale are whole message cells rather than a
        // footer:
        //
        //   * `heightCache[index] = newHeight` is written at the top of this
        //     method, so `prepare()` WOULD lay every cell out correctly — but
        //     UIKit's default invalidation context for a preferred-attributes
        //     change invalidates ONLY this index path. `prepare()` is never
        //     asked to re-run, so every cell BELOW keeps the `frame.origin.y`
        //     it was given under the old height.
        //   * The offset adjustment above compensates the SCROLL POSITION; it
        //     does not move any other cell's frame.
        //
        // Result: cell N grows by Δ, cells N+1… stay put, and the grown cell's
        // content is drawn straight over its neighbour. That is the reported
        // artifact — two different assistant messages interleaving line by
        // line, both fully opaque, with the user bubble between them rendering
        // cleanly (it is a different cell that simply never moved).
        //
        // Field evidence this is the live path: the collapse reproduced on a
        // build carrying all three attachment-level fixes (bea0ecfcf /
        // 594800e76 / 03f5d168f), on a session whose content was already fully
        // loaded and static — no streaming, no attachment cache work left to
        // do. What remains at that point is exactly this: a self-size
        // correction during scroll with no full re-flow behind it.
        //
        // The guards that made this safe during first-settle carry over
        // unchanged — real delta, not a streaming cell (its position is owned
        // by the pin logic), and coalesced to at most one `prepare()` per
        // runloop tick so a burst of N corrections cannot go O(N²).
        if abs(delta) > 0.5, !isStreamingCell(index), !pendingFooterReflow {
            pendingFooterReflow = true
            // [T-ios-steadystate-reflow-gap] Rate evidence: a full prepare() is
            // O(items), so if this fired per correction during a fast scroll it
            // would be a regression. Counted per second to prove the coalescing
            // actually collapses bursts.
            Self.reflowCount &+= 1
            let nowR = CACurrentMediaTime()
            if nowR - Self.reflowLastFlush > 1.0 {
                if Self.reflowCount > 0 {
                    AppLogger(category: "ScrollStall").info("[ReflowGap] last1s coalesced re-flows=\(Self.reflowCount) firstSettle=\(self.suppressContentOffsetAdjustment)")
                }
                Self.reflowCount = 0
                Self.reflowLastFlush = nowR
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingFooterReflow = false
                self.invalidateLayout()
            }
        }

        return ctx
    }

    /// [T-ios-footer-float-firstlayout] Coalescing flag so a burst of first-
    /// layout height corrections triggers a single prepare(), never one per cell.
    private var pendingFooterReflow = false

    /// [T-ios-steadystate-reflow-gap] Per-second counter proving the coalescing
    /// holds once the re-flow is no longer restricted to the first settle.
    private static var reflowCount = 0
    private static var reflowLastFlush: CFTimeInterval = 0

    /// [T-ios-plaf-streaming-graph-reentry] True while any streaming cell
    /// range is active. Locked snapshot (same lock as streamingCellRanges) so
    /// SelfSizingCell's PLAF guard can consult it on main while background
    /// layout threads read and the stream pipeline writes the ranges.
    var hasActiveStreaming: Bool { !streamingCellRanges.isEmpty }

    // Internal (not private): SelfSizingCell's interaction-window PLAF guard
    // consults it to exempt streaming cells from the cached-height
    // short-circuit. [T-ios-plaf-interaction-graph-reentry]
    func isStreamingCell(_ index: Int) -> Bool {
        // [T-streamingcellranges-async-render-race] Take ONE locked snapshot of
        // the ranges and evaluate against the local copy — this can run on a
        // background layout thread while applySnapshot replaces the array on
        // main, so both a torn read AND a double-read seeing two different
        // states must be avoided.
        let ranges = streamingCellRanges
        // Tail streaming message keeps the historical open-ended semantics
        // (`index >= start`): its footer and any late-appended cells count as
        // streaming so growing tail content never takes the offset adjustment.
        if let last = ranges.last, index >= last.lowerBound { return true }
        // Earlier streaming messages (queued-interrupt turns still flushing
        // tool output) match by their exact item span.
        // [T-stream-hover-earlier-streaming]
        return ranges.contains { $0.contains(index) }
    }

    // MARK: - Bounds Change

    // MARK: - Width-change cache purge (debounced)

    /// The width at which the height caches are currently valid. Updated only
    /// when a width change has *settled* (see `scheduleWidthPurge`).
    private var lastSettledWidth: CGFloat = 0

    /// Monotonic token so a newer width change cancels an older pending purge
    /// without needing a cancellable handle (we just ignore stale fires).
    private var widthPurgeToken: UInt = 0

    /// ~1 display frame at 30fps. Long enough that intermediate frames of a
    /// sidebar-collapse / rotation width animation coalesce into a single
    /// purge; short enough that the post-settle re-measure is imperceptible.
    private static let widthSettleDelay: TimeInterval = 0.033

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        // Invalidate when width changes (rotation / sidebar collapse) but not on scroll.
        guard let cv = collectionView else { return false }
        // Skip layout invalidation when the app is backgrounded — UIKit may report
        // transient zero/different bounds during background transitions, which would
        // clear the height cache and cause a brief layout scramble on foreground return.
        if UIApplication.shared.applicationState != .active { return false }

        if newBounds.width != cv.bounds.width && newBounds.width > 0 {
            // [T-ios-ipad-rotate-sidebar-scroll-jank] (issue #31) DO NOT clear
            // the height caches on every frame here. The detail column width
            // ANIMATES during a sidebar collapse (and rotation), so this fires
            // once per animation frame; clearing all caches each time forced
            // every visible cell to re-measure through SwiftUI
            // systemLayoutSizeFitting every frame — a re-measure storm that is
            // the reported scroll jank.
            //
            // Instead: return true so the layout keeps following the animating
            // width using the EXISTING cached heights (cheap — prepare() just
            // re-lays the same heights at the new width), and DEBOUNCE the
            // actual cache purge until the width stops changing for ~1 frame.
            // The single post-settle purge + invalidateLayout() re-measures
            // once at the final width, restoring an exact contentSize — which
            // is what keeps scroll-to-bottom able to reach the true end (the
            // original correctness constraint that motivated clearing the
            // width-dependent precalc/estimated caches).
            scheduleWidthPurge(for: newBounds.width)
            return true
        }
        return false
    }

    /// Debounced width-change cache purge. Each width change cancels any
    /// pending purge (via token) and reschedules; only when the width has been
    /// stable for `widthSettleDelay` do we clear the width-dependent caches and
    /// trigger a single precise re-measure at the settled width.
    private func scheduleWidthPurge(for targetWidth: CGFloat) {
        // Already valid at this width (e.g. width animated back to where it
        // started) — nothing to purge.
        if abs(targetWidth - lastSettledWidth) < 0.5 { return }
        widthPurgeToken &+= 1
        let token = widthPurgeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.widthSettleDelay) { [weak self] in
            guard let self else { return }
            // A newer width change superseded this one — let the latest one win.
            guard token == self.widthPurgeToken else { return }
            guard let cv = self.collectionView, cv.bounds.width > 0 else { return }
            // Width must have actually settled at the value we scheduled for.
            guard abs(cv.bounds.width - targetWidth) < 0.5 else { return }
            // Nothing to do if it ended up back at the validated width.
            guard abs(cv.bounds.width - self.lastSettledWidth) >= 0.5 else { return }

            // Clear ALL height caches so cells re-measure at the final width.
            // precalcHeights and estimatedHeights are width-dependent (text
            // wrapping changes at different widths), so they must be cleared
            // too — otherwise prepare() uses stale heights from the old width,
            // producing an incorrect contentSize that prevents scroll-to-bottom
            // from reaching the true end.
            // [T-rotate-scroll-jank] Counts for the log line below, taken
            // before the clear.
            let dropped = (cache: self.heightCache.count, precalc: self.precalcHeights.count,
                           est: self.estimatedHeights.count)
            let oldWidth = self.lastSettledWidth
            self.heightCache.removeAll()
            self.precalcHeights.removeAll()
            self.estimatedHeights.removeAll()
            self.geometryReaderConfirmed.removeAll()
            self.lastSettledWidth = cv.bounds.width
            // [T-rotate-scroll-jank] Re-seed before re-laying out. The clear
            // above used to be the end of it: with cell prefetch disabled,
            // estimates are only ever written by the Coordinator's snapshot
            // pass, so after a rotation every off-screen row fell back to the
            // flat `estimatedItemHeight` (200pt) and was corrected only when
            // it scrolled on screen - mid-glide, without offset compensation.
            // Device log 2026-10-06 09:00:10/15 (portrait -> landscape ->
            // portrait), then 13 such corrections in 5s of scrolling up, the
            // largest +2225pt and +1778pt. The snapshot pass looks up the
            // width-keyed measured memo first, so returning to a width the
            // rows were already measured at restores their exact heights; for
            // a new width it writes the per-kind estimates.
            AppLogger(category: "CellSizing").info("[WidthPurge] width \(String(format: "%.1f", oldWidth))→\(String(format: "%.1f", cv.bounds.width)) cleared cache=\(dropped.cache) precalc=\(dropped.precalc) est=\(dropped.est) items=\(cv.numberOfSections > 0 ? cv.numberOfItems(inSection: 0) : 0) reseed=\(self.onWidthCachesPurged != nil)")
            self.onWidthCachesPurged?()
            self.invalidateLayout()
        }
    }

    /// [T-rotate-scroll-jank] Called after a settled width change has cleared
    /// every width-dependent height, BEFORE the layout is invalidated, so the
    /// owner can re-seed precalc / estimates at the new width.
    var onWidthCachesPurged: (() -> Void)?

    // MARK: - Height Cache Management

    /// Update the height cache when items are inserted, deleted, or moved.
    /// Called by the Coordinator before applying a new snapshot.
    func updateCacheForSnapshot(oldIds: [MessageListItem], newIds: [MessageListItem]) {
        // Build a mapping from old index → item.
        var oldIndexByItem: [MessageListItem: Int] = [:]
        for (i, item) in oldIds.enumerated() {
            oldIndexByItem[item] = i
        }

        // Build the new cache by looking up each new item in the old cache.
        var newCache: [Int: CGFloat] = [:]
        var newEstimated: [Int: CGFloat] = [:]
        var newPrecalc: [Int: CGFloat] = [:]
        var newConfirmed: Set<Int> = []
        for (newIndex, item) in newIds.enumerated() {
            if let oldIndex = oldIndexByItem[item] {
                if let h = heightCache[oldIndex] { newCache[newIndex] = h }
                if let h = precalcHeights[oldIndex] { newPrecalc[newIndex] = h }
                if let h = estimatedHeights[oldIndex] { newEstimated[newIndex] = h }
                if geometryReaderConfirmed.contains(oldIndex) { newConfirmed.insert(newIndex) }
            }
        }
        heightCache = newCache
        precalcHeights = newPrecalc
        estimatedHeights = newEstimated
        geometryReaderConfirmed = newConfirmed
    }

    /// Invalidate the cached height for a specific item index, forcing re-measurement.
    /// Use this for the actively streaming message whose height is changing.
    func invalidateHeight(at index: Int) {
        heightCache.removeValue(forKey: index)
        geometryReaderConfirmed.remove(index)
        // [T-ios-scroll-decel-height-drift] Belt-and-suspenders: also drop the
        // content-keyed memo for this index. The content-versioned key already
        // makes a height change miss the old entry, but an explicit invalidate
        // (thinking collapse, async image load, streaming re-measure) should not
        // leave a now-wrong memo that a later same-length edit could match.
        if let key = contentKeyByIndex[index] {
            measuredHeightByContentKey.removeValue(forKey: key)
        }
    }

    /// [T-user-ask-expand-anim] Store a height the caller just measured from
    /// the visible cell, WITHOUT marking it GeometryReader-confirmed (later
    /// self-sizing still applies). Lets an in-place toggle move straight from
    /// the old height to the new one in a single (animated) layout pass,
    /// instead of `invalidateHeight` dropping the cell to its estimate first.
    func setMeasuredHeight(_ height: CGFloat, at index: Int) {
        heightCache[index] = height
    }

    /// Directly set the cached height for a specific item index.
    /// Used when the SwiftUI GeometryReader reports a height that differs
    /// from what `preferredLayoutAttributesFitting` returned, bypassing
    /// the unreliable self-sizing cycle.
    func setCachedHeight(_ height: CGFloat, at index: Int) {
        heightCache[index] = height
        geometryReaderConfirmed.insert(index)
    }

    /// Read the cached height for a specific item index, if any.
    func cachedHeight(at index: Int) -> CGFloat? {
        heightCache[index]
    }

    /// Check if a precalculated height exists for this index.
    func precalcHeight(at index: Int) -> CGFloat? {
        precalcHeights[index]
    }

    func hasPrecalcHeight(at index: Int) -> Bool {
        precalcHeights[index] != nil
    }

    // MARK: - [T-ios-scroll-decel-height-drift] Content-keyed real-height memo

    /// Register the stable content key for an item index in the current
    /// snapshot. Called by the Coordinator while building estimates so a later
    /// `invalidationContext` can record the measured height under this key.
    func setContentKey(_ key: String, at index: Int) {
        contentKeyByIndex[index] = key
    }

    /// [T-ios-footer-hug] Per-footer spacing policy, decided by the Coordinator
    /// from the footer's CONTENT (it knows message/vm state; the layout does
    /// not): true → the footer hugs the block above (no itemSpacing) — the
    /// meta/usage row case; false → keep the full itemSpacing — prominent
    /// content (typing indicator, error banner, resume banner) reads as its own
    /// bubble and looks cramped glued to a tool capsule. Missing entry
    /// defaults to hug (the common settled case). Rebuilt on every snapshot
    /// apply, same lifecycle as contentKeyByIndex.
    private var footerHugByIndex: [Int: Bool] = [:]

    /// Returns true when the stored policy changed (the caller then owes the
    /// layout an `invalidateLayout()` if it is outside a snapshot apply).
    @discardableResult
    func setFooterHug(_ hug: Bool, at index: Int) -> Bool {
        let changed = (footerHugByIndex[index] ?? true) != hug
        footerHugByIndex[index] = hug
        return changed
    }

    #if DEBUG
    /// [T-ios-scroll-metrics-ring] index → stable content-hash tag, so layout-
    /// side events (inv/flush) can carry the same cell identity the cells and
    /// seed loop record. Diagnostic only.
    private var metricsTagByIndex: [Int: String] = [:]
    func setMetricsTag(_ tag: String, at index: Int) {
        metricsTagByIndex[index] = tag
    }
    #endif

    /// Return the last real measured height for this content key IF it was
    /// measured at (approximately) the given width. Width-sensitive because a
    /// height measured in portrait is wrong after rotation / sidebar resize.
    func measuredHeight(forKey key: String, width: CGFloat) -> CGFloat? {
        guard let entry = measuredHeightByContentKey[key],
              abs(entry.width - width) < 1 else { return nil }
        return entry.height
    }

    /// [T-ios-scroll-decel-height-drift] Record a real height a cell just
    /// measured, keyed by the cell's content key. Called from
    /// `SelfSizingCell.preferredLayoutAttributesFitting` on EVERY successful
    /// self-size — NOT from `invalidationContext`, because the latter only fires
    /// when `shouldInvalidateLayout` returns true, and during browse/decel that
    /// returns false for stable cells (so the height would be measured but never
    /// memoized). The cell carries its own key (robust against the idx=-1 reuse
    /// window). The width is the bounds width, matching the seed lookup basis in
    /// configureCell. No measurement happens here; we store a height the cell
    /// already computed.
    func recordMeasuredHeight(forKey key: String, height: CGFloat, boundsWidth: CGFloat) {
        guard height >= 4, boundsWidth > 1 else { return }
        // [T-ios-footer-stale-height] NEVER memoize footer heights. The footer's
        // content key is version-less ("f:<messageId>") because its content is
        // driven by transient runtime state (typing indicator, retry countdown,
        // error banner, usage row) rather than message content. A footer that
        // once measured 30–90pt tall mid-stream would be re-seeded at that stale
        // height on EVERY session re-entry, leaving a tall phantom gap between
        // the last block and the footer until a scroll forces re-measurement.
        // Footers are trivially cheap to self-size from the 4pt estimate, so
        // skipping the memo costs nothing.
        guard !key.hasPrefix("f:") else { return }
        measuredHeightByContentKey[key] = (height: height, width: boundsWidth)
        // [T-scroll-estimate-fidelity] Every assistant header has the same
        // layout, so one real measurement is the estimate for all the others.
        if key.hasPrefix("h:") {
            learnedHeaderHeight = (height, boundsWidth, AssistantHeaderMetrics.fontKey())
        }
        // Cross-load memo: the same content measured in an earlier load of
        // any session seeds the estimate (never the measured height) next time.
        let baseKey = Self.stripRenderQualifier(key)
        if let stable = stableHeightKeyByContentKey[baseKey] {
            CrossLoadHeightMemo.shared.record(stable, width: boundsWidth, height: height)
        }
    }

    // MARK: - [T-scroll-estimate-fidelity] Header estimate

    /// The last measured assistant-header height, with the width and font size
    /// it was measured at. Survives clearHeightCache (session switch): it does
    /// not depend on the session, and a font-size change makes it miss by key.
    private var learnedHeaderHeight: (height: CGFloat, width: CGFloat, font: CGFloat)?

    /// Estimate for an assistant header row: the learned height when it was
    /// measured at this width and font size, otherwise the layout formula.
    /// The old fixed 30 pt was 4 pt taller than the real 26 pt, so every header
    /// shrank as it scrolled into view - 48 times mid-fling in one recording.
    func headerEstimate(width: CGFloat) -> CGFloat {
        if let learned = learnedHeaderHeight, abs(learned.width - width) < 1,
           learned.font == AssistantHeaderMetrics.fontKey() {
            return learned.height
        }
        return AssistantHeaderMetrics.formulaHeight()
    }

    // MARK: - [T-scroll-estimate-fidelity] Cross-load memo link

    /// contentKey → content-hash key of the same row, registered by the
    /// Coordinator. contentKeys embed runtime ids regenerated on every load,
    /// so the cross-load memo is keyed by content instead.
    private var stableHeightKeyByContentKey: [String: String] = [:]

    func setStableHeightKey(_ stableKey: String, forContentKey contentKey: String) {
        stableHeightKeyByContentKey[contentKey] = stableKey
    }

    /// `key` without the `:r<signal>` render-state suffix that
    /// SelfSizingCell.renderQualifiedKey appends.
    static func stripRenderQualifier(_ key: String) -> String {
        guard let range = key.range(of: ":r", options: .backwards) else { return key }
        let suffix = key[range.upperBound...]
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isNumber || $0 == "-" }) else { return key }
        return String(key[..<range.lowerBound])
    }

    /// Drop a single memo entry — used to evict an actively-streaming cell's
    /// key so a stale mid-stream height can't be seeded onto it.
    func invalidateMemo(forKey key: String) {
        measuredHeightByContentKey.removeValue(forKey: key)
    }

    /// Clear all cached heights (e.g., on session change).
    func clearHeightCache() {
        heightCache.removeAll()
        precalcHeights.removeAll()
        estimatedHeights.removeAll()
        geometryReaderConfirmed.removeAll()
        measuredHeightByContentKey.removeAll()
        contentKeyByIndex.removeAll()
        footerHugByIndex.removeAll()
        stableHeightKeyByContentKey.removeAll()
    }

    // MARK: - Diagnostics

    var debugCachedHeightCount: Int { heightCache.count }
    var debugPrecalcHeightCount: Int { precalcHeights.count }
}

// MARK: - [T-scroll-estimate-fidelity] Header metrics and cross-load height memo

/// Height of the assistant header row (AssistantHeaderV3): the 22 pt soul icon
/// beside the semibold body-font name, `.padding(.top, 4)`. 26 pt at the default
/// text size; Dynamic Type grows it with the name's line height.
enum AssistantHeaderMetrics {
    static func formulaHeight() -> CGFloat {
        let body = UIFont.preferredFont(forTextStyle: .body)
        let name = UIFont.systemFont(ofSize: body.pointSize, weight: .semibold)
        return ceil(max(22, name.lineHeight)) + 4
    }

    /// What a learned header height depends on besides width: the body size.
    static func fontKey() -> CGFloat {
        UIFont.preferredFont(forTextStyle: .body).pointSize
    }
}

/// Real heights measured in this process, keyed by row CONTENT (a hash of the
/// text plus kind), width and message font size - not by the runtime ids in
/// contentKey, which are regenerated on every load. Reopening a session, or
/// scrolling back into rows paged out and reloaded, then starts every row it
/// has seen before from its real height instead of a heuristic.
///
/// Used as an ESTIMATE only (precalc): the cell still measures itself, so a
/// stale entry costs at most the correction the heuristic would have caused.
/// Bounded (LRU-ish, oldest dropped in batches) and cleared on memory warning.
@MainActor
final class CrossLoadHeightMemo {
    static let shared = CrossLoadHeightMemo()

    static let capacity = 20_000
    private var entries: [String: (height: CGFloat, tick: UInt64)] = [:]
    private var tick: UInt64 = 0

    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.entries.removeAll()
        }
    }

    private static func key(_ stable: String, width: CGFloat) -> String {
        "\(stable)|w\(Int(width.rounded()))|f\(Int((FontSettings.shared.scaledMessage(16.5) * 10).rounded()))"
    }

    func height(for stable: String, width: CGFloat) -> CGFloat? {
        let k = Self.key(stable, width: width)
        guard let entry = entries[k] else { return nil }
        tick &+= 1
        entries[k] = (entry.height, tick)
        return entry.height
    }

    func record(_ stable: String, width: CGFloat, height: CGFloat) {
        guard height >= 4, width > 1 else { return }
        tick &+= 1
        entries[Self.key(stable, width: width)] = (height, tick)
        if entries.count > Self.capacity { evictOldest() }
    }

    /// Drop the oldest 10% at once, so eviction is rare rather than per insert.
    private func evictOldest() {
        let drop = entries.count - Self.capacity + Self.capacity / 10
        let oldest = entries.sorted { $0.value.tick < $1.value.tick }.prefix(drop).map(\.key)
        for k in oldest { entries.removeValue(forKey: k) }
    }

    #if DEBUG
    var debugCount: Int { entries.count }
    #endif
}

// Kept byte-identical with MinisTests/Standalone/ToggleAnchorMathTests.swift.
// BEGIN ToggleAnchorMath
/// [T-user-ask-toggle-drift] Geometry for expanding / collapsing a cell in
/// place on a user tap: its top stays where it was on screen and only the
/// bottom moves. Without it an expand grew the cell upward (the layout's
/// visible-cell compensation kept the content below fixed) while a collapse
/// kept the top fixed, so every expand/collapse pair moved the whole list up
/// by the cell's height change.
enum ToggleAnchorMath {
    /// Notification userInfo key: set to `true` on a `.thinkingBlockToggled`
    /// post that comes from the user tapping the cell.
    static let anchorTopKey = "anchorTop"

    /// The content offset that puts the cell's top back at `anchorY` (its
    /// distance from the viewport top before the change), clamped to the
    /// scrollable range.
    static func anchoredOffset(newMinY: CGFloat, anchorY: CGFloat,
                               minOffset: CGFloat, maxOffset: CGFloat) -> CGFloat {
        min(max(newMinY - anchorY, minOffset), max(minOffset, maxOffset))
    }

    /// One scroll after an expansion so the grown cell's bottom becomes
    /// visible, never moving its top above the visible top (plus `margin`).
    /// 0 when the bottom already fits or the top has no room to move.
    static func revealShift(cellMinY: CGFloat, cellMaxY: CGFloat,
                            visibleTop: CGFloat, visibleBottom: CGFloat,
                            margin: CGFloat = 8) -> CGFloat {
        let overflow = cellMaxY + margin - visibleBottom
        guard overflow > 0 else { return 0 }
        let room = cellMinY - (visibleTop + margin)
        return max(0, min(overflow, room))
    }

    /// The layout skips its visible-cell offset compensation for the cell
    /// being toggled, so a late self-size correction cannot push it upward.
    static func skipsVisibleCompensation(index: Int, anchored: Int?) -> Bool {
        anchored == index
    }

    /// [T-user-ask-expand-anim] Length of the expand / collapse animation:
    /// short, ease-out, no overshoot.
    static let animationDuration: TimeInterval = 0.2

    /// nil = apply without animation (Reduce Motion).
    static func animationDuration(reduceMotion: Bool) -> TimeInterval? {
        reduceMotion ? nil : animationDuration
    }

    /// Notification userInfo key for a `ToggleRequest`.
    static let toggleRequestKey = "toggleRequest"

    /// [T-user-ask-pending-tap-drift] Notification userInfo key: set to
    /// `true` on a `.thinkingBlockToggled` post from a cell that changes
    /// height in place while the user works in it (the pending user_ask
    /// card). The plain re-measure then holds the cell's top: no animation,
    /// no change of scroll mode, only the visible-cell compensation skipped.
    static let keepTopKey = "keepTop"
}

/// [T-user-ask-expand-anim] One expand / collapse, applied exactly once. The
/// card no longer flips its own state on tap - SwiftUI would then draw the
/// new content one frame before the list resized the cell (the flicker
/// frame) - but hands this to the list, which applies it inside the same
/// animated layout pass that resizes the cell. If no list shows the card, the
/// card's own fallback runs it; whichever comes second is a no-op.
final class ToggleRequest {
    private var done = false
    private let apply: () -> Void

    init(_ apply: @escaping () -> Void) { self.apply = apply }

    var hasRun: Bool { done }

    /// Applies the toggle unless it already ran. Returns whether it ran now.
    @discardableResult
    func run() -> Bool {
        guard !done else { return false }
        done = true
        apply()
        return true
    }
}
// END ToggleAnchorMath

// Kept compilable on its own for MinisTests/Standalone/MarkdownHeightEstimateTests.swift
// (the test extracts this block together with TableColumnPlanner).
// BEGIN MarkdownHeightEstimate
/// [T-scroll-estimate-fidelity] Height estimate for a markdown text block that
/// has not been rendered yet (no cached attributed string).
///
/// Rows still on an estimate are measured as they scroll into view, and a
/// correction while the list moves is NOT compensated (MessageListLayout skips
/// contentOffsetAdjustment during tracking / deceleration to keep momentum), so
/// every point of error shows as content jumping mid-fling. Measured on device
/// (2026-10-03, 348-row session): text blocks on the old heuristic corrected by
/// +225 pt on average, up to +736 pt, always upward. Its line model counted
/// every character as half the font size wide — right for Latin, but a CJK
/// glyph is a full em — and used a narrower text width than the renderer.
///
/// This follows the renderer's own layout instead (MarkdownNSRenderer):
/// - text width = container − 32, plus 12, the same as the measured path;
/// - display width per character: CJK / full-width / emoji 1 em, space
///   0.28 em, everything else 0.56 em; markers `**` `__` `` ` `` `~~` dropped;
/// - line height from the real font metrics (Latin, and the CJK fallback for
///   lines that contain wide glyphs), body line spacing 0.25 em;
/// - spacing between blocks = max(top margin, previous bottom margin):
///   paragraph 0/12, heading 1 em/1 em at 1.5/1.3/1.15/1/0.875/0.85 size,
///   list 0.25 em/16 with 0.25 em between items and 24 pt indent per level,
///   quote 13 pt indent per level, table 0.6 em/0.6 em;
/// - tables: columns planned by the real TableColumnPlanner from natural cell
///   widths, rows = tallest wrapped cell + 16, at least 36.
/// Checked against 11 real replies measured on device: mean error 33% → 5%,
/// worst 46% → 10%.
struct MarkdownHeightEstimate {
    let textWidth: CGFloat
    let baseFontSize: CGFloat
    let latinLineHeight: CGFloat
    let wideLineHeight: CGFloat
    var imageHeight: (String) -> CGFloat = { _ in 200 }

    static func isWide(_ v: UInt32) -> Bool {
        (0x1100...0x115F).contains(v) || (0x2E80...0xA4CF).contains(v) || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v) || (0xFE30...0xFE4F).contains(v) || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v) || (0x1F300...0x1FAFF).contains(v) || (0x3000...0x303F).contains(v)
    }

    static func stripInlineMarkers(_ s: Substring) -> String {
        var t = String(s)
        for marker in ["**", "__", "`", "~~"] where t.contains(marker) {
            t = t.replacingOccurrences(of: marker, with: "")
        }
        return t
    }

    /// Rendered width of `s` at `fontSize`, and whether it contains wide glyphs.
    static func displayWidth(_ s: String, fontSize: CGFloat) -> (width: CGFloat, wide: Bool) {
        var w: CGFloat = 0
        var wide = false
        for scalar in s.unicodeScalars {
            if isWide(scalar.value) {
                w += fontSize; wide = true
            } else if scalar == " " {
                w += fontSize * 0.28
            } else {
                w += fontSize * 0.56
            }
        }
        return (w, wide)
    }

    private func linesHeight(_ text: Substring, fontSize: CGFloat, width: CGFloat) -> CGFloat {
        let (w, wide) = Self.displayWidth(Self.stripInlineMarkers(text), fontSize: fontSize)
        let n = max(1, (w / max(width, 20)).rounded(.up))
        let lh = (wide ? wideLineHeight : latinLineHeight) * fontSize / baseFontSize
        return n * lh + (n - 1) * baseFontSize * 0.25
    }

    private static func trimSpaces(_ s: Substring) -> Substring {
        var t = s
        while t.first == " " { t = t.dropFirst() }
        while t.last == " " { t = t.dropLast() }
        return t
    }

    /// `- item`, `* item`, `+ item`, `1. item`, `1) item`: (leading whitespace, item text).
    static func listItem(_ line: Substring) -> (indent: Int, text: Substring)? {
        var i = line.startIndex
        var indent = 0
        while i < line.endIndex, line[i] == " " || line[i] == "\t" { indent += 1; i = line.index(after: i) }
        guard i < line.endIndex else { return nil }
        if "-*+".contains(line[i]) {
            i = line.index(after: i)
        } else {
            var digits = 0
            while i < line.endIndex, line[i].isASCII, line[i].isNumber { digits += 1; i = line.index(after: i) }
            guard digits > 0, i < line.endIndex, line[i] == "." || line[i] == ")" else { return nil }
            i = line.index(after: i)
        }
        guard i < line.endIndex, line[i] == " " || line[i] == "\t" else { return nil }
        while i < line.endIndex, line[i] == " " || line[i] == "\t" { i = line.index(after: i) }
        return (indent, line[i...])
    }

    /// `# Title` … `###### Title`: (level, title text).
    static func heading(_ t: Substring) -> (level: Int, text: Substring)? {
        let hashes = t.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = t.dropFirst(hashes)
        guard let first = rest.first, first == " " || first == "\t" else { return nil }
        return (hashes, rest.drop { $0 == " " || $0 == "\t" })
    }

    private static func isSpecial(_ line: Substring) -> Bool {
        let t = trimSpaces(line)
        return t.isEmpty || t.hasPrefix("```") || t.hasPrefix("|") || heading(t) != nil || listItem(line) != nil
            || t == "---" || t == "***" || t == "___" || t == "$$" || (t.hasPrefix("![") && t.contains("]("))
    }

    func height(of content: String) -> CGFloat {
        guard !AssistantTextVisibility.rendersNothing(content) else { return 0 }
        let base = baseFontSize
        let lineSpacing = base * 0.25
        var total: CGFloat = 0
        var previousBottom: CGFloat?
        func block(_ h: CGFloat, top: CGFloat, bottom: CGFloat) {
            if let previousBottom { total += max(top, previousBottom) }
            total += h
            previousBottom = bottom
        }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let t = Self.trimSpaces(line)
            if t.isEmpty { i += 1; continue }
            if t.hasPrefix("```") {
                var codeLines = 0
                i += 1
                while i < lines.count {
                    if Self.trimSpaces(lines[i]).hasPrefix("```") { i += 1; break }
                    codeLines += 1; i += 1
                }
                block(32 + CGFloat(max(codeLines, 1)) * 18 + 24, top: 6, bottom: 4)
                continue
            }
            if t.hasPrefix("|") {
                var rows: [Substring] = []
                while i < lines.count, Self.trimSpaces(lines[i]).hasPrefix("|") {
                    if !Self.isTableSeparator(lines[i]) { rows.append(lines[i]) }
                    i += 1
                }
                block(tableHeight(rows), top: base * 0.6, bottom: base * 0.6)
                continue
            }
            if t == "---" || t == "***" || t == "___" { block(16, top: 0, bottom: 0); i += 1; continue }
            if t == "$$" {
                i += 1
                while i < lines.count, Self.trimSpaces(lines[i]) != "$$" { i += 1 }
                i += 1
                block(80, top: 0, bottom: 12)
                continue
            }
            if t.hasPrefix("![") && t.contains("](") {
                block(imageHeight(String(t)), top: 0, bottom: 12); i += 1; continue
            }
            if let (level, text) = Self.heading(t) {
                let scale: CGFloat = [1: 1.5, 2: 1.3, 3: 1.15, 5: 0.875, 6: 0.85][level] ?? 1
                block(linesHeight(text, fontSize: base * scale, width: textWidth), top: base, bottom: base)
                i += 1
                continue
            }
            if Self.listItem(line) != nil {
                var h: CGFloat = 0
                var firstItem = true
                while i < lines.count {
                    if let item = Self.listItem(lines[i]) {
                        let depth = CGFloat(item.indent / 2 + 1)
                        if !firstItem { h += base * 0.25 }
                        h += linesHeight(item.text, fontSize: base, width: textWidth - 24 * depth)
                        firstItem = false
                    } else if lines[i].hasPrefix("  "), !Self.trimSpaces(lines[i]).isEmpty {
                        h += lineSpacing + linesHeight(Self.trimSpaces(lines[i]), fontSize: base, width: textWidth - 24)
                    } else {
                        break
                    }
                    i += 1
                }
                block(h, top: base * 0.25, bottom: 16)
                continue
            }
            var h: CGFloat = 0
            var firstLine = true
            while i < lines.count, !Self.isSpecial(lines[i]) {
                var q = Self.trimSpaces(lines[i])
                var depth: CGFloat = 0
                while q.first == ">" { depth += 1; q = Self.trimSpaces(q.dropFirst()) }
                let th = linesHeight(q, fontSize: base, width: textWidth - 13 * depth)
                h += firstLine ? th : lineSpacing + th
                firstLine = false
                i += 1
            }
            if firstLine { i += 1; continue }
            block(h, top: 0, bottom: 12)
        }
        return total + 12
    }

    /// `| --- | :---: |` — the header/body separator row.
    static func isTableSeparator(_ line: Substring) -> Bool {
        var t = Substring(line.trimmingCharacters(in: .whitespaces))
        while t.first == "|" { t = t.dropFirst() }
        t = Substring(t.trimmingCharacters(in: .whitespaces))
        if t.first == ":" { t = t.dropFirst() }
        return t.prefix { $0 == "-" }.count >= 2
    }

    private func tableHeight(_ rows: [Substring]) -> CGFloat {
        let cells: [[String]] = rows.map { row in
            var r = Substring(row.trimmingCharacters(in: .whitespaces))
            while r.first == "|" { r = r.dropFirst() }
            while r.last == "|" { r = r.dropLast() }
            return r.split(separator: "|", omittingEmptySubsequences: false).map {
                Self.stripInlineMarkers($0).trimmingCharacters(in: .whitespaces)
            }
        }
        guard let columnCount = cells.map(\.count).max(), columnCount > 0 else { return 36 }
        var natural = [CGFloat](repeating: 0, count: columnCount)
        var unbreakable = [CGFloat](repeating: 0, count: columnCount)
        for row in cells {
            for (j, cell) in row.enumerated() {
                natural[j] = max(natural[j], Self.displayWidth(cell, fontSize: baseFontSize).width + 16)
                for word in Self.unbreakableRuns(cell) {
                    unbreakable[j] = max(unbreakable[j], Self.displayWidth(word, fontSize: baseFontSize).width + 20)
                }
            }
        }
        let plan = TableColumnPlanner.plan(
            columns: natural.indices.map { TableColumnPlanner.Column(natural: natural[$0], minUnbreakable: unbreakable[$0]) },
            availableWidth: textWidth)
        var h: CGFloat = 0
        for row in cells {
            var rowH: CGFloat = 36
            for (j, cell) in row.enumerated() where j < plan.widths.count {
                let (w, wide) = Self.displayWidth(cell, fontSize: baseFontSize)
                let n = max(1, (w / max(plan.widths[j] - 16, 20)).rounded(.up))
                rowH = max(rowH, n * (wide ? wideLineHeight : latinLineHeight) + 16)
            }
            h += rowH
        }
        return h
    }

    /// Runs a table cell cannot break inside (Latin words, paths, numbers).
    static func unbreakableRuns(_ s: String) -> [String] {
        var runs: [String] = []
        var current = ""
        for scalar in s.unicodeScalars {
            let v = scalar.value
            let inRun = (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || (0x30...0x39).contains(v)
                || "_./:-=@$".unicodeScalars.contains(scalar)
            if inRun { current.unicodeScalars.append(scalar) } else if !current.isEmpty { runs.append(current); current = "" }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }
}
// END MarkdownHeightEstimate

// BEGIN StreamGrowthPin
/// [T-new-session-first-block-jump] How far a pinned list scrolls when a
/// streaming row grows by `delta`: enough to keep the content's bottom on the
/// pin line (the composer top, `pinLine` in content coordinates), never more
/// than the growth. Content that still ends above the line does not scroll;
/// content crossing it scrolls by the overshoot; content already at or past
/// it scrolls by the whole growth, as before.
enum StreamGrowthPin {
    static func offsetAdjustment(delta: CGFloat, contentBottomAfter: CGFloat, pinLine: CGFloat) -> CGFloat {
        guard delta > 0 else { return 0 }
        return min(delta, max(0, contentBottomAfter - pinLine))
    }
}
// END StreamGrowthPin

// BEGIN LayoutAttributesAudit
/// [INV-261109-03] Checks that every element of a buffer of object
/// references still points at an object of the expected class, reading the
/// raw words only (no retain, no message send), so a freed and reused element
/// is found without touching it as an object.
enum LayoutAttributesAudit {
    struct Bad: Equatable {
        let index: Int
        let address: UInt
        let isa: UInt
    }
    struct Result {
        /// The first few foreign elements (at most `limit`).
        let bad: [Bad]
        let badCount: Int
        let checked: Int
    }

    /// The class bits of an isa word: bits 3...35 on arm64 and on arm64e
    /// (non-pointer isa; a raw class pointer has the same bits), for classes
    /// below 64 GB, where the shared cache and the app image are.
    static let classMask: UInt = 0x0000_000f_ffff_fff8

    /// `elements` is the start of `count` object references.
    static func scan(elements: UnsafeRawPointer, count: Int, expectedClass: UInt, limit: Int = 3) -> Result {
        var bad: [Bad] = []
        var badCount = 0
        for i in 0..<count {
            let address = elements.load(fromByteOffset: i * MemoryLayout<UInt>.stride, as: UInt.self)
            let isa = UnsafeRawPointer(bitPattern: address)?.load(as: UInt.self) ?? 0
            if isa & classMask == expectedClass & classMask { continue }
            badCount += 1
            if bad.count < limit { bad.append(Bad(index: i, address: address, isa: isa)) }
        }
        return Result(bad: bad, badCount: badCount, checked: count)
    }

    /// `count` 8-byte words from `address`, in hex, read with
    /// vm_read_overwrite so an unmapped address gives "unreadable" instead of
    /// a fault.
    static func words(at address: UInt, count: Int = 8) -> String {
        var buffer = [UInt64](repeating: 0, count: count)
        var got: vm_size_t = 0
        let size = vm_size_t(count * MemoryLayout<UInt64>.stride)
        let kr = buffer.withUnsafeMutableBytes { raw in
            vm_read_overwrite(mach_task_self_, vm_address_t(address), size,
                              vm_address_t(UInt(bitPattern: raw.baseAddress)), &got)
        }
        guard kr == KERN_SUCCESS, got == size else { return "unreadable" }
        return buffer.map { String(format: "%016llx", $0) }.joined(separator: " ")
    }
}
// END LayoutAttributesAudit
