package com.openminis.app.speech

/**
 * [FIX-261104-09] The batching rules of cloud read-aloud, ported from iOS
 * (VoiceOutputPlayer's dynamic window and retry split, and
 * AIChatViewModel.feedDynamicTTS / coherentCutIndex). Pure, so it is tested
 * without audio.
 *
 * Why batches: every synthesis request pays a fixed latency. Sending one
 * request per sentence pays it per sentence; a batch big enough that its audio
 * lasts longer than the next batch takes to synthesize keeps playback
 * continuous. The window grows with the audio already buffered, so later
 * batches are longer and more coherent.
 */
internal object TtsDynamicWindow {
    /** Floor so a batch is never uselessly tiny (iOS minBatchChars). */
    const val MIN_BATCH_CHARS = 8

    /** Ceiling per request, to stay clear of synthesis timeouts (iOS maxBatchChars). */
    const val MAX_BATCH_CHARS = 220

    /** Applied to the computed minimum so accumulation stays slightly ahead (iOS windowSafety). */
    const val WINDOW_SAFETY = 0.8

    /** Requests synthesizing ahead of playback at once (iOS maxPrefetch). */
    const val MAX_PREFETCH = 2

    /** Same-text retries before splitting (iOS synthRetriesSameText). */
    const val RETRIES_SAME_TEXT = 2

    /** Backoff per retry, growing with the attempt (iOS synthRetryBackoff, 0.4 s). */
    const val RETRY_BACKOFF_MS = 400L

    /** Sub-chunk size for the split retry (iOS synthSplitChunkChars). */
    const val SPLIT_CHUNK_CHARS = 60

    /** Sentence enders a cut may land after (iOS speechEndersForCut). */
    private val CUT_ENDERS = setOf('。', '！', '？', '.', '!', '?', '；', ';')

    /** Boundaries for the split retry (iOS splitForRetry). */
    private val SPLIT_ENDERS = setOf('。', '！', '？', '.', '!', '?', '；', ';', '，', ',', '、', '\n')

    /**
     * Smoothed per-character estimates from finished synthesis cycles, with the
     * iOS starting values.
     */
    class Estimator {
        /** Seconds of audio per source character. */
        var secPerChar = 0.18
            private set

        /** Seconds of synthesis per source character. */
        var synthSecPerChar = 0.05
            private set

        /** Fixed seconds per request (connection, model warm-up). */
        var synthLatency = 0.6
            private set

        fun record(chars: Int, synthSec: Double, audioSec: Double) {
            if (chars <= 0 || audioSec <= 0.05 || synthSec <= 0.01) return
            val a = 0.3
            secPerChar += (audioSec / chars - secPerChar) * a
            synthSecPerChar += (synthSec / chars - synthSecPerChar) * a
            val perCharPart = synthSecPerChar * chars
            synthLatency += (maxOf(0.0, synthSec - perCharPart) - synthLatency) * a
        }

        /**
         * Characters the next batch should hold. Base: enough that its audio
         * covers the time to synthesize it,
         *   N·secPerChar ≥ synthLatency + N·synthSecPerChar,
         * times [WINDOW_SAFETY]; plus the buffered audio turned into characters
         * (again × safety). Clamped to [MIN_BATCH_CHARS, MAX_BATCH_CHARS].
         */
        fun recommendedMinChars(bufferedAudioSec: Double): Int {
            val denom = maxOf(0.02, secPerChar - synthSecPerChar)
            val base = synthLatency / denom * WINDOW_SAFETY
            val headroom = bufferedAudioSec / maxOf(0.01, secPerChar) * WINDOW_SAFETY
            val n = Math.round(base + headroom).toInt()
            return n.coerceIn(MIN_BATCH_CHARS, MAX_BATCH_CHARS)
        }
    }

    /**
     * Where to cut [text] for one batch: all of it when it fits [maxChars];
     * otherwise the last paragraph break in [minChars, maxChars], else the last
     * sentence ender there, else a hard cut at [maxChars].
     */
    fun coherentCutIndex(text: String, minChars: Int, maxChars: Int = MAX_BATCH_CHARS): Int {
        val n = text.length
        if (n <= maxChars) return n
        val lo = maxOf(1, minOf(minChars, maxChars))
        var paragraphCut = -1
        var sentenceCut = -1
        for (i in (lo - 1) until minOf(maxChars, n)) {
            val c = text[i]
            if (c == '\n') paragraphCut = i + 1
            else if (c in CUT_ENDERS) sentenceCut = i + 1
        }
        return when {
            paragraphCut > 0 -> paragraphCut
            sentenceCut > 0 -> sentenceCut
            else -> maxChars
        }
    }

    /**
     * One batch out of the accumulated [text], as (batch, leftover), or null to
     * keep accumulating. Idle (nothing playing or ready) sends at once for a
     * quick start; otherwise the text must reach [minChars] first. [force]
     * (stream end, tool call) sends regardless, still at most [maxChars] per
     * batch, so the caller loops until the leftover is empty.
     */
    fun take(
        text: String,
        minChars: Int,
        idle: Boolean,
        force: Boolean,
        maxChars: Int = MAX_BATCH_CHARS,
    ): Pair<String, String>? {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return null
        if (!force && !idle && trimmed.length < minChars) return null
        val cut = coherentCutIndex(trimmed, if (idle || force) 1 else minChars, maxChars)
        val head = trimmed.substring(0, cut).trim()
        val tail = trimmed.substring(cut).trim()
        if (head.isEmpty()) return null
        return head to tail
    }

    /** [text] in pieces of at least [SPLIT_CHUNK_CHARS] ending on a pause or ender. */
    fun splitForRetry(text: String): List<String> {
        val out = mutableListOf<String>()
        val cur = StringBuilder()
        for (ch in text) {
            cur.append(ch)
            if (cur.length >= SPLIT_CHUNK_CHARS && ch in SPLIT_ENDERS) {
                out += cur.toString()
                cur.setLength(0)
            }
        }
        if (cur.isNotBlank()) out += cur.toString()
        return if (out.isEmpty()) listOf(text) else out
    }

    /**
     * Joins extracted sentences into the accumulation text: a paragraph break
     * stays a newline (the preferred cut), anything else becomes one space.
     */
    fun appendSentence(pool: StringBuilder, sentence: String, endsParagraph: Boolean) {
        if (sentence.isBlank()) return
        if (pool.isNotEmpty() && pool[pool.length - 1] != '\n') pool.append(' ')
        pool.append(sentence)
        if (endsParagraph) pool.append('\n')
    }
}
