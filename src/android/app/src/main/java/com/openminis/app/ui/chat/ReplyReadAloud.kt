package com.openminis.app.ui.chat

import com.openminis.app.speech.ToolSpeech

/**
 * [FIX-261104-15] The one read-aloud player for replies, shared by every
 * session (iOS VoiceOutputPlayer.shared). One player per view model let a
 * chat opened while another was still reading talk over it (seen on a Pixel
 * 6: two queues playing at once). A new turn in any session stops what is
 * being read; replies streaming in two sessions at once queue in arrival
 * order, as on iOS. Main thread only; lives for the process.
 */
internal object ReplyReadAloudHub {
    private var player: com.openminis.app.speech.ReadAloudPlayer? = null

    fun player(context: android.content.Context): com.openminis.app.speech.ReadAloudPlayer =
        player ?: com.openminis.app.speech.ReadAloudPlayer(context.applicationContext).also { player = it }

    fun existing(): com.openminis.app.speech.ReadAloudPlayer? = player
}

/** The calls [ReplyReadAloudFollower] makes on the read-aloud player. */
internal interface ReplyReader {
    fun appendText(chunk: String)
    fun flush()
    fun speakQueued(text: String)
    fun stop()
}

/**
 * [FIX-261104-15] Follows a session's streaming replies and feeds them to
 * read-aloud, the Android counterpart of iOS feedDynamicTTS being called from
 * the view model's SSE stream.
 *
 * It used to live in ChatScreen's voice-panel branch, so with the composer in
 * text mode no reply was ever read even with "Read replies" on, and it was
 * keyed on the last assistant id, so a second bubble in the same turn
 * restarted it and its stop() cut off the first one.
 *
 * Rules (iOS):
 *  - Only replies that stream while it follows are read; history never.
 *  - A new turn (streaming false → true) stops what is left of the previous
 *    turn's speech, once.
 *  - Within a turn every bubble is read in order: when one leaves the
 *    side-channel its final text is fed and flushed before the next one's.
 *  - A tool call is announced once its arguments are in (PENDING or later),
 *    in block order, after the text before it is flushed ([announceTools]).
 *
 * Feed it every (side-channel, isStreaming) snapshot via [onUpdate]; it keeps
 * what each bubble has been fed. [finalContent] reads a bubble's canonical
 * text once it has left the side-channel.
 */
internal class ReplyReadAloudFollower(
    private val reader: ReplyReader,
    private val finalContent: (String) -> String?,
    private val log: (String) -> Unit = {},
    /** [FIX-261104-16] The app's UI is Chinese: the language of a cue without a model title. */
    private val uiChinese: () -> Boolean = { false },
) {
    private var wasStreaming = false

    /** Characters fed per followed bubble, in the order they started. */
    private val fed = LinkedHashMap<String, Int>()
    /** Tool blocks already announced, or passed over (cancelled, stream over). */
    private val announced = HashSet<String>()
    private val finished = HashSet<String>()

    /** Forget the turn (read replies switched off, or a new turn). */
    fun reset() {
        fed.clear()
        announced.clear()
        finished.clear()
    }

    fun onUpdate(stream: Map<String, StreamingDelta>, streaming: Boolean) {
        if (streaming && !wasStreaming) {
            reader.stop()
            reset()
            log("turn start: stopped the previous turn's speech")
        }
        wasStreaming = streaming

        // Bubbles that left the side-channel: their last words, then a flush,
        // before anything from a later bubble.
        for (id in fed.keys.toList()) {
            if (id in finished || stream.containsKey(id)) continue
            finish(id, finalContent(id))
        }
        for ((id, delta) in stream) {
            if (id in finished) continue
            if (id !in fed) {
                // A later bubble while an earlier one is still live: close the
                // earlier one with what it has, so the two never interleave.
                for (other in fed.keys.toList()) {
                    if (other !in finished) finish(other, stream[other]?.content)
                }
                fed[id] = 0
                log("following ${id.take(8)}")
            }
            announceTools(id, delta, streaming)
            feed(id, delta.content)
        }
    }

    /**
     * [FIX-261104-16] Announce tool calls as iOS does, once each call's
     * arguments are complete (PENDING or later) rather than at ToolUseStart,
     * when the block only carries a placeholder title and no arguments, which
     * made every cue name the tool ("Executing script: Execute Shell"). In
     * block order: a call still streaming its arguments holds back the ones
     * after it. Only tool calls (not thinking blocks); a cancelled call, or
     * one first seen after the stream ended, is never announced.
     */
    private fun announceTools(id: String, delta: StreamingDelta, streaming: Boolean) {
        var flushed = false
        for (b in delta.toolBlocks) {
            if (b.kind != "tool_use" || b.id in announced) continue
            val status = b.toolStatus
            if (status == null || status == ToolBlockStatus.STREAMING) break
            announced += b.id
            if (!streaming || status == ToolBlockStatus.CANCELLED) continue
            if (!flushed) {
                // [T-android-tts-scope-align] The half sentence before the
                // tool call is spoken before the tool runs.
                feed(id, delta.content)
                reader.flush()
                flushed = true
            }
            val cue = ToolSpeech.announcement(
                name = b.toolName,
                argsJson = b.toolArgs,
                title = spokenToolTitle(b),
                fallbackChinese = uiChinese(),
            )
            log("announce ${b.toolName} status=$status: $cue")
            reader.speakQueued(cue)
        }
    }

    private fun feed(id: String, text: String?) {
        if (text == null) return
        val done = fed[id] ?: return
        if (text.length <= done) return
        log("feeding tts +${text.length - done} chars (total=${text.length}) id=${id.take(8)}")
        reader.appendText(text.substring(done))
        fed[id] = text.length
    }

    private fun finish(id: String, text: String?) {
        feed(id, text)
        reader.flush()
        finished += id
        log("finished ${id.take(8)} at ${fed[id]} chars")
    }
}

/**
 * [FIX-261104-16] The title a cue may speak: the model's tool_title / title
 * from the arguments (iOS toolSummary), else the block's title unless it is
 * only the placeholder derived from the tool name. Null: the cue falls back
 * to the arguments.
 */
internal fun spokenToolTitle(b: AssistantBlock): String? =
    ToolTitleReminder.titleOf(b.toolArgs)
        ?: b.toolTitle.trim().takeUnless {
            it.isEmpty() || it == friendlyToolTitleFor(b.toolName) || it == b.toolName
        }

/** [FIX-261104-16] The app's UI language is Chinese (the in-app pick, else the system's). */
internal fun uiLanguageIsChinese(context: android.content.Context): Boolean {
    val picked = context.getSharedPreferences(
        com.openminis.app.ui.settings.PREF_APPEARANCE,
        android.content.Context.MODE_PRIVATE,
    ).getString(com.openminis.app.ui.settings.KEY_LANGUAGE, "").orEmpty()
    val lang = picked.ifEmpty { context.resources.configuration.locales[0].language }
    return lang.lowercase().startsWith("zh")
}
