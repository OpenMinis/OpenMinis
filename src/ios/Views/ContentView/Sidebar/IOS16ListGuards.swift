import SwiftUI
import Darwin

// [FIX-261107-10] iOS 16 only (INV-261107-07, crash B): on iOS 16 a SwiftUI
// PropertyList (the linked list behind Transaction / EnvironmentValues) grows
// to thousands of nodes and its release recurses once per node until the
// 1 MB main stack runs out - seen 4.8 s after launch, while deleting, going to
// the background and opening a chat. Thousands of nodes need a feedback loop:
// a callback inside an update writes observable state, which starts another
// update inside the current transaction. The sidebar's per-frame geometry
// writes are the strongest candidates, so on iOS 16:
//   - a folder header's position goes into a reference box that publishes
//     nothing (it is only read when a folder is tapped);
//   - the list's top / bottom edge is written on the next main-loop turn,
//     only on a change of 1 pt or more, with no animation;
//   - an iOS 16-only transaction probe on the sidebar List puts the size of
//     the transactions flowing through it, and which write ran last, into the
//     crash breadcrumbs and the crash context, so the next report names the
//     path whether or not these changes are enough.
// iOS 17+ goes through none of this.

// BEGIN IOS16ListGuardsCore (IOS16ListGuardsTests compiles this block)
/// Per-frame folder header positions that only a tap reads. A reference held
/// in @State: mutating the dictionary publishes nothing, so a write from a
/// geometry callback starts no update.
final class FolderGeometryBox {
    var headerTopY: [String: CGFloat] = [:]
}

enum IOS16GeometryPolicy {
    /// Smallest change of the list's edges worth an update on iOS 16.
    static let minDelta: CGFloat = 1

    static func shouldWrite(old: CGFloat, new: CGFloat) -> Bool {
        guard new.isFinite else { return false }
        guard old.isFinite else { return true }
        return abs(new - old) >= minDelta
    }
}

/// The mini-bar's trigger: an expanded folder's header counts as scrolled
/// out once its bottom edge is above the list's visible top edge.
enum FolderHeaderVisibility {
    static func isHidden(headerMaxY: CGFloat, thresholdY: CGFloat) -> Bool {
        headerMaxY < thresholdY
    }
}

/// [T-ios-folder-accordion-scroll-anchor] Whether an expanding folder needs
/// a scroll to bring its header back on screen. No reading yet (header never
/// rendered) or no valid viewport -> scroll, as before; otherwise only when
/// the header left the viewport, with 8 pt of slack at either edge.
enum FolderAccordionScroll {
    static let slack: CGFloat = 8

    static func needsCorrection(headerY: CGFloat?, topEdge: CGFloat, bottomEdge: CGFloat) -> Bool {
        guard let headerY, bottomEdge > topEdge else { return true }
        return headerY < topEdge + slack || headerY > bottomEdge - slack
    }
}

/// The write that ran last before a transaction was sampled. Its raw value
/// is the `txn_site` gauge in the crash context.
enum TxnSite: Int64 {
    case none = 0
    case headerTopY = 1       // folder header position (box write)
    case miniBarGeometry = 2  // list top / bottom edge
    case deleteRows = 3       // sessions removed from the list
    case headerProbe = 4      // mini-bar trigger (FIX-261107-07 path)
    case composerHeight = 5   // composer visible height (animated)
    case scenePhase = 6       // held wide layout on background / active
    case unreadFlash = 7      // Unread row highlight fade
    case folderPages = 8      // [INV-261110-02] pages stored when the selection moves
    case selection = 9        // [INV-261110-02] the selected chat changed

    var name: String {
        switch self {
        case .none: return "none"
        case .headerTopY: return "headerTopY"
        case .miniBarGeometry: return "miniBarGeometry"
        case .deleteRows: return "deleteRows"
        case .headerProbe: return "headerProbe"
        case .composerHeight: return "composerHeight"
        case .scenePhase: return "scenePhase"
        case .unreadFlash: return "unreadFlash"
        case .folderPages: return "folderPages"
        case .selection: return "selection"
        }
    }

    /// [INV-261110-02] For the crash-info thread name (63 bytes in all).
    var short: String {
        switch self {
        case .none: return "-"
        case .headerTopY: return "hdr"
        case .miniBarGeometry: return "mini"
        case .deleteRows: return "del"
        case .headerProbe: return "probe"
        case .composerHeight: return "comp"
        case .scenePhase: return "scene"
        case .unreadFlash: return "unread"
        case .folderPages: return "pages"
        case .selection: return "sel"
        }
    }
}

/// [INV-261110-02] The txn field of the crash-info line: longest transaction
/// (thousands of characters), most transactions in one turn, last site.
/// "24k/310/del" - at most 16 characters.
enum TxnCrashInfo {
    static func field(maxLength: Int, maxTurn: Int, site: TxnSite) -> String {
        "\(min(maxLength / 1000, 999))k/\(min(maxTurn, 9_999))/\(site.short)"
    }
}

/// Throttle and thresholds of the transaction probe. A breadcrumb is written
/// the first time a value reaches its threshold and then at every doubling,
/// so a value that keeps growing is recorded a handful of times, not per frame.
struct TxnSampler {
    static let minIntervalMs: Int64 = 500
    static let lengthCrumbAt = 20_000
    static let turnCrumbAt = 200

    private(set) var lastSampleMs: Int64 = Int64.min / 2
    private(set) var maxLength = 0
    private(set) var maxTurn = 0
    private(set) var nextLengthCrumb = TxnSampler.lengthCrumbAt
    private(set) var nextTurnCrumb = TxnSampler.turnCrumbAt

    /// At most one description every `minIntervalMs`.
    mutating func shouldSample(nowMs: Int64) -> Bool {
        guard nowMs - lastSampleMs >= Self.minIntervalMs else { return false }
        lastSampleMs = nowMs
        return true
    }

    /// A sampled transaction's description length; true = write a breadcrumb.
    mutating func noteLength(_ length: Int) -> Bool {
        maxLength = max(maxLength, length)
        guard length >= nextLengthCrumb else { return false }
        while nextLengthCrumb <= length { nextLengthCrumb *= 2 }
        return true
    }

    /// Transactions seen in one main-loop turn; true = write a breadcrumb.
    mutating func noteTurn(_ count: Int) -> Bool {
        maxTurn = max(maxTurn, count)
        guard count >= nextTurnCrumb else { return false }
        while nextTurnCrumb <= count { nextTurnCrumb *= 2 }
        return true
    }
}
// END IOS16ListGuardsCore

/// Runtime side of the probe. Main thread only (SwiftUI runs `.transaction`
/// there); nothing here changes a transaction or any state.
enum IOS16TxnProbe {
    private static let logger = AppLogger(category: "IOS16Txn")
    nonisolated(unsafe) private static var sampler = TxnSampler()
    nonisolated(unsafe) private static var turnCount = 0
    nonisolated(unsafe) private static var turnFlushQueued = false
    nonisolated(unsafe) private static var site: TxnSite = .none

    /// Names the write that is about to run. iOS 16 only: a store and an
    /// atomic gauge, cheap enough for a per-frame callback.
    static func tag(_ s: TxnSite) {
        if #available(iOS 17, *) { return }
        site = s
        minis_diag_gauge_set(.txnSite, s.rawValue)
    }

    /// Called from the sidebar List's `.transaction` (iOS 16 only).
    static func observe(_ t: Transaction) {
        guard Thread.isMainThread else { return }
        turnCount += 1
        if !turnFlushQueued {
            turnFlushQueued = true
            DispatchQueue.main.async { flushTurn() }
        }
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        // Describing walks the transaction's list: never with little stack
        // left, never more than twice a second.
        guard sampler.shouldSample(nowMs: now), stackRoomBytes() > 256 * 1024 else { return }
        let length = String(describing: t).utf8.count
        minis_diag_gauge_set(.txnLen, Int64(length))
        let crumb = sampler.noteLength(length)
        minis_diag_gauge_set(.txnLenMax, Int64(sampler.maxLength))
        publishCrashInfo()
        guard crumb else { return }
        let detail = "len=\(length) site=\(site.name) anim=\(t.animation == nil ? 0 : 1)"
        CrashBreadcrumbs.record("txn.long", detail: detail)
        logger.warning("[IOS16Txn] long transaction \(detail)")
    }

    private static func flushTurn() {
        let n = turnCount
        turnCount = 0
        turnFlushQueued = false
        let crumb = sampler.noteTurn(n)
        minis_diag_gauge_set(.txnTurnMax, Int64(sampler.maxTurn))
        publishCrashInfo()
        guard crumb else { return }
        let detail = "n=\(n) site=\(site.name)"
        CrashBreadcrumbs.record("txn.turn", detail: detail)
        logger.warning("[IOS16Txn] transactions in one turn \(detail)")
    }

    nonisolated(unsafe) private static var lastCrashInfo = ""

    /// [INV-261110-02] H2: the probe's maxima and last site into the
    /// crash-info thread name - only when the line changes.
    private static func publishCrashInfo() {
        let line = TxnCrashInfo.field(maxLength: sampler.maxLength, maxTurn: sampler.maxTurn, site: site)
        guard line != lastCrashInfo else { return }
        lastCrashInfo = line
        minis_crash_info_set_field("txn", line)
    }

    /// Bytes left between the current frame and the bottom of this thread's stack.
    private static func stackRoomBytes() -> Int {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let size = UInt(pthread_get_stacksize_np(thread))
        var marker: UInt8 = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        guard top > size, here > top - size else { return 0 }
        return Int(here - (top - size))
    }
}

/// The probe on the sidebar List: `.transaction` on iOS 16, nothing on 17+.
struct IOS16TransactionProbeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17, *) {
            content
        } else {
            content
                .transaction {
                    IOS16TxnProbe.observe($0)
                    PlistProbe.observe(site: .sidebar, transaction: $0)   // [INV-261110-02]
                }
                .transformEnvironment(\.self) { PlistProbe.observe(site: .sidebar, environment: $0) }
        }
    }
}

// BEGIN PlistReader (IOS16ListGuardsTests compiles this block)
/// [INV-261110-02] Reads the SwiftUI PropertyList behind a Transaction or
/// EnvironmentValues through Mirror only - no private offsets. Every node
/// stores the length of the list it heads (`length`, INV-261110-03 read it
/// from the 16.6.1 disassembly: keyType, before, after, length, keyFilter,
/// id), so the head alone gives the whole chain's length. The field is
/// `plist` on iOS 16 and `_plist` on newer systems: both are tried.
enum PlistReader {
    /// The list's head node, or nil for an empty list / an unknown layout.
    static func head(_ value: Any) -> AnyObject? {
        for c in Mirror(reflecting: value).children where c.label == "plist" || c.label == "_plist" {
            for e in Mirror(reflecting: c.value).children where e.label == "elements" {
                return Mirror(reflecting: e.value).children.first.map { $0.value as AnyObject }
            }
        }
        return nil
    }

    static func field(_ object: Any, _ name: String) -> Any? {
        var mirror: Mirror? = Mirror(reflecting: object)
        while let m = mirror {
            for c in m.children where c.label == name { return c.value }
            mirror = m.superclassMirror
        }
        return nil
    }

    /// Nodes in the list: 0 when empty, -1 when the layout is not the expected one.
    static func length(_ value: Any) -> Int {
        guard let h = head(value) else { return Mirror(reflecting: value).children.contains { $0.label == "plist" || $0.label == "_plist" } ? 0 : -1 }
        let v = field(h, "length")
        if let i = v as? Int { return i }
        if let u = v as? UInt32 { return Int(u) }
        if let u = v as? UInt { return Int(u) }
        return -1
    }

    /// Key type names of the first `limit` nodes from the head.
    static func topKeys(_ value: Any, limit: Int = 6) -> [String] {
        var out: [String] = []
        var node: Any? = head(value)
        while let n = node, out.count < limit {
            out.append(field(n, "keyType").map { shortName(String(describing: $0)) } ?? "?")
            let after = Mirror(reflecting: field(n, "after") as Any)
            node = after.children.first?.value
            if after.displayStyle == .optional, after.children.isEmpty { node = nil }
        }
        return out
    }

    /// "SwiftUI.(unknown context at $1a2b).AnimationKey" -> "AnimationKey";
    /// at most 14 characters for the crash-info line.
    static func shortName(_ full: String) -> String {
        let base = full.split(separator: "<").first.map(String.init) ?? full
        let last = base.split(separator: ".").last.map(String.init) ?? base
        return String(last.prefix(14))
    }
}
// END PlistReader

/// [INV-261110-02] Where a PlistProbe reading was taken.
enum PlistSite: String, CaseIterable {
    case root, sidebar, chat
}

/// [INV-261110-02] Runtime side of the PropertyList probe, iOS 16 only,
/// main thread only. Per site at most one reading every 500 ms and only with
/// more than 256 KB of stack left (Mirror allocates). Keeps the longest
/// environment / transaction chain per site, writes a breadcrumb when the
/// longest reaches 100 nodes and at every doubling, and puts the longest
/// reading into the crash-info thread name (pl=<site>:e<env>t<txn>,
/// top=<key type at its head>).
enum PlistProbe {
    struct Reading: Equatable {
        var env = 0
        var txn = 0
        var envTop: [String] = []
        var txnTop: [String] = []
    }

    static let crumbAt = 100
    nonisolated(unsafe) private(set) static var maxima: [PlistSite: Reading] = [:]
    nonisolated(unsafe) private static var lastSampleMs: [PlistSite: Int64] = [:]
    nonisolated(unsafe) private static var nextCrumb = crumbAt
    nonisolated(unsafe) private static var longest = 0

    static func observe(site: PlistSite, transaction: Transaction? = nil, environment: EnvironmentValues? = nil) {
        if #available(iOS 17, *) { return }
        guard Thread.isMainThread else { return }
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        guard now - (lastSampleMs[site] ?? Int64.min / 2) >= 500, stackRoomBytes() > 256 * 1024 else { return }
        lastSampleMs[site] = now
        var r = maxima[site] ?? Reading()
        if let t = transaction {
            let n = PlistReader.length(t)
            if n > r.txn { r.txn = n; r.txnTop = PlistReader.topKeys(t) }
        }
        if let e = environment {
            let n = PlistReader.length(e)
            if n > r.env { r.env = n; r.envTop = PlistReader.topKeys(e) }
        }
        guard r != maxima[site] else { return }
        maxima[site] = r
        let top = max(r.env, r.txn)
        guard top > longest else { return }
        longest = top
        let head = (r.env >= r.txn ? r.envTop : r.txnTop).first ?? "-"
        minis_crash_info_set_field("plist", "\(site.rawValue):e\(r.env)t\(r.txn)")
        minis_crash_info_set_field("top", head)
        guard top >= nextCrumb else { return }
        while nextCrumb <= top { nextCrumb *= 2 }
        let detail = "site=\(site.rawValue) env=\(r.env) txn=\(r.txn) top=\((r.env >= r.txn ? r.envTop : r.txnTop).prefix(4).joined(separator: ","))"
        CrashBreadcrumbs.record("plist.long", detail: detail)
        AppLogger(category: "PlistProbe").warning("[PlistProbe] long chain \(detail)")
    }

    /// [INV-261110-02] Synthetic repro: one stored Transaction whose
    /// animation is set `n` times, alternating, then released on the calling
    /// thread. On iOS 16 each set is expected to add a node (macOS 27 does
    /// not); about 8000 nodes overflow a 1 MB main stack in the same 5-frame
    /// release loop as the field crash. Returns the chain's length before the
    /// release (if the release survives).
    @discardableResult
    static func syntheticRelease(n: Int) -> Int {
        var t: Transaction? = Transaction()
        for i in 0..<n { t?.animation = i % 2 == 0 ? .linear(duration: 0.1) : nil }
        let length = t.map { PlistReader.length($0) } ?? 0
        CrashBreadcrumbs.record("plist.synthetic", detail: "n=\(n) length=\(length)")
        t = nil
        return length
    }

    private static func stackRoomBytes() -> Int {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let size = UInt(pthread_get_stacksize_np(thread))
        var marker: UInt8 = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        guard top > size, here > top - size else { return 0 }
        return Int(here - (top - size))
    }
}

/// [INV-261110-02] The PropertyList probe at one site: on iOS 16 reads the
/// environment and the transaction as they arrive; nothing on iOS 17+.
struct PlistProbeModifier: ViewModifier {
    let site: PlistSite
    func body(content: Content) -> some View {
        if #available(iOS 17, *) {
            content
        } else {
            content
                .transaction { PlistProbe.observe(site: site, transaction: $0) }
                .transformEnvironment(\.self) { PlistProbe.observe(site: site, environment: $0) }
        }
    }
}

/// [INV-261110-02] Settings > Logs > Crash Diagnostics: the PropertyList
/// probe's readings and the synthetic release test, readable on screen in
/// a Release build (no debug server there) - for crash testing on iOS 16.
struct PlistProbeDiagnosticsSection: View {
    @State private var readings: [(PlistSite, PlistProbe.Reading)] = []
    @State private var pendingN: Int?
    @State private var lastResult: String?

    private var stackKB: Int { pthread_get_stacksize_np(pthread_self()) / 1024 }

    var body: some View {
        Section {
            LabeledContent("Main Thread Stack") { Text(verbatim: "\(stackKB) KB") }
            if #available(iOS 17, *) {
                Text("The probe runs on iOS 16 only.").foregroundStyle(.secondary)
            } else {
                ForEach(readings, id: \.0) { site, r in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "\(site.rawValue): env \(r.env) · txn \(r.txn)").font(.body.monospacedDigit())
                        Text(verbatim: "e: \(r.envTop.joined(separator: ", "))  t: \(r.txnTop.joined(separator: ", "))")
                            .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Button("Refresh") { load() }
            }
            ForEach([100, 9_000, 100_000], id: \.self) { n in
                Button("Release a \(n)-Node Chain") { pendingN = n }
            }
            if let lastResult { Text(verbatim: lastResult).font(.caption.monospaced()).foregroundStyle(.secondary) }
        } header: {
            Text("PropertyList Probe")
        } footer: {
            Text("For crash testing on iOS 16. The longest environment (env) and transaction (txn) chains seen at each place in this run, with the key types at their heads.")
        }
        .onAppear { load() }
        .alert("Minis May Crash", isPresented: Binding(get: { pendingN != nil }, set: { if !$0 { pendingN = nil } })) {
            Button("Run", role: .destructive) {
                guard let n = pendingN else { return }
                pendingN = nil
                let length = PlistProbe.syntheticRelease(n: n)
                lastResult = "n=\(n) length=\(length) released"
            }
            Button("Cancel", role: .cancel) { pendingN = nil }
        } message: {
            Text("This builds one PropertyList chain on the main thread and releases it. On iOS 16 a long chain is expected to crash Minis.")
        }
    }

    private func load() {
        readings = PlistSite.allCases.compactMap { site in PlistProbe.maxima[site].map { (site, $0) } }
    }
}
