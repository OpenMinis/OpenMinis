package com.openminis.app.network

import com.openminis.app.ProductionSources
import okhttp3.ConnectionPool
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.TimeUnit

/**
 * [PAR-261101-01] Port of iOS cb2ae70f1 (FIX-261031-03): an OpenAI-compatible
 * stream runs on a connection of its own. The next agent step used to get the
 * connection the last step had just finished on; a relay had often dropped
 * it, and the request hung with no response head.
 */
class OneStreamClientTest {

    private val server = MockWebServer().apply { start() }
    private val base = OkHttpClient.Builder()
        .connectionPool(ConnectionPool(5, 45, TimeUnit.SECONDS))
        .readTimeout(600, TimeUnit.SECONDS)
        .build()

    @After fun tearDown() = server.shutdown()

    private fun get(c: OkHttpClient) =
        c.newCall(Request.Builder().url(server.url("/v1")).build()).execute().use { it.body!!.string() }

    @Test
    fun `two streams in a row use two connections`() {
        server.enqueue(MockResponse().setBody("a"))
        server.enqueue(MockResponse().setBody("b"))
        get(NetworkHttp.oneStreamClient(base))
        get(NetworkHttp.oneStreamClient(base))
        // sequenceNumber counts requests on one connection: 0 = a new one.
        assertEquals(0, server.takeRequest().sequenceNumber)
        assertEquals(0, server.takeRequest().sequenceNumber)
    }

    @Test
    fun `two calls on the shared client reuse one, which is what a stream must not do`() {
        server.enqueue(MockResponse().setBody("a"))
        server.enqueue(MockResponse().setBody("b"))
        get(base); get(base)
        assertEquals(0, server.takeRequest().sequenceNumber)
        assertEquals(1, server.takeRequest().sequenceNumber)
    }

    @Test
    fun `the connection is closed when the stream ends`() {
        server.enqueue(MockResponse().setBody("a"))
        val c = NetworkHttp.oneStreamClient(base)
        get(c)
        assertEquals(0, c.connectionPool.connectionCount())
    }

    @Test
    fun `the client keeps the base client's settings and has a pool of its own`() {
        val c = NetworkHttp.oneStreamClient(base)
        assertEquals(base.readTimeoutMillis, c.readTimeoutMillis)
        assertNotSame(base.connectionPool, c.connectionPool)
        assertNotSame(c.connectionPool, NetworkHttp.oneStreamClient(base).connectionPool)
    }

    @Test
    fun `the OpenAI stream goes through it, with the raised read timeout on top`() {
        val src = ProductionSources.read("provider/openai/OpenAIProvider.kt")
        assertTrue(src.contains("val streamClient = com.openminis.app.network.NetworkHttp.oneStreamClient(client)"))
        assertTrue(src.contains("streamClient.newBuilder().readTimeout(raisedReadSec.toLong(), TimeUnit.SECONDS).build()"))
    }
}
