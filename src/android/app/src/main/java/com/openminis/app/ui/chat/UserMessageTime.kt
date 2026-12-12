package com.openminis.app.ui.chat

import com.openminis.app.agent.jobs.AgentCallback
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.scheduled.ScheduledTaskMarker
import java.time.Instant
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/**
 * [FIX-261029-09] The current time the model is told, on the user's prompts
 * instead of in the system prompt. Port of iOS `UserMessageTime`.
 *
 * GH #503 / #357 / #216: the date sat in the system prompt ("Runtime
 * context"), before the whole history, so every change to it made the model
 * read the entire cached prefix again. Now each prompt the user sends carries
 * the minute it was sent, stored with the message ([com.openminis.app.data.db.MessageEntity.sentTime])
 * and re-sent as stored: recomputing it (or its time zone) on a later request
 * would change the history again.
 *
 * [FIX-261029-22] Not every prompt gets one: only when more than
 * [RESTAMP_INTERVAL_MS] passed since the session's last stamp ([isDue]), as on
 * iOS and Windows. "The last stamp" is the newest user row that HAS a
 * sentTime ([com.openminis.app.data.repository.ChatRepository.lastSentTime]),
 * not the newest user row: 10:00 stamped, 10:05 and 10:10 not, 10:16 stamped.
 * Rows that never get one (a sub agent's callback, a sub agent's session)
 * take no part. The decision is made once at send and stored; rows written before
 * stamps stay unstamped, rows synced or restored keep their own stamp, and
 * each device decides for its own new prompts (no lock).
 */
object UserMessageTime {
    private val FORMAT: DateTimeFormatter =
        DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm xxx", Locale.US)

    /** Stamp when MORE than this passed since the last stamp (15:00 exactly is not). */
    const val RESTAMP_INTERVAL_MS: Long = 15 * 60 * 1000L

    /**
     * The system prompt's sentence about the stamp, word for word the same on
     * iOS and Windows. Fixed text: it is part of the cached prefix.
     */
    const val PROMPT_SENTENCE: String =
        "A user message may end with [Current time: YYYY-MM-DD HH:MM ±HH:MM], the time it was sent. " +
            "It is added only when more than 15 minutes have passed since the previous one, " +
            "so a user message without it was sent at most 15 minutes after the latest stamp before it. " +
            "For the exact time now, run `date`."

    /**
     * The instant (epoch millis) a stored stamp names, start of its minute,
     * read with its own offset so a stamp from another time zone compares as
     * absolute time. null when it does not parse.
     */
    fun epochMillis(stamp: String): Long? =
        runCatching { OffsetDateTime.parse(stamp, FORMAT).toInstant().toEpochMilli() }.getOrNull()

    /**
     * Whether a prompt eligible for a stamp ([stamps]) gets one now: when the
     * session has none yet, when the last one does not parse, when the clock is
     * behind it, or when more than [intervalMs] passed. Measured from the
     * start of the stamp's minute, so "within 15 minutes of the stamp" holds
     * for the time the model reads.
     */
    fun isDue(nowMillis: Long, lastStamp: String?, intervalMs: Long = RESTAMP_INTERVAL_MS): Boolean {
        val last = lastStamp?.let(::epochMillis) ?: return true
        val elapsed = nowMillis - last
        return elapsed < 0 || elapsed > intervalMs
    }

    /** "2026-10-29 10:42 +08:00": minute, numeric UTC offset. */
    fun stamp(epochMillis: Long, zone: ZoneId = ZoneId.systemDefault()): String =
        FORMAT.format(Instant.ofEpochMilli(epochMillis).atZone(zone))

    /** What the model reads at the end of the prompt. */
    fun note(stamp: String): String = "[Current time: $stamp]"

    /**
     * [PAR-261107-01] Whether a prompt gets a stamp: text a person wrote
     * (typed, queued, edited and re-sent, CLI / RPC) and a scheduled task's
     * `<scheduled_task>` fire (GH #201), which is treated as a user message:
     * it fires at a time the user chose, and the model needs today's date for
     * it. Same rule as typed text - only when due ([isDue]), the delivery
     * time, never in a sub agent's session or without text ([hasText] on
     * [stampText]). An `<agent_callback>` of any kind (a sub agent's report,
     * progress note, expiry warning) is machine-written and gets none. A fire
     * is delivered alone, never merged with typed text, so reading the
     * envelope at the start is enough.
     */
    fun stamps(promptText: String): Boolean = callbackKind(promptText) == null

    /**
     * [PAR-261107-01] The text [hasText] is asked about: the task's own prompt
     * for a `<scheduled_task>` fire (the envelope, prefill note and insertion
     * reminder are app-written), the prompt itself otherwise. A fire whose
     * task prompt is empty is therefore not stamped, like an image alone.
     */
    fun stampText(promptText: String): String {
        val t = promptText.trimStart()
        if (!ScheduledTaskMarker.isMarkerText(t)) return promptText
        return ScheduledTaskMarker.parse(t)?.prompt
            ?: t.substringAfter('>', "").substringBeforeLast("</${ScheduledTaskMarker.TAG}>")
    }

    /**
     * [FIX-261029-23] Whether the prompt has text the user wrote. A prompt
     * with none (an image, a file, attachments only) never gets a stamp, so
     * it never gains a part that is just the note and reads the same with or
     * without one. Only spaces and line breaks count as none: stamped, it
     * would again be a message of the note alone. `text` is the user's typed
     * text (send's trimmed input, the queued prompts' joined text), not the
     * parts, which also hold app-written text (image placeholders, the
     * attached-files block, reminders). Same rule as iOS / Windows.
     */
    fun hasText(text: String): Boolean = text.isNotBlank()

    /**
     * The `kind` of a prompt that is an `<agent_callback>`, else null. A
     * callback this build cannot parse reads as "" (still a callback, no
     * stamp). Android's scheduled fires use `<scheduled_task>`, not a callback,
     * so they read as null here and are stamped ([stamps]).
     */
    fun callbackKind(promptText: String): String? {
        val t = promptText.trimStart()
        if (!AgentCallback.isCallbackText(t)) return null
        return AgentCallback.parse(t)?.kind?.wire ?: ""
    }

    /** `text` with the note appended. */
    fun appending(text: String, stamp: String): String =
        if (text.isEmpty()) note(stamp) else text + "\n\n" + note(stamp)

    /**
     * A request-side user message with its stored send time appended after a
     * blank line: to `content`, and to the last text part of `contentParts`
     * (providers prefer it when present; OpenAI joins text parts with no
     * separator, so a part of its own read "hi[Current time: ...]"). A
     * message without a text part (an image alone) gets the note as its own
     * part, as on iOS / Windows. Used both when a prompt is first
     * added to the history and when history is rebuilt from the database
     * (toLLMMessage), so a replay sends the same bytes. The stored parts and
     * the UI never contain it. A null stamp leaves the message unchanged.
     *
     * [FIX-261029-23] A prompt without user text is no longer stamped, so a
     * new message never takes the own-part branch; it stays for messages
     * stamped before that (an image alone, sent between FIX-261029-09 and
     * FIX-261029-23), whose stored sentTime is still re-sent as it was so
     * their bytes, and the cached prefix behind them, do not change.
     */
    fun withNote(m: LLMMessage, stamp: String?): LLMMessage {
        if (stamp == null) return m
        return m.copy(
            content = appending(m.content, stamp),
            contentParts = withNoteOnParts(m.contentParts, stamp),
        )
    }

    private fun withNoteOnParts(parts: List<AgentContentPart>, stamp: String): List<AgentContentPart> {
        if (parts.isEmpty()) return parts
        val last = parts.indexOfLast { it is AgentContentPart.Text }
        if (last < 0) return parts + AgentContentPart.Text(note(stamp))
        return parts.toMutableList().also {
            it[last] = AgentContentPart.Text(appending((parts[last] as AgentContentPart.Text).text, stamp))
        }
    }
}
