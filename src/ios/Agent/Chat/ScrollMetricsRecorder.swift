import Foundation
import QuartzCore

// MARK: - [T-ios-scroll-metrics-ring] In-memory scroll diagnostics ring buffer

#if DEBUG
/// Records every layout-relevant event during scrolling into a fixed-size
/// in-memory ring — no log I/O, no thresholds, negligible overhead — so the
/// COMPLETE change history of a scroll session can be pulled at once through
/// the debug server (`debug.scrollMetrics`). Event kinds:
///   scroll  — per-frame contentOffset/contentSize sample (a=offset, b=csHeight)
///   measure — every SelfSizingCell self-size (a=est, b=fit)
///   inv     — every invalidationContext height correction (a=old, b=new)
///   flush   — each deferred height applied at settle (a=old, b=new)
///   settle  — settle anchor shift (a=screenDelta)
///   prepare — full layout re-flow (a=itemCount, b=totalHeight)
/// DEBUG-only (the whole class and every call site are compiled out in
/// Release) and OFF by default — recording starts only after an explicit
/// `debug.scrollMetrics {enabled:true}` through the debug server.
final class ScrollMetricsRecorder {
    static let shared = ScrollMetricsRecorder()

    /// Master switch — false until enabled through the debug server.
    /// Plain Bool read on the hot path (no lock): worst case a race skips or
    /// records one extra event, which is fine for diagnostics.
    private(set) var isEnabled = false

    func setEnabled(_ on: Bool) {
        lock.lock()
        isEnabled = on
        if !on { head = 0; count = 0 }
        lock.unlock()
    }

    struct Event {
        let t: Double        // CACurrentMediaTime
        let kind: String
        let idx: Int
        let a: Double
        let b: Double
        let key: String      // content key prefix ("b:", "w:", "f:", "h:") or ""
        let src: String      // estimate source (pre/est/cache/def) or phase tag
        let pos: String      // above/inside/below viewport, or scroll phase
        let offset: Double   // contentOffset.y at event time
        let note: String
        let tag: String      // stable content-hash cell identity — survives
                             // message-object regeneration (history paging), so
                             // one cell's height trajectory can be followed
                             // across seed → measure → inv → flush events
    }

    private var buf: [Event?]
    private var head = 0          // next write slot
    private var count = 0
    private let capacity = 20000
    private let lock = NSLock()

    private init() {
        buf = Array(repeating: nil, count: capacity)
    }

    func record(kind: String, idx: Int = -1, a: Double = 0, b: Double = 0,
                key: String = "", src: String = "", pos: String = "",
                offset: Double = 0, note: String = "", tag: String = "") {
        guard isEnabled else { return }
        let e = Event(t: CACurrentMediaTime(), kind: kind, idx: idx, a: a, b: b,
                      key: key, src: src, pos: pos, offset: offset, note: note, tag: tag)
        lock.lock()
        buf[head] = e
        head = (head + 1) % capacity
        if count < capacity { count += 1 }
        lock.unlock()
    }

    /// Snapshot events in chronological order; optionally clear the ring.
    func snapshot(clear: Bool) -> [[String: Any]] {
        lock.lock()
        var events: [Event] = []
        events.reserveCapacity(count)
        let start = (head - count + capacity) % capacity
        for i in 0..<count {
            if let e = buf[(start + i) % capacity] { events.append(e) }
        }
        if clear {
            buf = Array(repeating: nil, count: capacity)
            head = 0
            count = 0
        }
        lock.unlock()
        return events.map { e in
            [
                "t": (e.t * 1000).rounded() / 1000,
                "kind": e.kind, "idx": e.idx,
                "a": (e.a * 10).rounded() / 10, "b": (e.b * 10).rounded() / 10,
                "key": e.key, "src": e.src, "pos": e.pos,
                "offset": (e.offset * 10).rounded() / 10, "note": e.note,
                "tag": e.tag,
            ]
        }
    }
}
#endif
