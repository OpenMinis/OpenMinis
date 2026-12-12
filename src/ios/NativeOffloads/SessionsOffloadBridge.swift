//
//  SessionsOffloadBridge.swift
//  MinisApp
//
//  Swift bridge for minis-sessions-cli offload.
//  Provides synchronous @objc entry points that query ChatStore.
//

import Foundation

private let logger = AppLogger(category: "SessionsOffload")

@objc public class SessionsOffloadBridge: NSObject {

    // MARK: - List / Search Sessions

    /// Query sessions with optional filters. Returns NSDictionary with "sessions" array.
    /// Thread-safe: uses Task.detached to call ChatStore actor, blocks caller until done.
    /// Call from any thread EXCEPT main (semaphore would deadlock main).
    ///
    /// [FEAT-261018-08] `groupName` (list --group): nil = no filter, "" = only
    /// ungrouped sessions, otherwise sessions in every group whose name is
    /// exactly `groupName` (names may repeat). Each row also carries `title`
    /// (always present, "" when untitled), `group` (name, "" = ungrouped) and
    /// `icon` (icon key, "" = default icon).
    @objc public static func querySessions(
        sessionIds: [String]?,
        keywords: [String]?,
        startDate: Date?,
        endDate: Date?,
        limit: Int,
        groupName: String?
    ) -> NSDictionary {
        // ChatStore is an actor — bridge into async via semaphore + Task.detached.
        // Called from the iSH guest thread (never main), so blocking is safe.
        let sem = DispatchSemaphore(value: 0)
        var result: [[String: Any]] = []

        Task.detached {
            let folders = await ChatStore.shared.listFolders()
            let folderNames = Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            var filter: ChatStore.SessionFolderFilter?
            if let groupName {
                let wanted = SessionsUpdateRules.normalizedGroup(groupName)
                filter = wanted.isEmpty
                    ? .ungrouped
                    : .folders(folders.filter { SessionsUpdateRules.groupNameMatches($0.name, wanted) }.map(\.id))
            }
            let metas = await ChatStore.shared.querySessionsMeta(
                sessionIds: sessionIds,
                keywords: keywords,
                limit: limit,
                startDate: startDate,
                endDate: endDate,
                folder: filter
            )

            let dateFmt = DateFormatter()
            dateFmt.dateFormat = "yyyy-MM-dd HH:mm"

            let listed = metas
            result = listed.map { m in
                var dict: [String: Any] = [
                    "session_id": m.id,
                    "started_at": dateFmt.string(from: m.startedAt),
                    "last_active": dateFmt.string(from: m.lastActive),
                    "message_count": m.messageCount,
                    "title": m.title ?? "",
                    "group": m.folderId.flatMap { folderNames[$0] } ?? "",
                    "icon": m.category ?? "",
                ]
                if let p = m.preview { dict["preview"] = p }
                if let s = m.source { dict["source"] = s }
                return dict
            }
            sem.signal()
        }
        sem.wait()

        return [
            "count": result.count,
            "sessions": result,
        ] as NSDictionary
    }

    // MARK: - Search Messages

    /// Search messages across sessions by keywords. Returns NSDictionary with "messages" array.
    @objc public static func searchMessages(
        sessionIds: [String]?,
        keywords: [String],
        startDate: Date?,
        endDate: Date?,
        limit: Int
    ) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var result: [[String: Any]] = []

        Task.detached {
            let matches = await ChatStore.shared.searchMessages(
                sessionIds: sessionIds,
                keywords: keywords,
                limit: limit,
                startDate: startDate,
                endDate: endDate
            )

            let dateFmt = DateFormatter()
            dateFmt.dateFormat = "yyyy-MM-dd HH:mm"

            result = matches.map { m in
                // [T-search-cli-title] session_title mirrors SessionList row's
                // `session.title ?? "Untitled"` fallback so CLI users can
                // identify a hit's conversation by name instead of having to
                // cross-reference the raw UUID against `list`.
                [
                    "session_id": m.sessionId,
                    "session_title": m.sessionTitle ?? "Untitled",
                    "message_id": m.messageId,
                    "role": m.role,
                    "created_at": dateFmt.string(from: m.createdAt),
                    "snippet": m.snippet,
                ] as [String: Any]
            }
            sem.signal()
        }
        sem.wait()

        return [
            "count": result.count,
            "messages": result,
        ] as NSDictionary
    }

    // MARK: - Load Messages by Session ID

    /// Load a page of messages for a specific session. Returns NSDictionary with "messages" array and pagination info.
    /// `full` switches the per-message text cap from 1000 to 50000 chars; messages whose
    /// stored text exceeds the cap are still truncated and marked with "truncated": true.
    /// [T-sessions-cli-messages-date-filter] (GH#200) `startDate`/`endDate`
    /// forward the CLI's `--start`/`--end` down to ChatStore. They were absent
    /// from this signature entirely, which is why the ObjC layer had nothing to
    /// pass and the flags were silently dropped.
    ///
    /// [T-sessions-cli-tool-calls] `tools` adds `tool_calls` / `tool_results`
    /// arrays to each message: the exact tool name, the full input JSON (as a
    /// string, e.g. the real shell command) and the full output, each capped at
    /// the same per-field `max_chars` as `text`. Purely additive: with
    /// `tools == false` the output has exactly the previous keys and values
    /// (the envelope's `tools` key is only added when it is true), and with it
    /// on every pre-existing field keeps its name, type and meaning.
    @objc public static func loadMessages(
        sessionId: String,
        offset: Int,
        limit: Int,
        full: Bool,
        tools: Bool,
        startDate: Date?,
        endDate: Date?
    ) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var result: [[String: Any]] = []
        var totalCount = 0
        let maxChars = full ? 50_000 : 1_000

        Task.detached {
            let messages = await ChatStore.shared.loadMessagePage(
                sessionId: sessionId,
                offset: offset,
                limit: limit,
                maxChars: maxChars,
                startDate: startDate,
                endDate: endDate,
                includeTools: tools
            )
            // Counted over the SAME range so `total` describes the filtered set
            // the caller is paging through, not the whole session.
            totalCount = await ChatStore.shared.messageCount(sessionId: sessionId,
                                                             startDate: startDate,
                                                             endDate: endDate)

            let dateFmt = DateFormatter()
            dateFmt.dateFormat = "yyyy-MM-dd HH:mm"

            result = messages.map { m in
                var dict: [String: Any] = [
                    "message_id": m.messageId,
                    "role": m.role,
                    "created_at": dateFmt.string(from: m.createdAt),
                    "text": m.text,
                ]
                if m.truncated { dict["truncated"] = true }
                if tools {
                    dict["tool_calls"] = m.toolUses.map { tu -> [String: Any] in
                        var call: [String: Any] = [
                            "tool_use_id": tu.toolUseId,
                            "name": tu.name,
                            "input": String(tu.input.prefix(maxChars)),
                        ]
                        if tu.input.count > maxChars { call["input_truncated"] = true }
                        return call
                    }
                    dict["tool_results"] = m.toolResults.map { tr -> [String: Any] in
                        var res: [String: Any] = [
                            "tool_use_id": tr.toolUseId,
                            "success": tr.success,
                            "output": String(tr.output.prefix(maxChars)),
                        ]
                        if let status = tr.status { res["status"] = status }
                        if tr.output.count > maxChars { res["output_truncated"] = true }
                        return res
                    }
                }
                return dict
            }
            sem.signal()
        }
        sem.wait()

        var envelope: [String: Any] = [
            "session_id": sessionId,
            "offset": offset,
            "limit": limit,
            "full": full,
            "max_chars": maxChars,
            "total": totalCount,
            "count": result.count,
            "messages": result,
        ]
        // Only present when asked for, so the default output keeps exactly
        // its previous key set.
        if tools { envelope["tools"] = true }
        return envelope as NSDictionary
    }

    // MARK: - Shared helpers

    /// Resolve a binding source to a readable model display name.
    /// Returns nil when no matching entry is found.
    @MainActor
    private static func resolveBindingModelName(_ binding: SessionModelBinding) -> String? {
        let store = ProviderConfigStore.shared
        switch binding.primarySource {
        case .group(_, let resolvedEntryId):
            return store.entry(for: resolvedEntryId)?.model.displayName
        case .directEntry(let modelEntryId, _):
            return store.entry(for: modelEntryId)?.model.displayName
        }
    }

    /// Wait for `vm.isProcessing` to flip to false OR a timeout to elapse.
    /// Returns true if completed, false if timed out.
    @MainActor
    private static func waitForCompletion(vm: AIChatViewModel, timeoutSeconds: Int) async -> Bool {
        let effective = max(timeoutSeconds > 0 ? timeoutSeconds : 120, 1)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                for await processing in vm.$isProcessing.values {
                    if !processing { return true }
                }
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(effective) * 1_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Load attachment files from disk into the VM's attachment cache, without
    /// staging them in its composer.
    @MainActor
    private static func makeAttachments(paths: [String], on vm: AIChatViewModel) -> [InputAttachment] {
        paths.compactMap { path in
            guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else {
                logger.info("attachment file unreadable or empty: \(path)")
                return nil
            }
            return vm.makeDataAttachment(data: data, fileName: (path as NSString).lastPathComponent)
        }
    }

    // MARK: - Send Prompt

    /// Send a prompt to a new or existing session.
    /// - Parameters:
    ///   - sessionId: nil → create a new session; non-nil → follow up an existing session.
    ///   - prompt: User message text.
    ///   - attachmentPaths: Absolute file paths to attach. Bridge reads bytes itself.
    ///   - modelEntryId: nil → leave the resolver alone (uses Agent Loop default).
    ///                   non-nil → install a session-level directEntry binding before send().
    ///   - source: Written to `vm.sessionSource` on new sessions (e.g. "cli").
    ///
    /// Returns immediately once the prompt has been dispatched. `status` is
    /// the truthful outcome of `submitProgrammaticPrompt`: "Running" (a new
    /// loop started), "Queued" (the session was busy — the prompt runs as a
    /// fresh turn when its loop ends), or ok:false with `error` when the vm
    /// declined it. The caller polls via `getSessionStatus` — the prior
    /// `--wait` / `--timeout` blocking mode was removed because the iSH
    /// shell is single-threaded and blocking it deadlocked agent loops that
    /// dispatched prompts then tried to do further work.
    ///
    /// [T-p0-programmatic-prompt] This used to do `vm.inputText = prompt;
    /// vm.send()` and answer `ok: true, status: Running` unconditionally.
    /// `send()` silently returns while `isProcessing` is true, so a send into
    /// a busy session — including an agent sending to ITSELF from a
    /// shell_execute — reported success and did nothing.
    @objc public static func sendPrompt(
        sessionId: String?,
        prompt: String,
        attachmentPaths: [String],
        modelEntryId: String?,
        source: String
    ) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var output: [String: Any] = [:]

        Task { @MainActor in
            // Resolve / create the VM.
            let vm: AIChatViewModel
            let isNew: Bool
            if let sid = sessionId, !sid.isEmpty {
                let (cached, fresh) = ViewModelCache.shared.getOrCreate(for: sid)
                vm = cached
                if fresh { await vm.loadSession() }
                isNew = false
            } else {
                vm = ViewModelCache.shared.createDraft()
                vm.sessionSource = source.isEmpty ? "cli" : source
                _ = await vm.ensureSessionReturningId(reason: .cli)
                isNew = true
            }

            guard let sid = vm.sessionId else {
                output = [
                    "ok": false,
                    "error": "session_unavailable",
                ]
                sem.signal()
                return
            }

            // Apply model override if requested.
            if let entryId = modelEntryId, !entryId.isEmpty {
                let store = ProviderConfigStore.shared
                guard store.entry(for: entryId) != nil else {
                    output = [
                        "ok": false,
                        "error": "model_not_found",
                        "model_entry_id": entryId,
                    ]
                    sem.signal()
                    return
                }
                let binding = SessionModelBinding(
                    sessionId: sid,
                    primarySource: .directEntry(modelEntryId: entryId)
                )
                store.setBinding(binding, for: sid)
            }

            // Attachments travel with the prompt, never through the user's
            // composer (FIX-261018-07).
            let files = makeAttachments(paths: attachmentPaths, on: vm)

            // Send through the one programmatic channel.
            let outcome = vm.submitProgrammaticPrompt(prompt, attachments: files, origin: .cli, silent: true)

            // Resolve model name for the response.
            var modelName = vm.selectedModel.displayName
            if let binding = ProviderConfigStore.shared.binding(for: sid),
               let resolved = resolveBindingModelName(binding) {
                modelName = resolved
            }

            switch outcome {
            case .sent, .queued:
                output = [
                    "ok": true,
                    "action": "send",
                    "session_id": sid,
                    "is_new_session": isNew,
                    "model_name": modelName,
                    "status": outcome == .sent ? "Running" : "Queued",
                    "queued": outcome == .queued,
                    "queue_position": outcome == .queued ? vm.promptQueue.count : 0,
                    "prompt": prompt,
                    "response_text": "",
                ]
            case .rejected(let reason):
                output = [
                    "ok": false,
                    "action": "send",
                    "session_id": sid,
                    "is_new_session": isNew,
                    "model_name": modelName,
                    "error": "send_rejected",
                    "reason": reason,
                    "prompt": prompt,
                ]
            }
            sem.signal()
        }
        sem.wait()
        return output as NSDictionary
    }

    // MARK: - Retry Message

    /// Retry (re-run) from a specific user message in an existing session.
    /// - Parameters:
    ///   - sessionId: Session to operate on.
    ///   - messageId: nil → retry from last user message; non-nil → match by UUID string.
    ///   - attachmentPaths: Non-empty replaces original attachments; empty preserves them.
    ///
    /// Always returns immediately with status "Retrying" once the retry has
    /// been dispatched. The 30-second pre-dispatch wait on the existing
    /// `isProcessing` flag is preserved — that's a guard against racing an
    /// active stream, not a `--wait` blocking mode. The post-dispatch
    /// blocking behavior was removed for the same single-threaded-shell
    /// reason as `sendPrompt`.
    @objc public static func retryMessage(
        sessionId: String,
        messageId: String?,
        attachmentPaths: [String]
    ) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var output: [String: Any] = [:]

        Task { @MainActor in
            let (vm, fresh) = ViewModelCache.shared.getOrCreate(for: sessionId)
            if fresh { await vm.loadSession() }

            // If a prior run is still in flight, wait briefly (capped at 30s)
            // so retry doesn't race the active stream.
            if vm.isProcessing {
                _ = await waitForCompletion(vm: vm, timeoutSeconds: 30)
            }

            // Locate the target user message.
            let target: ChatMessage?
            if let mid = messageId, !mid.isEmpty {
                target = vm.messages.first { $0.role == .user && $0.id.uuidString == mid }
            } else {
                target = vm.messages.last { $0.role == .user }
            }
            guard let targetMessage = target else {
                output = [
                    "ok": false,
                    "error": "message_not_found",
                    "session_id": sessionId,
                ]
                sem.signal()
                return
            }

            // Replacement attachments, built off to the side: the composer's
            // staged files are the user's and stay untouched (FIX-261018-07).
            var replacementAttachments: [InputAttachment]? = nil
            if !attachmentPaths.isEmpty {
                let files = makeAttachments(paths: attachmentPaths, on: vm)
                if !files.isEmpty { replacementAttachments = files }
            }

            vm.retryFromMessage(targetMessage.id, replacementAttachments: replacementAttachments)

            // Resolve model name.
            var modelName = vm.selectedModel.displayName
            if let binding = ProviderConfigStore.shared.binding(for: sessionId),
               let resolved = resolveBindingModelName(binding) {
                modelName = resolved
            }

            output = [
                "ok": true,
                "action": "retry",
                "session_id": sessionId,
                "message_id": targetMessage.id.uuidString,
                "model_name": modelName,
                "status": "Retrying",
                "prompt": String(targetMessage.content.prefix(100)),
                "response_text": "",
            ]
            sem.signal()
        }
        sem.wait()
        return output as NSDictionary
    }

    // MARK: - Open Session (navigate UI to a given session)

    /// Routes the app UI to the given session, mirroring what
    /// `minis://sessions/<id>` does. Validates that the session exists
    /// (via ChatStore) before posting the open-session notification so
    /// a typo from the CLI doesn't leave the user staring at a stale
    /// navigation. Returns immediately — UI navigation happens on the
    /// main actor on the next runloop.
    @objc public static func openSession(sessionId: String) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var output: [String: Any] = [:]

        Task.detached {
            let session = await ChatStore.shared.getSession(sessionId)
            guard let session else {
                output = [
                    "ok": false,
                    "action": "open",
                    "error": "session_not_found",
                    "session_id": sessionId,
                ]
                sem.signal()
                return
            }
            await MainActor.run {
                NotificationCenter.default.post(
                    name: .openSessionFromIntent,
                    object: nil,
                    userInfo: ["sessionId": session.id]
                )
            }
            output = [
                "ok": true,
                "action": "open",
                "session_id": session.id,
                "title": session.title ?? "",
            ]
            sem.signal()
        }
        sem.wait()
        return output as NSDictionary
    }

    // MARK: - Get Session Status

    /// [T-subagent-termination] Last assistant text and last tool call of a
    /// stored transcript. Tool results travel in user rows; the tool's name is
    /// on the assistant row that called it.
    static func lastActivity(in raws: [RawMessage]) -> (message: String, tool: (name: String, status: String, result: String)?) {
        var message = ""
        for raw in raws.reversed() where raw.role == .assistant && !raw.isInternalBridge {
            let text = raw.parts.compactMap { part -> String? in
                if case .text(let t) = part { return t }
                return nil
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { message = text; break }
        }
        var names: [String: String] = [:]
        for raw in raws where raw.role == .assistant {
            for part in raw.parts {
                if case .toolUse(let tu) = part { names[tu.toolUseId] = tu.name }
            }
        }
        for raw in raws.reversed() {
            guard let tr = raw.parts.reversed().compactMap({ part -> ToolResult? in
                if case .toolResult(let tr) = part { return tr }
                return nil
            }).first else { continue }
            let status = tr.status ?? (tr.success ? "success" : "failed")
            return (message, (names[tr.toolUseId] ?? "tool", status, SubAgentTerminationRules.summarize(tr.output)))
        }
        return (message, nil)
    }

    /// Query session status — works whether or not the VM is in cache.
    @objc public static func getSessionStatus(sessionId: String) -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var output: [String: Any] = [:]

        Task { @MainActor in
            // SessionActivityTracker is the authoritative is-running signal —
            // VM may have been evicted from cache but the tracker survives.
            let isRunning = SessionActivityTracker.shared.isActive(sessionId)

            // Pull canonical session metadata from the DB.
            let session = await ChatStore.shared.getSession(sessionId)
            guard let session else {
                output = [
                    "ok": false,
                    "error": "session_not_found",
                    "session_id": sessionId,
                ]
                sem.signal()
                return
            }

            // Resolve model display name via the session binding.
            var modelName = session.modelId
            if let binding = ProviderConfigStore.shared.binding(for: sessionId),
               let resolved = resolveBindingModelName(binding) {
                modelName = resolved
            }

            // lastMessage / lastTool: prefer live VM when cached, fall back to DB.
            var lastMessage = session.lastMessage ?? ""
            var lastTool = ""
            var lastToolStatus = ""
            var lastToolResult = ""
            if let vm = ViewModelCache.shared.get(for: sessionId) {
                if let lastAssistant = vm.messages.last(where: { $0.role == .assistant }) {
                    let textBlocks = lastAssistant.blocks
                        .filter { $0.kind == .text }
                        .map { $0.content }
                    let joined = textBlocks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !joined.isEmpty { lastMessage = joined }
                    let toolBlock = lastAssistant.blocks.last { block in
                        switch block.kind {
                        case .text, .thinking, .info: return false
                        default: return true
                        }
                    }
                    if let toolBlock {
                        lastTool = toolBlock.toolSummary ?? toolBlock.toolDescription
                    }
                }
                if let snap = AIChatViewModel.lastToolSnapshot(of: vm) {
                    lastToolStatus = snap.status
                    lastToolResult = snap.summary
                }
            }
            // [T-subagent-termination] `getSession` does not select the last
            // message, so with the VM evicted (any session not opened since
            // launch) both fields used to come back "" - 68 of 72 sub agent
            // sessions in the 2026-10-04 field report, normal endings
            // included. Read them from the stored transcript instead.
            if lastMessage.isEmpty || lastTool.isEmpty {
                let fromDB = Self.lastActivity(in: await ChatStore.shared.loadMessages(sessionId: sessionId))
                if lastMessage.isEmpty { lastMessage = fromDB.message }
                if lastTool.isEmpty, let tool = fromDB.tool {
                    lastTool = tool.name
                    lastToolStatus = tool.status
                    lastToolResult = tool.result
                }
            }

            // [T-subagent-termination] How a sub agent run ended. A record still
            // `running` with nothing alive behind it is reported (and stored) as
            // `interrupted`.
            let jobAlive = AgentJobRegistry.shared.list().contains {
                $0.runSessionId == sessionId && ($0.state == .running || $0.state == .pending)
            }
            let vmBusy = ViewModelCache.shared.get(for: sessionId)?.isProcessing ?? false
            let termination = SubAgentTerminationStore.shared.resolved(
                sessionId: sessionId, isLive: isRunning || jobAlive || vmBusy)

            let dateFmt = DateFormatter()
            dateFmt.dateFormat = "yyyy-MM-dd HH:mm"

            // [FEAT-261018-08] Same group / icon fields as `list`.
            let groupName = await session.folderId.asyncFlatMap { await ChatStore.shared.getFolder($0)?.name } ?? ""
            var data: [String: Any] = [
                "session_id": session.id,
                "title": session.title ?? "",
                "group": groupName,
                "icon": session.category ?? "",
                "model_name": modelName,
                "is_running": isRunning,
                "last_message": lastMessage,
                "last_tool": lastTool,
                "updated_at": dateFmt.string(from: session.updatedAt),
            ]
            if !lastToolStatus.isEmpty { data["last_tool_status"] = lastToolStatus }
            // The last tool's result, summarised - what to read when the run
            // ended without a final message.
            if !lastToolResult.isEmpty { data["last_tool_result"] = lastToolResult }
            if let parent = session.parentSessionId { data["parent_session_id"] = parent }
            if let termination {
                data.merge(termination.payload()) { _, new in new }
            }
            output = [
                "ok": true,
                "action": "status",
                "data": data,
            ]
            sem.signal()
        }
        sem.wait()
        return output as NSDictionary
    }
}

// MARK: - Update / Groups  [FEAT-261018-08]
//
// `minis-sessions-cli update` and `groups`. The shared cross-platform spec is
// src/shared/cli/sessions-update.md; Android implements the same contract.

extension Optional {
    fileprivate func asyncFlatMap<U>(_ transform: (Wrapped) async -> U?) async -> U? {
        guard let value = self else { return nil }
        return await transform(value)
    }
}

// BEGIN sessions-update-rules
/// Pure argument rules of `minis-sessions-cli update`, kept free of app types
/// so MinisTests/Standalone/SessionsCliUpdateTests.swift can compile them.
enum SessionsUpdateRules {
    /// The session icon keys: `ChatSession.category`, the 16 tiles of the
    /// edit sheet (SessionEditSheet.categories). "" = the default icon.
    static let iconNames = [
        "code", "writing", "research", "analysis", "creative", "chat",
        "math", "translation", "health", "finance", "travel", "education",
        "design", "productivity", "support", "other",
    ]

    struct Request {
        var title: String?
        var titleAuto = false
        var group: String?
        var icon: String?
    }

    struct Failure: Error, Equatable {
        let code: String
        let message: String
    }

    static let invalidArguments = "invalid_arguments"
    static let invalidIcon = "invalid_icon"
    static let sessionNotFound = "session_not_found"
    static let notAllowed = "not_allowed"
    static let titleAutoFailed = "title_auto_failed"

    /// Argument errors, checked before the session is looked up, in this
    /// order: no field, --title with --title-auto, empty --title, bad --icon.
    static func validate(_ r: Request) -> Failure? {
        if r.title == nil && !r.titleAuto && r.group == nil && r.icon == nil {
            return Failure(code: invalidArguments,
                           message: "update needs at least one of --title, --title-auto, --group, --icon.")
        }
        if r.title != nil && r.titleAuto {
            return Failure(code: invalidArguments, message: "--title and --title-auto cannot be used together.")
        }
        if let t = r.title, normalizedTitle(t).isEmpty {
            return Failure(code: invalidArguments,
                           message: "--title cannot be empty. Use --title-auto to regenerate the title automatically.")
        }
        if let icon = r.icon, normalizedIcon(icon) == nil {
            return Failure(code: invalidIcon,
                           message: "Unknown icon '\(icon)'. Valid icons: \(iconNames.joined(separator: ", ")), or \"\" for the default icon.")
        }
        return nil
    }

    /// An icon argument as its canonical key: trimmed and lowercased, so
    /// "Code" works. "" (or blanks) = default icon; nil = not a known icon.
    static func normalizedIcon(_ s: String) -> String? {
        let v = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return v.isEmpty || iconNames.contains(v) ? v : nil
    }

    /// Titles and group names are trimmed, as the edit sheet and the group
    /// picker do.
    static func normalizedTitle(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    static func normalizedGroup(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Group names match case-sensitively and exactly (after trimming).
    static func groupNameMatches(_ stored: String, _ wanted: String) -> Bool {
        normalizedGroup(stored) == wanted
    }

    struct FolderRef {
        let id: String
        let name: String
        let createdAt: Date
    }

    /// The group `name` refers to, or nil when none has that name. Names may
    /// repeat by design; the one with the newest member session wins, then
    /// any group with members beats an empty one, then the oldest group
    /// (the tie-break of ChatStore.findFolderByName, minus its case folding).
    static func pickFolder(named name: String, among folders: [FolderRef], lastActivity: [String: Date]) -> String? {
        let matches = folders.filter { groupNameMatches($0.name, name) }
        guard matches.count > 1 else { return matches.first?.id }
        return matches.max { a, b in
            switch (lastActivity[a.id], lastActivity[b.id]) {
            case let (x?, y?): return x < y
            case (nil, _?): return true
            case (_?, nil): return false
            case (nil, nil): return a.createdAt > b.createdAt
            }
        }?.id
    }

    struct Snapshot: Equatable {
        var title: String
        var group: String
        var icon: String
    }

    /// Fields whose value differs, in the fixed order title, group, icon.
    /// Re-setting a field to its current value does not count as a change.
    static func changedFields(before: Snapshot, after: Snapshot) -> [String] {
        var out: [String] = []
        if before.title != after.title { out.append("title") }
        if before.group != after.group { out.append("group") }
        if before.icon != after.icon { out.append("icon") }
        return out
    }
}
// END sessions-update-rules

extension SessionsOffloadBridge {

    private static let titleAutoTimeoutSeconds: UInt64 = 60

    private static func failure(_ code: String, _ message: String) -> NSDictionary {
        ["ok": false, "code": code, "message": message] as NSDictionary
    }

    /// `minis-sessions-cli update`. Returns {ok:true, data:{id,title,group,
    /// icon,changed}} or {ok:false, code, message}.
    ///
    /// Every write is the UI's own: the edit sheet's title/category update
    /// (bumps updated_at, so iCloud carries it), the group picker's
    /// createFolder + setFolder, and the context menu's Regenerate Title for
    /// --title-auto. `.sessionDidUpdate` then refreshes the home list (it
    /// reloads sessions and groups) and an open chat's title.
    @objc public static func updateSession(
        sessionId: String,
        title: String?,
        titleAuto: Bool,
        group: String?,
        icon: String?
    ) -> NSDictionary {
        var request = SessionsUpdateRules.Request(title: title, titleAuto: titleAuto, group: group, icon: icon)
        if let f = SessionsUpdateRules.validate(request) {
            return failure(f.code, f.message)
        }
        request.icon = icon.flatMap(SessionsUpdateRules.normalizedIcon)
        let sem = DispatchSemaphore(value: 0)
        var output: NSDictionary = [:]
        Task { @MainActor in
            output = await performUpdate(sessionId: sessionId, request: request)
            sem.signal()
        }
        sem.wait()
        return output
    }

    @MainActor
    private static func snapshot(of session: ChatSession) async -> SessionsUpdateRules.Snapshot {
        let group = await session.folderId.asyncFlatMap { await ChatStore.shared.getFolder($0)?.name } ?? ""
        return .init(title: session.title ?? "", group: group, icon: session.category ?? "")
    }

    @MainActor
    private static func performUpdate(sessionId: String, request: SessionsUpdateRules.Request) async -> NSDictionary {
        let store = ChatStore.shared
        // A deleted session has no row: deleteSession removes it within the
        // same ChatStore actor turn. No tombstone check on purpose - the
        // recent-delete tombstone outlives a legitimate re-insert by a newer
        // peer edit, and would then refuse a live session for up to 30 days.
        guard let session = await store.getSession(sessionId) else {
            return failure(SessionsUpdateRules.sessionNotFound, "No session with id \(sessionId).")
        }
        guard !session.isChild else {
            return failure(SessionsUpdateRules.notAllowed,
                           "\(sessionId) is a sub agent's hidden session; edit its parent \(session.parentSessionId ?? "") instead.")
        }
        let before = await snapshot(of: session)
        logger.info("update session=\(sessionId) title=\(request.title != nil) titleAuto=\(request.titleAuto) group=\(request.group.map { "\"\($0)\"" } ?? "-") icon=\(request.icon ?? "-")")

        // 1. --title-auto first: on failure nothing else has been written.
        if request.titleAuto {
            if let error = await regenerateTitle(sessionId: sessionId) {
                return failure(SessionsUpdateRules.titleAutoFailed, error)
            }
            // regenerateSessionTitle returns quietly when there is nothing to
            // title yet; a session still without a title is that case.
            if await store.getSession(sessionId)?.title == nil {
                return failure(SessionsUpdateRules.titleAutoFailed,
                               "No title was generated: the session needs at least one user message and one reply.")
            }
        }

        // 2. Title / icon: one write, skipped when nothing differs so a no-op
        //    does not reorder the list.
        if request.title != nil || request.icon != nil, let current = await store.getSession(sessionId) {
            let newTitle = request.title.map(SessionsUpdateRules.normalizedTitle) ?? current.title
            let newCategory: String? = request.icon.map { $0.isEmpty ? nil : $0 } ?? current.category
            if newTitle != current.title || newCategory != current.category {
                await store.updateSessionTitleAndCategory(sessionId, title: newTitle, category: newCategory)
                if let t = newTitle, t != current.title {
                    SessionActivityTracker.shared.updateSessionTitle(sessionId, title: t)
                }
            }
        }

        // 3. Group: match by exact name, create when missing, "" ungroups.
        if let rawGroup = request.group {
            let name = SessionsUpdateRules.normalizedGroup(rawGroup)
            var folderId: String?
            if !name.isEmpty {
                let refs = await store.listFolders().map {
                    SessionsUpdateRules.FolderRef(id: $0.id, name: $0.name, createdAt: $0.createdAt)
                }
                let activity = await store.folderLastActivity()
                if let existing = SessionsUpdateRules.pickFolder(named: name, among: refs, lastActivity: activity) {
                    folderId = existing
                } else {
                    folderId = await store.createFolder(name: name).id
                    logger.info("update session=\(sessionId) created group \"\(name)\"")
                }
            }
            if let current = await store.getSession(sessionId), current.folderId != folderId {
                await store.setFolder(folderId, forSessions: [sessionId])
            }
        }

        NotificationCenter.default.post(name: .sessionDidUpdate, object: sessionId)
        guard let final = await store.getSession(sessionId) else {
            return failure(SessionsUpdateRules.sessionNotFound, "Session \(sessionId) was deleted during the update.")
        }
        let after = await snapshot(of: final)
        let changed = SessionsUpdateRules.changedFields(before: before, after: after)
        logger.info("update session=\(sessionId) changed=\(changed)")
        return [
            "ok": true,
            "data": [
                "id": sessionId,
                "title": after.title,
                "group": after.group,
                "icon": after.icon,
                "changed": changed,
            ] as [String: Any],
        ] as NSDictionary
    }

    /// Runs the context menu's Regenerate Title, capped at 60 s so a stuck
    /// provider cannot hold the shell. Returns an error message or nil.
    @MainActor
    private static func regenerateTitle(sessionId: String) async -> String? {
        enum Outcome { case done, failed(String), timedOut }
        let outcome: Outcome = await withTaskGroup(of: Outcome.self) { group in
            group.addTask { @MainActor in
                do {
                    try await AIChatViewModel.regenerateSessionTitle(sessionId: sessionId)
                    return .done
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: titleAutoTimeoutSeconds * 1_000_000_000)
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        switch outcome {
        case .done: return nil
        case .failed(let message): return "Title generation failed: \(message)"
        case .timedOut: return "Title generation timed out after \(titleAutoTimeoutSeconds) s."
        }
    }

    /// `minis-sessions-cli groups`: every group in the app's order, with the
    /// number of home-list sessions in it. Same-named groups are listed
    /// separately.
    @objc public static func listGroups() -> NSDictionary {
        let sem = DispatchSemaphore(value: 0)
        var rows: [[String: Any]] = []
        Task.detached {
            let folders = await ChatStore.shared.listFolders()
            let counts = await ChatStore.shared.folderSessionCounts()
            rows = folders.map { ["name": $0.name, "session_count": counts[$0.id] ?? 0] }
            sem.signal()
        }
        sem.wait()
        return ["count": rows.count, "groups": rows] as NSDictionary
    }
}

// MARK: - Default session  [FEAT-261018-11]

// BEGIN sessions-default-session
/// Which session a `minis-sessions-cli` command acts on when the user gives no
/// session id: the chat that RAN the command, and only when that is known for
/// certain. Pure rules, compiled by
/// MinisTests/Standalone/SessionsCliDefaultSessionTests.swift.
enum SessionsDefaultSession {
    /// Subcommands whose `--id` may be left out inside a chat. `send` and
    /// `retry` are deliberately absent:
    /// - `send` without `--session` already means "start a NEW session";
    ///   defaulting it would change that, and an agent posting into its own
    ///   running chat re-triggers itself.
    /// - `retry` on the chat running it waits for the very turn that called
    ///   it and then re-runs it — which can call `retry` again, without end.
    static let defaultingCommands: Set<String> = ["update", "status", "messages", "open"]

    /// The caller source `ISHExecutionCoordinator.callerSessionId` reports
    /// when the command's fs_context resolved to a chat. Its fallback,
    /// "mounted (…)", is only the chat that mounted LAST — with several chats
    /// running, possibly another one — so it never stands in for "current".
    static let trustedSource = "fs_context"

    enum Resolution: Equatable {
        /// Use this id. `idSource` goes into the response's `id_source`.
        case use(id: String, idSource: String)
        /// No session: the caller reports `message` with its usual
        /// missing-id error code.
        case missing(message: String)
    }

    /// - Parameters:
    ///   - explicitGiven: the id option appears on the command line at all
    ///     (with or without a value). Then the command behaves exactly as it
    ///     always did, and no default is applied.
    ///   - callerSid / callerSource: `callerSessionId(fsContext:)`'s result.
    static func resolve(command: String, explicitGiven: Bool, explicit: String?,
                        callerSid: String?, callerSource: String) -> Resolution {
        if explicitGiven {
            if let id = explicit, !id.isEmpty { return .use(id: id, idSource: "explicit") }
            return .missing(message: "--id needs a session id.")
        }
        guard defaultingCommands.contains(command) else {
            return .missing(message: "--id <session_id> is required for \(command).")
        }
        guard callerSource == trustedSource, let sid = callerSid, !sid.isEmpty else {
            return .missing(message: "No current session: this command was not run from inside a chat "
                            + "(e.g. typed in the terminal, or run by a Shortcut or script), so pass --id <session_id>. "
                            + "Use 'list' to find one.")
        }
        return .use(id: sid, idSource: "current_session")
    }
}
// END sessions-default-session

extension SessionsOffloadBridge {
    /// [FEAT-261018-11] The session a command without `--id` acts on.
    /// Returns {ok:true, id, id_source} or {ok:false, message}.
    @objc public static func resolveSessionId(command: String, explicitGiven: Bool,
                                              explicit: String?, callerFsContext: UInt64) -> NSDictionary {
        let caller = ISHExecutionCoordinator.callerSessionId(fsContext: callerFsContext)
        let r = SessionsDefaultSession.resolve(command: command, explicitGiven: explicitGiven, explicit: explicit,
                                               callerSid: caller.sid, callerSource: caller.source)
        switch r {
        case .use(let id, let idSource):
            if idSource == "current_session" {
                logger.info("[SessionsCLI] \(command) without --id → current session \(id.prefix(8)) (via \(caller.source))")
            }
            return ["ok": true, "id": id, "id_source": idSource] as NSDictionary
        case .missing(let message):
            if !explicitGiven {
                logger.info("[SessionsCLI] \(command) without --id → no current session (caller=\(caller.sid?.prefix(8) ?? "nil") via \(caller.source))")
            }
            return ["ok": false, "message": message] as NSDictionary
        }
    }
}
