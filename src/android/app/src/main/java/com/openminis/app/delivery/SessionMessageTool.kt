package com.openminis.app.delivery

import android.content.Context
import com.openminis.app.data.model.AgentToolDefinition
import com.openminis.app.data.model.AgentToolParam
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.debug.HeadlessChatRunner
import com.openminis.app.sandbox.RootfsManager
import com.openminis.app.sandbox.SessionMounts
import com.openminis.app.tools.ToolExecutionResult
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

/**
 * Agent-only cross-session delivery.
 *
 * Three actions share one tool so the model sees a single contract:
 * list the user's other sessions, send one a message (which makes that session
 * process it immediately), or report into the read-only summary inbox.
 *
 * The reverse direction needs no separate implementation: the recipient sees
 * the sender's session id in the delivery envelope and calls `send` back.
 */
object SessionMessageTool {
    const val NAME = "session_message"

    /** Direct messages above this many code points travel as a file link. */
    const val DIRECT_MAX_CODE_POINTS = 8192

    /** Tool-description budget for a summary notification. */
    const val SUMMARY_SOFT_MAX_CODE_POINTS = 300

    /** Hidden cap: anything longer is truncated to a file link. */
    const val SUMMARY_HARD_MAX_CODE_POINTS = 500

    fun definition(): AgentToolDefinition = AgentToolDefinition(
        name = NAME,
        description = "Send a message to another chat session, or report a summary into the user's " +
            "read-only message-summary inbox. The sender is filled in automatically from the current session.\n\n" +
            "action=\"list\": list the user's other sessions (id, title, recent activity). The current " +
            "session, hidden sub-agent sessions and the summary inbox are not listed. Use this first " +
            "when you need a target_session_id.\n\n" +
            "action=\"send\": deliver `message` to `target_session_id`. The target receives it as a new " +
            "user message and processes it automatically — do not also call shell or create a scheduled " +
            "task. The delivered message shows the sender's session id; to reply, call this tool again " +
            "with action=\"send\" and that id as target_session_id. Keep a direct message at or under " +
            "8192 characters; when it is longer, the platform stores the full text in the target's " +
            "workspace and sends a Markdown file link such as " +
            "[完整内容](minis://workspace/deliveries/<file>) instead.\n\n" +
            "action=\"summary\": report to the \"消息汇总\" inbox (target fixed; only normal sessions can " +
            "send, and the inbox never replies). Keep the inline notification at or under 300 " +
            "characters — this is a hard requirement. For a longer report, write the complete text to a " +
            "file (for example /var/minis/shared/summaries/report.md) and put a Markdown link " +
            "[完整汇总](minis://shared/summaries/<file>) in `message`; the file content is unlimited. " +
            "Prefer a file link for anything longer than a short paragraph.",
        parameters = mapOf(
            "tool_title" to AgentToolParam(
                "string",
                "A concise 5-10 word summary shown to the user on the tool block. Use the same " +
                    "language as the user.",
            ),
            "action" to AgentToolParam(
                "string",
                "\"list\": show other sessions and their ids. \"send\": deliver `message` to " +
                    "`target_session_id`. \"summary\": report to the read-only summary inbox.",
                enumValues = listOf("list", "send", "summary"),
            ),
            "target_session_id" to AgentToolParam(
                "string",
                "action=\"send\" only: the id of the session that should receive the message. Get it " +
                    "from action=\"list\" or from the sender id shown in a delivered message.",
            ),
            "message" to AgentToolParam(
                "string",
                "action=\"send\" or \"summary\": the message body. For a summary, keep the inline part " +
                    "short and link to a file for the full text.",
            ),
        ),
        required = listOf("tool_title", "action"),
        propertyOrdering = listOf("tool_title", "action", "target_session_id", "message"),
    )

    suspend fun execute(
        context: Context,
        repo: ChatRepository,
        senderSessionId: String,
        senderTitle: String,
        argsJson: String,
        senderIsHelper: Boolean = false,
    ): ToolExecutionResult {
        // [T-message-summary] Defence in depth. The inbox screen has no agent
        // and helpers are not offered the tool, but a replayed/hallucinated
        // call must still not turn the read-only inbox into a sender or let a
        // child session report into the user's inbox.
        if (MessageSummarySession.isSummary(senderSessionId)) {
            return ToolExecutionResult("The message-summary inbox is read-only.", false)
        }
        if (senderIsHelper) {
            return ToolExecutionResult("Sub-agent sessions cannot message other sessions.", false)
        }
        val args = runCatching { JSONObject(argsJson) }.getOrElse {
            return ToolExecutionResult("Invalid arguments: ${it.message}", false)
        }
        val action = args.optString("action", "list").ifBlank { "list" }
        val sender = senderTitle.replace('\n', ' ').trim().ifEmpty { "Untitled" }
        return when (action) {
            "list" -> list(repo, senderSessionId)
            "send" -> send(context, repo, senderSessionId, sender, args)
            "summary" -> summary(repo, senderSessionId, sender, args)
            else -> ToolExecutionResult("Unknown action \"$action\". Use list, send or summary.", false)
        }
    }

    private suspend fun list(repo: ChatRepository, senderSessionId: String): ToolExecutionResult {
        val rows = withContext(Dispatchers.IO) {
            repo.dao.listRecentMovableSessions(senderSessionId, 50)
                .filter { !MessageSummarySession.isSummary(it.id) && !it.isChild }
        }
        val sessions = JSONArray()
        for (row in rows) {
            sessions.put(
                JSONObject()
                    .put("id", row.id)
                    .put("title", row.title?.ifBlank { null } ?: "Untitled")
                    .put("updated_at", row.updatedAt)
                    .put("last_message", row.lastMessage?.take(120).orEmpty()),
            )
        }
        return ToolExecutionResult(
            JSONObject().put("sessions", sessions).toString(),
            true,
        )
    }

    private suspend fun send(
        context: Context,
        repo: ChatRepository,
        senderSessionId: String,
        senderTitle: String,
        args: JSONObject,
    ): ToolExecutionResult {
        val targetId = args.optString("target_session_id").trim()
        if (targetId.isEmpty()) {
            return ToolExecutionResult("target_session_id is required for action=\"send\".", false)
        }
        if (targetId == senderSessionId) {
            return ToolExecutionResult("Cannot send a message to the current session.", false)
        }
        if (MessageSummarySession.isSummary(targetId)) {
            return ToolExecutionResult(
                "The message-summary inbox only receives action=\"summary\" messages.",
                false,
            )
        }
        val message = args.optString("message")
        if (message.isBlank()) {
            return ToolExecutionResult("message is required for action=\"send\".", false)
        }
        val target = withContext(Dispatchers.IO) { repo.getSession(targetId) }
            ?: return ToolExecutionResult("Session $targetId does not exist.", false)
        if (target.isChild) {
            return ToolExecutionResult("Session $targetId is a hidden sub-agent session.", false)
        }

            val body = if (codePointCount(message) <= DIRECT_MAX_CODE_POINTS) {
            message
        } else {
            val file = writeDeliveryFile(context, targetId, message)
            val count = codePointCount(message)
            "This message is long ($count characters); the full text is in:\n" +
                "[完整内容](minis://workspace/deliveries/${file.name})"
        }
        val envelope = SessionDeliveryMarker.buildEnvelope(
            kind = SessionDeliveryMarker.Kind.DIRECT,
            senderId = senderSessionId,
            senderTitle = senderTitle,
            atMs = System.currentTimeMillis(),
            body = body,
            replyHint = SessionDeliveryMarker.replyHint(senderSessionId),
        )
        val result = HeadlessChatRunner.prompt(
            context = context,
            sessionId = targetId,
            text = envelope,
            attachments = emptyList(),
            thinkingLevel = null,
            wait = false,
            timeoutMs = 0L,
        )
        val title = target.title?.ifBlank { null } ?: "Untitled"
        return when (result.status) {
            "Running", "Queued", "Completed" -> ToolExecutionResult(
                "Delivered to \"$title\" (${targetId}). It will process the message automatically. " +
                    "To reply later, use target_session_id=\"$senderSessionId\".",
                true,
            )
            "Rejected" -> ToolExecutionResult(
                "The target session rejected the message (${result.responseText ?: "rejected"}).",
                false,
            )
            else -> ToolExecutionResult(
                "Could not deliver to \"$title\": ${result.responseText ?: result.status}",
                false,
            )
        }
    }

    private suspend fun summary(
        repo: ChatRepository,
        senderSessionId: String,
        senderTitle: String,
        args: JSONObject,
    ): ToolExecutionResult {
        val message = args.optString("message")
        if (message.isBlank()) {
            return ToolExecutionResult("message is required for action=\"summary\".", false)
        }
        // 300 characters is the soft limit stated in the tool description;
        // the hidden hard cap is 500. Above it the delivery is refused (the
        // model should have sent a file link instead), and the error repeats
        // the 300-character guidance rather than admitting the 500 cap.
        if (codePointCount(message) > SUMMARY_HARD_MAX_CODE_POINTS) {
            return ToolExecutionResult(
                "The summary message is too long. Keep the inline notification at or under " +
                    "300 characters; for a longer report, write the complete text to a file and " +
                    "send a Markdown link such as " +
                    "[完整汇总](minis://shared/summaries/<file>).",
                false,
            )
        }
        val envelope = SessionDeliveryMarker.buildEnvelope(
            kind = SessionDeliveryMarker.Kind.SUMMARY,
            senderId = senderSessionId,
            senderTitle = senderTitle,
            atMs = System.currentTimeMillis(),
            body = message,
        )
        SessionSummaryInbox.append(repo, envelope)
        return ToolExecutionResult("Delivered to ${MessageSummarySession.TITLE_ZH}.", true)
    }

    internal fun codePointCount(text: String): Int = text.codePointCount(0, text.length)

    internal fun takeCodePoints(text: String, max: Int): String =
        if (codePointCount(text) <= max) text
        else text.substring(0, text.offsetByCodePoints(0, max))

    private suspend fun writeDeliveryFile(context: Context, targetId: String, text: String): File =
        withContext(Dispatchers.IO) {
            RootfsManager.getInstance(context).ensureSessionDirs(targetId)
            val dir = File(
                SessionMounts.sessionDir(context.filesDir, targetId, "workspace"),
                "deliveries",
            )
            if (!dir.exists()) dir.mkdirs()
            val name = "delivery-${System.currentTimeMillis()}-" +
                "${UUID.randomUUID().toString().take(8)}.md"
            File(dir, name).apply { writeText(text) }
        }
}
