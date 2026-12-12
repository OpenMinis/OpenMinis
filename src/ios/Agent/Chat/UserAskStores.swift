import Combine
import Foundation

// MARK: - Model helpers

enum UserAskCardModel {
    static func request(_ block: AssistantBlock) -> UserAskRequest? {
        guard let json = block.toolInputArgs, let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if case .success(let r) = UserAskParser.parse(obj) { return r }
        return nil
    }

    struct Result {
        var status: UserAskResultStatus
        var answer: [String]
        var note: String?
    }

    static func results(_ content: String) -> [Result] {
        guard let data = content.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["results"] as? [[String: Any]] else { return [] }
        return arr.compactMap { r in
            guard let s = (r["status"] as? String).flatMap(UserAskResultStatus.parse) else { return nil }
            let answer: [String] = (r["answer"] as? [String]) ?? ((r["answer"] as? String).map { [$0] } ?? [])
            return Result(status: s, answer: answer, note: r["note"] as? String)
        }
    }

    static func questionsSummary(_ block: AssistantBlock) -> String {
        request(block)?.questions.map(\.question).joined(separator: " / ") ?? ""
    }

    /// One-line summary for a resolved question.
    static func summary(_ r: Result, question: UserAskQuestion?) -> String {
        let a = r.answer.joined(separator: ", ")
        switch r.status {
        case .answered: return AppLocalized("Selected: \(a)")
        case .other: return AppLocalized("Answered: \(a)")
        case .delegated: return AppLocalized("Left to Minis")
        case .approved: return AppLocalized("Allowed once")
        case .denied: return AppLocalized("Cancelled")
        // [T-user-ask-no-policy] Nothing was applied, approved or cancelled.
        case .timeout: return AppLocalized("Timed out")
        case .dismissed: return AppLocalized("Skipped")
        case .unavailable: return AppLocalized("Could not ask")
        }
    }

    static func isTimeout(_ s: UserAskResultStatus) -> Bool { s == .timeout }
}

// BEGIN UserAskCardPhase
/// [T-user-ask-not-asked-row] Which face a user_ask block shows.
///
/// `notAsked` is the call that never became a question: preflight rejected it
/// (empty or invalid arguments), so no PendingAsk exists and none ever will.
/// It used to fall through to `waiting`, a "Waiting for your answer…" shell
/// that stayed above the real, answered card from the model's retry forever,
/// live and after every reload.
///
/// The signal is that the call has ENDED (its tool status left
/// streaming/running) with arguments that do not parse into a request. The
/// status, not the content, is used because:
/// - it is the same on both paths: preflight sets `.failed` live, and a
///   reload maps the stored error result to `.failed`;
/// - the content is not reliable: it is non-empty while the call streams (the
///   "Tool: user_ask" placeholder), and its text differs between the live
///   path ("Blocked invalid tool call") and a reload (the model-facing
///   "Error: …").
///
/// An unparseable request is the other half on purpose: such a call can
/// never be asked, so the row is right whatever ended it. A parseable call
/// with no live ask keeps today's behaviour (stored result, or waiting while
/// recovery scans).
enum UserAskCardPhase: Equatable {
    case pending
    case resolvedLive
    case resolvedStored
    case notAsked
    case waiting

    static func resolve(livePending: Bool, liveTerminal: Bool, hasContent: Bool,
                        requestParses: Bool, callEnded: Bool) -> UserAskCardPhase {
        if livePending { return .pending }
        if liveTerminal { return .resolvedLive }
        if hasContent && requestParses { return .resolvedStored }
        if callEnded && !requestParses { return .notAsked }
        return .waiting
    }

    static func callEnded(_ status: ToolBlockStatus?) -> Bool {
        switch status {
        case .success?, .failed?, .cancelled?: return true
        case .streaming?, .running?, nil: return false
        }
    }
}
// END UserAskCardPhase

// BEGIN UserAskNotSentGrouping
/// [T-user-ask-notsent-merge] A model that sends user_ask with empty or
/// invalid arguments tends to do it several times in a row, each one rejected
/// before it reaches the user. One "Question not sent" row per attempt filled
/// the turn with identical rows, so a run of them shows as ONE row with the
/// count: "Question not sent (3 times)".
///
/// A run is consecutive not-sent calls within one assistant message. Thinking
/// and still-empty text between them do not end it; anything else does - a
/// user_ask that was asked (pending, answered, …), another tool, real text.
/// The first call of a run leads and carries the count; the rest are members,
/// which the message list leaves out. Display only: the blocks, the stored
/// messages and the replayed tool results are untouched.
enum UserAskNotSentRole: Equatable {
    case none
    case lead(count: Int)
    case member(count: Int)

    /// How many calls the run holds (1 for a lone not-sent call).
    var count: Int {
        switch self {
        case .none: return 0
        case .lead(let n), .member(let n): return n
        }
    }
}

enum UserAskNotSentGrouping {
    enum Input: Equatable {
        /// A user_ask call that ended without being asked.
        case notSent
        /// A user_ask that was asked, or is still on its way.
        case asked
        /// Thinking, or text with no content yet: does not break a run.
        case transparent
        /// Anything else: ends a run.
        case other
    }

    static func roles(_ inputs: [Input]) -> [UserAskNotSentRole] {
        var roles = [UserAskNotSentRole](repeating: .none, count: inputs.count)
        var i = 0
        while i < inputs.count {
            guard inputs[i] == .notSent else { i += 1; continue }
            var members = [i]
            var j = i + 1
            scan: while j < inputs.count {
                switch inputs[j] {
                case .notSent: members.append(j)
                case .transparent: break
                case .asked, .other: break scan
                }
                j += 1
            }
            for (k, idx) in members.enumerated() {
                roles[idx] = k == 0 ? .lead(count: members.count) : .member(count: members.count)
            }
            i = j
        }
        return roles
    }
}
// END UserAskNotSentGrouping

/// [T-user-ask-notsent-merge] The run role of each not-sent user_ask block,
/// by block id. Derived and never persisted: written when a call is rejected
/// live and when a session loads (UserAskNotSentGrouping.annotate); read by
/// the card, the preview tile and the message list. Main thread only.
///
/// A side table rather than a stored property on AssistantBlock: adding a
/// field of a new type to that class pushed the first-frame type-metadata
/// instantiation on launch past the main thread's stack (SIGSEGV "Thread
/// stack size exceeded" under AIChatViewModel.inputText's key path).
final class UserAskNotSentStore: ObservableObject {
    static let shared = UserAskNotSentStore()
    @Published private(set) var roles: [UUID: UserAskNotSentRole] = [:]

    func role(_ blockId: UUID) -> UserAskNotSentRole { roles[blockId] ?? .none }

    /// Apply new roles for a set of blocks; `.none` clears an entry. Returns
    /// whether anything changed.
    @discardableResult
    func update(_ updates: [(UUID, UserAskNotSentRole)]) -> Bool {
        var next = roles
        for (id, r) in updates {
            if r == .none { next.removeValue(forKey: id) } else { next[id] = r }
        }
        guard next != roles else { return false }
        roles = next
        return true
    }
}

// BEGIN UserAskRetryRule
/// [T-user-ask-notsent-retry] When a "Question not sent" row offers Retry.
///
/// Only the session's LAST not-sent run, only while nothing runs, and only
/// while nothing has superseded it: an asked user_ask after it (the model
/// retried by itself) or a later user turn (the conversation moved on). The
/// assistant's own text after the run does not count - a model that gave up
/// usually says so. A run already retried never offers it again.
enum UserAskRetryRule {
    enum Item: Equatable {
        /// The first call of a not-sent run, by toolUseId.
        case notSentLead(String)
        /// A user_ask that was asked (or is on its way).
        case asked
        /// A visible user turn.
        case userTurn
    }

    static func retryableLead(_ items: [Item], isProcessing: Bool, retried: Set<String>) -> String? {
        guard !isProcessing else { return nil }
        for item in items.reversed() {
            switch item {
            case .asked, .userTurn: return nil
            case .notSentLead(let id): return retried.contains(id) || id.isEmpty ? nil : id
            }
        }
        return nil
    }
}

/// One tap, one retry: the first claim of an id wins, every later one -
/// a double tap, a tap racing a re-render - is refused.
struct UserAskRetryClaims: Equatable {
    private(set) var ids: [String] = []
    let cap: Int

    init(ids: [String] = [], cap: Int = 300) {
        self.ids = Array(ids.suffix(cap))
        self.cap = cap
    }

    func contains(_ id: String) -> Bool { ids.contains(id) }

    /// True the first time `id` is claimed. Oldest ids fall off past `cap`.
    mutating func claim(_ id: String) -> Bool {
        guard !id.isEmpty, !ids.contains(id) else { return false }
        ids.append(id)
        if ids.count > cap { ids.removeFirst(ids.count - cap) }
        return true
    }

    mutating func release(_ id: String) { ids.removeAll { $0 == id } }
}
// END UserAskRetryRule

/// [T-user-ask-notsent-retry] Which not-sent run offers Retry (per session)
/// and which runs were retried. Main thread only.
///
/// The retried ids (the run lead's toolUseId, stable across reloads, unlike
/// block ids) persist in UserDefaults, so a reloaded row still reads
/// "Retried". Nothing is written to the transcript or the tool results; the
/// only transcript change is the hidden retry turn itself.
final class UserAskRetryStore: ObservableObject {
    static let shared = UserAskRetryStore()
    static let retriedKey = "agent.tools.userAsk.retriedNotSent"

    @Published private(set) var claims: UserAskRetryClaims
    /// sessionId → the lead toolUseId that offers Retry right now.
    @Published private(set) var retryable: [String: String] = [:]
    private var owners: [String: WeakChatVM] = [:]
    /// One `isProcessing` subscription per tracked vm (see track(_:)).
    private var tracking: [ObjectIdentifier: (owner: WeakChatVM, sub: AnyCancellable)] = [:]

    private struct WeakChatVM { weak var vm: AIChatViewModel? }

    /// Refresh `vm`'s Retry offer whenever one of its runs starts or ends.
    /// Idempotent; an entry whose vm is gone is replaced.
    @MainActor
    func track(_ vm: AIChatViewModel) {
        let key = ObjectIdentifier(vm)
        if tracking[key]?.owner.vm === vm { return }
        let sub = vm.$isProcessing.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak vm] _ in
                Task { @MainActor in vm?.refreshUserAskRetryable() }
            }
        tracking[key] = (WeakChatVM(vm: vm), sub)
    }

    init(defaults: UserDefaults = .standard) {
        claims = UserAskRetryClaims(ids: defaults.stringArray(forKey: Self.retriedKey) ?? [])
    }

    func isRetried(_ toolUseId: String?) -> Bool { toolUseId.map(claims.contains) ?? false }
    func isRetryable(_ toolUseId: String?) -> Bool {
        guard let toolUseId else { return false }
        return retryable.values.contains(toolUseId)
    }

    func setRetryable(sessionId: String, leadToolUseId: String?, owner: AIChatViewModel) {
        if let id = leadToolUseId { owners[id] = WeakChatVM(vm: owner) }
        guard retryable[sessionId] != leadToolUseId else { return }
        retryable[sessionId] = leadToolUseId
    }

    /// The tap. Marks the run retried (persisted) and hands back the session
    /// that should retry, once; nil for any later tap.
    func claim(_ toolUseId: String) -> AIChatViewModel? {
        guard isRetryable(toolUseId), let vm = owners[toolUseId]?.vm else { return nil }
        guard claims.claim(toolUseId) else { return nil }
        retryable = retryable.filter { $0.value != toolUseId }
        UserDefaults.standard.set(claims.ids, forKey: Self.retriedKey)
        return vm
    }

    /// The retry could not start after all (a run began in between).
    func release(_ toolUseId: String) {
        claims.release(toolUseId)
        UserDefaults.standard.set(claims.ids, forKey: Self.retriedKey)
    }
}

extension UserAskNotSentGrouping {
    /// The same "never asked" test as UserAskCardPhase.notAsked: the call has
    /// ended and its arguments do not parse into a request.
    static func input(_ block: AssistantBlock) -> Input {
        switch block.kind {
        case .userAskTool:
            return UserAskCardPhase.callEnded(block.toolStatus) && UserAskCardModel.request(block) == nil
                ? .notSent : .asked
        case .thinking: return .transparent
        case .text: return block.content.isEmpty ? .transparent : .other
        default: return .other
        }
    }

    /// Recompute and store the roles of one message's blocks. Returns whether
    /// any role changed. Cheap when the message has no user_ask at all.
    @discardableResult
    static func annotate(_ blocks: [AssistantBlock]) -> Bool {
        guard blocks.contains(where: { if case .userAskTool = $0.kind { return true }; return false }) else { return false }
        let roles = roles(blocks.map(input))
        return UserAskNotSentStore.shared.update(Array(zip(blocks.map(\.id), roles)))
    }
}
