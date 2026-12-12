package com.openminis.app.ui.chat

// [T-android-split-chat] Chat data models extracted verbatim from
// ChatViewModel.kt: StreamingDelta, ChatMessage, QueuedPrompt,
// ToolBlockStatus, SlashCommand, AssistantBlock. Full import block copied
// from ChatViewModel.kt (unused=warnings). Visibility unchanged (public).

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import androidx.compose.foundation.lazy.LazyListState
import com.openminis.app.agent.Level
import com.openminis.app.agent.ToolLoopDetector
import com.openminis.app.browser.BrowserActionInput
import com.openminis.app.browser.BrowserTabPool
import com.openminis.app.data.db.MessageEntity
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Compress
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Lightbulb
import androidx.compose.material.icons.filled.Psychology
import androidx.compose.material.icons.outlined.Build
import androidx.compose.material.icons.outlined.Extension
import com.openminis.app.data.BPETokenizer
import com.openminis.app.data.ContextOffload
import com.openminis.app.data.ContextPolicy
import com.openminis.app.logging.AppLogger
import com.openminis.app.data.FileMentionIndex
import com.openminis.app.data.db.CompactMarkerEntity
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.AgentToolDefinition
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.LLMStreamChunk
import com.openminis.app.data.model.LLMUsage
import com.openminis.app.data.model.ModelGroup
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.R
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.data.repository.MemoryRepository
import com.openminis.app.data.repository.ProviderRepository
import com.openminis.app.provider.ImageBudget
import com.openminis.app.provider.LLMProvider
import com.openminis.app.provider.ProviderFactory
import com.openminis.app.sandbox.ExecutionCoordinator
import com.openminis.app.terminal.MinisOpenUrlBroker
import com.openminis.app.terminal.MinisUrlMarker
import com.openminis.app.tools.AgentTools
import com.openminis.app.tools.FileEditTool
import com.openminis.app.tools.FileReadTool
import com.openminis.app.tools.FileWriteTool
import com.openminis.app.tools.MemoryTools
import com.openminis.app.tools.ReadImageTool
import com.openminis.app.tools.ToolExecutionResult
import com.openminis.app.offload.OffloadPermissionManager
import com.openminis.app.service.SessionActivityTracker
import com.openminis.app.service.SessionConcurrencyManager
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield
import org.json.JSONObject

/**
 * Per-message streaming snapshot — the high-frequency fields that
 * [ChatViewModel.updateAssistantMessage] used to write straight into
 * [ChatMessage] (and re-publish via the `messages` StateFlow on every
 * token). Splitting them off into a side-channel
 * ([ChatViewModel.streamingById]) keeps the `messages` reference stable
 * during a turn, so the ChatScreen top-level composable's reads
 * (`messages.any/.associate/.isNotEmpty/.lastOrNull`) don't recompose on
 * every token — only on message-level structural changes (new message,
 * delete, retry, etc.).
 *
 * Renderers that care about streaming content subscribe per-item; the
 * effective render value is `streamingById[id]?.content ?: message.content`
 * (and analogously for the other fields). At the end of a streaming turn
 * the side-channel is drained back into the canonical message and the
 * map entry is removed.
 */
data class StreamingDelta(
    val content: String,
    val toolBlocks: List<AssistantBlock>,
    val isAwaitingModelResponse: Boolean,
)

/**
 * [T-android-usage-capsule-time] One assistant turn's token counts, parsed from
 * the `token_usage` JSON column.
 *
 * The column is written as a JSON literal by ChatViewModel.persistAssistantTurn;
 * this reads the same five keys back. Parsing is total — a malformed or partial
 * row yields null rather than throwing, because a bad usage string must never
 * stop a message from rendering.
 */
data class ChatTokenUsage(
    val inputTokens: Int,
    val outputTokens: Int,
    val cacheCreationTokens: Int,
    val cacheReadTokens: Int,
    val latestContextTokens: Int,
) {
    companion object {
        fun parse(json: String?): ChatTokenUsage? {
            if (json.isNullOrBlank()) return null
            return runCatching {
                val o = org.json.JSONObject(json)
                val u = ChatTokenUsage(
                    inputTokens = o.optInt("inputTokens", 0),
                    outputTokens = o.optInt("outputTokens", 0),
                    cacheCreationTokens = o.optInt("cacheCreationTokens", 0),
                    cacheReadTokens = o.optInt("cacheReadTokens", 0),
                    latestContextTokens = o.optInt("latestContextTokens", 0),
                )
                // An all-zero row carries nothing worth a capsule.
                if (u.inputTokens == 0 && u.outputTokens == 0 &&
                    u.cacheReadTokens == 0 && u.cacheCreationTokens == 0 &&
                    u.latestContextTokens == 0
                ) null else u
            }.getOrNull()
        }
    }
}

data class ChatMessage(
    val id: String,
    val role: String,
    val content: String,
    val isStreaming: Boolean = false,
    // True while waiting on the network for the next model response chunk —
    // either before the first chunk of a turn, or in the gap after tool results
    // are sent back and before the next turn starts streaming. Cleared the moment
    // the next content chunk (text / thinking / tool_use) arrives.
    val isAwaitingModelResponse: Boolean = false,
    val imageUris: List<Uri> = emptyList(),
    // [FIX-261121-11] Parallel to imageUris: the image's original (in the
    // session's uploads folder) when imageUris holds the smaller copy the
    // model was sent; empty, or shorter, for images stored before, whose
    // imageUris entry is the original itself.
    val imageOriginalUris: List<Uri?> = emptyList(),
    val attachmentNames: List<String> = emptyList(),
    // T150: file:// URIs of non-image attachments that the user bubble's
    // file chip taps into FilePreviewScreen. Aligned with the non-image
    // suffix of `attachmentNames` (after the imageUris-many image entries).
    val attachmentUris: List<Uri> = emptyList(),
    val toolBlocks: List<AssistantBlock> = emptyList(),
    // T300: thinking-level snapshot at the moment this assistant message
    // was created. Used by the chat UI to suppress the "Deep Thinking"
    // collapsible when the user's per-session toggle is OFF (forced-
    // reasoning models on OpenRouter still emit reasoning_content even
    // though the wire request omits the reasoning field — see the T300
    // analysis report for why we hide rather than silence). In-memory
    // only; assistant messages restored from DB get null and fall back
    // to the chat's current thinking level at render time.
    val thinkingLevel: com.openminis.app.data.model.ThinkingLevel? = null,
    val error: String? = null,
    // Queued user prompt awaiting injection into the running agent loop.
    // Mirrors iOS ChatMessage.isQueued / queuedPromptId.
    val isQueued: Boolean = false,
    val queuedPromptId: String? = null,
    // Set to true when this message belongs to a range that has been folded
    // into a compact summary marker. Mirrors iOS ChatMessage.isCompactedHistory:
    // the message stays in the UI, but renders at reduced opacity so the user
    // can still scroll/read it while seeing it's no longer in the model's
    // active context window.
    val isCompactedHistory: Boolean = false,
    // Every DB row id this UI message represents — usually a single id,
    // but consecutive assistant turns get merged in `loadSessionMessages`
    // and the merged bubble carries every source row's id here. Phase
    // 2.5 boundary resolution looks up `lastCompactedMessageId` /
    // `firstKeptMessageId` against this set so a merged-into-tail row
    // still locates the right divider position. Mirrors iOS
    // ChatMessage.sourceSortOrder, which serves the same UI↔raw mapping
    // role (AIChatViewModel.swift:3411, 3421).
    val sourceDbIds: List<String> = emptyList(),
    // [T-android-usage-capsule-time] Token usage for this assistant turn and
    // the instant it finished, for the capsule under the bubble.
    //
    // `completedAt` is the persisted row's `created_at`, which IS the
    // completion time here and not the request time: ChatRepository.append-
    // Message stamps `createdAt = now` in the same call that writes
    // `tokenUsage`, and ChatViewModel only makes that call once the turn has
    // produced its usage. So no new column was needed.
    //
    // Both are null for a user message, for an assistant turn still streaming,
    // and for rows written before usage was recorded — the capsule renders
    // only when usage is present.
    val tokenUsage: ChatTokenUsage? = null,
    val completedAt: Long? = null,
) {
    /**
     * [T-bridge-message-ui-leak-android] True when this UI message is the
     * internal role-alternation bridge that `injectQueuedPromptsAsNewTurn`
     * inserts into `agentHistory` (see ChatViewModel). It is an internal
     * LLM-facing message and must NEVER render as a chat bubble.
     *
     * On Android the bridge goes into `agentHistory` ONLY (never persisted
     * to the DB, never appended to `_messages`), so it cannot currently
     * leak through any UI path — unlike iOS, where a persisted bridge row
     * leaked after the 2026-07-23 wording change. This property exists as a
     * belt-and-suspenders filter (applied at the `uiMessages` sink) so a
     * future refactor that accidentally routes the bridge into `_messages`
     * still can't surface it. Mirrors iOS `ChatMessage.isInternalBridge`.
     */
    // [FIX-261127-ANDROID-ALIGN] ...or a hidden user nudge, as iOS
    // `RawMessage.isInternalBridge` ("an assistant bridge or a hidden user
    // nudge"): a nudge row synced from another platform never becomes a bubble.
    val isInternalBridge: Boolean
        get() = (role == "assistant" && isInternalBridgeText(content)) ||
            (role == "user" && isInternalUserNudgeText(content))

    companion object {
        /** Bridge wording older builds put before a user follow-up injected
         *  mid-loop. [T-bridge-to-reminder] No longer written: an assistant
         *  line in history is something the model learns to say (iOS sid
         *  AA40533E: the model wrote this sentence itself, it rendered and was
         *  saved). Kept so a message carrying it is still recognised. */
        internal const val INTERNAL_BRIDGE_TEXT =
            "(Interrupted mid-task by a new user message. Decide based on the new " +
                "message and overall context whether the prior task should continue — do " +
                "not forget or abandon it unless the user explicitly says to stop, or the " +
                "new message makes clear it is no longer needed.)"

        /** [T-scheduled-preemptive-insert] Bridge before a scheduled fire
         *  slipped in between tool calls: a pause, not a change of course. */
        /**
         * [T-android-scheduled-resume-nudge] The one-shot hidden user turn sent
         * when the model answered a scheduled fire inserted between tool calls
         * and then stopped, although the task it interrupted may not be done.
         * Verbatim from iOS RawMessage.scheduledResumeNudgeText (c9131e862).
         * Starts with <system-reminder>, so it is never rendered.
         */
        internal const val SCHEDULED_RESUME_NUDGE_TEXT =
            "<system-reminder>The scheduled task above has been handled. If the task you were working on before it " +
                "arrived is not finished yet, continue it now from where you left off; if it is already complete, " +
                "reply briefly and stop.</system-reminder>"

        /**
         * [FIX-261127-SUBAGENT-QUEUE-ANDROID] Appended (agentHistory only, like
         * [QUEUED_INTERRUPT_REMINDER_TEXT]) to sub agent results slipped in at a
         * tool boundary: what this is, that it is not the tool result above,
         * and that the unfinished task resumes after.
         * [FIX-261127-ANDROID-ALIGN] Verbatim iOS
         * `SubAgentInsertText.midTaskReminder(resultCount:)` / Windows
         * `sub_agent_mid_task_reminder`, singular or plural with the count.
         */
        internal fun subAgentResultInsertReminder(resultCount: Int): String {
            val one = resultCount == 1
            val what = if (one) "A sub agent's result" else "$resultCount sub agents' results"
            return "<system-reminder>$what arrived and ${if (one) "was" else "were"} inserted here — not your " +
                "last tool result, not a user request. Use ${if (one) "it" else "them"} where relevant, then " +
                "resume your unfinished prior task.</system-reminder>"
        }

        /**
         * [FIX-261127-SUBAGENT-QUEUE-ANDROID] The one-shot resume nudge after
         * sub agent results inserted between tool calls, when the model read
         * them and stopped. Same shape as [SCHEDULED_RESUME_NUDGE_TEXT].
         * [FIX-261127-ANDROID-ALIGN] Verbatim iOS
         * `RawMessage.subAgentResumeNudgeText` / Windows
         * `SUB_AGENT_RESUME_NUDGE_TEXT`, so a synced row is one text everywhere.
         */
        internal const val SUBAGENT_RESUME_NUDGE_TEXT =
            "<system-reminder>The sub agent results above have been taken in. If the task you were working on " +
                "before they arrived is not finished yet, continue it now from where you left off; if it is " +
                "already complete, reply briefly and stop.</system-reminder>"

        /**
         * [FIX-261127-ANDROID-ALIGN] Hidden USER-role rows: sent to the model,
         * never shown. Verbatim, in order, iOS `RawMessage.internalUserNudgeTexts`
         * and Windows `INTERNAL_USER_NUDGE_TEXTS`. A row carrying one of these
         * may come from another platform through sync, so the set is the
         * union every build writes, not only what Android itself sends.
         * Android's general rule (a user row that is only a <system-reminder>
         * gets no bubble) already hides them; this exact match is the second
         * guard, independent of the reminder-stripping regex.
         */
        internal val INTERNAL_USER_NUDGE_TEXTS: List<String> = listOf(
            SCHEDULED_RESUME_NUDGE_TEXT,
            "<system-reminder>If you are waiting on the user to choose or approve something, ask it with " +
                "user_ask.</system-reminder>",
            "<system-reminder>This note is from the app, not from the user. Your last user_ask call was not " +
                "sent: its arguments were empty or incomplete, so the user saw no question. The user tapped " +
                "Retry. Call user_ask again now with `questions` filled in completely. This note is not an " +
                "answer to any question and does not approve or authorize any action.</system-reminder>",
            "<system-reminder>This note is from the app, not from the delegating agent. Your last reply " +
                "contained no text, so the delegating agent has received nothing from you. Tools are no longer " +
                "available. Write your final answer now from what you already have: the deliverable itself, " +
                "what you finished, what failed (including any tool error above) and what is left. Mark " +
                "anything you could not verify as unverified.</system-reminder>",
            "<system-reminder>The user has already answered your question card — the answers are in the " +
                "user_ask result above. Carry on with what they chose. If their choice means nothing more to " +
                "do, end your turn without replying.</system-reminder>",
            SUBAGENT_RESUME_NUDGE_TEXT,
        )

        /** iOS `RawMessage.isInternalUserNudgeText`: exactly one nudge once trimmed. */
        fun isInternalUserNudgeText(text: String): Boolean {
            val trimmed = text.trim()
            return INTERNAL_USER_NUDGE_TEXTS.any { trimmed == it }
        }

        /** [T-bridge-to-reminder] No longer written either; the inserted
         *  envelope's own reminder ([ScheduledTaskMarker.insertionReminder])
         *  says to resume the unfinished task. */
        internal const val SCHEDULED_INSERT_BRIDGE_TEXT =
            "(Pausing briefly between tool calls: a scheduled task has just fired and is delivered next. " +
                "I will deal with it, then pick up the task I was working on where I left off.)"

        /**
         * [T-bridge-to-reminder] Appended as the LAST content part of a user
         * follow-up injected between two tool steps (the history tail is the
         * tool_result), in place of the old assistant bridge. User-side and a
         * <system-reminder>, so the model reads it instead of learning to say
         * it. Verbatim from iOS `RawMessage.queuedInterruptReminderText`.
         * Model-facing only: it goes into agentHistory, not the persisted row.
         */
        internal const val QUEUED_INTERRUPT_REMINDER_TEXT =
            "<system-reminder>This note is from the system, not something the user wrote. The user sent the " +
                "message above while you were in the middle of a task. Decide from that message and the " +
                "conversation so far whether the earlier task should continue; do not forget or abandon it unless " +
                "the user explicitly asks you to stop or the message makes clear it is no longer needed. Do not " +
                "repeat or mention this note.</system-reminder>"

        /**
         * Every bridge text this app has ever generated. Matching only the
         * current constant would miss a message produced by an OLDER build
         * carrying the previous wording — exactly the leak class iOS hit after
         * its 2026-07-23 wording change (d2e111e9). Match against the full set
         * so old and new bridges are both recognized. Mirrors iOS
         * `RawMessage.internalBridgeTexts`.
         */
        private val INTERNAL_BRIDGE_TEXTS = listOf(
            INTERNAL_BRIDGE_TEXT,
            SCHEDULED_INSERT_BRIDGE_TEXT,
            // Pre-2026-07-23 wording.
            "(Interrupted mid-task to handle your new message. Will return to the prior task after.)",
        )

        /** True when [text] is any known internal-bridge string. Trims
         *  leading/trailing whitespace to tolerate encoding drift from any
         *  round-trip, matching iOS `RawMessage.isInternalBridgeText`. */
        fun isInternalBridgeText(text: String): Boolean {
            val trimmed = text.trim()
            return INTERNAL_BRIDGE_TEXTS.any { trimmed == it }
        }
    }
}

/** A user prompt queued while the agent loop is still running. Mirrors iOS QueuedPrompt. */
data class QueuedPrompt(
    val id: String,
    val text: String,
    val attachments: List<InputAttachment> = emptyList(),
    /** [T-p2-gentle-injection] Who queued it — decides whether it may cut the
     *  running plan short at the next tool boundary (USER) or must wait for
     *  the loop to end on its own (PROGRAMMATIC). */
    val origin: QueuedPromptOrigin = QueuedPromptOrigin.USER,
    /** [T-scheduled-tool-prefill] Tool calls run as the first turn of the
     *  loop that carries this prompt, before the model is asked. Only a
     *  scheduled task sets these; a typed follow-up never has any. */
    val prefill: List<com.openminis.app.scheduled.PrefilledToolCall> = emptyList(),
    /** [T-scheduled-preemptive-insert] Id of the scheduled task whose fire
     *  this is, or null for anything else. Set at enqueue from the
     *  <scheduled_task> envelope, and only for PROGRAMMATIC prompts — a user
     *  typing the tag by hand does not become a scheduled fire. */
    val scheduledTaskId: String? = null,
    /** [T-callback-queued-reminder] The running loop has already told the
     *  model this finished sub agent callback is waiting; see
     *  [QueuedCallbackReminder]. In memory only. */
    val reminderSent: Boolean = false,
) {
    val isScheduledFire: Boolean get() = scheduledTaskId != null
}

/**
 * [T-p2-gentle-injection] Origin of a queued prompt.
 *
 * A USER follow-up typed while the agent is busy is an interruption by
 * intent ("怎么样了" — stop the plan, answer me), so the agent loop injects
 * it the moment the current tool call closes (T-android-queued-message-
 * interrupt-on-toolclose). A PROGRAMMATIC prompt — a scheduled job firing,
 * a background helper reporting back, an RPC/CLI send — carries no such
 * intent: it is new information for the NEXT turn, and cutting a running
 * shell_execute→read→edit plan short to deliver it is exactly the "helper
 * result interrupted my sleep 90" report. Those wait for the loop to end
 * and are drained as a fresh turn, like a follow-up the user typed after
 * the agent went idle.
 */
enum class QueuedPromptOrigin { USER, PROGRAMMATIC }

/**
 * Execution status of an assistant tool block. Mirrors iOS `ToolBlockStatus`
 * plus two Android-only granularity states for UI animation:
 *
 *  - `STREAMING`: partial tool-input JSON is still arriving (iOS `.streaming(bytes:)`).
 *  - `PENDING`: tool JSON is complete, waiting for the execution dispatcher
 *    to start. Brief window between ToolCallComplete and `executeTool()`
 *    invocation — visible when the agent pipelines multiple tool calls.
 *  - `RUNNING`: tool body is executing (iOS `.running`).
 *  - `SUCCESS`: tool returned without error (iOS `.success`).
 *  - `FAILED`: tool returned an error (iOS `.failed(message:)`).
 *  - `CANCELLED`: user cancelled mid-execution (iOS `.cancelled`).
 *  - `TIMEOUT`: wrapper timeout hit before the tool returned — distinct from
 *    FAILED so the UI can render a clock icon instead of a generic error.
 */
enum class ToolBlockStatus {
    STREAMING, PENDING, RUNNING, SUCCESS, FAILED, CANCELLED, TIMEOUT
}

/** Slash command descriptor shown in the "/" popup. Mirrors iOS SlashCommand. */
data class SlashCommand(
    val id: String,
    val icon: androidx.compose.ui.graphics.vector.ImageVector,
    val title: String,
    val subtitle: String,
    /**
     * [T-skill-slash a88ea8f9] True when this row was synthesized from an
     * installed Skill (vs. a built-in command). Skill rows fill the
     * composer with `/<name>` on tap and dismiss the menu — the actual
     * SKILL.md reading + behavior happens model-side when the message is
     * sent (skills already get injected into the system prompt via
     * SkillRepository.enabledForSession). Default false so existing
     * built-in rows construct unchanged.
     */
    val isSkill: Boolean = false,
    /**
     * [T-mcp-integration-android] True when this row was synthesized from a
     * configured MCP server (vs. a built-in command or a skill). Distinct from
     * [isSkill] so the picker can tag MCP rows with [mcp] + a wrench icon and
     * skills with ⚡. Tapping fills the composer with the server name; the
     * actual discovery/call happens model-side via minis-mcp-cli.
     *
     * [T-android-mcp-slash-dispatch] READ BY `ChatViewModel.executeSlashCommand`,
     * which routes `isSkill || isMcp` down the composer-fill path. That reader
     * was missing until GH#372: the flag was written here and consulted
     * nowhere, so tapping an MCP row fell through to the built-in-id dispatch
     * and silently cleared the composer. If you add another row KIND, give it a
     * flag AND a reader in that guard — a write-only flag is invisible to
     * review and to the type system alike.
     */
    val isMcp: Boolean = false,
)

data class AssistantBlock(
    val id: String,
    val kind: String,       // "text", "tool_use", "thinking", "info"
    val content: String = "",
    val toolStatus: ToolBlockStatus? = null,
    val toolTitle: String = "",
    val toolName: String = "",
    val toolArgs: String = "",   // raw JSON args for UI rendering (command, path, old_string, etc.)
    val durationMs: Long = 0L,
    val startTimeMs: Long = 0L,
    /** Page URL at time of browser action execution (mirrors iOS AssistantBlock.browserURL). */
    val browserURL: String? = null,
    /** Local file path to screenshot JPEG (mirrors iOS AssistantBlock.imageFilePath). */
    val imageFilePath: String? = null,
    /**
     * [T-android-gemini3-thoughtsig / #179] Gemini 3.x thought signature for a
     * tool_use block. Carried here so [buildTurnParts] (the persistence path,
     * which rebuilds ToolUse parts from blocks) can round-trip it to the DB.
     * Null for non-Gemini providers and thinking-off Gemini calls.
     */
    val thoughtSignature: String? = null,
) {
    val isText: Boolean get() = kind == "text"
}
