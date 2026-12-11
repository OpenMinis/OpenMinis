package com.openminis.app.delivery

import java.util.UUID

/**
 * Envelope for one cross-session delivery.
 *
 * Wire shape (stored as the text part of a normal user-role message, so the
 * model sees it verbatim and no messages-table column is needed):
 *
 * ```
 * <session_delivery id="…" kind="direct|summary" sender="<sessionId>"
 *                   sender_title="…" at="<epochMillis>">
 * <system-reminder>…reply instructions, direct only…</system-reminder>
 * BODY
 * </session_delivery>
 * ```
 *
 * The UI shows only BODY; the raw row stays in LLM history. Parsing mirrors
 * [com.openminis.app.scheduled.ScheduledTaskMarker]: never throws, tolerates
 * hand-typed text, and takes the LAST closing tag so a body containing the
 * literal tag cannot truncate itself.
 */
data class SessionDeliveryMarker(
    val id: String,
    val kind: Kind,
    /** Session id of the sender — the reply target for the recipient. */
    val senderId: String,
    val senderTitle: String,
    val atMs: Long,
    /** The message as the user should read it, with the reply reminder removed. */
    val body: String,
) {
    enum class Kind(val wire: String) {
        DIRECT("direct"),
        SUMMARY("summary");

        companion object {
            fun fromWire(value: String?): Kind? = entries.firstOrNull { it.wire == value }
        }
    }

    companion object {
        const val TAG = "session_delivery"

        fun isMarkerText(text: String): Boolean =
            text.startsWith("<$TAG ") || text.startsWith("<$TAG>")

        fun parse(text: String): SessionDeliveryMarker? {
            if (!isMarkerText(text)) return null
            val openEnd = text.indexOf('>').takeIf { it >= 0 } ?: return null
            val attrStart = (TAG.length + 1).coerceAtMost(openEnd)
            val attrs = parseAttributes(text.substring(attrStart, openEnd))
            val id = attrs["id"]?.takeIf { it.isNotEmpty() } ?: return null
            val kind = Kind.fromWire(attrs["kind"]) ?: return null
            val sender = attrs["sender"].orEmpty()
            val after = text.substring(openEnd + 1)
            val close = after.lastIndexOf("</$TAG>")
            val rawBody = (if (close >= 0) after.substring(0, close) else after).trim()
            return SessionDeliveryMarker(
                id = id,
                kind = kind,
                senderId = sender,
                senderTitle = attrs["sender_title"].orEmpty(),
                atMs = attrs["at"]?.toLongOrNull() ?: 0L,
                body = stripLeadingReminder(rawBody),
            )
        }

        /** The visible body without the envelope. */
        fun stripMarker(text: String): String = parse(text)?.body ?: text

        fun buildEnvelope(
            kind: Kind,
            senderId: String,
            senderTitle: String,
            atMs: Long,
            body: String,
            replyHint: String? = null,
        ): String = buildString {
            append("<").append(TAG)
            append(" id=\"").append(escapeAttr(UUID.randomUUID().toString())).append('"')
            append(" kind=\"").append(kind.wire).append('"')
            append(" sender=\"").append(escapeAttr(senderId)).append('"')
            append(" sender_title=\"").append(escapeAttr(senderTitle.replace('\n', ' '))).append('"')
            append(" at=\"").append(atMs).append('"')
            append(">\n")
            if (replyHint != null) {
                append("<system-reminder>").append(replyHint).append("</system-reminder>\n")
            }
            append(body)
            append("\n</").append(TAG).append(">")
        }

        /** What a direct recipient is told about replying through the same tool. */
        fun replyHint(senderSessionId: String): String =
            "You received a message from another session. If a reply is appropriate, call the " +
                "session_message tool with action=\"send\" and target_session_id=" +
                "\"$senderSessionId\" (the sender id from this envelope). Do not use shell to reply."

        private fun stripLeadingReminder(body: String): String {
            if (!body.startsWith("<system-reminder>")) return body
            val end = body.indexOf("</system-reminder>")
            if (end < 0) return body
            return body.substring(end + "</system-reminder>".length).trimStart()
        }

        private fun parseAttributes(s: String): Map<String, String> {
            val out = mutableMapOf<String, String>()
            var rest = s
            while (true) {
                val eq = rest.indexOf('=').takeIf { it >= 0 } ?: break
                val key = rest.substring(0, eq).trim()
                val afterEq = rest.substring(eq + 1)
                val q = afterEq.indexOf('"').takeIf { it >= 0 } ?: break
                val endQ = afterEq.indexOf('"', q + 1).takeIf { it >= 0 } ?: break
                if (key.isNotEmpty()) out[key] = unescapeAttr(afterEq.substring(q + 1, endQ))
                rest = afterEq.substring(endQ + 1)
            }
            return out
        }

        internal fun escapeAttr(value: String): String = value
            .replace("&", "&amp;")
            .replace("<", "&lt;")
            .replace(">", "&gt;")
            .replace("\"", "&quot;")

        internal fun unescapeAttr(value: String): String = value
            .replace("&quot;", "\"")
            .replace("&gt;", ">")
            .replace("&lt;", "<")
            .replace("&amp;", "&")
    }
}
