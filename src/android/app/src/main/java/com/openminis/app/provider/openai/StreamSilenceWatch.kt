package com.openminis.app.provider.openai

/**
 * [FIX-261104-12] (#521) Bounds the silence of a streamed answer AFTER its
 * response headers, which the time-to-first-byte watchdog no longer watches.
 *
 * Reported: a gateway sent `200` and its headers within 2-3 s and the first
 * SSE event 15-28 s later, and nothing bounded that wait but OkHttp's 600 s
 * read timeout: a stream that was open but silent looked healthy, with no
 * error, no retry and no hint. This is the rule iOS applies to every stream
 * (AIChatViewModel+SSEStream.swift, StreamStallWatchdog):
 *  - until the first `data:` event, the first-answer budget
 *    (ResponseIdleTimeoutSetting.firstAnswerWaitSeconds), counted from the
 *    same point as the header budget - the end of the upload - so headers
 *    arriving early do not buy a second full budget;
 *  - after it, the response idle timeout (default 120 s) between two lines.
 *
 * Any line counts as life after the first event, SSE comments included: a
 * gateway's keep-alive during a long hidden reasoning phase is a live stream.
 * Before the first event only a `data:` line counts, as on iOS - keep-alives
 * alone for the whole first-answer budget mean the answer never started.
 * Both budgets come from the per-provider setting, so a user whose model
 * thinks silently for longer can raise them.
 *
 * Times are System.nanoTime values; the class only compares them, so the
 * caller polls [check] and acts on a non-null result.
 */
internal class StreamSilenceWatch(
    private val firstAnswerMs: Long,
    private val idleMs: Long,
    private val startNanos: Long,
) {
    enum class Stall { FIRST_ANSWER, IDLE }

    @Volatile private var firstEventNanos = 0L
    @Volatile private var lastLineNanos = 0L

    val sawFirstEvent: Boolean get() = firstEventNanos != 0L

    fun onLine(isData: Boolean, nowNanos: Long = System.nanoTime()) {
        lastLineNanos = nowNanos
        if (isData && firstEventNanos == 0L) firstEventNanos = nowNanos
    }

    fun check(nowNanos: Long = System.nanoTime()): Stall? {
        if (firstEventNanos == 0L) {
            return if ((nowNanos - startNanos) / 1_000_000L >= firstAnswerMs) Stall.FIRST_ANSWER else null
        }
        return if ((nowNanos - lastLineNanos) / 1_000_000L >= idleMs) Stall.IDLE else null
    }

    /** The error the turn fails with; transient, so the agent loop retries it. */
    fun message(stall: Stall): String = when (stall) {
        Stall.FIRST_ANSWER ->
            "No response from the server ${firstAnswerMs / 1000} seconds after the request — it had not started answering"
        Stall.IDLE ->
            "No response from the server for ${idleMs / 1000} seconds — the stream stalled mid-generation"
    }
}
