//
//  UserAskBannerCenter.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  [FEAT-261030-08] Feeds the in-app ask banner's state machine
//  (UserAskBannerQueue) from the app: the asks waiting for an answer
//  (UserAskCenter.asks, the same source as the sidebar badge), which chat is
//  on screen, the keyboard, the app's lifecycle and the clock. Answers go
//  through UserAskCenter.answerAction - the system notification's own path.
//

import Combine
import UIKit

@MainActor
final class UserAskBannerCenter: ObservableObject {
    static let shared = UserAskBannerCenter()

    @Published private(set) var state = UserAskBannerQueue()

    private let logger = AppLogger(category: "UserAskBanner")
    private var bag: Set<AnyCancellable> = []
    private var wake: DispatchWorkItem?
    /// While an ask waits: the on-screen chat has no publisher, so it is
    /// looked at twice a second (a user opening the chat the banner is for
    /// takes it down at once).
    private var poll: Timer?
    private var keyboardUp = false
    private var background = UIApplication.shared.applicationState == .background
    /// Sub agents' sessions -> their parent (a tap opens the parent). Learned
    /// from the session table the first time an ask is seen.
    private var parentOf: [String: String] = [:]
    private var resolving: Set<String> = []

    private init() {
        UserAskCenter.shared.$asks
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
            .store(in: &bag)
        let nc = NotificationCenter.default
        nc.publisher(for: UIResponder.keyboardWillShowNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.keyboardUp = true; self?.refresh() } }
            .store(in: &bag)
        nc.publisher(for: UIResponder.keyboardWillHideNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.keyboardUp = false; self?.refresh() } }
            .store(in: &bag)
        nc.publisher(for: AppLifecycle.didEnterBackground)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.background = true; self?.refresh() } }
            .store(in: &bag)
        nc.publisher(for: AppLifecycle.willEnterForeground)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.background = false; self?.refresh() } }
            .store(in: &bag)
    }

    /// Called once at launch (ContentView) so the subscriptions exist.
    func start() {}

    // MARK: - Actions from the view

    func expand() { send(.expand) }
    func collapse() { send(.collapse) }
    func swipe() { send(.swipe) }

    /// Opens the chat (a sub agent's parent) on its card.
    func tap() {
        guard let item = state.current else { return }
        send(.tap)
        Self.open(item.targetSessionId)
    }

    /// A button or the text field of the answer panel: the notification's
    /// own action ids, answered the notification's way.
    func answer(action: String, text: String? = nil) {
        guard let item = state.current else { return }
        let outcome = UserAskCenter.shared.answerAction(requestId: item.requestId, questionIndex: item.questionIndex,
                                                        action: action, text: text, source: .app)
        logger.info("[UserAskBanner] answer req=\(item.requestId.prefix(8)) q=\(item.questionIndex + 1) action=\(action) -> \(outcome)")
        switch outcome {
        case .openApp:
            // Not answerable from the banner (e.g. empty text, multi-select):
            // the card is.
            tap()
        case .handled, .notUserAsk:
            // Resolved: `asks` ends the banner. Moved on to the next
            // question: it shows in place. Already resolved elsewhere: the
            // same refresh takes it down.
            refresh()
        }
    }

    static func open(_ sessionId: String) {
        NotificationCenter.default.post(name: .openSessionFromIntent, object: nil, userInfo: ["sessionId": sessionId])
    }

    // MARK: - Plumbing

    private func send(_ event: UserAskBannerQueue.Event) {
        var s = state
        let before = s.current
        s.handle(.context(context()), now: now)
        s.handle(event, now: now)
        commit(s, before: before)
    }

    /// Everything as it is now: the asks, the context, the clock.
    func refresh() {
        var s = state
        let before = s.current
        s.handle(.asks(liveItems()), now: now)
        s.handle(.context(context()), now: now)
        commit(s, before: before)
    }

    private func commit(_ s: UserAskBannerQueue, before: UserAskBannerQueue.Item?) {
        if s != state { state = s }
        if let c = s.current, c.requestId != before?.requestId {
            // One light tap, no sound.
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            logger.info("[UserAskBanner] SHOW req=\(c.requestId.prefix(8)) q=\(c.questionIndex + 1) target=\(c.targetSessionId.prefix(8)) waiting=\(s.waitingCount)")
        } else if before != nil, s.current == nil {
            logger.info("[UserAskBanner] END req=\(before!.requestId.prefix(8)) waiting=\(s.waitingCount)")
        }
        scheduleWake(s.nextWake)
        let anyPending = UserAskCenter.shared.asks.values.contains { $0.state == .pending }
        if anyPending, poll == nil {
            poll = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        } else if !anyPending {
            poll?.invalidate()
            poll = nil
        }
    }

    private func scheduleWake(_ at: Double?) {
        wake?.cancel()
        wake = nil
        guard let at else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.send(.tick) }
        }
        wake = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, at - now), execute: work)
    }

    private var now: Double { Date().timeIntervalSince1970 }

    private func liveItems() -> [UserAskBannerQueue.Item] {
        let at = Date()
        return UserAskCenter.shared.asks.values.compactMap { ask in
            guard ask.state == .pending, !ask.isExpired(at: at),
                  let index = UserAskNotificationPlan.notifiedIndex(ask) else { return nil }
            resolveParent(ask.sessionId)
            return .init(requestId: ask.requestId, sessionId: ask.sessionId,
                         targetSessionId: parentOf[ask.sessionId] ?? ask.sessionId,
                         questionIndex: index, arrivedAt: ask.createdAt.timeIntervalSince1970)
        }
    }

    private func context() -> UserAskBannerQueue.Context {
        let active = AIChatViewModel.activeSessionId
        var viewing: Set<String> = []
        for ask in UserAskCenter.shared.asks.values where ask.state == .pending {
            for sid in [ask.sessionId, parentOf[ask.sessionId]].compactMap({ $0 }) where UnreadBadgePolicy.userIsViewing(
                sessionId: sid, activeSessionId: active,
                chatOnScreen: ViewModelCache.shared.peek(sid)?.isChatOnScreen ?? false,
                claimedOnScreen: ViewModelCache.shared.isOnScreen(sid)) {
                viewing.insert(sid)
            }
        }
        return .init(viewing: viewing, keyboardUp: keyboardUp, background: background)
    }

    private func resolveParent(_ sessionId: String) {
        guard parentOf[sessionId] == nil, resolving.insert(sessionId).inserted else { return }
        Task { @MainActor in
            if let parent = await ChatStore.shared.getSession(sessionId)?.parentSessionId, !parent.isEmpty {
                self.parentOf[sessionId] = parent
                self.refresh()
            }
        }
    }
}
