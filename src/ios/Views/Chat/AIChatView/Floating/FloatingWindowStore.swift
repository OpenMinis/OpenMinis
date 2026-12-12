//
//  FloatingWindowStore.swift
//  MinisApp
//
//  [FEAT-261108-03] In-app floating windows ("PiP inside the app"): a web
//  page, an image, a video or an audio bar shrunk into a small window that
//  floats over the chat, sheets included, and can be dragged, resized,
//  [G10] shown as a round icon on a screen edge; a tap opens the content's
//  own preview again (FloatingContent.makeOriginalPreview).
//
//  A floating window belongs to a chat (see FloatingWindowRegistry). This
//  store keeps the registry, the window models and the layout inputs, and
//  tells each content when it leaves or returns to the screen. The chat page
//  (AIChatView) reports which chat is on screen; FloatingWindowHost draws the
//  visible windows in their own UIWindow.
//
//  Remote chats (a session of another device) never get floating windows:
//  their previews stay the ordinary sheets.
//

import Combine
import SwiftUI
import UIKit

private let logger = AppLogger(category: "FloatingWindow")

// MARK: - Settings

enum FloatingWindowSettings {
    /// Master switch (Settings > Appearance). Off: every entry point falls
    /// back to the ordinary sheet / full-screen preview.
    static let enabledKey = "chat.floatingWindowsEnabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }
}

// MARK: - Content

enum FloatingContentKind: String {
    case web, image, video, audio
    /// [G12] Text, code, Markdown, PDF / Office (FloatingDocumentContent).
    case document
    // Reserved for phase 3: an agent-driven live canvas (WKWebView + JS bridge).
    // case canvas
}

/// What a floating window shows. One instance per window, owned by the
/// store from `open` until the window closes.
///
/// Lifecycle: `resume()` each time the window comes on screen (also the
/// first time), `suspend()` each time it leaves (another chat, the list;
/// collapsing to the icon is NOT leaving), `close()` once when the window is
/// destroyed.
/// Phase 3's live canvas is meant to be one more conformer.
@MainActor
protocol FloatingContent: AnyObject {
    var kind: FloatingContentKind { get }
    /// The icon's accessibility label and the long-press menu's title.
    var title: String { get }
    /// Content width / height: the long-press preview's shape.
    var aspectRatio: CGFloat { get }
    /// SF Symbol of the minimized bubble.
    var bubbleSymbol: String { get }
    /// [G10] What a tap on the icon opens: the content's own preview, as it
    /// is presented from a chat (the link / HTML sheet with this same web
    /// view, the image gallery, the full-screen player on this same player,
    /// the audio sheet) - not a floating frame around it. nil: cannot be
    /// shown now.
    func makeOriginalPreview() -> FloatingOriginalPreview?
    /// [G10] Whether `other` (built by a preview's own Float action) is the
    /// same thing this window holds: the same web view, player, file or
    /// images. Floating a re-opened preview then goes back to this icon.
    func isSameItem(as other: FloatingContent) -> Bool
    /// [G10] `other` is the same item, floated again from its preview: take
    /// over what may have changed there (the image on screen).
    func takeState(from other: FloatingContent)
    /// [G12] The preview showing this item is going away (floated or
    /// closed): note what a new preview cannot get back by itself (a
    /// document's scroll position). `view` is that preview's view.
    func captureState(in view: UIView)
    func resume()
    func suspend()
    func close()
    /// [G7] A picture of the content as it is now, for the long-press
    /// preview of content that cannot be shown live there (a page): taken
    /// once each time the window goes back to its icon from its preview
    /// (the page is still on screen, at its real size), never continuously.
    /// [G8] Never shown on the icon, which always shows `bubbleSymbol`.
    func snapshot(_ done: @escaping (UIImage?) -> Void)
    /// [G7] The long-press preview: the content at its own layout, scaled
    /// down as a whole (never laid out again at the preview's size).
    /// `snapshot` is the one taken at the last collapse. Defaults to that
    /// snapshot, or the symbol and title.
    func makePreview(snapshot: UIImage?) -> UIViewController
}

/// [G10] A content's own preview and how a chat presents it.
struct FloatingOriginalPreview {
    enum Style { case sheet, fullScreen }
    let view: AnyView?
    let style: Style
    /// [G12] Where to scroll the reopened preview to (a document).
    var restoreScrollOffset: CGPoint?
    /// [G12] A preview that is a controller of its own (QuickLook); it
    /// presents itself and reports its dismissal.
    var controller: FloatingQuickLookController?

    init(view: AnyView, style: Style, restoreScrollOffset: CGPoint? = nil) {
        self.view = view
        self.style = style
        self.restoreScrollOffset = restoreScrollOffset
    }

    init(controller: FloatingQuickLookController) {
        self.view = nil
        self.style = .fullScreen
        self.controller = controller
    }
}

extension FloatingContent {
    var bubbleSymbol: String {
        switch kind {
        case .web: return "globe"
        case .image: return "photo"
        case .video: return "play.rectangle.fill"
        case .audio: return "waveform"
        case .document: return "doc"
        }
    }
    func takeState(from other: FloatingContent) {}
    func captureState(in view: UIView) {}
    func resume() {}
    func suspend() {}
    func close() {}
    func snapshot(_ done: @escaping (UIImage?) -> Void) { done(nil) }
    func makePreview(snapshot: UIImage?) -> UIViewController {
        FloatingPreviewController.make(image: snapshot, aspect: aspectRatio,
                                       symbol: bubbleSymbol, title: title)
    }
}

// MARK: - Window model

/// [G7] Two states only. [G10] Open: the content's own preview is on
/// screen (the link sheet, the gallery, the player...), presented over the
/// chat - nothing is drawn in the floating layer then. Minimized: the round
/// icon. (G7's expanded floating window is gone: a tap opens the original.)
enum FloatingWindowMode: Equatable {
    case presented, minimized
}

@MainActor
final class FloatingWindowModel: ObservableObject, Identifiable {
    let id = UUID()
    /// [G7] Opening order: icons are placed in this order, so tapping one
    /// (which reorders the registry) never shuffles the others.
    let serial: Int
    private static var nextSerial = 0
    let content: FloatingContent
    /// [G7] Every window starts as the icon.
    @Published var mode: FloatingWindowMode = .minimized
    /// Icon placement.
    @Published var bubbleEdge: FloatingEdge = .leading
    @Published var bubbleYFraction: CGFloat = FloatingWindowLayout.defaultBubbleYFraction
    /// [G7] The snapshot taken at the last collapse, for the long-press
    /// preview only ([G8]: the icon shows the content's type symbol).
    var previewSnapshot: UIImage?
    /// [G4] The edge the user dragged this window's bubble to; nil until
    /// then, and a minimize docks on the leading edge.
    var preferredBubbleEdge: FloatingEdge?
    /// [G9] The user dragged the icon to its height: it stays there. Until
    /// then the icon asks for the lowest spot of its edge.
    var userPlacedBubble = false
    /// [G11] Its preview is changing form (sheet <-> full screen): the
    /// dismissal is not a close.
    var switchingForm = false
    /// [G5] The bubble sits in the vertical bar's dock slot (iPhone Duo).
    @Published var bubbleInBarSlot = false
    /// [G5] The user dragged this bubble out of the slot; cleared when the
    /// bar comes or goes (fold / unfold / rotate re-decides).
    var leftBarSlot = false

    init(content: FloatingContent) {
        self.content = content
        Self.nextSerial += 1
        self.serial = Self.nextSerial
    }
}

// MARK: - Store

@MainActor
final class FloatingWindowStore: ObservableObject {
    static let shared = FloatingWindowStore()

    /// The chat on screen (session id, or the draft id of a new chat). nil on
    /// the list, in a remote chat and before any chat appeared.
    @Published private(set) var activeSessionKey: String?
    /// Windows to draw, bottom to top.
    @Published private(set) var visibleWindows: [FloatingWindowModel] = []
    /// Chats with a window that has not been seen yet (chat list badge).
    @Published private(set) var unseenSessionKeys: Set<String> = []

    /// Layout inputs, written by the host window and the chat page.
    @Published private(set) var bounds: CGSize = .zero
    @Published private(set) var avoidance = FloatingAvoidance()
    /// [G5] iPhone Duo's vertical bar, reported by the chat page; nil on
    /// every other device and posture.
    @Published private(set) var verticalBar: FloatingVerticalBar?

    private var registry = FloatingWindowRegistry<UUID>()
    private var models: [UUID: FloatingWindowModel] = [:]
    private var shownIDs: [UUID] = []
    private var composerHeight: CGFloat = 0
    private var observers: [NSObjectProtocol] = []
    /// [G4] Frames the bubble keeps off: the speech capsule's protected
    /// frames (scroll buttons, download / pending-question buttons, input
    /// bar, keyboard, home FAB) and the bubble-only ones (the audio PiP
    /// capsule, the read-aloud capsule), all from SpeechCapsulePlacement.
    private var capsuleProtectedRects: [CGRect] = []
    /// [G6] Protected frames the read-aloud capsule registers as a whole row
    /// (`.frame(maxWidth: .infinity)` before the capsule modifier): fine for
    /// the capsule, which only needs the height, but a bubble on the leading
    /// edge would dodge a button on the trailing side. The buttons register
    /// their own frames under the same keys as bubble obstacles instead.
    /// ("homeFAB" is a row too, but the list shows no floating windows.)
    static let bubbleUsesOwnFrame: Set<String> = ["scrollButtons", "downloadButton", "pendingAskButton"]
    private var bubbleObstacles: [CGRect] = []
    /// [G11] The controller showing each window's original preview.
    private var presentedHosts: [UUID: UIViewController] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var lastEnabled = FloatingWindowSettings.isEnabled

    /// Creates the store at app launch (MinisApp.init), so the background
    /// float handler below exists before any chat page does.
    static func installAtLaunch() { _ = shared }

    private init() {
        // `minis-open --float` from a chat that is not on screen: the window
        // is registered unseen for that chat (badge in the list) instead of
        // popping up over the chat the user is reading.
        MinisOpenURLBroker.shared.deferredFloatHandler = { request in
            MainActor.assumeIsolated {
                guard FloatingWindowSettings.isEnabled,
                      let content = FloatingContentFactory.content(for: request.url,
                                                                   sessionId: request.ownerSessionId) else { return false }
                return FloatingWindowStore.shared.open(content, sessionKey: request.ownerSessionId) != nil
            }
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { FloatingWindowStore.shared.settingsMayHaveChanged() }
        })
        // Deleting or clearing a chat destroys its windows (also when it is
        // not on screen: a delete from the list, RPC or an iCloud tombstone).
        observers.append(NotificationCenter.default.addObserver(
            forName: .chatSessionDidDelete, object: nil, queue: .main) { note in
            guard let sid = note.object as? String else { return }
            MainActor.assumeIsolated { FloatingWindowStore.shared.destroySession(sid, reason: "deleted") }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .chatSessionDidClear, object: nil, queue: .main) { note in
            guard let sid = note.object as? String else { return }
            MainActor.assumeIsolated { FloatingWindowStore.shared.destroySession(sid, reason: "cleared") }
        })
        // [G4] Every control the read-aloud capsule keeps clear of, the
        // bubble keeps clear of too (one registry, window coordinates).
        let placement = SpeechCapsulePlacement.shared
        placement.$protectedRects
            .combineLatest(placement.$floatingBubbleObstacles)
            .receive(on: DispatchQueue.main)
            .sink { protected, bubbleOnly in
                MainActor.assumeIsolated {
                    let store = FloatingWindowStore.shared
                    // [G6] Not the capsule's full-width rows: those buttons
                    // register their own frames as bubble obstacles.
                    store.capsuleProtectedRects = protected.keys.sorted()
                        .filter { !FloatingWindowStore.bubbleUsesOwnFrame.contains($0) }
                        .compactMap { protected[$0] }
                    store.bubbleObstacles = bubbleOnly.keys.sorted().compactMap { bubbleOnly[$0] }
                    store.updateObstacles()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: Queries

    /// Whether a preview may offer "Float" right now: the switch is on and a
    /// local chat is on screen.
    var canFloatInActiveChat: Bool {
        FloatingWindowSettings.isEnabled && activeSessionKey != nil
    }

    func model(_ id: UUID) -> FloatingWindowModel? { models[id] }

    func windowCount(for key: String) -> Int { registry.entries(for: key).count }

    // MARK: Open / close

    /// Opens `content` in a new window owned by `sessionKey`, as its icon
    /// ([G7]: every entry point - pull to float, the Float buttons, a
    /// message's "Floating Window", `minis-open --float`, `apple-player play
    /// --float` - lands on the icon; a tap expands it). Shown at once when
    /// that chat is on screen, otherwise kept until it is. Returns nil (and
    /// closes the content) when floating windows are turned off.
    @discardableResult
    func open(_ content: FloatingContent, sessionKey: String) -> UUID? {
        guard FloatingWindowSettings.isEnabled else {
            content.close()
            return nil
        }
        // [G10] The same item, floated again from the preview its icon opened
        // (e.g. apple-player's own path): back to that icon, no second window.
        if let existing = presentedModel(sameAs: content) {
            returnToIcon(existing, from: content)
            return existing.id
        }
        let model = FloatingWindowModel(content: content)
        model.bubbleEdge = FloatingWindowLayout.minimizedEdge(preferred: nil, bounds: effectiveBounds, avoid: avoidance)
        model.bubbleInBarSlot = sessionKey == activeSessionKey && barSlotFree(for: model)
        models[model.id] = model
        let active = sessionKey == activeSessionKey
        if let evicted = registry.add(model.id, to: sessionKey, seen: active) {
            logger.info("[Floating] \(sessionKey.prefix(8)) at the cap, replacing the least recently used window")
            discard(evicted)
        }
        logger.info("[Floating] open kind=\(content.kind.rawValue) session=\(sessionKey.prefix(8)) shownNow=\(active)")
        FloatingWindowHost.shared.ensureStarted()
        refresh()
        return model.id
    }

    /// Opens `content` for the chat on screen, after `delay` (a preview that
    /// hands over its web view must finish dismissing first). False when
    /// floating is off or no local chat is on screen; the caller then keeps
    /// its ordinary preview.
    @discardableResult
    func openInActiveChat(_ content: FloatingContent, after delay: TimeInterval = 0) -> Bool {
        guard canFloatInActiveChat, let key = activeSessionKey else { return false }
        // [G12] What the preview shows now, before it goes (scroll position).
        if let view = FloatingWindowHost.shared.topPresentedView() { content.captureState(in: view) }
        // [G10] A preview opened from an icon floats back to that icon, now
        // (before its own dismissal is seen as a plain close).
        if returnToIcon(sameAs: content) { return true }
        guard delay > 0 else { return open(content, sessionKey: key) != nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            FloatingWindowStore.shared.open(content, sessionKey: key)
        }
        return true
    }

    func close(_ id: UUID) {
        guard registry.remove(id) != nil else { return }
        logger.info("[Floating] close \(id.uuidString.prefix(8))")
        discard(id)
        refresh()
    }

    /// The chat was deleted or cleared: its windows go with it.
    func destroySession(_ key: String, reason: String) {
        let ids = registry.removeSession(key)
        guard !ids.isEmpty else { return }
        logger.info("[Floating] \(reason) session=\(key.prefix(8)) destroys \(ids.count) window(s)")
        ids.forEach(discard)
        refresh()
    }

    func closeAll(reason: String) {
        let ids = registry.allIDs
        guard !ids.isEmpty else { return }
        logger.info("[Floating] close all (\(reason)) count=\(ids.count)")
        for id in ids { registry.remove(id) }
        ids.forEach(discard)
        refresh()
    }

    func touch(_ id: UUID) {
        registry.touch(id)
        refresh()
    }

    // MARK: Chat on screen (AIChatView)

    /// `key` is the session id (or draft id); nil for a remote chat.
    func chatAppeared(key: String?) {
        activeSessionKey = key
        if let key { registry.markSeen(key) }
        refresh()
    }

    func chatDisappeared(key: String?) {
        guard activeSessionKey == key else { return }
        activeSessionKey = nil
        composerHeight = 0
        updateAvoidance()
        refresh()
    }

    /// A draft got its real id on the first send.
    func chatKeyChanged(from old: String?, to new: String) {
        if let old, old != new {
            let evicted = registry.migrate(from: old, to: new)
            evicted.forEach(discard)
            FloatingMediaSessionStore.shared.chatKeyChanged(from: old, to: new)
            if activeSessionKey == old { activeSessionKey = new }
        }
        if activeSessionKey == nil { activeSessionKey = new }
        registry.markSeen(new)
        refresh()
    }

    // MARK: Layout inputs

    func setHostGeometry(bounds newBounds: CGSize, safeArea: FloatingInsets) {
        // [G7] Nothing to rescale: an expanded window fills the safe area and
        // an icon is placed by edge and fraction.
        if bounds != newBounds { bounds = newBounds }
        if avoidance.safeArea != safeArea {
            avoidance.safeArea = safeArea
        }
    }

    func setKeyboardHeight(_ height: CGFloat) {
        guard avoidance.keyboardHeight != height else { return }
        avoidance.keyboardHeight = max(0, height)
    }

    func setComposerHeight(_ height: CGFloat) {
        composerHeight = max(0, height)
        updateAvoidance()
    }

    /// [G5] The chat page reports the vertical bar (nil: none). When the bar
    /// comes or goes, minimized bubbles are placed again: one takes the
    /// slot, the others (and all of them without a bar) follow the edge rules.
    func setVerticalBar(_ bar: FloatingVerticalBar?) {
        guard verticalBar != bar else { return }
        let appeared = (verticalBar == nil) != (bar == nil)
        verticalBar = bar
        guard appeared else { return }
        logger.info("[Floating] vertical bar \(bar == nil ? "gone" : "shown")")
        for model in models.values {
            model.leftBarSlot = false
            model.bubbleInBarSlot = false
        }
        if let first = visibleWindows.last(where: { $0.mode == .minimized }) {
            first.bubbleInBarSlot = barSlotFree(for: first)
        }
    }

    /// [G5] The slot exists now and no other visible bubble holds it.
    func barSlotFree(for model: FloatingWindowModel) -> Bool {
        guard FloatingWindowLayout.barSlotFrame(bar: verticalBar, bounds: effectiveBounds, avoid: avoidance) != nil
        else { return false }
        return !visibleWindows.contains { $0 !== model && $0.mode == .minimized && $0.bubbleInBarSlot }
    }

    /// [G12] The chat page's own frame (window coordinates): the column the
    /// icons stay in. Every icon is placed from the published avoidance, so
    /// a new column (session list shown / hidden, rotation, a dragged split
    /// divider, a resized window) re-places them all; a height the user
    /// dragged to is a fraction of the column's usable area, so it stays in.
    func setColumn(_ frame: CGRect?) {
        let column = frame.flatMap { $0.width > 0 && $0.height > 0 ? $0.integral : nil }
        guard avoidance.column != column else { return }
        avoidance.column = column
        logger.info("[Floating] chat column \(column.map { "x=\(Int($0.minX))...\(Int($0.maxX))" } ?? "none")")
    }

    /// [G4] The hinge of a half-folded device, from the host's root view.
    func setFolds(_ folds: [CGRect]) {
        guard avoidance.folds != folds else { return }
        avoidance.folds = folds
    }

    private func updateObstacles() {
        let rects = capsuleProtectedRects + bubbleObstacles
        if avoidance.obstacles != rects { avoidance.obstacles = rects }
    }

    private func updateAvoidance() {
        let h = activeSessionKey == nil ? 0 : composerHeight
        if avoidance.composerHeight != h { avoidance.composerHeight = h }
    }

    /// Bounds before the host has reported any (first open): the screen.
    var effectiveBounds: CGSize {
        if bounds.width > 0, bounds.height > 0 { return bounds }
        return UIScreen.main.bounds.size
    }

    // MARK: Geometry of a window

    func frame(of model: FloatingWindowModel) -> CGRect {
        let b = effectiveBounds
        switch model.mode {
        case .presented:
            // Its preview is on screen; nothing of it is drawn here.
            return .zero
        case .minimized:
            // [G7] All icons on screen are placed together so none sits on
            // another; [G5] the bar slot first, the edge rules otherwise.
            // [G9] Icons the user placed first (they keep their spot), then
            // the others from the lowest free spot upward, in opening order.
            let icons = visibleWindows.filter { $0.mode == .minimized }
                .sorted { ($0.userPlacedBubble ? 0 : 1, $0.serial) < ($1.userPlacedBubble ? 0 : 1, $1.serial) }
            let placed = icons.contains { $0 === model } ? icons : [model]
            let frames = FloatingWindowLayout.bubbleFrames(
                placed.map { FloatingBubblePlacement(edge: $0.bubbleEdge, yFraction: $0.bubbleYFraction,
                                                     inBarSlot: $0.bubbleInBarSlot) },
                bar: verticalBar, bounds: b, avoid: avoidance)
            return frames[placed.firstIndex { $0 === model } ?? 0]
        }
    }

    /// [G10] The icons drawn now: none while a window's own preview is open
    /// (they would cover it), otherwise every collapsed window of the chat.
    var iconsOnScreen: [FloatingWindowModel] {
        if visibleWindows.contains(where: { $0.mode == .presented }) { return [] }
        return visibleWindows.filter { $0.mode == .minimized }
    }

    /// The frames that take touches; everything else passes through.
    var interactiveFrames: [CGRect] {
        iconsOnScreen.map { frame(of: $0).insetBy(dx: -6, dy: -6) }
    }

    /// [G10] Tap on the icon, or "Open" in its long-press menu: the content's
    /// own preview, presented over the chat as a chat presents it. The icon
    /// is hidden meanwhile.
    func expand(_ model: FloatingWindowModel) {
        guard model.mode == .minimized, present(model) else { return }
        logger.info("[Floating] open original kind=\(model.content.kind.rawValue) \(model.id.uuidString.prefix(8))")
        model.mode = .presented
        registry.touch(model.id)
        objectWillChange.send()
    }

    /// Presents `model`'s original preview and keeps its controller.
    private func present(_ model: FloatingWindowModel) -> Bool {
        guard let preview = model.content.makeOriginalPreview(),
              let host = FloatingWindowHost.shared.presentOriginal(preview, onWillDismiss: { [weak model] view in
                  model?.content.captureState(in: view)
              }, onDismissed: { [weak self, weak model] in
                  guard let self, let model else { return }
                  self.originalPreviewDismissed(model)
              }) else { return false }
        presentedHosts[model.id] = host
        return true
    }

    /// [G11] The open preview changes form - the link / HTML sheet's
    /// "Fullscreen", the full-screen browser's "Exit Fullscreen": it is
    /// dismissed and the other form presented on the same objects (same web
    /// view), as the chat does with its sheet and its full-screen cover.
    func switchPresentation(of content: FloatingContent) {
        guard let model = models.values.first(where: { $0.content === content && $0.mode == .presented }),
              let host = presentedHosts[model.id] else { return }
        model.switchingForm = true
        host.dismiss(animated: true) { [weak self, weak model] in
            guard let self, let model else { return }
            model.switchingForm = false
            if !self.present(model) { self.returnToIcon(model, from: nil) }
        }
    }

    /// [G10] The preview went away without floating (its close button, a
    /// swipe): the window goes back to its icon - nothing is lost; Close in
    /// the icon's long-press menu removes it. The check waits a moment, as a
    /// pull-to-float reports its float only after the sheet has gone.
    private func originalPreviewDismissed(_ model: FloatingWindowModel) {
        guard !model.switchingForm else { return }
        presentedHosts[model.id] = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak model] in
            guard let self, let model, model.mode == .presented, self.models[model.id] != nil else { return }
            self.returnToIcon(model, from: nil)
        }
    }

    /// The window whose preview is on screen and holds the same item.
    private func presentedModel(sameAs content: FloatingContent) -> FloatingWindowModel? {
        models.values.first { $0.mode == .presented && $0.content !== content && $0.content.isSameItem(as: content) }
    }

    /// [G10] Floats `content` back to the icon whose preview it came from;
    /// false when no open preview holds the same item.
    @discardableResult
    func returnToIcon(sameAs content: FloatingContent) -> Bool {
        guard let existing = presentedModel(sameAs: content) else { return false }
        returnToIcon(existing, from: content)
        return true
    }

    /// [G10] Floats back the open preview whose content matches (a player
    /// that floats by its own path, not through a new FloatingContent).
    @discardableResult
    func returnToIcon(where matches: (FloatingContent) -> Bool) -> Bool {
        guard let existing = models.values.first(where: { $0.mode == .presented && matches($0.content) }) else { return false }
        returnToIcon(existing, from: nil)
        return true
    }

    /// Back to the icon. A page is pictured first, while its preview still
    /// shows it at its real size (for the long-press preview); a snapshot
    /// that does not come back within 0.5 s is not waited for.
    private func returnToIcon(_ model: FloatingWindowModel, from other: FloatingContent?) {
        guard model.mode == .presented else { return }
        presentedHosts[model.id] = nil
        if let other { model.content.takeState(from: other) }
        var done = false
        let finish: (UIImage?) -> Void = { [weak self, weak model] image in
            guard !done, let self, let model else { return }
            done = true
            if let image { model.previewSnapshot = image }
            model.bubbleEdge = FloatingWindowLayout.minimizedEdge(preferred: model.preferredBubbleEdge,
                                                                  bounds: self.effectiveBounds, avoid: self.avoidance)
            // [G9] Back to the lowest spot unless the user placed it.
            if !model.userPlacedBubble { model.bubbleYFraction = FloatingWindowLayout.defaultBubbleYFraction }
            // [G5] On iPhone Duo with its vertical bar, the slot above read
            // replies comes first (over the leading default).
            model.bubbleInBarSlot = !model.leftBarSlot && self.barSlotFree(for: model)
            model.mode = .minimized
            self.registry.touch(model.id)
            self.objectWillChange.send()
            logger.info("[Floating] back to icon \(model.id.uuidString.prefix(8))")
        }
        model.content.snapshot { image in finish(image) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { finish(nil) }
    }

    // MARK: Private

    private func discard(_ id: UUID) {
        guard let model = models.removeValue(forKey: id) else { return }
        if shownIDs.contains(id) {
            model.content.suspend()
            shownIDs.removeAll { $0 == id }
        }
        model.content.close()
    }

    private func refresh() {
        let ids = registry.visibleIDs(activeKey: activeSessionKey).filter { models[$0] != nil }
        let diff = FloatingVisibilityDiff.diff(old: shownIDs, new: ids)
        shownIDs = ids
        for id in diff.hidden { models[id]?.content.suspend() }
        for id in diff.shown { models[id]?.content.resume() }
        visibleWindows = ids.compactMap { models[$0] }
        let unseen = registry.unseenSessionKeys
        if unseen != unseenSessionKeys { unseenSessionKeys = unseen }
        FloatingPendingBadges.shared.update(unseen)
        FloatingWindowHost.shared.visibleWindowsDidChange(count: visibleWindows.count)
    }

    private func settingsMayHaveChanged() {
        let enabled = FloatingWindowSettings.isEnabled
        guard enabled != lastEnabled else { return }
        lastEnabled = enabled
        logger.info("[Floating] master switch \(enabled ? "on" : "off")")
        if !enabled { closeAll(reason: "switched off") }
    }
}

/// Chats with an unseen floating window, for the chat list. A separate,
/// rarely changing object so every row does not observe the whole store.
@MainActor
final class FloatingPendingBadges: ObservableObject {
    static let shared = FloatingPendingBadges()
    @Published private(set) var keys: Set<String> = []
    private init() {}

    func update(_ new: Set<String>) {
        if new != keys { keys = new }
    }
}

/// [FEAT-261108-03 G5] Mounted by the chat page: reports iPhone Duo's
/// vertical bar to the store - the page's frame (the bar's column is the
/// rest of the window on that side) and how many items the bar's bottom
/// group shows (ChatVerticalBarItems: "Questions Waiting" when asks are
/// pending, Previous Message, Scroll to Bottom, Read replies). Nil when the
/// page is not in the vertical bar. Only the visible chat page reports.
struct FloatingVerticalBarReporter: View {
    let key: ChatVerticalBarKey
    let visible: Bool
    @ObservedObject private var asks = UserAskCenter.shared

    private var bottomItems: Int {
        // Pending asks counted without the reachability filter: at most one
        // item too many, so the slot errs upward, never onto an item.
        let pending = PendingAskSource.pending(inSession: key.sessionId).isEmpty ? 0 : 1
        return 1 + (key.showsScrollUp ? 1 : 0) + (key.showsScrollDown ? 1 : 0) + pending
    }

    var body: some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .global)
            Color.clear
                .onAppear { report(frame) }
                .onChange(of: frame) { report($0) }
                .onChange(of: key) { _ in report(frame) }
                .onChange(of: bottomItems) { _ in report(frame) }
                .onChange(of: visible) { _ in report(frame) }
        }
        .allowsHitTesting(false)
    }

    private func report(_ frame: CGRect) {
        guard visible else { return }
        let bar = key.usesVerticalBar ? FloatingVerticalBar(contentFrame: frame, bottomItems: bottomItems) : nil
        // Next run loop turn: never write the store during a SwiftUI update.
        DispatchQueue.main.async {
            FloatingWindowStore.shared.setVerticalBar(bar)
            // [G12] The same frame is the icons' column, bar or not.
            FloatingWindowStore.shared.setColumn(frame)
        }
    }
}
