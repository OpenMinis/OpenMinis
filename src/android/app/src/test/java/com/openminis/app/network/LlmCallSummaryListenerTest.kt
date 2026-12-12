package com.openminis.app.network

import com.openminis.app.ProductionSources
import okhttp3.ConnectionPool
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.TimeUnit

/**
 * [PAR-261028-07] The LLM call summary tells a reused connection from a new
 * one, and counts OkHttp's retry on a fresh connection when a reused one
 * turns out to be dead.
 */
class LlmCallSummaryListenerTest {

    private val server = MockWebServer().apply { start() }
    private val client = OkHttpClient.Builder()
        .connectionPool(ConnectionPool(5, 45, TimeUnit.SECONDS))
        .eventListenerFactory { LlmCallSummaryListener() }
        .build()

    @After fun tearDown() = server.shutdown()

    private fun get() = client.newCall(Request.Builder().url(server.url("/v1")).build()).execute().use { it.body!!.string() }

    private fun snap() = listOf(LlmNetStats.reused, LlmNetStats.fresh, LlmNetStats.retried, LlmNetStats.retriedOk, LlmNetStats.ok)
        .map { it.get() }

    @Test
    fun `back to back requests share a connection`() {
        server.enqueue(MockResponse().setBody("a"))
        server.enqueue(MockResponse().setBody("b"))
        val before = snap()
        get(); get()
        val d = snap().zip(before) { a, b -> a - b }
        assertEquals("reused", 1L, d[0])
        assertEquals("new", 1L, d[1])
        assertEquals("ok", 2L, d[4])
        assertEquals(0L, d[2])
    }

    @Test
    fun `a dead reused connection is retried once on a fresh one`() {
        server.enqueue(MockResponse().setBody("a"))
        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
        server.enqueue(MockResponse().setBody("c"))
        get()
        val before = snap()
        assertEquals("c", get())
        val d = snap().zip(before) { a, b -> a - b }
        assertEquals("first attempt reused", 1L, d[0])
        assertEquals("retried", 1L, d[2])
        assertEquals("retry worked", 1L, d[3])
    }

    @Test
    fun `idle LLM connections are kept 45 s and every provider client reports`() {
        assertEquals(45L, NetworkMonitor.IDLE_KEEP_ALIVE_SECONDS)
        for (f in listOf("provider/anthropic/AnthropicProvider.kt", "provider/gemini/GeminiProvider.kt")) {
            assertTrue(f, ProductionSources.read(f).contains(".eventListenerFactory { com.openminis.app.network.LlmCallSummaryListener() }"))
        }
        assertTrue(ProductionSources.read("provider/openai/OpenAIProvider.kt")
            .contains("private class OkHttpNetTraceListener : com.openminis.app.network.LlmCallSummaryListener()"))
    }
}
