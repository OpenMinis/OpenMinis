package com.openminis.app.speech

/**
 * [T-android-tts-paragraph-pipeline] The text stage of read-aloud: the reply
 * as it has arrived so far goes in, whole-line units come out.
 *
 * It keeps three things straight that used to be split between the player and
 * the chat screen, and were each wrong in a way that made the speech jump:
 *
 *  - **What has arrived.** The caller hands over the bubble's WHOLE text each
 *    time. Text that no longer starts with what arrived before was taken back
 *    — a retry, a fallback to another model re-streaming the bubble — and the
 *    bubble is read again from its start ([Step.Feed.restart]). The old feed
 *    tracked a length instead, so the re-streamed opening sat inside the
 *    "already spoken" count and was skipped.
 *  - **What has been cut.** Of the text that arrived, the prefix already cut
 *    into units. The rest — an open line, a block whose closer has not come —
 *    waits in the buffer for the next delta.
 *  - **What the buffer lost.** A stop (mute, a lost audio focus) drops the
 *    buffer. Speech still owed was in it: the half-line that had not met its
 *    end. That is not dropped with it — the buffer is rebuilt from what
 *    arrived, so reading goes on exactly where it was cut. Unmuting used to
 *    leave that half-line out for good. It is owed only while the reply is
 *    still live, though: a bubble that ended while reading was stopped is
 *    history, and history is never spoken.
 *
 * Which bubble is being fed matters too. A run does not keep one bubble:
 * context compaction and a queued prompt both seal the one being written and
 * open a fresh one below. The bubble before is finished then, so its open
 * line goes out FIRST and the speech runs straight on into the new bubble —
 * it used to be dropped with the buffer. A new bubble does not, by itself,
 * stop the speech before it.
 *
 * Pure, so every rule above is unit-tested without a device.
 */
internal class ReadAloudFeed {

    sealed class Step {
        /**
         * Units now complete, in order. [restart] is true when the text was
         * taken back: speech made from the old text must be dropped before
         * these play.
         */
        class Feed(val units: List<String>, val restart: Boolean) : Step()

        /** Nothing new to speak. */
        object None : Step()
    }

    /** The bubble being fed, or null before the first one. */
    var bubbleId: String? = null
        private set

    /** The bubble's text received so far. */
    private var fed = ""

    /** How much of [fed] has been cut into units. [fed] past it is owed. */
    private var committed = 0

    /** What is owed and still waiting: the open line, an unclosed block. */
    private val buffer = StringBuilder()

    /** The buffer was dropped while something was owed: rebuild it before going on. */
    private var bufferLost = false

    /**
     * Feed [bubble]'s whole text so far. A bubble not fed before is begun —
     * after the one before it, if any, has given up its open line.
     *
     * @param live the run is still writing this bubble. Once it is not, the
     *   bubble is only ever read ON from here, never again or from a stop:
     *   a text that differs from what was streamed is a rewrite — an error
     *   line, a cancelled turn — and what was owed when reading was stopped
     *   is history. Both are adopted, and nothing more is owed for the bubble.
     * @param eager nothing is queued or playing: the first unit may close at a
     *   sentence end instead of waiting for a whole line (fast start).
     */
    fun onText(bubble: String, text: String, live: Boolean, eager: Boolean): Step {
        var carried: List<String> = emptyList()
        if (bubble != bubbleId) {
            carried = (closeBubble() as? Step.Feed)?.units ?: emptyList()
            beginBubble(bubble)
        }
        var restart = false
        // trimEnd: the text of a finished message drops a trailing newline.
        val sameText = text.startsWith(fed.trimEnd())
        if (bufferLost && !live || !sameText) {
            if (live && !sameText) {
                // Taken back and streamed again: read the bubble from its start.
                restart = true
                fed = ""
                committed = 0
                buffer.setLength(0)
                bufferLost = false
            } else {
                // Reading cannot go on from where this bubble was cut. The
                // rest of it is history, and history is never spoken:
                //  - the reply is over and the final text is a rewrite — an
                //    error line, a cancelled turn — not a retraction to read
                //    again;
                //  - the reply is over and reading was stopped before it
                //    ended (muted, a lost audio focus).
                fed = text
                forget()
                return if (carried.isEmpty()) Step.None else Step.Feed(carried, restart = false)
            }
        }
        val arrived = fed.length
        if (text.length <= arrived && !bufferLost) {
            // Nothing to cut — but a reply taken back is still taken back,
            // even before the first character of its new text arrives.
            return when {
                restart -> Step.Feed(carried, restart = true)
                carried.isEmpty() -> Step.None
                else -> Step.Feed(carried, restart = false)
            }
        }
        // What was owed and waiting, if the buffer lost it, then what is new.
        buffer.append(if (bufferLost) fed.substring(committed) else "")
        fed = text
        bufferLost = false
        buffer.append(text.substring(arrived.coerceAtMost(text.length)))
        // Units carried over from the bubble before go first, so the player
        // is no longer idle for this one.
        val units = cut(streaming = true, eager = eager && carried.isEmpty())
        val all = carried + units
        return if (all.isEmpty() && !restart) Step.None else Step.Feed(all, restart)
    }

    /** The run paused on a tool or ended: the open line goes out as a unit of its own. */
    fun flush(): Step {
        if (buffer.isEmpty() && !bufferLost) return Step.None
        if (bufferLost) {
            buffer.append(fed.substring(committed))
            bufferLost = false
        }
        val units = cut(streaming = false, eager = false)
        return if (units.isEmpty()) Step.None else Step.Feed(units, restart = false)
    }

    /**
     * The buffer is being dropped (playback was stopped) while speech is owed
     * in it. The bubble stays followed: what was owed is rebuilt from [fed] by
     * the next [onText] or [flush].
     */
    fun wipe() {
        buffer.setLength(0)
        bufferLost = true
    }

    /** A new bubble is fed from its first character. */
    private fun beginBubble(id: String) {
        bubbleId = id
        fed = ""
        committed = 0
        buffer.setLength(0)
        bufferLost = false
    }

    /**
     * The bubble fed so far will not grow any further (a run opens a fresh
     * one mid-reply): its open line goes out now. Unless reading was stopped
     * in the meantime — then nothing of it is owed any more.
     */
    private fun closeBubble(): Step {
        if (bubbleId == null) return Step.None
        if (bufferLost) forget()
        return flush()
    }

    /** Nothing of the bubble fed so far is owed any more. */
    private fun forget() {
        committed = fed.length
        buffer.setLength(0)
        bufferLost = false
    }

    /** Cut what the buffer holds, and record how much of the text that settles. */
    private fun cut(streaming: Boolean, eager: Boolean): List<String> {
        val units = SpeechParagraphSplitter.extract(buffer, streaming = streaming, eager = eager)
        committed = fed.length - buffer.length
        return units
    }
}
