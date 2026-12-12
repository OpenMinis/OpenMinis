import AppIntents
import Foundation
import UserNotifications

/// Predefined tasks that Siri can invoke by name in a single utterance.
/// e.g. "Minis analyze sleep" (or the same phrase pattern in the user's locale).
enum QuickTask: String, AppEnum {
    case analyzeSleep
    case healthReport
    case checkWeather
    case morningBriefing
    case checkCalendar
    case takePhoto
    case setAlarm
    case controlHome

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Quick Task")

    static var caseDisplayRepresentations: [QuickTask: DisplayRepresentation] = [
        .analyzeSleep:   DisplayRepresentation(title: "Analyze Sleep", subtitle: "分析睡眠"),
        .healthReport:   DisplayRepresentation(title: "Health Report", subtitle: "健康报告"),
        .checkWeather:   DisplayRepresentation(title: "Check Weather", subtitle: "查看天气"),
        .morningBriefing: DisplayRepresentation(title: "Morning Briefing", subtitle: "早间简报"),
        .checkCalendar:  DisplayRepresentation(title: "Check Calendar", subtitle: "查看日程"),
        .takePhoto:      DisplayRepresentation(title: "Take Photo", subtitle: "拍照"),
        .setAlarm:       DisplayRepresentation(title: "Set Alarm", subtitle: "设置闹钟"),
        .controlHome:    DisplayRepresentation(title: "Control Home", subtitle: "智能家居"),
    ]

    var prompt: String {
        switch self {
        case .analyzeSleep:
            return "Read my recent sleep data (apple-healthkit sleep), analyze sleep quality and generate a report"
        case .healthReport:
            return "Read my health data for today: steps (apple-healthkit steps --today), heart rate (apple-healthkit heart-rate --today), blood oxygen, and generate a daily health report"
        case .checkWeather:
            return "Check today's weather (apple-weather) and give clothing and travel suggestions"
        case .morningBriefing:
            return "Give me a morning briefing for today: first check the weather (apple-weather), then check today's calendar events (apple-calendar), finally search for important news today using the browser, and summarize into a briefing"
        case .checkCalendar:
            return "Check my schedule for today and tomorrow (apple-calendar)"
        case .takePhoto:
            return "Take a photo using the device camera (apple-media camera) and describe what was captured"
        case .setAlarm:
            return "Set an alarm to remind me in 5 minutes"
        case .controlHome:
            return "List the status of my HomeKit smart home devices (apple-homekit list)"
        }
    }
}

/// Runs a predefined quick task — enables single-utterance Siri invocation.
struct QuickTaskIntent: AppIntent {
    static var title: LocalizedStringResource = "Quick Task"
    static var description = IntentDescription("Runs a predefined Minis task like sleep analysis, weather check, or morning briefing.")
    static var openAppWhenRun = false

    @Parameter(title: "Task")
    var task: QuickTask

    @Parameter(title: "Attachments", description: "Images, videos, or files to attach to the task. Accepts output from previous Shortcuts actions (e.g. filtered photos or documents).",
               supportedTypeIdentifiers: ["public.image", "public.movie", "public.data"],
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var files: [IntentFile]?

    @Parameter(title: "Model", description: "Specify a model or model group to use. Leave empty to use the app default.")
    var model: ModelSelectionEntity?

    @Parameter(title: "Wait for Result", description: "When enabled, waits for the AI to finish and returns the full response for use in subsequent actions.", default: false)
    var waitForResult: Bool

    @Parameter(title: "Send Notifications", description: "When enabled, posts a system notification when the task starts and again when it finishes. Turn this off for automations that run silently. The app's global task-notification setting still applies.", default: true)
    var sendCompletionNotification: Bool

    @Parameter(title: "Read Replies", description: "Automatic follows the app's Read replies setting. On reads this run aloud even when that setting is off. Off keeps this run silent.", default: .auto)
    var speechMode: ShortcutSpeechMode

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<SendPromptResult> & ProvidesDialog {
        KeepAlive.setup()

        // [T-shortcuts-eager-keepalive] Arm keep-alive BEFORE the ensureSession
        // await. QuickTask always starts a new session, so we don't have the
        // real id yet — register a placeholder, then swap to the real id once
        // ensureSessionReturningId returns. No-op unless the user has
        // enhancedBackgroundEffective on.
        let placeholderSid = "intent-eager:\(UUID().uuidString)"
        let eagerResult = KeepAlive.armEagerlyForShortcut(
            sessionId: placeholderSid, caller: "QuickTaskIntent")
        // [T-ios-session-status-mismatch] Guarantee the placeholder is dropped
        // from SessionActivityTracker no matter how this perform() exits (throw,
        // early return, ensureSessionReturningId failure). Without this, a
        // failed intent leaves "intent-eager:<UUID>" in activeSessions forever
        // → home spinner permanently on, ground-truth `chat.session.status`
        // reports phantom running sessions, Live Activity count inflates.
        // The successful swap path calls setInactive(placeholder) explicitly
        // BEFORE this defer runs; setInactive on an already-removed id is a
        // no-op, so this is idempotent.
        defer {
            if eagerResult.armed {
                SessionActivityTracker.shared.setInactive(placeholderSid,
                    source: "QuickTaskIntent.eager.cleanupDefer")
            }
        }
        // [T-shortcuts-diag-and-pending] Snapshot + mark pending under the
        // placeholder id (final id is created moments later; the marker is
        // cleared by the completion path either way).
        ShortcutRunTracker.logPerformEntry(
            intent: "QuickTaskIntent",
            sessionId: placeholderSid,
            eagerKeepAliveArmed: eagerResult.armed,
            eagerKeepAliveSkippedReason: eagerResult.skipReason
        )
        let pendingId = ShortcutRunTracker.markPending(
            intent: "QuickTaskIntent",
            sessionId: placeholderSid,
            waitForResult: waitForResult,
            eagerKeepAliveArmed: eagerResult.armed,
            eagerKeepAliveSkippedReason: eagerResult.skipReason
        )

        let vm = ViewModelCache.shared.createDraft()
        vm.sessionSource = "shortcut"
        // [T-shortcut-duplicate-completion-notification] See SendPromptIntent.
        vm.suppressGeneralCompletionNotification = true
        // [T-headless-mount-activation] Resolve external folder mounts and
        // WAIT for them before any agent work (issue #335).
        //
        // `activateAll()` runs from the root view's `.onAppear`, which a headless
        // intent (`openAppWhenRun = false`) never builds — so on a cold or
        // force-quit launch nothing acquired the security scopes, `activeURLs`
        // stayed empty, and the external-mount snapshot the agent reads was
        // empty too. `/var/minis/mounts/<name>` was simply absent until the user
        // opened the app once.
        //
        // Bounded so a slow FileProvider cannot stall the Shortcut: on expiry the
        // pass keeps running and publishes late (the mount becomes usable
        // mid-run) instead of being abandoned. 12s because a cold iCloud
        // FileProvider takes ~5s per bookmark on device and the resolves run
        // concurrently, so this clears a realistic mount set with headroom
        // without ever being the thing that hangs a Shortcut.
        await MountedFoldersManager.shared.ensureActivated(timeout: 12)
        await vm.ensureSessionReturningId(reason: .intent)
        // [T-shortcuts-eager-keepalive] Real id now known — re-arm with it and
        // drop the placeholder.
        if let realSid = vm.sessionId {
            KeepAlive.armEagerlyForShortcut(
                sessionId: realSid, caller: "QuickTaskIntent.swap")
            SessionActivityTracker.shared.setInactive(placeholderSid,
                source: "QuickTaskIntent.eager.placeholderSwap")
        }

        // Apply model override if specified (nil = use app default, backward-compatible)
        if let modelSelection = model, let sid = vm.sessionId {
            let store = ProviderConfigStore.shared
            if let binding = modelSelection.toSessionModelBinding(sessionId: sid, store: store) {
                store.setBinding(binding, for: sid)
            }
        }

        // Files travel with the prompt, not through the composer (FIX-261018-07).
        let promptFiles: [InputAttachment] = (files ?? []).compactMap { file in
            vm.makeDataAttachment(data: file.data, fileName: SendPromptIntent.resolvedFileName(for: file))
        }

        // [T-programmatic-prompt-no-composer] Always a fresh draft session
        // here, so there is no draft to lose — but keep the composer out of
        // the send path anyway, so it stays true for every caller.
        vm.send(overrideText: task.prompt, attachments: promptFiles, speech: speechMode.turnOverride)

        let sid = vm.sessionId ?? "unknown"

        // Resolve model name
        var modelName = vm.selectedModel.displayName
        let store = ProviderConfigStore.shared
        if let binding = store.binding(for: sid) {
            switch binding.primarySource {
            case .group(_, let resolvedEntryId):
                if let entry = store.entry(for: resolvedEntryId) {
                    modelName = entry.model.displayName
                }
            case .directEntry(let modelEntryId, _):
                if let entry = store.entry(for: modelEntryId) {
                    modelName = entry.model.displayName
                }
            }
        }

        // Display name for the task, used by the start/completion notifications
        // and the intent dialog below.
        let taskDisplay = QuickTask.caseDisplayRepresentations[task]
        let taskName: String
        if let res = taskDisplay?.title {
            taskName = String(localized: res)
        } else {
            taskName = "Task"
        }

        // Notification: started. See the note in SendPromptIntent — same toggle,
        // same fire-and-forget placement after the prompt is sent.
        if sendCompletionNotification {
            ShortcutNotification.post(
                id: "shortcut-start-\(sid)",
                title: AppLocalized("Minis: \(taskName)"),
                body: AppLocalized("\(modelName) is working on it…"),
                sessionId: sid
            )
        }

        if waitForResult {
            // Synchronous mode: wait for the agent to finish
            for await processing in vm.$isProcessing.values {
                if !processing { break }
            }

            // [T-shortcuts-diag-and-pending] Loop finished.
            ShortcutRunTracker.markCompleted(recordId: pendingId, reason: "waitForResult.done")

            let responseText = SendPromptIntent.extractResponseText(from: vm)

            // Per-run opt-out. ANDs with the app-wide toggle, which
            // ShortcutNotification.post checks internally — do not duplicate it here.
            if sendCompletionNotification {
                ShortcutNotification.post(
                    id: "shortcut-done-\(sid)",
                    title: AppLocalized("Minis: \(taskName) Done"),
                    body: "\(modelName): \(String(responseText.prefix(200)))",
                    sessionId: sid
                )
            }

            let result = SendPromptResult(
                sessionId: sid,
                modelName: modelName,
                status: "Completed",
                isNewSession: true,
                prompt: task.prompt,
                responseText: responseText
            )
            return .result(value: result, dialog: "\(responseText.prefix(500))")
        }

        // Async mode: return immediately
        let capturedModelName = modelName
        let capturedSid = sid
        let capturedTaskName = taskName
        let capturedPendingId = pendingId
        let capturedSendCompletionNotification = sendCompletionNotification
        Task { @MainActor in
            for await processing in vm.$isProcessing.values {
                if !processing { break }
            }

            // [T-shortcuts-diag-and-pending] Loop finished.
            ShortcutRunTracker.markCompleted(recordId: capturedPendingId, reason: "async.done")

            let summary = String(SendPromptIntent.extractResponseText(from: vm).prefix(200))

            if capturedSendCompletionNotification {
                ShortcutNotification.post(
                    id: "shortcut-done-\(capturedSid)",
                    title: AppLocalized("Minis: \(capturedTaskName) Done"),
                    body: "\(capturedModelName): \(summary)",
                    sessionId: capturedSid
                )
            }
        }

        let result = SendPromptResult(
            sessionId: sid,
            modelName: modelName,
            status: "Running",
            isNewSession: true,
            prompt: task.prompt
        )

        return .result(value: result, dialog: IntentDialog(stringLiteral: AppLocalized("\(taskName) started with \(modelName).")))
    }

    // This intent previously declared no `parameterSummary`. AppIntents uses the
    // summary as the action card's layout, so without one the card can render
    // title-only with no inline editors (the #121 failure mode) — which would
    // leave `sendCompletionNotification` with no way to be found or toggled.
    // `task` goes on the Summary line since it is the one required choice; the
    // rest are optional refinements under "Show More".
    static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$task) in Minis") {
            \.$files
            \.$model
            \.$waitForResult
            \.$sendCompletionNotification
            \.$speechMode
        }
    }
}
