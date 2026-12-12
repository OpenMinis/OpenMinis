//
//  WebViewPlacement.swift
//  Minis - chat page (AIChatView)
//
//  [FEAT-261108-05] The one owner that decides which container a WKWebView
//  sits in, and the only place that moves it.
//
//  Containers:
//   - the hidden anchor: a 1x1, clipped, alpha 0.01 host under the composer's
//     "+" and "/" buttons (one per mounted chat), or, when that chat's
//     composer is not on screen, one 1x1 host in the key window;
//   - a visible slot: the agent browser sheet / its full-screen cover, the
//     link and HTML previews (ReusableWebView), and floating windows
//     (FloatingWebContainer, FEAT-261108-03).
//
//  Why: WebKit treats a WKWebView with no window as a background page
//  (PageClientImpl::isViewInWindow() is `[webView window] != nil`) and may
//  throttle or suspend it even while the app is in the foreground - the
//  "navigate hangs until the 300 s dead timeout / browser tab unresponsive"
//  reports. Every live agent browser tab is therefore kept in a window: in
//  the anchor while no visible UI shows it, in the visible UI while one does,
//  and straight back on the anchor the moment it leaves that UI.
//
//  The anchor only clips: the web view keeps its own frame (the tab's real
//  viewport, e.g. 390x844 or 1024x768), so layout, screenshots and media
//  queries are unchanged. It cannot keep a page foreground while the APP is
//  in the background - WebKit's isActiveViewVisible also requires the app
//  to be active - it only stops off-window tabs from being treated as
//  background pages while the app is in front.
//
//  Background chats: their composer is not mounted (the chat page is gone),
//  so their tabs go to the global host in the key window instead of staying
//  with a composer view that has no window. The composer host is preferred
//  whenever that chat is on screen, so each chat's tabs hang under its own
//  composer; the global host is the guarantee that window != nil holds for
//  every other chat.
//
//  Link / HTML previews and floating windows go through the same owner but
//  are never anchored: off screen they behave as before (FloatingWebContent
//  suspends its media and WebKit throttles the page), so the floating-window
//  design is unchanged; only the moves are now made here.
//

import Combine
import SwiftUI
import UIKit
import WebKit

private let logger = AppLogger(category: "WebAnchor")

// BEGIN WebViewPlacementPlan
/// Kind of visible container a web view can be shown in.
enum WebViewSlotKind: Equatable {
    /// The agent browser sheet / full-screen cover, link and HTML previews.
    case sheet
    /// A floating window (FEAT-261108-03).
    case floating
}

/// Where a web view should sit.
enum WebViewContainer: Hashable {
    /// No container (out of every window): previews nobody shows, closed tabs,
    /// and agent tabs while the switch is off.
    case none
    /// The hidden anchor under a mounted chat composer, by chat key.
    case composerAnchor(String)
    /// The hidden anchor in the key window (no composer of that chat mounted).
    case globalAnchor
    /// A visible container (sheet, full screen, preview, floating window), by slot id.
    case slot(Int)

    var isAnchor: Bool {
        switch self {
        case .composerAnchor, .globalAnchor: return true
        default: return false
        }
    }
}

/// The pure placement state machine: who wants each web view, and where it
/// goes. No UIKit; `WebViewPlacement` applies the result.
struct WebViewPlacementPlan {
    struct Claim: Equatable {
        let slot: Int
        let kind: WebViewSlotKind
        var inWindow: Bool
        let seq: Int
    }

    struct Entry: Equatable {
        /// Owning chat key for an agent browser tab; nil for a preview's web view.
        var chat: String?
        /// The tab still exists in its pool.
        var alive: Bool = true
        /// Visible containers that asked for it, oldest first.
        var claims: [Claim] = []
    }

    private(set) var entries: [String: Entry] = [:]
    /// Chats whose composer anchor is mounted in a window.
    private(set) var composers: Set<String> = []
    /// Chats deleted while their pool lived on: never anchored again.
    private(set) var deletedChats: Set<String> = []
    private var nextSeq = 0

    /// An agent browser tab exists (created, or found on a pool sync).
    mutating func registerTab(_ web: String, chat: String) {
        var e = entries[web] ?? Entry()
        e.chat = chat
        e.alive = true
        entries[web] = e
    }

    /// The tab was closed, evicted, rebuilt, swapped for a new web view, or
    /// its pool went away. It stays where a visible UI still shows it, and is
    /// forgotten once nothing does.
    mutating func tabGone(_ web: String) {
        guard var e = entries[web] else { return }
        e.alive = false
        if e.claims.isEmpty { entries.removeValue(forKey: web) } else { entries[web] = e }
    }

    /// Forget a web view outright (its object is gone).
    mutating func forget(_ web: String) {
        entries.removeValue(forKey: web)
    }

    mutating func chatDeleted(_ chat: String) {
        deletedChats.insert(chat)
        composers.remove(chat)
    }

    mutating func composerMounted(_ chat: String) { composers.insert(chat) }
    mutating func composerUnmounted(_ chat: String) { composers.remove(chat) }

    /// A visible container asks for the web view. Asking again from the same
    /// slot keeps its place in the order (a SwiftUI update must not steal the
    /// page back from a newer container).
    mutating func claim(_ web: String, slot: Int, kind: WebViewSlotKind, inWindow: Bool) {
        var e = entries[web] ?? Entry(chat: nil)
        if let i = e.claims.firstIndex(where: { $0.slot == slot }) {
            e.claims[i].inWindow = inWindow
        } else {
            nextSeq += 1
            e.claims.append(Claim(slot: slot, kind: kind, inWindow: inWindow, seq: nextSeq))
        }
        entries[web] = e
    }

    /// A visible container entered or left a window.
    mutating func slotWindowChanged(_ slot: Int, inWindow: Bool) {
        for (k, var e) in entries {
            guard let i = e.claims.firstIndex(where: { $0.slot == slot }) else { continue }
            e.claims[i].inWindow = inWindow
            entries[k] = e
        }
    }

    /// A visible container went away (dismantled / closed).
    mutating func releaseSlot(_ slot: Int) {
        for (k, var e) in entries {
            guard e.claims.contains(where: { $0.slot == slot }) else { continue }
            e.claims.removeAll { $0.slot == slot }
            if e.claims.isEmpty && (e.chat == nil || !e.alive) {
                entries.removeValue(forKey: k)
            } else {
                entries[k] = e
            }
        }
    }

    /// Whether this web view is an agent tab the anchor should hold.
    func wantsAnchor(_ web: String) -> Bool {
        guard let e = entries[web], e.alive, let chat = e.chat else { return false }
        return !deletedChats.contains(chat)
    }

    /// Where the web view goes now:
    ///  1. the newest visible container that is in a window;
    ///  2. else, for a live agent tab with the switch on, the anchor (its
    ///     chat's composer when mounted, else the key window's host);
    ///  3. else the newest visible container even off window (what the UI
    ///     did before this owner existed: the page stays with its UI);
    ///  4. else nowhere.
    func target(_ web: String) -> WebViewContainer {
        guard let e = entries[web] else { return .none }
        if let shown = e.claims.filter(\.inWindow).max(by: { $0.seq < $1.seq }) {
            return .slot(shown.slot)
        }
        if wantsAnchor(web), let chat = e.chat {
            return composers.contains(chat) ? .composerAnchor(chat) : .globalAnchor
        }
        if let last = e.claims.max(by: { $0.seq < $1.seq }) {
            return .slot(last.slot)
        }
        return .none
    }

    /// The invariant the anchor exists for: a live agent tab always targets
    /// a container that is in a window.
    func isInWindowTarget(_ web: String) -> Bool {
        switch target(web) {
        case .none: return false
        case .composerAnchor, .globalAnchor: return true
        case .slot(let s): return entries[web]?.claims.contains { $0.slot == s && $0.inWindow } ?? false
        }
    }
}

/// [FIX-261108-06] An agent tab nobody is looking at behaves like a headless
/// browser: its media is suspended (no sound, no video, no Picture in
/// Picture, no full-window player) everywhere except a visible container the
/// user opened (agent browser sheet / its full screen / a floating window).
/// Previews the user opened are never touched. The owner keeps one Bool per
/// web view and only calls on a change, so every suspend has its resume; a
/// web view the owner forgets ends resumed.
enum HeadlessMediaRule {
    static func shouldSuspend(isAgentTab: Bool, target: WebViewContainer, forgotten: Bool) -> Bool {
        guard isAgentTab, !forgotten else { return false }
        if case .slot = target { return false }
        return true
    }

    /// The new state to apply, or nil when nothing changes.
    static func transition(current: Bool, desired: Bool) -> Bool? {
        current == desired ? nil : desired
    }
}

/// [FIX-261109-08] One log line per (kind, origin, decision) per window, so a
/// page that asks in a loop (watchPosition retries) cannot flood the log. The
/// next line after a quiet window says how many were left out.
struct PermissionLogThrottle {
    static let window: TimeInterval = 60
    private var last: [String: (at: TimeInterval, suppressed: Int)] = [:]

    /// nil = do not log; otherwise the number suppressed since the last line.
    mutating func admit(_ key: String, now: TimeInterval) -> Int? {
        if var entry = last[key], now - entry.at < Self.window {
            entry.suppressed += 1
            last[key] = entry
            return nil
        }
        let suppressed = last[key]?.suppressed ?? 0
        last[key] = (now, 0)
        return suppressed
    }
}
// END WebViewPlacementPlan

// MARK: - Container views

/// The hidden anchor. 1x1, clipped, alpha 0.01: WebKit's visibility test
/// is "in a window and not hidden", so alpha 0 / isHidden would defeat it.
/// Takes no touches and exposes nothing to VoiceOver. The web views inside
/// keep their own frames; only this host is tiny.
final class WebViewAnchorHostView: UIView {
    static let side: CGFloat = 1
    static let hiddenAlpha: CGFloat = 0.01

    /// Chat key for a composer host; nil for the global host.
    var chatKey: String?

    init(chatKey: String?) {
        self.chatKey = chatKey
        super.init(frame: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        clipsToBounds = true
        alpha = Self.hiddenAlpha
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: Self.side, height: Self.side) }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        WebViewPlacement.shared.anchorHostWindowChanged(self)
    }
}

/// A visible container for a web view. The owner puts the web view in it
/// (filling its bounds) when it is the newest visible container in a window.
class WebViewSlotView: UIView {
    let kind: WebViewSlotKind
    let webView: WKWebView
    let slotId: Int
    /// Applied each time the owner moves the web view in.
    var onAdopt: ((WKWebView) -> Void)?

    private static var nextId = 0

    init(kind: WebViewSlotKind, webView: WKWebView) {
        self.kind = kind
        self.webView = webView
        Self.nextId += 1
        self.slotId = Self.nextId
        super.init(frame: .zero)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        WebViewPlacement.shared.slotWindowChanged(self)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        WebViewPlacement.shared.slotDidLayout(self)
    }
}

// MARK: - SwiftUI

/// The composer's anchor, placed under the "+" and "/" buttons.
struct BrowserTabAnchorSlot: UIViewRepresentable {
    let pool: BrowserTabPool

    func makeUIView(context: Context) -> WebViewAnchorHostView {
        WebViewAnchorHostView(chatKey: pool.anchorKey)
    }

    func updateUIView(_ host: WebViewAnchorHostView, context: Context) {
        guard host.chatKey != pool.anchorKey else { return }
        WebViewPlacement.shared.composerHostRetargeted(host, to: pool.anchorKey)
    }

    static func dismantleUIView(_ host: WebViewAnchorHostView, coordinator: ()) {
        WebViewPlacement.shared.composerHostDismantled(host)
    }
}

// MARK: - The owner

@MainActor
final class WebViewPlacement {
    static let shared = WebViewPlacement()

    private final class Record {
        weak var webView: WKWebView?
        weak var pool: BrowserTabPool?
        var tabId: Int?
        /// Gives the tab its agent viewport back after a visible UI stretched it.
        var restoreViewport: (() -> Void)?
        /// The scroll view's inset behaviour from before it was parked; the
        /// anchor sets `.never` so the window's safe area (status bar, home
        /// indicator) does not shrink the page's viewport.
        var savedInsetBehavior: UIScrollView.ContentInsetAdjustmentBehavior?
        /// [FIX-261108-06] Media suspended by this owner (headless). The only
        /// copy of that state; see HeadlessMediaRule.
        var mediaSuspended = false
        init(webView: WKWebView) { self.webView = webView }
    }

    private struct PoolRef {
        weak var pool: BrowserTabPool?
        var sessionId: String?
        var subscription: AnyCancellable?
    }

    private struct WeakHost { weak var host: WebViewAnchorHostView? }
    private struct WeakSlot { weak var slot: WebViewSlotView? }

    private var plan = WebViewPlacementPlan()
    private var records: [String: Record] = [:]
    private var pools: [String: PoolRef] = [:]
    private var composerHosts: [String: [WeakHost]] = [:]
    private var slots: [Int: WeakSlot] = [:]
    private var globalHost: WebViewAnchorHostView?
    private var syncScheduled = false
    private var loggedNoWindow = false

    // [FEAT-261108-07] The anchor is always on: it is how agent tabs stay
    // foreground pages, not a preference (the settings switch is gone).
    private init() {}

    private static func key(_ webView: WKWebView) -> String {
        String(UInt(bitPattern: ObjectIdentifier(webView).hashValue), radix: 16)
    }

    // MARK: Agent tab pools

    func registerPool(_ pool: BrowserTabPool) {
        let key = pool.anchorKey
        // `$tabs` publishes before the change lands; sync on the next turn.
        let sub = pool.$tabs.sink { _ in
            Task { @MainActor in WebViewPlacement.shared.scheduleSync() }
        }
        pools[key] = PoolRef(pool: pool, sessionId: pool.sessionId, subscription: sub)
        scheduleSync()
    }

    /// A pool was deallocated: its tabs are gone.
    func poolDidDeinit() {
        scheduleSync()
    }

    /// A chat was deleted: its tabs leave the anchor for good.
    func chatDeleted(sessionId: String) {
        var hit = false
        for (key, ref) in pools where (ref.pool?.sessionId ?? ref.sessionId) == sessionId {
            plan.chatDeleted(key)
            hit = true
        }
        guard hit else { return }
        logger.info("[WebAnchor] chat deleted chat=\(sessionId.prefix(8)) - its tabs leave the anchor")
        applyAll()
    }

    func scheduleSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            self.syncPools()
        }
    }

    /// Synchronously register every live tab and place every web view. Run
    /// before a browser action so its tab is in a window when it starts.
    func syncPools() {
        var live: Set<String> = []
        for (poolKey, ref) in pools {
            guard let pool = ref.pool else {
                pools.removeValue(forKey: poolKey)
                continue
            }
            pools[poolKey]?.sessionId = pool.sessionId
            for tab in pool.tabs {
                let webView = tab.manager.webView
                let k = Self.key(webView)
                live.insert(k)
                let record = recordFor(webView, key: k)
                record.pool = pool
                record.tabId = tab.id
                record.restoreViewport = { [weak manager = tab.manager] in manager?.restoreViewportFrame() }
                plan.registerTab(k, chat: poolKey)
            }
        }
        for (k, record) in records where record.tabId != nil && !live.contains(k) {
            plan.tabGone(k)
        }
        applyAll()
    }

    // MARK: Visible slots

    /// A visible container wants its web view (makeUIView / updateUIView).
    func claim(_ slot: WebViewSlotView) {
        let k = Self.key(slot.webView)
        _ = recordFor(slot.webView, key: k)
        slots[slot.slotId] = WeakSlot(slot: slot)
        plan.claim(k, slot: slot.slotId, kind: slot.kind, inWindow: slot.window != nil)
        apply(k)
    }

    /// A visible container went away (dismantleUIView / close).
    func release(_ slot: WebViewSlotView) {
        slots.removeValue(forKey: slot.slotId)
        plan.releaseSlot(slot.slotId)
        let k = Self.key(slot.webView)
        apply(k)
        if plan.entries[k] == nil { dropRecord(k) }
    }

    /// Every visible container lets go of this web view (a floating window
    /// closed). It goes to the anchor if it is a live agent tab, else nowhere.
    func releaseAllSlots(of webView: WKWebView) {
        for (id, ref) in slots where ref.slot == nil || ref.slot?.webView === webView {
            slots.removeValue(forKey: id)
            plan.releaseSlot(id)
        }
        let k = Self.key(webView)
        apply(k)
        if plan.entries[k] == nil { dropRecord(k) }
    }

    func slotWindowChanged(_ slot: WebViewSlotView) {
        guard slots[slot.slotId] != nil else { return }
        plan.slotWindowChanged(slot.slotId, inWindow: slot.window != nil)
        apply(Self.key(slot.webView))
    }

    func slotDidLayout(_ slot: WebViewSlotView) {
        guard slot.webView.superview === slot else { return }
        if slot.webView.frame != slot.bounds { slot.webView.frame = slot.bounds }
    }

    /// The web view is on screen in a visible container (not the anchor).
    func isShownInSlot(_ webView: WKWebView) -> Bool {
        webView.superview is WebViewSlotView && webView.window != nil
    }

    // MARK: Anchor hosts

    func anchorHostWindowChanged(_ host: WebViewAnchorHostView) {
        if host === globalHost {
            // The global host lost its window (scene gone): re-home it.
            if host.window == nil { applyAll() }
            return
        }
        guard let chat = host.chatKey else { return }
        var list = (composerHosts[chat] ?? []).filter { $0.host != nil && $0.host !== host }
        if host.window != nil { list.append(WeakHost(host: host)) }
        composerHosts[chat] = list
        updateComposerMount(chat)
    }

    func composerHostRetargeted(_ host: WebViewAnchorHostView, to chat: String) {
        if let old = host.chatKey {
            composerHosts[old] = (composerHosts[old] ?? []).filter { $0.host != nil && $0.host !== host }
            updateComposerMount(old)
        }
        host.chatKey = chat
        anchorHostWindowChanged(host)
    }

    func composerHostDismantled(_ host: WebViewAnchorHostView) {
        guard let chat = host.chatKey else { return }
        composerHosts[chat] = (composerHosts[chat] ?? []).filter { $0.host != nil && $0.host !== host }
        updateComposerMount(chat)
    }

    private func liveComposerHost(_ chat: String) -> WebViewAnchorHostView? {
        composerHosts[chat]?.compactMap(\.host).last { $0.window != nil }
    }

    private func updateComposerMount(_ chat: String) {
        if liveComposerHost(chat) != nil { plan.composerMounted(chat) } else { plan.composerUnmounted(chat) }
        applyAll()
    }

    private func liveGlobalHost() -> WebViewAnchorHostView? {
        if let h = globalHost, h.window != nil { return h }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        // The app's main window: not the floating-window overlay window
        // (FloatingHostWindow, hidden when no window floats), not hidden.
        let candidates = scene?.windows.filter { !($0 is FloatingHostWindow) && $0.windowLevel == .normal && !$0.isHidden } ?? []
        guard let window = candidates.first(where: { $0.isKeyWindow }) ?? candidates.first else {
            if !loggedNoWindow {
                loggedNoWindow = true
                logger.warning("[WebAnchor] no window for the global host yet - tabs wait off window")
            }
            return nil
        }
        loggedNoWindow = false
        let host = globalHost ?? WebViewAnchorHostView(chatKey: nil)
        host.frame = CGRect(x: 0, y: 0, width: WebViewAnchorHostView.side, height: WebViewAnchorHostView.side)
        window.insertSubview(host, at: 0)
        globalHost = host
        logger.info("[WebAnchor] global host attached to key window")
        return host
    }

    // MARK: Moves

    private func recordFor(_ webView: WKWebView, key k: String) -> Record {
        if let r = records[k], r.webView === webView { return r }
        // A recycled address: the old object is gone, forget what it had.
        plan.forget(k)
        let r = Record(webView: webView)
        records[k] = r
        return r
    }

    private func dropRecord(_ k: String) {
        records.removeValue(forKey: k)
    }

    private func applyAll() {
        for (k, r) in records where r.webView == nil {
            plan.forget(k)
            records.removeValue(forKey: k)
        }
        for k in Array(records.keys) { apply(k) }
    }

    /// Put one web view where the plan says. The only code that moves a
    /// placed web view between containers.
    private func apply(_ k: String) {
        guard let record = records[k], let webView = record.webView else { return }
        var target = plan.target(k)
        var container: UIView?
        switch target {
        case .none:
            container = nil
        case .composerAnchor(let chat):
            container = liveComposerHost(chat) ?? liveGlobalHost()
            if container === globalHost { target = .globalAnchor }
        case .globalAnchor:
            container = liveGlobalHost()
        case .slot(let id):
            container = slots[id]?.slot
        }
        let forgotten = plan.entries[k] == nil
        if target != .none, container == nil {
            // The container is not there (yet): leave the web view alone,
            // but an agent tab still waits headless.
            updateMedia(webView, record: record, target: target, forgotten: forgotten, reason: "waiting")
            if forgotten { dropRecord(k) }
            return
        }
        move(webView, record: record, to: container, target: target)
        let reason = forgotten ? "released" : (target.isAnchor ? "anchor" : (container == nil ? "offWindow" : describe(container)))
        updateMedia(webView, record: record, target: target, forgotten: forgotten, reason: reason)
        if forgotten { dropRecord(k) }
    }

    // MARK: Headless media (FIX-261108-06)

    /// Suspend or resume an agent tab's media when its placement says so.
    private func updateMedia(_ webView: WKWebView, record: Record, target: WebViewContainer,
                             forgotten: Bool, reason: String) {
        let desired = HeadlessMediaRule.shouldSuspend(isAgentTab: record.tabId != nil, target: target, forgotten: forgotten)
        guard let next = HeadlessMediaRule.transition(current: record.mediaSuspended, desired: desired) else { return }
        record.mediaSuspended = next
        Self.setHeadlessMedia(webView, next)
        let tab = record.tabId.map(String.init) ?? "-"
        logger.info("[WebAnchor] media suspended=\(next) tab=\(tab) chat=\((record.pool?.sessionId ?? "-").prefix(8)) reason=\(reason)")
    }

    /// The two halves of headless: WebKit's own media suspension, and the
    /// agent-tab user script's switch (play() and full screen are no-ops).
    private static func setHeadlessMedia(_ webView: WKWebView, _ on: Bool) {
        webView.setAllMediaPlaybackSuspended(on, completionHandler: nil)
        webView.evaluateJavaScript(BrowserUseManager.headlessMediaCall(on), completionHandler: nil)
        HeadlessUIGate.apply(webView, headless: on)  // [FIX-261109-11]
    }

    // MARK: Permissions (FIX-261109-08)

    enum PermissionKind: String { case geolocation, media, motion }

    private var permissionLog = PermissionLogThrottle()

    /// Whether this agent tab is headless right now - the same state the media
    /// switch uses (`Record.mediaSuspended`), not a second one. A tab this
    /// owner has not placed yet is not on screen either, so it counts as
    /// headless.
    func isHeadless(_ webView: WKWebView) -> Bool {
        guard let record = records[Self.key(webView)], record.webView === webView else { return true }
        return record.mediaSuspended
    }

    /// A page in an agent tab asked for a permission (WKUIDelegate). Headless:
    /// deny without a prompt. In a visible container the user opened: let
    /// WebKit prompt as usual.
    func permissionDecision(kind: PermissionKind, host: String, webView: WKWebView) -> WKPermissionDecision {
        let headless = isHeadless(webView)
        logPermission(kind: kind, host: host, deny: headless, layer: "delegate")
        return headless ? .deny : .prompt
    }

    /// The agent-tab script answered a request itself while headless (it
    /// never reached WebKit, so WebKit cached no denial).
    func permissionDeniedByScript(kind: PermissionKind, host: String) {
        logPermission(kind: kind, host: host, deny: true, layer: "script")
    }

    private func logPermission(kind: PermissionKind, host: String, deny: Bool, layer: String) {
        let origin = host.isEmpty ? "-" : host
        let key = "\(kind.rawValue)|\(origin)|\(deny)"
        guard let suppressed = permissionLog.admit(key, now: Date().timeIntervalSinceReferenceDate) else { return }
        let more = suppressed > 0 ? " (+\(suppressed) more in the last \(Int(PermissionLogThrottle.window)) s)" : ""
        logger.info("[WebAnchor] permission kind=\(kind.rawValue) origin=\(origin) decision=\(deny ? "deny" : "prompt") reason=\(deny ? "headless" : "visible") layer=\(layer)\(more)")
    }

    /// A new document committed / finished loading in an agent tab: its user
    /// script starts headless, and a new page may not keep the suspension.
    /// Re-send the state this owner holds (not a new suspend/resume pair).
    func mediaNavigated(_ webView: WKWebView) {
        guard let record = records[Self.key(webView)], record.webView === webView, record.tabId != nil else { return }
        Self.setHeadlessMedia(webView, record.mediaSuspended)
    }

    private func describe(_ view: UIView?) -> String {
        switch view {
        case nil: return "none"
        case let h as WebViewAnchorHostView: return h.chatKey == nil ? "global" : "composer"
        case let s as WebViewSlotView: return (s.kind == .floating ? "floating#" : "sheet#") + String(s.slotId)
        default: return "other"
        }
    }

    private func move(_ webView: WKWebView, record: Record, to container: UIView?, target: WebViewContainer) {
        let current = webView.superview
        let tag = record.tabId.map { "tab=\($0) chat=\((record.pool?.sessionId ?? "-").prefix(8))" } ?? "preview"
        guard let container else {
            // Out of every window. Only a web view this owner placed is taken
            // down; one inside some other view is not ours to move.
            guard current is WebViewAnchorHostView || current is WebViewSlotView else { return }
            let fromVisible = current is WebViewSlotView
            webView.removeFromSuperview()
            restoreInsets(webView, record: record)
            if fromVisible { record.restoreViewport?() }
            if current is WebViewAnchorHostView {
                let reason = record.tabId == nil ? "released" : "tabGone"
                logger.info("[WebAnchor] unmount \(tag) from=\(describe(current)) reason=\(reason)")
            } else {
                logger.info("[WebPlacement] \(tag) leaves \(describe(current)) for no container")
            }
            return
        }
        if current !== container {
            let from = describe(current)
            // Returning from a visible UI: give the tab its agent viewport back
            // before it is parked (the sheet stretched it to its own size).
            if current is WebViewSlotView, target.isAnchor { record.restoreViewport?() }
            if current is WebViewAnchorHostView, !target.isAnchor { restoreInsets(webView, record: record) }
            if target.isAnchor, record.savedInsetBehavior == nil {
                record.savedInsetBehavior = webView.scrollView.contentInsetAdjustmentBehavior
                webView.scrollView.contentInsetAdjustmentBehavior = .never
            }
            // addSubview takes it out of the old superview; never a reload.
            container.addSubview(webView)
            let to = describe(container)
            if target.isAnchor {
                let size = webView.frame.size
                let verb = current is WebViewSlotView ? "return" : "mount"
                logger.info("[WebAnchor] \(verb) \(tag) host=\(to) from=\(from) viewport=\(Int(size.width))x\(Int(size.height)) window=\(webView.window != nil)")
            } else if record.tabId != nil {
                logger.info("[WebAnchor] handoff \(tag) to=\(to) from=\(from)")
            } else {
                logger.info("[WebPlacement] \(tag) to=\(to) from=\(from)")
            }
            if let slot = container as? WebViewSlotView { slot.onAdopt?(webView) }
        }
        if target.isAnchor {
            // Clip, never shrink: keep the tab's own size (its viewport).
            webView.autoresizingMask = []
            if webView.frame.origin != .zero { webView.frame.origin = .zero }
        } else if let slot = container as? WebViewSlotView {
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if webView.frame != slot.bounds { webView.frame = slot.bounds }
        }
    }

    private func restoreInsets(_ webView: WKWebView, record: Record) {
        guard let saved = record.savedInsetBehavior else { return }
        webView.scrollView.contentInsetAdjustmentBehavior = saved
        record.savedInsetBehavior = nil
    }

    // MARK: Diagnostics

    /// One line before / after each browser tool call: is the tab in a
    /// window, where, what WebKit thinks of it, and the app state.
    func probe(webView: WKWebView, tabId: Int, sessionId: String?, phase: String, action: String) {
        let host = describe(webView.superview)
        let state: String
        switch UIApplication.shared.applicationState {
        case .active: state = "active"
        case .inactive: state = "inactive"
        case .background: state = "background"
        @unknown default: state = "unknown"
        }
        let headless = records[Self.key(webView)]?.mediaSuspended == true ? 1 : 0
        let line = "[WebAnchor] probe phase=\(phase) action=\(action) tab=\(tabId) chat=\((sessionId ?? "-").prefix(8)) window=\(webView.window != nil) host=\(host) bg=\(Self.privateFlag(webView, "_isBackground")) suspended=\(Self.privateFlag(webView, "_isSuspended")) responsive=\(Self.privateFlag(webView, "_webProcessIsResponsive")) appState=\(state) headless=\(headless)"
        // [FIX-261108-06] What WebKit says about the page's media (public API).
        // A hung page may never answer, so the line goes out after 1 s anyway.
        let once = ProbeOnce()
        webView.requestMediaPlaybackState { media in
            once.emit { logger.info("\(line) media=\(Self.mediaStateName(media))") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            once.emit { logger.info("\(line) media=timeout") }
        }
    }

    private final class ProbeOnce {
        private var done = false
        func emit(_ log: () -> Void) {
            guard !done else { return }
            done = true
            log()
        }
    }

    private static func mediaStateName(_ state: WKMediaPlaybackState) -> String {
        switch state {
        case .none: return "none"
        case .playing: return "playing"
        case .paused: return "paused"
        case .suspended: return "suspended"
        @unknown default: return "unknown"
        }
    }

    /// Read-only WebKit SPI flags, for the log only, Debug builds only. Each
    /// is checked with responds(to:) first, so a missing selector reads "n/a"
    /// instead of raising.
    private static func privateFlag(_ webView: WKWebView, _ name: String) -> String {
        #if DEBUG
        guard webView.responds(to: NSSelectorFromString(name)) else { return "n/a" }
        guard let value = webView.value(forKey: name) as? Bool else { return "n/a" }
        return value ? "1" : "0"
        #else
        return "n/a"
        #endif
    }
}

/// [FIX-261109-08] Receives the agent-tab script's "denied while headless"
/// reports. Stateless and shared, so the static web view factory can register
/// it on every agent tab's configuration (also tabs rebuilt for a new viewport
/// or user agent) without a retain cycle.
final class HeadlessPermissionReporter: NSObject, WKScriptMessageHandler {
    static let shared = HeadlessPermissionReporter()
    static let handlerName = "minisHeadlessPermission"

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName,
              let raw = message.body as? String,
              let kind = WebViewPlacement.PermissionKind(rawValue: raw) else { return }
        let host = message.frameInfo.securityOrigin.host
        MainActor.assumeIsolated {
            WebViewPlacement.shared.permissionDeniedByScript(kind: kind, host: host)
        }
    }
}
