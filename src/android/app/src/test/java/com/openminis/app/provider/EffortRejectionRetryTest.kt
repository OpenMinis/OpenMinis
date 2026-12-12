package com.openminis.app.provider

import com.openminis.app.data.model.LLMError
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.LLMStreamChunk
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.provider.openai.OpenAIProvider
import com.openminis.app.provider.thinking.EffortRejectionMemory
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261112-01] Kimi K3.1 behind a relay (CPA's workbuddy plugin) under an
 * id the app does not recognise: the generic ladder offered xhigh, Kimi has
 * no xhigh, and every turn at that level failed with a 400. Now the refused
 * tier is re-sent one lower and remembered for the endpoint + model.
 */
class EffortRejectionRetryTest {

    private val m = EffortRejectionMemory
    private lateinit var server: MockWebServer

    @Before fun setUp() {
        m.resetForTest()
        server = MockWebServer()
        server.start()
    }

    @After fun tearDown() {
        server.shutdown()
        m.resetForTest()
    }

    private val ok = MockResponse().setHeader("Content-Type", "text/event-stream").setBody(
        "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
    )

    private fun refusal(text: String) = MockResponse().setResponseCode(400).setHeader("Content-Type", "application/json")
        .setBody(JSONObject().put("error", JSONObject().put("message", text).put("type", "invalid_request_error")).toString())

    private fun provider() = OpenAIProvider(
        apiKey = "k",
        model = LLMModel("wb-k3.1", "K3.1", "Relay"),
        basePath = server.url("/").toString().trimEnd('/'),
    )

    private fun stream(p: OpenAIProvider, level: ThinkingLevel) =
        runBlocking { p.streamMessage(listOf(LLMMessage(LLMMessage.Role.USER, "hi")), null, 256, thinkingLevel = level).toList() }

    private fun sentEffort(): String? = m.effortOf(JSONObject(server.takeRequest().body.readUtf8()))

    @Test fun `a refused xhigh is re-sent as high, and the next turn goes out as high at once`() {
        server.enqueue(refusal("Invalid request: reasoning_effort 'xhigh' is not supported, must be one of low, medium, high, max"))
        server.enqueue(ok)
        server.enqueue(ok)
        val p = provider()
        val chunks = stream(p, ThinkingLevel.XHIGH)
        assertEquals("ok", chunks.filterIsInstance<LLMStreamChunk.Text>().joinToString("") { it.text })
        assertEquals("xhigh", sentEffort())
        assertEquals("high", sentEffort())
        stream(p, ThinkingLevel.XHIGH)
        assertEquals("one request, already lowered", "high", sentEffort())
        assertEquals(3, server.requestCount)
    }

    @Test fun `two refusals step down twice, a third gives the endpoint's own error`() {
        // An unrecognised id tops out at xhigh, so MAX goes out as xhigh (the
        // reported "no max option"); max -> xhigh -> high is in the unit test below.
        server.enqueue(refusal("reasoning_effort: unknown variant `xhigh`"))
        server.enqueue(refusal("reasoning_effort: unknown variant `high`"))
        server.enqueue(ok)
        assertEquals("ok", stream(provider(), ThinkingLevel.MAX).filterIsInstance<LLMStreamChunk.Text>().joinToString("") { it.text })
        assertEquals(listOf("xhigh", "high", "medium"), List(3) { sentEffort() })

        m.resetForTest()
        repeat(3) { server.enqueue(refusal("reasoning_effort: unknown variant")) }
        try {
            stream(provider(), ThinkingLevel.MAX)
            fail("three refusals must surface")
        } catch (e: LLMError.ProviderError) {
            assertTrue(e.message, e.detail.contains("unknown variant"))
        }
        assertEquals("at most two re-sends", 6, server.requestCount)
    }

    @Test fun `an unrelated 400 is not retried and keeps its error`() {
        server.enqueue(refusal("This model's maximum context length is 128000 tokens; reasoning used too"))
        try {
            stream(provider(), ThinkingLevel.XHIGH)
            fail("expected the 400")
        } catch (e: LLMError.ProviderError) {
            assertEquals(400, e.httpStatus)
        }
        assertEquals(1, server.requestCount)
        assertTrue(m.rejectedFor(m.key(server.url("/").toString().trimEnd('/'), "wb-k3.1")).isEmpty())
    }

    @Test fun `classifier - needs a 4xx naming the effort field`() {
        assertTrue(m.isEffortRejection(400, "reasoning_effort 'xhigh' is not supported", "xhigh"))
        assertTrue(m.isEffortRejection(422, "Invalid value for reasoning.effort", "xhigh"))
        assertTrue(m.isEffortRejection(400, "unsupported thinking level: xhigh", "xhigh"))
        assertFalse("no field named", m.isEffortRejection(400, "model xhigh-1 not found", "xhigh"))
        assertFalse("size problem", m.isEffortRejection(400, "reasoning: context length exceeded", "xhigh"))
        assertFalse("auth", m.isEffortRejection(401, "reasoning_effort invalid", "xhigh"))
        assertFalse("rate limit", m.isEffortRejection(429, "reasoning_effort invalid", "xhigh"))
        assertFalse("server", m.isEffortRejection(500, "reasoning_effort invalid", "xhigh"))
        assertFalse("a value inside another word", m.isEffortRejection(400, "reasoning: highway", "high"))
    }

    @Test fun `step down - one tier at a time, never to none`() {
        assertEquals("high", m.stepDown("xhigh", setOf("xhigh")))
        assertEquals("xhigh", m.stepDown("max", setOf("max")))
        assertEquals("high", m.stepDown("max", setOf("max", "xhigh")))
        assertNull(m.stepDown("minimal", setOf("minimal")))
        assertNull(m.stepDown("none", setOf("none")))
        val key = m.key("https://relay.example/v1/", "WB-K3.1")
        assertEquals(key, m.key("https://relay.example/v1", "wb-k3.1"))
        assertFalse("none refused: nothing lower to try", m.record(key, "none"))
        assertTrue(m.record(key, "xhigh"))
        val chat = JSONObject().put("reasoning_effort", "xhigh")
        assertEquals("xhigh" to "high", m.applyTo(chat, key))
        assertEquals("high", chat.getString("reasoning_effort"))
        val responses = JSONObject().put("reasoning", JSONObject().put("effort", "xhigh").put("summary", "auto"))
        m.applyTo(responses, key)
        assertEquals("high", responses.getJSONObject("reasoning").getString("effort"))
        assertNull("another model is untouched", m.applyTo(JSONObject().put("reasoning_effort", "xhigh"), m.key("https://relay.example/v1", "other")))
    }
}
