package com.openminis.app.network

import com.openminis.app.logging.AppLogger
import okhttp3.Call
import okhttp3.Connection
import okhttp3.EventListener
import okhttp3.Response
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Proxy
import java.util.concurrent.atomic.AtomicLong

/**
 * [PAR-261028-07] Process-wide counters for LLM requests on
 * [NetworkMonitor.sharedLLMConnectionPool]. Port of iOS FEAT-261027-20's pool
 * counters: whether requests run on reused or new connections, how often
 * OkHttp's own retry (retryOnConnectionFailure) had to step in, and whether
 * that helped.
 */
object LlmNetStats {
    val calls = AtomicLong()
    val reused = AtomicLong()
    val fresh = AtomicLong()
    val retried = AtomicLong()
    val retriedOk = AtomicLong()
    val ok = AtomicLong()
    val failed = AtomicLong()
    val cancelled = AtomicLong()

    fun line(): String {
        val pool = NetworkMonitor.sharedLLMConnectionPool
        return "calls=${calls.get()} reused=${reused.get()} new=${fresh.get()} " +
            "retried=${retried.get()} retriedOk=${retriedOk.get()} ok=${ok.get()} failed=${failed.get()} " +
            "cancelled=${cancelled.get()} pool=${pool.connectionCount()} idle=${pool.idleConnectionCount()}"
    }
}

/**
 * [PAR-261028-07] One line per LLM request when it ends: whether the first
 * attempt got a reused connection, how many attempts OkHttp made (a second
 * connection acquired = it retried on a fresh one), header / first-byte
 * times, and the pool's counters. Successes and cancels at debug; failures
 * at info with the error. Host only - no URL, path, header or body.
 *
 * Open so a listener with its own per-leg lines (OpenAI's
 * OkHttpNetTraceListener) adds them on top; overriders call super.
 */
open class LlmCallSummaryListener : EventListener() {
    private val t0 = System.nanoTime()
    private fun ms(): Long = (System.nanoTime() - t0) / 1_000_000L

    private var connectedSinceAcquire = false
    private var attempts = 0
    private var firstReused: Boolean? = null
    private var headersAtMs = -1L
    private var bodyAtMs = -1L
    private var status = -1
    private var ended = false

    // [PAR-261101-21] Wait lines and the summary; record only, see StreamTrace.
    @Volatile private var trace: StreamTrace? = null
    private var bytesIn = 0L

    override fun callStart(call: Call) {
        trace = StreamTraceRegistry.start(call.request().url.host)
    }

    override fun requestBodyEnd(call: Call, byteCount: Long) {
        trace?.let { if (it.bodySentAtMs < 0) it.bodySentAtMs = it.elapsedMs() }
    }

    override fun requestHeadersEnd(call: Call, request: okhttp3.Request) {
        // A request with no body is sent once its headers are.
        if (request.body == null) trace?.let { if (it.bodySentAtMs < 0) it.bodySentAtMs = it.elapsedMs() }
    }

    override fun responseBodyEnd(call: Call, byteCount: Long) {
        bytesIn += byteCount
    }

    override fun connectStart(call: Call, inetSocketAddress: InetSocketAddress, proxy: Proxy) {
        connectedSinceAcquire = true
    }

    override fun connectionAcquired(call: Call, connection: Connection) {
        attempts++
        val reused = !connectedSinceAcquire
        connectedSinceAcquire = false
        if (firstReused == null) {
            firstReused = reused
            (if (reused) LlmNetStats.reused else LlmNetStats.fresh).incrementAndGet()
        }
    }

    override fun responseHeadersEnd(call: Call, response: Response) {
        if (headersAtMs < 0) headersAtMs = ms()
        status = response.code
        trace?.let { if (it.headAtMs < 0) it.headAtMs = it.elapsedMs() }
    }

    override fun responseBodyStart(call: Call) {
        if (bodyAtMs < 0) bodyAtMs = ms()
    }

    override fun callEnd(call: Call) = end(call, "ok", null)

    override fun callFailed(call: Call, ioe: IOException) = end(call, "failed", ioe)

    override fun canceled(call: Call) = end(call, "cancelled", null)

    private fun end(call: Call, outcome: String, error: IOException?) {
        // canceled() can follow callFailed() for the same call: count it once.
        if (ended) return
        ended = true
        trace?.let { StreamTraceRegistry.finish(it, outcome, bytesIn) }
        LlmNetStats.calls.incrementAndGet()
        val retried = attempts > 1
        if (retried) LlmNetStats.retried.incrementAndGet()
        when (outcome) {
            "ok" -> {
                LlmNetStats.ok.incrementAndGet()
                if (retried) LlmNetStats.retriedOk.incrementAndGet()
            }
            "failed" -> LlmNetStats.failed.incrementAndGet()
            else -> LlmNetStats.cancelled.incrementAndGet()
        }
        val conn = when (firstReused) { true -> "reused"; false -> "new"; null -> "none" }
        val msg = "[llm-call] host=${call.request().url.host} $outcome conn=$conn attempts=$attempts " +
            "status=$status headers=${headersAtMs}ms firstByte=${bodyAtMs}ms total=${ms()}ms" +
            (error?.let { " err=${it.javaClass.simpleName}" } ?: "") +
            " | ${LlmNetStats.line()}"
        if (outcome == "failed" || retried) AppLogger.info(TAG, msg) else AppLogger.debug(TAG, msg)
    }

    private companion object {
        const val TAG = "LlmNet"
    }
}
