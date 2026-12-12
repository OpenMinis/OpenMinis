package com.openminis.app.network

import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import com.openminis.app.logging.AppLogger
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * [PAR-261101-21] What the app knew while an LLM request waited for its first
 * byte. Port of iOS FEAT-261031-01 / FEAT-261031-02. A request can sit for ten
 * minutes with no response head, and the log said nothing: not whether the body
 * went out, nor what the app was doing meanwhile, nor what a Stop ended.
 *
 * Record only. Nothing here is read by a cancel, retry or fallback path, and
 * [HeadTimeoutShadow] is not enforced. Host only: no URL, header or body.
 */
internal object HeadTimeoutShadow {
    /** Candidates for a real head timeout, in seconds. None is enforced. */
    private val LIMITS_S = listOf(60, 90, 120, 180)

    /** The limits that would have fired by [waitMs], e.g. "60,90", or "-". */
    fun wouldHit(waitMs: Long): String =
        LIMITS_S.filter { waitMs >= it * 1_000L }.joinToString(",").ifEmpty { "-" }
}

internal object StreamTraceWait {
    const val EVERY_S = 15L
    /** Ten minutes of lines; a stream stuck for longer has said what it can. */
    const val MAX_LINES = 40

    fun isDue(elapsedS: Long, linesLogged: Int): Boolean =
        elapsedS > 0 && elapsedS % EVERY_S == 0L && linesLogged < MAX_LINES
}

internal class StreamTrace(val id: Int, val host: String) {
    private val t0 = System.nanoTime()
    @Volatile var bodySentAtMs = -1L
    @Volatile var headAtMs = -1L
    @Volatile var userStopped = false
    var waitLines = 0

    fun elapsedMs(): Long = (System.nanoTime() - t0) / 1_000_000L

    val stage: String
        get() = when {
            headAtMs >= 0 -> "head"
            bodySentAtMs >= 0 -> "body_sent"
            else -> "request"
        }
}

internal object StreamTraceRegistry {
    private const val TAG = "StreamTrace"

    private val ids = AtomicInteger()
    private val inflight = ConcurrentHashMap<Int, StreamTrace>()
    private var timer: ScheduledExecutorService? = null
    private var ticking: ScheduledFuture<*>? = null
    private var observing = false

    private fun appState(): String {
        val state = ProcessLifecycleOwner.get().lifecycle.currentState
        return if (state.isAtLeast(Lifecycle.State.STARTED)) "fg" else "bg"
    }

    @Synchronized
    fun start(host: String): StreamTrace {
        val trace = StreamTrace(ids.incrementAndGet(), host)
        inflight[trace.id] = trace
        if (ticking == null) {
            val executor = timer ?: Executors.newSingleThreadScheduledExecutor { r ->
                Thread(r, "stream-trace").apply { isDaemon = true }
            }.also { timer = it }
            ticking = executor.scheduleWithFixedDelay({ runCatching { tick() } }, 1, 1, TimeUnit.SECONDS)
        }
        return trace
    }

    /** The lifecycle owner must be asked on the main thread, once, at app start. */
    fun observeAppState() {
        if (observing) return
        observing = true
        ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) = appEvent("foreground")
            override fun onStop(owner: LifecycleOwner) = appEvent("background")
        })
    }

    private fun appEvent(event: String) {
        if (inflight.isEmpty()) return
        AppLogger.info(TAG, "[StreamTrace] app_state event=$event inflight=${inflight.size} streams=${streams()}")
    }

    private fun streams(): String =
        inflight.values.joinToString(",") { "${it.id}:${it.stage}:${it.elapsedMs()}" }

    /** The user pressed Stop: what it ended is the point of the line. */
    fun noteUserStop() {
        if (inflight.isEmpty()) return
        inflight.values.forEach { it.userStopped = true }
        AppLogger.info(TAG, "[StreamTrace] user_stop inflight=${inflight.size} streams=${streams()}")
    }

    private fun tick() {
        for (trace in inflight.values) {
            if (trace.headAtMs >= 0) continue
            val elapsedMs = trace.elapsedMs()
            if (!StreamTraceWait.isDue(elapsedMs / 1_000, trace.waitLines)) continue
            trace.waitLines++
            val body = trace.bodySentAtMs.let { if (it >= 0) "1@$it" else "0" }
            AppLogger.info(
                TAG,
                "[StreamTrace.wait] id=${trace.id} host=${trace.host} elapsed=${elapsedMs / 1_000}s " +
                    "body_sent=$body app=${appState()} inflight=${inflight.size} " +
                    "would_head=${HeadTimeoutShadow.wouldHit(elapsedMs)}",
            )
        }
    }

    /** One line per request, whatever happened to it. */
    @Synchronized
    fun finish(trace: StreamTrace, outcome: String, bytes: Long) {
        inflight.remove(trace.id)
        if (inflight.isEmpty()) {
            ticking?.cancel(false)
            ticking = null
        }
        val total = trace.elapsedMs()
        val end = if (trace.userStopped) "userstop" else outcome
        val head = trace.headAtMs
        val line = "[StreamTrace] id=${trace.id} host=${trace.host} end=$end total=${total}ms " +
            "body_sent=${trace.bodySentAtMs}ms head=${head}ms bytes=$bytes " +
            "would_head=${HeadTimeoutShadow.wouldHit(if (head >= 0) head else total)}"
        if (head < 0 || outcome != "ok") AppLogger.info(TAG, line) else AppLogger.debug(TAG, line)
    }
}
