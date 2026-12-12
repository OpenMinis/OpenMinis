package com.openminis.app.provider

import com.openminis.app.data.model.LLMError
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.LLMStreamChunk
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.provider.openai.OpenAIProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import java.net.ServerSocket
import kotlin.concurrent.thread
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261104-12] (#521) A gateway that sends `200` and its headers at once and
 * then nothing. Field log: headers at +3.2 s, first body byte 15 s later, on
 * four calls in a row; the provider's own time to first token was 16-28 s.
 *
 * The time-to-first-byte watchdog stopped at the headers, so after them the
 * only bound left was OkHttp's 600 s read timeout: a stream that was open but
 * silent looked healthy, with no error and no retry. iOS bounds the whole
 * wait (AIChatViewModel+SSEStream.swift): the first event within
 * ResponseIdleTimeoutSetting.firstAnswerWait, every later one within the
 * response idle timeout, else a transient (retried) error.
 *
 * The provider's idle setting is set to 1 s here, so both budgets are 1 s.
 * The server is a bare socket so the headers go out at once and only the body
 * is paced (MockWebServer's throttle paces the headers too).
 */
class OpenAIStreamSilenceTest {

    private lateinit var server: ServerSocket

    /** Each step: wait [first] ms, then write [second]. */
    private var script: List<Pair<Long, String>> = emptyList()

    @Before fun setUp() {
        server = ServerSocket(0)
        thread(isDaemon = true) {
            runCatching {
                server.accept().use { sock ->
                    val input = sock.getInputStream().bufferedReader()
                    var contentLength = 0
                    while (true) {
                        val line = input.readLine() ?: break
                        if (line.isEmpty()) break
                        if (line.startsWith("Content-Length:", ignoreCase = true)) {
                            contentLength = line.substringAfter(':').trim().toInt()
                        }
                    }
                    repeat(contentLength) { input.read() }
                    val out = sock.getOutputStream()
                    out.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n".toByteArray())
                    out.flush()
                    for ((wait, text) in script) {
                        if (wait > 0) Thread.sleep(wait)
                        out.write(text.toByteArray())
                        out.flush()
                    }
                }
            }
        }
    }

    @After fun tearDown() { server.close() }

    private fun provider(): OpenAIProvider = OpenAIProvider(
        apiKey = "k",
        model = LLMModel(id = "m", displayName = "m", provider = "test", supportsReasoning = false),
        basePath = "http://127.0.0.1:${server.localPort}/v1",
    ).apply { responseIdleTimeoutSec = 1 }

    private fun chunk(text: String) = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"$text\"}}]}\n\n"
    private val done = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"

    private class Outcome(val chunks: List<LLMStreamChunk>, val error: Throwable?, val ms: Long)

    private fun run(): Outcome = runBlocking(Dispatchers.IO) {
        val chunks = mutableListOf<LLMStreamChunk>()
        val start = System.nanoTime()
        val error = runCatching {
            provider().streamMessageClamped(
                messages = listOf(LLMMessage(LLMMessage.Role.USER, "hi")), systemPrompt = null,
                maxTokens = 64, temperature = null, imageParts = emptyList(), tools = emptyList(),
                thinkingLevel = ThinkingLevel.OFF,
            ).collect { chunks += it }
        }.exceptionOrNull()
        Outcome(chunks, error, (System.nanoTime() - start) / 1_000_000)
    }

    private fun Throwable?.transient(): LLMError.TransientError? {
        var e = this
        while (e != null) {
            if (e is LLMError.TransientError) return e
            e = e.cause
        }
        return null
    }

    private fun texts(o: Outcome) = o.chunks.filterIsInstance<LLMStreamChunk.Text>().joinToString("") { it.text }

    @Test
    fun `headers then no event within the first-answer budget is a transient error`() {
        script = listOf(4_000L to chunk("late") + done)
        val o = run()
        val err = o.error.transient()
        assertNotNull("expected a transient error, got ${o.error} after ${o.ms} ms", err)
        assertTrue(err!!.detail, err.detail.contains("had not started answering"))
        assertTrue("gave up after ${o.ms} ms", o.ms < 3_500)
        assertEquals("", texts(o))
    }

    @Test
    fun `silence after the first event beyond the idle timeout is a transient error`() {
        script = listOf(0L to chunk("hello"), 4_000L to chunk(" world") + done)
        val o = run()
        val err = o.error.transient()
        assertNotNull("expected a transient error, got ${o.error} after ${o.ms} ms", err)
        assertTrue(err!!.detail, err.detail.contains("stalled mid-generation"))
        assertTrue("gave up after ${o.ms} ms", o.ms < 3_500)
        assertEquals("hello", texts(o))
    }

    @Test
    fun `keep-alive comments and a steady stream are never cut`() {
        // 3 s of ": keepalive" lines every 300 ms after the first event, then
        // the rest: longer than both budgets in total, never silent for 1 s.
        script = listOf(0L to chunk("a")) + List(10) { 300L to ": keepalive\n\n" } +
            listOf(300L to chunk("b") + done)
        val o = run()
        assertNull("unexpected ${o.error}", o.error)
        assertEquals("ab", texts(o))
        assertTrue("finished too fast to prove anything: ${o.ms} ms", o.ms > 1_500)
    }
}
